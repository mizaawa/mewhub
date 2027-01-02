import 'dart:convert';
import 'dart:typed_data';

import '../ai/provider_config.dart';
import '../core/net.dart';
import '../core/util.dart';
import '../data/settings.dart';
import 'work_crypto.dart';

/// Top-level workspace mode in MewHub 2.0.
enum AppWorkspaceMode { chat, work }

/// Unified four-level command / action risk classification.
enum WorkRiskLevel {
  l0('L0'),
  l1('L1'),
  l2('L2'),
  l3('L3');

  const WorkRiskLevel(this.wire);
  final String wire;

  static WorkRiskLevel fromWire(Object? value, [WorkRiskLevel fallback = WorkRiskLevel.l1]) {
    final s = asStr(value).trim().toUpperCase();
    return switch (s) {
      'L0' || 'SAFE' || 'READONLY' => WorkRiskLevel.l0,
      'L1' || 'STANDARD' => WorkRiskLevel.l1,
      'L2' || 'NETWORK' || 'ELEVATED' => WorkRiskLevel.l2,
      'L3' || 'HIGH' || 'CRITICAL' || 'DESTRUCTIVE' => WorkRiskLevel.l3,
      _ => fallback,
    };
  }
}

/// Approval policy controlling when remote actions prompt the user.
enum WorkApprovalPolicy {
  plan('plan'),
  ask('ask'),
  sandboxAuto('sandbox_auto'),
  fullBypass('full_bypass');

  const WorkApprovalPolicy(this.wire);
  final String wire;

  static WorkApprovalPolicy fromWire(Object? value, [WorkApprovalPolicy fallback = WorkApprovalPolicy.ask]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'plan' => WorkApprovalPolicy.plan,
      'ask' || 'on-request' || 'granular' => WorkApprovalPolicy.ask,
      'sandbox_auto' || 'sandboxauto' || 'auto' => WorkApprovalPolicy.sandboxAuto,
      'full_bypass' ||
      'fullbypass' ||
      'never' ||
      'full_access' ||
      'yolo' ||
      'danger_full_access' => WorkApprovalPolicy.fullBypass,
      _ => fallback,
    };
  }
}

/// Unified model reasoning effort and execution mode level forwarded to the remote daemon and bridge.
enum WorkReasoningEffort {
  low('low'),
  medium('medium'),
  high('high'),
  xhigh('xhigh'),
  max('max'),
  persistent('persistent'),
  ultra('ultra');

  const WorkReasoningEffort(this.wire);
  final String wire;

  String get label => switch (this) {
    low => 'Low',
    medium => 'Medium',
    high => 'High',
    xhigh => 'xHigh',
    max => 'Max',
    persistent => 'Persistent',
    ultra => '✦ Ultra',
  };

  String get labelZh => label;

  String get labelEn => label;

  String get descZh => switch (this) {
    low => '低 · 快速响应',
    medium => '中 · 均衡',
    high => '高 · 默认推荐',
    xhigh => '超高 · 深度推理',
    max => '极限 · 最强单智能体',
    persistent => '持久 · 超长自主深思',
    ultra => 'Ultra · 多智能体协作',
  };

  String get descEn => switch (this) {
    low => 'Low · Fast responses',
    medium => 'Medium · Balanced',
    high => 'High · Recommended default',
    xhigh => 'xHigh · Deep reasoning',
    max => 'Max · Strongest single agent',
    persistent => 'Persistent · Long-horizon deep reasoning',
    ultra => 'Ultra · Multi-agent collaboration',
  };

  bool get isUltra => this == WorkReasoningEffort.ultra;

  WorkExecutionTier get impliedExecutionTier => isUltra ? WorkExecutionTier.ultra : WorkExecutionTier.standard;

  static WorkReasoningEffort effective(WorkReasoningEffort effort, WorkExecutionTier tier) =>
      tier == WorkExecutionTier.ultra ? WorkReasoningEffort.ultra : effort;

  static WorkReasoningEffort displayEffortForEngine(
    WorkReasoningEffort effort,
    WorkExecutionTier tier,
    String? engineId,
  ) {
    if (WorkCodingEngine.resolve(engineId).supportsNativeUltraEffort) {
      return tier == WorkExecutionTier.ultra ? WorkReasoningEffort.ultra : effort;
    }
    return effort == WorkReasoningEffort.ultra ? WorkReasoningEffort.high : effort;
  }

  static List<WorkReasoningEffort> availableEffortsFor({
    required String? engineId,
    String modelId = '',
    String modelDisplayName = '',
    Iterable<String>? configuredModelLevels,
  }) {
    final engine = WorkCodingEngine.resolve(engineId);
    final isGpt = isGptModelName(modelId, modelDisplayName);
    final List<WorkReasoningEffort> base;
    if (configuredModelLevels != null && configuredModelLevels.isNotEmpty) {
      final normalized = configuredModelLevels.map((e) => e.trim().toLowerCase()).toSet();
      const ordered = [
        WorkReasoningEffort.low,
        WorkReasoningEffort.medium,
        WorkReasoningEffort.high,
        WorkReasoningEffort.xhigh,
        WorkReasoningEffort.max,
        WorkReasoningEffort.persistent,
      ];
      final filtered = [
        for (final level in ordered)
          if (normalized.contains(level.wire) && (level != WorkReasoningEffort.persistent || isGpt)) level,
      ];
      base = filtered.isEmpty
          ? [WorkReasoningEffort.low, WorkReasoningEffort.medium, WorkReasoningEffort.high, WorkReasoningEffort.xhigh]
          : filtered;
    } else {
      final includePersistent = (engine.isCodex && (modelId.trim().isEmpty || isGpt)) || (!engine.isCodex && isGpt);
      base = [
        WorkReasoningEffort.low,
        WorkReasoningEffort.medium,
        WorkReasoningEffort.high,
        WorkReasoningEffort.xhigh,
        WorkReasoningEffort.max,
        if (includePersistent) WorkReasoningEffort.persistent,
      ];
    }
    return [...base, if (engine.supportsNativeUltraEffort) WorkReasoningEffort.ultra];
  }

  static WorkReasoningEffort fromWire(Object? value, [WorkReasoningEffort fallback = WorkReasoningEffort.high]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'none' || 'off' || 'disabled' || 'minimal' || 'min' || 'low' => WorkReasoningEffort.low,
      'medium' || 'med' || 'middle' || 'moddle' => WorkReasoningEffort.medium,
      'high' => WorkReasoningEffort.high,
      'xhigh' || 'x_high' => WorkReasoningEffort.xhigh,
      'max' => WorkReasoningEffort.max,
      'persistent' || 'persist' => WorkReasoningEffort.persistent,
      'ultra' => WorkReasoningEffort.ultra,
      _ => fallback,
    };
  }
}

/// Session execution tier selecting single-agent standard mode vs multi-agent ultra mode.
enum WorkExecutionTier {
  standard('standard'),
  ultra('ultra');

  const WorkExecutionTier(this.wire);
  final String wire;

  String get labelZh => switch (this) {
    standard => '标准',
    ultra => 'Ultra 多智能体',
  };

  String get labelEn => switch (this) {
    standard => 'Standard',
    ultra => 'Ultra Multi-Agent',
  };

  static WorkExecutionTier fromWire(Object? value, [WorkExecutionTier fallback = WorkExecutionTier.standard]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'ultra' || 'multi_agent' || 'multiagent' => WorkExecutionTier.ultra,
      'standard' || 'default' => WorkExecutionTier.standard,
      _ => fallback,
    };
  }
}

/// Immutable descriptor for a built-in or custom remote coding agent engine.
class WorkCodingEngine {
  const WorkCodingEngine({
    required this.id,
    required this.shortName,
    required this.displayName,
    required this.available,
    required this.comingSoon,
    required this.descZh,
    required this.descEn,
  });

  final String id;
  final String shortName;
  final String displayName;
  final bool available;
  final bool comingSoon;
  final String descZh;
  final String descEn;

  bool get isCodex => id == 'codex-appserver' || id == 'codex-exec' || id == 'codex';
  bool get isClaudeCode => id == 'claude-code';
  bool get isOpenCode => id == 'opencode';
  bool get supportsNativeUltraEffort => isCodex;
  bool get supportsMultiAgentSwitch => isClaudeCode || isOpenCode;
  String get multiAgentModeName => 'UltraCode';
  String multiAgentSubtitle({required bool zh}) => isOpenCode
      ? (zh ? 'OpenCode 多智能体协调模式 · Task 子智能体协同' : 'OpenCode multi-agent coordination · Task subagent swarm')
      : (zh ? '多智能体协调模式 · 子智能体并行编排' : 'Multi-agent coordination · parallel subagents');

  static const WorkCodingEngine codex = WorkCodingEngine(
    id: 'codex-appserver',
    shortName: 'Codex CLI',
    displayName: 'Codex CLI',
    available: true,
    comingSoon: false,
    descZh: '内置 OpenAI Codex CLI 编程智能体',
    descEn: 'Built-in OpenAI Codex CLI coding agent',
  );

  static const WorkCodingEngine claudeCode = WorkCodingEngine(
    id: 'claude-code',
    shortName: 'Claude Code',
    displayName: 'Claude Code',
    available: true,
    comingSoon: false,
    descZh: '内置 Anthropic Claude Code 编程智能体',
    descEn: 'Built-in Anthropic Claude Code coding agent',
  );

  static const WorkCodingEngine openCode = WorkCodingEngine(
    id: 'opencode',
    shortName: 'OpenCode',
    displayName: 'OpenCode',
    available: true,
    comingSoon: false,
    descZh: '内置 OpenCode 开源多模型编程智能体',
    descEn: 'Built-in OpenCode open-source coding agent',
  );

  static WorkCodingEngine resolve(String? engineId) {
    final trimmed = engineId?.trim() ?? '';
    final lower = trimmed.toLowerCase();
    if (lower.isEmpty || lower == 'codex' || lower == 'codex-appserver' || lower == 'codex-exec') {
      return codex;
    }
    if (lower == 'claude-code' || lower == 'claude' || lower == 'claude_code') {
      return claudeCode;
    }
    if (lower == 'opencode' || lower == 'open-code' || lower == 'open_code' || lower == 'opencode-ai') {
      return openCode;
    }
    return WorkCodingEngine(
      id: trimmed,
      shortName: trimmed,
      displayName: trimmed,
      available: true,
      comingSoon: false,
      descZh: trimmed,
      descEn: trimmed,
    );
  }
}

/// Ordered registry of built-in coding engines.
const List<WorkCodingEngine> kWorkBuiltInCodingEngines = [
  WorkCodingEngine.codex,
  WorkCodingEngine.claudeCode,
  WorkCodingEngine.openCode,
];

/// Remote daemon deployment profile selecting Codex CLI (`:8443`), Claude Code (`:8445`), or OpenCode (`:8447`).
enum WorkDeployAgent {
  codex(
    wire: 'codex',
    engineId: 'codex-appserver',
    defaultPort: 8443,
    safePort: 8444,
    defaultHomeRoot: '/opt/mewhub',
    systemdUnit: 'mewhub-watchdog.service',
    launchdLabel: 'com.mizaawa.mewhubd',
    displayName: 'Codex CLI',
  ),
  claude(
    wire: 'claude',
    engineId: 'claude-code',
    defaultPort: 8445,
    safePort: 8446,
    defaultHomeRoot: '/opt/mewhub-claude',
    systemdUnit: 'mewhub-watchdog-claude.service',
    launchdLabel: 'com.mizaawa.mewhubd.claude',
    displayName: 'Claude Code',
  ),
  opencode(
    wire: 'opencode',
    engineId: 'opencode',
    defaultPort: 8447,
    safePort: 8448,
    defaultHomeRoot: '/opt/mewhub-opencode',
    systemdUnit: 'mewhub-watchdog-opencode.service',
    launchdLabel: 'com.mizaawa.mewhubd.opencode',
    displayName: 'OpenCode',
  );

  const WorkDeployAgent({
    required this.wire,
    required this.engineId,
    required this.defaultPort,
    required this.safePort,
    required this.defaultHomeRoot,
    required this.systemdUnit,
    required this.launchdLabel,
    required this.displayName,
  });

  final String wire;
  final String engineId;
  final int defaultPort;
  final int safePort;
  final String defaultHomeRoot;
  final String systemdUnit;
  final String launchdLabel;
  final String displayName;

  static WorkDeployAgent fromWire(Object? raw, [WorkDeployAgent fallback = WorkDeployAgent.codex]) {
    final s = asStr(raw).trim().toLowerCase();
    return switch (s) {
      'claude' || 'claude-code' || 'claude_code' || 'claudecode' => WorkDeployAgent.claude,
      'opencode' || 'open-code' || 'open_code' || 'opencode-ai' => WorkDeployAgent.opencode,
      'codex' || 'codex-appserver' || 'codex_appserver' || 'codex-exec' => WorkDeployAgent.codex,
      _ => fallback,
    };
  }

  static WorkDeployAgent fromEngineId(String? engineId) {
    final s = engineId?.trim().toLowerCase() ?? '';
    if (s == 'claude-code' || s == 'claude' || s == 'claude_code' || s.contains('claude')) {
      return WorkDeployAgent.claude;
    }
    if (s == 'opencode' || s == 'open-code' || s == 'open_code' || s == 'opencode-ai' || s.contains('opencode')) {
      return WorkDeployAgent.opencode;
    }
    return WorkDeployAgent.codex;
  }

  static WorkDeployAgent fromPort(int port, [WorkDeployAgent fallback = WorkDeployAgent.codex]) {
    if (port == WorkDeployAgent.claude.defaultPort || port == WorkDeployAgent.claude.safePort) {
      return WorkDeployAgent.claude;
    }
    if (port == WorkDeployAgent.opencode.defaultPort || port == WorkDeployAgent.opencode.safePort) {
      return WorkDeployAgent.opencode;
    }
    if (port == WorkDeployAgent.codex.defaultPort || port == WorkDeployAgent.codex.safePort) {
      return WorkDeployAgent.codex;
    }
    return fallback;
  }
}

/// User decision responding to a remote approval request.
enum WorkApprovalDecision {
  allowOnce('allow_once'),
  allowSession('allow_session'),
  allowRule('allow_rule'),
  deny('deny'),
  denyAndSteer('deny_and_steer');

  const WorkApprovalDecision(this.wire);
  final String wire;

  static WorkApprovalDecision fromWire(Object? value, [WorkApprovalDecision fallback = WorkApprovalDecision.deny]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'allow_once' || 'accept' => WorkApprovalDecision.allowOnce,
      'allow_session' || 'acceptforsession' => WorkApprovalDecision.allowSession,
      'allow_rule' => WorkApprovalDecision.allowRule,
      'deny_and_steer' => WorkApprovalDecision.denyAndSteer,
      'deny' || 'decline' => WorkApprovalDecision.deny,
      _ => fallback,
    };
  }
}

/// Remote node isolation tier reported by the daemon's fail-closed sandbox probe.
enum WorkSecurityTier {
  tierS('Tier-S'),
  tierB('Tier-B'),
  tierC('Tier-C');

  const WorkSecurityTier(this.wire);
  final String wire;

  static WorkSecurityTier fromWire(Object? value, [WorkSecurityTier fallback = WorkSecurityTier.tierB]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'tier-s' || 'tier_s' || 'tiers' || 's' => WorkSecurityTier.tierS,
      'tier-b' || 'tier_b' || 'tierb' || 'b' => WorkSecurityTier.tierB,
      'tier-c' || 'tier_c' || 'tierc' || 'c' => WorkSecurityTier.tierC,
      _ => fallback,
    };
  }
}

/// Authoritative remote session lifecycle state.
enum WorkSessionState {
  idle('idle'),
  running('running'),
  waitingApproval('waiting_approval'),
  waitingInput('waiting_input'),
  draining('draining'),
  error('error'),
  archived('archived');

  const WorkSessionState(this.wire);
  final String wire;

  bool get isActive => this == running || this == waitingApproval || this == waitingInput || this == draining;

  static WorkSessionState fromWire(Object? value, [WorkSessionState fallback = WorkSessionState.idle]) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'idle' || 'completed' => WorkSessionState.idle,
      'running' || 'planning' => WorkSessionState.running,
      'waiting_approval' || 'awaiting_approval' || 'waitingapproval' => WorkSessionState.waitingApproval,
      'waiting_input' || 'waitinginput' => WorkSessionState.waitingInput,
      'draining' => WorkSessionState.draining,
      'error' || 'failed' => WorkSessionState.error,
      'archived' => WorkSessionState.archived,
      _ => fallback,
    };
  }
}

/// Execution step status in the Antigravity-style Mission Plan pill.
enum WorkPlanStepStatus {
  pending('pending'),
  inProgress('in_progress'),
  completed('completed'),
  failed('failed'),
  skipped('skipped');

  const WorkPlanStepStatus(this.wire);
  final String wire;

  static WorkPlanStepStatus fromWire(Object? value) {
    final s = asStr(value).trim().toLowerCase();
    return switch (s) {
      'in_progress' || 'running' || 'inprogress' => WorkPlanStepStatus.inProgress,
      'completed' || 'done' => WorkPlanStepStatus.completed,
      'failed' || 'error' => WorkPlanStepStatus.failed,
      'skipped' => WorkPlanStepStatus.skipped,
      _ => WorkPlanStepStatus.pending,
    };
  }
}

/// Three-level emergency stop severity.
enum WorkKillSwitchLevel {
  soft('soft'),
  hard('hard'),
  panic('panic');

  const WorkKillSwitchLevel(this.wire);
  final String wire;
}

/// Client-side node transport connection state.
enum WorkConnectionState { disconnected, connecting, handshaking, syncing, connected, degradedSse, reconnecting, error }

/// Per-node or global webhook notification configuration.
class WorkWebhookConfig {
  const WorkWebhookConfig({
    this.enabled = false,
    this.provider = 'bark',
    this.url = '',
    this.token = '',
    this.chatId = '',
  });

  final bool enabled;
  final String provider;
  final String url;
  final String token;
  final String chatId;

  bool get configured =>
      enabled &&
      (url.trim().isNotEmpty || (provider == 'telegram' && token.trim().isNotEmpty && chatId.trim().isNotEmpty));

  factory WorkWebhookConfig.fromSettings(WorkWebhookSettings settings) => WorkWebhookConfig(
    enabled: settings.enabled,
    provider: settings.provider,
    url: settings.url,
    token: settings.token,
    chatId: settings.chatId,
  );

  WorkWebhookSettings toSettings() =>
      WorkWebhookSettings(enabled: enabled, provider: provider, url: url, token: token, chatId: chatId);

  WorkWebhookConfig copyWith({bool? enabled, String? provider, String? url, String? token, String? chatId}) =>
      WorkWebhookConfig(
        enabled: enabled ?? this.enabled,
        provider: provider ?? this.provider,
        url: url ?? this.url,
        token: token ?? this.token,
        chatId: chatId ?? this.chatId,
      );

  factory WorkWebhookConfig.fromJson(Map<String, dynamic> j) => WorkWebhookConfig(
    enabled: asBool(j['enabled']),
    provider: asStr(j['provider'], 'bark'),
    url: asStr(j['url']),
    token: asStr(j['token']),
    chatId: asStr(j['chat_id'] ?? j['chatId']),
  );

  Map<String, dynamic> toJson({bool withSecrets = true}) => {
    'enabled': enabled,
    'provider': provider,
    'url': url,
    'token': withSecrets ? token : '',
    'chat_id': chatId,
  };
}

/// Per-node provider endpoint / upstream proxy override for asymmetric network topologies.
class WorkProviderOverride {
  const WorkProviderOverride({this.baseUrl = '', this.upstreamProxy = '', this.enabled = true});

  final String baseUrl;
  final String upstreamProxy;
  final bool enabled;

  WorkProviderOverride copyWith({String? baseUrl, String? upstreamProxy, bool? enabled}) => WorkProviderOverride(
    baseUrl: baseUrl ?? this.baseUrl,
    upstreamProxy: upstreamProxy ?? this.upstreamProxy,
    enabled: enabled ?? this.enabled,
  );

  factory WorkProviderOverride.fromJson(Map<String, dynamic> j) => WorkProviderOverride(
    baseUrl: asStr(j['base_url'] ?? j['baseUrl']),
    upstreamProxy: asStr(j['upstream_proxy'] ?? j['upstreamProxy']),
    enabled: asBool(j['enabled'], true),
  );

  Map<String, dynamic> toJson() => {'base_url': baseUrl, 'upstream_proxy': upstreamProxy, 'enabled': enabled};
}

/// Non-secret metadata for a configured remote MewHub Work Daemon node.
class WorkNode {
  WorkNode({
    String? id,
    required this.name,
    required this.address,
    this.port = 8443,
    this.useTls = true,
    this.spkiPin = '',
    this.securityTier = WorkSecurityTier.tierB,
    this.vaultMode = 'machine_sealed',
    this.packVersion = '',
    this.codexVersion = '',
    this.protocolVersion = 1,
    this.online = false,
    this.latencyMs,
    this.availablePackVersion,
    this.defaultWorkspace = '',
    this.defaultModelRef = '',
    this.defaultApprovalPolicy = WorkApprovalPolicy.ask,
    this.defaultReasoningEffort = WorkReasoningEffort.high,
    this.defaultExecutionTier = WorkExecutionTier.standard,
    this.defaultEngineId = 'codex-appserver',
    this.sandboxNetwork = true,
    this.agentKind = '',
    this.claudeVersion = '',
    this.opencodeVersion = '',
    this.agentCliVersion = '',
    this.budgetTurnUsd = 0.0,
    this.budgetDailyUsd = 0.0,
    this.webhookOverride,
    this.providerOverrides = const {},
    this.syncRevision = 0,
    this.lastSeenAt,
    this.clientProxyId = '',
  }) : id = id ?? newId();

  final String id;
  final String name;
  final String address;
  final int port;
  final bool useTls;
  final String spkiPin;
  final WorkSecurityTier securityTier;

  /// `'machine_sealed'` or `'ram_only'`.
  final String vaultMode;
  final String packVersion;
  final String codexVersion;
  final int protocolVersion;
  final bool online;
  final int? latencyMs;
  final String? availablePackVersion;
  final String defaultWorkspace;
  final String defaultModelRef;
  final WorkApprovalPolicy defaultApprovalPolicy;
  final WorkReasoningEffort defaultReasoningEffort;
  final WorkExecutionTier defaultExecutionTier;
  final String defaultEngineId;
  final bool sandboxNetwork;
  final String agentKind;
  final String claudeVersion;
  final String opencodeVersion;
  final String agentCliVersion;
  final double budgetTurnUsd;
  final double budgetDailyUsd;
  final WorkWebhookConfig? webhookOverride;
  final Map<String, WorkProviderOverride> providerOverrides;
  final int syncRevision;
  final DateTime? lastSeenAt;

  /// Optional local proxy ID from `AppSettings.proxies`, `'direct'` to force direct, or `''` for auto.
  final String clientProxyId;

  /// Effective daemon deployment agent profile (`codex`, `claude`, or `opencode`).
  WorkDeployAgent get deployAgent {
    if (agentKind.trim().isNotEmpty) {
      return WorkDeployAgent.fromWire(agentKind);
    }
    final engine = defaultEngineId.trim().toLowerCase();
    if (engine == 'claude-code' || engine == 'claude' || engine == 'claude_code') {
      return WorkDeployAgent.claude;
    }
    if (engine == 'opencode' || engine == 'open-code' || engine == 'open_code' || engine == 'opencode-ai') {
      return WorkDeployAgent.opencode;
    }
    if (port == WorkDeployAgent.claude.defaultPort || port == WorkDeployAgent.claude.safePort) {
      return WorkDeployAgent.claude;
    }
    if (port == WorkDeployAgent.opencode.defaultPort || port == WorkDeployAgent.opencode.safePort) {
      return WorkDeployAgent.opencode;
    }
    return WorkDeployAgent.codex;
  }

  /// Resolved coding engine descriptor for this node.
  WorkCodingEngine get codingEngine {
    final trimmed = defaultEngineId.trim();
    if (trimmed.isNotEmpty && trimmed.toLowerCase() != 'codex-appserver') {
      return WorkCodingEngine.resolve(trimmed);
    }
    return WorkCodingEngine.resolve(deployAgent.engineId);
  }

  /// Active agent CLI version string (`claudeVersion` for Claude Code, `opencodeVersion` for OpenCode, `codexVersion` for Codex CLI).
  String get activeAgentCliVersion {
    final explicit = agentCliVersion.trim();
    if (explicit.isNotEmpty) return explicit;
    return switch (deployAgent) {
      WorkDeployAgent.claude => claudeVersion.trim(),
      WorkDeployAgent.opencode => opencodeVersion.trim(),
      WorkDeployAgent.codex => codexVersion.trim(),
    };
  }

  /// Compact `host:port` label used to distinguish co-located nodes on the same IP.
  String get endpointLabel {
    final cleanHost = address.trim();
    if (cleanHost.isEmpty) return ':$port';
    if (cleanHost.contains(':') && !cleanHost.startsWith('[')) {
      return '[$cleanHost]:$port';
    }
    return '$cleanHost:$port';
  }

  bool get hasPackUpdate {
    final avail = availablePackVersion?.trim() ?? '';
    if (avail.isEmpty) return false;
    final current = packVersion.trim();
    if (current.isEmpty) return true;
    if (_parseWorkSemver(avail) == null || _parseWorkSemver(current) == null) return false;
    return compareWorkSemver(avail, current) > 0;
  }

  String get shortFingerprint => spkiPin.isEmpty ? '' : formatShortFingerprint(spkiPin);

  Uri get baseUri => _buildNodeUri(address, port, useTls: useTls);

  Uri get wsUri {
    final base = baseUri;
    final scheme = base.scheme == 'https' ? 'wss' : 'ws';
    final path = base.path.endsWith('/') ? '${base.path}api/v1/ws' : '${base.path}/api/v1/ws';
    return base.replace(scheme: scheme, path: path);
  }

  WorkNode copyWith({
    String? id,
    String? name,
    String? address,
    int? port,
    bool? useTls,
    String? spkiPin,
    WorkSecurityTier? securityTier,
    String? vaultMode,
    String? packVersion,
    String? codexVersion,
    int? protocolVersion,
    bool? online,
    Object? latencyMs = _keep,
    Object? availablePackVersion = _keep,
    String? defaultWorkspace,
    String? defaultModelRef,
    WorkApprovalPolicy? defaultApprovalPolicy,
    WorkReasoningEffort? defaultReasoningEffort,
    WorkExecutionTier? defaultExecutionTier,
    String? defaultEngineId,
    bool? sandboxNetwork,
    String? agentKind,
    String? claudeVersion,
    String? opencodeVersion,
    String? agentCliVersion,
    double? budgetTurnUsd,
    double? budgetDailyUsd,
    Object? webhookOverride = _keep,
    Map<String, WorkProviderOverride>? providerOverrides,
    int? syncRevision,
    Object? lastSeenAt = _keep,
    String? clientProxyId,
  }) => WorkNode(
    id: id ?? this.id,
    name: name ?? this.name,
    address: address ?? this.address,
    port: port ?? this.port,
    useTls: useTls ?? this.useTls,
    spkiPin: spkiPin ?? this.spkiPin,
    securityTier: securityTier ?? this.securityTier,
    vaultMode: vaultMode ?? this.vaultMode,
    packVersion: packVersion ?? this.packVersion,
    codexVersion: codexVersion ?? this.codexVersion,
    protocolVersion: protocolVersion ?? this.protocolVersion,
    online: online ?? this.online,
    latencyMs: identical(latencyMs, _keep) ? this.latencyMs : latencyMs as int?,
    availablePackVersion: identical(availablePackVersion, _keep)
        ? this.availablePackVersion
        : availablePackVersion as String?,
    defaultWorkspace: defaultWorkspace ?? this.defaultWorkspace,
    defaultModelRef: defaultModelRef ?? this.defaultModelRef,
    defaultApprovalPolicy: defaultApprovalPolicy ?? this.defaultApprovalPolicy,
    defaultReasoningEffort: defaultReasoningEffort ?? this.defaultReasoningEffort,
    defaultExecutionTier: defaultExecutionTier ?? this.defaultExecutionTier,
    defaultEngineId: defaultEngineId ?? this.defaultEngineId,
    sandboxNetwork: sandboxNetwork ?? this.sandboxNetwork,
    agentKind: agentKind ?? this.agentKind,
    claudeVersion: claudeVersion ?? this.claudeVersion,
    opencodeVersion: opencodeVersion ?? this.opencodeVersion,
    agentCliVersion: agentCliVersion ?? this.agentCliVersion,
    budgetTurnUsd: budgetTurnUsd ?? this.budgetTurnUsd,
    budgetDailyUsd: budgetDailyUsd ?? this.budgetDailyUsd,
    webhookOverride: identical(webhookOverride, _keep) ? this.webhookOverride : webhookOverride as WorkWebhookConfig?,
    providerOverrides: providerOverrides ?? this.providerOverrides,
    syncRevision: syncRevision ?? this.syncRevision,
    lastSeenAt: identical(lastSeenAt, _keep) ? this.lastSeenAt : lastSeenAt as DateTime?,
    clientProxyId: clientProxyId ?? this.clientProxyId,
  );

  factory WorkNode.fromJson(Map<String, dynamic> j) {
    final rawOverrides = asMap(j['providerOverrides'] ?? j['provider_overrides']);
    final overrides = <String, WorkProviderOverride>{
      for (final entry in rawOverrides.entries) entry.key: WorkProviderOverride.fromJson(asMap(entry.value)),
    };
    final rawWebhook = asMapOrNull(j['webhookOverride'] ?? j['webhook_override']);
    final rawAgentKind = asStr(j['agentKind'] ?? j['agent_kind']).trim();
    final rawEngineId = asStr(j['defaultEngineId'] ?? j['default_engine_id'] ?? j['engine_id']).trim();
    final port = asInt(j['port'], 8443);
    final resolvedEngineId = rawEngineId.isNotEmpty
        ? rawEngineId
        : (rawAgentKind.isNotEmpty
              ? WorkDeployAgent.fromWire(rawAgentKind).engineId
              : WorkDeployAgent.fromPort(port).engineId);
    return WorkNode(
      id: asStrOrNull(j['id']),
      name: asStr(j['name'], 'Work Node'),
      address: asStr(j['address']),
      port: port,
      useTls: asBool(j['useTls'] ?? j['use_tls'], true),
      spkiPin: asStr(j['spkiPin'] ?? j['spki_pin']),
      securityTier: WorkSecurityTier.fromWire(j['securityTier'] ?? j['security_tier']),
      vaultMode: asStr(j['vaultMode'] ?? j['vault_mode'], 'machine_sealed'),
      packVersion: asStr(j['packVersion'] ?? j['pack_version']),
      codexVersion: asStr(j['codexVersion'] ?? j['codex_version']),
      protocolVersion: asInt(j['protocolVersion'] ?? j['protocol_version'], 1),
      online: asBool(j['online']),
      latencyMs: asIntOrNull(j['latencyMs'] ?? j['latency_ms']),
      availablePackVersion: asStrOrNull(j['availablePackVersion'] ?? j['available_pack_version']),
      defaultWorkspace: asStr(j['defaultWorkspace'] ?? j['default_workspace']),
      defaultModelRef: asStr(j['defaultModelRef'] ?? j['default_model_ref']),
      defaultApprovalPolicy: WorkApprovalPolicy.fromWire(j['defaultApprovalPolicy'] ?? j['default_approval_policy']),
      defaultReasoningEffort: WorkReasoningEffort.fromWire(
        j['defaultReasoningEffort'] ?? j['default_reasoning_effort'],
      ),
      defaultExecutionTier: WorkExecutionTier.fromWire(j['defaultExecutionTier'] ?? j['default_execution_tier']),
      defaultEngineId: resolvedEngineId,
      sandboxNetwork: (j.containsKey('sandbox_network') || j.containsKey('sandboxNetwork'))
          ? asBool(j['sandbox_network'] ?? j['sandboxNetwork'], true)
          : true,
      agentKind: rawAgentKind,
      claudeVersion: asStr(j['claudeVersion'] ?? j['claude_version']),
      opencodeVersion: asStr(j['opencodeVersion'] ?? j['opencode_version']),
      agentCliVersion: asStr(j['agentCliVersion'] ?? j['agent_cli_version']),
      budgetTurnUsd: asDouble(j['budgetTurnUsd'] ?? j['budget_turn_usd'], 0.0),
      budgetDailyUsd: asDouble(j['budgetDailyUsd'] ?? j['budget_daily_usd'], 0.0),
      webhookOverride: rawWebhook == null ? null : WorkWebhookConfig.fromJson(rawWebhook),
      providerOverrides: overrides,
      syncRevision: asInt(j['syncRevision'] ?? j['sync_revision']),
      lastSeenAt: dateFromMsOrNull(j['lastSeenAt'] ?? j['last_seen_at']),
      clientProxyId: asStr(j['clientProxyId'] ?? j['client_proxy_id']),
    );
  }

  Map<String, dynamic> toJson({bool withSecrets = false}) => {
    'id': id,
    'name': name,
    'address': address,
    'port': port,
    'useTls': useTls,
    'spkiPin': spkiPin,
    'securityTier': securityTier.wire,
    'vaultMode': vaultMode,
    'packVersion': packVersion,
    'codexVersion': codexVersion,
    'protocolVersion': protocolVersion,
    'online': online,
    'latencyMs': latencyMs,
    'availablePackVersion': availablePackVersion,
    'defaultWorkspace': defaultWorkspace,
    'defaultModelRef': defaultModelRef,
    'defaultApprovalPolicy': defaultApprovalPolicy.wire,
    'defaultReasoningEffort': defaultReasoningEffort.wire,
    'defaultExecutionTier': defaultExecutionTier.wire,
    'defaultEngineId': defaultEngineId,
    'sandbox_network': sandboxNetwork,
    if (agentKind.isNotEmpty) 'agentKind': agentKind,
    if (claudeVersion.isNotEmpty) 'claudeVersion': claudeVersion,
    if (opencodeVersion.isNotEmpty) 'opencodeVersion': opencodeVersion,
    if (agentCliVersion.isNotEmpty) 'agentCliVersion': agentCliVersion,
    'budgetTurnUsd': budgetTurnUsd,
    'budgetDailyUsd': budgetDailyUsd,
    'webhookOverride': webhookOverride?.toJson(withSecrets: withSecrets),
    'providerOverrides': {for (final entry in providerOverrides.entries) entry.key: entry.value.toJson()},
    'syncRevision': syncRevision,
    'lastSeenAt': lastSeenAt?.millisecondsSinceEpoch,
    'clientProxyId': clientProxyId,
  };
}

/// Per-node sensitive credentials persisted exclusively in `mewhub.work.secrets.v1`.
class WorkNodeSecrets {
  const WorkNodeSecrets({
    this.accessSecret = '',
    this.deviceId = '',
    this.deviceEd25519PrivB64 = '',
    this.deviceEd25519PubB64 = '',
    this.deviceX25519PrivB64 = '',
    this.deviceX25519PubB64 = '',
    this.nodeX25519PubB64 = '',
    this.accessToken = '',
    this.spkiPin = '',
  });

  final String accessSecret;
  final String deviceId;
  final String deviceEd25519PrivB64;
  final String deviceEd25519PubB64;
  final String deviceX25519PrivB64;
  final String deviceX25519PubB64;
  final String nodeX25519PubB64;
  final String accessToken;
  final String spkiPin;

  bool get isEmpty =>
      accessSecret.isEmpty &&
      deviceId.isEmpty &&
      deviceEd25519PrivB64.isEmpty &&
      deviceEd25519PubB64.isEmpty &&
      deviceX25519PrivB64.isEmpty &&
      deviceX25519PubB64.isEmpty &&
      nodeX25519PubB64.isEmpty &&
      accessToken.isEmpty &&
      spkiPin.isEmpty;

  bool get isBound => deviceId.isNotEmpty && deviceEd25519PrivB64.isNotEmpty && accessToken.isNotEmpty;

  WorkNodeSecrets copyWith({
    String? accessSecret,
    String? deviceId,
    String? deviceEd25519PrivB64,
    String? deviceEd25519PubB64,
    String? deviceX25519PrivB64,
    String? deviceX25519PubB64,
    String? nodeX25519PubB64,
    String? accessToken,
    String? spkiPin,
  }) => WorkNodeSecrets(
    accessSecret: accessSecret ?? this.accessSecret,
    deviceId: deviceId ?? this.deviceId,
    deviceEd25519PrivB64: deviceEd25519PrivB64 ?? this.deviceEd25519PrivB64,
    deviceEd25519PubB64: deviceEd25519PubB64 ?? this.deviceEd25519PubB64,
    deviceX25519PrivB64: deviceX25519PrivB64 ?? this.deviceX25519PrivB64,
    deviceX25519PubB64: deviceX25519PubB64 ?? this.deviceX25519PubB64,
    nodeX25519PubB64: nodeX25519PubB64 ?? this.nodeX25519PubB64,
    accessToken: accessToken ?? this.accessToken,
    spkiPin: spkiPin ?? this.spkiPin,
  );

  factory WorkNodeSecrets.fromJson(Map<String, dynamic> j) => WorkNodeSecrets(
    accessSecret: asStr(j['accessSecret']),
    deviceId: asStr(j['deviceId']),
    deviceEd25519PrivB64: asStr(j['deviceEd25519PrivB64']),
    deviceEd25519PubB64: asStr(j['deviceEd25519PubB64']),
    deviceX25519PrivB64: asStr(j['deviceX25519PrivB64']),
    deviceX25519PubB64: asStr(j['deviceX25519PubB64']),
    nodeX25519PubB64: asStr(j['nodeX25519PubB64']),
    accessToken: asStr(j['accessToken']),
    spkiPin: asStr(j['spkiPin']),
  );

  Map<String, dynamic> toJson() => {
    'accessSecret': accessSecret,
    'deviceId': deviceId,
    'deviceEd25519PrivB64': deviceEd25519PrivB64,
    'deviceEd25519PubB64': deviceEd25519PubB64,
    'deviceX25519PrivB64': deviceX25519PrivB64,
    'deviceX25519PubB64': deviceX25519PubB64,
    'nodeX25519PubB64': nodeX25519PubB64,
    'accessToken': accessToken,
    'spkiPin': spkiPin,
  };
}

/// Persisted remote work session header.
class WorkSession {
  WorkSession({
    String? id,
    required this.nodeId,
    required this.workspacePath,
    this.workspaceName = '',
    this.gitBranch = '',
    this.worktreePath = '',
    this.title = '',
    this.state = WorkSessionState.idle,
    this.approvalPolicy = WorkApprovalPolicy.ask,
    this.reasoningEffort = WorkReasoningEffort.high,
    this.executionTier = WorkExecutionTier.standard,
    this.modelRef = '',
    this.engineId = 'codex-appserver',
    this.lastAckedSeq = 0,
    this.unreadApprovals = 0,
    this.pinned = false,
    this.totalInputTokens = 0,
    this.totalOutputTokens = 0,
    this.estimatedUsd = 0,
    this.lastPreview = '',
    this.activeAgentCount = 0,
    this.filesChanged = 0,
    this.additions = 0,
    this.deletions = 0,
    this.lastCompletedSeq = 0,
    this.lastCompletedAtMs = 0,
    this.lastReadSeq = 0,
    this.lastReadAtMs = 0,
    this.archived = false,
    this.queuedCount = 0,
    this.hasHistory,
    this.titleSource = '',
    DateTime? createdAt,
    DateTime? updatedAt,
    this.snapshotJson,
  }) : id = id ?? newId(),
       createdAt = createdAt ?? DateTime.now(),
       updatedAt = updatedAt ?? DateTime.now();

  final String id;
  final String nodeId;
  final String workspacePath;
  final String workspaceName;
  final String gitBranch;
  final String worktreePath;
  final String title;
  final WorkSessionState state;
  final WorkApprovalPolicy approvalPolicy;
  final WorkReasoningEffort reasoningEffort;
  final WorkExecutionTier executionTier;
  final String modelRef;
  final String engineId;
  final int lastAckedSeq;
  final int unreadApprovals;
  final bool pinned;
  final int totalInputTokens;
  final int totalOutputTokens;
  final double estimatedUsd;
  final String lastPreview;
  final int activeAgentCount;
  final int filesChanged;
  final int additions;
  final int deletions;
  final int lastCompletedSeq;
  final int lastCompletedAtMs;
  final int lastReadSeq;
  final int lastReadAtMs;
  final bool archived;
  final int queuedCount;
  final bool? hasHistory;
  final String titleSource;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? snapshotJson;

  static bool isPlaceholderTitle(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return true;
    return trimmed == 'Scratch session' ||
        trimmed.startsWith('Work session in ') ||
        trimmed == '新对话' ||
        trimmed == 'New conversation' ||
        trimmed == '新工作任务' ||
        trimmed == 'New work task';
  }

  bool get isDefaultPlaceholderTitle => isPlaceholderTitle(title);

  bool get isNoProject {
    final w = workspacePath.trim();
    if (w.isEmpty || w == '_none' || w == '.') return true;
    return _isScratchWorkspace('', w, workspaceName);
  }

  bool get hasUnreadCompletion => lastCompletedSeq > 0 && lastCompletedSeq > lastReadSeq && !state.isActive;

  WorkSession copyWith({
    String? nodeId,
    String? workspacePath,
    String? workspaceName,
    String? gitBranch,
    String? worktreePath,
    String? title,
    WorkSessionState? state,
    WorkApprovalPolicy? approvalPolicy,
    WorkReasoningEffort? reasoningEffort,
    WorkExecutionTier? executionTier,
    String? modelRef,
    String? engineId,
    int? lastAckedSeq,
    int? unreadApprovals,
    bool? pinned,
    int? totalInputTokens,
    int? totalOutputTokens,
    double? estimatedUsd,
    String? lastPreview,
    int? activeAgentCount,
    int? filesChanged,
    int? additions,
    int? deletions,
    int? lastCompletedSeq,
    int? lastCompletedAtMs,
    int? lastReadSeq,
    int? lastReadAtMs,
    bool? archived,
    int? queuedCount,
    Object? hasHistory = _keep,
    String? titleSource,
    DateTime? createdAt,
    DateTime? updatedAt,
    Object? snapshotJson = _keep,
  }) => WorkSession(
    id: id,
    nodeId: nodeId ?? this.nodeId,
    workspacePath: workspacePath ?? this.workspacePath,
    workspaceName: workspaceName ?? this.workspaceName,
    gitBranch: gitBranch ?? this.gitBranch,
    worktreePath: worktreePath ?? this.worktreePath,
    title: title ?? this.title,
    state: state ?? this.state,
    approvalPolicy: approvalPolicy ?? this.approvalPolicy,
    reasoningEffort: reasoningEffort ?? this.reasoningEffort,
    executionTier: executionTier ?? this.executionTier,
    modelRef: modelRef ?? this.modelRef,
    engineId: engineId ?? this.engineId,
    lastAckedSeq: lastAckedSeq ?? this.lastAckedSeq,
    unreadApprovals: unreadApprovals ?? this.unreadApprovals,
    pinned: pinned ?? this.pinned,
    totalInputTokens: totalInputTokens ?? this.totalInputTokens,
    totalOutputTokens: totalOutputTokens ?? this.totalOutputTokens,
    estimatedUsd: estimatedUsd ?? this.estimatedUsd,
    lastPreview: lastPreview ?? this.lastPreview,
    activeAgentCount: activeAgentCount ?? this.activeAgentCount,
    filesChanged: filesChanged ?? this.filesChanged,
    additions: additions ?? this.additions,
    deletions: deletions ?? this.deletions,
    lastCompletedSeq: lastCompletedSeq ?? this.lastCompletedSeq,
    lastCompletedAtMs: lastCompletedAtMs ?? this.lastCompletedAtMs,
    lastReadSeq: lastReadSeq ?? this.lastReadSeq,
    lastReadAtMs: lastReadAtMs ?? this.lastReadAtMs,
    archived: archived ?? this.archived,
    queuedCount: queuedCount ?? this.queuedCount,
    hasHistory: identical(hasHistory, _keep) ? this.hasHistory : hasHistory as bool?,
    titleSource: titleSource ?? this.titleSource,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    snapshotJson: identical(snapshotJson, _keep) ? this.snapshotJson : snapshotJson as String?,
  );

  factory WorkSession.fromJson(Map<String, dynamic> j) {
    final state = WorkSessionState.fromWire(j['state'] ?? j['status']);
    final rawId = asStr(j['workspace_id'] ?? j['workspaceId']).trim();
    final rawPath = asStr(j['workspacePath'] ?? j['workspace_path']).trim();
    final rawName = asStr(j['workspaceName'] ?? j['workspace_name']).trim();
    final isScratch = _isScratchWorkspace(rawId, rawPath, rawName);
    final resolvedWorkspacePath = isScratch ? '_none' : (rawId.isNotEmpty ? rawId : _normalizeWorkspacePath(rawPath));
    final resolvedWorkspaceName = isScratch ? '' : rawName;
    return WorkSession(
      id: asStrOrNull(j['id'] ?? j['session_id']),
      nodeId: asStr(j['nodeId'] ?? j['node_id']),
      workspacePath: resolvedWorkspacePath,
      workspaceName: resolvedWorkspaceName,
      gitBranch: asStr(j['gitBranch'] ?? j['git_branch']),
      worktreePath: asStr(j['worktreePath'] ?? j['worktree_path']),
      title: asStr(j['title']),
      state: state,
      approvalPolicy: WorkApprovalPolicy.fromWire(j['approvalPolicy'] ?? j['approval_policy']),
      reasoningEffort: WorkReasoningEffort.fromWire(j['reasoningEffort'] ?? j['reasoning_effort']),
      executionTier: WorkExecutionTier.fromWire(j['executionTier'] ?? j['execution_tier']),
      modelRef: asStr(j['modelRef'] ?? j['model_ref'] ?? j['model_id']),
      engineId: asStr(j['engineId'] ?? j['engine_id'], 'codex-appserver'),
      lastAckedSeq: asInt(j['lastAckedSeq'] ?? j['last_acked_seq'] ?? j['last_seq']),
      unreadApprovals: asInt(j['unreadApprovals'] ?? j['unread_approvals']),
      pinned: asBool(j['pinned']),
      totalInputTokens: asInt(j['totalInputTokens'] ?? j['total_input_tokens']),
      totalOutputTokens: asInt(j['totalOutputTokens'] ?? j['total_output_tokens']),
      estimatedUsd: asDouble(j['estimatedUsd'] ?? j['estimated_usd']),
      lastPreview: asStr(j['lastPreview'] ?? j['last_preview']),
      activeAgentCount: asInt(j['activeAgentCount'] ?? j['active_agent_count']),
      filesChanged: asInt(j['filesChanged'] ?? j['files_changed']),
      additions: asInt(j['additions']),
      deletions: asInt(j['deletions']),
      lastCompletedSeq: asInt(j['lastCompletedSeq'] ?? j['last_completed_seq']),
      lastCompletedAtMs: asInt(j['lastCompletedAtMs'] ?? j['last_completed_at_ms'] ?? j['last_completed_at']),
      lastReadSeq: asInt(j['lastReadSeq'] ?? j['last_read_seq']),
      lastReadAtMs: asInt(j['lastReadAtMs'] ?? j['last_read_at_ms'] ?? j['last_read_at']),
      archived: asBool(j['archived'], state == WorkSessionState.archived),
      queuedCount: asInt(j['queuedCount'] ?? j['queued_count']),
      hasHistory:
          (j.containsKey('has_history') || j.containsKey('hasHistory')) && (j['has_history'] ?? j['hasHistory']) != null
          ? asBool(j['has_history'] ?? j['hasHistory'])
          : null,
      titleSource: asStr(j['title_source'] ?? j['titleSource']),
      createdAt: dateFromMs(j['createdAt'] ?? j['created_at']),
      updatedAt: dateFromMs(j['updatedAt'] ?? j['updated_at']),
      snapshotJson: asStrOrNull(j['snapshotJson'] ?? j['snapshot_json']),
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'nodeId': nodeId,
    'workspacePath': workspacePath,
    'workspaceName': workspaceName,
    'gitBranch': gitBranch,
    if (worktreePath.isNotEmpty) 'worktreePath': worktreePath,
    'title': title,
    'state': state.wire,
    'approvalPolicy': approvalPolicy.wire,
    'reasoningEffort': reasoningEffort.wire,
    'executionTier': executionTier.wire,
    'modelRef': modelRef,
    'engineId': engineId,
    'lastAckedSeq': lastAckedSeq,
    'unreadApprovals': unreadApprovals,
    'pinned': pinned,
    'totalInputTokens': totalInputTokens,
    'totalOutputTokens': totalOutputTokens,
    'estimatedUsd': estimatedUsd,
    'lastPreview': lastPreview,
    'activeAgentCount': activeAgentCount,
    'filesChanged': filesChanged,
    'additions': additions,
    'deletions': deletions,
    'lastCompletedSeq': lastCompletedSeq,
    'lastCompletedAtMs': lastCompletedAtMs,
    'lastReadSeq': lastReadSeq,
    'lastReadAtMs': lastReadAtMs,
    'archived': archived,
    'queuedCount': queuedCount,
    if (hasHistory != null) 'hasHistory': hasHistory,
    if (titleSource.isNotEmpty) 'titleSource': titleSource,
    'createdAt': createdAt.millisecondsSinceEpoch,
    'updatedAt': updatedAt.millisecondsSinceEpoch,
    'snapshotJson': snapshotJson,
  };
}

/// Server-persisted follow-up turn queued for execution when the active turn completes.
class WorkQueuedMessage {
  const WorkQueuedMessage({
    required this.queueId,
    required this.sessionId,
    this.clientMsgId = '',
    this.prompt = '',
    this.images = const [],
    this.modelRef = '',
    this.reasoningEffort = '',
    this.executionTier = '',
    this.approvalPolicy = '',
    this.position = 0,
    this.createdAt = 0,
    this.updatedAt = 0,
  });

  final String queueId;
  final String sessionId;
  final String clientMsgId;
  final String prompt;
  final List<String> images;
  final String modelRef;
  final String reasoningEffort;
  final String executionTier;
  final String approvalPolicy;
  final int position;
  final int createdAt;
  final int updatedAt;

  WorkQueuedMessage copyWith({
    String? queueId,
    String? sessionId,
    String? clientMsgId,
    String? prompt,
    List<String>? images,
    String? modelRef,
    String? reasoningEffort,
    String? executionTier,
    String? approvalPolicy,
    int? position,
    int? createdAt,
    int? updatedAt,
  }) => WorkQueuedMessage(
    queueId: queueId ?? this.queueId,
    sessionId: sessionId ?? this.sessionId,
    clientMsgId: clientMsgId ?? this.clientMsgId,
    prompt: prompt ?? this.prompt,
    images: images ?? this.images,
    modelRef: modelRef ?? this.modelRef,
    reasoningEffort: reasoningEffort ?? this.reasoningEffort,
    executionTier: executionTier ?? this.executionTier,
    approvalPolicy: approvalPolicy ?? this.approvalPolicy,
    position: position ?? this.position,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  factory WorkQueuedMessage.fromJson(Map<String, dynamic> j) => WorkQueuedMessage(
    queueId: asStr(j['queue_id'] ?? j['queueId']),
    sessionId: asStr(j['session_id'] ?? j['sessionId']),
    clientMsgId: asStr(j['client_msg_id'] ?? j['clientMsgId']),
    prompt: asStr(j['prompt']),
    images: asList(j['images']).map((e) => e.toString()).where((e) => e.isNotEmpty).toList(),
    modelRef: asStr(j['model_ref'] ?? j['modelRef']),
    reasoningEffort: asStr(j['reasoning_effort'] ?? j['reasoningEffort']),
    executionTier: asStr(j['execution_tier'] ?? j['executionTier']),
    approvalPolicy: asStr(j['approval_policy'] ?? j['approvalPolicy']),
    position: asInt(j['position']),
    createdAt: asInt(j['created_at'] ?? j['createdAt']),
    updatedAt: asInt(j['updated_at'] ?? j['updatedAt']),
  );

  Map<String, dynamic> toJson() => {
    'queue_id': queueId,
    'session_id': sessionId,
    'client_msg_id': clientMsgId,
    'prompt': prompt,
    'images': images,
    'model_ref': modelRef,
    'reasoning_effort': reasoningEffort,
    'execution_tier': executionTier,
    'approval_policy': approvalPolicy,
    'position': position,
    'created_at': createdAt,
    'updated_at': updatedAt,
  };
}

/// Authoritative event envelope from the remote daemon event ledger.
class WorkEvent {
  const WorkEvent({
    this.proto = 1,
    required this.eventId,
    this.nodeId = '',
    required this.sessionId,
    this.turnId,
    this.itemId,
    required this.seq,
    required this.tsMs,
    required this.type,
    this.payload = const {},
  });

  final int proto;
  final String eventId;
  final String nodeId;
  final String sessionId;
  final String? turnId;
  final String? itemId;
  final int seq;
  final int tsMs;
  final String type;
  final Map<String, dynamic> payload;

  DateTime get timestamp => DateTime.fromMillisecondsSinceEpoch(tsMs);

  factory WorkEvent.fromJson(Map<String, dynamic> j) => WorkEvent(
    proto: asInt(j['proto'], 1),
    eventId: asStr(j['event_id'] ?? j['eventId'], newId()),
    nodeId: asStr(j['node_id'] ?? j['nodeId']),
    sessionId: asStr(j['session_id'] ?? j['sessionId']),
    turnId: asStrOrNull(j['turn_id'] ?? j['turnId']),
    itemId: asStrOrNull(j['item_id'] ?? j['itemId']),
    seq: asInt(j['seq']),
    tsMs: asInt(j['ts_ms'] ?? j['ts'] ?? j['tsMs'], DateTime.now().millisecondsSinceEpoch),
    type: asStr(j['type']),
    payload: asMap(j['payload']),
  );

  Map<String, dynamic> toJson() => {
    'proto': proto,
    'event_id': eventId,
    'node_id': nodeId,
    'session_id': sessionId,
    if (turnId != null) 'turn_id': turnId,
    if (itemId != null) 'item_id': itemId,
    'seq': seq,
    'ts_ms': tsMs,
    'type': type,
    'payload': payload,
  };
}

/// A single step inside the Mission Plan checklist.
class WorkPlanStep {
  const WorkPlanStep({
    required this.id,
    required this.title,
    this.status = WorkPlanStepStatus.pending,
    this.detail,
    this.targetEventSeq,
  });

  final String id;
  final String title;
  final WorkPlanStepStatus status;
  final String? detail;
  final int? targetEventSeq;

  WorkPlanStep copyWith({String? title, WorkPlanStepStatus? status, String? detail, int? targetEventSeq}) =>
      WorkPlanStep(
        id: id,
        title: title ?? this.title,
        status: status ?? this.status,
        detail: detail ?? this.detail,
        targetEventSeq: targetEventSeq ?? this.targetEventSeq,
      );

  factory WorkPlanStep.fromJson(Map<String, dynamic> j) => WorkPlanStep(
    id: asStr(j['id'], newId()),
    title: asStr(j['title'] ?? j['step']),
    status: WorkPlanStepStatus.fromWire(j['status']),
    detail: asStrOrNull(j['detail']),
    targetEventSeq: asIntOrNull(j['target_event_seq'] ?? j['targetEventSeq']),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'status': status.wire,
    if (detail != null) 'detail': detail,
    if (targetEventSeq != null) 'target_event_seq': targetEventSeq,
  };
}

/// Structured tool execution state reduced from `tool.*` events.
class WorkToolCall {
  const WorkToolCall({
    required this.callId,
    this.itemId,
    this.turnId,
    required this.kind,
    required this.title,
    this.argsPreview = '',
    this.args = const {},
    this.riskLevel = WorkRiskLevel.l1,
    this.output = '',
    this.stderr = '',
    this.status = 'running',
    this.exitCode,
    this.durationMs,
    this.summary,
    this.truncated = false,
    bool isError = false,
    required this.startedAtMs,
    this.completedAtMs,
    this.parentCallId,
    required this.seq,
  }) : _explicitError = isError;

  final String callId;
  final String? itemId;
  final String? turnId;

  /// One of `shell`, `file_read`, `file_edit`, `search`, `mcp`, `web_search`, `subagent`, `dynamic_tool`.
  final String kind;
  final String title;
  final String argsPreview;
  final Map<String, dynamic> args;
  final WorkRiskLevel riskLevel;
  final String output;
  final String stderr;
  final String status;
  final int? exitCode;
  final int? durationMs;
  final String? summary;
  final bool truncated;
  final bool _explicitError;
  final int startedAtMs;
  final int? completedAtMs;
  final String? parentCallId;
  final int seq;

  static const Set<String> _kNonTerminalStatuses = {
    'running',
    'in_progress',
    'inprogress',
    'pending',
    'started',
    'queued',
    'active',
    'executing',
  };

  /// Normalizes a status received on a terminal tool event so non-terminal
  /// or empty strings can never leave [isRunning] stuck `true`.
  static String normalizeTerminalStatus(String rawStatus, {required bool isError}) {
    final lower = rawStatus.trim().toLowerCase();
    if (lower.isEmpty || _kNonTerminalStatuses.contains(lower)) {
      return isError ? 'failed' : 'completed';
    }
    return switch (lower) {
      'canceled' || 'cancelled' || 'aborted' || 'stopped' || 'interrupted' => 'cancelled',
      'rejected' || 'declined' => 'declined',
      'denied' => 'denied',
      'failed' || 'error' || 'errored' || 'timeout' || 'timed_out' => 'failed',
      'done' ||
      'ok' ||
      'success' ||
      'succeeded' ||
      'finished' ||
      'skipped' ||
      'completed' => isError ? 'failed' : 'completed',
      _ => isError ? 'failed' : lower,
    };
  }

  bool get isRunning => _kNonTerminalStatuses.contains(status.trim().toLowerCase());
  bool get isError {
    if (_explicitError) return true;
    final lower = status.trim().toLowerCase();
    return lower == 'failed' ||
        lower == 'error' ||
        lower == 'denied' ||
        lower == 'declined' ||
        lower == 'cancelled' ||
        lower == 'canceled' ||
        (exitCode != null && exitCode != 0);
  }

  /// True for consecutive read-only L0 exploration tools that collapse into [WorkExplorationGroup].
  bool get isReadOnlyExploration {
    if (riskLevel == WorkRiskLevel.l0) return true;
    final lower = kind.toLowerCase();
    return lower == 'file_read' ||
        lower == 'read' ||
        lower == 'search' ||
        lower == 'list_files' ||
        lower == 'grep' ||
        lower == 'glob' ||
        lower == 'ls' ||
        lower == 'web_search' ||
        lower == 'web_fetch';
  }

  WorkToolCall copyWith({
    String? kind,
    String? title,
    String? argsPreview,
    Map<String, dynamic>? args,
    WorkRiskLevel? riskLevel,
    String? output,
    String? stderr,
    String? status,
    int? exitCode,
    int? durationMs,
    String? summary,
    bool? truncated,
    bool? isError,
    int? completedAtMs,
  }) => WorkToolCall(
    callId: callId,
    itemId: itemId,
    turnId: turnId,
    kind: kind ?? this.kind,
    title: title ?? this.title,
    argsPreview: argsPreview ?? this.argsPreview,
    args: args ?? this.args,
    riskLevel: riskLevel ?? this.riskLevel,
    output: output ?? this.output,
    stderr: stderr ?? this.stderr,
    status: status ?? this.status,
    exitCode: exitCode ?? this.exitCode,
    durationMs: durationMs ?? this.durationMs,
    summary: summary ?? this.summary,
    truncated: truncated ?? this.truncated,
    isError: isError ?? _explicitError,
    startedAtMs: startedAtMs,
    completedAtMs: completedAtMs ?? this.completedAtMs,
    parentCallId: parentCallId,
    seq: seq,
  );
}

/// Merged group of consecutive L0 read-only exploration tool calls.
class WorkExplorationGroup {
  const WorkExplorationGroup({
    required this.id,
    this.turnId,
    required this.calls,
    required this.startedAtMs,
    this.completedAtMs,
  });

  final String id;
  final String? turnId;
  final List<WorkToolCall> calls;
  final int startedAtMs;
  final int? completedAtMs;

  bool get isRunning => calls.any((c) => c.isRunning);

  int get fileReadCount => calls.where((c) => c.kind == 'file_read' || c.kind == 'read').length;

  int get searchCount => calls.where((c) => c.kind == 'search' || c.kind == 'grep' || c.kind == 'list_files').length;

  int get totalDurationMs {
    final end = completedAtMs;
    if (end != null && end >= startedAtMs) return end - startedAtMs;
    return calls.fold<int>(0, (sum, c) => sum + (c.durationMs ?? 0));
  }
}

/// Zero-token static impact summary attached to approvals and diff updates.
class WorkBlastRadius {
  const WorkBlastRadius({
    this.touchesSensitivePaths = false,
    this.sensitivePaths = const [],
    this.addsDependencies = false,
    this.addedDependencies = const [],
    this.publicSymbolsChanged = 0,
    this.testStatus = 'unknown',
  });

  final bool touchesSensitivePaths;
  final List<String> sensitivePaths;
  final bool addsDependencies;
  final List<String> addedDependencies;
  final int publicSymbolsChanged;

  /// One of `'unknown'`, `'passing'`, `'failing'`, `'not_run'`.
  final String testStatus;

  factory WorkBlastRadius.fromJson(Map<String, dynamic> j) => WorkBlastRadius(
    touchesSensitivePaths: asBool(j['touches_sensitive_paths'] ?? j['touchesSensitivePaths']),
    sensitivePaths: asList(j['sensitive_paths'] ?? j['sensitivePaths']).map((e) => e.toString()).toList(),
    addsDependencies: asBool(j['adds_dependencies'] ?? j['addsDependencies']),
    addedDependencies: asList(j['added_dependencies'] ?? j['addedDependencies']).map((e) => e.toString()).toList(),
    publicSymbolsChanged: asInt(j['public_symbols_changed'] ?? j['publicSymbolsChanged']),
    testStatus: asStr(j['test_status'] ?? j['testStatus'], 'unknown'),
  );

  Map<String, dynamic> toJson() => {
    'touches_sensitive_paths': touchesSensitivePaths,
    'sensitive_paths': sensitivePaths,
    'adds_dependencies': addsDependencies,
    'added_dependencies': addedDependencies,
    'public_symbols_changed': publicSymbolsChanged,
    'test_status': testStatus,
  };
}

/// Selectable option presented inside a Codex `requestUserInput` prompt question.
class WorkUserInputOption {
  const WorkUserInputOption({required this.label, this.description = ''});

  final String label;
  final String description;

  factory WorkUserInputOption.fromJson(Map<String, dynamic> j) =>
      WorkUserInputOption(label: asStr(j['label']), description: asStr(j['description']));
}

/// Interactive question presented by Codex `item/tool/requestUserInput`.
class WorkUserInputQuestion {
  const WorkUserInputQuestion({
    required this.id,
    this.header = '',
    required this.question,
    this.isOther = false,
    this.isSecret = false,
    this.multiSelect = false,
    this.options = const [],
  });

  final String id;
  final String header;
  final String question;
  final bool isOther;
  final bool isSecret;
  final bool multiSelect;
  final List<WorkUserInputOption> options;

  factory WorkUserInputQuestion.fromJson(Map<String, dynamic> j) {
    final rawOptions = asList(j['options']);
    final options = <WorkUserInputOption>[
      for (final opt in rawOptions)
        if (opt is Map)
          WorkUserInputOption.fromJson(asMap(opt))
        else if (asStr(opt).trim().isNotEmpty)
          WorkUserInputOption(label: asStr(opt).trim()),
    ];
    return WorkUserInputQuestion(
      id: asStr(j['id']),
      header: asStr(j['header']),
      question: asStr(j['question']),
      isOther: asBool(j['isOther'] ?? j['is_other']),
      isSecret: asBool(j['isSecret'] ?? j['is_secret']),
      multiSelect: asBool(j['multiSelect'] ?? j['multi_select'] ?? j['multiple']),
      options: options,
    );
  }
}

/// Interactive human-in-the-loop approval request from the remote agent.
class WorkApprovalRequest {
  const WorkApprovalRequest({
    required this.approvalId,
    required this.sessionId,
    this.turnId,
    this.callId,
    required this.kind,
    required this.riskLevel,
    this.riskReasons = const [],
    this.title = '',
    this.command = '',
    this.diffPreview = '',
    this.mcpArgs,
    this.rationale = '',
    this.scopeTags = const [],
    this.suggestedRulePrefix,
    this.allowedDecisions = const [
      WorkApprovalDecision.allowOnce,
      WorkApprovalDecision.allowSession,
      WorkApprovalDecision.deny,
      WorkApprovalDecision.denyAndSteer,
    ],
    this.questions = const [],
    this.blastRadius,
    this.expiresAtMs,
    this.resolved = false,
    this.decision,
    this.resolvedByDevice,
    this.resolvedNote,
    required this.seq,
  });

  final String approvalId;
  final String sessionId;
  final String? turnId;
  final String? callId;
  final String kind;
  final WorkRiskLevel riskLevel;
  final List<String> riskReasons;
  final String title;
  final String command;
  final String diffPreview;
  final Map<String, dynamic>? mcpArgs;
  final String rationale;
  final List<String> scopeTags;
  final String? suggestedRulePrefix;
  final List<WorkApprovalDecision> allowedDecisions;
  final List<WorkUserInputQuestion> questions;
  final WorkBlastRadius? blastRadius;
  final int? expiresAtMs;
  final bool resolved;
  final WorkApprovalDecision? decision;
  final String? resolvedByDevice;
  final String? resolvedNote;
  final int seq;

  bool get isPending => !resolved;
  bool get isUserInput => kind == 'user_input' || questions.isNotEmpty;
  bool get requiresSlideToApprove => riskLevel == WorkRiskLevel.l3;

  WorkApprovalRequest copyWith({
    bool? resolved,
    WorkApprovalDecision? decision,
    String? resolvedByDevice,
    String? resolvedNote,
  }) => WorkApprovalRequest(
    approvalId: approvalId,
    sessionId: sessionId,
    turnId: turnId,
    callId: callId,
    kind: kind,
    riskLevel: riskLevel,
    riskReasons: riskReasons,
    title: title,
    command: command,
    diffPreview: diffPreview,
    mcpArgs: mcpArgs,
    rationale: rationale,
    scopeTags: scopeTags,
    suggestedRulePrefix: suggestedRulePrefix,
    allowedDecisions: allowedDecisions,
    questions: questions,
    blastRadius: blastRadius,
    expiresAtMs: expiresAtMs,
    resolved: resolved ?? this.resolved,
    decision: decision ?? this.decision,
    resolvedByDevice: resolvedByDevice ?? this.resolvedByDevice,
    resolvedNote: resolvedNote ?? this.resolvedNote,
    seq: seq,
  );

  factory WorkApprovalRequest.fromJson(Map<String, dynamic> j, {required String sessionId, int seq = 0}) {
    final risk = WorkRiskLevel.fromWire(j['risk_level'] ?? j['riskLevel'], WorkRiskLevel.l1);
    final rawAllowed = asList(j['allowed_decisions'] ?? j['allowedDecisions']);
    final parsedAllowed = rawAllowed.isEmpty
        ? (risk == WorkRiskLevel.l3
              ? const [WorkApprovalDecision.allowOnce, WorkApprovalDecision.deny, WorkApprovalDecision.denyAndSteer]
              : const [
                  WorkApprovalDecision.allowOnce,
                  WorkApprovalDecision.allowSession,
                  WorkApprovalDecision.deny,
                  WorkApprovalDecision.denyAndSteer,
                ])
        : rawAllowed.map(WorkApprovalDecision.fromWire).toList();
    // Red-team invariant: L3 high-risk operations never permit rule-level auto allow.
    final safeAllowed = risk == WorkRiskLevel.l3
        ? parsedAllowed.where((d) => d != WorkApprovalDecision.allowRule).toList()
        : parsedAllowed;
    final rawBlast = asMapOrNull(j['blast_radius'] ?? j['blastRadius']);
    return WorkApprovalRequest(
      approvalId: asStr(j['approval_id'] ?? j['approvalId'], newId()),
      sessionId: asStr(j['session_id'] ?? j['sessionId'], sessionId),
      turnId: asStrOrNull(j['turn_id'] ?? j['turnId']),
      callId: asStrOrNull(j['call_id'] ?? j['callId']),
      kind: asStr(j['kind'] ?? j['action_type'], 'command'),
      riskLevel: risk,
      riskReasons: asList(j['risk_reasons'] ?? j['riskReasons']).map((e) => e.toString()).toList(),
      title: asStr(j['title']),
      command: asStr(j['command'] ?? j['command_or_diff']),
      diffPreview: asStr(j['diff_preview'] ?? j['diffPreview']),
      mcpArgs: asMapOrNull(j['mcp_args'] ?? j['mcpArgs']),
      rationale: asStr(j['rationale']),
      scopeTags: asList(j['scope_tags'] ?? j['scopeTags']).map((e) => e.toString()).toList(),
      suggestedRulePrefix: asStrOrNull(j['suggested_rule_prefix'] ?? j['suggestedRulePrefix']),
      allowedDecisions: safeAllowed,
      questions: mapList(j['questions'], WorkUserInputQuestion.fromJson),
      blastRadius: rawBlast == null ? null : WorkBlastRadius.fromJson(rawBlast),
      expiresAtMs: asIntOrNull(j['expires_at_ms'] ?? j['expires_at'] ?? j['expiresAtMs']),
      resolved: asBool(j['resolved']),
      decision: j['decision'] == null ? null : WorkApprovalDecision.fromWire(j['decision']),
      resolvedByDevice: asStrOrNull(j['resolved_by_device'] ?? j['resolvedByDevice'] ?? j['resolved_by']),
      resolvedNote: asStrOrNull(j['resolved_note'] ?? j['resolvedNote']),
      seq: seq,
    );
  }
}

/// Normalizes diff status strings across Git, Codex, Claude Code, and OpenCode
/// into one of `'A'`, `'M'`, `'D'`, `'R'`.
String normalizeWorkDiffStatus(String raw) {
  switch (raw.trim().toLowerCase()) {
    case 'a':
    case 'added':
    case 'add':
    case 'create':
    case 'created':
    case 'new':
      return 'A';
    case 'd':
    case 'deleted':
    case 'delete':
    case 'remove':
    case 'removed':
      return 'D';
    case 'r':
    case 'renamed':
    case 'rename':
      return 'R';
    default:
      return 'M';
  }
}

/// A single unified diff hunk inside a changed file.
class WorkDiffHunk {
  const WorkDiffHunk({
    required this.id,
    required this.header,
    this.oldStart = 0,
    this.oldLines = 0,
    this.newStart = 0,
    this.newLines = 0,
    this.lines = const [],
    this.raw = '',
  });

  final String id;
  final String header;
  final int oldStart;
  final int oldLines;
  final int newStart;
  final int newLines;
  final List<String> lines;
  final String raw;

  factory WorkDiffHunk.fromJson(Map<String, dynamic> j) => WorkDiffHunk(
    id: asStr(j['id'] ?? j['index'], newId()),
    header: asStr(j['header']),
    oldStart: asInt(j['old_start'] ?? j['oldStart']),
    oldLines: asInt(j['old_lines'] ?? j['oldLines']),
    newStart: asInt(j['new_start'] ?? j['newStart']),
    newLines: asInt(j['new_lines'] ?? j['newLines']),
    lines: asList(j['lines']).map((e) => e.toString()).toList(),
    raw: asStr(j['raw']),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'header': header,
    'old_start': oldStart,
    'old_lines': oldLines,
    'new_start': newStart,
    'new_lines': newLines,
    'lines': lines,
    'raw': raw,
  };
}

/// Structured file diff reported by the remote workspace or git API.
class WorkDiffFile {
  const WorkDiffFile({
    required this.path,
    this.status = 'M',
    this.oldPath,
    this.additions = 0,
    this.deletions = 0,
    this.binary = false,
    this.hunks = const [],
    this.rawDiff = '',
  });

  final String path;

  /// One of `'A'`, `'M'`, `'D'`, `'R'`.
  final String status;
  final String? oldPath;
  final int additions;
  final int deletions;
  final bool binary;
  final List<WorkDiffHunk> hunks;
  final String rawDiff;

  factory WorkDiffFile.fromJson(Map<String, dynamic> j) => WorkDiffFile(
    path: asStr(j['path']),
    status: normalizeWorkDiffStatus(asStr(j['status'], 'M')),
    oldPath: asStrOrNull(j['old_path'] ?? j['oldPath']),
    additions: asInt(j['additions']),
    deletions: asInt(j['deletions']),
    binary: asBool(j['binary'] ?? j['is_binary']),
    hunks: mapList(j['hunks'], WorkDiffHunk.fromJson),
    rawDiff: asStr(j['raw_diff'] ?? j['rawDiff'] ?? j['raw_patch'] ?? j['diff']),
  );

  Map<String, dynamic> toJson() => {
    'path': path,
    'status': status,
    if (oldPath != null) 'old_path': oldPath,
    'additions': additions,
    'deletions': deletions,
    'binary': binary,
    'hunks': hunks.map((h) => h.toJson()).toList(),
    'raw_diff': rawDiff,
  };
}

/// Deliverable artifact generated during a remote work session.
class WorkArtifact {
  const WorkArtifact({
    required this.artifactId,
    required this.kind,
    required this.title,
    this.mime = 'text/plain',
    this.size = 0,
    this.sha256 = '',
    this.url = '',
    this.inlinePreview = '',
  });

  final String artifactId;
  final String kind;
  final String title;
  final String mime;
  final int size;
  final String sha256;
  final String url;
  final String inlinePreview;

  factory WorkArtifact.fromJson(Map<String, dynamic> j) => WorkArtifact(
    artifactId: asStr(j['artifact_id'] ?? j['artifactId'], newId()),
    kind: asStr(j['kind'], 'markdown'),
    title: asStr(j['title'], 'Artifact'),
    mime: asStr(j['mime'], 'text/plain'),
    size: asInt(j['size']),
    sha256: asStr(j['sha256']),
    url: asStr(j['url']),
    inlinePreview: asStr(j['inline_preview'] ?? j['inlinePreview'] ?? j['content']),
  );

  Map<String, dynamic> toJson() => {
    'artifact_id': artifactId,
    'kind': kind,
    'title': title,
    'mime': mime,
    'size': size,
    'sha256': sha256,
    'url': url,
    'inline_preview': inlinePreview,
  };
}

/// Exposed local preview port reverse-proxied by the remote daemon.
class WorkPreviewPort {
  const WorkPreviewPort({
    required this.previewId,
    required this.port,
    this.label = '',
    this.frameworkHint = '',
    required this.previewUrl,
    this.open = true,
    this.openedAtMs = 0,
  });

  final String previewId;
  final int port;
  final String label;
  final String frameworkHint;
  final String previewUrl;
  final bool open;
  final int openedAtMs;

  WorkPreviewPort copyWith({bool? open, String? previewUrl, String? label}) => WorkPreviewPort(
    previewId: previewId,
    port: port,
    label: label ?? this.label,
    frameworkHint: frameworkHint,
    previewUrl: previewUrl ?? this.previewUrl,
    open: open ?? this.open,
    openedAtMs: openedAtMs,
  );

  factory WorkPreviewPort.fromJson(Map<String, dynamic> j, {int openedAtMs = 0}) => WorkPreviewPort(
    previewId: asStr(j['preview_id'] ?? j['previewId'], 'port-${asInt(j['port'])}'),
    port: asInt(j['port']),
    label: asStr(j['label']),
    frameworkHint: asStr(j['framework_hint'] ?? j['frameworkHint']),
    previewUrl: asStr(j['preview_url'] ?? j['previewUrl']),
    open: asBool(j['open'], true),
    openedAtMs: asInt(j['opened_at_ms'] ?? j['openedAtMs'], openedAtMs),
  );
}

/// Sealed timeline entry rendered in the Work Mode agent stream.
sealed class WorkTimelineEntry {
  const WorkTimelineEntry({required this.id, this.turnId, required this.seq, required this.tsMs});

  final String id;
  final String? turnId;
  final int seq;
  final int tsMs;
}

final class UserPromptEntry extends WorkTimelineEntry {
  const UserPromptEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.text,
    this.attachments = const [],
    this.queuedOffline = false,
    this.clientMsgId,
  });

  final String text;
  final List<String> attachments;
  final bool queuedOffline;
  final String? clientMsgId;
}

final class ReasoningEntry extends WorkTimelineEntry {
  const ReasoningEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    this.itemId,
    required this.text,
    this.completed = false,
    this.durationMs,
    this.reasoningEffort = '',
  });

  final String? itemId;
  final String text;
  final bool completed;
  final int? durationMs;
  final String reasoningEffort;
}

final class AssistantMessageEntry extends WorkTimelineEntry {
  const AssistantMessageEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    this.itemId,
    required this.text,
    this.completed = false,
    this.modelId,
    this.reasoningEffort = '',
  });

  final String? itemId;
  final String text;
  final bool completed;
  final String? modelId;
  final String reasoningEffort;
}

final class ExplorationGroupEntry extends WorkTimelineEntry {
  const ExplorationGroupEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.group,
  });

  final WorkExplorationGroup group;
}

final class ToolCallEntry extends WorkTimelineEntry {
  const ToolCallEntry({required super.id, super.turnId, required super.seq, required super.tsMs, required this.call});

  final WorkToolCall call;
}

final class ApprovalEntry extends WorkTimelineEntry {
  const ApprovalEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.request,
  });

  final WorkApprovalRequest request;
}

final class DiffSummaryEntry extends WorkTimelineEntry {
  const DiffSummaryEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.files,
    this.checkpointId,
    this.blastRadius,
  });

  final List<WorkDiffFile> files;
  final String? checkpointId;
  final WorkBlastRadius? blastRadius;

  int get totalAdditions => files.fold<int>(0, (sum, f) => sum + f.additions);
  int get totalDeletions => files.fold<int>(0, (sum, f) => sum + f.deletions);
}

final class ArtifactEntry extends WorkTimelineEntry {
  const ArtifactEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.artifact,
  });

  final WorkArtifact artifact;
}

final class PreviewPortEntry extends WorkTimelineEntry {
  const PreviewPortEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.preview,
  });

  final WorkPreviewPort preview;
}

final class SystemNoticeEntry extends WorkTimelineEntry {
  const SystemNoticeEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.severity,
    required this.message,
    this.code,
  });

  /// One of `'info'`, `'warning'`, `'error'`, `'fatal'`.
  final String severity;
  final String message;
  final String? code;
}

final class AgentActivityEntry extends WorkTimelineEntry {
  const AgentActivityEntry({
    required super.id,
    super.turnId,
    required super.seq,
    required super.tsMs,
    required this.agent,
    required this.eventType,
    this.message = '',
  });

  final WorkAgentInfo agent;

  /// One of `'agent.spawned'`, `'agent.updated'`, `'agent.output'`, `'agent.completed'`, `'agent.failed'`.
  final String eventType;
  final String message;
}

/// Entry in the remote workspace file tree.
class WorkFileEntry {
  const WorkFileEntry({
    required this.path,
    required this.name,
    required this.isDir,
    this.size = 0,
    this.modifiedAtMs,
    this.gitStatus,
    this.children = const [],
  });

  final String path;
  final String name;
  final bool isDir;
  final int size;
  final int? modifiedAtMs;
  final String? gitStatus;
  final List<WorkFileEntry> children;

  factory WorkFileEntry.fromJson(Map<String, dynamic> j) => WorkFileEntry(
    path: asStr(j['path']),
    name: asStr(j['name'], asStr(j['path']).split('/').last),
    isDir: asBool(j['is_dir'] ?? j['isDir']),
    size: asInt(j['size']),
    modifiedAtMs: _normalizeEpochMs(asIntOrNull(j['modified_at_ms'] ?? j['modifiedAtMs'] ?? j['mod_time'])),
    gitStatus: asStrOrNull(j['git_status'] ?? j['gitStatus']),
    children: mapList(j['children'], WorkFileEntry.fromJson),
  );

  Map<String, dynamic> toJson() => {
    'path': path,
    'name': name,
    'is_dir': isDir,
    'size': size,
    if (modifiedAtMs != null) 'modified_at_ms': modifiedAtMs,
    if (gitStatus != null) 'git_status': gitStatus,
    if (children.isNotEmpty) 'children': children.map((c) => c.toJson()).toList(),
  };
}

/// Offline command queued in SQLite `work_outbox` for idempotent replay on reconnect.
class WorkOutboxItem {
  const WorkOutboxItem({
    required this.id,
    required this.sessionId,
    required this.nodeId,
    required this.clientMsgId,
    required this.kind,
    required this.payload,
    this.status = 'pending',
    this.retryCount = 0,
    this.lastError,
    required this.createdAtMs,
  });

  final String id;
  final String sessionId;
  final String nodeId;
  final String clientMsgId;
  final String kind;
  final Map<String, dynamic> payload;
  final String status;
  final int retryCount;
  final String? lastError;
  final int createdAtMs;

  WorkOutboxItem copyWith({String? status, int? retryCount, Object? lastError = _keep}) => WorkOutboxItem(
    id: id,
    sessionId: sessionId,
    nodeId: nodeId,
    clientMsgId: clientMsgId,
    kind: kind,
    payload: payload,
    status: status ?? this.status,
    retryCount: retryCount ?? this.retryCount,
    lastError: identical(lastError, _keep) ? this.lastError : lastError as String?,
    createdAtMs: createdAtMs,
  );
}

/// Clamps an automatic update check interval into `[6, 720]` hours, defaulting
/// non-positive values to `24`.
int clampWorkUpdateIntervalHours(int hours) {
  if (hours <= 0) return 24;
  if (hours < 6) return 6;
  if (hours > 720) return 720;
  return hours;
}

/// Persisted remote daemon auto-update policy.
class WorkUpdatePolicy {
  const WorkUpdatePolicy({
    this.autoCheckEnabled = true,
    this.autoApplyEnabled = false,
    int checkIntervalHours = 24,
    String channel = 'stable',
    this.mirrorPrefix = '',
  }) : checkIntervalHours = checkIntervalHours <= 0
           ? 24
           : (checkIntervalHours < 6 ? 6 : (checkIntervalHours > 720 ? 720 : checkIntervalHours)),
       channel = channel == '' ? 'stable' : channel;

  final bool autoCheckEnabled;
  final bool autoApplyEnabled;
  final int checkIntervalHours;
  final String channel;
  final String mirrorPrefix;

  WorkUpdatePolicy copyWith({
    bool? autoCheckEnabled,
    bool? autoApplyEnabled,
    int? checkIntervalHours,
    String? channel,
    String? mirrorPrefix,
  }) => WorkUpdatePolicy(
    autoCheckEnabled: autoCheckEnabled ?? this.autoCheckEnabled,
    autoApplyEnabled: autoApplyEnabled ?? this.autoApplyEnabled,
    checkIntervalHours: clampWorkUpdateIntervalHours(checkIntervalHours ?? this.checkIntervalHours),
    channel: (channel ?? this.channel).trim().isEmpty ? 'stable' : (channel ?? this.channel).trim(),
    mirrorPrefix: mirrorPrefix ?? this.mirrorPrefix,
  );

  factory WorkUpdatePolicy.fromJson(Map<String, dynamic> j) {
    final rawChannel = asStr(j['channel'], 'stable').trim();
    return WorkUpdatePolicy(
      autoCheckEnabled: asBool(j['auto_check_enabled'] ?? j['autoCheckEnabled'], true),
      autoApplyEnabled: asBool(j['auto_apply_enabled'] ?? j['autoApplyEnabled']),
      checkIntervalHours: clampWorkUpdateIntervalHours(asInt(j['check_interval_hours'] ?? j['checkIntervalHours'], 24)),
      channel: rawChannel.isEmpty ? 'stable' : rawChannel,
      mirrorPrefix: asStr(j['mirror_prefix'] ?? j['mirrorPrefix']).trim(),
    );
  }

  Map<String, dynamic> toJson() => {
    'auto_check_enabled': autoCheckEnabled,
    'auto_apply_enabled': autoApplyEnabled,
    'check_interval_hours': clampWorkUpdateIntervalHours(checkIntervalHours),
    'channel': channel.trim().isEmpty ? 'stable' : channel.trim(),
    'mirror_prefix': mirrorPrefix.trim(),
  };
}

/// Remote WorkPack installation and update status.
class WorkPackStatus {
  const WorkPackStatus({
    this.currentVersion = '',
    this.previousVersion = '',
    this.codexVersion = '',
    this.agentKind = '',
    this.claudeVersion = '',
    this.opencodeVersion = '',
    this.agentCliVersion = '',
    this.channel = 'stable',
    this.packSerial = 0,
    this.protocolVersion = 1,
    this.state = 'idle',
    this.tentative = false,
    this.availableVersion = '',
    this.activeSessionsCount = 0,
    this.compatStatus = 'ok',
    this.lastError = '',
    this.updateAvailable = false,
    this.minAppVersion = '',
    this.lastCheckAtMs = 0,
    this.nextCheckAtMs = 0,
    this.etag = '',
    this.rateLimitedUntilMs = 0,
    this.lastCheckStatus = '',
    this.policy,
  });

  final String currentVersion;
  final String previousVersion;
  final String codexVersion;
  final String agentKind;
  final String claudeVersion;
  final String opencodeVersion;
  final String agentCliVersion;
  final String channel;
  final int packSerial;
  final int protocolVersion;
  final String state;
  final bool tentative;
  final String availableVersion;
  final int activeSessionsCount;
  final String compatStatus;
  final String lastError;
  final bool updateAvailable;
  final String minAppVersion;
  final int lastCheckAtMs;
  final int nextCheckAtMs;
  final String etag;
  final int rateLimitedUntilMs;
  final String lastCheckStatus;
  final WorkUpdatePolicy? policy;

  /// True once the daemon has performed at least one remote manifest check.
  bool get hasBeenChecked =>
      lastCheckAtMs > 0 || lastCheckStatus.trim().isNotEmpty || availableVersion.trim().isNotEmpty;

  /// Active coding-agent CLI version reported for this daemon instance.
  String get effectiveAgentCliVersion {
    final explicit = agentCliVersion.trim();
    if (explicit.isNotEmpty) return explicit;
    return switch (WorkDeployAgent.fromWire(agentKind)) {
      WorkDeployAgent.claude => claudeVersion.trim(),
      WorkDeployAgent.opencode => opencodeVersion.trim(),
      WorkDeployAgent.codex => codexVersion.trim(),
    };
  }

  bool get hasUpdate {
    if (updateAvailable) return true;
    final avail = availableVersion.trim();
    if (avail.isEmpty) return false;
    final current = currentVersion.trim();
    if (current.isEmpty) return true;
    if (_parseWorkSemver(avail) == null || _parseWorkSemver(current) == null) return false;
    return compareWorkSemver(avail, current) > 0;
  }

  WorkPackStatus copyWith({
    String? currentVersion,
    String? previousVersion,
    String? codexVersion,
    String? agentKind,
    String? claudeVersion,
    String? opencodeVersion,
    String? agentCliVersion,
    String? channel,
    int? packSerial,
    int? protocolVersion,
    String? state,
    bool? tentative,
    String? availableVersion,
    int? activeSessionsCount,
    String? compatStatus,
    String? lastError,
    bool? updateAvailable,
    String? minAppVersion,
    int? lastCheckAtMs,
    int? nextCheckAtMs,
    String? etag,
    int? rateLimitedUntilMs,
    String? lastCheckStatus,
    Object? policy = _keep,
  }) => WorkPackStatus(
    currentVersion: currentVersion ?? this.currentVersion,
    previousVersion: previousVersion ?? this.previousVersion,
    codexVersion: codexVersion ?? this.codexVersion,
    agentKind: agentKind ?? this.agentKind,
    claudeVersion: claudeVersion ?? this.claudeVersion,
    opencodeVersion: opencodeVersion ?? this.opencodeVersion,
    agentCliVersion: agentCliVersion ?? this.agentCliVersion,
    channel: channel ?? this.channel,
    packSerial: packSerial ?? this.packSerial,
    protocolVersion: protocolVersion ?? this.protocolVersion,
    state: state ?? this.state,
    tentative: tentative ?? this.tentative,
    availableVersion: availableVersion ?? this.availableVersion,
    activeSessionsCount: activeSessionsCount ?? this.activeSessionsCount,
    compatStatus: compatStatus ?? this.compatStatus,
    lastError: lastError ?? this.lastError,
    updateAvailable: updateAvailable ?? this.updateAvailable,
    minAppVersion: minAppVersion ?? this.minAppVersion,
    lastCheckAtMs: lastCheckAtMs ?? this.lastCheckAtMs,
    nextCheckAtMs: nextCheckAtMs ?? this.nextCheckAtMs,
    etag: etag ?? this.etag,
    rateLimitedUntilMs: rateLimitedUntilMs ?? this.rateLimitedUntilMs,
    lastCheckStatus: lastCheckStatus ?? this.lastCheckStatus,
    policy: identical(policy, _keep) ? this.policy : policy as WorkUpdatePolicy?,
  );

  factory WorkPackStatus.fromJson(Map<String, dynamic> j) {
    final current = asStr(j['current_version'] ?? j['currentVersion']);
    final available = asStr(j['available_version'] ?? j['availableVersion']);
    final hasExplicitUpdateFlag = j.containsKey('update_available') || j.containsKey('updateAvailable');
    final parsedUpdateAvailable = hasExplicitUpdateFlag
        ? asBool(j['update_available'] ?? j['updateAvailable'])
        : (available.trim().isNotEmpty &&
              current.trim().isNotEmpty &&
              _parseWorkSemver(available) != null &&
              _parseWorkSemver(current) != null &&
              compareWorkSemver(available, current) > 0);
    final rawPolicy = asMapOrNull(j['policy']);
    return WorkPackStatus(
      currentVersion: current,
      previousVersion: asStr(j['previous_version'] ?? j['previousVersion']),
      codexVersion: asStr(j['codex_version'] ?? j['codexVersion']),
      agentKind: asStr(j['agent_kind'] ?? j['agentKind']),
      claudeVersion: asStr(j['claude_version'] ?? j['claudeVersion']),
      opencodeVersion: asStr(j['opencode_version'] ?? j['opencodeVersion']),
      agentCliVersion: asStr(j['agent_cli_version'] ?? j['agentCliVersion']),
      channel: asStr(j['channel'], 'stable'),
      packSerial: asInt(j['pack_serial'] ?? j['packSerial']),
      protocolVersion: asInt(j['protocol_version'] ?? j['protocolVersion'], 1),
      state: asStr(j['state'], 'idle'),
      tentative: asBool(j['tentative']),
      availableVersion: available,
      activeSessionsCount: asInt(j['active_sessions_count'] ?? j['activeSessionsCount']),
      compatStatus: asStr(j['compat_status'] ?? j['compatStatus'], 'ok'),
      lastError: asStr(j['last_error'] ?? j['lastError']),
      updateAvailable: parsedUpdateAvailable,
      minAppVersion: asStr(j['min_app_version'] ?? j['minAppVersion']),
      lastCheckAtMs: asInt(j['last_check_at_ms'] ?? j['lastCheckAtMs'] ?? j['last_check_at'] ?? j['lastCheckAt']),
      nextCheckAtMs: asInt(j['next_check_at_ms'] ?? j['nextCheckAtMs'] ?? j['next_check_at'] ?? j['nextCheckAt']),
      etag: asStr(j['etag']),
      rateLimitedUntilMs: asInt(
        j['rate_limited_until_ms'] ?? j['rateLimitedUntilMs'] ?? j['rate_limited_until'] ?? j['rateLimitedUntil'],
      ),
      lastCheckStatus: asStr(j['last_check_status'] ?? j['lastCheckStatus']),
      policy: rawPolicy == null ? null : WorkUpdatePolicy.fromJson(rawPolicy),
    );
  }

  Map<String, dynamic> toJson() => {
    'current_version': currentVersion,
    'previous_version': previousVersion,
    'codex_version': codexVersion,
    if (agentKind.isNotEmpty) 'agent_kind': agentKind,
    if (claudeVersion.isNotEmpty) 'claude_version': claudeVersion,
    if (opencodeVersion.isNotEmpty) 'opencode_version': opencodeVersion,
    if (agentCliVersion.isNotEmpty) 'agent_cli_version': agentCliVersion,
    'channel': channel,
    'pack_serial': packSerial,
    'protocol_version': protocolVersion,
    'state': state,
    'tentative': tentative,
    'available_version': availableVersion,
    'active_sessions_count': activeSessionsCount,
    'compat_status': compatStatus,
    'last_error': lastError,
    'update_available': updateAvailable,
    'min_app_version': minAppVersion,
    'last_check_at': lastCheckAtMs,
    'next_check_at': nextCheckAtMs,
    'etag': etag,
    'rate_limited_until': rateLimitedUntilMs,
    'last_check_status': lastCheckStatus,
    if (policy != null) 'policy': policy!.toJson(),
  };
}

/// Compatibility assessment category comparing client, daemon, and cloud versions.
enum WorkVersionMismatchKind {
  upToDate,
  serverOutdatedForClient,
  cloudUpdateAvailable,
  clientOutdatedForServer,
  unknown,
}

/// Evaluated version relationship for a remote Work node.
class WorkVersionAssessment {
  const WorkVersionAssessment({
    required this.kind,
    required this.clientVersion,
    required this.serverVersion,
    this.cloudVersion = '',
    this.minAppVersion = '',
    this.lastCheckAtMs = 0,
    this.hasExplicitCheck = false,
  });

  final WorkVersionMismatchKind kind;
  final String clientVersion;
  final String serverVersion;
  final String cloudVersion;
  final String minAppVersion;
  final int lastCheckAtMs;
  final bool hasExplicitCheck;

  /// True once the daemon has checked remote release metadata at least once.
  bool get hasBeenChecked => hasExplicitCheck || lastCheckAtMs > 0 || cloudVersion.trim().isNotEmpty;

  /// True when versions match locally but no remote update check has run yet.
  bool get isUnchecked =>
      kind == WorkVersionMismatchKind.unknown || (!hasBeenChecked && kind == WorkVersionMismatchKind.upToDate);

  /// True when a real update is available from either client mismatch or cloud release.
  bool get hasActualUpdate =>
      kind == WorkVersionMismatchKind.serverOutdatedForClient || kind == WorkVersionMismatchKind.cloudUpdateAvailable;

  bool get hasMismatch => kind != WorkVersionMismatchKind.upToDate && kind != WorkVersionMismatchKind.unknown;

  bool get canUpgradeServer => hasActualUpdate;

  String get summaryZh => switch (kind) {
    WorkVersionMismatchKind.upToDate =>
      hasBeenChecked ? '服务端与客户端版本已对齐 ($serverVersion)' : '版本已对齐 ($serverVersion)，尚未检测云端更新',
    WorkVersionMismatchKind.serverOutdatedForClient => '服务端版本较旧 ($serverVersion < $clientVersion)，建议一键升级',
    WorkVersionMismatchKind.cloudUpdateAvailable => '云端发现新版本 ($cloudVersion，当前 $serverVersion)',
    WorkVersionMismatchKind.clientOutdatedForServer =>
      _parseWorkSemver(minAppVersion) != null &&
              _parseWorkSemver(clientVersion) != null &&
              compareWorkSemver(clientVersion, minAppVersion) < 0
          ? '客户端版本过低 ($clientVersion)，服务端最低要求 $minAppVersion'
          : '客户端版本较旧 ($clientVersion < $serverVersion)，建议升级应用',
    WorkVersionMismatchKind.unknown => '未知服务端版本',
  };

  String get summaryEn => switch (kind) {
    WorkVersionMismatchKind.upToDate =>
      hasBeenChecked
          ? 'Server and client are up to date ($serverVersion)'
          : 'Matches client ($serverVersion); cloud updates not checked yet',
    WorkVersionMismatchKind.serverOutdatedForClient =>
      'Server is outdated ($serverVersion < $clientVersion); upgrade recommended',
    WorkVersionMismatchKind.cloudUpdateAvailable =>
      'New cloud version available ($cloudVersion, current $serverVersion)',
    WorkVersionMismatchKind.clientOutdatedForServer =>
      _parseWorkSemver(minAppVersion) != null &&
              _parseWorkSemver(clientVersion) != null &&
              compareWorkSemver(clientVersion, minAppVersion) < 0
          ? 'Client version $clientVersion is below minimum required $minAppVersion'
          : 'Client is outdated ($clientVersion < $serverVersion); please update the app',
    WorkVersionMismatchKind.unknown => 'Server version unknown',
  };
}

final _digitsOnlyPattern = RegExp(r'^\d+$');
final _workSemverPrefixPattern = RegExp(r'^v?\d+(\.\d+)*', caseSensitive: false);
final _workSemverCorePattern = RegExp(r'^\d+(\.\d+)*(?:[-+].*)?$');

/// Compares two semantic version strings while normalizing leading `v`/`V`,
/// ignoring `+build` metadata, padding 3-part vs 4-part cores with `0`
/// (so `'2.2.0'` equals `'2.2.0.0'`), and ordering prereleases before release.
int compareWorkSemver(String a, String b) {
  final pa = _parseWorkSemver(a) ?? const (core: <int>[0], prerelease: <String>[]);
  final pb = _parseWorkSemver(b) ?? const (core: <int>[0], prerelease: <String>[]);

  var maxLen = pa.core.length > pb.core.length ? pa.core.length : pb.core.length;
  if (maxLen < 3) maxLen = 3;
  for (var i = 0; i < maxLen; i++) {
    final va = i < pa.core.length ? pa.core[i] : 0;
    final vb = i < pb.core.length ? pb.core[i] : 0;
    if (va < vb) return -1;
    if (va > vb) return 1;
  }

  if (pa.prerelease.isEmpty && pb.prerelease.isEmpty) return 0;
  if (pa.prerelease.isEmpty) return 1;
  if (pb.prerelease.isEmpty) return -1;

  final minPre = pa.prerelease.length < pb.prerelease.length ? pa.prerelease.length : pb.prerelease.length;
  for (var i = 0; i < minPre; i++) {
    final ia = pa.prerelease[i];
    final ib = pb.prerelease[i];
    if (ia == ib) continue;
    final aNum = _digitsOnlyPattern.hasMatch(ia);
    final bNum = _digitsOnlyPattern.hasMatch(ib);
    if (aNum && bNum) {
      final na = BigInt.parse(ia);
      final nb = BigInt.parse(ib);
      final cmp = na.compareTo(nb);
      if (cmp != 0) return cmp;
      continue;
    }
    if (aNum != bNum) return aNum ? -1 : 1;
    final cmp = ia.compareTo(ib);
    if (cmp != 0) return cmp < 0 ? -1 : 1;
  }
  if (pa.prerelease.length < pb.prerelease.length) return -1;
  if (pa.prerelease.length > pb.prerelease.length) return 1;
  return 0;
}

({List<int> core, List<String> prerelease})? _parseWorkSemver(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || !_workSemverPrefixPattern.hasMatch(trimmed)) {
    return null;
  }
  var s = trimmed;
  if (s.startsWith('v') || s.startsWith('V')) {
    s = s.substring(1);
  }
  final plusIdx = s.indexOf('+');
  if (plusIdx >= 0) {
    s = s.substring(0, plusIdx);
  }
  String corePart = s;
  String prePart = '';
  final dashIdx = s.indexOf('-');
  if (dashIdx >= 0) {
    corePart = s.substring(0, dashIdx);
    prePart = s.substring(dashIdx + 1);
  }
  if (corePart.isEmpty) return null;
  final core = <int>[];
  for (final seg in corePart.split('.')) {
    final parsed = int.tryParse(seg.trim());
    if (parsed == null) return null;
    core.add(parsed);
  }
  final prerelease = prePart.isEmpty ? const <String>[] : prePart.split('.');
  return (core: core, prerelease: prerelease);
}

/// Evaluates client, server, and optional cloud/minimum version compatibility.
WorkVersionAssessment evaluateNodeVersionStatus({
  required String clientVersion,
  required String serverVersion,
  String cloudVersion = '',
  String minAppVersion = '',
  int lastCheckAtMs = 0,
  bool hasBeenChecked = false,
}) {
  final client = clientVersion.trim();
  final server = serverVersion.trim();
  final cloud = cloudVersion.trim();
  final minApp = minAppVersion.trim();

  if (server.isEmpty || _parseWorkSemver(server) == null) {
    return WorkVersionAssessment(
      kind: WorkVersionMismatchKind.unknown,
      clientVersion: client,
      serverVersion: server,
      cloudVersion: cloud,
      minAppVersion: minApp,
      lastCheckAtMs: lastCheckAtMs,
      hasExplicitCheck: hasBeenChecked,
    );
  }
  final hasValidClient = _parseWorkSemver(client) != null;
  final hasValidMinApp = _parseWorkSemver(minApp) != null;
  final hasValidCloud = _parseWorkSemver(cloud) != null;
  if (hasValidMinApp && hasValidClient && compareWorkSemver(client, minApp) < 0) {
    return WorkVersionAssessment(
      kind: WorkVersionMismatchKind.clientOutdatedForServer,
      clientVersion: client,
      serverVersion: server,
      cloudVersion: cloud,
      minAppVersion: minApp,
      lastCheckAtMs: lastCheckAtMs,
      hasExplicitCheck: hasBeenChecked,
    );
  }
  if (hasValidClient && compareWorkSemver(server, client) < 0) {
    return WorkVersionAssessment(
      kind: WorkVersionMismatchKind.serverOutdatedForClient,
      clientVersion: client,
      serverVersion: server,
      cloudVersion: cloud,
      minAppVersion: minApp,
      lastCheckAtMs: lastCheckAtMs,
      hasExplicitCheck: hasBeenChecked,
    );
  }
  if (hasValidCloud && compareWorkSemver(cloud, server) > 0) {
    return WorkVersionAssessment(
      kind: WorkVersionMismatchKind.cloudUpdateAvailable,
      clientVersion: client,
      serverVersion: server,
      cloudVersion: cloud,
      minAppVersion: minApp,
      lastCheckAtMs: lastCheckAtMs,
      hasExplicitCheck: hasBeenChecked,
    );
  }
  if (hasValidClient && compareWorkSemver(server, client) > 0) {
    return WorkVersionAssessment(
      kind: WorkVersionMismatchKind.clientOutdatedForServer,
      clientVersion: client,
      serverVersion: server,
      cloudVersion: cloud,
      minAppVersion: minApp,
      lastCheckAtMs: lastCheckAtMs,
      hasExplicitCheck: hasBeenChecked,
    );
  }
  if (!hasValidClient) {
    return WorkVersionAssessment(
      kind: WorkVersionMismatchKind.unknown,
      clientVersion: client,
      serverVersion: server,
      cloudVersion: cloud,
      minAppVersion: minApp,
      lastCheckAtMs: lastCheckAtMs,
      hasExplicitCheck: hasBeenChecked,
    );
  }
  return WorkVersionAssessment(
    kind: WorkVersionMismatchKind.upToDate,
    clientVersion: client,
    serverVersion: server,
    cloudVersion: cloud,
    minAppVersion: minApp,
    lastCheckAtMs: lastCheckAtMs,
    hasExplicitCheck: hasBeenChecked,
  );
}

final _fourPartTrailingZeroPattern = RegExp(r'^(\d+\.\d+\.\d+)\.0$');

/// Formats a semver version string with a single leading `v` and strips a
/// trailing `.0` only on 4-part `x.y.z.0` versions (e.g. `'2.2.0.0'` -> `'v2.2.0'`).
/// Non-semver strings (e.g. `'source-abc1234'`) are returned trimmed without prefixing `v`.
String formatCleanWorkVersion(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  var s = trimmed;
  while (s.startsWith('v') || s.startsWith('V')) {
    s = s.substring(1);
  }
  s = s.trim();
  if (s.isEmpty) return '';
  if (!_workSemverCorePattern.hasMatch(s)) {
    return trimmed;
  }
  final match = _fourPartTrailingZeroPattern.firstMatch(s);
  if (match != null) {
    s = match.group(1)!;
  }
  return 'v$s';
}

/// Real-time progress update during a remote or phone-relayed WorkPack upgrade.
class WorkUpdateProgress {
  const WorkUpdateProgress({
    this.stage = 'idle',
    this.progress = 0,
    this.message = '',
    this.version = '',
    this.error = '',
  });

  final String stage;
  final double progress;
  final String message;
  final String version;
  final String error;

  bool get isSuccess => stage == 'updated' || stage == 'completed' || stage == 'confirmed';
  bool get isFailure => stage == 'failed' || stage == 'error';
  bool get isTerminal => isSuccess || isFailure || stage == 'rolled_back' || stage == 'idle';

  factory WorkUpdateProgress.fromJson(Map<String, dynamic> j) => WorkUpdateProgress(
    stage: asStr(j['stage'], 'idle'),
    progress: asDouble(j['progress']).clamp(0.0, 1.0),
    message: asStr(j['message']),
    version: asStr(j['version']),
    error: asStr(j['error']),
  );
}

/// Parsed response returned by `POST /api/v1/admin/upgrade`.
class WorkRemoteUpgradeResult {
  const WorkRemoteUpgradeResult({
    this.ok = true,
    this.alreadyUpToDate = false,
    this.restarting = true,
    this.message = '',
    this.packStatus,
    this.raw = const {},
  });

  final bool ok;
  final bool alreadyUpToDate;
  final bool restarting;
  final String message;
  final WorkPackStatus? packStatus;
  final Map<String, dynamic> raw;

  /// True when the daemon reported no restart is needed (already up to date or deferred).
  bool get skippedRestart => alreadyUpToDate || !restarting;
}

/// Terminal outcome category for [WorkAppState.triggerNodeUpgradeDetailed].
enum WorkUpgradeOutcomeStatus { upgraded, alreadyUpToDate, skippedRestart, failed }

/// Structured outcome recorded after attempting a remote WorkPack upgrade.
class WorkUpgradeOutcome {
  const WorkUpgradeOutcome({
    required this.status,
    this.version = '',
    this.message = '',
    this.error = '',
    this.packStatus,
  });

  final WorkUpgradeOutcomeStatus status;
  final String version;
  final String message;
  final String error;
  final WorkPackStatus? packStatus;

  bool get didRestartAndUpgrade => status == WorkUpgradeOutcomeStatus.upgraded;
  bool get skippedRestart =>
      status == WorkUpgradeOutcomeStatus.alreadyUpToDate || status == WorkUpgradeOutcomeStatus.skippedRestart;
}

/// Multi-device secret sync conflict surfaced for explicit user resolution.
class WorkSyncConflict {
  const WorkSyncConflict({
    required this.entityId,
    required this.kind,
    required this.existingMask,
    required this.incomingMask,
    required this.existingDevice,
    required this.incomingDevice,
    required this.detectedAtMs,
    this.sharedKeyCount = 0,
    this.existingKeyCount = 0,
    this.incomingKeyCount = 0,
    this.newKeyCount = 0,
  });

  final String entityId;
  final String kind;
  final String existingMask;
  final String incomingMask;
  final String existingDevice;
  final String incomingDevice;
  final int detectedAtMs;
  final int sharedKeyCount;
  final int existingKeyCount;
  final int incomingKeyCount;
  final int newKeyCount;

  factory WorkSyncConflict.fromJson(Map<String, dynamic> j) => WorkSyncConflict(
    entityId: asStr(j['entity_id'] ?? j['entityId']),
    kind: asStr(j['kind']),
    existingMask: asStr(j['existing_mask'] ?? j['existingMask']),
    incomingMask: asStr(j['incoming_mask'] ?? j['incomingMask']),
    existingDevice: asStr(j['existing_device'] ?? j['existingDevice']),
    incomingDevice: asStr(j['incoming_device'] ?? j['incomingDevice']),
    detectedAtMs: asInt(j['detected_at'] ?? j['detectedAt'] ?? j['detectedAtMs']),
    sharedKeyCount: asInt(j['shared_key_count'] ?? j['sharedKeyCount']),
    existingKeyCount: asInt(j['existing_key_count'] ?? j['existingKeyCount']),
    incomingKeyCount: asInt(j['incoming_key_count'] ?? j['incomingKeyCount']),
    newKeyCount: asInt(j['new_key_count'] ?? j['newKeyCount']),
  );
}

List<String> _workStringList(dynamic v) => asList(v).map((e) => e.toString()).where((e) => e.isNotEmpty).toList();

/// Per-provider merge and deduplication outcome returned by the daemon vault.
class WorkSyncMergedProvider {
  const WorkSyncMergedProvider({
    this.canonicalId = '',
    this.aliasIds = const [],
    this.name = '',
    this.kind = '',
    this.baseUrl = '',
    this.keysAdded = 0,
    this.keysDeduplicated = 0,
    this.keysTotal = 0,
    this.sourceDevices = const [],
    this.maskedKeys = const [],
  });

  final String canonicalId;
  final List<String> aliasIds;
  final String name;
  final String kind;
  final String baseUrl;
  final int keysAdded;
  final int keysDeduplicated;
  final int keysTotal;
  final List<String> sourceDevices;
  final List<String> maskedKeys;

  factory WorkSyncMergedProvider.fromJson(Map<String, dynamic> j) => WorkSyncMergedProvider(
    canonicalId: asStr(j['canonical_id'] ?? j['canonicalId'] ?? j['id']),
    aliasIds: _workStringList(j['alias_ids'] ?? j['aliasIds']),
    name: asStr(j['name']),
    kind: asStr(j['kind']),
    baseUrl: asStr(j['base_url'] ?? j['baseUrl']),
    keysAdded: asInt(j['keys_added'] ?? j['keysAdded']),
    keysDeduplicated: asInt(j['keys_deduplicated'] ?? j['keysDeduplicated']),
    keysTotal: asInt(j['keys_total'] ?? j['keysTotal']),
    sourceDevices: _workStringList(j['source_devices'] ?? j['sourceDevices']),
    maskedKeys: _workStringList(j['masked_keys'] ?? j['maskedKeys']),
  );

  Map<String, dynamic> toJson() => {
    'canonical_id': canonicalId,
    if (aliasIds.isNotEmpty) 'alias_ids': aliasIds,
    'name': name,
    'kind': kind,
    'base_url': baseUrl,
    'keys_added': keysAdded,
    'keys_deduplicated': keysDeduplicated,
    'keys_total': keysTotal,
    if (sourceDevices.isNotEmpty) 'source_devices': sourceDevices,
    if (maskedKeys.isNotEmpty) 'masked_keys': maskedKeys,
  };
}

/// Summary report returned after snapshot/delta sync detailing multi-device merge and dedup.
class WorkSyncMergeReport {
  const WorkSyncMergeReport({
    this.providersAdded = 0,
    this.providersMerged = 0,
    this.providersUnchanged = 0,
    this.providersPreservedOtherDevices = 0,
    this.keysAdded = 0,
    this.keysDeduplicated = 0,
    this.keysTotal = 0,
    this.mergedProviders = const [],
  });

  final int providersAdded;
  final int providersMerged;
  final int providersUnchanged;
  final int providersPreservedOtherDevices;
  final int keysAdded;
  final int keysDeduplicated;
  final int keysTotal;
  final List<WorkSyncMergedProvider> mergedProviders;

  bool get hasData =>
      providersAdded > 0 ||
      providersMerged > 0 ||
      providersUnchanged > 0 ||
      providersPreservedOtherDevices > 0 ||
      keysAdded > 0 ||
      keysDeduplicated > 0 ||
      keysTotal > 0 ||
      mergedProviders.isNotEmpty;

  factory WorkSyncMergeReport.fromJson(Map<String, dynamic> j) => WorkSyncMergeReport(
    providersAdded: asInt(j['providers_added'] ?? j['providersAdded']),
    providersMerged: asInt(j['providers_merged'] ?? j['providersMerged']),
    providersUnchanged: asInt(j['providers_unchanged'] ?? j['providersUnchanged']),
    providersPreservedOtherDevices: asInt(
      j['providers_preserved_other_devices'] ?? j['providersPreservedOtherDevices'],
    ),
    keysAdded: asInt(j['keys_added'] ?? j['keysAdded']),
    keysDeduplicated: asInt(j['keys_deduplicated'] ?? j['keysDeduplicated']),
    keysTotal: asInt(j['keys_total'] ?? j['keysTotal']),
    mergedProviders: mapList(j['merged_providers'] ?? j['mergedProviders'], WorkSyncMergedProvider.fromJson),
  );

  Map<String, dynamic> toJson() => {
    'providers_added': providersAdded,
    'providers_merged': providersMerged,
    'providers_unchanged': providersUnchanged,
    'providers_preserved_other_devices': providersPreservedOtherDevices,
    'keys_added': keysAdded,
    'keys_deduplicated': keysDeduplicated,
    'keys_total': keysTotal,
    if (mergedProviders.isNotEmpty) 'merged_providers': mergedProviders.map((e) => e.toJson()).toList(),
  };
}

/// Non-secret model metadata summary exposed inside [WorkVaultProviderInventory].
class WorkVaultModelSummary {
  const WorkVaultModelSummary({
    required this.id,
    this.localId = '',
    this.displayName = '',
    this.contextLength = 128000,
    this.reasoning = false,
    this.vision = false,
    this.tools = false,
    this.reasoningLevels = const [],
  });

  final String id;
  final String localId;
  final String displayName;
  final int contextLength;
  final bool reasoning;
  final bool vision;
  final bool tools;
  final List<String> reasoningLevels;

  factory WorkVaultModelSummary.fromJson(Map<String, dynamic> j) => WorkVaultModelSummary(
    id: asStr(j['id']),
    localId: asStr(j['local_id'] ?? j['localId']),
    displayName: asStr(j['display_name'] ?? j['displayName']),
    contextLength: asInt(j['context_length'] ?? j['contextLength'], 128000),
    reasoning: asBool(j['reasoning']),
    vision: asBool(j['vision']),
    tools: asBool(j['tools']),
    reasoningLevels: _workStringList(j['reasoning_levels'] ?? j['reasoningLevels']),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    if (localId.isNotEmpty) 'local_id': localId,
    if (displayName.isNotEmpty) 'display_name': displayName,
    'context_length': contextLength,
    'reasoning': reasoning,
    'vision': vision,
    'tools': tools,
    if (reasoningLevels.isNotEmpty) 'reasoning_levels': reasoningLevels,
  };
}

/// Non-secret provider key inventory exposed by `GET /api/v1/sync/status`.
class WorkVaultProviderInventory {
  const WorkVaultProviderInventory({
    required this.id,
    this.aliasIds = const [],
    this.name = '',
    this.kind = '',
    this.baseUrl = '',
    this.keyCount = 0,
    this.maskedKeys = const [],
    this.keyFingerprints = const [],
    this.sourceDevices = const [],
    this.modelCount = 0,
    this.models = const [],
    this.modelsFingerprint = '',
    this.modelEntries = const [],
  });

  final String id;
  final List<String> aliasIds;
  final String name;
  final String kind;
  final String baseUrl;
  final int keyCount;
  final List<String> maskedKeys;
  final List<String> keyFingerprints;
  final List<String> sourceDevices;
  final int modelCount;
  final List<String> models;
  final String modelsFingerprint;
  final List<WorkVaultModelSummary> modelEntries;

  factory WorkVaultProviderInventory.fromJson(Map<String, dynamic> j) => WorkVaultProviderInventory(
    id: asStr(j['id']),
    aliasIds: _workStringList(j['alias_ids'] ?? j['aliasIds']),
    name: asStr(j['name']),
    kind: asStr(j['kind']),
    baseUrl: asStr(j['base_url'] ?? j['baseUrl']),
    keyCount: asInt(j['key_count'] ?? j['keyCount']),
    maskedKeys: _workStringList(j['masked_keys'] ?? j['maskedKeys']),
    keyFingerprints: _workStringList(j['key_fingerprints'] ?? j['keyFingerprints']),
    sourceDevices: _workStringList(j['source_devices'] ?? j['sourceDevices']),
    modelCount: asInt(j['model_count'] ?? j['modelCount']),
    models: _workStringList(j['models']),
    modelsFingerprint: asStr(j['models_fingerprint'] ?? j['modelsFingerprint']),
    modelEntries: mapList(j['model_entries'] ?? j['modelEntries'], WorkVaultModelSummary.fromJson),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    if (aliasIds.isNotEmpty) 'alias_ids': aliasIds,
    'name': name,
    'kind': kind,
    'base_url': baseUrl,
    'key_count': keyCount,
    if (maskedKeys.isNotEmpty) 'masked_keys': maskedKeys,
    if (keyFingerprints.isNotEmpty) 'key_fingerprints': keyFingerprints,
    if (sourceDevices.isNotEmpty) 'source_devices': sourceDevices,
    'model_count': modelCount,
    if (models.isNotEmpty) 'models': models,
    if (modelsFingerprint.isNotEmpty) 'models_fingerprint': modelsFingerprint,
    if (modelEntries.isNotEmpty) 'model_entries': modelEntries.map((e) => e.toJson()).toList(),
  };
}

const Set<String> _kSyncableReasoningLevelNames = {'low', 'medium', 'high', 'xhigh', 'max', 'persistent'};

List<String> _normalizeModelReasoningLevels(Iterable<String> rawLevels, {required String id, required String display}) {
  final isGpt = isGptModelName(id, display);
  final seen = <String>{};
  for (final raw in rawLevels) {
    final s = raw.trim().toLowerCase();
    if (!_kSyncableReasoningLevelNames.contains(s)) continue;
    if (s == 'persistent' && !isGpt) continue;
    seen.add(s);
  }
  final out = seen.isEmpty ? <String>['low', 'medium', 'high', 'xhigh'] : seen.toList();
  out.sort();
  return out;
}

/// Computes the canonical 16-hex-char fingerprint for a provider's model list,
/// matching the Go daemon byte-for-byte.
String workProviderModelsFingerprint(Iterable<ModelConfig> models) {
  final dedup = <String, ModelConfig>{};
  for (final model in models) {
    final id = model.modelId.trim();
    if (id.isEmpty) continue;
    dedup.putIfAbsent(id, () => model);
  }
  if (dedup.isEmpty) return '';
  final sortedIds = dedup.keys.toList()..sort();
  final records = <String>[];
  for (final id in sortedIds) {
    final model = dedup[id]!;
    final display = model.displayName.trim().isEmpty ? id : model.displayName.trim();
    final ctx = model.contextLength <= 0 ? 128000 : model.contextLength;
    final reasoning = model.reasoning ? '1' : '0';
    final vision = model.vision ? '1' : '0';
    final tools = model.tools ? '1' : '0';
    final levels = _normalizeModelReasoningLevels(
      model.effectiveReasoningLevels.map((e) => e.name),
      id: id,
      display: display,
    ).join(',');
    records.add('$id\t$display\t$ctx\t$reasoning\t$vision\t$tools\t$levels');
  }
  final payload = 'mewhub-models-fp-v1\n${records.join('\n')}';
  return sha256HexSync(utf8.encode(payload)).substring(0, 16);
}

/// Returns true when [local]'s models differ from the synced [remote] inventory.
bool hasProviderModelSyncChanges({required ProviderConfig local, required WorkVaultProviderInventory? remote}) {
  if (remote == null) return false;
  if (remote.modelsFingerprint.isNotEmpty) {
    if (remote.sourceDevices.length <= 1) {
      return workProviderModelsFingerprint(local.models) != remote.modelsFingerprint;
    }
    final remoteById = <String, WorkVaultModelSummary>{};
    for (final entry in remote.modelEntries) {
      final id = entry.id.trim();
      if (id.isEmpty) continue;
      remoteById.putIfAbsent(id, () => entry);
    }
    final seenLocal = <String>{};
    for (final model in local.models) {
      final id = model.modelId.trim();
      if (id.isEmpty || !seenLocal.add(id)) continue;
      final entry = remoteById[id];
      if (entry == null) return true;
      final localDisplay = model.displayName.trim().isEmpty ? id : model.displayName.trim();
      final remoteDisplay = entry.displayName.trim().isEmpty ? id : entry.displayName.trim();
      final localCtx = model.contextLength <= 0 ? 128000 : model.contextLength;
      final remoteCtx = entry.contextLength <= 0 ? 128000 : entry.contextLength;
      if (localDisplay != remoteDisplay ||
          localCtx != remoteCtx ||
          model.reasoning != entry.reasoning ||
          model.vision != entry.vision ||
          model.tools != entry.tools) {
        return true;
      }
      final localLevels = _normalizeModelReasoningLevels(
        model.effectiveReasoningLevels.map((e) => e.name),
        id: id,
        display: localDisplay,
      );
      final remoteLevels = _normalizeModelReasoningLevels(entry.reasoningLevels, id: id, display: remoteDisplay);
      if (localLevels.length != remoteLevels.length) return true;
      for (var i = 0; i < localLevels.length; i++) {
        if (localLevels[i] != remoteLevels[i]) return true;
      }
    }
    return false;
  }

  final localIds = local.models.map((m) => m.modelId.trim()).where((id) => id.isNotEmpty).toSet().toList()..sort();
  final remoteIds = remote.models.map((id) => id.trim()).where((id) => id.isNotEmpty).toSet().toList()..sort();
  if (localIds.length != remoteIds.length) return true;
  for (var i = 0; i < localIds.length; i++) {
    if (localIds[i] != remoteIds[i]) return true;
  }
  return false;
}

/// Non-secret vault synchronization status and multi-device key pool inventory.
class WorkVaultSyncStatus {
  const WorkVaultSyncStatus({
    this.mode = '',
    this.locked = false,
    this.revision = 0,
    this.providerCount = 0,
    this.totalKeyCount = 0,
    this.deviceCount = 0,
    this.conflictCount = 0,
    this.updatedAtMs = 0,
    this.providers = const [],
    this.conflicts = const [],
  });

  final String mode;
  final bool locked;
  final int revision;
  final int providerCount;
  final int totalKeyCount;
  final int deviceCount;
  final int conflictCount;
  final int updatedAtMs;
  final List<WorkVaultProviderInventory> providers;
  final List<WorkSyncConflict> conflicts;

  factory WorkVaultSyncStatus.fromJson(Map<String, dynamic> j) {
    final summary = j['summary'] is Map ? asMap(j['summary']) : j;
    final providers = mapList(j['providers'], WorkVaultProviderInventory.fromJson);
    final conflicts = mapList(j['conflicts'], WorkSyncConflict.fromJson);
    return WorkVaultSyncStatus(
      mode: asStr(summary['mode']),
      locked: asBool(summary['locked']),
      revision: asInt(summary['revision']),
      providerCount: asInt(summary['provider_count'] ?? summary['providerCount'], providers.length),
      totalKeyCount: asInt(summary['total_key_count'] ?? summary['totalKeyCount']),
      deviceCount: asInt(summary['device_count'] ?? summary['deviceCount']),
      conflictCount: asInt(summary['conflict_count'] ?? summary['conflictCount'], conflicts.length),
      updatedAtMs: asInt(summary['updated_at'] ?? summary['updatedAt'] ?? summary['updatedAtMs']),
      providers: providers,
      conflicts: conflicts,
    );
  }
}

/// Client-computed fingerprint overlap between local authorized keys and cloud vault inventory.
class WorkCloudKeyOverlapSummary {
  const WorkCloudKeyOverlapSummary({
    this.localUniqueKeys = 0,
    this.localDuplicateKeys = 0,
    this.cloudUniqueKeys = 0,
    this.duplicateOnCloudKeys = 0,
    this.newKeysToAdd = 0,
    this.otherDeviceOnlyKeys = 0,
    this.projectedTotalKeys = 0,
    this.cloudDeviceCount = 0,
  });

  final int localUniqueKeys;
  final int localDuplicateKeys;
  final int cloudUniqueKeys;
  final int duplicateOnCloudKeys;
  final int newKeysToAdd;
  final int otherDeviceOnlyKeys;
  final int projectedTotalKeys;
  final int cloudDeviceCount;
}

/// Remote workspace summary returned by the daemon.
class WorkWorkspaceInfo {
  const WorkWorkspaceInfo({
    required this.id,
    required this.name,
    required this.path,
    this.gitBranch = '',
    this.isGitRepo = false,
    this.dirtyCount = 0,
    this.defaultEngine = '',
    this.defaultModel = '',
    this.approvalPolicy = '',
    this.sandboxNetwork = true,
    this.pinned = false,
    this.branchCount,
    this.hasBranches,
  });

  final String id;
  final String name;
  final String path;
  final String gitBranch;
  final bool isGitRepo;
  final int dirtyCount;
  final String defaultEngine;
  final String defaultModel;
  final String approvalPolicy;
  final bool sandboxNetwork;
  final bool pinned;
  final int? branchCount;
  final bool? hasBranches;

  WorkWorkspaceInfo copyWith({
    String? id,
    String? name,
    String? path,
    String? gitBranch,
    bool? isGitRepo,
    int? dirtyCount,
    String? defaultEngine,
    String? defaultModel,
    String? approvalPolicy,
    bool? sandboxNetwork,
    bool? pinned,
    Object? branchCount = _keep,
    Object? hasBranches = _keep,
  }) => WorkWorkspaceInfo(
    id: id ?? this.id,
    name: name ?? this.name,
    path: path ?? this.path,
    gitBranch: gitBranch ?? this.gitBranch,
    isGitRepo: isGitRepo ?? this.isGitRepo,
    dirtyCount: dirtyCount ?? this.dirtyCount,
    defaultEngine: defaultEngine ?? this.defaultEngine,
    defaultModel: defaultModel ?? this.defaultModel,
    approvalPolicy: approvalPolicy ?? this.approvalPolicy,
    sandboxNetwork: sandboxNetwork ?? this.sandboxNetwork,
    pinned: pinned ?? this.pinned,
    branchCount: identical(branchCount, _keep) ? this.branchCount : branchCount as int?,
    hasBranches: identical(hasBranches, _keep) ? this.hasBranches : hasBranches as bool?,
  );

  factory WorkWorkspaceInfo.fromJson(Map<String, dynamic> j) => WorkWorkspaceInfo(
    id: asStr(j['id'], asStr(j['path'])),
    name: asStr(j['name'], asStr(j['path']).split('/').last),
    path: asStr(j['path']),
    gitBranch: asStr(j['git_branch'] ?? j['gitBranch']),
    isGitRepo: asBool(j['is_git_repo'] ?? j['isGitRepo']),
    dirtyCount: asInt(j['dirty_count'] ?? j['dirtyCount']),
    defaultEngine: asStr(j['default_engine'] ?? j['defaultEngine']),
    defaultModel: asStr(j['default_model'] ?? j['defaultModel']),
    approvalPolicy: asStr(j['approval_policy'] ?? j['approvalPolicy']),
    sandboxNetwork: (j.containsKey('sandbox_network') || j.containsKey('sandboxNetwork'))
        ? asBool(j['sandbox_network'] ?? j['sandboxNetwork'], true)
        : true,
    pinned: asBool(j['pinned']),
    branchCount: asIntOrNull(j['branch_count'] ?? j['branchCount']),
    hasBranches: (j.containsKey('has_branches') || j.containsKey('hasBranches'))
        ? asBool(j['has_branches'] ?? j['hasBranches'])
        : null,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'path': path,
    'git_branch': gitBranch,
    'is_git_repo': isGitRepo,
    'dirty_count': dirtyCount,
    'default_engine': defaultEngine,
    'default_model': defaultModel,
    'approval_policy': approvalPolicy,
    'sandbox_network': sandboxNetwork,
    'pinned': pinned,
    if (branchCount != null) 'branch_count': branchCount,
    if (hasBranches != null) 'has_branches': hasBranches,
  };
}

/// Metadata returned after uploading an attachment to a remote work session.
class WorkUploadedAttachment {
  const WorkUploadedAttachment({
    required this.path,
    this.filename = '',
    this.mimeType = 'application/octet-stream',
    this.size = 0,
  });

  final String path;
  final String filename;
  final String mimeType;
  final int size;

  factory WorkUploadedAttachment.fromJson(Map<String, dynamic> j) => WorkUploadedAttachment(
    path: asStr(j['path']),
    filename: asStr(j['filename']),
    mimeType: asStr(j['mime_type'] ?? j['mimeType'], 'application/octet-stream'),
    size: asInt(j['size']),
  );
}

/// Live or configured MCP server status for a remote work session.
class WorkMcpServerStatus {
  const WorkMcpServerStatus({
    this.id = '',
    required this.name,
    this.url = '',
    this.enabled = true,
    this.status = '',
    this.authStatus = '',
    this.tools = const [],
    this.toolsError = '',
  });

  final String id;
  final String name;
  final String url;
  final bool enabled;
  final String status;
  final String authStatus;
  final List<String> tools;
  final String toolsError;

  factory WorkMcpServerStatus.fromJson(Map<String, dynamic> j) {
    final rawTools = j['tools'];
    final tools = <String>[];
    if (rawTools is List) {
      for (final entry in rawTools) {
        if (entry is Map) {
          final toolName = asStr(entry['name'] ?? entry['id']).trim();
          if (toolName.isNotEmpty) tools.add(toolName);
        } else {
          final toolName = asStr(entry).trim();
          if (toolName.isNotEmpty) tools.add(toolName);
        }
      }
    } else if (rawTools is Map) {
      for (final entry in rawTools.entries) {
        final key = asStr(entry.key).trim();
        if (key.isNotEmpty) {
          tools.add(key);
        } else if (entry.value is Map) {
          final toolName = asStr(asMap(entry.value)['name']).trim();
          if (toolName.isNotEmpty) tools.add(toolName);
        }
      }
    }
    return WorkMcpServerStatus(
      id: asStr(j['id'] ?? j['name']),
      name: asStr(j['name'] ?? j['id']),
      url: asStr(j['url'] ?? j['endpoint']),
      enabled: asBool(j['enabled'], true),
      status: asStr(j['status']),
      authStatus: asStr(j['auth_status'] ?? j['authStatus']),
      tools: tools,
      toolsError: asStr(j['tools_error'] ?? j['toolsError'] ?? j['error']),
    );
  }
}

/// Active background terminal process reported by Codex `thread/backgroundTerminals/list`.
class WorkBackgroundTerminal {
  const WorkBackgroundTerminal({
    this.itemId = '',
    required this.processId,
    this.command = '',
    this.cwd = '',
    this.osPid = 0,
    this.cpuPercent = 0,
    this.rssKb = 0,
  });

  final String itemId;
  final String processId;
  final String command;
  final String cwd;
  final int osPid;
  final double cpuPercent;
  final int rssKb;

  factory WorkBackgroundTerminal.fromJson(Map<String, dynamic> j) => WorkBackgroundTerminal(
    itemId: asStr(j['item_id'] ?? j['itemId']),
    processId: asStr(j['process_id'] ?? j['processId'] ?? j['id']),
    command: asStr(j['command']),
    cwd: asStr(j['cwd']),
    osPid: asInt(j['os_pid'] ?? j['osPid'] ?? j['pid']),
    cpuPercent: asDouble(j['cpu_percent'] ?? j['cpuPercent']),
    rssKb: asInt(j['rss_kb'] ?? j['rssKb']),
  );
}

/// Shadow Git checkpoint created automatically before/after agent turns.
class WorkCheckpoint {
  const WorkCheckpoint({
    required this.checkpointId,
    this.turnId,
    this.gitRef = '',
    this.summary = '',
    this.createdAtMs = 0,
  });

  final String checkpointId;
  final String? turnId;
  final String gitRef;
  final String summary;
  final int createdAtMs;

  factory WorkCheckpoint.fromJson(Map<String, dynamic> j) => WorkCheckpoint(
    checkpointId: asStr(j['checkpoint_id'] ?? j['checkpointId']),
    turnId: asStrOrNull(j['turn_id'] ?? j['turnId']),
    gitRef: asStr(j['git_ref'] ?? j['gitRef']),
    summary: asStr(j['summary']),
    createdAtMs: asInt(j['created_at_ms'] ?? j['createdAtMs']),
  );
}

/// Git repository summary for a remote workspace.
class WorkGitStatus {
  const WorkGitStatus({
    this.branch = '',
    this.ahead = 0,
    this.behind = 0,
    this.isGitRepo = true,
    this.staged = const [],
    this.unstaged = const [],
    this.untracked = const [],
    this.checkpoints = const [],
  });

  final String branch;
  final int ahead;
  final int behind;
  final bool isGitRepo;
  final List<String> staged;
  final List<String> unstaged;
  final List<String> untracked;
  final List<WorkCheckpoint> checkpoints;

  int get totalChanges => {...staged, ...unstaged, ...untracked}.length;

  factory WorkGitStatus.fromJson(Map<String, dynamic> j) {
    final staged = asList(j['staged']).map((e) => e.toString()).toList();
    final unstaged = asList(j['unstaged']).map((e) => e.toString()).toList();
    final untracked = asList(j['untracked']).map((e) => e.toString()).toList();
    if (staged.isEmpty && unstaged.isEmpty && untracked.isEmpty && j['files'] is List) {
      for (final raw in asList(j['files'])) {
        if (raw is! Map) continue;
        final map = asMap(raw);
        final path = asStr(map['path']);
        if (path.isEmpty) continue;
        final status = asStr(map['status']).toLowerCase();
        final indexCode = asStr(map['index_code']).trim();
        final workCode = asStr(map['work_code']).trim();
        if (status == 'untracked' || indexCode == '?' || workCode == '?') {
          if (!untracked.contains(path)) untracked.add(path);
        } else {
          if (indexCode.isNotEmpty && indexCode != ' ' && !staged.contains(path)) staged.add(path);
          if (((workCode.isNotEmpty && workCode != ' ') || (indexCode.isEmpty && workCode.isEmpty)) &&
              !unstaged.contains(path)) {
            unstaged.add(path);
          }
        }
      }
    }
    final hasIsGitRepo = j.containsKey('is_git_repo') || j.containsKey('isGitRepo');
    final isGitRepo = hasIsGitRepo ? asBool(j['is_git_repo'] ?? j['isGitRepo'], true) : true;
    return WorkGitStatus(
      branch: asStr(j['branch']),
      ahead: asInt(j['ahead']),
      behind: asInt(j['behind']),
      isGitRepo: isGitRepo,
      staged: staged,
      unstaged: unstaged,
      untracked: untracked,
      checkpoints: mapList(j['checkpoints'], WorkCheckpoint.fromJson),
    );
  }
}

/// Negotiated node capabilities returned by `GET /api/v1/node/capabilities`.
class WorkNodeCapabilities {
  const WorkNodeCapabilities({
    this.nodeId = '',
    this.nodeName = '',
    this.packVersion = '',
    this.codexVersion = '',
    this.agentKind = '',
    this.defaultEngineId = '',
    this.claudeVersion = '',
    this.opencodeVersion = '',
    this.agentCliVersion = '',
    this.protocolVersion = 1,
    this.securityTier = WorkSecurityTier.tierB,
    this.vaultMode = 'machine_sealed',
    this.engines = const ['codex-appserver'],
    this.bridgeProtocols = const ['openai', 'anthropic', 'google'],
    this.supportsMidTurnSteer = true,
    this.supportsWorktree = false,
    this.supportsPreview = true,
    this.supportsOfflineUpload = true,
    this.lowMemoryMode = false,
    this.sandboxNetwork,
    this.availablePackVersion,
    this.packStatus,
    this.workspaces = const [],
  });

  final String nodeId;
  final String nodeName;
  final String packVersion;
  final String codexVersion;
  final String agentKind;
  final String defaultEngineId;
  final String claudeVersion;
  final String opencodeVersion;
  final String agentCliVersion;
  final int protocolVersion;
  final WorkSecurityTier securityTier;
  final String vaultMode;
  final List<String> engines;
  final List<String> bridgeProtocols;
  final bool supportsMidTurnSteer;
  final bool supportsWorktree;
  final bool supportsPreview;
  final bool supportsOfflineUpload;
  final bool lowMemoryMode;
  final bool? sandboxNetwork;
  final String? availablePackVersion;
  final WorkPackStatus? packStatus;
  final List<WorkWorkspaceInfo> workspaces;

  /// Effective deploy agent profile derived from explicit fields, packStatus, or engine list.
  WorkDeployAgent get effectiveDeployAgent {
    if (agentKind.trim().isNotEmpty) {
      return WorkDeployAgent.fromWire(agentKind);
    }
    if (defaultEngineId.trim().isNotEmpty) {
      return WorkDeployAgent.fromEngineId(defaultEngineId);
    }
    if (packStatus != null && packStatus!.agentKind.trim().isNotEmpty) {
      return WorkDeployAgent.fromWire(packStatus!.agentKind);
    }
    final hasCodex = engines.contains('codex-appserver');
    final hasClaude = engines.contains('claude-code');
    final hasOpenCode = engines.contains('opencode');
    if (hasOpenCode && !hasCodex && !hasClaude) {
      return WorkDeployAgent.opencode;
    }
    if (hasClaude && !hasCodex) {
      return WorkDeployAgent.claude;
    }
    return WorkDeployAgent.codex;
  }

  /// Resolved default coding engine for this node.
  WorkCodingEngine get effectiveEngine {
    if (defaultEngineId.trim().isNotEmpty) {
      return WorkCodingEngine.resolve(defaultEngineId);
    }
    if (agentKind.trim().isNotEmpty) {
      return WorkCodingEngine.resolve(WorkDeployAgent.fromWire(agentKind).engineId);
    }
    if (packStatus != null && packStatus!.agentKind.trim().isNotEmpty) {
      return WorkCodingEngine.resolve(WorkDeployAgent.fromWire(packStatus!.agentKind).engineId);
    }
    if (engines.length == 1) {
      return WorkCodingEngine.resolve(engines.first);
    }
    return WorkCodingEngine.codex;
  }

  /// Active coding-agent CLI version string for this daemon instance.
  String get effectiveAgentCliVersion {
    final explicit = agentCliVersion.trim();
    if (explicit.isNotEmpty) return explicit;
    final agent = effectiveDeployAgent;
    if (agent == WorkDeployAgent.claude) {
      if (claudeVersion.trim().isNotEmpty) return claudeVersion.trim();
      if (packStatus != null && packStatus!.claudeVersion.trim().isNotEmpty) {
        return packStatus!.claudeVersion.trim();
      }
      if (packStatus != null && packStatus!.agentCliVersion.trim().isNotEmpty) {
        return packStatus!.agentCliVersion.trim();
      }
      return '';
    }
    if (agent == WorkDeployAgent.opencode) {
      if (opencodeVersion.trim().isNotEmpty) return opencodeVersion.trim();
      if (packStatus != null && packStatus!.opencodeVersion.trim().isNotEmpty) {
        return packStatus!.opencodeVersion.trim();
      }
      if (packStatus != null &&
          (packStatus!.agentKind.trim().isEmpty ||
              WorkDeployAgent.fromWire(packStatus!.agentKind) == WorkDeployAgent.opencode) &&
          packStatus!.agentCliVersion.trim().isNotEmpty) {
        return packStatus!.agentCliVersion.trim();
      }
      return '';
    }
    if (codexVersion.trim().isNotEmpty) return codexVersion.trim();
    final pack = packStatus;
    if (pack != null && WorkDeployAgent.fromWire(pack.agentKind) == WorkDeployAgent.codex) {
      return pack.effectiveAgentCliVersion;
    }
    return '';
  }

  factory WorkNodeCapabilities.fromJson(Map<String, dynamic> j) {
    final rawPack = asMapOrNull(j['pack_status'] ?? j['packStatus']);
    final hasSandboxNetwork = j.containsKey('sandbox_network') || j.containsKey('sandboxNetwork');
    final rawSandboxNetwork = j['sandbox_network'] ?? j['sandboxNetwork'];
    return WorkNodeCapabilities(
      nodeId: asStr(j['node_id'] ?? j['nodeId']),
      nodeName: asStr(j['node_name'] ?? j['nodeName']),
      packVersion: asStr(j['pack_version'] ?? j['packVersion']),
      codexVersion: asStr(j['codex_version'] ?? j['codexVersion']),
      agentKind: asStr(j['agent_kind'] ?? j['agentKind']),
      defaultEngineId: asStr(j['default_engine_id'] ?? j['defaultEngineId'] ?? j['engine_id']),
      claudeVersion: asStr(j['claude_version'] ?? j['claudeVersion']),
      opencodeVersion: asStr(j['opencode_version'] ?? j['opencodeVersion']),
      agentCliVersion: asStr(j['agent_cli_version'] ?? j['agentCliVersion']),
      protocolVersion: asInt(j['protocol_version'] ?? j['protocolVersion'], 1),
      securityTier: WorkSecurityTier.fromWire(j['security_tier'] ?? j['securityTier']),
      vaultMode: asStr(j['vault_mode'] ?? j['vaultMode'], 'machine_sealed'),
      engines: asList(j['engines'])
          .map((e) => e is Map ? asStr(e['id'] ?? e['name']) : e.toString())
          .where((e) => e.isNotEmpty)
          .toList(),
      bridgeProtocols: asList(j['bridge_protocols'] ?? j['bridgeProtocols']).map((e) => e.toString()).toList(),
      supportsMidTurnSteer: asBool(j['supports_mid_turn_steer'] ?? j['supportsMidTurnSteer'], true),
      supportsWorktree: asBool(j['supports_worktree'] ?? j['supportsWorktree']),
      supportsPreview: asBool(j['supports_preview'] ?? j['supportsPreview'], true),
      supportsOfflineUpload: asBool(j['supports_offline_upload'] ?? j['supportsOfflineUpload'], true),
      lowMemoryMode: asBool(j['low_memory_mode'] ?? j['lowMemoryMode']),
      sandboxNetwork: hasSandboxNetwork && rawSandboxNetwork != null ? asBool(rawSandboxNetwork) : null,
      availablePackVersion: asStrOrNull(j['available_pack_version'] ?? j['availablePackVersion']),
      packStatus: rawPack == null ? null : WorkPackStatus.fromJson(rawPack),
      workspaces: mapList(j['workspaces'], WorkWorkspaceInfo.fromJson),
    );
  }
}

/// One point in the remote node's rolling telemetry ring buffer.
class WorkMetricsSample {
  const WorkMetricsSample({this.tsMs = 0, this.cpuPercent = 0, this.memoryPercent = 0, this.diskPercent = 0});

  final int tsMs;
  final double cpuPercent;
  final double memoryPercent;
  final double diskPercent;

  WorkMetricsSample copyWith({int? tsMs, double? cpuPercent, double? memoryPercent, double? diskPercent}) =>
      WorkMetricsSample(
        tsMs: tsMs ?? this.tsMs,
        cpuPercent: cpuPercent ?? this.cpuPercent,
        memoryPercent: memoryPercent ?? this.memoryPercent,
        diskPercent: diskPercent ?? this.diskPercent,
      );

  factory WorkMetricsSample.fromJson(Map<String, dynamic> j) => WorkMetricsSample(
    tsMs: asInt(j['ts_ms'] ?? j['tsMs']),
    cpuPercent: asDouble(j['cpu_percent'] ?? j['cpuPercent']),
    memoryPercent: asDouble(j['memory_percent'] ?? j['memoryPercent']),
    diskPercent: asDouble(j['disk_percent'] ?? j['diskPercent']),
  );

  Map<String, dynamic> toJson() => {
    'ts_ms': tsMs,
    'cpu_percent': cpuPercent,
    'memory_percent': memoryPercent,
    'disk_percent': diskPercent,
  };
}

/// Host CPU utilization and load average telemetry.
class WorkCpuMetrics {
  const WorkCpuMetrics({
    this.usagePercent = 0,
    this.cores = 0,
    this.model = '',
    this.load1 = 0,
    this.load5 = 0,
    this.load15 = 0,
  });

  final double usagePercent;
  final int cores;
  final String model;
  final double load1;
  final double load5;
  final double load15;

  WorkCpuMetrics copyWith({
    double? usagePercent,
    int? cores,
    String? model,
    double? load1,
    double? load5,
    double? load15,
  }) => WorkCpuMetrics(
    usagePercent: usagePercent ?? this.usagePercent,
    cores: cores ?? this.cores,
    model: model ?? this.model,
    load1: load1 ?? this.load1,
    load5: load5 ?? this.load5,
    load15: load15 ?? this.load15,
  );

  factory WorkCpuMetrics.fromJson(Map<String, dynamic> j) => WorkCpuMetrics(
    usagePercent: asDouble(j['usage_percent'] ?? j['usagePercent']),
    cores: asInt(j['cores']),
    model: asStr(j['model']),
    load1: asDouble(j['load_1'] ?? j['load1']),
    load5: asDouble(j['load_5'] ?? j['load5']),
    load15: asDouble(j['load_15'] ?? j['load15']),
  );

  Map<String, dynamic> toJson() => {
    'usage_percent': usagePercent,
    'cores': cores,
    'model': model,
    'load_1': load1,
    'load_5': load5,
    'load_15': load15,
  };
}

/// Host RAM and swap telemetry.
class WorkMemoryMetrics {
  const WorkMemoryMetrics({
    this.totalBytes = 0,
    this.usedBytes = 0,
    this.availableBytes = 0,
    this.freeBytes = 0,
    this.usedPercent = 0,
    this.swapTotalBytes = 0,
    this.swapUsedBytes = 0,
  });

  final int totalBytes;
  final int usedBytes;
  final int availableBytes;
  final int freeBytes;
  final double usedPercent;
  final int swapTotalBytes;
  final int swapUsedBytes;

  WorkMemoryMetrics copyWith({
    int? totalBytes,
    int? usedBytes,
    int? availableBytes,
    int? freeBytes,
    double? usedPercent,
    int? swapTotalBytes,
    int? swapUsedBytes,
  }) => WorkMemoryMetrics(
    totalBytes: totalBytes ?? this.totalBytes,
    usedBytes: usedBytes ?? this.usedBytes,
    availableBytes: availableBytes ?? this.availableBytes,
    freeBytes: freeBytes ?? this.freeBytes,
    usedPercent: usedPercent ?? this.usedPercent,
    swapTotalBytes: swapTotalBytes ?? this.swapTotalBytes,
    swapUsedBytes: swapUsedBytes ?? this.swapUsedBytes,
  );

  factory WorkMemoryMetrics.fromJson(Map<String, dynamic> j) => WorkMemoryMetrics(
    totalBytes: asInt(j['total_bytes'] ?? j['totalBytes']),
    usedBytes: asInt(j['used_bytes'] ?? j['usedBytes']),
    availableBytes: asInt(j['available_bytes'] ?? j['availableBytes']),
    freeBytes: asInt(j['free_bytes'] ?? j['freeBytes']),
    usedPercent: asDouble(j['used_percent'] ?? j['usedPercent']),
    swapTotalBytes: asInt(j['swap_total_bytes'] ?? j['swapTotalBytes']),
    swapUsedBytes: asInt(j['swap_used_bytes'] ?? j['swapUsedBytes']),
  );

  Map<String, dynamic> toJson() => {
    'total_bytes': totalBytes,
    'used_bytes': usedBytes,
    'available_bytes': availableBytes,
    'free_bytes': freeBytes,
    'used_percent': usedPercent,
    'swap_total_bytes': swapTotalBytes,
    'swap_used_bytes': swapUsedBytes,
  };
}

/// Filesystem capacity metrics for the daemon data directory.
class WorkDiskMetrics {
  const WorkDiskMetrics({
    this.mountPath = '',
    this.dataDir = '',
    this.totalBytes = 0,
    this.usedBytes = 0,
    this.freeBytes = 0,
    this.usedPercent = 0,
    this.dataDirBytes = 0,
  });

  final String mountPath;
  final String dataDir;
  final int totalBytes;
  final int usedBytes;
  final int freeBytes;
  final double usedPercent;
  final int dataDirBytes;

  WorkDiskMetrics copyWith({
    String? mountPath,
    String? dataDir,
    int? totalBytes,
    int? usedBytes,
    int? freeBytes,
    double? usedPercent,
    int? dataDirBytes,
  }) => WorkDiskMetrics(
    mountPath: mountPath ?? this.mountPath,
    dataDir: dataDir ?? this.dataDir,
    totalBytes: totalBytes ?? this.totalBytes,
    usedBytes: usedBytes ?? this.usedBytes,
    freeBytes: freeBytes ?? this.freeBytes,
    usedPercent: usedPercent ?? this.usedPercent,
    dataDirBytes: dataDirBytes ?? this.dataDirBytes,
  );

  factory WorkDiskMetrics.fromJson(Map<String, dynamic> j) => WorkDiskMetrics(
    mountPath: asStr(j['mount_path'] ?? j['mountPath']),
    dataDir: asStr(j['data_dir'] ?? j['dataDir']),
    totalBytes: asInt(j['total_bytes'] ?? j['totalBytes']),
    usedBytes: asInt(j['used_bytes'] ?? j['usedBytes']),
    freeBytes: asInt(j['free_bytes'] ?? j['freeBytes']),
    usedPercent: asDouble(j['used_percent'] ?? j['usedPercent']),
    dataDirBytes: asInt(j['data_dir_bytes'] ?? j['dataDirBytes']),
  );

  Map<String, dynamic> toJson() => {
    'mount_path': mountPath,
    'data_dir': dataDir,
    'total_bytes': totalBytes,
    'used_bytes': usedBytes,
    'free_bytes': freeBytes,
    'used_percent': usedPercent,
    'data_dir_bytes': dataDirBytes,
  };
}

/// Full telemetry snapshot returned by `GET /api/v1/node/metrics`.
class WorkNodeMetrics {
  const WorkNodeMetrics({
    this.tsMs = 0,
    this.hostname = '',
    this.os = '',
    this.arch = '',
    this.kernel = '',
    this.uptimeSec = 0,
    this.goVersion = '',
    this.packVersion = '',
    this.codexVersion = '',
    this.activeSessions = 0,
    this.runningTurns = 0,
    this.processRssBytes = 0,
    this.goroutines = 0,
    this.cpu = const WorkCpuMetrics(),
    this.memory = const WorkMemoryMetrics(),
    this.disk = const WorkDiskMetrics(),
    this.history = const [],
  });

  final int tsMs;
  final String hostname;
  final String os;
  final String arch;
  final String kernel;
  final int uptimeSec;
  final String goVersion;
  final String packVersion;
  final String codexVersion;
  final int activeSessions;
  final int runningTurns;
  final int processRssBytes;
  final int goroutines;
  final WorkCpuMetrics cpu;
  final WorkMemoryMetrics memory;
  final WorkDiskMetrics disk;
  final List<WorkMetricsSample> history;

  WorkNodeMetrics copyWith({
    int? tsMs,
    String? hostname,
    String? os,
    String? arch,
    String? kernel,
    int? uptimeSec,
    String? goVersion,
    String? packVersion,
    String? codexVersion,
    int? activeSessions,
    int? runningTurns,
    int? processRssBytes,
    int? goroutines,
    WorkCpuMetrics? cpu,
    WorkMemoryMetrics? memory,
    WorkDiskMetrics? disk,
    List<WorkMetricsSample>? history,
  }) => WorkNodeMetrics(
    tsMs: tsMs ?? this.tsMs,
    hostname: hostname ?? this.hostname,
    os: os ?? this.os,
    arch: arch ?? this.arch,
    kernel: kernel ?? this.kernel,
    uptimeSec: uptimeSec ?? this.uptimeSec,
    goVersion: goVersion ?? this.goVersion,
    packVersion: packVersion ?? this.packVersion,
    codexVersion: codexVersion ?? this.codexVersion,
    activeSessions: activeSessions ?? this.activeSessions,
    runningTurns: runningTurns ?? this.runningTurns,
    processRssBytes: processRssBytes ?? this.processRssBytes,
    goroutines: goroutines ?? this.goroutines,
    cpu: cpu ?? this.cpu,
    memory: memory ?? this.memory,
    disk: disk ?? this.disk,
    history: history ?? this.history,
  );

  factory WorkNodeMetrics.fromJson(Map<String, dynamic> j) => WorkNodeMetrics(
    tsMs: asInt(j['ts_ms'] ?? j['tsMs']),
    hostname: asStr(j['hostname']),
    os: asStr(j['os']),
    arch: asStr(j['arch']),
    kernel: asStr(j['kernel']),
    uptimeSec: asInt(j['uptime_sec'] ?? j['uptimeSec']),
    goVersion: asStr(j['go_version'] ?? j['goVersion']),
    packVersion: asStr(j['pack_version'] ?? j['packVersion']),
    codexVersion: asStr(j['codex_version'] ?? j['codexVersion']),
    activeSessions: asInt(j['active_sessions'] ?? j['activeSessions']),
    runningTurns: asInt(j['running_turns'] ?? j['runningTurns']),
    processRssBytes: asInt(j['process_rss_bytes'] ?? j['processRssBytes']),
    goroutines: asInt(j['goroutines']),
    cpu: WorkCpuMetrics.fromJson(asMap(j['cpu'])),
    memory: WorkMemoryMetrics.fromJson(asMap(j['memory'])),
    disk: WorkDiskMetrics.fromJson(asMap(j['disk'])),
    history: mapList(j['history'], WorkMetricsSample.fromJson),
  );

  Map<String, dynamic> toJson() => {
    'ts_ms': tsMs,
    'hostname': hostname,
    'os': os,
    'arch': arch,
    'kernel': kernel,
    'uptime_sec': uptimeSec,
    'go_version': goVersion,
    'pack_version': packVersion,
    'codex_version': codexVersion,
    'active_sessions': activeSessions,
    'running_turns': runningTurns,
    'process_rss_bytes': processRssBytes,
    'goroutines': goroutines,
    'cpu': cpu.toJson(),
    'memory': memory.toJson(),
    'disk': disk.toJson(),
    'history': history.map((s) => s.toJson()).toList(),
  };
}

/// Disk usage and cache directory summary for one registered or discovered remote workspace.
class WorkWorkspaceStorageInfo {
  const WorkWorkspaceStorageInfo({
    required this.id,
    this.name = '',
    this.path = '',
    this.exists = false,
    this.sizeBytes = 0,
    this.fileCount = 0,
    this.cacheBytes = 0,
    this.cacheDirs = const [],
    this.isGitRepo = false,
    this.sessionCount = 0,
    this.lastModifiedMs = 0,
    this.registered = true,
    this.source = 'registered',
  });

  final String id;
  final String name;
  final String path;
  final bool exists;
  final int sizeBytes;
  final int fileCount;
  final int cacheBytes;
  final List<String> cacheDirs;
  final bool isGitRepo;
  final int sessionCount;
  final int lastModifiedMs;
  final bool registered;
  final String source;

  WorkWorkspaceStorageInfo copyWith({
    String? name,
    String? path,
    bool? exists,
    int? sizeBytes,
    int? fileCount,
    int? cacheBytes,
    List<String>? cacheDirs,
    bool? isGitRepo,
    int? sessionCount,
    int? lastModifiedMs,
    bool? registered,
    String? source,
  }) => WorkWorkspaceStorageInfo(
    id: id,
    name: name ?? this.name,
    path: path ?? this.path,
    exists: exists ?? this.exists,
    sizeBytes: sizeBytes ?? this.sizeBytes,
    fileCount: fileCount ?? this.fileCount,
    cacheBytes: cacheBytes ?? this.cacheBytes,
    cacheDirs: cacheDirs ?? this.cacheDirs,
    isGitRepo: isGitRepo ?? this.isGitRepo,
    sessionCount: sessionCount ?? this.sessionCount,
    lastModifiedMs: lastModifiedMs ?? this.lastModifiedMs,
    registered: registered ?? this.registered,
    source: source ?? this.source,
  );

  factory WorkWorkspaceStorageInfo.fromJson(Map<String, dynamic> j) {
    final rawSource = asStr(j['source'], 'registered').trim();
    return WorkWorkspaceStorageInfo(
      id: asStr(j['id']),
      name: asStr(j['name']),
      path: asStr(j['path']),
      exists: asBool(j['exists']),
      sizeBytes: asInt(j['size_bytes'] ?? j['sizeBytes']),
      fileCount: asInt(j['file_count'] ?? j['fileCount']),
      cacheBytes: asInt(j['cache_bytes'] ?? j['cacheBytes']),
      cacheDirs: asList(j['cache_dirs'] ?? j['cacheDirs']).map((e) => e.toString()).toList(),
      isGitRepo: asBool(j['is_git_repo'] ?? j['isGitRepo']),
      sessionCount: asInt(j['session_count'] ?? j['sessionCount']),
      lastModifiedMs: asInt(j['last_modified_ms'] ?? j['lastModifiedMs']),
      registered: asBool(j['registered'], true),
      source: rawSource.isEmpty ? 'registered' : rawSource,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'path': path,
    'exists': exists,
    'size_bytes': sizeBytes,
    'file_count': fileCount,
    'cache_bytes': cacheBytes,
    'cache_dirs': cacheDirs,
    'is_git_repo': isGitRepo,
    'session_count': sessionCount,
    'last_modified_ms': lastModifiedMs,
    'registered': registered,
    'source': source,
  };
}

/// Single subdirectory entry returned by `GET /api/v1/fs/dirs`.
class WorkRemoteDirEntry {
  const WorkRemoteDirEntry({required this.name, required this.path, this.isGitRepo = false});

  final String name;
  final String path;
  final bool isGitRepo;

  factory WorkRemoteDirEntry.fromJson(Map<String, dynamic> j) => WorkRemoteDirEntry(
    name: asStr(j['name']),
    path: asStr(j['path']),
    isGitRepo: asBool(j['is_git_repo'] ?? j['isGitRepo']),
  );

  Map<String, dynamic> toJson() => {'name': name, 'path': path, 'is_git_repo': isGitRepo};
}

/// Directory listing response returned by `GET /api/v1/fs/dirs`.
class WorkRemoteDirListing {
  const WorkRemoteDirListing({
    this.currentPath = '',
    this.parentPath = '',
    this.homeDir = '',
    this.workspacesDir = '',
    this.entries = const [],
  });

  final String currentPath;
  final String parentPath;
  final String homeDir;
  final String workspacesDir;
  final List<WorkRemoteDirEntry> entries;

  factory WorkRemoteDirListing.fromJson(Map<String, dynamic> j) => WorkRemoteDirListing(
    currentPath: asStr(j['current_path'] ?? j['currentPath']),
    parentPath: asStr(j['parent_path'] ?? j['parentPath']),
    homeDir: asStr(j['home_dir'] ?? j['homeDir']),
    workspacesDir: asStr(j['workspaces_dir'] ?? j['workspacesDir']),
    entries: mapList(j['entries'], WorkRemoteDirEntry.fromJson),
  );

  Map<String, dynamic> toJson() => {
    'current_path': currentPath,
    'parent_path': parentPath,
    'home_dir': homeDir,
    'workspaces_dir': workspacesDir,
    'entries': entries.map((e) => e.toJson()).toList(),
  };
}

/// Entry inside the remote node's scratch cache directory.
class WorkScratchFile {
  const WorkScratchFile({
    this.name = '',
    this.relPath = '',
    this.sizeBytes = 0,
    this.isDir = false,
    this.modifiedMs = 0,
  });

  final String name;
  final String relPath;
  final int sizeBytes;
  final bool isDir;
  final int modifiedMs;

  WorkScratchFile copyWith({String? name, String? relPath, int? sizeBytes, bool? isDir, int? modifiedMs}) =>
      WorkScratchFile(
        name: name ?? this.name,
        relPath: relPath ?? this.relPath,
        sizeBytes: sizeBytes ?? this.sizeBytes,
        isDir: isDir ?? this.isDir,
        modifiedMs: modifiedMs ?? this.modifiedMs,
      );

  factory WorkScratchFile.fromJson(Map<String, dynamic> j) => WorkScratchFile(
    name: asStr(j['name']),
    relPath: asStr(j['rel_path'] ?? j['relPath']),
    sizeBytes: asInt(j['size_bytes'] ?? j['sizeBytes']),
    isDir: asBool(j['is_dir'] ?? j['isDir']),
    modifiedMs: asInt(j['modified_ms'] ?? j['modifiedMs']),
  );

  Map<String, dynamic> toJson() => {
    'name': name,
    'rel_path': relPath,
    'size_bytes': sizeBytes,
    'is_dir': isDir,
    'modified_ms': modifiedMs,
  };
}

/// Per-session SQLite storage statistics returned by the remote node.
class WorkRemoteSessionStorageInfo {
  const WorkRemoteSessionStorageInfo({
    required this.sessionId,
    this.title = '',
    this.workspaceId = '',
    this.workspaceName = '',
    this.state = 'idle',
    this.archived = false,
    this.eventCount = 0,
    this.approxBytes = 0,
    this.updatedAtMs = 0,
  });

  final String sessionId;
  final String title;
  final String workspaceId;
  final String workspaceName;
  final String state;
  final bool archived;
  final int eventCount;
  final int approxBytes;
  final int updatedAtMs;

  WorkRemoteSessionStorageInfo copyWith({
    String? title,
    String? workspaceId,
    String? workspaceName,
    String? state,
    bool? archived,
    int? eventCount,
    int? approxBytes,
    int? updatedAtMs,
  }) => WorkRemoteSessionStorageInfo(
    sessionId: sessionId,
    title: title ?? this.title,
    workspaceId: workspaceId ?? this.workspaceId,
    workspaceName: workspaceName ?? this.workspaceName,
    state: state ?? this.state,
    archived: archived ?? this.archived,
    eventCount: eventCount ?? this.eventCount,
    approxBytes: approxBytes ?? this.approxBytes,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
  );

  factory WorkRemoteSessionStorageInfo.fromJson(Map<String, dynamic> j) => WorkRemoteSessionStorageInfo(
    sessionId: asStr(j['session_id'] ?? j['sessionId']),
    title: asStr(j['title']),
    workspaceId: asStr(j['workspace_id'] ?? j['workspaceId']),
    workspaceName: asStr(j['workspace_name'] ?? j['workspaceName']),
    state: asStr(j['state'], 'idle'),
    archived: asBool(j['archived']),
    eventCount: asInt(j['event_count'] ?? j['eventCount']),
    approxBytes: asInt(j['approx_bytes'] ?? j['approxBytes']),
    updatedAtMs: asInt(j['updated_at_ms'] ?? j['updatedAtMs']),
  );

  Map<String, dynamic> toJson() => {
    'session_id': sessionId,
    'title': title,
    'workspace_id': workspaceId,
    'workspace_name': workspaceName,
    'state': state,
    'archived': archived,
    'event_count': eventCount,
    'approx_bytes': approxBytes,
    'updated_at_ms': updatedAtMs,
  };
}

/// Complete remote storage breakdown returned by `GET /api/v1/storage/overview`.
class WorkStorageOverview {
  const WorkStorageOverview({
    this.dataDirBytes = 0,
    this.dbBytes = 0,
    this.blobsBytes = 0,
    this.blobsCount = 0,
    this.runtimesBytes = 0,
    this.releasesBytes = 0,
    this.stagingBytes = 0,
    this.scratchDir = '',
    this.scratchBytes = 0,
    this.scratchFileCount = 0,
    this.workspacesTotalBytes = 0,
    this.diskTotalBytes = 0,
    this.diskFreeBytes = 0,
    this.workspaces = const [],
    this.scratchFiles = const [],
    this.sessions = const [],
  });

  final int dataDirBytes;
  final int dbBytes;
  final int blobsBytes;
  final int blobsCount;
  final int runtimesBytes;
  final int releasesBytes;
  final int stagingBytes;
  final String scratchDir;
  final int scratchBytes;
  final int scratchFileCount;
  final int workspacesTotalBytes;
  final int diskTotalBytes;
  final int diskFreeBytes;
  final List<WorkWorkspaceStorageInfo> workspaces;
  final List<WorkScratchFile> scratchFiles;
  final List<WorkRemoteSessionStorageInfo> sessions;

  WorkStorageOverview copyWith({
    int? dataDirBytes,
    int? dbBytes,
    int? blobsBytes,
    int? blobsCount,
    int? runtimesBytes,
    int? releasesBytes,
    int? stagingBytes,
    String? scratchDir,
    int? scratchBytes,
    int? scratchFileCount,
    int? workspacesTotalBytes,
    int? diskTotalBytes,
    int? diskFreeBytes,
    List<WorkWorkspaceStorageInfo>? workspaces,
    List<WorkScratchFile>? scratchFiles,
    List<WorkRemoteSessionStorageInfo>? sessions,
  }) => WorkStorageOverview(
    dataDirBytes: dataDirBytes ?? this.dataDirBytes,
    dbBytes: dbBytes ?? this.dbBytes,
    blobsBytes: blobsBytes ?? this.blobsBytes,
    blobsCount: blobsCount ?? this.blobsCount,
    runtimesBytes: runtimesBytes ?? this.runtimesBytes,
    releasesBytes: releasesBytes ?? this.releasesBytes,
    stagingBytes: stagingBytes ?? this.stagingBytes,
    scratchDir: scratchDir ?? this.scratchDir,
    scratchBytes: scratchBytes ?? this.scratchBytes,
    scratchFileCount: scratchFileCount ?? this.scratchFileCount,
    workspacesTotalBytes: workspacesTotalBytes ?? this.workspacesTotalBytes,
    diskTotalBytes: diskTotalBytes ?? this.diskTotalBytes,
    diskFreeBytes: diskFreeBytes ?? this.diskFreeBytes,
    workspaces: workspaces ?? this.workspaces,
    scratchFiles: scratchFiles ?? this.scratchFiles,
    sessions: sessions ?? this.sessions,
  );

  factory WorkStorageOverview.fromJson(Map<String, dynamic> j) => WorkStorageOverview(
    dataDirBytes: asInt(j['data_dir_bytes'] ?? j['dataDirBytes']),
    dbBytes: asInt(j['db_bytes'] ?? j['dbBytes']),
    blobsBytes: asInt(j['blobs_bytes'] ?? j['blobsBytes']),
    blobsCount: asInt(j['blobs_count'] ?? j['blobsCount']),
    runtimesBytes: asInt(j['runtimes_bytes'] ?? j['runtimesBytes']),
    releasesBytes: asInt(j['releases_bytes'] ?? j['releasesBytes']),
    stagingBytes: asInt(j['staging_bytes'] ?? j['stagingBytes']),
    scratchDir: asStr(j['scratch_dir'] ?? j['scratchDir']),
    scratchBytes: asInt(j['scratch_bytes'] ?? j['scratchBytes']),
    scratchFileCount: asInt(j['scratch_file_count'] ?? j['scratchFileCount']),
    workspacesTotalBytes: asInt(j['workspaces_total_bytes'] ?? j['workspacesTotalBytes']),
    diskTotalBytes: asInt(j['disk_total_bytes'] ?? j['diskTotalBytes']),
    diskFreeBytes: asInt(j['disk_free_bytes'] ?? j['diskFreeBytes']),
    workspaces: mapList(j['workspaces'], WorkWorkspaceStorageInfo.fromJson),
    scratchFiles: mapList(j['scratch_files'] ?? j['scratchFiles'], WorkScratchFile.fromJson),
    sessions: mapList(j['sessions'], WorkRemoteSessionStorageInfo.fromJson),
  );

  Map<String, dynamic> toJson() => {
    'data_dir_bytes': dataDirBytes,
    'db_bytes': dbBytes,
    'blobs_bytes': blobsBytes,
    'blobs_count': blobsCount,
    'runtimes_bytes': runtimesBytes,
    'releases_bytes': releasesBytes,
    'staging_bytes': stagingBytes,
    'scratch_dir': scratchDir,
    'scratch_bytes': scratchBytes,
    'scratch_file_count': scratchFileCount,
    'workspaces_total_bytes': workspacesTotalBytes,
    'disk_total_bytes': diskTotalBytes,
    'disk_free_bytes': diskFreeBytes,
    'workspaces': workspaces.map((w) => w.toJson()).toList(),
    'scratch_files': scratchFiles.map((f) => f.toJson()).toList(),
    'sessions': sessions.map((s) => s.toJson()).toList(),
  };
}

/// Result returned after cleaning workspace cache directories.
class WorkCleanResult {
  const WorkCleanResult({this.freedBytes = 0, this.removedPaths = const []});

  final int freedBytes;
  final List<String> removedPaths;

  factory WorkCleanResult.fromJson(Map<String, dynamic> j) => WorkCleanResult(
    freedBytes: asInt(j['freed_bytes'] ?? j['freedBytes']),
    removedPaths: asList(j['removed_paths'] ?? j['removedPaths']).map((e) => e.toString()).toList(),
  );

  Map<String, dynamic> toJson() => {'freed_bytes': freedBytes, 'removed_paths': removedPaths};
}

/// Result returned after pruning remote daemon storage.
class WorkPruneResult {
  const WorkPruneResult({this.freedBytes = 0, this.purgedSessions = 0, this.removedBlobs = 0, this.vacuumed = false});

  final int freedBytes;
  final int purgedSessions;
  final int removedBlobs;
  final bool vacuumed;

  factory WorkPruneResult.fromJson(Map<String, dynamic> j) => WorkPruneResult(
    freedBytes: asInt(j['freed_bytes'] ?? j['freedBytes']),
    purgedSessions: asInt(j['purged_sessions'] ?? j['purgedSessions']),
    removedBlobs: asInt(j['removed_blobs'] ?? j['removedBlobs']),
    vacuumed: asBool(j['vacuumed']),
  );

  Map<String, dynamic> toJson() => {
    'freed_bytes': freedBytes,
    'purged_sessions': purgedSessions,
    'removed_blobs': removedBlobs,
    'vacuumed': vacuumed,
  };
}

/// Sub-agent or primary agent execution record tracked per session.
class WorkAgentInfo {
  const WorkAgentInfo({
    required this.agentId,
    this.sessionId = '',
    this.turnId = '',
    this.parentAgentId = '',
    this.name = '',
    this.role = 'coder',
    this.status = 'idle',
    this.modelRef = '',
    this.reasoningEffort = '',
    this.prompt = '',
    this.taskSummary = '',
    this.currentAction = '',
    this.outputPreview = '',
    this.tokensUsed = 0,
    this.startedAtMs = 0,
    this.updatedAtMs = 0,
    this.completedAtMs,
  });

  final String agentId;
  final String sessionId;
  final String turnId;
  final String parentAgentId;
  final String name;
  final String role;
  final String status;
  final String modelRef;
  final String reasoningEffort;
  final String prompt;
  final String taskSummary;
  final String currentAction;
  final String outputPreview;
  final int tokensUsed;
  final int startedAtMs;
  final int updatedAtMs;
  final int? completedAtMs;

  bool get isActive {
    final s = status.trim().toLowerCase();
    return s == 'running' || s == 'queued' || s == 'starting' || s == 'waiting' || s == 'pending';
  }

  WorkAgentInfo copyWith({
    String? sessionId,
    String? turnId,
    String? parentAgentId,
    String? name,
    String? role,
    String? status,
    String? modelRef,
    String? reasoningEffort,
    String? prompt,
    String? taskSummary,
    String? currentAction,
    String? outputPreview,
    int? tokensUsed,
    int? startedAtMs,
    int? updatedAtMs,
    Object? completedAtMs = _keep,
  }) => WorkAgentInfo(
    agentId: agentId,
    sessionId: sessionId ?? this.sessionId,
    turnId: turnId ?? this.turnId,
    parentAgentId: parentAgentId ?? this.parentAgentId,
    name: name ?? this.name,
    role: role ?? this.role,
    status: status ?? this.status,
    modelRef: modelRef ?? this.modelRef,
    reasoningEffort: reasoningEffort ?? this.reasoningEffort,
    prompt: prompt ?? this.prompt,
    taskSummary: taskSummary ?? this.taskSummary,
    currentAction: currentAction ?? this.currentAction,
    outputPreview: outputPreview ?? this.outputPreview,
    tokensUsed: tokensUsed ?? this.tokensUsed,
    startedAtMs: startedAtMs ?? this.startedAtMs,
    updatedAtMs: updatedAtMs ?? this.updatedAtMs,
    completedAtMs: identical(completedAtMs, _keep) ? this.completedAtMs : completedAtMs as int?,
  );

  factory WorkAgentInfo.fromJson(Map<String, dynamic> j, {String sessionId = ''}) {
    final taskSummary = asStr(j['task_summary'] ?? j['taskSummary']);
    final rawPrompt = asStr(j['prompt'] ?? j['task_prompt'] ?? j['taskPrompt']);
    return WorkAgentInfo(
      agentId: asStr(j['agent_id'] ?? j['agentId'] ?? j['id']),
      sessionId: asStr(j['session_id'] ?? j['sessionId'], sessionId),
      turnId: asStr(j['turn_id'] ?? j['turnId']),
      parentAgentId: asStr(j['parent_agent_id'] ?? j['parentAgentId']),
      name: asStr(j['name'], asStr(j['role'], 'Agent')),
      role: asStr(j['role'], 'coder'),
      status: asStr(j['status'], 'running'),
      modelRef: asStr(j['model_ref'] ?? j['modelRef']),
      reasoningEffort: asStr(j['reasoning_effort'] ?? j['reasoningEffort']),
      prompt: rawPrompt.isNotEmpty ? rawPrompt : taskSummary,
      taskSummary: taskSummary,
      currentAction: asStr(j['current_action'] ?? j['currentAction']),
      outputPreview: asStr(j['output_preview'] ?? j['outputPreview']),
      tokensUsed: asInt(j['tokens_used'] ?? j['tokensUsed']),
      startedAtMs: asInt(j['started_at_ms'] ?? j['startedAtMs'] ?? j['started_at']),
      updatedAtMs: asInt(j['updated_at_ms'] ?? j['updatedAtMs'] ?? j['updated_at']),
      completedAtMs: asIntOrNull(j['completed_at_ms'] ?? j['completedAtMs'] ?? j['completed_at']),
    );
  }

  Map<String, dynamic> toJson() => {
    'agent_id': agentId,
    'session_id': sessionId,
    if (turnId.isNotEmpty) 'turn_id': turnId,
    if (parentAgentId.isNotEmpty) 'parent_agent_id': parentAgentId,
    'name': name,
    'role': role,
    'status': status,
    if (modelRef.isNotEmpty) 'model_ref': modelRef,
    if (reasoningEffort.isNotEmpty) 'reasoning_effort': reasoningEffort,
    if (prompt.isNotEmpty) 'prompt': prompt,
    if (taskSummary.isNotEmpty) 'task_summary': taskSummary,
    if (currentAction.isNotEmpty) 'current_action': currentAction,
    if (outputPreview.isNotEmpty) 'output_preview': outputPreview,
    'tokens_used': tokensUsed,
    'started_at': startedAtMs,
    'updated_at': updatedAtMs,
    if (completedAtMs != null) 'completed_at': completedAtMs,
  };
}

/// Immutable timeline step captured for a sub-agent's execution history.
class WorkAgentLogStep {
  const WorkAgentLogStep({
    required this.eventId,
    required this.seq,
    required this.tsMs,
    required this.eventType,
    this.status = '',
    this.action = '',
    this.message = '',
    this.output = '',
  });

  final String eventId;
  final int seq;
  final int tsMs;
  final String eventType;
  final String status;
  final String action;
  final String message;
  final String output;

  factory WorkAgentLogStep.fromJson(Map<String, dynamic> j) => WorkAgentLogStep(
    eventId: asStr(j['event_id'] ?? j['eventId']),
    seq: asInt(j['seq']),
    tsMs: asInt(j['ts_ms'] ?? j['tsMs']),
    eventType: asStr(j['event_type'] ?? j['eventType'] ?? j['type']),
    status: asStr(j['status']),
    action: asStr(j['action'] ?? j['current_action'] ?? j['currentAction']),
    message: asStr(j['message']),
    output: asStr(j['output'] ?? j['delta']),
  );

  Map<String, dynamic> toJson() => {
    'event_id': eventId,
    'seq': seq,
    'ts_ms': tsMs,
    'event_type': eventType,
    if (status.isNotEmpty) 'status': status,
    if (action.isNotEmpty) 'action': action,
    if (message.isNotEmpty) 'message': message,
    if (output.isNotEmpty) 'output': output,
  };
}

/// Binary or text file downloaded from a remote Work workspace or scratch cache.
class DownloadedWorkFile {
  const DownloadedWorkFile({
    required this.filename,
    required this.bytes,
    this.mimeType = 'application/octet-stream',
    this.path = '',
  });

  final String filename;
  final Uint8List bytes;
  final String mimeType;
  final String path;
}

/// Discovered or custom reusable skill exposed by a remote Work node.
class WorkSkillInfo {
  const WorkSkillInfo({
    required this.slug,
    required this.name,
    this.description = '',
    this.content = '',
    this.source = 'custom',
    this.enabled = true,
    this.path = '',
    this.editable = true,
  });

  final String slug;
  final String name;
  final String description;
  final String content;
  final String source;
  final bool enabled;
  final String path;
  final bool editable;

  WorkSkillInfo copyWith({
    String? name,
    String? description,
    String? content,
    String? source,
    bool? enabled,
    String? path,
    bool? editable,
  }) => WorkSkillInfo(
    slug: slug,
    name: name ?? this.name,
    description: description ?? this.description,
    content: content ?? this.content,
    source: source ?? this.source,
    enabled: enabled ?? this.enabled,
    path: path ?? this.path,
    editable: editable ?? this.editable,
  );

  factory WorkSkillInfo.fromJson(Map<String, dynamic> j) => WorkSkillInfo(
    slug: asStr(j['slug'] ?? j['id']),
    name: asStr(j['name'], asStr(j['slug'] ?? j['id'])),
    description: asStr(j['description']),
    content: asStr(j['content']),
    source: asStr(j['source'], 'custom'),
    enabled: asBool(j['enabled'], true),
    path: asStr(j['path']),
    editable: asBool(j['editable'], asStr(j['source'], 'custom') == 'custom'),
  );

  Map<String, dynamic> toJson() => {
    'slug': slug,
    'name': name,
    'description': description,
    'content': content,
    'source': source,
    'enabled': enabled,
    'path': path,
    'editable': editable,
  };
}

/// Git branch entry returned by `GET /api/v1/workspaces/{wid}/git/branches`.
class WorkGitBranch {
  const WorkGitBranch({required this.name, this.current = false, this.remote = false, this.upstream = ''});

  final String name;
  final bool current;
  final bool remote;
  final String upstream;

  factory WorkGitBranch.fromJson(Map<String, dynamic> j) => WorkGitBranch(
    name: asStr(j['name']),
    current: asBool(j['current']),
    remote: asBool(j['remote']),
    upstream: asStr(j['upstream']),
  );

  Map<String, dynamic> toJson() => {'name': name, 'current': current, 'remote': remote, 'upstream': upstream};
}

/// Result of a git commit or 1-click git sync operation.
class WorkGitCommitResult {
  const WorkGitCommitResult({this.sha = '', this.message = '', this.branch = '', this.pushed = false});

  final String sha;
  final String message;
  final String branch;
  final bool pushed;

  factory WorkGitCommitResult.fromJson(Map<String, dynamic> j) => WorkGitCommitResult(
    sha: asStr(j['sha'] ?? j['commit']),
    message: asStr(j['message']),
    branch: asStr(j['branch']),
    pushed: asBool(j['pushed']),
  );

  Map<String, dynamic> toJson() => {'sha': sha, 'message': message, 'branch': branch, 'pushed': pushed};
}

/// Created or fetched GitHub Pull Request summary.
class WorkGitHubPrResult {
  const WorkGitHubPrResult({
    required this.number,
    this.title = '',
    this.url = '',
    this.state = 'open',
    this.head = '',
    this.base = '',
  });

  final int number;
  final String title;
  final String url;
  final String state;
  final String head;
  final String base;

  factory WorkGitHubPrResult.fromJson(Map<String, dynamic> j) {
    final headVal = j['head'];
    final baseVal = j['base'];
    return WorkGitHubPrResult(
      number: asInt(j['number']),
      title: asStr(j['title']),
      url: asStr(j['url'] ?? j['html_url']),
      state: asStr(j['state'], 'open'),
      head: headVal is Map ? asStr(headVal['ref']) : asStr(headVal),
      base: baseVal is Map ? asStr(baseVal['ref']) : asStr(baseVal),
    );
  }

  Map<String, dynamic> toJson() => {
    'number': number,
    'title': title,
    'url': url,
    'state': state,
    'head': head,
    'base': base,
  };
}

/// Aggregate diff line and file counts for a session or workspace.
class WorkDiffSummary {
  const WorkDiffSummary({this.filesChanged = 0, this.additions = 0, this.deletions = 0});

  final int filesChanged;
  final int additions;
  final int deletions;

  bool get isEmpty => filesChanged == 0 && additions == 0 && deletions == 0;

  factory WorkDiffSummary.fromJson(Map<String, dynamic> j) => WorkDiffSummary(
    filesChanged: asInt(j['files_changed'] ?? j['filesChanged']),
    additions: asInt(j['total_additions'] ?? j['additions']),
    deletions: asInt(j['total_deletions'] ?? j['deletions']),
  );

  Map<String, dynamic> toJson() => {'files_changed': filesChanged, 'additions': additions, 'deletions': deletions};
}

/// Authenticated GitHub user profile returned by `GET /user`.
class GitHubUser {
  const GitHubUser({required this.login, this.name = '', this.avatarUrl = '', this.scopes = const []});

  final String login;
  final String name;
  final String avatarUrl;
  final List<String> scopes;

  factory GitHubUser.fromJson(Map<String, dynamic> j, {List<String> scopes = const []}) => GitHubUser(
    login: asStr(j['login']),
    name: asStr(j['name'], asStr(j['login'])),
    avatarUrl: asStr(j['avatar_url'] ?? j['avatarUrl']),
    scopes: scopes.isNotEmpty ? scopes : asList(j['scopes']).map((e) => e.toString()).toList(),
  );

  Map<String, dynamic> toJson() => {'login': login, 'name': name, 'avatar_url': avatarUrl, 'scopes': scopes};
}

/// GitHub repository summary used by the Clone / PR sheets.
class GitHubRepo {
  const GitHubRepo({
    required this.fullName,
    required this.owner,
    required this.name,
    this.description = '',
    this.defaultBranch = 'main',
    this.cloneUrl = '',
    this.htmlUrl = '',
    this.language = '',
    this.isPrivate = false,
    this.updatedAt,
  });

  final String fullName;
  final String owner;
  final String name;
  final String description;
  final String defaultBranch;
  final String cloneUrl;
  final String htmlUrl;
  final String language;
  final bool isPrivate;
  final DateTime? updatedAt;

  factory GitHubRepo.fromJson(Map<String, dynamic> j) {
    final full = asStr(j['full_name'] ?? j['fullName']);
    final ownerMap = asMapOrNull(j['owner']);
    final parsedOwner = ownerMap != null
        ? asStr(ownerMap['login'])
        : (full.contains('/') ? full.split('/').first : asStr(j['owner']));
    final parsedName = asStr(j['name'], full.contains('/') ? full.split('/').last : '');
    final rawUpdated = j['updated_at'] ?? j['updatedAt'];
    DateTime? updated;
    if (rawUpdated is String && rawUpdated.isNotEmpty) {
      updated = DateTime.tryParse(rawUpdated);
    } else if (rawUpdated != null) {
      updated = dateFromMsOrNull(rawUpdated);
    }
    return GitHubRepo(
      fullName: full.isNotEmpty ? full : '$parsedOwner/$parsedName',
      owner: parsedOwner,
      name: parsedName,
      description: asStr(j['description']),
      defaultBranch: asStr(j['default_branch'] ?? j['defaultBranch'], 'main'),
      cloneUrl: asStr(j['clone_url'] ?? j['cloneUrl']),
      htmlUrl: asStr(j['html_url'] ?? j['htmlUrl']),
      language: asStr(j['language']),
      isPrivate: asBool(j['private'] ?? j['isPrivate']),
      updatedAt: updated,
    );
  }

  Map<String, dynamic> toJson() => {
    'full_name': fullName,
    'owner': owner,
    'name': name,
    'description': description,
    'default_branch': defaultBranch,
    'clone_url': cloneUrl,
    'html_url': htmlUrl,
    'language': language,
    'private': isPrivate,
    'updated_at': updatedAt?.toIso8601String(),
  };
}

const _keep = Object();

Uri _buildNodeUri(String rawAddress, int port, {required bool useTls}) {
  final trimmed = rawAddress.trim().replaceAll(RegExp(r'/+$'), '');
  if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
    final parsed = Uri.parse(trimmed);
    if (!parsed.hasPort && port > 0 && port != (parsed.scheme == 'https' ? 443 : 80)) {
      return parsed.replace(port: port);
    }
    return parsed;
  }
  final scheme = useTls ? 'https' : 'http';
  final host = trimmed.contains(':') && !trimmed.startsWith('[') ? '[$trimmed]' : trimmed;
  final parsed = Uri.parse('$scheme://$host');
  if (parsed.hasPort) return parsed;
  return parsed.replace(port: port);
}

final _uuidLikePattern = RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');

/// Returns true when [value] matches a standard hyphenated UUID string.
bool isUuidLike(String value) => _uuidLikePattern.hasMatch(value.trim());

/// Normalizes a local `ModelConfig.id` UUID or legacy `providerId/<localUuid>`
/// reference into the canonical `${provider.id}/${model.modelId}` wire format.
String canonicalWorkModelRef(AppSettings settings, String rawRef) {
  final trimmed = rawRef.trim();
  if (trimmed.isEmpty) return '';

  for (final provider in settings.providers) {
    for (final model in provider.models) {
      if (model.id == trimmed) return '${provider.id}/${model.modelId}';
    }
  }

  final slash = trimmed.indexOf('/');
  if (slash > 0 && slash < trimmed.length - 1) {
    final prefix = trimmed.substring(0, slash);
    final suffix = trimmed.substring(slash + 1);
    for (final provider in settings.providers) {
      if (provider.id != prefix) continue;
      for (final model in provider.models) {
        if (model.id == suffix || model.modelId == suffix) {
          return '${provider.id}/${model.modelId}';
        }
      }
    }
    if (isUuidLike(suffix)) {
      for (final provider in settings.providers) {
        for (final model in provider.models) {
          if (model.id == suffix) return '${provider.id}/${model.modelId}';
        }
      }
    }
  }

  for (final provider in settings.providers) {
    for (final model in provider.models) {
      if (model.modelId == trimmed) return '${provider.id}/${model.modelId}';
    }
  }

  return trimmed;
}

/// Cloud-persisted Git identity, GitHub PAT metadata, and runtime environment
/// status returned by `GET /api/v1/node/git`.
class WorkNodeGitConfig {
  const WorkNodeGitConfig({
    this.hasToken = false,
    this.maskedToken = '',
    this.tokenFingerprint = '',
    this.tokenKind = '',
    this.authorName = '',
    this.email = '',
    this.username = '',
    this.gitHost = 'github.com',
    this.apiBase = '',
    this.preferHttps = true,
    this.configureGhCli = true,
    this.cloudManaged = false,
    this.verifiedLogin = '',
    this.verifiedName = '',
    this.verifiedAvatarUrl = '',
    this.verifiedScopes = const [],
    this.tokenValid,
    this.tokenExpiresAt = '',
    this.lastCheckedAt = 0,
    this.lastCheckError = '',
    this.updatedAt = 0,
    this.updatedByDevice = '',
    this.gitInstalled = false,
    this.gitVersion = '',
    this.gitPath = '',
    this.ghInstalled = false,
    this.ghVersion = '',
    this.isolationDir = '',
    this.canAutoInstallGit = false,
  });

  final bool hasToken;
  final String maskedToken;
  final String tokenFingerprint;
  final String tokenKind;
  final String authorName;
  final String email;
  final String username;
  final String gitHost;
  final String apiBase;
  final bool preferHttps;
  final bool configureGhCli;
  final bool cloudManaged;
  final String verifiedLogin;
  final String verifiedName;
  final String verifiedAvatarUrl;
  final List<String> verifiedScopes;
  final bool? tokenValid;
  final String tokenExpiresAt;
  final int lastCheckedAt;
  final String lastCheckError;
  final int updatedAt;
  final String updatedByDevice;
  final bool gitInstalled;
  final String gitVersion;
  final String gitPath;
  final bool ghInstalled;
  final String ghVersion;
  final String isolationDir;
  final bool canAutoInstallGit;

  String get effectiveLogin => verifiedLogin.trim().isNotEmpty ? verifiedLogin.trim() : username.trim();
  bool get isTokenInvalid => tokenValid == false;
  bool get isReady => gitInstalled && hasToken && tokenValid != false;

  WorkNodeGitConfig copyWith({
    bool? hasToken,
    String? maskedToken,
    String? tokenFingerprint,
    String? tokenKind,
    String? authorName,
    String? email,
    String? username,
    String? gitHost,
    String? apiBase,
    bool? preferHttps,
    bool? configureGhCli,
    bool? cloudManaged,
    String? verifiedLogin,
    String? verifiedName,
    String? verifiedAvatarUrl,
    List<String>? verifiedScopes,
    bool? tokenValid,
    bool clearTokenValid = false,
    String? tokenExpiresAt,
    int? lastCheckedAt,
    String? lastCheckError,
    int? updatedAt,
    String? updatedByDevice,
    bool? gitInstalled,
    String? gitVersion,
    String? gitPath,
    bool? ghInstalled,
    String? ghVersion,
    String? isolationDir,
    bool? canAutoInstallGit,
  }) => WorkNodeGitConfig(
    hasToken: hasToken ?? this.hasToken,
    maskedToken: maskedToken ?? this.maskedToken,
    tokenFingerprint: tokenFingerprint ?? this.tokenFingerprint,
    tokenKind: tokenKind ?? this.tokenKind,
    authorName: authorName ?? this.authorName,
    email: email ?? this.email,
    username: username ?? this.username,
    gitHost: gitHost ?? this.gitHost,
    apiBase: apiBase ?? this.apiBase,
    preferHttps: preferHttps ?? this.preferHttps,
    configureGhCli: configureGhCli ?? this.configureGhCli,
    cloudManaged: cloudManaged ?? this.cloudManaged,
    verifiedLogin: verifiedLogin ?? this.verifiedLogin,
    verifiedName: verifiedName ?? this.verifiedName,
    verifiedAvatarUrl: verifiedAvatarUrl ?? this.verifiedAvatarUrl,
    verifiedScopes: verifiedScopes ?? this.verifiedScopes,
    tokenValid: clearTokenValid ? null : (tokenValid ?? this.tokenValid),
    tokenExpiresAt: tokenExpiresAt ?? this.tokenExpiresAt,
    lastCheckedAt: lastCheckedAt ?? this.lastCheckedAt,
    lastCheckError: lastCheckError ?? this.lastCheckError,
    updatedAt: updatedAt ?? this.updatedAt,
    updatedByDevice: updatedByDevice ?? this.updatedByDevice,
    gitInstalled: gitInstalled ?? this.gitInstalled,
    gitVersion: gitVersion ?? this.gitVersion,
    gitPath: gitPath ?? this.gitPath,
    ghInstalled: ghInstalled ?? this.ghInstalled,
    ghVersion: ghVersion ?? this.ghVersion,
    isolationDir: isolationDir ?? this.isolationDir,
    canAutoInstallGit: canAutoInstallGit ?? this.canAutoInstallGit,
  );

  factory WorkNodeGitConfig.fromJson(Map<String, dynamic> j) {
    final host = asStr(j['git_host']).trim();
    return WorkNodeGitConfig(
      hasToken: asBool(j['has_token']),
      maskedToken: asStr(j['masked_token']),
      tokenFingerprint: asStr(j['token_fingerprint']),
      tokenKind: asStr(j['token_kind']),
      authorName: asStr(j['author_name']),
      email: asStr(j['email']),
      username: asStr(j['username']),
      gitHost: host.isEmpty ? 'github.com' : host,
      apiBase: asStr(j['api_base']),
      preferHttps: asBool(j['prefer_https'], true),
      configureGhCli: asBool(j['configure_gh_cli'], true),
      cloudManaged: asBool(j['cloud_managed']),
      verifiedLogin: asStr(j['verified_login']),
      verifiedName: asStr(j['verified_name']),
      verifiedAvatarUrl: asStr(j['verified_avatar_url']),
      verifiedScopes: asList(j['verified_scopes']).map((e) => asStr(e).trim()).where((e) => e.isNotEmpty).toList(),
      tokenValid: j['token_valid'] == null ? null : asBool(j['token_valid']),
      tokenExpiresAt: asStr(j['token_expires_at']),
      lastCheckedAt: asInt(j['last_checked_at']),
      lastCheckError: asStr(j['last_check_error']),
      updatedAt: asInt(j['updated_at']),
      updatedByDevice: asStr(j['updated_by_device']),
      gitInstalled: asBool(j['git_installed']),
      gitVersion: asStr(j['git_version']),
      gitPath: asStr(j['git_path']),
      ghInstalled: asBool(j['gh_installed']),
      ghVersion: asStr(j['gh_version']),
      isolationDir: asStr(j['isolation_dir']),
      canAutoInstallGit: asBool(j['can_auto_install_git']),
    );
  }

  Map<String, dynamic> toJson() => {
    'has_token': hasToken,
    'masked_token': maskedToken,
    'token_fingerprint': tokenFingerprint,
    'token_kind': tokenKind,
    'author_name': authorName,
    'email': email,
    'username': username,
    'git_host': gitHost,
    'api_base': apiBase,
    'prefer_https': preferHttps,
    'configure_gh_cli': configureGhCli,
    'cloud_managed': cloudManaged,
    'verified_login': verifiedLogin,
    'verified_name': verifiedName,
    'verified_avatar_url': verifiedAvatarUrl,
    'verified_scopes': verifiedScopes,
    'token_valid': ?tokenValid,
    'token_expires_at': tokenExpiresAt,
    'last_checked_at': lastCheckedAt,
    'last_check_error': lastCheckError,
    'updated_at': updatedAt,
    'updated_by_device': updatedByDevice,
    'git_installed': gitInstalled,
    'git_version': gitVersion,
    'git_path': gitPath,
    'gh_installed': ghInstalled,
    'gh_version': ghVersion,
    'isolation_dir': isolationDir,
    'can_auto_install_git': canAutoInstallGit,
  };
}

/// Single diagnostic stage inside [WorkNodeGitCheckResult].
class WorkNodeGitCheckItem {
  const WorkNodeGitCheckItem({
    required this.id,
    required this.label,
    required this.status,
    this.detail = '',
    this.hint = '',
  });

  final String id;
  final String label;

  /// One of `ok`, `warning`, `error`, or `skipped`.
  final String status;
  final String detail;
  final String hint;

  bool get isOk => status == 'ok';
  bool get isWarning => status == 'warning';
  bool get isError => status == 'error';
  bool get isSkipped => status == 'skipped';

  factory WorkNodeGitCheckItem.fromJson(Map<String, dynamic> j) => WorkNodeGitCheckItem(
    id: asStr(j['id']),
    label: asStr(j['label']),
    status: asStr(j['status'], 'skipped').trim().toLowerCase(),
    detail: asStr(j['detail']),
    hint: asStr(j['hint']),
  );

  Map<String, dynamic> toJson() => {'id': id, 'label': label, 'status': status, 'detail': detail, 'hint': hint};
}

/// Full diagnostic response returned by `POST /api/v1/node/git/check`.
class WorkNodeGitCheckResult {
  const WorkNodeGitCheckResult({required this.ok, this.summary = '', this.checks = const [], this.config});

  final bool ok;
  final String summary;
  final List<WorkNodeGitCheckItem> checks;
  final WorkNodeGitConfig? config;

  factory WorkNodeGitCheckResult.fromJson(Map<String, dynamic> j) {
    final rawConfig = asMapOrNull(j['config']);
    return WorkNodeGitCheckResult(
      ok: asBool(j['ok']),
      summary: asStr(j['summary']),
      checks: mapList(j['checks'], WorkNodeGitCheckItem.fromJson),
      config: rawConfig == null || rawConfig.isEmpty ? null : WorkNodeGitConfig.fromJson(rawConfig),
    );
  }

  Map<String, dynamic> toJson() => {
    'ok': ok,
    'summary': summary,
    'checks': [for (final c in checks) c.toJson()],
    if (config != null) 'config': config!.toJson(),
  };
}

int? _normalizeEpochMs(int? raw) {
  if (raw == null || raw <= 0) return raw;
  return raw < 1000000000000 ? raw * 1000 : raw;
}

/// Resolves a canonical `providerId/modelId`, local UUID, or bare `modelId`
/// to the local `ModelConfig.id` for pre-selection in the model picker.
String? resolveLocalModelId(AppSettings settings, String ref) {
  final trimmed = ref.trim();
  if (trimmed.isEmpty) return null;

  for (final provider in settings.providers) {
    for (final model in provider.models) {
      if (model.id == trimmed || '${provider.id}/${model.modelId}' == trimmed) {
        return model.id;
      }
    }
  }

  final slash = trimmed.indexOf('/');
  if (slash > 0 && slash < trimmed.length - 1) {
    final prefix = trimmed.substring(0, slash);
    final suffix = trimmed.substring(slash + 1);
    for (final provider in settings.providers) {
      if (provider.id != prefix) continue;
      for (final model in provider.models) {
        if (model.id == suffix || model.modelId == suffix) {
          return model.id;
        }
      }
    }
  }

  for (final provider in settings.providers) {
    for (final model in provider.models) {
      if (model.modelId == trimmed) return model.id;
    }
  }
  return null;
}

/// Formats a human-readable model label for [ref], matching local settings or
/// falling back to the non-UUID model segment after `'/'` for cross-device sessions.
String formatWorkModelLabel(AppSettings settings, String ref) {
  final trimmed = ref.trim();
  if (trimmed.isEmpty) return '';

  for (final provider in settings.providers) {
    for (final model in provider.models) {
      if (model.id == trimmed || '${provider.id}/${model.modelId}' == trimmed) {
        return model.displayName;
      }
    }
  }

  final slash = trimmed.indexOf('/');
  if (slash > 0 && slash < trimmed.length - 1) {
    final prefix = trimmed.substring(0, slash);
    final suffix = trimmed.substring(slash + 1);
    for (final provider in settings.providers) {
      if (provider.id != prefix) continue;
      for (final model in provider.models) {
        if (model.id == suffix || model.modelId == suffix) {
          return model.displayName;
        }
      }
    }
    if (!isUuidLike(suffix)) return suffix;
  }

  for (final provider in settings.providers) {
    for (final model in provider.models) {
      if (model.modelId == trimmed) return model.displayName;
    }
  }
  return trimmed;
}

String _normalizeWorkspacePath(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed == '/') return trimmed;
  final stripped = trimmed.replaceAll(RegExp(r'/+$'), '');
  return stripped.isEmpty ? '/' : stripped;
}

bool _isScratchWorkspace(String rawId, String rawPath, String rawName) {
  final id = rawId.trim();
  final path = rawPath.trim();
  final name = rawName.trim();
  if (id == '_none' || path == '_none') return true;
  final normalizedPath = _normalizeWorkspacePath(path).toLowerCase();
  if (normalizedPath.endsWith('/data/scratch') ||
      normalizedPath.endsWith('/mewhub/scratch') ||
      normalizedPath.endsWith('/mewhub-scratch')) {
    return true;
  }
  return name.toLowerCase() == 'no project' && normalizedPath.contains('scratch');
}
