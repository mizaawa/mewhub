import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../data/proxy_config.dart';
import '../../state/settings_store.dart';
import '../../work/work.dart';
import '../settings/network_options.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/mew_dropdown.dart';
import '../widgets/motion.dart';
import 'work_install_guide_card.dart';
import 'work_ssh_deploy_sheet.dart';

/// Deployment workflow mode inside [WorkServerDeployPage].
enum WorkDeployMode { ssh, manual }

/// Optional route arguments passed when navigating to `/work/deploy`.
class WorkServerDeployArgs {
  const WorkServerDeployArgs({
    this.initialAgent,
    this.initialMode,
    this.prefillHost,
    this.prefillPort,
    this.prefillUser,
  });

  final WorkDeployAgent? initialAgent;
  final WorkDeployMode? initialMode;
  final String? prefillHost;
  final int? prefillPort;
  final String? prefillUser;
}

class _QuickCtlItem {
  const _QuickCtlItem({required this.command, required this.labelZh, required this.labelEn});

  final String command;
  final String labelZh;
  final String labelEn;
}

List<_QuickCtlItem> _quickCtlItemsFor(WorkDeployAgent agent) {
  final prefix = agent == WorkDeployAgent.codex ? 'mewhubctl' : 'mewhubctl --agent ${agent.wire}';
  return [
    _QuickCtlItem(command: '$prefix status', labelZh: '查看服务状态与连接信息', labelEn: 'Daemon status & endpoint'),
    _QuickCtlItem(command: '$prefix doctor', labelZh: '检查环境、沙箱与资源诊断', labelEn: 'Environment & sandbox diagnostics'),
    _QuickCtlItem(command: '$prefix pair', labelZh: '重新打印配对二维码与指纹', labelEn: 'Show pairing QR & fingerprint'),
    _QuickCtlItem(command: '$prefix key rotate', labelZh: '轮换公网访问密钥', labelEn: 'Rotate access secret'),
    _QuickCtlItem(command: '$prefix upgrade', labelZh: '在线升级远端拓展包', labelEn: 'Upgrade remote WorkPack'),
    _QuickCtlItem(command: '$prefix rollback', labelZh: '一键回滚上一版本', labelEn: 'Roll back previous version'),
  ];
}

/// Standalone 3-agent Server Deployment Center (`/work/deploy`).
///
/// Deploys a single isolated agent instance per run (`Codex CLI` on `:8443`,
/// `Claude Code` on `:8445`, or `OpenCode` on `:8447`) via SSH auto-deploy or
/// manual terminal script, and streamlines deploying additional agents
/// side-by-side on the same server.
class WorkServerDeployPage extends StatefulWidget {
  const WorkServerDeployPage({super.key, this.args, this.deployerFactory});

  final WorkServerDeployArgs? args;
  final WorkSshDeployer Function()? deployerFactory;

  @override
  State<WorkServerDeployPage> createState() => _WorkServerDeployPageState();
}

class _WorkServerDeployPageState extends State<WorkServerDeployPage> {
  final ScrollController _pageScrollCtrl = ScrollController();
  final ScrollController _logScrollCtrl = ScrollController();

  // SSH connection fields (kept in memory for the current session only).
  final TextEditingController _hostCtrl = TextEditingController();
  final TextEditingController _sshPortCtrl = TextEditingController(text: '22');
  final TextEditingController _userCtrl = TextEditingController(text: 'root');
  final TextEditingController _nodeNameCtrl = TextEditingController();
  final TextEditingController _passwordCtrl = TextEditingController();
  final TextEditingController _keyCtrl = TextEditingController();
  final TextEditingController _passphraseCtrl = TextEditingController();

  // Instance & deployment options (synchronized across SSH & manual modes).
  final TextEditingController _listenPortCtrl = TextEditingController(text: '8443');
  final TextEditingController _domainCtrl = TextEditingController();
  final TextEditingController _customMirrorCtrl = TextEditingController();
  final TextEditingController _proxyCtrl = TextEditingController();
  final TextEditingController _offlineBundleCtrl = TextEditingController(text: './MewHub-WorkPack.tar.gz');

  WorkDeployAgent _agent = WorkDeployAgent.codex;
  WorkDeployMode _mode = WorkDeployMode.ssh;
  WorkSshAuthMode _authMode = WorkSshAuthMode.password;
  bool _portManuallyCustomized = false;
  bool _obscurePassword = true;
  bool _obscurePassphrase = true;
  bool _withDevTools = false;
  bool _withDocker = false;
  bool _agentDetailsExpanded = false;
  bool _autoWriteNode = true;
  bool _advancedExpanded = false;
  bool _offlineExpanded = false;
  bool _cheatSheetExpanded = false;
  bool _useCustomMirror = false;
  String _mirrorPrefix = '';
  bool _mirrorHydrated = false;
  String? _selectedOfflineFileName;
  String? _formError;
  String? _proxyError;
  ProxyProtocol _proxyProtocol = ProxyProtocol.http;
  bool _copiedMainCmd = false;
  bool _copiedOfflineCmd = false;
  Timer? _copiedMainTimer;
  Timer? _copiedOfflineTimer;

  // Deployment runtime state.
  WorkSshDeployer? _deployer;
  StreamSubscription<WorkSshDeployProgress>? _deploySub;
  WorkSshDeployProgress? _progress;
  WorkNode? _pairedNode;
  bool _savedUnbound = false;
  String? _pendingPairUri;
  bool _writingNode = false;
  String? _pairWarning;
  WorkDeployAgent? _runAgent;
  int? _runPort;
  String? _runHost;
  int? _runSshPort;
  bool _deploying = false;
  bool _cancelling = false;
  bool _syncPromptShownForCurrentRun = false;

  @override
  void initState() {
    super.initState();
    final a = widget.args;
    if (a != null) {
      if (a.initialAgent != null) {
        _agent = a.initialAgent!;
      }
      if (a.initialMode != null) {
        _mode = a.initialMode!;
      }
      if (a.prefillHost != null && a.prefillHost!.trim().isNotEmpty) {
        _hostCtrl.text = a.prefillHost!.trim();
      }
      if (a.prefillPort != null && a.prefillPort! > 0 && a.prefillPort! <= 65535) {
        _sshPortCtrl.text = '${a.prefillPort}';
      }
      if (a.prefillUser != null && a.prefillUser!.trim().isNotEmpty) {
        _userCtrl.text = a.prefillUser!.trim();
      }
    }
    _listenPortCtrl.text = '${_agent.defaultPort}';
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_mirrorHydrated) {
      _mirrorHydrated = true;
      final store = maybeReadSettingsStore(context);
      final preferred = _normalizeMirror(store?.value.work.preferredMirrorPrefix ?? '');
      if (preferred.isNotEmpty) {
        final isPreset = workMirrorPresets.any((p) => p.prefix == preferred);
        _mirrorPrefix = preferred;
        if (!isPreset) {
          _useCustomMirror = true;
          _customMirrorCtrl.text = preferred;
        }
      }
    }
  }

  @override
  void dispose() {
    _copiedMainTimer?.cancel();
    _copiedOfflineTimer?.cancel();
    unawaited(_deploySub?.cancel());
    _deployer?.cancel();
    _pageScrollCtrl.dispose();
    _logScrollCtrl.dispose();
    _hostCtrl.dispose();
    _sshPortCtrl.dispose();
    _userCtrl.dispose();
    _nodeNameCtrl.dispose();
    _passwordCtrl.dispose();
    _keyCtrl.dispose();
    _passphraseCtrl.dispose();
    _listenPortCtrl.dispose();
    _domainCtrl.dispose();
    _customMirrorCtrl.dispose();
    _proxyCtrl.dispose();
    _offlineBundleCtrl.dispose();
    super.dispose();
  }

  SettingsStore? _maybeWatchSettingsStore(BuildContext context) {
    try {
      return context.watch<SettingsStore>();
    } on ProviderNotFoundException {
      return null;
    }
  }

  static String _normalizeMirror(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    return trimmed.endsWith('/') ? trimmed : '$trimmed/';
  }

  static String _normalizeHost(String raw) => normalizeWorkSshHost(raw).toLowerCase();

  int get _effectivePort {
    final parsed = int.tryParse(_listenPortCtrl.text.trim());
    if (parsed == null || parsed < 1 || parsed > 65535) return _agent.defaultPort;
    return parsed;
  }

  String get _effectiveMirror => _normalizeMirror(_useCustomMirror ? _customMirrorCtrl.text : _mirrorPrefix);

  String? get _portWarning => workDeployPortConflictWarning(_agent, _effectivePort);

  String get _installCommand => buildInstallCommand(
    agent: _agent,
    port: _effectivePort,
    domain: _domainCtrl.text.trim().isEmpty ? null : _domainCtrl.text.trim(),
    mirrorPrefix: _effectiveMirror.isEmpty ? null : _effectiveMirror,
    withDocker: _withDocker,
    withDevTools: _withDevTools,
  );

  String get _offlineCommand => buildOfflineInstallCommand(
    agent: _agent,
    bundlePath: _offlineBundleCtrl.text.trim().isEmpty ? './MewHub-WorkPack.tar.gz' : _offlineBundleCtrl.text.trim(),
    port: _effectivePort,
    domain: _domainCtrl.text.trim().isEmpty ? null : _domainCtrl.text.trim(),
    withDocker: _withDocker,
    withDevTools: _withDevTools,
  );

  String _mirrorSummaryLabel() {
    if (_useCustomMirror && _effectiveMirror.isNotEmpty) {
      return t('自定义镜像', 'Custom mirror');
    }
    for (final preset in workMirrorPresets) {
      if (preset.prefix == _mirrorPrefix) {
        return switch (preset.id) {
          'direct' => t('直连', 'Direct'),
          'ghfast' => 'GHFast',
          'ghproxy' => 'GHProxy',
          _ => t(preset.labelZh, preset.labelEn),
        };
      }
    }
    return t('直连', 'Direct');
  }

  WorkNode? _findSameEndpointNode(WorkAppState? work) {
    if (work == null) return null;
    final host = _normalizeHost(_hostCtrl.text);
    if (host.isEmpty) return null;
    final port = _effectivePort;
    for (final node in work.nodes) {
      if (_normalizeHost(node.address) == host && node.port == port) {
        return node;
      }
    }
    return null;
  }

  WorkNode? _findCoexistingOtherAgentNode(WorkAppState? work) {
    if (work == null) return null;
    final host = _normalizeHost(_hostCtrl.text);
    if (host.isEmpty) return null;
    final port = _effectivePort;
    for (final node in work.nodes) {
      if (_normalizeHost(node.address) == host && node.port != port) {
        return node;
      }
    }
    return null;
  }

  void _selectAgent(WorkDeployAgent next) {
    if (_deploying || next == _agent) return;
    setState(() {
      _agent = next;
      if (!_portManuallyCustomized) {
        _listenPortCtrl.text = '${next.defaultPort}';
      }
      _progress = null;
      _pairedNode = null;
      _savedUnbound = false;
      _pendingPairUri = null;
      _writingNode = false;
      _pairWarning = null;
      _runAgent = null;
      _runPort = null;
      _runHost = null;
      _runSshPort = null;
      _cancelling = false;
      _syncPromptShownForCurrentRun = false;
      _formError = null;
    });
  }

  void _resetDefaultPort() {
    setState(() {
      _portManuallyCustomized = false;
      _listenPortCtrl.text = '${_agent.defaultPort}';
    });
  }

  void _continueWithAgent(WorkDeployAgent nextAgent) {
    setState(() {
      _agent = nextAgent;
      _portManuallyCustomized = false;
      _listenPortCtrl.text = '${nextAgent.defaultPort}';
      _nodeNameCtrl.clear();
      _domainCtrl.clear();
      _progress = null;
      _pairedNode = null;
      _savedUnbound = false;
      _pendingPairUri = null;
      _writingNode = false;
      _pairWarning = null;
      _runAgent = null;
      _runPort = null;
      _runHost = null;
      _runSshPort = null;
      _cancelling = false;
      _formError = null;
      _proxyError = null;
      _syncPromptShownForCurrentRun = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_pageScrollCtrl.hasClients) return;
      if (MewMotion.reduceMotion(context)) {
        _pageScrollCtrl.jumpTo(0);
      } else {
        unawaited(_pageScrollCtrl.animateTo(0, duration: MewMotion.standard, curve: MewMotion.decelerate));
      }
    });
  }

  Future<void> _importKey() async {
    final pem = await pickSshPrivateKeyPem(context);
    if (pem == null || !mounted) return;
    setState(() {
      _keyCtrl.text = pem;
      _formError = null;
    });
    toast(context, t('已导入 SSH 私钥文件', 'Imported SSH private key'));
  }

  Future<void> _pickOfflineBundle() async {
    try {
      final picked = await FilePicker.pickFiles(type: FileType.any);
      if (picked.isEmpty || !mounted) return;
      final file = picked.first;
      final name = file.name.trim();
      if (name.isEmpty) return;
      final lower = name.toLowerCase();
      if (!lower.endsWith('.tar.gz') && !lower.endsWith('.tgz') && !lower.endsWith('.gz')) {
        toast(context, t('建议选择 .tar.gz 离线拓展包文件（当前：$name）', 'Expected a .tar.gz offline bundle (selected: $name)'));
      }
      setState(() {
        _selectedOfflineFileName = name;
        _offlineBundleCtrl.text = './$name';
      });
    } catch (e) {
      if (mounted) {
        toast(context, t('选择离线包失败：$e', 'Failed to pick offline bundle: $e'), error: true);
      }
    }
  }

  void _onProxyProtocolChanged(ProxyProtocol next) {
    final raw = _proxyCtrl.text.trim();
    setState(() {
      _proxyProtocol = next;
      if (raw.isNotEmpty) {
        final rewritten = ProxyEndpoint.rewriteScheme(raw, next, swapSuggestedPort: true);
        _proxyCtrl.value = TextEditingValue(
          text: rewritten,
          selection: TextSelection.collapsed(offset: rewritten.length),
        );
      }
    });
    _parseClientProxy();
  }

  ProxyConfig? _parseClientProxy({bool setValidationError = true}) {
    final raw = _proxyCtrl.text.trim();
    if (raw.isEmpty) {
      if (setValidationError) setState(() => _proxyError = null);
      return null;
    }
    final detected = raw.contains('://') ? ProxyEndpoint.detectProtocol(raw, fallback: _proxyProtocol) : _proxyProtocol;
    if (setValidationError &&
        detected != _proxyProtocol &&
        (detected == ProxyProtocol.http || detected == ProxyProtocol.socks5)) {
      _proxyProtocol = detected;
    }
    try {
      final endpoint = ProxyEndpoint.parse(raw, defaultProtocol: _proxyProtocol);
      if (setValidationError) setState(() => _proxyError = null);
      return ProxyConfig.fromEndpoint(endpoint: endpoint);
    } on FormatException catch (e) {
      if (setValidationError) {
        setState(() => _proxyError = t('代理格式无效：${e.message}', 'Invalid proxy URL: ${e.message}'));
      }
      return null;
    }
  }

  WorkSshDeployConfig? _buildValidatedConfig() {
    final host = normalizeWorkSshHost(_hostCtrl.text);
    if (host.isEmpty) {
      setState(() => _formError = t('请填写服务器 IP 或域名', 'Enter server IP or hostname'));
      return null;
    }
    if (host != _hostCtrl.text.trim()) {
      _hostCtrl.text = host;
    }
    final sshPort = int.tryParse(_sshPortCtrl.text.trim());
    if (sshPort == null || sshPort < 1 || sshPort > 65535) {
      setState(() => _formError = t('SSH 端口须在 1–65535 之间', 'SSH port must be 1–65535'));
      return null;
    }
    final rawProxy = _proxyCtrl.text.trim();
    if (rawProxy.isNotEmpty && _parseClientProxy() == null) {
      setState(() => _formError = t('请先修正客户端代理地址', 'Fix the client proxy URL first'));
      return null;
    }
    if (_authMode == WorkSshAuthMode.privateKey) {
      if (_keyCtrl.text.trim().isEmpty) {
        setState(() => _formError = t('请粘贴或导入 SSH 私钥（PEM）', 'Paste or import an SSH private key (PEM)'));
        return null;
      }
    } else if (_passwordCtrl.text.isEmpty) {
      setState(() => _formError = t('请填写 SSH 登录密码', 'Enter the SSH password'));
      return null;
    }

    setState(() => _formError = null);
    return WorkSshDeployConfig(
      host: host,
      sshPort: sshPort,
      username: _userCtrl.text.trim().isEmpty ? 'root' : _userCtrl.text.trim(),
      authMode: _authMode,
      password: _authMode == WorkSshAuthMode.password ? _passwordCtrl.text : '',
      privateKeyPem: _authMode == WorkSshAuthMode.privateKey ? _keyCtrl.text.trim() : '',
      passphrase: _authMode == WorkSshAuthMode.privateKey ? _passphraseCtrl.text : '',
      agent: _agent,
      listenPort: _effectivePort,
      domain: _domainCtrl.text.trim(),
      mirrorPrefix: _effectiveMirror,
      withDocker: _withDocker,
      withDevTools: _withDevTools,
      nodeName: _nodeNameCtrl.text.trim(),
    );
  }

  Future<void> _handleOneClickWriteNode() async {
    final uri = _pendingPairUri;
    final work = maybeReadWorkState(context);
    if (uri == null || uri.isEmpty || work == null || _writingNode) return;
    final clientProxy = _parseClientProxy(setValidationError: false);
    final runHost = _runHost ?? normalizeWorkSshHost(_hostCtrl.text);
    final runPort = _runPort ?? _effectivePort;
    final domain = _domainCtrl.text.trim();
    final hostOverride = domain.isNotEmpty ? domain : (runHost.isNotEmpty ? runHost : null);
    final nameTrimmed = _nodeNameCtrl.text.trim();
    setState(() => _writingNode = true);
    try {
      final res = await connectOrSaveWorkPairUri(
        work,
        uri,
        nameOverride: nameTrimmed.isNotEmpty ? nameTrimmed : null,
        proxy: clientProxy,
        hostOverride: hostOverride,
        portOverride: runPort,
      );
      if (!mounted) return;
      setState(() {
        _pairedNode = res.node;
        _savedUnbound = res.savedUnbound;
        _pairWarning = res.warning;
        if (res.node != null) _pendingPairUri = null;
      });
      final node = res.node;
      if (node != null) {
        unawaited(HapticFeedback.mediumImpact());
        toast(
          context,
          res.savedUnbound
              ? t('已将「${node.name}」写入云电脑（待放行端口后连接）', 'Saved "${node.name}" to Cloud PC (open port to connect)')
              : t('已将「${node.name}」写入云电脑', 'Saved "${node.name}" to Cloud PC'),
        );
        if (!res.savedUnbound && !_syncPromptShownForCurrentRun) {
          _syncPromptShownForCurrentRun = true;
          unawaited(showWorkInitialSyncAllowlistDialog(context, work, node));
        }
      } else if (res.warning != null) {
        toast(context, res.warning!, error: true);
      }
    } finally {
      if (mounted) setState(() => _writingNode = false);
    }
  }

  void _startDeploy() {
    final config = _buildValidatedConfig();
    if (config == null) return;
    final clientProxy = _parseClientProxy(setValidationError: false);

    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(_deploySub?.cancel());
    final deployer = widget.deployerFactory?.call() ?? WorkSshDeployer();
    final work = maybeReadWorkState(context);
    final runAgent = config.agent;
    final runPort = config.effectiveListenPort;
    final runHost = normalizeWorkSshHost(config.host);
    final runSshPort = config.sshPort;
    final hostOverride = config.domain.trim().isNotEmpty ? config.domain.trim() : runHost;

    setState(() {
      _deployer = deployer;
      _deploying = true;
      _cancelling = false;
      _runAgent = runAgent;
      _runPort = runPort;
      _runHost = runHost;
      _runSshPort = runSshPort;
      _pairedNode = null;
      _savedUnbound = false;
      _pendingPairUri = null;
      _writingNode = false;
      _pairWarning = null;
      _syncPromptShownForCurrentRun = false;
      _progress = WorkSshDeployProgress(
        stage: WorkSshDeployStage.connecting,
        progress: 0.05,
        statusText: t('正在连接 $runHost:$runSshPort…', 'Connecting to $runHost:$runSshPort…'),
      );
    });

    final stream = deployer.deploy(
      config,
      hasExistingSecret: (nodeId) => work?.hasLocalSecretForNode(nodeId) ?? false,
      onPairUriReady: (uri, nameOverride) async {
        _pendingPairUri = uri;
        if (!_autoWriteNode || work == null) return;
        final res = await connectOrSaveWorkPairUri(
          work,
          uri,
          nameOverride: nameOverride,
          proxy: clientProxy,
          hostOverride: hostOverride,
          portOverride: runPort,
        );
        _pairedNode = res.node;
        _savedUnbound = res.savedUnbound;
        _pairWarning = res.warning;
        if (res.node != null) {
          _pendingPairUri = null;
        }
      },
    );

    _deploySub = stream.listen(
      (snap) {
        if (!mounted) return;
        setState(() {
          _progress = snap;
          if (_pairedNode == null && snap.extractedPairUri != null && snap.extractedPairUri!.isNotEmpty) {
            _pendingPairUri = snap.extractedPairUri;
          }
          if (snap.isTerminal) {
            _deploying = false;
            _cancelling = false;
          }
        });
        _scrollLogsToBottom();
        if (snap.stage == WorkSshDeployStage.completed) {
          unawaited(HapticFeedback.mediumImpact());
          final paired = _pairedNode;
          if (paired != null) {
            toast(
              context,
              _savedUnbound
                  ? t(
                      '已自动将「${paired.name}」写入云电脑（待放行端口后连接）',
                      'Saved "${paired.name}" to Cloud PC (open port to connect)',
                    )
                  : t('已自动将「${paired.name}」写入云电脑', 'Saved "${paired.name}" to Cloud PC'),
            );
            if (!_savedUnbound && !_syncPromptShownForCurrentRun && work != null) {
              _syncPromptShownForCurrentRun = true;
              unawaited(showWorkInitialSyncAllowlistDialog(context, work, paired));
            }
          } else if (_pendingPairUri != null) {
            toast(
              context,
              t(
                '${runAgent.displayName} 部署完成，点击「一键写入云电脑节点」即可添加',
                '${runAgent.displayName} deployed — tap "Save Node to Cloud PC" to add it',
              ),
            );
          } else {
            toast(
              context,
              t(
                '${runAgent.displayName} 部署完成，请查看日志或前往扫码连接',
                '${runAgent.displayName} deployed — check logs or pair manually',
              ),
            );
          }
        } else if (snap.stage == WorkSshDeployStage.failed) {
          toast(
            context,
            t('部署失败：${snap.error ?? snap.statusText}', 'Deployment failed: ${snap.error ?? snap.statusText}'),
            error: true,
          );
        }
      },
      onError: (Object err) {
        if (!mounted) return;
        setState(() {
          _deploying = false;
          _cancelling = false;
          _progress = WorkSshDeployProgress(
            stage: WorkSshDeployStage.failed,
            progress: _progress?.progress ?? 0,
            statusText: t('部署异常中断', 'Deployment error'),
            logLines: _progress?.logLines ?? const [],
            error: '$err',
          );
        });
      },
      onDone: () {
        if (mounted && (_deploying || _cancelling)) {
          setState(() {
            _deploying = false;
            _cancelling = false;
          });
        }
      },
    );
  }

  void _cancelDeploy() {
    if (_cancelling) return;
    setState(() => _cancelling = true);
    _deployer?.cancel();
    if (_deploySub == null) {
      setState(() {
        _deploying = false;
        _cancelling = false;
      });
    }
  }

  void _scrollLogsToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_logScrollCtrl.hasClients) return;
      final max = _logScrollCtrl.position.maxScrollExtent;
      if (MewMotion.reduceMotion(context)) {
        _logScrollCtrl.jumpTo(max);
      } else {
        unawaited(_logScrollCtrl.animateTo(max, duration: MewMotion.fast, curve: MewMotion.decelerate));
      }
    });
  }

  Future<void> _copyScript(String text, {bool isMain = false, bool isOffline = false}) async {
    await Clipboard.setData(ClipboardData(text: text));
    unawaited(HapticFeedback.lightImpact());
    if (!mounted) return;
    if (isMain) {
      _copiedMainTimer?.cancel();
      setState(() => _copiedMainCmd = true);
      _copiedMainTimer = Timer(const Duration(seconds: 2), () {
        if (mounted) setState(() => _copiedMainCmd = false);
      });
      toast(context, t('已复制一键安装命令，请粘贴到服务器 SSH 终端执行', 'Copied install command — paste in your SSH terminal'));
    } else if (isOffline) {
      _copiedOfflineTimer?.cancel();
      setState(() => _copiedOfflineCmd = true);
      _copiedOfflineTimer = Timer(const Duration(seconds: 2), () {
        if (mounted) setState(() => _copiedOfflineCmd = false);
      });
      toast(context, t('已复制离线安装命令', 'Copied offline install command'));
    } else {
      toast(context, t('已复制命令：$text', 'Copied: $text'));
    }
  }

  void _enterWorkspace() {
    final nav = Navigator.of(context);
    if (nav.canPop()) {
      nav.popUntil((route) => route.isFirst);
    } else {
      nav.pushNamedAndRemoveUntil('/', (_) => false);
    }
  }

  Widget _collapsible(BuildContext context, {required Widget child}) {
    if (MewMotion.reduceMotion(context)) return child;
    return AnimatedSize(
      duration: MewMotion.fast,
      curve: MewMotion.decelerate,
      alignment: Alignment.topCenter,
      child: child,
    );
  }

  List<MewDropdownOption<String>> _mirrorOptions() => [
    for (final preset in workMirrorPresets)
      MewDropdownOption<String>(
        value: preset.prefix,
        label: t(preset.labelZh, preset.labelEn),
        icon: preset.prefix.isEmpty ? Icons.public_rounded : Icons.bolt_rounded,
      ),
    MewDropdownOption<String>(value: '_custom', label: t('自定义镜像前缀', 'Custom mirror prefix'), icon: Icons.link_rounded),
  ];

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final settingsStore = _maybeWatchSettingsStore(context);
    final savedProxies = settingsStore?.value.proxies ?? const <ProxyConfig>[];
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final compactAppBar = screenWidth < 440;
    final horizontalPad = screenWidth >= 700 ? 24.0 : 16.0;

    return PopScope(
      canPop: !_deploying,
      child: Scaffold(
        appBar: AppBar(
          title: Text(t('服务器部署中心', 'Server Deploy Center'), maxLines: 1, overflow: TextOverflow.ellipsis),
          actions: [
            IconButton(
              key: const ValueKey('deploy-appbar-tutorial-btn'),
              tooltip: t('部署教程', 'Deployment guide'),
              icon: const Icon(Icons.menu_book_outlined),
              onPressed: () => openWorkExternalUrl(
                context,
                tutorialUrl,
                errorLabel: t('无法打开部署教程', 'Could not open deployment tutorial'),
              ),
            ),
            if (compactAppBar)
              IconButton(
                key: const ValueKey('deploy-appbar-pair-btn'),
                tooltip: t('连接已有节点', 'Connect node'),
                icon: const Icon(Icons.qr_code_scanner_rounded),
                onPressed: () => Navigator.of(context).pushNamed('/work/pair'),
              )
            else
              TextButton.icon(
                key: const ValueKey('deploy-appbar-pair-btn'),
                onPressed: () => Navigator.of(context).pushNamed('/work/pair'),
                icon: const Icon(Icons.qr_code_scanner_rounded, size: 17),
                label: Text(t('连接已有节点', 'Connect node')),
              ),
            const SizedBox(width: 4),
          ],
        ),
        body: SafeArea(
          top: false,
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 820),
              child: ListView(
                controller: _pageScrollCtrl,
                padding: EdgeInsets.fromLTRB(horizontalPad, 10, horizontalPad, 40),
                children: [
                  _buildStep1AgentSelector(context),
                  const SizedBox(height: 16),
                  _buildStepHeader(context, step: '2', title: t('选择部署方式', 'Choose deployment method')),
                  const SizedBox(height: 10),
                  _buildModeSwitcher(context),
                  const SizedBox(height: 14),
                  if (_portWarning != null && !_advancedExpanded && _mode == WorkDeployMode.ssh) ...[
                    WorkDeployWarningBanner(
                      message: _portWarning!,
                      fixLabel: t('恢复默认端口 (:${_agent.defaultPort})', 'Use :${_agent.defaultPort}'),
                      onFix: _resetDefaultPort,
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (_mode == WorkDeployMode.ssh)
                    _buildSshTab(context, work: work, savedProxies: savedProxies)
                  else
                    _buildManualTab(context, theme: theme, scheme: scheme),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStepHeader(BuildContext context, {required String step, required String title, String? subtitle}) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 22,
          height: 22,
          margin: const EdgeInsets.only(top: 1),
          alignment: Alignment.center,
          decoration: BoxDecoration(color: scheme.primary, shape: BoxShape.circle),
          child: Text(
            step,
            style: TextStyle(color: scheme.onPrimary, fontSize: 12, fontWeight: FontWeight.w800),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
              if (subtitle != null) ...[
                const SizedBox(height: 2),
                Text(subtitle, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildStep1AgentSelector(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final accent = workDeployAgentColor(context, _agent);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildStepHeader(
          context,
          step: '1',
          title: t('选择要部署的 Agent 服务端（单次部署一个隔离实例）', 'Choose Agent server (one isolated instance per run)'),
        ),
        const SizedBox(height: 10),
        _CompactAgentSegmentBar(selectedAgent: _agent, enabled: !_deploying, onSelect: _selectAgent),
        const SizedBox(height: 6),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(
            children: [
              Icon(workDeployAgentIcon(_agent), size: 15, color: accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${_agent.displayName} · :${_agent.defaultPort}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurface, fontWeight: FontWeight.w600),
                ),
              ),
              InkWell(
                key: const ValueKey('deploy-agent-details-toggle'),
                borderRadius: MewRadius.rPill,
                onTap: () => setState(() => _agentDetailsExpanded = !_agentDetailsExpanded),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  child: Text(
                    _agentDetailsExpanded ? t('收起 ▴', 'Hide ▴') : t('详情 ▾', 'Details ▾'),
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700),
                  ),
                ),
              ),
            ],
          ),
        ),
        _collapsible(
          context,
          child: _agentDetailsExpanded ? _AgentDetailsPanel(agent: _agent) : const SizedBox.shrink(),
        ),
      ],
    );
  }

  Widget _buildModeSwitcher(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);

    Widget segment({
      required Key key,
      required WorkDeployMode mode,
      required IconData icon,
      required String label,
      String? badge,
    }) {
      final selected = _mode == mode;
      return Expanded(
        child: Material(
          key: key,
          color: selected ? scheme.primaryContainer : Colors.transparent,
          borderRadius: MewRadius.rSm,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: _deploying ? null : () => setState(() => _mode = mode),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: 16, color: selected ? scheme.onPrimaryContainer : scheme.onSurfaceVariant),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                        color: selected ? scheme.onPrimaryContainer : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  if (badge != null) ...[
                    const SizedBox(width: 4),
                    MewPillBadge(label: badge, compact: true, color: scheme.primary),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 380;
        return Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: MewRadius.rMd,
            border: Border.all(color: mew.cardBorder, width: 0.85),
          ),
          child: Row(
            children: [
              segment(
                key: const ValueKey('deploy-mode-ssh'),
                mode: WorkDeployMode.ssh,
                icon: Icons.rocket_launch_rounded,
                label: compact ? t('SSH 自动', 'SSH Auto') : t('SSH 一键自动部署', 'SSH Auto-Deploy'),
                badge: compact ? null : t('推荐', 'Rec'),
              ),
              const SizedBox(width: 4),
              segment(
                key: const ValueKey('deploy-mode-manual'),
                mode: WorkDeployMode.manual,
                icon: Icons.terminal_rounded,
                label: compact ? t('手动终端', 'Manual CLI') : t('手动终端部署', 'Manual Terminal'),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSshTab(BuildContext context, {required WorkAppState? work, required List<ProxyConfig> savedProxies}) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final matchingNode = _findSameEndpointNode(work);
    final coexistingNode = matchingNode == null ? _findCoexistingOtherAgentNode(work) : null;
    final snap = _progress;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Card 1: SSH Connection Info
        MewCard(
          padding: const EdgeInsets.all(16),
          borderRadius: MewRadius.rLg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  IconBadge(Icons.dns_outlined, color: scheme.primary, size: 32),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      t('SSH 连接信息', 'SSH Connection'),
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              LayoutBuilder(
                builder: (context, constraints) {
                  final wide = constraints.maxWidth >= 420;
                  final hostField = TextField(
                    key: const ValueKey('deploy-ssh-host-field'),
                    controller: _hostCtrl,
                    enabled: !_deploying,
                    autocorrect: false,
                    keyboardType: TextInputType.url,
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                      isDense: true,
                      labelText: t('服务器 IP / 域名', 'Server IP / Host'),
                      hintText: '203.0.113.10',
                      prefixIcon: const Icon(Icons.public_rounded, size: 18),
                    ),
                    onChanged: (_) => setState(() {}),
                  );
                  final sshPortField = TextField(
                    key: const ValueKey('deploy-ssh-port-field'),
                    controller: _sshPortCtrl,
                    enabled: !_deploying,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(isDense: true, labelText: t('SSH 端口', 'SSH Port'), hintText: '22'),
                  );
                  final userField = TextField(
                    key: const ValueKey('deploy-ssh-user-field'),
                    controller: _userCtrl,
                    enabled: !_deploying,
                    autocorrect: false,
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                      isDense: true,
                      labelText: t('用户名', 'Username'),
                      hintText: 'root',
                      prefixIcon: const Icon(Icons.person_outline_rounded, size: 18),
                    ),
                  );
                  final nodeNameField = TextField(
                    key: const ValueKey('deploy-ssh-nodename-field'),
                    controller: _nodeNameCtrl,
                    enabled: !_deploying,
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                      isDense: true,
                      labelText: t('节点名称（可选）', 'Node name (opt)'),
                      hintText: switch (_agent) {
                        WorkDeployAgent.claude => t('东京 Claude', 'Tokyo Claude'),
                        WorkDeployAgent.opencode => t('东京 OpenCode', 'Tokyo OpenCode'),
                        WorkDeployAgent.codex => t('东京 VPS', 'Tokyo VPS'),
                      },
                    ),
                  );

                  if (wide) {
                    return Column(
                      children: [
                        Row(
                          children: [
                            Expanded(flex: 5, child: hostField),
                            const SizedBox(width: 10),
                            Expanded(flex: 2, child: sshPortField),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(child: userField),
                            const SizedBox(width: 10),
                            Expanded(child: nodeNameField),
                          ],
                        ),
                      ],
                    );
                  }
                  return Column(
                    children: [
                      hostField,
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(flex: 2, child: sshPortField),
                          const SizedBox(width: 8),
                          Expanded(flex: 3, child: userField),
                        ],
                      ),
                      const SizedBox(height: 10),
                      nodeNameField,
                    ],
                  );
                },
              ),
              if (matchingNode != null) ...[
                const SizedBox(height: 10),
                Container(
                  key: const ValueKey('deploy-existing-node-banner'),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: 0.08),
                    borderRadius: MewRadius.rSm,
                    border: Border.all(color: scheme.primary.withValues(alpha: 0.25)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.link_rounded, size: 18, color: scheme.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              t(
                                '已存在相同地址节点「${matchingNode.name}」（${matchingNode.endpointLabel}）。若服务端已安装，可直接重新连接而无需重复部署。',
                                'Existing node "${matchingNode.name}" already uses ${matchingNode.endpointLabel}. You can reconnect instead of redeploying.',
                              ),
                              style: theme.textTheme.bodySmall?.copyWith(height: 1.38),
                            ),
                            const SizedBox(height: 4),
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                minimumSize: const Size(0, 30),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: () => Navigator.of(context).pushNamed('/work/pair'),
                              icon: const Icon(Icons.qr_code_scanner_rounded, size: 15),
                              label: Text(t('前往重新连接', 'Reconnect node')),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ] else if (coexistingNode != null) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    color: mew.success.withValues(alpha: 0.10),
                    borderRadius: MewRadius.rSm,
                    border: Border.all(color: mew.success.withValues(alpha: 0.30)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.check_circle_outline_rounded, size: 17, color: mew.success),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          t(
                            '检测到此服务器已连接 ${coexistingNode.deployAgent.displayName}（:${coexistingNode.port}），本次将以独立端口 :$_effectivePort 并存部署 ${_agent.displayName}。',
                            'Detected ${coexistingNode.deployAgent.displayName} (:${coexistingNode.port}) on this host; ${_agent.displayName} will deploy side-by-side on :$_effectivePort.',
                          ),
                          style: theme.textTheme.bodySmall?.copyWith(height: 1.38),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<WorkSshAuthMode>(
                  key: const ValueKey('deploy-ssh-auth-mode'),
                  showSelectedIcon: false,
                  segments: [
                    ButtonSegment(
                      value: WorkSshAuthMode.password,
                      icon: const Icon(Icons.password_rounded, size: 16),
                      label: Text(t('密码', 'Password'), maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                    ButtonSegment(
                      value: WorkSshAuthMode.privateKey,
                      icon: const Icon(Icons.key_rounded, size: 16),
                      label: Text(t('SSH 私钥', 'SSH Key'), maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  ],
                  selected: {_authMode},
                  onSelectionChanged: _deploying
                      ? null
                      : (sel) => setState(() {
                          _authMode = sel.first;
                          _formError = null;
                        }),
                ),
              ),
              const SizedBox(height: 12),
              if (_authMode == WorkSshAuthMode.password)
                TextField(
                  key: const ValueKey('deploy-ssh-password-field'),
                  controller: _passwordCtrl,
                  enabled: !_deploying,
                  obscureText: _obscurePassword,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: t('SSH 登录密码', 'SSH Password'),
                    prefixIcon: const Icon(Icons.lock_outline_rounded, size: 18),
                    suffixIcon: IconButton(
                      tooltip: _obscurePassword ? t('显示', 'Show') : t('隐藏', 'Hide'),
                      icon: Icon(
                        _obscurePassword ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                        size: 19,
                      ),
                      onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                    ),
                  ),
                )
              else ...[
                TextField(
                  key: const ValueKey('deploy-ssh-key-field'),
                  controller: _keyCtrl,
                  enabled: !_deploying,
                  maxLines: 4,
                  minLines: 3,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: t('SSH 私钥（PEM）', 'SSH Private Key (PEM)'),
                    hintText: '-----BEGIN OPENSSH PRIVATE KEY-----',
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('deploy-ssh-import-key-btn'),
                      onPressed: _deploying ? null : _importKey,
                      icon: const Icon(Icons.upload_file_rounded, size: 17),
                      label: Text(t('从文件导入私钥', 'Import key file')),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('deploy-ssh-passphrase-field'),
                  controller: _passphraseCtrl,
                  enabled: !_deploying,
                  obscureText: _obscurePassphrase,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: t('私钥口令（可选）', 'Key passphrase (optional)'),
                    suffixIcon: IconButton(
                      tooltip: _obscurePassphrase ? t('显示', 'Show') : t('隐藏', 'Hide'),
                      icon: Icon(
                        _obscurePassphrase ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                        size: 19,
                      ),
                      onPressed: () => setState(() => _obscurePassphrase = !_obscurePassphrase),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Text(
                t(
                  'SSH 凭据仅在当前部署内存中使用，不会落盘或上传至任何第三方服务器。',
                  'SSH credentials stay strictly in memory during deployment and are never persisted.',
                ),
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Card 2: Collapsible Instance & Deployment Parameters
        MewCard(
          padding: EdgeInsets.zero,
          borderRadius: MewRadius.rLg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                key: const ValueKey('deploy-advanced-toggle'),
                borderRadius: MewRadius.rLg,
                onTap: () => setState(() => _advancedExpanded = !_advancedExpanded),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
                  child: Row(
                    children: [
                      IconBadge(Icons.tune_rounded, color: scheme.secondary, size: 32),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              t('实例与部署参数', 'Instance & Deploy Options'),
                              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 4),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: [
                                MewPillBadge(
                                  label: t(
                                    '端口 $_effectivePort · ${_mirrorSummaryLabel()}',
                                    'Port $_effectivePort · ${_mirrorSummaryLabel()}',
                                  ),
                                  compact: true,
                                  color: workDeployAgentColor(context, _agent),
                                ),
                                if (_withDocker) MewPillBadge(label: 'Docker', compact: true, color: scheme.primary),
                                if (_withDevTools)
                                  MewPillBadge(label: t('开发工具链', 'DevTools'), compact: true, color: scheme.secondary),
                                if (_proxyCtrl.text.trim().isNotEmpty)
                                  MewPillBadge(
                                    label: t('${_proxyProtocol.label} 代理', '${_proxyProtocol.label} Proxy'),
                                    compact: true,
                                    color: scheme.tertiary,
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        _advancedExpanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
              _collapsible(
                context,
                child: _advancedExpanded
                    ? Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Divider(height: 1),
                            const SizedBox(height: 12),
                            _buildSharedParamsFields(context, includeProxyAndOffline: true, savedProxies: savedProxies),
                          ],
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        ),

        const SizedBox(height: 10),
        MewCard(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          borderRadius: MewRadius.rMd,
          child: SwitchListTile.adaptive(
            key: const ValueKey('deploy-auto-write-node-toggle'),
            dense: true,
            value: _autoWriteNode,
            onChanged: _deploying ? null : (v) => setState(() => _autoWriteNode = v),
            title: Text(
              t('部署完成后自动写入云电脑节点', 'Auto-save node to Cloud PC after deploy'),
              style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              t(
                '自动完成 HTTPS 配对；若防火墙拦截端口则先保存节点配置',
                'Auto-pairs via HTTPS; falls back to saving config if firewall blocks port',
              ),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.3),
            ),
          ),
        ),
        if (_formError != null) ...[
          const SizedBox(height: 10),
          Text(_formError!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
        ],
        const SizedBox(height: 12),

        // Primary Deploy CTA (or Cancel while running)
        if (_deploying)
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              key: const ValueKey('deploy-ssh-cancel-btn'),
              onPressed: _cancelling ? null : _cancelDeploy,
              icon: _cancelling
                  ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.stop_circle_outlined, size: 18),
              label: Text(_cancelling ? t('正在取消…', 'Cancelling…') : t('取消部署', 'Cancel deploy')),
            ),
          )
        else
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              key: const ValueKey('deploy-ssh-start-btn'),
              onPressed: _startDeploy,
              style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14)),
              icon: const Icon(Icons.rocket_launch_rounded, size: 18),
              label: Text(
                t(
                  '开始自动部署 ${_agent.displayName} (:$_effectivePort)',
                  'Auto-Deploy ${_agent.displayName} (:$_effectivePort)',
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),

        // Live Progress Stepper + Terminal Console
        if (snap != null) ...[const SizedBox(height: 16), _buildDeployProgressCard(context, snap)],
      ],
    );
  }

  Widget _buildSharedParamsFields(
    BuildContext context, {
    required bool includeProxyAndOffline,
    List<ProxyConfig> savedProxies = const [],
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final selectedMirrorValue = _useCustomMirror
        ? '_custom'
        : (workMirrorPresets.any((p) => p.prefix == _mirrorPrefix) ? _mirrorPrefix : '_custom');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final listenField = TextField(
              key: const ValueKey('deploy-listen-port-field'),
              controller: _listenPortCtrl,
              enabled: !_deploying,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              decoration: InputDecoration(
                isDense: true,
                labelText: t('监听端口', 'Listen port'),
                hintText: '${_agent.defaultPort}',
              ),
              onChanged: (raw) => setState(() {
                final parsed = int.tryParse(raw.trim());
                _portManuallyCustomized = parsed != null && parsed != _agent.defaultPort;
              }),
            );
            final domainField = TextField(
              key: const ValueKey('deploy-domain-field'),
              controller: _domainCtrl,
              enabled: !_deploying,
              autocorrect: false,
              decoration: InputDecoration(
                isDense: true,
                labelText: t('可选域名', 'Domain (optional)'),
                hintText: 'work.example.com',
              ),
              onChanged: (_) => setState(() {}),
            );
            if (constraints.maxWidth >= 340) {
              return Row(
                children: [
                  SizedBox(width: 112, child: listenField),
                  const SizedBox(width: 10),
                  Expanded(child: domainField),
                ],
              );
            }
            return Column(children: [listenField, const SizedBox(height: 10), domainField]);
          },
        ),
        if (_portManuallyCustomized && _effectivePort != _agent.defaultPort) ...[
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: ActionChip(
              key: const ValueKey('deploy-reset-port-btn'),
              visualDensity: VisualDensity.compact,
              avatar: const Icon(Icons.restore_rounded, size: 15),
              label: Text(t('恢复默认端口 (:${_agent.defaultPort})', 'Reset default (:${_agent.defaultPort})')),
              onPressed: _deploying ? null : _resetDefaultPort,
            ),
          ),
        ],
        if (_portWarning != null) ...[
          const SizedBox(height: 8),
          WorkDeployWarningBanner(
            message: _portWarning!,
            fixLabel: t('改用 :${_agent.defaultPort}', 'Use :${_agent.defaultPort}'),
            onFix: _resetDefaultPort,
          ),
        ],
        const SizedBox(height: 10),
        MewDropdownField<String>(
          key: const ValueKey('deploy-mirror-dropdown'),
          labelText: t('GitHub 镜像源 / 下载加速', 'GitHub mirror preset'),
          leadingIcon: Icons.cloud_download_outlined,
          value: selectedMirrorValue,
          options: _mirrorOptions(),
          onChanged: _deploying
              ? (_) {}
              : (value) => setState(() {
                  if (value == '_custom') {
                    _useCustomMirror = true;
                  } else {
                    _useCustomMirror = false;
                    _mirrorPrefix = value;
                  }
                }),
        ),
        if (_useCustomMirror) ...[
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('deploy-custom-mirror-field'),
            controller: _customMirrorCtrl,
            enabled: !_deploying,
            autocorrect: false,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(
              isDense: true,
              labelText: t('自定义镜像前缀 URL', 'Custom mirror prefix URL'),
              hintText: 'https://mirror.example.com/',
            ),
            onChanged: (_) => setState(() {}),
          ),
        ],
        if (includeProxyAndOffline) ...[
          const SizedBox(height: 10),
          ClientProxyInputSection(
            fieldKey: const ValueKey('deploy-proxy-field'),
            protocol: _proxyProtocol,
            onProtocolChanged: _onProxyProtocolChanged,
            controller: _proxyCtrl,
            enabled: !_deploying,
            labelText: t('客户端代理（HTTP / SOCKS5，可选）', 'Client proxy (HTTP / SOCKS5, opt)'),
            errorText: _proxyError,
            savedProxies: savedProxies,
            onChanged: (_) => _parseClientProxy(),
            onSelectSavedProxy: (p) {
              setState(() {
                _proxyCtrl.text = p.url;
                _proxyProtocol = p.isSocks5 ? ProxyProtocol.socks5 : ProxyProtocol.http;
              });
              _parseClientProxy();
            },
            helperText: t(
              '用于部署完成后自动配对节点时的手机端 HTTPS 握手，支持 HTTP 与 SOCKS5（含认证）。',
              'Used for the app-side HTTPS handshake when auto-pairing after deployment. Supports HTTP and SOCKS5 (with optional auth).',
            ),
          ),
        ],
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilterChip(
              key: const ValueKey('deploy-devtools-toggle'),
              selected: _withDevTools,
              showCheckmark: true,
              avatar: _withDevTools ? null : const Icon(Icons.build_circle_outlined, size: 16),
              label: Text(t('安装开发工具链', 'Install dev toolchain')),
              onSelected: _deploying ? null : (v) => setState(() => _withDevTools = v),
            ),
            FilterChip(
              key: const ValueKey('deploy-docker-toggle'),
              selected: _withDocker,
              showCheckmark: true,
              avatar: _withDocker ? null : const Icon(Icons.shield_outlined, size: 16),
              label: Text(t('启用 Docker 容器隔离', 'Enable Docker isolation')),
              onSelected: _deploying ? null : (v) => setState(() => _withDocker = v),
            ),
          ],
        ),
        if (includeProxyAndOffline) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: MewRadius.rSm,
              border: Border.all(color: MewThemeColors.of(context).cardBorder, width: 0.75),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.inventory_2_outlined, size: 16, color: scheme.onSurfaceVariant),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        t('本地离线拓展包 (.tar.gz，可选)', 'Local offline bundle (.tar.gz, opt)'),
                        style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    OutlinedButton.icon(
                      key: const ValueKey('deploy-pick-offline-bundle-btn'),
                      onPressed: _deploying ? null : _pickOfflineBundle,
                      icon: const Icon(Icons.attach_file_rounded, size: 16),
                      label: Text(
                        _selectedOfflineFileName == null
                            ? t('选择 .tar.gz 文件', 'Pick .tar.gz file')
                            : t('更换拓展包', 'Change bundle'),
                      ),
                    ),
                    if (_selectedOfflineFileName != null)
                      InputChip(
                        label: Text(_selectedOfflineFileName!, maxLines: 1, overflow: TextOverflow.ellipsis),
                        onDeleted: _deploying
                            ? null
                            : () => setState(() {
                                _selectedOfflineFileName = null;
                                _offlineBundleCtrl.text = './MewHub-WorkPack.tar.gz';
                              }),
                      ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  t(
                    'SSH 自动部署通过 GitHub / 镜像源在线拉取安装包；若服务器完全离线，可上传此文件至服务器并使用手动离线命令安装。',
                    'SSH auto-deploy downloads online via GitHub or your mirror; for air-gapped servers, upload the bundle and use the manual offline command.',
                  ),
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.38),
                ),
                if (_selectedOfflineFileName != null) ...[
                  const SizedBox(height: 4),
                  TextButton.icon(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      minimumSize: const Size(0, 30),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: _deploying
                        ? null
                        : () => setState(() {
                            _mode = WorkDeployMode.manual;
                            _offlineExpanded = true;
                          }),
                    icon: const Icon(Icons.terminal_rounded, size: 15),
                    label: Text(t('切换至手动离线安装命令', 'Open manual offline command')),
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildDeployProgressCard(BuildContext context, WorkSshDeployProgress snap) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final isDone = snap.stage == WorkSshDeployStage.completed;
    final isFailed = snap.stage == WorkSshDeployStage.failed;
    final isCancelled = snap.stage == WorkSshDeployStage.cancelled;
    final pct = (snap.progress * 100).round().clamp(0, 100);
    final runAgent = _runAgent ?? _agent;
    final runPort = _runPort ?? _effectivePort;
    final runHost = _runHost ?? normalizeWorkSshHost(_hostCtrl.text);
    final runSshPort = _runSshPort ?? (int.tryParse(_sshPortCtrl.text.trim()) ?? 22);
    final statusColor = isDone ? mew.success : (isFailed ? scheme.error : (isCancelled ? mew.warning : scheme.primary));
    final stages = workSshDeployStages();
    final currentRank = workSshDeployStageRank(snap.stage);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (isDone) ...[_buildSuccessCard(context), const SizedBox(height: 12)],
        MewCard(
          padding: const EdgeInsets.all(14),
          borderRadius: MewRadius.rLg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  IconBadge(
                    isDone
                        ? Icons.check_circle_rounded
                        : (isFailed ? Icons.error_outline_rounded : Icons.terminal_rounded),
                    color: statusColor,
                    size: 34,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          isDone
                              ? t('${runAgent.displayName} 部署已完成', '${runAgent.displayName} Deployment Complete')
                              : isFailed
                              ? t('部署失败', 'Deployment Failed')
                              : isCancelled
                              ? t('部署已取消', 'Deployment Cancelled')
                              : _cancelling
                              ? t('正在取消…', 'Cancelling…')
                              : t(
                                  '正在部署 ${runAgent.displayName} (:$runPort)…',
                                  'Deploying ${runAgent.displayName} (:$runPort)…',
                                ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        Text(
                          '$runHost:$runSshPort · ${runAgent.systemdUnit}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontFamily: 'monospace',
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Text(
                    '$pct%',
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: statusColor,
                      fontWeight: FontWeight.w800,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: MewRadius.rPill,
                child: LinearProgressIndicator(
                  value: _deploying && snap.progress <= 0.05 ? null : snap.progress,
                  minHeight: 7,
                  color: statusColor,
                  backgroundColor: scheme.surfaceContainerHighest,
                ),
              ),
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: MewRadius.rMd,
                  border: Border.all(color: mew.cardBorder, width: 0.85),
                ),
                child: Column(
                  children: [
                    for (var i = 0; i < stages.length; i++) ...[
                      if (i > 0) const SizedBox(height: 7),
                      WorkDeployStageRow(
                        label: t(stages[i].$2, stages[i].$3),
                        completed: isDone || currentRank > i,
                        active: !isDone && !isFailed && !isCancelled && currentRank == i,
                        failed: isFailed && currentRank == i,
                      ),
                    ],
                  ],
                ),
              ),
              if (isFailed && snap.error != null && snap.error!.isNotEmpty) ...[
                const SizedBox(height: 10),
                WorkDeployErrorBox(message: snap.error!),
              ],
              const SizedBox(height: 10),
              WorkDarkTerminalBox(
                title: t('实时安装日志', 'Live install output'),
                lines: snap.logLines,
                scrollController: _logScrollCtrl,
                height: 230,
                emptyText: snap.statusText,
                onCopy: () => unawaited(copyText(context, snap.logLines.join('\n'))),
              ),
              if (isFailed || isCancelled) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => setState(() {
                          _progress = null;
                          _runAgent = null;
                          _runPort = null;
                          _runHost = null;
                          _runSshPort = null;
                        }),
                        icon: const Icon(Icons.close_rounded, size: 17),
                        label: Text(t('收起日志', 'Dismiss')),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _startDeploy,
                        icon: const Icon(Icons.refresh_rounded, size: 18),
                        label: Text(t('重试部署', 'Retry')),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSuccessCard(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final node = _pairedNode;
    final pendingUri = _pendingPairUri;
    final runAgent = _runAgent ?? _agent;
    final runPort = _runPort ?? _effectivePort;
    final runHost = _runHost ?? normalizeWorkSshHost(_hostCtrl.text);
    final otherAgents = WorkDeployAgent.values.where((a) => a != runAgent).toList();
    final endpoint = node?.endpointLabel ?? '$runHost:$runPort';
    final fp = node?.shortFingerprint ?? '';
    final accent = node != null && _savedUnbound ? mew.warning : mew.success;

    Widget summaryRow(String label, Widget value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 84,
            child: Text(label, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
          ),
          const SizedBox(width: 8),
          Expanded(child: value),
        ],
      ),
    );

    return Container(
      key: const ValueKey('deploy-success-card'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.10),
        borderRadius: MewRadius.rLg,
        border: Border.all(color: accent.withValues(alpha: 0.42)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                node != null && _savedUnbound ? Icons.cloud_done_outlined : Icons.verified_rounded,
                color: accent,
                size: 22,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  node != null
                      ? (_savedUnbound
                            ? t('部署完成并已写入云电脑（待放行端口）', 'Deployed & Saved (Open Port to Connect)')
                            : t('部署完成并已自动连接', 'Deployed & Auto-Paired'))
                      : t('服务端部署已完成', 'Server Deployment Complete'),
                  style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700, color: accent),
                ),
              ),
            ],
          ),
          if (node == null && pendingUri != null) ...[
            const SizedBox(height: 12),
            WorkOneClickWriteNodeCard(
              buttonKey: const ValueKey('deploy-one-click-write-node-btn'),
              pairUri: pendingUri,
              fallbackAgent: runAgent,
              fallbackHost: runHost,
              fallbackPort: runPort,
              fallbackName: _nodeNameCtrl.text.trim(),
              writing: _writingNode,
              onWrite: _handleOneClickWriteNode,
            ),
          ] else ...[
            const SizedBox(height: 12),
            summaryRow(
              t('节点名称', 'Node'),
              Text(
                node?.name ?? (_nodeNameCtrl.text.trim().isNotEmpty ? _nodeNameCtrl.text.trim() : runAgent.displayName),
                style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            summaryRow(
              'Agent',
              Align(
                alignment: Alignment.centerLeft,
                child: WorkDeployAgentBadge(agent: node?.deployAgent ?? runAgent, compact: true),
              ),
            ),
            summaryRow(
              t('访问端点', 'Endpoint'),
              Text(
                endpoint,
                style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace', fontWeight: FontWeight.w600),
              ),
            ),
            if (fp.isNotEmpty)
              summaryRow(
                t('TLS 短指纹', 'TLS pin'),
                Text(
                  fp,
                  style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace', fontWeight: FontWeight.w600),
                ),
              ),
            if (node != null && !_savedUnbound) ...[
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerLeft,
                child: MewPillBadge(
                  key: const ValueKey('deploy-written-badge'),
                  label: t('已写入云电脑', 'Saved to Cloud PC'),
                  icon: Icons.check_circle_rounded,
                  color: mew.success,
                  compact: true,
                ),
              ),
            ],
          ],
          if (_pairWarning != null) ...[
            const SizedBox(height: 8),
            WorkDeployWarningBanner(
              message: _pairWarning!,
              fixLabel: t('手动扫码 / 密钥连接', 'Pair manually via QR / secret'),
              onFix: () => Navigator.of(context).pushNamed('/work/pair'),
            ),
          ],
          const SizedBox(height: 14),
          if (node == null && pendingUri != null)
            OutlinedButton.icon(
              key: const ValueKey('deploy-enter-workspace-btn'),
              onPressed: _enterWorkspace,
              icon: const Icon(Icons.arrow_forward_rounded, size: 18),
              label: Text(t('进入工作台', 'Enter Workspace')),
            )
          else
            FilledButton.icon(
              key: const ValueKey('deploy-enter-workspace-btn'),
              onPressed: _enterWorkspace,
              icon: const Icon(Icons.arrow_forward_rounded, size: 18),
              label: Text(t('进入工作台', 'Enter Workspace')),
            ),
          for (var i = 0; i < otherAgents.length; i++) ...[
            const SizedBox(height: 8),
            FilledButton.tonalIcon(
              key: i == 0
                  ? const ValueKey('deploy-continue-other-agent-btn')
                  : ValueKey('deploy-continue-agent-${otherAgents[i].wire}-btn'),
              onPressed: () => _continueWithAgent(otherAgents[i]),
              icon: Icon(
                workDeployAgentIcon(otherAgents[i]),
                size: 18,
                color: workDeployAgentColor(context, otherAgents[i]),
              ),
              label: Text(
                t(
                  '在此服务器继续部署 ${otherAgents[i].displayName} (:${otherAgents[i].defaultPort})',
                  'Deploy ${otherAgents[i].displayName} (:${otherAgents[i].defaultPort}) on this server',
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
          if (node == null && pendingUri == null && _pairWarning == null) ...[
            const SizedBox(height: 6),
            TextButton.icon(
              onPressed: () => Navigator.of(context).pushNamed('/work/pair'),
              icon: const Icon(Icons.qr_code_scanner_rounded, size: 16),
              label: Text(t('手动扫码 / 密钥连接', 'Pair manually via QR / secret')),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildManualTab(BuildContext context, {required ThemeData theme, required ColorScheme scheme}) {
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final cmd = _installCommand;
    final offlineCmd = _offlineCommand;
    final ctlItems = _quickCtlItemsFor(_agent);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Card 1: Parameter Customizer
        MewCard(
          padding: const EdgeInsets.all(16),
          borderRadius: MewRadius.rLg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  IconBadge(Icons.tune_rounded, color: workDeployAgentColor(context, _agent), size: 32),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      t('安装参数定制', 'Customize Install Options'),
                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _buildSharedParamsFields(context, includeProxyAndOffline: false),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Card 2: One-line script
        MewCard(
          padding: const EdgeInsets.all(16),
          borderRadius: MewRadius.rLg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    t('一键安装命令', 'One-line Install Command'),
                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  WorkDeployAgentBadge(agent: _agent, compact: true, showPort: false),
                  MewPillBadge(label: ':$_effectivePort', compact: true, color: workDeployAgentColor(context, _agent)),
                ],
              ),
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: mew.codeSurface,
                  borderRadius: MewRadius.rMd,
                  border: Border.all(color: mew.cardBorder.withValues(alpha: dark ? 0.9 : 0.85), width: 0.85),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          'bash',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            t('支持 Ubuntu / Debian / macOS / WSL2', 'Ubuntu / Debian / macOS / WSL2'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.end,
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant.withValues(alpha: 0.82),
                              fontSize: 10.5,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SelectableText(
                        cmd,
                        key: const ValueKey('deploy-manual-command-text'),
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontFamilyFallback: const ['Menlo', 'Courier'],
                          fontSize: 12.5,
                          height: 1.45,
                          color: mew.inlineCode,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  key: const ValueKey('deploy-manual-copy-btn'),
                  onPressed: () => unawaited(_copyScript(cmd, isMain: true)),
                  icon: Icon(_copiedMainCmd ? Icons.check_rounded : Icons.copy_rounded, size: 18),
                  label: Text(
                    _copiedMainCmd
                        ? t('已复制安装命令', 'Install command copied')
                        : t('一键复制 ${_agent.displayName} 安装命令', 'Copy ${_agent.displayName} install command'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: () => openWorkExternalUrl(context, tutorialUrl),
                    icon: const Icon(Icons.menu_book_outlined, size: 16),
                    label: Text(t('部署教程', 'Docs')),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => openWorkExternalUrl(context, repoUrl),
                    icon: const Icon(Icons.code_rounded, size: 16),
                    label: Text(t('GitHub 仓库', 'GitHub Repo')),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => openWorkExternalUrl(context, releasesUrl),
                    icon: const Icon(Icons.inventory_2_outlined, size: 16),
                    label: Text(t('Release 拓展包', 'Releases')),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Collapsible Card 3: Offline Bundle Install Command
        MewCard(
          padding: EdgeInsets.zero,
          borderRadius: MewRadius.rLg,
          child: Column(
            children: [
              InkWell(
                key: const ValueKey('deploy-offline-toggle'),
                borderRadius: MewRadius.rLg,
                onTap: () => setState(() => _offlineExpanded = !_offlineExpanded),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 13, 12, 13),
                  child: Row(
                    children: [
                      Icon(Icons.inventory_2_outlined, size: 18, color: scheme.onSurfaceVariant),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          t('离线拓展包安装命令', 'Offline Bundle Install Command'),
                          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      Icon(
                        _offlineExpanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
              _collapsible(
                context,
                child: _offlineExpanded
                    ? Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const Divider(height: 1),
                            const SizedBox(height: 12),
                            Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    controller: _offlineBundleCtrl,
                                    autocorrect: false,
                                    decoration: InputDecoration(
                                      isDense: true,
                                      labelText: t('服务器上的拓展包路径', 'Bundle path on server'),
                                      hintText: './MewHub-WorkPack.tar.gz',
                                    ),
                                    onChanged: (_) => setState(() {}),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                OutlinedButton(onPressed: _pickOfflineBundle, child: Text(t('选取文件', 'Pick'))),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Container(
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: mew.codeSurface,
                                borderRadius: MewRadius.rSm,
                                border: Border.all(color: mew.subtleBorder, width: 0.75),
                              ),
                              child: SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: SelectableText(
                                  offlineCmd,
                                  key: const ValueKey('deploy-offline-command-text'),
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 12,
                                    color: mew.inlineCode,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 8),
                            OutlinedButton.icon(
                              onPressed: () => unawaited(_copyScript(offlineCmd, isOffline: true)),
                              icon: Icon(_copiedOfflineCmd ? Icons.check_rounded : Icons.copy_rounded, size: 17),
                              label: Text(
                                _copiedOfflineCmd ? t('已复制离线命令', 'Copied') : t('复制离线安装命令', 'Copy offline command'),
                              ),
                            ),
                          ],
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Collapsible Card 4: Ops Cheat Sheet
        MewCard(
          padding: EdgeInsets.zero,
          borderRadius: MewRadius.rLg,
          child: Column(
            children: [
              InkWell(
                key: const ValueKey('deploy-cheatsheet-toggle'),
                borderRadius: MewRadius.rLg,
                onTap: () => setState(() => _cheatSheetExpanded = !_cheatSheetExpanded),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 13, 12, 13),
                  child: Row(
                    children: [
                      Icon(Icons.terminal_outlined, size: 18, color: scheme.onSurfaceVariant),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _agent == WorkDeployAgent.codex
                              ? t('常用运维指令（mewhubctl）', 'Ops Cheat Sheet (mewhubctl)')
                              : t(
                                  '常用运维指令（mewhubctl --agent ${_agent.wire}）',
                                  'Ops Cheat Sheet (mewhubctl --agent ${_agent.wire})',
                                ),
                          style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      Icon(
                        _cheatSheetExpanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                  ),
                ),
              ),
              _collapsible(
                context,
                child: _cheatSheetExpanded
                    ? Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const Divider(height: 1),
                            const SizedBox(height: 10),
                            if (_agent != WorkDeployAgent.codex) ...[
                              Text(
                                t(
                                  '提示：服务器已自动创建快捷别名 mewhubctl-${_agent.wire}，等效于 mewhubctl --agent ${_agent.wire}。',
                                  'Tip: mewhubctl-${_agent.wire} is installed as an alias for mewhubctl --agent ${_agent.wire}.',
                                ),
                                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                              ),
                              const SizedBox(height: 8),
                            ],
                            for (final item in ctlItems)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  decoration: BoxDecoration(
                                    color: mew.codeSurface,
                                    borderRadius: MewRadius.rXs,
                                    border: Border.all(color: mew.subtleBorder, width: 0.75),
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              item.command,
                                              style: TextStyle(
                                                fontFamily: 'monospace',
                                                fontSize: 12,
                                                fontWeight: FontWeight.w700,
                                                color: scheme.onSurface,
                                              ),
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              t(item.labelZh, item.labelEn),
                                              style: theme.textTheme.labelSmall?.copyWith(
                                                color: scheme.onSurfaceVariant,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      IconButton(
                                        tooltip: t('复制命令', 'Copy'),
                                        visualDensity: VisualDensity.compact,
                                        icon: const Icon(Icons.copy_rounded, size: 17),
                                        onPressed: () => unawaited(_copyScript(item.command)),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            Align(
                              alignment: Alignment.centerRight,
                              child: TextButton.icon(
                                onPressed: () =>
                                    unawaited(_copyScript(buildManagementCommandsCheatSheet(agent: _agent))),
                                icon: const Icon(Icons.copy_all_rounded, size: 17),
                                label: Text(t('复制完整速查表', 'Copy full cheat sheet')),
                              ),
                            ),
                          ],
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Bottom CTA card -> /work/pair
        Material(
          key: const ValueKey('deploy-goto-pair-btn'),
          color: scheme.primaryContainer.withValues(alpha: dark ? 0.35 : 0.55),
          shape: RoundedRectangleBorder(
            borderRadius: MewRadius.rLg,
            side: BorderSide(color: scheme.primary.withValues(alpha: 0.32)),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => Navigator.of(context).pushNamed('/work/pair'),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  IconBadge(Icons.qr_code_scanner_rounded, color: scheme.primary, size: 36),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          t('已在终端完成安装？前往扫码 / 密钥连接 →', 'Installed in terminal? Pair via QR / Secret →'),
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: scheme.onSurface,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          t(
                            '粘贴 mewhub://pair/v1 链接或扫描二维码快速绑定该节点。',
                            'Paste a mewhub://pair/v1 URI or scan the terminal QR code to bind.',
                          ),
                          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _CompactAgentSegmentBar extends StatelessWidget {
  const _CompactAgentSegmentBar({required this.selectedAgent, required this.enabled, required this.onSelect});

  final WorkDeployAgent selectedAgent;
  final bool enabled;
  final ValueChanged<WorkDeployAgent> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;

    return LayoutBuilder(
      builder: (context, constraints) {
        final veryNarrow = constraints.maxWidth < 360;
        return Container(
          padding: const EdgeInsets.all(4),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: MewRadius.rMd,
            border: Border.all(color: mew.cardBorder, width: 0.85),
          ),
          child: Row(
            children: [
              for (var i = 0; i < WorkDeployAgent.values.length; i++) ...[
                if (i > 0) const SizedBox(width: 4),
                Expanded(
                  child: _CompactAgentSegment(
                    key: ValueKey('deploy-agent-${WorkDeployAgent.values[i].wire}-card'),
                    agent: WorkDeployAgent.values[i],
                    selected: WorkDeployAgent.values[i] == selectedAgent,
                    veryNarrow: veryNarrow,
                    dark: dark,
                    onTap: enabled ? () => onSelect(WorkDeployAgent.values[i]) : null,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _CompactAgentSegment extends StatelessWidget {
  const _CompactAgentSegment({
    super.key,
    required this.agent,
    required this.selected,
    required this.veryNarrow,
    required this.dark,
    required this.onTap,
  });

  final WorkDeployAgent agent;
  final bool selected;
  final bool veryNarrow;
  final bool dark;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final accent = workDeployAgentColor(context, agent);
    final shortLabel = switch (agent) {
      WorkDeployAgent.codex => veryNarrow ? 'Codex' : agent.displayName,
      WorkDeployAgent.claude => veryNarrow ? 'Claude' : agent.displayName,
      WorkDeployAgent.opencode => agent.displayName,
    };

    return Material(
      color: selected ? accent.withValues(alpha: dark ? 0.22 : 0.12) : Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: MewRadius.rSm,
        side: BorderSide(color: selected ? accent.withValues(alpha: 0.85) : Colors.transparent, width: 1.25),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: veryNarrow ? 4 : 6, vertical: 7),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (!veryNarrow) ...[
                    Icon(workDeployAgentIcon(agent), size: 14, color: selected ? accent : scheme.onSurfaceVariant),
                    const SizedBox(width: 4),
                  ],
                  Flexible(
                    child: Text(
                      shortLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontSize: veryNarrow ? 11.2 : 12,
                        fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                        color: selected ? accent : scheme.onSurface,
                        height: 1.15,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 2),
              Text(
                ':${agent.defaultPort}',
                maxLines: 1,
                style: theme.textTheme.labelSmall?.copyWith(
                  fontFamily: 'monospace',
                  fontFamilyFallback: const ['Menlo', 'Courier'],
                  fontSize: 10.2,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected ? accent : scheme.onSurfaceVariant,
                  height: 1.1,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AgentDetailsPanel extends StatelessWidget {
  const _AgentDetailsPanel({required this.agent});

  final WorkDeployAgent agent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final accent = workDeployAgentColor(context, agent);
    final cliDesc = switch (agent) {
      WorkDeployAgent.codex => t(
        '内置 OpenAI Codex CLI 编程智能体，适合标准多文件研发与审阅。',
        'Built-in OpenAI Codex CLI coding agent for multi-file engineering.',
      ),
      WorkDeployAgent.claude => t(
        '内置 Anthropic Claude Code CLI（自动安装 Node.js 22+ 与 @anthropic-ai/claude-code）。',
        'Built-in Anthropic Claude Code CLI (auto-installs Node.js 22+ & @anthropic-ai/claude-code).',
      ),
      WorkDeployAgent.opencode => t(
        '内置 OpenCode CLI（自动安装 Node.js 22+ 与 @opencode/cli，零泄漏 Vault Bridge 鉴权）。',
        'Built-in OpenCode CLI (auto-installs Node.js 22+ & @opencode/cli with zero-leak Vault Bridge).',
      ),
    };

    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: MewRadius.rSm,
        border: Border.all(color: mew.cardBorder, width: 0.85),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              MewPillBadge(label: ':${agent.defaultPort} / :${agent.safePort}', compact: true, color: accent),
              MewPillBadge(label: agent.defaultHomeRoot, compact: true, color: scheme.onSurfaceVariant),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            agent.systemdUnit,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(fontFamily: 'monospace', color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          Text(cliDesc, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurface, height: 1.4)),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.info_outline_rounded, size: 15, color: scheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  t(
                    '单次部署仅安装所选的一个 Agent（独立端口、目录与守护进程，互不覆盖）。如需在同一台服务器并存 Codex CLI（:8443）、Claude Code（:8445）与 OpenCode（:8447），可分别选择后连续部署。',
                    'Each run installs only the selected agent with its own port, directory, and daemon. To coexist Codex CLI (:8443), Claude Code (:8445), and OpenCode (:8447) on one host, deploy once per agent.',
                  ),
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
