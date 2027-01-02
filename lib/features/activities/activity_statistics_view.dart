import 'package:flutter/material.dart';

import '../../app/app_store.dart';
import '../../core/units/formatters.dart';
import '../../models/run_activity.dart';
import '../../services/activity_statistics.dart';
import 'speed_chart.dart';

/// Pace, speed, lap, and best-effort statistics of a finished or ongoing run.
class ActivityStatisticsView extends StatefulWidget {
  const ActivityStatisticsView({
    super.key,
    required this.activity,
    this.heightProfile,
  });

  final RunActivity activity;

  /// Shown between the speed chart and the laps, which can be a long list.
  final Widget? heightProfile;

  @override
  State<ActivityStatisticsView> createState() => _ActivityStatisticsViewState();
}

class _ActivityStatisticsViewState extends State<ActivityStatisticsView> {
  late ActivityStatistics _statistics = calculateActivityStatistics(
    widget.activity,
  );
  bool _showAutoLaps = false;

  @override
  void didUpdateWidget(ActivityStatisticsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.activity, widget.activity)) {
      _statistics = calculateActivityStatistics(widget.activity);
    }
  }

  @override
  Widget build(BuildContext context) {
    final activity = widget.activity;
    final statistics = _statistics;
    final average = averageSpeed(activity.distanceMeters, activity.elapsed);
    final manual = statistics.manualLaps.isNotEmpty && !_showAutoLaps;
    final laps = manual ? statistics.manualLaps : statistics.autoLaps;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 24,
          runSpacing: 12,
          children: [
            ActivitySummaryTile(
              label: 'Distance',
              value: formatDistance(activity.distanceMeters),
            ),
            ActivitySummaryTile(
              label: 'Time',
              value: formatDuration(activity.elapsed),
            ),
            ActivitySummaryTile(
              label: 'Moving time',
              value: _formatTime(statistics.movingTime),
            ),
            ActivitySummaryTile(
              label: 'Average pace',
              value: '${formatPaceValue(average)} /km',
            ),
            ActivitySummaryTile(
              label: 'Moving pace',
              value: formatPace(activity.distanceMeters, statistics.movingTime),
            ),
            ActivitySummaryTile(
              label: 'Average speed',
              value: '${formatSpeedValue(average)} km/h',
            ),
            ActivitySummaryTile(
              label: 'Max speed',
              value: '${formatSpeedValue(statistics.maximumSpeed)} km/h',
            ),
            ActivitySummaryTile(
              label: 'GPS points',
              value: '${activity.samples.length}',
            ),
          ],
        ),
        if (statistics.speedSeries.where((p) => p.speed != null).length > 1)
          _Section(
            title: 'Pace and speed',
            child: SpeedChart(points: statistics.speedSeries),
          ),
        if (widget.heightProfile case final heightProfile?)
          Padding(
            padding: const EdgeInsets.only(top: 24),
            child: heightProfile,
          ),
        if (laps.isNotEmpty)
          _Section(
            title: 'Laps',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (statistics.manualLaps.isNotEmpty) ...[
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment(value: false, label: Text('My laps')),
                      ButtonSegment(value: true, label: Text('Every 1 km')),
                    ],
                    selected: {_showAutoLaps},
                    onSelectionChanged: (selection) =>
                        setState(() => _showAutoLaps = selection.single),
                  ),
                  const SizedBox(height: 8),
                ],
                _LapTable(laps: laps),
                if (statistics.pausesEstimated)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      'This run was recorded before pauses were stored, so '
                      'lap times around a pause are estimates.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
              ],
            ),
          ),
        if (statistics.bestEfforts.isNotEmpty)
          _Section(
            title: 'Fastest in this run',
            child: _EffortTable(efforts: statistics.bestEfforts),
          ),
      ],
    );
  }
}

/// Statistics of the run being recorded, updated live.
class LiveStatisticsScreen extends StatefulWidget {
  const LiveStatisticsScreen({super.key, required this.store});

  final AppStore store;

  @override
  State<LiveStatisticsScreen> createState() => _LiveStatisticsScreenState();
}

class _LiveStatisticsScreenState extends State<LiveStatisticsScreen> {
  RunActivity? _activity;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Run statistics')),
      body: ListenableBuilder(
        listenable: widget.store,
        builder: (context, _) {
          final activity = _activity = widget.store.activeActivity ?? _activity;
          if (activity == null) {
            return const Center(child: Text('No run is being recorded.'));
          }
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [ActivityStatisticsView(activity: activity)],
          );
        },
      ),
    );
  }
}

class ActivitySummaryTile extends StatelessWidget {
  const ActivitySummaryTile({
    super.key,
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Theme.of(context).textTheme.labelMedium),
        Text(value, style: Theme.of(context).textTheme.titleLarge),
      ],
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          child,
        ],
      ),
    );
  }
}

class _LapTable extends StatelessWidget {
  const _LapTable({required this.laps});

  final List<ActivityLap> laps;

  @override
  Widget build(BuildContext context) {
    // Short leftovers do not compete for the fastest lap.
    final full = laps.where((lap) => lap.distanceMeters >= 100).toList();
    final fastest = full.length < 2
        ? null
        : full.reduce((a, b) => (b.speed ?? 0) > (a.speed ?? 0) ? b : a);
    return _NumberTable(
      headers: const ['Lap', 'km', 'Time', 'min/km', 'km/h'],
      rows: [
        for (final lap in laps)
          (
            cells: [
              '${lap.number}',
              (lap.distanceMeters / 1000).toStringAsFixed(2),
              _formatTime(lap.elapsed),
              formatPaceValue(lap.speed),
              formatSpeedValue(lap.speed),
            ],
            highlighted: identical(lap, fastest),
          ),
      ],
      highlightLabel: 'Fastest lap',
    );
  }
}

class _EffortTable extends StatelessWidget {
  const _EffortTable({required this.efforts});

  final List<BestEffort> efforts;

  @override
  Widget build(BuildContext context) {
    return _NumberTable(
      headers: const ['Distance', 'Time', 'min/km', 'km/h'],
      firstColumnFlex: 2,
      rows: [
        for (final effort in efforts)
          (
            cells: [
              effort.label,
              _formatTime(effort.elapsed),
              formatPaceValue(averageSpeed(effort.meters, effort.elapsed)),
              formatSpeedValue(averageSpeed(effort.meters, effort.elapsed)),
            ],
            highlighted: false,
          ),
      ],
    );
  }
}

class _NumberTable extends StatelessWidget {
  const _NumberTable({
    required this.headers,
    required this.rows,
    this.firstColumnFlex = 1,
    this.highlightLabel,
  });

  final List<String> headers;
  final List<({List<String> cells, bool highlighted})> rows;
  final double firstColumnFlex;
  final String? highlightLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget cell(String text, int column, TextStyle? style, {Widget? icon}) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: column == 0 ? Alignment.centerLeft : Alignment.centerRight,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(text, style: style),
              if (icon != null) ...[const SizedBox(width: 4), icon],
            ],
          ),
        ),
      );
    }

    return Table(
      columnWidths: {0: FlexColumnWidth(firstColumnFlex)},
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      border: TableBorder(
        horizontalInside: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      children: [
        TableRow(
          children: [
            for (final (i, header) in headers.indexed)
              cell(header, i, theme.textTheme.labelMedium),
          ],
        ),
        for (final row in rows)
          TableRow(
            decoration: row.highlighted
                ? BoxDecoration(color: theme.colorScheme.secondaryContainer)
                : null,
            children: [
              for (final (i, text) in row.cells.indexed)
                cell(
                  text,
                  i,
                  theme.textTheme.bodyLarge?.copyWith(
                    color: row.highlighted
                        ? theme.colorScheme.onSecondaryContainer
                        : null,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                  icon: row.highlighted && i == 0
                      ? Icon(
                          Icons.bolt,
                          size: 16,
                          semanticLabel: highlightLabel,
                          color: theme.colorScheme.onSecondaryContainer,
                        )
                      : null,
                ),
            ],
          ),
      ],
    );
  }
}

/// Rounds to whole seconds so a lap's time agrees with its pace.
String _formatTime(Duration value) =>
    formatDuration(Duration(seconds: (value.inMilliseconds / 1000).round()));
