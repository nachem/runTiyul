import 'dart:async';

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../app/app_store.dart';
import '../../core/units/formatters.dart';
import '../../models/run_activity.dart';
import '../../services/navigation_alert_feedback.dart';
import '../../services/navigation_monitor.dart';
import '../map/trail_map.dart';

/// The live map of an ongoing run: active route, recorded track, guidance path,
/// and position tracking. Shared by the Record tab and the full-size main map.
///
/// It only reads run state from [store], so showing, hiding, or replacing it
/// never affects recording.
class ActiveRunMap extends StatelessWidget {
  const ActiveRunMap({
    super.key,
    required this.store,
    required this.activity,
    this.onTap,
    this.initialZoom,
  });

  final AppStore store;
  final RunActivity activity;
  final ValueChanged<LatLng>? onTap;
  final double? initialZoom;

  @override
  Widget build(BuildContext context) {
    final track = activity.samples.map((sample) => sample.latLng).toList();
    return TrailMap(
      store: store,
      route: store.routes
          .where((item) => item.id == activity.routeId)
          .firstOrNull,
      routes: store.routes,
      track: track,
      recoveryPath: store.navStatus.hasForwardRecovery
          ? store.navStatus.forwardRecoveryPath
          : store.backNavigationPath,
      navigationDestination: store.backNavigationDestination,
      onTap: onTap,
      // A run recovered after a restart has a track but no live fix yet.
      initialCenter: store.currentLocation == null ? track.lastOrNull : null,
      initialZoom: initialZoom,
      showControls: true,
      followCurrentLocation: store.recordingMapFollow,
      orientationMode: store.recordingMapOrientation,
      courseDegrees: store.currentCourseDegrees,
      onFollowCurrentLocationChanged: (value) =>
          unawaited(store.setRecordingMapFollow(value)),
      onOrientationModeChanged: (mode) =>
          unawaited(store.setRecordingMapOrientation(mode)),
    );
  }
}

/// Return-navigation, off-route, and junction banners for the ongoing run.
class ActiveRunGuidance extends StatelessWidget {
  const ActiveRunGuidance({super.key, required this.store});

  final AppStore store;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (store.navigatingBack) _BackNavigationBanner(store: store),
        if (store.navStatus.offRoute || store.navStatus.junctionAhead != null)
          _NavBanner(status: store.navStatus),
      ],
    );
  }
}

/// Compact run summary shown under the main map while a run is ongoing.
class ActiveRunMapPanel extends StatelessWidget {
  const ActiveRunMapPanel({
    super.key,
    required this.store,
    required this.activity,
    required this.onShowControls,
  });

  final AppStore store;
  final RunActivity activity;
  final VoidCallback? onShowControls;

  @override
  Widget build(BuildContext context) {
    final paused = activity.status == ActivityStatus.paused;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!store.mapShowsActiveRun)
          Material(
            color: Theme.of(context).colorScheme.secondaryContainer,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  const Expanded(child: Text('Your run is still active')),
                  TextButton.icon(
                    onPressed: store.showActiveRunOnMap,
                    icon: const Icon(Icons.my_location),
                    label: const Text('Show run'),
                  ),
                ],
              ),
            ),
          ),
        ActiveRunGuidance(store: store),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              RunMetric(
                label: paused ? 'PAUSED' : 'TIME',
                value: formatDuration(activity.elapsed),
              ),
              RunMetric(
                label: 'DISTANCE',
                value: formatDistance(activity.distanceMeters),
              ),
              RunMetric(
                label: 'PACE',
                value: formatPace(activity.distanceMeters, activity.elapsed),
              ),
              if (onShowControls != null) ...[
                const SizedBox(width: 8),
                FilledButton.tonal(
                  onPressed: onShowControls,
                  child: const Text('Controls'),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _BackNavigationBanner extends StatelessWidget {
  const _BackNavigationBanner({required this.store});

  final AppStore store;

  @override
  Widget build(BuildContext context) {
    final arrived = store.backNavigationArrived;
    final remaining = store.navStatus.routeRemainingMeters;
    final label = store.backNavigationLabel ?? 'destination';
    final text = arrived
        ? 'Arrived at $label'
        : remaining == null
        ? 'Navigating to $label'
        : 'Navigating to $label \u00b7 ${formatDistance(remaining)} remaining';
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            Icon(
              arrived ? Icons.flag : Icons.navigation,
              color: scheme.primary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text,
                style: TextStyle(
                  color: scheme.onPrimaryContainer,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            TextButton(
              onPressed: store.cancelBackNavigation,
              child: Text(arrived ? 'Done' : 'Resume route'),
            ),
          ],
        ),
      ),
    );
  }
}

class _NavBanner extends StatelessWidget {
  const _NavBanner({required this.status});

  final NavStatus status;

  @override
  Widget build(BuildContext context) {
    final offRoute = status.offRoute;
    final scheme = Theme.of(context).colorScheme;
    final color = offRoute ? scheme.error : scheme.tertiary;
    final distance = status.distanceToRouteMeters;
    final IconData icon;
    String text;
    if (offRoute) {
      icon = status.hasForwardRecovery ? Icons.alt_route : Icons.wrong_location;
      final planDistance = distance == null
          ? 'Off route'
          : 'Off route \u2022 ${distance.round()} m from plan';
      if (status.hasForwardRecovery) {
        final bearing = status.forwardRecoveryBearingDegrees;
        final direction = bearing == null ? 'forward' : _compassLabel(bearing);
        final recoveryDistance = status.forwardRecoveryDistanceMeters;
        text = '$planDistance \u2022 follow mapped path $direction';
        if (recoveryDistance != null) {
          text = '$text \u2022 ${recoveryDistance.round()} m to rejoin';
        }
      } else {
        text =
            '$planDistance \u2022 stay on a recognized path '
            '\u2022 finding a forward connection';
      }
    } else {
      final turn = status.junctionTurn;
      icon = switch (turn) {
        TurnDirection.left => Icons.turn_left,
        TurnDirection.right => Icons.turn_right,
        TurnDirection.straight => Icons.straight,
        null => Icons.fork_right,
      };
      final junctionDistance = status.junctionDistanceMeters;
      final lead = status.maneuverPhase == ManeuverPhase.apex
          ? 'Now'
          : junctionDistance != null
          ? 'Junction in ${junctionDistance.round()} m'
          : 'Junction ahead';
      final guidance = NavigationAlertFeedback.maneuverInstruction(
        status.junctionTurnDegrees,
        fallback: turn,
      );
      final following = status.followingTurnDegrees == null
          ? ''
          : ' \u2022 then immediately '
                '${NavigationAlertFeedback.maneuverInstruction(status.followingTurnDegrees)}';
      text = '$lead \u2022 $guidance$following';
    }
    return Material(
      color: color.withValues(alpha: 0.15),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            Icon(icon, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text,
                style: TextStyle(color: color, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _compassLabel(double bearing) {
  const directions = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
  return directions[((bearing + 22.5) ~/ 45) % directions.length];
}

class RunMetric extends StatelessWidget {
  const RunMetric({super.key, required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Column(
        children: [
          Text(label, style: Theme.of(context).textTheme.labelSmall),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              value,
              style: Theme.of(context).textTheme.titleMedium,
              maxLines: 1,
            ),
          ),
        ],
      ),
    );
  }
}
