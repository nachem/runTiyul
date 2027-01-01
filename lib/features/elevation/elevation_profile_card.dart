import 'dart:async';
import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../core/errors/result.dart';
import '../../core/geo/elevation_profile.dart';
import '../../core/units/formatters.dart';
import '../../services/map_provider.dart';

/// Height against distance for one route or run, with its climb figures.
///
/// Touching the chart reports that place through [highlight], so a map beside
/// it can mark the spot.
class ElevationProfileCard extends StatefulWidget {
  const ElevationProfileCard({
    super.key,
    required this.subject,
    required this.load,
    this.highlight,
  });

  /// The route or run shown; the profile reloads when it changes.
  final Object subject;
  final Future<Result<ElevationProfile>> Function() load;
  final ValueNotifier<LatLng?>? highlight;

  @override
  State<ElevationProfileCard> createState() => _ElevationProfileCardState();
}

class _ElevationProfileCardState extends State<ElevationProfileCard> {
  ElevationProfile? _profile;
  String? _problem;
  var _request = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(ElevationProfileCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.subject, widget.subject)) return;
    _profile = null;
    _problem = null;
    unawaited(_load());
  }

  Future<void> _load() async {
    final request = ++_request;
    final result = await widget.load();
    if (!mounted || request != _request) return;
    setState(() {
      _profile = result.valueOrNull;
      _problem = result.failureOrNull?.message;
    });
  }

  void _retry() {
    setState(() => _problem = null);
    unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    final profile = _profile;
    final problem = _problem;
    final text = Theme.of(context).textTheme;
    return Column(
      key: const ValueKey('elevation-profile'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Height profile', style: text.titleMedium),
        const SizedBox(height: 8),
        if (profile != null) ...[
          Wrap(
            spacing: 20,
            runSpacing: 8,
            children: [
              _Figure(label: 'Ascent', meters: profile.ascentMeters),
              _Figure(label: 'Descent', meters: profile.descentMeters),
              _Figure(label: 'Lowest', meters: profile.lowestMeters),
              _Figure(label: 'Highest', meters: profile.highestMeters),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 130,
            child: _ProfileChart(
              profile: profile,
              onTouched: (index) => widget.highlight?.value = index == null
                  ? null
                  : profile.positions[index],
            ),
          ),
          const SizedBox(height: 4),
          Text(switch (profile.source) {
            ElevationSource.file => 'Heights from the route file',
            ElevationSource.gps =>
              'Heights from phone GPS, less accurate than terrain data',
            ElevationSource.terrain =>
              MapProviderConfig.terrainSource().attribution,
          }, style: text.bodySmall),
        ] else if (problem != null)
          Row(
            children: [
              Expanded(child: Text(problem)),
              TextButton(onPressed: _retry, child: const Text('Retry')),
            ],
          )
        else
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: LinearProgressIndicator(),
          ),
      ],
    );
  }
}

class _Figure extends StatelessWidget {
  const _Figure({required this.label, required this.meters});

  final String label;
  final double meters;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: text.labelMedium),
        Text('${meters.round()} m', style: text.titleMedium),
      ],
    );
  }
}

class _ProfileChart extends StatelessWidget {
  const _ProfileChart({required this.profile, required this.onTouched});

  /// More points than this cannot be told apart on a phone screen.
  static const int _maxSpots = 300;

  /// Keeps a flat run from looking like a mountain range.
  static const double _minimumRange = 50;

  final ElevationProfile profile;
  final ValueChanged<int?> onTouched;

  /// The round number closest above [span] / 4: 1, 2, or 5 times a power of 10.
  static double _interval(double span) {
    final raw = span / 4;
    final power = math.pow(10, (math.log(raw) / math.ln10).floor()).toDouble();
    return [1, 2, 5, 10].map((m) => m * power).firstWhere((v) => v >= raw);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final labels = Theme.of(
      context,
    ).textTheme.labelSmall!.copyWith(color: colors.onSurfaceVariant);

    final middle = (profile.lowestMeters + profile.highestMeters) / 2;
    final range = math.max(
      profile.highestMeters - profile.lowestMeters,
      _minimumRange,
    );
    final heightStep = _interval(range);
    final bottom = ((middle - range / 2) / heightStep).floor() * heightStep;
    final top = ((middle + range / 2) / heightStep).ceil() * heightStep;
    final distanceStep = _interval(profile.lengthMeters);

    final last = profile.elevations.length - 1;
    final stride = math.max(1, (last / _maxSpots).ceil());
    final spots = [
      for (var i = 0; i < last; i += stride)
        FlSpot(profile.distanceAt(i), profile.elevations[i]),
      FlSpot(profile.lengthMeters, profile.elevations[last]),
    ];

    Widget label(String text, TitleMeta meta) => SideTitleWidget(
      meta: meta,
      space: 4,
      child: Text(text, style: labels),
    );

    return Semantics(
      label:
          'Height from ${profile.elevations.first.round()} m at the start to '
          '${profile.elevations.last.round()} m at the end, over '
          '${formatDistance(profile.lengthMeters)}',
      child: ExcludeSemantics(
        child: LineChart(
          duration: Duration.zero,
          LineChartData(
            minX: 0,
            maxX: profile.lengthMeters,
            minY: bottom,
            maxY: top,
            borderData: FlBorderData(show: false),
            gridData: FlGridData(
              drawVerticalLine: false,
              horizontalInterval: heightStep,
              getDrawingHorizontalLine: (_) =>
                  FlLine(color: colors.outlineVariant, strokeWidth: 0.5),
            ),
            titlesData: FlTitlesData(
              topTitles: const AxisTitles(),
              rightTitles: const AxisTitles(),
              leftTitles: AxisTitles(
                sideTitles: SideTitles(
                  showTitles: true,
                  reservedSize: 48,
                  interval: heightStep,
                  getTitlesWidget: (value, meta) =>
                      label('${value.round()} m', meta),
                ),
              ),
              bottomTitles: AxisTitles(
                sideTitles: SideTitles(
                  showTitles: true,
                  reservedSize: 22,
                  interval: distanceStep,
                  maxIncluded: false,
                  getTitlesWidget: (value, meta) {
                    // A label this close to the edge would be cut off.
                    if (value > meta.max * 0.95) return const SizedBox();
                    return label(
                      profile.lengthMeters < 1000
                          ? '${value.round()} m'
                          : '${(value / 1000).toStringAsFixed(distanceStep < 1000 ? 1 : 0)} km',
                      meta,
                    );
                  },
                ),
              ),
            ),
            lineTouchData: LineTouchData(
              touchSpotThreshold: double.infinity,
              touchCallback: (event, response) {
                final spot = event.isInterestedForInteractions
                    ? response?.lineBarSpots?.firstOrNull
                    : null;
                onTouched(spot == null ? null : profile.indexAt(spot.x));
              },
              getTouchedSpotIndicator: (_, indexes) => [
                for (final _ in indexes)
                  TouchedSpotIndicatorData(
                    FlLine(color: colors.onSurfaceVariant, strokeWidth: 1),
                    FlDotData(
                      getDotPainter: (_, _, _, _) => FlDotCirclePainter(
                        radius: 5,
                        color: colors.primary,
                        strokeColor: colors.surface,
                        strokeWidth: 2,
                      ),
                    ),
                  ),
              ],
              touchTooltipData: LineTouchTooltipData(
                fitInsideHorizontally: true,
                fitInsideVertically: true,
                getTooltipColor: (_) => colors.inverseSurface,
                getTooltipItems: (spots) => [
                  for (final spot in spots)
                    LineTooltipItem(
                      '${spot.y.round()} m\n${formatDistance(spot.x)}',
                      labels.copyWith(color: colors.onInverseSurface),
                    ),
                ],
              ),
            ),
            lineBarsData: [
              LineChartBarData(
                spots: spots,
                color: colors.primary,
                barWidth: 2,
                dotData: const FlDotData(show: false),
                belowBarData: BarAreaData(
                  show: true,
                  color: colors.primary.withAlpha(40),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
