import 'package:latlong2/latlong.dart';

import 'distance.dart';
import 'polyline_snap.dart';

/// A line measured along its length, so that a part of it can be taken.
/// Positions are meters from its start.
class MeasuredLine {
  MeasuredLine(this.points) {
    var total = 0.0;
    _along.add(0);
    for (var index = 1; index < points.length; index++) {
      total += _distance.metersBetween(points[index - 1], points[index]);
      _along.add(total);
    }
  }

  static const _distance = GeoDistance();

  /// How close the two ends of a round route may be.
  static const loopGapMeters = 50.0;

  final List<LatLng> points;
  final List<double> _along = [];

  double get length => _along.last;

  /// Whether the line ends where it starts.
  bool get isLoop =>
      length > loopGapMeters * 4 &&
      _distance.metersBetween(points.first, points.last) <= loopGapMeters;

  LatLng pointAt(double meters) {
    if (meters <= 0) return points.first;
    if (meters >= length) return points.last;
    final next = _along.indexWhere((along) => along >= meters);
    final start = _along[next - 1];
    final t = (meters - start) / (_along[next] - start);
    final a = points[next - 1];
    final b = points[next];
    return LatLng(
      a.latitude + (b.latitude - a.latitude) * t,
      a.longitude + (b.longitude - a.longitude) * t,
    );
  }

  /// The position closest to [point]. Where the line passes the same place more
  /// than once, the pass nearest to [near] along the line wins.
  double positionOf(LatLng point, {double? near}) {
    final projections = projectionsOnPolyline(point, points);
    if (projections.isEmpty) return 0;
    var best = projections.first;
    for (final projection in projections) {
      if (projection.distanceMeters < best.distanceMeters) best = projection;
    }
    if (near == null) return best.alongRouteMeters;
    final limit = best.distanceMeters + 15;
    for (final projection in projections) {
      if (projection.distanceMeters <= limit &&
          (projection.alongRouteMeters - near).abs() <
              (best.alongRouteMeters - near).abs()) {
        best = projection;
      }
    }
    return best.alongRouteMeters;
  }

  /// The line from [from] to [to]. When [to] comes first, a loop continues
  /// through its start and any other line is followed backwards.
  List<LatLng> part(double from, double to) {
    if (from <= to) return _slice(from, to);
    if (isLoop) return _joined(_slice(from, length), _slice(0, to));
    return _slice(to, from).reversed.toList();
  }

  /// The whole line, starting at the end that is closer to [start]. A loop
  /// starts and ends at its point closest to [start].
  List<LatLng> wholeFrom(LatLng? start) {
    if (start == null) return points;
    if (isLoop) {
      final from = positionOf(start);
      return _joined(_slice(from, length), _slice(0, from));
    }
    return _distance.metersBetween(start, points.last) <
            _distance.metersBetween(start, points.first)
        ? points.reversed.toList()
        : points;
  }

  List<LatLng> _slice(double from, double to) => _joined(
    [pointAt(from)],
    [
      for (var index = 0; index < points.length; index++)
        if (_along[index] > from && _along[index] < to) points[index],
      pointAt(to),
    ],
  );

  static List<LatLng> _joined(List<LatLng> first, List<LatLng> second) => [
    ...first,
    for (final (index, point) in second.indexed)
      if (index > 0 || _distance.metersBetween(first.last, point) > 0.01) point,
  ];
}
