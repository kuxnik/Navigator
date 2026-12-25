// Сервер группы «Навигатора»: участники делятся позицией внутри группы по коду.
// Только стандартная библиотека Go. HTTPS снаружи даёт Caddy (см. install.sh).
package main

import (
	"crypto/rand"
	"crypto/subtle"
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
	"sort"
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
	chatKeep       = 300 // сообщений чата в группе
	chatSend       = 100 // сколько отдаём за раз
	chatMaxLen     = 500
	maxBans        = 200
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
	Dev      string       `json:"dev,omitempty"`    // постоянный id установки приложения — для бана
	Joined   int64        `json:"joined,omitempty"` // когда вступил
	LastChat int64        `json:"last_chat,omitempty"`
}

// Ban — заблокированное устройство: по нему нельзя снова вступить в группу.
type Ban struct {
	Dev  string `json:"dev"`
	Nick string `json:"nick"`
	TS   int64  `json:"ts"`
}

// Msg — сообщение чата группы.
type Msg struct {
	ID    int64  `json:"id"`
	From  string `json:"from"`
	Nick  string `json:"nick"`
	Color string `json:"color"`
	Text  string `json:"text"`
	TS    int64  `json:"ts"`
}

type Group struct {
	Code    string             `json:"code"`
	Name    string             `json:"name"`
	Created int64              `json:"created"`
	Members map[string]*Member `json:"members"`
	Admin   string             `json:"admin,omitempty"` // id участника-администратора (создатель или кому передали)
	Banned  []Ban              `json:"banned,omitempty"`
	Chat    []Msg              `json:"chat,omitempty"`
	ChatSeq int64              `json:"chat_seq,omitempty"`
	ChatDel []int64            `json:"chat_del,omitempty"` // недавно удалённые сообщения — чтобы убрать их у всех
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
	suKey   string            // ключ администратора всего сервера
	gone    map[string]string // токен → почему его больше нет (удалён, бан, группа удалена)
}

func newStore(path string) *Store {
	s := &Store{Groups: map[string]*Group{}, path: path, ipDay: map[string]int{}, ipReset: time.Now(), gone: map[string]string{}}
	if b, err := os.ReadFile(path); err == nil {
		if err := json.Unmarshal(b, s); err != nil {
			log.Printf("не удалось прочитать %s: %v", path, err)
		}
	}
	if s.Groups == nil {
		s.Groups = map[string]*Group{}
	}
	for _, g := range s.Groups {
		if g.Members == nil {
			g.Members = map[string]*Member{}
		}
		if g.Members[g.Admin] == nil {
			s.pickAdmin(g)
		}
	}
	s.reindex()
	return s
}

// pickAdmin — если администратора нет (старые группы, админ вышел), им становится
// тот, кто раньше всех вступил.
func (s *Store) pickAdmin(g *Group) {
	g.Admin = ""
	var best *Member
	for _, m := range g.Members {
		if best == nil || m.Joined < best.Joined || (m.Joined == best.Joined && m.ID < best.ID) {
			best = m
		}
	}
	if best != nil {
		g.Admin = best.ID
	}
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
		if g.Members[g.Admin] == nil && len(g.Members) > 0 {
			s.pickAdmin(g)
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

// cleanChat — текст сообщения: переводы строк оставляем, прочие управляющие символы убираем.
func cleanChat(t string) string {
	t = strings.TrimSpace(strings.Map(func(r rune) rune {
		if r == '\n' {
			return r
		}
		if r < 32 {
			return -1
		}
		return r
	}, t))
	if r := []rune(t); len(r) > chatMaxLen {
		t = string(r[:chatMaxLen])
	}
	return t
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
	Code     string       `json:"code"`
	Name     string       `json:"name"`
	Me       string       `json:"me,omitempty"`
	Token    string       `json:"token,omitempty"`
	Now      int64        `json:"now"`
	Admin    string       `json:"admin"`
	CanMod   bool         `json:"can_moderate"`
	Members  []memberView `json:"members"`
	Banned   []Ban        `json:"banned,omitempty"`
	Chat     []Msg        `json:"chat,omitempty"`
	ChatLast int64        `json:"chat_last"`
	ChatDel  []int64      `json:"chat_del,omitempty"`
}

// opts — что положить в ответ.
type opts struct {
	trail     bool
	chatAfter int64 // -1 — чат не нужен
	mod       bool  // запрос от администратора группы или сервера
}

func (s *Store) view(g *Group, me *Member, o opts) groupView {
	now := time.Now().UnixMilli()
	gv := groupView{Code: g.Code, Name: g.Name, Now: now, Admin: g.Admin, CanMod: o.mod, Members: []memberView{}, ChatLast: g.ChatSeq}
	if me != nil {
		gv.Me = me.ID
	}
	if o.mod {
		gv.Banned = append([]Ban{}, g.Banned...)
		for i := range gv.Banned {
			gv.Banned[i].Dev = shortDev(gv.Banned[i].Dev)
		}
	}
	if o.chatAfter >= 0 {
		for _, c := range g.Chat {
			if c.ID > o.chatAfter {
				gv.Chat = append(gv.Chat, c)
			}
		}
		if len(gv.Chat) > chatSend {
			gv.Chat = gv.Chat[len(gv.Chat)-chatSend:]
		}
		gv.ChatDel = g.ChatDel
	}
	withTrail := o.trail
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

func token(r *http.Request) string {
	return strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
}

func (s *Store) auth(r *http.Request) (*Member, *Group) {
	t := token(r)
	if t == "" {
		return nil, nil
	}
	return s.byToken[t], s.tokGrp[t]
}

// noAuth — ответ, когда токен не найден: объясняем, если участника удалили.
func (s *Store) noAuth(w http.ResponseWriter, r *http.Request) {
	if why, ok := s.gone[token(r)]; ok {
		fail(w, 410, why)
		return
	}
	fail(w, 401, "вы не в группе")
}

// isSU — запрос от администратора всего сервера (заголовок X-Admin-Key).
func (s *Store) isSU(r *http.Request) bool {
	k := r.Header.Get("X-Admin-Key")
	return s.suKey != "" && k != "" && subtle.ConstantTimeCompare([]byte(k), []byte(s.suKey)) == 1
}

func (s *Store) canMod(r *http.Request, m *Member, g *Group) bool {
	return s.isSU(r) || (m != nil && g != nil && g.Admin == m.ID)
}

func shortDev(d string) string {
	if len(d) > 6 {
		return d[:6]
	}
	return d
}

func (g *Group) banned(dev string) bool {
	if dev == "" {
		return false
	}
	for _, b := range g.Banned {
		if b.Dev == dev {
			return true
		}
	}
	return false
}

func (s *Store) removeMember(g *Group, m *Member, why string) {
	delete(g.Members, m.ID)
	delete(s.byToken, m.Token)
	delete(s.tokGrp, m.Token)
	if why != "" {
		s.gone[m.Token] = why
	}
	if g.Admin == m.ID {
		s.pickAdmin(g)
	}
	s.dirty = true
}

func (s *Store) deleteGroup(g *Group) {
	for _, m := range g.Members {
		delete(s.byToken, m.Token)
		delete(s.tokGrp, m.Token)
		s.gone[m.Token] = "группа «" + g.Name + "» удалена"
	}
	delete(s.Groups, g.Code)
	s.dirty = true
}

func chatAfterParam(v string) int64 {
	if v == "" {
		return -1
	}
	var n int64
	for _, c := range v {
		if c < '0' || c > '9' {
			return -1
		}
		n = n*10 + int64(c-'0')
	}
	return n
}

func (s *Store) addMember(g *Group, nick, dev string) *Member {
	now := time.Now().UnixMilli()
	m := &Member{
		ID:       randHex(6),
		Token:    randHex(24),
		Nick:     nick,
		Color:    palette[len(g.Members)%len(palette)],
		Sharing:  true,
		LastSeen: now,
		Dev:      cleanText(dev, 64),
		Joined:   now,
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
		var in struct{ Name, Nick, Dev string }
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
		m := s.addMember(g, nick, in.Dev)
		g.Admin = m.ID
		v := s.view(g, m, opts{chatAfter: 0, mod: true})
		v.Token = m.Token
		writeJSON(w, 200, v)
	})

	// Вступить в группу по коду: {code, nick}.
	mux.HandleFunc("POST /api/join", func(w http.ResponseWriter, r *http.Request) {
		var in struct{ Code, Nick, Dev string }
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
		if g.banned(in.Dev) {
			fail(w, 403, "вас заблокировали в этой группе")
			return
		}
		if len(g.Members) >= maxMembers {
			fail(w, 403, "в группе уже 50 участников")
			return
		}
		m := s.addMember(g, nick, in.Dev)
		if g.Members[g.Admin] == nil {
			g.Admin = m.ID
		}
		v := s.view(g, m, opts{chatAfter: 0, mod: s.canMod(r, m, g)})
		v.Token = m.Token
		writeJSON(w, 200, v)
	})

	// Отправить свою позицию; в ответ — вся группа.
	mux.HandleFunc("POST /api/pos", func(w http.ResponseWriter, r *http.Request) {
		var in struct {
			Lat, Lon, Speed, Heading, Acc float64
			Sharing                       *bool
			Trail                         bool
			ChatAfter                     *int64 `json:"chat_after"`
		}
		if err := readJSON(r, &in); err != nil {
			fail(w, 400, "неверный запрос")
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		m, g := s.auth(r)
		if m == nil {
			s.noAuth(w, r)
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
		ca := int64(-1)
		if in.ChatAfter != nil {
			ca = *in.ChatAfter
		}
		writeJSON(w, 200, s.view(g, m, opts{trail: in.Trail, chatAfter: ca, mod: s.canMod(r, m, g)}))
	})

	// Посмотреть группу участником (без отправки позиции).
	mux.HandleFunc("GET /api/me", func(w http.ResponseWriter, r *http.Request) {
		s.mu.Lock()
		defer s.mu.Unlock()
		m, g := s.auth(r)
		if m == nil {
			s.noAuth(w, r)
			return
		}
		m.LastSeen = time.Now().UnixMilli()
		q := r.URL.Query()
		writeJSON(w, 200, s.view(g, m, opts{trail: q.Get("trail") == "1", chatAfter: chatAfterParam(q.Get("chat_after")), mod: s.canMod(r, m, g)}))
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
			s.noAuth(w, r)
			return
		}
		m.Nick = cleanText(in.Nick, 24)
		s.dirty = true
		writeJSON(w, 200, s.view(g, m, opts{chatAfter: -1, mod: s.canMod(r, m, g)}))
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
		s.removeMember(g, m, "")
		writeJSON(w, 200, map[string]bool{"ok": true})
	})

	// Чат: написать сообщение {text, after} → группа с новыми сообщениями после after.
	mux.HandleFunc("POST /api/chat", func(w http.ResponseWriter, r *http.Request) {
		var in struct {
			Text  string
			After int64
		}
		if err := readJSON(r, &in); err != nil {
			fail(w, 400, "неверный запрос")
			return
		}
		text := cleanChat(in.Text)
		if text == "" {
			fail(w, 400, "пустое сообщение")
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		m, g := s.auth(r)
		if m == nil {
			s.noAuth(w, r)
			return
		}
		now := time.Now().UnixMilli()
		if now-m.LastChat < 1000 {
			fail(w, 429, "не так быстро")
			return
		}
		m.LastChat, m.LastSeen = now, now
		g.ChatSeq++
		g.Chat = append(g.Chat, Msg{ID: g.ChatSeq, From: m.ID, Nick: m.Nick, Color: m.Color, Text: text, TS: now})
		if len(g.Chat) > chatKeep {
			g.Chat = g.Chat[len(g.Chat)-chatKeep:]
		}
		s.dirty = true
		writeJSON(w, 200, s.view(g, m, opts{chatAfter: in.After, mod: s.canMod(r, m, g)}))
	})

	// Модерация. Делает администратор группы (Bearer) или администратор сервера (X-Admin-Key + code).
	// Действия: kick, ban, unban, admin (передать права), rename, delete_group, chat_delete.
	mux.HandleFunc("POST /api/mod/{action}", func(w http.ResponseWriter, r *http.Request) {
		var in struct {
			Code, ID, Dev, Name string
			Msg                 int64
		}
		if err := readJSON(r, &in); err != nil {
			fail(w, 400, "неверный запрос")
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		su := s.isSU(r)
		me, g := s.auth(r)
		if su && in.Code != "" {
			g = s.Groups[normCode(in.Code)]
		}
		if g == nil {
			if me == nil && !su {
				s.noAuth(w, r)
			} else {
				fail(w, 404, "группа не найдена")
			}
			return
		}
		action := r.PathValue("action")
		isAdmin := su || (me != nil && g.Admin == me.ID)
		// Своё сообщение можно удалить и без прав.
		if action == "chat_delete" && !isAdmin {
			own := false
			for _, c := range g.Chat {
				if c.ID == in.Msg && me != nil && c.From == me.ID {
					own = true
				}
			}
			if !own {
				fail(w, 403, "удалять чужие сообщения может только администратор")
				return
			}
		} else if !isAdmin {
			fail(w, 403, "это может только администратор группы")
			return
		}
		target := g.Members[in.ID]
		needTarget := action == "kick" || action == "ban" || action == "admin"
		if needTarget && target == nil {
			fail(w, 404, "участник не найден")
			return
		}
		if needTarget && action != "admin" && me != nil && target.ID == me.ID && !su {
			fail(w, 400, "себя удалить нельзя — передайте права или выйдите из группы")
			return
		}
		switch action {
		case "kick":
			s.removeMember(g, target, "вас удалили из группы «"+g.Name+"»")
		case "ban":
			if target.Dev != "" && !g.banned(target.Dev) {
				g.Banned = append(g.Banned, Ban{Dev: target.Dev, Nick: target.Nick, TS: time.Now().UnixMilli()})
				if len(g.Banned) > maxBans {
					g.Banned = g.Banned[len(g.Banned)-maxBans:]
				}
			}
			s.removeMember(g, target, "вас заблокировали в группе «"+g.Name+"»")
		case "unban":
			out := g.Banned[:0]
			for _, b := range g.Banned {
				if !strings.HasPrefix(b.Dev, in.Dev) || in.Dev == "" {
					out = append(out, b)
				}
			}
			g.Banned = out
		case "admin":
			g.Admin = target.ID
		case "rename":
			name := cleanText(in.Name, 40)
			if name == "" {
				fail(w, 400, "укажите название")
				return
			}
			g.Name = name
		case "delete_group":
			s.deleteGroup(g)
			writeJSON(w, 200, map[string]bool{"ok": true})
			return
		case "chat_delete":
			out := g.Chat[:0]
			for _, c := range g.Chat {
				if c.ID != in.Msg {
					out = append(out, c)
				}
			}
			g.Chat = out
			g.ChatDel = append(g.ChatDel, in.Msg)
			if len(g.ChatDel) > 100 {
				g.ChatDel = g.ChatDel[len(g.ChatDel)-100:]
			}
		default:
			fail(w, 400, "неизвестное действие")
			return
		}
		s.dirty = true
		var mm *Member
		if me != nil && s.tokGrp[me.Token] == g {
			mm = me
		}
		writeJSON(w, 200, s.view(g, mm, opts{chatAfter: -1, mod: su || (mm != nil && g.Admin == mm.ID)}))
	})

	// ---- Администратор сервера ----
	mux.HandleFunc("GET /api/su/groups", func(w http.ResponseWriter, r *http.Request) {
		if !s.isSU(r) {
			fail(w, 403, "неверный ключ администратора")
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		type row struct {
			Code     string `json:"code"`
			Name     string `json:"name"`
			Created  int64  `json:"created"`
			Members  int    `json:"members"`
			Online   int    `json:"online"`
			LastSeen int64  `json:"last_seen"`
			Admin    string `json:"admin"`
			Chat     int    `json:"chat"`
			Banned   int    `json:"banned"`
		}
		now := time.Now().UnixMilli()
		out := []row{}
		for _, g := range s.Groups {
			rw := row{Code: g.Code, Name: g.Name, Created: g.Created, Members: len(g.Members), Chat: len(g.Chat), Banned: len(g.Banned)}
			for _, m := range g.Members {
				if m.LastSeen > rw.LastSeen {
					rw.LastSeen = m.LastSeen
				}
				if now-m.LastSeen < 5*60*1000 {
					rw.Online++
				}
			}
			if a := g.Members[g.Admin]; a != nil {
				rw.Admin = a.Nick
			}
			out = append(out, rw)
		}
		sort.Slice(out, func(i, j int) bool { return out[i].LastSeen > out[j].LastSeen })
		writeJSON(w, 200, map[string]any{"groups": out, "now": now})
	})

	mux.HandleFunc("GET /api/su/group/{code}", func(w http.ResponseWriter, r *http.Request) {
		if !s.isSU(r) {
			fail(w, 403, "неверный ключ администратора")
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		g := s.Groups[normCode(r.PathValue("code"))]
		if g == nil {
			fail(w, 404, "группа не найдена")
			return
		}
		writeJSON(w, 200, s.view(g, nil, opts{chatAfter: 0, mod: true}))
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
		writeJSON(w, 200, s.view(g, nil, opts{trail: true, chatAfter: chatAfterParam(r.URL.Query().Get("chat_after"))}))
	})

	mux.HandleFunc("GET /api/health", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, 200, map[string]any{"ok": true, "app": "navigator-server", "version": 2})
	})

	sub, _ := fs.Sub(webFS, "web")
	mux.Handle("GET /", http.FileServerFS(sub))

	return withCommon(mux)
}

func withCommon(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, X-Admin-Key")
		w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
		if r.Method == http.MethodOptions {
			w.WriteHeader(204)
			return
		}
		h.ServeHTTP(w, r)
	})
}

// loadAdminKey — ключ из флага или из файла; если файла нет — создаём новый.
func loadAdminKey(flagKey, path string) string {
	if k := strings.TrimSpace(flagKey); k != "" {
		return k
	}
	if b, err := os.ReadFile(path); err == nil {
		if k := strings.TrimSpace(string(b)); k != "" {
			return k
		}
	}
	k := randHex(12)
	if err := os.WriteFile(path, []byte(k+"\n"), 0o600); err != nil {
		log.Printf("не удалось сохранить ключ администратора: %v", err)
	}
	log.Printf("Создан ключ администратора сервера: %s (файл %s)", k, path)
	return k
}

func main() {
	addr := flag.String("addr", "127.0.0.1:8080", "адрес HTTP-сервера")
	data := flag.String("data", "./navigator-data", "папка для данных")
	adminKey := flag.String("admin-key", "", "ключ администратора сервера (по умолчанию — из файла admin.key в папке данных)")
	flag.Parse()

	if err := os.MkdirAll(*data, 0o700); err != nil {
		log.Fatal(err)
	}
	st := newStore(filepath.Join(*data, "state.json"))
	st.suKey = loadAdminKey(*adminKey, filepath.Join(*data, "admin.key"))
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
