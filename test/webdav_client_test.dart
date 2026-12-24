import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mewhub/core/net.dart';
import 'package:mewhub/data/backup.dart';
import 'package:mewhub/data/models_misc.dart';

class _LoopbackHttpOverrides extends HttpOverrides {}

/// A tiny in-process WebDAV folder: enough of PROPFIND / PUT / MOVE / DELETE
/// / MKCOL to exercise the client without a real server.
class _FakeDav {
  _FakeDav._(this.server);
  final HttpServer server;
  final files = <String, List<int>>{};
  final calls = <String>[];

  /// Names whose href is written verbatim, to imitate servers that return
  /// malformed or unencoded hrefs.
  final rawHrefs = <String>{};
  final moveDestinations = <String>[];
  int? rejectPathMoveWith;
  int? rejectAbsoluteMoveWith;

  /// When set, the next PUT answers with this status instead of storing.
  int? failPut;

  /// When set, PROPFIND returns this status (e.g. 401 for auth testing).
  int? failPropfind;

  /// When set, PROPFIND on the `/dav/` root returns this status (e.g. 404/405).
  int? failRootPropfind;

  /// Recorded headers from the latest PUT request.
  String? lastPutContentLength;
  String? lastPutTransferEncoding;

  /// Optional pacing controls for testing streamed uploads & downloads.
  Duration putReadChunkDelay = Duration.zero;
  Duration getWriteChunkDelay = Duration.zero;
  int getChunkSize = 0;
  bool omitGetContentLength = false;

  static Future<_FakeDav> start() async {
    final s = _FakeDav._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    s.server.listen(s._handle);
    return s;
  }

  String get url => 'http://127.0.0.1:${server.port}/dav';

  WebDavClient get client => WebDavClient(WebDavConfig(url: url, username: 'u', password: 'p', path: 'mewhub_backups'));

  Future<void> _handle(HttpRequest req) async {
    final body = <int>[];
    if (req.method == 'PUT') {
      lastPutContentLength = req.headers.value(HttpHeaders.contentLengthHeader);
      lastPutTransferEncoding = req.headers.value(HttpHeaders.transferEncodingHeader);
    }
    try {
      await for (final chunk in req) {
        body.addAll(chunk);
        if (req.method == 'PUT' && putReadChunkDelay > Duration.zero) {
          await Future<void>.delayed(putReadChunkDelay);
        }
      }
    } catch (_) {
      // Aborted client requests may close the socket mid-stream.
      return;
    }
    final path = Uri.decodeComponent(req.uri.path);
    calls.add('${req.method} $path');
    final res = req.response;

    if (req.method == 'MKCOL') {
      res.statusCode = 405;
      await res.close();
      return;
    }
    if (req.method == 'PROPFIND') {
      if (failPropfind != null) {
        res.statusCode = failPropfind!;
        await res.close();
        return;
      }
      if (path == '/dav/') {
        if (failRootPropfind != null) {
          res.statusCode = failRootPropfind!;
          await res.close();
          return;
        }
        res.statusCode = 207;
        res.headers.contentType = ContentType('application', 'xml', charset: 'utf-8');
        res.write(
          '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/</d:href></d:response></d:multistatus>',
        );
        await res.close();
        return;
      }
      if (!path.startsWith('/dav/')) {
        res.statusCode = 404;
        await res.close();
        return;
      }
      res.statusCode = files.isEmpty ? 404 : 207;
      res.headers.contentType = ContentType('application', 'xml', charset: 'utf-8');
      res.write('<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">');
      res.write('<d:response><d:href>/dav/mewhub_backups/</d:href></d:response>');
      for (final entry in files.entries) {
        final name = entry.key.split('/').last;
        final href = '/dav/mewhub_backups/${rawHrefs.contains(name) ? name : Uri.encodeComponent(name)}';
        final stamp = name.contains('20260101') ? 'Wed, 01 Jan 2026 10:00:00 GMT' : 'Thu, 02 Jan 2026 10:00:00 GMT';
        res.write(
          '<d:response><d:href>$href</d:href><d:propstat><d:prop>'
          '<d:getcontentlength>${entry.value.length}</d:getcontentlength>'
          '<d:getlastmodified>$stamp</d:getlastmodified>'
          '</d:prop></d:propstat></d:response>',
        );
      }
      res.write('</d:multistatus>');
      await res.close();
      return;
    }
    if (req.method == 'PUT') {
      if (failPut != null) {
        res.statusCode = failPut!;
        await res.close();
        return;
      }
      files[path] = body;
      res.statusCode = 201;
      await res.close();
      return;
    }
    if (req.method == 'MOVE') {
      final destination = req.headers.value('destination')!;
      moveDestinations.add(destination);
      final uri = Uri.parse(destination);
      final rejection = uri.hasAuthority ? rejectAbsoluteMoveWith : rejectPathMoveWith;
      if (rejection != null) {
        res.statusCode = rejection;
        await res.close();
        return;
      }
      final dest = uri.path;
      final moved = files.remove(path);
      if (moved == null) {
        res.statusCode = 404;
      } else {
        files[Uri.decodeComponent(dest)] = moved;
        res.statusCode = 201;
      }
      await res.close();
      return;
    }
    if (req.method == 'GET') {
      final data = files[path];
      if (data == null) {
        res.statusCode = 404;
      } else {
        res.statusCode = 200;
        if (omitGetContentLength) {
          res.headers.chunkedTransferEncoding = true;
        } else {
          res.contentLength = data.length;
        }
        if (getChunkSize > 0) {
          for (var offset = 0; offset < data.length; offset += getChunkSize) {
            final end = math.min(offset + getChunkSize, data.length);
            res.add(data.sublist(offset, end));
            await res.flush();
            if (getWriteChunkDelay > Duration.zero) {
              await Future<void>.delayed(getWriteChunkDelay);
            }
          }
        } else {
          res.add(data);
        }
      }
      await res.close();
      return;
    }
    if (req.method == 'DELETE') {
      files.remove(path);
      res.statusCode = 204;
      await res.close();
      return;
    }
    res.statusCode = 405;
    await res.close();
  }

  Future<void> close() => server.close(force: true);
}

Future<T> _real<T>(Future<T> Function() body) => HttpOverrides.runWithHttpOverrides(() async {
  Net.reconfigure();
  try {
    return await body();
  } finally {
    Net.reconfigure();
  }
}, _LoopbackHttpOverrides());

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _FakeDav fake;

  setUp(() async {
    HttpOverrides.global = null;
    fake = await _FakeDav.start();
  });
  tearDown(() => fake.close());

  test('a folder that does not exist yet lists as empty', () async {
    await _real(() async {
      expect(await fake.client.list(), isEmpty);
    });
  });

  test('listing parses hrefs, sizes and times and sorts newest first', () async {
    fake.files['/dav/mewhub_backups/mewhub_backup_20260101_1000.zip'] = [1, 2];
    fake.files['/dav/mewhub_backups/mewhub_backup_20260102_1000.zip'] = [3];
    // A file with a space encodes fine; the broken `%` row must not hide the rest.
    fake.files['/dav/mewhub_backups/my backup.zip'] = [4];
    fake.calls.clear();

    await _real(() async {
      final items = await fake.client.list();
      expect(items.map((e) => e.name), [
        'mewhub_backup_20260102_1000.zip',
        'my backup.zip',
        'mewhub_backup_20260101_1000.zip',
      ]);
      expect(items.first.size, 1);
      expect(items.first.modified, DateTime.utc(2026, 1, 2, 10));
    });
    expect(fake.calls, contains('PROPFIND /dav/mewhub_backups/'));
  });

  test('a null byte in an href does not abort the whole listing', () async {
    // Uri.decodeComponent throws on this row; the other rows must survive.
    fake.files['/dav/mewhub_backups/bad%.zip'] = [1];
    fake.rawHrefs.add('bad%.zip');
    fake.files['/dav/mewhub_backups/good.zip'] = [2];
    await _real(() async {
      final names = (await fake.client.list()).map((e) => e.name);
      expect(names, containsAll(['good.zip', 'bad%.zip']));
    });
  });

  test('a reverse proxy can finalize a staged upload without resolving its public host', () async {
    fake.rejectAbsoluteMoveWith = HttpStatus.badGateway;
    final bytes = Uint8List.fromList(List<int>.generate(200000, (i) => i % 256));
    final progress = <int>[];
    await _real(() async {
      await fake.client.upload(
        'mewhub_backup_20260102_100000.zip',
        bytes,
        onProgress: (sent, total) {
          expect(total, bytes.length);
          progress.add(sent);
        },
      );
    });

    expect(fake.calls.first, 'MKCOL /dav/mewhub_backups/');
    expect(fake.calls, contains('PUT /dav/mewhub_backups/mewhub_backup_20260102_100000.zip.part'));
    expect(fake.calls, contains('MOVE /dav/mewhub_backups/mewhub_backup_20260102_100000.zip.part'));
    // The final name only appears once the body was moved there.
    expect(fake.files['/dav/mewhub_backups/mewhub_backup_20260102_100000.zip'], bytes);
    expect(fake.files.keys.where((k) => k.endsWith('.part')), isEmpty);
    expect(fake.moveDestinations, ['/dav/mewhub_backups/mewhub_backup_20260102_100000.zip']);
    expect(fake.lastPutContentLength, '${bytes.length}');
    expect(fake.lastPutTransferEncoding, isNull);
    expect(progress.first, 0);
    expect(progress.last, bytes.length);
    expect(progress, orderedEquals([...progress]..sort()));
    expect(progress.length, greaterThan(2));
  });

  test(
    'structured upload progress preserves Content-Length and emits preparing -> uploading -> finalizing -> completed',
    () async {
      final bytes = Uint8List.fromList(List<int>.generate(220000, (i) => i % 251));
      final events = <BackupTransferProgress>[];
      await _real(() async {
        await fake.client.upload(
          'mewhub_backup_20260201_120000.zip',
          bytes,
          progressInterval: Duration.zero,
          chunkSize: 32 * 1024,
          onTransferProgress: events.add,
        );
      });

      expect(fake.lastPutContentLength, '${bytes.length}');
      expect(fake.lastPutTransferEncoding, isNull);
      expect(events.first.phase, BackupTransferPhase.preparing);
      expect(events.last.phase, BackupTransferPhase.completed);
      expect(events.last.transferredBytes, bytes.length);
      expect(events.last.totalBytes, bytes.length);
      expect(events.last.effectiveFraction, 1.0);

      final uploadEvents = events.where((e) => e.phase == BackupTransferPhase.uploading).toList();
      expect(uploadEvents.length, greaterThan(3));
      expect(uploadEvents.first.transferredBytes, 0);
      expect(uploadEvents.last.transferredBytes, bytes.length);
      final sentSeries = uploadEvents.map((e) => e.transferredBytes).toList();
      expect(sentSeries, orderedEquals([...sentSeries]..sort()));

      final finalizingIndex = events.indexWhere((e) => e.phase == BackupTransferPhase.finalizing);
      final lastUploadIndex = events.lastIndexWhere((e) => e.phase == BackupTransferPhase.uploading);
      final completedIndex = events.indexWhere((e) => e.phase == BackupTransferPhase.completed);
      expect(finalizingIndex, greaterThan(lastUploadIndex));
      expect(completedIndex, greaterThan(finalizingIndex));
      expect(events[finalizingIndex].effectiveFraction, isNull);
    },
  );

  for (final status in [HttpStatus.badRequest, HttpStatus.badGateway]) {
    test('a server rejecting a path with $status retries MOVE, not PUT, using an absolute URI', () async {
      fake.rejectPathMoveWith = status;
      const name = '备份 copy.zip';
      final bytes = Uint8List.fromList([4, 2]);
      await _real(() => fake.client.upload(name, bytes));
      final encodedPath = '/dav/mewhub_backups/${Uri.encodeComponent(name)}';
      expect(fake.moveDestinations, [encodedPath, '${Uri.parse(fake.url).origin}$encodedPath']);
      expect(fake.calls.where((c) => c.startsWith('PUT ')), hasLength(1));
      expect(fake.files, {'/dav/mewhub_backups/$name': bytes});
    });
  }

  test('a permission error is not retried and cleanup preserves an existing archive', () async {
    fake.rejectPathMoveWith = HttpStatus.forbidden;
    const path = '/dav/mewhub_backups/existing.zip';
    fake.files[path] = [42];
    await _real(() async {
      await expectLater(
        fake.client.upload('existing.zip', Uint8List.fromList([1])),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', HttpStatus.forbidden)),
      );
    });
    expect(fake.moveDestinations, [path]);
    expect(fake.calls.last, 'DELETE $path.part');
    expect(fake.files, {
      path: [42],
    });
  });

  test('a failed fallback still reports failure and removes only the staged file', () async {
    fake.rejectPathMoveWith = HttpStatus.badRequest;
    fake.rejectAbsoluteMoveWith = HttpStatus.insufficientStorage;
    final events = <BackupTransferProgress>[];
    await _real(() async {
      await expectLater(
        fake.client.upload('new.zip', Uint8List.fromList([1]), onTransferProgress: events.add),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', HttpStatus.insufficientStorage)),
      );
    });
    expect(fake.moveDestinations, hasLength(2));
    expect(fake.calls.last, 'DELETE /dav/mewhub_backups/new.zip.part');
    expect(fake.files, isEmpty);
    expect(events.last.phase, BackupTransferPhase.failed);
  });

  test('a rejected upload leaves no archive and removes the temp object', () async {
    fake.failPut = 507;
    await _real(() async {
      await expectLater(
        fake.client.upload('mewhub_backup_20260102_100000.zip', Uint8List.fromList([1, 2, 3])),
        throwsA(isA<ApiException>()),
      );
    });
    expect(fake.calls, contains('DELETE /dav/mewhub_backups/mewhub_backup_20260102_100000.zip.part'));
    expect(fake.files, isEmpty);
  });

  test('cancelling an upload aborts the request and removes the staged temp file', () async {
    fake.putReadChunkDelay = const Duration(milliseconds: 20);
    final bytes = Uint8List.fromList(List<int>.generate(512 * 1024, (i) => i % 256));
    final cancel = CancelToken();
    await _real(() async {
      unawaited(Future<void>.delayed(const Duration(milliseconds: 25), cancel.cancel));
      await expectLater(
        fake.client.upload('cancelled.zip', bytes, cancel: cancel, chunkSize: 16 * 1024),
        throwsA(isA<http.RequestAbortedException>()),
      );
    });
    expect(fake.files.containsKey('/dav/mewhub_backups/cancelled.zip'), isFalse);
    expect(fake.calls, contains('DELETE /dav/mewhub_backups/cancelled.zip.part'));
  });

  test('download streams the bytes and reports the content length', () async {
    fake.files['/dav/mewhub_backups/a.zip'] = List<int>.generate(70000, (i) => i % 251);
    final seen = <int>[];
    final bytes = await _real(
      () => fake.client.download('/dav/mewhub_backups/a.zip', onProgress: (r, _) => seen.add(r)),
    );
    expect(bytes.length, 70000);
    expect(seen.first, 0);
    expect(seen.last, 70000);
  });

  test('structured download streams chunks with Content-Length and smoothed transfer speed', () async {
    final payload = List<int>.generate(120000, (i) => i % 241);
    fake.files['/dav/mewhub_backups/streamed.zip'] = payload;
    fake.getChunkSize = 20000;
    fake.getWriteChunkDelay = const Duration(milliseconds: 15);
    final events = <BackupTransferProgress>[];

    final bytes = await _real(
      () => fake.client.download(
        '/dav/mewhub_backups/streamed.zip',
        fileName: 'streamed.zip',
        progressInterval: Duration.zero,
        onTransferProgress: events.add,
      ),
    );

    expect(bytes, payload);
    expect(events.first.phase, BackupTransferPhase.preparing);
    expect(events.last.phase, BackupTransferPhase.completed);
    expect(events.last.transferredBytes, payload.length);
    expect(events.last.totalBytes, payload.length);

    final downloading = events.where((e) => e.phase == BackupTransferPhase.downloading).toList();
    expect(downloading.length, greaterThan(3));
    expect(downloading.first.transferredBytes, 0);
    expect(downloading.last.transferredBytes, payload.length);
    final receivedSeries = downloading.map((e) => e.transferredBytes).toList();
    expect(receivedSeries, orderedEquals([...receivedSeries]..sort()));
    expect(downloading.any((e) => (e.bytesPerSecond ?? 0) > 0), isTrue);
  });

  test('download without Content-Length falls back to expectedSize or indeterminate mode', () async {
    final payload = List<int>.generate(90000, (i) => i % 239);
    fake.files['/dav/mewhub_backups/chunked.zip'] = payload;
    fake.omitGetContentLength = true;
    fake.getChunkSize = 25000;
    fake.getWriteChunkDelay = const Duration(milliseconds: 10);

    final withFallback = <BackupTransferProgress>[];
    final bytesWithFallback = await _real(
      () => fake.client.download(
        '/dav/mewhub_backups/chunked.zip',
        expectedSize: payload.length,
        progressInterval: Duration.zero,
        onTransferProgress: withFallback.add,
      ),
    );
    expect(bytesWithFallback, payload);
    final fallbackDownloading = withFallback.where((e) => e.phase == BackupTransferPhase.downloading).toList();
    expect(fallbackDownloading.every((e) => e.totalBytes == payload.length), isTrue);
    expect(fallbackDownloading.first.effectiveFraction, 0.0);
    expect(fallbackDownloading.last.effectiveFraction, 1.0);

    final withoutFallback = <BackupTransferProgress>[];
    final bytesWithoutFallback = await _real(
      () => fake.client.download(
        '/dav/mewhub_backups/chunked.zip',
        progressInterval: Duration.zero,
        onTransferProgress: withoutFallback.add,
      ),
    );
    expect(bytesWithoutFallback, payload);
    final indeterminateDownloads = withoutFallback
        .where((e) => e.phase == BackupTransferPhase.downloading && e.transferredBytes < payload.length)
        .toList();
    expect(indeterminateDownloads, isNotEmpty);
    expect(indeterminateDownloads.every((e) => e.totalBytes == null && e.effectiveFraction == null), isTrue);
    expect(withoutFallback.last.phase, BackupTransferPhase.completed);
    expect(withoutFallback.last.transferredBytes, payload.length);
    expect(withoutFallback.last.effectiveFraction, 1.0);
  });

  test('testConnection accepts reachable endpoints and rejects non-WebDAV or unauthorized URLs', () async {
    await _real(() async {
      // Missing subfolder (404 on subfolder, 207 on /dav/ root) passes.
      await fake.client.testConnection();
      // Existing folder (207) passes.
      fake.files['/dav/mewhub_backups/ok.zip'] = [1];
      await fake.client.testConnection();

      // Bogus / non-WebDAV base URL returning 404 or 405 must fail (no false positives).
      fake.files.clear();
      for (final status in [HttpStatus.notFound, HttpStatus.methodNotAllowed]) {
        fake.failRootPropfind = status;
        await expectLater(
          fake.client.testConnection(),
          throwsA(isA<ApiException>().having((e) => e.status, 'status', status)),
        );
      }
      fake.failRootPropfind = null;

      final bogusClient = WebDavClient(
        WebDavConfig(url: 'http://127.0.0.1:${fake.server.port}/nope', username: 'u', password: 'p'),
      );
      await expectLater(
        bogusClient.testConnection(),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', HttpStatus.notFound)),
      );

      // Unauthorized (401) throws ApiException.
      fake.failPropfind = HttpStatus.unauthorized;
      await expectLater(
        fake.client.testConnection(),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', HttpStatus.unauthorized)),
      );
    });
  });

  group('BackupTransferTracker', () {
    test('throttles intermediate updates while always emitting phase transitions and completion', () {
      var now = DateTime(2026, 12, 24, 12, 0, 0);
      final emitted = <BackupTransferProgress>[];
      final tracker = BackupTransferTracker(
        onProgress: emitted.add,
        minInterval: const Duration(milliseconds: 70),
        clock: () => now,
      );

      tracker.emit(phase: BackupTransferPhase.uploading, transferredBytes: 0, totalBytes: 1000, measureSpeed: true);
      for (var i = 1; i <= 9; i++) {
        now = now.add(const Duration(milliseconds: 20));
        tracker.emit(
          phase: BackupTransferPhase.uploading,
          transferredBytes: i * 100,
          totalBytes: 1000,
          measureSpeed: true,
        );
      }
      // Final byte count always emits immediately even within throttle window.
      now = now.add(const Duration(milliseconds: 10));
      tracker.emit(phase: BackupTransferPhase.uploading, transferredBytes: 1000, totalBytes: 1000, measureSpeed: true);
      tracker.emit(
        phase: BackupTransferPhase.finalizing,
        transferredBytes: 1000,
        totalBytes: 1000,
        indeterminate: true,
      );

      // Expected: 0ms (0B), 80ms (400B), 160ms (800B), 190ms (1000B completion), 190ms (finalizing).
      expect(emitted.map((e) => (e.phase, e.transferredBytes)).toList(), [
        (BackupTransferPhase.uploading, 0),
        (BackupTransferPhase.uploading, 400),
        (BackupTransferPhase.uploading, 800),
        (BackupTransferPhase.uploading, 1000),
        (BackupTransferPhase.finalizing, 1000),
      ]);
      expect(emitted[1].bytesPerSecond, closeTo(5000, 10));
      expect(emitted[2].bytesPerSecond, closeTo(5000, 10));
      expect(emitted.last.effectiveFraction, isNull);
    });

    test('formatTransferSpeed handles zero, invalid and human-readable rates', () {
      expect(formatTransferSpeed(0), '');
      expect(formatTransferSpeed(-5), '');
      expect(formatTransferSpeed(double.nan), '');
      expect(formatTransferSpeed(double.infinity), '');
      expect(formatTransferSpeed(512), '512 B/s');
      expect(formatTransferSpeed(3355443), '3.2 MB/s');
    });
  });
}
