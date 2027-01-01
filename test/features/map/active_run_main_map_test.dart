import 'dart:async';
import 'dart:io';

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

Position _position(int step) => Position(
  latitude: 31.8,
  longitude: 35.2 + step * 0.0002,
  timestamp: _start.add(Duration(seconds: step * 10)),
  accuracy: 3,
  altitude: 0,
  altitudeAccuracy: 3,
  heading: 90,
  headingAccuracy: 5,
  speed: 2,
  speedAccuracy: 0.2,
);

class _StreamLocationService extends LocationService {
  final controller = StreamController<Position>.broadcast();
  var subscriptions = 0;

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
      locations.controller.add(_position(step));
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

  testWidgets('main map has no run panel without an active run', (
    tester,
  ) async {
    await tester.pumpWidget(TrailRunnerApp(store: store));
    await tester.pump();
    expect(find.text('Controls'), findsNothing);
    expect(map(tester).followCurrentLocation, isNull);
  });
}
