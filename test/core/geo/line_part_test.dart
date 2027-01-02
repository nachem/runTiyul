import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:trail_runner/core/geo/line_part.dart';

void main() {
  const a = LatLng(31.70, 35.10);
  const b = LatLng(31.71, 35.10);
  const c = LatLng(31.71, 35.11);
  const d = LatLng(31.70, 35.11);

  test('takes a part in either direction, with the corners between', () {
    final line = MeasuredLine(const [a, b, c]);
    final from = line.positionOf(const LatLng(31.705, 35.1001));
    final to = line.positionOf(const LatLng(31.7101, 35.105));
    final part = line.part(from, to);
    expect(part, hasLength(3));
    expect(part.first.latitude, closeTo(31.705, 1e-6));
    expect(part[1], b);
    expect(part.last.longitude, closeTo(35.105, 1e-6));
    expect(line.part(to, from), part.reversed);
    expect(line.part(0, line.length), const [a, b, c]);
  });

  test('a loop continues through its start', () {
    final line = MeasuredLine(const [a, b, c, d, a]);
    expect(line.isLoop, isTrue);
    final part = line.part(line.positionOf(d), line.positionOf(b));
    expect(part, const [d, a, b]);
    final whole = line.wholeFrom(c);
    expect(whole, const [c, d, a, b, c]);
  });

  test('a whole line starts at the end closer to the route so far', () {
    final line = MeasuredLine(const [a, b, c]);
    expect(line.wholeFrom(null), const [a, b, c]);
    expect(line.wholeFrom(a), const [a, b, c]);
    expect(line.wholeFrom(const LatLng(31.72, 35.11)), const [c, b, a]);
  });

  test('stays on the same pass of an out-and-back line', () {
    final line = MeasuredLine(const [a, b, a]);
    const point = LatLng(31.702, 35.10);
    final out = line.positionOf(point, near: 0);
    final back = line.positionOf(point, near: line.length);
    expect(out, lessThan(line.length / 2));
    expect(out + back, closeTo(line.length, 0.1));
  });
}
