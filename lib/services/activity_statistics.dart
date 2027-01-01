import 'dart:math' as math;

import '../core/geo/distance.dart';
import '../core/geo/location_sample_filter.dart';
import '../models/run_activity.dart';

/// Steps slower than this do not count as moving (about 1.4 km/h).
const movingSpeedThreshold = 0.4;

/// Current pace and speed look back over this much recording time.
const currentSpeedWindow = Duration(seconds: 30);

/// Maximum speed must be held this long, so one noisy fix cannot set it.
const maximumSpeedWindow = Duration(seconds: 15);

const autoLapMeters = 1000.0;

/// Shorter leftovers after the last full lap are GPS noise, not a lap.
const _minimumPartialLapMeters = 10.0;

const _geo = GeoDistance();
const _filter = LocationSampleFilter();

/// Distance recorded between two stored fixes, by the same rule that built
/// [RunActivity.distanceMeters].
double _stepMeters(ActivitySample from, ActivitySample to) =>
    _filter.acceptedDistance(
      distanceMeters: _geo.metersBetween(from.latLng, to.latLng),
      elapsed: to.recordedAt.difference(from.recordedAt),
    ) ??
    0;

/// A GPS jump, or movement while paused. It is part of the recorded distance,
/// but must not set a record or a speed.
bool _isJump(double meters, double seconds) =>
    meters >
    math.max(20, _filter.maximumPlausibleSpeedMetersPerSecond * seconds);

double _seconds(Duration value) =>
    value.inMicroseconds / Duration.microsecondsPerSecond;

Duration _duration(double seconds) =>
    Duration(microseconds: (seconds * Duration.microsecondsPerSecond).round());

class ActivityLap {
  const ActivityLap({
    required this.number,
    required this.distanceMeters,
    required this.elapsed,
  });

  final int number;
  final double distanceMeters;
  final Duration elapsed;

  double? get speed => averageSpeed(distanceMeters, elapsed);
}

class BestEffort {
  const BestEffort(this.label, this.meters, this.elapsed);

  final String label;
  final double meters;
  final Duration elapsed;
}

/// Speed at one point of the run; null [speed] breaks the line.
class SpeedPoint {
  const SpeedPoint(this.distanceMeters, this.speed);

  final double distanceMeters;
  final double? speed;
}

double? averageSpeed(double meters, Duration elapsed) =>
    meters < 1 || elapsed < const Duration(seconds: 1)
    ? null
    : meters / _seconds(elapsed);

/// Speed over the last [currentSpeedWindow] of an ongoing run, or null when
/// the runner is standing still or there are not enough fixes yet.
///
/// Walks back from the newest fix, so its cost does not grow with the run.
double? currentSpeed(RunActivity activity) {
  final samples = activity.samples;
  final newest = samples.lastOrNull?.elapsed;
  if (newest == null) return null;
  final now = math.max(_seconds(activity.elapsed), _seconds(newest));
  final windowStart = now - _seconds(currentSpeedWindow);
  var meters = 0.0;
  var start = _seconds(newest);
  for (var i = samples.length - 1; i > 0 && start > windowStart; i--) {
    final previous = samples[i - 1].elapsed;
    if (previous == null) break;
    final from = _seconds(previous);
    final step = _stepMeters(samples[i - 1], samples[i]);
    if (_isJump(step, start - from)) break;
    if (from < windowStart) {
      meters += step * (start - windowStart) / (start - from);
      start = windowStart;
    } else {
      meters += step;
      start = from;
    }
  }
  final seconds = now - start;
  if (seconds < 5) return null;
  final speed = meters / seconds;
  return speed < movingSpeedThreshold ? null : speed;
}

/// The lap in progress: since the last press of Lap, or since the last full
/// kilometre when the button has not been used.
ActivityLap currentLap(RunActivity activity) {
  final mark = activity.lapMarks.lastOrNull;
  if (mark != null) {
    return ActivityLap(
      number: activity.lapMarks.length + 1,
      distanceMeters: math.max(
        0,
        activity.distanceMeters - mark.distanceMeters,
      ),
      elapsed: _nonNegative(activity.elapsed - mark.elapsed),
    );
  }
  final fullLaps = activity.distanceMeters ~/ autoLapMeters;
  final lapStart = fullLaps * autoLapMeters;
  var startedAt = Duration.zero;
  if (fullLaps > 0) {
    final samples = activity.samples;
    var distance = activity.distanceMeters;
    for (var i = samples.length - 1; i > 0; i--) {
      final step = _stepMeters(samples[i - 1], samples[i]);
      final to = samples[i].elapsed;
      final from = samples[i - 1].elapsed;
      // Only a run started before elapsed times were stored lacks them.
      if (to == null || from == null) {
        return calculateActivityStatistics(activity).autoLaps.lastOrNull ??
            const ActivityLap(
              number: 1,
              distanceMeters: 0,
              elapsed: Duration.zero,
            );
      }
      if (distance - step <= lapStart) {
        final fraction = step == 0 ? 1.0 : 1 - (distance - lapStart) / step;
        startedAt = from + (to - from) * fraction.clamp(0.0, 1.0);
        break;
      }
      distance -= step;
    }
  }
  return ActivityLap(
    number: fullLaps + 1,
    distanceMeters: activity.distanceMeters - lapStart,
    elapsed: _nonNegative(activity.elapsed - startedAt),
  );
}

Duration _nonNegative(Duration value) =>
    value.isNegative ? Duration.zero : value;

class ActivityStatistics {
  const ActivityStatistics({
    required this.movingTime,
    required this.maximumSpeed,
    required this.autoLaps,
    required this.manualLaps,
    required this.bestEfforts,
    required this.speedSeries,
    required this.pausesEstimated,
  });

  final Duration movingTime;
  final double? maximumSpeed;
  final List<ActivityLap> autoLaps;

  /// Empty unless the Lap button was used.
  final List<ActivityLap> manualLaps;
  final List<BestEffort> bestEfforts;
  final List<SpeedPoint> speedSeries;

  /// The run has pauses but was recorded before their position was stored.
  final bool pausesEstimated;
}

ActivityStatistics calculateActivityStatistics(RunActivity activity) {
  final samples = activity.samples;
  final (times, pausesEstimated) = _recordingTimes(activity);
  final distances = List<double>.filled(samples.length, 0);
  // First fix of the unbroken stretch that each fix belongs to.
  final stretchStart = List<int>.filled(samples.length, 0);
  var movingSeconds = 0.0;
  for (var i = 1; i < samples.length; i++) {
    final meters = _stepMeters(samples[i - 1], samples[i]);
    final seconds = times[i] - times[i - 1];
    distances[i] = distances[i - 1] + meters;
    final jump = _isJump(meters, seconds);
    stretchStart[i] = jump ? i : stretchStart[i - 1];
    if (!jump && seconds > 0 && meters / seconds >= movingSpeedThreshold) {
      movingSeconds += seconds;
    }
  }
  final totalSeconds = math.max(
    _seconds(activity.elapsed),
    times.lastOrNull ?? 0,
  );
  final topSpeeds = _windowSpeeds(
    times,
    distances,
    stretchStart,
    _seconds(maximumSpeedWindow),
  ).whereType<double>();

  return ActivityStatistics(
    movingTime: _duration(movingSeconds),
    maximumSpeed: topSpeeds.isEmpty ? null : topSpeeds.reduce(math.max),
    autoLaps: _autoLaps(times, distances, totalSeconds),
    manualLaps: _manualLaps(activity),
    bestEfforts: [
      for (final (label, meters) in const [
        ('400 m', 400.0),
        ('1 km', 1000.0),
        ('1 mile', 1609.344),
        ('5 km', 5000.0),
        ('10 km', 10000.0),
        ('Half marathon', 21097.5),
        ('Marathon', 42195.0),
      ])
        if (_bestSeconds(times, distances, stretchStart, meters)
            case final seconds?)
          BestEffort(label, meters, _duration(seconds)),
    ],
    speedSeries: _speedSeries(
      distances,
      _windowSpeeds(
        times,
        distances,
        stretchStart,
        _seconds(currentSpeedWindow),
      ),
    ),
    pausesEstimated: pausesEstimated,
  );
}

/// Recording time of every fix in seconds, excluding pauses.
///
/// Runs recorded before this was stored only know the total paused time. It is
/// taken out of the longest gaps between fixes, which is where pauses sit.
(List<double>, bool) _recordingTimes(RunActivity activity) {
  final samples = activity.samples;
  if (samples.every((sample) => sample.elapsed != null)) {
    final times = <double>[];
    for (final sample in samples) {
      final time = _seconds(sample.elapsed!);
      times.add(times.isEmpty ? time : math.max(time, times.last));
    }
    return (times, false);
  }

  final moments = [
    activity.startedAt,
    ...samples.map((sample) => sample.recordedAt),
    ?activity.endedAt,
  ];
  final gaps = [
    for (var i = 1; i < moments.length; i++)
      math.max(0.0, _seconds(moments[i].difference(moments[i - 1]))),
  ];
  var paused =
      gaps.fold(0.0, (sum, gap) => sum + gap) - _seconds(activity.elapsed);
  final hasPauses = paused >= 10;
  if (hasPauses) {
    final longestFirst = List.generate(gaps.length, (i) => i)
      ..sort((a, b) => gaps[b].compareTo(gaps[a]));
    for (final i in longestFirst) {
      // Keep the usual time between two fixes.
      final removed = math.min(paused, math.max(0.0, gaps[i] - 2));
      gaps[i] -= removed;
      paused -= removed;
      if (paused <= 0) break;
    }
  }
  var time = 0.0;
  return (
    [for (var i = 0; i < samples.length; i++) time += gaps[i]],
    hasPauses,
  );
}

/// Time at which [meters] was reached, between fix [index] - 1 and [index].
double _timeAt(
  List<double> times,
  List<double> distances,
  int index,
  double meters,
) {
  final step = distances[index] - distances[index - 1];
  if (step <= 0) return times[index];
  final fraction = ((meters - distances[index - 1]) / step).clamp(0.0, 1.0);
  return times[index - 1] + (times[index] - times[index - 1]) * fraction;
}

List<ActivityLap> _autoLaps(
  List<double> times,
  List<double> distances,
  double totalSeconds,
) {
  final laps = <ActivityLap>[];
  var lapStartSeconds = 0.0;
  for (var i = 1; i < distances.length; i++) {
    while (distances[i] >= (laps.length + 1) * autoLapMeters) {
      final end = _timeAt(
        times,
        distances,
        i,
        (laps.length + 1) * autoLapMeters,
      );
      laps.add(
        ActivityLap(
          number: laps.length + 1,
          distanceMeters: autoLapMeters,
          elapsed: _duration(end - lapStartSeconds),
        ),
      );
      lapStartSeconds = end;
    }
  }
  final rest = (distances.lastOrNull ?? 0) - laps.length * autoLapMeters;
  if (rest >= _minimumPartialLapMeters) {
    laps.add(
      ActivityLap(
        number: laps.length + 1,
        distanceMeters: rest,
        elapsed: _duration(totalSeconds - lapStartSeconds),
      ),
    );
  }
  return laps;
}

List<ActivityLap> _manualLaps(RunActivity activity) {
  if (activity.lapMarks.isEmpty) return const [];
  final laps = <ActivityLap>[];
  var start = const LapMark(elapsed: Duration.zero, distanceMeters: 0);
  for (final end in [
    ...activity.lapMarks,
    LapMark(elapsed: activity.elapsed, distanceMeters: activity.distanceMeters),
  ]) {
    laps.add(
      ActivityLap(
        number: laps.length + 1,
        distanceMeters: math.max(0, end.distanceMeters - start.distanceMeters),
        elapsed: _nonNegative(end.elapsed - start.elapsed),
      ),
    );
    start = end;
  }
  // Pressing Lap and then Finish leaves an empty last lap.
  final last = laps.last;
  if (last.distanceMeters < _minimumPartialLapMeters &&
      last.elapsed < const Duration(seconds: 10)) {
    laps.removeLast();
  }
  return laps;
}

/// For every fix, the speed over at least the last [window] seconds.
List<double?> _windowSpeeds(
  List<double> times,
  List<double> distances,
  List<int> stretchStart,
  double window,
) {
  final speeds = List<double?>.filled(times.length, null);
  var start = 0;
  for (var i = 0; i < times.length; i++) {
    start = math.max(start, stretchStart[i]);
    while (start + 1 < i && times[i] - times[start + 1] >= window) {
      start++;
    }
    final seconds = times[i] - times[start];
    if (seconds >= window) {
      speeds[i] = (distances[i] - distances[start]) / seconds;
    }
  }
  return speeds;
}

double? _bestSeconds(
  List<double> times,
  List<double> distances,
  List<int> stretchStart,
  double meters,
) {
  double? best;
  var start = 0;
  for (var i = 1; i < times.length; i++) {
    start = math.max(start, stretchStart[i]);
    while (start + 1 < i && distances[i] - distances[start + 1] >= meters) {
      start++;
    }
    if (distances[i] - distances[start] < meters) continue;
    final from = _timeAt(times, distances, start + 1, distances[i] - meters);
    final seconds = times[i] - from;
    if (seconds > 0 && (best == null || seconds < best)) best = seconds;
  }
  return best;
}

/// Averages fix-by-fix speeds into at most [maximumPoints] equal distances.
List<SpeedPoint> _speedSeries(
  List<double> distances,
  List<double?> speeds, {
  int maximumPoints = 160,
}) {
  final total = distances.lastOrNull ?? 0;
  if (total <= 0) return const [];
  final width = math.max(10.0, total / maximumPoints);
  final points = <SpeedPoint>[];
  var i = 0;
  while (i < distances.length) {
    final bin = distances[i] ~/ width;
    var sum = 0.0;
    var count = 0;
    var broken = false;
    final first = distances[i];
    var last = first;
    while (i < distances.length && distances[i] ~/ width == bin) {
      last = distances[i];
      final speed = speeds[i];
      if (speed == null) {
        broken = true;
      } else {
        sum += speed;
        count++;
      }
      i++;
    }
    if (count > 0) {
      points.add(SpeedPoint((first + last) / 2, sum / count));
    } else if (broken && points.isNotEmpty) {
      points.add(SpeedPoint((first + last) / 2, null));
    }
  }
  return points;
}
