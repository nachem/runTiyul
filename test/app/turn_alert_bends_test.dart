import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:trail_runner/app/app_store.dart';
import 'package:trail_runner/data/app_database.dart';
import 'package:trail_runner/data/app_repository.dart';
import 'package:trail_runner/models/trail_route.dart';
import 'package:trail_runner/services/location_service.dart';
import 'package:trail_runner/services/map_provider.dart';
import 'package:trail_runner/services/navigation_alert_feedback.dart';
import 'package:trail_runner/services/navigation_monitor.dart';
import 'package:trail_runner/services/route_trail_builder.dart';
import 'package:trail_runner/services/tile_store.dart';
import 'package:trail_runner/services/trail_network.dart';

final _start = DateTime.utc(2027, 1, 1, 8);

/// A point [east] and [north] meters from the equatorial test origin.
LatLng _at(double east, double north) => LatLng(north / 111320, east / 111320);

/// Bends left at 100 m with no crossing, then right at 200 m at a crossing.
final _path = [_at(0, 0), _at(100, 0), _at(100, 100), _at(200, 100)];

class _Locations extends LocationService {
  final controller = StreamController<Position>.broadcast();

  @override
  Future<void> ensurePermission() async {}

  @override
  Stream<Position> positions() => controller.stream;
}

class _Builder extends RouteTrailBuilder {
  @override
  Future<TrailNetwork> networkNearPoint(
    LatLng point,
    String sourceUrl, {
    bool allowNetwork = true,
  }) async => TrailNetwork([
    TrailPolyline(points: _path, kind: 'path'),
    TrailPolyline(points: [_at(100, 100), _at(100, 200)], kind: 'path'),
  ]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase database;
  late Directory tiles;
  late _Locations locations;
  late AppStore store;
  late List<NavAlert> alerts;

  setUp(() async {
    sqfliteFfiInit();
    database = AppDatabase(
      factory: databaseFactoryFfi,
      databasePath: inMemoryDatabasePath,
    );
    final repository = AppRepository(database);
    await repository.saveRoute(
      TrailRoute(
        id: 'route',
        name: 'Route',
        source: RouteSource.manual,
        createdAt: _start,
        updatedAt: _start,
        points: [
          for (final point in _path)
            RoutePoint(latitude: point.latitude, longitude: point.longitude),
        ],
      ),
    );
    tiles = await Directory.systemTemp.createTemp('turn_alert_bends');
    locations = _Locations();
    alerts = [];
    store = await AppStore.forTesting(
      repository: repository,
      tileStore: await TileStore.at(tiles),
      mapProvider: const MapProviderConfig(
        id: 'test',
        urlTemplate: 'https://example.invalid/{z}/{x}/{y}.png',
        attribution: 'Test',
        offlineDownloadsAllowed: false,
        isDevelopmentOsmOverride: false,
        vectorSourceUrl: 'https://example.invalid/vector/{z}/{x}/{y}.pbf',
      ),
      locationService: locations,
      routeTrailBuilder: _Builder(),
      navigationAlertFeedback: NavigationAlertFeedback(
        haptic: (alert) async => alerts.add(alert),
        playTone: (_) async => true,
        speak: (_) async => true,
      ),
    );
    store.selectRoute(store.routes.single);
  });

  tearDown(() async {
    await store.discardActivity();
    store.dispose();
    await locations.controller.close();
    await database.close();
    await tiles.delete(recursive: true);
  });

  /// Runs the whole route in 5 m steps and returns where turn alerts fired.
  Future<List<int>> run() async {
    await store.startActivity();
    await pumpEventQueue();
    final fired = <int>[];
    for (var meters = 0; meters <= 300; meters += 5) {
      final along = meters.toDouble();
      final point = along <= 100
          ? _at(along, 0)
          : along <= 200
          ? _at(100, along - 100)
          : _at(along - 100, 100);
      final before = alerts.length;
      locations.controller.add(
        Position(
          latitude: point.latitude,
          longitude: point.longitude,
          timestamp: _start.add(Duration(seconds: meters ~/ 2)),
          accuracy: 4,
          altitude: 0,
          altitudeAccuracy: 1,
          heading: along > 100 && along <= 200 ? 0 : 90,
          headingAccuracy: 5,
          speed: 2,
          speedAccuracy: 0.2,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (alerts.skip(before).contains(NavAlert.junction)) fired.add(meters);
    }
    return fired;
  }

  test('a run alerts at the crossing and not at the plain bend', () async {
    final fired = await run();
    expect(fired, hasLength(2));
    expect(fired, everyElement(inInclusiveRange(175, 205)));
  });

  test('a run alerts at both when every bend is announced', () async {
    await store.setNavAlertConfig(
      store.navAlertConfig.copyWith(bendsEnabled: true),
    );
    final fired = await run();
    expect(fired, hasLength(4));
    expect(fired.take(2), everyElement(inInclusiveRange(75, 105)));
  });
}
