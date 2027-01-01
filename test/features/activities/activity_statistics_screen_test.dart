import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:trail_runner/app/app.dart';
import 'package:trail_runner/app/app_store.dart';
import 'package:trail_runner/data/app_database.dart';
import 'package:trail_runner/data/app_repository.dart';
import 'package:trail_runner/features/activities/activities_screen.dart';
import 'package:trail_runner/features/activities/speed_chart.dart';
import 'package:trail_runner/models/run_activity.dart';
import 'package:trail_runner/services/location_service.dart';
import 'package:trail_runner/services/map_provider.dart';
import 'package:trail_runner/services/tile_store.dart';

final _start = DateTime.utc(2027, 1, 1, 8);

class _StreamLocationService extends LocationService {
  final controller = StreamController<Position>.broadcast();

  @override
  Future<void> ensurePermission() async {}

  @override
  Future<Position> current() async => _position(0);

  @override
  Stream<Position> positions() => controller.stream;
}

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

/// About 3.4 km at a varying pace, with one marked lap.
RunActivity _finishedRun() {
  final samples = <ActivitySample>[];
  var longitude = 35.2;
  for (var i = 0; i < 600; i++) {
    if (i > 0) longitude += 0.00006 + 0.00002 * math.sin(i / 40);
    samples.add(
      ActivitySample(
        latitude: 31.8,
        longitude: longitude,
        recordedAt: _start.add(Duration(seconds: i * 2)),
        accuracy: 3,
        elapsed: Duration(seconds: i * 2),
      ),
    );
  }
  return RunActivity(
    id: 'finished',
    status: ActivityStatus.completed,
    startedAt: _start,
    endedAt: _start.add(const Duration(minutes: 20)),
    elapsed: const Duration(minutes: 20),
    distanceMeters: 3420,
    elevationGainMeters: 0,
    samples: samples,
    lapMarks: const [
      LapMark(elapsed: Duration(minutes: 9), distanceMeters: 1540),
    ],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase database;
  late AppRepository repository;
  late Directory tileDirectory;
  late _StreamLocationService locations;
  late AppStore store;

  setUp(() async {
    sqfliteFfiInit();
    database = AppDatabase(
      factory: databaseFactoryFfi,
      databasePath: inMemoryDatabasePath,
    );
    repository = AppRepository(database);
    tileDirectory = await Directory.systemTemp.createTemp('run_statistics');
    locations = _StreamLocationService();
    store = await AppStore.forTesting(
      repository: repository,
      tileStore: await TileStore.at(tileDirectory),
      mapProvider: const MapProviderConfig(
        id: 'test',
        urlTemplate: 'https://example.invalid/{z}/{x}/{y}.png',
        attribution: 'Test',
        offlineDownloadsAllowed: false,
        isDevelopmentOsmOverride: false,
      ),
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

  void usePhone(WidgetTester tester) {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 740);
    addTearDown(tester.view.reset);
  }

  testWidgets('ACT-011 Lap starts a new lap that is saved with the run', (
    tester,
  ) async {
    usePhone(tester);
    await tester.runAsync(store.startActivity);
    await tester.pumpWidget(TrailRunnerApp(store: store, initialIndex: 2));
    await tester.pump();
    Future<void> emit(int step) => tester.runAsync(() async {
      locations.controller.add(_position(step));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await emit(0);
    await emit(1);
    await tester.pump();
    expect(find.text('LAP 1'), findsOneWidget);

    // Too soon after the start: an accidental tap is ignored.
    await tester.tap(find.byKey(const ValueKey('mark-lap')));
    await tester.pump();
    expect(find.text('LAP 1'), findsOneWidget);

    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2200)),
    );
    await tester.tap(find.byKey(const ValueKey('mark-lap')));
    await tester.pump();
    expect(find.text('LAP 2'), findsOneWidget);
    await emit(2);
    await tester.pump();

    await tester.tap(find.byTooltip('Run statistics'));
    await tester.pumpAndSettle();
    expect(find.text('Moving time'), findsOneWidget);
    expect(find.text('My laps'), findsOneWidget);

    final saved = await tester.runAsync(() async {
      await store.finishActivity();
      return repository.loadActivities();
    });
    await tester.pump();
    expect(saved!.single.lapMarks.single.distanceMeters, closeTo(19, 1));
    expect(saved.single.samples.every((s) => s.elapsed != null), isTrue);
    expect(tester.takeException(), isNull);

    await tester.runAsync(() => store.deleteActivity(saved.single));
    final laps = await tester.runAsync(
      () async => (await database.database).query('activity_laps'),
    );
    expect(laps, isEmpty);
  });

  testWidgets('HIS-004 details show statistics, chart, and both lap views', (
    tester,
  ) async {
    usePhone(tester);
    await tester.pumpWidget(
      MaterialApp(
        home: ActivityDetailScreen(store: store, activity: _finishedRun()),
      ),
    );
    await tester.pump();
    for (final label in ['Average pace', 'Moving pace', 'Max speed']) {
      expect(find.text(label), findsOneWidget);
    }

    final list = find.byType(Scrollable).last;
    await tester.scrollUntilVisible(
      find.byType(SpeedChart),
      200,
      scrollable: list,
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Touch the chart for details'));
    await tester.pumpAndSettle();
    final chart = find.byKey(const ValueKey('speed-chart-plot'));
    await tester.tapAt(tester.getTopLeft(chart) + const Offset(150, 20));
    await tester.pump();
    expect(find.text('Touch the chart for details'), findsNothing);
    await tester.ensureVisible(find.text('Speed'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Speed'));
    await tester.pump();

    await tester.ensureVisible(find.text('Every 1 km'));
    await tester.pumpAndSettle();
    expect(find.text('1.54'), findsOneWidget);
    await tester.tap(find.text('Every 1 km'));
    await tester.pumpAndSettle();
    expect(find.text('1.54'), findsNothing);
    expect(find.text('1.00'), findsNWidgets(3));
    expect(find.byIcon(Icons.bolt), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
