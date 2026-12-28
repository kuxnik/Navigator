import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FontFeature;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart' hide Path;

import '../data/models.dart';
import '../nav/geo.dart';
import '../state/app_state.dart';
import 'chat_screen.dart';
import 'group_screen.dart';
import 'layers_sheet.dart';
import 'library_screen.dart';
import 'map_layers.dart';
import 'points_screen.dart';
import 'theme.dart';

class MapScreen extends StatefulWidget {
  const MapScreen({super.key, required this.state});

  final AppState state;

  @override
  State<MapScreen> createState() => _MapScreenState();
}

/// Сглаженные позиция и курс, которые рисуются каждый кадр.
class _Disp {
  const _Disp(this.pos, this.heading);
  final LatLng pos;
  final double? heading;
}

class _MapScreenState extends State<MapScreen> with SingleTickerProviderStateMixin {
  final MapController _mc = MapController();
  bool _mapReady = false;
  bool _follow = true;
  Timer? _followResume;
  double _zoom = 15;

  late final Ticker _ticker;
  final ValueNotifier<_Disp?> _disp = ValueNotifier<_Disp?>(null);
  Duration _lastElapsed = Duration.zero;
  Duration _lastEmit = Duration.zero;
  double _idle = 0;
  Timer? _wake;
  LatLng? _dPos;
  double? _dHead;

  AppState get s => widget.state;

  @override
  void initState() {
    super.initState();
    s.addListener(_onState);
    s.overpass.addListener(_onState);
    s.group.addListener(_onState);
    s.group.incoming.addListener(_onIncoming);
    _ticker = createTicker(_onFrame);
    _startTicker();
    // Покадровая анимация работает, только пока есть что двигать. Когда машина стоит
    // и курс не меняется, кадры не рисуются — это главная экономия батареи.
    _wake = Timer.periodic(const Duration(milliseconds: 120), (_) => _maybeWake());
  }

  void _startTicker() {
    if (_ticker.isActive) return;
    _lastElapsed = Duration.zero;
    _lastEmit = Duration.zero;
    _idle = 0;
    _ticker.start();
  }

  void _maybeWake() {
    if (_ticker.isActive || !mounted) return;
    final p = s.pos;
    if (p == null) return;
    final dp = _dPos;
    final h = s.heading;
    final dh = _dHead;
    final need = dp == null ||
        s.speed > 0.7 ||
        distanceM(dp, p) > 0.3 ||
        (h != null && (dh == null || wrap180(h - dh).abs() > 0.4));
    if (need) _startTicker();
  }

  void _onIncoming() {
    final m = s.group.incoming.value;
    if (m == null || !mounted) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text('${m.nick}: ${m.text}', maxLines: 3, overflow: TextOverflow.ellipsis),
        duration: const Duration(seconds: 6),
        action: SnackBarAction(label: 'Чат', onPressed: _openChat),
      ));
  }

  void _openChat() {
    Navigator.push(context, MaterialPageRoute<void>(builder: (_) => ChatScreen(state: s)));
  }

  @override
  void dispose() {
    s.removeListener(_onState);
    s.overpass.removeListener(_onState);
    s.group.removeListener(_onState);
    s.group.incoming.removeListener(_onIncoming);
    _wake?.cancel();
    _followResume?.cancel();
    _ticker.dispose();
    _disp.dispose();
    super.dispose();
  }

  double get _rotation => _mapReady ? _mc.camera.rotation : 0;

  void _onState() {
    if (!mounted) return;
    _maybeLoadGrades();
    final f = s.pendingFocus;
    if (f != null && _mapReady) {
      s.pendingFocus = null;
      _onUserGesture();
      _mc.move(f, math.max(_mc.camera.zoom, 15));
    }
    setState(() {});
  }

  /// Каждый кадр экрана: курс с гироскопа без задержки, позиция между
  /// отсчётами GPS достраивается по скорости и курсу, всё плавно сглаживается.
  void _onFrame(Duration elapsed) {
    final dt = ((elapsed - _lastElapsed).inMicroseconds / 1e6).clamp(0.0, 0.1);
    _lastElapsed = elapsed;
    final p = s.pos;
    if (p == null) {
      _ticker.stop();
      return;
    }
    final h = s.heading;

    var target = p;
    final lf = s.lastFix;
    if (h != null && s.speed > 1 && lf != null && !s.deadReckoning) {
      final age = DateTime.now().difference(lf).inMilliseconds / 1000.0;
      target = offsetM(p, s.speed * age.clamp(0.0, 1.5), h);
    }

    final aPos = 1 - math.exp(-dt / 0.25);
    final aHead = 1 - math.exp(-dt / 0.06);
    final prev = _dPos;
    if (prev == null || distanceM(prev, target) > 300) {
      _dPos = target;
    } else {
      _dPos = LatLng(
        prev.latitude + (target.latitude - prev.latitude) * aPos,
        prev.longitude + (target.longitude - prev.longitude) * aPos,
      );
    }
    if (h != null) {
      final ph = _dHead;
      _dHead = ph == null ? h : wrap360(ph + wrap180(h - ph) * aHead);
    }

    final old = _disp.value;
    final moved = old == null ||
        distanceM(old.pos, _dPos!) > 0.03 ||
        (old.heading == null) != (_dHead == null) ||
        (old.heading != null && _dHead != null && wrap180(old.heading! - _dHead!).abs() > 0.1);
    if (!moved) {
      // Всё доехало до цели — останавливаем кадры до следующего изменения.
      _idle += dt;
      if (_idle > 0.5) _ticker.stop();
      return;
    }
    _idle = 0;
    // Не чаще 60 раз в секунду (у iPhone Pro экран 120 Гц — вдвое больше кадров без пользы).
    if (elapsed - _lastEmit < const Duration(milliseconds: 15) && _lastEmit != Duration.zero) return;
    _lastEmit = elapsed;
    _disp.value = _Disp(_dPos!, _dHead);
    if (_mapReady && _follow) _applyFollow();
  }

  DateTime _lastGradeCheck = DateTime(2000);

  /// Подгрузить грунтовки OSM для видимой области (не чаще раза в 2 с, от 12-го масштаба).
  void _maybeLoadGrades({bool force = false}) {
    if (!_mapReady || !s.settings.osmGrades) return;
    final cam = _mc.camera;
    if (cam.zoom < 12) return;
    final now = DateTime.now();
    if (!force && now.difference(_lastGradeCheck).inSeconds < 2) return;
    _lastGradeCheck = now;
    final b = cam.visibleBounds;
    scheduleMicrotask(() => s.overpass.ensure(b.south, b.west, b.north, b.east));
  }

  void _applyFollow() {
    final p = _dPos ?? s.pos;
    if (p == null) return;
    final h = _dHead ?? s.heading;
    final headingUp = s.settings.headingUp && h != null;
    final zoom = _mc.camera.zoom;
    var center = p;
    if (headingUp) {
      // Позиция — в нижней трети экрана, чтобы видеть больше дороги впереди.
      final hgt = MediaQuery.sizeOf(context).height;
      final shift = hgt * 0.2 * metersPerPixel(p.latitude, zoom);
      center = offsetM(p, shift, h);
    }
    _mc.moveAndRotate(center, zoom, headingUp ? -h : 0);
  }

  void _setFollow(bool v) {
    _followResume?.cancel();
    setState(() => _follow = v);
    if (v && _mapReady) _applyFollow();
  }

  void _onUserGesture() {
    if (_follow) setState(() => _follow = false);
    _followResume?.cancel();
    _followResume = Timer(const Duration(seconds: 8), () {
      if (mounted) _setFollow(true);
    });
  }

  void _zoomBy(double dz) {
    if (!_mapReady) return;
    final cam = _mc.camera;
    _mc.move(cam.center, (cam.zoom + dz).clamp(3.0, 20.0));
    if (_follow) _applyFollow();
  }

  // ---------- Линейка ----------

  static const List<double> _nice = [50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000, 50000];

  double _rulerLength(LatLng p) {
    final hgt = MediaQuery.sizeOf(context).height;
    final target = hgt * 0.38 * metersPerPixel(p.latitude, _zoom);
    var best = _nice.first;
    for (final n in _nice) {
      if (n <= target) best = n;
    }
    return best;
  }

  List<Widget> _rulerLayers(LatLng p, double h) {
    final len = _rulerLength(p);
    final step = len / 10;
    final line = [p, offsetM(p, len, h)];
    final circles = <CircleMarker>[];
    for (var i = 1; i < 10; i++) {
      final pt = offsetM(p, step * i, h);
      final major = i.isEven;
      circles.add(CircleMarker(
        point: pt,
        radius: major ? 4.5 : 3,
        color: major ? C.text : const Color(0xFF8FA3B3),
        borderColor: C.halo,
        borderStrokeWidth: 1.5,
      ));
    }
    return [
      PolylineLayer(polylines: [
        Polyline(points: line, strokeWidth: 2.5, color: C.text, borderStrokeWidth: 2, borderColor: C.halo),
      ]),
      CircleLayer(circles: circles),
      MarkerLayer(rotate: true, markers: [
        Marker(
          point: line.last,
          width: 80,
          height: 30,
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: C.panel,
                borderRadius: BorderRadius.circular(7),
                border: Border.all(color: C.text),
              ),
              child: Text(fmtDist(len), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: C.text)),
            ),
          ),
        ),
      ]),
    ];
  }

  // ---------- Карта ----------

  /// Слой, который перерисовывается каждый кадр по сглаженной позиции и курсу.
  Widget _live(Widget Function(LatLng p, double? h) build) => ValueListenableBuilder<_Disp?>(
        valueListenable: _disp,
        builder: (context, d, _) => d == null ? const SizedBox.shrink() : build(d.pos, d.heading),
      );

  Widget _map() {
    final p = s.pos;
    final tgt = s.target;
    final children = <Widget>[baseTileLayer(s)];
    if (s.settings.osmTraces) children.add(osmTracesLayer());
    if (s.settings.osmGrades && _zoom >= 11 && s.overpass.ways.isNotEmpty) {
      children.add(PolylineLayer(polylines: gradePolylines(s.overpass)));
    }

    final polys = <Polyline>[];
    if (s.settings.mineLayer) {
      for (final t in s.tracks) {
        if (!t.visible || t.points.length < 2) continue;
        polys.addAll(trackPolylines(t, carOnly: s.settings.carOnly));
      }
    }
    if (s.recording && s.rec.length >= 2) {
      polys.add(Polyline(
        points: [for (final r in s.rec) r.pos],
        strokeWidth: 4,
        color: C.blue,
        borderStrokeWidth: 2,
        borderColor: C.halo,
      ));
    }
    if (polys.isNotEmpty) children.add(PolylineLayer(polylines: polys));

    if (tgt != null) {
      children.add(_live((dp, dh) => PolylineLayer(polylines: [
            Polyline(
              points: [dp, tgt.pos],
              strokeWidth: 3,
              color: C.accent,
              pattern: const StrokePattern.dotted(spacingFactor: 2.5),
            ),
          ])));
    }

    if (s.settings.ruler) {
      for (var i = 0; i < 3; i++) {
        children.add(_live((dp, dh) => dh == null ? const SizedBox.shrink() : _rulerLayers(dp, dh)[i]));
      }
    }

    // Точки
    children.add(MarkerLayer(
      rotate: true,
      markers: [
        for (final w in s.points)
          Marker(
            point: w.pos,
            width: 140,
            height: 58,
            alignment: Alignment.topCenter,
            child: GestureDetector(
              onTap: () => openPointEditor(context, s, w),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(color: C.panel, borderRadius: BorderRadius.circular(6)),
                    child: Text(
                      w.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: w.id == tgt?.id ? C.accent : C.text,
                      ),
                    ),
                  ),
                  Icon(Icons.location_on, size: 30, color: w.id == tgt?.id ? C.accent : C.blue),
                ],
              ),
            ),
          ),
      ],
    ));

    // Участники группы
    final others = s.group.others.where((m) => m.pos != null).toList();
    if (others.isNotEmpty) {
      children.add(PolylineLayer(polylines: [
        for (final m in others)
          if (m.trail.length >= 2)
            Polyline(points: m.trail, strokeWidth: 3, color: Color(m.color).withAlpha(170)),
      ]));
      children.add(MarkerLayer(rotate: true, markers: [
        for (final m in others)
          Marker(
            point: m.pos!,
            width: 150,
            height: 64,
            child: GestureDetector(
              onTap: () => showMemberSheet(context, s, m),
              child: Opacity(
                opacity: m.stale ? 0.55 : 1,
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  SizedBox(
                    width: 34,
                    height: 34,
                    child: m.speed > 1 && m.heading >= 0
                        ? Transform.rotate(
                            angle: deg2rad(m.heading + _rotation),
                            child: CustomPaint(painter: _ArrowPainter(Color(m.color))),
                          )
                        : Container(
                            margin: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: Color(m.color),
                              shape: BoxShape.circle,
                              border: Border.all(color: Colors.white, width: 3),
                            ),
                          ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(color: C.panel, borderRadius: BorderRadius.circular(6)),
                    child: Text(
                      m.stale ? '${m.nick} · ${agoText(m.ageSec)}' : m.nick,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Color(m.color)),
                    ),
                  ),
                ]),
              ),
            ),
          ),
      ]));
    }

    // Я
    final acc = s.shownAccuracy;
    final dr = s.deadReckoning;
    if (acc != null && acc > 0) {
      children.add(_live((dp, dh) => CircleLayer(circles: [
            CircleMarker(
              point: dp,
              radius: acc,
              useRadiusInMeter: true,
              color: dr ? const Color(0x1FFFB020) : const Color(0x294DA3FF),
              borderColor: dr ? const Color(0x99FFB020) : const Color(0x804DA3FF),
              borderStrokeWidth: 1.5,
            ),
          ])));
    }
    children.add(_live((dp, dh) => MarkerLayer(rotate: true, markers: [
          Marker(
            point: dp,
            width: 44,
            height: 44,
            child: dh == null
                ? Container(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: dr ? C.grey : C.blue,
                      border: Border.all(color: Colors.white, width: 3),
                    ),
                    margin: const EdgeInsets.all(12),
                  )
                : Transform.rotate(
                    angle: deg2rad(dh + _rotation),
                    child: CustomPaint(painter: _ArrowPainter(dr ? C.grey : C.blue)),
                  ),
          ),
        ])));

    final start = p ?? const LatLng(55.7558, 37.6173);
    return FlutterMap(
      mapController: _mc,
      options: MapOptions(
        initialCenter: start,
        initialZoom: 15,
        minZoom: 3,
        maxZoom: 20,
        backgroundColor: const Color(0xFF1B2226),
        onMapReady: () {
          _mapReady = true;
          _zoom = _mc.camera.zoom;
          if (_follow) _applyFollow();
          _maybeLoadGrades(force: true);
        },
        onPositionChanged: (camera, hasGesture) {
          _zoom = camera.zoom;
          _maybeLoadGrades();
          if (hasGesture) _onUserGesture();
        },
        onLongPress: (tapPosition, point) =>
            showPointDialog(context, s, lat: point.latitude, lon: point.longitude),
      ),
      children: children,
    );
  }

  // ---------- Панели ----------

  Widget _targetCard() {
    final p = s.pos;
    final t = s.target;
    if (p == null || t == null) return const SizedBox.shrink();
    final dist = distanceM(p, t.pos);
    final brg = bearingDeg(p, t.pos);
    final points = s.rec.where((x) => x.ele != null).toList();
    final hasProfile = points.length >= 2;
    return Panel(
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 12),
      border: C.green,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            const Icon(Icons.navigation, color: C.green, size: 20),
            const SizedBox(width: 8),
            Expanded(child: Text('МАРШРУТ · ${t.name}',
              maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: C.text, fontSize: 14, fontWeight: FontWeight.w700, letterSpacing: 0.2))),
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: 'Сбросить цель',
              onPressed: () => s.setTarget(null),
              icon: const Icon(Icons.close, color: C.text2, size: 20),
            ),
          ]),
          const SizedBox(height: 4),
          Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('РАССТОЯНИЕ ДО ЦЕЛИ', style: TextStyle(color: C.text2, fontSize: 10, letterSpacing: 0.7)),
              Text(fmtDist(dist), style: const TextStyle(color: C.green, fontSize: 36, height: 1.1, fontWeight: FontWeight.w800)),
            ])),
            Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
              const Text('АЗИМУТ', style: TextStyle(color: C.text2, fontSize: 10, letterSpacing: 0.7)),
              Text('${brg.round()}°', style: const TextStyle(color: C.text, fontSize: 24, fontWeight: FontWeight.w700)),
            ]),
          ]),
          const SizedBox(height: 8),
          Row(children: [
            const Icon(Icons.my_location, size: 15, color: C.green),
            const SizedBox(width: 6),
            Expanded(child: Text('${fmtCoord(t.lat)}  ·  ${fmtCoord(t.lon)}',
              style: const TextStyle(color: C.text2, fontSize: 12, fontFeatures: [FontFeature.tabularFigures()]))),
            if (s.recording)
              const Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.fiber_manual_record, color: C.red, size: 10),
                SizedBox(width: 5),
                Text('ЗАПИСЬ', style: TextStyle(color: C.red, fontSize: 10, fontWeight: FontWeight.w700)),
              ]),
          ]),
          if (hasProfile) ...[
            const SizedBox(height: 10),
            Row(children: [
              const Icon(Icons.terrain, color: C.green, size: 16),
              const SizedBox(width: 6),
              const Text('ПРОФИЛЬ ВЫСОТЫ', style: TextStyle(color: C.text2, fontSize: 10, letterSpacing: 0.7)),
              const Spacer(),
              Text('${points.map((x) => x.ele!).reduce((a, b) => a < b ? a : b).round()}–${points.map((x) => x.ele!).reduce((a, b) => a > b ? a : b).round()} м',
                style: const TextStyle(color: C.text2, fontSize: 11)),
            ]),
            const SizedBox(height: 4),
            SizedBox(height: 58, width: double.infinity,
              child: CustomPaint(painter: _ElevationPainter(points.map((x) => x.ele!).toList()))),
          ],
        ],
      ),
    );
  }

  Widget _banner() {
    if (s.locationError != null) {
      return Panel(
        border: C.red,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(children: [
          const Icon(Icons.gps_off, color: C.red, size: 20),
          const SizedBox(width: 8),
          Expanded(child: Text(s.locationError!, style: const TextStyle(color: C.text))),
          TextButton(
            onPressed: () async {
              await Geolocator.openAppSettings();
              await s.startLocation();
            },
            child: const Text('Настройки'),
          ),
        ]),
      );
    }
    if (s.deadReckoning) {
      final since = s.drStart == null ? Duration.zero : DateTime.now().difference(s.drStart!);
      return Panel(
        border: C.accent,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(children: [
          const Icon(Icons.warning_amber_rounded, color: C.accent, size: 20),
          const SizedBox(width: 8),
          const Text('Нет GPS', style: TextStyle(color: C.accent, fontWeight: FontWeight.w600)),
          const SizedBox(width: 8),
          Expanded(
            child: Text('счисление по гироскопу · ${fmtClock(since)}',
                style: const TextStyle(color: Color(0xFFD5DAE0))),
          ),
        ]),
      );
    }
    return const SizedBox.shrink();
  }

  /// Обязательная подпись источников карты (лицензии OSM и Esri).
  Widget _attribution() {
    final parts = <String>[];
    final id = s.settings.mapId;
    if (id == kSatMapId) {
      parts.add('Esri, Maxar, Earthstar Geographics');
    }
    final osmBase = id == null || (s.currentMap == null && id != kSatMapId);
    if (osmBase || s.settings.osmGrades || s.settings.osmTraces) parts.add('© OpenStreetMap');
    if (parts.isEmpty) return const SizedBox.shrink();
    return Align(
      alignment: Alignment.centerRight,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 2),
        child: Text(
          parts.join(' · '),
          style: const TextStyle(
            fontSize: 10,
            color: Color(0xCCFFFFFF),
            shadows: [Shadow(color: Color(0xE6000000), blurRadius: 3)],
          ),
        ),
      ),
    );
  }

  Widget _rightColumn() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        MapButton(
          icon: Icons.navigation,
          tooltip: s.settings.headingUp ? 'Север вверху' : 'Курс вверху',
          size: 52,
          active: !s.settings.headingUp,
          onTap: () {
            s.updateSettings((x) => x.headingUp = !x.headingUp);
            if (_follow) {
              _applyFollow();
            } else if (_mapReady && !s.settings.headingUp) {
              _mc.rotate(0);
            }
          },
          child: ValueListenableBuilder<_Disp?>(
            valueListenable: _disp,
            builder: (context, d, _) => Transform.rotate(
              angle: deg2rad(_rotation),
              child: CustomPaint(size: const Size(30, 30), painter: _NorthPainter()),
            ),
          ),
        ),
        const SizedBox(height: 9),
        MapButton(icon: Icons.add, tooltip: 'Приблизить', size: 52, onTap: () => _zoomBy(1)),
        const SizedBox(height: 9),
        MapButton(icon: Icons.remove, tooltip: 'Отдалить', size: 52, onTap: () => _zoomBy(-1)),
        const SizedBox(height: 9),
        MapButton(
          icon: Icons.straighten,
          tooltip: 'Линейка по курсу',
          size: 52,
          active: s.settings.ruler,
          onTap: () => s.updateSettings((x) => x.ruler = !x.ruler),
        ),
        const SizedBox(height: 9),
        Badge(
          isLabelVisible: s.group.unread > 0,
          label: Text('${s.group.unread}'),
          child: MapButton(icon: Icons.menu, tooltip: 'Меню', size: 52, onTap: _openMenu),
        ),
        const SizedBox(height: 9),
        MapButton(icon: Icons.my_location, tooltip: 'Следовать за мной', active: _follow,
            size: 52, onTap: () => _setFollow(true)),
        const SizedBox(height: 9),
        MapButton(
          icon: Icons.add_location_alt_outlined,
          tooltip: 'Поставить точку здесь',
          size: 52,
          onTap: () {
            final p = s.pos;
            if (p == null) {
              toast(context, 'Позиция ещё не определена. Точку можно поставить долгим нажатием на карте.');
              return;
            }
            showPointDialog(context, s, lat: p.latitude, lon: p.longitude);
          },
        ),
        const SizedBox(height: 9),
        MapButton(
          icon: s.recording ? Icons.stop_circle : Icons.fiber_manual_record,
          tooltip: s.recording ? 'Остановить запись' : 'Начать запись трека',
          borderColor: s.recording ? C.red : null,
          size: 52,
          onTap: _toggleRecording,
          child: Icon(s.recording ? Icons.stop_circle : Icons.fiber_manual_record, color: C.red, size: 22),
        ),
      ],
    );
  }

  Widget _infoRow() {
    final h = s.heading;
    final dr = s.deadReckoning;
    final acc = s.shownAccuracy;
    final srcColor = dr ? C.accent : (s.pos == null ? C.grey : C.green);
    return Panel(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        children: [
          Expanded(
            child: Row(children: [
              const Icon(Icons.speed, size: 17, color: C.text2),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  '${dr ? '≈' : ''}${(s.speed * 3.6).round()} км/ч',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: C.text),
                ),
              ),
            ]),
          ),
          Expanded(
            child: Row(children: [
              if (h != null)
                Transform.rotate(
                  angle: deg2rad(h),
                  child: const Icon(Icons.navigation, size: 17, color: C.text),
                ),
              if (h != null) const SizedBox(width: 5),
              Text(h == null ? '—' : '${h.round()}°',
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: C.text)),
              const SizedBox(width: 5),
              const Text('курс', style: TextStyle(fontSize: 11, color: C.text2)),
            ]),
          ),
          Expanded(
            child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              Container(width: 7, height: 7, decoration: BoxDecoration(color: srcColor, shape: BoxShape.circle)),
              const SizedBox(width: 5),
              Flexible(
                child: Text(acc == null ? 'GPS —' : 'GPS ±${acc.round()} м',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: C.text)),
              ),
            ]),
          ),
        ],
      ),
    );
  }

  Future<void> _toggleRecording() async {
    if (!s.recording) {
      await s.startRecording();
      toast(context, 'Запись трека начата');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Остановить запись?'),
        content: Text('Записано точек: ${s.rec.length}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Продолжить')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Остановить')),
        ],
      ),
    );
    if (ok != true) return;
    final t = await s.stopRecording();
    toast(context, t == null ? 'Трек слишком короткий, не сохранён' : 'Сохранено: ${t.name}');
  }

  void _openMenu() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: C.bg,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (c) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(4, 4, 4, 14),
                child: Text('Navigator', style: TextStyle(
                  color: C.text, fontSize: 22, fontWeight: FontWeight.w700,
                )),
              ),
              _menuSection(
                icon: Icons.explore_outlined,
                title: 'Навигация',
                subtitle: 'Точки · Карты и треки',
                details: [
                  _menuAction(Icons.place_outlined, 'Точки', () {
                    Navigator.pop(c);
                    Navigator.push(context, MaterialPageRoute(builder: (_) => PointsScreen(state: s)));
                  }),
                  _menuAction(Icons.map_outlined, 'Карты и треки', () {
                    Navigator.pop(c);
                    Navigator.push(context, MaterialPageRoute(builder: (_) => LibraryScreen(state: s)));
                  }),
                ],
              ),
              const SizedBox(height: 10),
              _menuSection(
                icon: Icons.groups_outlined,
                title: 'Группа',
                subtitle: s.group.inGroup
                    ? '${s.group.groupName} · ${s.group.members.length} участников'
                    : 'Обмениваться позициями с участниками',
                details: [
                  _menuAction(Icons.groups_outlined, 'Участники группы', () {
                    Navigator.pop(c);
                    Navigator.push(context, MaterialPageRoute(builder: (_) => GroupScreen(state: s)));
                  }),
                  if (s.group.inGroup)
                    _menuAction(Icons.chat_bubble_outline, s.group.unread > 0
                        ? 'Чат · ${s.group.unread} новых' : 'Чат группы', () {
                      Navigator.pop(c);
                      _openChat();
                    }),
                ],
              ),
              const SizedBox(height: 10),
              _menuSection(
                icon: Icons.layers_outlined,
                title: 'Карта',
                subtitle: 'Подложка и дополнительные слои',
                details: [
                  _menuAction(Icons.layers_outlined, 'Слои карты', () {
                    Navigator.pop(c);
                    showLayersSheet(context, s);
                  }),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _menuSection({
    required IconData icon,
    required String title,
    required String subtitle,
    required List<Widget> details,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: C.panel,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: C.cardBorder),
      ),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Icon(icon, color: C.green, size: 25),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: const TextStyle(color: C.text, fontSize: 17, fontWeight: FontWeight.w700)),
            Text(subtitle, style: const TextStyle(color: C.text2, fontSize: 12)),
          ])),
        ]),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 6, children: details),
      ]),
    );
  }

  Widget _menuAction(IconData icon, String label, VoidCallback onTap) {
    return OutlinedButton.icon(
      onPressed: onTap,
      icon: Icon(icon, size: 17),
      label: Text(label),
      style: OutlinedButton.styleFrom(
        foregroundColor: C.text,
        side: BorderSide(color: C.cardBorder),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
  }

  Future<void> _confirmExit() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Выйти из навигатора?'),
        content: s.recording ? const Text('Идёт запись трека — она будет остановлена и сохранена.') : null,
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Остаться')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Выйти')),
        ],
      ),
    );
    if (ok != true) return;
    if (s.recording) await s.stopRecording();
    await SystemNavigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _confirmExit();
      },
      child: Scaffold(
        body: Stack(
          children: [
            Positioned.fill(child: _map()),
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _targetCard(),
                    if (s.target != null && s.pos != null) const SizedBox(height: 8),
                    _banner(),
                    const Spacer(),
                    _attribution(),
                    _infoRow(),
                  ],
                ),
              ),
            ),
            // Панель управления привязана к нижней части экрана, а не к
            // высоте верхних карточек GPS/цели: появление баннера не сдвигает её.
            Positioned(
              right: 14,
              bottom: 82,
              child: SafeArea(
                child: _rightColumn(),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ElevationPainter extends CustomPainter {
  const _ElevationPainter(this.values);
  final List<double> values;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.length < 2 || size.width <= 0 || size.height <= 0) return;
    final low = values.reduce((a, b) => a < b ? a : b);
    final high = values.reduce((a, b) => a > b ? a : b);
    final span = math.max(1.0, high - low);
    final path = Path();
    for (var i = 0; i < values.length; i++) {
      final x = size.width * i / (values.length - 1);
      final y = size.height - ((values[i] - low) / span) * (size.height - 8) - 4;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    final fill = Path.from(path)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(fill, Paint()..shader = LinearGradient(
      colors: [C.green.withAlpha(100), C.green.withAlpha(8)],
      begin: Alignment.topCenter, end: Alignment.bottomCenter,
    ).createShader(Offset.zero & size));
    canvas.drawPath(path, Paint()
      ..color = C.green
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round);
  }

  @override
  bool shouldRepaint(covariant _ElevationPainter old) => old.values != values;
}

class _ArrowPainter extends CustomPainter {
  _ArrowPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final hgt = size.height;
    final path = Path()
      ..moveTo(w / 2, hgt * 0.08)
      ..lineTo(w * 0.84, hgt * 0.88)
      ..lineTo(w / 2, hgt * 0.7)
      ..lineTo(w * 0.16, hgt * 0.88)
      ..close();
    canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..style = PaintingStyle.fill);
    canvas.drawPath(
        path,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5
          ..strokeJoin = StrokeJoin.round);
  }

  @override
  bool shouldRepaint(covariant _ArrowPainter old) => old.color != color;
}

class _NorthPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final h = size.height;
    canvas.drawPath(
        Path()
          ..moveTo(cx, h * 0.1)
          ..lineTo(cx + 5, h / 2)
          ..lineTo(cx - 5, h / 2)
          ..close(),
        Paint()..color = C.red);
    canvas.drawPath(
        Path()
          ..moveTo(cx, h * 0.9)
          ..lineTo(cx - 5, h / 2)
          ..lineTo(cx + 5, h / 2)
          ..close(),
        Paint()..color = C.text2);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
