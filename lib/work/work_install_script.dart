import 'work_models.dart';

/// Constants and command builders for deploying the MewHub Work Daemon
/// (`mewhubd`) on a remote Linux/macOS/WSL2 server directly from the in-app
/// setup screen.
const repoUrl = 'https://github.com/mizaawa/mewhub';
const tutorialUrl = 'https://github.com/mizaawa/mewhub/blob/main/docs/work-mode.md';
const releasesUrl = 'https://github.com/mizaawa/mewhub/releases';
const installScriptUrl = 'https://github.com/mizaawa/mewhub/releases/latest/download/install-work.sh';
const workPackManifestUrl = 'https://github.com/mizaawa/mewhub/releases/latest/download/workpack-manifest.json';

/// Preset download mirror entry shown in the setup sheet.
class WorkMirrorPreset {
  const WorkMirrorPreset({required this.id, required this.labelZh, required this.labelEn, required this.prefix});

  final String id;
  final String labelZh;
  final String labelEn;
  final String prefix;
}

/// Curated mirror presets for users deploying on servers with restricted GitHub access.
const workMirrorPresets = <WorkMirrorPreset>[
  WorkMirrorPreset(id: 'direct', labelZh: 'GitHub 直连（默认）', labelEn: 'GitHub Direct (Default)', prefix: ''),
  WorkMirrorPreset(id: 'ghfast', labelZh: 'GHFast 镜像加速', labelEn: 'GHFast Mirror', prefix: 'https://ghfast.top/'),
  WorkMirrorPreset(id: 'ghproxy', labelZh: 'GHProxy 镜像加速', labelEn: 'GHProxy Mirror', prefix: 'https://gh-proxy.com/'),
];

/// Builds a ready-to-paste `curl -fsSL ... | bash -s -- ...` one-line server
/// installation command.
///
/// When [mirrorPrefix] is provided (e.g. `'https://ghfast.top/'`), both the
/// bootstrap script download URL and `--mirror` flag passed to `install-work.sh`
/// automatically apply the mirror prefix.
///
/// For backward compatibility with existing scripts and tests, `--agent codex`
/// is omitted unless [includeAgentFlag] is `true`. When [agent] is
/// [WorkDeployAgent.claude] or [WorkDeployAgent.opencode], `--agent <wire>` is
/// always emitted and [port] defaults to [WorkDeployAgent.defaultPort] (`8445`
/// / `8447`).
String buildInstallCommand({
  WorkDeployAgent agent = WorkDeployAgent.codex,
  int? port,
  String? domain,
  String? mirrorPrefix,
  bool withDocker = false,
  bool withDevTools = false,
  String? channel,
  bool nonInteractive = false,
  bool includeAgentFlag = false,
}) {
  final normalizedMirror = _normalizeMirrorPrefix(mirrorPrefix);
  final scriptUrl = normalizedMirror.isEmpty ? installScriptUrl : '$normalizedMirror$installScriptUrl';
  final effectivePort = (port != null && port > 0) ? port : agent.defaultPort;

  final args = <String>[];
  if (agent != WorkDeployAgent.codex || includeAgentFlag) {
    args.add('--agent ${agent.wire}');
  }
  args.add('--port $effectivePort');

  final cleanDomain = domain?.trim() ?? '';
  if (cleanDomain.isNotEmpty) {
    args.add('--domain ${_shellQuote(cleanDomain)}');
  }
  if (normalizedMirror.isNotEmpty) {
    args.add('--mirror ${_shellQuote(normalizedMirror)}');
  }
  final cleanChannel = channel?.trim().toLowerCase() ?? '';
  if (cleanChannel.isNotEmpty && cleanChannel != 'stable') {
    args.add('--channel ${_shellQuote(cleanChannel)}');
  }
  if (withDocker) {
    args.add('--with-docker');
  }
  if (withDevTools) {
    args.add('--with-dev-tools');
  }
  if (nonInteractive) {
    args.add('--non-interactive');
  }

  return 'curl -fsSL ${_shellQuote(scriptUrl)} | bash -s -- ${args.join(' ')}';
}

/// Builds an offline / air-gapped installation command using a pre-downloaded
/// `MewHub-WorkPack-*.tar.gz` bundle uploaded to the server.
String buildOfflineInstallCommand({
  WorkDeployAgent agent = WorkDeployAgent.codex,
  String bundlePath = './MewHub-WorkPack.tar.gz',
  int? port,
  String? domain,
  bool withDocker = false,
  bool withDevTools = false,
  bool includeAgentFlag = false,
}) {
  final effectivePort = (port != null && port > 0) ? port : agent.defaultPort;
  final args = <String>[
    if (agent != WorkDeployAgent.codex || includeAgentFlag) '--agent ${agent.wire}',
    '--bundle ${_shellQuote(bundlePath.trim().isEmpty ? './MewHub-WorkPack.tar.gz' : bundlePath.trim())}',
    '--port $effectivePort',
  ];
  final cleanDomain = domain?.trim() ?? '';
  if (cleanDomain.isNotEmpty) {
    args.add('--domain ${_shellQuote(cleanDomain)}');
  }
  if (withDocker) args.add('--with-docker');
  if (withDevTools) args.add('--with-dev-tools');
  return 'bash ./install-work.sh ${args.join(' ')}';
}

/// Concise embedded deployment summary displayed inside the App setup sheet.
String buildSetupGuideSummary({bool zh = true, WorkDeployAgent? agent}) {
  final agentLabelZh = agent == null ? 'Codex CLI、Claude Code 与 OpenCode' : agent.displayName;
  final agentLabelEn = agent == null ? 'Codex CLI, Claude Code & OpenCode' : agent.displayName;
  final portHintZh = agent == null
      ? '（Codex CLI 默认 :8443，Claude Code 默认 :8445，OpenCode 默认 :8447）'
      : '（默认端口 :${agent.defaultPort}）';
  final portHintEn = agent == null
      ? ' (Codex CLI defaults to :8443, Claude Code defaults to :8445, OpenCode defaults to :8447)'
      : ' (default port :${agent.defaultPort})';
  if (zh) {
    return '''1. 在你的 Linux / macOS / WSL2 服务器 SSH 终端中粘贴并运行上方一键安装命令$portHintZh。
2. 安装脚本会自动检测并安装缺失的 Git 与运行依赖，并从 GitHub Release 下载统一拓展包（内置 mewhubd 与 $agentLabelZh）。
3. 安装完成后，终端会输出「服务器地址」「访问密钥（mew_live_...）」「证书短指纹」以及配对二维码。
4. 在本页面点击「扫码配对」或手动填写地址与密钥，核对证书指纹后即可安全连接并选择性同步本地模型配置。
5. 如需防火墙放行、Nginx/Caddy 反代、Docker 隔离、国内镜像或离线升级说明，请点击打开 GitHub 完整教程。''';
  }
  return '''1. Paste and run the one-line install command above in your Linux / macOS / WSL2 server SSH terminal$portHintEn.
2. The script automatically detects and installs missing Git and runtime tools, then fetches the unified GitHub Release WorkPack (mewhubd + $agentLabelEn).
3. Once finished, the terminal prints the server address, high-entropy access secret (mew_live_...), short TLS fingerprint, and pairing QR code.
4. Scan the QR code here or enter the address and secret manually, verify the certificate fingerprint, and choose which local providers to sync.
5. Open the GitHub tutorial for firewall rules, reverse proxies, Docker isolation, mirror acceleration, and offline updates.''';
}

/// Common `mewhubctl` server management commands for quick copy inside the app.
String buildManagementCommandsCheatSheet({WorkDeployAgent agent = WorkDeployAgent.codex}) {
  return switch (agent) {
    WorkDeployAgent.claude =>
      '''# Alias: mewhubctl-claude is equivalent to: mewhubctl --agent claude
# View Claude Code daemon status & connection info
mewhubctl --agent claude status

# Print Claude Code pairing QR code & access info again
mewhubctl --agent claude pair

# Run environment diagnostics (git, bwrap, AppArmor, Node/Claude, RAM/disk)
mewhubctl --agent claude doctor

# Upgrade or roll back the remote WorkPack
mewhubctl --agent claude upgrade
mewhubctl --agent claude rollback

# Rotate access secret or list/revoke paired devices
mewhubctl --agent claude key rotate
mewhubctl --agent claude devices list''',
    WorkDeployAgent.opencode =>
      '''# Alias: mewhubctl-opencode is equivalent to: mewhubctl --agent opencode
# View OpenCode daemon status & connection info
mewhubctl --agent opencode status

# Print OpenCode pairing QR code & access info again
mewhubctl --agent opencode pair

# Run environment diagnostics (git, bwrap, AppArmor, Node/OpenCode, RAM/disk)
mewhubctl --agent opencode doctor

# Upgrade or roll back the remote WorkPack
mewhubctl --agent opencode upgrade
mewhubctl --agent opencode rollback

# Rotate access secret or list/revoke paired devices
mewhubctl --agent opencode key rotate
mewhubctl --agent opencode devices list''',
    WorkDeployAgent.codex =>
      '''# View daemon status & connection info
mewhubctl status

# Print pairing QR code & access info again
mewhubctl pair

# Run environment diagnostics (git, bwrap, AppArmor, RAM/disk)
mewhubctl doctor

# Upgrade or roll back the remote WorkPack
mewhubctl upgrade
mewhubctl rollback

# Rotate access secret or list/revoke paired devices
mewhubctl key rotate
mewhubctl devices list''',
  };
}

String _normalizeMirrorPrefix(String? raw) {
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isEmpty) return '';
  return trimmed.endsWith('/') ? trimmed : '$trimmed/';
}

String _shellQuote(String value) {
  if (RegExp(r'^[A-Za-z0-9_./:@%+=,-]+$').hasMatch(value)) {
    return value;
  }
  return "'${value.replaceAll("'", "'\"'\"'")}'";
}
