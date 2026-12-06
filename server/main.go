// Сервер группы «Навигатора»: участники делятся позицией внутри группы по коду.
// Только стандартная библиотека Go. HTTPS снаружи даёт Caddy (см. install.sh).
package main

import (
	"crypto/rand"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"io/fs"
	"log"
	"math"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

//go:embed web
var webFS embed.FS

const (
	maxMembers     = 50
	maxGroups      = 5000
	trailLen       = 300            // точек хвоста на участника
	trailMinStepM  = 15.0           // не чаще, чем раз в 15 м
	hideAfter      = 12 * time.Hour // позиция старше — не показываем
	forgetAfter    = 30 * 24 * time.Hour
	saveEvery      = 30 * time.Second
	codeAlphabet   = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
	maxBody        = 8 << 10
	createPerIPDay = 30
)

var palette = []string{"#4DA3FF", "#FF8A3D", "#5FD38D", "#C38BFF", "#FF6FA8", "#3DD6D0", "#E6D84A", "#FF5C4D", "#9DB4FF", "#B5E35D"}

type Pos struct {
	Lat     float64 `json:"lat"`
	Lon     float64 `json:"lon"`
	Speed   float64 `json:"speed"`   // м/с
	Heading float64 `json:"heading"` // градусы, -1 — нет
	Acc     float64 `json:"acc"`     // м
	TS      int64   `json:"ts"`      // мс unix (серверное время)
}

type Member struct {
	ID       string       `json:"id"`
	Token    string       `json:"token"`
	Nick     string       `json:"nick"`
	Color    string       `json:"color"`
	Sharing  bool         `json:"sharing"`
	Pos      *Pos         `json:"pos,omitempty"`
	Trail    [][2]float64 `json:"trail,omitempty"`
	LastSeen int64        `json:"last_seen"`
}

type Group struct {
	Code    string             `json:"code"`
	Name    string             `json:"name"`
	Created int64              `json:"created"`
	Members map[string]*Member `json:"members"`
}

type Store struct {
	mu      sync.Mutex
	Groups  map[string]*Group `json:"groups"`
	byToken map[string]*Member
	tokGrp  map[string]*Group
	dirty   bool
	path    string
	ipDay   map[string]int
	ipReset time.Time
}

func newStore(path string) *Store {
	s := &Store{Groups: map[string]*Group{}, path: path, ipDay: map[string]int{}, ipReset: time.Now()}
	if b, err := os.ReadFile(path); err == nil {
		if err := json.Unmarshal(b, s); err != nil {
			log.Printf("не удалось прочитать %s: %v", path, err)
		}
	}
	if s.Groups == nil {
		s.Groups = map[string]*Group{}
	}
	s.reindex()
	return s
}

func (s *Store) reindex() {
	s.byToken = map[string]*Member{}
	s.tokGrp = map[string]*Group{}
	for _, g := range s.Groups {
		for _, m := range g.Members {
			s.byToken[m.Token] = m
			s.tokGrp[m.Token] = g
		}
	}
}

func (s *Store) save() {
	s.mu.Lock()
	if !s.dirty {
		s.mu.Unlock()
		return
	}
	b, err := json.Marshal(s)
	s.dirty = false
	s.mu.Unlock()
	if err != nil {
		log.Printf("save: %v", err)
		return
	}
	tmp := s.path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err == nil {
		_ = os.Rename(tmp, s.path)
	}
}

func (s *Store) cleanup() {
	s.mu.Lock()
	defer s.mu.Unlock()
	cut := time.Now().Add(-forgetAfter).UnixMilli()
	for code, g := range s.Groups {
		for id, m := range g.Members {
			if m.LastSeen < cut {
				delete(g.Members, id)
				s.dirty = true
			}
		}
		if len(g.Members) == 0 && g.Created < cut {
			delete(s.Groups, code)
			s.dirty = true
		}
	}
	if s.dirty {
		s.reindex()
	}
	if time.Since(s.ipReset) > 24*time.Hour {
		s.ipDay = map[string]int{}
		s.ipReset = time.Now()
	}
}

func randHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func randCode() string {
	b := make([]byte, 6)
	_, _ = rand.Read(b)
	out := make([]byte, 6)
	for i := range b {
		out[i] = codeAlphabet[int(b[i])%len(codeAlphabet)]
	}
	return string(out)
}

func cleanText(s string, max int) string {
	s = strings.TrimSpace(strings.Map(func(r rune) rune {
		if r < 32 || r == '<' || r == '>' {
			return -1
		}
		return r
	}, s))
	for utf8.RuneCountInString(s) > max {
		r := []rune(s)
		s = string(r[:max])
	}
	return s
}

func normCode(c string) string {
	return strings.ToUpper(strings.ReplaceAll(strings.TrimSpace(c), " ", ""))
}

func distM(a, b [2]float64) float64 {
	const R = 6371000.0
	la1, la2 := a[0]*math.Pi/180, b[0]*math.Pi/180
	dla := la2 - la1
	dlo := (b[1] - a[1]) * math.Pi / 180
	h := math.Sin(dla/2)*math.Sin(dla/2) + math.Cos(la1)*math.Cos(la2)*math.Sin(dlo/2)*math.Sin(dlo/2)
	return 2 * R * math.Asin(math.Min(1, math.Sqrt(h)))
}

// ---------- HTTP ----------

type apiErr struct {
	Error string `json:"error"`
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func fail(w http.ResponseWriter, code int, msg string) { writeJSON(w, code, apiErr{msg}) }

func readJSON(r *http.Request, v any) error {
	dec := json.NewDecoder(http.MaxBytesReader(nil, r.Body, maxBody))
	return dec.Decode(v)
}

func clientIP(r *http.Request) string {
	if xf := r.Header.Get("X-Forwarded-For"); xf != "" {
		return strings.TrimSpace(strings.Split(xf, ",")[0])
	}
	h, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return h
}

type memberView struct {
	ID      string       `json:"id"`
	Nick    string       `json:"nick"`
	Color   string       `json:"color"`
	Sharing bool         `json:"sharing"`
	Pos     *Pos         `json:"pos,omitempty"`
	Trail   [][2]float64 `json:"trail,omitempty"`
	AgoSec  int64        `json:"ago_sec"`
}

type groupView struct {
	Code    string       `json:"code"`
	Name    string       `json:"name"`
	Me      string       `json:"me,omitempty"`
	Token   string       `json:"token,omitempty"`
	Now     int64        `json:"now"`
	Members []memberView `json:"members"`
}

func (s *Store) view(g *Group, me *Member, withTrail bool) groupView {
	now := time.Now().UnixMilli()
	gv := groupView{Code: g.Code, Name: g.Name, Now: now, Members: []memberView{}}
	if me != nil {
		gv.Me = me.ID
	}
	for _, m := range g.Members {
		mv := memberView{ID: m.ID, Nick: m.Nick, Color: m.Color, Sharing: m.Sharing, AgoSec: -1}
		if m.Pos != nil && m.Sharing && now-m.Pos.TS < hideAfter.Milliseconds() {
			p := *m.Pos
			mv.Pos = &p
			mv.AgoSec = (now - m.Pos.TS) / 1000
			if withTrail {
				mv.Trail = append([][2]float64(nil), m.Trail...)
			}
		}
		gv.Members = append(gv.Members, mv)
	}
	return gv
}

func (s *Store) auth(r *http.Request) (*Member, *Group) {
	t := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	if t == "" {
		return nil, nil
	}
	return s.byToken[t], s.tokGrp[t]
}

func (s *Store) addMember(g *Group, nick string) *Member {
	m := &Member{
		ID:       randHex(6),
		Token:    randHex(24),
		Nick:     nick,
		Color:    palette[len(g.Members)%len(palette)],
		Sharing:  true,
		LastSeen: time.Now().UnixMilli(),
	}
	g.Members[m.ID] = m
	s.byToken[m.Token] = m
	s.tokGrp[m.Token] = g
	s.dirty = true
	return m
}

func (s *Store) routes() http.Handler {
	mux := http.NewServeMux()

	// Создать группу: {name, nick} → вид группы с токеном создателя.
	mux.HandleFunc("POST /api/groups", func(w http.ResponseWriter, r *http.Request) {
		var in struct{ Name, Nick string }
		if err := readJSON(r, &in); err != nil {
			fail(w, 400, "неверный запрос")
			return
		}
		name, nick := cleanText(in.Name, 40), cleanText(in.Nick, 24)
		if nick == "" {
			fail(w, 400, "укажите имя")
			return
		}
		if name == "" {
			name = "Группа"
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		ip := clientIP(r)
		if s.ipDay[ip] >= createPerIPDay || len(s.Groups) >= maxGroups {
			fail(w, 429, "слишком много групп, попробуйте позже")
			return
		}
		s.ipDay[ip]++
		code := randCode()
		for s.Groups[code] != nil {
			code = randCode()
		}
		g := &Group{Code: code, Name: name, Created: time.Now().UnixMilli(), Members: map[string]*Member{}}
		s.Groups[code] = g
		m := s.addMember(g, nick)
		v := s.view(g, m, false)
		v.Token = m.Token
		writeJSON(w, 200, v)
	})

	// Вступить в группу по коду: {code, nick}.
	mux.HandleFunc("POST /api/join", func(w http.ResponseWriter, r *http.Request) {
		var in struct{ Code, Nick string }
		if err := readJSON(r, &in); err != nil {
			fail(w, 400, "неверный запрос")
			return
		}
		nick := cleanText(in.Nick, 24)
		if nick == "" {
			fail(w, 400, "укажите имя")
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		g := s.Groups[normCode(in.Code)]
		if g == nil {
			fail(w, 404, "группа не найдена — проверьте код")
			return
		}
		if len(g.Members) >= maxMembers {
			fail(w, 403, "в группе уже 50 участников")
			return
		}
		m := s.addMember(g, nick)
		v := s.view(g, m, false)
		v.Token = m.Token
		writeJSON(w, 200, v)
	})

	// Отправить свою позицию; в ответ — вся группа.
	mux.HandleFunc("POST /api/pos", func(w http.ResponseWriter, r *http.Request) {
		var in struct {
			Lat, Lon, Speed, Heading, Acc float64
			Sharing                       *bool
			Trail                         bool
		}
		if err := readJSON(r, &in); err != nil {
			fail(w, 400, "неверный запрос")
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		m, g := s.auth(r)
		if m == nil {
			fail(w, 401, "вы не в группе")
			return
		}
		now := time.Now().UnixMilli()
		m.LastSeen = now
		if in.Sharing != nil {
			m.Sharing = *in.Sharing
		}
		if m.Sharing && math.Abs(in.Lat) <= 90 && math.Abs(in.Lon) <= 180 && !(in.Lat == 0 && in.Lon == 0) {
			m.Pos = &Pos{Lat: in.Lat, Lon: in.Lon, Speed: in.Speed, Heading: in.Heading, Acc: in.Acc, TS: now}
			pt := [2]float64{math.Round(in.Lat*1e6) / 1e6, math.Round(in.Lon*1e6) / 1e6}
			if n := len(m.Trail); n == 0 || distM(m.Trail[n-1], pt) >= trailMinStepM {
				m.Trail = append(m.Trail, pt)
				if len(m.Trail) > trailLen {
					m.Trail = m.Trail[len(m.Trail)-trailLen:]
				}
			}
		}
		s.dirty = true
		writeJSON(w, 200, s.view(g, m, in.Trail))
	})

	// Посмотреть группу участником (без отправки позиции).
	mux.HandleFunc("GET /api/me", func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		defer s.mu.Unlock()
		m, g := s.auth(r)
		if m == nil {
			fail(w, 401, "вы не в группе")
			return
		}
		m.LastSeen = time.Now().UnixMilli()
		writeJSON(w, 200, s.view(g, m, r.URL.Query().Get("trail") == "1"))
	})

	// Сменить имя.
	mux.HandleFunc("POST /api/nick", func(w http.ResponseWriter, r *http.Request) {
		var in struct{ Nick string }
		if err := readJSON(r, &in); err != nil || cleanText(in.Nick, 24) == "" {
			fail(w, 400, "укажите имя")
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		m, g := s.auth(r)
		if m == nil {
			fail(w, 401, "вы не в группе")
			return
		}
		m.Nick = cleanText(in.Nick, 24)
		s.dirty = true
		writeJSON(w, 200, s.view(g, m, false))
	})

	// Выйти из группы.
	mux.HandleFunc("POST /api/leave", func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		defer s.mu.Unlock()
		m, g := s.auth(r)
		if m == nil {
			writeJSON(w, 200, map[string]bool{"ok": true})
			return
		}
		delete(g.Members, m.ID)
		delete(s.byToken, m.Token)
		delete(s.tokGrp, m.Token)
		s.dirty = true
		writeJSON(w, 200, map[string]bool{"ok": true})
	})

	// Только просмотр по коду — для веб-карты на компьютере.
	mux.HandleFunc("GET /api/view/{code}", func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		defer s.mu.Unlock()
		g := s.Groups[normCode(r.PathValue("code"))]
		if g == nil {
			fail(w, 404, "группа не найдена — проверьте код")
			return
		}
		writeJSON(w, 200, s.view(g, nil, true))
	})

	mux.HandleFunc("GET /api/health", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, 200, map[string]any{"ok": true, "app": "navigator-server"})
	})

	sub, _ := fs.Sub(webFS, "web")
	mux.Handle("GET /", http.FileServerFS(sub))

	return withCommon(mux)
}

func withCommon(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type")
		w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
		if r.Method == http.MethodOptions {
			w.WriteHeader(204)
			return
		}
		h.ServeHTTP(w, r)
	})
}

func main() {
	addr := flag.String("addr", "127.0.0.1:8080", "адрес HTTP-сервера")
	data := flag.String("data", "./navigator-data", "папка для данных")
	flag.Parse()

	if err := os.MkdirAll(*data, 0o700); err != nil {
		log.Fatal(err)
	}
	st := newStore(filepath.Join(*data, "state.json"))
	go func() {
		t := time.NewTicker(saveEvery)
		for range t.C {
			st.cleanup()
			st.save()
		}
	}()

	srv := &http.Server{
		Addr:              *addr,
		Handler:           st.routes(),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       20 * time.Second,
		WriteTimeout:      20 * time.Second,
	}
	log.Printf("Навигатор-сервер: http://%s, данные в %s", *addr, *data)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
}
