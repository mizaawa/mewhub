import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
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
  String? lastDestination;

  /// When set, the next PUT answers with this status instead of storing.
  int? failPut;

  static Future<_FakeDav> start() async {
    final s = _FakeDav._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    s.server.listen(s._handle);
    return s;
  }

  String get url => 'http://127.0.0.1:${server.port}/dav';

  WebDavClient get client => WebDavClient(WebDavConfig(url: url, username: 'u', password: 'p', path: 'mewhub_backups'));

  Future<void> _handle(HttpRequest req) async {
    final body = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
    final path = Uri.decodeComponent(req.uri.path);
    calls.add('${req.method} $path');
    final res = req.response;

    if (req.method == 'MKCOL') {
      res.statusCode = 405;
      await res.close();
      return;
    }
    if (req.method == 'PROPFIND') {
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
      lastDestination = req.headers.value('destination');
      final dest = Uri.parse(lastDestination!).path;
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
        res.contentLength = data.length;
        res.add(data);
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

  test('upload writes a .part object, then moves it to the final name', () async {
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
    expect(fake.lastDestination, '${fake.url}/mewhub_backups/mewhub_backup_20260102_100000.zip');
    expect(progress.first, 0);
    expect(progress.last, bytes.length);
    expect(progress, orderedEquals([...progress]..sort()));
    expect(progress.length, greaterThan(2));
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
}
