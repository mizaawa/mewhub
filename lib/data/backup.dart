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

/// Stage of a backup creation, transfer, or restore operation.
enum BackupTransferPhase {
  preparing,
  archiving,
  uploading,
  finalizing,
  downloading,
  extracting,
  restoring,
  completed,
  failed,
}

/// High-level transfer operation shown by backup progress UIs.
enum BackupTransferKind { upload, download, exportLocal, restore }

/// Snapshot of real-time progress for backup creation, transfer, or restore.
class BackupTransferProgress {
  const BackupTransferProgress({
    required this.phase,
    this.transferredBytes = 0,
    this.totalBytes,
    this.bytesPerSecond,
    this.fraction,
    this.indeterminate = false,
    this.detail,
    this.completedItems,
    this.totalItems,
  });

  final BackupTransferPhase phase;
  final int transferredBytes;

  /// Null when total size is unknown (e.g. a server omitting Content-Length).
  final int? totalBytes;

  /// Exponentially smoothed transfer throughput in bytes/second.
  final double? bytesPerSecond;

  /// Explicit normalized progress in 0.0..1.0, or null for indeterminate phases.
  final double? fraction;

  /// Forces indeterminate presentation even when [totalBytes] is known (e.g.
  /// while awaiting server confirmation / atomic rename).
  final bool indeterminate;

  /// Optional contextual label (e.g. archive filename or error text on failure).
  final String? detail;

  /// Optional item counters during archiving or restoring phases.
  final int? completedItems;
  final int? totalItems;

  /// Whether byte counts are meaningful to show in the UI.
  bool get hasByteProgress => (totalBytes != null && totalBytes! > 0) || transferredBytes > 0;

  /// Effective progress in 0.0..1.0, falling back to `transferredBytes / totalBytes`.
  double? get effectiveFraction {
    if (indeterminate || phase == BackupTransferPhase.preparing || phase == BackupTransferPhase.finalizing) {
      return null;
    }
    if (fraction != null) return fraction!.clamp(0.0, 1.0);
    final total = totalBytes;
    if (total != null && total > 0) return (transferredBytes / total).clamp(0.0, 1.0);
    return null;
  }

  /// Rounded percentage 0..100, or null while indeterminate.
  int? get percent {
    final value = effectiveFraction;
    return value == null ? null : (value * 100).round().clamp(0, 100);
  }

  bool get isTerminal => phase == BackupTransferPhase.completed || phase == BackupTransferPhase.failed;

  BackupTransferProgress copyWith({
    BackupTransferPhase? phase,
    int? transferredBytes,
    int? totalBytes,
    bool clearTotalBytes = false,
    double? bytesPerSecond,
    bool clearSpeed = false,
    double? fraction,
    bool clearFraction = false,
    bool? indeterminate,
    String? detail,
    int? completedItems,
    int? totalItems,
  }) => BackupTransferProgress(
    phase: phase ?? this.phase,
    transferredBytes: transferredBytes ?? this.transferredBytes,
    totalBytes: clearTotalBytes ? null : (totalBytes ?? this.totalBytes),
    bytesPerSecond: clearSpeed ? null : (bytesPerSecond ?? this.bytesPerSecond),
    fraction: clearFraction ? null : (fraction ?? this.fraction),
    indeterminate: indeterminate ?? this.indeterminate,
    detail: detail ?? this.detail,
    completedItems: completedItems ?? this.completedItems,
    totalItems: totalItems ?? this.totalItems,
  );

  @override
  bool operator ==(Object other) =>
      other is BackupTransferProgress &&
      other.phase == phase &&
      other.transferredBytes == transferredBytes &&
      other.totalBytes == totalBytes &&
      other.bytesPerSecond == bytesPerSecond &&
      other.fraction == fraction &&
      other.indeterminate == indeterminate &&
      other.detail == detail &&
      other.completedItems == completedItems &&
      other.totalItems == totalItems;

  @override
  int get hashCode => Object.hash(
    phase,
    transferredBytes,
    totalBytes,
    bytesPerSecond,
    fraction,
    indeterminate,
    detail,
    completedItems,
    totalItems,
  );
}

typedef BackupProgressCallback = void Function(BackupTransferProgress progress);

/// Formats throughput in bytes/second, e.g. `3.2 MB/s`. Returns empty string
/// when the value is non-positive or not finite.
String formatTransferSpeed(double bytesPerSecond) {
  if (!bytesPerSecond.isFinite || bytesPerSecond <= 0) return '';
  return '${formatBytes(bytesPerSecond.round())}/s';
}

/// Tracks monotonic byte progress, exponentially smoothed throughput, and
/// time-based throttling so UI listeners update smoothly without frame floods.
class BackupTransferTracker {
  BackupTransferTracker({
    this.onProgress,
    this.minInterval = const Duration(milliseconds: 70),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final BackupProgressCallback? onProgress;
  final Duration minInterval;
  final DateTime Function() _clock;

  BackupTransferPhase? _phase;
  DateTime? _transferStart;
  DateTime? _lastSpeedSampleAt;
  int _lastSpeedSampleBytes = 0;
  double? _smoothedSpeed;
  DateTime? _lastEmitAt;
  int _maxBytesInPhase = 0;
  int _lastEmittedBytes = -1;
  double? _lastEmittedFraction;
  int? _lastEmittedItems;

  double? get bytesPerSecond => _smoothedSpeed;

  void emit({
    required BackupTransferPhase phase,
    int transferredBytes = 0,
    int? totalBytes,
    double? fraction,
    bool indeterminate = false,
    String? detail,
    int? completedItems,
    int? totalItems,
    bool measureSpeed = false,
    bool force = false,
  }) {
    final callback = onProgress;
    if (callback == null) return;

    final now = _clock();
    final phaseChanged = _phase != phase;
    if (phaseChanged) {
      _phase = phase;
      _maxBytesInPhase = 0;
      _lastEmittedBytes = -1;
      _lastEmittedFraction = null;
      _lastEmittedItems = null;
      if (measureSpeed) {
        _transferStart = now;
        _lastSpeedSampleAt = now;
        _lastSpeedSampleBytes = transferredBytes;
        _smoothedSpeed = null;
      }
    }

    final monotonicBytes = transferredBytes < _maxBytesInPhase ? _maxBytesInPhase : transferredBytes;
    _maxBytesInPhase = monotonicBytes;

    final effectiveTotal = totalBytes != null && totalBytes > 0
        ? (monotonicBytes > totalBytes ? monotonicBytes : totalBytes)
        : null;

    final isDoneBytes = effectiveTotal != null && monotonicBytes >= effectiveTotal;

    if (measureSpeed) {
      _transferStart ??= now;
      _lastSpeedSampleAt ??= now;
      final deltaUs = now.difference(_lastSpeedSampleAt!).inMicroseconds;
      final deltaBytes = monotonicBytes - _lastSpeedSampleBytes;
      if (deltaBytes > 0 && deltaUs >= 40000) {
        final instant = deltaBytes * 1e6 / deltaUs;
        if (_smoothedSpeed == null) {
          _smoothedSpeed = instant;
        } else {
          final alpha = (deltaUs / 400000.0).clamp(0.18, 0.5);
          _smoothedSpeed = _smoothedSpeed! * (1 - alpha) + instant * alpha;
        }
        _lastSpeedSampleAt = now;
        _lastSpeedSampleBytes = monotonicBytes;
      } else if (_smoothedSpeed == null && monotonicBytes > 0) {
        final totalUs = now.difference(_transferStart!).inMicroseconds;
        if (totalUs >= 1000) {
          _smoothedSpeed = monotonicBytes * 1e6 / totalUs;
        }
      }
    }

    final computedFraction = indeterminate
        ? null
        : (fraction ?? (effectiveTotal != null ? (monotonicBytes / effectiveTotal).clamp(0.0, 1.0) : null));
    final clampedFraction = computedFraction?.clamp(0.0, 1.0);

    final unchanged =
        !force &&
        !phaseChanged &&
        monotonicBytes == _lastEmittedBytes &&
        clampedFraction == _lastEmittedFraction &&
        completedItems == _lastEmittedItems;
    if (unchanged) return;

    final shouldEmit =
        force ||
        phaseChanged ||
        isDoneBytes ||
        _lastEmitAt == null ||
        minInterval <= Duration.zero ||
        now.difference(_lastEmitAt!) >= minInterval;

    if (!shouldEmit) return;
    _lastEmitAt = now;
    _lastEmittedBytes = monotonicBytes;
    _lastEmittedFraction = clampedFraction;
    _lastEmittedItems = completedItems;

    callback(
      BackupTransferProgress(
        phase: phase,
        transferredBytes: monotonicBytes,
        totalBytes: effectiveTotal,
        bytesPerSecond: measureSpeed || phase == BackupTransferPhase.completed ? _smoothedSpeed : null,
        fraction: clampedFraction,
        indeterminate: indeterminate,
        detail: detail,
        completedItems: completedItems,
        totalItems: totalItems,
      ),
    );
  }
}

/// ZIP backup: settings.json + conversations.jsonl + memories.json +
/// favorites.json + usage.json + app_launches.json + files/ avatars/ backgrounds/.
class BackupService {
  BackupService(this.db);
  final AppDatabase db;

  static const formatVersion = 1;

  Future<Uint8List> build(
    AppSettings settings, {
    bool includeSecrets = true,
    bool includeFiles = true,
    BackupProgressCallback? onProgress,
    Duration progressInterval = const Duration(milliseconds: 70),
  }) async {
    final tracker = BackupTransferTracker(onProgress: onProgress, minInterval: progressInterval);
    try {
      tracker.emit(phase: BackupTransferPhase.preparing, indeterminate: true, force: true);
      if (onProgress != null) await Future<void>.delayed(Duration.zero);

      final archive = Archive();
      var stagedBytes = 0;
      void addText(String name, String text) {
        final encoded = utf8.encode(text);
        stagedBytes += encoded.length;
        archive.add(ArchiveFile.bytes(name, encoded));
      }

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
      tracker.emit(phase: BackupTransferPhase.archiving, transferredBytes: stagedBytes, fraction: 0.08, force: true);

      final conv = StringBuffer();
      var convCount = 0;
      await for (final c in db.allConversations()) {
        conv.writeln(jsonEncode(c.toJson()));
        convCount++;
        if (convCount % 12 == 0) {
          tracker.emit(
            phase: BackupTransferPhase.archiving,
            transferredBytes: stagedBytes + conv.length,
            fraction: 0.16,
            completedItems: convCount,
          );
        }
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

      final fileEntries = <(File file, String rel, int size)>[];
      var totalAttachmentBytes = 0;
      if (includeFiles) {
        for (final dir in [AppPaths.files, AppPaths.avatars, AppPaths.backgrounds]) {
          if (!await dir.exists()) continue;
          await for (final e in dir.list(recursive: true)) {
            if (e is! File) continue;
            final rel = p.relative(e.path, from: AppPaths.support.path).replaceAll(r'\', '/');
            final stat = await e.stat();
            totalAttachmentBytes += stat.size;
            fileEntries.add((e, rel, stat.size));
          }
        }
      }

      final totalRawBytes = stagedBytes + totalAttachmentBytes;
      tracker.emit(
        phase: BackupTransferPhase.archiving,
        transferredBytes: stagedBytes,
        totalBytes: totalRawBytes,
        fraction: fileEntries.isEmpty ? 0.72 : 0.25,
        completedItems: 0,
        totalItems: fileEntries.isEmpty ? null : fileEntries.length,
        measureSpeed: fileEntries.isNotEmpty,
        force: true,
      );

      var processedFiles = 0;
      for (final (file, rel, _) in fileEntries) {
        final data = await file.readAsBytes();
        stagedBytes += data.length;
        processedFiles++;
        archive.add(ArchiveFile.bytes(rel, data));
        final fileFraction = fileEntries.isEmpty ? 1.0 : processedFiles / fileEntries.length;
        tracker.emit(
          phase: BackupTransferPhase.archiving,
          transferredBytes: stagedBytes,
          totalBytes: math.max(totalRawBytes, stagedBytes),
          fraction: 0.25 + fileFraction * 0.6,
          completedItems: processedFiles,
          totalItems: fileEntries.length,
          measureSpeed: true,
        );
      }

      tracker.emit(
        phase: BackupTransferPhase.archiving,
        transferredBytes: stagedBytes,
        totalBytes: math.max(totalRawBytes, stagedBytes),
        fraction: 0.9,
        completedItems: fileEntries.isEmpty ? null : processedFiles,
        totalItems: fileEntries.isEmpty ? null : fileEntries.length,
        force: true,
      );
      if (onProgress != null) await Future<void>.delayed(Duration.zero);

      final encoded = ZipEncoder().encodeBytes(archive);
      final finalRawBytes = math.max(totalRawBytes, stagedBytes);
      tracker.emit(
        phase: BackupTransferPhase.archiving,
        transferredBytes: finalRawBytes,
        totalBytes: finalRawBytes,
        fraction: 1.0,
        completedItems: fileEntries.isEmpty ? null : processedFiles,
        totalItems: fileEntries.isEmpty ? null : fileEntries.length,
        force: true,
      );
      return encoded;
    } catch (e) {
      tracker.emit(phase: BackupTransferPhase.failed, detail: '$e', force: true);
      rethrow;
    }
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
  Future<AppSettings> restore(
    Uint8List bytes,
    AppSettings current, {
    BackupProgressCallback? onProgress,
    Duration progressInterval = const Duration(milliseconds: 70),
  }) async {
    final tracker = BackupTransferTracker(onProgress: onProgress, minInterval: progressInterval);
    try {
      tracker.emit(
        phase: BackupTransferPhase.extracting,
        transferredBytes: 0,
        totalBytes: bytes.length,
        fraction: 0.05,
        force: true,
      );
      if (onProgress != null) await Future<void>.delayed(Duration.zero);

      final archive = ZipDecoder().decodeBytes(bytes);
      String? text(String name) {
        final f = archive.findFile(name);
        return f == null ? null : utf8.decode(f.content);
      }

      final manifest = asMap(tryJsonDecode(text('manifest.json') ?? '{}'));
      if (manifest['app'] != 'MewHub') throw const FormatException('Not a MewHub backup');

      tracker.emit(
        phase: BackupTransferPhase.extracting,
        transferredBytes: bytes.length,
        totalBytes: bytes.length,
        fraction: 0.2,
        force: true,
      );

      final settingsJson = text('settings.json');
      final convLines = [
        for (final line in const LineSplitter().convert(text('conversations.jsonl') ?? ''))
          if (line.trim().isNotEmpty) line,
      ];
      final memories = asList(tryJsonDecode(text('memories.json') ?? '[]'));
      final favorites = asList(tryJsonDecode(text('favorites.json') ?? '[]'));
      final usage = asList(tryJsonDecode(text('usage.json') ?? '[]'))
          .whereType<Map<dynamic, dynamic>>()
          .map(asMap)
          .toList();
      final launches = asList(tryJsonDecode(text('app_launches.json') ?? '[]'))
          .whereType<Map<dynamic, dynamic>>()
          .map(asMap)
          .toList();
      final attachmentFiles = [
        for (final f in archive.files)
          if (f.isFile && _isAllowedAssetPath(f.name.replaceAll(r'\', '/'))) f,
      ];

      final totalSteps = math.max(
        1,
        (settingsJson != null ? 1 : 0) +
            convLines.length +
            memories.length +
            favorites.length +
            (usage.isNotEmpty ? 1 : 0) +
            (launches.isNotEmpty ? 1 : 0) +
            attachmentFiles.length,
      );
      var completedSteps = 0;

      void reportStep({bool force = false}) {
        final progress = 0.2 + (completedSteps / totalSteps) * 0.78;
        tracker.emit(
          phase: BackupTransferPhase.restoring,
          transferredBytes: (bytes.length * (completedSteps / totalSteps)).round(),
          totalBytes: bytes.length,
          fraction: progress,
          completedItems: completedSteps,
          totalItems: totalSteps,
          force: force,
        );
      }

      reportStep(force: true);

      var settings = current;
      if (settingsJson != null) {
        settings = AppSettings.fromJson(asMap(jsonDecode(settingsJson)));
        if (manifest['secrets'] != true) settings = preserveLocalSecrets(settings, current);
        completedSteps++;
        reportStep();
      }
      for (final line in convLines) {
        await db.restoreConversation(Conversation.fromJson(asMap(jsonDecode(line))));
        completedSteps++;
        reportStep();
      }
      for (final m in memories) {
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
        completedSteps++;
        reportStep();
      }
      for (final favorite in favorites) {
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
        completedSteps++;
        reportStep();
      }
      if (usage.isNotEmpty) {
        await db.importUsage(usage);
        completedSteps++;
        reportStep();
      }
      if (launches.isNotEmpty) {
        await db.importAppLaunches(launches);
        completedSteps++;
        reportStep();
      }
      for (final f in attachmentFiles) {
        final name = f.name.replaceAll(r'\', '/');
        // Guard against path traversal in crafted archives.
        final dest = p.normalize(p.join(AppPaths.support.path, name));
        if (p.isWithin(AppPaths.support.path, dest)) {
          final out = File(dest);
          await out.parent.create(recursive: true);
          await out.writeAsBytes(f.content);
        }
        completedSteps++;
        reportStep();
      }

      tracker.emit(
        phase: BackupTransferPhase.completed,
        transferredBytes: bytes.length,
        totalBytes: bytes.length,
        fraction: 1.0,
        completedItems: totalSteps,
        totalItems: totalSteps,
        force: true,
      );
      return settings;
    } catch (e) {
      tracker.emit(phase: BackupTransferPhase.failed, totalBytes: bytes.length, detail: '$e', force: true);
      rethrow;
    }
  }

  static bool _isAllowedAssetPath(String name) =>
      name.startsWith('files/') || name.startsWith('avatars/') || name.startsWith('backgrounds/');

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

  static const int defaultUploadChunkSize = 32 * 1024;

  Uri _uri([String name = '']) {
    final base = cfg.url.endsWith('/') ? cfg.url : '${cfg.url}/';
    final dir = cfg.path.trim().replaceAll(RegExp(r'^/+|/+$'), '');
    return Uri.parse('$base${dir.isEmpty ? '' : '$dir/'}$name');
  }

  Map<String, String> get _auth => {
    'Authorization': 'Basic ${base64Encode(utf8.encode('${cfg.username}:${cfg.password}'))}',
  };

  Uri _resolve(String href) => href.startsWith('http') ? Uri.parse(href) : _uri().resolve(href);

  Future<void> ensureDir({CancelToken? cancel}) async {
    try {
      await Net.text('MKCOL', _uri(), headers: _auth, cancel: cancel);
    } on ApiException catch (e) {
      // 405 = already exists; some servers answer 301 for the trailing slash.
      if (e.status != 405 && e.status != 301) rethrow;
    }
  }

  /// Probes whether the configured server is reachable and accepts credentials.
  /// Missing backup folders (404/405) fall back to probing the base WebDAV root;
  /// only a 2xx response from either the folder or the base root succeeds.
  Future<void> testConnection({CancelToken? cancel}) async {
    final target = _uri();
    try {
      await Net.text(
        'PROPFIND',
        target,
        headers: {..._auth, 'Depth': '0', 'Content-Type': 'application/xml'},
        body: _propfind,
        cancel: cancel,
        timeout: const Duration(seconds: 15),
      );
    } on ApiException catch (e) {
      final base = Uri.parse(cfg.url.endsWith('/') ? cfg.url : '${cfg.url}/');
      if ((e.status == HttpStatus.notFound || e.status == HttpStatus.methodNotAllowed) && target != base) {
        await Net.text(
          'PROPFIND',
          base,
          headers: {..._auth, 'Depth': '0', 'Content-Type': 'application/xml'},
          body: _propfind,
          cancel: cancel,
          timeout: const Duration(seconds: 15),
        );
        return;
      }
      rethrow;
    }
  }

  /// Uploads [bytes] as [name] using a fixed `Content-Length` streamed PUT to
  /// a temporary `.part` object followed by an atomic WebDAV `MOVE`.
  ///
  /// [onProgress] receives raw `(sent, total)` byte counts as chunks flush.
  /// [onTransferProgress] receives throttled, structured progress with phase,
  /// smoothed throughput, and fraction updates.
  Future<void> upload(
    String name,
    Uint8List bytes, {
    void Function(int sent, int total)? onProgress,
    BackupProgressCallback? onTransferProgress,
    CancelToken? cancel,
    Duration progressInterval = const Duration(milliseconds: 70),
    int chunkSize = defaultUploadChunkSize,
  }) async {
    final tracker = BackupTransferTracker(onProgress: onTransferProgress, minInterval: progressInterval);
    final total = bytes.length;
    var sentBytes = 0;

    tracker.emit(
      phase: BackupTransferPhase.preparing,
      transferredBytes: 0,
      totalBytes: total > 0 ? total : null,
      indeterminate: true,
      detail: name,
      force: true,
    );

    // Write to a side name and rename on the server only once the body has
    // been accepted. A dropped or timed-out transfer then leaves a `.part`
    // object the browser never lists, instead of a truncated archive under a
    // real backup name.
    final temp = '$name.part';
    var staged = false;
    try {
      await ensureDir(cancel: cancel);
      onProgress?.call(0, total);
      tracker.emit(
        phase: BackupTransferPhase.uploading,
        transferredBytes: 0,
        totalBytes: total > 0 ? total : null,
        fraction: total == 0 ? 1.0 : 0.0,
        detail: name,
        measureSpeed: true,
        force: true,
      );

      staged = true;
      final request = _UploadRequest(
        'PUT',
        _uri(temp),
        bytes,
        chunkSize: math.max(1024, chunkSize),
        abortTrigger: cancel?.future,
        onChunkSent: (sent) {
          sentBytes = sent;
          onProgress?.call(sent, total);
          tracker.emit(
            phase: BackupTransferPhase.uploading,
            transferredBytes: sent,
            totalBytes: total > 0 ? total : null,
            detail: name,
            measureSpeed: true,
          );
        },
        onBodyFlushed: () {
          tracker.emit(
            phase: BackupTransferPhase.finalizing,
            transferredBytes: total,
            totalBytes: total > 0 ? total : null,
            indeterminate: true,
            detail: name,
            force: true,
          );
        },
      )..headers.addAll({..._auth, 'Content-Type': 'application/zip'});

      // The server only answers once it has read the whole body, so the
      // default two-minute timeout is too short for a large archive on a slow
      // uplink. Interrupted uploads are safe now that they use a temp name.
      final res = await Net.sendRequest(request, timeout: const Duration(minutes: 20));
      await res.stream.drain<void>();
      tracker.emit(
        phase: BackupTransferPhase.finalizing,
        transferredBytes: total,
        totalBytes: total > 0 ? total : null,
        indeterminate: true,
        detail: name,
      );
      await _finishUpload(_uri(temp), _uri(name));
      tracker.emit(
        phase: BackupTransferPhase.completed,
        transferredBytes: total,
        totalBytes: total > 0 ? total : null,
        fraction: 1.0,
        detail: name,
        force: true,
      );
    } catch (e) {
      tracker.emit(
        phase: BackupTransferPhase.failed,
        transferredBytes: sentBytes,
        totalBytes: total > 0 ? total : null,
        detail: '$e',
        force: true,
      );
      if (staged) {
        // Best effort: a stale temp file is invisible to the browser, but it
        // still wastes space on the server.
        try {
          await Net.text('DELETE', _uri(temp), headers: _auth);
        } catch (_) {}
      }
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

  /// Downloads [href] as a streamed HTTP response.
  ///
  /// [expectedSize] acts as a fallback when the server omits `Content-Length`
  /// (e.g. chunked transfer encoding behind a proxy).
  /// [onProgress] receives raw `(received, total)` byte counts (`total` is 0
  /// when unknown). [onTransferProgress] receives throttled structured progress
  /// with phase, smoothed speed, and normalized fraction.
  Future<Uint8List> download(
    String href, {
    int? expectedSize,
    String? fileName,
    void Function(int received, int total)? onProgress,
    BackupProgressCallback? onTransferProgress,
    CancelToken? cancel,
    Duration progressInterval = const Duration(milliseconds: 70),
  }) async {
    final tracker = BackupTransferTracker(onProgress: onTransferProgress, minInterval: progressInterval);
    final fallbackSize = expectedSize != null && expectedSize > 0 ? expectedSize : null;
    var received = 0;
    int? resolvedTotal = fallbackSize;

    tracker.emit(
      phase: BackupTransferPhase.preparing,
      transferredBytes: 0,
      totalBytes: fallbackSize,
      indeterminate: true,
      detail: fileName,
      force: true,
    );

    try {
      final res = await Net.send('GET', _resolve(href), headers: _auth, cancel: cancel);
      final headerLength = res.contentLength != null && res.contentLength! > 0 ? res.contentLength : null;
      resolvedTotal = headerLength ?? fallbackSize;
      final legacyTotal = resolvedTotal ?? 0;

      final out = BytesBuilder(copy: false);
      onProgress?.call(0, legacyTotal);
      tracker.emit(
        phase: BackupTransferPhase.downloading,
        transferredBytes: 0,
        totalBytes: resolvedTotal,
        fraction: resolvedTotal != null ? 0.0 : null,
        indeterminate: resolvedTotal == null,
        detail: fileName,
        measureSpeed: true,
        force: true,
      );

      await for (final chunk in res.stream) {
        out.add(chunk);
        received += chunk.length;
        onProgress?.call(received, legacyTotal);
        tracker.emit(
          phase: BackupTransferPhase.downloading,
          transferredBytes: received,
          totalBytes: resolvedTotal,
          indeterminate: resolvedTotal == null,
          detail: fileName,
          measureSpeed: true,
        );
      }

      final bytes = out.takeBytes();
      final finalTotal = resolvedTotal != null ? math.max(resolvedTotal, bytes.length) : bytes.length;
      if (received > 0) {
        tracker.emit(
          phase: BackupTransferPhase.downloading,
          transferredBytes: bytes.length,
          totalBytes: resolvedTotal ?? (bytes.isNotEmpty ? bytes.length : null),
          fraction: 1.0,
          detail: fileName,
          measureSpeed: true,
          force: true,
        );
      }
      tracker.emit(
        phase: BackupTransferPhase.completed,
        transferredBytes: bytes.length,
        totalBytes: finalTotal > 0 ? finalTotal : null,
        fraction: 1.0,
        detail: fileName,
        force: true,
      );
      return bytes;
    } catch (e) {
      tracker.emit(
        phase: BackupTransferPhase.failed,
        transferredBytes: received,
        totalBytes: resolvedTotal,
        detail: '$e',
        force: true,
      );
      rethrow;
    }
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
/// stream, rather than as they are queued in memory. Explicitly sets
/// `contentLength` so WebDAV servers and reverse proxies that reject chunked
/// transfer-encoding accept the upload.
class _UploadRequest extends http.BaseRequest with http.Abortable {
  _UploadRequest(
    super.method,
    super.url,
    this.bytes, {
    required this.chunkSize,
    required this.onChunkSent,
    this.onBodyFlushed,
    this.abortTrigger,
  }) {
    contentLength = bytes.length;
  }

  final Uint8List bytes;
  final int chunkSize;
  final void Function(int sent) onChunkSent;
  final void Function()? onBodyFlushed;

  @override
  final Future<void>? abortTrigger;

  @override
  http.ByteStream finalize() {
    super.finalize();
    return http.ByteStream(_chunks());
  }

  /// An async generator is pull-based: it resumes only when the client asks
  /// for the next chunk, so the counter follows the socket instead of
  /// outrunning it by the whole archive.
  Stream<List<int>> _chunks() async* {
    for (var offset = 0; offset < bytes.length; offset += chunkSize) {
      final end = math.min(offset + chunkSize, bytes.length);
      yield Uint8List.sublistView(bytes, offset, end);
      onChunkSent(end);
    }
    onBodyFlushed?.call();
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
