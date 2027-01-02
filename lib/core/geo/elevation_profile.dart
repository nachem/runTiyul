import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import 'distance.dart';

/// Where the heights in an [ElevationProfile] came from.
enum ElevationSource {
  /// Heights stored with the route file.
  file,

  /// Terrain model heights looked up along the path.
  terrain,

  /// Altitude measured by the phone during a run.
  gps,
}

/// A line to profile: its points, their distance from the start, and any
/// heights recorded with them.
class ElevationPath {
  ElevationPath._(this.points, this.distances, this.elevations);

  /// [gaps] holds the indices of points whose step from the previous point
  /// adds no distance, such as after a long GPS outage.
  factory ElevationPath(
    List<LatLng> points, {
    List<double?>? elevations,
    Set<int> gaps = const {},
  }) {
    const geo = GeoDistance();
    final distances = <double>[];
    var total = 0.0;
    for (var i = 0; i < points.length; i++) {
      if (i > 0 && !gaps.contains(i)) {
        total += geo.metersBetween(points[i - 1], points[i]);
      }
      distances.add(total);
    }
    return ElevationPath._(
      points,
      distances,
      elevations ?? List<double?>.filled(points.length, null),
    );
  }

  /// Longest stretch without a stored height that may be interpolated.
  static const double _maximumGapMeters = 150;

  /// Finest spacing worth sampling; the terrain model is about this coarse.
  static const double _minimumSpacingMeters = 20;
  static const int _maximumSamples = 2000;

  final List<LatLng> points;
  final List<double> distances;
  final List<double?> elevations;

  double get lengthMeters => distances.isEmpty ? 0 : distances.last;

  bool get canProfile => lengthMeters >= 2 * _minimumSpacingMeters;

  int get _sampleCount =>
      (lengthMeters / _minimumSpacingMeters).ceil().clamp(2, _maximumSamples) +
      1;

  /// Evenly spaced positions from start to finish.
  late final List<LatLng> samplePositions = _sample((from, to, t) {
    final a = points[from];
    final b = points[to];
    var longitudeStep = b.longitude - a.longitude;
    // Take the short way across the antimeridian.
    if (longitudeStep > 180) longitudeStep -= 360;
    if (longitudeStep < -180) longitudeStep += 360;
    final longitude = a.longitude + longitudeStep * t;
    return LatLng(
      a.latitude + (b.latitude - a.latitude) * t,
      longitude > 180
          ? longitude - 360
          : longitude < -180
          ? longitude + 360
          : longitude,
    );
  });

  /// Recorded heights at [samplePositions], or null when too few points have
  /// one. Devices and tools without height data write zero for every point, so
  /// an all-zero line counts as missing.
  List<double>? recordedElevations() {
    final known = [
      for (var i = 0; i < points.length; i++)
        if (elevations[i]?.isFinite ?? false) i,
    ];
    if (known.length < 2 || known.every((i) => elevations[i] == 0)) return null;
    if (known.length < points.length) {
      final edges = [0.0, ...known.map((i) => distances[i]), lengthMeters];
      for (var i = 1; i < edges.length; i++) {
        if (edges[i] - edges[i - 1] > _maximumGapMeters) return null;
      }
    }
    final result = <double>[];
    var next = 0;
    for (var i = 0; i < _sampleCount; i++) {
      final target = lengthMeters * i / (_sampleCount - 1);
      while (next < known.length && distances[known[next]] < target) {
        next++;
      }
      if (next == 0) {
        result.add(elevations[known.first]!);
      } else if (next == known.length) {
        result.add(elevations[known.last]!);
      } else {
        final a = known[next - 1];
        final b = known[next];
        final t = (target - distances[a]) / (distances[b] - distances[a]);
        result.add(elevations[a]! + (elevations[b]! - elevations[a]!) * t);
      }
    }
    return result;
  }

  List<T> _sample<T>(T Function(int from, int to, double t) at) {
    final result = <T>[];
    var next = 1;
    for (var i = 0; i < _sampleCount; i++) {
      final target = lengthMeters * i / (_sampleCount - 1);
      while (next < points.length - 1 && distances[next] < target) {
        next++;
      }
      final step = distances[next] - distances[next - 1];
      final t = step <= 0 ? 0.0 : (target - distances[next - 1]) / step;
      result.add(at(next - 1, next, t.clamp(0, 1)));
    }
    return result;
  }
}

/// Smoothed heights along a path, with the climb figures derived from them.
class ElevationProfile {
  ElevationProfile._({
    required this.lengthMeters,
    required this.positions,
    required this.elevations,
    required this.source,
    required this.ascentMeters,
    required this.descentMeters,
  });

  /// Builds a profile from heights at the evenly spaced
  /// [ElevationPath.samplePositions].
  factory ElevationProfile.fromSamples(
    ElevationPath path,
    List<double> samples,
    ElevationSource source,
  ) {
    assert(samples.length == path.samplePositions.length);
    // Phone altitude wanders by several meters while standing still, so it
    // needs wider smoothing and a larger step before it counts as climbing.
    final (smoothingMeters, minimumStep) = switch (source) {
      ElevationSource.gps => (60.0, 5.0),
      _ => (40.0, 3.0),
    };
    final spacing = path.lengthMeters / (samples.length - 1);
    final smoothed = _smooth(
      samples,
      (smoothingMeters / spacing).floor(),
      keepEnds: source != ElevationSource.gps,
    );
    final (ascent, descent) = _climb(smoothed, minimumStep);
    return ElevationProfile._(
      lengthMeters: path.lengthMeters,
      positions: path.samplePositions,
      elevations: smoothed,
      source: source,
      ascentMeters: ascent,
      descentMeters: descent,
    );
  }

  final double lengthMeters;

  /// Evenly spaced positions, one for each of [elevations].
  final List<LatLng> positions;
  final List<double> elevations;
  final ElevationSource source;
  final double ascentMeters;
  final double descentMeters;

  late final double lowestMeters = elevations.reduce(math.min);
  late final double highestMeters = elevations.reduce(math.max);

  double distanceAt(int index) =>
      lengthMeters * index / (elevations.length - 1);

  int indexAt(double distanceMeters) =>
      (distanceMeters / lengthMeters * (elevations.length - 1)).round().clamp(
        0,
        elevations.length - 1,
      );

  /// Moving average. With [keepEnds] the window stays centered by shrinking
  /// near both ends, so the first and last heights are exact; otherwise it is
  /// cut off there, so one noisy end reading does not count as a climb.
  static List<double> _smooth(
    List<double> values,
    int radius, {
    required bool keepEnds,
  }) {
    if (radius < 1) return List.of(values);
    final sums = [0.0];
    for (final value in values) {
      sums.add(sums.last + value);
    }
    return [
      for (var i = 0; i < values.length; i++)
        () {
          final after = values.length - 1 - i;
          final int shrunk = math.min(radius, math.min(i, after));
          final int from = i - (keepEnds ? shrunk : math.min(radius, i));
          final int to =
              i + (keepEnds ? shrunk : math.min<int>(radius, after)) + 1;
          return (sums[to] - sums[from]) / (to - from);
        }(),
    ];
  }

  /// Sums climbs and drops between turning points, ignoring reversals smaller
  /// than [minimumStep].
  static (double, double) _climb(List<double> values, double minimumStep) {
    var ascent = 0.0;
    var descent = 0.0;
    var pivot = values.first;
    var extreme = values.first;
    var direction = 0;
    void close() {
      if (direction > 0) ascent += extreme - pivot;
      if (direction < 0) descent += pivot - extreme;
    }

    for (final value in values) {
      if (direction == 0) {
        if ((value - pivot).abs() >= minimumStep) {
          direction = value > pivot ? 1 : -1;
          extreme = value;
        }
      } else if ((value - extreme) * direction > 0) {
        extreme = value;
      } else if ((extreme - value) * direction >= minimumStep) {
        close();
        pivot = extreme;
        extreme = value;
        direction = -direction;
      }
    }
    close();
    return (ascent, descent);
  }
}
