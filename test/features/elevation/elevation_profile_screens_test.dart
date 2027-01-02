import 'dart:io';

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:trail_runner/app/app_store.dart';
import 'package:trail_runner/data/app_database.dart';
import 'package:trail_runner/data/app_repository.dart';
import 'package:trail_runner/features/activities/activities_screen.dart';
import 'package:trail_runner/features/routes/routes_screen.dart';
import 'package:trail_runner/models/run_activity.dart';
import 'package:trail_runner/models/trail_route.dart';
import 'package:trail_runner/services/map_provider.dart';
import 'package:trail_runner/services/tile_store.dart';

final _start = DateTime.utc(2027);

TrailRoute _route({required bool heights}) => TrailRoute(
  id: 'route',
  name: 'Ridge',
  source: RouteSource.gpx,
  createdAt: _start,
  updatedAt: _start,
  points: [
    for (var i = 0; i < 100; i++)
      RoutePoint(
        latitude: 31.3 + i * 0.0002,
        longitude: 35.3,
        elevation: heights ? 100.0 + i : null,
      ),
  ],
);

final _run = RunActivity(
  id: 'run',
  status: ActivityStatus.completed,
  startedAt: _start,
  elapsed: const Duration(minutes: 12),
  distanceMeters: 2200,
  elevationGainMeters: 480,
  samples: [
    for (var i = 0; i < 100; i++)
      ActivitySample(
        latitude: 31.3 + i * 0.0002,
        longitude: 35.3,
        recordedAt: _start.add(Duration(seconds: i * 7)),
        accuracy: 5,
        altitude: 300.0 - i,
      ),
  ],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase database;
  late Directory directory;
  late AppStore store;

  setUp(() async {
    sqfliteFfiInit();
    database = AppDatabase(
      factory: databaseFactoryFfi,
      databasePath: inMemoryDatabasePath,
    );
    directory = await Directory.systemTemp.createTemp('profile_screens');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
    store = await AppStore.forTesting(
      repository: AppRepository(database),
      tileStore: await TileStore.at(directory),
      mapProvider: const MapProviderConfig(
        id: 'test',
        urlTemplate: 'https://example.invalid/{z}/{x}/{y}.png',
        attribution: 'Test',
        offlineDownloadsAllowed: false,
        isDevelopmentOsmOverride: false,
      ),
    );
  });

  tearDown(() async {
    store.dispose();
    await database.close();
    await directory.delete(recursive: true);
  });

  Future<void> show(WidgetTester tester, Widget screen, Size size) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: screen));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  for (final size in const [Size(360, 740), Size(740, 360)]) {
    testWidgets('a route shows its heights at $size', (tester) async {
      await show(
        tester,
        RouteDetailScreen(
          store: store,
          route: _route(heights: true),
          onStart: () {},
        ),
        size,
      );
      expect(find.text('Ascent'), findsOneWidget);
      expect(find.byType(LineChart), findsOneWidget);
      expect(find.text('Heights from the route file'), findsOneWidget);
    });

    testWidgets('a run shows its heights at $size', (tester) async {
      await show(
        tester,
        ActivityDetailScreen(store: store, activity: _run),
        size,
      );
      await tester.scrollUntilVisible(
        find.textContaining('Heights from phone GPS'),
        80,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.byType(LineChart), findsOneWidget);
      expect(find.text('Elevation gain'), findsNothing);
    });
  }

  testWidgets('touching the chart marks the place on the map', (tester) async {
    await show(
      tester,
      RouteDetailScreen(
        store: store,
        route: _route(heights: true),
        onStart: () {},
      ),
      const Size(400, 1000),
    );
    const marker = ValueKey('map-highlight-marker');
    expect(find.byKey(marker), findsNothing);

    final touch = await tester.startGesture(
      tester.getCenter(find.byType(LineChart)),
    );
    await tester.pump(const Duration(milliseconds: 600));
    await touch.moveBy(const Offset(30, 0));
    await tester.pump();
    expect(find.byKey(marker), findsOneWidget);

    await touch.up();
    await tester.pump();
    expect(find.byKey(marker), findsNothing);
  });

  testWidgets('missing heights are explained, not shown as zero', (
    tester,
  ) async {
    await show(
      tester,
      RouteDetailScreen(
        store: store,
        route: _route(heights: false),
        onStart: () {},
      ),
      const Size(400, 800),
    );
    expect(find.textContaining('not on this phone yet'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.byType(LineChart), findsNothing);
  });
}
