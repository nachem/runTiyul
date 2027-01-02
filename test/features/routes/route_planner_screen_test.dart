import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:trail_runner/app/app_store.dart';
import 'package:trail_runner/core/geo/geo_bounds.dart';
import 'package:trail_runner/data/app_database.dart';
import 'package:trail_runner/data/app_repository.dart';
import 'package:trail_runner/features/map/map_screen.dart';
import 'package:trail_runner/features/map/trail_map.dart';
import 'package:trail_runner/features/routes/route_planner_screen.dart';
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
          'lat': '31.74',
          'lon': '35.14',
          'boundingbox': ['31.7', '31.8', '35.1', '35.2'],
        },
      ]),
      200,
    );
  }
  final query = request.bodyFields['data']!;
  final List<Object?> elements;
  if (query.contains('out skel geom')) {
    elements = [
      for (final id in [1, 2]) ...[
        {
          'type': 'relation',
          'id': id,
          'members': [_way(31.70, 31.80)],
        },
        {
          'type': 'route',
          'id': id,
          'tags': {'length': '11100'},
        },
      ],
    ];
  } else if (query.contains('out geom')) {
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
          'tags': {
            'type': 'route',
            'route': kind,
            'name': name,
            'network': 'lwn',
            'osmc:symbol': 'red:white:red_stripe',
          },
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
    tileDirectory = await Directory.systemTemp.createTemp('route_planner');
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
      MaterialApp(home: RoutePlannerScreen(store: store, startAtMapView: true)),
    );
    await tester.pumpAndSettle();
  }

  TrailMap map(WidgetTester tester) =>
      tester.widget<TrailMap>(find.byType(TrailMap));
  final search = find.byKey(const ValueKey('route-search-field'));
  final searchArea = find.byTooltip('Find routes in this area');

  Future<TrailRoute> save(WidgetTester tester) async {
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pumpAndSettle();
    return (await tester.runAsync(
      () => AppRepository(database).loadRoutes(),
    ))!.single;
  }

  testWidgets('RTE-013/014: finds a nature area, then a route, and saves it', (
    tester,
  ) async {
    await pump(tester);
    await tester.enterText(search, 'reserve');
    await tester.tap(find.byTooltip('Search by name'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Test Reserve'));
    await tester.pumpAndSettle();
    expect(map(tester).selection, isNotNull);
    expect(find.text('Bike Loop'), findsNothing);

    await tester.tap(find.text('Ridge Trail'));
    await tester.pumpAndSettle();
    expect(find.textContaining('comes in 2 pieces'), findsOneWidget);
    await tester.tap(find.text('Add to my route'));
    await tester.pumpAndSettle();
    expect(find.text('2.22 km \u2022 2 points'), findsOneWidget);

    final saved = await save(tester);
    expect(saved.name, 'Ridge Trail');
    expect(saved.source, RouteSource.online);
    expect(saved.points.map((point) => point.latitude), [31.70, 31.72]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('RTE-019: a searched place becomes the next point', (
    tester,
  ) async {
    await pump(tester);
    map(tester).onTap!(const LatLng(31.72, 35.12));
    await tester.pumpAndSettle();
    await tester.enterText(search, 'reserve');
    await tester.tap(find.byTooltip('Search by name'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(OutlinedButton, 'Add point'));
    await tester.pumpAndSettle();
    expect(map(tester).waypoints, const [
      LatLng(31.72, 35.12),
      LatLng(31.74, 35.14),
    ]);
    expect((await save(tester)).source, RouteSource.manual);
  });

  testWidgets('RTE-019: adds a dragged part after the first point', (
    tester,
  ) async {
    await pump(tester);
    map(tester).onTap!(const LatLng(31.705, 35.12));
    await tester.pumpAndSettle();
    await tester.tap(searchArea);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ridge Trail'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Part A to B'));
    await tester.pumpAndSettle();
    final a = find.byKey(const ValueKey('map-handle-A'));
    final b = find.byKey(const ValueKey('map-handle-B'));
    final center = map(tester).frame;
    final span = tester.getCenter(a).dy - tester.getCenter(b).dy;
    expect(span.abs(), greaterThan(60));
    await tester.drag(a, Offset(0, -span / 2));
    await tester.pumpAndSettle();
    expect(map(tester).frame, same(center), reason: 'the map stays put');
    final start = map(tester).handles.first.point;
    expect(start.longitude, closeTo(35.1, 1e-6));
    expect(start.latitude, closeTo(31.71, 0.003));

    // A tap moves the nearer end.
    map(tester).onTap!(const LatLng(31.719, 35.1));
    await tester.pumpAndSettle();
    expect(map(tester).handles.last.point.latitude, closeTo(31.719, 1e-6));
    await tester.tap(find.text('Add to my route'));
    await tester.pumpAndSettle();
    final points = map(tester).waypoints;
    expect(points.first, const LatLng(31.705, 35.12));
    expect(points[1].latitude, closeTo(start.latitude, 1e-9));
    expect(points.last.latitude, closeTo(31.719, 1e-6));
    expect(find.textContaining('1 direct segment'), findsOneWidget);

    await tester.tap(find.byTooltip('Undo route edit'));
    await tester.pumpAndSettle();
    expect(map(tester).waypoints, const [LatLng(31.705, 35.12)]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('RTE-019: the full map keeps its view and stays editable', (
    tester,
  ) async {
    await pump(tester);
    final state = tester.state(find.byType(TrailMap));
    await tester.tap(find.byTooltip('Full map'));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(TrailMap)).height, greaterThan(800));
    expect(tester.state(find.byType(TrailMap)), same(state));
    expect(search, findsNothing);
    map(tester).onTap!(const LatLng(31.72, 35.12));
    await tester.pumpAndSettle();
    map(tester).onTap!(const LatLng(31.73, 35.12));
    await tester.pumpAndSettle();
    expect(find.text('1.11 km \u2022 2 points'), findsOneWidget);
    await tester.tap(find.byTooltip('Undo route edit'));
    await tester.pumpAndSettle();
    expect(map(tester).waypoints, hasLength(1));

    // Back leaves the full map, not the planner.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(search, findsOneWidget);
    expect(map(tester).waypoints, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('RTE-019: fits a small phone with the keyboard open', (
    tester,
  ) async {
    await pump(tester);
    tester.view.physicalSize = const Size(320, 568);
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    tester.view.resetViewInsets();
    await tester.tap(searchArea);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Ridge Trail'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ridge Trail'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Full map'));
    await tester.pumpAndSettle();
    expect(find.text('Add to my route'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('RTE-018: main map shows the routes in view when turned on', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(430, 932);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: MapScreen(store: store)));
    await tester.pumpAndSettle();
    final layer = find.byKey(const ValueKey('found-routes'));
    expect(layer, findsNothing);

    store.onlineRouteLayer.show(
      store.visibleMapBounds!,
      13,
      allowNetwork: true,
    );
    await tester.tap(find.byTooltip('Show online routes on the map'));
    await tester.pumpAndSettle();
    expect(layer, findsOneWidget);
    expect(find.text('1 route. Tap one for details.'), findsOneWidget);

    await tester.tap(find.byTooltip('Hide online routes'));
    await tester.pumpAndSettle();
    expect(layer, findsNothing);
  });

  testWidgets('RTE-017: draws found routes and opens the tapped one', (
    tester,
  ) async {
    await pump(tester);
    await tester.tap(searchArea);
    await tester.pumpAndSettle();
    expect(map(tester).foundRoutes.single.color, Colors.red.shade700);
    expect(find.text('11.10 km'), findsOneWidget);
    expect(
      find.text('Hiking route \u2022 Local \u2022 Red marking'),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.hiking), findsOneWidget);

    // Two routes share the trail, so the tap asks which one.
    await tester.tap(find.text('Cycling'));
    await tester.pumpAndSettle();
    expect(map(tester).foundRoutes, hasLength(2));
    map(tester).onTap!(const LatLng(31.75, 35.1001));
    await tester.pumpAndSettle();
    expect(find.text('Routes on this trail'), findsOneWidget);
    // Closing the question adds nothing.
    await tester.tapAt(const Offset(200, 40));
    await tester.pumpAndSettle();
    expect(map(tester).waypoints, isEmpty);
    map(tester).onTap!(const LatLng(31.75, 35.1001));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ridge Trail').last);
    await tester.pumpAndSettle();
    expect(map(tester).foundRoutes.last.emphasized, isTrue);
    expect(
      find.text('2.22 km \u2022 Hiking route \u2022 Local'),
      findsOneWidget,
    );
    await tester.scrollUntilVisible(
      find.text('Marking'),
      80,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.tap(find.text('Back to results'));
    await tester.pumpAndSettle();

    // Away from every line a tap adds a point.
    map(tester).onTap!(const LatLng(31.75, 35.19));
    await tester.pumpAndSettle();
    expect(map(tester).waypoints, const [LatLng(31.75, 35.19)]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('RTE-013: cycling routes appear only when asked for', (
    tester,
  ) async {
    await pump(tester);
    await tester.tap(searchArea);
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
    await tester.tap(searchArea);
    await tester.pumpAndSettle();
    expect(find.textContaining('Offline mode'), findsOneWidget);
    expect(find.text('Ridge Trail'), findsNothing);
  });
}
