import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import 'trail_network.dart';

typedef _Xy = ({double x, double y});

/// A mapped way passing a queried point: where it passes, and how closely.
typedef _Touch = ({
  TrailPolyline way,
  List<_Xy> points,
  int segment,
  _Xy at,
  double distance,
});

/// Answers whether a runner following a route has another mapped way to take at
/// a bend. Bends where the path merely curves need no turn alert.
///
/// Ways closed to the public count too: a runner sees them and can take them by
/// mistake, so a turn beside one still needs an alert.
///
/// Only the ways around the queried bend are examined, so building one for
/// every loaded [TrailNetwork] is cheap.
class RouteChoiceMap {
  RouteChoiceMap(TrailNetwork network)
    : _origin = network.trails.isEmpty || network.trails.first.points.isEmpty
          ? const LatLng(0, 0)
          : network.trails.first.points.first {
    _metersPerLongitude =
        _metersPerLatitude *
        math.max(0.01, math.cos(_origin.latitude * math.pi / 180));
    for (final way in network.trails) {
      if (way.points.length < 2) continue;
      final points = way.points.map(_project).toList(growable: false);
      final index = _ways.length;
      _ways.add((way: way, points: points));
      for (var segment = 0; segment + 1 < points.length; segment++) {
        final a = points[segment];
        final b = points[segment + 1];
        for (
          var x = _cell(math.min(a.x, b.x));
          x <= _cell(math.max(a.x, b.x));
          x++
        ) {
          for (
            var y = _cell(math.min(a.y, b.y));
            y <= _cell(math.max(a.y, b.y));
            y++
          ) {
            _segments.putIfAbsent((x, y), () => []).add((index, segment));
          }
        }
      }
    }
  }

  static const double _metersPerLatitude = 111320;
  static const double _cellMeters = 50;

  /// Ways this close at a point are connected there. Vector tiles round
  /// coordinates to roughly half a meter and can drop a shared vertex.
  static const double _touchMeters = 2;

  /// A route farther than this from any way is not covered by the map.
  static const double _matchMeters = 15;
  static const double _crossingRadiusMeters = 25;
  static const double _crossingArmMeters = 15;
  static const double _minimumArmMeters = 3;
  static const double _followedArmMeters = 30;
  static const double _followedToleranceMeters = 8;
  static const int _maximumJoins = 4;

  /// Exits this close in direction to the route are easy to confuse with it.
  static const double _forkAngleDegrees = 50;
  static const double _forkArmMeters = 10;

  final LatLng _origin;
  late final double _metersPerLongitude;
  final List<({TrailPolyline way, List<_Xy> points})> _ways = [];
  final Map<(int, int), List<(int, int)>> _segments = {};

  /// Whether the map shows that [route] has no alternative at its bend at
  /// [bend]: it follows a mapped way, nothing else meets that way nearby, and
  /// the way itself bends with the route.
  ///
  /// Returns false when the area is unmapped, because silence there could hide
  /// a real turn.
  bool isOnlyWayOnward(List<LatLng> route, LatLng bend) {
    final point = _project(bend);
    _Touch? nearest;
    for (final touch in _touches(point, _matchMeters)) {
      if (nearest == null || touch.distance < nearest.distance) nearest = touch;
    }
    if (nearest == null) return false;

    final path = _near(route, point, 2 * _followedArmMeters + _matchMeters);
    final level = nearest.way.routingLevel;
    final arms = _arms(nearest.at, level, false, _followedArmMeters);
    final followed = nearest.distance + _followedToleranceMeters;
    for (final arm in arms) {
      if (_distanceTo(arm.last, path) > followed) return false;
    }

    final checked = <(int, int, String, bool)>{};
    for (final (wayIndex, segment) in _segmentsNear(
      nearest.at,
      _crossingRadiusMeters,
    )) {
      final (:way, :points) = _ways[wayIndex];
      for (final vertex in [segment, segment + 1]) {
        final node = points[vertex];
        final isEnd = vertex == 0 || vertex == points.length - 1;
        if (!checked.add((
          node.x.round(),
          node.y.round(),
          way.routingLevel,
          isEnd,
        ))) {
          continue;
        }
        if (_between(node, nearest.at) > _crossingRadiusMeters ||
            _distanceTo(node, path) > followed) {
          continue;
        }
        final exits = _arms(
          node,
          way.routingLevel,
          isEnd,
          _crossingArmMeters,
        ).where((arm) => _length(arm) >= _minimumArmMeters);
        if (exits.length >= 3) return false;
      }
    }
    return true;
  }

  /// Whether another way leaves the crossing at [point] in nearly the
  /// direction the route takes, [bearingDegrees]. "Straight on" is then not
  /// obvious, even though the route does not turn.
  bool hasSimilarExit(LatLng point, double bearingDegrees) {
    final center = _project(point);
    final checked = <(int, int, String)>{};
    for (final touch in _touches(center, _matchMeters)) {
      for (final node in [touch.at, ...touch.points]) {
        if (_between(node, center) > _matchMeters ||
            !checked.add((
              node.x.round(),
              node.y.round(),
              touch.way.routingLevel,
            ))) {
          continue;
        }
        final exits = _arms(
          node,
          touch.way.routingLevel,
          false,
          _crossingArmMeters,
        ).where((arm) => _length(arm) >= _forkArmMeters).toList();
        if (exits.length < 3) continue;
        final similar = exits.where((arm) {
          final bearing =
              math.atan2(arm.last.x - node.x, arm.last.y - node.y) *
              180 /
              math.pi;
          final difference = (bearing - bearingDegrees) % 360;
          return math.min(difference, 360 - difference) <= _forkAngleDegrees;
        });
        // One of them is the route itself.
        if (similar.length >= 2) return true;
      }
    }
    return false;
  }

  /// The distinct directions leading away from [node], each walked for up to
  /// [meters]. Overlapping copies of one way, as neighboring tiles contain,
  /// count once.
  List<List<_Xy>> _arms(
    _Xy node,
    String level,
    bool isEnd,
    double meters, [
    int joins = 0,
  ]) {
    final arms = <List<_Xy>>[];
    for (final touch in _touches(node, _touchMeters)) {
      // Ways on different levels meet only where one of them ends, such as a
      // path reaching a bridge. Otherwise one passes over the other.
      final touchesEnd =
          _between(touch.at, touch.points.first) < 0.5 ||
          _between(touch.at, touch.points.last) < 0.5;
      if (touch.way.routingLevel != level && !isEnd && !touchesEnd) continue;
      for (final forward in [true, false]) {
        final arm = _walk(touch, forward, meters);
        final length = _length(arm);
        if (length < 0.5) continue;
        if (length < meters - 0.5 && joins < _maximumJoins) {
          for (final next in _arms(
            arm.last,
            touch.way.routingLevel,
            true,
            meters - length,
            joins + 1,
          )) {
            if (_distanceTo(next.last, arm) > _touchMeters) {
              arm.addAll(next);
              break;
            }
          }
        }
        arms.add(arm);
      }
    }
    arms.sort((left, right) => _length(right).compareTo(_length(left)));
    final distinct = <List<_Xy>>[];
    for (final arm in arms) {
      if (distinct.every(
        (other) => _distanceTo(arm.last, other) > _touchMeters,
      )) {
        distinct.add(arm);
      }
    }
    return distinct;
  }

  List<_Xy> _walk(_Touch touch, bool forward, double meters) {
    final path = [touch.at];
    var remaining = meters;
    var index = forward ? touch.segment + 1 : touch.segment;
    while (index >= 0 && index < touch.points.length) {
      final next = touch.points[index];
      final step = _between(path.last, next);
      if (step >= remaining) {
        final fraction = step == 0 ? 0.0 : remaining / step;
        path.add((
          x: path.last.x + (next.x - path.last.x) * fraction,
          y: path.last.y + (next.y - path.last.y) * fraction,
        ));
        break;
      }
      if (step > 0) path.add(next);
      remaining -= step;
      index += forward ? 1 : -1;
    }
    return path;
  }

  /// Ways within [meters] of [point], once for each separate pass.
  List<_Touch> _touches(_Xy point, double meters) {
    final touches = <_Touch>[];
    final nearby = _segmentsNear(point, meters).toList()
      ..sort(
        (left, right) => left.$1 != right.$1
            ? left.$1.compareTo(right.$1)
            : left.$2.compareTo(right.$2),
      );
    (int, int)? previous;
    for (final (wayIndex, segment) in nearby) {
      final (:way, :points) = _ways[wayIndex];
      final at = _closest(point, points[segment], points[segment + 1]);
      final distance = _between(point, at);
      if (distance > meters) continue;
      final _Touch touch = (
        way: way,
        points: points,
        segment: segment,
        at: at,
        distance: distance,
      );
      final samePass = previous == (wayIndex, segment - 1);
      previous = (wayIndex, segment);
      if (!samePass) {
        touches.add(touch);
      } else if (distance < touches.last.distance) {
        touches.last = touch;
      }
    }
    return touches;
  }

  Set<(int, int)> _segmentsNear(_Xy point, double meters) => {
    for (var x = _cell(point.x - meters); x <= _cell(point.x + meters); x++)
      for (var y = _cell(point.y - meters); y <= _cell(point.y + meters); y++)
        ...?_segments[(x, y)],
  };

  /// The pieces of [route] passing within [meters] of [point].
  List<_Xy> _near(List<LatLng> route, _Xy point, double meters) {
    final path = <_Xy>[];
    for (var index = 0; index + 1 < route.length; index++) {
      final a = _project(route[index]);
      final b = _project(route[index + 1]);
      if (_between(point, _closest(point, a, b)) > meters) continue;
      if (path.isEmpty || path.last != a) path.add(a);
      path.add(b);
    }
    return path;
  }

  _Xy _project(LatLng point) => (
    x: (point.longitude - _origin.longitude) * _metersPerLongitude,
    y: (point.latitude - _origin.latitude) * _metersPerLatitude,
  );

  static int _cell(double meters) => (meters / _cellMeters).floor();

  static double _between(_Xy a, _Xy b) {
    final dx = a.x - b.x;
    final dy = a.y - b.y;
    return math.sqrt(dx * dx + dy * dy);
  }

  static _Xy _closest(_Xy point, _Xy a, _Xy b) {
    final dx = b.x - a.x;
    final dy = b.y - a.y;
    final squared = dx * dx + dy * dy;
    if (squared == 0) return a;
    final t = (((point.x - a.x) * dx + (point.y - a.y) * dy) / squared).clamp(
      0.0,
      1.0,
    );
    return (x: a.x + dx * t, y: a.y + dy * t);
  }

  static double _distanceTo(_Xy point, List<_Xy> path) {
    if (path.length == 1) return _between(point, path.single);
    var best = double.infinity;
    for (var index = 0; index + 1 < path.length; index++) {
      best = math.min(
        best,
        _between(point, _closest(point, path[index], path[index + 1])),
      );
    }
    return best;
  }

  static double _length(List<_Xy> path) {
    var total = 0.0;
    for (var index = 1; index < path.length; index++) {
      total += _between(path[index - 1], path[index]);
    }
    return total;
  }
}
