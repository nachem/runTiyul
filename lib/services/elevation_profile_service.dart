import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:path/path.dart' as p;

import '../core/errors/app_failure.dart';
import '../core/errors/result.dart';
import '../core/geo/elevation_profile.dart';
import 'map_provider.dart';
import 'terrain_contour_service.dart';

/// Builds height profiles, looking heights up in the Terrarium terrain tiles
/// when the path has none of its own.
///
/// Looked-up heights are kept in [directory], one file for each saved route or
/// run, so a profile opens offline afterwards. The files hold heights and a
/// fingerprint of the path, never coordinates; terrain tiles are not kept.
class ElevationProfileService {
  ElevationProfileService({
    required this.config,
    this.directory,
    http.Client? client,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null;

  /// Never uses the network or disk; recorded heights still work.
  ElevationProfileService.offline()
    : config = MapProviderConfig.terrariumTerrain,
      directory = null,
      _client = null,
      _ownsClient = false;

  final MapProviderConfig config;
  final Directory? directory;
  final http.Client? _client;
  final bool _ownsClient;

  /// Highest tile zoom requested, about 15 m per pixel.
  static const int maxZoom = 13;

  /// Longer paths use coarser tiles to stay within this many requests.
  static const int maxTiles = 48;
  static const int _parallelRequests = 4;
  static const int _maxRemembered = 16;
  static const double _maxLatitude = 85;

  final Map<String, Future<Result<List<double>>>> _terrain = {};
  final Set<String> _removed = {};

  /// Profiles [path]. [recordedSource] labels heights stored with the path.
  ///
  /// With [preferTerrain], stored heights are only the fallback: phone
  /// altitude is far noisier than the terrain model. [cacheId] names the saved
  /// route or run whose heights may be kept on disk.
  Future<Result<ElevationProfile>> load(
    ElevationPath path, {
    required ElevationSource recordedSource,
    required bool allowNetwork,
    bool preferTerrain = false,
    String? cacheId,
  }) async {
    if (!path.canProfile) {
      return const Result.err(
        ValidationFailure('Too short for a height profile.'),
      );
    }
    final recorded = path.recordedElevations();
    if (recorded != null && !preferTerrain) {
      return Result.ok(
        ElevationProfile.fromSamples(path, recorded, recordedSource),
      );
    }
    final terrain = await _terrainElevations(path, cacheId, allowNetwork);
    return terrain.fold(
      (samples) => Result.ok(
        ElevationProfile.fromSamples(path, samples, ElevationSource.terrain),
      ),
      (failure) => recorded == null
          ? Result.err(failure)
          : Result.ok(
              ElevationProfile.fromSamples(path, recorded, recordedSource),
            ),
    );
  }

  /// Deletes the heights kept for a removed route or run.
  Future<void> remove(String cacheId) async {
    _removed.add(cacheId);
    try {
      await _file(cacheId)?.delete();
    } on FileSystemException {
      // Nothing was kept.
    }
  }

  void dispose() {
    if (_ownsClient) _client?.close();
  }

  Future<Result<List<double>>> _terrainElevations(
    ElevationPath path,
    String? cacheId,
    bool allowNetwork,
  ) async {
    final fingerprint = _fingerprint(path.samplePositions);
    final file = cacheId == null ? null : _file(cacheId);
    if (file != null) {
      final kept = await _read(file, fingerprint, path.samplePositions.length);
      if (kept != null) return Result.ok(kept);
    }
    final running = _terrain[fingerprint];
    if (running == null && (!allowNetwork || _client == null)) {
      return const Result.err(
        NetworkFailure(
          'Heights for this path are not on this phone yet. Open it once '
          'online to keep them.',
        ),
      );
    }
    if (running == null && _terrain.length >= _maxRemembered) {
      _terrain.remove(_terrain.keys.first);
    }
    final request = running ?? _download(path.samplePositions);
    _terrain[fingerprint] = request;
    final result = await request;
    if (result.isErr) {
      if (identical(_terrain[fingerprint], request)) {
        _terrain.remove(fingerprint);
      }
    } else if (file != null && !_removed.contains(cacheId)) {
      await _write(file, fingerprint, result.valueOrNull!);
      // The route or run may have been deleted during the write.
      if (_removed.contains(cacheId)) await remove(cacheId!);
    }
    return result;
  }

  Future<Result<List<double>>> _download(List<LatLng> positions) async {
    var zoom = maxZoom;
    var pixels = <_Pixel>[];
    var tiles = <(int, int)>{};
    for (; zoom >= 0; zoom--) {
      pixels = [for (final position in positions) _Pixel.of(position, zoom)];
      tiles = {for (final pixel in pixels) (pixel.tileX, pixel.tileY)};
      if (tiles.length <= maxTiles) break;
    }
    final decoded = <(int, int), ElevationTile>{};
    final pending = tiles.toList();
    try {
      await Future.wait([
        for (var i = 0; i < _parallelRequests; i++)
          () async {
            while (pending.isNotEmpty) {
              final tile = pending.removeLast();
              decoded[tile] = await _tile(zoom, tile.$1, tile.$2);
            }
          }(),
      ]);
    } on Object catch (error) {
      pending.clear();
      return Result.err(
        NetworkFailure(
          'Could not load heights. Check the connection and try again.',
          cause: error,
        ),
      );
    }
    return Result.ok([
      for (final pixel in pixels)
        pixel.elevationIn(decoded[(pixel.tileX, pixel.tileY)]!),
    ]);
  }

  Future<ElevationTile> _tile(int z, int x, int y) async {
    for (var attempt = 0; ; attempt++) {
      try {
        final response = await _client!
            .get(
              config.tileUri(z, x, y),
              headers: const {'User-Agent': 'TrailRunner/1.0'},
            )
            .timeout(const Duration(seconds: 10));
        if (response.statusCode != 200) {
          throw HttpException('Terrain returned HTTP ${response.statusCode}.');
        }
        return await _decode(response);
      } on Object {
        if (attempt > 0) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
    }
  }

  Future<ElevationTile> _decode(http.Response response) async {
    final codec = await ui.instantiateImageCodec(response.bodyBytes);
    try {
      final image = (await codec.getNextFrame()).image;
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        return const TerrainContourService().decodeTerrariumRgba(
          data!.buffer.asUint8List(),
          image.width,
          image.height,
        );
      } finally {
        image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }

  File? _file(String cacheId) {
    final root = directory;
    return root == null ? null : File(p.join(root.path, '$cacheId.json'));
  }

  Future<List<double>?> _read(File file, String fingerprint, int count) async {
    try {
      final json = jsonDecode(await file.readAsString()) as Map;
      if (json['path'] != fingerprint) return null;
      final heights = [
        for (final value in json['heights'] as List) (value as num).toDouble(),
      ];
      return heights.length == count ? heights : null;
    } on Object {
      // Missing or damaged files are simply looked up again.
      return null;
    }
  }

  Future<void> _write(
    File file,
    String fingerprint,
    List<double> heights,
  ) async {
    try {
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode({
          'path': fingerprint,
          'heights': [
            for (final height in heights) (height * 10).roundToDouble() / 10,
          ],
        }),
      );
    } on FileSystemException {
      // The profile still shows; it is looked up again next time.
    }
  }

  /// FNV-1a over the sampled positions, stable across app launches.
  static String _fingerprint(List<LatLng> positions) {
    var hash = 0xcbf29ce484222325;
    for (final position in positions) {
      for (final value in [position.latitude, position.longitude]) {
        hash = (hash ^ (value * 1e6).round()) * 0x100000001b3;
      }
    }
    return '${positions.length}-${hash.toRadixString(16)}';
  }
}

/// A position inside one terrain tile, as fractions of the tile size.
class _Pixel {
  const _Pixel(this.tileX, this.tileY, this._x, this._y);

  factory _Pixel.of(LatLng position, int zoom) {
    final n = 1 << zoom;
    const limit = ElevationProfileService._maxLatitude;
    final latitude = position.latitude.clamp(-limit, limit) * math.pi / 180;
    final x = (position.longitude + 180) / 360 * n;
    final y =
        (1 - math.log(math.tan(latitude) + 1 / math.cos(latitude)) / math.pi) /
        2 *
        n;
    return _Pixel(x.floor() % n, y.floor(), x - x.floor(), y - y.floor());
  }

  final int tileX;
  final int tileY;
  final double _x;
  final double _y;

  /// Blends the four nearest heights, staying inside [tile] at its edges.
  double elevationIn(ElevationTile tile) {
    final x = (_x * tile.width - 0.5).clamp(0.0, tile.width - 1.0);
    final y = (_y * tile.height - 0.5).clamp(0.0, tile.height - 1.0);
    final left = x.floor();
    final top = y.floor();
    final right = math.min(left + 1, tile.width - 1);
    final bottom = math.min(top + 1, tile.height - 1);
    double mix(double a, double b, double t) => a + (b - a) * t;
    return mix(
      mix(tile.at(left, top), tile.at(right, top), x - left),
      mix(tile.at(left, bottom), tile.at(right, bottom), x - left),
      y - top,
    );
  }
}
