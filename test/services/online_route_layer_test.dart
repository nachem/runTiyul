import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:trail_runner/core/geo/geo_bounds.dart';
import 'package:trail_runner/services/online_route_layer.dart';
import 'package:trail_runner/services/online_route_service.dart';

const _view = GeoBounds(north: 31.8, south: 31.7, east: 35.2, west: 35.1);

OnlineRoute _route(int id, RouteReach reach) => OnlineRoute(
  id: id,
  name: 'Route $id',
  kind: OnlineRouteKind.foot,
  reach: reach,
);

void main() {
  group('RTE-018 selection', () {
    final routes = [
      for (var id = 1; id <= 60; id++)
        _route(id, id == 60 ? RouteReach.national : RouteReach.local),
    ];
    final lines = RouteLines(
      pieces: {
        for (final route in routes)
          route.id: [
            [const LatLng(31.71, 35.11), const LatLng(31.72, 35.12)],
          ],
      },
      lengths: {for (final route in routes) route.id: route.id * 1000.0},
    );

    test('draws fewer routes when zoomed out and all when zoomed in', () {
      int shown(double zoom) =>
          selectRoutesForZoom(routes, lines, zoom: zoom).routes.length;
      expect([9, 11, 12.5, 13.5, 14].map((z) => shown(z.toDouble())), [
        8,
        15,
        25,
        40,
        60,
      ]);
    });

    test('keeps far-reaching routes first, then the longest', () {
      final result = selectRoutesForZoom(routes, lines, zoom: 9);
      expect(result.routes.take(3).map((r) => r.id), [60, 59, 58]);
      expect(result.hidden, 52);
    });

    test('leaves out routes outside the view', () {
      const away = GeoBounds(north: 32.8, south: 32.7, east: 35.2, west: 35.1);
      final result = selectRoutesForZoom(routes, lines, zoom: 14, view: away);
      expect(result.routes, isEmpty);
      expect(result.hidden, 0);
    });
  });

  group('RTE-018 layer', () {
    late List<String> queries;
    late OnlineRouteLayer layer;

    setUp(() {
      queries = [];
      layer = OnlineRouteLayer(
        OnlineRouteService(
          client: MockClient((request) async {
            final query = request.bodyFields['data']!;
            queries.add(query);
            return http.Response(
              jsonEncode({
                'elements': [
                  for (final (id, kind) in [(1, 'hiking'), (2, 'mtb')])
                    if (!query.contains('skel'))
                      {
                        'type': 'relation',
                        'id': id,
                        'tags': {
                          'type': 'route',
                          'route': kind,
                          'name': 'Route $id',
                        },
                      }
                    else if (id == 1)
                      {
                        'type': 'relation',
                        'id': id,
                        'members': [
                          {
                            'type': 'way',
                            'role': '',
                            'geometry': [
                              {'lat': 31.71, 'lon': 35.11},
                              {'lat': 31.75, 'lon': 35.15},
                            ],
                          },
                        ],
                      },
                ],
              }),
              200,
            );
          }),
        ),
        settleDelay: Duration.zero,
      );
    });
    tearDown(() => layer.dispose());

    test('asks nothing until it is turned on, then loads the view', () async {
      layer.show(_view, 13, allowNetwork: true);
      await pumpEventQueue();
      expect(queries, isEmpty);
      expect(layer.message, isEmpty);

      layer.toggle();
      for (var i = 0; i < 20 && layer.message.startsWith('Loading'); i++) {
        await pumpEventQueue();
      }
      expect(queries, hasLength(2));
      expect(layer.routes.map((r) => r.id), [1]);
      expect(layer.message, '1 route. Tap one for details.');

      // A short move stays inside the loaded margin.
      layer.show(
        const GeoBounds(north: 31.81, south: 31.71, east: 35.2, west: 35.1),
        13,
        allowNetwork: true,
      );
      await pumpEventQueue();
      expect(queries, hasLength(2));

      layer.toggle();
      expect(layer.routes, isEmpty);
    });

    test('loads nothing when zoomed far out or in Offline mode', () async {
      layer.toggle();
      layer.show(_view, 9, allowNetwork: true);
      await pumpEventQueue();
      expect(layer.message, 'Zoom in to load routes.');
      layer.show(_view, 13, allowNetwork: false);
      await pumpEventQueue();
      expect(layer.message, contains('Auto or Online'));
      expect(queries, isEmpty);
    });
  });
}
