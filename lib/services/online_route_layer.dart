import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../core/errors/result.dart';
import '../core/geo/geo_bounds.dart';
import 'online_route_service.dart';

/// The routes worth drawing at one zoom level, and how many were left out.
class RouteSelection {
  const RouteSelection(this.routes, this.hidden);

  final List<OnlineRoute> routes;
  final int hidden;
}

/// Map zoom at which [bounds] fills [widthPixels].
double zoomForBounds(GeoBounds bounds, double widthPixels) {
  final span = math.max(bounds.east - bounds.west, 0.0001);
  return math.log(360 * widthPixels / (256 * span)) / math.ln2;
}

/// Picks the routes to draw in [view], like a map that leaves out small roads
/// when zoomed out: long-distance routes first, then the longest local ones.
RouteSelection selectRoutesForZoom(
  List<OnlineRoute> routes,
  RouteLines lines, {
  required double zoom,
  GeoBounds? view,
}) {
  final inView = [
    for (final route in routes)
      if ((lines.pieces[route.id] ?? const []).any(
        (piece) => view == null || _overlaps(GeoBounds.fromTrack(piece), view),
      ))
        route,
  ];
  final limit = switch (zoom) {
    < 10 => 8,
    < 12 => 15,
    < 13 => 25,
    < 14 => 40,
    _ => OnlineRouteService.maxLineRoutes,
  };
  if (inView.length <= limit) return RouteSelection(inView, 0);
  inView.sort((a, b) {
    final reach = b.reach.index.compareTo(a.reach.index);
    if (reach != 0) return reach;
    return (lines.lengths[b.id] ?? 0).compareTo(lines.lengths[a.id] ?? 0);
  });
  return RouteSelection(inView.sublist(0, limit), inView.length - limit);
}

bool _overlaps(GeoBounds a, GeoBounds b) =>
    a.south <= b.north &&
    a.north >= b.south &&
    a.west <= b.east &&
    a.east >= b.west;

/// Online routes for the area in view on the main map. Off until the user
/// turns it on, because it contacts the route servers as the map moves.
class OnlineRouteLayer extends ChangeNotifier {
  OnlineRouteLayer(
    this._service, {
    this._settleDelay = const Duration(milliseconds: 800),
  });

  /// Below this zoom the view is too large to load.
  static const minZoom = 11.0;

  final OnlineRouteService _service;

  /// How long the map must rest before its area is loaded.
  final Duration _settleDelay;

  bool _enabled = false;
  bool _loading = false;
  String _problem = '';
  GeoBounds? _view;
  double _zoom = 0;
  bool _allowNetwork = true;
  GeoBounds? _loadedArea;
  double _loadedZoom = 0;

  /// False when the loaded area had more routes than one answer holds.
  bool _complete = true;
  Timer? _settle;
  var _request = 0;
  List<OnlineRoute> _routes = const [];
  RouteLines _lines = const RouteLines();
  RouteSelection _selection = const RouteSelection([], 0);

  bool get enabled => _enabled;
  RouteLines get lines => _lines;

  /// The routes to draw now.
  List<OnlineRoute> get routes => _selection.routes;

  /// What the map should tell the user about the layer. Empty when off.
  String get message {
    if (!_enabled) return '';
    if (_loading) return 'Loading routes\u2026';
    if (_problem.isNotEmpty) return _problem;
    if (_zoom < minZoom && _selection.hidden == 0) {
      return 'Zoom in to load routes.';
    }
    final shown = _selection.routes.length;
    if (_selection.hidden > 0) {
      return '$shown of ${shown + _selection.hidden} routes shown. Zoom in for '
          'more.';
    }
    return shown == 0
        ? 'No marked routes here.'
        : '$shown route${shown == 1 ? '' : 's'}. Tap one for details.';
  }

  void toggle() {
    _enabled = !_enabled;
    _problem = '';
    if (_enabled) {
      unawaited(_refresh());
    } else {
      _settle?.cancel();
      _request++;
      _loading = false;
    }
    _select();
  }

  /// Reports the area on screen. Cheap to call on every camera movement.
  void show(GeoBounds view, double zoom, {required bool allowNetwork}) {
    if (view == _view && allowNetwork == _allowNetwork) return;
    _view = view;
    _zoom = zoom;
    _allowNetwork = allowNetwork;
    if (!_enabled) return;
    _settle?.cancel();
    _settle = Timer(_settleDelay, () {
      _select();
      unawaited(_refresh());
    });
  }

  void _select() {
    _selection = _enabled
        ? selectRoutesForZoom(_routes, _lines, zoom: _zoom, view: _view)
        : const RouteSelection([], 0);
    notifyListeners();
  }

  Future<void> _refresh() async {
    final view = _view;
    if (!_enabled || view == null || _zoom < minZoom) return;
    final loaded = _loadedArea;
    if (loaded != null &&
        _contains(loaded, view) &&
        (_complete || _zoom < _loadedZoom + 1)) {
      return;
    }
    if (!_allowNetwork) {
      _problem = 'Online routes need the map in Auto or Online mode.';
      notifyListeners();
      return;
    }
    final area = _withMargin(view);
    final zoom = _zoom;
    final request = ++_request;
    _loading = true;
    _problem = '';
    notifyListeners();
    final found = await _service.routesInArea(area);
    final all = found.valueOrNull ?? const <OnlineRoute>[];
    // Walking routes only, so cycling routes do not crowd the running map.
    // Far-reaching ones go first, because only so many lines are fetched.
    final routes = [
      for (final reach in RouteReach.values.reversed)
        for (final route in all)
          if (route.kind == OnlineRouteKind.foot && route.reach == reach) route,
    ];
    if (request != _request) return;
    final result = found.isErr
        ? Result<RouteLines>.err(found.failureOrNull!)
        : await _service.lines(routes, within: area);
    if (request != _request) return;
    _loading = false;
    result.fold((lines) {
      _routes = routes;
      _lines = lines;
      _loadedArea = area;
      _loadedZoom = zoom;
      _complete =
          all.length < OnlineRouteService.maxRoutes &&
          routes.length <= OnlineRouteService.maxLineRoutes;
    }, (failure) => _problem = failure.message);
    _select();
  }

  /// Loads half a screen more on each side, so short moves need no request.
  static GeoBounds _withMargin(GeoBounds view) {
    const limit = OnlineRouteService.maxAreaSpanDegrees;
    double margin(double span) =>
        math.max(0, math.min(span / 2, (limit - span) / 2 - 1e-6));
    final tall = margin(view.north - view.south);
    final wide = margin(view.east - view.west);
    return GeoBounds(
      north: view.north + tall,
      south: view.south - tall,
      east: view.east + wide,
      west: view.west - wide,
    );
  }

  static bool _contains(GeoBounds outer, GeoBounds inner) =>
      outer.north >= inner.north &&
      outer.south <= inner.south &&
      outer.east >= inner.east &&
      outer.west <= inner.west;

  @override
  void dispose() {
    _settle?.cancel();
    _request++;
    super.dispose();
  }
}
