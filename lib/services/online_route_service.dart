import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../core/errors/app_failure.dart';
import '../core/errors/result.dart';
import '../core/geo/distance.dart';
import '../core/geo/geo_bounds.dart';
import 'osm_route_assembler.dart';

enum OnlineRouteKind {
  foot('Walking and running'),
  cycling('Cycling');

  const OnlineRouteKind(this.label);

  final String label;
}

/// How far-reaching a route is, from least to most.
enum RouteReach { unknown, local, regional, national, international }

/// A marked route found in OpenStreetMap. Geometry is fetched separately.
class OnlineRoute {
  const OnlineRoute({
    required this.id,
    required this.name,
    required this.kind,
    this.bounds,
    this.detail = '',
    this.marking = '',
    this.facts = const {},
    this.reach = RouteReach.unknown,
  });

  /// OpenStreetMap relation id.
  final int id;
  final String name;
  final OnlineRouteKind kind;
  final GeoBounds? bounds;

  /// English name, endpoints, or description. Empty when none is mapped.
  final String detail;

  /// Color name of the painted trail marking, such as "blue". Empty when none
  /// is mapped.
  final String marking;

  /// What is known about the route, as label and value, in display order.
  final Map<String, String> facts;
  final RouteReach reach;
}

/// What the map and list show for found routes, keyed by [OnlineRoute.id].
class RouteLines {
  const RouteLines({this.pieces = const {}, this.lengths = const {}});

  /// Lines to draw.
  final Map<int, List<List<LatLng>>> pieces;

  /// Total mapped length in meters, also of the part outside the area. It
  /// includes side branches.
  final Map<int, double> lengths;
}

/// A named place or nature area found in OpenStreetMap.
class OnlinePlace {
  const OnlinePlace({
    required this.name,
    required this.category,
    required this.address,
    required this.bounds,
    this._point,
  });

  final String name;
  final String category;
  final String address;
  final GeoBounds bounds;
  final LatLng? _point;

  /// The place itself, or the middle of its area when that is all that is known.
  LatLng get point => _point ?? bounds.center;
}

/// Searches OpenStreetMap: marked routes and their geometry through Overpass API
/// servers, and places and nature areas through Nominatim.
///
/// Requests are only ever made for an explicit user action. The server is a
/// shared community service, so nothing is requested until the user searches or
/// turns on the map layer, results are bounded, and repeated searches are answered from memory.
class OnlineRouteService {
  OnlineRouteService({
    this._client,
    String endpoint = defaultEndpoint,
    this._backup = defaultBackup,
    String placeEndpoint = defaultPlaceEndpoint,
    this._busyDelay = const Duration(seconds: 10),
  }) : _endpoint = Uri.parse(endpoint),
       _placeEndpoint = Uri.parse(placeEndpoint);

  /// Private.coffee's public Overpass server. Its terms permit application use
  /// with an identifying User-Agent and OpenStreetMap credit. Override with
  /// `TRAIL_OVERPASS_URL` for a self-hosted or contracted server.
  static const defaultEndpoint = String.fromEnvironment(
    'TRAIL_OVERPASS_URL',
    defaultValue: 'https://overpass.private.coffee/api/interpreter',
  );

  /// Backup for when the main server is busy, with one path per continent.
  /// It is free for identified applications. Set `TRAIL_OVERPASS_BACKUP_URL`
  /// to an empty value to turn it off.
  static const defaultBackup = String.fromEnvironment(
    'TRAIL_OVERPASS_BACKUP_URL',
    defaultValue: 'https://ovp.dresel.systems/{region}/interpreter',
  );

  /// OpenStreetMap's own place search. Its policy allows end-user searches at
  /// one request per second, with caching, and forbids search-as-you-type.
  static const defaultPlaceEndpoint = String.fromEnvironment(
    'TRAIL_PLACE_SEARCH_URL',
    defaultValue: 'https://nominatim.openstreetmap.org/search',
  );

  static const attribution = '© OpenStreetMap contributors (ODbL)';

  /// Largest width or height of an area search, in degrees.
  static const maxAreaSpanDegrees = 1.5;

  /// Name searches cover this distance around the map center.
  static const nameSearchRadiusMeters = 150000.0;

  /// Most routes one search lists.
  static const maxRoutes = 200;

  /// Most routes drawn for one search, which keeps the answer a few megabytes.
  static const maxLineRoutes = 100;
  static const _lineCacheLimit = 5;
  static const _maxResponseBytes = 20 * 1024 * 1024;
  static const _timeout = Duration(seconds: 40);
  static const _cacheLimit = 20;
  static const _footRoutes = 'hiking|foot|walking|running';
  static const _cyclingRoutes = 'bicycle|mtb';
  static const _header = '[out:json][timeout:30][maxsize:134217728];';

  static const _headers = {'User-Agent': 'Runy/1.4'};
  static const _tooShort = ValidationFailure('Enter at least two characters.');
  static const _unreadable = ParsingFailure(
    'The search server sent an unreadable answer.',
  );

  final http.Client? _client;
  final Uri _endpoint;
  final String _backup;

  /// Wait before trying a busy server again. Overpass asks for 10 seconds.
  final Duration _busyDelay;
  final Map<String, Map<String, Object?>> _cache = {};
  final Map<String, RouteLines> _lineCache = {};
  final Uri _placeEndpoint;
  final Map<String, List<OnlinePlace>> _places = {};
  DateTime _nextPlaceRequest = DateTime(0);

  /// Finds marked routes that pass through [bounds].
  Future<Result<List<OnlineRoute>>> routesInArea(GeoBounds bounds) async {
    if (!bounds.isValid || bounds.crossesAntimeridian) {
      return const Result.err(
        ValidationFailure('This map area cannot be searched.'),
      );
    }
    if (bounds.north - bounds.south > maxAreaSpanDegrees ||
        bounds.east - bounds.west > maxAreaSpanDegrees) {
      return const Result.err(
        LimitExceededFailure('Zoom in to search a smaller area.'),
      );
    }
    final response = await _run(
      '$_header'
      'relation["type"="route"]["route"~"^($_footRoutes|$_cyclingRoutes)\$"]'
      '(${_box(bounds)});'
      'out tags bb $maxRoutes;',
      near: bounds.center,
    );
    return response.map((json) => _routes(json, near: bounds.center));
  }

  /// Finds routes whose name contains [query], within
  /// [nameSearchRadiusMeters] of [near].
  Future<Result<List<OnlineRoute>>> routesByName(
    String query,
    LatLng near,
  ) async {
    if (!_isSearchable(query)) return const Result.err(_tooShort);
    final bounds = GeoBounds.fromPoints(
      near,
      near,
    ).padMeters(nameSearchRadiusMeters);
    if (!bounds.isValid || bounds.crossesAntimeridian) {
      return const Result.err(
        ValidationFailure('This map area cannot be searched.'),
      );
    }
    final pattern = query.trim().split(RegExp(r'\s+')).map(_escape).join('.*');
    final response = await _run(
      '$_header'
      'relation["type"="route"]["route"~"^($_footRoutes|$_cyclingRoutes)\$"]'
      '[~"^(name|name:en|name:he)\$"~"$pattern",i](${_box(bounds)});'
      'out tags bb $maxRoutes;',
      near: near,
    );
    return response.map((json) => _routes(json, near: near, query: query));
  }

  /// Finds places and nature areas named [query] anywhere, preferring ones in
  /// [nearby].
  Future<Result<List<OnlinePlace>>> places(
    String query, {
    GeoBounds? nearby,
  }) async {
    if (!_isSearchable(query)) return const Result.err(_tooShort);
    final url = _placeEndpoint.replace(
      queryParameters: {
        'q': query.trim(),
        'format': 'jsonv2',
        'limit': '30',
        'dedupe': '0',
        if (nearby != null && !nearby.crossesAntimeridian)
          'viewbox':
              '${nearby.west},${nearby.north},${nearby.east},${nearby.south}',
      },
    );
    final key = '$url';
    final cached = _places.remove(key);
    if (cached != null) return Result.ok(_places[key] = cached);
    return _guard((client) async {
      // The server allows one request per second.
      final wait = _nextPlaceRequest.difference(DateTime.now());
      _nextPlaceRequest = DateTime.now().add(
        const Duration(seconds: 1) + (wait.isNegative ? Duration.zero : wait),
      );
      if (!wait.isNegative) await Future<void>.delayed(wait);
      final response = await client
          .get(
            url,
            headers: {
              ..._headers,
              'Accept-Language': PlatformDispatcher.instance.locale
                  .toLanguageTag(),
            },
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) return Result.err(_httpFailure(response));
      final json = jsonDecode(utf8.decode(response.bodyBytes));
      if (json is! List) return const Result.err(_unreadable);
      final found = _parsePlaces(json);
      _places[key] = found;
      if (_places.length > _cacheLimit) _places.remove(_places.keys.first);
      return Result.ok(found);
    });
  }

  /// Fetches the map lines of the first [maxLineRoutes] of [routes], keyed by
  /// route id. With [within], lines are cut to that area. The pieces are for
  /// drawing only; use [download] for a line that can be followed.
  Future<Result<RouteLines>> lines(
    List<OnlineRoute> routes, {
    GeoBounds? within,
  }) async {
    final ids = routes.take(maxLineRoutes).map((route) => route.id);
    if (ids.isEmpty) return const Result.ok(RouteLines());
    final query =
        '$_header'
        'relation(id:${ids.join(',')})->.r;'
        '.r out skel geom${within == null ? '' : '(${_box(within)})'};'
        '.r convert route ::id=id(),length=length();'
        'out tags;';
    final cached = _lineCache.remove(query);
    if (cached != null) return Result.ok(_lineCache[query] = cached);
    final response = await _run(
      query,
      near: within?.center ?? routes.first.bounds?.center,
      // The raw answer is large, so only the parsed lines are kept.
      remember: false,
    );
    return response.map((json) {
      final lines = RouteLines(
        pieces: {
          for (final element in _elements(json))
            if (element case {
              'id': final int id,
              'members': final List members,
            })
              id: [
                for (final member in members.whereType<Map<String, Object?>>())
                  ...OsmRouteAssembler.pieces(member['geometry']),
              ],
        },
        lengths: {
          for (final element in _elements(json))
            if (element case {
              'type': 'route',
              'id': final int id,
              'tags': {'length': final Object length},
            })
              if (double.tryParse('$length') case final meters? when meters > 0)
                id: meters,
        },
      );
      _lineCache[query] = lines;
      if (_lineCache.length > _lineCacheLimit) {
        _lineCache.remove(_lineCache.keys.first);
      }
      return lines;
    });
  }

  /// Downloads [route] and returns its continuous sections, longest first.
  Future<Result<List<List<LatLng>>>> download(OnlineRoute route) async {
    final response = await _run(
      '$_header'
      'relation(${route.id})->.r;'
      '(.r;relation(r.r););'
      'out geom;',
      near: route.bounds?.center,
    );
    return response.andThen((json) {
      final sections = const OsmRouteAssembler().assemble(
        _elements(json),
        rootId: route.id,
      );
      if (sections.isEmpty) {
        return const Result.err(
          NotFoundFailure('This route has no usable path in OpenStreetMap.'),
        );
      }
      return Result.ok(sections);
    });
  }

  Future<Result<Map<String, Object?>>> _run(
    String query, {
    LatLng? near,
    bool remember = true,
  }) async {
    final cached = _cache.remove(query);
    if (cached != null) {
      _cache[query] = cached;
      return Result.ok(cached);
    }
    return _guard((client) async {
      final response = await _ask(client, query, near);
      if (response.statusCode != 200) return Result.err(_httpFailure(response));
      if (response.bodyBytes.length > _maxResponseBytes) {
        return const Result.err(
          LimitExceededFailure('This result is too large to download.'),
        );
      }
      final json = jsonDecode(utf8.decode(response.bodyBytes));
      if (json is! Map<String, Object?> || json['elements'] is! List) {
        return const Result.err(_unreadable);
      }
      // Overpass reports a query that ran out of time or memory with HTTP 200
      // and partial data. Partial data must not pass as "nothing here".
      if ('${json['remark'] ?? ''}'.contains('error')) {
        return const Result.err(
          NetworkFailure('The search took too long. Try a smaller area.'),
        );
      }
      if (remember) {
        _cache[query] = json;
        if (_cache.length > _cacheLimit) _cache.remove(_cache.keys.first);
      }
      return Result.ok(json);
    });
  }

  /// Runs [request] and turns connection and format errors into failures.
  Future<Result<T>> _guard<T>(
    Future<Result<T>> Function(http.Client client) request,
  ) async {
    final client = _client ?? http.Client();
    try {
      return await request(client);
    } on TimeoutException catch (error) {
      return Result.err(
        NetworkFailure(
          'The search server did not answer in time. Try again.',
          cause: error,
        ),
      );
    } on FormatException {
      return const Result.err(_unreadable);
    } on Exception catch (error) {
      return Result.err(
        NetworkFailure(
          'Could not reach the search server. Check your connection.',
          cause: error,
        ),
      );
    } finally {
      if (_client == null) client.close();
    }
  }

  static NetworkFailure _httpFailure(http.Response response) => NetworkFailure(
    _isBusy(response)
        ? 'The search server is busy. Try again in a minute.'
        : 'The search server returned an error (HTTP ${response.statusCode}).',
    statusCode: response.statusCode,
  );

  /// Asks the main server, then the regional backup when it is busy or
  /// unreachable, and tries both once more after [_busyDelay].
  Future<http.Response> _ask(
    http.Client client,
    String query,
    LatLng? near,
  ) async {
    final backup = _backup.isEmpty || near == null
        ? null
        : Uri.parse(_backup.replaceAll('{region}', regionFor(near)));
    final attempts = [_endpoint, ?backup, _endpoint, ?backup];
    http.Response? busy;
    for (var index = 0; index < attempts.length; index++) {
      if (index == attempts.length ~/ 2) {
        await Future<void>.delayed(_busyDelay);
      }
      final server = attempts[index];
      try {
        final response = await client
            .post(server, headers: _headers, body: {'data': query})
            .timeout(_timeout);
        if (_isBusy(response)) {
          busy = response;
          continue;
        }
        // A regional server answers "nothing" for places outside its region,
        // so an empty answer from it proves nothing.
        if (server == backup && _hasNoElements(response)) continue;
        return response;
      } on Exception {
        if (index == attempts.length - 1 && busy == null) rethrow;
      }
    }
    return busy ?? http.Response('', 504);
  }

  static bool _isBusy(http.Response response) =>
      response.statusCode == 429 || response.statusCode >= 500;

  static bool _hasNoElements(http.Response response) =>
      RegExp(r'"elements":\s*\[\s*\]').hasMatch(response.body);

  /// The backup server's path for the continent around [point]. Borders are
  /// approximate; a wrong pick gives an empty answer, which is not trusted.
  @visibleForTesting
  static String regionFor(LatLng point) {
    final LatLng(latitude: lat, longitude: lon) = point;
    if (lon < -30) {
      if (lat >= 18) return 'api-na';
      return lat >= 8 ? 'api-ca' : 'api-sa';
    }
    if (lon > 110 && lat < -10) return 'api-oc';
    if (lat >= 35 && lon < 45) return 'api';
    if (lon >= 60 || (lon >= 34.2 && lat >= 12)) return 'api-as';
    return 'api-af';
  }

  static bool _isSearchable(String query) =>
      query.replaceAll(RegExp(r'\s'), '').length >= 2;

  static String _box(GeoBounds bounds) => [
    bounds.south,
    bounds.west,
    bounds.north,
    bounds.east,
  ].map((value) => value.toStringAsFixed(5)).join(',');

  /// Makes user text literal inside a regular expression inside a quoted
  /// Overpass string, so it can neither change the pattern nor end the string.
  static String _escape(String word) => word
      .replaceAllMapped(
        RegExp(r'[\\^$.|?*+()\[\]{}]'),
        (match) => '\\${match[0]}',
      )
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"');

  static Iterable<Map<String, Object?>> _elements(Map<String, Object?> json) =>
      (json['elements']! as List).whereType<Map<String, Object?>>();

  static Map<String, String> _tags(Map<String, Object?> element) => {
    if (element['tags'] case final Map<String, Object?> tags)
      for (final tag in tags.entries) tag.key: '${tag.value}',
  };

  static GeoBounds? _bounds(Map<String, Object?> element) {
    if (element case {
      'bounds': {
        'minlat': final num south,
        'minlon': final num west,
        'maxlat': final num north,
        'maxlon': final num east,
      },
    }) {
      return GeoBounds(
        north: north.toDouble(),
        south: south.toDouble(),
        east: east.toDouble(),
        west: west.toDouble(),
      );
    }
    return null;
  }

  static List<OnlineRoute> _routes(
    Map<String, Object?> json, {
    required LatLng near,
    String? query,
  }) {
    final routes = <int, OnlineRoute>{};
    for (final element in _elements(json)) {
      final tags = _tags(element);
      final id = element['id'];
      if (element['type'] != 'relation' || tags['type'] != 'route') continue;
      if (id is! int) continue;
      final cycling = _cyclingRoutes.split('|').contains(tags['route']);
      final ends = [?tags['from'], ?tags['to']];
      routes[id] = OnlineRoute(
        id: id,
        name: tags['name'] ?? tags['name:en'] ?? _markedName(tags, id),
        kind: cycling ? OnlineRouteKind.cycling : OnlineRouteKind.foot,
        bounds: _bounds(element),
        marking: _marking(tags),
        facts: _facts(tags),
        reach: _reach(tags),
        detail: [
          if (tags['name'] != null && tags['name:en'] != tags['name'])
            ?tags['name:en'],
          if (ends.length == 2) ends.join(' to ') else ?tags['description'],
        ].join(' • '),
      );
    }
    return _sorted(
      routes.values,
      name: (route) => route.name,
      bounds: (route) => route.bounds,
      near: near,
      query: query,
    );
  }

  static Map<String, String> _facts(Map<String, String> tags) {
    final type = switch (tags['route']) {
      'hiking' => 'Hiking route',
      'foot' || 'walking' => 'Walking route',
      'running' => 'Running route',
      'bicycle' => 'Cycling route',
      'mtb' => 'Mountain bike route',
      _ => null,
    };
    final marking = _marking(tags);
    return {
      'Type': ?type,
      'Reach': ?switch (_reach(tags)) {
        RouteReach.local => 'Local',
        RouteReach.regional => 'Regional',
        RouteReach.national => 'National',
        RouteReach.international => 'International',
        RouteReach.unknown => null,
      },
      'Shape': ?switch (tags['roundtrip']) {
        'yes' => 'Round trip',
        'no' => 'One way',
        _ => null,
      },
      if (marking.isNotEmpty)
        'Marking': '${marking[0].toUpperCase()}${marking.substring(1)}',
      'Number': ?tags['ref'],
      'English name': ?(tags['name'] == null || tags['name:en'] == tags['name']
          ? null
          : tags['name:en']),
      'From': ?tags['from'],
      'To': ?tags['to'],
      'About': ?tags['description'],
      'Difficulty': ?(tags['sac_scale'] ?? tags['mtb:scale'])?.replaceAll(
        '_',
        ' ',
      ),
      'Maintained by': ?tags['operator'],
      'Website': ?(tags['website'] ?? tags['url']),
    };
  }

  static RouteReach _reach(Map<String, String> tags) =>
      switch (tags['network']) {
        'lwn' || 'lcn' => RouteReach.local,
        'rwn' || 'rcn' => RouteReach.regional,
        'nwn' || 'ncn' => RouteReach.national,
        'iwn' || 'icn' => RouteReach.international,
        _ => RouteReach.unknown,
      };

  static String _marking(Map<String, String> tags) {
    final marking =
        tags['osmc:symbol']?.split(':').first ?? tags['colour'] ?? '';
    return RegExp(r'^[a-z]+$').hasMatch(marking) ? marking : '';
  }

  /// Describes an unnamed route by its painted marking, such as
  /// "Blue trail 9340". Most local trails in Israel have only that.
  static String _markedName(Map<String, String> tags, int id) {
    final marking = _marking(tags);
    final color = marking.isNotEmpty
        ? '${marking[0].toUpperCase()}${marking.substring(1)} trail'
        : 'Unnamed trail';
    return '$color ${tags['ref'] ?? '($id)'}';
  }

  /// Kinds of result that are useful for finding an area to run in. Streets,
  /// shops, and buildings are left out.
  static const _placeKinds = {
    'place',
    'natural',
    'leisure',
    'boundary',
    'landuse',
    'waterway',
    'tourism',
    'historic',
    'mountain_pass',
  };

  static List<OnlinePlace> _parsePlaces(List<Object?> json) => [
    for (final item in json)
      if (item case {
        'category': final String kind,
        'type': final String type,
        'name': final String name,
        'display_name': final String address,
        'boundingbox': [
          final String south,
          final String north,
          final String west,
          final String east,
        ],
      } when _placeKinds.contains(kind) && name.isNotEmpty)
        OnlinePlace(
          name: name,
          category:
              (kind == 'boundary' && type == 'administrative' ? 'region' : type)
                  .replaceAll('_', ' '),
          address: address,
          bounds: GeoBounds(
            north: double.parse(north),
            south: double.parse(south),
            east: double.parse(east),
            west: double.parse(west),
          ),
          point: switch ((item['lat'], item['lon'])) {
            (final String lat, final String lon) => LatLng(
              double.parse(lat),
              double.parse(lon),
            ),
            _ => null,
          },
        ),
  ];

  /// Exact name matches first, then the nearest.
  static List<T> _sorted<T>(
    Iterable<T> items, {
    required String Function(T) name,
    required GeoBounds? Function(T) bounds,
    required LatLng near,
    String? query,
  }) {
    final wanted = query?.trim().toLowerCase();
    final ranked = [
      for (final item in items)
        (
          item,
          name(item).toLowerCase() == wanted ? 0 : 1,
          switch (bounds(item)) {
            final box? => const GeoDistance().metersBetween(near, box.center),
            null => double.infinity,
          },
        ),
    ];
    ranked.sort((a, b) {
      final rank = a.$2.compareTo(b.$2);
      return rank != 0 ? rank : a.$3.compareTo(b.$3);
    });
    return [for (final entry in ranked) entry.$1];
  }
}
