import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:trail_runner/core/geo/elevation_profile.dart';

/// Points due north, [stepMeters] apart.
List<LatLng> _line(int count, {double stepMeters = 20}) => [
  for (var i = 0; i < count; i++) LatLng(31 + i * stepMeters / 111195, 35),
];

ElevationProfile _profile(
  List<double?> heights, {
  ElevationSource source = ElevationSource.file,
}) {
  final path = ElevationPath(_line(heights.length), elevations: heights);
  return ElevationProfile.fromSamples(path, path.recordedElevations()!, source);
}

void main() {
  test('sums a climb and a drop', () {
    final profile = _profile([
      for (var i = 0; i <= 100; i++) 200 + i * 1.0,
      for (var i = 1; i <= 50; i++) 300 - i * 1.0,
    ]);

    expect(profile.ascentMeters, closeTo(100, 2));
    expect(profile.descentMeters, closeTo(50, 2));
    expect(profile.lowestMeters, closeTo(200, 1));
    expect(profile.highestMeters, closeTo(300, 2));
    expect(profile.lengthMeters, closeTo(3000, 15));
  });

  test('ignores altitude noise on flat ground', () {
    final profile = _profile([
      for (var i = 0; i < 200; i++) 50 + (i.isEven ? 3.0 : -3.0),
    ], source: ElevationSource.gps);

    expect(profile.ascentMeters, 0);
    expect(profile.descentMeters, 0);
  });

  test('keeps heights below sea level', () {
    final profile = _profile([for (var i = 0; i < 50; i++) -430 + i * 1.0]);

    expect(profile.lowestMeters, closeTo(-430, 1));
    expect(profile.ascentMeters, closeTo(49, 1));
  });

  test('fills short holes but not long ones', () {
    final heights = List<double?>.generate(50, (i) => i * 2.0);
    heights.fillRange(10, 14, null);
    expect(_profile(heights).ascentMeters, closeTo(98, 1));

    heights.fillRange(10, 30, null);
    expect(
      ElevationPath(_line(50), elevations: heights).recordedElevations(),
      isNull,
    );
  });

  test('treats missing and all-zero heights as unavailable', () {
    expect(ElevationPath(_line(10)).recordedElevations(), isNull);
    expect(
      ElevationPath(
        _line(10),
        elevations: List.filled(10, 0),
      ).recordedElevations(),
      isNull,
    );
  });

  test('samples evenly between far-apart points', () {
    final path = ElevationPath(_line(2, stepMeters: 1000));

    expect(path.samplePositions, hasLength(51));
    expect(
      path.samplePositions[25].latitude,
      closeTo(31 + 500 / 111195, 0.0001),
    );
  });

  test('adds no distance across a recording gap', () {
    final points = [
      ..._line(10),
      for (final point in _line(10)) LatLng(point.latitude + 1, 35),
    ];

    expect(ElevationPath(points, gaps: {10}).lengthMeters, closeTo(2 * 180, 2));
  });

  test('handles repeated points and paths too short to profile', () {
    expect(ElevationPath(const []).canProfile, isFalse);
    expect(ElevationPath(_line(2, stepMeters: 5)).canProfile, isFalse);
    final repeated = ElevationPath([
      for (final point in _line(5)) ...[point, point],
    ], elevations: List.filled(10, 7));
    expect(repeated.recordedElevations(), everyElement(7));
  });
}
