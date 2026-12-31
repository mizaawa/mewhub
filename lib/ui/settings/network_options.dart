import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../core/i18n.dart';
import '../../core/net.dart';
import '../../data/network_settings.dart';
import '../../data/proxy_config.dart';
import '../../state/settings_store.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// Timeout and retry controls shared by the existing Network settings page.
class NetworkOptions extends StatelessWidget {
  const NetworkOptions({super.key});

  @override
  Widget build(BuildContext context) {
    final store = context.watch<SettingsStore>();
    final settings = store.value;
    final network = settings.network;
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    void update(NetworkSettings Function(NetworkSettings) change) =>
        store.update((s) => s.copyWith(network: change(s.network)));

    Widget valuePill(String label, {required bool enabled}) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
      decoration: BoxDecoration(
        color: (enabled ? scheme.primary : scheme.onSurfaceVariant).withValues(alpha: dark ? 0.18 : 0.10),
        borderRadius: MewRadius.rPill,
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelMedium?.copyWith(
          color: enabled ? scheme.primary : scheme.onSurfaceVariant,
          fontWeight: FontWeight.w700,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );

    Widget number({
      required IconData icon,
      required String title,
      required String description,
      required int value,
      required int min,
      required int max,
      required ValueChanged<int> onChanged,
      bool enabled = true,
      bool count = false,
    }) => ListTile(
      enabled: enabled,
      leading: IconBadge(icon, color: enabled ? null : scheme.onSurfaceVariant),
      title: Text(title),
      subtitle: Text(description),
      trailing: valuePill(count ? t('$value 次', '$value times') : t('$value 秒', '$value s'), enabled: enabled),
      onTap: !enabled
          ? null
          : () async {
              final result = await showDialog<int>(
                context: context,
                builder: (_) => _NumberDialog(title: title, value: value, min: min, max: max, count: count),
              );
              if (result != null && context.mounted) onChanged(result);
            },
    );

    return Column(
      children: [
        SettingsGroup(
          index: 1,
          title: t('请求超时', 'Request timeouts'),
          footer: t(
            '适用于本应用的 API 请求。响应超时按连续无数据的时间计算，持续输出不会被总时长截断；图片生成等专用请求保留各自的等待时间。',
            'Applies to API requests. The response timeout measures inactivity, not total generation time. Specialized requests such as image generation keep their own timeout.',
          ),
          children: [
            number(
              icon: Icons.lan_outlined,
              title: t('连接超时', 'Connection timeout'),
              description: t('建立网络连接的最长等待时间', 'Maximum wait to establish a connection'),
              value: network.connectTimeoutSeconds,
              min: 5,
              max: 120,
              onChanged: (v) => update((n) => n.copyWith(connectTimeoutSeconds: v)),
            ),
            number(
              icon: Icons.hourglass_bottom_rounded,
              title: t('响应超时', 'Response timeout'),
              description: t(
                '等待响应或流式输出停滞的最长时间；深度思考模型可适当调高',
                'Maximum wait for a response or stalled stream; increase for deep reasoning models',
              ),
              value: network.responseTimeoutSeconds,
              min: 10,
              max: 1800,
              onChanged: (v) => update((n) => n.copyWith(responseTimeoutSeconds: v)),
            ),
          ],
        ),
        SettingsGroup(
          index: 2,
          title: t('失败自动重试', 'Automatic retries'),
          footer: t(
            '仅重试聊天生成中尚未收到内容的临时故障。已收到内容、鉴权失败或请求参数错误时不自动重发；点击停止会同时取消重试等待。',
            'Retries chat generation only before any content arrives. Partial replies, authentication failures and invalid requests are not replayed. Stop also cancels the retry wait.',
          ),
          children: [
            SwitchListTile(
              secondary: const IconBadge(Icons.replay_rounded),
              title: Text(t('失败自动重试', 'Auto retry')),
              subtitle: Text(
                settings.autoRetry && network.maxRetries > 0
                    ? t('失败后最多重试 ${network.maxRetries} 次', 'Up to ${network.maxRetries} retries after failure')
                    : t('失败后直接显示错误', 'Show the error immediately after failure'),
              ),
              value: settings.autoRetry,
              onChanged: (v) => store.update((s) => s.copyWith(autoRetry: v)),
            ),
            number(
              icon: Icons.repeat_rounded,
              title: t('最大重试次数', 'Maximum retries'),
              description: t('不含首次请求；设为 0 时不重试', 'Excludes the initial request; 0 disables retries'),
              value: network.maxRetries,
              min: 0,
              max: 20,
              count: true,
              enabled: settings.autoRetry,
              onChanged: (v) => update((n) => n.copyWith(maxRetries: v)),
            ),
            number(
              icon: Icons.timer_outlined,
              title: t('初始重试间隔', 'Initial retry delay'),
              description: t('首次失败后等待多久再试', 'Wait before the first retry'),
              value: network.retryDelaySeconds,
              min: 1,
              max: 60,
              enabled: settings.autoRetry,
              onChanged: (v) => update((n) => n.copyWith(retryDelaySeconds: v)),
            ),
            ExpansionTile(
              leading: const IconBadge(Icons.tune_rounded),
              shape: const Border(),
              collapsedShape: const Border(),
              title: Text(t('更多重试设置', 'More retry options')),
              children: [
                SwitchListTile(
                  title: Text(t('逐步延长重试间隔', 'Exponential backoff')),
                  subtitle: Text(t('每次失败后间隔翻倍，减少持续请求', 'Double the delay after each failure')),
                  value: network.exponentialBackoff,
                  onChanged: settings.autoRetry ? (v) => update((n) => n.copyWith(exponentialBackoff: v)) : null,
                ),
                number(
                  icon: Icons.av_timer_rounded,
                  title: t('单次等待上限', 'Maximum retry delay'),
                  description: t('限制每次重试前的等待时间', 'Limit the wait before each retry'),
                  value: network.maxRetryDelaySeconds,
                  min: network.retryDelaySeconds,
                  max: 300,
                  enabled: settings.autoRetry,
                  onChanged: (v) => update((n) => n.copyWith(maxRetryDelaySeconds: v)),
                ),
                SwitchListTile(
                  title: Text(t('限流时重试（429）', 'Retry rate limits (429)')),
                  value: network.retryOnRateLimit,
                  onChanged: settings.autoRetry ? (v) => update((n) => n.copyWith(retryOnRateLimit: v)) : null,
                ),
                SwitchListTile(
                  title: Text(t('服务器错误时重试（5xx）', 'Retry server errors (5xx)')),
                  value: network.retryOnServerError,
                  onChanged: settings.autoRetry ? (v) => update((n) => n.copyWith(retryOnServerError: v)) : null,
                ),
                SwitchListTile(
                  title: Text(t('遵循服务器建议等待时间', 'Respect Retry-After')),
                  subtitle: Text(
                    t('服务器要求等待超过上限时直接显示错误', 'Show the error if the server asks to wait longer than your limit'),
                  ),
                  value: network.respectRetryAfter,
                  onChanged: settings.autoRetry ? (v) => update((n) => n.copyWith(respectRetryAfter: v)) : null,
                ),
              ],
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
          child: OutlinedButton.icon(
            icon: const Icon(Icons.restore_rounded, size: 18),
            label: Text(t('恢复超时与重试默认设置', 'Reset timeouts and retries')),
            onPressed: () async {
              if (await confirm(
                context,
                t('恢复默认设置？', 'Restore defaults?'),
                message: t(
                  '连接 30 秒、响应 120 秒、最多重试 5 次。代理和 User-Agent 保持不变。',
                  '30 s connection, 120 s response, up to 5 retries. Proxy and User-Agent stay unchanged.',
                ),
              )) {
                store.update((s) => s.copyWith(autoRetry: true, network: const NetworkSettings()));
              }
            },
          ),
        ),
      ],
    );
  }
}

class _NumberDialog extends StatefulWidget {
  const _NumberDialog({
    required this.title,
    required this.value,
    required this.min,
    required this.max,
    required this.count,
  });
  final String title;
  final int value;
  final int min;
  final int max;
  final bool count;

  @override
  State<_NumberDialog> createState() => _NumberDialogState();
}

class _NumberDialogState extends State<_NumberDialog> {
  final _form = GlobalKey<FormState>();
  late final _controller = TextEditingController(text: '${widget.value}');

  void _save() {
    if (_form.currentState!.validate()) Navigator.pop(context, int.parse(_controller.text));
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: Form(
      key: _form,
      child: TextFormField(
        controller: _controller,
        autofocus: false,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
        decoration: InputDecoration(
          suffixText: widget.count ? t('次', 'times') : t('秒', 'seconds'),
          helperText: t('范围：${widget.min}–${widget.max}', 'Range: ${widget.min}–${widget.max}'),
        ),
        validator: (text) {
          final value = int.tryParse(text ?? '');
          return value == null || value < widget.min || value > widget.max
              ? t('请输入 ${widget.min}–${widget.max} 之间的整数', 'Enter an integer from ${widget.min} to ${widget.max}')
              : null;
        },
        onFieldSubmitted: (_) => _save(),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(t('取消', 'Cancel'))),
      FilledButton(onPressed: _save, child: Text(t('保存', 'Save'))),
    ],
  );
}

/// Compact pill badge showing a proxy protocol (`HTTP`, `HTTPS`, `SOCKS5`,
/// `SOCKS5H`, `SOCKS4`). Reusable across proxy lists and client proxy pickers.
class ProxyProtocolBadge extends StatelessWidget {
  const ProxyProtocolBadge({super.key, required this.protocol, this.schemeLabel, this.compact = true});

  final ProxyProtocol protocol;
  final String? schemeLabel;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final accent = switch (protocol) {
      ProxyProtocol.socks5 => scheme.tertiary,
      ProxyProtocol.https => mew.success,
      ProxyProtocol.socks4 => scheme.secondary,
      ProxyProtocol.http => scheme.primary,
    };
    final label = (schemeLabel != null && schemeLabel!.trim().isNotEmpty) ? schemeLabel!.trim() : protocol.label;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: compact ? 7 : 9, vertical: compact ? 2 : 3),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: dark ? 0.22 : 0.12),
        borderRadius: MewRadius.rPill,
        border: Border.all(color: accent.withValues(alpha: dark ? 0.42 : 0.28), width: 0.75),
      ),
      child: Text(
        label,
        maxLines: 1,
        softWrap: false,
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: accent, fontSize: compact ? 10.5 : 11.5, fontWeight: FontWeight.w700, letterSpacing: 0.2),
      ),
    );
  }
}

/// Sleek, zero-overflow segmented protocol picker for selecting HTTP / SOCKS5
/// (or full HTTP / SOCKS5 / HTTPS / SOCKS4) across client proxy forms.
class ProxyProtocolSelector extends StatelessWidget {
  const ProxyProtocolSelector({
    super.key,
    required this.value,
    required this.onChanged,
    this.protocols = const [ProxyProtocol.http, ProxyProtocol.socks5],
    this.enabled = true,
    this.compact = false,
  });

  final ProxyProtocol value;
  final ValueChanged<ProxyProtocol> onChanged;
  final List<ProxyProtocol> protocols;
  final bool enabled;
  final bool compact;

  IconData _iconFor(ProxyProtocol protocol) => switch (protocol) {
    ProxyProtocol.http => Icons.http_rounded,
    ProxyProtocol.https => Icons.lock_outline_rounded,
    ProxyProtocol.socks5 => Icons.vpn_lock_outlined,
    ProxyProtocol.socks4 => Icons.router_outlined,
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final reduce = MediaQuery.of(context).disableAnimations;
    final showIcons = protocols.length <= 2 || !compact;

    return Opacity(
      opacity: enabled ? 1.0 : 0.55,
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(
          color: dark ? scheme.surfaceContainerHigh : scheme.surfaceContainerHighest.withValues(alpha: 0.65),
          borderRadius: MewRadius.rMd,
          border: Border.all(color: mew.cardBorder, width: 0.75),
        ),
        child: Row(
          children: [
            for (final protocol in protocols)
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 1),
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      key: ValueKey('proxy-protocol-${protocol.name}'),
                      borderRadius: MewRadius.rSm,
                      onTap: enabled ? () => onChanged(protocol) : null,
                      child: AnimatedContainer(
                        duration: reduce ? Duration.zero : const Duration(milliseconds: 160),
                        curve: Curves.easeOutCubic,
                        padding: EdgeInsets.symmetric(
                          horizontal: protocols.length > 2 ? 4 : 8,
                          vertical: compact ? 6 : 8,
                        ),
                        decoration: BoxDecoration(
                          color: protocol == value
                              ? (dark ? scheme.primaryContainer.withValues(alpha: 0.90) : scheme.surface)
                              : Colors.transparent,
                          borderRadius: MewRadius.rSm,
                          border: protocol == value
                              ? Border.all(color: scheme.primary.withValues(alpha: dark ? 0.45 : 0.28), width: 0.85)
                              : null,
                        ),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              if (showIcons) ...[
                                Icon(
                                  _iconFor(protocol),
                                  size: compact ? 14 : 15,
                                  color: protocol == value ? scheme.primary : scheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: 4),
                              ],
                              Text(
                                protocol.label,
                                maxLines: 1,
                                softWrap: false,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: protocol == value
                                      ? (dark ? scheme.onPrimaryContainer : scheme.primary)
                                      : scheme.onSurfaceVariant,
                                  fontWeight: protocol == value ? FontWeight.w700 : FontWeight.w500,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Reusable inline HTTP / SOCKS5 client proxy input block with protocol
/// selector, smart default port hints (`1080` for SOCKS5 vs `7890` for HTTP),
/// validation error display, and optional saved proxy quick chips.
class ClientProxyInputSection extends StatelessWidget {
  const ClientProxyInputSection({
    super.key,
    required this.protocol,
    required this.onProtocolChanged,
    required this.controller,
    required this.onChanged,
    this.fieldKey,
    this.enabled = true,
    this.labelText,
    this.errorText,
    this.helperText,
    this.savedProxies = const [],
    this.onSelectSavedProxy,
    this.protocols = const [ProxyProtocol.http, ProxyProtocol.socks5],
  });

  final ProxyProtocol protocol;
  final ValueChanged<ProxyProtocol> onProtocolChanged;
  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final Key? fieldKey;
  final bool enabled;
  final String? labelText;
  final String? errorText;
  final String? helperText;
  final List<ProxyConfig> savedProxies;
  final ValueChanged<ProxyConfig>? onSelectSavedProxy;
  final List<ProxyProtocol> protocols;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final defaultPortHint = protocol.suggestedPort;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                labelText ?? t('客户端连接代理（可选）', 'Client connection proxy (optional)'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              t('默认端口 :$defaultPortHint', 'Default :$defaultPortHint'),
              style: theme.textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        ProxyProtocolSelector(
          value: protocol,
          protocols: protocols,
          enabled: enabled,
          compact: true,
          onChanged: onProtocolChanged,
        ),
        const SizedBox(height: 8),
        TextField(
          key: fieldKey,
          controller: controller,
          enabled: enabled,
          autocorrect: false,
          keyboardType: TextInputType.url,
          decoration: InputDecoration(
            isDense: true,
            labelText: t('${protocol.label} 代理地址', '${protocol.label} proxy URL'),
            hintText: protocol.exampleUrl,
            prefixIcon: Icon(protocol.isSocks5 ? Icons.vpn_lock_outlined : Icons.alt_route_rounded, size: 18),
            suffixIcon: controller.text.trim().isNotEmpty && enabled
                ? IconButton(
                    tooltip: t('清空', 'Clear'),
                    icon: const Icon(Icons.close_rounded, size: 17),
                    onPressed: () {
                      controller.clear();
                      onChanged('');
                    },
                  )
                : null,
            errorText: errorText,
          ),
          onChanged: onChanged,
        ),
        if (savedProxies.isNotEmpty && onSelectSavedProxy != null) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final p in savedProxies)
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  avatar: Icon(p.isSocks5 ? Icons.vpn_lock_outlined : Icons.http_rounded, size: 14),
                  label: Text('${p.schemeLabel} · ${p.displayName}', maxLines: 1, overflow: TextOverflow.ellipsis),
                  onPressed: enabled ? () => onSelectSavedProxy!(p) : null,
                ),
            ],
          ),
        ],
        if (helperText != null && helperText!.trim().isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(helperText!, style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35)),
        ],
      ],
    );
  }
}

/// Opens the reusable modal bottom sheet for creating or editing a [ProxyConfig]
/// with first-class HTTP / SOCKS5 (and HTTPS / SOCKS4) protocol selection,
/// optional username/password fields, `socks5h://` remote DNS toggle, and live
/// connection testing.
Future<ProxyConfig?> showProxyEditorSheet(
  BuildContext context, {
  ProxyConfig? existing,
  ProxyProtocol initialProtocol = ProxyProtocol.http,
  String? title,
  bool showTestButton = true,
  String probeTargetHost = 'example.com',
  int probeTargetPort = 443,
}) => showModalBottomSheet<ProxyConfig>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (_) => ProxyEditorSheet(
    existing: existing,
    initialProtocol: initialProtocol,
    title: title,
    showTestButton: showTestButton,
    probeTargetHost: probeTargetHost,
    probeTargetPort: probeTargetPort,
  ),
);

/// Modal editor body used by [showProxyEditorSheet] (and embeddable directly).
class ProxyEditorSheet extends StatefulWidget {
  const ProxyEditorSheet({
    super.key,
    this.existing,
    this.initialProtocol = ProxyProtocol.http,
    this.title,
    this.showTestButton = true,
    this.probeTargetHost = 'example.com',
    this.probeTargetPort = 443,
  });

  final ProxyConfig? existing;
  final ProxyProtocol initialProtocol;
  final String? title;
  final bool showTestButton;
  final String probeTargetHost;
  final int probeTargetPort;

  @override
  State<ProxyEditorSheet> createState() => _ProxyEditorSheetState();
}

class _ProxyEditorSheetState extends State<ProxyEditorSheet> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _name = TextEditingController(text: widget.existing?.name ?? '');
  late final TextEditingController _url = TextEditingController(text: widget.existing?.url ?? '');
  late final TextEditingController _username = TextEditingController();
  late final TextEditingController _password = TextEditingController();

  late ProxyProtocol _protocol;
  bool _socks5RemoteDns = false;
  bool _authExpanded = false;
  bool _obscurePassword = true;
  bool _syncing = false;
  bool _testing = false;
  String? _probeMessage;
  bool _probeSuccess = false;

  @override
  void initState() {
    super.initState();
    final initialUrl = widget.existing?.url.trim() ?? '';
    final parsed = initialUrl.isEmpty ? null : ProxyEndpoint.tryParse(initialUrl);
    _protocol =
        parsed?.protocol ??
        (initialUrl.isEmpty
            ? widget.initialProtocol
            : ProxyEndpoint.detectProtocol(initialUrl, fallback: widget.initialProtocol));
    _socks5RemoteDns = parsed?.effectiveScheme == 'socks5h';
    if (parsed != null && parsed.hasCredentials) {
      _username.text = parsed.username;
      _password.text = parsed.password;
      _authExpanded = true;
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  ProxyEndpoint _resolveValidatedEndpoint(String rawUrl) {
    final base = ProxyEndpoint.parse(rawUrl, defaultProtocol: _protocol);
    final user = _username.text.trim();
    final pass = _password.text;
    final hasFieldCreds = user.isNotEmpty || pass.isNotEmpty;
    final desiredScheme = base.protocol == ProxyProtocol.socks5 && _socks5RemoteDns ? 'socks5h' : base.effectiveScheme;
    if (hasFieldCreds || desiredScheme != base.effectiveScheme) {
      return ProxyEndpoint.build(
        protocol: base.protocol,
        host: base.host,
        port: base.port,
        username: hasFieldCreds ? user : base.username,
        password: hasFieldCreds ? pass : base.password,
        scheme: desiredScheme,
      );
    }
    return base;
  }

  void _selectProtocol(ProxyProtocol next) {
    if (_syncing) return;
    final current = _url.text.trim();
    setState(() {
      _protocol = next;
      if (next != ProxyProtocol.socks5) _socks5RemoteDns = false;
      _probeMessage = null;
      if (current.isNotEmpty) {
        final rewritten = ProxyEndpoint.rewriteScheme(
          current,
          next,
          swapSuggestedPort: true,
          remoteDns: next == ProxyProtocol.socks5 ? _socks5RemoteDns : null,
        );
        _syncing = true;
        _url.value = TextEditingValue(
          text: rewritten,
          selection: TextSelection.collapsed(offset: rewritten.length),
        );
        _syncing = false;
      }
    });
  }

  void _toggleSocks5RemoteDns(bool remoteDns) {
    setState(() {
      _socks5RemoteDns = remoteDns;
      _probeMessage = null;
      final current = _url.text.trim();
      if (current.isNotEmpty && _protocol == ProxyProtocol.socks5) {
        final rewritten = ProxyEndpoint.rewriteScheme(current, ProxyProtocol.socks5, remoteDns: remoteDns);
        _syncing = true;
        _url.value = TextEditingValue(
          text: rewritten,
          selection: TextSelection.collapsed(offset: rewritten.length),
        );
        _syncing = false;
      }
    });
  }

  void _onUrlChanged(String value) {
    if (_syncing) return;
    final trimmed = value.trim();
    final detected = trimmed.contains('://') ? ProxyEndpoint.detectProtocol(trimmed, fallback: _protocol) : _protocol;
    final parsed = trimmed.isEmpty ? null : ProxyEndpoint.tryParse(trimmed, defaultProtocol: detected);
    setState(() {
      _protocol = detected;
      _probeMessage = null;
      if (trimmed.toLowerCase().startsWith('socks5h://')) {
        _socks5RemoteDns = true;
      } else if (trimmed.toLowerCase().startsWith('socks5://')) {
        _socks5RemoteDns = false;
      }
      if (parsed != null && trimmed.contains('@')) {
        _syncing = true;
        _username.text = parsed.username;
        _password.text = parsed.password;
        if (parsed.hasCredentials) _authExpanded = true;
        _syncing = false;
      }
    });
  }

  void _onAuthChanged() {
    if (_syncing) return;
    final raw = _url.text.trim();
    setState(() => _probeMessage = null);
    if (raw.isEmpty) return;
    final parsed = ProxyEndpoint.tryParse(raw, defaultProtocol: _protocol);
    if (parsed == null) return;
    final user = _username.text.trim();
    final pass = _password.text;
    if (parsed.protocol == ProxyProtocol.socks5 && user.isEmpty && pass.isNotEmpty) return;
    final updated = ProxyEndpoint(
      protocol: parsed.protocol,
      host: parsed.host,
      port: parsed.port,
      username: user,
      password: pass,
      scheme: parsed.protocol == ProxyProtocol.socks5 && _socks5RemoteDns ? 'socks5h' : parsed.effectiveScheme,
    ).toUrl();
    _syncing = true;
    _url.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: updated.length),
    );
    _syncing = false;
  }

  Future<void> _testConnection() async {
    if (_testing) return;
    if (!_formKey.currentState!.validate()) return;
    final ProxyEndpoint endpoint;
    try {
      endpoint = _resolveValidatedEndpoint(_url.text);
    } on FormatException catch (e) {
      setState(() {
        _probeSuccess = false;
        _probeMessage = e.message;
      });
      return;
    }
    setState(() {
      _testing = true;
      _probeMessage = null;
    });
    try {
      final elapsed = await Net.probeProxy(
        endpoint.toUrl(),
        targetHost: widget.probeTargetHost,
        targetPort: widget.probeTargetPort,
      );
      if (!mounted) return;
      setState(() {
        _testing = false;
        _probeSuccess = true;
        _probeMessage = t('连接成功 · ${elapsed.inMilliseconds} ms', 'Connected · ${elapsed.inMilliseconds} ms');
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _testing = false;
        _probeSuccess = false;
        _probeMessage = t('连接失败：$error', 'Connection failed: $error');
      });
    }
  }

  void _save() {
    if (!_formKey.currentState!.validate()) return;
    final endpoint = _resolveValidatedEndpoint(_url.text);
    final url = endpoint.toUrl();
    final name = _name.text.trim();
    Navigator.pop(context, widget.existing?.copyWith(name: name, url: url) ?? ProxyConfig(name: name, url: url));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final heading = widget.title ?? (widget.existing == null ? t('添加代理', 'Add proxy') : t('编辑代理', 'Edit proxy'));

    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20, 16, 20, MediaQuery.viewInsetsOf(context).bottom + 20),
      child: Form(
        key: _formKey,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(heading, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.titleLarge),
                ),
                const SizedBox(width: 8),
                ProxyProtocolBadge(
                  protocol: _protocol,
                  schemeLabel: _protocol == ProxyProtocol.socks5 && _socks5RemoteDns ? 'SOCKS5H' : _protocol.label,
                  compact: false,
                ),
              ],
            ),
            const SizedBox(height: 14),
            Text(
              t('代理协议', 'Proxy protocol'),
              style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            ProxyProtocolSelector(
              key: const ValueKey('proxy-protocol-selector'),
              value: _protocol,
              protocols: const [ProxyProtocol.http, ProxyProtocol.socks5, ProxyProtocol.https, ProxyProtocol.socks4],
              compact: true,
              onChanged: _selectProtocol,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _name,
              textCapitalization: TextCapitalization.words,
              decoration: InputDecoration(
                labelText: t('名称（可选）', 'Name (optional)'),
                hintText: t('例如：东京节点 / 本地 SOCKS5', 'For example, Tokyo / Local SOCKS5'),
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              key: const ValueKey('proxy-editor-url-field'),
              controller: _url,
              keyboardType: TextInputType.url,
              autocorrect: false,
              onChanged: _onUrlChanged,
              decoration: InputDecoration(
                labelText: t('代理地址', 'Proxy URL'),
                hintText: _protocol == ProxyProtocol.socks5 && _socks5RemoteDns
                    ? 'socks5h://127.0.0.1:1080'
                    : _protocol.exampleUrl,
                helperText: t(
                  '支持直接输入 host:port（${_protocol.label} 建议端口 :${_protocol.suggestedPort}）或完整 URL',
                  'Enter host:port (suggested ${_protocol.label} port :${_protocol.suggestedPort}) or full URL',
                ),
                helperMaxLines: 2,
              ),
              validator: (value) {
                try {
                  _resolveValidatedEndpoint(value ?? '');
                  return null;
                } catch (error) {
                  return '$error'.replaceFirst('FormatException: ', '');
                }
              },
            ),
            if (_protocol == ProxyProtocol.socks5) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLow,
                  borderRadius: MewRadius.rMd,
                  border: Border.all(color: mew.cardBorder, width: 0.75),
                ),
                child: Row(
                  children: [
                    Icon(Icons.dns_outlined, size: 17, color: scheme.tertiary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        t('远端 DNS 解析（socks5h://）', 'Remote DNS resolution (socks5h://)'),
                        style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w500),
                      ),
                    ),
                    Switch.adaptive(
                      key: const ValueKey('proxy-socks5h-toggle'),
                      value: _socks5RemoteDns,
                      onChanged: _toggleSocks5RemoteDns,
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 8),
            InkWell(
              key: const ValueKey('proxy-auth-toggle'),
              borderRadius: MewRadius.rSm,
              onTap: () => setState(() => _authExpanded = !_authExpanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
                child: Row(
                  children: [
                    Icon(Icons.key_outlined, size: 16, color: scheme.onSurfaceVariant),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        t('认证凭据（可选）', 'Authentication (optional)'),
                        style: theme.textTheme.labelLarge?.copyWith(color: scheme.onSurfaceVariant),
                      ),
                    ),
                    Icon(
                      _authExpanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                      size: 18,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
            ),
            if (_authExpanded) ...[
              const SizedBox(height: 6),
              LayoutBuilder(
                builder: (context, constraints) {
                  final userField = TextFormField(
                    key: const ValueKey('proxy-editor-username-field'),
                    controller: _username,
                    autocorrect: false,
                    enableSuggestions: false,
                    onChanged: (_) => _onAuthChanged(),
                    decoration: InputDecoration(isDense: true, labelText: t('用户名', 'Username')),
                  );
                  final passField = TextFormField(
                    key: const ValueKey('proxy-editor-password-field'),
                    controller: _password,
                    autocorrect: false,
                    enableSuggestions: false,
                    obscureText: _obscurePassword,
                    onChanged: (_) => _onAuthChanged(),
                    decoration: InputDecoration(
                      isDense: true,
                      labelText: t('密码', 'Password'),
                      suffixIcon: IconButton(
                        tooltip: _obscurePassword ? t('显示', 'Show') : t('隐藏', 'Hide'),
                        icon: Icon(
                          _obscurePassword ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                          size: 18,
                        ),
                        onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                      ),
                    ),
                  );
                  if (constraints.maxWidth >= 340) {
                    return Row(
                      children: [
                        Expanded(child: userField),
                        const SizedBox(width: 10),
                        Expanded(child: passField),
                      ],
                    );
                  }
                  return Column(children: [userField, const SizedBox(height: 10), passField]);
                },
              ),
            ],
            if (_probeMessage != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: (_probeSuccess ? mew.success : scheme.error).withValues(alpha: dark ? 0.18 : 0.10),
                  borderRadius: MewRadius.rSm,
                  border: Border.all(
                    color: (_probeSuccess ? mew.success : scheme.error).withValues(alpha: 0.35),
                    width: 0.75,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      _probeSuccess ? Icons.check_circle_outline_rounded : Icons.error_outline_rounded,
                      size: 16,
                      color: _probeSuccess ? mew.success : scheme.error,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _probeMessage!,
                        style: theme.textTheme.bodySmall?.copyWith(color: _probeSuccess ? mew.success : scheme.error),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 16),
            if (widget.showTestButton)
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const ValueKey('proxy-editor-test-btn'),
                      onPressed: _testing ? null : _testConnection,
                      icon: _testing
                          ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.wifi_tethering_rounded, size: 17),
                      label: Text(
                        _testing ? t('测试中…', 'Testing…') : t('测试连接', 'Test'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      key: const ValueKey('proxy-editor-save-btn'),
                      onPressed: _save,
                      child: Text(t('保存', 'Save')),
                    ),
                  ),
                ],
              )
            else
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  key: const ValueKey('proxy-editor-save-btn'),
                  onPressed: _save,
                  child: Text(t('保存', 'Save')),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
