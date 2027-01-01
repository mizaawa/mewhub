import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:image_picker/image_picker.dart';
import 'package:mime/mime.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/i18n.dart';
import '../../core/release_update.dart';
import '../../data/settings.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../chat/chat_drawer.dart';
import '../chat/map_swipe.dart';
import '../chat/model_picker.dart';
import '../pages/data_management_page.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/desktop_layout.dart';
import '../widgets/mew_dropdown.dart';
import '../widgets/motion.dart';
import 'agents_inspector_sheet.dart';
import 'approval_dock.dart';
import 'diff_reviewer_sheet.dart';
import 'file_tree_pane.dart';
import 'mission_plan_pill.dart';
import 'skills_manager_sheet.dart';
import 'work_codex_sheets.dart';
import 'work_composer.dart';
import 'work_header.dart';
import 'work_node_detail_page.dart';
import 'work_node_metrics_card.dart';
import 'work_node_switcher_popover.dart';
import 'work_onboarding_card.dart';
import 'work_project_sheets.dart';
import 'work_ssh_deploy_sheet.dart';
import 'work_subagent_view.dart';
import 'work_tool_cards.dart';

/// Main Antigravity ("哈基米") agentic workspace stage for MewHub v2.3.0.
///
/// Adapts across three responsive form factors:
/// - Phone portrait (`<600dp`): single-column timeline + telemetry bar + sticky
///   [MissionPlanPill] + floating [ApprovalDock]/[WorkComposer], with [MapSwipe]
///   left-swipe revealing the full-screen Work Inspector (Diff / Files / Terminal).
/// - Landscape / foldable (`600–899dp`): 55/45 split Timeline + Inspector.
/// - Tablet / desktop (`>=900dp`): collapsible dual-mode [ChatDrawer] + centered
///   Timeline + collapsible right-side Inspector (`>=1080dp`).
class WorkPage extends StatefulWidget {
  const WorkPage({super.key});

  @override
  State<WorkPage> createState() => _WorkPageState();
}

class _WorkPageState extends State<WorkPage> {
  final _scaffoldKey = GlobalKey<ScaffoldState>();
  final _composerKey = GlobalKey<WorkComposerState>();
  final _timelineScroll = ScrollController();
  final _terminalInputCtrl = TextEditingController();
  final _imagePicker = ImagePicker();
  bool _inspectorOpen = false;
  bool _sidebarOpen = true;
  bool _desktopInspectorVisible = true;
  int _inspectorTab = 0; // 0: Diff, 1: Files, 2: Terminal
  String? _selectedDiffPath;
  WorkSessionController? _boundController;
  final Set<String> _expandedBlockIds = <String>{};
  List<WorkTimelineEntry>? _cachedRawEntries;
  int _cachedRawEntriesLength = -1;
  WorkTimelineEntry? _cachedLastEntry;
  List<WorkAgentInfo> _cachedAgentsSnapshot = const [];
  String? _cachedTimelineSessionId;
  bool _cachedIsSessionRunning = false;
  List<_TimelineBlock> _cachedBlocks = const [];
  List<WorkComposerAttachment> _pendingAttachments = const [];
  List<String> _workspaceFiles = const [];
  String? _workspaceFilesCacheKey;
  bool _loadingWorkspaceFiles = false;
  String _branchesCacheKey = '';
  String _loadingBranchesKey = '';
  String _scheduledBranchesKey = '';
  List<WorkGitBranch> _cachedBranches = const [];
  bool _branchesLoaded = false;
  bool _branchSwitching = false;
  int _attachmentSeq = 0;
  WorkReasoningEffort? _effortBeforeUltra;
  final Set<String> _minimizedApprovalSessions = <String>{};
  String? _lastOpenedSessionId;
  int _lastHandledOpenRevision = -1;
  String? _pinBottomSessionId;
  int _pinBottomGeneration = 0;
  bool _pinCancelledByUserScroll = false;
  bool _followBottom = true;
  bool _wasSessionHydrating = false;
  int _hydratedEntriesAtPinStart = 0;

  @override
  void dispose() {
    _boundController?.removeListener(_onControllerChanged);
    _timelineScroll.dispose();
    _terminalInputCtrl.dispose();
    super.dispose();
  }

  void _dismissFocus() {
    _composerKey.currentState?.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
  }

  void _bindController(WorkSessionController? controller) {
    if (identical(_boundController, controller)) return;
    final prevSessionId = _boundController?.session.id;
    _boundController?.removeListener(_onControllerChanged);
    _boundController = controller;
    _boundController?.addListener(_onControllerChanged);
    if (prevSessionId != controller?.session.id) {
      _expandedBlockIds.clear();
      _cachedRawEntries = null;
      _cachedRawEntriesLength = -1;
      _cachedLastEntry = null;
      _cachedAgentsSnapshot = const [];
      _cachedTimelineSessionId = null;
      _cachedIsSessionRunning = false;
      _cachedBlocks = const [];
      _pendingAttachments = const [];
      _wasSessionHydrating = controller?.isHydrating ?? false;
      final nextKey = _currentWorkspaceCacheKey(controller);
      if (nextKey != _workspaceFilesCacheKey) {
        _workspaceFilesCacheKey = null;
        _workspaceFiles = const [];
      }
      if (controller != null && controller.session.id == _pinBottomSessionId && !_pinCancelledByUserScroll) {
        _hydratedEntriesAtPinStart = controller.entries.length;
        _schedulePinToBottomPass(
          controller.session.id,
          generation: ++_pinBottomGeneration,
          remainingPasses: 10,
          settledFramesNeeded: 2,
        );
      }
    }
  }

  void _armInitialBottomPin(String sessionId, int openRevision, int currentEntriesCount) {
    _lastOpenedSessionId = sessionId;
    _lastHandledOpenRevision = openRevision;
    _pinBottomSessionId = sessionId;
    _pinCancelledByUserScroll = false;
    _followBottom = true;
    _hydratedEntriesAtPinStart = currentEntriesCount;
    _schedulePinToBottomPass(
      sessionId,
      generation: ++_pinBottomGeneration,
      remainingPasses: 10,
      settledFramesNeeded: 2,
    );
  }

  void _schedulePinToBottomPass(
    String sessionId, {
    required int generation,
    required int remainingPasses,
    required int settledFramesNeeded,
  }) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          generation != _pinBottomGeneration ||
          _pinBottomSessionId != sessionId ||
          _boundController?.session.id != sessionId ||
          _pinCancelledByUserScroll) {
        return;
      }
      if (!_timelineScroll.hasClients) {
        return;
      }
      final pos = _timelineScroll.position;
      if (!pos.hasContentDimensions) {
        if (remainingPasses > 1) {
          _schedulePinToBottomPass(
            sessionId,
            generation: generation,
            remainingPasses: remainingPasses - 1,
            settledFramesNeeded: settledFramesNeeded,
          );
        }
        return;
      }
      final target = pos.maxScrollExtent;
      final delta = (target - pos.pixels).abs();
      if (delta > 0.5) {
        pos.jumpTo(target);
        if (remainingPasses > 1) {
          _schedulePinToBottomPass(
            sessionId,
            generation: generation,
            remainingPasses: remainingPasses - 1,
            settledFramesNeeded: 2,
          );
        }
      } else if (settledFramesNeeded > 1 && remainingPasses > 1) {
        _schedulePinToBottomPass(
          sessionId,
          generation: generation,
          remainingPasses: remainingPasses - 1,
          settledFramesNeeded: settledFramesNeeded - 1,
        );
      }
    });
  }

  String _currentWorkspaceCacheKey(WorkSessionController? controller) =>
      '${controller?.session.nodeId ?? ''}|${controller?.session.workspacePath ?? ''}';

  void _toggleExpandedBlock(String blockId) {
    setState(() {
      if (!_expandedBlockIds.add(blockId)) {
        _expandedBlockIds.remove(blockId);
      }
    });
  }

  String _normalizeWorkspaceKey(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return '';
    if (RegExp(r'^/+$').hasMatch(trimmed)) return '/';
    return trimmed.replaceAll(RegExp(r'/+$'), '');
  }

  WorkWorkspaceInfo? _findActiveWorkspace(List<WorkWorkspaceInfo> workspaces, String workspacePath) {
    final target = _normalizeWorkspaceKey(workspacePath);
    if (_isNoProjectPath(target)) return null;
    for (final ws in workspaces) {
      if ((ws.id.isNotEmpty && _normalizeWorkspaceKey(ws.id) == target) ||
          (ws.path.isNotEmpty && _normalizeWorkspaceKey(ws.path) == target)) {
        return ws;
      }
    }
    return null;
  }

  Future<void> _downloadRemoteFile(
    BuildContext context,
    WorkAppState work,
    String nodeId,
    String workspaceId,
    String path,
  ) async {
    try {
      final file = await work.downloadWorkspaceFile(nodeId, workspaceId, path);
      if (!context.mounted) return;
      await WorkFileDownloader.saveBytes(context, filename: file.filename, bytes: file.bytes, mimeType: file.mimeType);
    } catch (e) {
      if (context.mounted) {
        toast(context, t('下载失败：$e', 'Download failed: $e'), error: true);
      }
    }
  }

  Future<void> _downloadArtifact(
    BuildContext context,
    WorkAppState work,
    String nodeId,
    String workspaceId,
    WorkArtifact artifact,
  ) async {
    if (artifact.inlinePreview.isNotEmpty) {
      final filename = _artifactFilename(artifact);
      final bytes = Uint8List.fromList(utf8.encode(artifact.inlinePreview));
      await WorkFileDownloader.saveBytes(
        context,
        filename: filename,
        bytes: bytes,
        mimeType: artifact.mime.trim().isNotEmpty ? artifact.mime.trim() : 'text/plain',
      );
      return;
    }
    final url = artifact.url.trim();
    if (url.isNotEmpty) {
      if (url.startsWith('http://') || url.startsWith('https://')) {
        final uri = Uri.tryParse(url);
        if (uri != null) {
          try {
            await launchUrl(uri, mode: LaunchMode.externalApplication);
            return;
          } catch (_) {}
        }
      } else {
        await _downloadRemoteFile(context, work, nodeId, workspaceId, url);
        return;
      }
    }
    if (context.mounted) {
      toast(context, t('该产物暂无可下载内容', 'No downloadable content available'));
    }
  }

  String _artifactFilename(WorkArtifact artifact) {
    final raw = artifact.title.trim().replaceAll(RegExp(r'[\\/:*?"<>|]+'), '_');
    final base = raw.isEmpty ? 'artifact-${artifact.artifactId}' : raw;
    if (base.contains('.')) return base;
    final kind = artifact.kind.toLowerCase();
    final mime = artifact.mime.toLowerCase();
    if (kind == 'markdown' || mime.contains('markdown')) return '$base.md';
    if (kind == 'json' || mime.contains('json')) return '$base.json';
    return '$base.txt';
  }

  void _openSubagentChat(WorkAppState work, WorkSessionController? controller, WorkAgentInfo agent) {
    _dismissFocus();
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => WorkSubagentChatPage(work: work, controller: controller, initialAgent: agent),
        ),
      ),
    );
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final bound = _boundController;
    if (bound != null && bound.pendingApprovals.isEmpty) {
      _minimizedApprovalSessions.remove(bound.session.id);
    }
    if (bound != null && _pinBottomSessionId == bound.session.id && !_pinCancelledByUserScroll) {
      final isHydratingNow = bound.isHydrating;
      final entriesLen = bound.entries.length;
      final hydrationFinished = _wasSessionHydrating && !isHydratingNow;
      final hydrationGrew = isHydratingNow && entriesLen > _hydratedEntriesAtPinStart;
      _wasSessionHydrating = isHydratingNow;
      if (hydrationFinished || hydrationGrew) {
        _hydratedEntriesAtPinStart = entriesLen;
        _schedulePinToBottomPass(
          bound.session.id,
          generation: ++_pinBottomGeneration,
          remainingPasses: 10,
          settledFramesNeeded: 2,
        );
        return;
      }
    }
    if (_timelineScroll.hasClients && (_followBottom || _timelineScroll.position.extentAfter < 120)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_timelineScroll.hasClients) return;
        final pos = _timelineScroll.position;
        if (!pos.hasContentDimensions) return;
        if (!_followBottom && pos.extentAfter >= 160) return;
        final target = pos.maxScrollExtent;
        if ((target - pos.pixels).abs() <= 0.5) return;
        final disableAnimations = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
        if (disableAnimations || (target - pos.pixels).abs() > 600) {
          pos.jumpTo(target);
        } else {
          unawaited(
            _timelineScroll.animateTo(target, duration: const Duration(milliseconds: 180), curve: Curves.easeOutCubic),
          );
        }
      });
    }
  }

  void _consumeHandoffIfAny(WorkAppState work) {
    if (work.pendingHandoffContext == null) return;
    final handoff = work.consumePendingHandoff();
    if (handoff == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _composerKey.currentState?.setText(handoff.contextText);
    });
  }

  bool _isNoProjectPath(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty || trimmed == '_none' || trimmed == '.') return true;
    final normalized = _normalizeWorkspaceKey(trimmed).toLowerCase();
    return normalized.endsWith('/data/scratch') ||
        normalized.endsWith('/mewhub/scratch') ||
        normalized.endsWith('/mewhub-scratch');
  }

  String _formatWorkspaceLabel(String workspacePath, String workspaceName) {
    if (_isNoProjectPath(workspacePath)) return t('无项目', 'No Project');
    if (workspaceName.trim().isNotEmpty) return workspaceName.trim();
    return workspacePath.split('/').where((s) => s.isNotEmpty).lastOrNull ?? workspacePath;
  }

  Future<WorkSessionController?> _ensureActiveController(WorkAppState work) async {
    final existing = work.activeSessionController;
    if (existing != null) return existing;
    if (work.activeSessionId != null) {
      try {
        return await work.openSession(work.activeSessionId!);
      } catch (_) {}
    }
    if (work.activeNode == null) return null;
    return work.createSession(nodeId: work.activeNode!.id);
  }

  void _removePendingAttachment(String id) {
    setState(() {
      _pendingAttachments = _pendingAttachments.where((a) => a.id != id).toList();
    });
  }

  Future<void> _pickComposerAttachment(WorkAppState work) async {
    _dismissFocus();
    final controller = await _ensureActiveController(work);
    if (controller == null) {
      if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
      return;
    }
    if (!mounted) return;
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              key: const ValueKey('work-attach-pick-image'),
              leading: const Icon(Icons.photo_library_outlined),
              title: Text(t('选择图片', 'Choose image')),
              subtitle: Text(t('上传截图或设计稿至远端会话', 'Upload screenshot or mockup to session')),
              onTap: () => Navigator.pop(ctx, 'image'),
            ),
            ListTile(
              key: const ValueKey('work-attach-pick-file'),
              leading: const Icon(Icons.attach_file_rounded),
              title: Text(t('选择文件', 'Choose file')),
              subtitle: Text(t('上传代码、日志或文档附件', 'Upload code, logs, or document')),
              onTap: () => Navigator.pop(ctx, 'file'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;

    try {
      if (choice == 'image') {
        final files = await _imagePicker.pickMultiImage(maxWidth: 2048, maxHeight: 2048, imageQuality: 88, limit: 5);
        for (final f in files) {
          final bytes = await f.readAsBytes();
          final name = f.name.trim().isNotEmpty ? f.name.trim() : f.path.split('/').lastOrNull ?? 'image.jpg';
          final mime = lookupMimeType(name, headerBytes: bytes.take(16).toList()) ?? 'image/jpeg';
          unawaited(_uploadComposerAttachment(controller, filename: name, bytes: bytes, mimeType: mime, isImage: true));
        }
      } else if (choice == 'file') {
        final files = await FilePicker.pickFiles(type: FileType.any);
        for (final f in files) {
          final bytes = await f.readAsBytes();
          final name = f.name.trim().isNotEmpty ? f.name.trim() : 'attachment.bin';
          final mime = lookupMimeType(name, headerBytes: bytes.take(16).toList()) ?? 'application/octet-stream';
          final isImage = mime.startsWith('image/');
          unawaited(
            _uploadComposerAttachment(controller, filename: name, bytes: bytes, mimeType: mime, isImage: isImage),
          );
        }
      }
    } catch (e) {
      if (mounted) toast(context, t('选择附件失败：$e', 'Failed to pick attachment: $e'), error: true);
    }
  }

  Future<void> _uploadComposerAttachment(
    WorkSessionController controller, {
    required String filename,
    required Uint8List bytes,
    required String mimeType,
    required bool isImage,
  }) async {
    final id = 'att-${++_attachmentSeq}-${DateTime.now().millisecondsSinceEpoch}';
    final placeholder = WorkComposerAttachment(
      id: id,
      filename: filename,
      isImage: isImage,
      uploading: true,
      previewBytes: isImage ? bytes : null,
    );
    if (!mounted) return;
    setState(() => _pendingAttachments = [..._pendingAttachments, placeholder]);
    try {
      final uploaded = await controller.uploadAttachment(filename: filename, bytes: bytes, mimeType: mimeType);
      if (!mounted) return;
      setState(() {
        _pendingAttachments = [
          for (final a in _pendingAttachments)
            if (a.id == id) a.copyWith(remotePath: uploaded.path, uploading: false, clearError: true) else a,
        ];
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _pendingAttachments = [
          for (final a in _pendingAttachments)
            if (a.id == id) a.copyWith(uploading: false, error: '$e') else a,
        ];
      });
      toast(context, t('附件上传失败：$e', 'Upload failed: $e'), error: true);
    }
  }

  Future<void> _requestWorkspaceFiles(WorkAppState work, WorkNode node, String workspaceId) async {
    final cacheKey = '${node.id}|$workspaceId';
    if (_loadingWorkspaceFiles || _workspaceFilesCacheKey == cacheKey) return;
    final transport = work.transportForNode(node.id);
    if (transport == null || !transport.isConnected) return;
    if (_isNoProjectPath(workspaceId)) {
      _workspaceFilesCacheKey = cacheKey;
      return;
    }

    _loadingWorkspaceFiles = true;
    try {
      final seenFiles = <String>{};
      final queue = <String>[''];
      final visitedDirs = <String>{''};
      const maxFiles = 200;
      const maxDirFetches = 12;
      const skipDirs = {'.git', 'node_modules', 'build', '.dart_tool', '.gradle', 'Pods', '__pycache__'};
      var fetches = 0;

      void collect(List<WorkFileEntry> entries) {
        for (final entry in entries) {
          if (seenFiles.length >= maxFiles) return;
          final cleanPath = entry.path.trim().replaceFirst(RegExp(r'^\./+'), '');
          if (cleanPath.isEmpty) continue;
          final leaf = entry.name.trim().isNotEmpty ? entry.name.trim() : (cleanPath.split('/').lastOrNull ?? '');
          if (entry.isDir) {
            if (skipDirs.contains(leaf)) continue;
            if (entry.children.isNotEmpty) {
              collect(entry.children);
            } else if (fetches + queue.length < maxDirFetches && visitedDirs.add(cleanPath)) {
              queue.add(cleanPath);
            }
          } else {
            seenFiles.add(cleanPath);
          }
        }
      }

      while (queue.isNotEmpty && seenFiles.length < maxFiles && fetches < maxDirFetches) {
        final dir = queue.removeAt(0);
        fetches++;
        final entries = await transport.listFiles(workspaceId, path: dir, depth: 2);
        collect(entries);
      }

      if (!mounted) return;
      final files = seenFiles.toList()..sort();
      setState(() {
        _workspaceFilesCacheKey = cacheKey;
        _workspaceFiles = files;
      });
    } catch (_) {
      // Non-fatal: leave cache unset so next mention can retry later.
    } finally {
      _loadingWorkspaceFiles = false;
    }
  }

  Future<void> _loadWorkspaceBranches(
    WorkAppState work,
    String nodeId,
    String workspaceKey, {
    bool force = false,
  }) async {
    final trimmedKey = workspaceKey.trim();
    if (trimmedKey.isEmpty || _isNoProjectPath(trimmedKey)) return;
    final cacheKey = '$nodeId|$trimmedKey';
    if (!force && (_loadingBranchesKey == cacheKey || (_branchesCacheKey == cacheKey && _branchesLoaded))) {
      return;
    }
    final transport = work.transportForNode(nodeId);
    if (transport == null || !transport.isConnected) return;

    _loadingBranchesKey = cacheKey;
    if (_branchesCacheKey != cacheKey) {
      _branchesCacheKey = cacheKey;
      _cachedBranches = const [];
      _branchesLoaded = false;
    }
    try {
      final branches = await work.fetchWorkspaceBranches(trimmedKey, nodeId: nodeId);
      if (!mounted || _branchesCacheKey != cacheKey) return;
      setState(() {
        _cachedBranches = branches;
        _branchesLoaded = true;
      });
    } finally {
      if (_loadingBranchesKey == cacheKey) {
        _loadingBranchesKey = '';
      }
    }
  }

  Future<void> _switchComposerWorkspace(WorkAppState work, WorkNode activeNode, String targetWorkspaceId) async {
    final currentSession = work.activeSessionController?.session ?? work.activeSession;
    final currentPath = currentSession?.workspacePath ?? activeNode.defaultWorkspace;
    final currentIsNoProject = _isNoProjectPath(currentPath);
    final targetIsNoProject = _isNoProjectPath(targetWorkspaceId);
    if (currentIsNoProject && targetIsNoProject) return;
    if (!currentIsNoProject && !targetIsNoProject) {
      final currentWs = _findActiveWorkspace(work.activeWorkspaces, currentPath);
      final currentKey = currentWs != null && currentWs.id.isNotEmpty ? currentWs.id : currentPath;
      if (_normalizeWorkspaceKey(targetWorkspaceId) == _normalizeWorkspaceKey(currentKey) ||
          _normalizeWorkspaceKey(targetWorkspaceId) == _normalizeWorkspaceKey(currentPath)) {
        return;
      }
    }

    _dismissFocus();
    try {
      final nextCtrl = await work.switchActiveSessionWorkspace(targetWorkspaceId, nodeId: activeNode.id);
      if (!mounted) return;
      setState(() {
        _branchesCacheKey = '';
        _loadingBranchesKey = '';
        _scheduledBranchesKey = '';
        _cachedBranches = const [];
        _branchesLoaded = false;
        _workspaceFilesCacheKey = null;
        _workspaceFiles = const [];
      });
      final nextPath = nextCtrl.session.workspacePath;
      if (!_isNoProjectPath(nextPath)) {
        final nextWs = _findActiveWorkspace(work.activeWorkspaces, nextPath);
        final nextKey = nextWs != null && nextWs.id.isNotEmpty ? nextWs.id : nextPath;
        unawaited(_loadWorkspaceBranches(work, activeNode.id, nextKey, force: true));
        unawaited(_requestWorkspaceFiles(work, activeNode, nextPath));
      }
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _switchComposerBranch(WorkAppState work, WorkNode activeNode, String workspaceKey, String branch) async {
    final target = branch.trim();
    if (target.isEmpty || _branchSwitching) return;
    setState(() => _branchSwitching = true);
    try {
      final resolved = await work.checkoutWorkspaceBranch(workspaceKey, branch: target, nodeId: activeNode.id);
      if (!mounted) return;
      final label = resolved.trim().isNotEmpty ? resolved.trim() : target;
      toast(context, t('已切换到分支 $label', 'Switched to branch $label'));
      await _loadWorkspaceBranches(work, activeNode.id, workspaceKey, force: true);
    } catch (e) {
      if (mounted) toast(context, t('切换分支失败：$e', 'Failed to switch branch: $e'), error: true);
    } finally {
      if (mounted) setState(() => _branchSwitching = false);
    }
  }

  Future<void> _promptCreateComposerBranch(WorkAppState work, WorkNode activeNode, String workspaceKey) async {
    if (_branchSwitching) return;
    final raw = await promptText(context, t('新建并切换分支', 'Create new branch'), hint: 'feat/my-change');
    final branch = raw?.trim() ?? '';
    if (branch.isEmpty || !mounted) return;
    setState(() => _branchSwitching = true);
    try {
      final resolved = await work.checkoutWorkspaceBranch(
        workspaceKey,
        branch: branch,
        create: true,
        nodeId: activeNode.id,
      );
      if (!mounted) return;
      final label = resolved.trim().isNotEmpty ? resolved.trim() : branch;
      toast(context, t('已创建并切换到分支 $label', 'Created and switched to branch $label'));
      await _loadWorkspaceBranches(work, activeNode.id, workspaceKey, force: true);
    } catch (e) {
      if (mounted) toast(context, t('创建分支失败：$e', 'Failed to create branch: $e'), error: true);
    } finally {
      if (mounted) setState(() => _branchSwitching = false);
    }
  }

  Future<void> _sendPrompt(WorkAppState work, String prompt) async {
    final trimmed = prompt.trim();
    final readyPaths = _pendingAttachments.where((a) => a.isReady).map((a) => a.remotePath).toList();
    if (trimmed.isEmpty && readyPaths.isEmpty) return;

    if (trimmed.startsWith('!') && trimmed.length > 1) {
      final controller = await _ensureActiveController(work);
      if (controller == null) {
        if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
        return;
      }
      final shellCmd = trimmed.substring(1).trim();
      if (shellCmd.isEmpty) return;
      try {
        await controller.runShellCommand(shellCmd);
        if (mounted) toast(context, t('已运行：$shellCmd', 'Ran: $shellCmd'));
      } catch (e) {
        if (mounted) toast(context, '$e', error: true);
      }
      return;
    }

    if (trimmed.startsWith('/')) {
      final activeNode = work.activeNode;
      final activeSession = work.activeSessionController?.session ?? work.activeSession;
      final activeEngine = _resolveActiveEngine(activeNode, activeSession);
      final invocation = parseWorkSlashInput(trimmed, engineId: activeEngine.id);
      if (invocation.kind == WorkSlashInvocationKind.nativeCommand && invocation.command != null) {
        await _handleNativeSlashCommand(work, invocation, activeEngine: activeEngine);
        return;
      }
      if (invocation.kind == WorkSlashInvocationKind.visualCompat && invocation.visualTarget != null) {
        await _handleVisualCompatSlash(work, invocation);
        return;
      }
      if (!_supportsBackgroundTerminals(activeEngine) &&
          invocation.kind == WorkSlashInvocationKind.skillOrPassthrough &&
          const {'ps', 'terminals', 'bg'}.contains(invocation.commandName)) {
        if (mounted) {
          toast(
            context,
            t('后台终端 (/ps) 仅适用于 Codex CLI 节点', 'Background terminals (/ps) are specific to Codex CLI nodes'),
          );
        }
        return;
      }
    }

    final controller = await _ensureActiveController(work);
    if (controller == null) {
      if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
      return;
    }
    if (readyPaths.isNotEmpty) {
      setState(() {
        _pendingAttachments = _pendingAttachments.where((a) => !a.isReady).toList();
      });
    }
    await controller.sendTurn(prompt, attachments: readyPaths);
    _toastControllerError(controller);
  }

  bool _supportsBackgroundTerminals(WorkCodingEngine engine) => engine.id == WorkCodingEngine.codex.id;

  void _toastControllerError(WorkSessionController controller) {
    if (!mounted) return;
    final err = controller.lastError?.trim() ?? '';
    if (err.isNotEmpty) {
      toast(context, err, error: true);
    }
  }

  Future<void> _steerQueuedMessage(WorkSessionController controller, String queueId) async {
    await controller.steerQueuedMessage(queueId);
    _toastControllerError(controller);
  }

  Future<void> _editQueuedMessage(WorkSessionController controller, WorkQueuedMessage item) async {
    final popped = await controller.popQueuedMessage(item.queueId);
    if (popped == null) {
      _toastControllerError(controller);
      return;
    }
    if (mounted) {
      _composerKey.currentState?.setText(popped.prompt);
    }
  }

  Future<void> _deleteQueuedMessage(WorkSessionController controller, String queueId) async {
    await controller.deleteQueuedMessage(queueId);
    _toastControllerError(controller);
  }

  WorkCodingEngine _resolveActiveEngine(WorkNode? activeNode, WorkSession? activeSession) =>
      activeSession != null && activeSession.engineId.trim().isNotEmpty
      ? WorkCodingEngine.resolve(activeSession.engineId)
      : (activeNode?.codingEngine ?? WorkCodingEngine.codex);

  String _resolveProviderRoute(AppSettings settings, String modelRef, WorkCodingEngine engine) {
    final usesVaultBridge = engine.id == WorkCodingEngine.claudeCode.id || engine.id == WorkCodingEngine.openCode.id;
    final trimmed = modelRef.trim();
    if (trimmed.contains('/')) {
      final providerId = trimmed.split('/').first.trim();
      for (final p in settings.providers) {
        if (p.id == providerId) {
          final name = p.name.trim().isNotEmpty ? p.name.trim() : p.id;
          return usesVaultBridge ? '$name · Vault Bridge' : name;
        }
      }
      if (providerId.isNotEmpty) {
        return usesVaultBridge ? '$providerId · Vault Bridge' : providerId;
      }
    }
    return usesVaultBridge ? 'Zero-Leak Vault Bridge' : engine.shortName;
  }

  Future<void> _showUndoTurnDialog(WorkSessionController controller) async {
    final hasCheckpoints = controller.checkpoints.isNotEmpty;
    var revertFiles = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (dialogCtx, setDialogState) => AlertDialog(
          title: Text(t('撤销上一轮对话', 'Undo last turn')),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(t('将撤销当前会话最近一轮对话。', 'This reverts the most recent turn in this session.')),
              if (hasCheckpoints) ...[
                const SizedBox(height: 8),
                CheckboxListTile(
                  key: const ValueKey('work-undo-revert-files'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(t('同时回滚文件快照', 'Also revert file snapshot')),
                  value: revertFiles,
                  onChanged: (v) => setDialogState(() => revertFiles = v ?? false),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogCtx, false), child: Text(t('取消', 'Cancel'))),
            FilledButton(onPressed: () => Navigator.pop(dialogCtx, true), child: Text(t('确认撤销', 'Undo'))),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final res = await controller.undoLastTurn(revertFiles: revertFiles);
      final nativeReverted = res['native_reverted'];
      if (mounted) {
        if (nativeReverted == false) {
          toast(
            context,
            t(
              '当前无运行中的工作进程，仅回滚本地记录（未触发引擎原生撤销）',
              'No active worker running; local history reverted without native engine undo',
            ),
          );
        } else {
          toast(
            context,
            revertFiles ? t('已撤销上一轮并回滚文件快照', 'Reverted turn and files') : t('已撤销上一轮对话', 'Reverted last turn'),
          );
        }
      }
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _openCodeReviewFlow(WorkAppState work, WorkSessionController? controller, {String args = ''}) async {
    final target = controller ?? await _ensureActiveController(work);
    if (target == null) {
      if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
      return;
    }
    if (args.trim().isNotEmpty) {
      try {
        await target.startCodeReview(instructions: args.trim());
        if (mounted) toast(context, t('已启动代码审查', 'Code review started'));
      } catch (e) {
        if (mounted) toast(context, '$e', error: true);
      }
      return;
    }
    final node = work.activeNode;
    final activeEngine = _resolveActiveEngine(node, target.session);
    final transport = node == null ? null : work.transportForNode(node.id);
    final wsPath = target.session.workspacePath.isNotEmpty
        ? target.session.workspacePath
        : (node?.defaultWorkspace ?? '');
    final isNoProject = _isNoProjectPath(wsPath);
    final activeWs = isNoProject ? null : _findActiveWorkspace(work.activeWorkspaces, wsPath);
    final isGitRepo = !isNoProject && ((activeWs?.isGitRepo ?? false) || target.session.gitBranch.trim().isNotEmpty);
    var branchNames = <String>[];
    if (isGitRepo && transport != null && transport.isConnected) {
      try {
        final branches = await transport.gitBranches(wsPath);
        branchNames = branches.map((b) => b.name).where((n) => n.trim().isNotEmpty).toList();
      } catch (_) {}
    }
    if (!mounted) return;
    await showWorkReviewSheet(
      context,
      controller: target,
      branches: branchNames,
      currentBranch: target.session.gitBranch,
      engineLabel: activeEngine.shortName,
    );
  }

  Future<void> _handleNativeSlashCommand(
    WorkAppState work,
    WorkSlashInvocation invocation, {
    WorkCodingEngine? activeEngine,
  }) async {
    final node = work.activeNode;
    final controller = work.activeSessionController;
    final engine = activeEngine ?? _resolveActiveEngine(node, controller?.session ?? work.activeSession);
    final isClaude = engine.id == WorkCodingEngine.claudeCode.id;
    final cmd = invocation.command!;
    final isOnline =
        node != null &&
        (work.connectionStateFor(node.id) == WorkConnectionState.connected ||
            work.connectionStateFor(node.id) == WorkConnectionState.degradedSse);
    final width = MediaQuery.sizeOf(context).width;
    final hasDockedInspector = width >= kDesktopInspectorBreakpoint ? _desktopInspectorVisible : width >= 600;

    switch (cmd.id) {
      case WorkSlashCommandId.compact:
        final target = await _ensureActiveController(work);
        if (target == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        if (mounted) toast(context, t('正在压缩 ${engine.shortName} 上下文…', 'Compacting ${engine.shortName} context…'));
        try {
          final res = await target.compactContext();
          if (mounted) {
            final isFallback = (res['mode']?.toString() ?? '').trim().toLowerCase() == 'turn_fallback';
            toast(
              context,
              isFallback
                  ? t('已发送上下文压缩指令（当前引擎使用轮次回退）', 'Compaction dispatched via turn fallback')
                  : t('${engine.shortName} 上下文已压缩', '${engine.shortName} context compacted'),
            );
          }
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
        }
      case WorkSlashCommandId.review:
        await _openCodeReviewFlow(work, controller, args: invocation.args);
      case WorkSlashCommandId.plan:
        if (invocation.args.isNotEmpty) {
          final target = await _ensureActiveController(work);
          if (target == null) {
            if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
            return;
          }
          await target.updateApprovalPolicy(WorkApprovalPolicy.plan);
          await target.sendTurn(
            'Draft a clear step-by-step implementation plan before making any code edits:\n\n${invocation.args}',
            approvalPolicy: WorkApprovalPolicy.plan,
          );
          _toastControllerError(target);
        } else {
          if (controller != null) {
            await controller.updateApprovalPolicy(WorkApprovalPolicy.plan);
            final hasErr = controller.lastError?.isNotEmpty ?? false;
            _toastControllerError(controller);
            if (!hasErr && mounted) {
              toast(context, t('已切换为规划 (Plan) 模式', 'Switched to Plan mode'));
            }
          } else if (node != null) {
            await work.saveNode(node.copyWith(defaultApprovalPolicy: WorkApprovalPolicy.plan));
            if (mounted) toast(context, t('已切换为规划 (Plan) 模式', 'Switched to Plan mode'));
          }
        }
      case WorkSlashCommandId.init:
        final target = await _ensureActiveController(work);
        if (target == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        await target.sendTurn(
          isClaude
              ? 'Inspect this repository and initialize or update a concise CLAUDE.md covering project layout, tech stack, build/test commands, and coding conventions. Keep it direct, practical, and engineering-focused without redundant confirmation gates.'
              : 'Inspect this repository and initialize or update a concise AGENTS.md covering project layout, architecture, build/test commands, and coding conventions. Keep it direct, practical, and engineering-focused without redundant confirmation gates.',
        );
        _toastControllerError(target);
      case WorkSlashCommandId.doctor:
        if (node == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        final workPrefs = context.read<SettingsStore>().value.work;
        await showWorkAgentDoctorSheet(
          context,
          work: work,
          node: node,
          controller: controller,
          engine: engine,
          syncedProviderCount: workPrefs.syncedProvidersFor(node.id).length,
          configuredMcpIds: workPrefs.syncedMcpFor(node.id),
        );
      case WorkSlashCommandId.cost:
        if (node == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        final settings = context.read<SettingsStore>().value;
        final imported = _resolveCloudImportedModels(settings, work, node);
        final effectiveRef = resolveEffectiveWorkModelRef(
          settings,
          controller: controller,
          session: controller?.session ?? work.activeSession,
          node: node,
          nodeSessions: work.sessionsForNode(node.id),
          allowedProviderIds: imported.allowedProviderIds,
        );
        final modelLabel = effectiveRef.isEmpty
            ? t('未指定模型', 'Default model')
            : formatWorkModelLabel(settings, effectiveRef);
        final providerRoute = _resolveProviderRoute(settings, effectiveRef, engine);
        await showWorkSessionCostSheet(
          context,
          work: work,
          node: node,
          engine: engine,
          controller: controller,
          modelLabel: modelLabel,
          providerRoute: providerRoute,
        );
      case WorkSlashCommandId.status:
      case WorkSlashCommandId.metrics:
        if (node == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        unawaited(showNodeMetricsSheet(context, work: work, nodeId: node.id));
      case WorkSlashCommandId.newSession:
        if (node == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        try {
          await work.createOrReuseEmptySession(nodeId: node.id);
          if (mounted) {
            toast(context, t('已开启新 ${engine.shortName} 会话', 'Started new ${engine.shortName} session'));
          }
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
        }
      case WorkSlashCommandId.fork:
        if (controller == null) {
          if (mounted) toast(context, t('当前没有可分叉的会话', 'No active session to fork'), error: true);
          return;
        }
        try {
          final desiredTitle = invocation.args.trim();
          await work.forkSession(controller.session.id, title: desiredTitle.isEmpty ? null : desiredTitle);
          if (mounted) toast(context, t('已分叉创建新任务', 'Forked task session'));
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
        }
      case WorkSlashCommandId.checkpoint:
        await _createShadowCheckpoint(work, controller, label: invocation.args);
      case WorkSlashCommandId.rollback:
        await _showCheckpointsSheet(work, controller);
      case WorkSlashCommandId.undo:
        if (controller == null) {
          if (mounted) toast(context, t('当前没有可撤销的会话', 'No active session to undo'), error: true);
          return;
        }
        await _showUndoTurnDialog(controller);
      case WorkSlashCommandId.shell:
        if (invocation.args.trim().isNotEmpty) {
          final target = await _ensureActiveController(work);
          if (target == null) {
            if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
            return;
          }
          final cmdText = invocation.args.trim();
          try {
            final res = await target.runShellCommand(cmdText);
            if (mounted) {
              final rawExit = res['exit_code'] ?? res['exitCode'];
              final exitCode = rawExit is num ? rawExit.toInt() : (rawExit == null ? null : int.tryParse('$rawExit'));
              final statusStr = (res['status']?.toString() ?? '').trim().toLowerCase();
              final failed = (exitCode != null && exitCode != 0) || statusStr == 'failed' || statusStr == 'error';
              if (failed) {
                toast(
                  context,
                  exitCode != null
                      ? t('命令执行失败 (exit $exitCode)：$cmdText', 'Command failed (exit $exitCode): $cmdText')
                      : t('命令执行失败：$cmdText', 'Command failed: $cmdText'),
                  error: true,
                );
              } else {
                toast(context, t('已运行：$cmdText', 'Ran: $cmdText'));
              }
            }
          } catch (e) {
            if (mounted) toast(context, '$e', error: true);
          }
        } else {
          setState(() {
            _inspectorTab = 2;
            if (!hasDockedInspector) {
              _inspectorOpen = true;
            }
          });
        }
      case WorkSlashCommandId.ps:
        if (!_supportsBackgroundTerminals(engine)) {
          if (mounted) {
            toast(
              context,
              t('后台终端 (/ps) 仅适用于 Codex CLI 节点', 'Background terminals (/ps) are specific to Codex CLI nodes'),
            );
          }
          return;
        }
        final target = await _ensureActiveController(work);
        if (target == null) {
          if (mounted) toast(context, t('请先连接一个远端工作节点', 'Please connect a remote work node first'), error: true);
          return;
        }
        if (!mounted) return;
        await showWorkBackgroundTerminalsSheet(context, controller: target, engineLabel: engine.shortName);
      case WorkSlashCommandId.mcp:
        if (controller != null && isOnline) {
          await showWorkMcpStatusSheet(
            context,
            controller: controller,
            engineLabel: engine.shortName,
            onManageConfig: () => unawaited(Navigator.of(context).pushNamed('/settings/mcp')),
          );
        } else {
          unawaited(Navigator.of(context).pushNamed('/settings/mcp'));
        }
      case WorkSlashCommandId.storage:
        unawaited(
          Navigator.of(context).pushNamed(
            '/settings/storage',
            arguments: DataManagementRouteArgs(scope: StorageScope.remote, nodeId: work.activeNodeId),
          ),
        );
      case WorkSlashCommandId.export:
        await _exportTranscriptMarkdown(work, controller);
      case WorkSlashCommandId.stop:
        await _showKillSwitchSheet(work, controller);
    }
  }

  Future<void> _handleVisualCompatSlash(WorkAppState work, WorkSlashInvocation invocation) async {
    final node = work.activeNode;
    final controller = work.activeSessionController;
    final workspacePath = controller?.session.workspacePath ?? node?.defaultWorkspace ?? '';
    final width = MediaQuery.sizeOf(context).width;
    final hasDockedInspector = width >= kDesktopInspectorBreakpoint ? _desktopInspectorVisible : width >= 600;

    switch (invocation.visualTarget!) {
      case WorkVisualCompatTarget.model:
        await _pickModel(work, controller);
      case WorkVisualCompatTarget.reasoningEffort:
        if (node == null) return;
        final settings = context.read<SettingsStore>().value;
        final engine = _resolveActiveEngine(node, controller?.session ?? work.activeSession);
        final imported = _resolveCloudImportedModels(settings, work, node);
        final modelRef = resolveEffectiveWorkModelRef(
          settings,
          controller: controller,
          session: controller?.session ?? work.activeSession,
          node: node,
          nodeSessions: work.sessionsForNode(node.id),
          allowedProviderIds: imported.allowedProviderIds,
        );
        final modelSpec = resolveWorkModelReasoningSpec(
          settings: settings,
          modelRef: modelRef,
          syncStatus: work.syncStatusFor(node.id),
          syncedProviderIds: imported.allowedProviderIds,
        );
        final availableEfforts = WorkReasoningEffort.availableEffortsFor(
          engineId: engine.id,
          modelId: modelSpec.modelId,
          modelDisplayName: modelSpec.displayName,
          configuredModelLevels: modelSpec.reasoningLevels,
        );
        final raw = invocation.args.trim().toLowerCase();
        const valid = {
          'none',
          'off',
          'disabled',
          'minimal',
          'min',
          'low',
          'medium',
          'med',
          'middle',
          'moddle',
          'high',
          'xhigh',
          'x_high',
          'max',
          'persistent',
          'persist',
          'ultra',
        };
        if (raw.isEmpty || !valid.contains(raw)) {
          if (mounted) {
            final opts = availableEfforts.map((e) => e.wire).join(' / ');
            toast(context, t('可选档位：$opts', 'Levels: $opts'));
          }
          return;
        }
        if (raw == 'ultra' && !engine.supportsNativeUltraEffort) {
          if (mounted) {
            toast(
              context,
              t(
                '请在档位菜单底部开启 ${engine.multiAgentModeName} 开关（或输入 /ultra）',
                'Toggle ${engine.multiAgentModeName} in the effort menu footer (or use /ultra)',
              ),
            );
          }
          return;
        }
        final effort = WorkReasoningEffort.fromWire(raw);
        if (effort == WorkReasoningEffort.persistent && !availableEfforts.contains(WorkReasoningEffort.persistent)) {
          if (mounted) {
            toast(
              context,
              t('Persistent 仅适用于已开启该档位的 GPT 模型', 'Persistent is only available for GPT models with Persistent enabled'),
            );
          }
          return;
        }
        if (engine.supportsMultiAgentSwitch) {
          final currentTier = controller?.session.executionTier ?? node.defaultExecutionTier;
          _effortBeforeUltra = effort;
          await _updateReasoningAndTier(work, controller, node, effort, currentTier, summaryLabel: effort.label);
        } else {
          if (!effort.isUltra) _effortBeforeUltra = effort;
          await _updateReasoningEffort(work, controller, node, effort, summaryLabel: effort.label);
        }
        if (controller == null || (!(controller.lastError?.isNotEmpty ?? false) && !controller.isRunning)) {
          if (mounted) toast(context, effort.label);
        }
      case WorkVisualCompatTarget.approvalPolicy:
        if (node == null) return;
        final raw = invocation.args.trim().toLowerCase();
        const validPolicies = {
          'plan',
          'ask',
          'auto',
          'auto_low_risk',
          'auto-low-risk',
          'full_bypass',
          'full-bypass',
          'bypass',
          'yolo',
        };
        if (raw.isEmpty || !validPolicies.contains(raw)) {
          if (mounted) {
            toast(
              context,
              t('可选策略：plan / ask / auto / full_bypass', 'Policies: plan / ask / auto / full_bypass'),
              error: raw.isNotEmpty,
            );
          }
          return;
        }
        final policy = WorkApprovalPolicy.fromWire(raw);
        if (policy == WorkApprovalPolicy.fullBypass) {
          final ok = await confirm(
            context,
            t('启用「完全放行」模式？', 'Enable Full Bypass mode?'),
            message: t('L0–L3 全部操作将直接执行，不再弹窗审批。', 'All L0–L3 actions will run without approval prompts.'),
            ok: t('确认完全放行', 'Enable Full Bypass'),
            destructive: true,
          );
          if (!ok || !mounted) return;
        }
        await _handleApprovalPolicyChanged(work, controller, node, policy);
      case WorkVisualCompatTarget.executionTier:
        if (node == null) return;
        final engine = _resolveActiveEngine(node, controller?.session ?? work.activeSession);
        final raw = invocation.args.trim().toLowerCase();
        final turnOff = raw == 'standard' || raw == 'off' || raw == 'false';
        if (engine.supportsMultiAgentSwitch) {
          final currentTier = controller?.session.executionTier ?? node.defaultExecutionTier;
          final currentEffort = WorkReasoningEffort.displayEffortForEngine(
            controller?.session.reasoningEffort ?? node.defaultReasoningEffort,
            currentTier,
            engine.id,
          );
          final nextTier = turnOff ? WorkExecutionTier.standard : WorkExecutionTier.ultra;
          final summary = '${engine.multiAgentModeName}: ${turnOff ? t('已关闭', 'Off') : t('已开启', 'On')}';
          await _updateReasoningAndTier(work, controller, node, currentEffort, nextTier, summaryLabel: summary);
          if (controller == null || (!(controller.lastError?.isNotEmpty ?? false) && !controller.isRunning)) {
            if (mounted) {
              toast(context, summary);
            }
          }
          return;
        }
        final currentEffort = controller?.session.reasoningEffort ?? node.defaultReasoningEffort;
        if (!turnOff && !currentEffort.isUltra) {
          _effortBeforeUltra = currentEffort;
        }
        final nextEffort = turnOff ? (_effortBeforeUltra ?? WorkReasoningEffort.high) : WorkReasoningEffort.ultra;
        await _updateReasoningEffort(work, controller, node, nextEffort, summaryLabel: nextEffort.label);
        if (controller == null || (!(controller.lastError?.isNotEmpty ?? false) && !controller.isRunning)) {
          if (mounted) toast(context, nextEffort.label);
        }
      case WorkVisualCompatTarget.skills:
        await _openSkillsManager(work, workspacePath);
      case WorkVisualCompatTarget.agents:
        unawaited(showAgentsInspectorSheet(context, work: work, controller: controller));
      case WorkVisualCompatTarget.diff:
        await _openDiffReviewer(work, controller, controller?.diffs ?? const [], null, hasDockedInspector);
    }
  }

  Future<void> _createShadowCheckpoint(
    WorkAppState work,
    WorkSessionController? controller, {
    String label = '',
  }) async {
    final node = work.activeNode;
    final transport = node == null ? null : work.transportForNode(node.id);
    if (node == null || transport == null || !transport.isConnected) {
      if (mounted) toast(context, t('节点离线，无法创建检查点', 'Node offline; cannot create checkpoint'), error: true);
      return;
    }
    final workspaceId = controller?.session.workspacePath ?? node.defaultWorkspace;
    if (_isNoProjectPath(workspaceId)) {
      if (mounted) {
        toast(context, t('无项目临时模式不支持影子 Git 检查点', 'No-project scratch mode does not support Git checkpoints'));
      }
      return;
    }
    try {
      final cp = await transport.createCheckpoint(workspaceId, label: label);
      final tag = cp.checkpointId.isNotEmpty ? cp.checkpointId : cp.gitRef;
      if (mounted) {
        toast(
          context,
          tag.isNotEmpty
              ? t('已创建检查点 $tag', 'Checkpoint created: $tag')
              : t('已创建影子 Git 检查点', 'Shadow Git checkpoint created'),
        );
      }
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _sendReviewFeedback(WorkAppState work, String feedback) async {
    final controller = await _ensureActiveController(work);
    if (controller == null) return;
    if (controller.isRunning) {
      await controller.steerTurn(feedback);
    } else {
      await controller.sendTurn(feedback);
    }
    _toastControllerError(controller);
    if (mounted && _inspectorOpen) {
      setState(() => _inspectorOpen = false);
    }
  }

  Future<void> _openDiffReviewer(
    WorkAppState work,
    WorkSessionController? controller,
    List<WorkDiffFile> files,
    String? initialPath,
    bool hasPermanentInspector, {
    bool? isGitWorkspace,
  }) async {
    _dismissFocus();
    if (hasPermanentInspector) {
      setState(() {
        _inspectorTab = 0;
        _selectedDiffPath = initialPath;
      });
      return;
    }
    final node = work.activeNode;
    final transport = node == null ? null : work.transportForNode(node.id);
    final workspaceId = controller?.session.workspacePath ?? node?.defaultWorkspace ?? '';
    final isNoProject = _isNoProjectPath(workspaceId);
    final activeWs = isNoProject ? null : _findActiveWorkspace(work.activeWorkspaces, workspaceId);
    final effectiveIsGit =
        isGitWorkspace ??
        (!isNoProject &&
            ((activeWs?.isGitRepo ?? false) || (controller?.session.gitBranch.trim().isNotEmpty ?? false)));
    final effectiveWid = isNoProject ? '_none' : workspaceId;
    await showDiffReviewerSheet(
      context,
      files: files,
      initialPath: initialPath,
      onRevertHunk: transport == null
          ? null
          : (path, hunkIndex) => transport.revertHunk(effectiveWid, path: path, hunkIndex: hunkIndex),
      onRefresh: transport == null
          ? null
          : () async {
              final latest = await transport.gitDiff(effectiveWid);
              if (controller != null) {
                unawaited(controller.refreshDiffs());
              }
              return latest;
            },
      onSendReviewFeedback: (prompt) => _sendReviewFeedback(work, prompt),
      onOpenGitWorkflow: !effectiveIsGit ? null : () => unawaited(showGitWorkflowSheet(context, work, workspaceId)),
      onDownloadFile: node == null ? null : (path) => _downloadRemoteFile(context, work, node.id, effectiveWid, path),
    );
  }

  String _approvalPolicyLabel(WorkApprovalPolicy policy) => switch (policy) {
    WorkApprovalPolicy.plan => t('规划', 'Plan'),
    WorkApprovalPolicy.ask => t('审批', 'Ask'),
    WorkApprovalPolicy.sandboxAuto => t('自动', 'Auto'),
    WorkApprovalPolicy.fullBypass => t('完全放行', 'Full Bypass'),
  };

  int _policyStrictnessRank(WorkApprovalPolicy policy) => switch (policy) {
    WorkApprovalPolicy.plan => 3,
    WorkApprovalPolicy.ask => 2,
    WorkApprovalPolicy.sandboxAuto => 1,
    WorkApprovalPolicy.fullBypass => 0,
  };

  WorkReasoningEffort _nearestSupportedEffort(WorkReasoningEffort current, List<WorkReasoningEffort> allowed) {
    if (current.index >= WorkReasoningEffort.high.index && allowed.contains(WorkReasoningEffort.high)) {
      return WorkReasoningEffort.high;
    }
    final lowerOrEqual = allowed.where((e) => e.index <= current.index).toList();
    if (lowerOrEqual.isNotEmpty) return lowerOrEqual.last;
    return allowed.last;
  }

  void _showMidRunInterruptSnackBar(WorkSessionController controller, String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          action: SnackBarAction(label: t('立即中断', 'Interrupt'), onPressed: () => unawaited(controller.interruptTurn())),
        ),
      );
  }

  Future<void> _handleApprovalPolicyChanged(
    WorkAppState work,
    WorkSessionController? controller,
    WorkNode activeNode,
    WorkApprovalPolicy nextPolicy, {
    bool silentIfIdle = false,
  }) async {
    final wasRunning = controller?.isRunning ?? false;
    final hadPending = controller?.pendingApprovals.where((a) => !a.isUserInput).isNotEmpty ?? false;
    final prevPolicy = controller?.session.approvalPolicy ?? activeNode.defaultApprovalPolicy;
    final label = _approvalPolicyLabel(nextPolicy);

    if (controller != null) {
      await controller.updateApprovalPolicy(nextPolicy);
      final hasErr = controller.lastError?.isNotEmpty ?? false;
      _toastControllerError(controller);
      if (hasErr || !mounted) return;
    } else {
      await work.saveNode(activeNode.copyWith(defaultApprovalPolicy: nextPolicy));
      if (!mounted) return;
    }

    if (nextPolicy == WorkApprovalPolicy.fullBypass && hadPending) {
      toast(context, t('已切换为「$label」，当前待审批项已立即放行', 'Switched to $label; pending approvals auto-approved'));
    } else if (nextPolicy == WorkApprovalPolicy.sandboxAuto && hadPending) {
      toast(context, t('已切换为「$label」，低风险待审批项将自动放行', 'Switched to $label; eligible pending approvals auto-approved'));
    } else if (prevPolicy == WorkApprovalPolicy.fullBypass &&
        _policyStrictnessRank(nextPolicy) > _policyStrictnessRank(prevPolicy) &&
        wasRunning &&
        controller != null) {
      _showMidRunInterruptSnackBar(
        controller,
        t(
          '已切换为「$label」。本轮已启动的子进程可能继续沿用原权限，如需立即强制生效可点击中断。',
          'Switched to $label. Active subprocesses may retain prior permissions until interrupted.',
        ),
      );
    } else if (!silentIfIdle) {
      toast(context, nextPolicy.wire);
    }
  }

  Future<void> _updateReasoningAndTier(
    WorkAppState work,
    WorkSessionController? controller,
    WorkNode activeNode,
    WorkReasoningEffort effort,
    WorkExecutionTier tier, {
    String? summaryLabel,
  }) async {
    if (!effort.isUltra) {
      _effortBeforeUltra = effort;
    }
    if (controller != null) {
      final wasRunning = controller.isRunning;
      await controller.updateReasoningEffortAndTier(reasoningEffort: effort, executionTier: tier);
      final hasErr = controller.lastError?.isNotEmpty ?? false;
      _toastControllerError(controller);
      if (!hasErr && wasRunning && mounted) {
        final engine = _resolveActiveEngine(activeNode, controller.session);
        final label =
            summaryLabel ??
            (engine.supportsMultiAgentSwitch
                ? '${effort.label} · ${tier == WorkExecutionTier.ultra ? engine.multiAgentModeName : t('标准', 'Standard')}'
                : effort.label);
        _showMidRunInterruptSnackBar(
          controller,
          t(
            '已切换至 $label，将在下一轮（含排队消息）生效；如需本轮立即应用请点击中断后继续。',
            'Switched to $label for the next turn (and queued messages). Interrupt to apply immediately.',
          ),
        );
      }
    } else {
      await work.saveNode(activeNode.copyWith(defaultReasoningEffort: effort, defaultExecutionTier: tier));
    }
  }

  Future<void> _updateReasoningEffort(
    WorkAppState work,
    WorkSessionController? controller,
    WorkNode activeNode,
    WorkReasoningEffort effort, {
    String? summaryLabel,
  }) => _updateReasoningAndTier(
    work,
    controller,
    activeNode,
    effort,
    effort.impliedExecutionTier,
    summaryLabel: summaryLabel,
  );

  Future<void> _openSkillsManager(WorkAppState work, String workspacePath) async {
    _dismissFocus();
    final isNoProject = _isNoProjectPath(workspacePath);
    await showSkillsManagerSheet(
      context,
      work: work,
      workspaceId: isNoProject ? null : workspacePath,
      onInsertSkill: (token) {
        _composerKey.currentState?.insertInline(token);
      },
    );
  }

  Future<void> _exportTranscriptMarkdown(WorkAppState work, WorkSessionController? controller) async {
    if (controller == null) return;
    final session = controller.session;
    final nodeName = work.activeNode?.name ?? '';
    final wsLabel = _formatWorkspaceLabel(session.workspacePath, session.workspaceName);
    final title = session.title.isNotEmpty ? session.title : t('工作区任务记录', 'Work Task Transcript');
    final buf = StringBuffer()
      ..writeln('# $title')
      ..writeln()
      ..writeln('- **Node**: ${nodeName.isEmpty ? '-' : nodeName}')
      ..writeln('- **Workspace**: $wsLabel')
      ..writeln(session.gitBranch.isNotEmpty ? '- **Branch**: `${session.gitBranch}`' : '- **Branch**: -')
      ..writeln('- **Policy**: `${session.approvalPolicy.wire}`')
      ..writeln('- **Reasoning Effort**: `${controller.activeReasoningEffort}`')
      ..writeln('- **Execution Tier**: `${session.executionTier.wire}`')
      ..writeln();

    for (final entry in controller.entries) {
      switch (entry) {
        case UserPromptEntry():
          buf
            ..writeln('## User')
            ..writeln()
            ..writeln(entry.text)
            ..writeln();
        case ReasoningEntry():
          if (entry.text.trim().isNotEmpty) {
            final label = entry.reasoningEffort.isNotEmpty ? ' (${entry.reasoningEffort})' : '';
            buf
              ..writeln('<details><summary>Reasoning$label</summary>')
              ..writeln()
              ..writeln(entry.text)
              ..writeln()
              ..writeln('</details>')
              ..writeln();
          }
        case AssistantMessageEntry():
          final model = entry.modelId?.isNotEmpty == true ? ' (${entry.modelId})' : '';
          buf
            ..writeln('## Assistant$model')
            ..writeln()
            ..writeln(entry.text)
            ..writeln();
        case ExplorationGroupEntry():
          buf.writeln('> _Explored ${entry.group.calls.length} read-only ops_\n');
        case ToolCallEntry():
          final c = entry.call;
          buf
            ..writeln('### Tool: `${c.title.isNotEmpty ? c.title : c.kind}`')
            ..writeln()
            ..writeln(c.argsPreview.isNotEmpty ? '`${c.argsPreview}`' : '')
            ..writeln();
          if (c.output.trim().isNotEmpty) {
            buf
              ..writeln('```')
              ..writeln(c.output.trim())
              ..writeln('```')
              ..writeln();
          }
        case ApprovalEntry():
          buf.writeln('> **Approval** (${entry.request.riskLevel.wire}): ${entry.request.title}\n');
        case DiffSummaryEntry():
          buf.writeln(
            '> **Diff Summary**: ${entry.files.length} files (+${entry.totalAdditions} / -${entry.totalDeletions})\n',
          );
        case ArtifactEntry():
          buf.writeln('> **Artifact**: ${entry.artifact.title} (${entry.artifact.kind})\n');
        case PreviewPortEntry():
          buf.writeln('> **Preview Port**: :${entry.preview.port} ${entry.preview.previewUrl}\n');
        case SystemNoticeEntry():
          buf.writeln('> **${entry.severity.toUpperCase()}**: ${entry.message}\n');
        case AgentActivityEntry():
          buf.writeln('> **Agent [${entry.agent.role}] ${entry.agent.name}**: ${entry.eventType} ${entry.message}\n');
      }
    }

    final md = buf.toString().trim();
    try {
      await SharePlus.instance.share(ShareParams(text: md, subject: title));
    } catch (_) {
      if (mounted) {
        await copyText(context, md);
        if (mounted) toast(context, t('已复制 Markdown 记录到剪贴板', 'Markdown transcript copied to clipboard'));
      }
    }
  }

  Future<void> _forkCurrentSession(WorkAppState work, WorkSessionController? controller) async {
    if (controller == null) return;
    try {
      await work.forkSession(controller.session.id);
      if (mounted) toast(context, t('已分叉创建新任务', 'Forked task session'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _showKillSwitchSheet(WorkAppState work, WorkSessionController? controller) async {
    _dismissFocus();
    final level = await showModalBottomSheet<WorkKillSwitchLevel>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) {
        final scheme = Theme.of(ctx).colorScheme;
        final mew = MewThemeColors.of(ctx);
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  t('紧急急停 (Kill Switch)', 'Emergency Kill Switch'),
                  style: Theme.of(ctx).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w800, color: scheme.error),
                ),
                const SizedBox(height: 6),
                Text(
                  t('按风险级别立即停止当前节点任务：', 'Choose termination severity for the active node:'),
                  style: Theme.of(ctx).textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                ListTile(
                  key: const ValueKey('kill-level-soft'),
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  leading: IconBadge(Icons.pause_circle_outline_rounded, color: mew.warning),
                  title: Text(t('软中断 (Soft)', 'Soft interrupt'), style: const TextStyle(fontWeight: FontWeight.w700)),
                  subtitle: Text(t('优雅通知代理停止当前回合，保留上下文', 'Gracefully interrupt current turn and keep context')),
                  onTap: () => Navigator.pop(ctx, WorkKillSwitchLevel.soft),
                ),
                ListTile(
                  key: const ValueKey('kill-level-hard'),
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  leading: IconBadge(Icons.cancel_rounded, color: const Color(0xFFD96B27)),
                  title: Text(
                    t('强杀进程组 (Hard)', 'Hard kill process group'),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  subtitle: Text(t('立即 SIGKILL 当前会话及其全部子进程', 'Immediately kill the active session process tree')),
                  onTap: () => Navigator.pop(ctx, WorkKillSwitchLevel.hard),
                ),
                ListTile(
                  key: const ValueKey('kill-level-panic'),
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  leading: IconBadge(Icons.gpp_bad_rounded, color: scheme.error),
                  title: Text(
                    t('全节点紧急急停 (Panic)', 'Node-wide Panic Stop'),
                    style: TextStyle(fontWeight: FontWeight.w800, color: scheme.error),
                  ),
                  subtitle: Text(t('终止全部运行中会话并关闭端口预览通道', 'Kill all running sessions and close preview tunnels')),
                  onTap: () => Navigator.pop(ctx, WorkKillSwitchLevel.panic),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (level == null || !mounted) return;
    if (controller != null) {
      try {
        if (level == WorkKillSwitchLevel.soft) {
          await controller.interruptTurn();
        } else {
          await controller.killSwitch(level: level);
        }
        if (mounted) toast(context, t('已下发急停指令 (${level.wire})', 'Kill switch sent (${level.wire})'));
      } catch (e) {
        if (mounted) toast(context, '$e', error: true);
      }
    }
  }

  Future<void> _showCheckpointsSheet(WorkAppState work, WorkSessionController? controller) async {
    _dismissFocus();
    final node = work.activeNode;
    if (node == null || controller == null) return;
    final workspaceId = controller.session.workspacePath;
    if (_isNoProjectPath(workspaceId)) {
      toast(context, t('无项目临时模式不支持影子 Git 检查点', 'No-project scratch mode does not support Git checkpoints'));
      return;
    }
    final checkpoints = controller.checkpoints;
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                t('影子检查点回滚', 'Shadow Git Checkpoints'),
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              if (checkpoints.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    t('当前会话尚未生成检查点', 'No checkpoints recorded yet in this session'),
                    textAlign: TextAlign.center,
                  ),
                )
              else
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: checkpoints.length,
                    itemBuilder: (_, index) {
                      final cp = checkpoints[index];
                      return ListTile(
                        leading: const Icon(Icons.restore_rounded),
                        title: Text(
                          cp.summary.isNotEmpty ? cp.summary : cp.checkpointId,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          cp.gitRef.isNotEmpty ? cp.gitRef : cp.checkpointId,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: FilledButton.tonal(
                          onPressed: () async {
                            Navigator.pop(ctx);
                            await _rollbackCheckpoint(work, controller, cp.checkpointId);
                          },
                          child: Text(t('回滚', 'Rollback')),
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

  Future<void> _rollbackCheckpoint(WorkAppState work, WorkSessionController? controller, String checkpointId) async {
    final node = work.activeNode;
    final transport = node == null ? null : work.transportForNode(node.id);
    if (transport == null || controller == null) {
      toast(context, t('节点离线，无法回滚检查点', 'Node offline; cannot rollback checkpoint'), error: true);
      return;
    }
    if (_isNoProjectPath(controller.session.workspacePath)) {
      toast(context, t('无项目临时模式不支持影子 Git 检查点', 'No-project scratch mode does not support Git checkpoints'));
      return;
    }
    final ok = await confirm(
      context,
      t('回滚工作区到此检查点？', 'Rollback workspace to this checkpoint?'),
      message: t('工作目录将被恢复至检查点 $checkpointId 的文件快照。', 'Workspace files will be restored to checkpoint $checkpointId.'),
      ok: t('确认回滚', 'Rollback'),
      destructive: true,
    );
    if (!ok || !mounted) return;
    try {
      await transport.rollbackCheckpoint(controller.session.workspacePath, checkpointId);
      if (mounted) toast(context, t('已回滚至检查点 $checkpointId', 'Rolled back to $checkpointId'));
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _showContextSheet(WorkAppState work, WorkSessionController? controller) async {
    _dismissFocus();
    final node = work.activeNode;
    final transport = node == null ? null : work.transportForNode(node.id);
    var workspaces = work.activeWorkspaces;
    if (transport != null && transport.isConnected) {
      try {
        workspaces = await transport.listWorkspaces();
      } catch (_) {}
    }
    if (!mounted) return;
    final currentWorkspace = controller?.session.workspacePath ?? node?.defaultWorkspace ?? '';
    final activeEngine = _resolveActiveEngine(node, controller?.session ?? work.activeSession);
    final isCurrentNoProject = _isNoProjectPath(currentWorkspace);
    final activeWs = isCurrentNoProject ? null : _findActiveWorkspace(workspaces, currentWorkspace);
    final isCurrentGitWorkspace =
        !isCurrentNoProject &&
        ((activeWs?.isGitRepo ?? false) ||
            (controller?.session.gitBranch.trim().isNotEmpty ?? false) ||
            (activeWs?.gitBranch.trim().isNotEmpty ?? false));

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      t('工作区上下文', 'Workspace Context'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                  const SizedBox(width: 8),
                  MewPillBadge(
                    label: activeEngine.shortName,
                    color: workDeployAgentColor(ctx, WorkDeployAgent.fromEngineId(activeEngine.id)),
                    compact: true,
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      t('远端节点', 'Remote Node'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(ctx).textTheme.labelMedium?.copyWith(color: Theme.of(ctx).colorScheme.primary),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Builder(
                    builder: (anchorCtx) => TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      onPressed: () {
                        final box = anchorCtx.findRenderObject();
                        final rect = box is RenderBox && box.hasSize
                            ? (box.localToGlobal(Offset.zero) & box.size)
                            : Rect.fromCenter(
                                center: Offset(MediaQuery.sizeOf(context).width / 2, 120),
                                width: 120,
                                height: 36,
                              );
                        Navigator.pop(ctx);
                        unawaited(
                          showWorkNodeSwitcherPopover(
                            context,
                            anchorRect: rect,
                            work: work,
                            switchToWorkModeOnSelect: false,
                          ),
                        );
                      },
                      icon: const Icon(Icons.swap_horiz_rounded, size: 16),
                      label: Text(t('快速切换', 'Switch'), style: const TextStyle(fontSize: 12)),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final n in work.nodes)
                    ChoiceChip(
                      selected: n.id == node?.id,
                      label: Text('${n.name} · ${n.codingEngine.shortName}'),
                      onSelected: (_) {
                        work.selectNode(n.id);
                        Navigator.pop(ctx);
                      },
                    ),
                  ActionChip(
                    avatar: const Icon(Icons.dns_outlined, size: 16),
                    label: Text(t('管理节点', 'Manage')),
                    onPressed: () {
                      Navigator.pop(ctx);
                      unawaited(Navigator.of(context).pushNamed('/work/nodes'));
                    },
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                t('项目与工作目录', 'Projects & Workspaces'),
                style: Theme.of(ctx).textTheme.labelMedium?.copyWith(color: Theme.of(ctx).colorScheme.primary),
              ),
              const SizedBox(height: 6),
              ListTile(
                dense: true,
                key: const ValueKey('context-no-project-tile'),
                shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                selected: isCurrentNoProject,
                leading: const Icon(Icons.all_inclusive_rounded, size: 19),
                title: Text(
                  t('无项目（临时模式）', 'No Project (Scratch Mode)'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(t('不绑定 Git 仓库，适合快速问答与脚本', 'Standalone session without a Git repository')),
                onTap: () {
                  Navigator.pop(ctx);
                  if (node != null) {
                    unawaited(_switchComposerWorkspace(work, node, '_none'));
                  }
                },
              ),
              for (final ws in workspaces)
                ListTile(
                  dense: true,
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  selected:
                      !isCurrentNoProject &&
                      ((ws.id.isNotEmpty &&
                              _normalizeWorkspaceKey(ws.id) == _normalizeWorkspaceKey(currentWorkspace)) ||
                          (ws.path.isNotEmpty &&
                              _normalizeWorkspaceKey(ws.path) == _normalizeWorkspaceKey(currentWorkspace))),
                  leading: const Icon(Icons.folder_outlined, size: 19),
                  title: Text(ws.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text(
                    [ws.path, if (ws.gitBranch.isNotEmpty) '⎇ ${ws.gitBranch}'].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    if (node != null) {
                      unawaited(_switchComposerWorkspace(work, node, ws.id.isNotEmpty ? ws.id : ws.path));
                    }
                  },
                ),
              ListTile(
                dense: true,
                key: const ValueKey('context-create-project-tile'),
                shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                leading: Icon(Icons.create_new_folder_outlined, size: 19, color: Theme.of(ctx).colorScheme.primary),
                title: Text(
                  t('+ 新建项目 / 拉取 GitHub', '+ New project / Clone GitHub'),
                  style: TextStyle(fontWeight: FontWeight.w600, color: Theme.of(ctx).colorScheme.primary),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(showCreateProjectSheet(context, work));
                },
              ),
              if (isCurrentGitWorkspace) ...[
                const SizedBox(height: 6),
                ListTile(
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  leading: const Icon(Icons.commit_rounded),
                  title: Text(t('Git 工作流（提交 / 分支 / PR）', 'Git workflow (Commit / Branch / PR)')),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(showGitWorkflowSheet(context, work, currentWorkspace));
                  },
                ),
              ],
              const SizedBox(height: 6),
              ListTile(
                shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                leading: const Icon(Icons.auto_awesome_rounded),
                title: Text(t('切换模型', 'Switch model')),
                subtitle: Text(_resolveModelDisplay(context, work, controller, node)),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(_pickModel(work, controller));
                },
              ),
              ListTile(
                key: const ValueKey('context-codex-review-tile'),
                shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                leading: const Icon(Icons.rate_review_outlined),
                title: Text(t('代码审查 (/review)', 'Code review (/review)')),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () {
                  Navigator.pop(ctx);
                  unawaited(_openCodeReviewFlow(work, controller));
                },
              ),
              ListTile(
                key: const ValueKey('context-codex-mcp-tile'),
                shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                leading: const Icon(Icons.extension_outlined),
                title: Text(t('实时 MCP 服务 (/mcp)', 'Live MCP servers (/mcp)')),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () {
                  Navigator.pop(ctx);
                  final online =
                      node != null &&
                      (work.connectionStateFor(node.id) == WorkConnectionState.connected ||
                          work.connectionStateFor(node.id) == WorkConnectionState.degradedSse);
                  if (controller != null && online) {
                    unawaited(
                      showWorkMcpStatusSheet(
                        context,
                        controller: controller,
                        engineLabel: activeEngine.shortName,
                        onManageConfig: () => unawaited(Navigator.of(context).pushNamed('/settings/mcp')),
                      ),
                    );
                  } else {
                    unawaited(Navigator.of(context).pushNamed('/settings/mcp'));
                  }
                },
              ),
              if (controller != null)
                ListTile(
                  key: const ValueKey('context-codex-undo-tile'),
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  leading: const Icon(Icons.undo_rounded),
                  title: Text(t('撤销上一轮 (/undo)', 'Undo last turn (/undo)')),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(_showUndoTurnDialog(controller));
                  },
                ),
              if (node != null)
                ListTile(
                  shape: RoundedRectangleBorder(borderRadius: MewRadius.rSm),
                  leading: const Icon(Icons.settings_outlined),
                  title: Text(t('节点详情、同步与热更', 'Node details, sync & updates')),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () {
                    Navigator.pop(ctx);
                    unawaited(
                      Navigator.of(context)
                          .push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: node.id))),
                    );
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  ({Set<String> allowedProviderIds, List<ModelPickerRemoteGroup> remoteOnlyGroups}) _resolveCloudImportedModels(
    AppSettings settings,
    WorkAppState work,
    WorkNode? node,
  ) {
    if (node == null) {
      return (allowedProviderIds: <String>{}, remoteOnlyGroups: const <ModelPickerRemoteGroup>[]);
    }
    final syncStatus = work.syncStatusFor(node.id);
    if (syncStatus != null && syncStatus.providers.isNotEmpty) {
      String normUrl(String raw) => raw.trim().toLowerCase().replaceAll(RegExp(r'/+$'), '');
      final allowed = <String>{};
      final remoteOnly = <ModelPickerRemoteGroup>[];
      for (final inv in syncStatus.providers) {
        final idMatches = settings.providers.where((p) => p.id == inv.id || inv.aliasIds.contains(p.id)).toList();
        if (idMatches.isNotEmpty) {
          for (final p in idMatches) {
            allowed.add(p.id);
          }
          continue;
        }
        final invUrl = normUrl(inv.baseUrl);
        final invKind = inv.kind.trim().toLowerCase();
        final urlMatches = invUrl.isEmpty
            ? const []
            : settings.providers
                  .where(
                    (p) =>
                        p.kind.name.toLowerCase() == invKind &&
                        p.trimmedBaseUrl.isNotEmpty &&
                        normUrl(p.trimmedBaseUrl) == invUrl,
                  )
                  .toList();
        if (urlMatches.isNotEmpty) {
          for (final p in urlMatches) {
            allowed.add(p.id);
          }
          continue;
        }
        if (inv.models.isNotEmpty) {
          remoteOnly.add(
            ModelPickerRemoteGroup(
              providerId: inv.id,
              providerName: inv.name.trim().isNotEmpty ? inv.name.trim() : inv.id,
              providerKind: inv.kind,
              modelIds: inv.models,
            ),
          );
        }
      }
      return (allowedProviderIds: allowed, remoteOnlyGroups: remoteOnly);
    }
    return (
      allowedProviderIds: settings.work.syncedProvidersFor(node.id).toSet(),
      remoteOnlyGroups: const <ModelPickerRemoteGroup>[],
    );
  }

  String? _selectedModelForPicker(
    AppSettings settings,
    String currentRef,
    ({Set<String> allowedProviderIds, List<ModelPickerRemoteGroup> remoteOnlyGroups}) imported,
  ) {
    final trimmed = currentRef.trim();
    if (trimmed.isEmpty) return null;
    final localId = resolveLocalModelId(settings, trimmed);
    if (localId != null) {
      final found = settings.findModel(localId);
      if (found != null && imported.allowedProviderIds.contains(found.provider.id)) {
        return localId;
      }
    }
    for (final group in imported.remoteOnlyGroups) {
      for (final modelId in group.modelIds) {
        if (trimmed == '${group.providerId}/$modelId' ||
            trimmed == '${group.providerId}::$modelId' ||
            trimmed == modelId) {
          return '${group.providerId}::$modelId';
        }
      }
    }
    return null;
  }

  Future<void> _pickModel(WorkAppState work, WorkSessionController? controller) async {
    _dismissFocus();
    final settings = context.read<SettingsStore>().value;
    final activeNode = work.activeNode;
    final imported = _resolveCloudImportedModels(settings, work, activeNode);
    final currentRef = resolveEffectiveWorkModelRef(
      settings,
      controller: controller,
      session: controller?.session ?? work.activeSession,
      node: activeNode,
      nodeSessions: activeNode == null ? const [] : work.sessionsForNode(activeNode.id),
      allowedProviderIds: imported.allowedProviderIds,
    );
    final picked = await pickModel(
      context,
      selected: _selectedModelForPicker(settings, currentRef, imported),
      allowNone: false,
      allowedProviderIds: imported.allowedProviderIds,
      remoteOnlyGroups: imported.remoteOnlyGroups,
      title: activeNode != null
          ? t('${activeNode.name} 可用模型', 'Models on ${activeNode.name}')
          : t('选择工作模型', 'Select Work Model'),
      subtitle: t('仅显示已导入到此云电脑的供应商模型', 'Only showing models from providers imported to this cloud computer'),
      emptyTitle: t('此云电脑暂无已导入模型', 'No imported models on this cloud computer'),
      emptySubtitle: t(
        '请先在节点详情中勾选供应商并同步 API 密钥到云电脑。',
        'Enable providers and sync API keys to this cloud computer in Node Details.',
      ),
      emptyActionLabel: activeNode != null ? t('前往节点配置与同步', 'Configure & sync node') : null,
      onEmptyAction: activeNode == null
          ? null
          : () => unawaited(
              Navigator.of(context)
                  .push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: activeNode.id))),
            ),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    var normalizedPicked = picked;
    for (final group in imported.remoteOnlyGroups) {
      final prefix = '${group.providerId}::';
      if (picked.startsWith(prefix)) {
        normalizedPicked = '${group.providerId}/${picked.substring(prefix.length)}';
        break;
      }
    }
    final canonical = canonicalWorkModelRef(settings, normalizedPicked);
    final nextSpec = resolveWorkModelReasoningSpec(
      settings: settings,
      modelRef: canonical,
      syncStatus: activeNode == null ? null : work.syncStatusFor(activeNode.id),
      syncedProviderIds: imported.allowedProviderIds,
    );
    final activeEngine = _resolveActiveEngine(activeNode, controller?.session ?? work.activeSession);
    final allowedEfforts = WorkReasoningEffort.availableEffortsFor(
      engineId: activeEngine.id,
      modelId: nextSpec.modelId,
      modelDisplayName: nextSpec.displayName,
      configuredModelLevels: nextSpec.reasoningLevels,
    );
    final currentSession = controller?.session;
    final currentEffort =
        currentSession?.reasoningEffort ?? activeNode?.defaultReasoningEffort ?? WorkReasoningEffort.high;
    final currentTier = currentSession?.executionTier ?? activeNode?.defaultExecutionTier ?? WorkExecutionTier.standard;
    final nonUltraAllowed = allowedEfforts.where((e) => !e.isUltra).toList();
    final WorkReasoningEffort? adjustedEffort =
        (!currentEffort.isUltra && nonUltraAllowed.isNotEmpty && !allowedEfforts.contains(currentEffort))
        ? _nearestSupportedEffort(currentEffort, nonUltraAllowed)
        : null;
    final wasRunning = controller?.isRunning ?? false;

    if (controller != null) {
      await controller.updateModelRef(canonical);
      final hasModelErr = controller.lastError?.isNotEmpty ?? false;
      _toastControllerError(controller);
      if (!mounted) return;
      if (!hasModelErr && adjustedEffort != null) {
        final nextTier = activeEngine.supportsMultiAgentSwitch ? currentTier : adjustedEffort.impliedExecutionTier;
        if (!adjustedEffort.isUltra) _effortBeforeUltra = adjustedEffort;
        await controller.updateReasoningEffortAndTier(reasoningEffort: adjustedEffort, executionTier: nextTier);
        _toastControllerError(controller);
      }
      if (!hasModelErr && wasRunning && mounted) {
        final modelLabel = formatWorkModelLabel(settings, canonical);
        final summaryLabel = adjustedEffort != null ? '$modelLabel (${adjustedEffort.label})' : modelLabel;
        _showMidRunInterruptSnackBar(
          controller,
          t(
            '已切换至 $summaryLabel，将在下一轮（含排队消息）生效；如需本轮立即应用请点击中断后继续。',
            'Switched to $summaryLabel for the next turn (and queued messages). Interrupt to apply immediately.',
          ),
        );
      } else if (!hasModelErr && adjustedEffort != null && mounted) {
        toast(
          context,
          t(
            '当前模型不支持 ${currentEffort.label}，已自动调整为 ${adjustedEffort.label}',
            '${currentEffort.label} is not supported on this model; adjusted to ${adjustedEffort.label}',
          ),
        );
      }
    }
    if (activeNode != null &&
        (activeNode.defaultModelRef != canonical || (controller == null && adjustedEffort != null))) {
      await work.saveNode(
        activeNode.copyWith(
          defaultModelRef: canonical,
          defaultReasoningEffort: controller == null && adjustedEffort != null
              ? adjustedEffort
              : activeNode.defaultReasoningEffort,
        ),
      );
    }
  }

  String _resolveModelDisplay(
    BuildContext context,
    WorkAppState work,
    WorkSessionController? controller,
    WorkNode? node,
  ) {
    final settings = context.read<SettingsStore>().value;
    final imported = _resolveCloudImportedModels(settings, work, node);
    final ref = resolveEffectiveWorkModelRef(
      settings,
      controller: controller,
      session: controller?.session ?? work.activeSession,
      node: node,
      nodeSessions: node == null ? const [] : work.sessionsForNode(node.id),
      allowedProviderIds: imported.allowedProviderIds,
    );
    if (ref.isEmpty) return t('选择模型', 'Select model');
    return formatWorkModelLabel(settings, ref);
  }

  Future<void> _handleHeaderMenu(
    WorkAppState work,
    WorkSessionController? controller,
    String action,
    bool wideSplit,
  ) async {
    final node = work.activeNode;
    final isWideDesktop = MediaQuery.sizeOf(context).width >= kDesktopInspectorBreakpoint;
    switch (action) {
      case 'agents':
        unawaited(showAgentsInspectorSheet(context, work: work, controller: controller));
      case 'export':
        await _exportTranscriptMarkdown(work, controller);
      case 'fork':
        await _forkCurrentSession(work, controller);
      case 'metrics':
        if (node != null) {
          unawaited(showNodeMetricsSheet(context, work: work, nodeId: node.id));
        }
      case 'storage':
        unawaited(
          Navigator.of(context).pushNamed(
            '/settings/storage',
            arguments: DataManagementRouteArgs(scope: StorageScope.remote, nodeId: work.activeNodeId),
          ),
        );
      case 'inspector':
        if (isWideDesktop) {
          setState(() {
            _desktopInspectorVisible = !_desktopInspectorVisible;
            if (_desktopInspectorVisible) _inspectorTab = 0;
          });
        } else if (!wideSplit) {
          setState(() => _inspectorOpen = !_inspectorOpen);
        } else {
          setState(() => _inspectorTab = 0);
        }
      case 'sync':
        if (node == null) return;
        try {
          await work.syncNodeNow(node.id);
          if (mounted) toast(context, t('已加密同步配置到 ${node.name}', 'Encrypted config synced to ${node.name}'));
        } catch (e) {
          if (mounted) toast(context, '$e', error: true);
        }
      case 'checkpoints':
        await _showCheckpointsSheet(work, controller);
      case 'node_detail':
        if (node != null) {
          await Navigator.of(context)
              .push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: node.id)));
        } else {
          await Navigator.of(context).pushNamed('/work/nodes');
        }
      case 'kill_switch':
        await _showKillSwitchSheet(work, controller);
    }
  }

  Future<void> _triggerUpgradeFromBanner(WorkAppState work, String nodeId) async {
    try {
      await work.triggerNodeUpgrade(nodeId);
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Future<void> _openLatestReleasePage() async {
    final uri = Uri.parse(latestReleaseWebUrl);
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) {
        toast(context, t('无法打开浏览器，请访问 GitHub Releases', 'Could not open browser'), error: true);
      }
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final work = context.watch<WorkAppState>();
    final settings = context.watch<SettingsStore>().value;
    _consumeHandoffIfAny(work);

    final width = MediaQuery.sizeOf(context).width;
    final isTablet = width >= kDesktopSidebarBreakpoint;
    final isWideDesktop = width >= kDesktopInspectorBreakpoint;
    final isLandscapeSplit = width >= 600 && width < kDesktopSidebarBreakpoint;
    final hasPermanentInspector = isTablet || isLandscapeSplit;
    final showDockedInspector = isWideDesktop ? _desktopInspectorVisible : hasPermanentInspector;
    final activeNode = work.activeNode;
    final controller = work.activeSessionController;
    _bindController(controller);

    final connState = activeNode == null ? WorkConnectionState.disconnected : work.connectionStateFor(activeNode.id);
    final isOnline = connState == WorkConnectionState.connected || connState == WorkConnectionState.degradedSse;

    // Empty state: no remote server node paired yet.
    if (work.nodes.isEmpty) {
      final emptyScaffold = Scaffold(
        key: _scaffoldKey,
        backgroundColor: Colors.transparent,
        extendBodyBehindAppBar: true,
        drawer: isTablet ? null : const ChatDrawer(),
        onDrawerChanged: (isOpened) {
          _dismissFocus();
          if (isOpened) {
            unawaited(work.refreshAllConnectedSessions());
          }
        },
        appBar: WorkHeader(
          title: t('远端工作区', 'Remote Work'),
          nodeName: t('未连接服务器', 'No server'),
          engineLabel: '',
          workspaceLabel: '',
          gitBranch: '',
          connectionState: WorkConnectionState.disconnected,
          hasSession: false,
          inInspector: false,
          onDrawer: isTablet
              ? null
              : () {
                  _dismissFocus();
                  _scaffoldKey.currentState?.openDrawer();
                },
          onToggleSidebar: isTablet
              ? () {
                  final willOpen = !_sidebarOpen;
                  setState(() => _sidebarOpen = willOpen);
                  if (willOpen) {
                    unawaited(work.refreshAllConnectedSessions());
                  }
                }
              : null,
          sidebarOpen: _sidebarOpen,
          onContextTap: () => unawaited(Navigator.of(context).pushNamed('/work/pair')),
          onPickNode: (_) {
            _dismissFocus();
            unawaited(Navigator.of(context).pushNamed('/work/pair'));
          },
          onNewSession: () => unawaited(Navigator.of(context).pushNamed('/work/pair')),
          onMenu: (a) => unawaited(_handleHeaderMenu(work, null, a, hasPermanentInspector)),
        ),
        body: const WorkOnboardingCard(),
      );
      final wrapped = AmbientBackground(child: emptyScaffold);
      if (!isTablet) return wrapped;
      return Row(
        children: [
          if (_sidebarOpen) ...[
            const SizedBox(width: 320, child: RepaintBoundary(child: ChatDrawer(embedded: true))),
            VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
          ],
          Expanded(child: wrapped),
        ],
      );
    }

    final session = controller?.session ?? work.activeSession;
    final listenable = controller ?? work;

    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final entries = controller?.entries ?? const <WorkTimelineEntry>[];
        final planSteps = controller?.planSteps ?? const <WorkPlanStep>[];
        final pendingApprovals = controller?.pendingApprovals ?? const <WorkApprovalRequest>[];
        final activeSessionId = controller?.session.id;
        final pinSessionId = activeSessionId ?? session?.id;
        if (pinSessionId != null &&
            (pinSessionId != _lastOpenedSessionId || work.sessionOpenRevision != _lastHandledOpenRevision)) {
          _armInitialBottomPin(pinSessionId, work.sessionOpenRevision, entries.length);
          _wasSessionHydrating = controller?.isHydrating ?? false;
        } else if (pinSessionId != null && _pinBottomSessionId == pinSessionId && !_pinCancelledByUserScroll) {
          final isHydratingNow = controller?.isHydrating ?? false;
          final hydrationFinished = _wasSessionHydrating && !isHydratingNow;
          final hydrationGrew = isHydratingNow && entries.length > _hydratedEntriesAtPinStart;
          _wasSessionHydrating = isHydratingNow;
          if (hydrationFinished || hydrationGrew) {
            _hydratedEntriesAtPinStart = entries.length;
            _schedulePinToBottomPass(
              pinSessionId,
              generation: ++_pinBottomGeneration,
              remainingPasses: 10,
              settledFramesNeeded: 2,
            );
          }
        }
        if (activeSessionId != null &&
            pendingApprovals.isEmpty &&
            _minimizedApprovalSessions.contains(activeSessionId)) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            if (controller?.pendingApprovals.isEmpty ?? true) {
              _minimizedApprovalSessions.remove(activeSessionId);
            }
          });
        }
        final diffs = controller?.diffs ?? const <WorkDiffFile>[];
        final outbox = controller?.pendingOutbox ?? const <WorkOutboxItem>[];
        final sessionState = controller?.sessionState ?? session?.state ?? WorkSessionState.idle;
        final isRunning = controller?.isRunning ?? sessionState.isActive;
        final workspacePath = session?.workspacePath ?? activeNode?.defaultWorkspace ?? '';
        final isNoProject = _isNoProjectPath(workspacePath);
        final activeWs = isNoProject ? null : _findActiveWorkspace(work.activeWorkspaces, workspacePath);
        final workspaceLabel = _formatWorkspaceLabel(workspacePath, session?.workspaceName ?? '');
        final gitBranch = session?.gitBranch ?? '';
        final isGitWorkspace = !isNoProject && ((activeWs?.isGitRepo ?? false) || gitBranch.trim().isNotEmpty);
        final approvalPolicy = session?.approvalPolicy ?? activeNode?.defaultApprovalPolicy ?? WorkApprovalPolicy.ask;
        final executionTier = session?.executionTier ?? activeNode?.defaultExecutionTier ?? WorkExecutionTier.standard;
        final activeEngine = _resolveActiveEngine(activeNode, session);
        final rawReasoningEffort = controller != null
            ? WorkReasoningEffort.fromWire(controller.activeReasoningEffort)
            : (session?.reasoningEffort ?? activeNode?.defaultReasoningEffort ?? WorkReasoningEffort.high);
        final reasoningEffort = WorkReasoningEffort.displayEffortForEngine(
          rawReasoningEffort,
          executionTier,
          activeEngine.id,
        );
        final importedModels = _resolveCloudImportedModels(settings, work, activeNode);
        final activeModelRef = resolveEffectiveWorkModelRef(
          settings,
          controller: controller,
          session: session,
          node: activeNode,
          nodeSessions: activeNode == null ? const [] : work.sessionsForNode(activeNode.id),
          allowedProviderIds: importedModels.allowedProviderIds,
        );
        final activeModelSpec = resolveWorkModelReasoningSpec(
          settings: settings,
          modelRef: activeModelRef,
          syncStatus: activeNode == null ? null : work.syncStatusFor(activeNode.id),
          syncedProviderIds: importedModels.allowedProviderIds,
        );
        final activeAgentCount = controller?.activeAgentCount ?? session?.activeAgentCount ?? 0;
        final filesChanged = controller?.totalFilesChanged ?? session?.filesChanged ?? diffs.length;
        final additions = controller?.totalAdditions ?? session?.additions ?? 0;
        final deletions = controller?.totalDeletions ?? session?.deletions ?? 0;
        final currentSid = session?.id;
        final otherActivityIds = <String>{};
        for (final n in work.nodes) {
          for (final s in work.runningSessionsForNode(n.id)) {
            if (s.id != currentSid) otherActivityIds.add(s.id);
          }
          for (final s in work.unreadCompletedSessionsForNode(n.id)) {
            if (s.id != currentSid) otherActivityIds.add(s.id);
          }
        }
        final sidebarBadgeCount = otherActivityIds.length;

        final headerTitle = session == null
            ? ''
            : (session.isDefaultPlaceholderTitle
                  ? (session.isNoProject
                        ? t('新对话', 'New conversation')
                        : (workspaceLabel.trim().isNotEmpty ? workspaceLabel.trim() : t('新工作任务', 'New work task')))
                  : session.title);

        final header = WorkHeader(
          title: headerTitle,
          nodeName: activeNode?.name ?? '',
          engineLabel: activeEngine.shortName,
          workspaceLabel: workspaceLabel,
          gitBranch: isGitWorkspace ? gitBranch : '',
          connectionState: connState,
          hasSession: session != null,
          inInspector: !hasPermanentInspector && _inspectorOpen,
          diffCount: filesChanged > 0 ? filesChanged : diffs.length,
          isRunning: isRunning,
          executionTier: executionTier,
          activeAgentCount: activeAgentCount,
          sidebarBadgeCount: sidebarBadgeCount,
          onExport: session == null ? null : () => unawaited(_exportTranscriptMarkdown(work, controller)),
          onFork: session == null ? null : () => unawaited(_forkCurrentSession(work, controller)),
          onDrawer: isTablet
              ? null
              : () {
                  _dismissFocus();
                  _scaffoldKey.currentState?.openDrawer();
                },
          onToggleSidebar: isTablet
              ? () {
                  final willOpen = !_sidebarOpen;
                  setState(() => _sidebarOpen = willOpen);
                  if (willOpen) {
                    unawaited(work.refreshAllConnectedSessions());
                  }
                }
              : null,
          sidebarOpen: _sidebarOpen,
          onToggleInspector: isWideDesktop
              ? () => setState(() => _desktopInspectorVisible = !_desktopInspectorVisible)
              : null,
          inspectorVisible: _desktopInspectorVisible,
          onCloseInspector: () => setState(() => _inspectorOpen = false),
          onRename: controller == null
              ? null
              : () async {
                  final next = await promptText(
                    context,
                    t('重命名工作任务', 'Rename work task'),
                    initial: controller.session.isDefaultPlaceholderTitle ? '' : controller.session.title,
                  );
                  final trimmed = next?.trim() ?? '';
                  if (trimmed.isNotEmpty && mounted) {
                    try {
                      await controller.rename(trimmed);
                    } catch (e) {
                      if (context.mounted) toast(context, '$e', error: true);
                    }
                  }
                },
          onContextTap: () => unawaited(_showContextSheet(work, controller)),
          onPickNode: (rect) {
            _dismissFocus();
            if (work.nodes.isEmpty) {
              unawaited(Navigator.of(context).pushNamed('/work/pair'));
            } else {
              unawaited(showWorkNodeSwitcherPopover(context, anchorRect: rect, work: work));
            }
          },
          onNewSession: () async {
            _dismissFocus();
            try {
              await work.createOrReuseEmptySession(nodeId: activeNode?.id);
            } catch (e) {
              if (context.mounted) toast(context, '$e', error: true);
            }
          },
          onMenu: (action) => unawaited(_handleHeaderMenu(work, controller, action, hasPermanentInspector)),
        );

        final timelinePane = RepaintBoundary(
          child: _buildTimelineColumn(
            context: context,
            work: work,
            controller: controller,
            activeNode: activeNode!,
            connState: connState,
            isOnline: isOnline,
            entries: entries,
            planSteps: planSteps,
            pendingApprovals: pendingApprovals,
            outbox: outbox,
            diffs: diffs,
            activeWs: activeWs,
            workspacePath: workspacePath,
            isNoProject: isNoProject,
            isGitWorkspace: isGitWorkspace,
            gitBranch: gitBranch,
            sessionState: sessionState,
            isRunning: isRunning,
            approvalPolicy: approvalPolicy,
            reasoningEffort: reasoningEffort,
            executionTier: executionTier,
            activeAgentCount: activeAgentCount,
            filesChanged: filesChanged,
            additions: additions,
            deletions: deletions,
            hasPermanentInspector: showDockedInspector,
            sendOnEnter: settings.display.sendOnEnter,
            engineLabel: activeEngine.shortName,
            engineId: activeEngine.id,
            modelId: activeModelSpec.modelId,
            modelDisplayName: activeModelSpec.displayName,
            configuredModelLevels: activeModelSpec.reasoningLevels,
          ),
        );

        final inspectorPane = RepaintBoundary(
          child: _buildInspectorPane(
            context: context,
            work: work,
            controller: controller,
            node: activeNode,
            workspaceId: isNoProject ? '_none' : workspacePath,
            isGitWorkspace: isGitWorkspace,
            diffs: diffs,
            terminalOutput: controller?.terminalOutput ?? '',
            isRunning: isRunning,
            isOnline: isOnline,
            topPadding: MediaQuery.paddingOf(context).top + kToolbarHeight + 8,
          ),
        );

        Widget stageBody;
        if (isTablet) {
          stageBody = Row(
            children: [
              Expanded(flex: 58, child: timelinePane),
              if (showDockedInspector) ...[
                VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
                Expanded(flex: 42, child: inspectorPane),
              ],
            ],
          );
        } else if (isLandscapeSplit) {
          stageBody = Row(
            children: [
              Expanded(flex: 55, child: timelinePane),
              VerticalDivider(width: 1, color: Theme.of(context).colorScheme.outlineVariant),
              Expanded(flex: 45, child: inspectorPane),
            ],
          );
        } else {
          stageBody = MapSwipe(
            key: ValueKey('work-swipe-${session?.id ?? activeNode.id}'),
            open: _inspectorOpen,
            onChanged: (open) {
              _dismissFocus();
              setState(() => _inspectorOpen = open);
            },
            chat: timelinePane,
            map: inspectorPane,
          );
        }

        final scaffold = Scaffold(
          key: _scaffoldKey,
          backgroundColor: Colors.transparent,
          extendBodyBehindAppBar: true,
          drawer: isTablet ? null : const ChatDrawer(),
          onDrawerChanged: (isOpened) {
            _dismissFocus();
            if (isOpened) {
              unawaited(work.refreshAllConnectedSessions());
            }
          },
          drawerEnableOpenDragGesture: !_inspectorOpen,
          appBar: header,
          body: stageBody,
        );

        final page = PopScope(
          canPop: !_inspectorOpen,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && _inspectorOpen) setState(() => _inspectorOpen = false);
          },
          child: AmbientBackground(child: scaffold),
        );

        if (!isTablet) return page;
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

  Widget _buildTimelineColumn({
    required BuildContext context,
    required WorkAppState work,
    required WorkSessionController? controller,
    required WorkNode activeNode,
    required WorkConnectionState connState,
    required bool isOnline,
    required List<WorkTimelineEntry> entries,
    required List<WorkPlanStep> planSteps,
    required List<WorkApprovalRequest> pendingApprovals,
    required List<WorkOutboxItem> outbox,
    required List<WorkDiffFile> diffs,
    required WorkWorkspaceInfo? activeWs,
    required String workspacePath,
    required bool isNoProject,
    required bool isGitWorkspace,
    required String gitBranch,
    required WorkSessionState sessionState,
    required bool isRunning,
    required WorkApprovalPolicy approvalPolicy,
    required WorkReasoningEffort reasoningEffort,
    required WorkExecutionTier executionTier,
    required int activeAgentCount,
    required int filesChanged,
    required int additions,
    required int deletions,
    required bool hasPermanentInspector,
    required bool sendOnEnter,
    required String engineLabel,
    required String engineId,
    required String modelId,
    required String modelDisplayName,
    required List<String>? configuredModelLevels,
  }) {
    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight + 8;
    final showHydrating = controller != null && controller.isHydrating && entries.isEmpty;
    final updateProgress = work.updateProgressFor(activeNode.id);
    final showLiveUpdate = updateProgress != null && updateProgress.stage != 'idle';
    final assessment = work.versionStatusFor(activeNode.id);
    final noticeKey = '${assessment.kind.name}:${assessment.serverVersion}:${assessment.cloudVersion}';
    final showVersionBanner =
        !showLiveUpdate && assessment.hasMismatch && !work.isVersionNoticeDismissed(activeNode.id, noticeKey);
    final effectiveWid = isNoProject ? '_none' : workspacePath;
    final workspaceKey = activeWs != null && activeWs.id.isNotEmpty ? activeWs.id : workspacePath;
    final branchCacheKey = '${activeNode.id}|$workspaceKey';
    final hasKnownZeroBranches =
        activeWs?.hasBranches == false || (activeWs?.branchCount != null && activeWs!.branchCount == 0);
    final cacheMatches = _branchesCacheKey == branchCacheKey;
    final resolvedBranches = cacheMatches ? _cachedBranches : const <WorkGitBranch>[];
    final confirmedNoBranches = hasKnownZeroBranches || (cacheMatches && _branchesLoaded && resolvedBranches.isEmpty);
    final detectedCurrent = resolvedBranches.where((b) => b.current).firstOrNull?.name.trim() ?? '';
    final fallbackBranch = gitBranch.trim().isNotEmpty ? gitBranch.trim() : (activeWs?.gitBranch.trim() ?? '');
    final currentBranchName = detectedCurrent.isNotEmpty
        ? detectedCurrent
        : (fallbackBranch.isNotEmpty
              ? fallbackBranch
              : (resolvedBranches.isNotEmpty ? resolvedBranches.first.name.trim() : ''));
    final showBranchSelector = !isNoProject && isGitWorkspace && !confirmedNoBranches && currentBranchName.isNotEmpty;
    final composerBranches = resolvedBranches.isNotEmpty
        ? resolvedBranches
        : (showBranchSelector
              ? <WorkGitBranch>[WorkGitBranch(name: currentBranchName, current: true)]
              : const <WorkGitBranch>[]);
    if (!isNoProject &&
        isGitWorkspace &&
        isOnline &&
        !hasKnownZeroBranches &&
        _scheduledBranchesKey != branchCacheKey &&
        (!cacheMatches || (!_branchesLoaded && _loadingBranchesKey != branchCacheKey))) {
      _scheduledBranchesKey = branchCacheKey;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scheduledBranchesKey == branchCacheKey) {
          _scheduledBranchesKey = '';
        }
        if (mounted) {
          unawaited(_loadWorkspaceBranches(work, activeNode.id, workspaceKey));
        }
      });
    }
    final activeSession = controller?.session ?? work.activeSession;
    final selectedWorkspaceLabel = isNoProject
        ? t('无项目', 'No Project')
        : _formatWorkspaceLabel(workspacePath, activeWs?.name ?? activeSession?.workspaceName ?? '');
    final blocks = _getMemoizedTimelineBlocks(
      entries,
      controller?.agents ?? const <WorkAgentInfo>[],
      currentSessionId: controller?.session.id,
      isSessionRunning: isRunning,
    );

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: _dismissFocus,
      child: Column(
        children: [
          SizedBox(height: topInset),
          MewReadableColumn(
            maxWidth: kReadableWorkMaxWidth,
            child: _WorkTelemetryBar(
              approvalPolicy: approvalPolicy,
              executionTier: executionTier,
              activeAgentCount: activeAgentCount,
              isRunning: isRunning,
              skillCount: work.activeSkills.length,
              filesChanged: filesChanged,
              additions: additions,
              deletions: deletions,
              gitBranch: gitBranch,
              showGitPill: isGitWorkspace,
              showFilesPill: !hasPermanentInspector,
              onPolicyChanged: (policy) =>
                  unawaited(_handleApprovalPolicyChanged(work, controller, activeNode, policy, silentIfIdle: true)),
              onOpenAgents: () => unawaited(showAgentsInspectorSheet(context, work: work, controller: controller)),
              onOpenSkills: () => unawaited(_openSkillsManager(work, workspacePath)),
              onOpenDiff: () => unawaited(
                _openDiffReviewer(work, controller, diffs, null, hasPermanentInspector, isGitWorkspace: isGitWorkspace),
              ),
              onOpenFiles: hasPermanentInspector
                  ? null
                  : () {
                      _dismissFocus();
                      final isWideDesktop = MediaQuery.sizeOf(context).width >= kDesktopInspectorBreakpoint;
                      setState(() {
                        _inspectorTab = 1;
                        if (isWideDesktop) {
                          _desktopInspectorVisible = true;
                        } else {
                          _inspectorOpen = true;
                        }
                      });
                    },
              onOpenGit: () {
                _dismissFocus();
                unawaited(showGitWorkflowSheet(context, work, workspacePath));
              },
            ),
          ),
          if (showLiveUpdate)
            MewReadableColumn(
              maxWidth: kReadableWorkMaxWidth,
              child: _LiveUpdateBanner(
                progress: updateProgress,
                onDismiss: () => work.dismissUpdateProgress(activeNode.id),
              ),
            )
          else if (showVersionBanner)
            MewReadableColumn(
              maxWidth: kReadableWorkMaxWidth,
              child: _VersionMismatchBanner(
                assessment: assessment,
                onUpgrade: () => unawaited(_triggerUpgradeFromBanner(work, activeNode.id)),
                onOpenSettings: () => unawaited(
                  Navigator.of(context)
                      .push(MaterialPageRoute<void>(builder: (_) => WorkNodeDetailPage(nodeId: activeNode.id))),
                ),
                onDownloadClient: () => unawaited(_openLatestReleasePage()),
                onDismiss: () => work.dismissVersionNotice(activeNode.id, noticeKey),
              ),
            ),
          if (!isOnline || connState == WorkConnectionState.degradedSse)
            MewReadableColumn(
              maxWidth: kReadableWorkMaxWidth,
              child: _ConnectionBanner(
                state: connState,
                error: work.connectionErrorFor(activeNode.id),
                onReconnect: () => unawaited(work.connectNode(activeNode.id)),
              ),
            ),
          Expanded(
            child: () {
              final showFloatingStatusPill = sessionState.isActive || sessionState == WorkSessionState.error;
              final timelineContent = showHydrating
                  ? _HydratingHistoryCard(nodeName: activeNode.name)
                  : blocks.isEmpty && !isRunning
                  ? MewReadableColumn(
                      maxWidth: kReadableWorkMaxWidth,
                      alignment: Alignment.center,
                      child: _WorkEmptySessionStage(
                        node: activeNode,
                        workspacePath: isNoProject ? '' : workspacePath,
                        engineLabel: engineLabel,
                        engineId: engineId,
                        onPickStarter: (prompt) => _composerKey.currentState?.setText(prompt),
                      ),
                    )
                  : NotificationListener<ScrollNotification>(
                      onNotification: (notification) {
                        final scrollingUp =
                            (notification is UserScrollNotification &&
                                notification.direction == ScrollDirection.forward) ||
                            (notification is ScrollUpdateNotification &&
                                notification.dragDetails != null &&
                                (notification.scrollDelta ?? 0) < -1.0);
                        if (scrollingUp) {
                          _pinCancelledByUserScroll = true;
                          _followBottom = false;
                        } else if (notification.metrics.extentAfter <= 48 &&
                            !(notification is ScrollUpdateNotification &&
                                notification.dragDetails != null &&
                                (notification.scrollDelta ?? 0) < 0)) {
                          _followBottom = true;
                        }
                        return false;
                      },
                      child: CustomScrollView(
                        key: ValueKey('work-timeline-${controller?.session.id ?? 'none'}'),
                        controller: _timelineScroll,
                        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                        slivers: [
                          SliverPadding(padding: EdgeInsets.only(top: showFloatingStatusPill ? 44 : 6)),
                          ..._buildTimelineSlivers(
                            context: context,
                            work: work,
                            controller: controller,
                            activeNode: activeNode,
                            effectiveWid: effectiveWid,
                            isGitWorkspace: isGitWorkspace,
                            blocks: blocks,
                            hasPermanentInspector: hasPermanentInspector,
                          ),
                          if (isRunning)
                            SliverToBoxAdapter(
                              child: _wrapReadableSliverChild(
                                WorkLiveStatusIndicator(
                                  key: const ValueKey('work-live-status-indicator'),
                                  sessionState: sessionState,
                                  entries: entries,
                                  agents: controller?.agents ?? const <WorkAgentInfo>[],
                                  startedAt: controller?.activeTurnStartedAt,
                                ),
                              ),
                            ),
                          const SliverPadding(padding: EdgeInsets.only(bottom: 14)),
                        ],
                      ),
                    );
              return Stack(
                fit: StackFit.expand,
                children: [
                  timelineContent,
                  if (showFloatingStatusPill)
                    Positioned(
                      top: 6,
                      left: 12,
                      right: 12,
                      child: Align(
                        alignment: Alignment.topCenter,
                        heightFactor: 1.0,
                        child: MissionPlanPill(
                          steps: planSteps,
                          sessionState: sessionState,
                          startedAt: controller?.activeTurnStartedAt,
                          onStop: isRunning && controller != null
                              ? () => unawaited(_showKillSwitchSheet(work, controller))
                              : null,
                        ),
                      ),
                    ),
                ],
              );
            }(),
          ),
          if (pendingApprovals.isNotEmpty && controller != null)
            MewReadableColumn(
              maxWidth: kReadableWorkMaxWidth,
              child: ApprovalDock(
                approvals: pendingApprovals,
                onRespond: controller.respondApproval,
                errorLookup: () => controller.lastError,
                infoNoticeLookup: controller.consumeStaleApprovalNotice,
                minimized: _minimizedApprovalSessions.contains(controller.session.id),
                onMinimizedChanged: (next) {
                  setState(() {
                    if (next) {
                      _minimizedApprovalSessions.add(controller.session.id);
                    } else {
                      _minimizedApprovalSessions.remove(controller.session.id);
                    }
                  });
                },
              ),
            ),
          MewReadableColumn(
            maxWidth: kReadableWorkMaxWidth,
            child: WorkComposer(
              key: _composerKey,
              isRunning: isRunning,
              isOnline: isOnline,
              approvalPolicy: approvalPolicy,
              reasoningEffort: reasoningEffort,
              executionTier: executionTier,
              engineLabel: engineLabel,
              engineId: engineId,
              modelLabel: _resolveModelDisplay(context, work, controller, activeNode),
              modelId: modelId,
              modelDisplayName: modelDisplayName,
              configuredModelLevels: configuredModelLevels,
              pendingOutbox: outbox,
              cloudQueue: controller?.cloudQueue ?? const [],
              onSteerQueued: controller == null ? null : (queueId) => _steerQueuedMessage(controller, queueId),
              onEditQueued: controller == null ? null : (item) => _editQueuedMessage(controller, item),
              onDeleteQueued: controller == null ? null : (queueId) => _deleteQueuedMessage(controller, queueId),
              sendOnEnter: sendOnEnter,
              onSend: (text) => _sendPrompt(work, text),
              onKillSwitch: () => unawaited(_showKillSwitchSheet(work, controller)),
              onReasoningAndTierChanged: (effort, tier) =>
                  unawaited(_updateReasoningAndTier(work, controller, activeNode, effort, tier)),
              onPickModel: () => unawaited(_pickModel(work, controller)),
              onFlushOutbox: controller == null ? null : () => unawaited(controller.flushOutbox()),
              onCancelOutbox: controller == null ? null : (id) => unawaited(controller.cancelQueuedCommand(id)),
              pendingAttachments: _pendingAttachments,
              onPickAttachment: isOnline ? () => unawaited(_pickComposerAttachment(work)) : null,
              onRemoveAttachment: _removePendingAttachment,
              workspaceFiles: _workspaceFilesCacheKey == '${activeNode.id}|${isNoProject ? '_none' : workspacePath}'
                  ? _workspaceFiles
                  : const [],
              onRequestWorkspaceFiles: () =>
                  unawaited(_requestWorkspaceFiles(work, activeNode, isNoProject ? '_none' : workspacePath)),
              availableSkills: work.activeSkills,
              showWorkspaceBar: true,
              selectedWorkspaceId: isNoProject ? '_none' : workspaceKey,
              selectedWorkspaceLabel: selectedWorkspaceLabel,
              isNoProject: isNoProject,
              availableWorkspaces: work.activeWorkspaces,
              isWorkspacePinned: (ws) =>
                  work.isWorkspacePinned(activeNode.id, ws.id.isNotEmpty ? ws.id : ws.path, workspace: ws),
              onSelectWorkspace: (wsId) => _switchComposerWorkspace(work, activeNode, wsId),
              onCreateWorkspace: () => unawaited(showCreateProjectSheet(context, work)),
              showBranchSelector: showBranchSelector,
              selectedBranch: currentBranchName,
              availableBranches: composerBranches,
              branchSwitching: _branchSwitching,
              onSelectBranch: (branch) => _switchComposerBranch(work, activeNode, workspaceKey, branch),
              onCreateBranch: () => unawaited(_promptCreateComposerBranch(work, activeNode, workspaceKey)),
            ),
          ),
        ],
      ),
    );
  }

  List<_TimelineBlock> _getMemoizedTimelineBlocks(
    List<WorkTimelineEntry> entries,
    List<WorkAgentInfo> agents, {
    String? currentSessionId,
    required bool isSessionRunning,
  }) {
    final lastEntry = entries.isEmpty ? null : entries.last;
    final agentsMatch = _agentsSnapshotMatches(agents, _cachedAgentsSnapshot);
    if (identical(entries, _cachedRawEntries) &&
        entries.length == _cachedRawEntriesLength &&
        identical(lastEntry, _cachedLastEntry) &&
        _cachedTimelineSessionId == currentSessionId &&
        _cachedIsSessionRunning == isSessionRunning &&
        agentsMatch) {
      return _cachedBlocks;
    }
    final nextBlocks = _groupTimelineEntries(
      entries,
      agents,
      currentSessionId: currentSessionId,
      isSessionRunning: isSessionRunning,
    );
    _cachedRawEntries = entries;
    _cachedRawEntriesLength = entries.length;
    _cachedLastEntry = lastEntry;
    _cachedAgentsSnapshot = List<WorkAgentInfo>.unmodifiable(agents);
    _cachedTimelineSessionId = currentSessionId;
    _cachedIsSessionRunning = isSessionRunning;
    _cachedBlocks = nextBlocks;
    return nextBlocks;
  }

  bool _agentsSnapshotMatches(List<WorkAgentInfo> a, List<WorkAgentInfo> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final left = a[i];
      final right = b[i];
      if (!identical(left, right) &&
          (left.agentId != right.agentId || left.status != right.status || left.updatedAtMs != right.updatedAtMs)) {
        return false;
      }
    }
    return true;
  }

  bool _isStickyExpandedBlock(_TimelineBlock block) {
    if (!_expandedBlockIds.contains(block.id)) return false;
    return switch (block) {
      _AgentGroupTimelineBlock() => true,
      _ActivityGroupTimelineBlock() => true,
      _DiffSummaryTimelineBlock() => false,
      _EntryTimelineBlock(:final entry) => switch (entry) {
        ToolCallEntry() => true,
        ExplorationGroupEntry() => true,
        ReasoningEntry(:final text, :final completed) => text.trim().isNotEmpty || !completed,
        _ => false,
      },
    };
  }

  List<Widget> _buildTimelineSlivers({
    required BuildContext context,
    required WorkAppState work,
    required WorkSessionController? controller,
    required WorkNode activeNode,
    required String effectiveWid,
    required bool isGitWorkspace,
    required List<_TimelineBlock> blocks,
    required bool hasPermanentInspector,
  }) {
    final slivers = <Widget>[];
    var runStart = 0;

    void flushNonStickyRun(int endExclusive) {
      if (endExclusive <= runStart) return;
      final run = blocks.sublist(runStart, endExclusive);
      slivers.add(
        SliverList.builder(
          itemCount: run.length,
          itemBuilder: (ctx, idx) {
            final block = run[idx];
            return RepaintBoundary(
              key: ValueKey('timeline-block-${block.id}'),
              child: _wrapReadableSliverChild(
                _buildNonStickyTimelineBlock(
                  context: ctx,
                  work: work,
                  controller: controller,
                  activeNode: activeNode,
                  effectiveWid: effectiveWid,
                  isGitWorkspace: isGitWorkspace,
                  block: block,
                  hasPermanentInspector: hasPermanentInspector,
                ),
              ),
            );
          },
        ),
      );
    }

    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      if (_isStickyExpandedBlock(block)) {
        flushNonStickyRun(i);
        slivers.add(
          _buildStickyExpandedBlockSliver(
            context: context,
            work: work,
            controller: controller,
            activeNode: activeNode,
            effectiveWid: effectiveWid,
            isGitWorkspace: isGitWorkspace,
            block: block,
            hasPermanentInspector: hasPermanentInspector,
          ),
        );
        runStart = i + 1;
      }
    }
    flushNonStickyRun(blocks.length);
    return slivers;
  }

  Widget _wrapReadableSliverChild(Widget child) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 14),
    child: MewReadableColumn(maxWidth: kReadableWorkMaxWidth, child: child),
  );

  Widget _buildNonStickyTimelineBlock({
    required BuildContext context,
    required WorkAppState work,
    required WorkSessionController? controller,
    required WorkNode activeNode,
    required String effectiveWid,
    required bool isGitWorkspace,
    required _TimelineBlock block,
    required bool hasPermanentInspector,
  }) => switch (block) {
    _AgentGroupTimelineBlock(:final groupId, :final agents) => WorkAgentGroupCard(
      agents: agents,
      groupId: groupId,
      expanded: false,
      onToggleExpanded: () => _toggleExpandedBlock(block.id),
      onOpenAgent: (agent) => _openSubagentChat(work, controller, agent),
    ),
    _ActivityGroupTimelineBlock(:final groupId, :final entries) => WorkActivityGroupCard(
      entries: entries,
      groupId: groupId,
      expanded: false,
      onToggleExpanded: () => _toggleExpandedBlock(block.id),
      onDownloadFile: (path) => _downloadRemoteFile(context, work, activeNode.id, effectiveWid, path),
    ),
    _DiffSummaryTimelineBlock(:final entry, :final isRunning, :final editCount, :final changeCount) =>
      WorkDiffSummaryCard(
        entry: entry,
        isRunning: isRunning,
        editCount: editCount,
        changeCount: changeCount,
        onReviewDiff: (files, path) => unawaited(
          _openDiffReviewer(work, controller, files, path, hasPermanentInspector, isGitWorkspace: isGitWorkspace),
        ),
        onRollbackCheckpoint: (cpId) => unawaited(_rollbackCheckpoint(work, controller, cpId)),
        onDownloadFile: (path) => _downloadRemoteFile(context, work, activeNode.id, effectiveWid, path),
      ),
    _EntryTimelineBlock(:final entry) => switch (entry) {
      ToolCallEntry(:final call) => WorkShellCard(
        call: call,
        expanded: false,
        onToggleExpanded: () => _toggleExpandedBlock(block.id),
      ),
      ExplorationGroupEntry(:final group) => ExplorationGroupCard(
        group: group,
        expanded: false,
        onToggleExpanded: () => _toggleExpandedBlock(block.id),
      ),
      ReasoningEntry() when entry.text.trim().isEmpty && entry.completed => const SizedBox.shrink(),
      ReasoningEntry() => WorkReasoningTile(
        entry: entry,
        expanded: false,
        onToggleExpanded: () => _toggleExpandedBlock(block.id),
      ),
      _ => _buildTimelineEntry(
        context,
        work,
        controller,
        activeNode,
        effectiveWid,
        isGitWorkspace,
        entry,
        hasPermanentInspector,
      ),
    },
  };

  Widget _buildStickyExpandedBlockSliver({
    required BuildContext context,
    required WorkAppState work,
    required WorkSessionController? controller,
    required WorkNode activeNode,
    required String effectiveWid,
    required bool isGitWorkspace,
    required _TimelineBlock block,
    required bool hasPermanentInspector,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    Widget buildSticky({
      required String summary,
      required IconData icon,
      required bool isRunning,
      required bool isError,
      int errorCount = 0,
      required Color accentColor,
      required Color surfaceColor,
      required Color borderColor,
      required Widget expandedBody,
    }) => SliverMainAxisGroup(
      slivers: [
        SliverPersistentHeader(
          pinned: true,
          delegate: _StickyCollapsibleHeaderDelegate(
            blockId: block.id,
            summary: summary,
            icon: icon,
            isRunning: isRunning,
            isError: isError,
            errorCount: errorCount,
            accentColor: accentColor,
            surfaceColor: surfaceColor,
            glassColor: mew.glassSurface.withValues(alpha: dark ? 0.90 : 0.94),
            borderColor: borderColor,
            primaryColor: scheme.primary,
            onSurfaceColor: scheme.onSurface,
            isDark: dark,
            onCollapse: () => _toggleExpandedBlock(block.id),
          ),
        ),
        SliverToBoxAdapter(
          child: RepaintBoundary(
            child: _wrapReadableSliverChild(SizedBox(width: double.infinity, child: expandedBody)),
          ),
        ),
      ],
    );

    switch (block) {
      case _AgentGroupTimelineBlock(:final groupId, :final agents):
        final anyRunning = agents.any((a) => a.isActive);
        final failedCount = agents.where((a) {
          final st = a.status.trim().toLowerCase();
          return st == 'failed' || st == 'error';
        }).length;
        return buildSticky(
          summary: workAgentGroupSummary(agents),
          icon: Icons.hub_outlined,
          isRunning: anyRunning,
          isError: false,
          errorCount: failedCount,
          accentColor: anyRunning ? scheme.primary : scheme.onSurfaceVariant,
          surfaceColor: anyRunning
              ? scheme.primary.withValues(alpha: dark ? 0.11 : 0.06)
              : mew.cardSurface.withValues(alpha: dark ? 0.78 : 0.88),
          borderColor: anyRunning
              ? scheme.primary.withValues(alpha: dark ? 0.34 : 0.24)
              : mew.cardBorder.withValues(alpha: dark ? 0.82 : 0.90),
          expandedBody: WorkAgentGroupCard(
            agents: agents,
            groupId: groupId,
            expanded: true,
            hideHeader: true,
            onToggleExpanded: () => _toggleExpandedBlock(block.id),
            onOpenAgent: (agent) => _openSubagentChat(work, controller, agent),
          ),
        );
      case _ActivityGroupTimelineBlock(:final groupId, :final entries):
        final anyRunning = entries.any(workActivityEntryIsRunning);
        final errorCount = workActivityErrorCount(entries);
        return buildSticky(
          summary: workActivityGroupSummary(entries),
          icon: Icons.handyman_outlined,
          isRunning: anyRunning,
          isError: false,
          errorCount: errorCount,
          accentColor: anyRunning ? scheme.primary : scheme.onSurfaceVariant,
          surfaceColor: anyRunning
              ? scheme.primary.withValues(alpha: dark ? 0.11 : 0.06)
              : mew.cardSurface.withValues(alpha: dark ? 0.78 : 0.88),
          borderColor: anyRunning
              ? scheme.primary.withValues(alpha: dark ? 0.34 : 0.24)
              : mew.cardBorder.withValues(alpha: dark ? 0.82 : 0.90),
          expandedBody: WorkActivityGroupCard(
            entries: entries,
            groupId: groupId,
            expanded: true,
            hideHeader: true,
            onToggleExpanded: () => _toggleExpandedBlock(block.id),
            onDownloadFile: (path) => _downloadRemoteFile(context, work, activeNode.id, effectiveWid, path),
          ),
        );
      case _DiffSummaryTimelineBlock(:final entry, :final isRunning, :final editCount, :final changeCount):
        return SliverToBoxAdapter(
          child: RepaintBoundary(
            child: _wrapReadableSliverChild(
              WorkDiffSummaryCard(
                entry: entry,
                isRunning: isRunning,
                editCount: editCount,
                changeCount: changeCount,
                onReviewDiff: (files, path) => unawaited(
                  _openDiffReviewer(
                    work,
                    controller,
                    files,
                    path,
                    hasPermanentInspector,
                    isGitWorkspace: isGitWorkspace,
                  ),
                ),
                onRollbackCheckpoint: (cpId) => unawaited(_rollbackCheckpoint(work, controller, cpId)),
                onDownloadFile: (path) => _downloadRemoteFile(context, work, activeNode.id, effectiveWid, path),
              ),
            ),
          ),
        );
      case _EntryTimelineBlock(:final entry):
        switch (entry) {
          case ToolCallEntry():
            final call = entry.call;
            return buildSticky(
              summary: workShellSummary(call),
              icon: workToolKindIcon(call.kind),
              isRunning: call.isRunning,
              isError: call.isError,
              accentColor: call.isError ? scheme.error : (call.isRunning ? scheme.primary : scheme.onSurfaceVariant),
              surfaceColor: call.isError
                  ? scheme.error.withValues(alpha: dark ? 0.12 : 0.065)
                  : (call.isRunning
                        ? scheme.primary.withValues(alpha: dark ? 0.11 : 0.06)
                        : mew.codeSurface.withValues(alpha: dark ? 0.82 : 0.92)),
              borderColor: call.isError ? scheme.error.withValues(alpha: 0.36) : mew.cardBorder.withValues(alpha: 0.85),
              expandedBody: WorkShellCard(
                call: call,
                expanded: true,
                hideHeader: true,
                onToggleExpanded: () => _toggleExpandedBlock(block.id),
              ),
            );
          case ExplorationGroupEntry():
            final group = entry.group;
            return buildSticky(
              summary: workExplorationSummary(group),
              icon: Icons.travel_explore_rounded,
              isRunning: group.isRunning,
              isError: false,
              accentColor: scheme.primary,
              surfaceColor: group.isRunning
                  ? scheme.primary.withValues(alpha: dark ? 0.11 : 0.065)
                  : mew.cardSurface.withValues(alpha: dark ? 0.72 : 0.84),
              borderColor: mew.cardBorder.withValues(alpha: dark ? 0.80 : 0.88),
              expandedBody: ExplorationGroupCard(
                group: group,
                expanded: true,
                hideHeader: true,
                onToggleExpanded: () => _toggleExpandedBlock(block.id),
              ),
            );
          case ReasoningEntry():
            final thinking = !entry.completed;
            return buildSticky(
              summary: workReasoningSummary(entry),
              icon: Icons.psychology_alt_rounded,
              isRunning: thinking,
              isError: false,
              accentColor: scheme.primary,
              surfaceColor: scheme.primary.withValues(alpha: thinking ? (dark ? 0.11 : 0.065) : (dark ? 0.08 : 0.045)),
              borderColor: mew.cardBorder.withValues(alpha: dark ? 0.78 : 0.85),
              expandedBody: WorkReasoningTile(
                entry: entry,
                expanded: true,
                hideHeader: true,
                onToggleExpanded: () => _toggleExpandedBlock(block.id),
              ),
            );
          default:
            return SliverToBoxAdapter(
              child: RepaintBoundary(
                child: _wrapReadableSliverChild(
                  _buildTimelineEntry(
                    context,
                    work,
                    controller,
                    activeNode,
                    effectiveWid,
                    isGitWorkspace,
                    entry,
                    hasPermanentInspector,
                  ),
                ),
              ),
            );
        }
    }
  }

  Widget _buildTimelineEntry(
    BuildContext context,
    WorkAppState work,
    WorkSessionController? controller,
    WorkNode activeNode,
    String effectiveWid,
    bool isGitWorkspace,
    WorkTimelineEntry entry,
    bool hasPermanentInspector,
  ) => switch (entry) {
    UserPromptEntry() => WorkUserPromptBubble(
      entry: entry,
      onCancelQueued: entry.queuedOffline && entry.clientMsgId != null && controller != null
          ? () => unawaited(controller.cancelQueuedCommand(entry.clientMsgId!))
          : null,
    ),
    ReasoningEntry() => WorkReasoningTile(entry: entry),
    AssistantMessageEntry() => WorkAssistantMessageCard(
      entry: entry,
      nodeName: activeNode.name,
      engineId: _resolveActiveEngine(activeNode, controller?.session).id,
      onDownloadFile: (path) => _downloadRemoteFile(context, work, activeNode.id, effectiveWid, path),
    ),
    ExplorationGroupEntry() => ExplorationGroupCard(group: entry.group),
    ToolCallEntry() => WorkShellCard(call: entry.call),
    ApprovalEntry() => ApprovalInlineCard(
      request: entry.request,
      onOpenL3: controller == null
          ? null
          : () => unawaited(
              showL3ApprovalSheet(
                context,
                request: entry.request,
                onRespond: controller.respondApproval,
                errorLookup: () => controller.lastError,
              ),
            ),
    ),
    DiffSummaryEntry() => WorkDiffSummaryCard(
      entry: entry,
      onReviewDiff: (files, path) => unawaited(
        _openDiffReviewer(work, controller, files, path, hasPermanentInspector, isGitWorkspace: isGitWorkspace),
      ),
      onRollbackCheckpoint: (cpId) => unawaited(_rollbackCheckpoint(work, controller, cpId)),
      onDownloadFile: (path) => _downloadRemoteFile(context, work, activeNode.id, effectiveWid, path),
    ),
    ArtifactEntry() => WorkArtifactCard(
      artifact: entry.artifact,
      onDownload: (artifact) => _downloadArtifact(context, work, activeNode.id, effectiveWid, artifact),
    ),
    PreviewPortEntry() => WorkPreviewPortCard(preview: entry.preview),
    SystemNoticeEntry() => WorkSystemNoticeCard(entry: entry),
    AgentActivityEntry() => WorkAgentActivityCard(
      entry: entry,
      onTap: () => _openSubagentChat(work, controller, entry.agent),
    ),
  };

  Widget _buildInspectorPane({
    required BuildContext context,
    required WorkAppState work,
    required WorkSessionController? controller,
    required WorkNode node,
    required String workspaceId,
    required bool isGitWorkspace,
    required List<WorkDiffFile> diffs,
    required String terminalOutput,
    required bool isRunning,
    required bool isOnline,
    required double topPadding,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final transport = work.transportForNode(node.id);

    return ColoredBox(
      color: scheme.surface.withValues(alpha: 0.96),
      child: Column(
        key: const ValueKey('work-inspector-pane'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(height: topPadding),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
            child: SegmentedButton<int>(
              key: const ValueKey('work-inspector-tabs'),
              showSelectedIcon: false,
              style: ButtonStyle(visualDensity: VisualDensity.compact, tapTargetSize: MaterialTapTargetSize.shrinkWrap),
              segments: [
                ButtonSegment(
                  value: 0,
                  icon: const Icon(Icons.difference_outlined, size: 15),
                  label: Text(
                    diffs.isEmpty ? 'Diff' : 'Diff (${diffs.length})',
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                ButtonSegment(
                  value: 1,
                  icon: const Icon(Icons.account_tree_outlined, size: 15),
                  label: Text(
                    t('文件', 'Files'),
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
                ButtonSegment(
                  value: 2,
                  icon: const Icon(Icons.terminal_rounded, size: 15),
                  label: Text(
                    t('终端', 'Terminal'),
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
              selected: {_inspectorTab},
              onSelectionChanged: (set) => setState(() => _inspectorTab = set.first),
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: switch (_inspectorTab) {
              0 => DiffReviewerView(
                files: diffs,
                initialPath: _selectedDiffPath,
                onRevertHunk: transport == null
                    ? null
                    : (path, hunkIndex) => transport.revertHunk(workspaceId, path: path, hunkIndex: hunkIndex),
                onRefresh: transport == null
                    ? null
                    : () async {
                        final latest = await transport.gitDiff(workspaceId);
                        if (controller != null) {
                          unawaited(controller.refreshDiffs());
                        }
                        return latest;
                      },
                onSendReviewFeedback: (prompt) => _sendReviewFeedback(work, prompt),
                onOpenGitWorkflow: !isGitWorkspace
                    ? null
                    : () => unawaited(showGitWorkflowSheet(context, work, workspaceId)),
                onDownloadFile: (path) => _downloadRemoteFile(context, work, node.id, workspaceId, path),
              ),
              1 => FileTreePane(
                workspaceId: workspaceId,
                transport: transport,
                onMentionFile: (path) {
                  _composerKey.currentState?.appendSnippet('@$path ');
                  if (_inspectorOpen) setState(() => _inspectorOpen = false);
                },
              ),
              _ => _buildTerminalPane(
                context,
                controller,
                terminalOutput,
                isOnline,
                mew,
                engine: _resolveActiveEngine(node, controller?.session),
              ),
            },
          ),
        ],
      ),
    );
  }

  Future<void> _submitTerminalShellCommand(WorkSessionController controller) async {
    final cmd = _terminalInputCtrl.text.trim();
    if (cmd.isEmpty) return;
    _terminalInputCtrl.clear();
    try {
      await controller.runShellCommand(cmd);
    } catch (e) {
      if (mounted) toast(context, '$e', error: true);
    }
  }

  Widget _buildTerminalPane(
    BuildContext context,
    WorkSessionController? controller,
    String terminalOutput,
    bool isOnline,
    MewThemeColors mew, {
    required WorkCodingEngine engine,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isCodex = _supportsBackgroundTerminals(engine);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  t('远端终端流', 'Remote Terminal Log'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (controller != null && isOnline && isCodex) ...[
                const SizedBox(width: 6),
                TextButton.icon(
                  key: const ValueKey('work-terminal-ps-btn'),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                  ),
                  onPressed: () => unawaited(
                    showWorkBackgroundTerminalsSheet(context, controller: controller, engineLabel: engine.shortName),
                  ),
                  icon: const Icon(Icons.developer_board_rounded, size: 15),
                  label: Text(t('后台终端', 'Processes'), style: const TextStyle(fontSize: 12)),
                ),
              ],
              if (terminalOutput.isNotEmpty)
                IconButton(
                  tooltip: t('复制终端输出', 'Copy terminal output'),
                  style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                  visualDensity: VisualDensity.compact,
                  iconSize: 17,
                  onPressed: () => unawaited(copyText(context, terminalOutput)),
                  icon: const Icon(Icons.copy_rounded),
                ),
            ],
          ),
        ),
        Expanded(
          child: Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: mew.codeSurface,
              borderRadius: MewRadius.rSm,
              border: Border.all(color: mew.cardBorder),
            ),
            child: terminalOutput.isEmpty
                ? Center(
                    child: Text(
                      t('暂无终端输出', 'No terminal output yet'),
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  )
                : SingleChildScrollView(
                    child: SelectableText(
                      terminalOutput,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontFamilyFallback: const ['Menlo', 'Courier'],
                        fontSize: 12,
                        height: 1.45,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
          ),
        ),
        if (controller != null && isOnline)
          Padding(
            padding: EdgeInsets.fromLTRB(12, 0, 12, 12 + MediaQuery.paddingOf(context).bottom),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('work-terminal-shell-input'),
                    controller: _terminalInputCtrl,
                    autofocus: false,
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => unawaited(_submitTerminalShellCommand(controller)),
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: t('输入远端 Shell 命令，回车直接运行…', 'Run shell command in workspace…'),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                      border: OutlineInputBorder(borderRadius: MewRadius.rPill),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonal(
                  key: const ValueKey('work-terminal-shell-run'),
                  onPressed: () => unawaited(_submitTerminalShellCommand(controller)),
                  child: Text(t('运行', 'Run')),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

const Color _kTelemetryBypassTint = Color(0xFFD9532F);

class _WorkTelemetryBar extends StatelessWidget {
  const _WorkTelemetryBar({
    required this.approvalPolicy,
    required this.executionTier,
    required this.activeAgentCount,
    required this.isRunning,
    required this.skillCount,
    required this.filesChanged,
    required this.additions,
    required this.deletions,
    required this.gitBranch,
    required this.showGitPill,
    this.showFilesPill = false,
    required this.onPolicyChanged,
    required this.onOpenAgents,
    required this.onOpenSkills,
    required this.onOpenDiff,
    this.onOpenFiles,
    required this.onOpenGit,
  });

  final WorkApprovalPolicy approvalPolicy;
  final WorkExecutionTier executionTier;
  final int activeAgentCount;
  final bool isRunning;
  final int skillCount;
  final int filesChanged;
  final int additions;
  final int deletions;
  final String gitBranch;
  final bool showGitPill;
  final bool showFilesPill;
  final ValueChanged<WorkApprovalPolicy> onPolicyChanged;
  final VoidCallback onOpenAgents;
  final VoidCallback onOpenSkills;
  final VoidCallback onOpenDiff;
  final VoidCallback? onOpenFiles;
  final VoidCallback onOpenGit;

  Future<void> _handlePolicySelected(BuildContext context, WorkApprovalPolicy policy) async {
    if (policy == approvalPolicy) return;
    if (policy == WorkApprovalPolicy.fullBypass) {
      FocusManager.instance.primaryFocus?.unfocus();
      final ok = await confirm(
        context,
        t('启用「完全放行」模式？', 'Enable Full Bypass mode?'),
        message: t(
          '警告：L0–L3 所有文件修改、Shell 命令和危险操作都将直接自动执行，不再弹窗审批。请仅在受信任的隔离环境中使用。',
          'Warning: All L0–L3 file edits and commands will execute automatically without asking for approval. Use only in trusted isolated environments.',
        ),
        ok: t('确认完全放行', 'Enable Full Bypass'),
        destructive: true,
      );
      if (!ok || !context.mounted) return;
    }
    onPolicyChanged(policy);
  }

  List<MewDropdownOption<WorkApprovalPolicy>> _policyOptions(ColorScheme scheme, MewThemeColors mew) => [
    MewDropdownOption(
      value: WorkApprovalPolicy.plan,
      label: t('规划', 'Plan'),
      subtitle: t('仅分析与生成计划，不改动文件', 'Plan only without editing files'),
      icon: Icons.architecture_rounded,
      accentColor: scheme.tertiary,
    ),
    MewDropdownOption(
      value: WorkApprovalPolicy.ask,
      label: t('审批', 'Ask'),
      subtitle: t('L0 只读放行，L1–L3 需确认（推荐）', 'Auto L0; confirm L1–L3'),
      icon: Icons.verified_user_outlined,
      accentColor: scheme.primary,
    ),
    MewDropdownOption(
      value: WorkApprovalPolicy.sandboxAuto,
      label: t('自动', 'Auto'),
      subtitle: t('沙盒放行 L0–L1，高危仍审批', 'Auto L0–L1 inside sandbox'),
      icon: Icons.bolt_rounded,
      accentColor: mew.success,
    ),
    MewDropdownOption(
      value: WorkApprovalPolicy.fullBypass,
      label: t('完全放行', 'Full Bypass'),
      subtitle: t('L0–L3 全部自动执行，不弹窗审批', 'Auto-run L0–L3 without prompting'),
      icon: Icons.gpp_maybe_rounded,
      badge: t('高危', 'Risk'),
      accentColor: _kTelemetryBypassTint,
      dividerBefore: true,
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final isUltra = executionTier == WorkExecutionTier.ultra;
    const ultraAccent = Color(0xFFB35F2C);
    const pillMinHeight = 30.0;
    final policyTint = switch (approvalPolicy) {
      WorkApprovalPolicy.plan => scheme.tertiary,
      WorkApprovalPolicy.ask => scheme.primary,
      WorkApprovalPolicy.sandboxAuto => mew.success,
      WorkApprovalPolicy.fullBypass => _kTelemetryBypassTint,
    };
    final agentLabel = isUltra
        ? (activeAgentCount > 0 ? t('✦ $activeAgentCount 智能体', '✦ $activeAgentCount agents') : t('✦ 智能体', '✦ Agents'))
        : (activeAgentCount > 0 ? t('智能体 ($activeAgentCount)', 'Agents ($activeAgentCount)') : t('智能体', 'Agents'));
    final showPulse = activeAgentCount > 0 || (isRunning && isUltra);

    return ConstrainedBox(
      key: const ValueKey('work-telemetry-bar'),
      constraints: const BoxConstraints(minHeight: 38),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(12, 1, 12, 7),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            // 1. Approval Policy Pill
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: pillMinHeight),
              child: MewDropdownButton<WorkApprovalPolicy>(
                key: const ValueKey('work-policy-pill'),
                value: approvalPolicy,
                options: _policyOptions(scheme, mew),
                compact: true,
                tint: policyTint,
                title: t('审批策略', 'Approval policy'),
                maxPopoverWidth: 268,
                onChanged: (policy) => unawaited(_handlePolicySelected(context, policy)),
              ),
            ),
            const SizedBox(width: 6),
            // 2. Subagents Count Pill
            Material(
              color: isUltra ? ultraAccent.withValues(alpha: dark ? 0.22 : 0.13) : mew.glassSurface,
              shape: StadiumBorder(
                side: BorderSide(color: isUltra ? ultraAccent.withValues(alpha: 0.50) : mew.cardBorder, width: 0.8),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('work-agents-pill'),
                onTap: onOpenAgents,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: pillMinHeight),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (showPulse) ...[
                          _PulsingDot(color: isUltra ? ultraAccent : mew.success),
                          const SizedBox(width: 5),
                        ] else ...[
                          Icon(Icons.hub_outlined, size: 13.5, color: isUltra ? ultraAccent : scheme.onSurfaceVariant),
                          const SizedBox(width: 4),
                        ],
                        Text(
                          agentLabel,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: isUltra ? (dark ? const Color(0xFFF0AD7A) : ultraAccent) : scheme.onSurface,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            // 3. Skills Pill
            Material(
              color: mew.glassSurface,
              shape: StadiumBorder(side: BorderSide(color: mew.cardBorder, width: 0.8)),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('work-skills-pill'),
                onTap: onOpenSkills,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: pillMinHeight),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.auto_fix_high_rounded, size: 13.5, color: scheme.primary),
                        const SizedBox(width: 4),
                        Text(
                          t('技能 ($skillCount)', 'Skills ($skillCount)'),
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            // 4. Modified Files & Lines Pill
            Material(
              color: filesChanged > 0 || additions > 0 || deletions > 0
                  ? scheme.primary.withValues(alpha: 0.09)
                  : mew.glassSurface,
              shape: StadiumBorder(
                side: BorderSide(
                  color: filesChanged > 0 || additions > 0 || deletions > 0
                      ? scheme.primary.withValues(alpha: 0.32)
                      : mew.cardBorder,
                  width: 0.8,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                key: const ValueKey('work-diff-stats-pill'),
                onTap: onOpenDiff,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: pillMinHeight),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.difference_outlined, size: 13.5, color: scheme.primary),
                        const SizedBox(width: 4),
                        Text(
                          t('$filesChanged 文件', '$filesChanged files'),
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          '+$additions',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: mew.success,
                            fontWeight: FontWeight.w800,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(width: 3),
                        Text(
                          '-$deletions',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.error,
                            fontWeight: FontWeight.w800,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (showFilesPill && onOpenFiles != null) ...[
              const SizedBox(width: 6),
              // Quick remote Files browser pill (mobile/non-docked layouts).
              Material(
                color: mew.glassSurface,
                shape: StadiumBorder(side: BorderSide(color: mew.cardBorder, width: 0.8)),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey('work-files-pill'),
                  onTap: onOpenFiles,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: pillMinHeight),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.folder_outlined, size: 13.5, color: scheme.primary),
                          const SizedBox(width: 4),
                          Text(
                            t('文件', 'Files'),
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurface,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
            if (showGitPill) ...[
              const SizedBox(width: 6),
              // 5. Git / GitHub Pill
              Material(
                color: mew.glassSurface,
                shape: StadiumBorder(side: BorderSide(color: mew.cardBorder, width: 0.8)),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey('work-git-pill'),
                  onTap: onOpenGit,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: pillMinHeight),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '⎇ ${gitBranch.isNotEmpty ? gitBranch : 'main'} · ${t('提交/PR', 'Commit/PR')}',
                            style: theme.textTheme.labelSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: scheme.onSurface,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PulsingDot extends StatefulWidget {
  const _PulsingDot({required this.color});

  final Color color;

  @override
  State<_PulsingDot> createState() => _PulsingDotState();
}

class _PulsingDotState extends State<_PulsingDot> with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MewMotion.reduceMotion(context)) {
      _ctrl.stop();
      _ctrl.value = 1;
    } else if (!_ctrl.isAnimating) {
      unawaited(_ctrl.repeat(reverse: true));
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dot = Container(
      width: 7,
      height: 7,
      decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
    );
    if (MewMotion.reduceMotion(context)) {
      return RepaintBoundary(child: dot);
    }
    return RepaintBoundary(
      child: FadeTransition(opacity: _ctrl.drive(Tween<double>(begin: 0.35, end: 1.0)), child: dot),
    );
  }
}

class _HydratingHistoryCard extends StatelessWidget {
  const _HydratingHistoryCard({required this.nodeName});

  final String nodeName;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: MewCard(
          key: const ValueKey('work-hydrating-card'),
          borderRadius: MewRadius.rLg,
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2.2, color: scheme.primary),
              ),
              const SizedBox(width: 12),
              Flexible(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      t('正在从云电脑同步完整历史记录…', 'Syncing full history from remote node…'),
                      style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    if (nodeName.isNotEmpty)
                      Text(nodeName, style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LiveUpdateBanner extends StatelessWidget {
  const _LiveUpdateBanner({required this.progress, required this.onDismiss});

  final WorkUpdateProgress progress;
  final VoidCallback onDismiss;

  String _stageLabel(String stage) => switch (stage.trim().toLowerCase()) {
    'checking' => t('检查中', 'Checking'),
    'downloading' => t('下载中', 'Downloading'),
    'verifying' => t('校验中', 'Verifying'),
    'extracting' => t('解压中', 'Extracting'),
    'draining' => t('排空任务', 'Draining'),
    'switching' => t('切换版本', 'Switching'),
    'restarting' => t('正在重启', 'Restarting'),
    'uploading_from_phone' => t('上传中', 'Uploading'),
    'completed' || 'updated' || 'confirmed' => t('已完成', 'Completed'),
    'failed' || 'error' => t('失败', 'Failed'),
    'rolled_back' => t('已回滚', 'Rolled back'),
    _ => stage.trim(),
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final pct = (progress.progress.clamp(0.0, 1.0) * 100).round();
    final cleanVer = formatCleanWorkVersion(progress.version);
    final verSuffix = cleanVer.isNotEmpty ? ' $cleanVer' : '';

    final isSuccess = progress.isSuccess;
    final isFailure = progress.isFailure;
    final accent = isSuccess ? mew.success : (isFailure ? scheme.error : scheme.primary);
    final label = isSuccess
        ? t('已更新至$verSuffix', 'Updated to$verSuffix')
        : isFailure
        ? (progress.error.trim().isNotEmpty ? progress.error.trim() : t('服务器更新失败', 'Server update failed'))
        : t('正在更新服务器$verSuffix · $pct%', 'Updating server$verSuffix · $pct%');

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Container(
        key: const ValueKey('work-live-update-banner'),
        padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
        decoration: BoxDecoration(
          color: accent.withValues(alpha: 0.11),
          borderRadius: MewRadius.rMd,
          border: Border.all(color: accent.withValues(alpha: 0.34), width: 0.8),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: isFailure ? CrossAxisAlignment.start : CrossAxisAlignment.center,
              children: [
                if (isSuccess)
                  Icon(Icons.check_circle_rounded, size: 16, color: accent)
                else if (isFailure)
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(Icons.error_outline_rounded, size: 16, color: accent),
                  )
                else
                  SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 2, color: accent)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    maxLines: isFailure ? 3 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                      height: isFailure ? 1.3 : null,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                if (!isSuccess && !isFailure && progress.stage.trim().isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Text(
                    _stageLabel(progress.stage),
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontSize: 10.2),
                  ),
                ],
                IconButton(
                  key: const ValueKey('work-live-update-dismiss'),
                  tooltip: t('关闭提示', 'Dismiss'),
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(width: 26, height: 26),
                  padding: EdgeInsets.zero,
                  iconSize: 15,
                  onPressed: onDismiss,
                  icon: Icon(Icons.close_rounded, color: scheme.onSurfaceVariant),
                ),
              ],
            ),
            if (!isSuccess && !isFailure) ...[
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ClipRRect(
                  borderRadius: MewRadius.rPill,
                  child: LinearProgressIndicator(
                    minHeight: 4,
                    value: progress.progress > 0 ? progress.progress.clamp(0.0, 1.0) : null,
                    backgroundColor: accent.withValues(alpha: 0.15),
                    color: accent,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _VersionMismatchBanner extends StatelessWidget {
  const _VersionMismatchBanner({
    required this.assessment,
    required this.onUpgrade,
    required this.onOpenSettings,
    required this.onDownloadClient,
    required this.onDismiss,
  });

  final WorkVersionAssessment assessment;
  final VoidCallback onUpgrade;
  final VoidCallback onOpenSettings;
  final VoidCallback onDownloadClient;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final isServerUpgrade = assessment.canUpgradeServer;
    final accent = assessment.kind == WorkVersionMismatchKind.serverOutdatedForClient ? mew.warning : scheme.primary;
    final icon = assessment.kind == WorkVersionMismatchKind.serverOutdatedForClient
        ? Icons.system_update_alt_rounded
        : Icons.info_outline_rounded;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Container(
        key: const ValueKey('work-version-mismatch-banner'),
        padding: const EdgeInsets.fromLTRB(12, 7, 6, 7),
        decoration: BoxDecoration(
          color: accent.withValues(alpha: 0.11),
          borderRadius: MewRadius.rMd,
          border: Border.all(color: accent.withValues(alpha: 0.34), width: 0.8),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(icon, size: 16, color: accent),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    t(assessment.summaryZh, assessment.summaryEn),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurface,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      if (isServerUpgrade) ...[
                        _BannerActionButton(
                          key: const ValueKey('work-version-upgrade-btn'),
                          label: t('立即更新', 'Update now'),
                          color: accent,
                          filled: true,
                          onTap: onUpgrade,
                        ),
                        _BannerActionButton(
                          key: const ValueKey('work-version-settings-btn'),
                          label: t('设置', 'Settings'),
                          color: accent,
                          onTap: onOpenSettings,
                        ),
                      ] else
                        _BannerActionButton(
                          key: const ValueKey('work-version-download-btn'),
                          label: t('前往下载', 'Download'),
                          color: accent,
                          filled: true,
                          onTap: onDownloadClient,
                        ),
                    ],
                  ),
                ],
              ),
            ),
            IconButton(
              key: const ValueKey('work-version-dismiss-btn'),
              tooltip: t('忽略提示', 'Dismiss'),
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints.tightFor(width: 28, height: 28),
              padding: EdgeInsets.zero,
              iconSize: 16,
              onPressed: onDismiss,
              icon: Icon(Icons.close_rounded, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _BannerActionButton extends StatelessWidget {
  const _BannerActionButton({
    super.key,
    required this.label,
    required this.color,
    required this.onTap,
    this.filled = false,
  });

  final String label;
  final Color color;
  final VoidCallback onTap;
  final bool filled;

  @override
  Widget build(BuildContext context) => Material(
    color: filled ? color.withValues(alpha: 0.18) : Colors.transparent,
    shape: StadiumBorder(
      side: BorderSide(color: color.withValues(alpha: filled ? 0.45 : 0.30), width: 0.8),
    ),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall
              ?.copyWith(fontSize: 10.8, fontWeight: FontWeight.w700, color: color, height: 1.2),
        ),
      ),
    ),
  );
}

class _ConnectionBanner extends StatelessWidget {
  const _ConnectionBanner({required this.state, this.error, required this.onReconnect});

  final WorkConnectionState state;
  final String? error;
  final VoidCallback onReconnect;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final isError = state == WorkConnectionState.error;
    final color = isError ? scheme.error : mew.warning;
    final label = switch (state) {
      WorkConnectionState.degradedSse => t('当前通过 SSE 降级通道连接，实时性略降', 'Connected via SSE fallback channel'),
      WorkConnectionState.syncing => t('正在同步远端工作会话…', 'Syncing with remote node…'),
      WorkConnectionState.connecting ||
      WorkConnectionState.handshaking ||
      WorkConnectionState.reconnecting => t('正在重连远端工作节点…', 'Reconnecting to remote node…'),
      WorkConnectionState.error => error?.isNotEmpty == true ? error! : t('连接异常，请重试', 'Connection error'),
      _ => t('节点当前离线，指令将暂存本地队列', 'Node offline; commands queue locally'),
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.11),
          borderRadius: MewRadius.rPill,
          border: Border.all(color: color.withValues(alpha: 0.32), width: 0.8),
        ),
        child: Row(
          children: [
            Icon(isError ? Icons.wifi_off_rounded : Icons.sync_problem_rounded, size: 15, color: color),
            const SizedBox(width: 7),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.onSurface),
              ),
            ),
            if (state != WorkConnectionState.degradedSse)
              InkWell(
                onTap: onReconnect,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  child: Text(
                    t('重连', 'Reconnect'),
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(color: color, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _WorkEmptySessionStage extends StatelessWidget {
  const _WorkEmptySessionStage({
    required this.node,
    required this.workspacePath,
    required this.engineLabel,
    this.engineId = '',
    required this.onPickStarter,
  });

  final WorkNode node;
  final String workspacePath;
  final String engineLabel;
  final String engineId;
  final ValueChanged<String> onPickStarter;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final cliVersion = node.activeAgentCliVersion.trim();
    final deployAgent = engineId.trim().isNotEmpty
        ? WorkDeployAgent.fromEngineId(engineId)
        : (engineLabel == WorkCodingEngine.claudeCode.shortName
              ? WorkDeployAgent.claude
              : (engineLabel == WorkCodingEngine.openCode.shortName
                    ? WorkDeployAgent.opencode
                    : WorkDeployAgent.codex));
    final agentIcon = switch (deployAgent) {
      WorkDeployAgent.claude => Icons.auto_awesome_outlined,
      WorkDeployAgent.opencode => Icons.code_rounded,
      WorkDeployAgent.codex => Icons.terminal_rounded,
    };
    final agentPillLabel = cliVersion.isNotEmpty ? '$engineLabel $cliVersion' : engineLabel;
    final starters = [
      (Icons.architecture_rounded, t('梳理当前仓库核心架构并生成模块说明', 'Map the repository architecture and list core modules')),
      (Icons.science_outlined, t('运行测试套件并定位修复失败的测试用例', 'Run the test suite and fix failing tests')),
      (
        Icons.rate_review_outlined,
        t('审查最近提交的代码并指出潜在并发或安全隐患', 'Review recent commits for concurrency or security risks'),
      ),
    ];

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconBadge(Icons.terminal_rounded, size: 62, iconSize: 28, color: scheme.primary),
              const SizedBox(height: 14),
              Text(
                node.name,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 4),
              Text(
                workspacePath.isEmpty ? node.endpointLabel : workspacePath,
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                alignment: WrapAlignment.center,
                children: [
                  MewPillBadge(label: node.securityTier.wire, icon: Icons.shield_outlined, compact: true),
                  if (agentPillLabel.isNotEmpty)
                    MewPillBadge(
                      label: agentPillLabel,
                      icon: agentIcon,
                      color: workDeployAgentColor(context, deployAgent),
                      compact: true,
                    ),
                ],
              ),
              const SizedBox(height: 22),
              for (var i = 0; i < starters.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: MewCard(
                    borderRadius: MewRadius.rMd,
                    onTap: () => onPickStarter(starters[i].$2),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    child: Row(
                      children: [
                        Icon(starters[i].$1, size: 18, color: scheme.primary),
                        const SizedBox(width: 11),
                        Expanded(
                          child: Text(
                            starters[i].$2,
                            style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
                          ),
                        ),
                        Icon(Icons.arrow_forward_rounded, size: 16, color: scheme.onSurfaceVariant),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

sealed class _TimelineBlock {
  const _TimelineBlock(this.id);
  final String id;
}

final class _EntryTimelineBlock extends _TimelineBlock {
  _EntryTimelineBlock(this.entry) : super(_blockIdForEntry(entry));
  final WorkTimelineEntry entry;

  static String _blockIdForEntry(WorkTimelineEntry entry) => switch (entry) {
    ToolCallEntry() => 'tool:${entry.call.callId}',
    ExplorationGroupEntry() => 'explore:${entry.group.id}',
    ReasoningEntry() => 'reason:${entry.id}',
    _ => 'entry:${entry.id}',
  };
}

final class _AgentGroupTimelineBlock extends _TimelineBlock {
  const _AgentGroupTimelineBlock({required this.groupId, required this.agents}) : super('agents:$groupId');
  final String groupId;
  final List<WorkAgentInfo> agents;
}

final class _ActivityGroupTimelineBlock extends _TimelineBlock {
  const _ActivityGroupTimelineBlock({required this.groupId, required this.entries}) : super('activity:$groupId');
  final String groupId;
  final List<WorkTimelineEntry> entries;
}

final class _DiffSummaryTimelineBlock extends _TimelineBlock {
  const _DiffSummaryTimelineBlock({
    required this.groupId,
    required this.entry,
    required this.isRunning,
    required this.editCount,
    required this.changeCount,
  }) : super('diff:$groupId');
  final String groupId;
  final DiffSummaryEntry entry;
  final bool isRunning;
  final int editCount;
  final int changeCount;
}

bool _isGroupableActivityEntry(WorkTimelineEntry entry) => switch (entry) {
  ToolCallEntry() => true,
  ExplorationGroupEntry() => true,
  ReasoningEntry() => entry.text.trim().isNotEmpty || !entry.completed,
  _ => false,
};

List<_TimelineBlock> _groupTimelineEntries(
  List<WorkTimelineEntry> entries,
  List<WorkAgentInfo> liveAgents, {
  String? currentSessionId,
  required bool isSessionRunning,
}) {
  if (entries.isEmpty) return const [];
  final liveById = <String, WorkAgentInfo>{
    for (final a in liveAgents)
      if (isDisplayableSubagent(a, currentSessionId: currentSessionId)) a.agentId: a,
  };

  final segments = <List<WorkTimelineEntry>>[];
  var current = <WorkTimelineEntry>[];
  for (final entry in entries) {
    if (entry is UserPromptEntry && current.isNotEmpty) {
      segments.add(current);
      current = <WorkTimelineEntry>[];
    }
    current.add(entry);
  }
  if (current.isNotEmpty) {
    segments.add(current);
  }

  final blocks = <_TimelineBlock>[];
  for (var segIndex = 0; segIndex < segments.length; segIndex++) {
    final segment = segments[segIndex];
    final isLastSegment = segIndex == segments.length - 1;
    final segmentTurnIds = <String>{
      for (final e in segment)
        if ((e.turnId?.trim() ?? '').isNotEmpty) e.turnId!.trim(),
    };

    var firstAgentPos = -1;
    AgentActivityEntry? firstAgentEntry;
    final collected = <WorkAgentInfo>[];

    for (var i = 0; i < segment.length; i++) {
      final entry = segment[i];
      if (entry is! AgentActivityEntry) continue;
      if (!isDisplayableSubagent(entry.agent, currentSessionId: currentSessionId)) continue;
      if (firstAgentPos < 0) {
        firstAgentPos = i;
        firstAgentEntry = entry;
      }
      collected.add(entry.agent);
      if (isLastSegment) {
        final live = liveById[entry.agent.agentId];
        if (live != null && isDisplayableSubagent(live, currentSessionId: currentSessionId)) {
          final liveTurn = live.turnId.trim();
          if (liveTurn.isEmpty || segmentTurnIds.isEmpty || segmentTurnIds.contains(liveTurn)) {
            collected.add(live);
          }
        }
      }
    }

    final sortedAgents = collected.isEmpty
        ? const <WorkAgentInfo>[]
        : sortWorkAgentsForDisplay(collected, currentSessionId: currentSessionId);

    var activityStartIdx = -1;
    final activityRun = <WorkTimelineEntry>[];
    final diffEntries = <DiffSummaryEntry>[];
    var fileEditToolCount = 0;

    void flushActivityRun() {
      if (activityRun.isEmpty) return;
      if (activityRun.length >= 2) {
        blocks.add(
          _ActivityGroupTimelineBlock(
            groupId: 'seg-$segIndex-act-$activityStartIdx',
            entries: List<WorkTimelineEntry>.unmodifiable(activityRun),
          ),
        );
      } else {
        blocks.add(_EntryTimelineBlock(activityRun.first));
      }
      activityRun.clear();
      activityStartIdx = -1;
    }

    for (var i = 0; i < segment.length; i++) {
      final entry = segment[i];
      if (entry is DiffSummaryEntry) {
        diffEntries.add(entry);
        continue;
      }
      if (entry is ToolCallEntry &&
          (entry.call.kind == 'file_edit' || entry.call.kind == 'write_file' || entry.call.kind == 'patch')) {
        fileEditToolCount++;
      }
      if (entry is AgentActivityEntry) {
        if (i == firstAgentPos && firstAgentEntry != null && sortedAgents.isNotEmpty) {
          flushActivityRun();
          blocks.add(_AgentGroupTimelineBlock(groupId: 'seg-$segIndex-${firstAgentEntry.id}', agents: sortedAgents));
        }
        continue;
      }
      if (entry is ReasoningEntry && entry.text.trim().isEmpty && entry.completed) {
        continue;
      }
      if (_isGroupableActivityEntry(entry)) {
        if (activityRun.isEmpty) activityStartIdx = i;
        activityRun.add(entry);
        continue;
      }
      flushActivityRun();
      blocks.add(_EntryTimelineBlock(entry));
    }
    flushActivityRun();

    if (diffEntries.isNotEmpty) {
      final mergedByPath = <String, WorkDiffFile>{};
      String? latestCheckpointId;
      WorkBlastRadius? latestBlastRadius;
      for (final diffEntry in diffEntries) {
        final cp = diffEntry.checkpointId?.trim() ?? '';
        if (cp.isNotEmpty) latestCheckpointId = cp;
        if (diffEntry.blastRadius != null) latestBlastRadius = diffEntry.blastRadius;
        for (final file in diffEntry.files) {
          final existing = mergedByPath[file.path];
          if (existing == null) {
            mergedByPath[file.path] = file;
          } else {
            mergedByPath[file.path] = WorkDiffFile(
              path: file.path,
              status: file.status,
              oldPath: file.oldPath ?? existing.oldPath,
              additions: file.additions,
              deletions: file.deletions,
              binary: file.binary,
              hunks: file.hunks.isNotEmpty ? file.hunks : existing.hunks,
              rawDiff: file.rawDiff.isNotEmpty ? file.rawDiff : existing.rawDiff,
            );
          }
        }
      }
      final mergedFiles = mergedByPath.values.toList(growable: false);
      if (mergedFiles.isNotEmpty) {
        final lastDiff = diffEntries.last;
        final editCount = math.max(diffEntries.length, fileEditToolCount);
        final changeCount = mergedFiles.fold<int>(
          0,
          (sum, f) => sum + (f.hunks.isNotEmpty ? f.hunks.length : ((f.additions + f.deletions) > 0 ? 1 : 0)),
        );
        final segmentRunning = isLastSegment && isSessionRunning;
        final groupId = 'seg-$segIndex-diff';
        blocks.add(
          _DiffSummaryTimelineBlock(
            groupId: groupId,
            entry: DiffSummaryEntry(
              id: lastDiff.id.isNotEmpty ? lastDiff.id : groupId,
              turnId: lastDiff.turnId,
              seq: lastDiff.seq,
              tsMs: lastDiff.tsMs,
              files: mergedFiles,
              checkpointId: latestCheckpointId,
              blastRadius: latestBlastRadius,
            ),
            isRunning: segmentRunning,
            editCount: editCount,
            changeCount: changeCount,
          ),
        );
      }
    }
  }
  return blocks;
}

class _StickyCollapsibleHeaderDelegate extends SliverPersistentHeaderDelegate {
  const _StickyCollapsibleHeaderDelegate({
    required this.blockId,
    required this.summary,
    required this.icon,
    required this.isRunning,
    required this.isError,
    this.errorCount = 0,
    required this.accentColor,
    required this.surfaceColor,
    required this.glassColor,
    required this.borderColor,
    required this.primaryColor,
    required this.onSurfaceColor,
    required this.isDark,
    required this.onCollapse,
  });

  final String blockId;
  final String summary;
  final IconData icon;
  final bool isRunning;
  final bool isError;
  final int errorCount;
  final Color accentColor;
  final Color surfaceColor;
  final Color glassColor;
  final Color borderColor;
  final Color primaryColor;
  final Color onSurfaceColor;
  final bool isDark;
  final VoidCallback onCollapse;

  static const double _height = 44.0;

  @override
  double get minExtent => _height;

  @override
  double get maxExtent => _height;

  @override
  Widget build(BuildContext context, double shrinkOffset, bool overlapsContent) {
    final pinned = overlapsContent || shrinkOffset > 0;
    final theme = Theme.of(context);
    const barRadius = BorderRadius.vertical(top: Radius.circular(16));
    final baseCanvas = theme.scaffoldBackgroundColor;
    final fill = Color.alphaBlend(pinned ? glassColor : surfaceColor, baseCanvas);

    Widget bar = ClipRRect(
      key: ValueKey('sticky-header-$blockId'),
      borderRadius: barRadius,
      child: Container(
        height: _height,
        padding: const EdgeInsets.fromLTRB(11, 0, 8, 0),
        color: fill,
        child: Row(
          children: [
            if (isRunning)
              RepaintBoundary(
                child: SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(strokeWidth: 1.8, color: primaryColor),
                ),
              )
            else
              Icon(icon, size: 15, color: isError ? accentColor : accentColor.withValues(alpha: 0.9)),
            const SizedBox(width: 8),
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      summary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontSize: 12.2,
                        fontWeight: FontWeight.w600,
                        color: isError ? accentColor : onSurfaceColor.withValues(alpha: 0.92),
                      ),
                    ),
                  ),
                  if (errorCount > 0) ...[
                    const SizedBox(width: 6),
                    MewPillBadge(
                      key: ValueKey('sticky-error-badge-$blockId'),
                      label: t('$errorCount 个错误', '$errorCount error${errorCount == 1 ? '' : 's'}'),
                      color: theme.colorScheme.error,
                      compact: true,
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            Material(
              key: ValueKey('sticky-collapse-$blockId'),
              color: primaryColor.withValues(alpha: isDark ? 0.22 : 0.12),
              shape: StadiumBorder(
                side: BorderSide(color: primaryColor.withValues(alpha: isDark ? 0.42 : 0.26), width: 0.75),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onCollapse,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(9, 4, 7, 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        t('收起', 'Collapse'),
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: primaryColor,
                          fontWeight: FontWeight.w700,
                          fontSize: 11.2,
                        ),
                      ),
                      const SizedBox(width: 2),
                      Icon(Icons.keyboard_arrow_up_rounded, size: 15, color: primaryColor),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );

    bar = CustomPaint(
      foregroundPainter: _UnpinnedStickyHeaderBorderPainter(
        outerColor: borderColor,
        bottomColor: borderColor.withValues(alpha: isDark ? 0.50 : 0.40),
        radius: 16.0,
      ),
      child: bar,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: MewReadableColumn(
        maxWidth: kReadableWorkMaxWidth,
        child: ColoredBox(color: baseCanvas, child: bar),
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _StickyCollapsibleHeaderDelegate oldDelegate) =>
      oldDelegate.blockId != blockId ||
      oldDelegate.summary != summary ||
      oldDelegate.icon != icon ||
      oldDelegate.isRunning != isRunning ||
      oldDelegate.isError != isError ||
      oldDelegate.errorCount != errorCount ||
      oldDelegate.accentColor != accentColor ||
      oldDelegate.surfaceColor != surfaceColor ||
      oldDelegate.glassColor != glassColor ||
      oldDelegate.borderColor != borderColor ||
      oldDelegate.primaryColor != primaryColor ||
      oldDelegate.onSurfaceColor != onSurfaceColor ||
      oldDelegate.isDark != isDark;
}

class _UnpinnedStickyHeaderBorderPainter extends CustomPainter {
  const _UnpinnedStickyHeaderBorderPainter({required this.outerColor, required this.bottomColor, required this.radius});

  final Color outerColor;
  final Color bottomColor;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    const outerStroke = 0.75;
    const bottomStroke = 0.6;
    final half = outerStroke / 2;
    final r = radius.clamp(0.0, math.min(size.width / 2, size.height)).toDouble();
    final arcR = math.max(0.0, r - half);
    final outerPath = Path()
      ..moveTo(half, size.height)
      ..lineTo(half, r)
      ..arcToPoint(Offset(r, half), radius: Radius.circular(arcR))
      ..lineTo(size.width - r, half)
      ..arcToPoint(Offset(size.width - half, r), radius: Radius.circular(arcR))
      ..lineTo(size.width - half, size.height);
    final outerPaint = Paint()
      ..color = outerColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = outerStroke;
    canvas.drawPath(outerPath, outerPaint);

    final bottomY = size.height - bottomStroke / 2;
    final bottomPaint = Paint()
      ..color = bottomColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = bottomStroke;
    canvas.drawLine(Offset(outerStroke, bottomY), Offset(size.width - outerStroke, bottomY), bottomPaint);
  }

  @override
  bool shouldRepaint(covariant _UnpinnedStickyHeaderBorderPainter oldDelegate) =>
      oldDelegate.outerColor != outerColor || oldDelegate.bottomColor != bottomColor || oldDelegate.radius != radius;
}
