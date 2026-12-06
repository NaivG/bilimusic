import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:bilimusic/core/storage/database.dart';
import 'package:bilimusic/domain/long_audio.dart';
import 'package:bilimusic/features/player/logic/long_audio_store.dart';

/// 长音频三张表的存取契约（走真实 [AppDatabase] 与 v4 migration）：
/// - 续听位置覆盖写、可清空；
/// - 已听区间按桶写、读出来已合并；
/// - 标记自增、按时间升序、可删；
/// - `(bvid, cid)` 隔离：同一视频的不同分 P 互不串数据。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory root;
  late Directory previousCwd;
  late LongAudioStore store;

  setUpAll(() async {
    databaseFactory = databaseFactoryFfi;
    previousCwd = Directory.current;
    root = await Directory.systemTemp.createTemp('bilimusic_long_audio_');
    Directory.current = root.path;
  });

  setUp(() async {
    await AppDatabase.instance.close();
    final dbDir = Directory(
      p.join(root.path, '.dart_tool', 'sqflite_common_ffi', 'databases'),
    );
    if (dbDir.existsSync()) {
      for (final entity in dbDir.listSync()) {
        if (entity is File) await entity.delete();
      }
    }
    store = LongAudioStore();
    await store.initialize();
  });

  tearDownAll(() async {
    await AppDatabase.instance.close();
    Directory.current = previousCwd.path;
    if (root.existsSync()) await root.delete(recursive: true);
  });

  group('续听位置', () {
    test('没有记录返回 null', () async {
      expect(await store.loadResume(bvid: 'BV1', cid: '1'), isNull);
    });

    test('写入后可读回，再写覆盖', () async {
      await store.saveResume(
        bvid: 'BV1',
        cid: '1',
        position: const Duration(minutes: 12),
        duration: const Duration(hours: 2),
      );
      expect(
        await store.loadResume(bvid: 'BV1', cid: '1'),
        const Duration(minutes: 12),
      );

      await store.saveResume(
        bvid: 'BV1',
        cid: '1',
        position: const Duration(minutes: 40),
        duration: const Duration(hours: 2),
      );
      expect(
        await store.loadResume(bvid: 'BV1', cid: '1'),
        const Duration(minutes: 40),
      );
    });

    test('清空后回到 null', () async {
      await store.saveResume(
        bvid: 'BV1',
        cid: '1',
        position: const Duration(minutes: 5),
        duration: const Duration(hours: 1),
      );
      await store.clearResume(bvid: 'BV1', cid: '1');
      expect(await store.loadResume(bvid: 'BV1', cid: '1'), isNull);
    });
  });

  group('已听区间', () {
    test('按桶写入，读出来已合并相邻桶', () async {
      await store.saveHeardBuckets(
        bvid: 'BV1',
        cid: '1',
        buckets: const [HeardRange(0, 30000), HeardRange(30000, 60000)],
      );
      await store.saveHeardBuckets(
        bvid: 'BV1',
        cid: '1',
        buckets: const [HeardRange(90000, 120000)],
      );

      final heard = await store.loadHeard(bvid: 'BV1', cid: '1');
      expect(heard, [
        const HeardRange(0, 60000),
        const HeardRange(90000, 120000),
      ]);
    });

    test('同桶重复写不产生重复行', () async {
      for (var i = 0; i < 3; i++) {
        await store.saveHeardBuckets(
          bvid: 'BV1',
          cid: '1',
          buckets: const [HeardRange(0, 30000)],
        );
      }
      final heard = await store.loadHeard(bvid: 'BV1', cid: '1');
      expect(heard, [const HeardRange(0, 30000)]);
    });

    test('读取时裁到总时长内', () async {
      await store.saveHeardBuckets(
        bvid: 'BV1',
        cid: '1',
        buckets: const [HeardRange(100000, 130000)],
      );
      final heard = await store.loadHeard(
        bvid: 'BV1',
        cid: '1',
        duration: const Duration(minutes: 2),
      );
      expect(heard, [const HeardRange(100000, 120000)]);
    });

    test('清空已听区间不影响续听', () async {
      await store.saveHeardBuckets(
        bvid: 'BV1',
        cid: '1',
        buckets: const [HeardRange(0, 30000)],
      );
      await store.saveResume(
        bvid: 'BV1',
        cid: '1',
        position: const Duration(seconds: 20),
        duration: const Duration(hours: 1),
      );
      await store.clearHeard(bvid: 'BV1', cid: '1');
      expect(await store.loadHeard(bvid: 'BV1', cid: '1'), isEmpty);
      expect(
        await store.loadResume(bvid: 'BV1', cid: '1'),
        const Duration(seconds: 20),
      );
    });
  });

  group('标记', () {
    test('自增 id，读出来按时间升序', () async {
      final late = await store.addBookmark(
        bvid: 'BV1',
        cid: '1',
        at: const Duration(minutes: 30),
        note: '雷声这段',
      );
      final early = await store.addBookmark(
        bvid: 'BV1',
        cid: '1',
        at: const Duration(minutes: 10),
        note: '开头最好睡',
      );
      expect(late.id, isNot(0));
      expect(late.id, isNot(early.id));

      final list = await store.loadBookmarks(bvid: 'BV1', cid: '1');
      expect(list.map((b) => b.note), ['开头最好睡', '雷声这段']);
      expect(list.first.at, const Duration(minutes: 10));
    });

    test('备注两端空白被裁掉，可空', () async {
      final bookmark = await store.addBookmark(
        bvid: 'BV1',
        cid: '1',
        at: Duration.zero,
        note: '   ',
      );
      expect(bookmark.note, isEmpty);
      final list = await store.loadBookmarks(bvid: 'BV1', cid: '1');
      expect(list.single.note, isEmpty);
    });

    test('同一时刻允许落两条', () async {
      await store.addBookmark(
        bvid: 'BV1',
        cid: '1',
        at: const Duration(minutes: 1),
      );
      await store.addBookmark(
        bvid: 'BV1',
        cid: '1',
        at: const Duration(minutes: 1),
      );
      expect(await store.loadBookmarks(bvid: 'BV1', cid: '1'), hasLength(2));
    });

    test('按 id 删除', () async {
      final a = await store.addBookmark(
        bvid: 'BV1',
        cid: '1',
        at: const Duration(minutes: 1),
      );
      await store.addBookmark(
        bvid: 'BV1',
        cid: '1',
        at: const Duration(minutes: 2),
      );
      await store.deleteBookmark(a.id);
      final list = await store.loadBookmarks(bvid: 'BV1', cid: '1');
      expect(list, hasLength(1));
      expect(list.single.at, const Duration(minutes: 2));
    });
  });

  group('分 P 隔离与清空', () {
    test('同一 bvid 的不同 cid 互不串数据', () async {
      await store.saveResume(
        bvid: 'BV1',
        cid: '1',
        position: const Duration(minutes: 3),
        duration: const Duration(hours: 1),
      );
      await store.addBookmark(
        bvid: 'BV1',
        cid: '1',
        at: const Duration(minutes: 1),
        note: '第一讲',
      );

      expect(await store.loadResume(bvid: 'BV1', cid: '2'), isNull);
      expect(await store.loadBookmarks(bvid: 'BV1', cid: '2'), isEmpty);
    });

    test('clearTrack 一次清掉三张表里这一首', () async {
      await store.saveResume(
        bvid: 'BV1',
        cid: '1',
        position: const Duration(minutes: 3),
        duration: const Duration(hours: 1),
      );
      await store.saveHeardBuckets(
        bvid: 'BV1',
        cid: '1',
        buckets: const [HeardRange(0, 30000)],
      );
      await store.addBookmark(
        bvid: 'BV1',
        cid: '1',
        at: const Duration(minutes: 1),
      );

      await store.clearTrack(bvid: 'BV1', cid: '1');

      expect(await store.loadResume(bvid: 'BV1', cid: '1'), isNull);
      expect(await store.loadHeard(bvid: 'BV1', cid: '1'), isEmpty);
      expect(await store.loadBookmarks(bvid: 'BV1', cid: '1'), isEmpty);
    });
  });
}
