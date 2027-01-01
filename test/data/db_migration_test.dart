import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:trail_runner/data/app_database.dart';
import 'package:trail_runner/data/app_repository.dart';
import 'package:trail_runner/models/offline_area.dart';

void main() {
  test(
    'migrates a v1 offline_areas table and defaults source_format',
    () async {
      sqfliteFfiInit();
      final dir = await Directory.systemTemp.createTemp('trail_migrate');
      final path = p.join(dir.path, 'trail_runner.db');

      // Create a version-1 database with the pre-source_format offline_areas
      // schema and a legacy row.
      final v1 = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) async {
            await db.execute('''
            CREATE TABLE offline_areas (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              north REAL NOT NULL,
              south REAL NOT NULL,
              east REAL NOT NULL,
              west REAL NOT NULL,
              min_zoom INTEGER NOT NULL,
              max_zoom INTEGER NOT NULL,
              provider_id TEXT NOT NULL,
              status TEXT NOT NULL,
              total_tiles INTEGER NOT NULL,
              completed_tiles INTEGER NOT NULL,
              actual_bytes INTEGER NOT NULL,
              created_at TEXT NOT NULL,
              updated_at TEXT NOT NULL,
              last_error TEXT
            )
          ''');
            await db.execute('''
            CREATE TABLE activities (
              id TEXT PRIMARY KEY,
              route_id TEXT,
              status TEXT NOT NULL,
              started_at TEXT NOT NULL,
              ended_at TEXT,
              elapsed_ms INTEGER NOT NULL,
              distance_m REAL NOT NULL,
              elevation_gain_m REAL NOT NULL
            )
          ''');
            await db.execute('''
            CREATE TABLE activity_samples (
              activity_id TEXT NOT NULL,
              sequence INTEGER NOT NULL,
              latitude REAL NOT NULL,
              longitude REAL NOT NULL,
              recorded_at TEXT NOT NULL,
              accuracy REAL NOT NULL,
              altitude REAL,
              speed REAL,
              heading REAL,
              PRIMARY KEY(activity_id, sequence)
            )
          ''');
          },
        ),
      );
      await v1.insert('offline_areas', {
        'id': 'legacy-area',
        'name': 'Legacy',
        'north': 31.8,
        'south': 31.7,
        'east': 35.3,
        'west': 35.2,
        'min_zoom': 12,
        'max_zoom': 13,
        'provider_id': 'openstreetmap-standard',
        'status': 'complete',
        'total_tiles': 4,
        'completed_tiles': 4,
        'actual_bytes': 2048,
        'created_at': DateTime.utc(2026, 7, 14).toIso8601String(),
        'updated_at': DateTime.utc(2026, 7, 14).toIso8601String(),
        'last_error': null,
      });
      await v1.insert('activities', {
        'id': 'legacy-run',
        'status': 'completed',
        'started_at': DateTime.utc(2026, 7, 14, 8).toIso8601String(),
        'ended_at': DateTime.utc(2026, 7, 14, 9).toIso8601String(),
        'elapsed_ms': 3600000,
        'distance_m': 10000.0,
        'elevation_gain_m': 50.0,
      });
      await v1.insert('activity_samples', {
        'activity_id': 'legacy-run',
        'sequence': 0,
        'latitude': 31.8,
        'longitude': 35.2,
        'recorded_at': DateTime.utc(2026, 7, 14, 8).toIso8601String(),
        'accuracy': 3.0,
      });
      await v1.close();

      // Reopen through AppDatabase (current version) to trigger the migration.
      final database = AppDatabase(
        factory: databaseFactoryFfi,
        databasePath: path,
      );
      final repository = AppRepository(database);
      addTearDown(() async {
        await database.close();
        await dir.delete(recursive: true);
      });

      final areas = await repository.loadOfflineAreas();
      expect(areas, hasLength(1));
      final run = (await repository.loadActivities()).single;
      expect(run.distanceMeters, 10000);
      expect(run.samples.single.elapsed, isNull);
      expect(run.lapMarks, isEmpty);
      expect(areas.single.id, 'legacy-area');
      expect(areas.single.sourceFormat, OfflineSourceFormat.rasterTiles);

      // A rewrite persists the format column going forward.
      await repository.saveOfflineArea(areas.single);
      final reloaded = await repository.loadOfflineAreas();
      expect(reloaded.single.sourceFormat, OfflineSourceFormat.rasterTiles);
    },
  );
}
