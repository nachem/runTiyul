import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:latlong2/latlong.dart';

import '../../app/app_store.dart';
import '../../core/errors/result.dart';
import '../../core/geo/geo_bounds.dart';
import '../../services/online_route_layer.dart';
import '../../services/online_route_service.dart';
import '../../services/tile_store.dart';

/// RTE-013/RTE-017: searches OpenStreetMap for the route planner and holds what
/// was found. Every request follows an explicit user action.
class RouteSearch extends ChangeNotifier {
  RouteSearch(this._store);

  final AppStore _store;

  /// The area the map shows.
  GeoBounds? view;

  List<OnlineRoute> _routes = const [];
  List<OnlinePlace> places = const [];

  /// Map lines of the routes. They arrive after the list.
  RouteLines lines = const RouteLines();
  var _linesLoading = false;
  String _linesProblem = '';
  String _message = '';
  var busy = false;

  /// The place whose surroundings were searched.
  GeoBounds? area;

  /// What the map should show. A new object asks for a new view.
  GeoBounds? frame;

  /// The opened route, in one or more connected sections.
  OnlineRoute? route;
  List<List<LatLng>> sections = const [];

  /// Identifies the newest request, so a slow older answer is ignored.
  var _request = 0;
  var _disposed = false;

  bool get loading => busy || _linesLoading;
  bool get hasResults => _routes.isNotEmpty || places.isNotEmpty;

  bool _showCycling = false;
  bool get showCycling => _showCycling;
  set showCycling(bool value) {
    _showCycling = value;
    notifyListeners();
  }

  List<OnlineRoute> get routes => [
    for (final route in _routes)
      if (_showCycling || route.kind == OnlineRouteKind.foot) route,
  ];

  /// The routes to draw across [widthPixels], fewer when zoomed out.
  RouteSelection drawn(double widthPixels) => selectRoutesForZoom(
    routes,
    lines,
    zoom: switch (view) {
      final view? => zoomForBounds(view, widthPixels),
      null => OnlineRouteLayer.minZoom,
    },
    view: view,
  );

  String get message {
    if (_message.isNotEmpty) return _message;
    final hidden = _routes.length - routes.length;
    if (hidden == 0) return '';
    return '$hidden cycling route${hidden == 1 ? '' : 's'} hidden. Turn on '
        'Cycling to see ${hidden == 1 ? 'it' : 'them'}.';
  }

  /// What the map shows of the results.
  String mapHint(RouteSelection drawn) => _linesLoading
      ? 'Drawing the routes on the map\u2026'
      : _linesProblem.isNotEmpty
      ? _linesProblem
      : drawn.hidden > 0
      ? '${drawn.routes.length} of ${drawn.routes.length + drawn.hidden} '
            'routes drawn. Zoom in for more.'
      : drawn.routes.isNotEmpty
      ? 'Tap a route on the map or in the list.'
      : '';

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  bool _isCurrent(int id) => !_disposed && id == _request;

  void clear() {
    _request++;
    busy = false;
    _message = '';
    area = null;
    places = const [];
    _setRoutes(const []);
    closeRoute();
  }

  void closeRoute() {
    route = null;
    sections = const [];
    _changed();
  }

  /// Starts a request and returns its number, or null when searching is off.
  int? _begin() {
    if (_store.mapTileMode == MapTileMode.offline) {
      _message =
          'The map is in Offline mode. Switch it to Auto or Online to search.';
      _changed();
      return null;
    }
    busy = true;
    _message = '';
    _changed();
    return ++_request;
  }

  Future<bool> _load<T>(
    Future<Result<T>> Function() request,
    void Function(T value) onValue,
  ) async {
    final id = _begin();
    if (id == null) return false;
    final result = await request();
    if (!_isCurrent(id)) return false;
    busy = false;
    final loaded = result.fold(
      (value) {
        onValue(value);
        return true;
      },
      (failure) {
        _message = failure.message;
        return false;
      },
    );
    _changed();
    return loaded;
  }

  void _setRoutes(List<OnlineRoute> routes) {
    _routes = routes;
    lines = const RouteLines();
    _linesLoading = false;
    _linesProblem = '';
  }

  Future<void> _loadLines({GeoBounds? within}) async {
    final routes = _routes;
    if (routes.isEmpty) return;
    _linesLoading = true;
    _changed();
    final result = await _store.onlineRoutes.lines(routes, within: within);
    // A newer search has its own lines.
    if (_disposed || !identical(routes, _routes)) return;
    _linesLoading = false;
    result.fold(
      (loaded) => lines = loaded,
      (_) => _linesProblem =
          'The routes could not be drawn on the map. Tap one in the list to '
          'see it.',
    );
    _changed();
  }

  /// Finds the routes in the visible area.
  Future<void> searchView() async {
    final bounds = view;
    if (bounds == null) return;
    area = null;
    await _searchArea(bounds);
  }

  Future<void> _searchArea(GeoBounds bounds) async {
    final found = await _load(() => _store.onlineRoutes.routesInArea(bounds), (
      routes,
    ) {
      places = const [];
      _setRoutes(routes);
      if (routes.isEmpty) {
        _message = 'No marked routes are mapped in this area.';
      }
    });
    if (found) await _loadLines(within: bounds);
  }

  /// Finds the routes in and around [place].
  Future<void> searchAround(OnlinePlace place) async {
    // Include routes that start just outside a small park or a village.
    final padded = place.bounds.padMeters(2000);
    const halfSpan = OnlineRouteService.maxAreaSpanDegrees / 2;
    final center = padded.center;
    final bounds = GeoBounds(
      north: math.min(padded.north, center.latitude + halfSpan),
      south: math.max(padded.south, center.latitude - halfSpan),
      east: math.min(padded.east, center.longitude + halfSpan),
      west: math.max(padded.west, center.longitude - halfSpan),
    );
    area = bounds;
    frame = bounds;
    await _searchArea(bounds);
  }

  Future<void> searchName(String query) async {
    final center = view?.center ?? _store.currentLocation;
    if (center == null) return;
    final id = _begin();
    if (id == null) return;
    area = null;
    _setRoutes(const []);
    places = const [];
    _message = 'Searching\u2026';
    _changed();
    final service = _store.onlineRoutes;
    final problems = <String>{};

    // Places answer much faster than routes, so each shows as it arrives.
    Future<void> show<T>(
      Future<Result<T>> request,
      void Function(T) set,
    ) async {
      final result = await request;
      if (!_isCurrent(id)) return;
      result.fold(set, (failure) => problems.add(failure.message));
      _changed();
    }

    await Future.wait([
      show(service.places(query, nearby: view), (found) => places = found),
      show(service.routesByName(query, center), (routes) {
        _setRoutes(routes);
        final corners = [
          for (final route in routes)
            if (route.bounds case final box?) ...[
              LatLng(box.north, box.west),
              LatLng(box.south, box.east),
            ],
        ];
        if (corners.isNotEmpty) frame = GeoBounds.fromTrack(corners);
        unawaited(_loadLines());
      }),
    ]);
    if (!_isCurrent(id)) return;
    busy = false;
    _message = problems.isNotEmpty
        ? problems.join(' ')
        : !hasResults
        ? 'Nothing found by that name. Routes are searched within 150 km of '
              'the map.'
        : '';
    _changed();
  }

  /// Downloads the full line of [found]. Returns whether it is open.
  Future<bool> openRoute(OnlineRoute found) =>
      _load(() => _store.onlineRoutes.download(found), (loaded) {
        route = found;
        sections = loaded;
        frame = GeoBounds.fromTrack(loaded.expand((section) => section));
      });
}
