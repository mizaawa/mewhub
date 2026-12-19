import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../core/net.dart';
import '../core/paths.dart';
import '../core/util.dart';
import 'conversation.dart';
import 'database.dart';
import 'models_misc.dart';
import 'settings.dart';

/// ZIP backup: settings.json + conversations.jsonl + memories.json +
/// favorites.json + usage.json + app_launches.json + files/ avatars/ backgrounds/.
class BackupService {
  BackupService(this.db);
  final AppDatabase db;

  static const formatVersion = 1;

  Future<Uint8List> build(AppSettings settings, {bool includeSecrets = true, bool includeFiles = true}) async {
    final archive = Archive();
    void addText(String name, String text) => archive.add(ArchiveFile.bytes(name, utf8.encode(text)));
    addText(
      'manifest.json',
      jsonEncode({
        'app': 'MewHub',
        'format': formatVersion,
        'createdAt': DateTime.now().toIso8601String(),
        'secrets': includeSecrets,
      }),
    );
    addText('settings.json', jsonEncode(settings.toJson(withSecrets: includeSecrets)));
    final conv = StringBuffer();
    await for (final c in db.allConversations()) {
      conv.writeln(jsonEncode(c.toJson()));
    }
    addText('conversations.jsonl', conv.toString());
    final mem = await db.allMemories();
    addText(
      'memories.json',
      jsonEncode([
        for (final m in mem)
          {
            'id': m.id,
            'assistantId': m.assistantId,
            'content': m.content,
            'createdAt': m.createdAt.millisecondsSinceEpoch,
            'updatedAt': m.updatedAt.millisecondsSinceEpoch,
          },
      ]),
    );
    addText('usage.json', jsonEncode(await db.rawUsage()));
    addText('app_launches.json', jsonEncode(await db.rawAppLaunches()));
    addText(
      'favorites.json',
      jsonEncode([
        for (final favorite in await db.favorites())
          {
            'id': favorite.id,
            'conversationId': favorite.conversationId,
            'messageId': favorite.messageId,
            'snapshot': favorite.snapshot,
            'createdAt': favorite.createdAt.millisecondsSinceEpoch,
          },
      ]),
    );
    if (includeFiles) {
      for (final dir in [AppPaths.files, AppPaths.avatars, AppPaths.backgrounds]) {
        if (!await dir.exists()) continue;
        await for (final e in dir.list(recursive: true)) {
          if (e is! File) continue;
          final rel = p.relative(e.path, from: AppPaths.support.path).replaceAll(r'\', '/');
          archive.add(ArchiveFile.bytes(rel, await e.readAsBytes()));
        }
      }
    }
    return ZipEncoder().encodeBytes(archive);
  }

  static String fileName() {
    final n = DateTime.now();
    // Seconds keep two backups taken in the same minute from overwriting each
    // other, locally and on the server.
    final stamp =
        '${n.year}${twoDigits(n.month)}${twoDigits(n.day)}_'
        '${twoDigits(n.hour)}${twoDigits(n.minute)}${twoDigits(n.second)}';
    return 'mewhub_backup_$stamp.zip';
  }

  /// Restores a backup. Conversations are merged by id; settings are replaced
  /// (API keys kept from the current install when the backup has none).
  Future<AppSettings> restore(Uint8List bytes, AppSettings current) async {
    final archive = ZipDecoder().decodeBytes(bytes);
    String? text(String name) {
      final f = archive.findFile(name);
      return f == null ? null : utf8.decode(f.content);
    }

    final manifest = asMap(tryJsonDecode(text('manifest.json') ?? '{}'));
    if (manifest['app'] != 'MewHub') throw const FormatException('Not a MewHub backup');
    final settingsJson = text('settings.json');
    var settings = current;
    if (settingsJson != null) {
      settings = AppSettings.fromJson(asMap(jsonDecode(settingsJson)));
      if (manifest['secrets'] != true) settings = preserveLocalSecrets(settings, current);
    }
    final conv = text('conversations.jsonl') ?? '';
    for (final line in const LineSplitter().convert(conv)) {
      if (line.trim().isEmpty) continue;
      await db.restoreConversation(Conversation.fromJson(asMap(jsonDecode(line))));
    }
    for (final m in asList(tryJsonDecode(text('memories.json') ?? '[]'))) {
      final mm = asMap(m);
      await db.saveMemory(
        MemoryItem(
          id: asStrOrNull(mm['id']),
          assistantId: asStrOrNull(mm['assistantId']),
          content: asStr(mm['content']),
          createdAt: dateFromMs(mm['createdAt']),
          updatedAt: dateFromMs(mm['updatedAt']),
        ),
      );
    }
    for (final favorite in asList(tryJsonDecode(text('favorites.json') ?? '[]'))) {
      final data = asMap(favorite);
      await db.addFavorite(
        FavoriteItem(
          id: asStrOrNull(data['id']),
          conversationId: asStr(data['conversationId']),
          messageId: asStr(data['messageId']),
          snapshot: asStr(data['snapshot']),
          createdAt: dateFromMs(data['createdAt']),
        ),
      );
    }
    final usage = asList(tryJsonDecode(text('usage.json') ?? '[]'))
        .whereType<Map<dynamic, dynamic>>()
        .map(asMap)
        .toList();
    if (usage.isNotEmpty) await db.importUsage(usage);
    final launches = asList(tryJsonDecode(text('app_launches.json') ?? '[]'))
        .whereType<Map<dynamic, dynamic>>()
        .map(asMap)
        .toList();
    if (launches.isNotEmpty) await db.importAppLaunches(launches);
    for (final f in archive.files) {
      if (!f.isFile) continue;
      final name = f.name.replaceAll(r'\', '/');
      final allowed = name.startsWith('files/') || name.startsWith('avatars/') || name.startsWith('backgrounds/');
      if (!allowed) continue;
      // Guard against path traversal in crafted archives.
      final dest = p.normalize(p.join(AppPaths.support.path, name));
      if (!p.isWithin(AppPaths.support.path, dest)) continue;
      final out = File(dest);
      await out.parent.create(recursive: true);
      await out.writeAsBytes(f.content);
    }
    return settings;
  }

  /// Keep credentials already stored on this device when restoring a backup
  /// deliberately exported without secrets. IDs prevent applying a key to a
  /// different provider, service, MCP server, or proxy.
  static AppSettings preserveLocalSecrets(AppSettings restored, AppSettings current) {
    final providerKeys = {for (final item in current.providers) item.id: item.apiKey};
    final searchKeys = {for (final item in current.searchServices) item.id: item.apiKey};
    final mcpHeaders = {for (final item in current.mcpServers) item.id: item.headers};
    final proxyUrls = {for (final item in current.proxies) item.id: item.url};
    return restored.copyWith(
      providers: [
        for (final item in restored.providers)
          item.apiKey.isEmpty && (providerKeys[item.id]?.isNotEmpty ?? false)
              ? item.copyWith(apiKey: providerKeys[item.id])
              : item,
      ],
      searchServices: [
        for (final item in restored.searchServices)
          item.apiKey.isEmpty && (searchKeys[item.id]?.isNotEmpty ?? false)
              ? item.copyWith(apiKey: searchKeys[item.id])
              : item,
      ],
      mcpServers: [
        for (final item in restored.mcpServers)
          item.headers.isEmpty && (mcpHeaders[item.id]?.isNotEmpty ?? false)
              ? item.copyWith(headers: mcpHeaders[item.id])
              : item,
      ],
      webDav: restored.webDav.password.isEmpty && current.webDav.password.isNotEmpty
          ? restored.webDav.copyWith(password: current.webDav.password)
          : restored.webDav,
      proxies: [
        for (final item in restored.proxies)
          item.url.isEmpty && (proxyUrls[item.id]?.isNotEmpty ?? false) ? item.copyWith(url: proxyUrls[item.id]) : item,
      ],
      proxy: restored.proxy.isEmpty ? current.proxy : restored.proxy,
    );
  }
}

class WebDavFile {
  WebDavFile(this.name, this.href, this.size, this.modified);
  final String name;
  final String href;
  final int size;
  final DateTime? modified;
}

/// Minimal WebDAV client (PROPFIND / PUT / GET / DELETE / MKCOL).
class WebDavClient {
  WebDavClient(this.cfg);
  final WebDavConfig cfg;

  Uri _uri([String name = '']) {
    final base = cfg.url.endsWith('/') ? cfg.url : '${cfg.url}/';
    final dir = cfg.path.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    return Uri.parse('$base${dir.isEmpty ? '' : '$dir/'}$name');
  }

  Map<String, String> get _auth => {
    'Authorization': 'Basic ${base64Encode(utf8.encode('${cfg.username}:${cfg.password}'))}',
  };

  Uri _resolve(String href) => href.startsWith('http') ? Uri.parse(href) : _uri().resolve(href);

  Future<void> ensureDir() async {
    try {
      await Net.text('MKCOL', _uri(), headers: _auth);
    } on ApiException catch (e) {
      // 405 = already exists; some servers answer 301 for the trailing slash.
      if (e.status != 405 && e.status != 301) rethrow;
    }
  }

  /// Uploads [bytes] as [name]. [onProgress] receives the number of bytes
  /// handed to the HTTP client and the total size, so the UI can show a real
  /// percentage instead of a spinning bar.
  Future<void> upload(String name, Uint8List bytes, {void Function(int sent, int total)? onProgress}) async {
    await ensureDir();
    // Write to a side name and rename on the server only once the body has
    // been accepted. A dropped or timed-out transfer then leaves a `.part`
    // object the browser never lists, instead of a truncated archive under a
    // real backup name.
    final temp = '$name.part';
    onProgress?.call(0, bytes.length);
    try {
      final request = _UploadRequest('PUT', _uri(temp), bytes, onProgress)
        ..headers.addAll({..._auth, 'Content-Type': 'application/zip'});
      // The server only answers once it has read the whole body, so the
      // default two-minute timeout is too short for a large archive on a slow
      // uplink. Interrupted uploads are safe now that they use a temp name.
      final res = await Net.sendRequest(request, timeout: const Duration(minutes: 20));
      await res.stream.drain<void>();
      await _finishUpload(_uri(temp), _uri(name));
    } catch (_) {
      // Best effort: a stale temp file is invisible to the browser, but it
      // still wastes space on the server.
      try {
        await Net.text('DELETE', _uri(temp), headers: _auth);
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> _finishUpload(Uri source, Uri target) async {
    Future<void> move(String destination) =>
        Net.text('MOVE', source, headers: {..._auth, 'Destination': destination, 'Overwrite': 'T'});

    // The archive stays on the same server. Behind a reverse proxy, the public
    // authority may differ from the backend's; an absolute URL can yield 502.
    final path = target.hasQuery ? '${target.path}?${target.query}' : target.path;
    try {
      await move(path);
    } on ApiException catch (e) {
      // Some servers accept only the absolute URI form. Retry just the rename,
      // never the body, and don't turn auth, lock or quota failures into retries.
      if (e.status != HttpStatus.badRequest && e.status != HttpStatus.badGateway) rethrow;
      await move(target.toString());
    }
  }

  /// Downloads [href]. [onProgress] receives downloaded and total bytes (total
  /// is 0 when the server sends no content length).
  Future<Uint8List> download(String href, {void Function(int received, int total)? onProgress}) async {
    final res = await Net.send('GET', _resolve(href), headers: _auth);
    final total = res.contentLength ?? 0;
    final out = BytesBuilder(copy: false);
    var received = 0;
    onProgress?.call(0, total);
    await for (final chunk in res.stream) {
      out.add(chunk);
      received += chunk.length;
      onProgress?.call(received, total);
    }
    return out.takeBytes();
  }

  Future<void> delete(String href) => Net.text('DELETE', _resolve(href), headers: _auth);

  static const _propfind =
      '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop>'
      '<d:getcontentlength/><d:getlastmodified/></d:prop></d:propfind>';

  Future<List<WebDavFile>> list() async {
    final String xml;
    try {
      xml = await Net.text(
        'PROPFIND',
        _uri(),
        headers: {..._auth, 'Depth': '1', 'Content-Type': 'application/xml'},
        body: _propfind,
      );
    } on ApiException catch (e) {
      // A folder that has not been created yet is an empty library, not a
      // server error; the first upload creates it.
      if (e.status == 404 || e.status == 405) return const [];
      rethrow;
    }
    final out = <WebDavFile>[];
    final responses = RegExp(
      r'<(?:\w+:)?response[\s>][\s\S]*?</(?:\w+:)?response>',
      caseSensitive: false,
    ).allMatches(xml);
    for (final r in responses) {
      final s = r.group(0)!;
      final href = RegExp(r'<(?:\w+:)?href[^>]*>([^<]+)</', caseSensitive: false).firstMatch(s)?.group(1);
      if (href == null || !href.toLowerCase().endsWith('.zip')) continue;
      final len = RegExp(r'getcontentlength[^>]*>(\d+)<', caseSensitive: false).firstMatch(s)?.group(1);
      final mod = RegExp(r'getlastmodified[^>]*>([^<]+)<', caseSensitive: false).firstMatch(s)?.group(1);
      DateTime? modified;
      try {
        modified = mod == null ? null : HttpDate.parse(mod.trim());
      } catch (_) {}
      final raw = href.split('/').where((e) => e.isNotEmpty).last;
      // Old NAS boxes and IIS installations sometimes return a bare UTF-8 or
      // malformed percent-encoded href; one bad row must not hide the rest.
      String name;
      try {
        name = Uri.decodeComponent(raw);
      } on ArgumentError {
        name = raw;
      } on FormatException {
        name = raw;
      }
      out.add(WebDavFile(name, href, int.tryParse(len ?? '') ?? 0, modified));
    }
    out.sort((a, b) => (b.modified ?? DateTime(0)).compareTo(a.modified ?? DateTime(0)));
    return out;
  }
}

/// PUT body that reports progress as the HTTP client pulls chunks off the
/// stream, rather than as they are queued in memory.
class _UploadRequest extends http.BaseRequest {
  _UploadRequest(super.method, super.url, this.bytes, this.onProgress) {
    contentLength = bytes.length;
  }

  final Uint8List bytes;
  final void Function(int sent, int total)? onProgress;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_chunks());
  }

  /// An async generator is pull-based: it resumes only when the client asks
  /// for the next chunk, so the counter follows the socket instead of
  /// outrunning it by the whole archive.
  Stream<List<int>> _chunks() async* {
    const chunk = 64 * 1024;
    for (var offset = 0; offset < bytes.length; offset += chunk) {
      final end = math.min(offset + chunk, bytes.length);
      yield Uint8List.sublistView(bytes, offset, end);
      onProgress?.call(end, bytes.length);
    }
  }
}

/// A backup archive stored on this device.
class LocalBackup {
  const LocalBackup({required this.name, required this.path, required this.size, required this.modified});
  final String name;
  final String path;
  final int size;
  final DateTime modified;
}

/// One row of the backup browser: a local copy, a remote copy, or both.
class BackupEntry {
  const BackupEntry({required this.name, this.local, this.remote});
  final String name;
  final LocalBackup? local;
  final WebDavFile? remote;

  bool get hasLocal => local != null;
  bool get hasRemote => remote != null;

  /// Prefer the size of the copy that will actually be restored.
  int get size => hasLocal ? local!.size : (remote?.size ?? 0);

  /// Filenames produced by [BackupService.fileName] carry the wall-clock time;
  /// fall back to the server's mtime, then to the local file's mtime.
  DateTime get created =>
      parseBackupTimestamp(name) ?? remote?.modified ?? local?.modified ?? DateTime.fromMillisecondsSinceEpoch(0);
}

// Older names carry YYYYMMDD_HHMM; new ones add seconds.
final RegExp _backupStamp = RegExp(r'(\d{4})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})?');

/// Parses the `YYYYMMDD_HHMM[SS]` stamp MewHub puts in backup filenames.
DateTime? parseBackupTimestamp(String name) {
  final match = _backupStamp.firstMatch(p.basename(name.replaceAll(r'\', '/')));
  if (match == null) return null;
  final year = int.parse(match.group(1)!);
  final month = int.parse(match.group(2)!);
  final day = int.parse(match.group(3)!);
  final hour = int.parse(match.group(4)!);
  final minute = int.parse(match.group(5)!);
  final second = match.group(6) == null ? 0 : int.parse(match.group(6)!);
  if (month < 1 || month > 12 || day < 1 || day > 31 || hour > 23 || minute > 59 || second > 59) {
    return null;
  }
  final stamp = DateTime(year, month, day, hour, minute, second);
  // DateTime rolls Feb 31 into March; a rolled-over value is not a real stamp.
  if (stamp.year != year || stamp.month != month || stamp.day != day) return null;
  return stamp;
}

/// Joins the local and remote listings by file name, newest first.
List<BackupEntry> mergeBackups(List<LocalBackup> local, List<WebDavFile> remote) {
  final byName = <String, BackupEntry>{};
  for (final file in local) {
    byName[file.name] = BackupEntry(name: file.name, local: file);
  }
  for (final file in remote) {
    byName[file.name] = BackupEntry(name: file.name, local: byName[file.name]?.local, remote: file);
  }
  final out = byName.values.toList()
    ..sort((a, b) {
      final byTime = b.created.compareTo(a.created);
      return byTime != 0 ? byTime : b.name.compareTo(a.name);
    });
  return out;
}

/// Search over the file name and the displayed time, plus a digits-only match
/// so "2026-12-04" finds `mewhub_backup_20261204_0130.zip`.
bool backupMatches(BackupEntry entry, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return true;
  final haystack = '${entry.name.toLowerCase()} ${formatDateTime(entry.created.toLocal())}';
  if (haystack.contains(q)) return true;
  final digits = q.replaceAll(RegExp(r'\D'), '');
  return digits.isNotEmpty && entry.name.replaceAll(RegExp(r'\D'), '').contains(digits);
}

const int backupsPerPage = 10;

int backupPageCount(int total, {int perPage = backupsPerPage}) => total <= 0 ? 1 : (total + perPage - 1) ~/ perPage;

/// Clamps [page] into range and returns that page's slice.
List<T> backupPageSlice<T>(List<T> items, int page, {int perPage = backupsPerPage}) {
  final pages = backupPageCount(items.length, perPage: perPage);
  final current = page.clamp(0, pages - 1);
  final start = current * perPage;
  if (start >= items.length) return <T>[];
  return items.sublist(start, math.min(start + perPage, items.length));
}

/// Local backup archives kept under [AppPaths.backups].
class BackupLibrary {
  BackupLibrary._();

  static Future<List<LocalBackup>> list() async {
    final dir = AppPaths.backups;
    if (!await dir.exists()) return const [];
    final out = <LocalBackup>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (!name.toLowerCase().endsWith('.zip')) continue;
      try {
        final stat = await entity.stat();
        out.add(LocalBackup(name: name, path: entity.path, size: stat.size, modified: stat.modified));
      } catch (_) {
        // A file removed while listing simply disappears from the browser.
      }
    }
    out.sort((a, b) => b.modified.compareTo(a.modified));
    return out;
  }

  /// Rejects path separators and dot names so a crafted server listing can
  /// never escape [AppPaths.backups]. Deliberately does not "clean" `../x`:
  /// a name carrying a separator is invalid rather than silently rewritten.
  static String safeName(String name) {
    final normalized = name.replaceAll(r'\', '/').trim();
    if (normalized.isEmpty || normalized == '.' || normalized == '..' || normalized.contains('/')) {
      throw ArgumentError.value(name, 'name', 'Invalid backup file name');
    }
    return normalized;
  }

  static File fileFor(String name) => File(p.join(AppPaths.backups.path, safeName(name)));

  static Future<File> save(String name, List<int> bytes) async {
    final file = fileFor(name);
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.part');
    await tmp.writeAsBytes(bytes, flush: true);
    return tmp.rename(file.path);
  }

  static Future<void> delete(String name) async {
    final file = fileFor(name);
    if (await file.exists()) await file.delete();
  }

  static Future<Uint8List> read(String name) => fileFor(name).readAsBytes();
}
