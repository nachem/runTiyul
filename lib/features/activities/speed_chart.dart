import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/units/formatters.dart';
import '../../services/activity_statistics.dart';

/// Pace or speed along the distance of a run. Faster is always higher.
class SpeedChart extends StatefulWidget {
  const SpeedChart({super.key, required this.points});

  final List<SpeedPoint> points;

  @override
  State<SpeedChart> createState() => _SpeedChartState();
}

class _SpeedChartState extends State<SpeedChart> {
  bool _pace = true;
  double? _selectedMeters;

  void _select(double x, double width) {
    final total = widget.points.last.distanceMeters;
    final fraction = (x - _leftAxis) / (width - _leftAxis);
    setState(() => _selectedMeters = total * fraction.clamp(0.0, 1.0));
  }

  SpeedPoint? get _selected {
    final meters = _selectedMeters;
    if (meters == null) return null;
    double away(SpeedPoint point) => (point.distanceMeters - meters).abs();
    return widget.points
        .where((point) => point.speed != null)
        .reduce((a, b) => away(b) < away(a) ? b : a);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selected = _selected;
    final readout = selected == null
        ? 'Touch the chart for details'
        : '${formatDistance(selected.distanceMeters)}'
              ' \u2022 ${formatPaceValue(selected.speed)} /km'
              ' \u2022 ${formatSpeedValue(selected.speed)} km/h';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: true, label: Text('Pace')),
            ButtonSegment(value: false, label: Text('Speed')),
          ],
          selected: {_pace},
          onSelectionChanged: (selection) =>
              setState(() => _pace = selection.single),
        ),
        const SizedBox(height: 8),
        Text(readout, style: theme.textTheme.bodyMedium),
        const SizedBox(height: 4),
        LayoutBuilder(
          builder: (context, constraints) => GestureDetector(
            key: const ValueKey('speed-chart-plot'),
            behavior: HitTestBehavior.opaque,
            onTapDown: (details) =>
                _select(details.localPosition.dx, constraints.maxWidth),
            onHorizontalDragUpdate: (details) =>
                _select(details.localPosition.dx, constraints.maxWidth),
            child: Semantics(
              label: _pace
                  ? 'Chart of pace in minutes per kilometre by distance'
                  : 'Chart of speed in kilometres per hour by distance',
              child: CustomPaint(
                size: Size(constraints.maxWidth, 180),
                painter: _SpeedChartPainter(
                  points: widget.points,
                  pace: _pace,
                  selected: selected,
                  line: theme.colorScheme.primary,
                  surface: theme.colorScheme.surface,
                  grid: theme.colorScheme.outlineVariant,
                  labels: theme.textTheme.labelSmall!.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  textScaler: MediaQuery.textScalerOf(
                    context,
                  ).clamp(maxScaleFactor: 1.3),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

const _leftAxis = 44.0;

/// The range and grid of the vertical axis, in seconds per kilometre for pace
/// or kilometres per hour for speed.
class _Axis {
  const _Axis(this.bottom, this.top, this.ticks);

  factory _Axis.of(List<double> values, {required bool pace}) {
    final sorted = [...values]..sort();
    final double low;
    final double high;
    final List<double> steps;
    if (pace) {
      low = sorted.first;
      // A short walk or stop must not flatten the rest of the line.
      high = math.min(sorted.last, sorted[sorted.length ~/ 2] * 2);
      steps = const [15, 30, 60, 120, 300, 600, 1200];
    } else {
      low = 0;
      high = sorted.last;
      steps = const [1, 2, 5, 10, 20];
    }
    final range = math.max(high - low, pace ? 30.0 : 1.0);
    final step = steps.firstWhere(
      (value) => range / value <= 4,
      orElse: () => steps.last,
    );
    final first = (low / step).floor();
    final last = math.max(first + 1, (high / step).ceil());
    final ticks = [for (var i = first; i <= last; i++) i * step];
    return pace
        ? _Axis(ticks.last, ticks.first, ticks)
        : _Axis(ticks.first, ticks.last, ticks);
  }

  final double bottom;
  final double top;
  final List<double> ticks;

  double fraction(double value) =>
      ((value - bottom) / (top - bottom)).clamp(0.0, 1.0);
}

class _SpeedChartPainter extends CustomPainter {
  const _SpeedChartPainter({
    required this.points,
    required this.pace,
    required this.selected,
    required this.line,
    required this.surface,
    required this.grid,
    required this.labels,
    required this.textScaler,
  });

  final List<SpeedPoint> points;
  final bool pace;
  final SpeedPoint? selected;
  final Color line;
  final Color surface;
  final Color grid;
  final TextStyle labels;
  final TextScaler textScaler;

  double _value(double speed) =>
      pace ? 1000 / math.max(speed, 0.05) : speed * 3.6;

  TextPainter _label(String text) => TextPainter(
    text: TextSpan(text: text, style: labels),
    textDirection: TextDirection.ltr,
    textScaler: textScaler,
  )..layout();

  @override
  void paint(Canvas canvas, Size size) {
    final plot = Rect.fromLTRB(_leftAxis, 8, size.width - 6, size.height - 24);
    final total = points.last.distanceMeters;
    final axis = _Axis.of([
      for (final point in points)
        if (point.speed case final speed?) _value(speed),
    ], pace: pace);
    Offset at(double meters, double speed) => Offset(
      plot.left + plot.width * meters / total,
      plot.bottom - plot.height * axis.fraction(_value(speed)),
    );

    final gridPaint = Paint()
      ..color = grid
      ..strokeWidth = 1;
    for (final tick in axis.ticks) {
      final y = plot.bottom - plot.height * axis.fraction(tick);
      canvas.drawLine(Offset(plot.left, y), Offset(plot.right, y), gridPaint);
      final label = _label(
        pace ? formatPaceValue(1000 / tick) : '${tick.round()}',
      );
      label.paint(
        canvas,
        Offset(plot.left - 6 - label.width, y - label.height / 2),
      );
    }
    final kilometres = total / 1000;
    final xStep = const [
      0.1,
      0.2,
      0.5,
      1.0,
      2.0,
      5.0,
      10.0,
      20.0,
      50.0,
    ].firstWhere((step) => kilometres / step <= 5, orElse: () => 100);
    for (var i = 0; i * xStep <= kilometres; i++) {
      final value = i * xStep;
      final number = value.toStringAsFixed(xStep < 1 ? 1 : 0);
      final label = _label(i == 0 ? '0 km' : number);
      final x = plot.left + plot.width * value / kilometres;
      label.paint(
        canvas,
        Offset(
          (x - label.width / 2).clamp(0, size.width - label.width),
          plot.bottom + 6,
        ),
      );
    }

    final path = Path();
    var drawing = false;
    for (final point in points) {
      final speed = point.speed;
      if (speed == null) {
        drawing = false;
        continue;
      }
      final offset = at(point.distanceMeters, speed);
      drawing
          ? path.lineTo(offset.dx, offset.dy)
          : path.moveTo(offset.dx, offset.dy);
      drawing = true;
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = line
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round,
    );

    if (selected case SpeedPoint(:final distanceMeters, :final speed?)) {
      final offset = at(distanceMeters, speed);
      canvas
        ..drawLine(
          Offset(offset.dx, plot.top),
          Offset(offset.dx, plot.bottom),
          Paint()
            ..color = labels.color!
            ..strokeWidth = 1,
        )
        ..drawCircle(offset, 6, Paint()..color = surface)
        ..drawCircle(offset, 4, Paint()..color = line);
    }
  }

  @override
  bool shouldRepaint(_SpeedChartPainter old) =>
      !identical(old.points, points) ||
      old.pace != pace ||
      old.selected != selected ||
      old.line != line ||
      old.surface != surface ||
      old.grid != grid ||
      old.labels != labels ||
      old.textScaler != textScaler;
}
