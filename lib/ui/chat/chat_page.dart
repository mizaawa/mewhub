import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

import '../../ai/message.dart';
import '../../ai/provider_config.dart';
import '../../chat/chat_controller.dart';
import '../../chat/helpers.dart';
import '../../core/i18n.dart';
import '../../core/paths.dart';
import '../../data/conversation.dart';
import '../../state/app_state.dart';
import '../../state/settings_store.dart';
import '../../state/tts.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/desktop_layout.dart';
import '../widgets/motion.dart';
import '../work/workspace_shell.dart';
import 'chat_drawer.dart';
import 'chat_export_sheet.dart';
import 'chat_header.dart';
import 'chat_navigation.dart';
import 'chat_quick_sheets.dart';
import 'chat_usage_sheet.dart';
import 'composer.dart';
import 'conversation_map.dart';
import 'map_swipe.dart';
import 'message_bubble.dart';
import 'model_picker.dart';

/// The follow motion keeps the same retargeted curve while reaching the new
/// bottom in half the time of v1.3.0.
const chatFollowTimeConstantMs = 42.5;
const chatNavigationVisibleDuration = Duration(milliseconds: 1500);

class ChatPage extends StatefulWidget {
  const ChatPage({super.key});

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final _scaffold = GlobalKey<ScaffoldState>();
  final _composer = GlobalKey<ComposerState>();
  final _searchFocus = FocusNode();
  bool _mapOpen = false;
  bool _sidebarOpen = true;
  bool _focusReading = false;
  bool _wasBackgrounded = false;
  final _scroll = ScrollController(keepScrollOffset: false);
  final _list = ListController();
  final _messageKeys = <String, GlobalKey>{};
  late final Ticker _motion;
  Duration? _lastFrame;
  Timer? _navigationTimer;
  bool _stickToBottom = true;
  bool _showJump = false;
  bool _readingHistory = false;
  bool _recentScroll = false;
  bool _userScrolling = false;
  bool _moving = false;
  bool _followScheduled = false;
  int? _seekIndex;
  ChatController? _bound;

  /// Height of everything docked at the bottom (suggestions + composer).
  /// The list runs behind the dock and pads its end by this much, so the
  /// last message still settles right above the input.
  final _dock = ValueNotifier<double>(0);

  double get _readingInset =>
      _focusReading ? MediaQuery.paddingOf(context).top + 16 : MediaQuery.paddingOf(context).top + kToolbarHeight + 24;
  bool get _atBottom => _scroll.hasClients && _scroll.position.extentAfter <= 2;

  /// The measured dock, or a close estimate for the very first frame.
  double _dockInset(double measured) {
    if (_focusReading) return MediaQuery.paddingOf(context).bottom + 16;
    return measured > 0 ? measured : 120 + MediaQuery.paddingOf(context).bottom;
  }

  /// Space after the last message: the dock plus the old breathing room.
  double get _listEndPadding => _dockInset(_dock.value) + 12;

  void _onDockHeight(double height) {
    if ((height - _dock.value).abs() > 0.5) _dock.value = height;
  }

  void _dismissFocus() {
    _searchFocus.unfocus();
    _composer.currentState?.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _motion = createTicker(_tick);
    _scroll.addListener(_onScroll);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive || state == AppLifecycleState.hidden) {
      _wasBackgrounded = true;
      _dismissFocus();
    } else if (state == AppLifecycleState.resumed && _wasBackgrounded) {
      _wasBackgrounded = false;
      _dismissFocus();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _dismissFocus();
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _bound?.removeListener(_onChat);
    _navigationTimer?.cancel();
    _motion.dispose();
    _list.dispose();
    _searchFocus.dispose();
    _scroll.dispose();
    _dock.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_moving && !_motion.isActive && !_userScrolling) {
      _stickToBottom = _atBottom;
    }
    _updateNavigation();
  }

  void _updateNavigation() {
    if (!mounted) return;
    final reading = !_stickToBottom && !_atBottom;
    final show = reading && _recentScroll && !_userScrolling && !_motion.isActive;
    if (_showJump != show || _readingHistory != reading) {
      setState(() {
        _showJump = show;
        _readingHistory = reading;
      });
    }
  }

  void _recordScrollActivity({required bool started}) {
    // Match RikkaHub's isRecentScroll effect: arm on scroll start, restart the
    // 1.5 s expiry on stop, and only reveal while the list is stationary.
    // A stream update or viewport resize must never re-arm the controls.
    _navigationTimer?.cancel();
    if (started) _recentScroll = true;
    _navigationTimer = Timer(chatNavigationVisibleDuration, () {
      if (!mounted) return;
      _recentScroll = false;
      _updateNavigation();
    });
    _updateNavigation();
  }

  void _hideNavigation() {
    _navigationTimer?.cancel();
    _recentScroll = false;
    if (_showJump && mounted) setState(() => _showJump = false);
  }

  void _stopMotion() {
    _motion.stop();
    _lastFrame = null;
    _seekIndex = null;
  }

  bool _onScrollNotification(ScrollNotification notification) {
    // Horizontal code/table scrolling must not change the chat's follow mode.
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical || _moving) return false;
    if ((notification is ScrollStartNotification && notification.dragDetails != null) ||
        (notification is UserScrollNotification && notification.direction != ScrollDirection.idle)) {
      if (!_userScrolling) {
        _stopMotion();
        _userScrolling = true;
        _stickToBottom = false;
        _recordScrollActivity(started: true);
      }
    } else if (notification is ScrollEndNotification && _userScrolling) {
      _userScrolling = false;
      _stickToBottom = _atBottom;
      if (_stickToBottom) {
        _hideNavigation();
        _scheduleFollow();
      } else {
        _recordScrollActivity(started: false);
      }
    }
    _updateNavigation();
    return false;
  }

  void _scheduleFollow() {
    if (_followScheduled) return;
    _followScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _followScheduled = false;
      if (!mounted || !_scroll.hasClients || !_list.isAttached) return;
      if (_stickToBottom && !_userScrolling) _startMotion();
      _updateNavigation();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _startMotion() {
    if (!_motion.isActive) {
      _lastFrame = null;
      _motion.start();
    }
    _updateNavigation();
  }

  double _targetOffset() {
    final count = _list.numberOfItems;
    if (count == 0) return 0;
    final index = _seekIndex;
    final target = index == null ? _scroll.position.maxScrollExtent : _messageOffset(index.clamp(0, count - 1));
    return target.clamp(_scroll.position.minScrollExtent, _scroll.position.maxScrollExtent);
  }

  double _messageOffset(int index) {
    final node = _bound!.conversation.nodes[index];
    final render = _messageKeys[node.id]?.currentContext?.findRenderObject();
    if (render is RenderBox && render.hasSize) {
      return RenderAbstractViewport.of(render).getOffsetToReveal(render, 0).offset - _readingInset;
    }
    // Seek through unbuilt messages using the list's cached extents, then use
    // the actual render position once the target enters the viewport.
    var offset = 0.0;
    for (var i = 0; i < index; i++) {
      offset += _list.extentForIndex(i).$1;
    }
    return offset;
  }

  void _tick(Duration elapsed) {
    if (!_scroll.hasClients || !_list.isAttached || _userScrolling || (!_stickToBottom && _seekIndex == null)) {
      _stopMotion();
      return;
    }
    final target = _targetOffset();
    final delta = target - _scroll.offset;
    final dt = _lastFrame == null ? 16.0 : (elapsed - _lastFrame!).inMicroseconds / 1000;
    _lastFrame = elapsed;
    // Retarget the same motion every frame. New tokens never restart an
    // animation, and a drag cancels following before moving a single pixel.
    final finished = delta.abs() < 0.5 || MediaQuery.disableAnimationsOf(context);
    final next = finished
        ? target
        : _scroll.offset + delta * (1 - math.exp(-dt.clamp(1, 64) / chatFollowTimeConstantMs));
    _moving = true;
    if (next != _scroll.offset) _scroll.jumpTo(next);
    _moving = false;
    if (finished) {
      final jumpedToMessage = _seekIndex != null;
      _stopMotion();
      if (jumpedToMessage) _recordScrollActivity(started: false);
    }
    _updateNavigation();
  }

  int? _currentMessage() {
    if (!_list.isAttached || !_scroll.hasClients) return null;
    final nodes = _bound!.conversation.nodes;
    if (nodes.isEmpty) return null;
    final visible = _list.visibleRange;
    var current = _seekIndex ?? visible?.$1 ?? 0;
    if (_seekIndex == null && visible != null) {
      final readingLine = _scroll.offset + 2;
      for (var i = visible.$1; i <= visible.$2 && i < nodes.length; i++) {
        if (_messageOffset(i) <= readingLine) current = i;
      }
    }
    return current;
  }

  int? _adjacentMessage({required bool next}) {
    final current = _currentMessage();
    if (current == null) return null;
    final index = current + (next ? 1 : -1);
    return index >= 0 && index < _bound!.conversation.nodes.length ? index : null;
  }

  void _setMap(bool open, {bool search = false}) {
    if (open && _bound!.conversation.nodes.isEmpty) return;
    _dismissFocus();
    _hideNavigation();
    setState(() => _mapOpen = open);
  }

  void _jumpFromMap(int index) {
    _setMap(false);
    _jumpToMessage(index);
  }

  void _jumpToMessage(int index) {
    _stopMotion();
    _stickToBottom = false;
    _userScrolling = false;
    _seekIndex = index;
    _recordScrollActivity(started: true);
    _startMotion();
  }

  void _bind(ChatController c, {bool skipAutoBottom = false}) {
    if (identical(_bound, c)) return;
    _dismissFocus();
    _bound?.removeListener(_onChat);
    _bound = c;
    _mapOpen = false;
    _focusReading = false;
    _messageKeys.clear();
    c.addListener(_onChat);
    _stopMotion();
    _navigationTimer?.cancel();
    _showJump = false;
    _readingHistory = false;
    _recentScroll = false;
    _userScrolling = false;
    _stickToBottom = !skipAutoBottom;
    if (!skipAutoBottom) _scrollToBottom(animate: false);
  }

  void _scheduleJumpToBookmarkedMessage(ChatController c, ({String? nodeId, String? messageId}) target) {
    final nodes = c.conversation.nodes;
    var idx = -1;
    if (target.nodeId != null && target.nodeId!.isNotEmpty) {
      idx = nodes.indexWhere((n) => n.id == target.nodeId);
    }
    if (idx < 0 && target.messageId != null && target.messageId!.isNotEmpty) {
      idx = c.conversation.indexOfMessage(target.messageId!);
    }
    if (idx < 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !identical(_bound, c)) return;
      if (_mapOpen) setState(() => _mapOpen = false);
      _jumpToMessage(idx);
    });
  }

  void _onChat() {
    final c = _bound;
    if (c == null || !mounted) return;
    if (_mapOpen && c.conversation.isEmpty) _setMap(false);
    if (_focusReading && c.conversation.isEmpty) setState(() => _focusReading = false);
    if (c.lastError != null && !c.generating && c.conversation.nodes.isEmpty) {
      toast(context, c.lastError!, error: true);
      c.lastError = null;
    }
    if (_stickToBottom) _scheduleFollow();
  }

  void _scrollToBottom({bool animate = true}) {
    _stopMotion();
    _stickToBottom = true;
    _userScrolling = false;
    _hideNavigation();
    final bound = _bound;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !identical(bound, _bound) || !_scroll.hasClients || !_list.isAttached || !_stickToBottom) return;
      if (!animate) {
        _moving = true;
        final count = _list.numberOfItems;
        if (count > 0) {
          // Reveal the end padding together with the last message: it now
          // spans the whole dock, and leaving it to the follow motion would
          // visibly scroll every freshly opened chat.
          _list.jumpToItem(
            index: count - 1,
            scrollController: _scroll,
            alignment: 1,
            rect: Rect.fromLTWH(0, 0, 1, _list.extentForIndex(count - 1).$1 + _listEndPadding),
          );
        }
        _moving = false;
      }
      _startMotion();
      _updateNavigation();
    });
    // Also used from a tap without a conversation update.
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _onAction(ChatController c, int index, MessageAction a) async {
    _dismissFocus();
    final app = context.read<AppState>();
    final store = context.read<SettingsStore>();
    final node = c.conversation.nodes[index];
    final m = node.current;
    switch (a) {
      case MessageAction.copy:
        await copyText(context, m.text);
      case MessageAction.copyPlainText:
        await copyText(context, markdownToPlainText(m.text));
      case MessageAction.edit:
        await _edit(c, index);
      case MessageAction.regenerate:
        await c.regenerate(index);
      case MessageAction.branchPrev:
        await c.selectBranch(index, node.selected - 1);
      case MessageAction.branchNext:
        await c.selectBranch(index, node.selected + 1);
      case MessageAction.delete:
        if (!mounted) return;
        if (await confirm(
          context,
          t('删除这条消息？', 'Delete this message?'),
          message: node.messages.length > 1 ? t('只删除当前分支', 'Only the visible branch is removed') : null,
          destructive: true,
        )) {
          await c.deleteBranch(index);
        }
      case MessageAction.branchFromHere:
      case MessageAction.fork:
        final branched = await app.branchConversationFromMessage(c.conversation.id, node.id);
        if (branched != null && mounted) toast(context, MewL10n.branchedFromMessage);
      case MessageAction.translate:
        await _translate(c, index);
      case MessageAction.speak:
        await context.read<TtsService>().toggle(m.id, m.text, store.value.tts);
      case MessageAction.favorite:
        final bookmarked = await app.toggleMessageBookmark(c.conversation, m, nodeId: node.id);
        if (mounted) toast(context, bookmarked ? MewL10n.bookmarkedToast : MewL10n.unbookmarkedToast);
      case MessageAction.share:
        await SharePlus.instance.share(ShareParams(text: m.text));
    }
  }

  Future<void> _edit(ChatController c, int index) async {
    _dismissFocus();
    final m = c.conversation.nodes[index].current;
    final result = await showModalBottomSheet<(String, bool)>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _EditSheet(initial: m.text, isUser: m.role == Role.user),
    );
    _dismissFocus();
    if (result == null) return;
    final (text, resend) = result;
    final parts = [...m.parts.where((p) => p is! TextPart), if (text.trim().isNotEmpty) TextPart(text)];
    // The message id survives the round trip; an index may not, because a
    // reply can still be streaming while the editor is open.
    if (resend) {
      await c.editAndResend(m.id, parts);
    } else {
      await c.editInPlace(m.id, parts);
    }
  }

  Future<void> _translate(ChatController c, int index) async {
    final store = context.read<SettingsStore>();
    final m = c.conversation.nodes[index].current;
    if (m.translation != null) {
      await c.setTranslation(index, null);
      return;
    }
    toast(context, t('翻译中…', 'Translating…'));
    try {
      final target = I18n.isZh ? 'Simplified Chinese' : 'English';
      final out = await AiHelpers.translate(store.value, m.text, target, db: context.read<AppState>().db);
      await c.setTranslation(index, out);
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _compress(ChatController c) async {
    _dismissFocus();
    if (c.generating || c.conversation.nodes.length < 2) return;
    final ok = await confirm(
      context,
      t('压缩上下文', 'Compress context'),
      message: t(
        '让模型把目前的对话总结成一条摘要，之后只发送摘要和新消息，节省 token。原消息仍保留在界面上。',
        'The model summarises the chat so far; later requests send only the summary and new messages. Old messages stay visible.',
      ),
      ok: t('压缩', 'Compress'),
    );
    if (!ok || !mounted) return;
    final store = context.read<SettingsStore>();
    toast(context, t('正在总结…', 'Summarising…'));
    try {
      final summary = await AiHelpers.compress(
        store.value,
        c.resolvedModel?.model.id,
        c.conversation.currentMessages,
        db: context.read<AppState>().db,
      );
      final msg = ChatMessage(
        role: Role.user,
        parts: [
          TextPart(summary, meta: const {'summary': true}),
        ],
      );
      c.applyExternal((conv) => conv.upsertMessage('n-${msg.id}', msg));
      if (mounted) toast(context, t('已压缩', 'Compressed'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final store = context.watch<SettingsStore>();
    final c = app.chat;
    final pendingJump = app.consumePendingMessageJump(c.conversation.id);
    _bind(c, skipAutoBottom: pendingJump != null);
    if (pendingJump != null) _scheduleJumpToBookmarkedMessage(c, pendingJump);
    final s = store.value;
    final width = MediaQuery.sizeOf(context).width;
    final wide = width >= kDesktopSidebarBreakpoint;
    final dockedMap = width >= kDesktopMapBreakpoint;
    return ListenableBuilder(
      listenable: Listenable.merge([c, app.mcp]),
      builder: (context, _) {
        final conv = c.conversation;
        final a = c.assistant;
        final resolved = c.resolvedModel;
        final model = resolved?.model;
        final mcpOverview = McpOverview.of(s, a, app.mcp);
        final extensions = ExtensionsOverview.of(s, a, c.modeIds);
        final bg = a.background;
        final showDockedMap = dockedMap && _mapOpen && !conv.isEmpty;
        final mapView = conv.isEmpty
            ? null
            : ValueListenableBuilder<double>(
                valueListenable: _dock,
                builder: (context, measured, child) => SafeArea(
                  top: false,
                  bottom: false,
                  child: Padding(
                    padding: EdgeInsets.only(top: _readingInset, bottom: showDockedMap ? 12 : _dockInset(measured)),
                    child: child,
                  ),
                ),
                child: ConversationMap(
                  conversation: conv,
                  assistant: a,
                  focus: _searchFocus,
                  readingPosition: () => _stickToBottom && _atBottom ? conv.nodes.length - 1 : _currentMessage() ?? 0,
                  favorites: app.favoriteIds,
                  onJump: _jumpFromMap,
                ),
              );

        final scheme = Theme.of(context).colorScheme;
        final chatContent = GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: _dismissFocus,
          child: Stack(
            fit: StackFit.expand,
            children: [
              RepaintBoundary(key: const ValueKey('chat-top-fade'), child: _messages(context, c, conv)),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: _readingInset,
                child: IgnorePointer(
                  child: DecoratedBox(
                    key: const ValueKey('chat-top-fade-overlay'),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          scheme.surface,
                          scheme.surface.withValues(alpha: 0.88),
                          scheme.surface.withValues(alpha: 0.0),
                        ],
                        stops: const [0.0, 0.58, 1.0],
                      ),
                    ),
                  ),
                ),
              ),
              // Floating controls keep clear of the dock as it grows.
              ValueListenableBuilder<double>(
                valueListenable: _dock,
                builder: (context, measured, _) {
                  final dock = _dockInset(measured);
                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      if (_readingHistory && c.generating)
                        Positioned(
                          bottom: dock + 16,
                          left: 0,
                          right: 72,
                          child: Center(
                            child: StreamingBelow(
                              key: const ValueKey('streaming-below'),
                              onTap: () => _scrollToBottom(),
                            ),
                          ),
                        ),
                      Positioned(
                        right: 4 + MediaQuery.paddingOf(context).right,
                        top: _readingInset,
                        bottom: dock + 12,
                        child: Center(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: ListenableBuilder(
                              listenable: _scroll,
                              builder: (context, _) {
                                final prev = _showJump ? _adjacentMessage(next: false) : null;
                                final next = _showJump ? _adjacentMessage(next: true) : null;
                                return ChatNavigation(
                                  visible: _showJump,
                                  onTop: () => _jumpToMessage(0),
                                  onPrevious: prev == null ? null : () => _jumpToMessage(prev),
                                  onNext: next == null ? null : () => _jumpToMessage(next),
                                  onBottom: () => _scrollToBottom(),
                                );
                              },
                            ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ],
          ),
        );

        final mainColumn = Stack(
          children: [
            if (bg != null && bg.isNotEmpty)
              Positioned.fill(
                child: Opacity(
                  opacity: a.backgroundOpacity.clamp(0.05, 1.0),
                  child: Image.file(
                    File(AppPaths.resolve(bg)),
                    fit: BoxFit.cover,
                    errorBuilder: (context, e, st) => const SizedBox.shrink(),
                  ),
                ),
              ),
            Positioned.fill(
              child: dockedMap
                  ? chatContent
                  : MapSwipe(
                      key: ValueKey('reading-${conv.id}'),
                      open: _mapOpen,
                      onChanged: _setMap,
                      chat: chatContent,
                      map: mapView,
                    ),
            ),
            if (_focusReading)
              Positioned(
                top: MediaQuery.paddingOf(context).top + 10,
                right: 14 + MediaQuery.paddingOf(context).right,
                child: _FocusExitPill(
                  onTap: () {
                    _dismissFocus();
                    _hideNavigation();
                    setState(() => _focusReading = false);
                  },
                ),
              ),
            if (!_focusReading)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _DockMeasure(
                  onHeight: _onDockHeight,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      MewReadableColumn(
                        maxWidth: kReadableChatMaxWidth,
                        child: _Suggestions(
                          items: c.generating ? const [] : conv.suggestions,
                          onTap: (v) {
                            _dismissFocus();
                            if (_mapOpen) _setMap(false);
                            unawaited(c.send([TextPart(v)]));
                          },
                        ),
                      ),
                      MewReadableColumn(
                        maxWidth: kReadableChatMaxWidth,
                        child: Composer(
                          key: _composer,
                          settings: s,
                          generating: c.generating,
                          onSend: (parts) async {
                            if (_mapOpen && !dockedMap) _setMap(false);
                            _stickToBottom = true;
                            _scrollToBottom();
                            await c.send(parts);
                            if (!mounted) return;
                            if (c.lastError != null && conv.nodes.isEmpty) {
                              toast(this.context, c.lastError!, error: true);
                            }
                            unawaited(app.refreshList());
                          },
                          onStop: c.stop,
                          modelLabel: model?.displayName ?? t('选择模型', 'Pick model'),
                          providerLabel: resolved?.provider.name ?? '',
                          onPickModel: () => _pickModel(c),
                          searchEnabled: a.enableWebSearch,
                          onToggleSearch: () {
                            _dismissFocus();
                            final current = c.assistant;
                            final on = !current.enableWebSearch;
                            final issue = on ? c.webSearchIssue : null;
                            if (issue != null) {
                              toast(context, issue, error: true);
                              return;
                            }
                            store.upsertAssistant(current.copyWith(enableWebSearch: on));
                            toast(context, on ? t('联网搜索已开启', 'Web search on') : t('联网搜索已关闭', 'Web search off'));
                          },
                          reasoning: c.effectiveReasoning,
                          availableReasoningLevels: model?.selectableReasoningLevels ?? ReasoningLevel.selectable,
                          onReasoning: (l) => store.update(
                            (s) => s.copyWith(
                              lastReasoning: l,
                              assistants: [for (final x in s.assistants) x.id == a.id ? x.copyWith(reasoning: l) : x],
                            ),
                          ),
                          supportsReasoning: model?.reasoning ?? false,
                          supportsVision: model?.vision ?? true,
                          onCompress: () => _compress(c),
                          mcpLabel: mcpOverview.compact,
                          mcpDot: mcpOverview.dot(Theme.of(context).colorScheme),
                          mcpActive: mcpOverview.active > 0,
                          onOpenMcp: () => showMcpQuickSheet(context, c),
                          extensionsLabel: extensions.compact,
                          extensionsActive: extensions.activeCount,
                          onOpenExtensions: () => showExtensionsQuickSheet(
                            context,
                            c,
                            onQuickMessage: (v) => _composer.currentState?.setText(v),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );

        final body = showDockedMap && mapView != null
            ? Row(
                children: [
                  Expanded(child: mainColumn),
                  VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
                  SizedBox(width: 320, child: mapView),
                ],
              )
            : mainColumn;

        final scaffold = Scaffold(
          key: _scaffold,
          backgroundColor: Colors.transparent,
          extendBodyBehindAppBar: true,
          drawer: wide ? null : const ChatDrawer(),
          onDrawerChanged: (_) => _dismissFocus(),
          drawerEdgeDragWidth: 18,
          drawerEnableOpenDragGesture: !_mapOpen && !_focusReading,
          appBar: _focusReading ? null : _appBar(context, c, wide, dockedMap: dockedMap, inMap: _mapOpen && !dockedMap),
          body: body,
        );
        final page = PopScope(
          canPop: !_mapOpen && !_focusReading,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (_focusReading) {
              _dismissFocus();
              _hideNavigation();
              setState(() => _focusReading = false);
            } else if (_mapOpen) {
              _setMap(false);
            }
          },
          child: AmbientBackground(child: scaffold),
        );
        if (!wide) return page;
        return Row(
          children: [
            if (_sidebarOpen) ...[
              const SizedBox(width: 320, child: RepaintBoundary(child: ChatDrawer(embedded: true))),
              VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
            ],
            Expanded(child: page),
          ],
        );
      },
    );
  }

  Future<void> _pickModel(ChatController c) async {
    _dismissFocus();
    final store = context.read<SettingsStore>();
    final id = await pickModel(context, selected: c.resolvedModel?.model.id);
    _dismissFocus();
    if (id == null || id.isEmpty || !mounted || _bound != c) return;
    await c.setModel(id);
    store.update((s) => s.copyWith(lastChatModelId: id));
  }

  PreferredSizeWidget _appBar(
    BuildContext context,
    ChatController c,
    bool wide, {
    bool dockedMap = false,
    bool inMap = false,
  }) {
    final conv = c.conversation;
    final model = c.resolvedModel;
    final work = maybeWatchWorkState(context);
    return ChatHeader(
      title: conv.title,
      assistant: c.assistant.name,
      model: model?.model.displayName,
      provider: model?.provider.name,
      inMap: inMap && !dockedMap,
      focusReading: _focusReading,
      hasMessages: !conv.isEmpty,
      enableWorkHandoff: work != null,
      onDrawer: wide
          ? null
          : () {
              _dismissFocus();
              _scaffold.currentState?.openDrawer();
            },
      onToggleSidebar: wide ? () => setState(() => _sidebarOpen = !_sidebarOpen) : null,
      sidebarOpen: _sidebarOpen,
      onCloseMap: () => _setMap(false),
      onModel: () => _pickModel(c),
      onRename: () async {
        _dismissFocus();
        final v = await promptText(context, t('重命名对话', 'Rename chat'), initial: conv.title);
        _dismissFocus();
        if (v != null) await c.setTitle(v.trim());
        if (context.mounted) unawaited(context.read<AppState>().refreshList());
      },
      onNew: () {
        _dismissFocus();
        context.read<AppState>().newChat();
      },
      onMenu: (v) => _menuAction(c, v),
    );
  }

  Future<void> _handoffToWork(ChatController c) async {
    final work = maybeReadWorkState(context);
    if (work == null) return;
    final conv = c.conversation;
    final messages = conv.currentMessages;
    if (messages.isEmpty) return;

    final recent = messages.length <= 6 ? messages : messages.sublist(messages.length - 6);
    final buf = StringBuffer();
    if (conv.title.trim().isNotEmpty) {
      buf.writeln('${t('来自聊天', 'From chat')}: ${conv.title.trim()}');
      buf.writeln();
    }
    for (final m in recent) {
      final text = m.text.trim();
      if (text.isEmpty) continue;
      final roleLabel = m.role == Role.user ? 'User' : 'Assistant';
      buf.writeln('[$roleLabel]');
      buf.writeln(text.length > 900 ? '${text.substring(0, 900)}…' : text);
      buf.writeln();
    }
    final contextText = buf.toString().trim();
    if (contextText.isEmpty) return;

    await work.handoffFromChat(
      contextText,
      title: conv.title.trim().isEmpty ? null : conv.title.trim(),
      autoSend: false,
    );
    if (mounted) {
      toast(context, t('已将对话上下文带入工作区', 'Chat context sent to Work Mode'));
    }
  }

  Future<void> _menuAction(ChatController c, String v) async {
    _dismissFocus();
    final app = context.read<AppState>();
    final conv = c.conversation;
    switch (v) {
      case 'handoff_work':
        await _handoffToWork(c);
      case 'style':
        await showResponseStyleSheet(context, c);
      case 'focus':
        if (conv.nodes.isEmpty) return;
        _hideNavigation();
        setState(() {
          _mapOpen = false;
          _focusReading = !_focusReading;
        });
      case 'prompt':
        final p = await promptText(
          context,
          t('本对话系统提示词', 'Chat system prompt'),
          initial: conv.customSystemPrompt ?? '',
          hint: t('留空则使用助手设置', 'Empty = use assistant prompt'),
          maxLines: 8,
        );
        _dismissFocus();
        if (p != null) await c.setCustomSystemPrompt(p);
      case 'map':
        _setMap(!_mapOpen);
      case 'search':
        _setMap(true, search: true);
      case 'branch':
        if (conv.nodes.isEmpty) return;
        final branched = await app.branchConversation(conv.id);
        if (branched != null && mounted) toast(context, MewL10n.branchCreated);
      case 'export':
        await showChatExportSheet(context, conv, c.assistant);
      case 'usage':
        if (!mounted) return;
        await showChatUsageSheet(context, conv, contextLength: c.resolvedModel?.model.contextLength);
      case 'delete':
        if (conv.nodes.isEmpty) return;
        if (await confirm(context, t('删除这个对话？', 'Delete this chat?'), destructive: true)) {
          await app.deleteConversation(conv.id);
        }
    }
  }

  Widget _messages(BuildContext context, ChatController c, Conversation conv) {
    final app = context.watch<AppState>();
    final s = context.read<SettingsStore>().value;
    if (conv.nodes.isEmpty) {
      return ValueListenableBuilder<double>(
        valueListenable: _dock,
        builder: (context, measured, child) => Padding(
          padding: EdgeInsets.only(top: _readingInset, bottom: _dockInset(measured)),
          child: child,
        ),
        child: MewReadableColumn(
          maxWidth: kReadableChatMaxWidth,
          alignment: Alignment.center,
          child: _Welcome(
            onPick: (v) {
              _dismissFocus();
              _composer.currentState?.setText(v);
            },
          ),
        ),
      );
    }
    final nodes = conv.nodes;
    final indices = {for (var i = 0; i < nodes.length; i++) nodes[i].id: i};
    _messageKeys.removeWhere((id, _) => !indices.containsKey(id));
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) {
        if (notification.depth == 0 && notification.metrics.axis == Axis.vertical) _scheduleFollow();
        return false;
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: _onScrollNotification,
        child: CustomScrollView(
          dragStartBehavior: DragStartBehavior.down,
          key: ValueKey(conv.id),
          controller: _scroll,
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          slivers: [
            // Top inset as its own sliver so toggling focus reading mode never
            // invalidates a SliverPadding wrapper while offsets are read.
            SliverToBoxAdapter(child: SizedBox(height: _readingInset)),
            SuperSliverList(
              listController: _list,
              delegate: SliverChildBuilderDelegate(
                childCount: nodes.length,
                findChildIndexCallback: (key) => key is ValueKey<String> ? indices[key.value] : null,
                (context, i) {
                  final node = nodes[i];
                  final isLast = i == nodes.length - 1;
                  final streaming = isLast && c.generating && node.role == Role.assistant;
                  final bubble = MessageBubble(
                    key: ValueKey(node.id),
                    node: node,
                    index: i,
                    assistant: c.assistant,
                    display: s.display,
                    streaming: streaming,
                    isLast: isLast,
                    favorite: app.favoriteIds.contains(node.current.id),
                    error: isLast ? c.lastError : null,
                    onAction: (a) => _onAction(c, i, a),
                    onApprove: (id, ok) => c.resolveApproval(id, ok),
                  );
                  final summary = node.current.parts.any((p) => p is TextPart && p.meta?['summary'] == true);
                  final child = summary ? _SummaryDivider(child: bubble) : bubble;
                  // Stable identity keeps expanded code/reasoning state while appending.
                  return KeyedSubtree(
                    key: ValueKey(node.id),
                    child: SizedBox(
                      key: _messageKeys.putIfAbsent(node.id, GlobalKey.new),
                      child: MewReadableColumn(maxWidth: kReadableChatMaxWidth, child: child),
                    ),
                  );
                },
              ),
            ),
            // Room for the dock, which floats over the end of the list. It is a
            // sliver of its own: resizing it never touches the list's padding,
            // which message offsets are read from while navigation builds.
            SliverToBoxAdapter(
              child: ValueListenableBuilder<double>(
                valueListenable: _dock,
                builder: (context, measured, _) => SizedBox(height: _dockInset(measured) + 12),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FocusExitPill extends StatelessWidget {
  const _FocusExitPill({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    return Pressable(
      onTap: onTap,
      scale: 0.94,
      child: Container(
        key: const ValueKey('exit-focus-reading'),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: mew.glassSurface.withValues(alpha: dark ? 0.9 : 0.94),
          borderRadius: MewRadius.rPill,
          border: Border.all(color: mew.cardBorder.withValues(alpha: 0.9), width: 0.85),
          boxShadow: MewShadows.floating(context),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.fullscreen_exit_rounded, size: 17, color: scheme.primary),
            const SizedBox(width: 6),
            Text(
              MewL10n.exitFocusMode,
              style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700, color: scheme.onSurface),
            ),
          ],
        ),
      ),
    );
  }
}

class _SummaryDivider extends StatelessWidget {
  const _SummaryDivider({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
          child: Row(
            children: [
              Expanded(child: Divider(color: scheme.outlineVariant.withValues(alpha: 0.7))),
              Container(
                margin: const EdgeInsets.symmetric(horizontal: 10),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHigh.withValues(alpha: 0.7),
                  borderRadius: MewRadius.rPill,
                  border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.65), width: 0.7),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.compress_rounded, size: 12, color: scheme.primary),
                    const SizedBox(width: 5),
                    Text(
                      t('以上内容已压缩', 'Context compressed above'),
                      style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              Expanded(child: Divider(color: scheme.outlineVariant.withValues(alpha: 0.7))),
            ],
          ),
        ),
        child,
      ],
    );
  }
}

/// Follow-up suggestions floating just above the composer. The row itself
/// has no background, so the conversation stays visible between the pills.
class _Suggestions extends StatelessWidget {
  const _Suggestions({required this.items, required this.onTap});
  final List<String> items;
  final ValueChanged<String> onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final child = items.isEmpty
        ? const SizedBox(width: double.infinity)
        : SizedBox(
            height: 42,
            child: ListView.separated(
              key: const ValueKey('chat-suggestions'),
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
              clipBehavior: Clip.none,
              itemCount: items.length,
              separatorBuilder: (context, i) => const SizedBox(width: 8),
              itemBuilder: (context, i) => EntranceFx(
                index: i,
                dy: 8,
                child: Pressable(
                  onTap: () => onTap(items[i]),
                  child: Container(
                    padding: const EdgeInsets.fromLTRB(12, 0, 14, 0),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerLowest,
                      borderRadius: MewRadius.rPill,
                      border: Border.all(color: scheme.primary.withValues(alpha: 0.24), width: 0.85),
                      boxShadow: MewPerf.shouldSimplifyShadows(context)
                          ? null
                          : [
                              BoxShadow(
                                color: scheme.shadow.withValues(alpha: 0.08),
                                blurRadius: 10,
                                offset: const Offset(0, 3),
                              ),
                            ],
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.subdirectory_arrow_right_rounded, size: 14, color: scheme.primary),
                        const SizedBox(width: 5),
                        Text(items[i], style: Theme.of(context).textTheme.labelLarge),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
    if (MewMotion.reduceMotion(context)) return child;
    return AnimatedSize(duration: const Duration(milliseconds: 260), curve: Curves.easeOutCubic, child: child);
  }
}

/// Reports its child's height after layout, so the list behind the dock can
/// pad its end by exactly that much.
class _DockMeasure extends SingleChildRenderObjectWidget {
  const _DockMeasure({required this.onHeight, required super.child});
  final ValueChanged<double> onHeight;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderDockMeasure(onHeight);

  @override
  void updateRenderObject(BuildContext context, _RenderDockMeasure renderObject) => renderObject.onHeight = onHeight;
}

class _RenderDockMeasure extends RenderProxyBox {
  _RenderDockMeasure(this.onHeight);
  ValueChanged<double> onHeight;
  double? _reported;

  @override
  void performLayout() {
    super.performLayout();
    final height = size.height;
    if (height == _reported) return;
    _reported = height;
    // Layout cannot rebuild widgets; hand the size over right after this frame.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      final latest = _reported;
      if (attached && latest != null) onHeight(latest);
    });
  }
}

class _Welcome extends StatelessWidget {
  const _Welcome({required this.onPick});
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    final store = context.watch<SettingsStore>();
    final a = store.value.currentAssistant;
    final hasModel = store.value.allModels().isNotEmpty;
    final ideas = [
      (Icons.lightbulb_outline_rounded, t('帮我想 5 个周末活动', 'Give me 5 weekend ideas')),
      (Icons.translate_rounded, t('把这段话翻译成英文：', 'Translate this into Chinese: ')),
      (Icons.code_rounded, t('用 Dart 写一个防抖函数', 'Write a debounce function in Dart')),
      (Icons.school_outlined, t('用通俗的话解释量子纠缠', 'Explain quantum entanglement simply')),
    ];
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: box.maxHeight),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              EntranceFx(
                child: TweenAnimationBuilder<double>(
                  tween: Tween(begin: disableAnim ? 1.0 : 0.72, end: 1.0),
                  duration: disableAnim ? Duration.zero : const Duration(milliseconds: 620),
                  curve: Curves.easeOutBack,
                  builder: (context, v, child) => Transform.scale(scale: v, child: child),
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: scheme.primary.withValues(alpha: 0.25), width: 1.5),
                      boxShadow: MewPerf.shouldSimplifyShadows(context)
                          ? null
                          : [
                              BoxShadow(
                                color: scheme.primary.withValues(alpha: dark ? 0.18 : 0.14),
                                blurRadius: 24,
                                offset: const Offset(0, 8),
                              ),
                            ],
                    ),
                    child: AvatarView(value: a.avatar.isEmpty ? '🐱' : a.avatar, fallback: a.name, size: 74),
                  ),
                ),
              ),
              const SizedBox(height: 18),
              EntranceFx(
                index: 1,
                child: Text(
                  a.name.isEmpty ? 'MewHub' : a.name,
                  style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.5),
                ),
              ),
              const SizedBox(height: 6),
              EntranceFx(
                index: 2,
                child: Text(
                  hasModel
                      ? t('今天想聊点什么？', 'What shall we talk about?')
                      : t('先去设置里添加一个供应商吧', 'Add a provider in Settings to begin'),
                  style: theme.textTheme.bodyLarge?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
              const SizedBox(height: 26),
              if (hasModel)
                for (var i = 0; i < ideas.length; i++)
                  EntranceFx(
                    index: i + 3,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Pressable(
                        onTap: () => onPick(ideas[i].$2),
                        child: Container(
                          width: double.infinity,
                          constraints: const BoxConstraints(maxWidth: 420),
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerLowest.withValues(alpha: dark ? 0.85 : 0.9),
                            borderRadius: MewRadius.rMd,
                            border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.78), width: 0.85),
                            boxShadow: MewPerf.shouldSimplifyShadows(context)
                                ? null
                                : [
                                    BoxShadow(
                                      color: scheme.shadow.withValues(alpha: dark ? 0.16 : 0.045),
                                      blurRadius: 12,
                                      offset: const Offset(0, 4),
                                    ),
                                  ],
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 34,
                                height: 34,
                                decoration: BoxDecoration(
                                  color: scheme.primary.withValues(alpha: 0.11),
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(ideas[i].$1, size: 17, color: scheme.primary),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  ideas[i].$2,
                                  style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
                                ),
                              ),
                              Icon(
                                Icons.arrow_forward_rounded,
                                size: 16,
                                color: scheme.onSurfaceVariant.withValues(alpha: 0.75),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  )
              else
                EntranceFx(
                  index: 3,
                  child: FilledButton.icon(
                    onPressed: () => Navigator.of(context).pushNamed('/providers'),
                    icon: const Icon(Icons.hub_outlined),
                    label: Text(t('添加供应商', 'Add a provider')),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EditSheet extends StatefulWidget {
  const _EditSheet({required this.initial, required this.isUser});
  final String initial;
  final bool isUser;

  @override
  State<_EditSheet> createState() => _EditSheetState();
}

class _EditSheetState extends State<_EditSheet> {
  late final _c = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(18, 0, 18, 18 + MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(t('编辑消息', 'Edit message'), style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.5),
            child: TextField(controller: _c, autofocus: false, maxLines: null, minLines: 4),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.pop(context, (_c.text, false)),
                  child: Text(t('仅保存', 'Save only')),
                ),
              ),
              if (widget.isUser) ...[
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton(
                    onPressed: () => Navigator.pop(context, (_c.text, true)),
                    child: Text(t('保存并重新发送', 'Save & resend')),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}
