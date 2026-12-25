import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

class GroupMember {
  GroupMember({
    required this.id,
    required this.nick,
    required this.color,
    required this.sharing,
    this.lat,
    this.lon,
    this.speed = 0,
    this.heading = -1,
    this.acc = 0,
    this.agoSec = -1,
    this.trail = const [],
    required this.fetchedAt,
  });

  final String id;
  final String nick;
  final int color;
  final bool sharing;
  final double? lat;
  final double? lon;
  final double speed; // м/с
  final double heading; // -1 — нет
  final double acc;
  final int agoSec; // на момент ответа сервера, -1 — позиции нет
  final List<LatLng> trail;
  final DateTime fetchedAt;

  LatLng? get pos => (lat == null || lon == null) ? null : LatLng(lat!, lon!);

  /// Сколько секунд назад участник присылал позицию — с учётом времени с последнего обновления.
  int get ageSec => agoSec < 0 ? -1 : agoSec + DateTime.now().difference(fetchedAt).inSeconds;

  bool get stale => ageSec < 0 || ageSec > 120;

  static int _parseColor(String? hex) {
    final h = (hex ?? '').replaceAll('#', '');
    return h.length == 6 ? (0xFF000000 | (int.tryParse(h, radix: 16) ?? 0x4DA3FF)) : 0xFF4DA3FF;
  }

  static GroupMember fromJson(Map<String, dynamic> j, DateTime now) {
    final p = j['pos'] as Map<String, dynamic>?;
    final tr = (j['trail'] as List?) ?? const [];
    return GroupMember(
      id: j['id'] as String,
      nick: j['nick'] as String? ?? '?',
      color: _parseColor(j['color'] as String?),
      sharing: j['sharing'] as bool? ?? false,
      lat: (p?['lat'] as num?)?.toDouble(),
      lon: (p?['lon'] as num?)?.toDouble(),
      speed: (p?['speed'] as num?)?.toDouble() ?? 0,
      heading: (p?['heading'] as num?)?.toDouble() ?? -1,
      acc: (p?['acc'] as num?)?.toDouble() ?? 0,
      agoSec: (j['ago_sec'] as num?)?.toInt() ?? -1,
      trail: [
        for (final t in tr)
          if (t is List && t.length >= 2) LatLng((t[0] as num).toDouble(), (t[1] as num).toDouble()),
      ],
      fetchedAt: now,
    );
  }
}

/// Сообщение чата группы.
class ChatMsg {
  ChatMsg({required this.id, required this.from, required this.nick, required this.color, required this.text, required this.time});

  final int id;
  final String from;
  final String nick;
  final int color;
  final String text;
  final DateTime time;

  static ChatMsg fromJson(Map<String, dynamic> j) => ChatMsg(
        id: (j['id'] as num).toInt(),
        from: j['from'] as String? ?? '',
        nick: j['nick'] as String? ?? '?',
        color: GroupMember._parseColor(j['color'] as String?),
        text: j['text'] as String? ?? '',
        time: DateTime.fromMillisecondsSinceEpoch((j['ts'] as num?)?.toInt() ?? 0),
      );
}

/// Заблокированный в группе (для администратора).
class BannedEntry {
  BannedEntry(this.dev, this.nick, this.time);
  final String dev;
  final String nick;
  final DateTime time;
}

class GroupException implements Exception {
  GroupException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Сервер группы клуба — подставляется по умолчанию, можно поменять в приложении.
const String kDefaultGroupServer = 'https://185-171-80-179.sslip.io';

/// Группа: участники видят друг друга на карте через свой сервер.
class GroupService extends ChangeNotifier {
  File? _file;

  String server = '';
  String nick = '';
  String? token;
  String? code;
  String? groupName;
  String? meId;
  bool sharing = true;

  /// Постоянный id этой установки приложения — по нему работает бан.
  String device = '';

  /// Ключ администратора сервера (вводит владелец сервера) — даёт права во всех группах.
  String adminKey = '';

  List<GroupMember> members = [];
  String? error;
  DateTime? lastSync;
  bool busy = false;

  // Администрирование
  String? adminId;
  bool canModerate = false;
  List<BannedEntry> banned = [];

  /// Почему нас отключили от группы (удалили, бан, группа удалена) — показать один раз.
  String? kickedReason;

  // Чат
  List<ChatMsg> chat = [];
  int chatLast = 0;
  int lastRead = 0;
  bool chatOpen = false;

  /// Последнее пришедшее чужое сообщение — экран карты показывает его всплывашкой.
  final ValueNotifier<ChatMsg?> incoming = ValueNotifier<ChatMsg?>(null);

  DateTime _lastSent = DateTime(2000);
  DateTime _lastTrail = DateTime(2000);
  bool _sending = false;
  bool _foreground = true;
  Timer? _timer;
  final http.Client _client = http.Client();

  bool get inGroup => token != null && code != null && server.isNotEmpty;
  bool get isAdmin => meId != null && adminId == meId;
  int get unread => chatOpen ? 0 : chat.where((m) => m.id > lastRead && m.from != meId).length;
  bool get sharingActive => inGroup && sharing;

  /// Ссылка на карту группы для компьютера.
  String? get webLink => inGroup ? '$server/?g=$code' : null;

  List<GroupMember> get others => members.where((m) => m.id != meId).toList();

  GroupMember? member(String id) {
    for (final m in members) {
      if (m.id == id) return m;
    }
    return null;
  }

  static String normalizeServer(String s) {
    var t = s.trim();
    if (t.isEmpty) return '';
    if (!t.startsWith('http://') && !t.startsWith('https://')) t = 'https://$t';
    while (t.endsWith('/')) {
      t = t.substring(0, t.length - 1);
    }
    return t;
  }

  Future<void> load(File f) async {
    _file = f;
    try {
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        server = j['server'] as String? ?? '';
        nick = j['nick'] as String? ?? '';
        token = j['token'] as String?;
        code = j['code'] as String?;
        groupName = j['name'] as String?;
        meId = j['me'] as String?;
        sharing = j['sharing'] as bool? ?? true;
        device = j['device'] as String? ?? '';
        adminKey = j['admin_key'] as String? ?? '';
        lastRead = (j['last_read'] as num?)?.toInt() ?? 0;
      }
    } catch (_) {}
    if (device.isEmpty) {
      final r = math.Random.secure();
      device = List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
      unawaited(_save());
    }
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _tick());
    if (inGroup) unawaited(refresh());
    notifyListeners();
  }

  Future<void> _save() async {
    final f = _file;
    if (f == null) return;
    try {
      await f.writeAsString(jsonEncode({
        'server': server,
        'nick': nick,
        'token': token,
        'code': code,
        'name': groupName,
        'me': meId,
        'sharing': sharing,
        'device': device,
        'admin_key': adminKey,
        'last_read': lastRead,
      }));
    } catch (_) {}
  }

  @override
  void dispose() {
    _timer?.cancel();
    _client.close();
    super.dispose();
  }

  Future<Map<String, dynamic>> _call(String method, String path, {Map<String, dynamic>? body, String? srv}) async {
    final base = srv ?? server;
    final uri = Uri.parse('$base$path');
    final headers = <String, String>{
      'Content-Type': 'application/json',
      if (token != null && srv == null) 'Authorization': 'Bearer $token',
      if (adminKey.isNotEmpty) 'X-Admin-Key': adminKey,
    };
    http.Response r;
    try {
      r = method == 'GET'
          ? await _client.get(uri, headers: headers).timeout(const Duration(seconds: 12))
          : await _client
              .post(uri, headers: headers, body: jsonEncode(body ?? const {}))
              .timeout(const Duration(seconds: 12));
    } on TimeoutException {
      throw GroupException('сервер не отвечает');
    } on SocketException {
      throw GroupException('нет связи с сервером');
    } on HandshakeException {
      throw GroupException('ошибка HTTPS — проверьте адрес сервера');
    } catch (e) {
      throw GroupException('ошибка связи: $e');
    }
    Map<String, dynamic> j;
    try {
      j = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
    } catch (_) {
      throw GroupException('по этому адресу не сервер навигатора (код ${r.statusCode})');
    }
    if ((r.statusCode == 401 || r.statusCode == 410) && srv == null) {
      // Нас удалили из группы, заблокировали, группу удалили или сервер сбросили.
      final why = j['error']?.toString() ?? 'вы больше не в группе';
      _forget();
      kickedReason = why;
      notifyListeners();
      throw GroupException(why);
    }
    if (r.statusCode >= 400) throw GroupException(j['error']?.toString() ?? 'ошибка ${r.statusCode}');
    return j;
  }

  void _apply(Map<String, dynamic> j) {
    final now = DateTime.now();
    code = j['code'] as String? ?? code;
    groupName = j['name'] as String? ?? groupName;
    meId = j['me'] as String? ?? meId;
    if (j['token'] is String) token = j['token'] as String;
    if (j.containsKey('admin')) adminId = j['admin'] as String?;
    canModerate = j['can_moderate'] as bool? ?? false;
    banned = [
      for (final b in (j['banned'] as List? ?? const []))
        if (b is Map)
          BannedEntry(b['dev'] as String? ?? '', b['nick'] as String? ?? '?',
              DateTime.fromMillisecondsSinceEpoch((b['ts'] as num?)?.toInt() ?? 0)),
    ];
    final old = {for (final m in members) m.id: m};
    members = [
      for (final m in (j['members'] as List? ?? const []))
        _keepTrail(GroupMember.fromJson(Map<String, dynamic>.from(m as Map), now), old),
    ];
    _applyChat(j);
    lastSync = now;
    error = null;
  }

  /// Хвост запрашиваем редко (раз в минуту) — в промежутках дорисовываем его сами.
  GroupMember _keepTrail(GroupMember m, Map<String, GroupMember> old) {
    if (m.trail.isNotEmpty) return m;
    final prev = old[m.id];
    if (prev == null || prev.trail.isEmpty) return m;
    final tr = List.of(prev.trail);
    final p = m.pos;
    if (p != null && const Distance().as(LengthUnit.Meter, tr.last, p) >= 15) {
      tr.add(p);
      if (tr.length > 300) tr.removeRange(0, tr.length - 300);
    }
    return GroupMember(
      id: m.id,
      nick: m.nick,
      color: m.color,
      sharing: m.sharing,
      lat: m.lat,
      lon: m.lon,
      speed: m.speed,
      heading: m.heading,
      acc: m.acc,
      agoSec: m.agoSec,
      trail: tr,
      fetchedAt: m.fetchedAt,
    );
  }

  void _applyChat(Map<String, dynamic> j) {
    final del = {for (final d in (j['chat_del'] as List? ?? const [])) (d as num).toInt()};
    final add = [
      for (final c in (j['chat'] as List? ?? const []))
        if (c is Map) ChatMsg.fromJson(Map<String, dynamic>.from(c)),
    ];
    final firstLoad = chatLast == 0 && chat.isEmpty;
    final known = {for (final c in chat) c.id};
    ChatMsg? newest;
    for (final c in add) {
      if (known.contains(c.id)) continue;
      chat.add(c);
      if (!firstLoad && c.from != meId && c.id > lastRead) newest = c;
    }
    if (del.isNotEmpty) chat.removeWhere((c) => del.contains(c.id));
    chat.sort((a, b) => a.id.compareTo(b.id));
    if (chat.length > 300) chat.removeRange(0, chat.length - 300);
    final last = (j['chat_last'] as num?)?.toInt();
    if (last != null && last > chatLast) chatLast = last;
    if (chatOpen) markRead();
    if (newest != null && !chatOpen) incoming.value = newest;
  }

  void markRead() {
    final top = chat.isEmpty ? chatLast : math.max(chatLast, chat.last.id);
    if (top != lastRead) {
      lastRead = top;
      _save();
    }
  }

  void _forget() {
    token = null;
    code = null;
    groupName = null;
    meId = null;
    adminId = null;
    canModerate = false;
    banned = [];
    members = [];
    chat = [];
    chatLast = 0;
    lastRead = 0;
    _save();
  }

  /// Приложение на экране или свёрнуто: в фоне не опрашиваем группу (бережём батарею),
  /// только отправляем свою позицию, если включена передача.
  void setForeground(bool v) {
    if (_foreground == v) return;
    _foreground = v;
    if (v && inGroup) unawaited(refresh());
  }

  Future<void> create(String srv, String name, String nickName) async {
    final s = normalizeServer(srv);
    busy = true;
    notifyListeners();
    try {
      final j = await _call('POST', '/api/groups', body: {'name': name, 'nick': nickName, 'dev': device}, srv: s);
      _forget();
      kickedReason = null;
      server = s;
      nick = nickName;
      sharing = true;
      _apply(j);
      markRead();
      await _save();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> join(String srv, String groupCode, String nickName) async {
    final s = normalizeServer(srv);
    busy = true;
    notifyListeners();
    try {
      final j = await _call('POST', '/api/join', body: {'code': groupCode, 'nick': nickName, 'dev': device}, srv: s);
      _forget();
      kickedReason = null;
      server = s;
      nick = nickName;
      sharing = true;
      _apply(j);
      markRead();
      await _save();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> leave() async {
    try {
      if (inGroup) await _call('POST', '/api/leave');
    } catch (_) {}
    _forget();
    notifyListeners();
  }

  Future<void> rename(String newNick) async {
    final j = await _call('POST', '/api/nick', body: {'nick': newNick});
    nick = newNick;
    _apply(j);
    await _save();
    notifyListeners();
  }

  Future<void> setSharing(bool v) async {
    sharing = v;
    await _save();
    notifyListeners();
    if (!inGroup) return;
    try {
      _apply(await _call('POST', '/api/pos', body: {'sharing': v, 'lat': 0, 'lon': 0}));
    } catch (e) {
      error = '$e';
    }
    notifyListeners();
  }

  bool get _wantTrail => DateTime.now().difference(_lastTrail).inSeconds >= 60;

  Future<void> refresh() async {
    if (!inGroup) return;
    try {
      final tr = _wantTrail;
      _apply(await _call('GET', '/api/me?chat_after=$chatLast${tr ? '&trail=1' : ''}'));
      if (tr) _lastTrail = DateTime.now();
    } catch (e) {
      error = '$e';
    }
    notifyListeners();
  }

  // ---------- Чат ----------

  Future<void> sendChat(String text) async {
    final t = text.trim();
    if (t.isEmpty || !inGroup) return;
    _apply(await _call('POST', '/api/chat', body: {'text': t, 'after': chatLast}));
    markRead();
    notifyListeners();
  }

  // ---------- Модерация (администратор группы или сервера) ----------

  Future<void> _mod(String action, Map<String, dynamic> body) async {
    final j = await _call('POST', '/api/mod/$action', body: {'code': code, ...body});
    if (j['members'] is List) {
      _apply(j);
    }
    notifyListeners();
  }

  Future<void> deleteMessage(int id) => _mod('chat_delete', {'msg': id}).then((_) {
        chat.removeWhere((c) => c.id == id);
        notifyListeners();
      });

  Future<void> kick(String id) => _mod('kick', {'id': id});
  Future<void> ban(String id) => _mod('ban', {'id': id});
  Future<void> unban(String dev) => _mod('unban', {'dev': dev});
  Future<void> makeAdmin(String id) => _mod('admin', {'id': id});
  Future<void> renameGroup(String name) => _mod('rename', {'name': name});

  Future<void> deleteGroup() async {
    await _call('POST', '/api/mod/delete_group', body: {'code': code});
    _forget();
    notifyListeners();
  }

  Future<void> setAdminKey(String k) async {
    adminKey = k.trim();
    await _save();
    await refresh();
  }

  /// Новая позиция с GPS: отправляем не чаще раза в 5 с на ходу и раз в 20 с на месте.
  Future<void> onPosition(double lat, double lon, double speed, double heading, double acc) async {
    if (!sharingActive || _sending) return;
    final since = DateTime.now().difference(_lastSent);
    // В фоне на месте — раз в минуту: экран погашен, частые запросы зря тратят батарею.
    final need = speed > 1
        ? const Duration(seconds: 5)
        : (_foreground ? const Duration(seconds: 20) : const Duration(seconds: 60));
    if (since < need) return;
    _sending = true;
    _lastSent = DateTime.now();
    final tr = _wantTrail;
    try {
      _apply(await _call('POST', '/api/pos', body: {
        'lat': lat,
        'lon': lon,
        'speed': speed,
        'heading': heading,
        'acc': acc,
        'trail': tr,
        if (_foreground) 'chat_after': chatLast,
      }));
      if (tr) _lastTrail = DateTime.now();
    } catch (e) {
      error = '$e';
    } finally {
      _sending = false;
      notifyListeners();
    }
  }

  void _tick() {
    if (!inGroup || busy || !_foreground) return;
    final last = lastSync;
    if (last == null || DateTime.now().difference(last).inSeconds >= 5) {
      refresh();
    } else {
      notifyListeners(); // обновить «N с назад»
    }
  }
}
