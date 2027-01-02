import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:trail_runner/services/navigation_monitor.dart';
import 'package:trail_runner/services/route_choice_map.dart';
import 'package:trail_runner/services/route_maneuver_planner.dart';
import 'package:trail_runner/services/trail_network.dart';

/// A point [east] and [north] meters from the equatorial test origin.
LatLng _at(double east, double north) => LatLng(north / 111320, east / 111320);

List<LatLng> _line(List<(double, double)> points) => [
  for (final (east, north) in points) _at(east, north),
];

TrailPolyline _way(
  List<(double, double)> points, {
  int level = 0,
  String structure = '',
  bool routable = true,
}) => TrailPolyline(
  points: _line(points),
  kind: 'path',
  level: level,
  structure: structure,
  routable: routable,
);

/// East for 100 m, then a 90 degree left bend north for 100 m.
const _bend = [(0.0, 0.0), (100.0, 0.0), (100.0, 100.0)];

List<RouteManeuver> _plan(
  List<(double, double)> route,
  List<TrailPolyline> ways,
) {
  final network = TrailNetwork(ways);
  return const RouteManeuverPlanner().plan(
    _line(route),
    junctions: network.junctions(),
    choices: RouteChoiceMap(network),
  );
}

void main() {
  group('quiet where the path only bends', () {
    test('a bend with no other way', () {
      expect(_plan(_bend, [_way(_bend)]), isEmpty);
    });

    test('a route drawn a few meters beside the way', () {
      expect(_plan(const [(0, 6), (94, 6), (94, 100)], [_way(_bend)]), isEmpty);
    });

    test('a bend where the map splits one path into two pieces', () {
      expect(
        _plan(_bend, [
          _way(const [(0, 0), (100, 0)]),
          _way(const [(100, 0), (100, 4)]),
          _way(const [(100, 4), (100, 100)]),
        ]),
        isEmpty,
      );
    });

    test('a bend covered twice by overlapping map tiles', () {
      expect(
        _plan(_bend, [
          _way(const [(0, 0), (100, 0), (100, 12)]),
          _way(const [(90, 0), (100, 0), (100, 100)]),
        ]),
        isEmpty,
      );
    });

    test('a switchback', () {
      const switchback = [(0.0, 0.0), (100.0, 0.0), (100.0, 5.0), (0.0, 8.0)];
      expect(_plan(switchback, [_way(switchback)]), isEmpty);
    });

    test('a bend under a bridge or beside a separate way', () {
      expect(
        _plan(_bend, [
          _way(_bend),
          _way(
            const [(95, -50), (95, 0), (95, 50)],
            level: 1,
            structure: 'bridge',
          ),
          _way(const [(0, -12), (112, -12), (112, 100)]),
        ]),
        isEmpty,
      );
    });
  });

  group('announced where there is another way', () {
    test('a turn at a mapped crossing', () {
      final maneuver = _plan(_bend, [
        _way(_bend),
        _way(const [(100, 0), (200, 0)]),
      ]).single;
      expect(maneuver.kind, ManeuverKind.turnLeft);
    });

    test('a turn where only a private way carries on', () {
      expect(
        _plan(_bend, [
          _way(_bend),
          _way(const [(100, 0), (150, 0)], routable: false),
        ]),
        hasLength(1),
      );
    });

    test('a side path that meets a way between its mapped points', () {
      final maneuver = _plan(_bend, [
        _way(const [(0, 0), (200, 0)]),
        _way(const [(100, 0.6), (100, 100)]),
      ]).single;
      expect(maneuver.kind, ManeuverKind.turnLeft);
    });

    test('a fork just after the bend', () {
      expect(
        _plan(_bend, [
          _way(_bend),
          _way(const [(100, 15), (160, 40)]),
        ]),
        hasLength(1),
      );
    });

    test('a path that continues over a bridge', () {
      expect(
        _plan(_bend, [
          _way(_bend),
          _way(const [(100, 0), (150, 0)], level: 1, structure: 'bridge'),
        ]),
        hasLength(1),
      );
    });

    test('a bend on a closed loop joined by another path', () {
      expect(
        _plan(
          const [(-100, 0), (0, 0), (0, 60)],
          [
            _way(const [(0, 0), (0, 60), (60, 60), (60, 0), (0, 0)]),
            _way(const [(-100, 0), (0, 0)]),
          ],
        ),
        hasLength(1),
      );
    });

    test('a turn off the mapped way onto an unmapped one', () {
      expect(
        _plan(_bend, [
          _way(const [(0, 0), (200, 0)]),
        ]),
        hasLength(1),
      );
    });

    test('turning back where the path carries on', () {
      final maneuver = _plan(
        const [(0, 0), (100, 0), (0, 0)],
        [
          _way(const [(0, 0), (200, 0)]),
        ],
      ).single;
      expect(maneuver.kind, ManeuverKind.uTurn);
    });

    test('a bend the map does not cover', () {
      expect(_plan(_bend, const []), hasLength(1));
      expect(
        _plan(_bend, [
          _way(const [(0, 500), (100, 500)]),
        ]),
        hasLength(1),
      );
    });
  });

  test('straight-on crossings stay in the plan unless left out', () {
    expect(
      _plan(
        const [(0, 0), (200, 0)],
        [
          _way(const [(0, 0), (100, 0), (200, 0)]),
          _way(const [(100, 0), (100, 100)]),
        ],
      ).single.kind,
      ManeuverKind.straight,
    );
  });

  test('a fork with two similar ways is kept when straight-on is silent', () {
    List<RouteManeuver> plan(List<(double, double)> branch) {
      final network = TrailNetwork([
        _way(const [(0, 0), (100, 0), (200, 10)]),
        _way(branch),
      ]);
      return const RouteManeuverPlanner().plan(
        _line(const [(0, 0), (100, 0), (200, 10)]),
        junctions: network.junctions(),
        choices: RouteChoiceMap(network),
        includeStraight: false,
      );
    }

    expect(plan(const [(100, 0), (200, -40)]), hasLength(1));
    expect(plan(const [(100, 0), (110, 100)]), isEmpty);
    expect(plan(const [(100, 0), (0, -20)]), isEmpty);
  });

  test('NAV-008 the monitor stays quiet on bends unless asked', () {
    final choices = RouteChoiceMap(TrailNetwork([_way(_bend)]));
    final route = _line(_bend);
    final monitor = NavigationMonitor();

    NavStatus update() =>
        monitor.update(_at(85, 0), route: route, choices: choices);

    final quiet = update();
    expect(quiet.triggered, NavAlert.none);
    expect(quiet.junctionAhead, isNull);

    monitor.config = monitor.config.copyWith(bendsEnabled: true);
    final announced = update();
    expect(announced.triggered, NavAlert.junction);
    expect(announced.junctionTurn, TurnDirection.left);
  });

  test('NAV-008 the monitor is quiet going straight on unless asked', () {
    final route = _line(const [(0, 0), (200, 0)]);
    final junctions = [_at(100, 0)];
    final monitor = NavigationMonitor();

    NavStatus update() =>
        monitor.update(_at(85, 0), route: route, junctions: junctions);

    final quiet = update();
    expect(quiet.triggered, NavAlert.none);
    expect(quiet.junctionAhead, isNull);

    monitor.config = monitor.config.copyWith(straightEnabled: true);
    final announced = update();
    expect(announced.triggered, NavAlert.junction);
    expect(announced.junctionTurn, TurnDirection.straight);
  });

  test('alert settings saved before these options stay quiet', () {
    final json = const NavAlertConfig().toJson()
      ..remove('bendsEnabled')
      ..remove('straightEnabled');
    final config = NavAlertConfig.fromJson(json);
    expect(config.bendsEnabled, isFalse);
    expect(config.straightEnabled, isFalse);
  });
}
