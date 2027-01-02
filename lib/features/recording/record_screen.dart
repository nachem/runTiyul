import 'dart:async';

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../app/app_store.dart';
import '../../core/units/formatters.dart';
import '../../models/run_activity.dart';
import '../../services/activity_statistics.dart';
import '../../services/navigation_monitor.dart';
import '../activities/activity_statistics_view.dart';
import '../map/trail_map.dart';
import 'active_run_map.dart';

class RecordScreen extends StatelessWidget {
  const RecordScreen({super.key, required this.store, this.onShowMap});

  final AppStore store;

  /// Opens the full-size main map. Hides the action when null.
  final VoidCallback? onShowMap;

  @override
  Widget build(BuildContext context) {
    final activity = store.activeActivity;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Record activity'),
        actions: [
          if (activity != null)
            IconButton(
              tooltip: 'Run statistics',
              icon: const Icon(Icons.query_stats),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => LiveStatisticsScreen(store: store),
                ),
              ),
            ),
          IconButton(
            tooltip: 'Alerts',
            icon: const Icon(Icons.notifications_active_outlined),
            onPressed: () => _showAlertSettings(context, store),
          ),
        ],
      ),
      body: activity == null
          ? _ReadyToRecord(store: store)
          : _ActiveRecording(
              store: store,
              activity: activity,
              onShowMap: onShowMap,
            ),
    );
  }
}

class _ReadyToRecord extends StatelessWidget {
  const _ReadyToRecord({required this.store});

  final AppStore store;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Expanded(
          child: TrailMap(
            store: store,
            route: store.selectedRoute,
            routes: store.routes,
            showControls: true,
            followCurrentLocation: store.recordingMapFollow,
            orientationMode: store.recordingMapOrientation,
            courseDegrees: store.currentCourseDegrees,
            onFollowCurrentLocationChanged: (value) =>
                unawaited(store.setRecordingMapFollow(value)),
            onOrientationModeChanged: (mode) =>
                unawaited(store.setRecordingMapOrientation(mode)),
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DropdownButtonFormField<String?>(
                initialValue: store.selectedRoute?.id,
                decoration: const InputDecoration(
                  labelText: 'Route (optional)',
                  border: OutlineInputBorder(),
                ),
                items: [
                  const DropdownMenuItem(value: null, child: Text('Free run')),
                  ...store.routes.map(
                    (route) => DropdownMenuItem(
                      value: route.id,
                      child: Text(route.name),
                    ),
                  ),
                ],
                onChanged: (id) => store.selectRoute(
                  store.routes.where((route) => route.id == id).firstOrNull,
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                'Location is stored locally. Background recording requires the '
                'platform location permission and shows a persistent indicator.',
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: store.startActivity,
                icon: const Icon(Icons.play_arrow),
                label: const Text('Start run'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ActiveRecording extends StatefulWidget {
  const _ActiveRecording({
    required this.store,
    required this.activity,
    this.onShowMap,
  });

  final AppStore store;
  final RunActivity activity;
  final VoidCallback? onShowMap;

  @override
  State<_ActiveRecording> createState() => _ActiveRecordingState();
}

class _ActiveRecordingState extends State<_ActiveRecording> {
  bool _choosingRoutePoint = false;

  void _showStoreError() {
    final message = widget.store.errorMessage;
    if (message == null || !mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _showBackOptions(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.home_outlined),
              title: const Text('Home / start'),
              subtitle: const Text(
                'Follow the same route or recorded path back',
              ),
              enabled: widget.store.canNavigateBackHome,
              onTap: !widget.store.canNavigateBackHome
                  ? null
                  : () {
                      Navigator.pop(sheetContext);
                      if (!widget.store.navigateBackHome()) _showStoreError();
                    },
            ),
            ListTile(
              key: const ValueKey('choose-back-route-point'),
              leading: const Icon(Icons.add_location_alt_outlined),
              title: const Text('Choose point on route'),
              subtitle: const Text('Tap any point on the active route'),
              enabled: widget.store.canNavigateBackToRoutePoint,
              onTap: !widget.store.canNavigateBackToRoutePoint
                  ? null
                  : () {
                      Navigator.pop(sheetContext);
                      setState(() => _choosingRoutePoint = true);
                    },
            ),
          ],
        ),
      ),
    );
  }

  void _chooseRoutePoint(LatLng point) {
    if (!widget.store.navigateBackToRoutePoint(point)) {
      _showStoreError();
      return;
    }
    setState(() => _choosingRoutePoint = false);
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final activity = widget.activity;
    final speed = currentSpeed(activity);
    final lap = currentLap(activity);
    return Column(
      children: [
        Expanded(
          child: Stack(
            children: [
              ActiveRunMap(
                store: store,
                activity: activity,
                onTap: _choosingRoutePoint ? _chooseRoutePoint : null,
              ),
              if (widget.onShowMap != null && !_choosingRoutePoint)
                Positioned(
                  top: 16,
                  left: 16,
                  child: FilledButton.icon(
                    key: const ValueKey('open-full-map'),
                    onPressed: () {
                      store.showActiveRunOnMap();
                      widget.onShowMap!();
                    },
                    icon: const Icon(Icons.fullscreen),
                    label: const Text('Full map'),
                  ),
                ),
            ],
          ),
        ),
        if (_choosingRoutePoint)
          Material(
            color: Theme.of(context).colorScheme.secondaryContainer,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  const Icon(Icons.touch_app_outlined),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text('Tap a point on the active route'),
                  ),
                  TextButton(
                    onPressed: () =>
                        setState(() => _choosingRoutePoint = false),
                    child: const Text('Cancel'),
                  ),
                ],
              ),
            ),
          ),
        ActiveRunGuidance(store: store),
        Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            children: [
              Row(
                children: [
                  RunMetric(
                    label: 'TIME',
                    value: formatDuration(activity.elapsed),
                  ),
                  RunMetric(
                    label: 'DISTANCE',
                    value: formatDistance(activity.distanceMeters),
                  ),
                  RunMetric(
                    label: 'AVG PACE',
                    value: formatPace(
                      activity.distanceMeters,
                      activity.elapsed,
                    ),
                  ),
                  RunMetric(
                    label: 'GAIN',
                    value: '${activity.elevationGainMeters.round()} m',
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  RunMetric(
                    label: 'PACE NOW',
                    value: '${formatPaceValue(speed)} /km',
                  ),
                  RunMetric(
                    label: 'SPEED',
                    value: '${formatSpeedValue(speed)} km/h',
                  ),
                  RunMetric(
                    label: 'LAP ${lap.number}',
                    value: formatDuration(lap.elapsed),
                  ),
                  RunMetric(
                    label: 'LAP PACE',
                    value: '${formatPaceValue(lap.speed)} /km',
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('navigate-back-action'),
                      onPressed:
                          store.canNavigateBackHome ||
                              store.canNavigateBackToRoutePoint
                          ? () => _showBackOptions(context)
                          : null,
                      icon: const Icon(Icons.alt_route),
                      label: Text(
                        store.navigatingBack
                            ? 'Change back destination'
                            : 'Navigate back',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    key: const ValueKey('mark-lap'),
                    onPressed: activity.status == ActivityStatus.recording
                        ? () => unawaited(store.markLap())
                        : null,
                    icon: const Icon(Icons.flag_outlined),
                    label: const Text('Lap'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () async {
                        final confirmed = await showDialog<bool>(
                          context: context,
                          builder: (context) => AlertDialog(
                            title: const Text('Discard activity?'),
                            content: const Text(
                              'The recorded track will be permanently deleted.',
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(context, false),
                                child: const Text('Keep'),
                              ),
                              FilledButton(
                                onPressed: () => Navigator.pop(context, true),
                                child: const Text('Discard'),
                              ),
                            ],
                          ),
                        );
                        if (confirmed == true) await store.discardActivity();
                      },
                      icon: const Icon(Icons.delete_outline),
                      label: const Text('Discard'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: activity.status == ActivityStatus.recording
                          ? store.pauseActivity
                          : store.resumeActivity,
                      icon: Icon(
                        activity.status == ActivityStatus.recording
                            ? Icons.pause
                            : Icons.play_arrow,
                      ),
                      label: Text(
                        activity.status == ActivityStatus.recording
                            ? 'Pause'
                            : 'Resume',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: store.finishActivity,
                      icon: const Icon(Icons.stop),
                      label: const Text('Finish'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

void _showAlertSettings(BuildContext context, AppStore store) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (_) => AlertSettingsSheet(store: store),
  );
}

class AlertSettingsSheet extends StatefulWidget {
  const AlertSettingsSheet({super.key, required this.store});

  final AppStore store;

  @override
  State<AlertSettingsSheet> createState() => _AlertSettingsSheetState();
}

class _AlertSettingsSheetState extends State<AlertSettingsSheet> {
  late NavAlertConfig _config = widget.store.navAlertConfig;
  NavAlert? _previewing;

  Future<void> _preview(NavAlert alert) async {
    setState(() => _previewing = alert);
    final result = await widget.store.previewNavigationAlert(
      alert,
      config: _config,
    );
    if (!mounted) return;
    setState(() => _previewing = null);

    final String? message;
    if (_config.feedbackMode.usesVoice && !result.voiceSpoken) {
      message = result.tonePlayed
          ? 'Voice is unavailable. The alert tone played instead.'
          : 'Voice is unavailable. Install an English system voice.';
    } else if (_config.feedbackMode != NavFeedbackMode.hapticsOnly &&
        !result.audioPlayed) {
      message = 'Alert audio could not play. Check the media volume.';
    } else {
      message = null;
    }
    if (message != null) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Live alerts',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 16),
              DropdownButtonFormField<NavFeedbackMode>(
                key: const ValueKey('nav-feedback-mode'),
                initialValue: _config.feedbackMode,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Alert output',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.volume_up_outlined),
                ),
                items:
                    const [
                          NavFeedbackMode.toneAndVoice,
                          NavFeedbackMode.voice,
                          NavFeedbackMode.tones,
                          NavFeedbackMode.hapticsOnly,
                        ]
                        .map(
                          (mode) => DropdownMenuItem(
                            value: mode,
                            child: Text(_feedbackLabel(mode)),
                          ),
                        )
                        .toList(growable: false),
                onChanged: (mode) {
                  if (mode == null) return;
                  setState(
                    () => _config = _config.copyWith(feedbackMode: mode),
                  );
                },
              ),
              const SizedBox(height: 16),
              Text(
                'Test alerts',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('test-off-route-alert'),
                      onPressed: _previewing == null
                          ? () => _preview(NavAlert.offRoute)
                          : null,
                      icon: _previewing == NavAlert.offRoute
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.wrong_location_outlined),
                      label: const Text('Off route'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('test-junction-alert'),
                      onPressed: _previewing == null
                          ? () => _preview(NavAlert.junction)
                          : null,
                      icon: _previewing == NavAlert.junction
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.turn_left),
                      label: const Text('Junction'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('test-recovery-guidance'),
                      onPressed: _previewing == null
                          ? () => _preview(NavAlert.offRouteReminder)
                          : null,
                      icon: const Icon(Icons.assistant_direction_outlined),
                      label: const Text('Route finder'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('test-progress-guidance'),
                      onPressed: _previewing == null
                          ? () => _preview(NavAlert.progress)
                          : null,
                      icon: const Icon(Icons.flag_outlined),
                      label: const Text('Progress'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                value: _config.offRouteEnabled,
                onChanged: (value) => setState(
                  () => _config = _config.copyWith(offRouteEnabled: value),
                ),
                title: const Text('Off-route alert'),
              ),
              ListTile(
                enabled: _config.offRouteEnabled,
                title: Text(
                  'Off-route distance: ${_config.offRouteMeters.round()} m',
                ),
                subtitle: Slider(
                  min: 10,
                  max: 100,
                  divisions: 18,
                  value: _config.offRouteMeters.clamp(10.0, 100.0).toDouble(),
                  label: '${_config.offRouteMeters.round()} m',
                  onChanged: _config.offRouteEnabled
                      ? (value) => setState(
                          () =>
                              _config = _config.copyWith(offRouteMeters: value),
                        )
                      : null,
                ),
              ),
              ListTile(
                enabled: _config.offRouteEnabled,
                title: Text(
                  'Confirm over ${_config.offRoutePersistence} GPS fixes',
                ),
                subtitle: Slider(
                  min: 1,
                  max: 10,
                  divisions: 9,
                  value: _config.offRoutePersistence.clamp(1, 10).toDouble(),
                  label: '${_config.offRoutePersistence}',
                  onChanged: _config.offRouteEnabled
                      ? (value) => setState(
                          () => _config = _config.copyWith(
                            offRoutePersistence: value.round(),
                          ),
                        )
                      : null,
                ),
              ),
              ListTile(
                enabled: _config.offRouteEnabled,
                title: Text(
                  'Guide me every ${_config.offRouteReminderSeconds} seconds',
                ),
                subtitle: Slider(
                  min: 10,
                  max: 60,
                  divisions: 10,
                  value: _config.offRouteReminderSeconds
                      .clamp(10, 60)
                      .toDouble(),
                  label: '${_config.offRouteReminderSeconds} s',
                  onChanged: _config.offRouteEnabled
                      ? (value) => setState(
                          () => _config = _config.copyWith(
                            offRouteReminderSeconds: value.round(),
                          ),
                        )
                      : null,
                ),
              ),
              const Divider(),
              SwitchListTile(
                value: _config.junctionEnabled,
                onChanged: (value) => setState(
                  () => _config = _config.copyWith(junctionEnabled: value),
                ),
                title: const Text('Junction alert'),
              ),
              ListTile(
                enabled: _config.junctionEnabled,
                title: Text(
                  'Junction distance: ${_config.junctionMeters.round()} m',
                ),
                subtitle: Slider(
                  min: 10,
                  max: 100,
                  divisions: 18,
                  value: _config.junctionMeters.clamp(10.0, 100.0).toDouble(),
                  label: '${_config.junctionMeters.round()} m',
                  onChanged: _config.junctionEnabled
                      ? (value) => setState(
                          () =>
                              _config = _config.copyWith(junctionMeters: value),
                        )
                      : null,
                ),
              ),
              SwitchListTile(
                key: const ValueKey('announce-straight'),
                value: _config.straightEnabled,
                onChanged: _config.junctionEnabled
                    ? (value) => setState(
                        () =>
                            _config = _config.copyWith(straightEnabled: value),
                      )
                    : null,
                title: const Text('Announce "continue straight"'),
                subtitle: const Text(
                  'When off, crossings where you go straight on are silent, '
                  'except forks with another way in nearly the same direction.',
                ),
              ),
              SwitchListTile(
                key: const ValueKey('announce-every-bend'),
                value: _config.bendsEnabled,
                onChanged: _config.junctionEnabled
                    ? (value) => setState(
                        () => _config = _config.copyWith(bendsEnabled: value),
                      )
                    : null,
                title: const Text('Announce every bend'),
                subtitle: const Text(
                  'When off, turns are announced only where there is another '
                  'way to go, or where the map has no paths to check.',
                ),
              ),
              const Divider(),
              SwitchListTile(
                value: _config.progressEnabled,
                onChanged: (value) => setState(
                  () => _config = _config.copyWith(progressEnabled: value),
                ),
                title: const Text('On-route progress guidance'),
              ),
              if (_config.progressEnabled) ...[
                SegmentedButton<ProgressIntervalMode>(
                  segments: const [
                    ButtonSegment(
                      value: ProgressIntervalMode.distance,
                      label: Text('Distance'),
                      icon: Icon(Icons.straighten),
                    ),
                    ButtonSegment(
                      value: ProgressIntervalMode.time,
                      label: Text('Time'),
                      icon: Icon(Icons.schedule),
                    ),
                  ],
                  selected: {_config.progressIntervalMode},
                  onSelectionChanged: (selection) => setState(
                    () => _config = _config.copyWith(
                      progressIntervalMode: selection.single,
                    ),
                  ),
                ),
                ListTile(
                  title: Text(
                    _config.progressIntervalMode ==
                            ProgressIntervalMode.distance
                        ? 'Update every ${(_config.progressDistanceMeters / 1000).toStringAsFixed(1)} km'
                        : 'Update every ${_config.progressIntervalMinutes} minutes',
                  ),
                  subtitle: Slider(
                    min: 1,
                    max:
                        _config.progressIntervalMode ==
                            ProgressIntervalMode.distance
                        ? 10
                        : 12,
                    divisions:
                        _config.progressIntervalMode ==
                            ProgressIntervalMode.distance
                        ? 18
                        : 11,
                    value:
                        _config.progressIntervalMode ==
                            ProgressIntervalMode.distance
                        ? (_config.progressDistanceMeters / 500).clamp(1, 10)
                        : (_config.progressIntervalMinutes / 5).clamp(1, 12),
                    label:
                        _config.progressIntervalMode ==
                            ProgressIntervalMode.distance
                        ? '${(_config.progressDistanceMeters / 1000).toStringAsFixed(1)} km'
                        : '${_config.progressIntervalMinutes} min',
                    onChanged: (value) => setState(
                      () =>
                          _config.progressIntervalMode ==
                              ProgressIntervalMode.distance
                          ? _config = _config.copyWith(
                              progressDistanceMeters: value * 500,
                            )
                          : _config = _config.copyWith(
                              progressIntervalMinutes: value.round() * 5,
                            ),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              FilledButton(
                onPressed: () async {
                  await widget.store.setNavAlertConfig(_config);
                  if (context.mounted) Navigator.of(context).pop();
                },
                child: const Text('Save alerts'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _feedbackLabel(NavFeedbackMode mode) => switch (mode) {
  NavFeedbackMode.toneAndVoice => 'Tone + voice',
  NavFeedbackMode.voice => 'Voice',
  NavFeedbackMode.tones => 'Tones',
  NavFeedbackMode.hapticsOnly => 'Haptics only',
};
