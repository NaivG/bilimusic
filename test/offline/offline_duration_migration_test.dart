import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:bilimusic/core/storage/database.dart';

/// v4 → v5：给存量 downloads 表补 duration_sec 列，老记录保持未知（NULL）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory root;
  late Directory previousCwd;

  setUpAll(() async {
    databaseFactory = databaseFactoryFfi;
    previousCwd = Directory.current;
    root = await Directory.systemTemp.createTemp(
      'bilimusic_offline_migration_',
    );
    Directory.current = root.path;
  });

  tearDownAll(() async {
    await AppDatabase.instance.close();
    Directory.current = previousCwd.path;
    if (root.existsSync()) await root.delete(recursive: true);
  });

  test('老库升级后保留记录并补出可为空的时长列', () async {
    await AppDatabase.instance.close();
    final dbPath = p.join(
      await databaseFactory.getDatabasesPath(),
      'playlist.db',
    );
    await Directory(p.dirname(dbPath)).create(recursive: true);

    final legacy = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 4,
        onCreate: (db, _) async {
          await db.execute('''
            CREATE TABLE downloads (
              bvid TEXT NOT NULL,
              cid TEXT NOT NULL,
              title TEXT,
              artist TEXT,
              cover_url TEXT,
              file_path TEXT NOT NULL,
              quality_id TEXT,
              file_size INTEGER DEFAULT 0,
              downloaded_at INTEGER NOT NULL,
              PRIMARY KEY (bvid, cid)
            )
          ''');
        },
      ),
    );
    await legacy.insert('downloads', {
      'bvid': 'BV1legacy',
      'cid': '123',
      'title': '老记录',
      'artist': 'UP',
      'file_path': r'C:\Music\old.m4a',
      'quality_id': '30280',
      'file_size': 1024,
      'downloaded_at': 1000,
    });
    await legacy.close();

    final db = await AppDatabase.instance.database;
    final columns = await db.rawQuery('PRAGMA table_info(downloads)');
    expect(
      columns.any((row) => row['name']?.toString() == 'duration_sec'),
      isTrue,
    );
    final rows = await db.query('downloads');
    expect(rows.single['bvid'], 'BV1legacy');
    expect(rows.single['duration_sec'], isNull);
  });
}
