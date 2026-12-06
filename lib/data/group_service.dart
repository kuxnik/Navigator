import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

  List<GroupMember> members = [];
  String? error;
  DateTime? lastSync;
  bool busy = false;

  DateTime _lastSent = DateTime(2000);
  bool _sending = false;
  Timer? _timer;
  final http.Client _client = http.Client();

  bool get inGroup => token != null && code != null && server.isNotEmpty;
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
      }
    } catch (_) {}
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
    if (r.statusCode == 401) {
      // Нас удалили из группы или сервер сбросили.
      _forget();
      throw GroupException(j['error']?.toString() ?? 'вы больше не в группе');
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
    members = [
      for (final m in (j['members'] as List? ?? const []))
        GroupMember.fromJson(Map<String, dynamic>.from(m as Map), now),
    ];
    lastSync = now;
    error = null;
  }

  void _forget() {
    token = null;
    code = null;
    groupName = null;
    meId = null;
    members = [];
    _save();
  }

  Future<void> create(String srv, String name, String nickName) async {
    final s = normalizeServer(srv);
    busy = true;
    notifyListeners();
    try {
      final j = await _call('POST', '/api/groups', body: {'name': name, 'nick': nickName}, srv: s);
      server = s;
      nick = nickName;
      sharing = true;
      _apply(j);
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
      final j = await _call('POST', '/api/join', body: {'code': groupCode, 'nick': nickName}, srv: s);
      server = s;
      nick = nickName;
      sharing = true;
      _apply(j);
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

  Future<void> refresh() async {
    if (!inGroup) return;
    try {
      _apply(await _call('GET', '/api/me?trail=1'));
    } catch (e) {
      error = '$e';
    }
    notifyListeners();
  }

  /// Новая позиция с GPS: отправляем не чаще раза в 5 с на ходу и раз в 20 с на месте.
  Future<void> onPosition(double lat, double lon, double speed, double heading, double acc) async {
    if (!sharingActive || _sending) return;
    final since = DateTime.now().difference(_lastSent);
    final need = speed > 1 ? const Duration(seconds: 5) : const Duration(seconds: 20);
    if (since < need) return;
    _sending = true;
    _lastSent = DateTime.now();
    try {
      _apply(await _call('POST', '/api/pos', body: {
        'lat': lat,
        'lon': lon,
        'speed': speed,
        'heading': heading,
        'acc': acc,
        'trail': true,
      }));
    } catch (e) {
      error = '$e';
    } finally {
      _sending = false;
      notifyListeners();
    }
  }

  void _tick() {
    if (!inGroup || busy) return;
    final last = lastSync;
    if (last == null || DateTime.now().difference(last).inSeconds >= 5) {
      refresh();
    } else {
      notifyListeners(); // обновить «N с назад»
    }
  }
}
