import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../app/app_store.dart';
import '../../core/units/formatters.dart';
import '../../models/trail_route.dart';
import '../elevation/elevation_profile_card.dart';
import 'route_planner_screen.dart';
import '../map/trail_map.dart';

class RoutesScreen extends StatelessWidget {
  const RoutesScreen({
    super.key,
    required this.store,
    required this.onShowMap,
    required this.onStart,
  });

  final AppStore store;
  final VoidCallback onShowMap;
  final VoidCallback onStart;

  void _plan(BuildContext context) => Navigator.of(context).push(
    MaterialPageRoute<void>(builder: (_) => RoutePlannerScreen(store: store)),
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Routes'),
        actions: [
          IconButton(
            onPressed: store.importGpx,
            tooltip: 'Import GPX',
            icon: const Icon(Icons.file_upload_outlined),
          ),
          IconButton(
            onPressed: () => _plan(context),
            tooltip: 'Plan route',
            icon: const Icon(Icons.add_location_alt_outlined),
          ),
        ],
      ),
      body: store.routes.isEmpty
          ? _EmptyRoutes(
              onImport: store.importGpx,
              onPlan: () => _plan(context),
            )
          : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: store.routes.length,
              itemBuilder: (context, index) {
                final route = store.routes[index];
                return Card(
                  child: ListTile(
                    leading: CircleAvatar(
                      child: Icon(switch (route.source) {
                        RouteSource.gpx => Icons.upload_file,
                        RouteSource.online => Icons.travel_explore,
                        RouteSource.manual => Icons.edit_road,
                      }),
                    ),
                    title: Text(route.name),
                    subtitle: Text(
                      '${formatDistance(route.distanceMeters)}'
                      ' • ${route.points.length} points'
                      ' • ${switch (route.source) {
                        RouteSource.online => '© OpenStreetMap',
                        final source => source.name.toUpperCase(),
                      }}',
                    ),
                    trailing: IconButton(
                      onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => RouteDetailScreen(
                            store: store,
                            route: route,
                            onStart: onStart,
                          ),
                        ),
                      ),
                      tooltip: 'Manage route',
                      icon: const Icon(Icons.more_vert),
                    ),
                    onTap: () {
                      store.selectRoute(route);
                      onShowMap();
                    },
                  ),
                );
              },
            ),
    );
  }
}

class _EmptyRoutes extends StatelessWidget {
  const _EmptyRoutes({required this.onImport, required this.onPlan});

  final VoidCallback onImport;
  final VoidCallback onPlan;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.route,
              size: 72,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(height: 16),
            Text(
              'No routes yet',
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            const SizedBox(height: 8),
            const Text(
              'Plan a route from marked routes, places, and points on the map, '
              'or import a GPX file.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            Wrap(
              spacing: 12,
              alignment: WrapAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: onImport,
                  icon: const Icon(Icons.file_upload_outlined),
                  label: const Text('Import GPX'),
                ),
                FilledButton.icon(
                  onPressed: onPlan,
                  icon: const Icon(Icons.add_location_alt),
                  label: const Text('Plan route'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class RouteDetailScreen extends StatefulWidget {
  const RouteDetailScreen({
    super.key,
    required this.store,
    required this.route,
    required this.onStart,
  });

  final AppStore store;
  final TrailRoute route;
  final VoidCallback onStart;

  @override
  State<RouteDetailScreen> createState() => _RouteDetailScreenState();
}

class _RouteDetailScreenState extends State<RouteDetailScreen> {
  final _highlight = ValueNotifier<LatLng?>(null);

  AppStore get store => widget.store;
  TrailRoute get route => widget.route;
  VoidCallback get onStart => widget.onStart;

  @override
  void dispose() {
    _highlight.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: store,
      builder: (context, _) {
        final currentRoute = store.routes
            .where((candidate) => candidate.id == route.id)
            .firstOrNull;
        final displayedRoute = currentRoute ?? route;
        return Scaffold(
          appBar: AppBar(
            title: Text(displayedRoute.name),
            actions: [
              IconButton(
                onPressed: () async {
                  final edited = await Navigator.of(context).push<bool>(
                    MaterialPageRoute<bool>(
                      builder: (_) => RoutePlannerScreen(
                        store: store,
                        initialRoute: displayedRoute,
                      ),
                    ),
                  );
                  if (edited == true && context.mounted) {
                    Navigator.of(context).pop();
                  }
                },
                tooltip: 'Edit waypoints',
                icon: const Icon(Icons.edit_location_alt_outlined),
              ),
              IconButton(
                onPressed: () async {
                  final controller = TextEditingController(
                    text: displayedRoute.name,
                  );
                  final name = await showDialog<String>(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: const Text('Rename route'),
                      content: TextField(
                        controller: controller,
                        autofocus: true,
                        decoration: const InputDecoration(
                          labelText: 'Route name',
                        ),
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('Cancel'),
                        ),
                        FilledButton(
                          onPressed: () =>
                              Navigator.pop(context, controller.text),
                          child: const Text('Save'),
                        ),
                      ],
                    ),
                  );
                  controller.dispose();
                  if (name != null) {
                    await store.renameRoute(displayedRoute, name);
                    if (context.mounted) Navigator.of(context).pop();
                  }
                },
                tooltip: 'Rename route',
                icon: const Icon(Icons.edit_outlined),
              ),
              IconButton(
                onPressed: () async {
                  await store.duplicateRoute(displayedRoute);
                  if (context.mounted) Navigator.of(context).pop();
                },
                tooltip: 'Duplicate route',
                icon: const Icon(Icons.copy_outlined),
              ),
              IconButton(
                onPressed: () async {
                  final confirmed = await showDialog<bool>(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: const Text('Delete route?'),
                      content: const Text(
                        'Saved activities will keep their tracks.',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context, false),
                          child: const Text('Cancel'),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(context, true),
                          child: const Text('Delete'),
                        ),
                      ],
                    ),
                  );
                  if (confirmed == true) {
                    await store.deleteRoute(displayedRoute);
                    if (context.mounted) Navigator.of(context).pop();
                  }
                },
                icon: const Icon(Icons.delete_outline),
              ),
            ],
          ),
          body: SafeArea(
            key: const ValueKey('route-detail-safe-area'),
            top: false,
            child: Column(
              children: [
                Expanded(
                  child: TrailMap(
                    store: store,
                    route: displayedRoute,
                    routes: store.routes,
                    showControls: true,
                    autoFit: true,
                    highlight: _highlight,
                  ),
                ),
                // A fixed height, so the map keeps its size and fit when the
                // heights arrive.
                SizedBox(
                  height: math.min(
                    270,
                    MediaQuery.sizeOf(context).height * 0.35,
                  ),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                    child: ElevationProfileCard(
                      subject: displayedRoute,
                      load: () => store.routeElevation(displayedRoute),
                      highlight: _highlight,
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        formatDistance(displayedRoute.distanceMeters),
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      Text('${displayedRoute.points.length} route points'),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: _SnapToTrailsButton(
                              store: store,
                              route: displayedRoute,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: FilledButton.icon(
                              onPressed: () {
                                store.selectRoute(displayedRoute);
                                Navigator.of(context).pop();
                                onStart();
                              },
                              icon: const Icon(Icons.directions_run),
                              label: const Text('Use route'),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _SnapToTrailsButton extends StatefulWidget {
  const _SnapToTrailsButton({required this.store, required this.route});

  final AppStore store;
  final TrailRoute route;

  @override
  State<_SnapToTrailsButton> createState() => _SnapToTrailsButtonState();
}

class _SnapToTrailsButtonState extends State<_SnapToTrailsButton> {
  var _snapping = false;

  Future<void> _snap() async {
    setState(() => _snapping = true);
    final outcome = await widget.store.snapRouteToTrails(widget.route);
    if (!mounted) return;
    setState(() => _snapping = false);
    final message = switch (outcome) {
      RouteSnapOutcome.updated => 'Route aligned to recognized trails.',
      RouteSnapOutcome.updatedWithDirectConnections =>
        'Nearby points snapped. Direct connections remain where no mapped path was found.',
      RouteSnapOutcome.unchanged => 'Route unchanged.',
      RouteSnapOutcome.unavailable => 'No nearby mapped ways. Route unchanged.',
      RouteSnapOutcome.failed => 'Route could not be snapped to trails.',
    };
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return OutlinedButton.icon(
      onPressed: _snapping ? null : _snap,
      icon: _snapping
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.alt_route),
      label: const Text('Snap to trails'),
    );
  }
}
