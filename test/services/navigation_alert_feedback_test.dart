import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:trail_runner/services/navigation_alert_feedback.dart';
import 'package:trail_runner/services/navigation_monitor.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const offRoute = NavStatus(
    offRoute: true,
    distanceToRouteMeters: 42,
    bearingToRouteDegrees: 90,
    routeRelativeDirection: RouteRelativeDirection.right,
    triggered: NavAlert.offRoute,
  );
  const junction = NavStatus(
    offRoute: false,
    junctionDistanceMeters: 27,
    junctionTurn: TurnDirection.left,
    junctionTurnDegrees: -90,
    maneuverPhase: ManeuverPhase.advance,
    triggered: NavAlert.junction,
  );

  test(
    'tone and voice mode sequences distinct cue before spoken guidance',
    () async {
      var hapticCount = 0;
      final events = <String>[];
      final feedback = NavigationAlertFeedback(
        haptic: (_) async => hapticCount++,
        playTone: (alert) async {
          events.add('tone:${alert.name}');
          return true;
        },
        speak: (message) async {
          events.add('voice:$message');
          return true;
        },
        wait: (_) async {},
      );

      final result = await feedback.notify(
        junction,
        mode: NavFeedbackMode.toneAndVoice,
      );

      expect(hapticCount, 1);
      expect(events, [
        'tone:junction',
        'voice:In 25 meters, turn left 90 degrees.',
      ]);
      expect(result.tonePlayed, isTrue);
      expect(result.voiceSpoken, isTrue);
      expect(result.usedToneFallback, isFalse);
    },
  );

  test('feedback modes select tones, voice, or haptics only', () async {
    var hapticCount = 0;
    var toneCount = 0;
    var voiceCount = 0;
    final feedback = NavigationAlertFeedback(
      haptic: (_) async => hapticCount++,
      playTone: (_) async {
        toneCount++;
        return true;
      },
      speak: (_) async {
        voiceCount++;
        return true;
      },
    );

    await feedback.notify(offRoute, mode: NavFeedbackMode.tones);
    await feedback.notify(offRoute, mode: NavFeedbackMode.voice);
    await feedback.notify(offRoute, mode: NavFeedbackMode.hapticsOnly);

    expect(hapticCount, 3);
    expect(toneCount, 1);
    expect(voiceCount, 1);
  });

  test('tone alerts release audio focus after the final cue', () async {
    var stopCount = 0;
    final waits = <Duration>[];
    final feedback = NavigationAlertFeedback(
      haptic: (_) async {},
      playTone: (_) async => true,
      speak: (_) async => false,
      stop: () async => stopCount++,
      wait: (duration) async => waits.add(duration),
    );

    await feedback.notify(offRoute, mode: NavFeedbackMode.tones);

    expect(waits, [const Duration(milliseconds: 556)]);
    expect(stopCount, 2);
  });

  test('a superseded alert does not release the newer alert audio', () async {
    final firstCueStarted = Completer<void>();
    final firstCueFinished = Completer<void>();
    var toneCount = 0;
    var stopCount = 0;
    final feedback = NavigationAlertFeedback(
      haptic: (_) async {},
      playTone: (_) async => ++toneCount == 1,
      speak: (_) async => false,
      stop: () async => stopCount++,
      wait: (_) {
        firstCueStarted.complete();
        return firstCueFinished.future;
      },
    );

    final firstAlert = feedback.notify(offRoute, mode: NavFeedbackMode.tones);
    await firstCueStarted.future;
    await feedback.notify(offRoute, mode: NavFeedbackMode.tones);
    firstCueFinished.complete();
    await firstAlert;

    expect(stopCount, 3);
  });

  test(
    'voice mode falls back to a bundled tone when speech is unavailable',
    () async {
      var toneCount = 0;
      final feedback = NavigationAlertFeedback(
        haptic: (_) async {},
        playTone: (_) async {
          toneCount++;
          return true;
        },
        speak: (_) async => false,
      );

      final result = await feedback.notify(
        offRoute,
        mode: NavFeedbackMode.voice,
      );

      expect(toneCount, 1);
      expect(result.voiceSpoken, isFalse);
      expect(result.usedToneFallback, isTrue);
      expect(result.audioPlayed, isTrue);
    },
  );

  test('guidance is concise and includes junction direction', () {
    expect(
      NavigationAlertFeedback.guidanceFor(offRoute),
      '40 meters off route. Keep to a recognized trail or path. '
      'Finding a forward connection ahead.',
    );
    expect(
      NavigationAlertFeedback.guidanceFor(junction),
      'In 25 meters, turn left 90 degrees.',
    );
  });

  test('guidance announces apex, intentional U-turn, and next maneuver', () {
    const status = NavStatus(
      offRoute: false,
      junctionDistanceMeters: 0,
      junctionTurn: TurnDirection.right,
      junctionTurnDegrees: 180,
      maneuverPhase: ManeuverPhase.apex,
      followingTurnDegrees: 45,
      followingTurnDistanceMeters: 30,
      triggered: NavAlert.junction,
    );

    expect(
      NavigationAlertFeedback.guidanceFor(status),
      'Make a 180 degree U-turn now, then immediately bear right 45 degrees.',
    );
  });

  test('off-route tone cadence reflects recovery trend', () async {
    final tones = <NavAlert>[];
    final feedback = NavigationAlertFeedback(
      haptic: (_) async {},
      playTone: (alert) async {
        tones.add(alert);
        return true;
      },
      speak: (_) async => true,
      wait: (_) async {},
    );
    const improving = NavStatus(
      offRoute: true,
      distanceToRouteMeters: 80,
      offRouteTrend: OffRouteTrend.approaching,
      triggered: NavAlert.offRouteReminder,
    );

    await feedback.notify(improving, mode: NavFeedbackMode.tones);

    expect(tones, [NavAlert.offRouteReminder, NavAlert.offRouteReminder]);
    expect(
      NavigationAlertFeedback.guidanceFor(improving),
      '80 meters off route. Keep to a recognized trail or path. '
      'Finding a forward connection ahead.',
    );
  });

  test('forward recovery guidance never directs the runner backward', () {
    const recovering = NavStatus(
      offRoute: true,
      distanceToRouteMeters: 80,
      routeRelativeDirection: RouteRelativeDirection.behind,
      forwardRecoveryPath: [LatLng(0.001, 0), LatLng(0.001, 0.002)],
      forwardRecoveryDistanceMeters: 230,
      forwardRecoveryBearingDegrees: 90,
      triggered: NavAlert.offRouteReminder,
    );

    final guidance = NavigationAlertFeedback.guidanceFor(recovering)!;
    expect(
      guidance,
      '80 meters off route. Follow the marked path east. '
      'Rejoin the planned route in 230 meters.',
    );
    expect(guidance, isNot(contains('behind')));
    expect(guidance, isNot(contains('turn around')));
  });

  test(
    'progress uses relaxed rising cues and reports route distance',
    () async {
      final tones = <NavAlert>[];
      final feedback = NavigationAlertFeedback(
        haptic: (_) async {},
        playTone: (alert) async {
          tones.add(alert);
          return true;
        },
        speak: (_) async => true,
        wait: (_) async {},
      );
      const progress = NavStatus(
        offRoute: false,
        routeCompletedMeters: 8000,
        routeRemainingMeters: 3000,
        triggered: NavAlert.progress,
      );

      await feedback.notify(progress, mode: NavFeedbackMode.tones);

      expect(tones, [NavAlert.progress, NavAlert.progress]);
      expect(
        NavigationAlertFeedback.guidanceFor(progress),
        '8.0 kilometers completed, 3.0 kilometers remaining.',
      );
    },
  );

  test('bundled CC0 cues are valid Ogg files', () async {
    for (final asset in const [
      'assets/audio/navigation/off_route_warning.ogg',
      'assets/audio/navigation/junction_ahead.ogg',
    ]) {
      final data = await rootBundle.load(asset);
      expect(data.lengthInBytes, greaterThan(10000));
      expect(
        data.buffer.asUint8List(data.offsetInBytes, 4),
        orderedEquals('OggS'.codeUnits),
      );
    }
  });

  test('feedback failures do not escape into activity recording', () async {
    final feedback = NavigationAlertFeedback(
      haptic: (_) => Future<void>.error(StateError('haptic unavailable')),
      playTone: (_) => Future<bool>.error(StateError('audio unavailable')),
      speak: (_) => Future<bool>.error(StateError('voice unavailable')),
      stop: () => Future<void>.error(StateError('stop unavailable')),
      wait: (_) async {},
    );

    await expectLater(
      feedback.notify(offRoute, mode: NavFeedbackMode.toneAndVoice),
      completes,
    );
  });

  testWidgets('audio that never answers does not silence guidance', (
    tester,
  ) async {
    final never = Completer<bool>().future;
    final spoken = <String>[];
    var tones = 0;
    final feedback = NavigationAlertFeedback(
      haptic: (_) => never,
      playTone: (_) {
        tones++;
        return never;
      },
      speak: (message) async {
        spoken.add(message);
        return true;
      },
      stop: () => never,
    );

    NavigationFeedbackResult? result;
    unawaited(
      feedback
          .notify(junction, mode: NavFeedbackMode.toneAndVoice)
          .then((value) => result = value),
    );
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 2));

    expect(tones, 1);
    expect(spoken, hasLength(1));
    expect(result?.tonePlayed, isFalse);
    expect(result?.voiceSpoken, isTrue);
  });

  testWidgets('speech that never answers falls back to a tone', (tester) async {
    var tones = 0;
    final feedback = NavigationAlertFeedback(
      haptic: (_) async {},
      playTone: (_) async {
        tones++;
        return true;
      },
      speak: (_) => Completer<bool>().future,
      wait: (_) async {},
    );

    NavigationFeedbackResult? result;
    unawaited(
      feedback
          .notify(junction, mode: NavFeedbackMode.voice)
          .then((value) => result = value),
    );
    await tester.pump();
    expect(result, isNull);
    await tester.pump(const Duration(seconds: 45));
    await tester.pump();

    expect(tones, 1);
    expect(result?.usedToneFallback, isTrue);
  });
}
