import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:trail_runner/app/app.dart';
import 'package:trail_runner/app/app_store.dart';
import 'package:trail_runner/core/geo/geo_bounds.dart';
import 'package:trail_runner/data/app_database.dart';
import 'package:trail_runner/data/app_repository.dart';
import 'package:trail_runner/features/map/trail_map.dart';
import 'package:trail_runner/models/map_tracking.dart';
import 'package:trail_runner/models/offline_area.dart';
import 'package:trail_runner/models/run_activity.dart';
import 'package:trail_runner/models/trail_route.dart';
import 'package:trail_runner/services/location_service.dart';
import 'package:trail_runner/services/map_provider.dart';
import 'package:trail_runner/services/tile_store.dart';

const _provider = MapProviderConfig(
  id: 'test',
  urlTemplate: 'https://example.invalid/{z}/{x}/{y}.png',
  attribution: 'Test',
  offlineDownloadsAllowed: false,
  isDevelopmentOsmOverride: false,
);

final _start = DateTime.utc(2027, 1, 1, 8);

Position _position(int step, {double headingAccuracy = 5}) => Position(
  latitude: 31.8,
  longitude: 35.2 + step * 0.0002,
  timestamp: _start.add(Duration(seconds: step * 10)),
  accuracy: 3,
  altitude: 0,
  altitudeAccuracy: 3,
  heading: 90,
  headingAccuracy: headingAccuracy,
  speed: 2,
  speedAccuracy: 0.2,
);

class _StreamLocationService extends LocationService {
  final controller = StreamController<Position>.broadcast();
  var subscriptions = 0;
  var headingAccuracy = 5.0;

  @override
  Future<void> ensurePermission() async {}

  @override
  Future<Position> current() async => _position(0);

  @override
  Stream<Position> positions() {
    subscriptions++;
    return controller.stream;
  }
}

TrailRoute _route(String id, double latitude) => TrailRoute(
  id: id,
  name: 'Route $id',
  source: RouteSource.manual,
  createdAt: _start,
  updatedAt: _start,
  points: [
    RoutePoint(latitude: latitude, longitude: 35.20),
    RoutePoint(latitude: latitude, longitude: 35.21),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase database;
  late Directory tileDirectory;
  late _StreamLocationService locations;
  late AppStore store;

  setUp(() async {
    sqfliteFfiInit();
    database = AppDatabase(
      factory: databaseFactoryFfi,
      databasePath: inMemoryDatabasePath,
    );
    final repository = AppRepository(database);
    await repository.saveRoute(_route('active', 31.8));
    await repository.saveRoute(_route('other', 31.9));
    tileDirectory = await Directory.systemTemp.createTemp('active_run_map');
    locations = _StreamLocationService();
    store = await AppStore.forTesting(
      repository: repository,
      tileStore: await TileStore.at(tileDirectory),
      mapProvider: _provider,
      locationService: locations,
    );
    await store.setMapTileMode(MapTileMode.offline);
  });

  tearDown(() async {
    store.dispose();
    await locations.controller.close();
    await database.close();
    await tileDirectory.delete(recursive: true);
  });

  TrailRoute route(String id) => store.routes.firstWhere((r) => r.id == id);

  Future<void> startRun(WidgetTester tester, {String? routeId}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 740);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    store.selectRoute(routeId == null ? null : route(routeId));
    await tester.runAsync(store.startActivity);
    addTearDown(() => tester.runAsync(store.discardActivity));
    expect(store.activeActivity?.status, ActivityStatus.recording);
    await tester.pumpWidget(TrailRunnerApp(store: store, initialIndex: 2));
    await tester.pump();
  }

  Future<void> emit(WidgetTester tester, int step) async {
    await tester.runAsync(() async {
      locations.controller.add(
        _position(step, headingAccuracy: locations.headingAccuracy),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pump();
    await tester.pump();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pump();
    await tester.pump();
  }

  TrailMap map(WidgetTester tester) =>
      tester.widget<TrailMap>(find.byType(TrailMap));

  MapCamera camera(WidgetTester tester) =>
      tester.widget<FlutterMap>(find.byType(FlutterMap)).mapController!.camera;

  testWidgets('NAV-012 full map shows the run and keeps recording', (
    tester,
  ) async {
    await startRun(tester, routeId: 'active');
    await emit(tester, 0);
    await emit(tester, 1);
    final recordMapHeight = tester.getSize(find.byType(TrailMap)).height;
    final activityId = store.activeActivity!.id;

    await tap(tester, find.byKey(const ValueKey('open-full-map')));

    expect(find.text('Record activity'), findsNothing);
    expect(
      tester.getSize(find.byType(TrailMap)).height,
      greaterThan(recordMapHeight + 100),
    );
    expect(map(tester).route?.id, 'active');
    expect(map(tester).track, hasLength(2));

    // New fixes still extend the same run, and the camera follows the runner
    // without resetting a manual zoom.
    await tap(tester, find.byTooltip('Zoom in'));
    final zoom = camera(tester).zoom;
    await emit(tester, 2);
    await emit(tester, 3);
    expect(map(tester).track, hasLength(4));
    expect(camera(tester).zoom, zoom);
    expect(camera(tester).center.longitude, closeTo(35.2006, 0.00001));
    expect(store.activeActivity!.id, activityId);
    expect(store.activeActivity!.status, ActivityStatus.recording);
    expect(store.activeActivity!.distanceMeters, greaterThan(40));
    expect(locations.subscriptions, 1);

    await tap(tester, find.text('Controls'));
    expect(find.text('Finish'), findsOneWidget);
    expect(store.activeActivity!.status, ActivityStatus.recording);
    expect(tester.takeException(), isNull);
  });

  testWidgets('NAV-012 another route takes over until Show run', (
    tester,
  ) async {
    await startRun(tester, routeId: 'active');
    await emit(tester, 0);
    store.selectRoute(route('other'));
    await tap(tester, find.byIcon(Icons.map_outlined).last);

    expect(map(tester).route?.id, 'other');
    expect(map(tester).followCurrentLocation, isNull);
    await tap(tester, find.text('Show run'));

    expect(map(tester).route?.id, 'active');
    expect(map(tester).track, hasLength(1));
    expect(find.text('Show run'), findsNothing);
    expect(store.activeActivity!.status, ActivityStatus.recording);
  });

  testWidgets('NAV-012 Full map closes an offline preview of a free run', (
    tester,
  ) async {
    await startRun(tester);
    store.mapTileMode = MapTileMode.auto;
    await emit(tester, 0);
    store.previewOfflineArea(
      OfflineArea(
        id: 'area',
        name: 'Area',
        bounds: const GeoBounds(north: 32, south: 31.9, east: 35.1, west: 35),
        minZoom: 12,
        maxZoom: 14,
        providerId: 'test',
        status: OfflineAreaStatus.complete,
        totalTiles: 1,
        completedTiles: 1,
        actualBytes: 1,
        createdAt: _start,
        updatedAt: _start,
      ),
    );
    expect(store.mapShowsActiveRun, isFalse);
    await tester.pump();
    await tap(tester, find.byKey(const ValueKey('open-full-map')));

    expect(store.focusedOfflineArea, isNull);
    expect(store.mapTileMode, MapTileMode.auto);
    expect(map(tester).route, isNull);
    expect(map(tester).track.single, const LatLng(31.8, 35.2));
  });

  const followOn = 'Stop following current position';
  const followOff = 'Follow current position';

  void expectCentered(WidgetTester tester) {
    final center = camera(tester).center;
    expect(center.latitude, closeTo(store.currentLocation!.latitude, 1e-6));
    expect(center.longitude, closeTo(store.currentLocation!.longitude, 1e-6));
  }

  Future<void> openMap(WidgetTester tester, {required bool full}) async {
    await startRun(tester, routeId: 'active');
    await emit(tester, 0);
    await emit(tester, 1);
    if (full) await tap(tester, find.byKey(const ValueKey('open-full-map')));
    expectCentered(tester);
  }

  for (final full in [false, true]) {
    final name = full ? 'full map' : 'record map';

    testWidgets('NAV-005 $name: a nudge keeps following, a pan stops it', (
      tester,
    ) async {
      await openMap(tester, full: full);
      final center = tester.getCenter(find.byType(FlutterMap));

      var finger = await tester.startGesture(center);
      for (var i = 0; i < 5; i++) {
        await finger.moveBy(const Offset(-9, 0));
        await tester.pump(const Duration(milliseconds: 100));
      }
      await finger.up();
      await tester.pumpAndSettle();
      expect(store.recordingMapFollow, isTrue);
      expectCentered(tester);

      finger = await tester.startGesture(center);
      for (var i = 0; i < 15; i++) {
        await finger.moveBy(const Offset(-10, 0));
        await tester.pump(const Duration(milliseconds: 100));
      }
      await finger.up();
      await tester.pumpAndSettle();
      expect(store.recordingMapFollow, isFalse);
      final panned = camera(tester).center;
      await emit(tester, 2);
      expect(camera(tester).center, panned);

      await tester.ensureVisible(find.byTooltip(followOff));
      await tap(tester, find.byTooltip(followOff));
      expectCentered(tester);
      await emit(tester, 3);
      expectCentered(tester);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('NAV-005 $name: a pinch keeps following', (tester) async {
      await openMap(tester, full: full);
      final center = tester.getCenter(find.byType(FlutterMap));
      final zoom = camera(tester).zoom;

      // Fingers rarely land together, and they leave the screen moving.
      final first = await tester.startGesture(center - const Offset(20, 0));
      for (var i = 0; i < 3; i++) {
        await first.moveBy(
          const Offset(-14, 0),
          timeStamp: Duration(milliseconds: i * 16),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      final second = await tester.startGesture(
        center + const Offset(20, 0),
        pointer: 7,
      );
      for (var i = 3; i < 12; i++) {
        final time = Duration(milliseconds: i * 16);
        await first.moveBy(const Offset(-4, 10), timeStamp: time);
        await second.moveBy(const Offset(12, 10), timeStamp: time);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await first.up(timeStamp: const Duration(milliseconds: 192));
      await second.up(timeStamp: const Duration(milliseconds: 192));
      await tester.pumpAndSettle();

      expect(camera(tester).zoom, greaterThan(zoom));
      expect(store.recordingMapFollow, isTrue);
      expectCentered(tester);
    });

    testWidgets('NAV-005 $name: one button centers on the runner and follows', (
      tester,
    ) async {
      await openMap(tester, full: full);
      expect(find.byTooltip('Center on current location'), findsNothing);

      // Showing the whole route leaves the runner, so the button must say so.
      final fit = find.byTooltip('Fit route and content (adjust zoom)');
      await tester.ensureVisible(fit);
      await tap(tester, fit);
      expect(find.byTooltip(followOn), findsNothing);
      final fitted = camera(tester).center;
      await emit(tester, 2);
      expect(camera(tester).center, fitted);

      await tester.ensureVisible(find.byTooltip(followOff));
      await tap(tester, find.byTooltip(followOff));
      expectCentered(tester);
      await emit(tester, 3);
      expectCentered(tester);
    });

    testWidgets('NAV-013 $name: the runner points where they run', (
      tester,
    ) async {
      await openMap(tester, full: full);
      double screenAngle() {
        final arrow = find.byKey(const ValueKey('runner-direction'));
        final box = tester.renderObject<RenderBox>(arrow);
        final size = box.size;
        final tip = box.localToGlobal(Offset(size.width / 2, 0));
        final tail = box.localToGlobal(Offset(size.width / 2, size.height));
        final up = tip - tail;
        return (math.atan2(up.dx, -up.dy) * 180 / math.pi + 360) % 360;
      }

      // Running direction up: the arrow always points to the top.
      expect(screenAngle(), anyOf(closeTo(0, 0.5), closeTo(360, 0.5)));

      await tester.runAsync(
        () => store.setRecordingMapOrientation(MapOrientationMode.northUp),
      );
      await tester.pump();
      await tester.pump();
      expect(screenAngle(), closeTo(90, 0.5));
    });
  }

  testWidgets('NAV-013 shows a dot until the direction is known', (
    tester,
  ) async {
    await startRun(tester);
    locations.headingAccuracy = 0;
    await emit(tester, 0);
    expect(find.byKey(const ValueKey('runner-position')), findsOneWidget);
    expect(find.byKey(const ValueKey('runner-direction')), findsNothing);
    await emit(tester, 1);
    expect(find.byKey(const ValueKey('runner-direction')), findsOneWidget);
  });

  testWidgets('NAV-013 finds the direction of a slow walk without a compass', (
    tester,
  ) async {
    await startRun(tester);
    // 2.8 m every 3 seconds, each step too short to give a direction.
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(() async {
        locations.controller.add(
          Position(
            latitude: 31.8 - i * 0.000025,
            longitude: 35.2,
            timestamp: _start.add(Duration(seconds: i * 3)),
            accuracy: 3,
            altitude: 0,
            altitudeAccuracy: 3,
            heading: 0,
            headingAccuracy: 0,
            speed: 0.9,
            speedAccuracy: 0.2,
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
    }
    expect(store.currentCourseDegrees, closeTo(180, 1));
  });

  testWidgets('main map has no run panel without an active run', (
    tester,
  ) async {
    await tester.pumpWidget(TrailRunnerApp(store: store));
    await tester.pump();
    expect(find.text('Controls'), findsNothing);
    expect(map(tester).followCurrentLocation, isNull);
  });
}
