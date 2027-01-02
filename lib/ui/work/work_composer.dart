import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../core/i18n.dart';
import '../../core/util.dart';
import '../../data/settings.dart';
import '../../work/work.dart';
import '../theme.dart';
import '../widgets/desktop_layout.dart';
import '../widgets/mew_dropdown.dart';
import '../widgets/motion.dart';
import 'work_slash_palette.dart';
import 'work_slash_text.dart';

/// Pending image or file attachment displayed as a chip inside [WorkComposer].
class WorkComposerAttachment {
  const WorkComposerAttachment({
    required this.id,
    required this.filename,
    this.remotePath = '',
    this.isImage = false,
    this.uploading = false,
    this.error,
    this.previewBytes,
  });

  final String id;
  final String filename;
  final String remotePath;
  final bool isImage;
  final bool uploading;
  final String? error;
  final Uint8List? previewBytes;

  bool get isReady => !uploading && error == null && remotePath.isNotEmpty;

  WorkComposerAttachment copyWith({String? remotePath, bool? uploading, String? error, bool clearError = false}) =>
      WorkComposerAttachment(
        id: id,
        filename: filename,
        remotePath: remotePath ?? this.remotePath,
        isImage: isImage,
        uploading: uploading ?? this.uploading,
        error: clearError ? null : (error ?? this.error),
        previewBytes: previewBytes,
      );
}

class _ActiveToken {
  const _ActiveToken({required this.start, required this.end, required this.query});

  final int start;
  final int end;
  final String query;
}

/// Floating MewHub-styled work composer supporting multi-line task prompts,
/// agent native slash command palette (`Actions`), `@file` and `$skill`
/// autocomplete palettes, attachment chips, anchored [MewDropdownButton]
/// engine- and model-adapted reasoning efforts (with `UltraCode` multi-agent
/// footer switch for Claude Code / OpenCode), model picker, unified
/// send button, floating [WorkCloudQueueBar] for queued turns, and dashed
/// offline outbox queue cards (`work_outbox`).
class WorkComposer extends StatefulWidget {
  const WorkComposer({
    super.key,
    required this.isRunning,
    required this.isOnline,
    this.approvalPolicy = WorkApprovalPolicy.ask,
    required this.modelLabel,
    this.modelId = '',
    this.modelDisplayName = '',
    this.configuredModelLevels,
    required this.onSend,
    this.onSteer,
    this.onKillSwitch,
    required this.onPickModel,
    this.engineLabel = 'Codex CLI',
    this.engineId = 'codex-appserver',
    this.pendingOutbox = const [],
    this.onFlushOutbox,
    this.onCancelOutbox,
    this.cloudQueue = const [],
    this.onSteerQueued,
    this.onEditQueued,
    this.onDeleteQueued,
    this.sendOnEnter = false,
    this.reasoningEffort = WorkReasoningEffort.high,
    this.onReasoningChanged,
    this.executionTier = WorkExecutionTier.standard,
    this.onExecutionTierChanged,
    this.onReasoningAndTierChanged,
    this.pendingAttachments = const <WorkComposerAttachment>[],
    this.onPickAttachment,
    this.onRemoveAttachment,
    this.workspaceFiles = const <String>[],
    this.onRequestWorkspaceFiles,
    this.availableSkills = const <WorkSkillInfo>[],
    this.showWorkspaceBar = false,
    this.selectedWorkspaceId = '_none',
    this.selectedWorkspaceLabel = '',
    this.isNoProject = true,
    this.availableWorkspaces = const <WorkWorkspaceInfo>[],
    this.isWorkspacePinned,
    this.onSelectWorkspace,
    this.onCreateWorkspace,
    this.showBranchSelector = false,
    this.selectedBranch = '',
    this.availableBranches = const <WorkGitBranch>[],
    this.branchSwitching = false,
    this.onSelectBranch,
    this.onCreateBranch,
  });

  final bool isRunning;
  final bool isOnline;
  final WorkApprovalPolicy approvalPolicy;
  final String modelLabel;
  final String modelId;
  final String modelDisplayName;
  final List<String>? configuredModelLevels;
  final String engineLabel;
  final String engineId;
  final Future<void> Function(String text) onSend;
  final Future<void> Function(String instruction)? onSteer;
  final VoidCallback? onKillSwitch;
  final VoidCallback onPickModel;
  final List<WorkOutboxItem> pendingOutbox;
  final VoidCallback? onFlushOutbox;
  final ValueChanged<String>? onCancelOutbox;
  final List<WorkQueuedMessage> cloudQueue;
  final Future<void> Function(String queueId)? onSteerQueued;
  final Future<void> Function(WorkQueuedMessage item)? onEditQueued;
  final Future<void> Function(String queueId)? onDeleteQueued;
  final bool sendOnEnter;
  final WorkReasoningEffort reasoningEffort;
  final ValueChanged<WorkReasoningEffort>? onReasoningChanged;
  final WorkExecutionTier executionTier;
  final ValueChanged<WorkExecutionTier>? onExecutionTierChanged;
  final void Function(WorkReasoningEffort effort, WorkExecutionTier tier)? onReasoningAndTierChanged;
  final List<WorkComposerAttachment> pendingAttachments;
  final VoidCallback? onPickAttachment;
  final ValueChanged<String>? onRemoveAttachment;
  final List<String> workspaceFiles;
  final VoidCallback? onRequestWorkspaceFiles;
  final List<WorkSkillInfo> availableSkills;
  final bool showWorkspaceBar;
  final String selectedWorkspaceId;
  final String selectedWorkspaceLabel;
  final bool isNoProject;
  final List<WorkWorkspaceInfo> availableWorkspaces;
  final bool Function(WorkWorkspaceInfo ws)? isWorkspacePinned;
  final Future<void> Function(String workspaceId)? onSelectWorkspace;
  final VoidCallback? onCreateWorkspace;
  final bool showBranchSelector;
  final String selectedBranch;
  final List<WorkGitBranch> availableBranches;
  final bool branchSwitching;
  final Future<void> Function(String branch)? onSelectBranch;
  final VoidCallback? onCreateBranch;

  @override
  State<WorkComposer> createState() => WorkComposerState();
}

class WorkComposerState extends State<WorkComposer> with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final _text = WorkPromptEditingController();
  late final FocusNode _focus = FocusNode(onKeyEvent: _handleKeyEvent);
  final LayerLink _composerLayerLink = LayerLink();
  final GlobalKey _composerCardKey = GlobalKey();
  final OverlayPortalController _paletteOverlayCtrl = OverlayPortalController();
  final OverlayPortalController _queueOverlayCtrl = OverlayPortalController();
  final LayerLink _queueLayerLink = LayerLink();
  final GlobalKey _queueBarKey = GlobalKey();
  late final AnimationController _paletteAnimCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 130),
  );
  late final CurvedAnimation _paletteCurve = CurvedAnimation(parent: _paletteAnimCtrl, curve: MewMotion.decelerate);
  late final Animation<Offset> _paletteSlide = Tween<Offset>(
    begin: const Offset(0, 0.03),
    end: Offset.zero,
  ).animate(_paletteCurve);
  bool _sending = false;
  bool _paletteDismissed = false;
  bool _mentionDismissed = false;
  bool _skillDismissed = false;
  bool _paletteManualOpen = false;
  bool _queueExpanded = false;
  final Set<String> _busyQueueIds = <String>{};
  bool _workspaceFilesRequested = false;
  bool _hasOverlay = false;
  bool _wasAnyPaletteOpen = false;
  bool _overlayShowScheduled = false;
  bool _queueOverlayShowScheduled = false;
  bool _metricsRefreshScheduled = false;
  double _topPadding = 0.0;
  double _cachedComposerWidth = 0.0;
  double _cachedMaxPaletteHeight = 296.0;
  int _activeSlashIndex = 0;
  int _activeMentionIndex = 0;
  int _activeSkillIndex = 0;
  String _lastText = '';
  late final ValueNotifier<bool> _multiAgentNotifier = ValueNotifier<bool>(
    widget.executionTier == WorkExecutionTier.ultra,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _text.addListener(_onChanged);
    _focus.addListener(_onFocusChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _topPadding = MediaQuery.paddingOf(context).top;
    final hasOverlay = Overlay.maybeOf(context) != null;
    _hasOverlay = hasOverlay;
    if (hasOverlay) {
      _ensureOverlayShown();
    }
    _scheduleMetricsRefresh();
  }

  @override
  void didChangeMetrics() {
    _scheduleMetricsRefresh();
  }

  @override
  void didUpdateWidget(covariant WorkComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.workspaceFiles.isNotEmpty && widget.workspaceFiles.isEmpty) {
      _workspaceFilesRequested = false;
    }
    if (oldWidget.onRequestWorkspaceFiles != widget.onRequestWorkspaceFiles && widget.workspaceFiles.isEmpty) {
      _workspaceFilesRequested = false;
    }
    if (oldWidget.engineId != widget.engineId) {
      _activeSlashIndex = 0;
    }
    final nextMultiAgent = widget.executionTier == WorkExecutionTier.ultra;
    if (_multiAgentNotifier.value != nextMultiAgent) {
      _multiAgentNotifier.value = nextMultiAgent;
    }
    if (widget.cloudQueue.length <= 1 && _queueExpanded) {
      _queueExpanded = false;
    }
    if (oldWidget.showWorkspaceBar != widget.showWorkspaceBar ||
        oldWidget.showBranchSelector != widget.showBranchSelector) {
      _scheduleMetricsRefresh();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _text.removeListener(_onChanged);
    _focus.removeListener(_onFocusChanged);
    _text.dispose();
    _focus.dispose();
    _multiAgentNotifier.dispose();
    _paletteCurve.dispose();
    _paletteAnimCtrl.dispose();
    super.dispose();
  }

  void _ensureOverlayShown() {
    if (!_overlayShowScheduled && !_paletteOverlayCtrl.isShowing) {
      _overlayShowScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _overlayShowScheduled = false;
        if (!mounted || _paletteOverlayCtrl.isShowing) return;
        if (Overlay.maybeOf(context) != null) {
          _paletteOverlayCtrl.show();
          _refreshOverlayMetrics();
        }
      });
    }
    if (!_queueOverlayShowScheduled && widget.cloudQueue.length > 1 && !_queueOverlayCtrl.isShowing) {
      _queueOverlayShowScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _queueOverlayShowScheduled = false;
        if (!mounted || _queueOverlayCtrl.isShowing || widget.cloudQueue.length <= 1) return;
        if (Overlay.maybeOf(context) != null) {
          _queueOverlayCtrl.show();
        }
      });
    }
  }

  void _scheduleMetricsRefresh() {
    if (_metricsRefreshScheduled) return;
    _metricsRefreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _metricsRefreshScheduled = false;
      _refreshOverlayMetrics();
    });
  }

  void _refreshOverlayMetrics() {
    if (!mounted) return;
    final box = _composerCardKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize || !box.attached) return;
    final composerTop = box.localToGlobal(Offset.zero).dy;
    final composerWidth = box.size.width;
    final topLimit = _topPadding + kToolbarHeight + 52;
    final nextMaxHeight = (composerTop - topLimit - 12).clamp(112.0, 296.0);
    if ((composerWidth - _cachedComposerWidth).abs() > 0.5 || (nextMaxHeight - _cachedMaxPaletteHeight).abs() > 0.5) {
      setState(() {
        _cachedComposerWidth = composerWidth;
        _cachedMaxPaletteHeight = nextMaxHeight;
      });
    }
  }

  void _syncPaletteTransition(bool anyOpen, bool reduceMotion) {
    if (anyOpen && !_wasAnyPaletteOpen) {
      _wasAnyPaletteOpen = true;
      if (_queueExpanded) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _queueExpanded) setState(() => _queueExpanded = false);
        });
      }
      if (reduceMotion) {
        _paletteAnimCtrl.value = 1.0;
      } else {
        _paletteAnimCtrl.forward(from: 0.0);
      }
      _scheduleMetricsRefresh();
    } else if (!anyOpen && _wasAnyPaletteOpen) {
      _wasAnyPaletteOpen = false;
      _paletteAnimCtrl.stop();
      _paletteAnimCtrl.value = 0.0;
    } else if (anyOpen && reduceMotion && _paletteAnimCtrl.value < 1.0) {
      _paletteAnimCtrl.value = 1.0;
    }
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  void _onChanged() {
    final next = _text.text;
    if (next != _lastText) {
      _lastText = next;
      _paletteDismissed = false;
      _mentionDismissed = false;
      _skillDismissed = false;
      _activeSlashIndex = 0;
      _activeMentionIndex = 0;
      _activeSkillIndex = 0;
      if (_paletteManualOpen && next.isNotEmpty) {
        _paletteManualOpen = false;
      }
      if (!_workspaceFilesRequested && widget.workspaceFiles.isEmpty && _tokenBeforeCursor('@') != null) {
        _workspaceFilesRequested = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.onRequestWorkspaceFiles?.call();
        });
      }
    }
    if (mounted) setState(() {});
  }

  /// Prefills the composer without programmatically requesting soft keyboard focus.
  void setText(String value) {
    _text.text = value;
    _text.selection = TextSelection.collapsed(offset: value.length);
  }

  /// Appends a file reference or snippet onto a new line without stealing focus.
  void appendSnippet(String snippet) {
    final current = _text.text;
    final next = current.trim().isEmpty ? snippet : '$current\n$snippet';
    setText(next);
  }

  /// Inserts an inline token (such as `/skill-slug `) without stealing focus.
  void insertInline(String token) {
    final current = _text.text;
    final needsSpace = current.isNotEmpty && !current.endsWith(' ') && !current.endsWith('\n');
    setText(needsSpace ? '$current $token' : '$current$token');
  }

  void unfocus() {
    _focus.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  bool get _hasText => _text.text.trim().isNotEmpty;

  bool get _hasReadyAttachments =>
      widget.pendingAttachments.any((a) => !a.uploading && a.error == null && a.remotePath.isNotEmpty);

  bool get _canSend => _hasText || _hasReadyAttachments;

  String? get _activeSlashQuery {
    if (_paletteDismissed) return null;
    final raw = _text.text;
    if (raw.startsWith('/') && !raw.contains('\n') && !RegExp(r'\s').hasMatch(raw)) {
      return raw.substring(1);
    }
    if (_paletteManualOpen) {
      return '';
    }
    return null;
  }

  List<WorkSlashCommand> get _slashCommands {
    final query = _activeSlashQuery;
    if (query == null) return const [];
    return filterWorkSlashCommands(query, engineId: widget.engineId);
  }

  _ActiveToken? _tokenBeforeCursor(String trigger) {
    final raw = _text.text;
    if (raw.isEmpty) return null;
    final sel = _text.selection;
    if (sel.isValid && !sel.isCollapsed) return null;
    final cursor = sel.isValid && sel.baseOffset >= 0 ? sel.baseOffset.clamp(0, raw.length) : raw.length;
    if (cursor == 0) return null;

    var start = cursor;
    while (start > 0 && !_isWhitespace(raw.codeUnitAt(start - 1))) {
      start--;
    }
    if (start >= cursor || raw[start] != trigger) return null;
    if (start > 0) {
      final prev = raw.codeUnitAt(start - 1);
      if (!_isWhitespace(prev) &&
          prev != 0x28 &&
          prev != 0x5B &&
          prev != 0x7B &&
          prev != 0x2C &&
          prev != 0x3B &&
          prev != 0x22 &&
          prev != 0x27) {
        return null;
      }
    }
    return _ActiveToken(start: start, end: cursor, query: raw.substring(start + 1, cursor));
  }

  static bool _isWhitespace(int codeUnit) =>
      codeUnit == 0x20 || codeUnit == 0x0A || codeUnit == 0x0D || codeUnit == 0x09;

  List<String> _filterWorkspaceFiles(String query) {
    if (widget.workspaceFiles.isEmpty) return const [];
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return widget.workspaceFiles.take(8).toList();
    final scored = <({String path, int score, int order})>[];
    for (var i = 0; i < widget.workspaceFiles.length; i++) {
      final path = widget.workspaceFiles[i];
      final lower = path.toLowerCase();
      final base = lower.split('/').lastOrNull ?? lower;
      int score = -1;
      if (base == q) {
        score = 0;
      } else if (base.startsWith(q)) {
        score = 1;
      } else if (lower.startsWith(q)) {
        score = 2;
      } else if (base.contains(q)) {
        score = 3;
      } else if (lower.contains(q)) {
        score = 4;
      } else if (_isSubsequence(q, lower)) {
        score = 5;
      }
      if (score >= 0) {
        scored.add((path: path, score: score, order: i));
      }
    }
    scored.sort((a, b) {
      final byScore = a.score.compareTo(b.score);
      if (byScore != 0) return byScore;
      final byLen = a.path.length.compareTo(b.path.length);
      return byLen != 0 ? byLen : a.order.compareTo(b.order);
    });
    return scored.take(8).map((e) => e.path).toList();
  }

  List<WorkSkillInfo> _filterSkills(String query) {
    final enabled = widget.availableSkills.where((s) => s.enabled && s.slug.trim().isNotEmpty).toList();
    if (enabled.isEmpty) return const [];
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return enabled.take(8).toList();
    final scored = <({WorkSkillInfo skill, int score, int order})>[];
    for (var i = 0; i < enabled.length; i++) {
      final s = enabled[i];
      final slug = s.slug.toLowerCase();
      final name = s.name.toLowerCase();
      final desc = s.description.toLowerCase();
      int score = -1;
      if (slug == q) {
        score = 0;
      } else if (slug.startsWith(q)) {
        score = 1;
      } else if (name.startsWith(q)) {
        score = 2;
      } else if (slug.contains(q) || name.contains(q)) {
        score = 3;
      } else if (desc.contains(q)) {
        score = 4;
      } else if (_isSubsequence(q, slug)) {
        score = 5;
      }
      if (score >= 0) scored.add((skill: s, score: score, order: i));
    }
    scored.sort((a, b) {
      final byScore = a.score.compareTo(b.score);
      return byScore != 0 ? byScore : a.order.compareTo(b.order);
    });
    return scored.take(8).map((e) => e.skill).toList();
  }

  static bool _isSubsequence(String needle, String haystack) {
    var ni = 0;
    for (var hi = 0; hi < haystack.length && ni < needle.length; hi++) {
      if (haystack.codeUnitAt(hi) == needle.codeUnitAt(ni)) ni++;
    }
    return ni == needle.length;
  }

  void _toggleSlashPalette() {
    final visible = _slashCommands.isNotEmpty;
    setState(() {
      if (visible) {
        _paletteManualOpen = false;
        _paletteDismissed = true;
      } else {
        _paletteManualOpen = true;
        _paletteDismissed = false;
        _activeSlashIndex = 0;
      }
    });
  }

  void _acceptSlashCommand(WorkSlashCommand cmd, {required bool allowImmediateExecute}) {
    setState(() {
      _paletteManualOpen = false;
      _paletteDismissed = true;
      _activeSlashIndex = 0;
    });
    if (allowImmediateExecute && cmd.immediate && cmd.argHint.isEmpty && !_sending) {
      _text.clear();
      unawaited(HapticFeedback.lightImpact());
      unawaited(_dispatchSlashDirect('/${cmd.name}'));
      return;
    }
    final existing = _text.text.trim();
    final hasNonSlashDraft = existing.isNotEmpty && !existing.startsWith('/');
    if (hasNonSlashDraft) {
      setText('/${cmd.name} $existing');
    } else {
      setText('/${cmd.name} ');
    }
  }

  void _acceptMention(_ActiveToken token, String selectedPath) {
    final insertion = '@$selectedPath ';
    final raw = _text.text;
    final next = raw.replaceRange(token.start, token.end, insertion);
    final caret = token.start + insertion.length;
    setState(() {
      _mentionDismissed = true;
      _activeMentionIndex = 0;
    });
    _lastText = next;
    _text.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: caret),
    );
  }

  void _acceptSkill(_ActiveToken token, WorkSkillInfo skill) {
    final insertion = '\$${skill.slug} ';
    final raw = _text.text;
    final next = raw.replaceRange(token.start, token.end, insertion);
    final caret = token.start + insertion.length;
    setState(() {
      _skillDismissed = true;
      _activeSkillIndex = 0;
    });
    _lastText = next;
    _text.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: caret),
    );
  }

  Future<void> _dispatchSlashDirect(String command) async {
    setState(() => _sending = true);
    try {
      await widget.onSend(command);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }

    final key = event.logicalKey;
    // Auto-spacing closes the palette. Keep Enter working for commands such
    // as /compact even when normal message sending on Enter is disabled.
    if (event is KeyDownEvent &&
        (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) &&
        _text.text.startsWith('/') &&
        _text.text.endsWith(' ') &&
        _text.value.composing.isCollapsed &&
        HardwareKeyboard.instance.logicalKeysPressed.length == 1) {
      final invocation = parseWorkSlashInput(_text.text, engineId: widget.engineId);
      if (invocation.command?.immediate == true && invocation.args.isEmpty) {
        unawaited(_submit());
        return KeyEventResult.handled;
      }
    }
    final cmds = _isCodexOnlyPsQuery ? const <WorkSlashCommand>[] : _slashCommands;
    if (cmds.isNotEmpty) {
      if (key == LogicalKeyboardKey.arrowDown) {
        setState(() => _activeSlashIndex = (_activeSlashIndex + 1) % cmds.length);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp) {
        setState(() => _activeSlashIndex = (_activeSlashIndex - 1 + cmds.length) % cmds.length);
        return KeyEventResult.handled;
      }
      if (event is KeyDownEvent && key == LogicalKeyboardKey.escape) {
        setState(() {
          _paletteManualOpen = false;
          _paletteDismissed = true;
        });
        return KeyEventResult.handled;
      }
      if (event is KeyDownEvent && key == LogicalKeyboardKey.tab) {
        _acceptSlashCommand(cmds[_activeSlashIndex.clamp(0, cmds.length - 1)], allowImmediateExecute: false);
        return KeyEventResult.handled;
      }
      if (event is KeyDownEvent && (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter)) {
        final composing = _text.value.composing;
        final isComposing = composing.isValid && !composing.isCollapsed;
        final kb = HardwareKeyboard.instance;
        final hasMod = kb.isShiftPressed || kb.isAltPressed || kb.isControlPressed || kb.isMetaPressed;
        if (!isComposing && !hasMod) {
          _acceptSlashCommand(cmds[_activeSlashIndex.clamp(0, cmds.length - 1)], allowImmediateExecute: true);
          return KeyEventResult.handled;
        }
      }
    } else {
      final mentionToken = _mentionDismissed ? null : _tokenBeforeCursor('@');
      final mentionMatches = mentionToken == null ? const <String>[] : _filterWorkspaceFiles(mentionToken.query);
      if (mentionToken != null && mentionMatches.isNotEmpty) {
        if (key == LogicalKeyboardKey.arrowDown) {
          setState(() => _activeMentionIndex = (_activeMentionIndex + 1) % mentionMatches.length);
          return KeyEventResult.handled;
        }
        if (key == LogicalKeyboardKey.arrowUp) {
          setState(
            () => _activeMentionIndex = (_activeMentionIndex - 1 + mentionMatches.length) % mentionMatches.length,
          );
          return KeyEventResult.handled;
        }
        if (event is KeyDownEvent && key == LogicalKeyboardKey.escape) {
          setState(() => _mentionDismissed = true);
          return KeyEventResult.handled;
        }
        if (event is KeyDownEvent &&
            (key == LogicalKeyboardKey.tab ||
                key == LogicalKeyboardKey.enter ||
                key == LogicalKeyboardKey.numpadEnter)) {
          final composing = _text.value.composing;
          final isComposing = composing.isValid && !composing.isCollapsed;
          final kb = HardwareKeyboard.instance;
          final hasMod = kb.isShiftPressed || kb.isAltPressed || kb.isControlPressed || kb.isMetaPressed;
          if (!isComposing && !hasMod) {
            _acceptMention(mentionToken, mentionMatches[_activeMentionIndex.clamp(0, mentionMatches.length - 1)]);
            return KeyEventResult.handled;
          }
        }
      } else {
        final skillToken = _skillDismissed ? null : _tokenBeforeCursor(r'$');
        final skillMatches = skillToken == null ? const <WorkSkillInfo>[] : _filterSkills(skillToken.query);
        if (skillToken != null && skillMatches.isNotEmpty) {
          if (key == LogicalKeyboardKey.arrowDown) {
            setState(() => _activeSkillIndex = (_activeSkillIndex + 1) % skillMatches.length);
            return KeyEventResult.handled;
          }
          if (key == LogicalKeyboardKey.arrowUp) {
            setState(() => _activeSkillIndex = (_activeSkillIndex - 1 + skillMatches.length) % skillMatches.length);
            return KeyEventResult.handled;
          }
          if (event is KeyDownEvent && key == LogicalKeyboardKey.escape) {
            setState(() => _skillDismissed = true);
            return KeyEventResult.handled;
          }
          if (event is KeyDownEvent &&
              (key == LogicalKeyboardKey.tab ||
                  key == LogicalKeyboardKey.enter ||
                  key == LogicalKeyboardKey.numpadEnter)) {
            final composing = _text.value.composing;
            final isComposing = composing.isValid && !composing.isCollapsed;
            final kb = HardwareKeyboard.instance;
            final hasMod = kb.isShiftPressed || kb.isAltPressed || kb.isControlPressed || kb.isMetaPressed;
            if (!isComposing && !hasMod) {
              _acceptSkill(skillToken, skillMatches[_activeSkillIndex.clamp(0, skillMatches.length - 1)]);
              return KeyEventResult.handled;
            }
          }
        }
      }
    }

    if (MewDesktop.isDesktop || widget.sendOnEnter) {
      return handleDesktopComposerKeyEvent(_text, event, () => unawaited(_submit()));
    }
    return KeyEventResult.ignored;
  }

  Future<void> _submit() async {
    final trimmed = _text.text.trim();
    if (!_canSend || _sending) return;
    setState(() {
      _sending = true;
      _paletteManualOpen = false;
      _paletteDismissed = false;
      _mentionDismissed = false;
      _skillDismissed = false;
      _queueExpanded = false;
    });
    try {
      _text.clear();
      unawaited(HapticFeedback.lightImpact());
      await widget.onSend(trimmed);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  List<MewDropdownOption<WorkReasoningEffort>> _reasoningOptions(List<WorkReasoningEffort> efforts) => [
    for (final effort in efforts)
      MewDropdownOption(
        value: effort,
        label: effort.label,
        subtitle: t(effort.descZh, effort.descEn),
        icon: effort.isUltra ? Icons.auto_awesome_rounded : Icons.psychology_outlined,
        accentColor: effort.isUltra ? _kUltraAccent : null,
      ),
  ];

  void _toggleMultiAgent(bool enabled, WorkReasoningEffort displayEffort) {
    final nextTier = enabled ? WorkExecutionTier.ultra : WorkExecutionTier.standard;
    _multiAgentNotifier.value = enabled;
    if (widget.onReasoningAndTierChanged != null) {
      widget.onReasoningAndTierChanged!(displayEffort, nextTier);
    } else {
      widget.onExecutionTierChanged?.call(nextTier);
    }
  }

  bool get _isCodexOnlyPsQuery {
    final query = _activeSlashQuery;
    if (query == null) return false;
    final normalizedEngine = widget.engineId.trim().toLowerCase();
    if (normalizedEngine.isEmpty) return false;
    final isCodex = WorkCodingEngine.resolve(normalizedEngine).id == WorkCodingEngine.codex.id;
    if (isCodex) return false;
    return const {'ps', 'terminals', 'bg'}.contains(query.trim().toLowerCase());
  }

  Widget? _buildActivePalette({
    required bool paletteOpen,
    required List<WorkSlashCommand> slashCommands,
    required bool showCodexOnlyPsHint,
    required _ActiveToken? mentionToken,
    required List<String> mentionMatches,
    required _ActiveToken? skillToken,
    required List<WorkSkillInfo> skillMatches,
    required double maxHeight,
    required double bottomMargin,
  }) {
    if (paletteOpen) {
      return WorkSlashPalette(
        commands: slashCommands,
        activeIndex: _activeSlashIndex,
        engineLabel: widget.engineLabel,
        maxHeight: maxHeight,
        bottomMargin: bottomMargin,
        onHoverIndex: (idx) {
          if (_activeSlashIndex != idx) setState(() => _activeSlashIndex = idx);
        },
        onSelect: (cmd) => _acceptSlashCommand(cmd, allowImmediateExecute: true),
      );
    }
    if (showCodexOnlyPsHint) {
      final theme = Theme.of(context);
      final scheme = theme.colorScheme;
      final mew = MewThemeColors.of(context);
      final dark = theme.brightness == Brightness.dark;
      final hintCard = Container(
        key: const ValueKey('work-slash-codex-only-hint'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: mew.elevatedSurface.withValues(alpha: dark ? 0.98 : 0.99),
          borderRadius: const BorderRadius.all(Radius.circular(16)),
          border: Border.all(color: mew.cardBorder.withValues(alpha: dark ? 0.92 : 0.95), width: 0.9),
          boxShadow: MewShadows.popover(context),
        ),
        child: Row(
          children: [
            Icon(Icons.info_outline_rounded, size: 16, color: scheme.onSurfaceVariant),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                t('/ps 后台终端仅适用于 Codex CLI 节点', '/ps background terminals are specific to Codex CLI nodes'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w500),
              ),
            ),
          ],
        ),
      );
      if (bottomMargin <= 0) return hintCard;
      return Padding(
        padding: EdgeInsets.only(bottom: bottomMargin),
        child: hintCard,
      );
    }
    if (mentionToken != null && mentionMatches.isNotEmpty) {
      return _MentionAutocompletePalette<String>(
        paletteKey: const ValueKey('work-mention-palette'),
        title: t('引用文件', 'Mention file'),
        items: mentionMatches,
        activeIndex: _activeMentionIndex,
        maxHeight: maxHeight,
        bottomMargin: bottomMargin,
        onHoverIndex: (idx) {
          if (_activeMentionIndex != idx) setState(() => _activeMentionIndex = idx);
        },
        onSelect: (path) => _acceptMention(mentionToken, path),
        itemBuilder: (ctx, path, active) => (
          icon: Icons.insert_drive_file_outlined,
          label: path.split('/').lastOrNull ?? path,
          subtitle: path.contains('/') ? path : null,
        ),
      );
    }
    if (skillToken != null && skillMatches.isNotEmpty) {
      return _MentionAutocompletePalette<WorkSkillInfo>(
        paletteKey: const ValueKey('work-skill-palette'),
        title: t('调用技能', 'Use skill'),
        items: skillMatches,
        activeIndex: _activeSkillIndex,
        maxHeight: maxHeight,
        bottomMargin: bottomMargin,
        onHoverIndex: (idx) {
          if (_activeSkillIndex != idx) setState(() => _activeSkillIndex = idx);
        },
        onSelect: (skill) => _acceptSkill(skillToken, skill),
        itemBuilder: (ctx, skill, active) => (
          icon: Icons.auto_fix_high_rounded,
          label: '\$${skill.slug}',
          subtitle: skill.description.trim().isNotEmpty ? skill.description.trim() : skill.name,
        ),
      );
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final focused = _focus.hasFocus;
    final reduceMotion = MewMotion.reduceMotion(context);
    final engine = WorkCodingEngine.resolve(widget.engineId);
    final availableEfforts = WorkReasoningEffort.availableEffortsFor(
      engineId: widget.engineId,
      modelId: widget.modelId,
      modelDisplayName: widget.modelDisplayName,
      configuredModelLevels: widget.configuredModelLevels,
    );
    final displayEffort = WorkReasoningEffort.displayEffortForEngine(
      widget.reasoningEffort,
      widget.executionTier,
      widget.engineId,
    );
    final isMultiAgentActive = engine.supportsMultiAgentSwitch && widget.executionTier == WorkExecutionTier.ultra;
    final isUltraAccent = displayEffort.isUltra || isMultiAgentActive;
    final effortTriggerLabel = isMultiAgentActive
        ? '✦ ${displayEffort.label} · ${engine.multiAgentModeName}'
        : (availableEfforts.contains(displayEffort) ? null : displayEffort.label);
    final canEditEffort =
        widget.onReasoningAndTierChanged != null ||
        widget.onReasoningChanged != null ||
        widget.onExecutionTierChanged != null;
    final canToggleMultiAgent =
        engine.supportsMultiAgentSwitch &&
        (widget.onReasoningAndTierChanged != null || widget.onExecutionTierChanged != null);
    final slashCommands = _slashCommands;
    final showCodexOnlyPsHint = _isCodexOnlyPsQuery;
    final paletteOpen = !showCodexOnlyPsHint && slashCommands.isNotEmpty;
    final mentionToken = (!paletteOpen && !showCodexOnlyPsHint && !_mentionDismissed) ? _tokenBeforeCursor('@') : null;
    final mentionMatches = mentionToken == null ? const <String>[] : _filterWorkspaceFiles(mentionToken.query);
    final showMention = mentionToken != null && mentionMatches.isNotEmpty;
    final skillToken = (!paletteOpen && !showCodexOnlyPsHint && mentionToken == null && !_skillDismissed)
        ? _tokenBeforeCursor(r'$')
        : null;
    final skillMatches = skillToken == null ? const <WorkSkillInfo>[] : _filterSkills(skillToken.query);
    final showSkill = skillToken != null && skillMatches.isNotEmpty;
    final anyPaletteOpen = paletteOpen || showCodexOnlyPsHint || showMention || showSkill;
    final canSend = _canSend;

    _syncPaletteTransition(anyPaletteOpen, reduceMotion);
    if (_hasOverlay && anyPaletteOpen) {
      _scheduleMetricsRefresh();
    }

    final showQueueExpanded = _queueExpanded && widget.cloudQueue.length > 1 && !anyPaletteOpen;
    if (_hasOverlay && widget.cloudQueue.length > 1 && !_queueOverlayCtrl.isShowing) {
      _ensureOverlayShown();
    }

    final Widget composerCard = AnimatedContainer(
      key: const ValueKey('work-composer-card'),
      duration: MewMotion.duration(context, MewMotion.fast),
      curve: MewMotion.decelerate,
      decoration: BoxDecoration(
        color: mew.elevatedSurface.withValues(alpha: dark ? 0.96 : 0.98),
        borderRadius: MewRadius.rLg,
        border: Border.all(
          color: focused
              ? scheme.primary.withValues(alpha: 0.55)
              : widget.approvalPolicy == WorkApprovalPolicy.fullBypass
              ? _kBypassTint.withValues(alpha: 0.48)
              : mew.cardBorder.withValues(alpha: dark ? 0.92 : 0.96),
          width: focused ? 1.25 : 0.9,
        ),
        boxShadow: MewShadows.floating(context),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.pendingAttachments.isNotEmpty)
            SizedBox(
              height: 46,
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                scrollDirection: Axis.horizontal,
                itemCount: widget.pendingAttachments.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (ctx, idx) => _AttachmentChip(
                  attachment: widget.pendingAttachments[idx],
                  onRemove: widget.onRemoveAttachment == null
                      ? null
                      : () => widget.onRemoveAttachment!(widget.pendingAttachments[idx].id),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 5, 14, 1),
            child: TextField(
              key: const ValueKey('work-composer-input'),
              controller: _text,
              inputFormatters: [WorkSlashSpaceFormatter(widget.engineId)],
              focusNode: _focus,
              autofocus: false,
              minLines: 1,
              maxLines: 6,
              textInputAction: (widget.sendOnEnter && !MewDesktop.isDesktop)
                  ? TextInputAction.send
                  : TextInputAction.newline,
              onSubmitted: (widget.sendOnEnter && !MewDesktop.isDesktop) ? (_) => _submit() : null,
              style: theme.textTheme.bodyLarge?.copyWith(fontSize: 15, height: 1.45),
              decoration: InputDecoration(
                hintText: widget.isRunning
                    ? t('输入消息加入云端队列，或 / 调用命令…', 'Send to cloud queue, or type / for actions…')
                    : (widget.isOnline
                          ? t('布置任务，或输入 / 查看命令…', 'Assign a task, or type / for actions…')
                          : t('离线中：发送后将自动加入待发队列…', 'Offline: messages queue automatically…')),
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                filled: false,
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(9, 2, 9, 8),
            child: LayoutBuilder(
              builder: (context, rowBox) {
                final compact = rowBox.maxWidth < 330;
                final controlHeight = compact ? 30.0 : 32.0;
                final sendSize = compact ? 34.0 : 36.0;
                final gap = compact ? 5.0 : 6.0;
                final sendGap = compact ? 6.0 : 8.0;
                final sendTooltip = widget.isRunning && widget.isOnline
                    ? t('发送至云端队列', 'Send to cloud queue')
                    : (widget.isOnline ? t('发送任务', 'Send task') : t('加入离线待发队列', 'Queue offline'));
                final reasoningDropdown = ConstrainedBox(
                  constraints: BoxConstraints(minHeight: controlHeight),
                  child: MewDropdownButton<WorkReasoningEffort>(
                    key: const ValueKey('work-composer-reasoning'),
                    value: displayEffort,
                    options: _reasoningOptions(availableEfforts),
                    compact: true,
                    leadingIcon: isUltraAccent ? Icons.auto_awesome_rounded : Icons.psychology_outlined,
                    labelOverride: effortTriggerLabel,
                    tint: isUltraAccent ? _kUltraAccent : scheme.tertiary,
                    title: null,
                    maxPopoverWidth: engine.supportsMultiAgentSwitch ? 288 : 268,
                    footer: canToggleMultiAgent
                        ? WorkMultiAgentFooterSwitch(
                            key: const ValueKey('work-composer-ultracode-switch'),
                            value: widget.executionTier == WorkExecutionTier.ultra,
                            valueListenable: _multiAgentNotifier,
                            engine: engine,
                            onChanged: (enabled) => _toggleMultiAgent(enabled, displayEffort),
                          )
                        : null,
                    onChanged: !canEditEffort
                        ? null
                        : (effort) {
                            final nextTier = engine.supportsMultiAgentSwitch
                                ? widget.executionTier
                                : effort.impliedExecutionTier;
                            if (widget.onReasoningAndTierChanged != null) {
                              widget.onReasoningAndTierChanged!(effort, nextTier);
                            } else {
                              widget.onReasoningChanged?.call(effort);
                              if (!engine.supportsMultiAgentSwitch) {
                                widget.onExecutionTierChanged?.call(nextTier);
                              }
                            }
                          },
                  ),
                );
                final modelChip = _CompactChip(
                  key: const ValueKey('work-composer-model'),
                  icon: Icons.auto_awesome_rounded,
                  label: widget.modelLabel.isEmpty ? t('选择模型', 'Select model') : widget.modelLabel,
                  minHeight: controlHeight,
                  compact: compact,
                  onTap: () {
                    unfocus();
                    widget.onPickModel();
                  },
                );

                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    _SlashToggleButton(
                      key: const ValueKey('work-composer-slash'),
                      active: paletteOpen,
                      size: controlHeight,
                      compact: compact,
                      onTap: _toggleSlashPalette,
                    ),
                    if (widget.onPickAttachment != null) ...[
                      SizedBox(width: gap),
                      _AttachIconButton(
                        key: const ValueKey('work-composer-attach'),
                        size: controlHeight,
                        compact: compact,
                        onTap: () {
                          unfocus();
                          widget.onPickAttachment!();
                        },
                      ),
                    ],
                    SizedBox(width: gap),
                    Expanded(
                      child: _AdaptivePairRow(
                        spacing: gap,
                        firstPreferredFraction: isMultiAgentActive ? 0.50 : 0.46,
                        firstMaxWidth: isMultiAgentActive ? 184.0 : 148.0,
                        children: [reasoningDropdown, modelChip],
                      ),
                    ),
                    SizedBox(width: sendGap),
                    Semantics(
                      button: true,
                      enabled: canSend && !_sending,
                      label: sendTooltip,
                      child: Tooltip(
                        message: sendTooltip,
                        child: MewPressScale(
                          onTap: canSend && !_sending ? _submit : null,
                          scale: 0.9,
                          child: AnimatedContainer(
                            key: const ValueKey('work-composer-send'),
                            duration: MewMotion.duration(context, MewMotion.fast),
                            width: sendSize,
                            height: sendSize,
                            decoration: BoxDecoration(
                              color: canSend ? scheme.primary : scheme.surfaceContainerHigh,
                              shape: BoxShape.circle,
                            ),
                            child: Center(
                              child: Icon(
                                widget.isOnline ? Icons.arrow_upward_rounded : Icons.schedule_send_rounded,
                                size: compact ? 19 : 20,
                                color: canSend ? scheme.onPrimary : scheme.onSurfaceVariant.withValues(alpha: 0.55),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );

    final Widget? queueBarWidget = widget.cloudQueue.isEmpty
        ? null
        : WorkCloudQueueBar(
            items: widget.cloudQueue,
            expanded: showQueueExpanded,
            busyIds: _busyQueueIds,
            onToggleExpanded: widget.cloudQueue.length > 1
                ? () {
                    unawaited(HapticFeedback.selectionClick());
                    setState(() => _queueExpanded = !_queueExpanded);
                  }
                : null,
            onSteerQueued: widget.onSteerQueued == null
                ? null
                : (queueId) => _runQueueAction(queueId, () => widget.onSteerQueued!(queueId)),
            onEditQueued: widget.onEditQueued == null
                ? null
                : (item) => _runQueueAction(item.queueId, () => widget.onEditQueued!(item)),
            onDeleteQueued: widget.onDeleteQueued == null
                ? null
                : (queueId) => _runQueueAction(queueId, () => widget.onDeleteQueued!(queueId)),
          );

    final Widget? anchoredQueueWidget = queueBarWidget == null
        ? null
        : (_hasOverlay
              ? OverlayPortal(
                  controller: _queueOverlayCtrl,
                  overlayChildBuilder: (overlayContext) {
                    if (!showQueueExpanded) return const SizedBox.shrink();
                    final media = MediaQuery.of(overlayContext);
                    final width = _cachedComposerWidth > 0
                        ? _cachedComposerWidth
                        : (media.size.width - 24).clamp(0.0, double.infinity);
                    final popover = _WorkCloudQueuePopover(
                      items: widget.cloudQueue,
                      busyIds: _busyQueueIds,
                      onCollapse: () => setState(() => _queueExpanded = false),
                      onSteerQueued: widget.onSteerQueued == null
                          ? null
                          : (queueId) => _runQueueAction(queueId, () => widget.onSteerQueued!(queueId)),
                      onEditQueued: widget.onEditQueued == null
                          ? null
                          : (item) => _runQueueAction(item.queueId, () => widget.onEditQueued!(item)),
                      onDeleteQueued: widget.onDeleteQueued == null
                          ? null
                          : (queueId) => _runQueueAction(queueId, () => widget.onDeleteQueued!(queueId)),
                    );
                    return CompositedTransformFollower(
                      link: _queueLayerLink,
                      showWhenUnlinked: false,
                      targetAnchor: Alignment.topLeft,
                      followerAnchor: Alignment.bottomLeft,
                      offset: const Offset(0, -6),
                      child: UnconstrainedBox(
                        alignment: Alignment.bottomLeft,
                        child: SizedBox(
                          width: width,
                          child: RepaintBoundary(child: popover),
                        ),
                      ),
                    );
                  },
                  child: CompositedTransformTarget(key: _queueBarKey, link: _queueLayerLink, child: queueBarWidget),
                )
              : queueBarWidget);

    final Widget? inlineFallbackQueuePopover = (!_hasOverlay && showQueueExpanded)
        ? Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: _WorkCloudQueuePopover(
              items: widget.cloudQueue,
              busyIds: _busyQueueIds,
              onCollapse: () => setState(() => _queueExpanded = false),
              onSteerQueued: widget.onSteerQueued == null
                  ? null
                  : (queueId) => _runQueueAction(queueId, () => widget.onSteerQueued!(queueId)),
              onEditQueued: widget.onEditQueued == null
                  ? null
                  : (item) => _runQueueAction(item.queueId, () => widget.onEditQueued!(item)),
              onDeleteQueued: widget.onDeleteQueued == null
                  ? null
                  : (queueId) => _runQueueAction(queueId, () => widget.onDeleteQueued!(queueId)),
            ),
          )
        : null;

    final Widget? contextBar = widget.showWorkspaceBar ? _buildContextBar(context, scheme) : null;

    final Widget dockColumn = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ?inlineFallbackQueuePopover,
        ?anchoredQueueWidget,
        if (widget.pendingOutbox.isNotEmpty)
          _OutboxQueueStrip(
            items: widget.pendingOutbox,
            isOnline: widget.isOnline,
            onFlush: widget.onFlushOutbox,
            onCancel: widget.onCancelOutbox,
          ),
        ?contextBar,
        composerCard,
      ],
    );

    final Widget anchoredComposerCard = _hasOverlay
        ? OverlayPortal(
            controller: _paletteOverlayCtrl,
            overlayChildBuilder: (overlayContext) {
              if (!anyPaletteOpen) return const SizedBox.shrink();
              final media = MediaQuery.of(overlayContext);
              final composerWidth = _cachedComposerWidth > 0
                  ? _cachedComposerWidth
                  : (media.size.width - 24).clamp(0.0, double.infinity);
              final maxPaletteHeight = _cachedMaxPaletteHeight;
              final palette = _buildActivePalette(
                paletteOpen: paletteOpen,
                slashCommands: slashCommands,
                showCodexOnlyPsHint: showCodexOnlyPsHint,
                mentionToken: showMention ? mentionToken : null,
                mentionMatches: mentionMatches,
                skillToken: showSkill ? skillToken : null,
                skillMatches: skillMatches,
                maxHeight: maxPaletteHeight,
                bottomMargin: 0,
              );
              if (palette == null) return const SizedBox.shrink();
              final reduce = MewMotion.reduceMotion(overlayContext);
              return CompositedTransformFollower(
                link: _composerLayerLink,
                showWhenUnlinked: false,
                targetAnchor: Alignment.topLeft,
                followerAnchor: Alignment.bottomLeft,
                offset: const Offset(0, -8),
                child: UnconstrainedBox(
                  alignment: Alignment.bottomLeft,
                  child: SizedBox(
                    width: composerWidth,
                    child: RepaintBoundary(
                      child: reduce
                          ? palette
                          : FadeTransition(
                              opacity: _paletteCurve,
                              child: SlideTransition(position: _paletteSlide, child: palette),
                            ),
                    ),
                  ),
                ),
              );
            },
            child: CompositedTransformTarget(key: _composerCardKey, link: _composerLayerLink, child: dockColumn),
          )
        : dockColumn;

    final Widget? inlineFallbackPalette = (!_hasOverlay && anyPaletteOpen)
        ? _buildActivePalette(
            paletteOpen: paletteOpen,
            slashCommands: slashCommands,
            showCodexOnlyPsHint: showCodexOnlyPsHint,
            mentionToken: showMention ? mentionToken : null,
            mentionMatches: mentionMatches,
            skillToken: showSkill ? skillToken : null,
            skillMatches: skillMatches,
            maxHeight: 296.0,
            bottomMargin: 8.0,
          )
        : null;

    return RepaintBoundary(
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [?inlineFallbackPalette, anchoredComposerCard],
          ),
        ),
      ),
    );
  }

  Future<void> _runQueueAction(String queueId, Future<void> Function() action) async {
    if (_busyQueueIds.contains(queueId)) return;
    setState(() => _busyQueueIds.add(queueId));
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busyQueueIds.remove(queueId));
    }
  }

  ({List<MewDropdownOption<String>> options, String selectedValue}) _buildProjectOptions() {
    final pinned = <WorkWorkspaceInfo>[];
    final unpinned = <WorkWorkspaceInfo>[];
    for (final ws in widget.availableWorkspaces) {
      final isPinned = widget.isWorkspacePinned?.call(ws) ?? ws.pinned;
      if (isPinned) {
        pinned.add(ws);
      } else {
        unpinned.add(ws);
      }
    }
    final sorted = <WorkWorkspaceInfo>[...pinned, ...unpinned];
    final options = <MewDropdownOption<String>>[
      MewDropdownOption<String>(
        key: const ValueKey('work-composer-project-opt-_none'),
        value: '_none',
        label: t('无项目', 'No Project'),
        subtitle: t('临时会话，不绑定 Git 仓库', 'Scratch session without Git'),
        icon: Icons.auto_awesome_outlined,
      ),
    ];

    String? matchedValue;
    final wantedId = widget.selectedWorkspaceId.trim();
    for (var i = 0; i < sorted.length; i++) {
      final ws = sorted[i];
      final wsId = ws.id.trim().isNotEmpty ? ws.id.trim() : ws.path.trim();
      if (wsId.isEmpty) continue;
      final isPinned = i < pinned.length;
      final sub = [
        ws.path.trim(),
        if (ws.isGitRepo && ws.gitBranch.trim().isNotEmpty) '⎇ ${ws.gitBranch.trim()}',
      ].where((s) => s.isNotEmpty).join(' · ');
      if (!widget.isNoProject && matchedValue == null && (wsId == wantedId || ws.path.trim() == wantedId)) {
        matchedValue = wsId;
      }
      options.add(
        MewDropdownOption<String>(
          key: ValueKey('work-composer-project-opt-$wsId'),
          value: wsId,
          label: ws.name.trim().isNotEmpty ? ws.name.trim() : wsId,
          subtitle: sub.isNotEmpty ? sub : null,
          icon: Icons.folder_outlined,
          badge: isPinned ? t('置顶', 'Pinned') : null,
          dividerBefore: i == 0,
        ),
      );
    }

    final String effectiveValue;
    if (widget.isNoProject) {
      effectiveValue = '_none';
    } else if (matchedValue != null) {
      effectiveValue = matchedValue;
    } else if (wantedId.isNotEmpty && wantedId != '_none') {
      effectiveValue = wantedId;
      final fallbackLabel = widget.selectedWorkspaceLabel.trim().isNotEmpty
          ? widget.selectedWorkspaceLabel.trim()
          : (wantedId.split('/').where((s) => s.isNotEmpty).lastOrNull ?? wantedId);
      options.add(
        MewDropdownOption<String>(
          key: ValueKey('work-composer-project-opt-$wantedId'),
          value: wantedId,
          label: fallbackLabel,
          subtitle: wantedId,
          icon: Icons.folder_outlined,
          dividerBefore: sorted.isEmpty,
        ),
      );
    } else {
      effectiveValue = '_none';
    }

    return (options: options, selectedValue: effectiveValue);
  }

  List<MewDropdownOption<String>> _buildBranchOptions() {
    final localBranches = <WorkGitBranch>[];
    final localNames = <String>{};
    final localUpstreams = <String>{};
    for (final b in widget.availableBranches) {
      final name = b.name.trim();
      if (name.isEmpty) continue;
      if (!b.remote && localNames.add(name)) {
        localBranches.add(b);
        final upstream = b.upstream.trim();
        if (upstream.isNotEmpty) localUpstreams.add(upstream);
      }
    }
    final remoteOnly = <WorkGitBranch>[];
    final seenRemote = <String>{};
    for (final b in widget.availableBranches) {
      final name = b.name.trim();
      if (name.isEmpty || !b.remote) continue;
      if (localNames.contains(name) || localUpstreams.contains(name)) continue;
      if (name.startsWith('origin/') && localNames.contains(name.substring(7))) continue;
      if (!seenRemote.add(name)) continue;
      remoteOnly.add(b);
    }

    final hasExplicitCurrent = localBranches.any((b) => b.current);
    final selectedTrimmed = widget.selectedBranch.trim();
    final options = <MewDropdownOption<String>>[];
    for (final b in localBranches) {
      final name = b.name.trim();
      final isCurrent = b.current || (!hasExplicitCurrent && name == selectedTrimmed);
      options.add(
        MewDropdownOption<String>(
          key: ValueKey('work-composer-branch-opt-$name'),
          value: name,
          label: name,
          subtitle: b.upstream.trim().isNotEmpty ? b.upstream.trim() : null,
          icon: Icons.call_split_rounded,
          badge: isCurrent ? t('当前', 'Current') : null,
        ),
      );
    }
    for (var i = 0; i < remoteOnly.length; i++) {
      final b = remoteOnly[i];
      final name = b.name.trim();
      options.add(
        MewDropdownOption<String>(
          key: ValueKey('work-composer-branch-opt-$name'),
          value: name,
          label: name,
          subtitle: b.upstream.trim().isNotEmpty ? b.upstream.trim() : null,
          icon: Icons.cloud_outlined,
          badge: t('远端', 'Remote'),
          dividerBefore: i == 0 && localBranches.isNotEmpty,
        ),
      );
    }
    return options;
  }

  Widget _buildContextBar(BuildContext context, ColorScheme scheme) {
    final projectData = _buildProjectOptions();
    final projectLabel = widget.isNoProject
        ? t('无项目', 'No Project')
        : (widget.selectedWorkspaceLabel.trim().isNotEmpty
              ? widget.selectedWorkspaceLabel.trim()
              : widget.selectedWorkspaceId);
    final showBranch = !widget.isNoProject && widget.showBranchSelector && widget.selectedBranch.trim().isNotEmpty;
    final branchOptions = showBranch ? _buildBranchOptions() : const <MewDropdownOption<String>>[];

    final projectPill = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 32),
      child: MewDropdownButton<String>(
        key: const ValueKey('work-composer-project'),
        value: projectData.selectedValue,
        options: projectData.options,
        compact: true,
        alignRight: false,
        maxPopoverWidth: 268,
        leadingIcon: widget.isNoProject ? Icons.auto_awesome_outlined : Icons.folder_outlined,
        labelOverride: projectLabel,
        footer: widget.onCreateWorkspace == null
            ? null
            : _DropdownFooterAction(
                key: const ValueKey('work-composer-project-create'),
                icon: Icons.add_rounded,
                label: t('新建项目', 'New project'),
                onTap: widget.onCreateWorkspace!,
              ),
        onChanged: widget.onSelectWorkspace == null
            ? null
            : (wsId) {
                if (wsId != projectData.selectedValue) {
                  unawaited(widget.onSelectWorkspace!(wsId));
                }
              },
      ),
    );

    final Widget content;
    if (showBranch) {
      final branchPill = ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 32),
        child: MewDropdownButton<String>(
          key: const ValueKey('work-composer-branch'),
          value: widget.selectedBranch,
          options: branchOptions,
          compact: true,
          alignRight: false,
          maxPopoverWidth: 256,
          leadingIcon: Icons.call_split_rounded,
          tint: scheme.secondary,
          labelOverride: widget.selectedBranch,
          enabled: !widget.branchSwitching && widget.availableBranches.isNotEmpty,
          footer: widget.onCreateBranch == null
              ? null
              : _DropdownFooterAction(
                  key: const ValueKey('work-composer-branch-create'),
                  icon: Icons.add_rounded,
                  label: t('新建分支', 'New branch'),
                  onTap: widget.onCreateBranch!,
                ),
          onChanged: widget.onSelectBranch == null
              ? null
              : (branch) {
                  if (branch != widget.selectedBranch) {
                    unawaited(widget.onSelectBranch!(branch));
                  }
                },
        ),
      );
      content = _AdaptivePairRow(
        spacing: 8,
        firstPreferredFraction: 0.60,
        firstMaxWidth: 268,
        secondMaxWidth: 256,
        children: [projectPill, branchPill],
      );
    } else {
      content = Align(alignment: Alignment.centerLeft, child: projectPill);
    }

    return Padding(
      key: const ValueKey('work-composer-context-bar'),
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 7),
      child: content,
    );
  }
}

class _DropdownFooterAction extends StatelessWidget {
  const _DropdownFooterAction({super.key, required this.icon, required this.label, required this.onTap});

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext footerCtx) {
    final scheme = Theme.of(footerCtx).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      child: TextButton.icon(
        style: TextButton.styleFrom(
          alignment: Alignment.centerLeft,
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          minimumSize: const Size.fromHeight(36),
          shape: const RoundedRectangleBorder(borderRadius: MewRadius.rSm),
          foregroundColor: scheme.primary,
        ),
        onPressed: () {
          Navigator.of(footerCtx).pop();
          onTap();
        },
        icon: Icon(icon, size: 17),
        label: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(footerCtx).textTheme.labelMedium
              ?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
        ),
      ),
    );
  }
}

class _AttachIconButton extends StatelessWidget {
  const _AttachIconButton({super.key, required this.onTap, this.size = 32, this.compact = false});

  final VoidCallback onTap;
  final double size;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final label = t('添加图片或文件附件', 'Attach image or file');
    return Semantics(
      button: true,
      label: label,
      child: Tooltip(
        message: label,
        child: Material(
          color: mew.cardSurface,
          shape: CircleBorder(side: BorderSide(color: mew.cardBorder, width: 0.85)),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: SizedBox(
              width: size,
              height: size,
              child: Center(
                child: Icon(Icons.attach_file_rounded, size: compact ? 16 : 17, color: scheme.onSurfaceVariant),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AttachmentChip extends StatelessWidget {
  const _AttachmentChip({required this.attachment, this.onRemove});

  final WorkComposerAttachment attachment;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final hasError = attachment.error != null && attachment.error!.isNotEmpty;
    final borderColor = hasError
        ? scheme.error.withValues(alpha: 0.55)
        : attachment.uploading
        ? scheme.primary.withValues(alpha: 0.45)
        : mew.cardBorder;
    final bgColor = hasError ? scheme.error.withValues(alpha: 0.08) : mew.cardSurface;

    return Tooltip(
      message: hasError ? attachment.error! : attachment.filename,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 200),
        child: Material(
          color: bgColor,
          shape: RoundedRectangleBorder(
            borderRadius: MewRadius.rSm,
            side: BorderSide(color: borderColor, width: 0.85),
          ),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(5, 3, 4, 3),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (attachment.previewBytes != null)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(5),
                    child: Image.memory(
                      attachment.previewBytes!,
                      width: 24,
                      height: 24,
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                    ),
                  )
                else
                  Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: (hasError ? scheme.error : scheme.primary).withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Icon(
                      hasError
                          ? Icons.error_outline_rounded
                          : (attachment.isImage ? Icons.image_outlined : Icons.attach_file_rounded),
                      size: 14,
                      color: hasError ? scheme.error : scheme.primary,
                    ),
                  ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    attachment.filename,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: hasError ? scheme.error : scheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (attachment.uploading) ...[
                  const SizedBox(width: 6),
                  const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.8)),
                ],
                if (onRemove != null) ...[
                  const SizedBox(width: 2),
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: onRemove,
                    child: Padding(
                      padding: const EdgeInsets.all(2),
                      child: Icon(Icons.close_rounded, size: 14, color: scheme.onSurfaceVariant),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MentionAutocompletePalette<T> extends StatelessWidget {
  const _MentionAutocompletePalette({
    required this.paletteKey,
    required this.title,
    required this.items,
    required this.activeIndex,
    required this.onSelect,
    required this.itemBuilder,
    this.onHoverIndex,
    this.maxHeight = 296.0,
    this.bottomMargin = 8.0,
  });

  final Key paletteKey;
  final String title;
  final List<T> items;
  final int activeIndex;
  final ValueChanged<T> onSelect;
  final ValueChanged<int>? onHoverIndex;
  final double maxHeight;
  final double bottomMargin;
  final ({IconData icon, String label, String? subtitle}) Function(BuildContext context, T item, bool active)
  itemBuilder;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final safeIdx = activeIndex.clamp(0, items.length - 1);
    const radius = BorderRadius.all(Radius.circular(18));

    final palette = ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Container(
        key: paletteKey,
        decoration: BoxDecoration(borderRadius: radius, boxShadow: MewShadows.popover(context)),
        child: Material(
          color: mew.elevatedSurface.withValues(alpha: dark ? 0.98 : 0.99),
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.92 : 0.95), width: 0.9),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 9, 14, 5),
                child: Text(
                  title,
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var idx = 0; idx < items.length; idx++) ...[
                        if (idx > 0) const SizedBox(height: 2),
                        Builder(
                          builder: (ctx) {
                            final item = items[idx];
                            final active = idx == safeIdx;
                            final meta = itemBuilder(ctx, item, active);
                            final rowBg = active
                                ? (dark
                                      ? scheme.surfaceContainerHigh.withValues(alpha: 0.92)
                                      : mew.accentSoft.withValues(alpha: 0.92))
                                : Colors.transparent;
                            return MouseRegion(
                              onEnter: (_) => onHoverIndex?.call(idx),
                              child: Material(
                                color: rowBg,
                                borderRadius: const BorderRadius.all(Radius.circular(10)),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: () {
                                    unawaited(HapticFeedback.selectionClick());
                                    onSelect(item);
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                                    child: Row(
                                      children: [
                                        Icon(
                                          meta.icon,
                                          size: 16,
                                          color: active ? scheme.primary : scheme.onSurfaceVariant,
                                        ),
                                        const SizedBox(width: 9),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Text(
                                                meta.label,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: theme.textTheme.bodySmall?.copyWith(
                                                  fontWeight: FontWeight.w700,
                                                  color: scheme.onSurface,
                                                ),
                                              ),
                                              if (meta.subtitle != null && meta.subtitle!.isNotEmpty)
                                                Text(
                                                  meta.subtitle!,
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                  style: theme.textTheme.labelSmall?.copyWith(
                                                    fontSize: 11,
                                                    color: scheme.onSurfaceVariant,
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    if (bottomMargin <= 0) return palette;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomMargin),
      child: palette,
    );
  }
}

const Color _kBypassTint = Color(0xFFD9532F);

class _OutboxQueueStrip extends StatelessWidget {
  const _OutboxQueueStrip({required this.items, required this.isOnline, this.onFlush, this.onCancel});

  final List<WorkOutboxItem> items;
  final bool isOnline;
  final VoidCallback? onFlush;
  final ValueChanged<String>? onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final item in items.take(3))
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: CustomPaint(
                painter: _DashedBorderPainter(color: mew.warning.withValues(alpha: 0.7), radius: MewRadius.sm),
                child: Container(
                  key: ValueKey('work-outbox-item-${item.clientMsgId}'),
                  padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
                  decoration: BoxDecoration(color: mew.warning.withValues(alpha: 0.08), borderRadius: MewRadius.rSm),
                  child: Row(
                    children: [
                      Icon(Icons.cloud_off_rounded, size: 16, color: mew.warning),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _describeOutboxItem(item),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
                            ),
                            Text(
                              item.lastError != null && item.lastError!.isNotEmpty
                                  ? t(
                                      '待重试(${item.retryCount}) · ${truncate(item.lastError!, 36)}',
                                      'Retry (${item.retryCount}) · ${truncate(item.lastError!, 36)}',
                                    )
                                  : t('离线待发队列 · 联网后自动按序发送', 'Queued offline · auto-replays on reconnect'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                            ),
                          ],
                        ),
                      ),
                      if (isOnline && onFlush != null)
                        TextButton(
                          key: ValueKey('work-outbox-flush-${item.clientMsgId}'),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          onPressed: onFlush,
                          child: Text(t('重发', 'Retry')),
                        ),
                      if (onCancel != null)
                        IconButton(
                          key: ValueKey('work-outbox-cancel-${item.clientMsgId}'),
                          tooltip: t('撤回待发指令', 'Cancel queued item'),
                          visualDensity: VisualDensity.compact,
                          iconSize: 17,
                          onPressed: () => onCancel!(item.clientMsgId),
                          icon: Icon(Icons.close_rounded, color: scheme.onSurfaceVariant),
                        ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  String _describeOutboxItem(WorkOutboxItem item) {
    final prompt = asStr(item.payload['prompt'] ?? item.payload['instruction'] ?? item.payload['text']);
    if (prompt.isNotEmpty) return truncate(prompt.replaceAll(RegExp(r'\s+'), ' '), 60);
    return switch (item.kind) {
      'approval.respond' => t(
        '审批回复 (${asStr(item.payload['decision'])})',
        'Approval (${asStr(item.payload['decision'])})',
      ),
      'turn.steer' => t('纠偏指令', 'Steer instruction'),
      _ => item.kind,
    };
  }
}

class _DashedBorderPainter extends CustomPainter {
  const _DashedBorderPainter({required this.color, required this.radius});

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rrect = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius));
    final path = Path()..addRRect(rrect);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1;
    const dashWidth = 5.0;
    const dashGap = 4.0;
    for (final metric in path.computeMetrics()) {
      var dist = 0.0;
      while (dist < metric.length) {
        final end = (dist + dashWidth).clamp(0.0, metric.length);
        canvas.drawPath(metric.extractPath(dist, end), paint);
        dist += dashWidth + dashGap;
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorderPainter oldDelegate) => oldDelegate.color != color || oldDelegate.radius != radius;
}

const Color _kUltraAccent = Color(0xFFB35F2C);

/// Resolves the active work model's identifier, display name, and configured
/// thinking intensity levels from synced node inventory and authorized local
/// providers.
({String modelId, String displayName, List<String>? reasoningLevels}) resolveWorkModelReasoningSpec({
  required AppSettings settings,
  required String modelRef,
  WorkVaultSyncStatus? syncStatus,
  Set<String>? syncedProviderIds,
}) {
  final trimmed = modelRef.trim();
  if (trimmed.isEmpty) {
    return (modelId: '', displayName: '', reasoningLevels: null);
  }
  final slash = trimmed.indexOf('/');
  final refProviderId = (slash > 0 && slash < trimmed.length - 1) ? trimmed.substring(0, slash) : '';
  final refModelId = (slash > 0 && slash < trimmed.length - 1) ? trimmed.substring(slash + 1) : trimmed;

  WorkVaultModelSummary? matchedRemote;
  if (syncStatus != null && syncStatus.providers.isNotEmpty) {
    WorkVaultModelSummary? matchInInventory(WorkVaultProviderInventory inv) {
      for (final entry in inv.modelEntries) {
        final eid = entry.id.trim();
        final elocal = entry.localId.trim();
        if (eid == refModelId || elocal == refModelId || eid == trimmed || elocal == trimmed) {
          return entry;
        }
      }
      return null;
    }

    if (refProviderId.isNotEmpty) {
      for (final inv in syncStatus.providers) {
        if (inv.id == refProviderId || inv.aliasIds.contains(refProviderId)) {
          matchedRemote = matchInInventory(inv);
          if (matchedRemote != null) break;
        }
      }
    }
    if (matchedRemote == null) {
      for (final inv in syncStatus.providers) {
        matchedRemote = matchInInventory(inv);
        if (matchedRemote != null) break;
      }
    }
  }

  if (matchedRemote != null && matchedRemote.reasoningLevels.isNotEmpty) {
    return (
      modelId: matchedRemote.id.trim().isNotEmpty ? matchedRemote.id.trim() : refModelId,
      displayName: matchedRemote.displayName.trim(),
      reasoningLevels: matchedRemote.reasoningLevels,
    );
  }

  final localId = resolveLocalModelId(settings, trimmed);
  if (localId != null) {
    final found = settings.findModel(localId);
    if (found != null &&
        (syncedProviderIds == null || syncedProviderIds.isEmpty || syncedProviderIds.contains(found.provider.id))) {
      return (
        modelId: found.model.modelId,
        displayName: found.model.displayName,
        reasoningLevels: found.model.effectiveReasoningLevels.map((e) => e.name).toList(),
      );
    }
  }

  if (matchedRemote != null) {
    return (
      modelId: matchedRemote.id.trim().isNotEmpty ? matchedRemote.id.trim() : refModelId,
      displayName: matchedRemote.displayName.trim(),
      reasoningLevels: null,
    );
  }

  return (modelId: refModelId, displayName: '', reasoningLevels: null);
}

/// Sleek animated `UltraCode` multi-agent switch rendered in the footer of the
/// reasoning effort dropdown for Claude Code and OpenCode.
class WorkMultiAgentFooterSwitch extends StatefulWidget {
  const WorkMultiAgentFooterSwitch({
    super.key,
    required this.value,
    this.valueListenable,
    required this.engine,
    required this.onChanged,
  });

  final bool value;
  final ValueListenable<bool>? valueListenable;
  final WorkCodingEngine engine;
  final ValueChanged<bool> onChanged;

  @override
  State<WorkMultiAgentFooterSwitch> createState() => _WorkMultiAgentFooterSwitchState();
}

class _WorkMultiAgentFooterSwitchState extends State<WorkMultiAgentFooterSwitch> {
  late bool _localValue = widget.value;

  @override
  void didUpdateWidget(covariant WorkMultiAgentFooterSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value) {
      _localValue = widget.value;
    }
  }

  void _toggle(bool current) {
    final next = !current;
    unawaited(HapticFeedback.selectionClick());
    if (widget.valueListenable == null) {
      setState(() => _localValue = next);
    }
    widget.onChanged(next);
  }

  Widget _buildCard(BuildContext context, bool enabled) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final reduceMotion = MewMotion.reduceMotion(context);
    final duration = MewMotion.duration(context, MewMotion.fast);
    final accent = _kUltraAccent;
    final badgeLabel = widget.engine.isOpenCode ? 'OPENCODE SWARM' : 'MULTI-AGENT';
    final titleColor = enabled ? (dark ? const Color(0xFFF3B588) : accent) : scheme.onSurface;
    final badgeBg = enabled
        ? accent.withValues(alpha: dark ? 0.28 : 0.16)
        : scheme.surfaceContainerHigh.withValues(alpha: dark ? 0.80 : 0.90);
    final badgeFg = enabled ? (dark ? const Color(0xFFF6C6A1) : accent) : scheme.onSurfaceVariant;

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 7, 8, 8),
      child: Semantics(
        button: true,
        toggled: enabled,
        label: '${widget.engine.multiAgentModeName} $badgeLabel',
        child: MewPressScale(
          scale: 0.975,
          haptic: false,
          onTap: () => _toggle(enabled),
          child: MewAnimatedSurface(
            duration: MewMotion.fast,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            color: enabled
                ? accent.withValues(alpha: dark ? 0.22 : 0.11)
                : mew.cardSurface.withValues(alpha: dark ? 0.65 : 0.85),
            borderColor: enabled
                ? accent.withValues(alpha: dark ? 0.62 : 0.45)
                : mew.cardBorder.withValues(alpha: 0.80),
            borderWidth: enabled ? 1.0 : 0.8,
            borderRadius: MewRadius.rSm,
            boxShadow: (enabled && !reduceMotion && !MewPerf.shouldSimplifyShadows(context))
                ? [
                    BoxShadow(
                      color: accent.withValues(alpha: dark ? 0.22 : 0.14),
                      blurRadius: 10,
                      offset: const Offset(0, 2),
                    ),
                  ]
                : null,
            child: Row(
              children: [
                AnimatedContainer(
                  duration: duration,
                  curve: MewMotion.decelerate,
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: enabled
                        ? accent.withValues(alpha: dark ? 0.28 : 0.18)
                        : scheme.surfaceContainerHigh.withValues(alpha: 0.85),
                  ),
                  child: Icon(
                    enabled ? Icons.auto_awesome_rounded : Icons.hub_outlined,
                    size: 15,
                    color: enabled ? accent : scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            flex: 2,
                            child: Text(
                              widget.engine.multiAgentModeName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelLarge?.copyWith(
                                fontSize: 12.8,
                                fontWeight: FontWeight.w700,
                                color: titleColor,
                                height: 1.15,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Flexible(
                            child: AnimatedContainer(
                              duration: duration,
                              curve: MewMotion.decelerate,
                              padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1.5),
                              decoration: BoxDecoration(color: badgeBg, borderRadius: MewRadius.rPill),
                              child: Text(
                                badgeLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  fontSize: 8.6,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: 0.35,
                                  color: badgeFg,
                                  height: 1.15,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        widget.engine.multiAgentSubtitle(zh: I18n.isZh),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          fontSize: 10.6,
                          color: scheme.onSurfaceVariant,
                          height: 1.2,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                AnimatedContainer(
                  duration: duration,
                  curve: MewMotion.decelerate,
                  width: 38,
                  height: 22,
                  padding: const EdgeInsets.all(2.5),
                  decoration: BoxDecoration(
                    borderRadius: MewRadius.rPill,
                    color: enabled ? accent : scheme.onSurfaceVariant.withValues(alpha: dark ? 0.34 : 0.22),
                  ),
                  child: AnimatedAlign(
                    duration: duration,
                    curve: MewMotion.decelerate,
                    alignment: enabled ? Alignment.centerRight : Alignment.centerLeft,
                    child: Container(
                      width: 17,
                      height: 17,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.white,
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.16),
                            blurRadius: 3,
                            offset: const Offset(0, 1),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final listenable = widget.valueListenable;
    if (listenable == null) {
      return _buildCard(context, _localValue);
    }
    return ValueListenableBuilder<bool>(
      valueListenable: listenable,
      builder: (context, enabled, _) => _buildCard(context, enabled),
    );
  }
}

class _SlashToggleButton extends StatelessWidget {
  const _SlashToggleButton({
    super.key,
    required this.active,
    required this.onTap,
    this.size = 32,
    this.compact = false,
  });

  final bool active;
  final VoidCallback onTap;
  final double size;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final label = t('命令面板 (/)', 'Actions palette (/)');

    return Semantics(
      button: true,
      toggled: active,
      label: label,
      child: Tooltip(
        message: label,
        child: Material(
          color: active ? scheme.primary.withValues(alpha: dark ? 0.24 : 0.14) : mew.cardSurface,
          shape: CircleBorder(
            side: BorderSide(
              color: active ? scheme.primary.withValues(alpha: 0.56) : mew.cardBorder,
              width: active ? 1.0 : 0.85,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: SizedBox(
              width: size,
              height: size,
              child: Center(
                child: Text(
                  '/',
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: active ? scheme.primary : scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w800,
                    fontSize: compact ? 13.0 : 13.5,
                    height: 1.0,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CompactChip extends StatelessWidget {
  const _CompactChip({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.minHeight = 32,
    this.compact = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final double minHeight;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    return Semantics(
      button: true,
      label: '${t('切换模型', 'Switch model')}: $label',
      child: Tooltip(
        message: label,
        child: Material(
          color: mew.cardSurface,
          shape: StadiumBorder(side: BorderSide(color: mew.cardBorder, width: 0.85)),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: minHeight),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: compact ? 8 : 9, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: compact ? 13.5 : 14.5, color: scheme.onSurfaceVariant),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontSize: compact ? 11.8 : 12.4,
                          height: 1.2,
                          letterSpacing: 0.0,
                          color: scheme.onSurface.withValues(alpha: 0.88),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Floating cloud-persisted FIFO queue pill displayed directly above [WorkComposer].
///
/// Shows `#1` inline with three compact icon-only actions (steer, edit, delete).
/// When more than one item is queued, adds a subtle stacked-card peek and a
/// clickable count toggle that opens [_WorkCloudQueuePopover].
class WorkCloudQueueBar extends StatelessWidget {
  const WorkCloudQueueBar({
    super.key,
    required this.items,
    this.expanded = false,
    this.busyIds = const <String>{},
    this.onToggleExpanded,
    this.onSteerQueued,
    this.onEditQueued,
    this.onDeleteQueued,
  });

  final List<WorkQueuedMessage> items;
  final bool expanded;
  final Set<String> busyIds;
  final VoidCallback? onToggleExpanded;
  final Future<void> Function(String queueId)? onSteerQueued;
  final Future<void> Function(WorkQueuedMessage item)? onEditQueued;
  final Future<void> Function(String queueId)? onDeleteQueued;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final hasMore = items.length > 1;
    final first = items.first;
    final borderColor = scheme.primary.withValues(alpha: dark ? 0.30 : 0.22);
    final cardBg = Color.alphaBlend(
      scheme.primary.withValues(alpha: dark ? 0.07 : 0.035),
      mew.elevatedSurface.withValues(alpha: dark ? 0.96 : 0.98),
    );
    final preview = _queueItemPreview(first);

    final Widget barCard = Container(
      key: const ValueKey('work-cloud-queue-bar'),
      constraints: const BoxConstraints(minHeight: 38),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: borderColor, width: 0.85),
        boxShadow: MewShadows.soft(context),
      ),
      clipBehavior: Clip.antiAlias,
      child: Material(
        type: MaterialType.transparency,
        child: Row(
          children: [
            Expanded(
              child: InkWell(
                onTap: hasMore ? onToggleExpanded : null,
                child: Padding(
                  padding: const EdgeInsets.only(left: 10, right: 6),
                  child: Row(
                    children: [
                      Icon(Icons.cloud_queue_rounded, size: 15, color: scheme.primary),
                      const SizedBox(width: 6),
                      if (expanded && hasMore)
                        Expanded(
                          child: Text(
                            t('云端队列 · ${items.length} 条待发', 'Cloud queue · ${items.length} queued'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSurface,
                              fontWeight: FontWeight.w700,
                              fontSize: 11.6,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        )
                      else ...[
                        const _QueuePositionBadge(position: 1),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            preview,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurface.withValues(alpha: 0.90),
                              fontWeight: FontWeight.w500,
                              fontSize: 12.2,
                              height: 1.2,
                            ),
                          ),
                        ),
                        if (first.images.isNotEmpty) ...[
                          const SizedBox(width: 5),
                          Icon(Icons.image_outlined, size: 12.5, color: scheme.onSurfaceVariant),
                          const SizedBox(width: 2),
                          Text(
                            '${first.images.length}',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
            ),
            if (hasMore)
              Padding(
                padding: EdgeInsets.only(right: expanded ? 6 : 2),
                child: Material(
                  color: scheme.primary.withValues(alpha: dark ? 0.18 : 0.10),
                  borderRadius: MewRadius.rPill,
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: const ValueKey('work-cloud-queue-toggle'),
                    onTap: onToggleExpanded,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            expanded ? t('收起', 'Hide') : '+${items.length - 1}',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.primary,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                          const SizedBox(width: 1),
                          Icon(
                            expanded ? Icons.keyboard_arrow_down_rounded : Icons.keyboard_arrow_up_rounded,
                            size: 13.5,
                            color: scheme.primary,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            if (!expanded)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: _QueueItemActions(
                  item: first,
                  busy: busyIds.contains(first.queueId),
                  onSteerQueued: onSteerQueued,
                  onEditQueued: onEditQueued,
                  onDeleteQueued: onDeleteQueued,
                ),
              ),
          ],
        ),
      ),
    );

    return Padding(
      padding: EdgeInsets.only(top: hasMore && !expanded ? 5 : 0, bottom: 6),
      child: hasMore && !expanded
          ? Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  left: 8,
                  right: 8,
                  top: -4,
                  height: 16,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: cardBg.withValues(alpha: dark ? 0.56 : 0.72),
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(11)),
                      border: Border.all(color: borderColor.withValues(alpha: 0.65), width: 0.75),
                    ),
                  ),
                ),
                Padding(padding: const EdgeInsets.only(top: 1), child: barCard),
              ],
            )
          : barCard,
    );
  }
}

class _WorkCloudQueuePopover extends StatelessWidget {
  const _WorkCloudQueuePopover({
    required this.items,
    required this.busyIds,
    required this.onCollapse,
    this.onSteerQueued,
    this.onEditQueued,
    this.onDeleteQueued,
  });

  final List<WorkQueuedMessage> items;
  final Set<String> busyIds;
  final VoidCallback onCollapse;
  final Future<void> Function(String queueId)? onSteerQueued;
  final Future<void> Function(WorkQueuedMessage item)? onEditQueued;
  final Future<void> Function(String queueId)? onDeleteQueued;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    const radius = BorderRadius.all(Radius.circular(16));

    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 236),
      child: Container(
        key: const ValueKey('work-cloud-queue-expanded'),
        decoration: BoxDecoration(borderRadius: radius, boxShadow: MewShadows.popover(context)),
        child: Material(
          color: mew.elevatedSurface.withValues(alpha: dark ? 0.98 : 0.99),
          shape: RoundedRectangleBorder(
            borderRadius: radius,
            side: BorderSide(color: mew.cardBorder.withValues(alpha: dark ? 0.92 : 0.95), width: 0.9),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 6, 6),
                child: Row(
                  children: [
                    Icon(Icons.cloud_queue_rounded, size: 14.5, color: scheme.primary),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        t('云端待发队列（${items.length}）', 'Cloud Queue (${items.length})'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                    Tooltip(
                      message: t('收起队列', 'Collapse queue'),
                      child: InkWell(
                        borderRadius: MewRadius.rPill,
                        onTap: onCollapse,
                        child: Padding(
                          padding: const EdgeInsets.all(4),
                          child: Icon(Icons.keyboard_arrow_down_rounded, size: 17, color: scheme.onSurfaceVariant),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: mew.subtleBorder),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  itemCount: items.length,
                  separatorBuilder: (_, _) =>
                      Divider(height: 1, indent: 36, endIndent: 10, color: mew.subtleBorder.withValues(alpha: 0.8)),
                  itemBuilder: (ctx, index) {
                    final item = items[index];
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(10, 5, 6, 5),
                      child: Row(
                        children: [
                          _QueuePositionBadge(position: index + 1),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              _queueItemPreview(item),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: scheme.onSurface,
                                fontWeight: FontWeight.w500,
                                fontSize: 12.2,
                                height: 1.32,
                              ),
                            ),
                          ),
                          if (item.images.isNotEmpty) ...[
                            const SizedBox(width: 5),
                            Icon(Icons.image_outlined, size: 12.5, color: scheme.onSurfaceVariant),
                            const SizedBox(width: 2),
                            Text(
                              '${item.images.length}',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                                fontSize: 10.5,
                                fontFeatures: const [FontFeature.tabularFigures()],
                              ),
                            ),
                          ],
                          const SizedBox(width: 4),
                          _QueueItemActions(
                            item: item,
                            busy: busyIds.contains(item.queueId),
                            onSteerQueued: onSteerQueued,
                            onEditQueued: onEditQueued,
                            onDeleteQueued: onDeleteQueued,
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _QueuePositionBadge extends StatelessWidget {
  const _QueuePositionBadge({required this.position});

  final int position;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
      decoration: BoxDecoration(
        color: scheme.primary.withValues(alpha: dark ? 0.22 : 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        '#$position',
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: scheme.primary,
          fontSize: 10,
          fontWeight: FontWeight.w700,
          height: 1.1,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

class _QueueItemActions extends StatelessWidget {
  const _QueueItemActions({
    required this.item,
    required this.busy,
    this.onSteerQueued,
    this.onEditQueued,
    this.onDeleteQueued,
  });

  final WorkQueuedMessage item;
  final bool busy;
  final Future<void> Function(String queueId)? onSteerQueued;
  final Future<void> Function(WorkQueuedMessage item)? onEditQueued;
  final Future<void> Function(String queueId)? onDeleteQueued;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (busy) {
      return const Padding(
        padding: EdgeInsets.symmetric(horizontal: 28),
        child: RepaintBoundary(
          child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8)),
        ),
      );
    }

    Widget iconBtn({
      required Key key,
      required String tooltip,
      required IconData icon,
      required Color color,
      required VoidCallback? onTap,
    }) => Tooltip(
      message: tooltip,
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: SizedBox(
          width: 28,
          height: 28,
          child: Icon(icon, size: 15.5, color: onTap == null ? color.withValues(alpha: 0.35) : color),
        ),
      ),
    );

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        iconBtn(
          key: ValueKey('work-queue-steer-${item.queueId}'),
          tooltip: t('加入纠偏', 'Steer now'),
          icon: Icons.alt_route_rounded,
          color: scheme.primary,
          onTap: onSteerQueued == null ? null : () => unawaited(onSteerQueued!(item.queueId)),
        ),
        iconBtn(
          key: ValueKey('work-queue-edit-${item.queueId}'),
          tooltip: t('重新编辑', 'Edit'),
          icon: Icons.edit_outlined,
          color: scheme.onSurfaceVariant,
          onTap: onEditQueued == null ? null : () => unawaited(onEditQueued!(item)),
        ),
        iconBtn(
          key: ValueKey('work-queue-delete-${item.queueId}'),
          tooltip: t('删除', 'Delete'),
          icon: Icons.close_rounded,
          color: scheme.onSurfaceVariant,
          onTap: onDeleteQueued == null ? null : () => unawaited(onDeleteQueued!(item.queueId)),
        ),
      ],
    );
  }
}

String _queueItemPreview(WorkQueuedMessage item) {
  final cleaned = item.prompt.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (cleaned.isNotEmpty) return cleaned;
  if (item.images.isNotEmpty) return t('图片附件', 'Image attachment');
  return t('待发消息', 'Queued message');
}

/// Lays out up to two sibling pills horizontally using water-filling width
/// allocation: when one pill uses less than its fair share, 100% of its unused
/// horizontal space is donated to the sibling pill before either ellipsizes.
class _AdaptivePairRow extends MultiChildRenderObjectWidget {
  const _AdaptivePairRow({
    required this.spacing,
    this.firstPreferredFraction = 0.5,
    this.firstMaxWidth = double.infinity,
    this.secondMaxWidth = double.infinity,
    required super.children,
  });

  final double spacing;
  final double firstPreferredFraction;
  final double firstMaxWidth;
  final double secondMaxWidth;

  @override
  _RenderAdaptivePairRow createRenderObject(BuildContext context) => _RenderAdaptivePairRow(
    spacing,
    firstPreferredFraction,
    firstMaxWidth,
    secondMaxWidth,
    Directionality.of(context),
  );

  @override
  void updateRenderObject(BuildContext context, _RenderAdaptivePairRow renderObject) {
    renderObject
      ..spacing = spacing
      ..firstPreferredFraction = firstPreferredFraction
      ..firstMaxWidth = firstMaxWidth
      ..secondMaxWidth = secondMaxWidth
      ..textDirection = Directionality.of(context);
  }
}

class _AdaptivePairParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderAdaptivePairRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _AdaptivePairParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _AdaptivePairParentData> {
  _RenderAdaptivePairRow(
    this._spacing,
    this._firstPreferredFraction,
    this._firstMaxWidth,
    this._secondMaxWidth,
    this._textDirection,
  );

  double _spacing;
  double get spacing => _spacing;
  set spacing(double value) {
    if (_spacing == value) return;
    _spacing = value;
    markNeedsLayout();
  }

  double _firstPreferredFraction;
  double get firstPreferredFraction => _firstPreferredFraction;
  set firstPreferredFraction(double value) {
    if (_firstPreferredFraction == value) return;
    _firstPreferredFraction = value;
    markNeedsLayout();
  }

  double _firstMaxWidth;
  double get firstMaxWidth => _firstMaxWidth;
  set firstMaxWidth(double value) {
    if (_firstMaxWidth == value) return;
    _firstMaxWidth = value;
    markNeedsLayout();
  }

  double _secondMaxWidth;
  double get secondMaxWidth => _secondMaxWidth;
  set secondMaxWidth(double value) {
    if (_secondMaxWidth == value) return;
    _secondMaxWidth = value;
    markNeedsLayout();
  }

  TextDirection _textDirection;
  TextDirection get textDirection => _textDirection;
  set textDirection(TextDirection value) {
    if (_textDirection == value) return;
    _textDirection = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _AdaptivePairParentData) {
      child.parentData = _AdaptivePairParentData();
    }
  }

  ({RenderBox? first, RenderBox? second}) _pair() {
    final first = firstChild;
    final second = first == null ? null : childAfter(first);
    return (first: first, second: second);
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    final pair = _pair();
    if (pair.first == null) return 0.0;
    if (pair.second == null) return math.min(firstMaxWidth, pair.first!.getMinIntrinsicWidth(height));
    return math.min(firstMaxWidth, pair.first!.getMinIntrinsicWidth(height)) +
        spacing +
        math.min(secondMaxWidth, pair.second!.getMinIntrinsicWidth(height));
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final pair = _pair();
    if (pair.first == null) return 0.0;
    if (pair.second == null) return math.min(firstMaxWidth, pair.first!.getMaxIntrinsicWidth(height));
    return math.min(firstMaxWidth, pair.first!.getMaxIntrinsicWidth(height)) +
        spacing +
        math.min(secondMaxWidth, pair.second!.getMaxIntrinsicWidth(height));
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    final pair = _pair();
    if (pair.first == null) return 0.0;
    final h1 = pair.first!.getMinIntrinsicHeight(width);
    final h2 = pair.second?.getMinIntrinsicHeight(width) ?? 0.0;
    return math.max(h1, h2);
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    final pair = _pair();
    if (pair.first == null) return 0.0;
    final h1 = pair.first!.getMaxIntrinsicHeight(width);
    final h2 = pair.second?.getMaxIntrinsicHeight(width) ?? 0.0;
    return math.max(h1, h2);
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final pair = _pair();
    final first = pair.first;
    if (first == null) return constraints.smallest;
    final maxH = constraints.maxHeight;
    final second = pair.second;
    if (second == null) {
      final cap = constraints.hasBoundedWidth ? math.min(constraints.maxWidth, firstMaxWidth) : firstMaxWidth;
      final s1 = first.getDryLayout(BoxConstraints(maxWidth: cap, maxHeight: maxH));
      return constraints.constrain(s1);
    }
    if (!constraints.hasBoundedWidth) {
      final s1 = first.getDryLayout(BoxConstraints(maxWidth: firstMaxWidth, maxHeight: maxH));
      final s2 = second.getDryLayout(BoxConstraints(maxWidth: secondMaxWidth, maxHeight: maxH));
      return constraints.constrain(Size(s1.width + spacing + s2.width, math.max(s1.height, s2.height)));
    }
    final budget = math.max(0.0, constraints.maxWidth - spacing);
    final firstCap = math.min(budget, firstMaxWidth);
    final secondCap = math.min(budget, secondMaxWidth);
    final s1Nat = first.getDryLayout(BoxConstraints(maxWidth: firstCap, maxHeight: maxH));
    final s2Nat = second.getDryLayout(BoxConstraints(maxWidth: secondCap, maxHeight: maxH));
    final firstShare = math.min(firstCap, budget * firstPreferredFraction);
    final secondShare = math.min(secondCap, math.max(0.0, budget - firstShare));

    final Size s1;
    final Size s2;
    if (s1Nat.width <= firstShare) {
      s1 = s1Nat;
      final rem2 = math.min(secondCap, math.max(0.0, budget - s1.width));
      s2 = second.getDryLayout(BoxConstraints(maxWidth: rem2, maxHeight: maxH));
    } else if (s2Nat.width <= secondShare) {
      s2 = s2Nat;
      final rem1 = math.min(firstCap, math.max(0.0, budget - s2.width));
      s1 = first.getDryLayout(BoxConstraints(maxWidth: rem1, maxHeight: maxH));
    } else {
      s1 = first.getDryLayout(BoxConstraints(maxWidth: firstShare, maxHeight: maxH));
      final rem2 = math.min(secondCap, math.max(0.0, budget - s1.width));
      s2 = second.getDryLayout(BoxConstraints(maxWidth: rem2, maxHeight: maxH));
    }
    return constraints.constrain(Size(s1.width + spacing + s2.width, math.max(s1.height, s2.height)));
  }

  @override
  void performLayout() {
    final pair = _pair();
    final first = pair.first;
    if (first == null) {
      size = constraints.smallest;
      return;
    }
    final maxH = constraints.maxHeight;
    final second = pair.second;
    if (second == null) {
      final cap = constraints.hasBoundedWidth ? math.min(constraints.maxWidth, firstMaxWidth) : firstMaxWidth;
      first.layout(BoxConstraints(maxWidth: cap, maxHeight: maxH), parentUsesSize: true);
      size = constraints.constrain(first.size);
      final pd = first.parentData! as _AdaptivePairParentData;
      final x = textDirection == TextDirection.rtl ? size.width - first.size.width : 0.0;
      pd.offset = Offset(x, (size.height - first.size.height) / 2);
      return;
    }

    if (!constraints.hasBoundedWidth) {
      first.layout(BoxConstraints(maxWidth: firstMaxWidth, maxHeight: maxH), parentUsesSize: true);
      second.layout(BoxConstraints(maxWidth: secondMaxWidth, maxHeight: maxH), parentUsesSize: true);
    } else {
      final budget = math.max(0.0, constraints.maxWidth - spacing);
      final firstCap = math.min(budget, firstMaxWidth);
      final secondCap = math.min(budget, secondMaxWidth);
      final firstNatural = first.getDryLayout(BoxConstraints(maxWidth: firstCap, maxHeight: maxH)).width;
      final secondNatural = second.getDryLayout(BoxConstraints(maxWidth: secondCap, maxHeight: maxH)).width;
      final firstShare = math.min(firstCap, budget * firstPreferredFraction);
      final secondShare = math.min(secondCap, math.max(0.0, budget - firstShare));

      if (firstNatural <= firstShare) {
        first.layout(BoxConstraints(maxWidth: firstShare, maxHeight: maxH), parentUsesSize: true);
        final rem2 = math.min(secondCap, math.max(0.0, budget - first.size.width));
        second.layout(BoxConstraints(maxWidth: rem2, maxHeight: maxH), parentUsesSize: true);
      } else if (secondNatural <= secondShare) {
        second.layout(BoxConstraints(maxWidth: secondShare, maxHeight: maxH), parentUsesSize: true);
        final rem1 = math.min(firstCap, math.max(0.0, budget - second.size.width));
        first.layout(BoxConstraints(maxWidth: rem1, maxHeight: maxH), parentUsesSize: true);
      } else {
        first.layout(BoxConstraints(maxWidth: firstShare, maxHeight: maxH), parentUsesSize: true);
        final rem2 = math.min(secondCap, math.max(0.0, budget - first.size.width));
        second.layout(BoxConstraints(maxWidth: rem2, maxHeight: maxH), parentUsesSize: true);
      }
    }

    final contentWidth = first.size.width + spacing + second.size.width;
    final contentHeight = math.max(first.size.height, second.size.height);
    size = constraints.constrain(Size(contentWidth, contentHeight));

    final firstPd = first.parentData! as _AdaptivePairParentData;
    final secondPd = second.parentData! as _AdaptivePairParentData;
    if (textDirection == TextDirection.rtl) {
      final firstX = size.width - first.size.width;
      firstPd.offset = Offset(firstX, (size.height - first.size.height) / 2);
      secondPd.offset = Offset(firstX - spacing - second.size.width, (size.height - second.size.height) / 2);
    } else {
      firstPd.offset = Offset(0.0, (size.height - first.size.height) / 2);
      secondPd.offset = Offset(first.size.width + spacing, (size.height - second.size.height) / 2);
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);
}
