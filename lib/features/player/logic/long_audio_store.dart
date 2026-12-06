import 'dart:async';

import 'package:sqflite/sqflite.dart';

import 'package:bilimusic/core/storage/database.dart';
import 'package:bilimusic/domain/long_audio.dart';

/// 长音频位置数据的持久化层（续听 / 已听区间 / 标记）。
class LongAudioStore {
  LongAudioStore();

  Database? _db;

  Future<Database> get _database async =>
      _db ??= await AppDatabase.instance.database;

  /// 提前开库，避免第一首长音频进来时卡磁盘 I/O。
  Future<void> initialize() async {
    _db = await AppDatabase.instance.database;
  }

  /// 释放句柄（库本身归 [AppDatabase] 单例所有，这里只丢掉引用）。
  Future<void> dispose() async {
    _db = null;
  }

  // ==================== 续听 ====================

  /// 上一次听到的位置；没有记录时返回 null。
  Future<Duration?> loadResume({
    required String bvid,
    required String cid,
  }) async {
    final db = await _database;
    final rows = await db.query(
      'long_audio_resume',
      columns: ['position_ms'],
      where: 'bvid = ? AND cid = ?',
      whereArgs: [bvid, cid],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final ms = rows.first['position_ms'];
    if (ms is! int || ms <= 0) return null;
    return Duration(milliseconds: ms);
  }

  /// 写入续听位置（覆盖）。[duration] 一并存下，用于判断「是否已听完」。
  Future<void> saveResume({
    required String bvid,
    required String cid,
    required Duration position,
    required Duration duration,
  }) async {
    final db = await _database;
    await db.insert('long_audio_resume', {
      'bvid': bvid,
      'cid': cid,
      'position_ms': position.inMilliseconds,
      'duration_ms': duration.inMilliseconds,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> clearResume({required String bvid, required String cid}) async {
    final db = await _database;
    await db.delete(
      'long_audio_resume',
      where: 'bvid = ? AND cid = ?',
      whereArgs: [bvid, cid],
    );
  }

  /// 清空一首曲目的已听区间（「从头开始」用）。
  Future<void> clearHeard({required String bvid, required String cid}) async {
    final db = await _database;
    await db.delete(
      'long_audio_heard',
      where: 'bvid = ? AND cid = ?',
      whereArgs: [bvid, cid],
    );
  }

  // ==================== 已听区间 ====================

  /// 读取已听区间（已合并）。
  Future<List<HeardRange>> loadHeard({
    required String bvid,
    required String cid,
    Duration duration = Duration.zero,
  }) async {
    final db = await _database;
    final rows = await db.query(
      'long_audio_heard',
      columns: ['start_ms', 'end_ms'],
      where: 'bvid = ? AND cid = ?',
      whereArgs: [bvid, cid],
      orderBy: 'start_ms ASC',
    );
    final ranges = rows
        .map(
          (row) => HeardRange(
            (row['start_ms'] as int?) ?? 0,
            (row['end_ms'] as int?) ?? 0,
          ),
        )
        .toList(growable: false);
    return clampHeardRanges(ranges, duration);
  }

  /// 写入若干个 30 秒桶（`start_ms` 是桶起点，同桶覆盖）。
  Future<void> saveHeardBuckets({
    required String bvid,
    required String cid,
    required Iterable<HeardRange> buckets,
  }) async {
    final rows = buckets.where((b) => b.endMs > b.startMs).toList();
    if (rows.isEmpty) return;
    final db = await _database;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final bucket in rows) {
        batch.insert('long_audio_heard', {
          'bvid': bvid,
          'cid': cid,
          'start_ms': bucket.startMs,
          'end_ms': bucket.endMs,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
  }

  /// 清空一首曲目的位置数据（「从头开始」/ 删除标记后不需要，仅调试与测试用）。
  Future<void> clearTrack({required String bvid, required String cid}) async {
    final db = await _database;
    await db.transaction((txn) async {
      for (final table in const [
        'long_audio_resume',
        'long_audio_heard',
        'long_audio_bookmark',
      ]) {
        await txn.delete(
          table,
          where: 'bvid = ? AND cid = ?',
          whereArgs: [bvid, cid],
        );
      }
    });
  }

  // ==================== 标记 ====================

  Future<List<LongAudioBookmark>> loadBookmarks({
    required String bvid,
    required String cid,
  }) async {
    final db = await _database;
    final rows = await db.query(
      'long_audio_bookmark',
      where: 'bvid = ? AND cid = ?',
      whereArgs: [bvid, cid],
      orderBy: 'at_ms ASC',
    );
    return rows.map(_bookmarkFromRow).toList(growable: false);
  }

  /// 插入一条标记并返回带 id 的完整对象。
  Future<LongAudioBookmark> addBookmark({
    required String bvid,
    required String cid,
    required Duration at,
    String note = '',
  }) async {
    final db = await _database;
    final createdAt = DateTime.now();
    final id = await db.insert('long_audio_bookmark', {
      'bvid': bvid,
      'cid': cid,
      'at_ms': at.inMilliseconds,
      'note': note.trim(),
      'created_at': createdAt.millisecondsSinceEpoch,
    });
    return LongAudioBookmark(
      id: id,
      at: at,
      note: note.trim(),
      createdAt: createdAt,
    );
  }

  Future<void> deleteBookmark(int id) async {
    final db = await _database;
    await db.delete('long_audio_bookmark', where: 'id = ?', whereArgs: [id]);
  }

  LongAudioBookmark _bookmarkFromRow(Map<String, Object?> row) {
    final createdAtMs = (row['created_at'] as int?) ?? 0;
    return LongAudioBookmark(
      id: (row['id'] as int?) ?? 0,
      at: Duration(milliseconds: (row['at_ms'] as int?) ?? 0),
      note: (row['note'] as String?) ?? '',
      createdAt: DateTime.fromMillisecondsSinceEpoch(createdAtMs),
    );
  }
}
