import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../data/mbtiles.dart';
import '../data/overpass.dart';
import '../data/models.dart';
import '../data/tile_cache.dart';
import '../nav/geo.dart';
import '../state/app_state.dart';

const String kUserAgent = 'ru.kuxnik.navigator';
const String kHttpUserAgent = 'ru.kuxnik.navigator (+https://github.com/kuxnik/Navigator)';

/// Подложка: пользовательская офлайн-карта, спутник или тёмная базовая карта.
Widget baseTileLayer(AppState s) {
  if (s.settings.mapId == kSatMapId) {
    return TileLayer(
      key: const ValueKey('sat'),
      urlTemplate: 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}',
      tileProvider: CachedTileProvider('sat', kHttpUserAgent),
      maxNativeZoom: 19,
      maxZoom: 20,
      userAgentPackageName: kUserAgent,
    );
  }
  final m = s.currentMap;
  final src = s.mbSource;
  if (m != null && src != null) {
    // Офлайн-растры приводим к тёмной зелёной палитре референса.
    // Яркость снижается, цветовой баланс слегка смещается в зелёный,
    // но дороги, подписи и контуры остаются различимыми.
    return ColorFiltered(
      colorFilter: const ColorFilter.matrix(<double>[
        0.38, 0.00, 0.00, 0, 0,
        0.00, 0.48, 0.00, 0, 4,
        0.00, 0.00, 0.40, 0, 0,
        0.00, 0.00, 0.00, 1, 0,
      ]),
      child: TileLayer(
        key: ValueKey('mb_${m.id}'),
        urlTemplate: 'mbtiles://{z}/{x}/{y}',
        tileProvider: MbTilesTileProvider(src),
        minNativeZoom: m.minZoom,
        maxNativeZoom: m.maxZoom,
        maxZoom: 20,
        userAgentPackageName: kUserAgent,
      ),
    );
  }
  return TileLayer(
    key: const ValueKey('dark_topo_base'),
    // Тёмная подложка CARTO сохраняет подписи и дороги, не требуя API-ключа.
    // Для настоящих топографических горизонталей позже потребуется отдельный
    // контурный тайловый источник или офлайн-набор высотных данных.
    urlTemplate: 'https://basemaps.cartocdn.com/dark_all/{z}/{x}/{y}{r}.png',
    tileProvider: CachedTileProvider('carto_dark', kHttpUserAgent),
    maxNativeZoom: 19,
    maxZoom: 20,
    userAgentPackageName: kUserAgent,
  );
}

/// Слой публичных GPS-треков OpenStreetMap («здесь кто-то был»).
Widget osmTracesLayer() => TileLayer(
      key: const ValueKey('osm_gps'),
      urlTemplate: 'https://gps.tile.openstreetmap.org/lines/{z}/{x}/{y}.png',
      tileProvider: CachedTileProvider('osm_gps', kHttpUserAgent),
      maxNativeZoom: 20,
      maxZoom: 20,
      userAgentPackageName: kUserAgent,
    );

final Map<String, List<List<LatLng>>> _trackCache = {};

/// Линии трека для отрисовки: прорежено (не чаще 3 м), при [carOnly] —
/// только участки быстрее 15 км/ч.
List<List<LatLng>> trackRuns(Track t, {required bool carOnly}) {
  final key = '${t.id}_${t.points.length}_$carOnly';
  final cached = _trackCache[key];
  if (cached != null) return cached;
  final runs = <List<LatLng>>[];
  final pts = t.points;
  if (!carOnly) {
    final run = <LatLng>[];
    LatLng? last;
    for (final p in pts) {
      final ll = p.pos;
      if (last == null || distanceM(last, ll) >= 3) {
        run.add(ll);
        last = ll;
      }
    }
    if (pts.isNotEmpty && (run.isEmpty || run.last != pts.last.pos)) run.add(pts.last.pos);
    if (run.length >= 2) runs.add(run);
  } else {
    var run = <LatLng>[];
    for (var i = 1; i < pts.length; i++) {
      final a = pts[i - 1];
      final b = pts[i];
      double? sp = b.speed;
      if (sp == null && a.time != null && b.time != null) {
        final dt = b.time!.difference(a.time!).inMilliseconds / 1000.0;
        if (dt > 0) sp = distanceM(a.pos, b.pos) / dt;
      }
      final fast = sp != null && sp > 4.2;
      if (fast) {
        if (run.isEmpty) run.add(a.pos);
        run.add(b.pos);
      } else if (run.isNotEmpty) {
        if (run.length >= 2) runs.add(run);
        run = <LatLng>[];
      }
    }
    if (run.length >= 2) runs.add(run);
  }
  _trackCache[key] = runs;
  return runs;
}

List<Polyline> trackPolylines(Track t, {required bool carOnly, double width = 3.5}) {
  return [
    for (final r in trackRuns(t, carOnly: carOnly))
      Polyline(
        points: r,
        strokeWidth: width,
        color: const Color(0xFF39E878),
        borderStrokeWidth: 2,
        borderColor: const Color(0xFF0B0E10),
      ),
  ];
}

const Map<Grade, Color> kGradeColors = {
  Grade.good: Color(0xFF5FD38D),
  Grade.medium: Color(0xFFFFB020),
  Grade.hard: Color(0xFFFF6B4A),
  Grade.unknown: Color(0xFFD9B98A),
};

int _gradesVersion = -1;
List<Polyline> _gradesCache = const [];

/// Грунтовки OSM, раскрашенные по проходимости. «Только джип» — пунктиром.
List<Polyline> gradePolylines(OverpassTracks o) {
  if (o.version == _gradesVersion) return _gradesCache;
  _gradesVersion = o.version;
  _gradesCache = [
    for (final w in o.ways.values)
      Polyline(
        points: w.points,
        strokeWidth: w.grade == Grade.unknown ? 2.5 : 3.5,
        color: kGradeColors[w.grade]!,
        borderStrokeWidth: 1.5,
        borderColor: const Color(0xFF0B0E10),
        pattern: w.grade == Grade.hard
            ? StrokePattern.dashed(segments: const [10, 6])
            : const StrokePattern.solid(),
      ),
  ];
  return _gradesCache;
}
