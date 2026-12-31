import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../ai/message.dart';
import '../core/paths.dart';
import '../core/util.dart';
import 'conversation.dart';
import 'models_misc.dart';
import 'usage_statistics.dart';
import '../work/work_models.dart';

class ConversationSummary {
  ConversationSummary({
    required this.id,
    required this.assistantId,
    required this.title,
    required this.pinned,
    required this.updatedAt,
    required this.createdAt,
    required this.preview,
    this.folder,
    this.archived = false,
  });

  final String id;
  final String assistantId;
  final String title;
  final bool pinned;
  final DateTime updatedAt;
  final DateTime createdAt;
  final String preview;
  final String? folder;
  final bool archived;
}

class SearchHit {
  SearchHit(this.conversationId, this.title, this.snippet, this.updatedAt);
  final String conversationId;
  final String title;
  final String snippet;
  final DateTime updatedAt;
}

class BookmarkedMessageEntry {
  const BookmarkedMessageEntry({
    required this.conversationId,
    required this.conversationTitle,
    required this.assistantId,
    required this.nodeId,
    required this.message,
    required this.bookmarkedAt,
  });

  final String conversationId;
  final String conversationTitle;
  final String assistantId;
  final String nodeId;
  final ChatMessage message;
  final DateTime bookmarkedAt;
}

enum ConversationSearchSort { relevance, newest, oldest }

/// SQLite storage for conversations, memories, favorites, and Work Mode state.
/// The whole message tree is stored as a JSON blob per conversation; a
/// flattened `search_text` column powers full-text search with LIKE.
class AppDatabase {
  AppDatabase._(this._db);
  final Database _db;

  static bool _isBusyError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('sqlite_busy') || msg.contains('locked') || msg.contains('busy');
  }

  static bool _isCorruptError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('sqlite_corrupt') ||
        msg.contains('sqlite_notadb') ||
        msg.contains('corrupt') ||
        msg.contains('not a database') ||
        msg.contains('malformed');
  }

  static Future<void> _backupCorruptDatabase(String resolvedPath) async {
    final stamp = DateTime.now().millisecondsSinceEpoch;
    for (final suffix in ['', '-wal', '-shm']) {
      final file = File('$resolvedPath$suffix');
      if (await file.exists()) {
        await file.rename('$resolvedPath.corrupt-$stamp$suffix');
      }
    }
  }

  static Future<AppDatabase> open([String? path]) async {
    final resolvedPath = path ?? AppPaths.dbPath;
    const backoffs = [Duration(milliseconds: 150), Duration(milliseconds: 400)];
    var recoveredCorrupt = false;
    late final Database db;
    for (var attempt = 0; ; attempt++) {
      try {
        db = await _openRawDatabase(resolvedPath);
        break;
      } catch (e) {
        if (_isCorruptError(e) && !recoveredCorrupt && resolvedPath != inMemoryDatabasePath) {
          recoveredCorrupt = true;
          final dbFile = File(resolvedPath);
          if (await dbFile.exists()) {
            await _backupCorruptDatabase(resolvedPath);
            attempt = -1;
            continue;
          }
        }
        if (_isBusyError(e) && attempt < backoffs.length) {
          await Future<void>.delayed(backoffs[attempt]);
          continue;
        }
        rethrow;
      }
    }
    return AppDatabase._(db);
  }

  static Future<Database> _openRawDatabase(String resolvedPath) => openDatabase(
    resolvedPath,
    version: 6,
    onConfigure: (db) async {
      try {
        await db.execute('PRAGMA busy_timeout = 5000');
      } catch (_) {}
      try {
        await db.execute('PRAGMA foreign_keys = ON');
      } catch (_) {}
      try {
        await db.rawQuery('PRAGMA journal_mode = WAL');
      } catch (_) {}
      try {
        await db.execute('PRAGMA synchronous = NORMAL');
      } catch (_) {}
      try {
        await db.execute('PRAGMA temp_store = MEMORY');
      } catch (_) {}
    },
    onCreate: (db, v) async {
      await db.execute('''CREATE TABLE conversations(
          id TEXT PRIMARY KEY,
          assistant_id TEXT NOT NULL,
          title TEXT NOT NULL DEFAULT '',
          pinned INTEGER NOT NULL DEFAULT 0,
          archived INTEGER NOT NULL DEFAULT 0,
          folder TEXT,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          preview TEXT NOT NULL DEFAULT '',
          search_text TEXT NOT NULL DEFAULT '',
          data TEXT NOT NULL)''');
      await db.execute('CREATE INDEX idx_conv_assistant ON conversations(assistant_id, updated_at DESC)');
      await db.execute('CREATE INDEX idx_conv_updated ON conversations(updated_at DESC)');
      await db.execute('''CREATE TABLE memories(
          id TEXT PRIMARY KEY,
          assistant_id TEXT,
          content TEXT NOT NULL,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL)''');
      await db.execute('''CREATE TABLE favorites(
          id TEXT PRIMARY KEY,
          conversation_id TEXT NOT NULL,
          message_id TEXT NOT NULL UNIQUE,
          snapshot TEXT NOT NULL,
          created_at INTEGER NOT NULL)''');
      await db.execute('''CREATE TABLE usage_stats(
          day TEXT NOT NULL,
          model_id TEXT NOT NULL,
          model_name TEXT NOT NULL DEFAULT '',
          source TEXT NOT NULL DEFAULT 'chat',
          requests INTEGER NOT NULL DEFAULT 0,
          input_tokens INTEGER NOT NULL DEFAULT 0,
          output_tokens INTEGER NOT NULL DEFAULT 0,
          cached_tokens INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(day, model_id, source))''');
      await db.execute('''CREATE TABLE app_launches(
          day TEXT PRIMARY KEY,
          launches INTEGER NOT NULL DEFAULT 0)''');
      await _createWorkTables(db);
    },
    onUpgrade: (db, oldVersion, newVersion) async {
      if (oldVersion < 2) {
        await db.execute('ALTER TABLE usage_stats RENAME TO usage_stats_v1');
        await db.execute('''CREATE TABLE usage_stats(
            day TEXT NOT NULL,
            model_id TEXT NOT NULL,
            model_name TEXT NOT NULL DEFAULT '',
            source TEXT NOT NULL DEFAULT 'chat',
            requests INTEGER NOT NULL DEFAULT 0,
            input_tokens INTEGER NOT NULL DEFAULT 0,
            output_tokens INTEGER NOT NULL DEFAULT 0,
            cached_tokens INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(day, model_id, source))''');
        await db.execute(
          '''INSERT INTO usage_stats(day, model_id, model_name, source, requests, input_tokens, output_tokens, cached_tokens)
            SELECT day, model_id, model_name, 'chat', requests, input_tokens, output_tokens, cached_tokens FROM usage_stats_v1''',
        );
        await db.execute('DROP TABLE usage_stats_v1');
        await db.execute('''CREATE TABLE app_launches(
            day TEXT PRIMARY KEY,
            launches INTEGER NOT NULL DEFAULT 0)''');
      }
      if (oldVersion < 3) {
        await _createWorkTables(db);
      }
      if (oldVersion < 4) {
        await _migrateWorkV4(db);
      }
      if (oldVersion < 5) {
        await _migrateV5(db);
      }
      if (oldVersion < 6) {
        await _migrateV6(db);
      }
    },
  );

  static Future<void> _createWorkTables(Database db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS work_nodes(
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL DEFAULT '',
      address TEXT NOT NULL DEFAULT '',
      port INTEGER NOT NULL DEFAULT 8443,
      use_tls INTEGER NOT NULL DEFAULT 1,
      spki_pin TEXT NOT NULL DEFAULT '',
      security_tier TEXT NOT NULL DEFAULT 'Tier-B',
      vault_mode TEXT NOT NULL DEFAULT 'machine_sealed',
      pack_version TEXT NOT NULL DEFAULT '',
      codex_version TEXT NOT NULL DEFAULT '',
      protocol_version INTEGER NOT NULL DEFAULT 1,
      sync_revision INTEGER NOT NULL DEFAULT 0,
      last_seen_at INTEGER,
      reasoning_effort TEXT NOT NULL DEFAULT 'high',
      execution_tier TEXT NOT NULL DEFAULT 'standard',
      meta_json TEXT NOT NULL DEFAULT '{}')''');
    await db.execute('''CREATE TABLE IF NOT EXISTS work_sessions(
      id TEXT PRIMARY KEY,
      node_id TEXT NOT NULL,
      workspace_path TEXT NOT NULL DEFAULT '',
      workspace_name TEXT NOT NULL DEFAULT '',
      git_branch TEXT NOT NULL DEFAULT '',
      title TEXT NOT NULL DEFAULT '',
      state TEXT NOT NULL DEFAULT 'idle',
      approval_policy TEXT NOT NULL DEFAULT 'ask',
      reasoning_effort TEXT NOT NULL DEFAULT 'high',
      execution_tier TEXT NOT NULL DEFAULT 'standard',
      model_ref TEXT NOT NULL DEFAULT '',
      engine_id TEXT NOT NULL DEFAULT 'codex-appserver',
      last_acked_seq INTEGER NOT NULL DEFAULT 0,
      unread_approvals INTEGER NOT NULL DEFAULT 0,
      pinned INTEGER NOT NULL DEFAULT 0,
      total_input_tokens INTEGER NOT NULL DEFAULT 0,
      total_output_tokens INTEGER NOT NULL DEFAULT 0,
      estimated_usd REAL NOT NULL DEFAULT 0,
      last_preview TEXT NOT NULL DEFAULT '',
      active_agent_count INTEGER NOT NULL DEFAULT 0,
      files_changed INTEGER NOT NULL DEFAULT 0,
      additions INTEGER NOT NULL DEFAULT 0,
      deletions INTEGER NOT NULL DEFAULT 0,
      last_completed_seq INTEGER NOT NULL DEFAULT 0,
      last_completed_at INTEGER NOT NULL DEFAULT 0,
      last_read_seq INTEGER NOT NULL DEFAULT 0,
      last_read_at INTEGER NOT NULL DEFAULT 0,
      has_history INTEGER,
      title_source TEXT NOT NULL DEFAULT '',
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      snapshot_json TEXT)''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_work_sessions_node ON work_sessions(node_id, pinned DESC, updated_at DESC)',
    );
    await db.execute('''CREATE TABLE IF NOT EXISTS work_events(
      session_id TEXT NOT NULL,
      seq INTEGER NOT NULL,
      event_id TEXT NOT NULL UNIQUE,
      proto INTEGER NOT NULL DEFAULT 1,
      node_id TEXT NOT NULL DEFAULT '',
      turn_id TEXT,
      item_id TEXT,
      type TEXT NOT NULL,
      ts_ms INTEGER NOT NULL,
      payload_json TEXT NOT NULL DEFAULT '{}',
      PRIMARY KEY(session_id, seq))''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_work_events_session_ts ON work_events(session_id, ts_ms)');
    await db.execute('''CREATE TABLE IF NOT EXISTS work_outbox(
      id TEXT PRIMARY KEY,
      session_id TEXT NOT NULL,
      node_id TEXT NOT NULL DEFAULT '',
      client_msg_id TEXT NOT NULL UNIQUE,
      kind TEXT NOT NULL,
      payload_json TEXT NOT NULL DEFAULT '{}',
      status TEXT NOT NULL DEFAULT 'pending',
      retry_count INTEGER NOT NULL DEFAULT 0,
      last_error TEXT,
      created_at INTEGER NOT NULL)''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_work_outbox_node_created ON work_outbox(node_id, created_at ASC)');
  }

  static Future<void> _migrateWorkV4(Database db) async {
    await _safeAddColumn(db, 'work_nodes', "reasoning_effort TEXT NOT NULL DEFAULT 'high'");
    await _safeAddColumn(db, 'work_nodes', "execution_tier TEXT NOT NULL DEFAULT 'standard'");
    await _safeAddColumn(db, 'work_sessions', "reasoning_effort TEXT NOT NULL DEFAULT 'high'");
    await _safeAddColumn(db, 'work_sessions', "execution_tier TEXT NOT NULL DEFAULT 'standard'");
    await _safeAddColumn(db, 'work_sessions', "workspace_name TEXT NOT NULL DEFAULT ''");
    await _safeAddColumn(db, 'work_sessions', "last_preview TEXT NOT NULL DEFAULT ''");
    await _safeAddColumn(db, 'work_sessions', 'active_agent_count INTEGER NOT NULL DEFAULT 0');
    await _safeAddColumn(db, 'work_sessions', 'files_changed INTEGER NOT NULL DEFAULT 0');
    await _safeAddColumn(db, 'work_sessions', 'additions INTEGER NOT NULL DEFAULT 0');
    await _safeAddColumn(db, 'work_sessions', 'deletions INTEGER NOT NULL DEFAULT 0');
  }

  static Future<void> _migrateV5(Database db) async {
    await _safeAddColumn(db, 'conversations', 'archived INTEGER NOT NULL DEFAULT 0');
    await _safeAddColumn(db, 'work_sessions', 'last_completed_seq INTEGER NOT NULL DEFAULT 0');
    await _safeAddColumn(db, 'work_sessions', 'last_completed_at INTEGER NOT NULL DEFAULT 0');
    await _safeAddColumn(db, 'work_sessions', 'last_read_seq INTEGER NOT NULL DEFAULT 0');
    await _safeAddColumn(db, 'work_sessions', 'last_read_at INTEGER NOT NULL DEFAULT 0');
  }

  static Future<void> _migrateV6(Database db) async {
    await _safeAddColumn(db, 'work_sessions', 'has_history INTEGER');
    await _safeAddColumn(db, 'work_sessions', "title_source TEXT NOT NULL DEFAULT ''");
  }

  static Future<void> _safeAddColumn(Database db, String table, String columnDef) async {
    try {
      await db.execute('ALTER TABLE $table ADD COLUMN $columnDef');
    } catch (e) {
      if (!e.toString().toLowerCase().contains('duplicate column')) rethrow;
    }
  }

  Future<void> close() => _db.close();

  // ---------------- conversations ----------------

  // Only setPinned and an explicit restore should change an existing pin.
  // A stream, title generator or editor can still hold a pre-toggle snapshot.
  Future<void> saveConversation(Conversation c) => _writeConversation(c, restorePin: false);

  Future<void> restoreConversation(Conversation c) => _writeConversation(c, restorePin: true);

  Future<void> _writeConversation(Conversation c, {required bool restorePin}) async {
    final msgs = c.currentMessages;
    final preview = msgs.isEmpty ? '' : msgs.last.text.replaceAll(RegExp(r'\s+'), ' ');
    // Keep the read and replace atomic, including on older Android SQLite.
    final pin = restorePin ? '?' : 'COALESCE((SELECT pinned FROM conversations WHERE id = ?), ?)';
    await _db.rawInsert(
      'INSERT OR REPLACE INTO conversations '
      '(id, assistant_id, title, pinned, archived, folder, created_at, updated_at, preview, search_text, data) '
      'VALUES (?, ?, ?, $pin, COALESCE((SELECT archived FROM conversations WHERE id = ?), 0), ?, ?, ?, ?, ?, ?)',
      [
        c.id,
        c.assistantId,
        c.title,
        if (!restorePin) c.id,
        c.pinned ? 1 : 0,
        c.id,
        c.folder,
        c.createdAt.millisecondsSinceEpoch,
        c.updatedAt.millisecondsSinceEpoch,
        preview.length > 160 ? preview.substring(0, 160) : preview,
        msgs.map((m) => m.text).join('\n'),
        jsonEncode(c.toJson()..remove('pinned')),
      ],
    );
  }

  // Old rows may also have a stale pin in the JSON. Use the same source of
  // truth as the drawer for both opening a conversation and exporting it.
  static Conversation _conversation(Map<String, Object?> row) {
    final data = jsonDecode(row['data'] as String) as Map<String, dynamic>;
    data['pinned'] = row['pinned'] == 1;
    return Conversation.fromJson(data);
  }

  Future<Conversation?> getConversation(String id) async {
    final rows = await _db.query(
      'conversations',
      columns: ['data', 'pinned'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : _conversation(rows.first);
  }

  Future<List<ConversationSummary>> listConversations({
    String? assistantId,
    int limit = 500,
    int offset = 0,
    bool includeArchived = false,
  }) async {
    final clauses = <String>[];
    final args = <Object?>[];
    if (assistantId != null) {
      clauses.add('assistant_id = ?');
      args.add(assistantId);
    }
    if (!includeArchived) {
      clauses.add('archived = 0');
    }
    final rows = await _db.query(
      'conversations',
      columns: ['id', 'assistant_id', 'title', 'pinned', 'archived', 'created_at', 'updated_at', 'preview', 'folder'],
      where: clauses.isEmpty ? null : clauses.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'pinned DESC, updated_at DESC',
      limit: limit,
      offset: offset,
    );
    return rows.map(_summary).toList();
  }

  Future<List<ConversationSummary>> listArchivedConversations({
    String? assistantId,
    int limit = 500,
    int offset = 0,
  }) async {
    final where = assistantId == null ? 'archived = 1' : 'assistant_id = ? AND archived = 1';
    final rows = await _db.query(
      'conversations',
      columns: ['id', 'assistant_id', 'title', 'pinned', 'archived', 'created_at', 'updated_at', 'preview', 'folder'],
      where: where,
      whereArgs: assistantId == null ? null : [assistantId],
      orderBy: 'pinned DESC, updated_at DESC',
      limit: limit,
      offset: offset,
    );
    return rows.map(_summary).toList();
  }

  Future<void> setConversationArchived(String id, bool archived) =>
      _db.update('conversations', {'archived': archived ? 1 : 0}, where: 'id = ?', whereArgs: [id]);

  ConversationSummary _summary(Map<String, Object?> r) => ConversationSummary(
    id: r['id'] as String,
    assistantId: r['assistant_id'] as String,
    title: r['title'] as String,
    pinned: (r['pinned'] as int) == 1,
    updatedAt: DateTime.fromMillisecondsSinceEpoch(r['updated_at'] as int),
    createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
    preview: r['preview'] as String,
    folder: r['folder'] as String?,
    archived: asInt(r['archived']) == 1,
  );

  Future<List<SearchHit>> search(
    String query, {
    String? assistantId,
    ConversationSearchSort sort = ConversationSearchSort.relevance,
    int limit = 100,
  }) async {
    final q = query.trim();
    if (q.isEmpty) return [];
    final like = '%${q.replaceAll('%', r'\%').replaceAll('_', r'\_')}%';
    final where = StringBuffer("(title LIKE ? ESCAPE '\\' OR search_text LIKE ? ESCAPE '\\')");
    final args = <Object?>[like, like];
    if (assistantId != null) {
      where.write(' AND assistant_id = ?');
      args.add(assistantId);
    }
    final ordering = switch (sort) {
      ConversationSearchSort.relevance => "CASE WHEN title LIKE ? ESCAPE '\\' THEN 0 ELSE 1 END, updated_at DESC",
      ConversationSearchSort.newest => 'updated_at DESC',
      ConversationSearchSort.oldest => 'updated_at ASC',
    };
    if (sort == ConversationSearchSort.relevance) args.add(like);
    args.add(limit);
    final rows = await _db.rawQuery(
      'SELECT id, title, search_text, updated_at FROM conversations WHERE $where ORDER BY $ordering LIMIT ?',
      args,
    );
    final lower = q.toLowerCase();
    return rows.map((r) {
      final text = r['search_text'] as String;
      final idx = text.toLowerCase().indexOf(lower);
      String snippet;
      if (idx < 0) {
        snippet = text.length > 80 ? text.substring(0, 80) : text;
      } else {
        final start = (idx - 30).clamp(0, text.length);
        final end = (idx + q.length + 50).clamp(0, text.length);
        snippet = '${start > 0 ? '…' : ''}${text.substring(start, end)}${end < text.length ? '…' : ''}';
      }
      return SearchHit(
        r['id'] as String,
        r['title'] as String,
        snippet.replaceAll(RegExp(r'\s+'), ' '),
        DateTime.fromMillisecondsSinceEpoch(r['updated_at'] as int),
      );
    }).toList();
  }

  Future<void> deleteConversation(String id) async {
    await _db.delete('conversations', where: 'id = ?', whereArgs: [id]);
    await _db.delete('favorites', where: 'conversation_id = ?', whereArgs: [id]);
  }

  /// Deep-copies conversation [id] (or [sourceOverride] when provided) into a
  /// brand-new unpinned conversation with fresh conversation/node/message IDs
  /// and isolated copies of any local attachment files stored under
  /// [AppPaths.files].
  ///
  /// When [upToNodeId] is provided, clones cleanly only up through that message
  /// node (inclusive), returning null if the node does not exist.
  Future<Conversation?> duplicateConversation(
    String id, {
    String? title,
    String? upToNodeId,
    String branchLabel = 'Branch',
    String emptyTitleFallback = '',
    Conversation? sourceOverride,
  }) async {
    final source = sourceOverride ?? await getConversation(id);
    if (source == null) return null;
    int? cutoffIndex;
    if (upToNodeId != null) {
      cutoffIndex = source.nodes.indexWhere((n) => n.id == upToNodeId);
      if (cutoffIndex < 0) return null;
    }
    final cloned = await _cloneConversation(
      source,
      title: title,
      cutoffIndex: cutoffIndex,
      branchLabel: branchLabel,
      emptyTitleFallback: emptyTitleFallback,
    );
    await saveConversation(cloned);
    return cloned;
  }

  static Future<Conversation> _cloneConversation(
    Conversation source, {
    String? title,
    int? cutoffIndex,
    required String branchLabel,
    required String emptyTitleFallback,
  }) async {
    final copiedFiles = <String, String>{};
    final sourceNodes = cutoffIndex == null ? source.nodes : source.nodes.take(cutoffIndex + 1).toList();
    final clonedNodes = <MessageNode>[];
    for (final node in sourceNodes) {
      final clonedMessages = <ChatMessage>[];
      for (final message in node.messages) {
        clonedMessages.add(await _cloneMessage(message, copiedFiles));
      }
      clonedNodes.add(
        MessageNode(
          id: newId(),
          messages: clonedMessages,
          selected: clonedMessages.isEmpty ? 0 : node.selected.clamp(0, clonedMessages.length - 1),
        ),
      );
    }
    final firstPreview = sourceNodes
        .map((n) => n.current.text.trim())
        .firstWhere((text) => text.isNotEmpty, orElse: () => '');
    final resolvedTitle =
        title ??
        formatBranchTitle(
          source.title,
          branchLabel: branchLabel,
          emptyTitleFallback: firstPreview.isNotEmpty ? firstPreview : emptyTitleFallback,
        );
    final now = DateTime.now();
    final timestamp = now.isAfter(source.updatedAt) ? now : source.updatedAt.add(const Duration(milliseconds: 1));
    final keepSuggestions = cutoffIndex == null || cutoffIndex == source.nodes.length - 1;
    return Conversation(
      id: newId(),
      assistantId: source.assistantId,
      title: resolvedTitle,
      nodes: clonedNodes,
      suggestions: keepSuggestions ? [...source.suggestions] : const [],
      pinned: false,
      createdAt: timestamp,
      updatedAt: timestamp,
      customSystemPrompt: source.customSystemPrompt,
      modelId: source.modelId,
      modeIds: {...source.modeIds},
      folder: source.folder,
    );
  }

  static Future<ChatMessage> _cloneMessage(ChatMessage source, Map<String, String> copiedFiles) async {
    final clonedParts = <Part>[];
    for (final part in source.parts) {
      final json = jsonDecode(jsonEncode(part.toJson())) as Map<String, dynamic>;
      final rawMeta = json['meta'];
      if (rawMeta is Map<String, dynamic> && rawMeta.containsKey('bookmarked')) {
        rawMeta.remove('bookmarked');
        if (rawMeta.isEmpty) json.remove('meta');
      }
      if (part is ImagePart) {
        json['url'] = await _cloneLocalAttachment(part.url, copiedFiles);
      } else if (part is DocumentPart) {
        json['path'] = await _cloneLocalAttachment(part.path, copiedFiles);
      }
      clonedParts.add(Part.fromJson(json) ?? part);
    }
    return ChatMessage(
      id: newId(),
      role: source.role,
      parts: clonedParts,
      createdAt: source.createdAt,
      modelId: source.modelId,
      modelName: source.modelName,
      usage: source.usage == null ? null : TokenUsage.fromJson(source.usage!.toJson()),
      finishedAt: source.finishedAt,
      error: source.error,
      translation: source.translation,
      interrupted: source.interrupted,
    );
  }

  static Future<String> _cloneLocalAttachment(String stored, Map<String, String> copiedFiles) async {
    if (stored.isEmpty ||
        stored.startsWith('http://') ||
        stored.startsWith('https://') ||
        stored.startsWith('data:') ||
        stored.startsWith('asset:')) {
      return stored;
    }
    final cached = copiedFiles[stored];
    if (cached != null) return cached;
    try {
      final filesRoot = p.normalize(p.absolute(AppPaths.files.path));
      final absPath = p.normalize(p.absolute(AppPaths.resolve(stored)));
      if (!p.isWithin(filesRoot, absPath)) return stored;
      final sourceFile = File(absPath);
      if (!await sourceFile.exists()) return stored;
      final rawExt = p.extension(absPath).replaceFirst('.', '').toLowerCase();
      final ext = rawExt.isEmpty || rawExt.length > 8 ? 'bin' : rawExt;
      File dest;
      do {
        final name = '${DateTime.now().millisecondsSinceEpoch}_${randomHex(4)}.$ext';
        dest = File(p.join(AppPaths.files.path, name));
      } while (await dest.exists());
      await sourceFile.copy(dest.path);
      final relative = AppPaths.toRelative(dest.path);
      copiedFiles[stored] = relative;
      return relative;
    } catch (_) {
      return stored;
    }
  }

  /// Formats a clean, non-stacking branched conversation title.
  static String formatBranchTitle(String originalTitle, {required String branchLabel, String emptyTitleFallback = ''}) {
    final raw = originalTitle.trim().isNotEmpty ? originalTitle.trim() : emptyTitleFallback.trim();
    if (raw.isEmpty) return '';
    final collapsed = raw.replaceAll(RegExp(r'\s+'), ' ');
    final base = collapsed.length > 60 ? '${collapsed.substring(0, 60).trimRight()}…' : collapsed;
    final suffixPattern = RegExp(r'^(.*?)\s*\((?:分支|Branch)(?:\s+(\d+))?\)$');
    final match = suffixPattern.firstMatch(base);
    if (match != null) {
      final root = match.group(1)!.trim();
      final current = int.tryParse(match.group(2) ?? '') ?? 1;
      return '$root ($branchLabel ${current + 1})';
    }
    return '$base ($branchLabel)';
  }

  Future<void> deleteConversationsOf(String assistantId) =>
      _db.delete('conversations', where: 'assistant_id = ? AND pinned = 0', whereArgs: [assistantId]);

  Future<void> setPinned(String id, bool pinned) =>
      _db.update('conversations', {'pinned': pinned ? 1 : 0}, where: 'id = ?', whereArgs: [id]);

  Future<int> conversationCount() async =>
      Sqflite.firstIntValue(await _db.rawQuery('SELECT COUNT(*) FROM conversations')) ?? 0;

  /// Counts every stored message, including alternate branches.
  Future<int> messageCount() async {
    final rows = await _db.query('conversations', columns: ['data', 'pinned']);
    var count = 0;
    for (final row in rows) {
      final conversation = _conversation(row);
      count += conversation.nodes.fold<int>(0, (sum, node) => sum + node.messages.length);
    }
    return count;
  }

  Future<void> recordAppLaunch() async {
    final day = _day(DateTime.now());
    await _db.rawInsert(
      'INSERT INTO app_launches(day, launches) VALUES(?, 1) '
      'ON CONFLICT(day) DO UPDATE SET launches = launches + 1',
      [day],
    );
  }

  Future<int> appLaunchCount() async =>
      Sqflite.firstIntValue(await _db.rawQuery('SELECT COALESCE(SUM(launches), 0) FROM app_launches')) ?? 0;

  /// Recent conversation titles for the "recent chats" context feature.
  Future<List<ConversationSummary>> recent(String assistantId, {String? excludeId, int limit = 10}) async {
    final rows = await _db.query(
      'conversations',
      columns: ['id', 'assistant_id', 'title', 'pinned', 'archived', 'created_at', 'updated_at', 'preview', 'folder'],
      where: excludeId == null ? 'assistant_id = ? AND archived = 0' : 'assistant_id = ? AND id != ? AND archived = 0',
      whereArgs: excludeId == null ? [assistantId] : [assistantId, excludeId],
      orderBy: 'updated_at DESC',
      limit: limit,
    );
    return rows.map(_summary).toList();
  }

  Stream<Conversation> allConversations() async* {
    const page = 50;
    var offset = 0;
    while (true) {
      final rows = await _db.query(
        'conversations',
        columns: ['data', 'pinned'],
        orderBy: 'created_at',
        limit: page,
        offset: offset,
      );
      if (rows.isEmpty) break;
      for (final r in rows) {
        yield _conversation(r);
      }
      offset += page;
    }
  }

  // ---------------- memories ----------------

  Future<List<MemoryItem>> memories({String? assistantId, bool global = false}) async {
    final rows = await _db.query(
      'memories',
      where: global ? 'assistant_id IS NULL' : 'assistant_id = ?',
      whereArgs: global ? null : [assistantId],
      orderBy: 'updated_at DESC',
    );
    return rows
        .map(
          (r) => MemoryItem(
            id: r['id'] as String,
            assistantId: r['assistant_id'] as String?,
            content: r['content'] as String,
            createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
            updatedAt: DateTime.fromMillisecondsSinceEpoch(r['updated_at'] as int),
          ),
        )
        .toList();
  }

  Future<List<MemoryItem>> allMemories() async {
    final rows = await _db.query('memories', orderBy: 'updated_at DESC');
    return rows
        .map(
          (r) => MemoryItem(
            id: r['id'] as String,
            assistantId: r['assistant_id'] as String?,
            content: r['content'] as String,
            createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
            updatedAt: DateTime.fromMillisecondsSinceEpoch(r['updated_at'] as int),
          ),
        )
        .toList();
  }

  Future<void> saveMemory(MemoryItem m) => _db.insert('memories', {
    'id': m.id,
    'assistant_id': m.assistantId,
    'content': m.content,
    'created_at': m.createdAt.millisecondsSinceEpoch,
    'updated_at': m.updatedAt.millisecondsSinceEpoch,
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<void> deleteMemory(String id) => _db.delete('memories', where: 'id = ?', whereArgs: [id]);

  // ---------------- favorites ----------------

  Future<void> addFavorite(FavoriteItem f) => _db.insert('favorites', {
    'id': f.id,
    'conversation_id': f.conversationId,
    'message_id': f.messageId,
    'snapshot': f.snapshot,
    'created_at': f.createdAt.millisecondsSinceEpoch,
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<void> addFavoriteMessage(Conversation c, ChatMessage m) => addFavorite(
    FavoriteItem(
      conversationId: c.id,
      messageId: m.id,
      snapshot: jsonEncode({'title': c.title, 'assistantId': c.assistantId, 'message': m.toJson()}),
    ),
  );

  Future<void> removeFavorite(String messageId) =>
      _db.delete('favorites', where: 'message_id = ?', whereArgs: [messageId]);

  Future<Set<String>> favoriteMessageIds() async {
    final rows = await _db.query('favorites', columns: ['message_id']);
    return rows.map((r) => r['message_id'] as String).toSet();
  }

  Future<List<FavoriteItem>> favorites() async {
    final rows = await _db.query('favorites', orderBy: 'created_at DESC');
    return rows
        .map(
          (r) => FavoriteItem(
            id: r['id'] as String,
            conversationId: r['conversation_id'] as String,
            messageId: r['message_id'] as String,
            snapshot: r['snapshot'] as String,
            createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
          ),
        )
        .toList();
  }

  /// Returns true when any part of [message] carries `meta['bookmarked'] == true`.
  static bool isMessageBookmarkedMeta(ChatMessage message) {
    for (final part in message.parts) {
      final meta = switch (part) {
        TextPart(:final meta) => meta,
        ImagePart(:final meta) => meta,
        DocumentPart(:final meta) => meta,
        ReasoningPart(:final meta) => meta,
        ToolPart(:final meta) => meta,
        ServerToolPart(:final meta) => meta,
        CitationsPart() => null,
      };
      if (meta?['bookmarked'] == true) return true;
    }
    return false;
  }

  /// Returns a copy of [message] with `meta['bookmarked']` set or cleared cleanly
  /// inside the existing message JSON without breaking schema compatibility.
  static ChatMessage withMessageBookmarkedMeta(ChatMessage message, bool bookmarked) {
    if (message.parts.isEmpty) {
      if (!bookmarked) return message;
      return message.copyWith(
        parts: const [
          TextPart('', meta: {'bookmarked': true}),
        ],
      );
    }
    var targetIndex = message.parts.indexWhere((p) => p is TextPart);
    if (targetIndex < 0) {
      targetIndex = message.parts.indexWhere((p) => p is! CitationsPart);
    }
    if (targetIndex < 0) return message;

    final updatedParts = <Part>[];
    for (var i = 0; i < message.parts.length; i++) {
      final part = message.parts[i];
      if (part is CitationsPart) {
        updatedParts.add(part);
        continue;
      }
      final json = jsonDecode(jsonEncode(part.toJson())) as Map<String, dynamic>;
      final rawMeta = json['meta'];
      final meta = rawMeta is Map ? Map<String, dynamic>.from(rawMeta) : <String, dynamic>{};
      if (bookmarked && i == targetIndex) {
        meta['bookmarked'] = true;
      } else {
        meta.remove('bookmarked');
      }
      if (meta.isEmpty) {
        json.remove('meta');
      } else {
        json['meta'] = meta;
      }
      updatedParts.add(Part.fromJson(json) ?? part);
    }
    return message.copyWith(parts: updatedParts);
  }

  /// Toggles bookmark state for [messageId] in [conversationId], storing
  /// `bookmarked: true` in the message's `meta` JSON and keeping the `favorites`
  /// index table synchronized so backups and queries stay fast and lossless.
  Future<bool> toggleMessageBookmark(
    String conversationId,
    String messageId, {
    Conversation? liveConversation,
    String? nodeId,
    ChatMessage? messageOverride,
  }) async {
    final stored = await getConversation(conversationId);
    final source = liveConversation ?? stored;
    MessageNode? foundNode;
    int foundNodeIndex = -1;
    ChatMessage? foundMessage;
    int foundMsgIndex = -1;

    if (source != null) {
      for (var i = 0; i < source.nodes.length; i++) {
        final node = source.nodes[i];
        final msgIdx = node.messages.indexWhere((m) => m.id == messageId);
        if (msgIdx >= 0) {
          foundNode = node;
          foundNodeIndex = i;
          foundMessage = node.messages[msgIdx];
          foundMsgIndex = msgIdx;
          break;
        }
      }
    }
    final targetMessage = foundMessage ?? messageOverride;
    final favIds = await favoriteMessageIds();
    final currentlyBookmarked =
        favIds.contains(messageId) || (targetMessage != null && isMessageBookmarkedMeta(targetMessage));
    final nextBookmarked = !currentlyBookmarked;

    ChatMessage? updatedMessage;
    if (targetMessage != null) {
      updatedMessage = withMessageBookmarkedMeta(targetMessage, nextBookmarked);
    }

    if (source != null && foundNode != null && foundNodeIndex >= 0 && foundMsgIndex >= 0 && updatedMessage != null) {
      final nextMessages = [...foundNode.messages];
      nextMessages[foundMsgIndex] = updatedMessage;
      final nextNodes = [...source.nodes];
      nextNodes[foundNodeIndex] = foundNode.copyWith(messages: nextMessages);
      final updatedConv = source.copyWith(nodes: nextNodes);
      if (stored != null || liveConversation != null) {
        await saveConversation(updatedConv);
      }
    }

    if (nextBookmarked && updatedMessage != null) {
      await addFavorite(
        FavoriteItem(
          conversationId: conversationId,
          messageId: messageId,
          snapshot: jsonEncode({
            'title': source?.title ?? '',
            'assistantId': source?.assistantId ?? '',
            'nodeId': foundNode?.id ?? nodeId ?? '',
            'bookmarked': true,
            'message': updatedMessage.toJson(),
          }),
        ),
      );
    } else if (!nextBookmarked) {
      await removeFavorite(messageId);
    }
    return nextBookmarked;
  }

  /// Lists all bookmarked messages (unified across the `favorites` index and any
  /// message carrying `meta['bookmarked'] == true`), optionally filtered by [query].
  Future<List<BookmarkedMessageEntry>> listBookmarkedMessages({String? query}) async {
    final entries = <BookmarkedMessageEntry>[];
    final seenMessageIds = <String>{};

    final favRows = await favorites();
    for (final fav in favRows) {
      final snap = asMap(tryJsonDecode(fav.snapshot));
      final msgJson = asMap(snap['message']);
      if (msgJson.isEmpty) continue;
      final msg = ChatMessage.fromJson(msgJson);
      seenMessageIds.add(fav.messageId);
      entries.add(
        BookmarkedMessageEntry(
          conversationId: fav.conversationId,
          conversationTitle: asStr(snap['title']),
          assistantId: asStr(snap['assistantId']),
          nodeId: asStr(snap['nodeId']),
          message: msg,
          bookmarkedAt: fav.createdAt,
        ),
      );
    }

    // Also include any message carrying meta['bookmarked'] == true not yet indexed.
    await for (final conv in allConversations()) {
      for (final node in conv.nodes) {
        for (final msg in node.messages) {
          if (seenMessageIds.contains(msg.id)) continue;
          if (!isMessageBookmarkedMeta(msg)) continue;
          seenMessageIds.add(msg.id);
          entries.add(
            BookmarkedMessageEntry(
              conversationId: conv.id,
              conversationTitle: conv.title,
              assistantId: conv.assistantId,
              nodeId: node.id,
              message: msg,
              bookmarkedAt: msg.createdAt,
            ),
          );
        }
      }
    }

    entries.sort((a, b) => b.bookmarkedAt.compareTo(a.bookmarkedAt));
    final q = query?.trim().toLowerCase() ?? '';
    if (q.isEmpty) return entries;
    return entries.where((e) {
      return e.message.text.toLowerCase().contains(q) || e.conversationTitle.toLowerCase().contains(q);
    }).toList();
  }

  Future<int> bookmarkedCount() async => (await listBookmarkedMessages()).length;

  // ---------------- usage stats ----------------

  Future<void> recordUsage(
    String modelId,
    String modelName,
    int input,
    int output,
    int cached, {
    String source = 'chat',
  }) async {
    final now = DateTime.now();
    final day = _day(now);
    await _db.rawInsert(
      'INSERT INTO usage_stats(day, model_id, model_name, source, requests, input_tokens, output_tokens, cached_tokens) '
      'VALUES(?, ?, ?, ?, 1, ?, ?, ?) ON CONFLICT(day, model_id, source) DO UPDATE SET '
      'requests = requests + 1, input_tokens = input_tokens + excluded.input_tokens, '
      'output_tokens = output_tokens + excluded.output_tokens, cached_tokens = cached_tokens + excluded.cached_tokens, '
      'model_name = excluded.model_name',
      [day, modelId, modelName, source, input, output, cached],
    );
  }

  Future<List<Map<String, Object?>>> usageByDay({int? days = 30}) {
    final from = days == null ? null : _day(DateTime.now().subtract(Duration(days: days - 1)));
    return _db.rawQuery(
      'SELECT day, SUM(requests) AS requests, SUM(input_tokens) AS input, SUM(output_tokens) AS output, '
      'SUM(cached_tokens) AS cached FROM usage_stats ${from == null ? '' : 'WHERE day >= ?'} GROUP BY day ORDER BY day',
      from == null ? null : [from],
    );
  }

  Future<List<Map<String, Object?>>> usageByModel({int? days}) {
    final from = days == null ? null : _day(DateTime.now().subtract(Duration(days: days - 1)));
    return _db.rawQuery(
      'SELECT model_id, MAX(model_name) AS name, SUM(requests) AS requests, SUM(input_tokens) AS input, '
      'SUM(output_tokens) AS output, SUM(cached_tokens) AS cached FROM usage_stats '
      '${from == null ? '' : 'WHERE day >= ?'} GROUP BY model_id ORDER BY input + output DESC',
      from == null ? null : [from],
    );
  }

  Future<List<Map<String, Object?>>> usageBySource({int? days}) {
    final from = days == null ? null : _day(DateTime.now().subtract(Duration(days: days - 1)));
    return _db.rawQuery(
      'SELECT source, SUM(requests) AS requests, SUM(input_tokens) AS input, SUM(output_tokens) AS output, '
      'SUM(cached_tokens) AS cached FROM usage_stats ${from == null ? '' : 'WHERE day >= ?'} '
      'GROUP BY source ORDER BY input + output DESC',
      from == null ? null : [from],
    );
  }

  Future<List<Map<String, Object?>>> rawUsage() => _db.query('usage_stats');

  Future<UsageStatistics> usageStatistics() async {
    // One read transaction keeps totals, rankings and the heatmap consistent
    // even when a background title/suggestion completes while opening the page.
    return _db.transaction(
      (txn) async => UsageStatistics.fromStorage(
        now: DateTime.now(),
        usageRows: await txn.query('usage_stats'),
        conversations: (await txn.query('conversations', columns: ['data', 'pinned'])).map(_conversation).toList(),
        launchRows: await txn.query('app_launches'),
      ),
    );
  }

  Future<List<Map<String, Object?>>> rawAppLaunches() => _db.query('app_launches');

  Future<void> importAppLaunches(List<Map<String, dynamic>> rows) async {
    final batch = _db.batch();
    for (final row in rows) {
      batch.insert('app_launches', row, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  Future<void> importUsage(List<Map<String, dynamic>> rows) async {
    final batch = _db.batch();
    for (final r in rows) {
      batch.insert('usage_stats', r, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  // ---------------- work mode ----------------

  Future<void> saveWorkNode(WorkNode node) => _db.insert('work_nodes', {
    'id': node.id,
    'name': node.name,
    'address': node.address,
    'port': node.port,
    'use_tls': node.useTls ? 1 : 0,
    'spki_pin': node.spkiPin,
    'security_tier': node.securityTier.wire,
    'vault_mode': node.vaultMode,
    'pack_version': node.packVersion,
    'codex_version': node.codexVersion,
    'protocol_version': node.protocolVersion,
    'sync_revision': node.syncRevision,
    'last_seen_at': node.lastSeenAt?.millisecondsSinceEpoch,
    'reasoning_effort': node.defaultReasoningEffort.wire,
    'execution_tier': node.defaultExecutionTier.wire,
    'meta_json': jsonEncode(node.toJson(withSecrets: false)),
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<WorkNode?> getWorkNode(String id) async {
    final rows = await _db.query('work_nodes', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _workNodeFromRow(rows.first);
  }

  Future<List<WorkNode>> listWorkNodes() async {
    final rows = await _db.query('work_nodes', orderBy: 'name COLLATE NOCASE ASC');
    return rows.map(_workNodeFromRow).toList();
  }

  Future<void> deleteWorkNode(String id) async {
    await _db.transaction((txn) async {
      final sessionRows = await txn.query('work_sessions', columns: ['id'], where: 'node_id = ?', whereArgs: [id]);
      for (final row in sessionRows) {
        final sid = row['id'] as String;
        await txn.delete('work_events', where: 'session_id = ?', whereArgs: [sid]);
        await txn.delete('work_outbox', where: 'session_id = ?', whereArgs: [sid]);
      }
      await txn.delete('work_outbox', where: 'node_id = ?', whereArgs: [id]);
      await txn.delete('work_sessions', where: 'node_id = ?', whereArgs: [id]);
      await txn.delete('work_nodes', where: 'id = ?', whereArgs: [id]);
    });
  }

  static WorkNode _workNodeFromRow(Map<String, Object?> row) {
    final meta = asMap(tryJsonDecode(asStr(row['meta_json'], '{}')));
    return WorkNode.fromJson({
      ...meta,
      'id': row['id'],
      'name': row['name'],
      'address': row['address'],
      'port': row['port'],
      'useTls': (row['use_tls'] as int? ?? 1) == 1,
      'spkiPin': row['spki_pin'],
      'securityTier': row['security_tier'],
      'vaultMode': row['vault_mode'],
      'packVersion': row['pack_version'],
      'codexVersion': row['codex_version'],
      'protocolVersion': row['protocol_version'],
      'syncRevision': row['sync_revision'],
      'lastSeenAt': row['last_seen_at'],
      'defaultReasoningEffort': row['reasoning_effort'] ?? meta['defaultReasoningEffort'],
      'defaultExecutionTier': row['execution_tier'] ?? meta['defaultExecutionTier'],
    });
  }

  Future<void> saveWorkSession(WorkSession session) => _db.insert('work_sessions', {
    'id': session.id,
    'node_id': session.nodeId,
    'workspace_path': session.workspacePath,
    'workspace_name': session.workspaceName,
    'git_branch': session.gitBranch,
    'title': session.title,
    'state': session.state.wire,
    'approval_policy': session.approvalPolicy.wire,
    'reasoning_effort': session.reasoningEffort.wire,
    'execution_tier': session.executionTier.wire,
    'model_ref': session.modelRef,
    'engine_id': session.engineId,
    'last_acked_seq': session.lastAckedSeq,
    'unread_approvals': session.unreadApprovals,
    'pinned': session.pinned ? 1 : 0,
    'total_input_tokens': session.totalInputTokens,
    'total_output_tokens': session.totalOutputTokens,
    'estimated_usd': session.estimatedUsd,
    'last_preview': session.lastPreview,
    'active_agent_count': session.activeAgentCount,
    'files_changed': session.filesChanged,
    'additions': session.additions,
    'deletions': session.deletions,
    'last_completed_seq': session.lastCompletedSeq,
    'last_completed_at': session.lastCompletedAtMs,
    'last_read_seq': session.lastReadSeq,
    'last_read_at': session.lastReadAtMs,
    'has_history': session.hasHistory == null ? null : (session.hasHistory! ? 1 : 0),
    'title_source': session.titleSource,
    'created_at': session.createdAt.millisecondsSinceEpoch,
    'updated_at': session.updatedAt.millisecondsSinceEpoch,
    'snapshot_json': session.snapshotJson,
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<WorkSession?> getWorkSession(String id) async {
    final rows = await _db.query('work_sessions', where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isEmpty ? null : _workSessionFromRow(rows.first);
  }

  Future<List<WorkSession>> listWorkSessions({String? nodeId, int limit = 500}) async {
    final rows = await _db.query(
      'work_sessions',
      where: nodeId == null ? null : 'node_id = ?',
      whereArgs: nodeId == null ? null : [nodeId],
      orderBy: 'pinned DESC, updated_at DESC',
      limit: limit,
    );
    return rows.map(_workSessionFromRow).toList();
  }

  Future<void> deleteWorkSession(String id) async {
    await _db.transaction((txn) async {
      await txn.delete('work_events', where: 'session_id = ?', whereArgs: [id]);
      await txn.delete('work_outbox', where: 'session_id = ?', whereArgs: [id]);
      await txn.delete('work_sessions', where: 'id = ?', whereArgs: [id]);
    });
  }

  Future<void> setWorkSessionPinned(String id, bool pinned) =>
      _db.update('work_sessions', {'pinned': pinned ? 1 : 0}, where: 'id = ?', whereArgs: [id]);

  Future<void> updateWorkSessionLastSeq(String id, int lastAckedSeq) => _db.update(
    'work_sessions',
    {'last_acked_seq': lastAckedSeq, 'updated_at': DateTime.now().millisecondsSinceEpoch},
    where: 'id = ?',
    whereArgs: [id],
  );

  static WorkSession _workSessionFromRow(Map<String, Object?> row) => WorkSession(
    id: row['id'] as String,
    nodeId: row['node_id'] as String,
    workspacePath: asStr(row['workspace_path']),
    workspaceName: asStr(row['workspace_name']),
    gitBranch: asStr(row['git_branch']),
    title: asStr(row['title']),
    state: WorkSessionState.fromWire(row['state']),
    approvalPolicy: WorkApprovalPolicy.fromWire(row['approval_policy']),
    reasoningEffort: WorkReasoningEffort.fromWire(row['reasoning_effort']),
    executionTier: WorkExecutionTier.fromWire(row['execution_tier']),
    modelRef: asStr(row['model_ref']),
    engineId: asStr(row['engine_id'], 'codex-appserver'),
    lastAckedSeq: asInt(row['last_acked_seq']),
    unreadApprovals: asInt(row['unread_approvals']),
    pinned: asInt(row['pinned']) == 1,
    totalInputTokens: asInt(row['total_input_tokens']),
    totalOutputTokens: asInt(row['total_output_tokens']),
    estimatedUsd: asDouble(row['estimated_usd']),
    lastPreview: asStr(row['last_preview']),
    activeAgentCount: asInt(row['active_agent_count']),
    filesChanged: asInt(row['files_changed']),
    additions: asInt(row['additions']),
    deletions: asInt(row['deletions']),
    lastCompletedSeq: asInt(row['last_completed_seq']),
    lastCompletedAtMs: asInt(row['last_completed_at']),
    lastReadSeq: asInt(row['last_read_seq']),
    lastReadAtMs: asInt(row['last_read_at']),
    hasHistory: row['has_history'] == null ? null : asInt(row['has_history']) == 1,
    titleSource: asStr(row['title_source']),
    createdAt: DateTime.fromMillisecondsSinceEpoch(asInt(row['created_at'])),
    updatedAt: DateTime.fromMillisecondsSinceEpoch(asInt(row['updated_at'])),
    snapshotJson: row['snapshot_json'] as String?,
  );

  Future<void> insertWorkEvent(WorkEvent event) => insertWorkEvents([event]);

  Future<void> insertWorkEvents(List<WorkEvent> events) async {
    if (events.isEmpty) return;
    final batch = _db.batch();
    for (final event in events) {
      batch.insert('work_events', {
        'session_id': event.sessionId,
        'seq': event.seq,
        'event_id': event.eventId,
        'proto': event.proto,
        'node_id': event.nodeId,
        'turn_id': event.turnId,
        'item_id': event.itemId,
        'type': event.type,
        'ts_ms': event.tsMs,
        'payload_json': jsonEncode(event.payload),
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }

  Future<void> replaceWorkEvents(String sessionId, List<WorkEvent> events) async {
    await _db.transaction((txn) async {
      await txn.delete('work_events', where: 'session_id = ?', whereArgs: [sessionId]);
      final batch = txn.batch();
      for (final event in events) {
        batch.insert('work_events', {
          'session_id': event.sessionId,
          'seq': event.seq,
          'event_id': event.eventId,
          'proto': event.proto,
          'node_id': event.nodeId,
          'turn_id': event.turnId,
          'item_id': event.itemId,
          'type': event.type,
          'ts_ms': event.tsMs,
          'payload_json': jsonEncode(event.payload),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
  }

  Future<List<WorkEvent>> listWorkEvents(String sessionId, {int afterSeq = 0, int? limit}) async {
    final rows = await _db.query(
      'work_events',
      where: 'session_id = ? AND seq > ?',
      whereArgs: [sessionId, afterSeq],
      orderBy: 'seq ASC',
      limit: limit,
    );
    return rows.map(_workEventFromRow).toList();
  }

  Future<int> maxWorkEventSeq(String sessionId) async =>
      Sqflite.firstIntValue(
        await _db.rawQuery('SELECT COALESCE(MAX(seq), 0) FROM work_events WHERE session_id = ?', [sessionId]),
      ) ??
      0;

  Future<void> deleteWorkEvents(String sessionId) =>
      _db.delete('work_events', where: 'session_id = ?', whereArgs: [sessionId]);

  static WorkEvent _workEventFromRow(Map<String, Object?> row) => WorkEvent(
    proto: asInt(row['proto'], 1),
    eventId: asStr(row['event_id']),
    nodeId: asStr(row['node_id']),
    sessionId: asStr(row['session_id']),
    turnId: row['turn_id'] as String?,
    itemId: row['item_id'] as String?,
    seq: asInt(row['seq']),
    tsMs: asInt(row['ts_ms']),
    type: asStr(row['type']),
    payload: asMap(tryJsonDecode(asStr(row['payload_json'], '{}'))),
  );

  Future<void> enqueueWorkOutbox(WorkOutboxItem item) => _db.insert('work_outbox', {
    'id': item.id,
    'session_id': item.sessionId,
    'node_id': item.nodeId,
    'client_msg_id': item.clientMsgId,
    'kind': item.kind,
    'payload_json': jsonEncode(item.payload),
    'status': item.status,
    'retry_count': item.retryCount,
    'last_error': item.lastError,
    'created_at': item.createdAtMs,
  }, conflictAlgorithm: ConflictAlgorithm.ignore);

  Future<List<WorkOutboxItem>> listWorkOutbox({String? nodeId, String? sessionId, String? status}) async {
    final clauses = <String>[];
    final args = <Object?>[];
    if (nodeId != null) {
      clauses.add('node_id = ?');
      args.add(nodeId);
    }
    if (sessionId != null) {
      clauses.add('session_id = ?');
      args.add(sessionId);
    }
    if (status != null) {
      clauses.add('status = ?');
      args.add(status);
    }
    final rows = await _db.query(
      'work_outbox',
      where: clauses.isEmpty ? null : clauses.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'created_at ASC',
    );
    return rows.map(_workOutboxFromRow).toList();
  }

  Future<void> updateWorkOutboxStatus(String id, {required String status, int? retryCount, String? lastError}) =>
      _db.update(
        'work_outbox',
        {'status': status, 'retry_count': ?retryCount, 'last_error': lastError},
        where: 'id = ?',
        whereArgs: [id],
      );

  Future<void> incrementWorkOutboxRetry(String id, {String? lastError, String status = 'pending'}) => _db.rawUpdate(
    'UPDATE work_outbox SET retry_count = retry_count + 1, status = ?, last_error = ? WHERE id = ?',
    [status, lastError, id],
  );

  Future<void> deleteWorkOutboxItem(String id) => _db.delete('work_outbox', where: 'id = ?', whereArgs: [id]);

  Future<void> deleteWorkOutboxByClientMsgId(String clientMsgId) =>
      _db.delete('work_outbox', where: 'client_msg_id = ?', whereArgs: [clientMsgId]);

  Future<void> clearWorkOutbox({String? nodeId, String? sessionId}) {
    if (nodeId != null && sessionId != null) {
      return _db.delete('work_outbox', where: 'node_id = ? AND session_id = ?', whereArgs: [nodeId, sessionId]);
    }
    if (nodeId != null) return _db.delete('work_outbox', where: 'node_id = ?', whereArgs: [nodeId]);
    if (sessionId != null) return _db.delete('work_outbox', where: 'session_id = ?', whereArgs: [sessionId]);
    return _db.delete('work_outbox');
  }

  static WorkOutboxItem _workOutboxFromRow(Map<String, Object?> row) => WorkOutboxItem(
    id: asStr(row['id']),
    sessionId: asStr(row['session_id']),
    nodeId: asStr(row['node_id']),
    clientMsgId: asStr(row['client_msg_id']),
    kind: asStr(row['kind']),
    payload: asMap(tryJsonDecode(asStr(row['payload_json'], '{}'))),
    status: asStr(row['status'], 'pending'),
    retryCount: asInt(row['retry_count']),
    lastError: row['last_error'] as String?,
    createdAtMs: asInt(row['created_at']),
  );

  // ---------------- storage maintenance ----------------

  Future<List<ConversationStorageEntry>> conversationStorageEntries() async {
    final rows = await _db.rawQuery(
      'SELECT id, assistant_id, title, pinned, updated_at, data, LENGTH(CAST(data AS BLOB)) AS bytes '
      'FROM conversations ORDER BY pinned DESC, updated_at DESC',
    );
    final entries = <ConversationStorageEntry>[];
    for (final row in rows) {
      final rawData = asStr(row['data']);
      var count = 0;
      final decoded = tryJsonDecode(rawData);
      if (decoded is Map) {
        final conv = Conversation.fromJson(asMap(decoded));
        count = conv.nodes.fold<int>(0, (sum, node) => sum + node.messages.length);
      }
      final bytes = asInt(row['bytes'], utf8.encode(rawData).length);
      entries.add(
        ConversationStorageEntry(
          id: asStr(row['id']),
          assistantId: asStr(row['assistant_id']),
          title: asStr(row['title']),
          pinned: asInt(row['pinned']) == 1,
          updatedAt: DateTime.fromMillisecondsSinceEpoch(asInt(row['updated_at'])),
          messageCount: count,
          bytes: bytes,
        ),
      );
    }
    return entries;
  }

  Future<int> deleteConversationsBulk(List<String> ids) async {
    final unique = <String>{
      for (final raw in ids)
        if (raw.trim().isNotEmpty) raw.trim(),
    }.toList();
    if (unique.isEmpty) return 0;

    return _db.transaction((txn) async {
      var deleted = 0;
      const chunkSize = 200;
      for (var i = 0; i < unique.length; i += chunkSize) {
        final end = i + chunkSize < unique.length ? i + chunkSize : unique.length;
        final chunk = unique.sublist(i, end);
        final placeholders = List.filled(chunk.length, '?').join(',');
        await txn.delete('favorites', where: 'conversation_id IN ($placeholders)', whereArgs: chunk);
        deleted += await txn.delete('conversations', where: 'id IN ($placeholders)', whereArgs: chunk);
      }
      return deleted;
    });
  }

  Future<int> deleteEmptyConversations() async {
    final rows = await _db.query('conversations', columns: ['id', 'data'], where: 'pinned = 0');
    final emptyIds = <String>[];
    for (final row in rows) {
      final decoded = tryJsonDecode(asStr(row['data']));
      if (decoded is! Map) continue;
      final conv = Conversation.fromJson(asMap(decoded));
      final count = conv.nodes.fold<int>(0, (sum, node) => sum + node.messages.length);
      if (count == 0) {
        emptyIds.add(asStr(row['id']));
      }
    }
    return deleteConversationsBulk(emptyIds);
  }

  Future<int> deleteConversationsOlderThan(DateTime cutoff, {bool keepPinned = true}) async {
    final where = keepPinned ? 'updated_at < ? AND pinned = 0' : 'updated_at < ?';
    final rows = await _db.query(
      'conversations',
      columns: ['id'],
      where: where,
      whereArgs: [cutoff.millisecondsSinceEpoch],
    );
    final ids = rows.map((r) => asStr(r['id'])).toList();
    return deleteConversationsBulk(ids);
  }

  Future<({int nodes, int sessions, int events, int outbox})> workCacheRowCounts() async {
    final nodes = Sqflite.firstIntValue(await _db.rawQuery('SELECT COUNT(*) FROM work_nodes')) ?? 0;
    final sessions = Sqflite.firstIntValue(await _db.rawQuery('SELECT COUNT(*) FROM work_sessions')) ?? 0;
    final events = Sqflite.firstIntValue(await _db.rawQuery('SELECT COUNT(*) FROM work_events')) ?? 0;
    final outbox = Sqflite.firstIntValue(await _db.rawQuery('SELECT COUNT(*) FROM work_outbox')) ?? 0;
    return (nodes: nodes, sessions: sessions, events: events, outbox: outbox);
  }

  /// Clears cached `work_events` and non-pinned `work_sessions` (plus their
  /// outbox items) without deleting paired `work_nodes`.
  Future<({int clearedEvents, int clearedSessions})> clearLocalWorkEventsCache({bool keepPinned = true}) async {
    return _db.transaction((txn) async {
      final clearedEvents = await txn.delete('work_events');
      final sessionRows = await txn.query('work_sessions', columns: ['id'], where: keepPinned ? 'pinned = 0' : null);
      final removedIds = sessionRows.map((r) => asStr(r['id'])).where((id) => id.isNotEmpty).toList();
      const chunkSize = 200;
      for (var i = 0; i < removedIds.length; i += chunkSize) {
        final end = i + chunkSize < removedIds.length ? i + chunkSize : removedIds.length;
        final chunk = removedIds.sublist(i, end);
        final placeholders = List.filled(chunk.length, '?').join(',');
        await txn.delete('work_outbox', where: 'session_id IN ($placeholders)', whereArgs: chunk);
      }
      final clearedSessions = await txn.delete('work_sessions', where: keepPinned ? 'pinned = 0' : null);
      if (keepPinned) {
        await txn.update('work_sessions', {'last_acked_seq': 0});
      }
      return (clearedEvents: clearedEvents, clearedSessions: clearedSessions);
    });
  }

  Future<int> dbFileBytes() async {
    final path = _db.path;
    if (path.isEmpty || path == ':memory:' || path == inMemoryDatabasePath) return 0;
    var total = 0;
    for (final candidate in [path, '$path-wal', '$path-shm']) {
      final f = File(candidate);
      if (await f.exists()) {
        total += await f.length();
      }
    }
    return total;
  }

  Future<void> vacuum() async {
    final path = _db.path;
    if (path.isNotEmpty && path != ':memory:' && path != inMemoryDatabasePath) {
      try {
        await _db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
      } catch (_) {}
    }
    await _db.execute('VACUUM');
  }

  Future<void> wipeWorkData() async {
    for (final t in ['work_nodes', 'work_sessions', 'work_events', 'work_outbox']) {
      await _db.delete(t);
    }
  }

  Future<void> wipe() async {
    for (final t in [
      'conversations',
      'memories',
      'favorites',
      'usage_stats',
      'app_launches',
      'work_nodes',
      'work_sessions',
      'work_events',
      'work_outbox',
    ]) {
      await _db.delete(t);
    }
  }

  static String _day(DateTime date) =>
      '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
}

/// Summary row for local chat conversation storage inspection and bulk cleanup.
class ConversationStorageEntry {
  const ConversationStorageEntry({
    required this.id,
    required this.assistantId,
    required this.title,
    required this.pinned,
    required this.updatedAt,
    required this.messageCount,
    required this.bytes,
  });

  final String id;
  final String assistantId;
  final String title;
  final bool pinned;
  final DateTime updatedAt;
  final int messageCount;
  final int bytes;
}
