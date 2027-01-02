import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:path/path.dart' as p;

import '../core/errors/result.dart';
import '../core/geo/distance.dart';
import '../core/geo/elevation_profile.dart';
import '../core/geo/geo_bounds.dart';
import '../core/geo/location_sample_filter.dart';
import '../core/geo/tile_math.dart';
import '../core/ids.dart';
import '../data/app_database.dart';
import '../data/app_repository.dart';
import '../models/map_tracking.dart';
import '../models/offline_area.dart';
import '../models/run_activity.dart';
import '../models/trail_route.dart';
import '../services/app_version_service.dart';
import '../services/download_foreground_service.dart';
import '../services/elevation_profile_service.dart';
import '../services/forward_route_recovery.dart';
import '../services/gpx_service.dart';
import '../services/location_service.dart';
import '../services/map_provider.dart';
import '../services/navigation_alert_feedback.dart';
import '../services/navigation_back_planner.dart';
import '../services/navigation_monitor.dart';
import '../services/offline_download_service.dart';
import '../services/online_route_layer.dart';
import '../services/online_route_service.dart';
import '../services/route_choice_map.dart';
import '../services/route_geometry_cleaner.dart';
import '../services/route_trail_builder.dart';
import '../services/tile_store.dart';
import '../services/trail_extractor.dart';
import '../services/trail_network.dart';
import '../services/trail_network_cache.dart';
import '../services/vector_area_conversion_service.dart';
import '../services/vector_terrain_baker.dart';

enum RouteSnapOutcome {
  updated,
  updatedWithDirectConnections,
  unchanged,
  unavailable,
  failed,
}

class AppStore extends ChangeNotifier {
  static const _mapTileModeSetting = 'map_tile_mode';
  static const _activeMapLayerSetting = 'active_map_layer';
  static const _vectorSourceSetting = 'vector_source_url';
  static const _snapRoutesSetting = 'snap_routes_to_trails';
  static const _recordingMapFollowSetting = 'recording_map_follow';
  static const _recordingMapOrientationSetting = 'recording_map_orientation';
  static const _navAlertConfigSetting = 'nav_alert_config';
  static const _offlineAreaOrderSetting = 'offline_area_order';
  static const _legacyTerrainCleanupSetting = 'legacy_terrain_cleanup_v1';
  static const _lastAcknowledgedAppVersionSetting =
      'last_acknowledged_app_version';
  static const _publicRasterDevUnlockSetting =
      'public_raster_dev_downloads_unlocked';

  AppStore._({
    required this.repository,
    required this.tileStore,
    required this.appVersion,
    required this.mapProvider,
    required this.downloader,
    required this.vectorConverter,
    required this.routeTrailBuilder,
    required this.onlineRoutes,
    required this.elevationProfiles,
    required this.backgroundDownloads,
    required this._navigationAlertFeedback,
    required this._publicRasterDevUnlockCompiled,
    required this._authorizedViewRasterDevUnlockCompiled,
    this._locationService = const LocationService(),
  });

  final AppRepository repository;
  final TileStore tileStore;
  final AppVersionInfo appVersion;
  final MapProviderConfig mapProvider;
  final OfflineDownloadService downloader;
  final VectorAreaConversionService vectorConverter;
  final RouteTrailBuilder routeTrailBuilder;
  final OnlineRouteService onlineRoutes;

  /// Online routes drawn on the main map while the user has them turned on.
  late final onlineRouteLayer = OnlineRouteLayer(onlineRoutes);
  final ElevationProfileService elevationProfiles;

  /// Keeps downloads alive while the app is backgrounded (an Android foreground
  /// service; a no-op on other platforms).
  final DownloadForegroundService backgroundDownloads;
  final NavigationAlertFeedback _navigationAlertFeedback;
  final bool _publicRasterDevUnlockCompiled;
  final bool _authorizedViewRasterDevUnlockCompiled;
  final GpxService _gpxService = const GpxService();
  final LocationService _locationService;
  final GeoDistance _distance = const GeoDistance();
  final LocationSampleFilter _locationSampleFilter =
      const LocationSampleFilter();
  final RouteGeometryCleaner _routeGeometryCleaner =
      const RouteGeometryCleaner();
  final ForwardRouteRecovery _forwardRouteRecovery =
      const ForwardRouteRecovery();
  final NavigationBackPlanner _navigationBackPlanner =
      const NavigationBackPlanner();
  final NavigationMonitor _navMonitor = NavigationMonitor();

  List<TrailRoute> routes = [];
  List<RunActivity> activities = [];
  List<OfflineArea> offlineAreas = [];
  MapTileMode mapTileMode = MapTileMode.auto;
  MapTileMode? _mapTileModeBeforeOfflinePreview;
  String activeMapLayerId = '';
  String vectorSourceUrl = '';
  bool snapRoutesToTrails = true;
  bool recordingMapFollow = true;
  MapOrientationMode recordingMapOrientation = MapOrientationMode.courseUp;
  bool publicRasterDevDownloadsUnlocked = false;
  String? previousAppVersion;

  /// APP-006: true when this installation has moved to a different app build.
  bool get hasPendingAppUpdate => previousAppVersion != null;

  NavAlertConfig navAlertConfig = const NavAlertConfig();
  NavStatus navStatus = NavStatus.idle;
  TrailRoute? selectedRoute;

  /// The area last shown on the main map. Not observable: it only tells a
  /// newly opened screen where to start.
  GeoBounds? visibleMapBounds;
  OfflineArea? focusedOfflineArea;
  RunActivity? activeActivity;
  LatLng? currentLocation;
  double? currentCourseDegrees;
  bool loading = true;
  String? errorMessage;

  /// Areas the app currently wants downloaded: added when a download starts and
  /// removed once it completes or the user pauses it. A failed or interrupted
  /// area stays here so it can be auto-resumed when the app next returns to the
  /// foreground.
  final Set<String> _intendedDownloads = {};

  /// Areas whose download loop is in flight on this isolate right now.
  final Set<String> _runningDownloads = {};

  // OFF-005/STO-004: one area owns tile writes at a time. Storage mutations
  // wait for that owner to drain, including outstanding HTTP/SQLite work.
  final Map<String, Future<void>> _downloadJobs = {};
  final Set<String> _mutatingAreas = {};
  Future<void> _offlineWork = Future<void>.value();
  bool _disposed = false;

  bool isDownloadQueued(String id) =>
      _downloadJobs.containsKey(id) &&
      _intendedDownloads.contains(id) &&
      !_runningDownloads.contains(id);

  Future<T> _withOfflineStorageLock<T>(Future<T> Function() action) {
    final next = _offlineWork.then((_) => action());
    _offlineWork = next.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return next;
  }

  /// Whether the keep-alive foreground service is currently requested.
  bool _backgroundServiceActive = false;

  /// True when a vector map data source is configured (the in-app setting or the
  /// `TRAIL_VECTOR_MBTILES` build default), so offline areas are built by
  /// on-device vector-to-raster conversion.
  bool get usesVectorSource => vectorSourceUrl.isNotEmpty;

  /// Offline downloads are allowed when at least one raster provider is enabled
  /// for this build or a vector source is configured.
  bool get offlineDownloadsAllowed =>
      rasterDownloadProviders.isNotEmpty || usesVectorSource;

  /// The source format used when a download does not choose one explicitly:
  /// on-device vector conversion when a vector source is configured, otherwise a
  /// per-tile raster download.
  OfflineSourceFormat get _defaultSourceFormat => usesVectorSource
      ? OfflineSourceFormat.convertedVector
      : OfflineSourceFormat.rasterTiles;

  /// The selectable online base maps. OpenTopoMap includes provider-rendered
  /// contours and hillshade, so viewing it never downloads separate height data.
  List<MapProviderConfig> get baseLayers {
    final candidates = [
      mapProvider,
      MapProviderConfig.cyclOsm(),
      MapProviderConfig.openTopoMap,
      ...MapProviderConfig.onlineImageryLayers,
    ];
    final seen = <String>{};
    return [
      for (final layer in candidates)
        if (seen.add(layer.id)) layer,
    ];
  }

  /// Whether this build can expose the seven-tap internal-release unlock.
  bool get publicRasterDevUnlockAvailable =>
      _publicRasterDevUnlockCompiled && !publicRasterDevDownloadsUnlocked;

  /// Whether the hidden unlock may promote this specific raster provider.
  bool canUnlockRasterProvider(MapProviderConfig provider) =>
      provider.isPublicDevelopmentRaster ||
      (_authorizedViewRasterDevUnlockCompiled &&
          provider.authorizedDebugDownloadsOnly);

  /// Raster sources currently allowed for area download. Debug providers carry
  /// their permission directly; an internal release can grant the same local
  /// policy after the persisted developer unlock is confirmed.
  List<MapProviderConfig> get rasterDownloadProviders => [
    for (final layer in baseLayers)
      if (layer.offlineDownloadsAllowed)
        layer
      else if (publicRasterDevDownloadsUnlocked &&
          canUnlockRasterProvider(layer))
        layer.withDevelopmentDownloadEnabled(),
  ];

  /// Resolves a persisted provider id to the current provider configuration.
  MapProviderConfig? mapProviderById(String id) {
    for (final layer in rasterDownloadProviders) {
      if (layer.id == id) return layer;
    }
    for (final layer in baseLayers) {
      if (layer.id == id) return layer;
    }
    return null;
  }

  /// The base layer currently shown for online rendering and attribution.
  /// Defaults to [mapProvider] when nothing valid is selected.
  MapProviderConfig get activeMapLayer => baseLayers.firstWhere(
    (layer) => layer.id == activeMapLayerId,
    orElse: () => mapProvider,
  );

  StreamSubscription<Position>? _positionSubscription;
  Timer? _elapsedTimer;

  /// Time since the last whole second counted by [_elapsedTimer].
  final Stopwatch _sinceElapsedTick = Stopwatch();
  List<LatLng> _plannedNavRoute = const [];
  List<LatLng> _navRoute = const [];
  List<LatLng> _navJunctions = const [];
  RouteChoiceMap? _navChoices;
  TrailNetwork _navTrailNetwork = const TrailNetwork([]);
  ForwardRouteRecoveryResult? _activeForwardRecovery;
  DateTime? _lastForwardRecoveryAttemptAt;
  int _navigationGeneration = 0;
  bool _loadingNavigationNetwork = false;
  DateTime? _lastNavigationNetworkAt;
  LatLng? _navigationNetworkCenter;
  String? _navigationActivityId;
  double _plannedRouteProgressMeters = 0;
  List<LatLng> _backNavigationPath = const [];
  LatLng? _backNavigationDestination;
  String? _backNavigationLabel;

  bool get navigatingBack => _backNavigationPath.length >= 2;
  List<LatLng> get backNavigationPath => _navigationBackPlanner.remainingPath(
    _backNavigationPath,
    navStatus.routeCompletedMeters ?? 0,
  );
  LatLng? get backNavigationDestination => _backNavigationDestination;
  String? get backNavigationLabel => _backNavigationLabel;
  double get plannedRouteProgressMeters => _plannedRouteProgressMeters;
  bool get backNavigationArrived =>
      navigatingBack &&
      (navStatus.routeRemainingMeters ?? double.infinity) <= 15;
  bool get canNavigateBackHome =>
      activeActivity != null &&
      ((_plannedNavRoute.length >= 2 && _plannedRouteProgressMeters > 5) ||
          activeActivity!.samples.length >= 2);
  bool get canNavigateBackToRoutePoint =>
      activeActivity != null && _plannedNavRoute.length >= 2;

  static Future<AppStore> create() async {
    final repository = AppRepository(AppDatabase());
    final tileStore = await TileStore.create();
    final appVersion = await const AppVersionService().load();
    final provider = MapProviderConfig.fromEnvironment();
    final downloader = OfflineDownloadService(
      repository: repository,
      store: tileStore,
      config: provider,
    );
    final vectorConverter = VectorAreaConversionService(
      repository: repository,
      store: tileStore,
      config: provider,
      terrainBaker: TerrariumVectorTerrainBaker(
        config: MapProviderConfig.terrainSource(),
      ),
    );
    final store = AppStore._(
      repository: repository,
      tileStore: tileStore,
      appVersion: appVersion,
      mapProvider: provider,
      downloader: downloader,
      vectorConverter: vectorConverter,
      routeTrailBuilder: RouteTrailBuilder(
        cache: TrailNetworkCache(
          directory: Directory(
            p.join(tileStore.root.parent.path, 'routing_network'),
          ),
        ),
        // Route snapping and Follow-trails routing use trails plus roads of any
        // kind, so a route can stitch onto residential streets and service
        // roads as well as paths and tracks.
        extractor: const TrailExtractor(
          trailClasses: TrailExtractor.trailAndRoadClasses,
        ),
      ),
      onlineRoutes: OnlineRouteService(),
      elevationProfiles: ElevationProfileService(
        config: MapProviderConfig.terrainSource(),
        directory: Directory(
          p.join(tileStore.root.parent.path, 'elevation_profiles'),
        ),
      ),
      backgroundDownloads: DownloadForegroundService(),
      navigationAlertFeedback: NavigationAlertFeedback.device(),
      publicRasterDevUnlockCompiled:
          MapProviderConfig.publicRasterDevUnlockCompiled,
      authorizedViewRasterDevUnlockCompiled:
          MapProviderConfig.authorizedViewRasterDevUnlockCompiled,
    );
    await store.reload();
    return store;
  }

  static Future<AppStore> forTesting({
    required AppRepository repository,
    required TileStore tileStore,
    required MapProviderConfig mapProvider,
    AppVersionInfo appVersion = const AppVersionInfo(
      appName: 'RunTiyul',
      packageName: 'com.bernoulli.trailrunner.trail_runner',
      version: '0.0.0',
      buildNumber: '0',
    ),
    OfflineDownloadService? downloader,
    VectorAreaConversionService? vectorConverter,
    DownloadForegroundService? backgroundDownloads,
    NavigationAlertFeedback? navigationAlertFeedback,
    RouteTrailBuilder? routeTrailBuilder,
    OnlineRouteService? onlineRoutes,
    ElevationProfileService? elevationProfiles,
    LocationService locationService = const LocationService(),
    bool publicRasterDevUnlockCompiled = false,
    bool authorizedViewRasterDevUnlockCompiled = false,
  }) async {
    final store = AppStore._(
      repository: repository,
      tileStore: tileStore,
      appVersion: appVersion,
      mapProvider: mapProvider,
      downloader:
          downloader ??
          OfflineDownloadService(
            repository: repository,
            store: tileStore,
            config: mapProvider,
          ),
      vectorConverter:
          vectorConverter ??
          VectorAreaConversionService(
            repository: repository,
            store: tileStore,
            config: mapProvider,
          ),
      routeTrailBuilder:
          routeTrailBuilder ??
          RouteTrailBuilder(
            extractor: const TrailExtractor(
              trailClasses: TrailExtractor.trailAndRoadClasses,
            ),
          ),
      onlineRoutes: onlineRoutes ?? OnlineRouteService(),
      elevationProfiles: elevationProfiles ?? ElevationProfileService.offline(),
      locationService: locationService,
      backgroundDownloads: backgroundDownloads ?? DownloadForegroundService(),
      navigationAlertFeedback:
          navigationAlertFeedback ?? NavigationAlertFeedback.silent(),
      publicRasterDevUnlockCompiled: publicRasterDevUnlockCompiled,
      authorizedViewRasterDevUnlockCompiled:
          authorizedViewRasterDevUnlockCompiled,
    );
    await store.reload();
    return store;
  }

  Future<void> reload() async {
    loading = true;
    notifyListeners();
    try {
      routes = await repository.loadRoutes();
      activities = await repository.loadActivities();
      offlineAreas = await repository.loadOfflineAreas();
      offlineAreas = await _applySavedOfflineOrder(offlineAreas);
      await _cleanupLegacyTerrainStorage();
      await _loadAppVersionState();
      final savedMapMode = await repository.loadSetting(_mapTileModeSetting);
      mapTileMode =
          MapTileMode.values
              .where((mode) => mode.name == savedMapMode)
              .firstOrNull ??
          MapTileMode.auto;
      final savedLayer = await repository.loadSetting(_activeMapLayerSetting);
      activeMapLayerId =
          (savedLayer != null &&
              baseLayers.any((layer) => layer.id == savedLayer))
          ? savedLayer
          : mapProvider.id;
      final savedVectorSource = await repository.loadSetting(
        _vectorSourceSetting,
      );
      vectorSourceUrl =
          (savedVectorSource != null && savedVectorSource.isNotEmpty)
          ? savedVectorSource
          : mapProvider.vectorSourceUrl;
      final savedSnap = await repository.loadSetting(_snapRoutesSetting);
      snapRoutesToTrails = savedSnap == null ? true : savedSnap == 'true';
      final savedRecordingMapFollow = await repository.loadSetting(
        _recordingMapFollowSetting,
      );
      recordingMapFollow = savedRecordingMapFollow == null
          ? true
          : savedRecordingMapFollow == 'true';
      final savedRecordingMapOrientation = await repository.loadSetting(
        _recordingMapOrientationSetting,
      );
      recordingMapOrientation = MapOrientationMode.values.firstWhere(
        (mode) => mode.name == savedRecordingMapOrientation,
        orElse: () => MapOrientationMode.courseUp,
      );
      final savedPublicRasterUnlock = await repository.loadSetting(
        _publicRasterDevUnlockSetting,
      );
      publicRasterDevDownloadsUnlocked =
          _publicRasterDevUnlockCompiled && savedPublicRasterUnlock == 'true';
      final savedNav = await repository.loadSetting(_navAlertConfigSetting);
      if (savedNav != null && savedNav.isNotEmpty) {
        try {
          navAlertConfig = NavAlertConfig.fromJson(
            jsonDecode(savedNav) as Map<String, dynamic>,
          );
        } on Object {
          navAlertConfig = const NavAlertConfig();
        }
      }
      _navMonitor.config = navAlertConfig;
      for (var index = 0; index < offlineAreas.length; index++) {
        final area = offlineAreas[index];
        if (area.status != OfflineAreaStatus.downloading) continue;
        final recovered = OfflineArea(
          id: area.id,
          name: area.name,
          bounds: area.bounds,
          minZoom: area.minZoom,
          maxZoom: area.maxZoom,
          providerId: area.providerId,
          status: OfflineAreaStatus.paused,
          totalTiles: area.totalTiles,
          completedTiles: area.completedTiles,
          actualBytes: area.actualBytes,
          createdAt: area.createdAt,
          updatedAt: DateTime.now().toUtc(),
          lastError: 'Download was interrupted and can be resumed.',
          sourceFormat: area.sourceFormat,
        );
        offlineAreas[index] = recovered;
        await repository.saveOfflineArea(recovered);
      }
      activeActivity = activities
          .where((activity) => activity.status != ActivityStatus.completed)
          .firstOrNull;
      if (activeActivity != null &&
          activeActivity!.status == ActivityStatus.recording) {
        activeActivity = activeActivity!.copyWith(
          status: ActivityStatus.paused,
        );
        await repository.updateActivity(activeActivity!);
      }
      if (activeActivity != null) _beginNavigation();
      errorMessage = null;
    } on Object catch (error) {
      errorMessage = 'Could not load local data: $error';
    } finally {
      loading = false;
      notifyListeners();
    }
  }

  void selectRoute(TrailRoute? route) {
    selectedRoute = route;
    if (route != null) {
      focusedOfflineArea = null;
      _restoreMapModeAfterOfflinePreview();
    }
    notifyListeners();
  }

  /// Whether the main map should present the ongoing run. Previewing an offline
  /// area or choosing a different route temporarily takes the map over.
  bool get mapShowsActiveRun {
    final activity = activeActivity;
    if (activity == null || focusedOfflineArea != null) return false;
    return selectedRoute == null || selectedRoute!.id == activity.routeId;
  }

  /// Returns the main map to the ongoing run. Changes presentation only; the
  /// recording and its navigation state are untouched.
  void showActiveRunOnMap() {
    final activity = activeActivity;
    if (activity == null) return;
    selectedRoute = routes
        .where((route) => route.id == activity.routeId)
        .firstOrNull;
    focusedOfflineArea = null;
    _restoreMapModeAfterOfflinePreview();
    notifyListeners();
  }

  void focusOfflineArea(OfflineArea? area) {
    focusedOfflineArea = area;
    if (area == null) _restoreMapModeAfterOfflinePreview();
    notifyListeners();
  }

  /// MAP-009/MAP-011: previews saved coverage in Offline mode without replacing
  /// the user's persisted map-source preference.
  void previewOfflineArea(OfflineArea area) {
    _mapTileModeBeforeOfflinePreview ??= mapTileMode;
    focusedOfflineArea = area;
    mapTileMode = MapTileMode.offline;
    notifyListeners();
  }

  void _restoreMapModeAfterOfflinePreview() {
    final previousMode = _mapTileModeBeforeOfflinePreview;
    _mapTileModeBeforeOfflinePreview = null;
    if (previousMode != null) mapTileMode = previousMode;
  }

  Future<void> acknowledgeAppUpdate() async {
    try {
      await repository.saveSetting(
        _lastAcknowledgedAppVersionSetting,
        appVersion.identity,
      );
      previousAppVersion = null;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not save the installed app version: $error');
    }
  }

  Future<void> importGpx() async {
    try {
      var route = await _gpxService.pickAndImport();
      if (routes.any((existing) => existing.name == route.name)) {
        route = TrailRoute(
          id: route.id,
          name: '${route.name} (${routes.length + 1})',
          source: route.source,
          createdAt: route.createdAt,
          updatedAt: route.updatedAt,
          points: route.points,
        );
      }
      final importedGeometry = route.points
          .map((point) => point.latLng)
          .toList(growable: false);
      final cleanedGeometry = _routeGeometryCleaner.clean(importedGeometry);
      if (_geometryDiffers(importedGeometry, cleanedGeometry)) {
        route = _withGeometry(
          route,
          cleanedGeometry,
          updatedAt: route.updatedAt,
        );
      }
      await _saveRoute(route);
      routes = [route, ...routes];
      selectedRoute = route;
      errorMessage = null;
      notifyListeners();
      if (snapRoutesToTrails && vectorSourceUrl.isNotEmpty) {
        unawaited(_snapSavedRoute(route, reportErrors: false));
      }
    } on GpxImportCancelled {
      return;
    } on Object catch (error) {
      _setError('Could not import GPX: $error');
    }
  }

  /// RTE-014: saves a route found online. The geometry already follows mapped
  /// ways, so it is stored as downloaded, without cleaning or snapping.
  Future<TrailRoute?> saveOnlineRoute(
    String name,
    List<RoutePoint> points,
  ) async {
    final now = DateTime.now().toUtc();
    final route = TrailRoute(
      id: RouteId.generate().value,
      name: routes.any((existing) => existing.name == name)
          ? '$name (${routes.length + 1})'
          : name,
      source: RouteSource.online,
      createdAt: now,
      updatedAt: now,
      points: points,
    );
    try {
      await _saveRoute(route);
      routes = [route, ...routes];
      // Browsing during a run must not change the route being followed.
      if (activeActivity == null) selectedRoute = route;
      errorMessage = null;
      notifyListeners();
      return route;
    } on Object catch (error) {
      _setError('Could not save route: $error');
      return null;
    }
  }

  Future<bool> saveManualRoute(
    String name,
    List<LatLng> points, {
    bool? snapToTrailsOverride,
    bool preserveGeometry = false,
  }) async {
    if (points.length < 2) {
      _setError('A route needs at least two map points.');
      return false;
    }
    final cleanedPoints = preserveGeometry
        ? points
        : _routeGeometryCleaner.clean(points);
    final trimmed = name.trim();
    final now = DateTime.now().toUtc();
    final route = TrailRoute(
      id: RouteId.generate().value,
      name: trimmed.isEmpty ? 'Route ${routes.length + 1}' : trimmed,
      source: RouteSource.manual,
      createdAt: now,
      updatedAt: now,
      points: cleanedPoints
          .map(
            (point) => RoutePoint(
              latitude: point.latitude,
              longitude: point.longitude,
            ),
          )
          .toList(),
    );
    try {
      await _saveRoute(route);
      routes = [route, ...routes];
      selectedRoute = route;
      errorMessage = null;
      notifyListeners();
      // Snapping to nearby trails needs the network, so it runs after the
      // route is saved and visible rather than blocking the save.
      if ((snapToTrailsOverride ?? snapRoutesToTrails) &&
          vectorSourceUrl.isNotEmpty) {
        unawaited(_snapSavedRoute(route, reportErrors: false));
      }
      return true;
    } on Object catch (error) {
      _setError('Could not save route: $error');
      return false;
    }
  }

  Future<RouteSnapOutcome> snapRouteToTrails(TrailRoute route) =>
      _snapSavedRoute(route, reportErrors: true);

  Future<RouteSnapOutcome> _snapSavedRoute(
    TrailRoute route, {
    required bool reportErrors,
  }) async {
    if (vectorSourceUrl.isEmpty) return RouteSnapOutcome.unavailable;
    try {
      final original = route.points
          .map((point) => point.latLng)
          .toList(growable: false);
      final checkpointRouting = route.source == RouteSource.manual;
      final cleaned = checkpointRouting
          ? original
          : _routeGeometryCleaner.clean(original);
      final result = await routeTrailBuilder.snapToTrails(
        cleaned,
        vectorSourceUrl,
        allowNetwork: mapTileMode != MapTileMode.offline,
        checkpointRouting: checkpointRouting,
      );
      if (!result.matched) return RouteSnapOutcome.unavailable;
      if (_disposed ||
          !identical(
            routes.where((item) => item.id == route.id).firstOrNull,
            route,
          )) {
        return RouteSnapOutcome.unchanged;
      }
      final geometry = result.snapped;
      if (geometry.length < 2 || !_geometryDiffers(original, geometry)) {
        return RouteSnapOutcome.unchanged;
      }
      final updated = _withGeometry(route, geometry);
      await _saveRoute(updated);
      routes = routes
          .map((item) => item.id == updated.id ? updated : item)
          .toList();
      if (selectedRoute?.id == updated.id) selectedRoute = updated;
      notifyListeners();
      return result.hasDirectConnections
          ? RouteSnapOutcome.updatedWithDirectConnections
          : RouteSnapOutcome.updated;
    } on Object catch (error) {
      if (reportErrors) _setError('Could not snap route to trails: $error');
      return RouteSnapOutcome.failed;
    }
  }

  TrailRoute _withGeometry(
    TrailRoute route,
    List<LatLng> geometry, {
    DateTime? updatedAt,
  }) => TrailRoute(
    id: route.id,
    name: route.name,
    source: route.source,
    createdAt: route.createdAt,
    updatedAt: updatedAt ?? DateTime.now().toUtc(),
    points: geometry
        .map((point) {
          final original = route.points
              .where(
                (candidate) =>
                    _distance.metersBetween(candidate.latLng, point) <= 1,
              )
              .firstOrNull;
          return RoutePoint(
            latitude: point.latitude,
            longitude: point.longitude,
            elevation: original?.elevation,
            recordedAt: original?.recordedAt,
          );
        })
        .toList(growable: false),
  );

  bool _geometryDiffers(List<LatLng> original, List<LatLng> candidate) {
    if (original.length != candidate.length) return true;
    for (var index = 0; index < original.length; index++) {
      if (_distance.metersBetween(original[index], candidate[index]) > 1) {
        return true;
      }
    }
    return false;
  }

  /// Replaces an existing route's name and waypoints in place, keeping its id,
  /// source, and creation time. Used by the editor when editing an existing
  /// route rather than creating a new one.
  Future<bool> updateManualRoute(
    TrailRoute original,
    String name,
    List<LatLng> points, {
    bool? snapToTrailsOverride,
    bool preserveGeometry = false,
  }) async {
    if (points.length < 2) {
      _setError('A route needs at least two map points.');
      return false;
    }
    final cleanedPoints = preserveGeometry
        ? points
        : _routeGeometryCleaner.clean(points);
    final trimmed = name.trim();
    final updated = TrailRoute(
      id: original.id,
      name: trimmed.isEmpty ? original.name : trimmed,
      source: original.source,
      createdAt: original.createdAt,
      updatedAt: DateTime.now().toUtc(),
      points: _withGeometry(original, cleanedPoints).points,
    );
    try {
      await _saveRoute(updated);
      routes = routes
          .map((item) => item.id == updated.id ? updated : item)
          .toList();
      if (selectedRoute?.id == updated.id) selectedRoute = updated;
      errorMessage = null;
      notifyListeners();
      if ((snapToTrailsOverride ?? snapRoutesToTrails) &&
          vectorSourceUrl.isNotEmpty) {
        unawaited(_snapSavedRoute(updated, reportErrors: false));
      }
      return true;
    } on Object catch (error) {
      _setError('Could not update route: $error');
      return false;
    }
  }

  /// Saves [route] and, when online, fetches its heights in the background so
  /// its profile also opens offline.
  Future<void> _saveRoute(TrailRoute route) async {
    await repository.saveRoute(route);
    unawaited(routeElevation(route));
  }

  /// RTE-015: the height profile of [route]. Set [saved] to false for a
  /// preview, whose heights are not kept on disk.
  Future<Result<ElevationProfile>> routeElevation(
    TrailRoute route, {
    bool saved = true,
  }) => elevationProfiles.load(
    ElevationPath(
      [for (final point in route.points) point.latLng],
      elevations: [for (final point in route.points) point.elevation],
    ),
    recordedSource: ElevationSource.file,
    allowNetwork: mapTileMode != MapTileMode.offline,
    cacheId: saved ? route.id : null,
  );

  /// RTE-015: the height profile of a recorded run.
  Future<Result<ElevationProfile>> activityElevation(RunActivity activity) {
    final samples = activity.samples;
    return elevationProfiles.load(
      ElevationPath(
        [for (final sample in samples) sample.latLng],
        elevations: [for (final sample in samples) sample.altitude],
        // Recording adds no distance across a long outage; neither does this.
        gaps: {
          for (var i = 1; i < samples.length; i++)
            if (samples[i].recordedAt.difference(samples[i - 1].recordedAt) >=
                _locationSampleFilter.maximumContinuousGap)
              i,
        },
      ),
      recordedSource: ElevationSource.gps,
      preferTerrain: true,
      allowNetwork: mapTileMode != MapTileMode.offline,
      cacheId: activity.id,
    );
  }

  Future<void> deleteRoute(TrailRoute route) async {
    try {
      await repository.deleteRoute(route.id);
      unawaited(elevationProfiles.remove(route.id));
      routes = routes.where((item) => item.id != route.id).toList();
      if (selectedRoute?.id == route.id) selectedRoute = null;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not delete route: $error');
    }
  }

  Future<void> renameRoute(TrailRoute route, String name) async {
    if (name.trim().isEmpty) {
      _setError('Route name cannot be empty.');
      return;
    }
    final updated = TrailRoute(
      id: route.id,
      name: name.trim(),
      source: route.source,
      createdAt: route.createdAt,
      updatedAt: DateTime.now().toUtc(),
      points: route.points,
      distanceMeters: route.distanceMeters,
    );
    try {
      await _saveRoute(updated);
      routes = routes
          .map((item) => item.id == updated.id ? updated : item)
          .toList();
      if (selectedRoute?.id == updated.id) selectedRoute = updated;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not rename route: $error');
    }
  }

  Future<void> duplicateRoute(TrailRoute route) async {
    final now = DateTime.now().toUtc();
    final duplicate = TrailRoute(
      id: RouteId.generate().value,
      name: '${route.name} copy',
      source: route.source,
      createdAt: now,
      updatedAt: now,
      points: route.points,
      distanceMeters: route.distanceMeters,
    );
    try {
      await _saveRoute(duplicate);
      routes = [duplicate, ...routes];
      selectedRoute = duplicate;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not duplicate route: $error');
    }
  }

  Future<void> locate() async {
    try {
      final position = await _locationService.current();
      currentLocation = LatLng(position.latitude, position.longitude);
      errorMessage = null;
      notifyListeners();
    } on Object catch (error) {
      _setError('Location unavailable: $error');
    }
  }

  Future<void> setMapTileMode(MapTileMode mode) async {
    try {
      await repository.saveSetting(_mapTileModeSetting, mode.name);
      _mapTileModeBeforeOfflinePreview = null;
      mapTileMode = mode;
      errorMessage = null;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not save the map source: $error');
    }
  }

  /// Persists which base map layer is shown for online rendering. Only affects
  /// the displayed online tiles and attribution; offline coverage and downloads
  /// stay bound to [mapProvider].
  Future<void> setActiveMapLayer(String layerId) async {
    if (!baseLayers.any((layer) => layer.id == layerId)) return;
    if (layerId == activeMapLayerId) return;
    try {
      await repository.saveSetting(_activeMapLayerSetting, layerId);
      activeMapLayerId = layerId;
      errorMessage = null;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not save the map layer: $error');
    }
  }

  /// Persists the vector map data source (an MBTiles URL or local path). When
  /// set, offline areas are downloaded as free vector data and converted to
  /// raster tiles on the device.
  Future<void> setVectorSourceUrl(String url) async {
    try {
      final trimmed = url.trim();
      await repository.saveSetting(_vectorSourceSetting, trimmed);
      vectorSourceUrl = trimmed;
      errorMessage = null;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not save the map data source: $error');
    }
  }

  /// Permanently enables public-raster development downloads on this device for
  /// an explicitly compiled internal-release build. Returns false in normal
  /// release builds, where the capability does not exist.
  Future<bool> enablePublicRasterDevDownloads() async {
    if (!_publicRasterDevUnlockCompiled) return false;
    try {
      await repository.saveSetting(_publicRasterDevUnlockSetting, 'true');
      publicRasterDevDownloadsUnlocked = true;
      errorMessage = null;
      notifyListeners();
      return true;
    } on Object catch (error) {
      _setError('Could not enable developer raster downloads: $error');
      return false;
    }
  }

  /// Persists whether saved routes are snapped onto nearby real trails.
  Future<void> setSnapRoutesToTrails(bool value) async {
    try {
      await repository.saveSetting(_snapRoutesSetting, '$value');
      snapRoutesToTrails = value;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not save the snap setting: $error');
    }
  }

  Future<void> setRecordingMapFollow(bool value) async {
    try {
      await repository.saveSetting(_recordingMapFollowSetting, '$value');
      recordingMapFollow = value;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not save map following: $error');
    }
  }

  Future<void> setRecordingMapOrientation(MapOrientationMode mode) async {
    try {
      await repository.saveSetting(_recordingMapOrientationSetting, mode.name);
      recordingMapOrientation = mode;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not save map orientation: $error');
    }
  }

  /// Persists the live navigation alert configuration.
  Future<void> setNavAlertConfig(NavAlertConfig config) async {
    try {
      await repository.saveSetting(
        _navAlertConfigSetting,
        jsonEncode(config.toJson()),
      );
      navAlertConfig = config;
      _navMonitor.config = config;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not save alert settings: $error');
    }
  }

  /// Plays a representative alert with the settings currently shown in the UI.
  Future<NavigationFeedbackResult> previewNavigationAlert(
    NavAlert alert, {
    NavAlertConfig? config,
  }) {
    final effectiveConfig = config ?? navAlertConfig;
    final status = switch (alert) {
      NavAlert.offRoute => NavStatus(
        offRoute: true,
        distanceToRouteMeters: effectiveConfig.offRouteMeters + 10,
        bearingToRouteDegrees: 90,
        routeRelativeDirection: RouteRelativeDirection.right,
        triggered: alert,
      ),
      NavAlert.offRouteReminder => NavStatus(
        offRoute: true,
        distanceToRouteMeters: effectiveConfig.offRouteMeters + 40,
        bearingToRouteDegrees: 90,
        routeRelativeDirection: RouteRelativeDirection.right,
        offRouteTrend: OffRouteTrend.movingAway,
        triggered: alert,
      ),
      NavAlert.junction => NavStatus(
        offRoute: false,
        junctionDistanceMeters: effectiveConfig.junctionMeters,
        junctionTurn: TurnDirection.left,
        junctionTurnDegrees: -90,
        maneuverPhase: ManeuverPhase.advance,
        triggered: alert,
      ),
      NavAlert.progress => const NavStatus(
        offRoute: false,
        routeCompletedMeters: 8000,
        routeRemainingMeters: 3000,
        triggered: NavAlert.progress,
      ),
      NavAlert.none => NavStatus.idle,
    };
    return _navigationAlertFeedback.notify(
      status,
      mode: effectiveConfig.feedbackMode,
    );
  }

  Future<void> startActivity() async {
    if (activeActivity != null) {
      _setError('Finish or discard the current activity first.');
      return;
    }
    try {
      await _locationService.ensurePermission();
      final activity = RunActivity(
        id: ActivityId.generate().value,
        routeId: selectedRoute?.id,
        status: ActivityStatus.recording,
        startedAt: DateTime.now().toUtc(),
        elapsed: Duration.zero,
        distanceMeters: 0,
        elevationGainMeters: 0,
        samples: const [],
      );
      await repository.createActivity(activity);
      activeActivity = activity;
      currentCourseDegrees = null;
      activities = [activity, ...activities];
      _beginNavigation();
      _startLocationStream();
      _startElapsedTimer();
      errorMessage = null;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not start recording: $error');
    }
  }

  Future<void> pauseActivity() async {
    final activity = activeActivity;
    if (activity == null || activity.status != ActivityStatus.recording) return;
    await _positionSubscription?.cancel();
    _positionSubscription = null;
    _elapsedTimer?.cancel();
    activeActivity = activity.copyWith(status: ActivityStatus.paused);
    await repository.updateActivity(activeActivity!);
    _replaceActivity(activeActivity!);
  }

  Future<void> resumeActivity() async {
    final activity = activeActivity;
    if (activity == null || activity.status != ActivityStatus.paused) return;
    try {
      await _locationService.ensurePermission();
      activeActivity = activity.copyWith(status: ActivityStatus.recording);
      await repository.updateActivity(activeActivity!);
      _replaceActivity(activeActivity!);
      _beginNavigation();
      _startLocationStream();
      _startElapsedTimer();
    } on Object catch (error) {
      _setError('Could not resume recording: $error');
    }
  }

  /// Ends the current lap of the run and starts the next one.
  Future<void> markLap() async {
    final activity = activeActivity;
    if (activity == null || activity.status != ActivityStatus.recording) return;
    final elapsed = _preciseElapsed(activity);
    final previous = activity.lapMarks.lastOrNull?.elapsed ?? Duration.zero;
    // An accidental double tap must not create an empty lap.
    if (elapsed - previous < const Duration(seconds: 2)) return;
    final updated = activity.copyWith(
      lapMarks: [
        ...activity.lapMarks,
        LapMark(elapsed: elapsed, distanceMeters: activity.distanceMeters),
      ],
    );
    activeActivity = updated;
    _replaceActivity(updated, persist: false);
    try {
      await repository.appendLapMark(updated);
    } on Object catch (error) {
      final current = activeActivity;
      if (current != null && current.id == activity.id) {
        activeActivity = current.copyWith(lapMarks: activity.lapMarks);
        _replaceActivity(activeActivity!, persist: false);
      }
      _setError('Could not save the lap: $error');
    }
  }

  Future<void> finishActivity() async {
    final activity = activeActivity;
    if (activity == null) return;
    await _positionSubscription?.cancel();
    _positionSubscription = null;
    _elapsedTimer?.cancel();
    final completed = activity.copyWith(
      status: ActivityStatus.completed,
      endedAt: DateTime.now().toUtc(),
    );
    try {
      await repository.updateActivity(completed);
      unawaited(activityElevation(completed));
      _replaceActivity(completed);
      activeActivity = null;
      _endNavigation();
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not finish activity: $error');
    }
  }

  Future<void> discardActivity() async {
    final activity = activeActivity;
    if (activity == null) return;
    await _positionSubscription?.cancel();
    _positionSubscription = null;
    _elapsedTimer?.cancel();
    try {
      await repository.deleteActivity(activity.id);
      unawaited(elevationProfiles.remove(activity.id));
      activities = activities.where((item) => item.id != activity.id).toList();
      activeActivity = null;
      _endNavigation();
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not discard activity: $error');
    }
  }

  Future<void> deleteActivity(RunActivity activity) async {
    try {
      await repository.deleteActivity(activity.id);
      unawaited(elevationProfiles.remove(activity.id));
      activities = activities.where((item) => item.id != activity.id).toList();
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not delete activity: $error');
    }
  }

  Future<void> exportActivity(RunActivity activity) async {
    try {
      final exported = await _gpxService.exportActivity(activity);
      if (!exported) return;
      errorMessage = null;
      notifyListeners();
    } on Object catch (error) {
      _setError('Could not export activity: $error');
    }
  }

  bool navigateBackHome() {
    final activity = activeActivity;
    if (activity == null) return false;
    final plan = _navigationBackPlanner.planHome(
      plannedRoute: _plannedNavRoute,
      breadcrumbs: activity.samples
          .map((sample) => sample.latLng)
          .toList(growable: false),
      completedRouteMeters: _plannedRouteProgressMeters,
      currentPosition: currentLocation ?? activity.samples.lastOrNull?.latLng,
      headingDegrees:
          currentCourseDegrees ?? activity.samples.lastOrNull?.heading,
    );
    if (plan == null) {
      _setError('Move farther from the start before navigating back.');
      return false;
    }
    _activateBackNavigation(plan, 'Home / start');
    return true;
  }

  bool navigateBackToRoutePoint(LatLng target) {
    final activity = activeActivity;
    if (activity == null || _plannedNavRoute.length < 2) return false;
    final plan = _navigationBackPlanner.planToRoutePoint(
      plannedRoute: _plannedNavRoute,
      target: target,
      completedRouteMeters: _plannedRouteProgressMeters,
      currentPosition: currentLocation ?? activity.samples.lastOrNull?.latLng,
      headingDegrees:
          currentCourseDegrees ?? activity.samples.lastOrNull?.heading,
    );
    if (plan == null) {
      _setError('Choose a different point on the active route.');
      return false;
    }
    _activateBackNavigation(plan, 'Selected route point');
    return true;
  }

  void _activateBackNavigation(NavigationBackPlan plan, String label) {
    _backNavigationPath = plan.path;
    _backNavigationDestination = plan.destination;
    _backNavigationLabel = label;
    _navRoute = plan.path;
    _navMonitor
      ..config = navAlertConfig
      ..reset();
    navStatus = NavStatus.idle;
    _activeForwardRecovery = null;
    _lastForwardRecoveryAttemptAt = null;
    errorMessage = null;
    notifyListeners();
  }

  void cancelBackNavigation() {
    if (!navigatingBack) return;
    _backNavigationPath = const [];
    _backNavigationDestination = null;
    _backNavigationLabel = null;
    _navRoute = _plannedNavRoute;
    _navMonitor
      ..config = navAlertConfig
      ..reset(routeProgressMeters: _plannedRouteProgressMeters);
    navStatus = NavStatus.idle;
    _activeForwardRecovery = null;
    _lastForwardRecoveryAttemptAt = null;
    notifyListeners();
  }

  void _startLocationStream() {
    _positionSubscription?.cancel();
    _positionSubscription = _locationService.positions().listen(
      (position) => unawaited(_acceptPosition(position)),
      onError: (Object error) => unawaited(_handleLocationStreamError(error)),
    );
  }

  Future<void> _handleLocationStreamError(Object error) async {
    final activity = activeActivity;
    if (activity == null || activity.status != ActivityStatus.recording) return;
    await _positionSubscription?.cancel();
    _positionSubscription = null;
    _elapsedTimer?.cancel();
    final paused = activity.copyWith(status: ActivityStatus.paused);
    activeActivity = paused;
    try {
      await repository.updateActivity(paused);
      _replaceActivity(paused);
      _setError('Recording was paused because GPS stopped: $error');
    } on Object catch (saveError) {
      _setError(
        'GPS stopped and the paused state could not be saved: $saveError',
      );
    }
  }

  void _beginNavigation() {
    if (_navigationActivityId == activeActivity?.id && _navRoute.isNotEmpty) {
      return;
    }
    _navigationActivityId = activeActivity?.id;
    _navigationGeneration++;
    _loadingNavigationNetwork = false;
    _lastNavigationNetworkAt = null;
    _navigationNetworkCenter = null;
    _navMonitor
      ..config = navAlertConfig
      ..reset();
    navStatus = NavStatus.idle;
    final route = routes
        .where((item) => item.id == activeActivity?.routeId)
        .firstOrNull;
    _plannedNavRoute = route == null
        ? const []
        : route.points.map((point) => point.latLng).toList(growable: false);
    _navRoute = _plannedNavRoute;
    _plannedRouteProgressMeters = 0;
    _backNavigationPath = const [];
    _backNavigationDestination = null;
    _backNavigationLabel = null;
    _navJunctions = const [];
    _navChoices = null;
    _navTrailNetwork = const TrailNetwork([]);
    _activeForwardRecovery = null;
    _lastForwardRecoveryAttemptAt = null;
    if (route != null && _navRoute.length >= 2 && vectorSourceUrl.isNotEmpty) {
      unawaited(
        _loadNavigationNetwork(
          currentLocation ?? _navRoute.first,
          DateTime.now().toUtc(),
        ),
      );
    }
  }

  Future<void> _loadNavigationNetwork(
    LatLng position,
    DateTime timestamp,
  ) async {
    if (_loadingNavigationNetwork || _disposed) return;
    _loadingNavigationNetwork = true;
    _lastNavigationNetworkAt = timestamp;
    final generation = _navigationGeneration;
    try {
      final network = await routeTrailBuilder.networkNearPoint(
        position,
        vectorSourceUrl,
        allowNetwork: mapTileMode != MapTileMode.offline,
      );
      if (_disposed || generation != _navigationGeneration) return;
      _navTrailNetwork = network;
      _navigationNetworkCenter = position;
      _activeForwardRecovery = null;
      _lastForwardRecoveryAttemptAt = null;
      _navChoices = RouteChoiceMap(network);
      _navJunctions = navAlertConfig.junctionEnabled
          ? network.junctions()
          : const [];
    } on Object {
      // Network navigation is best-effort; the planned route remains visible.
    } finally {
      if (generation == _navigationGeneration) {
        _loadingNavigationNetwork = false;
      }
    }
  }

  void _endNavigation() {
    _navigationGeneration++;
    _navigationActivityId = null;
    _loadingNavigationNetwork = false;
    _lastNavigationNetworkAt = null;
    _navigationNetworkCenter = null;
    _plannedNavRoute = const [];
    _navRoute = const [];
    _navJunctions = const [];
    _navChoices = null;
    _navTrailNetwork = const TrailNetwork([]);
    _activeForwardRecovery = null;
    _lastForwardRecoveryAttemptAt = null;
    _plannedRouteProgressMeters = 0;
    _backNavigationPath = const [];
    _backNavigationDestination = null;
    _backNavigationLabel = null;
    navStatus = NavStatus.idle;
    currentCourseDegrees = null;
    _navMonitor.reset();
  }

  void _updateNavigation(
    LatLng position, {
    double? headingDegrees,
    required DateTime timestamp,
  }) {
    if (_navRoute.length < 2) return;
    final networkExpired =
        _lastNavigationNetworkAt == null ||
        timestamp.difference(_lastNavigationNetworkAt!) >=
            const Duration(seconds: 15);
    if (vectorSourceUrl.isNotEmpty &&
        networkExpired &&
        (_navigationNetworkCenter == null ||
            _navTrailNetwork.isEmpty ||
            _distance.metersBetween(_navigationNetworkCenter!, position) >=
                500)) {
      unawaited(_loadNavigationNetwork(position, timestamp));
    }
    var updatedStatus = _navMonitor.update(
      position,
      route: _navRoute,
      junctions: _navJunctions,
      choices: _navChoices,
      headingDegrees: headingDegrees,
      timestamp: timestamp,
      elapsed: activeActivity?.elapsed ?? Duration.zero,
    );
    if (!updatedStatus.offRoute) {
      _activeForwardRecovery = null;
      _lastForwardRecoveryAttemptAt = null;
    } else if (headingDegrees != null && !_navTrailNetwork.isEmpty) {
      if (_activeForwardRecovery case final previous?) {
        _activeForwardRecovery = _forwardRouteRecovery.advance(
          previous,
          position: position,
          headingDegrees: headingDegrees,
        );
      }
      final sinceLastAttempt = _lastForwardRecoveryAttemptAt == null
          ? null
          : timestamp.difference(_lastForwardRecoveryAttemptAt!);
      final recoveryDue =
          updatedStatus.triggered == NavAlert.offRoute ||
          updatedStatus.triggered == NavAlert.offRouteReminder ||
          sinceLastAttempt == null ||
          sinceLastAttempt >= const Duration(seconds: 5);
      if (recoveryDue) {
        _lastForwardRecoveryAttemptAt = timestamp;
        _activeForwardRecovery = _forwardRouteRecovery.recover(
          position: position,
          headingDegrees: headingDegrees,
          plannedRoute: _navRoute,
          completedRouteMeters: updatedStatus.routeCompletedMeters ?? 0,
          network: _navTrailNetwork,
        );
      }
    } else {
      _activeForwardRecovery = null;
    }
    final recovery = _activeForwardRecovery;
    if (updatedStatus.offRoute && recovery != null) {
      updatedStatus = updatedStatus.withForwardRecovery(
        path: recovery.path,
        distanceMeters: recovery.pathDistanceMeters,
        bearingDegrees: recovery.initialBearingDegrees,
        reconnectPoint: recovery.reconnectPoint,
      );
    }
    navStatus = updatedStatus;
    if (!navigatingBack) {
      _plannedRouteProgressMeters =
          navStatus.routeCompletedMeters ?? _plannedRouteProgressMeters;
    }
    if (navStatus.triggered != NavAlert.none) {
      unawaited(
        _navigationAlertFeedback.notify(
          navStatus,
          mode: navAlertConfig.feedbackMode,
        ),
      );
    }
  }

  Duration _preciseElapsed(RunActivity activity) {
    final fraction = _sinceElapsedTick.elapsed;
    const second = Duration(seconds: 1);
    return activity.elapsed + (fraction < second ? fraction : second);
  }

  void _startElapsedTimer() {
    _elapsedTimer?.cancel();
    _sinceElapsedTick
      ..reset()
      ..start();
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final activity = activeActivity;
      if (activity == null || activity.status != ActivityStatus.recording) {
        return;
      }
      _sinceElapsedTick.reset();
      activeActivity = activity.copyWith(
        elapsed: activity.elapsed + const Duration(seconds: 1),
      );
      _replaceActivity(activeActivity!, persist: false);
      if (activeActivity!.elapsed.inSeconds % 10 == 0) {
        unawaited(repository.updateActivity(activeActivity!));
      }
    });
  }

  Future<void> _acceptPosition(Position position) async {
    final activity = activeActivity;
    if (activity == null || activity.status != ActivityStatus.recording) return;
    if (!_locationSampleFilter.hasUsableAccuracy(position.accuracy)) return;

    final previous = activity.samples.lastOrNull;
    var addedDistance = 0.0;
    var addedElevation = 0.0;
    if (previous != null) {
      final measuredDistance = _distance.metersBetween(
        previous.latLng,
        LatLng(position.latitude, position.longitude),
      );
      final acceptedDistance = _locationSampleFilter.acceptedDistance(
        distanceMeters: measuredDistance,
        elapsed: position.timestamp.toUtc().difference(previous.recordedAt),
      );
      if (acceptedDistance == null) return;
      addedDistance = acceptedDistance;
      final previousAltitude = previous.altitude;
      if (previousAltitude != null) {
        final delta = position.altitude - previousAltitude;
        if (delta > 1 && delta < 50) addedElevation = delta;
      }
    }
    final sample = ActivitySample(
      latitude: position.latitude,
      longitude: position.longitude,
      recordedAt: position.timestamp.toUtc(),
      accuracy: position.accuracy,
      altitude: position.altitude,
      speed: position.speed >= 0 ? position.speed : null,
      heading: position.heading >= 0 ? position.heading : null,
      elapsed: _preciseElapsed(activity),
    );
    final updated = activity.copyWith(
      distanceMeters: activity.distanceMeters + addedDistance,
      elevationGainMeters: activity.elevationGainMeters + addedElevation,
      samples: [...activity.samples, sample],
    );
    currentLocation = sample.latLng;
    final movingCourse =
        position.speed >= 0.8 &&
            position.headingAccuracy > 0 &&
            position.headingAccuracy <= 45
        ? sample.heading
        : previous != null && addedDistance >= 5
        ? _distance.bearingDegrees(previous.latLng, sample.latLng)
        : null;
    if (movingCourse != null) currentCourseDegrees = movingCourse;
    _updateNavigation(
      sample.latLng,
      headingDegrees: movingCourse,
      timestamp: sample.recordedAt,
    );
    activeActivity = updated;
    _replaceActivity(updated, persist: false);
    try {
      await repository.appendActivitySample(updated, sample);
    } on Object catch (error) {
      await pauseActivity();
      _setError(
        'Recording was paused because a sample could not be saved: $error',
      );
    }
  }

  void _replaceActivity(RunActivity activity, {bool persist = true}) {
    activities = activities
        .map((item) => item.id == activity.id ? activity : item)
        .toList();
    notifyListeners();
  }

  Future<void> createOfflineArea({
    required String name,
    required GeoBounds bounds,
    required int minZoom,
    required int maxZoom,
    int maxTiles = 1200,
    OfflineSourceFormat? format,
    String? providerId,
  }) async {
    try {
      final plan = TilePlanner(
        maxTiles: maxTiles,
      ).plan(bounds, minZoom, maxZoom);
      final now = DateTime.now().toUtc();
      final sourceFormat = format ?? _defaultSourceFormat;
      final sourceProviderId =
          sourceFormat == OfflineSourceFormat.convertedVector
          ? mapProvider.id
          : providerId ?? mapProvider.id;
      if (sourceFormat == OfflineSourceFormat.rasterTiles) {
        final rasterProvider = mapProviderById(sourceProviderId);
        if (rasterProvider == null || !rasterProvider.offlineDownloadsAllowed) {
          throw StateError(
            'Raster provider $sourceProviderId is not enabled for downloads.',
          );
        }
      }
      final area = OfflineArea(
        id: OfflineAreaId.generate().value,
        name: name.trim().isEmpty ? 'Offline area' : name.trim(),
        bounds: bounds,
        minZoom: minZoom,
        maxZoom: maxZoom,
        providerId: sourceProviderId,
        status: OfflineAreaStatus.planned,
        totalTiles: plan.tileCount,
        completedTiles: 0,
        actualBytes: 0,
        createdAt: now,
        updatedAt: now,
        sourceFormat: sourceFormat,
      );
      await repository.saveOfflineArea(area);
      offlineAreas = [area, ...offlineAreas];
      notifyListeners();
      unawaited(_persistOfflineAreaOrder());
      unawaited(_runDownload(area, plan));
    } on Object catch (error) {
      _setError('Could not create offline area: $error');
    }
  }

  Future<void> updateOfflineArea({
    required OfflineArea area,
    required String name,
    required GeoBounds bounds,
    required int minZoom,
    required int maxZoom,
    int maxTiles = 1200,
    OfflineSourceFormat? format,
    String? providerId,
  }) async {
    if (_disposed || !_mutatingAreas.add(area.id)) return;
    try {
      final plan = TilePlanner(
        maxTiles: maxTiles,
      ).plan(bounds, minZoom, maxZoom);
      cancelDownload(area);
      final sourceFormat = format ?? area.sourceFormat;
      final sourceProviderId =
          sourceFormat == OfflineSourceFormat.convertedVector
          ? mapProvider.id
          : providerId ?? area.providerId;
      if (sourceFormat == OfflineSourceFormat.rasterTiles) {
        final rasterProvider = mapProviderById(sourceProviderId);
        if (rasterProvider == null || !rasterProvider.offlineDownloadsAllowed) {
          throw StateError(
            'Raster provider $sourceProviderId is not enabled for downloads.',
          );
        }
      }
      final updated = OfflineArea(
        id: area.id,
        name: name.trim().isEmpty ? 'Offline area' : name.trim(),
        bounds: bounds,
        minZoom: minZoom,
        maxZoom: maxZoom,
        providerId: sourceProviderId,
        status: OfflineAreaStatus.planned,
        totalTiles: plan.tileCount,
        completedTiles: 0,
        actualBytes: 0,
        createdAt: area.createdAt,
        updatedAt: DateTime.now().toUtc(),
        sourceFormat: sourceFormat,
      );
      final namespace = offlineTileNamespace(
        updated.providerId,
        updated.sourceFormat,
      );
      final retainedKeys = plan.coordinates
          .map((coordinate) => '$namespace/${coordinate.key}')
          .toSet();
      await _withOfflineStorageLock(() async {
        final orphanPaths = await repository.replaceOfflineAreaPlan(
          updated,
          retainedKeys,
        );
        for (final relativePath in orphanPaths) {
          final file = File(p.join(tileStore.root.path, relativePath));
          if (await file.exists()) await file.delete();
        }
        _replaceOfflineArea(updated);
      });
      focusedOfflineArea = updated;
      notifyListeners();
      _mutatingAreas.remove(area.id);
      unawaited(_runDownload(updated, plan));
    } on Object catch (error) {
      _setError('Could not update offline area: $error');
    } finally {
      _mutatingAreas.remove(area.id);
    }
  }

  Future<void> resumeDownload(OfflineArea area) async {
    try {
      final plan = TilePlanner(
        // OFF-004/005: honor a previously confirmed plan, still bounded by the
        // largest supported UI cap rather than the default new-area cap.
        maxTiles: area.totalTiles.clamp(1200, 10000),
      ).plan(area.bounds, area.minZoom, area.maxZoom);
      await _runDownload(area, plan);
    } on Object catch (error) {
      _setError('Could not resume download: $error');
    }
  }

  Future<void> _runDownload(OfflineArea area, TilePlan plan) async {
    if (_disposed || _mutatingAreas.contains(area.id)) return;
    final existing = _downloadJobs[area.id];
    if (existing != null) return existing;
    final completed = Completer<void>();
    _downloadJobs[area.id] = completed.future;
    _intendedDownloads.add(area.id);
    notifyListeners();
    try {
      await _withOfflineStorageLock(() async {
        if (_disposed || !_intendedDownloads.contains(area.id)) return;
        await _executeDownload(area, plan);
      });
    } finally {
      _downloadJobs.remove(area.id);
      completed.complete();
      notifyListeners();
    }
  }

  Future<void> _executeDownload(OfflineArea area, TilePlan plan) async {
    _runningDownloads.add(area.id);
    _updateBackgroundService();
    try {
      final OfflineArea result;
      if (area.sourceFormat == OfflineSourceFormat.convertedVector) {
        result = await vectorConverter.convert(
          area,
          plan,
          onProgress: _replaceOfflineArea,
          sourceOverride: vectorSourceUrl,
        );
      } else {
        final rasterProvider = mapProviderById(area.providerId);
        if (rasterProvider == null) {
          throw StateError(
            'The saved raster provider ${area.providerId} is not configured.',
          );
        }
        result = await downloader.download(
          area,
          plan,
          provider: rasterProvider,
          onProgress: _replaceOfflineArea,
        );
      }
      // A completed area is done; a paused one was cancelled by the user. Both
      // should stop being auto-resumed. A failed/interrupted area stays intended
      // so it resumes when the app next returns to the foreground.
      if (result.status == OfflineAreaStatus.complete ||
          result.status == OfflineAreaStatus.paused) {
        _intendedDownloads.remove(area.id);
      }
    } on Object catch (error) {
      _intendedDownloads.remove(area.id);
      _setError('Offline download failed: $error');
    } finally {
      _runningDownloads.remove(area.id);
      _updateBackgroundService();
    }
  }

  void cancelDownload(OfflineArea area) {
    _intendedDownloads.remove(area.id);
    downloader.cancel(area.id);
    vectorConverter.cancel(area.id);
    notifyListeners();
  }

  /// Resumes downloads that were interrupted (for example by the OS suspending
  /// the app in the background) but were not paused by the user. Safe to call
  /// repeatedly; it never resumes a completed area or one already in flight.
  Future<void> resumeInterruptedDownloads() async {
    final pending = _intendedDownloads
        .difference(_downloadJobs.keys.toSet())
        .toList(growable: false);
    for (final id in pending) {
      final area = offlineAreas.where((item) => item.id == id).firstOrNull;
      if (area == null || area.status == OfflineAreaStatus.complete) {
        _intendedDownloads.remove(id);
        continue;
      }
      await resumeDownload(area);
    }
  }

  /// Starts the keep-alive foreground service while any download is running and
  /// stops it once none remain, so the OS keeps the process alive in the
  /// background only for as long as it is needed.
  void _updateBackgroundService() {
    final shouldRun = _runningDownloads.isNotEmpty;
    if (shouldRun == _backgroundServiceActive) return;
    _backgroundServiceActive = shouldRun;
    unawaited(
      shouldRun ? backgroundDownloads.start() : backgroundDownloads.stop(),
    );
  }

  Future<void> deleteOfflineArea(OfflineArea area) async {
    if (_disposed || !_mutatingAreas.add(area.id)) return;
    cancelDownload(area);
    try {
      await _withOfflineStorageLock(() async {
        final unshared = await repository.unsharedTiles(area.id);
        for (final row in unshared) {
          final relative = row['relative_path']! as String;
          final file = File(p.join(tileStore.root.path, relative));
          if (await file.exists()) await file.delete();
        }
        await repository.deleteOfflineArea(area.id);
      });
      offlineAreas = offlineAreas.where((item) => item.id != area.id).toList();
      if (focusedOfflineArea?.id == area.id) {
        focusedOfflineArea = null;
        _restoreMapModeAfterOfflinePreview();
      }
      notifyListeners();
      unawaited(_persistOfflineAreaOrder());
    } on Object catch (error) {
      _setError('Could not delete offline area: $error');
    } finally {
      _mutatingAreas.remove(area.id);
    }
  }

  void _replaceOfflineArea(OfflineArea area) {
    offlineAreas = offlineAreas
        .map((item) => item.id == area.id ? area : item)
        .toList();
    if (focusedOfflineArea?.id == area.id) focusedOfflineArea = area;
    notifyListeners();
  }

  /// Reorders saved offline areas. Index 0 is the top area, drawn over the ones
  /// beneath it where they overlap on the map. [newIndex] is the target index
  /// after the moved item is removed (the `onReorderItem` convention).
  Future<void> reorderOfflineAreas(int oldIndex, int newIndex) async {
    if (oldIndex < 0 || oldIndex >= offlineAreas.length) return;
    final list = [...offlineAreas];
    final moved = list.removeAt(oldIndex);
    final target = newIndex.clamp(0, list.length);
    list.insert(target, moved);
    offlineAreas = list;
    notifyListeners();
    await _persistOfflineAreaOrder();
  }

  /// Applies the saved user ordering to [areas], keeping any areas absent from
  /// the saved order after the ordered ones.
  Future<List<OfflineArea>> _applySavedOfflineOrder(
    List<OfflineArea> areas,
  ) async {
    final saved = await repository.loadSetting(_offlineAreaOrderSetting);
    if (saved == null || saved.isEmpty) return areas;
    List<String> orderedIds;
    try {
      orderedIds = (jsonDecode(saved) as List).cast<String>();
    } on Object {
      return areas;
    }
    final byId = {for (final area in areas) area.id: area};
    final ordered = <OfflineArea>[];
    for (final id in orderedIds) {
      final area = byId.remove(id);
      if (area != null) ordered.add(area);
    }
    ordered.addAll(byId.values);
    return ordered;
  }

  Future<void> _loadAppVersionState() async {
    final savedVersion = await repository.loadSetting(
      _lastAcknowledgedAppVersionSetting,
    );
    if (savedVersion == null) {
      await repository.saveSetting(
        _lastAcknowledgedAppVersionSetting,
        appVersion.identity,
      );
      previousAppVersion = null;
      return;
    }
    previousAppVersion = savedVersion == appVersion.identity
        ? null
        : savedVersion;
  }

  Future<void> _persistOfflineAreaOrder() async {
    try {
      await repository.saveSetting(
        _offlineAreaOrderSetting,
        jsonEncode(offlineAreas.map((area) => area.id).toList()),
      );
    } on Object {
      // Ordering is a convenience; ignore persistence failures.
    }
  }

  /// Removes raw elevation data created by the superseded runtime contour
  /// overlay. Current topography is baked into converted vector PNGs, so neither
  /// the raw `aws-terrarium` files nor the browsing cache are needed anymore.
  Future<void> _cleanupLegacyTerrainStorage() async {
    final completed = await repository.loadSetting(
      _legacyTerrainCleanupSetting,
    );
    if (completed == 'true') return;
    try {
      final paths = await repository.removeTilesForProvider(
        MapProviderConfig.terrariumTerrain.id,
      );
      for (final relativePath in paths) {
        final file = File(p.join(tileStore.root.path, relativePath));
        if (await file.exists()) await file.delete();
      }
      for (final namespace in const ['aws-terrarium', 'aws-terrarium-cache']) {
        final directory = tileStore.dirFor(namespace);
        if (await directory.exists()) await directory.delete(recursive: true);
      }
      await repository.deleteSetting('show_contours');
      await repository.deleteSetting('terrain_cache_limit_bytes');
      await repository.saveSetting(_legacyTerrainCleanupSetting, 'true');
    } on Object {
      // Best effort and retryable: do not block app startup on cleanup failure.
    }
  }

  void clearError() {
    errorMessage = null;
    notifyListeners();
  }

  void _setError(String message) {
    errorMessage = message;
    notifyListeners();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final id in _downloadJobs.keys) {
      downloader.cancel(id);
      vectorConverter.cancel(id);
    }
    _intendedDownloads.clear();
    _positionSubscription?.cancel();
    _elapsedTimer?.cancel();
    if (_backgroundServiceActive) unawaited(backgroundDownloads.stop());
    elevationProfiles.dispose();
    onlineRouteLayer.dispose();
    unawaited(_navigationAlertFeedback.dispose());
    unawaited(
      _offlineWork.then((_) {
        downloader.dispose();
        vectorConverter.dispose();
      }),
    );
    super.dispose();
  }
}
