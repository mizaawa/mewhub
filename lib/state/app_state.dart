import 'dart:async';

import 'package:flutter/widgets.dart';

import '../ai/message.dart';
import '../chat/chat_controller.dart';
import '../chat/helpers.dart';
import '../core/accent_colors.dart';
import '../core/i18n.dart';
import '../data/conversation.dart';
import '../data/chat_folder.dart';
import '../data/database.dart';
import 'background_generation.dart';
import '../tools/mcp.dart';
import 'notifications.dart';
import 'settings_store.dart';

/// App-wide state: database, conversation list and the open chat.
class AppState extends ChangeNotifier with WidgetsBindingObserver {
  AppState({required this.store, required this.db});

  final SettingsStore store;
  final AppDatabase db;
  final McpManager mcp = McpManager();

  List<ConversationSummary> conversations = [];
  Set<String> favoriteIds = {};
  ChatController? _chat;
  final Map<String, ChatController> _sessions = {};
  bool isAppInForeground = true;
  ChatController get chat =>
      _chat ??= _createSession(Conversation(assistantId: store.value.currentAssistantId, modelId: _lastModelId()));

  /// The model picked last, if it still exists, so new chats carry it over.
  String? _lastModelId() {
    final s = store.value;
    return s.findModel(s.lastChatModelId) == null ? null : s.lastChatModelId;
  }

  /// Bumped whenever the conversation list changes (drawer listens to it).
  final ValueNotifier<int> listRevision = ValueNotifier(0);

  Future<void> init() async {
    WidgetsBinding.instance.addObserver(this);
    isAppInForeground = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    await refreshList();
    favoriteIds = await db.favoriteMessageIds();
  }

  ChatController _newController(Conversation c) => ChatController(
    store: store,
    db: db,
    mcp: mcp,
    conversation: c,
    onGenerationDone: _afterGeneration,
    onGenerationStarted: (conversation) async {
      await refreshList();
      await BackgroundGeneration.start(conversation.id);
    },
    onGenerationSettled: _generationSettled,
  );

  bool isGenerating(String conversationId) => _sessions[conversationId]?.generating ?? false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    isAppInForeground = state == AppLifecycleState.resumed;
  }

  Future<void> refreshList() async {
    conversations = await db.listConversations();
    listRevision.value++;
    notifyListeners();
  }

  String? _pendingJumpConversationId;
  String? _pendingJumpNodeId;
  String? _pendingJumpMessageId;

  int get bookmarkedCount => favoriteIds.length;
  bool isMessageBookmarked(String messageId) => favoriteIds.contains(messageId);

  Future<void> openConversationAtMessage(String conversationId, {String? nodeId, String? messageId}) async {
    _pendingJumpConversationId = conversationId;
    _pendingJumpNodeId = nodeId;
    _pendingJumpMessageId = messageId;
    if (_chat?.conversation.id == conversationId) {
      notifyListeners();
      return;
    }
    await openConversation(conversationId);
  }

  ({String? nodeId, String? messageId})? consumePendingMessageJump(String conversationId) {
    if (_pendingJumpConversationId != conversationId) return null;
    final target = (nodeId: _pendingJumpNodeId, messageId: _pendingJumpMessageId);
    _pendingJumpConversationId = null;
    _pendingJumpNodeId = null;
    _pendingJumpMessageId = null;
    return target;
  }

  void newChat({String? assistantId}) {
    _clearPendingJump();
    final id = assistantId ?? store.value.currentAssistantId;
    if (assistantId != null && assistantId != store.value.currentAssistantId) {
      store.update((s) => s.copyWith(currentAssistantId: assistantId));
    }
    final a = store.value.assistantById(id) ?? store.value.currentAssistant;
    final greeting = a.greeting.trim();
    final conv = Conversation(
      assistantId: a.id,
      modelId: _lastModelId(),
      nodes: greeting.isEmpty
          ? const []
          : [
              MessageNode(messages: [ChatMessage.text(Role.assistant, greeting)]),
            ],
    );
    _swap(_sessions[conv.id] ?? _createSession(conv));
  }

  Future<void> openConversation(String id) async {
    if (_pendingJumpConversationId != id) _clearPendingJump();
    if (_chat?.conversation.id == id) return;
    var session = _sessions[id];
    if (session == null) {
      final c = await db.getConversation(id);
      if (c == null) return;
      session = _createSession(c);
    }
    final c = session.conversation;
    if (c.assistantId != store.value.currentAssistantId && store.value.assistantById(c.assistantId) != null) {
      store.update((s) => s.copyWith(currentAssistantId: c.assistantId));
    }
    _swap(session);
  }

  void _clearPendingJump() {
    _pendingJumpConversationId = null;
    _pendingJumpNodeId = null;
    _pendingJumpMessageId = null;
  }

  void openForked(Conversation c) {
    _clearPendingJump();
    _swap(_createSession(c));
    db.saveConversation(c).then((_) => refreshList());
  }

  /// Deep-copies conversation [id] into a new unpinned branch and optionally
  /// opens it immediately.
  Future<Conversation?> branchConversation(String id, {bool open = true}) async {
    final live = _sessions[id]?.conversation;
    final branched = await db.duplicateConversation(
      id,
      branchLabel: MewL10n.branchCopySuffix,
      emptyTitleFallback: t('新对话', 'New chat'),
      sourceOverride: live,
    );
    if (branched == null) return null;
    await refreshList();
    if (open) {
      _clearPendingJump();
      if (branched.assistantId != store.value.currentAssistantId &&
          store.value.assistantById(branched.assistantId) != null) {
        store.update((s) => s.copyWith(currentAssistantId: branched.assistantId));
      }
      _swap(_createSession(branched));
    }
    return branched;
  }

  /// Deep-copies conversation [conversationId] cleanly up through [messageNodeId]
  /// (preserving metadata and isolating attachments) and switches to the new branch.
  Future<Conversation?> branchConversationFromMessage(
    String conversationId,
    String messageNodeId, {
    bool open = true,
  }) async {
    final live = _sessions[conversationId]?.conversation;
    final branched = await db.duplicateConversation(
      conversationId,
      upToNodeId: messageNodeId,
      branchLabel: MewL10n.branchCopySuffix,
      emptyTitleFallback: t('新对话', 'New chat'),
      sourceOverride: live,
    );
    if (branched == null) return null;
    await refreshList();
    if (open) {
      _clearPendingJump();
      if (branched.assistantId != store.value.currentAssistantId &&
          store.value.assistantById(branched.assistantId) != null) {
        store.update((s) => s.copyWith(currentAssistantId: branched.assistantId));
      }
      _swap(_createSession(branched));
    }
    return branched;
  }

  void _swap(ChatController next) {
    final old = _chat;
    if (identical(old, next)) return;
    _chat = next;
    notifyListeners();
    if (old != null && !old.generating) _releaseSession(old);
  }

  ChatController _createSession(Conversation conversation) {
    final session = _newController(conversation);
    _sessions[conversation.id] = session;
    return session;
  }

  Future<void> _generationSettled(Conversation conversation) async {
    await BackgroundGeneration.stop(conversation.id);
    await refreshList();
    final session = _sessions[conversation.id];
    if (session != null && !identical(session, _chat) && !session.generating) _releaseSession(session);
  }

  void _releaseSession(ChatController session) {
    if (!identical(_chat, session)) {
      _sessions.remove(session.conversation.id);
      session.dispose();
    }
  }

  Future<void> deleteConversation(String id) async {
    final session = _sessions[id];
    if (session?.generating ?? false) {
      session!.stop();
      await session.whenIdle;
    }
    await db.deleteConversation(id);
    if (_chat?.conversation.id == id) newChat();
    await refreshList();
  }

  Future<void> togglePin(String id, bool pinned) async {
    await db.setPinned(id, pinned);
    _sessions[id]?.applyExternal((c) => c.copyWith(pinned: pinned), persist: false);
    await refreshList();
  }

  Future<void> renameConversation(String id, String title) async {
    if (_chat?.conversation.id == id) {
      await _chat!.setTitle(title);
    } else {
      final c = await db.getConversation(id);
      if (c != null) await db.saveConversation(c.copyWith(title: title));
    }
    await refreshList();
  }

  ChatFolder? createChatFolder(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    final assistantId = store.value.currentAssistantId;
    if (store.value.chatFolders.any(
      (f) => f.assistantId == assistantId && f.name.toLowerCase() == trimmed.toLowerCase(),
    )) {
      return null;
    }
    final folder = ChatFolder(assistantId: assistantId, name: trimmed);
    store.update((s) => s.copyWith(chatFolders: [...s.chatFolders, folder]));
    return folder;
  }

  bool renameChatFolder(ChatFolder folder, String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty ||
        store.value.chatFolders.any(
          (f) =>
              f.id != folder.id && f.assistantId == folder.assistantId && f.name.toLowerCase() == trimmed.toLowerCase(),
        )) {
      return false;
    }
    store.update(
      (s) =>
          s.copyWith(chatFolders: [for (final f in s.chatFolders) f.id == folder.id ? f.copyWith(name: trimmed) : f]),
    );
    return true;
  }

  Future<bool> deleteChatFolder(ChatFolder folder) async {
    if (_chat?.generating == true && _chat?.conversation.folder == folder.id) return false;
    for (final c in await db.allConversations().toList()) {
      if (c.folder == folder.id) await moveConversationToFolder(c.id, null, refresh: false);
    }
    store.update((s) => s.copyWith(chatFolders: s.chatFolders.where((f) => f.id != folder.id).toList()));
    await refreshList();
    return true;
  }

  Future<void> moveConversationToFolder(String conversationId, String? folderId, {bool refresh = true}) async {
    final c = await db.getConversation(conversationId);
    if (c == null) return;
    final changed = c.copyWith(folder: folderId);
    await db.saveConversation(changed);
    if (_chat?.conversation.id == conversationId) {
      _chat!.applyExternal((_) => changed);
    }
    if (refresh) await refreshList();
  }

  Future<bool> toggleMessageBookmark(Conversation c, ChatMessage m, {String? nodeId}) async {
    final session = _sessions[c.id];
    final bookmarked = await db.toggleMessageBookmark(
      c.id,
      m.id,
      liveConversation: session?.conversation ?? c,
      nodeId: nodeId,
      messageOverride: m,
    );
    if (bookmarked) {
      favoriteIds.add(m.id);
    } else {
      favoriteIds.remove(m.id);
    }
    if (session != null) {
      session.applyExternal((conv) {
        final idx = conv.indexOfMessage(m.id);
        if (idx < 0) return conv;
        final node = conv.nodes[idx];
        final nextMessages = [
          for (final msg in node.messages)
            msg.id == m.id ? AppDatabase.withMessageBookmarkedMeta(msg, bookmarked) : msg,
        ];
        final nextNodes = [...conv.nodes];
        nextNodes[idx] = node.copyWith(messages: nextMessages);
        return conv.copyWith(nodes: nextNodes);
      }, persist: false);
    }
    notifyListeners();
    return bookmarked;
  }

  Future<List<BookmarkedMessageEntry>> listBookmarkedMessages({String? query}) =>
      db.listBookmarkedMessages(query: query);

  Future<void> removeBookmarkByMessageId(String conversationId, String messageId) async {
    final session = _sessions[conversationId];
    final stored = session?.conversation ?? await db.getConversation(conversationId);
    await db.removeFavorite(messageId);
    favoriteIds.remove(messageId);
    if (stored != null) {
      final idx = stored.indexOfMessage(messageId);
      if (idx >= 0) {
        final node = stored.nodes[idx];
        var changed = false;
        final nextMessages = [
          for (final msg in node.messages)
            if (msg.id == messageId && AppDatabase.isMessageBookmarkedMeta(msg)) ...[
              (() {
                changed = true;
                return AppDatabase.withMessageBookmarkedMeta(msg, false);
              })(),
            ] else
              msg,
        ];
        if (changed) {
          final nextNodes = [...stored.nodes];
          nextNodes[idx] = node.copyWith(messages: nextMessages);
          final updated = stored.copyWith(nodes: nextNodes);
          await db.saveConversation(updated);
          session?.applyExternal((_) => updated, persist: false);
        }
      }
    }
    notifyListeners();
  }

  Future<void> toggleFavorite(Conversation c, ChatMessage m) async {
    await toggleMessageBookmark(c, m);
  }

  Future<void> _afterGeneration(Conversation c, ChatMessage last) async {
    await refreshList();
    final s = store.value;
    if (s.display.notifyOnFinish && !isAppInForeground) {
      unawaited(
        Notifier.showDone(
          c.title.isEmpty ? 'MewHub' : c.title,
          last.text,
          conversationId: c.id,
          accent: accentColorAt(s.accentIndex),
        ),
      );
    }
    final msgs = c.currentMessages;
    final userTurns = msgs.where((m) => m.role == Role.user).length;
    if (s.autoTitle && (c.title.isEmpty || userTurns == 2)) {
      try {
        final title = await AiHelpers.title(s, msgs, db: db);
        if (title != null && title.isNotEmpty) await _patch(c.id, (x) => x.copyWith(title: title));
      } catch (e) {
        debugPrint('title failed: $e');
      }
    }
    if (s.suggestions) {
      try {
        final sug = await AiHelpers.suggestions(s, msgs, db: db);
        await _patch(c.id, (x) => x.copyWith(suggestions: sug));
      } catch (e) {
        debugPrint('suggestions failed: $e');
      }
    }
  }

  Future<void> _patch(String id, Conversation Function(Conversation) fn) async {
    if (_chat?.conversation.id == id && !(_chat?.generating ?? false)) {
      _chat!.applyExternal(fn);
    } else {
      final c = await db.getConversation(id);
      if (c != null) await db.saveConversation(fn(c));
    }
    await refreshList();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final sessions = _sessions.values.toSet();
    for (final controller in sessions) {
      controller.dispose();
    }
    _sessions.clear();
    if (_chat != null && !sessions.contains(_chat)) _chat!.dispose();
    unawaited(mcp.closeAll().whenComplete(mcp.dispose));
    super.dispose();
  }
}
