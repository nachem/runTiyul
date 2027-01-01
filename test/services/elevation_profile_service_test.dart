import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:trail_runner/core/errors/result.dart';
import 'package:trail_runner/core/geo/elevation_profile.dart';
import 'package:trail_runner/services/elevation_profile_service.dart';
import 'package:trail_runner/services/map_provider.dart';

/// A terrain tile at [meters] everywhere.
Future<Uint8List> _flatTile(int meters) async {
  final recorder = ui.PictureRecorder();
  final value = meters + 32768;
  ui.Canvas(recorder).drawPaint(
    ui.Paint()..color = ui.Color.fromARGB(255, value >> 8, value & 255, 0),
  );
  final image = await recorder.endRecording().toImage(256, 256);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

const _path = [LatLng(31.3, 35.3), LatLng(31.31, 35.3)];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late List<Uri> requests;
  late Uint8List tile;
  var failing = false;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('elevation');
    requests = [];
    failing = false;
    tile = await _flatTile(-400);
  });
  tearDown(() => directory.delete(recursive: true));

  ElevationProfileService service() => ElevationProfileService(
    config: MapProviderConfig.terrariumTerrain,
    directory: directory,
    client: MockClient((request) async {
      requests.add(request.url);
      return failing ? http.Response('', 500) : http.Response.bytes(tile, 200);
    }),
  );

  Future<Result<ElevationProfile>> load(
    ElevationProfileService service, {
    List<LatLng> points = _path,
    List<double?>? elevations,
    bool allowNetwork = true,
    bool preferTerrain = false,
    String? cacheId = 'route-1',
  }) => service.load(
    ElevationPath(points, elevations: elevations),
    recordedSource: ElevationSource.file,
    allowNetwork: allowNetwork,
    preferTerrain: preferTerrain,
    cacheId: cacheId,
  );

  test('looks up terrain once and then works offline', () async {
    final first = (await load(service())).valueOrNull!;
    expect(first.source, ElevationSource.terrain);
    expect(first.lowestMeters, closeTo(-400, 0.1));
    expect(requests, isNotEmpty);
    expect(requests.first.host, 's3.amazonaws.com');

    requests.clear();
    final again = await load(service(), allowNetwork: false);
    expect(again.valueOrNull!.highestMeters, closeTo(-400, 0.1));
    expect(requests, isEmpty);
    // The kept file must not reveal where the route is.
    final kept = await File('${directory.path}/route-1.json').readAsString();
    expect(kept, isNot(contains('31.3')));
  });

  test('looks heights up again after the route changes', () async {
    await load(service());
    requests.clear();
    await load(
      service(),
      points: const [LatLng(31.3, 35.3), LatLng(31.32, 35.3)],
    );
    expect(requests, isNotEmpty);
  });

  test('offline mode sends nothing and explains what is missing', () async {
    final result = await load(service(), allowNetwork: false);
    expect(requests, isEmpty);
    expect(result.failureOrNull!.message, contains('online'));
  });

  test('uses heights in the file without any request', () async {
    final result = await load(service(), elevations: [100, 200]);
    expect(result.valueOrNull!.source, ElevationSource.file);
    expect(requests, isEmpty);
  });

  test('a run prefers terrain and falls back to its own altitude', () async {
    final terrain = await load(
      service(),
      elevations: [100, 200],
      preferTerrain: true,
    );
    expect(terrain.valueOrNull!.source, ElevationSource.terrain);

    failing = true;
    final fallback = await load(
      service(),
      elevations: [100, 200],
      preferTerrain: true,
      cacheId: 'run-2',
    );
    expect(fallback.valueOrNull!.source, ElevationSource.file);
    expect(File('${directory.path}/run-2.json').existsSync(), isFalse);
  });

  test('a failed lookup can be retried', () async {
    final shared = service();
    failing = true;
    expect((await load(shared)).isErr, isTrue);
    failing = false;
    expect((await load(shared)).isOk, isTrue);
  });

  test('deleting removes kept heights, and previews keep none', () async {
    final shared = service();
    await load(shared, cacheId: null);
    expect(directory.listSync(), isEmpty);
    await load(shared);
    expect(directory.listSync(), hasLength(1));
    await shared.remove('route-1');
    expect(directory.listSync(), isEmpty);
    await load(shared);
    expect(directory.listSync(), isEmpty);
  });

  test('a very long route stays within the request limit', () async {
    await load(
      service(),
      points: const [LatLng(29.5, 34.9), LatLng(33.3, 35.7)],
    );
    expect(
      requests.length,
      lessThanOrEqualTo(ElevationProfileService.maxTiles),
    );
  });
}
