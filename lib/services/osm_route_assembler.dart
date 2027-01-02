import 'package:latlong2/latlong.dart';

import '../core/geo/distance.dart';

/// Joins the separate ways of an OpenStreetMap route relation into continuous
/// lines.
///
/// Relation members can be unordered, reversed, or incomplete. Ways are joined
/// only where they meet (or nearly meet), so a real gap yields separate
/// sections instead of an invented straight line that navigation would follow.
class OsmRouteAssembler {
  const OsmRouteAssembler({this.maxGapMeters = 50});

  /// Mapping breaks up to this length, such as a road crossing or roundabout,
  /// are bridged.
  final double maxGapMeters;

  static const _sideRoles = {
    'alternative',
    'alternate',
    'excursion',
    'approach',
    'connection',
    'detour',
  };

  /// Returns the sections of relation [rootId], longest first. [elements] holds
  /// it and any child relations, in Overpass `out geom` form.
  List<List<LatLng>> assemble(
    Iterable<Map<String, Object?>> elements, {
    required int rootId,
  }) {
    final relations = {
      for (final element in elements)
        if (element['type'] == 'relation') element['id']: element,
    };
    final ways = <List<LatLng>>[];
    final visited = <Object?>{};
    void collect(Object? id) {
      if (!visited.add(id)) return;
      final members = relations[id]?['members'];
      if (members is! List) return;
      for (final member in members.whereType<Map<String, Object?>>()) {
        if (_sideRoles.contains(member['role'])) continue;
        if (member['type'] == 'relation') collect(member['ref']);
        if (member['type'] == 'way') {
          final points = _points(member['geometry']);
          if (points.length > 1) ways.add(points);
        }
      }
    }

    collect(rootId);

    final sections = <List<LatLng>>[];
    while (ways.isNotEmpty) {
      var line = ways.removeAt(0);
      var flipped = false;
      while (ways.isNotEmpty) {
        final next = _takeNext(ways, line.last);
        if (next != null) {
          line = [...line, ...next];
        } else if (!flipped) {
          // Nothing continues from this end, so extend from the other one.
          line = line.reversed.toList();
          flipped = true;
        } else {
          break;
        }
      }
      if (flipped) line = line.reversed.toList();
      sections.add(_withoutRepeats(line));
    }
    const distance = GeoDistance();
    final lengths = {
      for (final section in sections)
        section: distance.pathLengthMeters(section),
    };
    sections
      ..removeWhere((section) => section.length < 2)
      ..sort((a, b) => lengths[b]!.compareTo(lengths[a]!));
    return sections;
  }

  /// Removes and returns the way that continues from [end], oriented away from
  /// it. Ways that share the point win over ones across a small gap, and
  /// earlier members win ties.
  List<LatLng>? _takeNext(List<List<LatLng>> ways, LatLng end) {
    const distance = GeoDistance();
    var bestGap = double.infinity;
    int? bestIndex;
    var bestEntry = 0;
    for (var index = 0; index < ways.length; index++) {
      final way = ways[index];
      final closed = way.first == way.last;
      final entries = closed
          ? Iterable<int>.generate(way.length - 1)
          : [0, way.length - 1];
      for (final entry in entries) {
        final gap = distance.metersBetween(end, way[entry]);
        if (gap < bestGap) {
          bestGap = gap;
          bestIndex = index;
          bestEntry = entry;
        }
      }
      if (bestGap == 0) break;
    }
    if (bestIndex == null || bestGap > maxGapMeters) return null;
    final way = ways.removeAt(bestIndex);
    if (way.first == way.last) {
      // Enter a loop where the line meets it and come back to that point.
      return [
        ...way.sublist(bestEntry, way.length - 1),
        ...way.sublist(0, bestEntry + 1),
      ];
    }
    return bestEntry == 0 ? way : way.reversed.toList();
  }

  static List<LatLng> _points(Object? geometry) => [
    for (final piece in pieces(geometry)) ...piece,
  ];

  /// Reads an Overpass geometry list. Points cut off at an area's edge are
  /// null there, so the line is split instead of jumping across the gap.
  static List<List<LatLng>> pieces(Object? geometry) {
    final pieces = <List<LatLng>>[];
    var open = false;
    for (final point in geometry is List ? geometry : const <Object?>[]) {
      if (point case {'lat': final num lat, 'lon': final num lon}) {
        if (!open) pieces.add([]);
        open = true;
        pieces.last.add(LatLng(lat.toDouble(), lon.toDouble()));
      } else {
        open = false;
      }
    }
    return pieces..removeWhere((piece) => piece.length < 2);
  }

  static List<LatLng> _withoutRepeats(List<LatLng> line) => [
    for (var index = 0; index < line.length; index++)
      if (index == 0 || line[index] != line[index - 1]) line[index],
  ];
}
