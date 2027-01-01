import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../app/app_store.dart';
import '../../core/errors/result.dart';
import '../../core/geo/geo_bounds.dart';
import '../../core/units/formatters.dart';
import '../../models/trail_route.dart';
import '../../services/online_route_service.dart';
import '../../services/tile_store.dart';
import '../elevation/elevation_profile_card.dart';
import '../map/trail_map.dart';

/// Searches OpenStreetMap for marked routes in the map area, or for routes,
/// places, and nature areas by name, and saves a chosen route on the device.
class OnlineRoutesScreen extends StatefulWidget {
  const OnlineRoutesScreen({super.key, required this.store});

  final AppStore store;

  @override
  State<OnlineRoutesScreen> createState() => _OnlineRoutesScreenState();
}

class _OnlineRoutesScreenState extends State<OnlineRoutesScreen> {
  final _query = TextEditingController();
  final _highlight = ValueNotifier<LatLng?>(null);
  late final GeoBounds? _startBounds = widget.store.visibleMapBounds;
  GeoBounds? _visibleBounds;

  /// The place being looked at, outlined on the map.
  GeoBounds? _area;
  List<OnlineRoute> _routes = const [];
  List<OnlinePlace> _places = const [];
  String _message =
      'Search the area on the map, or look for a route, place, or nature area '
      'by name.';
  var _busy = false;
  var _saving = false;
  var _showCycling = false;

  /// Identifies the newest request, so a slow older answer is ignored.
  var _request = 0;

  OnlineRoute? _route;
  List<List<LatLng>> _sections = const [];
  var _section = 0;
  TrailRoute? _preview;

  @override
  void dispose() {
    _query.dispose();
    _highlight.dispose();
    super.dispose();
  }

  /// Starts a request and returns its number, or null when searching is off.
  int? _begin() {
    if (widget.store.mapTileMode == MapTileMode.offline) {
      setState(
        () => _message =
            'The map is in Offline mode. Switch it to Auto or Online to '
            'search.',
      );
      return null;
    }
    FocusScope.of(context).unfocus();
    setState(() => _busy = true);
    return ++_request;
  }

  Future<void> _load<T>(
    Future<Result<T>> Function() request,
    void Function(T value) onValue,
  ) async {
    final id = _begin();
    if (id == null) return;
    final result = await request();
    if (!mounted || id != _request) return;
    setState(() {
      _busy = false;
      _message = '';
      result.fold(onValue, (failure) => _message = failure.message);
    });
  }

  void _clearPreview() {
    _route = null;
    _sections = const [];
    _preview = null;
  }

  Future<void> _searchArea(GeoBounds? bounds) async {
    if (bounds == null) return;
    await _load(() => widget.store.onlineRoutes.routesInArea(bounds), (routes) {
      _clearPreview();
      _places = const [];
      _routes = routes;
      if (routes.isEmpty) {
        _message = 'No marked routes are mapped in this area.';
      }
    });
  }

  Future<void> _searchName() async {
    final center =
        (_visibleBounds ?? _startBounds)?.center ??
        widget.store.currentLocation;
    if (center == null) return;
    final id = _begin();
    if (id == null) return;
    setState(() {
      _clearPreview();
      _area = null;
      _routes = const [];
      _places = const [];
      _message = 'Searching\u2026';
    });
    final service = widget.store.onlineRoutes;
    final problems = <String>{};

    // Places answer much faster than routes, so each shows as it arrives.
    Future<void> show<T>(
      Future<Result<T>> request,
      void Function(T) set,
    ) async {
      final result = await request;
      if (!mounted || id != _request) return;
      setState(
        () => result.fold(set, (failure) => problems.add(failure.message)),
      );
    }

    await Future.wait([
      show(
        service.places(_query.text, nearby: _visibleBounds ?? _startBounds),
        (places) => _places = places,
      ),
      show(
        service.routesByName(_query.text, center),
        (routes) => _routes = routes,
      ),
    ]);
    if (!mounted || id != _request) return;
    setState(() {
      _busy = false;
      _message = problems.isNotEmpty
          ? problems.join(' ')
          : _places.isEmpty && _routes.isEmpty
          ? 'Nothing found by that name. Routes are searched within 150 km of '
                'the map.'
          : '';
    });
  }

  Future<void> _openPlace(OnlinePlace place) async {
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
    setState(() {
      _clearPreview();
      _area = bounds;
    });
    await _searchArea(bounds);
  }

  Future<void> _openRoute(OnlineRoute route) =>
      _load(() => widget.store.onlineRoutes.download(route), (sections) {
        _route = route;
        _sections = sections;
        _selectSection(0);
      });

  void _selectSection(int index) {
    _section = index;
    final now = DateTime.now().toUtc();
    _preview = TrailRoute(
      id: 'online-${_route!.id}-$index',
      name: _route!.name,
      source: RouteSource.online,
      createdAt: now,
      updatedAt: now,
      points: [
        for (final point in _sections[index])
          RoutePoint(latitude: point.latitude, longitude: point.longitude),
      ],
    );
  }

  Future<void> _save() async {
    final preview = _preview!;
    setState(() => _saving = true);
    final saved = await widget.store.saveOnlineRoute(
      preview.name,
      preview.points,
    );
    if (!mounted) return;
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          saved == null
              ? widget.store.errorMessage ?? 'Could not save the route.'
              : 'Saved "${saved.name}" to your routes.',
        ),
      ),
    );
  }

  double? get _startZoom {
    final bounds = _startBounds;
    if (bounds == null || bounds.crossesAntimeridian) return null;
    final span = math.max(bounds.east - bounds.west, 0.001);
    return (math.log(360 / span) / math.ln2).clamp(3, 17).toDouble();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Find routes online')),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: TextField(
                controller: _query,
                textInputAction: TextInputAction.search,
                onSubmitted: (_) => unawaited(_searchName()),
                decoration: InputDecoration(
                  labelText: 'Route, place, or nature area',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    onPressed: () => unawaited(_searchName()),
                    tooltip: 'Search by name',
                    icon: const Icon(Icons.search),
                  ),
                ),
              ),
            ),
            Expanded(
              flex: 5,
              child: TrailMap(
                store: widget.store,
                route: _preview,
                selection: _preview == null ? _area : null,
                initialCenter: _startBounds?.center,
                initialZoom: _startZoom,
                autoFit: true,
                highlight: _highlight,
                onVisibleBoundsChanged: (bounds) => _visibleBounds = bounds,
              ),
            ),
            if (_busy) const LinearProgressIndicator(),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: _busy
                          ? null
                          : () {
                              setState(() => _area = null);
                              unawaited(
                                _searchArea(_visibleBounds ?? _startBounds),
                              );
                            },
                      icon: const Icon(Icons.travel_explore),
                      label: const Text('Search this area'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilterChip(
                    label: const Text('Cycling'),
                    selected: _showCycling,
                    onSelected: (value) => setState(() => _showCycling = value),
                  ),
                ],
              ),
            ),
            Expanded(
              flex: 4,
              child: _preview == null ? _buildResults() : _buildPreview(),
            ),
            Padding(
              padding: const EdgeInsets.all(4),
              child: Text(
                'Search data ${OnlineRouteService.attribution}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildResults() {
    final routes = [
      for (final route in _routes)
        if (_showCycling || route.kind == OnlineRouteKind.foot) route,
    ];
    final hidden = _routes.length - routes.length;
    final message = _message.isNotEmpty
        ? _message
        : hidden > 0
        ? '$hidden cycling route${hidden == 1 ? '' : 's'} hidden. Turn on '
              'Cycling to see ${hidden == 1 ? 'it' : 'them'}.'
        : '';
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 8),
      children: [
        if (message.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Text(message),
          ),
        for (final place in _places)
          ListTile(
            leading: const Icon(Icons.park_outlined),
            title: Text(place.name),
            subtitle: Text(
              '${place.category} • ${place.address}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            onTap: _busy ? null : () => unawaited(_openPlace(place)),
          ),
        for (final route in routes)
          ListTile(
            leading: Icon(
              route.kind == OnlineRouteKind.cycling
                  ? Icons.directions_bike
                  : Icons.hiking,
            ),
            title: Text(route.name),
            subtitle: Text(
              route.detail.isEmpty ? route.kind.label : route.detail,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            onTap: _busy ? null : () => unawaited(_openRoute(route)),
          ),
      ],
    );
  }

  Widget _buildPreview() {
    final preview = _preview!;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(preview.name, style: Theme.of(context).textTheme.titleMedium),
        Text(formatDistance(preview.distanceMeters)),
        if (_message.isNotEmpty) Text(_message),
        if (_sections.length > 1) ...[
          const SizedBox(height: 8),
          Text(
            'This route has gaps on the map, so it comes in '
            '${_sections.length} parts. Choose the one to save.',
          ),
          Wrap(
            spacing: 8,
            children: [
              for (var index = 0; index < _sections.length; index++)
                ChoiceChip(
                  label: Text('Part ${index + 1}'),
                  selected: index == _section,
                  onSelected: (_) => setState(() => _selectSection(index)),
                ),
            ],
          ),
        ],
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: () => setState(_clearPreview),
                child: const Text('Back to results'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.icon(
                onPressed: _saving || _busy ? null : () => unawaited(_save()),
                icon: const Icon(Icons.download),
                label: const Text('Save route'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        ElevationProfileCard(
          subject: preview,
          load: () => widget.store.routeElevation(preview, saved: false),
          highlight: _highlight,
        ),
      ],
    );
  }
}
