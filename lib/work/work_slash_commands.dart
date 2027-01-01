/// Curated registry of native slash commands for MewHub Work Mode (Codex CLI,
/// Claude Code, and OpenCode).
///
/// Controls that already have dedicated visual widgets in the composer or
/// header (`/model`, `/effort`, `/approvals`, `/ultra`, `/skills`, `/agents`,
/// `/diff`) are intentionally excluded from the autocomplete palette, while
/// still being recognized by [parseWorkSlashInput] for keyboard compatibility.
library;

enum WorkSlashCommandId {
  compact,
  review,
  plan,
  init,
  status,
  newSession,
  fork,
  checkpoint,
  rollback,
  mcp,
  metrics,
  storage,
  export,
  stop,
  undo,
  shell,
  ps,
  doctor,
  cost,
}

class WorkSlashCommand {
  const WorkSlashCommand({
    required this.id,
    required this.name,
    this.aliases = const [],
    this.argHint = '',
    required this.titleZh,
    required this.titleEn,
    required this.descriptionZh,
    required this.descriptionEn,
    required this.iconKey,
    required this.category,
    this.immediate = true,
  });

  final WorkSlashCommandId id;

  /// Canonical command name without the leading `'/'`.
  final String name;
  final List<String> aliases;
  final String argHint;
  final String titleZh;
  final String titleEn;
  final String descriptionZh;
  final String descriptionEn;
  final String iconKey;
  final String category;
  final bool immediate;
}

const List<WorkSlashCommand> kWorkNativeSlashCommands = [
  WorkSlashCommand(
    id: WorkSlashCommandId.compact,
    name: 'compact',
    titleZh: '压缩上下文',
    titleEn: 'Compact Context',
    descriptionZh: '压缩当前会话上下文以节省 Token',
    descriptionEn: 'Compact thread context to save tokens',
    iconKey: 'compress',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.review,
    name: 'review',
    argHint: '[instructions]',
    titleZh: '代码审查',
    titleEn: 'Code Review',
    descriptionZh: '对当前改动运行结构化代码审查',
    descriptionEn: 'Run structured code review on workspace changes',
    iconKey: 'rate_review',
    category: 'code',
    immediate: false,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.plan,
    name: 'plan',
    argHint: '<goal>',
    titleZh: '先规划再执行',
    titleEn: 'Plan and execute',
    descriptionZh: '本轮先列出计划，再按当前权限执行并验证，不改变会话权限',
    descriptionEn: 'Plan, implement and verify this task using the current permissions',
    iconKey: 'checklist',
    category: 'code',
    immediate: false,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.init,
    name: 'init',
    titleZh: '初始化 AGENTS.md',
    titleEn: 'Init AGENTS.md',
    descriptionZh: '生成或更新项目的 AGENTS.md 协作指南',
    descriptionEn: 'Generate or update project AGENTS.md guide',
    iconKey: 'description',
    category: 'code',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.status,
    name: 'status',
    titleZh: '查看状态',
    titleEn: 'Status',
    descriptionZh: '查看节点遥测、会话 Token 与 Git 状态',
    descriptionEn: 'Inspect node telemetry, session tokens & git status',
    iconKey: 'info',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.newSession,
    name: 'new',
    aliases: ['clear'],
    titleZh: '新建任务',
    titleEn: 'New Task',
    descriptionZh: '在当前项目中开启一个全新任务会话',
    descriptionEn: 'Start a fresh task session in this project',
    iconKey: 'add_comment',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.fork,
    name: 'fork',
    argHint: '[title]',
    titleZh: '分叉会话',
    titleEn: 'Fork Session',
    descriptionZh: '将当前会话分叉为独立线程继续探索',
    descriptionEn: 'Fork current session into an independent thread',
    iconKey: 'call_split',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.checkpoint,
    name: 'checkpoint',
    titleZh: '创建检查点',
    titleEn: 'Create Checkpoint',
    descriptionZh: '立即创建影子 Git 检查点快照',
    descriptionEn: 'Create a shadow git checkpoint snapshot now',
    iconKey: 'bookmark_add',
    category: 'code',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.rollback,
    name: 'rollback',
    titleZh: '回滚检查点',
    titleEn: 'Rollback Checkpoint',
    descriptionZh: '打开影子 Git 检查点列表以恢复文件',
    descriptionEn: 'Open shadow git checkpoints to restore',
    iconKey: 'history',
    category: 'code',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.mcp,
    name: 'mcp',
    titleZh: '查看 MCP 服务',
    titleEn: 'MCP Servers',
    descriptionZh: '检查当前启用的 MCP 工具与服务状态',
    descriptionEn: 'Inspect active MCP tools & server status',
    iconKey: 'extension',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.metrics,
    name: 'metrics',
    aliases: ['top', 'monitor'],
    titleZh: '服务器监控',
    titleEn: 'Server Metrics',
    descriptionZh: '打开 CPU、内存与磁盘实时监控面板',
    descriptionEn: 'Open live CPU, Memory & Disk telemetry',
    iconKey: 'monitoring',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.storage,
    name: 'storage',
    aliases: ['cache', 'disk'],
    titleZh: '存储与缓存管理',
    titleEn: 'Storage & Cache',
    descriptionZh: '打开项目空间、临时缓存与数据管理',
    descriptionEn: 'Open Workspace, Scratch Cache & Data Manager',
    iconKey: 'storage',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.export,
    name: 'export',
    titleZh: '导出记录',
    titleEn: 'Export Timeline',
    descriptionZh: '将当前会话时间线导出为 Markdown',
    descriptionEn: 'Export session timeline as Markdown',
    iconKey: 'download',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.stop,
    name: 'stop',
    aliases: ['interrupt', 'kill'],
    titleZh: '停止 / 急停',
    titleEn: 'Stop / Kill Switch',
    descriptionZh: '中断当前运行回合或打开三级急停',
    descriptionEn: 'Interrupt running turn or open Kill Switch',
    iconKey: 'stop_circle',
    category: 'system',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.undo,
    name: 'undo',
    aliases: ['revert'],
    titleZh: '撤销上轮',
    titleEn: 'Undo Turn',
    descriptionZh: '撤销上一轮对话（可选同时回滚文件改动）',
    descriptionEn: 'Revert last turn (optionally restore files)',
    iconKey: 'undo',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.shell,
    name: 'shell',
    aliases: ['sh', 'exec'],
    argHint: '<command>',
    titleZh: '运行命令',
    titleEn: 'Run Shell',
    descriptionZh: '在工作区直接执行 Shell 命令（也支持 !命令）',
    descriptionEn: 'Run a shell command directly in workspace (or !cmd)',
    iconKey: 'terminal',
    category: 'code',
    immediate: false,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.ps,
    name: 'ps',
    aliases: ['terminals', 'bg'],
    titleZh: '后台终端',
    titleEn: 'Background Terminals',
    descriptionZh: '查看或清理 Codex CLI 后台终端进程',
    descriptionEn: 'Inspect or terminate Codex CLI background terminals',
    iconKey: 'ps',
    category: 'node',
    immediate: true,
  ),
];

/// Adapted native slash command registry for Claude Code nodes (`claude-code`).
const List<WorkSlashCommand> kWorkClaudeSlashCommands = [
  WorkSlashCommand(
    id: WorkSlashCommandId.newSession,
    name: 'clear',
    aliases: ['new', 'reset'],
    titleZh: '清空上下文 / 新任务',
    titleEn: 'Clear / New Task',
    descriptionZh: '在当前项目中清空上下文并开启新会话',
    descriptionEn: 'Clear context and start a fresh task session',
    iconKey: 'add_comment',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.compact,
    name: 'compact',
    titleZh: '压缩上下文',
    titleEn: 'Compact Context',
    descriptionZh: '压缩当前 Claude Code 会话上下文以节省 Token',
    descriptionEn: 'Compact Claude Code thread context to save tokens',
    iconKey: 'compress',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.review,
    name: 'review',
    argHint: '[instructions]',
    titleZh: '代码审查',
    titleEn: 'Code Review',
    descriptionZh: '对当前改动运行结构化代码审查',
    descriptionEn: 'Run structured code review on workspace changes',
    iconKey: 'rate_review',
    category: 'code',
    immediate: false,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.plan,
    name: 'plan',
    argHint: '<goal>',
    titleZh: '先规划再执行',
    titleEn: 'Plan and execute',
    descriptionZh: '本轮先列出计划，再按当前权限执行并验证，不改变会话权限',
    descriptionEn: 'Plan, implement and verify this task using the current permissions',
    iconKey: 'checklist',
    category: 'code',
    immediate: false,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.init,
    name: 'init',
    titleZh: '初始化 CLAUDE.md',
    titleEn: 'Init CLAUDE.md',
    descriptionZh: '生成或更新项目的 CLAUDE.md 协作指南',
    descriptionEn: 'Generate or update project CLAUDE.md guide',
    iconKey: 'description',
    category: 'code',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.doctor,
    name: 'doctor',
    aliases: ['diag', 'health'],
    titleZh: '环境诊断',
    titleEn: 'Environment Doctor',
    descriptionZh: '运行节点与 Claude Code 环境诊断',
    descriptionEn: 'Run node & Claude Code environment diagnostics',
    iconKey: 'medical_services',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.cost,
    name: 'cost',
    aliases: ['usage', 'billing'],
    titleZh: '费用统计',
    titleEn: 'Cost & Usage',
    descriptionZh: '查看当前会话 Token 消耗与估算费用',
    descriptionEn: 'Inspect session token usage and estimated cost',
    iconKey: 'payments',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.status,
    name: 'status',
    titleZh: '查看状态',
    titleEn: 'Status',
    descriptionZh: '查看节点遥测、会话 Token 与 Git 状态',
    descriptionEn: 'Inspect node telemetry, session tokens & git status',
    iconKey: 'info',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.mcp,
    name: 'mcp',
    titleZh: '查看 MCP 服务',
    titleEn: 'MCP Servers',
    descriptionZh: '检查当前启用的 MCP 工具与服务状态',
    descriptionEn: 'Inspect active MCP tools & server status',
    iconKey: 'extension',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.fork,
    name: 'fork',
    argHint: '[title]',
    titleZh: '分叉会话',
    titleEn: 'Fork Session',
    descriptionZh: '将当前会话分叉为独立线程继续探索',
    descriptionEn: 'Fork current session into an independent thread',
    iconKey: 'call_split',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.checkpoint,
    name: 'checkpoint',
    titleZh: '创建检查点',
    titleEn: 'Create Checkpoint',
    descriptionZh: '立即创建影子 Git 检查点快照',
    descriptionEn: 'Create a shadow git checkpoint snapshot now',
    iconKey: 'bookmark_add',
    category: 'code',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.rollback,
    name: 'rollback',
    titleZh: '回滚检查点',
    titleEn: 'Rollback Checkpoint',
    descriptionZh: '打开影子 Git 检查点列表以恢复文件',
    descriptionEn: 'Open shadow git checkpoints to restore',
    iconKey: 'history',
    category: 'code',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.metrics,
    name: 'metrics',
    aliases: ['top', 'monitor'],
    titleZh: '服务器监控',
    titleEn: 'Server Metrics',
    descriptionZh: '打开 CPU、内存与磁盘实时监控面板',
    descriptionEn: 'Open live CPU, Memory & Disk telemetry',
    iconKey: 'monitoring',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.storage,
    name: 'storage',
    aliases: ['cache', 'disk'],
    titleZh: '存储与缓存管理',
    titleEn: 'Storage & Cache',
    descriptionZh: '打开项目空间、临时缓存与数据管理',
    descriptionEn: 'Open Workspace, Scratch Cache & Data Manager',
    iconKey: 'storage',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.export,
    name: 'export',
    titleZh: '导出记录',
    titleEn: 'Export Timeline',
    descriptionZh: '将当前会话时间线导出为 Markdown',
    descriptionEn: 'Export session timeline as Markdown',
    iconKey: 'download',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.stop,
    name: 'stop',
    aliases: ['interrupt', 'kill'],
    titleZh: '停止 / 急停',
    titleEn: 'Stop / Kill Switch',
    descriptionZh: '中断当前运行回合或打开三级急停',
    descriptionEn: 'Interrupt running turn or open Kill Switch',
    iconKey: 'stop_circle',
    category: 'system',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.undo,
    name: 'undo',
    aliases: ['revert'],
    titleZh: '撤销上轮',
    titleEn: 'Undo Turn',
    descriptionZh: '撤销上一轮对话（可选同时回滚文件改动）',
    descriptionEn: 'Revert last turn (optionally restore files)',
    iconKey: 'undo',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.shell,
    name: 'shell',
    aliases: ['sh', 'exec'],
    argHint: '<command>',
    titleZh: '运行命令',
    titleEn: 'Run Shell',
    descriptionZh: '在工作区直接执行 Shell 命令（也支持 !命令）',
    descriptionEn: 'Run a shell command directly in workspace (or !cmd)',
    iconKey: 'terminal',
    category: 'code',
    immediate: false,
  ),
];

/// Adapted native slash command registry for OpenCode nodes (`opencode`).
const List<WorkSlashCommand> kWorkOpenCodeSlashCommands = [
  WorkSlashCommand(
    id: WorkSlashCommandId.newSession,
    name: 'new',
    aliases: ['clear'],
    titleZh: '新建任务',
    titleEn: 'New Task',
    descriptionZh: '在当前项目中开启一个全新 OpenCode 会话',
    descriptionEn: 'Start a fresh OpenCode task session in this project',
    iconKey: 'add_comment',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.compact,
    name: 'compact',
    titleZh: '压缩上下文',
    titleEn: 'Compact Context',
    descriptionZh: '压缩当前 OpenCode 会话上下文以节省 Token',
    descriptionEn: 'Compact OpenCode thread context to save tokens',
    iconKey: 'compress',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.review,
    name: 'review',
    argHint: '[instructions]',
    titleZh: '代码审查',
    titleEn: 'Code Review',
    descriptionZh: '对当前改动运行结构化代码审查',
    descriptionEn: 'Run structured code review on workspace changes',
    iconKey: 'rate_review',
    category: 'code',
    immediate: false,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.plan,
    name: 'plan',
    argHint: '<goal>',
    titleZh: '先规划再执行',
    titleEn: 'Plan and execute',
    descriptionZh: '本轮先列出计划，再按当前权限执行并验证，不改变会话权限',
    descriptionEn: 'Plan, implement and verify this task using the current permissions',
    iconKey: 'checklist',
    category: 'code',
    immediate: false,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.init,
    name: 'init',
    titleZh: '初始化 AGENTS.md',
    titleEn: 'Init AGENTS.md',
    descriptionZh: '生成或更新项目的 AGENTS.md 协作指南',
    descriptionEn: 'Generate or update project AGENTS.md guide',
    iconKey: 'description',
    category: 'code',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.doctor,
    name: 'doctor',
    aliases: ['diag', 'health'],
    titleZh: '环境诊断',
    titleEn: 'Environment Doctor',
    descriptionZh: '运行节点与 OpenCode 环境诊断',
    descriptionEn: 'Run node & OpenCode environment diagnostics',
    iconKey: 'medical_services',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.cost,
    name: 'cost',
    aliases: ['usage', 'billing'],
    titleZh: '费用统计',
    titleEn: 'Cost & Usage',
    descriptionZh: '查看当前会话 Token 消耗与估算费用',
    descriptionEn: 'Inspect session token usage and estimated cost',
    iconKey: 'payments',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.status,
    name: 'status',
    titleZh: '查看状态',
    titleEn: 'Status',
    descriptionZh: '查看节点遥测、会话 Token 与 Git 状态',
    descriptionEn: 'Inspect node telemetry, session tokens & git status',
    iconKey: 'info',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.mcp,
    name: 'mcp',
    titleZh: '查看 MCP 服务',
    titleEn: 'MCP Servers',
    descriptionZh: '检查当前启用的 MCP 工具与服务状态',
    descriptionEn: 'Inspect active MCP tools & server status',
    iconKey: 'extension',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.fork,
    name: 'fork',
    argHint: '[title]',
    titleZh: '分叉会话',
    titleEn: 'Fork Session',
    descriptionZh: '将当前会话分叉为独立线程继续探索',
    descriptionEn: 'Fork current session into an independent thread',
    iconKey: 'call_split',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.checkpoint,
    name: 'checkpoint',
    titleZh: '创建检查点',
    titleEn: 'Create Checkpoint',
    descriptionZh: '立即创建影子 Git 检查点快照',
    descriptionEn: 'Create a shadow git checkpoint snapshot now',
    iconKey: 'bookmark_add',
    category: 'code',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.rollback,
    name: 'rollback',
    titleZh: '回滚检查点',
    titleEn: 'Rollback Checkpoint',
    descriptionZh: '打开影子 Git 检查点列表以恢复文件',
    descriptionEn: 'Open shadow git checkpoints to restore',
    iconKey: 'history',
    category: 'code',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.metrics,
    name: 'metrics',
    aliases: ['top', 'monitor'],
    titleZh: '服务器监控',
    titleEn: 'Server Metrics',
    descriptionZh: '打开 CPU、内存与磁盘实时监控面板',
    descriptionEn: 'Open live CPU, Memory & Disk telemetry',
    iconKey: 'monitoring',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.storage,
    name: 'storage',
    aliases: ['cache', 'disk'],
    titleZh: '存储与缓存管理',
    titleEn: 'Storage & Cache',
    descriptionZh: '打开项目空间、临时缓存与数据管理',
    descriptionEn: 'Open Workspace, Scratch Cache & Data Manager',
    iconKey: 'storage',
    category: 'node',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.export,
    name: 'export',
    titleZh: '导出记录',
    titleEn: 'Export Timeline',
    descriptionZh: '将当前会话时间线导出为 Markdown',
    descriptionEn: 'Export session timeline as Markdown',
    iconKey: 'download',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.stop,
    name: 'stop',
    aliases: ['interrupt', 'kill'],
    titleZh: '停止 / 急停',
    titleEn: 'Stop / Kill Switch',
    descriptionZh: '中断当前运行回合或打开三级急停',
    descriptionEn: 'Interrupt running turn or open Kill Switch',
    iconKey: 'stop_circle',
    category: 'system',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.undo,
    name: 'undo',
    aliases: ['revert'],
    titleZh: '撤销上轮',
    titleEn: 'Undo Turn',
    descriptionZh: '撤销上一轮对话（可选同时回滚文件改动）',
    descriptionEn: 'Revert last turn (optionally restore files)',
    iconKey: 'undo',
    category: 'session',
    immediate: true,
  ),
  WorkSlashCommand(
    id: WorkSlashCommandId.shell,
    name: 'shell',
    aliases: ['sh', 'exec'],
    argHint: '<command>',
    titleZh: '运行命令',
    titleEn: 'Run Shell',
    descriptionZh: '在工作区直接执行 Shell 命令（也支持 !命令）',
    descriptionEn: 'Run a shell command directly in workspace (or !cmd)',
    iconKey: 'terminal',
    category: 'code',
    immediate: false,
  ),
];

/// Returns the native slash command list tailored for [engineId].
List<WorkSlashCommand> workSlashCommandsForEngine(String? engineId) {
  final normalized = engineId?.trim().toLowerCase() ?? '';
  if (normalized == 'claude-code' || normalized == 'claude' || normalized == 'claude_code') {
    return List<WorkSlashCommand>.unmodifiable(kWorkClaudeSlashCommands);
  }
  if (normalized == 'opencode' ||
      normalized == 'open-code' ||
      normalized == 'open_code' ||
      normalized == 'opencode-ai') {
    return List<WorkSlashCommand>.unmodifiable(kWorkOpenCodeSlashCommands);
  }
  return List<WorkSlashCommand>.unmodifiable(kWorkNativeSlashCommands);
}

enum WorkSlashInvocationKind { nativeCommand, visualCompat, skillOrPassthrough }

enum WorkVisualCompatTarget { model, reasoningEffort, approvalPolicy, executionTier, skills, agents, diff }

class WorkSlashInvocation {
  const WorkSlashInvocation({
    required this.kind,
    required this.commandName,
    required this.args,
    this.command,
    this.visualTarget,
  });

  final WorkSlashInvocationKind kind;
  final String commandName;
  final String args;
  final WorkSlashCommand? command;
  final WorkVisualCompatTarget? visualTarget;
}

const Map<String, WorkVisualCompatTarget> _visualCompatAliases = {
  'model': WorkVisualCompatTarget.model,
  'effort': WorkVisualCompatTarget.reasoningEffort,
  'reasoning': WorkVisualCompatTarget.reasoningEffort,
  'approvals': WorkVisualCompatTarget.approvalPolicy,
  'approval': WorkVisualCompatTarget.approvalPolicy,
  'permissions': WorkVisualCompatTarget.approvalPolicy,
  'sandbox': WorkVisualCompatTarget.approvalPolicy,
  'policy': WorkVisualCompatTarget.approvalPolicy,
  'ultra': WorkVisualCompatTarget.executionTier,
  'tier': WorkVisualCompatTarget.executionTier,
  'skills': WorkVisualCompatTarget.skills,
  'agents': WorkVisualCompatTarget.agents,
  'diff': WorkVisualCompatTarget.diff,
};

/// Filters the native slash commands for [engineId] by fuzzy prefix and substring matching.
///
/// Already-visualized controls (`/model`, `/effort`, `/approvals`, `/ultra`,
/// `/skills`, `/agents`, `/diff`) are never returned.
List<WorkSlashCommand> filterWorkSlashCommands(String query, {String? engineId}) {
  final registry = workSlashCommandsForEngine(engineId);
  final normalized = query.trim().replaceFirst(RegExp(r'^/+'), '').toLowerCase();
  if (normalized.isEmpty) {
    return registry;
  }

  final scored = <({WorkSlashCommand cmd, int score, int order})>[];
  for (var i = 0; i < registry.length; i++) {
    final cmd = registry[i];
    final score = _matchScore(cmd, normalized);
    if (score >= 0) {
      scored.add((cmd: cmd, score: score, order: i));
    }
  }
  scored.sort((a, b) {
    final byScore = a.score.compareTo(b.score);
    return byScore != 0 ? byScore : a.order.compareTo(b.order);
  });
  return scored.map((e) => e.cmd).toList();
}

int _matchScore(WorkSlashCommand cmd, String q) {
  if (cmd.name == q) return 0;
  if (cmd.aliases.contains(q)) return 1;
  if (cmd.name.startsWith(q)) return 2;
  if (cmd.aliases.any((a) => a.startsWith(q))) return 3;
  if (cmd.name.contains(q)) return 4;
  if (cmd.aliases.any((a) => a.contains(q))) return 5;
  if (cmd.titleZh.toLowerCase().contains(q) || cmd.titleEn.toLowerCase().contains(q)) return 6;
  if (cmd.descriptionZh.toLowerCase().contains(q) || cmd.descriptionEn.toLowerCase().contains(q)) return 7;
  if (_isSubsequence(q, cmd.name)) return 8;
  if (cmd.aliases.any((a) => _isSubsequence(q, a))) return 9;
  return -1;
}

bool _isSubsequence(String needle, String haystack) {
  var ni = 0;
  for (var hi = 0; hi < haystack.length && ni < needle.length; hi++) {
    if (haystack.codeUnitAt(hi) == needle.codeUnitAt(ni)) {
      ni++;
    }
  }
  return ni == needle.length;
}

/// An alias like /sh must not consume the prefix of /shell while typing.
bool isCompleteWorkSlashCommand(String token, {String? engineId}) {
  if (!token.startsWith('/') || token.length < 2) return false;
  final name = token.substring(1).toLowerCase();
  final names = _visualCompatAliases.keys.followedBy(
    workSlashCommandsForEngine(engineId).expand((cmd) => [cmd.name, ...cmd.aliases]),
  );
  return names.contains(name) && !names.any((other) => other != name && other.startsWith(name));
}

/// Parses raw composer text starting with `'/'` into a typed invocation.
WorkSlashInvocation parseWorkSlashInput(String raw, {String? engineId}) {
  final trimmed = raw.trim();
  if (!trimmed.startsWith('/')) {
    return WorkSlashInvocation(kind: WorkSlashInvocationKind.skillOrPassthrough, commandName: '', args: trimmed);
  }
  final withoutSlash = trimmed.substring(1);
  if (withoutSlash.isEmpty) {
    return const WorkSlashInvocation(kind: WorkSlashInvocationKind.skillOrPassthrough, commandName: '', args: '');
  }
  final wsIdx = withoutSlash.indexOf(RegExp(r'\s'));
  final name = (wsIdx < 0 ? withoutSlash : withoutSlash.substring(0, wsIdx)).toLowerCase();
  final args = wsIdx < 0 ? '' : withoutSlash.substring(wsIdx + 1).trim();

  final visualTarget = _visualCompatAliases[name];
  if (visualTarget != null) {
    return WorkSlashInvocation(
      kind: WorkSlashInvocationKind.visualCompat,
      commandName: name,
      args: args,
      visualTarget: visualTarget,
    );
  }

  for (final cmd in workSlashCommandsForEngine(engineId)) {
    if (cmd.name == name || cmd.aliases.contains(name)) {
      return WorkSlashInvocation(
        kind: WorkSlashInvocationKind.nativeCommand,
        commandName: name,
        args: args,
        command: cmd,
      );
    }
  }

  return WorkSlashInvocation(kind: WorkSlashInvocationKind.skillOrPassthrough, commandName: name, args: args);
}
