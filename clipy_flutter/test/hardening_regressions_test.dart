import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:clipy_flutter/clipboard_manager.dart';
import 'package:clipy_flutter/database/clipboard_repository.dart';
import 'package:clipy_flutter/database/notification_repository.dart';
import 'package:clipy_flutter/models.dart';
import 'package:clipy_flutter/notification_manager.dart';
import 'package:clipy_flutter/sync/protocol.dart';
import 'package:clipy_flutter/sync/socket_writer.dart';
import 'package:clipy_flutter/sync_manager.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Mock [IOSink] that throws [StateError] if `add()` or `flush()` is called
/// while another `flush()` is still in progress — reproducing Dart `Socket`'s
/// `Bad state: StreamSink is bound to a stream` crash.
class _StrictSerialIOSink implements IOSink {
  bool _flushing = false;
  final BytesBuilder written = BytesBuilder(copy: false);
  int flushCount = 0;

  @override
  Encoding encoding = utf8;

  @override
  void add(List<int> data) {
    if (_flushing) {
      throw StateError('StreamSink is bound: add() during flush()');
    }
    written.add(data);
  }

  @override
  Future<void> flush() async {
    if (_flushing) {
      throw StateError('StreamSink is bound: concurrent flush()');
    }
    _flushing = true;
    flushCount++;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    } finally {
      _flushing = false;
    }
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) async {}
  @override
  void addError(Object error, [StackTrace? stackTrace]) {}
  @override
  Future<void> close() async {}
  @override
  Future<void> get done => Future<void>.value();
  @override
  void write(Object? object) {}
  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) {}
  @override
  void writeCharCode(int charCode) {}
  @override
  void writeln([Object? object = '']) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SyncSocketWriter', () {
    test(
      'serializes overlapping enqueue/writeAndFlush/flush in FIFO order',
      () async {
        final sink = _StrictSerialIOSink();
        Object? writeErr;
        final writer = SyncSocketWriter(
          sink,
          flushBatchBytes: 32,
          onWriteError: (e) => writeErr = e,
        );

        final expected = BytesBuilder(copy: false);
        final futures = <Future<void>>[];
        for (var i = 0; i < 40; i++) {
          final chunk = utf8.encode('msg-${i.toString().padLeft(3, '0')}|');
          expected.add(chunk);
          if (i % 3 == 0) {
            futures.add(writer.writeAndFlush(chunk));
          } else {
            writer.enqueue(chunk);
            if (i % 5 == 0) futures.add(writer.flush());
          }
        }
        futures.add(writer.flush());

        await Future.wait(futures);
        expect(writeErr, isNull);
        expect(sink.written.toBytes(), expected.toBytes());
        expect(sink.flushCount, greaterThan(1));
      },
    );

    test(
      'rejects writes past maxQueuedBytes and signals onWriteError',
      () async {
        final sink = _StrictSerialIOSink();
        Object? writerErr;
        Object? itemErr;
        final writer = SyncSocketWriter(
          sink,
          maxQueuedBytes: 64,
          onWriteError: (e) => writerErr = e,
        );
        writer.enqueue(Uint8List(32));
        writer.enqueue(Uint8List(64), onError: (e) => itemErr = e);
        expect(writer.isClosed, isTrue);
        expect(writerErr, isA<StateError>());
        expect(itemErr, isA<StateError>());
        await expectLater(writer.writeAndFlush([1, 2, 3]), throwsStateError);
      },
    );

    test('handles full-duplex loopback burst without data loss', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final received = BytesBuilder(copy: false);
      final done = Completer<void>();
      const totalChunks = 64;
      const chunkSize = 4096;
      final sub = server.listen((peer) {
        peer.listen(
          (data) {
            received.add(data);
            if (received.length >= totalChunks * chunkSize &&
                !done.isCompleted) {
              done.complete();
            }
          },
          onDone: () {
            if (!done.isCompleted) done.complete();
          },
        );
      });
      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      final writer = SyncSocketWriter(client);
      try {
        final expected = BytesBuilder(copy: false);
        final waits = <Future<void>>[];
        for (var i = 0; i < totalChunks; i++) {
          final payload = Uint8List.fromList(
            List<int>.generate(chunkSize, (j) => (i + j) & 0xff),
          );
          expected.add(payload);
          if (i % 8 == 0) {
            waits.add(writer.writeAndFlush(payload));
          } else {
            writer.enqueue(payload);
          }
        }
        waits.add(writer.flush());
        await Future.wait(waits);
        await done.future.timeout(const Duration(seconds: 5));
        expect(received.toBytes(), expected.toBytes());
      } finally {
        writer.close();
        client.destroy();
        await sub.cancel();
        await server.close();
      }
    });
  });

  group('SyncFrameBuffer', () {
    test('extracts split and coalesced frames and enforces handshake cap', () {
      final f1 = syncEncodeFrame(
        SyncEnvelope.make(type: SyncType.ping, peerId: 'peer-a'),
      )!;
      final f2 = syncEncodeFrame(
        SyncEnvelope.make(type: SyncType.pong, peerId: 'peer-b'),
      )!;
      final buf = SyncFrameBuffer();
      final combined = Uint8List.fromList([...f1, ...f2]);
      final out = <Uint8List>[];
      for (final byte in combined) {
        buf.add([byte]);
        final res = buf.tryTakeFrame();
        expect(res.invalidLength, isFalse);
        if (res.frame != null) out.add(res.frame!);
      }
      expect(out.length, 2);
      expect(syncDecodeEnvelope(out[0])!.type, SyncType.ping);
      expect(syncDecodeEnvelope(out[1])!.type, SyncType.pong);
      expect(buf.isEmpty, isTrue);

      // Oversized handshake frame (>64 KiB) is rejected immediately.
      final header = ByteData(4)
        ..setUint32(0, syncMaxHandshakeFrameLength + 1, Endian.big);
      buf.add(header.buffer.asUint8List());
      final bad = buf.tryTakeFrame(maxFrameLength: syncMaxHandshakeFrameLength);
      expect(bad.invalidLength, isTrue);
      expect(buf.isEmpty, isTrue);
    });
  });

  group('syncSanitizeFileName', () {
    test(
      'neutralizes traversal, control chars, hidden files, and Windows reserved names',
      () {
        final traversal = syncSanitizeFileName('../../etc/passwd');
        expect(traversal, '_.._etc_passwd');
        expect(traversal.contains('/'), isFalse);
        expect(traversal.contains('\\'), isFalse);
        expect(traversal.startsWith('.'), isFalse);
        expect(syncSanitizeFileName('..hidden.txt'), 'hidden.txt');
        expect(syncSanitizeFileName('CON'), '_CON');
        expect(syncSanitizeFileName('nul.txt'), '_nul.txt');
        expect(syncSanitizeFileName('com9.log'), '_com9.log');
        expect(syncSanitizeFileName('bad:name*?.txt . '), 'bad_name__.txt');
        expect(syncSanitizeFileName('a\u0000b\nc.pdf'), 'abc.pdf');
        expect(syncSanitizeFileName('...'), 'file');
        final longName = '${'a' * 250}.tar.gz';
        final sanitized = syncSanitizeFileName(longName);
        expect(sanitized.length, lessThanOrEqualTo(200));
        expect(sanitized.endsWith('.gz'), isTrue);
      },
    );
  });

  group('ClipboardManager hardening', () {
    test(
      'computeTextHash normalizes whitespace and line endings identically',
      () {
        final a = ClipboardManager.computeTextHash('  hello\r\nworld\r  ');
        final b = ClipboardManager.computeTextHash('hello\nworld');
        expect(a, b);
      },
    );

    test(
      'copySensitiveText suppresses subsequent forced clipboard capture',
      () async {
        String? copiedText;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                copiedText = (call.arguments as Map)['text'] as String?;
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
        });

        var historyChangedCalls = 0;
        final prevCallback = ClipboardManager.instance.onHistoryChanged;
        ClipboardManager.instance.onHistoryChanged = () =>
            historyChangedCalls++;
        addTearDown(
          () => ClipboardManager.instance.onHistoryChanged = prevCallback,
        );

        const secret = 'common-relay://invite?secret=top-secret-password-123';
        await ClipboardManager.instance.copySensitiveText(secret);
        expect(copiedText, secret);

        // Even a forced callback (as emitted by Windows/native clipboard hooks)
        // must NOT persist or broadcast the sensitive text.
        await ClipboardManager.instance.processClipboardTextForTesting(
          '$secret\r\n',
          recordHistory: true,
          sourceApp: 'Test',
          force: true,
        );
        expect(historyChangedCalls, 0);
      },
    );
  });

  group('Database hardening', () {
    late Database db;
    late ClipboardRepository clipRepo;
    late NotificationRepository notifRepo;

    setUp(() async {
      sqfliteFfiInit();
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('''CREATE TABLE clipboard_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT, content_hash TEXT UNIQUE,
        item_type TEXT NOT NULL, item_value TEXT NOT NULL,
        source_app TEXT, created_at INTEGER NOT NULL)''');
      await db.execute('''CREATE TABLE notifications (
        id TEXT PRIMARY KEY, notification_key TEXT,
        package_name TEXT NOT NULL, app_name TEXT NOT NULL,
        title TEXT NOT NULL, subtitle TEXT, body TEXT NOT NULL,
        post_time INTEGER NOT NULL, group_key TEXT,
        is_clearable INTEGER NOT NULL DEFAULT 1,
        is_archived INTEGER NOT NULL DEFAULT 0,
        sync_state INTEGER NOT NULL DEFAULT 0,
        extras_json TEXT NOT NULL DEFAULT '{}',
        synced_at INTEGER)''');
      clipRepo = ClipboardRepository.forDatabase(db);
      notifRepo = NotificationRepository.forDatabase(db);
    });

    tearDown(() => db.close());

    test(
      'insertBatch encodes fileURLs as JSON and existingHashes chunks >1000',
      () async {
        const files = ['/tmp/one.txt', '/tmp/two.png'];
        final inserted = await clipRepo.insertBatch([
          HistoryEntry(
            item: HistoryItem(type: 'fileURLs', value: files),
            date: DateTime(2026),
            contentHash: 'batch-files',
          ),
        ]);
        expect(inserted, 1);
        final latest = await clipRepo.latestEntry();
        expect(latest, isNotNull);
        expect(latest!.item.type, 'fileURLs');
        expect(latest.item.value, files);

        final manyHashes = [
          'batch-files',
          for (var i = 0; i < 1200; i++) 'missing-$i',
        ];
        final found = await clipRepo.existingHashes(manyHashes);
        expect(found, {'batch-files'});
      },
    );

    test(
      'NotificationRepository survives malformed extras_json without throwing',
      () async {
        await db.insert('notifications', {
          'id': 'bad-row',
          'package_name': 'com.example.app',
          'app_name': 'Example',
          'title': 'Title',
          'body': 'Body',
          'post_time': 1000,
          'extras_json': '{not-valid-json',
        });
        final page = await notifRepo.fetchPage(offset: 0, limit: 10);
        expect(page.single.id, 'bad-row');
        expect(page.single.extras, isEmpty);
      },
    );
  });

  group('NotificationManager whitelist semantics', () {
    test(
      'removing the last explicit package means none, not all apps',
      () async {
        SharedPreferences.setMockInitialValues({
          'notificationCollectAll': false,
          'notificationCollectedPackages': ['com.only.app'],
          'notificationSyncAll': false,
          'notificationSyncedPackages': ['com.only.app'],
        });
        final manager = NotificationManager.instance;
        manager.collectAll = false;
        manager.collectedPackages = ['com.only.app'];
        manager.syncAll = false;
        manager.syncedPackages = ['com.only.app'];

        expect(manager.isPackageCollected('com.only.app'), isTrue);
        expect(manager.isPackageCollected('com.other.app'), isFalse);

        await manager.setPackageCollected('com.only.app', false);
        expect(manager.collectAll, isFalse);
        expect(manager.collectedPackages, isEmpty);
        expect(manager.isPackageCollected('com.only.app'), isFalse);
        expect(manager.isPackageCollected('com.other.app'), isFalse);

        expect(manager.syncAll, isFalse);
        expect(manager.syncedPackages, isEmpty);
        expect(manager.isPackageSynced('com.other.app'), isFalse);

        await manager.collectAllPackages();
        expect(manager.collectAll, isTrue);
        expect(manager.isPackageCollected('com.other.app'), isTrue);
      },
    );
  });

  group('HistoryItem.title', () {
    test('handles empty or untyped fileURLs lists safely', () {
      expect(
        HistoryItem(type: 'fileURLs', value: const <dynamic>[]).title,
        '[0 Files]',
      );
      expect(
        HistoryItem(
          type: 'fileURLs',
          value: <dynamic>['/a/b.txt', '/c/d.txt'],
        ).title,
        '[2 Files] b.txt',
      );
    });
  });
}
