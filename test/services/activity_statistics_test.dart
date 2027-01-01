import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:trail_runner/core/units/formatters.dart';
import 'package:trail_runner/models/run_activity.dart';
import 'package:trail_runner/services/activity_statistics.dart';

final _start = DateTime.utc(2027, 1, 1, 8);

/// Builds a run from legs of constant speed, a fix every two seconds.
class _Run {
  final samples = <ActivitySample>[];
  final marks = <LapMark>[];
  var _clock = 0.0;
  var _elapsed = 0.0;
  var _east = 0.0;
  var distance = 0.0;

  void fix() {
    final point = const Distance(
      roundResult: false,
    ).offset(const LatLng(0, 35), _east, 90);
    samples.add(
      ActivitySample(
        latitude: 0,
        longitude: point.longitude,
        recordedAt: _start.add(Duration(milliseconds: (_clock * 1000).round())),
        accuracy: 3,
        elapsed: Duration(milliseconds: (_elapsed * 1000).round()),
      ),
    );
  }

  void run(double metersPerSecond, int seconds) {
    if (samples.isEmpty) fix();
    for (var i = 0; i < seconds; i += 2) {
      _clock += 2;
      _elapsed += 2;
      _east += metersPerSecond * 2;
      distance += metersPerSecond * 2;
      fix();
    }
  }

  void stand(int seconds) {
    _clock += seconds;
    _elapsed += seconds;
  }

  void pause(int seconds, {double movedMeters = 0}) {
    _clock += seconds;
    _east += movedMeters;
    distance += movedMeters;
  }

  void lap() => marks.add(
    LapMark(
      elapsed: Duration(milliseconds: (_elapsed * 1000).round()),
      distanceMeters: distance,
    ),
  );

  RunActivity build({bool legacy = false}) => RunActivity(
    id: 'run',
    status: ActivityStatus.completed,
    startedAt: _start,
    endedAt: _start.add(Duration(milliseconds: (_clock * 1000).round())),
    elapsed: Duration(milliseconds: (_elapsed * 1000).round()),
    distanceMeters: distance,
    elevationGainMeters: 0,
    lapMarks: marks,
    samples: [
      for (final sample in samples)
        ActivitySample(
          latitude: sample.latitude,
          longitude: sample.longitude,
          recordedAt: sample.recordedAt,
          accuracy: sample.accuracy,
          elapsed: legacy ? null : sample.elapsed,
        ),
    ],
  );
}

Matcher _secondsCloseTo(num seconds, [num delta = 1]) => isA<Duration>().having(
  (value) => value.inMilliseconds / 1000,
  'seconds',
  closeTo(seconds, delta),
);

void main() {
  test('splits every kilometre and keeps the rest as a partial lap', () {
    final run = _Run()
      ..run(4, 250)
      ..run(2.5, 400)
      ..run(4, 100);
    final laps = calculateActivityStatistics(run.build()).autoLaps;

    expect(laps.map((lap) => lap.number), [1, 2, 3]);
    expect(laps[0].elapsed, _secondsCloseTo(250));
    expect(laps[1].elapsed, _secondsCloseTo(400));
    expect(laps[2].distanceMeters, closeTo(400, 2));
    expect(laps[2].elapsed, _secondsCloseTo(100, 2));
    expect(formatPaceValue(2.5), '6:40');
  });

  test('a stop counts as elapsed but not moving time', () {
    final run = _Run()
      ..run(3, 200)
      ..stand(120)
      ..run(3, 200);
    final statistics = calculateActivityStatistics(run.build());

    expect(statistics.movingTime, _secondsCloseTo(400, 3));
    expect(statistics.autoLaps.first.elapsed, _secondsCloseTo(453, 3));
  });

  test('a pause is left out of laps, with and without stored times', () {
    final run = _Run()
      ..run(4, 200)
      ..pause(180)
      ..run(4, 200);
    for (final legacy in [false, true]) {
      final statistics = calculateActivityStatistics(run.build(legacy: legacy));
      expect(statistics.autoLaps.first.elapsed, _secondsCloseTo(250, 3));
      expect(statistics.movingTime, _secondsCloseTo(400, 3));
      expect(statistics.pausesEstimated, legacy);
    }
  });

  test('moving while paused and GPS jumps never set a record', () {
    final run = _Run()
      ..run(3, 200)
      ..pause(120, movedMeters: 190)
      ..run(3, 200);
    final statistics = calculateActivityStatistics(run.build());

    expect(statistics.maximumSpeed, closeTo(3, 0.1));
    expect(
      statistics.bestEfforts.single.elapsed,
      _secondsCloseTo(400 / 3),
      reason: 'Only 400 m was run without an interruption.',
    );
    expect(statistics.speedSeries.any((p) => p.speed == null), isTrue);
  });

  test('finds the fastest stretch and the highest sustained speed', () {
    final run = _Run()
      ..run(2.5, 300)
      ..run(5, 200)
      ..run(2.5, 300);
    final statistics = calculateActivityStatistics(run.build());
    final efforts = {
      for (final effort in statistics.bestEfforts) effort.label: effort.elapsed,
    };

    expect(efforts['400 m'], _secondsCloseTo(80));
    expect(efforts['1 km'], _secondsCloseTo(200));
    expect(efforts['1 mile'], _secondsCloseTo(200 + 609.344 / 2.5));
    expect(efforts.containsKey('5 km'), isFalse);
    expect(statistics.maximumSpeed, closeTo(5, 0.05));
  });

  test('uses the laps marked by the runner', () {
    final run = _Run()
      ..run(3, 100)
      ..lap()
      ..run(5, 60)
      ..lap();
    final pressedThenFinished = calculateActivityStatistics(run.build());
    expect(pressedThenFinished.manualLaps, hasLength(2));
    expect(pressedThenFinished.manualLaps[1].distanceMeters, closeTo(300, 1));
    expect(pressedThenFinished.manualLaps[1].elapsed, _secondsCloseTo(60));

    run.run(2, 40);
    expect(calculateActivityStatistics(run.build()).manualLaps, hasLength(3));
    final live = currentLap(run.build());
    expect(live.number, 3);
    expect(live.distanceMeters, closeTo(80, 1));
    expect(live.elapsed, _secondsCloseTo(40));
  });

  test('the live kilometre lap matches the saved one', () {
    final run = _Run()
      ..run(4, 400)
      ..run(3, 300);
    for (final legacy in [false, true]) {
      final activity = run.build(legacy: legacy);
      final live = currentLap(activity);
      final saved = calculateActivityStatistics(activity).autoLaps.last;
      expect(live.number, saved.number);
      expect(live.distanceMeters, closeTo(saved.distanceMeters, 2));
      expect(live.elapsed, _secondsCloseTo(saved.elapsed.inSeconds, 2));
    }
  });

  test('current speed follows the last seconds and clears when standing', () {
    final run = _Run()..run(2, 300);
    expect(currentSpeed(run.build()), closeTo(2, 0.05));
    run.run(5, 40);
    expect(currentSpeed(run.build()), closeTo(5, 0.05));
    run.stand(40);
    expect(currentSpeed(run.build()), isNull);
  });

  test('handles runs without usable fixes', () {
    final empty = _Run().build();
    final statistics = calculateActivityStatistics(empty);
    expect(statistics.autoLaps, isEmpty);
    expect(statistics.bestEfforts, isEmpty);
    expect(statistics.speedSeries, isEmpty);
    expect(statistics.maximumSpeed, isNull);
    expect(currentSpeed(empty), isNull);
    expect(currentLap(empty).number, 1);
    expect(formatPaceValue(null), '--:--');
    expect(formatSpeedValue(null), '--');
  });
}
