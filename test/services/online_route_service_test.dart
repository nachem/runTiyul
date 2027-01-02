import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:trail_runner/core/errors/app_failure.dart';
import 'package:trail_runner/core/geo/geo_bounds.dart';
import 'package:trail_runner/services/online_route_service.dart';
import 'package:trail_runner/services/osm_route_assembler.dart';

const _area = GeoBounds(north: 31.85, south: 31.7, east: 35.25, west: 35);

http.Response _json(List<Object?> elements, {String? remark}) =>
    http.Response.bytes(
      utf8.encode(jsonEncode({'elements': elements, 'remark': ?remark})),
      200,
    );

Map<String, Object?> _bounds(double lat, double lon, [double size = 0.01]) => {
  'minlat': lat,
  'minlon': lon,
  'maxlat': lat + size,
  'maxlon': lon + size,
};

Map<String, Object?> _way(List<(double, double)> points, {String role = ''}) =>
    {
      'type': 'way',
      'role': role,
      'geometry': [
        for (final (lat, lon) in points) {'lat': lat, 'lon': lon},
      ],
    };

void main() {
  group('RTE-013 area search', () {
    test('asks for the area, identifies the app, and names routes', () async {
      late http.Request sent;
      final service = OnlineRouteService(
        client: MockClient((request) async {
          sent = request;
          return _json([
            {
              'type': 'relation',
              'id': 1,
              'bounds': _bounds(31.84, 35.24),
              'tags': {'type': 'route', 'route': 'mtb', 'name': 'Far loop'},
            },
            {
              'type': 'relation',
              'id': 2,
              'bounds': _bounds(31.77, 35.12),
              'tags': {
                'type': 'route',
                'route': 'hiking',
                'osmc:symbol': 'blue:white:blue_stripe',
                'ref': '9340',
              },
            },
          ]);
        }),
      );

      final routes = (await service.routesInArea(_area)).valueOrNull!;

      expect(sent.bodyFields['data'], contains('(31.70000,35.00000,31.85000'));
      expect(sent.headers['User-Agent'], 'Runy/1.4');
      expect(routes.map((route) => route.name), [
        'Blue trail 9340',
        'Far loop',
      ]);
      expect(routes.map((route) => route.kind), [
        OnlineRouteKind.foot,
        OnlineRouteKind.cycling,
      ]);
    });

    test('refuses a large area without a request', () async {
      final service = OnlineRouteService(
        client: MockClient((_) async => fail('must not send')),
      );
      final result = await service.routesInArea(
        const GeoBounds(north: 33, south: 30, east: 36, west: 34),
      );
      expect(result.failureOrNull, isA<LimitExceededFailure>());
    });

    test('moves on from a busy server and remembers the answer', () async {
      final asked = <Uri>[];
      final service = OnlineRouteService(
        busyDelay: Duration.zero,
        endpoint: 'https://main.invalid/api',
        backup: 'https://backup.invalid/{region}/x',
        client: MockClient((request) async {
          asked.add(request.url);
          return asked.length == 1
              ? http.Response('busy', 504)
              : _json([
                  {
                    'type': 'relation',
                    'id': 1,
                    'tags': {'type': 'route', 'route': 'foot', 'name': 'A'},
                  },
                ]);
        }),
      );
      expect((await service.routesInArea(_area)).valueOrNull, hasLength(1));
      expect((await service.routesInArea(_area)).valueOrNull, hasLength(1));
      expect(asked.map((uri) => '$uri'), [
        'https://main.invalid/api',
        'https://backup.invalid/api-as/x',
      ]);
    });

    test('does not trust an empty answer from the regional backup', () async {
      final service = OnlineRouteService(
        busyDelay: Duration.zero,
        endpoint: 'https://main.invalid/api',
        client: MockClient(
          (request) async => request.url.host == 'main.invalid'
              ? http.Response('busy', 504)
              : _json([]),
        ),
      );
      final result = await service.routesInArea(_area);
      expect(result.failureOrNull?.message, contains('busy'));
    });

    test('picks the backup region', () {
      String region(double lat, double lon) =>
          OnlineRouteService.regionFor(LatLng(lat, lon));
      expect(region(32.08, 34.78), 'api-as');
      expect(region(47, 8), 'api');
      expect(region(40, -105), 'api-na');
      expect(region(-1, 37), 'api-af');
      expect(region(-37, 145), 'api-oc');
    });

    test('reports busy, partial, and unreadable answers as failures', () async {
      Future<AppFailure?> failure(http.Response response) async =>
          (await OnlineRouteService(
            busyDelay: Duration.zero,
            client: MockClient((_) async => response),
          ).routesInArea(_area)).failureOrNull;

      expect(
        (await failure(http.Response('', 504)))!.message,
        contains('busy'),
      );
      expect(
        await failure(_json([], remark: 'runtime error: Query timed out')),
        isA<NetworkFailure>(),
      );
      expect(
        await failure(http.Response('<html>', 200)),
        isA<ParsingFailure>(),
      );
    });
  });

  group('RTE-017 lines and details', () {
    test('splits lines at the area edge and reads full lengths', () async {
      late String query;
      final service = OnlineRouteService(
        client: MockClient((request) async {
          query = request.bodyFields['data']!;
          return _json([
            {
              'type': 'relation',
              'id': 1,
              'members': [
                {
                  'type': 'way',
                  'geometry': [
                    {'lat': 31.71, 'lon': 35.1},
                    {'lat': 31.72, 'lon': 35.1},
                    null,
                    {'lat': 31.74, 'lon': 35.1},
                    {'lat': 31.75, 'lon': 35.1},
                  ],
                },
                {'type': 'node', 'lat': 31.7, 'lon': 35.1},
                {'type': 'way', 'geometry': <Object?>[]},
              ],
            },
            {
              'type': 'route',
              'id': 1,
              'tags': {'length': '7089.322'},
            },
          ]);
        }),
      );
      const route = OnlineRoute(id: 1, name: 'A', kind: OnlineRouteKind.foot);
      final lines = (await service.lines([route], within: _area)).valueOrNull!;
      expect(query, contains('relation(id:1)'));
      expect(query, contains('geom(31.70000,35.00000'));
      expect(lines.pieces[1], hasLength(2));
      expect(lines.pieces[1]!.every((piece) => piece.length == 2), isTrue);
      expect(lines.lengths[1], closeTo(7089, 1));
    });

    test('describes what a route is', () async {
      final service = OnlineRouteService(
        client: MockClient(
          (_) async => _json([
            {
              'type': 'relation',
              'id': 1,
              'tags': {
                'type': 'route',
                'route': 'hiking',
                'network': 'lwn',
                'osmc:symbol': 'red:white:red_stripe',
                'ref': '9347',
                'name': 'Ridge',
                'roundtrip': 'yes',
                'description': 'Along the ridge',
              },
            },
          ]),
        ),
      );
      final route = (await service.routesInArea(_area)).valueOrNull!.single;
      expect(route.marking, 'red');
      expect(route.facts, {
        'Type': 'Hiking route',
        'Reach': 'Local',
        'Shape': 'Round trip',
        'Marking': 'Red',
        'Number': '9347',
        'About': 'Along the ridge',
      });
    });
  });

  group('RTE-013 name search', () {
    test('ranks an exact route name before nearer ones', () async {
      final service = OnlineRouteService(
        client: MockClient(
          (_) async => _json([
            for (final (id, lat, name) in [
              (1, 31.46, 'Ein Gedi lookout'),
              (2, 31.9, 'Ein Gedi'),
            ])
              {
                'type': 'relation',
                'id': id,
                'bounds': _bounds(lat, 35.39),
                'tags': {'type': 'route', 'route': 'hiking', 'name': name},
              },
          ]),
        ),
      );
      final routes = (await service.routesByName(
        'ein gedi',
        const LatLng(31.46, 35.39),
      )).valueOrNull!;
      expect(routes.map((route) => route.id), [2, 1]);
    });

    test('keeps places and nature areas, drops streets, and caches', () async {
      final asked = <Uri>[];
      Map<String, Object?> place(String kind, String type) => {
        'category': kind,
        'type': type,
        'name': 'Carmel',
        'display_name': 'Carmel, Somewhere',
        'boundingbox': ['32.6', '32.8', '34.9', '35.1'],
      };
      final service = OnlineRouteService(
        client: MockClient((request) async {
          asked.add(request.url);
          return http.Response(
            jsonEncode([
              place('highway', 'residential'),
              place('leisure', 'nature_reserve'),
            ]),
            200,
          );
        }),
      );
      final found = (await service.places(
        ' Carmel ',
        nearby: _area,
      )).valueOrNull!;
      expect(found.single.category, 'nature reserve');
      expect(found.single.bounds.north, 32.8);
      await service.places('Carmel', nearby: _area);
      expect(asked.single.queryParameters['q'], 'Carmel');
      expect(asked.single.queryParameters['viewbox'], '35.0,31.85,35.25,31.7');
    });

    test('treats query text literally', () async {
      late String query;
      final service = OnlineRouteService(
        client: MockClient((request) async {
          query = request.bodyFields['data']!;
          return _json([]);
        }),
      );
      await service.routesByName(r'a.b" c\', const LatLng(31.5, 35));
      // In the query a regex escape needs a doubled backslash.
      expect(query, contains(r'~"a\\.b\".*c\\\\",i]'));
    });

    test('needs two characters', () async {
      final service = OnlineRouteService(
        client: MockClient((_) async => fail('must not send')),
      );
      final result = await service.routesByName(' a ', const LatLng(31.5, 35));
      expect(result.failureOrNull, isA<ValidationFailure>());
    });
  });

  group('RTE-014 route assembly', () {
    List<List<LatLng>> assemble(List<Map<String, Object?>> members) =>
        const OsmRouteAssembler().assemble([
          {'type': 'relation', 'id': 1, 'members': members},
        ], rootId: 1);

    test('joins unordered and reversed ways into one line', () {
      final sections = assemble([
        _way([(31.01, 35), (31.02, 35)]),
        _way([(31.03, 35), (31.02, 35)]),
        _way([(31.01, 35), (31, 35)]),
      ]);
      expect(sections.single, const [
        LatLng(31, 35),
        LatLng(31.01, 35),
        LatLng(31.02, 35),
        LatLng(31.03, 35),
      ]);
    });

    test('keeps real gaps as separate sections, longest first', () {
      final sections = assemble([
        _way([(31, 35), (31.01, 35)]),
        _way([(31.05, 35), (31.09, 35)]),
      ]);
      expect(sections, hasLength(2));
      expect(sections.first.first, const LatLng(31.05, 35));
    });

    test('walks a closed loop from where the approach meets it', () {
      final sections = assemble([
        _way([(31, 35), (31.01, 35)]),
        _way([(31.02, 35), (31.01, 35), (31.01, 35.01), (31.02, 35)]),
      ]);
      expect(sections.single.first, const LatLng(31, 35));
      expect(sections.single.last, const LatLng(31.01, 35));
      expect(sections.single, hasLength(5));
    });

    test('skips alternatives and follows child relations once', () {
      final sections = const OsmRouteAssembler().assemble([
        {
          'type': 'relation',
          'id': 1,
          'members': [
            {'type': 'relation', 'ref': 2, 'role': ''},
            _way([(31, 35), (31, 35.05)], role: 'alternative'),
          ],
        },
        {
          'type': 'relation',
          'id': 2,
          'members': [
            _way([(31, 35), (31.01, 35)]),
            {'type': 'relation', 'ref': 1, 'role': ''},
          ],
        },
      ], rootId: 1);
      expect(sections.single, hasLength(2));
    });
  });
}
