import 'dart:async';

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../app/app_store.dart';
import '../../core/geo/distance.dart';
import '../../core/geo/geo_bounds.dart';
import '../../core/geo/line_part.dart';
import '../../core/units/formatters.dart';
import '../../models/trail_route.dart';
import '../../services/online_route_layer.dart';
import '../../services/online_route_service.dart';
import '../../services/tile_store.dart';
import '../../services/trail_network.dart';
import '../../services/trail_router.dart';
import '../map/trail_map.dart';
import 'found_routes.dart';
import 'route_editor_draft.dart';
import 'route_planner_panels.dart';
import 'route_search.dart';

/// RTE-019: plans a route on one map from points, searched places, and whole or
/// partial routes found online.
class RoutePlannerScreen extends StatefulWidget {
  const RoutePlannerScreen({
    super.key,
    required this.store,
    this.initialRoute,
    this.foundRoute,
    this.startAtMapView = false,
  });

  final AppStore store;

  /// When provided, the editor loads this route's waypoints for editing and
  /// saves the changes back onto it instead of creating a new route.
  final TrailRoute? initialRoute;

  /// An online route to open right away, such as one tapped on the main map.
  final OnlineRoute? foundRoute;

  /// Starts at the area last shown on the main map instead of at the runner.
  final bool startAtMapView;

  @override
  State<RoutePlannerScreen> createState() => _RoutePlannerScreenState();
}

class _RoutePlannerScreenState extends State<RoutePlannerScreen> {
  final _nameController = TextEditingController();
  RouteEditorDraft _draft = RouteEditorDraft(const []);
  final List<RouteEditorDraft> _undo = [];
  List<LatLng> get _points => _draft.points;
  var _saving = false;
  late bool _snap;
  int? _selected;
  var _moving = false;

  // Follow-trails mode: tap real trails and let the route follow them.
  var _followTrails = false;
  TrailNetwork _trailNetwork = const TrailNetwork([]);
  TrailRouter? _trailRouter;
  var _loadingTrails = false;
  String? _trailError;
  GeoBounds? _lastBounds;

  late final RouteSearch _search = RouteSearch(widget.store);
  final _query = TextEditingController();
  final _highlight = ValueNotifier<LatLng?>(null);
  final _mapKey = GlobalKey();
  Timer? _viewSettle;
  var _showResults = false;
  var _fullMap = false;
  GeoBounds? _frame;
  GeoBounds? _searchFrame;

  /// The name this screen suggested, so that only an untouched one is replaced.
  String? _suggestedName;

  // The opened found route: its shown section and the chosen part of it.
  MeasuredLine? _line;
  TrailRoute? _linePreview;
  var _section = 0;
  var _partOnly = false;
  double _from = 0;
  double _to = 0;
  LatLng? _tappedPoint;

  @override
  void initState() {
    super.initState();
    _search.addListener(_searchChanged);
    _snap = widget.initialRoute == null && widget.store.snapRoutesToTrails;
    final initial = widget.initialRoute;
    if (initial != null) {
      _draft = RouteEditorDraft(
        initial.points.map((point) => point.latLng).toList(),
      );
      _followTrails = widget.store.usesVectorSource;
      _nameController.text = initial.name;
    } else {
      _suggestName('Route ${widget.store.routes.length + 1}');
      // Center a brand-new route on the runner's current position.
      if (!_startsAtMapView) unawaited(widget.store.locate());
    }
    if (widget.foundRoute case final route?) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_openRoute(route));
      });
    }
  }

  bool get _startsAtMapView =>
      (widget.startAtMapView || widget.foundRoute != null) &&
      widget.store.visibleMapBounds != null;

  void _suggestName(String name) {
    _suggestedName = name;
    _nameController.text = name;
  }

  @override
  void dispose() {
    _viewSettle?.cancel();
    _search.dispose();
    _query.dispose();
    _highlight.dispose();
    _nameController.dispose();
    super.dispose();
  }

  List<LatLng> get _activeMarkers => _draft.controls;

  List<LatLng> get _returnTargets => _draft.checkpointInputs ?? _activeMarkers;

  bool get _canReturnToStart =>
      _returnTargets.length >= 2 &&
      const GeoDistance().metersBetween(
            _returnTargets.first,
            _returnTargets.last,
          ) >
          1;

  bool get _plansCheckpoints =>
      !_followTrails &&
      _snap &&
      !_draft.keepsGeometry &&
      (widget.initialRoute == null || _draft.checkpointInputs != null);

  /// Whether an edit follows mapped ways without planning the rest again.
  bool get _routesLocally => _followTrails || (_snap && _draft.keepsGeometry);

  Future<void> _planCheckpointEdit(List<LatLng> checkpoints) async {
    if (_loadingTrails || _saving) return;
    final original = _draft;
    if (checkpoints.isEmpty) {
      _applyEdit(RouteEditorDraft(const []));
      return;
    }
    setState(() {
      _loadingTrails = true;
      _trailError = null;
    });
    var network = _trailNetwork;
    String? loadError;
    try {
      network = await widget.store.routeTrailBuilder.networkForCheckpoints(
        checkpoints,
        widget.store.vectorSourceUrl,
        allowNetwork: widget.store.mapTileMode != MapTileMode.offline,
      );
    } on Object {
      loadError = 'Map data unavailable. Unmapped connections are direct.';
    }
    if (!mounted) return;
    setState(() => _loadingTrails = false);
    if (!identical(original, _draft)) return;
    final router = TrailRouter(network);
    final plan = router.planWaypoints(
      checkpoints,
      checkpointRouting: true,
      allowDirectConnections: true,
    );
    setState(() {
      _trailNetwork = network;
      _trailRouter = router;
    });
    _applyEdit(
      plan == null
          ? null
          : RouteEditorDraft.fromCheckpointPlan(checkpoints, plan),
    );
    if (loadError != null) setState(() => _trailError = loadError);
  }

  void _setSnap(bool value) {
    if (_loadingTrails || _saving) return;
    setState(() => _snap = value);
    if (_plansCheckpoints && _draft.points.isNotEmpty) {
      unawaited(
        _planCheckpointEdit(_draft.checkpointInputs ?? _draft.controls),
      );
    }
  }

  void _setFollowTrails(bool value) {
    if (value == _followTrails || _loadingTrails || _saving) return;
    setState(() {
      _followTrails = value;
      _selected = null;
      _moving = false;
      _trailError = null;
    });
    if (value) unawaited(_loadTrails());
  }

  Future<void> _loadTrails({LatLng? near, List<LatLng>? between}) async {
    if (_loadingTrails) return;
    final source = widget.store.vectorSourceUrl;
    final bounds = _lastBounds;
    if (source.isEmpty) {
      setState(() => _trailError = 'No trail data source configured');
      return;
    }
    if (bounds == null && near == null && between == null) {
      setState(() => _trailError = 'Move the map, then reload trails');
      return;
    }
    setState(() {
      _loadingTrails = true;
      _trailError = null;
    });
    try {
      final allowNetwork = widget.store.mapTileMode != MapTileMode.offline;
      final network = between != null
          ? await widget.store.routeTrailBuilder.networkForCheckpoints(
              between,
              source,
              allowNetwork: allowNetwork,
            )
          : near == null
          ? await widget.store.routeTrailBuilder.networkForBounds(
              bounds!,
              source,
              allowNetwork: allowNetwork,
            )
          : await widget.store.routeTrailBuilder.networkNearPoint(
              near,
              source,
              allowNetwork: allowNetwork,
            );
      if (!mounted) return;
      final merged = _trailNetwork.merge(network);
      final router = TrailRouter(merged);
      setState(() {
        _trailNetwork = merged;
        _trailRouter = router;
        _loadingTrails = false;
        if (merged.isEmpty) {
          _trailError = allowNetwork
              ? 'No mapped ways found here'
              : 'No cached mapped ways here';
        }
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loadingTrails = false;
        _trailError = 'Could not load trails here';
      });
    }
  }

  Future<void> _editAt(LatLng point) async {
    if (_loadingTrails || _saving) return;
    final original = _draft;
    final selected = _moving ? _selected : null;
    if (_plansCheckpoints) {
      final checkpoints = [...(_draft.checkpointInputs ?? _draft.controls)];
      if (selected == null) {
        checkpoints.add(point);
      } else {
        checkpoints[selected] = point;
      }
      await _planCheckpointEdit(checkpoints);
      return;
    }
    RouteEditorDraft? edit({bool allowDirectConnections = false}) =>
        selected == null
        ? original.append(
            point,
            router: _trailRouter,
            followTrails: _routesLocally,
            allowDirectConnections: allowDirectConnections,
          )
        : original.moveControl(
            selected,
            point,
            router: _trailRouter,
            followTrails: _routesLocally,
            allowDirectConnections: allowDirectConnections,
          );
    var result = edit();
    if (_routesLocally && result == null) {
      if (original.keepsGeometry) {
        final controls = original.controls;
        await _loadTrails(
          between: [
            if (selected == null && controls.isNotEmpty) controls.last,
            if (selected != null && selected > 0) controls[selected - 1],
            point,
            if (selected != null && selected + 1 < controls.length)
              controls[selected + 1],
          ],
        );
      } else {
        await _loadTrails(near: point);
      }
      if (!mounted || !identical(original, _draft)) return;
      result = edit();
    }
    result ??= edit(allowDirectConnections: true);
    _applyEdit(result);
  }

  Future<void> _appendReturnTo(LatLng point) async {
    if (_loadingTrails || _saving) return;
    setState(() => _moving = false);
    await _editAt(point);
  }

  void _applyEdit(RouteEditorDraft? result) {
    if (!mounted || identical(result, _draft)) return;
    setState(() {
      if (result == null) {
        _trailError =
            'No connected mapped path for this edit. Route unchanged.';
        return;
      }
      _undo.add(_draft);
      if (_undo.length > 30) _undo.removeAt(0);
      _draft = result;
      _selected = null;
      _moving = false;
      _trailError = null;
    });
  }

  Future<void> _deleteControl() async {
    final selected = _selected;
    if (selected == null || _loadingTrails || _saving) return;
    if (_plansCheckpoints) {
      final checkpoints = [...(_draft.checkpointInputs ?? _draft.controls)]
        ..removeAt(selected);
      await _planCheckpointEdit(checkpoints);
      return;
    }
    final original = _draft;
    final controls = original.controls;
    if (original.keepsGeometry &&
        _routesLocally &&
        selected > 0 &&
        selected + 1 < controls.length) {
      await _loadTrails(
        between: [controls[selected - 1], controls[selected + 1]],
      );
    } else if (_routesLocally && _trailRouter == null) {
      await _loadTrails(near: _activeMarkers[selected]);
    }
    if (!mounted || !identical(original, _draft)) return;
    _applyEdit(
      _draft.removeControl(
        selected,
        router: _trailRouter,
        followTrails: _routesLocally,
        allowDirectConnections: true,
      ),
    );
  }

  void _selectAt(LatLng point) {
    if (_loadingTrails || _saving) return;
    final nearest = _nearestWaypoint(point);
    if (nearest != null) {
      setState(() {
        _selected = nearest;
        _moving = false;
      });
      return;
    }
    final inserted = _draft.insertControl(point);
    if (inserted == null) return;
    _applyEdit(inserted.draft);
    setState(() => _selected = inserted.control);
  }

  int? _nearestWaypoint(LatLng target) {
    final markers = _activeMarkers;
    if (markers.isEmpty) return null;
    const distance = GeoDistance();
    var bestIndex = 0;
    var bestMeters = distance.metersBetween(markers.first, target);
    for (var i = 1; i < markers.length; i++) {
      final meters = distance.metersBetween(markers[i], target);
      if (meters < bestMeters) {
        bestMeters = meters;
        bestIndex = i;
      }
    }
    return bestMeters <= 25 ? bestIndex : null;
  }

  // Search and found routes.

  void _searchChanged() {
    if (!mounted) return;
    setState(() {
      if (!identical(_search.frame, _searchFrame)) {
        _frame = _searchFrame = _search.frame;
      }
    });
  }

  void _openResults() {
    FocusScope.of(context).unfocus();
    setState(() {
      _closeFound();
      _showResults = true;
      _selected = null;
      _moving = false;
    });
  }

  void _searchName() {
    _openResults();
    unawaited(_search.searchName(_query.text));
  }

  void _searchView() {
    _openResults();
    unawaited(_search.searchView());
  }

  void _clearSearch() {
    _query.clear();
    setState(() {
      _closeFound();
      _showResults = false;
    });
    _search.clear();
  }

  Future<void> _addPlace(OnlinePlace place) async {
    if (_loadingTrails || _saving) return;
    setState(() {
      _moving = false;
      _showResults = false;
      _search.area = null;
    });
    await _editAt(place.point);
    if (!mounted || _lastBounds?.contains(place.point) == true) return;
    setState(() => _frameDraft());
  }

  void _frameDraft() {
    if (_points.isEmpty) return;
    _frame = GeoBounds.fromTrack(_points).padMeters(300);
  }

  Future<void> _openRoute(OnlineRoute route, {LatLng? tapped}) async {
    if (!await _search.openRoute(route) || !mounted) {
      if (mounted) setState(() => _showResults = true);
      return;
    }
    setState(() {
      _tappedPoint = tapped;
      _selected = null;
      _partOnly = false;
      _openSection(0);
    });
  }

  void _openSection(int index) {
    _section = index;
    final line = MeasuredLine(_search.sections[index]);
    final now = DateTime.now().toUtc();
    _line = line;
    _linePreview = TrailRoute(
      id: 'online-${_search.route!.id}-$index',
      name: _search.route!.name,
      source: RouteSource.online,
      createdAt: now,
      updatedAt: now,
      points: [
        for (final point in line.points)
          RoutePoint(latitude: point.latitude, longitude: point.longitude),
      ],
    );
    _from = 0;
    _to = line.length;
    // Start at the end closer to the route so far, like the whole route does.
    if (_points.isNotEmpty &&
        !line.isLoop &&
        !identical(line.wholeFrom(_points.last), line.points)) {
      _swapEnds();
    }
  }

  void _swapEnds() {
    final from = _from;
    _from = _to;
    _to = from;
  }

  void _closeFound() {
    _line = null;
    _linePreview = null;
    _tappedPoint = null;
    _highlight.value = null;
  }

  void _leaveFound() {
    final fromElsewhere = !_search.hasResults;
    setState(() {
      _closeFound();
      if (fromElsewhere) _showResults = false;
    });
    _search.closeRoute();
  }

  List<LatLng> get _chosenLine => _partOnly
      ? _line!.part(_from, _to)
      : _line!.wholeFrom(_points.lastOrNull);

  void _moveEnd(LatLng point, {bool? start}) {
    final line = _line;
    if (line == null) return;
    setState(() {
      const distance = GeoDistance();
      final movesStart =
          start ??
          distance.metersBetween(point, line.pointAt(_from)) <
              distance.metersBetween(point, line.pointAt(_to));
      if (movesStart) {
        _from = line.positionOf(point, near: _from);
      } else {
        _to = line.positionOf(point, near: _to);
      }
    });
  }

  /// RTE-019: adds the chosen line to the route being planned.
  Future<void> _addFound() async {
    final original = _draft;
    final chosen = _chosenLine;
    final name = _search.route!.name;
    if (chosen.length < 2 || _loadingTrails || _saving) return;
    final end = original.points.lastOrNull;
    final connects =
        end != null && const GeoDistance().metersBetween(end, chosen.first) > 2;
    if (connects && widget.store.vectorSourceUrl.isNotEmpty) {
      await _loadTrails(between: [end, chosen.first]);
      if (!mounted || !identical(original, _draft)) return;
    }
    _applyEdit(original.appendLine(chosen, router: _trailRouter));
    setState(() {
      if (original.points.isEmpty && _nameController.text == _suggestedName) {
        final taken = widget.store.routes.any((route) => route.name == name);
        _suggestName(
          taken ? '$name (${widget.store.routes.length + 1})' : name,
        );
      }
      _closeFound();
      _showResults = false;
      _search.area = null;
      _frameDraft();
    });
    _search.closeRoute();
  }

  Future<void> _addTappedPoint(LatLng point) async {
    setState(() {
      _closeFound();
      _showResults = false;
    });
    _search.closeRoute();
    await _editAt(point);
  }

  double get _mapWidth =>
      _mapKey.currentContext?.size?.width ?? MediaQuery.sizeOf(context).width;

  Future<void> _tapMap(LatLng point) async {
    if (_loadingTrails || _saving) return;
    if (_line != null) {
      if (_partOnly) _moveEnd(point);
      return;
    }
    final view = _lastBounds;
    if (!_moving && view != null && !_search.busy) {
      final near = foundRoutesAt(
        point,
        view: view,
        widthPixels: _mapWidth,
        routes: _search.drawn(_mapWidth).routes,
        lines: _search.lines,
      );
      if (near.isNotEmpty) {
        final route = await chooseFoundRoute(context, near, _search.lines);
        if (route != null && mounted) await _openRoute(route, tapped: point);
        return;
      }
    }
    if (_showResults) setState(() => _showResults = false);
    await _editAt(point);
  }

  /// Redraws found routes once the map rests, because the zoom decides which
  /// ones are drawn.
  void _viewChanged(GeoBounds bounds) {
    _lastBounds = _search.view = bounds;
    _viewSettle?.cancel();
    if (!_search.hasResults) return;
    _viewSettle = Timer(const Duration(milliseconds: 250), () {
      if (mounted) setState(() {});
    });
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    final initial = widget.initialRoute;
    final snapAfterSaving =
        _snap &&
        !_followTrails &&
        !_draft.keepsGeometry &&
        _draft.checkpointInputs == null;
    final saved = initial == null
        ? await widget.store.saveManualRoute(
            _nameController.text,
            _points,
            snapToTrailsOverride: snapAfterSaving,
            preserveGeometry: true,
            source: _draft.keepsGeometry
                ? RouteSource.online
                : RouteSource.manual,
          )
        : await widget.store.updateManualRoute(
            initial,
            _nameController.text,
            _points,
            snapToTrailsOverride: snapAfterSaving,
            preserveGeometry: true,
          );
    if (!mounted) return;
    if (saved) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() => _saving = false);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(widget.store.errorMessage ?? 'Could not save the route.'),
      ),
    );
  }

  void _undoEdit() => setState(() {
    _draft = _undo.removeLast();
    _selected = null;
    _moving = false;
  });

  /// Back first closes what was opened on top of the route.
  void _back() {
    if (_fullMap) {
      setState(() => _fullMap = false);
    } else if (_line != null) {
      _leaveFound();
    } else {
      setState(() => _showResults = false);
    }
  }

  bool get _canLeave {
    if (_fullMap) return false;
    if (_line != null) return _points.isEmpty && !_search.hasResults;
    return !_showResults;
  }

  double? get _startZoom {
    if (widget.initialRoute != null) return null;
    final bounds = _startsAtMapView ? widget.store.visibleMapBounds : null;
    if (bounds == null || bounds.crossesAntimeridian) return 16;
    return zoomForBounds(
      bounds,
      MediaQuery.sizeOf(context).width,
    ).clamp(3, 17).toDouble();
  }

  @override
  Widget build(BuildContext context) {
    final undo = _undo.isEmpty || _loadingTrails || _saving ? null : _undoEdit;
    return PopScope(
      canPop: _canLeave,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _back();
      },
      child: Scaffold(
        appBar: _fullMap
            ? null
            : AppBar(
                title: Text(
                  widget.initialRoute == null ? 'Plan route' : 'Edit route',
                ),
                actions: [
                  IconButton(
                    onPressed: undo,
                    tooltip: 'Undo route edit',
                    icon: const Icon(Icons.undo),
                  ),
                ],
              ),
        body: SafeArea(
          key: const ValueKey('route-editor-safe-area'),
          top: _fullMap,
          child: LayoutBuilder(
            builder: (context, constraints) => Column(
              children: [
                if (!_fullMap) _buildSearchField(),
                Expanded(
                  key: const ValueKey('route-planner-map'),
                  child: _buildMap(undo),
                ),
                if (_loadingTrails || _search.loading)
                  const LinearProgressIndicator(),
                if (_fullMap)
                  _buildFullMapBar()
                else
                  _buildPanel(constraints.maxHeight * 0.48),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSearchField() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 4, 8, 8),
    child: Row(
      children: [
        Expanded(
          child: TextField(
            key: const ValueKey('route-search-field'),
            controller: _query,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _searchName(),
            decoration: InputDecoration(
              hintText: 'Search a route or place',
              isDense: true,
              border: const OutlineInputBorder(
                borderRadius: BorderRadius.all(Radius.circular(28)),
              ),
              prefixIcon: IconButton(
                onPressed: _searchName,
                tooltip: 'Search by name',
                icon: const Icon(Icons.search),
              ),
              suffixIcon: ListenableBuilder(
                listenable: _query,
                builder: (context, _) =>
                    _query.text.isEmpty && !_showResults && !_search.hasResults
                    ? const SizedBox.shrink()
                    : IconButton(
                        onPressed: _clearSearch,
                        tooltip: 'Clear search',
                        icon: const Icon(Icons.close),
                      ),
              ),
            ),
          ),
        ),
        IconButton(
          onPressed: _search.busy ? null : _searchView,
          tooltip: 'Find routes in this area',
          icon: const Icon(Icons.travel_explore),
        ),
      ],
    ),
  );

  Widget _buildMap(VoidCallback? undo) {
    final line = _line;
    return Stack(
      children: [
        TrailMap(
          key: _mapKey,
          store: widget.store,
          waypoints: _points,
          waypointMarkers: line == null ? _activeMarkers : const [],
          onWaypointTap: (index) {
            if (_loadingTrails || _saving) return;
            setState(() {
              _selected = index;
              _moving = false;
              _showResults = false;
            });
          },
          highlightedWaypoint: _selected,
          selection: line == null && _showResults ? _search.area : null,
          foundRoutes: line == null
              ? foundRouteLines(
                  _search.drawn(MediaQuery.sizeOf(context).width).routes,
                  _search.lines,
                  faded: !_showResults,
                )
              : [
                  MapRouteLine(
                    points: line.points,
                    color: foundRouteColor(
                      _search.route!,
                    ).withValues(alpha: 0.6),
                  ),
                  MapRouteLine(
                    points: _chosenLine,
                    color: Colors.deepOrange,
                    emphasized: true,
                  ),
                ],
          handles: [
            if (line != null && _partOnly) ...[
              MapHandle(
                label: 'A',
                point: line.pointAt(_from),
                onDrag: (point) => _moveEnd(point, start: true),
              ),
              MapHandle(
                label: 'B',
                point: line.pointAt(_to),
                onDrag: (point) => _moveEnd(point, start: false),
              ),
            ],
          ],
          frame: _frame,
          highlight: _highlight,
          initialCenter: _startsAtMapView
              ? widget.store.visibleMapBounds!.center
              : widget.store.currentLocation,
          initialZoom: _startZoom,
          autoFit: widget.initialRoute != null,
          refitOnContentChange: false,
          onVisibleBoundsChanged: _viewChanged,
          onTap: (point) => unawaited(_tapMap(point)),
          onLongPress: line == null ? _selectAt : null,
          showControls: true,
        ),
        Positioned(
          top: 16,
          left: 16,
          child: Column(
            children: [
              _MapButton(
                onPressed: () => setState(() => _fullMap = !_fullMap),
                tooltip: _fullMap ? 'Exit full map' : 'Full map',
                icon: _fullMap ? Icons.close_fullscreen : Icons.open_in_full,
              ),
              if (_fullMap) ...[
                const SizedBox(height: 12),
                _MapButton(
                  onPressed: undo,
                  tooltip: 'Undo route edit',
                  icon: Icons.undo,
                ),
                const SizedBox(height: 12),
                _MapButton(
                  onPressed: _search.busy ? null : _searchView,
                  tooltip: 'Find routes in this area',
                  icon: Icons.travel_explore,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  String get _summary => _points.isEmpty
      ? 'Tap the map to add points, or search for a route or place.'
      : '${formatDistance(const GeoDistance().pathLengthMeters(_points))}'
            ' \u2022 ${_activeMarkers.length} '
            'point${_activeMarkers.length == 1 ? '' : 's'}';

  String get _closeFoundLabel =>
      _search.hasResults ? 'Back to results' : 'Cancel';

  VoidCallback? get _onAddFound =>
      _loadingTrails || _saving ? null : () => unawaited(_addFound());

  double get _chosenMeters => const GeoDistance().pathLengthMeters(_chosenLine);

  /// What stays below the full map.
  Widget _buildFullMapBar() {
    if (_line != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '${_search.route!.name} \u2022 ${formatDistance(_chosenMeters)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 4),
            FoundRouteActions(
              closeLabel: _closeFoundLabel,
              onClose: _leaveFound,
              onAdd: _onAddFound,
            ),
          ],
        ),
      );
    }
    if (_selected != null) return _buildSelection();
    final searchText = _showResults
        ? [
            _search.message,
            _search.mapHint(_search.drawn(MediaQuery.sizeOf(context).width)),
          ].where((text) => text.isNotEmpty).join(' ')
        : '';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Text(searchText.isNotEmpty ? searchText : _trailError ?? _summary),
    );
  }

  Widget _buildPanel(double maxHeight) {
    if (_line != null) {
      return SizedBox(
        height: maxHeight,
        child: FoundRoutePanel(
          store: widget.store,
          route: _search.route!,
          sections: _search.sections.length,
          section: _section,
          preview: _linePreview!,
          selectedMeters: _chosenMeters,
          partOnly: _partOnly,
          highlight: _highlight,
          closeLabel: _closeFoundLabel,
          onSection: (index) => setState(() => _openSection(index)),
          onPartOnly: (value) => setState(() => _partOnly = value),
          onSwap: () => setState(_swapEnds),
          onClose: _leaveFound,
          onAdd: _onAddFound,
          onAddPoint: switch (_tappedPoint) {
            final point? => () => unawaited(_addTappedPoint(point)),
            null => null,
          },
        ),
      );
    }
    if (_showResults) {
      return SizedBox(
        height: maxHeight,
        child: SearchResultsPanel(
          search: _search,
          drawn: _search.drawn(MediaQuery.sizeOf(context).width),
          onClose: () => setState(() => _showResults = false),
          onOpenRoute: (route) => unawaited(_openRoute(route)),
          onSearchAround: (place) => unawaited(_search.searchAround(place)),
          onAddPlace: _loadingTrails || _saving
              ? null
              : (place) => unawaited(_addPlace(place)),
        ),
      );
    }
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_selected != null) _buildSelection(),
          Flexible(child: SingleChildScrollView(child: _buildEditControls())),
          _buildSaveRow(),
        ],
      ),
    );
  }

  Widget _buildEditControls() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('route-name-field'),
          controller: _nameController,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            labelText: 'Route name',
            isDense: true,
            border: const OutlineInputBorder(),
            errorText: _nameController.text.trim().isEmpty
                ? 'Enter a route name'
                : null,
          ),
        ),
        const SizedBox(height: 8),
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(
              value: false,
              icon: Icon(Icons.touch_app_outlined),
              label: Text('Checkpoints'),
            ),
            ButtonSegment(
              value: true,
              icon: Icon(Icons.alt_route),
              label: Text('Follow trails'),
            ),
          ],
          selected: {_followTrails},
          onSelectionChanged: _loadingTrails || _saving
              ? null
              : (selection) => _setFollowTrails(selection.first),
        ),
        if (_routesLocally ||
            (_plansCheckpoints && _points.isNotEmpty) ||
            _trailError != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _loadingTrails
                        ? 'Loading trails\u2026'
                        : (_trailError ??
                              (_draft.directSegments.isEmpty
                                  ? '${_trailNetwork.trails.length} mapped ways'
                                  : '${_draft.directSegments.length} direct '
                                        'segment${_draft.directSegments.length == 1 ? '' : 's'} (not mapped)')),
                    style: Theme.of(context).textTheme.bodySmall,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton.icon(
                  onPressed: _loadingTrails
                      ? null
                      : () => unawaited(
                          _plansCheckpoints
                              ? _planCheckpointEdit(
                                  _draft.checkpointInputs ?? _draft.controls,
                                )
                              : _loadTrails(),
                        ),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('Reload'),
                ),
              ],
            ),
          ),

        if (!_followTrails)
          SwitchListTile(
            value: _snap,
            onChanged: _loadingTrails || _saving ? null : _setSnap,
            title: const Text('Snap to nearby trail'),
            dense: true,
            contentPadding: EdgeInsets.zero,
          ),
        Row(
          children: [
            Expanded(child: Text(_summary)),
            if (_search.hasResults)
              TextButton(
                onPressed: () => setState(() => _showResults = true),
                child: const Text('Show results'),
              ),
          ],
        ),
      ],
    ),
  );

  Widget _buildSaveRow() => Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
    child: Row(
      children: [
        if (_canReturnToStart) ...[
          Expanded(
            child: OutlinedButton.icon(
              key: const ValueKey('return-route-to-start'),
              onPressed: _loadingTrails || _saving
                  ? null
                  : () => unawaited(_appendReturnTo(_returnTargets.first)),
              icon: const Icon(Icons.u_turn_left),
              label: const Text('Return to start'),
            ),
          ),
          const SizedBox(width: 8),
        ],

        Expanded(
          child: FilledButton.icon(
            onPressed:
                _saving ||
                    _loadingTrails ||
                    _points.length < 2 ||
                    _nameController.text.trim().isEmpty
                ? null
                : () => unawaited(_save()),
            icon: _saving
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.save),
            label: const Text('Save'),
          ),
        ),
      ],
    ),
  );

  Widget _buildSelection() => Material(
    color: Theme.of(context).colorScheme.secondaryContainer,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  _moving
                      ? 'Point ${_selected! + 1}: tap the map to move it'
                      : (_followTrails
                            ? 'Anchor ${_selected! + 1} selected'
                            : 'Point ${_selected! + 1} selected'),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                tooltip: 'Deselect',
                onPressed: () => setState(() {
                  _selected = null;
                  _moving = false;
                }),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
          Wrap(
            alignment: WrapAlignment.end,
            children: [
              IconButton(
                key: const ValueKey('return-to-selected-route-point'),
                tooltip: 'Append return to this point',
                onPressed:
                    _loadingTrails ||
                        _saving ||
                        const GeoDistance().metersBetween(
                              _returnTargets[_selected!],
                              _returnTargets.last,
                            ) <=
                            1
                    ? null
                    : () => unawaited(
                        _appendReturnTo(_returnTargets[_selected!]),
                      ),
                icon: const Icon(Icons.u_turn_left),
              ),
              TextButton.icon(
                onPressed: _loadingTrails || _saving
                    ? null
                    : () => setState(() => _moving = true),
                icon: const Icon(Icons.open_with),
                label: const Text('Move'),
              ),
              TextButton.icon(
                onPressed: _loadingTrails || _saving
                    ? null
                    : () => unawaited(_deleteControl()),
                icon: const Icon(Icons.delete_outline),
                label: const Text('Delete'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

class _MapButton extends StatelessWidget {
  const _MapButton({
    required this.onPressed,
    required this.tooltip,
    required this.icon,
  });

  final VoidCallback? onPressed;
  final String tooltip;
  final IconData icon;

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.surfaceContainerHigh,
    elevation: 2,
    shape: const CircleBorder(),
    child: IconButton(onPressed: onPressed, tooltip: tooltip, icon: Icon(icon)),
  );
}
