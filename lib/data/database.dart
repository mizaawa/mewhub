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
  });

  final String id;
  final String assistantId;
  final String title;
  final bool pinned;
  final DateTime updatedAt;
  final DateTime createdAt;
  final String preview;
  final String? folder;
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

/// SQLite storage for conversations, memories and favorites.
/// The whole message tree is stored as a JSON blob per conversation; a
/// flattened `search_text` column powers full-text search with LIKE.
class AppDatabase {
  AppDatabase._(this._db);
  final Database _db;

  static Future<AppDatabase> open([String? path]) async {
    final db = await openDatabase(
      path ?? AppPaths.dbPath,
      version: 2,
      onCreate: (db, v) async {
        await db.execute('''CREATE TABLE conversations(
          id TEXT PRIMARY KEY,
          assistant_id TEXT NOT NULL,
          title TEXT NOT NULL DEFAULT '',
          pinned INTEGER NOT NULL DEFAULT 0,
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
      },
    );
    return AppDatabase._(db);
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
      '(id, assistant_id, title, pinned, folder, created_at, updated_at, preview, search_text, data) '
      'VALUES (?, ?, ?, $pin, ?, ?, ?, ?, ?, ?)',
      [
        c.id,
        c.assistantId,
        c.title,
        if (!restorePin) c.id,
        c.pinned ? 1 : 0,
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

  Future<List<ConversationSummary>> listConversations({String? assistantId, int limit = 500, int offset = 0}) async {
    final rows = await _db.query(
      'conversations',
      columns: ['id', 'assistant_id', 'title', 'pinned', 'created_at', 'updated_at', 'preview', 'folder'],
      where: assistantId == null ? null : 'assistant_id = ?',
      whereArgs: assistantId == null ? null : [assistantId],
      orderBy: 'pinned DESC, updated_at DESC',
      limit: limit,
      offset: offset,
    );
    return rows.map(_summary).toList();
  }

  ConversationSummary _summary(Map<String, Object?> r) => ConversationSummary(
    id: r['id'] as String,
    assistantId: r['assistant_id'] as String,
    title: r['title'] as String,
    pinned: (r['pinned'] as int) == 1,
    updatedAt: DateTime.fromMillisecondsSinceEpoch(r['updated_at'] as int),
    createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at'] as int),
    preview: r['preview'] as String,
    folder: r['folder'] as String?,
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
      columns: ['id', 'assistant_id', 'title', 'pinned', 'created_at', 'updated_at', 'preview', 'folder'],
      where: excludeId == null ? 'assistant_id = ?' : 'assistant_id = ? AND id != ?',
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

  Future<void> wipe() async {
    for (final t in ['conversations', 'memories', 'favorites', 'usage_stats', 'app_launches']) {
      await _db.delete(t);
    }
  }

  static String _day(DateTime date) =>
      '${date.year}-${date.month.toString().padLeft(2, '0')}-${date.day.toString().padLeft(2, '0')}';
}
