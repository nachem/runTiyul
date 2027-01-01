import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:trail_runner/app/app_store.dart';
import 'package:trail_runner/core/geo/geo_bounds.dart';
import 'package:trail_runner/data/app_database.dart';
import 'package:trail_runner/data/app_repository.dart';
import 'package:trail_runner/features/map/trail_map.dart';
import 'package:trail_runner/features/routes/online_routes_screen.dart';
import 'package:trail_runner/models/trail_route.dart';
import 'package:trail_runner/services/map_provider.dart';
import 'package:trail_runner/services/online_route_service.dart';
import 'package:trail_runner/services/tile_store.dart';

const _provider = MapProviderConfig(
  id: 'test',
  urlTemplate: 'https://example.invalid/{z}/{x}/{y}.png',
  attribution: 'Test',
  offlineDownloadsAllowed: false,
  isDevelopmentOsmOverride: false,
);

const _box = {'minlat': 31.7, 'minlon': 35.1, 'maxlat': 31.8, 'maxlon': 35.2};

Map<String, Object?> _way(double from, double to) => {
  'type': 'way',
  'role': '',
  'geometry': [
    {'lat': from, 'lon': 35.1},
    {'lat': to, 'lon': 35.1},
  ],
};

/// Answers like Overpass: geometry for a download, a place for a name search,
/// and two routes for an area search.
Future<http.Response> _answer(http.Request request) async {
  if (request.method == 'GET') {
    return http.Response(
      jsonEncode([
        {
          'category': 'leisure',
          'type': 'nature_reserve',
          'name': 'Test Reserve',
          'display_name': 'Test Reserve, Somewhere',
          'boundingbox': ['31.7', '31.8', '35.1', '35.2'],
        },
      ]),
      200,
    );
  }
  final query = request.bodyFields['data']!;
  final List<Object?> elements;
  if (query.contains('out geom')) {
    elements = [
      {
        'type': 'relation',
        'id': 1,
        'members': [_way(31.70, 31.72), _way(31.75, 31.76)],
      },
    ];
  } else {
    elements = [
      for (final (id, kind, name) in [
        (1, 'hiking', 'Ridge Trail'),
        (2, 'mtb', 'Bike Loop'),
      ])
        {
          'type': 'relation',
          'id': id,
          'bounds': _box,
          'tags': {'type': 'route', 'route': kind, 'name': name},
        },
    ];
  }
  return http.Response(jsonEncode({'elements': elements}), 200);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppDatabase database;
  late Directory tileDirectory;
  late AppStore store;

  setUp(() async {
    sqfliteFfiInit();
    database = AppDatabase(
      factory: databaseFactoryFfi,
      databasePath: inMemoryDatabasePath,
    );
    tileDirectory = await Directory.systemTemp.createTemp('online_routes');
    store = await AppStore.forTesting(
      repository: AppRepository(database),
      tileStore: await TileStore.at(tileDirectory),
      mapProvider: _provider,
      onlineRoutes: OnlineRouteService(client: MockClient(_answer)),
    );
    // The online tile layer asks for a cache folder.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => tileDirectory.path,
        );
    store.visibleMapBounds = const GeoBounds(
      north: 31.8,
      south: 31.7,
      east: 35.2,
      west: 35.1,
    );
  });

  tearDown(() async {
    store.dispose();
    await database.close();
    await tileDirectory.delete(recursive: true);
  });

  Future<void> pump(WidgetTester tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(430, 932);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(home: OnlineRoutesScreen(store: store)),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('RTE-013/014: finds a nature area, then a route, and saves it', (
    tester,
  ) async {
    await pump(tester);
    await tester.enterText(find.byType(TextField), 'reserve');
    await tester.tap(find.byTooltip('Search by name'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Test Reserve'));
    await tester.pumpAndSettle();
    expect(tester.widget<TrailMap>(find.byType(TrailMap)).selection, isNotNull);
    expect(find.text('Bike Loop'), findsNothing);

    await tester.tap(find.text('Ridge Trail'));
    await tester.pumpAndSettle();
    expect(find.textContaining('comes in 2 parts'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.text('Save route'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();

    expect(find.text('Saved "Ridge Trail" to your routes.'), findsOneWidget);
    final saved = (await tester.runAsync(
      () => AppRepository(database).loadRoutes(),
    ))!.single;
    expect(saved.source, RouteSource.online);
    expect(saved.points.map((point) => point.latitude), [31.70, 31.72]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('RTE-013: cycling routes appear only when asked for', (
    tester,
  ) async {
    await pump(tester);
    await tester.tap(find.text('Search this area'));
    await tester.pumpAndSettle();
    expect(find.text('Bike Loop'), findsNothing);
    await tester.tap(find.text('Cycling'));
    await tester.pumpAndSettle();
    expect(find.text('Bike Loop'), findsOneWidget);
  });

  testWidgets('RTE-013: Offline mode sends nothing and says why', (
    tester,
  ) async {
    store.mapTileMode = MapTileMode.offline;
    await pump(tester);
    await tester.tap(find.text('Search this area'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Offline mode'), findsOneWidget);
    expect(find.text('Ridge Trail'), findsNothing);
  });
}
