import 'dart:async';

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../app/app_store.dart';
import '../../models/offline_area.dart';
import '../../services/online_route_layer.dart';
import '../../services/tile_store.dart';
import '../about/app_version_dialogs.dart';
import '../offline_maps/offline_maps_screen.dart';
import '../recording/active_run_map.dart';
import '../routes/found_routes.dart';
import '../routes/route_planner_screen.dart';
import 'trail_map.dart';

/// A stable widget-key identity for the focused offline-area preview. It
/// intentionally excludes download progress (`completedTiles`, `actualBytes`,
/// `status`, and `updatedAt`), so previewing an area while it is still
/// downloading does not change the key on every downloaded tile. A changing key
/// tears down and recreates the whole map — and its controls — many times per
/// second, which leaves the viewer on a gray screen with no map or controls.
/// The key still changes when a different area is shown or its geometry (bounds
/// or zoom range) is edited, so the camera re-centers when it should.
@visibleForTesting
String offlineAreaMapKey(OfflineArea? area) {
  if (area == null) return 'main-map-none';
  final bounds = area.bounds;
  return 'main-map-${area.id}-${area.minZoom}-${area.maxZoom}-'
      '${bounds.north},${bounds.south},${bounds.east},${bounds.west}';
}

class MapScreen extends StatelessWidget {
  const MapScreen({super.key, required this.store, this.onShowRunControls});

  final AppStore store;

  /// Opens the Record tab from the ongoing-run panel.
  final VoidCallback? onShowRunControls;

  /// Opens the online route drawn under [point] with its details.
  Future<void> _openTapped(
    BuildContext context,
    LatLng point,
    double widthPixels,
  ) async {
    final view = store.visibleMapBounds;
    if (view == null) return;
    final layer = store.onlineRouteLayer;
    final route = await chooseFoundRoute(
      context,
      foundRoutesAt(
        point,
        view: view,
        widthPixels: widthPixels,
        routes: layer.routes,
        lines: layer.lines,
      ),
      layer.lines,
    );
    if (route == null || !context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RoutePlannerScreen(store: store, foundRoute: route),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final offlineArea = store.focusedOfflineArea;
    final activity = store.activeActivity;
    final layer = store.onlineRouteLayer;
    final planning = activity == null || !store.mapShowsActiveRun;
    final map = Stack(
      children: [
        if (activity != null && store.mapShowsActiveRun)
          ActiveRunMap(
            key: ValueKey('main-map-run-${activity.id}'),
            store: store,
            activity: activity,
            initialZoom: 15,
          )
        else
          LayoutBuilder(
            builder: (context, constraints) => ListenableBuilder(
              listenable: layer,
              builder: (context, _) => TrailMap(
                key: ValueKey(offlineAreaMapKey(offlineArea)),
                store: store,
                route: store.selectedRoute,
                routes: store.routes,
                foundRoutes: foundRouteLines(layer.routes, layer.lines),
                selection: offlineArea?.bounds,
                initialCenter: offlineArea?.bounds.center,
                initialZoom: offlineArea?.minZoom.toDouble(),
                showControls: true,
                controlsTop: offlineArea == null ? 16 : 104,
                autoFit: true,
                onTap: layer.routes.isEmpty
                    ? null
                    : (point) => unawaited(
                        _openTapped(context, point, constraints.maxWidth),
                      ),
                onVisibleBoundsChanged: (bounds) {
                  store.visibleMapBounds = bounds;
                  layer.show(
                    bounds,
                    zoomForBounds(bounds, constraints.maxWidth),
                    allowNetwork: store.mapTileMode != MapTileMode.offline,
                  );
                },
              ),
            ),
          ),
        Positioned(
          top: offlineArea == null ? 16 : 104,
          left: 16,
          child: Material(
            color: Theme.of(context).colorScheme.surfaceContainerHigh,
            elevation: 2,
            shape: const CircleBorder(),
            child: RunTiyulAboutButton(version: store.appVersion),
          ),
        ),
        Positioned(
          top: offlineArea == null ? 76 : 164,
          left: 16,
          child: Material(
            color: Theme.of(context).colorScheme.surfaceContainerHigh,
            elevation: 2,
            shape: const CircleBorder(),
            child: IconButton(
              onPressed: () {
                // The run map follows the runner, so start the search there
                // instead of at the area viewed before the run.
                if (activity != null && store.mapShowsActiveRun) {
                  store.visibleMapBounds = null;
                }
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) =>
                        RoutePlannerScreen(store: store, startAtMapView: true),
                  ),
                );
              },
              tooltip: 'Find or plan a route',
              icon: const Icon(Icons.travel_explore),
            ),
          ),
        ),
        if (planning && offlineArea == null)
          Positioned(
            top: 136,
            left: 16,
            right: 88,
            child: ListenableBuilder(
              listenable: layer,
              builder: (context, _) => _OnlineRouteSwitch(layer: layer),
            ),
          ),
        if (offlineArea != null)
          Positioned(
            top: 16,
            left: 16,
            right: 16,
            child: Card(
              child: ListTile(
                leading: const Icon(Icons.offline_pin),
                title: Text(offlineArea.name),
                subtitle: Text(
                  'Offline bounds • zoom '
                  '${offlineArea.minZoom}-${offlineArea.maxZoom}',
                ),
                trailing: Wrap(
                  spacing: 4,
                  children: [
                    IconButton(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => OfflineAreaEditor(
                            store: store,
                            area: offlineArea,
                          ),
                        ),
                      ),
                      tooltip: 'Edit offline bounds',
                      icon: const Icon(Icons.edit_outlined),
                    ),
                    IconButton(
                      onPressed: () => store.focusOfflineArea(null),
                      tooltip: 'Close offline preview',
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
    if (activity == null) return map;
    return Column(
      children: [
        Expanded(child: map),
        ActiveRunMapPanel(
          store: store,
          activity: activity,
          onShowControls: onShowRunControls,
        ),
      ],
    );
  }
}

/// Turns the online routes on the map on or off and says what is shown.
class _OnlineRouteSwitch extends StatelessWidget {
  const _OnlineRouteSwitch({required this.layer});

  final OnlineRouteLayer layer;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Row(
      children: [
        Material(
          color: layer.enabled
              ? colors.primaryContainer
              : colors.surfaceContainerHigh,
          elevation: 2,
          shape: const CircleBorder(),
          child: IconButton(
            onPressed: layer.toggle,
            isSelected: layer.enabled,
            tooltip: layer.enabled
                ? 'Hide online routes'
                : 'Show online routes on the map',
            icon: const Icon(Icons.route_outlined),
            selectedIcon: const Icon(Icons.route),
          ),
        ),
        if (layer.message.isNotEmpty) ...[
          const SizedBox(width: 8),
          Flexible(
            child: Material(
              color: colors.surfaceContainerHigh,
              elevation: 2,
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Text(
                  layer.message,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}
