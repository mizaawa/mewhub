import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../../core/i18n.dart';
import '../../../core/net.dart';
import '../../../data/proxy_config.dart';
import '../../../data/settings.dart';
import '../../../state/settings_store.dart';
import '../../../work/work.dart';
import '../../settings/network_options.dart';
import '../../theme.dart';
import '../../widgets/common.dart';
import '../../widgets/motion.dart';
import 'node_settings_shared.dart';

enum _NodeProxyMode { auto, direct, http, socks5 }

/// Dedicated secondary sub-page for configuring a Cloud Server Node's Client
/// Connection Proxy with first-class Auto, Direct, HTTP/HTTPS, and SOCKS5 /
/// SOCKS5h support plus quick selection from saved proxies and live hot-swap.
class NodeProxySettingsPage extends StatefulWidget {
  const NodeProxySettingsPage({super.key, required this.nodeId});

  final String nodeId;

  @override
  State<NodeProxySettingsPage> createState() => _NodeProxySettingsPageState();
}

class _NodeProxySettingsPageState extends State<NodeProxySettingsPage> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _hostCtrl = TextEditingController();
  final TextEditingController _portCtrl = TextEditingController(text: '${ProxyProtocol.socks5.suggestedPort}');
  final TextEditingController _userCtrl = TextEditingController();
  final TextEditingController _passCtrl = TextEditingController();

  bool _hydrated = false;
  _NodeProxyMode _mode = _NodeProxyMode.auto;
  String _scheme = 'socks5h'; // 'http', 'https', 'socks5', 'socks5h'
  bool _obscurePass = true;
  bool _showAuth = false;
  bool _testing = false;
  bool _saving = false;
  String? _editingProxyId;
  String? _loadedProxyName;
  String? _formError;
  ({bool ok, String message})? _probeResult;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _userCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  ProxyProtocol get _currentProtocol => switch (_scheme) {
    'https' => ProxyProtocol.https,
    'socks5' || 'socks5h' => ProxyProtocol.socks5,
    _ => ProxyProtocol.http,
  };

  void _hydrateOnce(WorkNode node, AppSettings settings) {
    if (_hydrated) return;
    _hydrated = true;
    if (node.clientProxyId.isEmpty) {
      _mode = _NodeProxyMode.auto;
      return;
    }
    if (node.clientProxyId == 'direct') {
      _mode = _NodeProxyMode.direct;
      return;
    }
    final existing = settings.proxies.where((p) => p.id == node.clientProxyId).firstOrNull;
    if (existing != null) {
      _loadProxyIntoForm(existing, editingExisting: false);
    } else {
      _mode = _NodeProxyMode.auto;
    }
  }

  void _loadProxyIntoForm(ProxyConfig proxy, {bool editingExisting = false}) {
    _editingProxyId = editingExisting ? proxy.id : null;
    _loadedProxyName = proxy.name;
    _nameCtrl.text = proxy.name;
    final ep = proxy.endpoint;
    if (ep != null) {
      if (ep.isSocks5 || ep.protocol == ProxyProtocol.socks4) {
        _mode = _NodeProxyMode.socks5;
        _scheme = (ep.effectiveScheme == 'socks5' || ep.effectiveScheme == 'socks5h') ? ep.effectiveScheme : 'socks5h';
      } else {
        _mode = _NodeProxyMode.http;
        _scheme = ep.protocol == ProxyProtocol.https ? 'https' : 'http';
      }
      _hostCtrl.text = ep.host;
      _portCtrl.text = '${ep.port}';
      _userCtrl.text = ep.username;
      _passCtrl.text = ep.password;
      _showAuth = ep.hasCredentials;
    } else {
      _mode = _NodeProxyMode.http;
      _scheme = 'http';
      _hostCtrl.text = proxy.url;
      _portCtrl.text = '${ProxyProtocol.http.suggestedPort}';
      _userCtrl.clear();
      _passCtrl.clear();
      _showAuth = false;
    }
    _formError = null;
    _probeResult = null;
  }

  Future<void> _selectMode(WorkAppState work, WorkNode node, _NodeProxyMode next) async {
    setState(() {
      final modeChanged = next != _mode;
      _mode = next;
      _formError = null;
      _probeResult = null;
      if (next == _NodeProxyMode.auto || next == _NodeProxyMode.direct || modeChanged) {
        _editingProxyId = null;
        if (_loadedProxyName != null && _nameCtrl.text.trim() == _loadedProxyName!.trim()) {
          _nameCtrl.clear();
        }
        _loadedProxyName = null;
      }
      if (next == _NodeProxyMode.socks5) {
        if (_scheme != 'socks5' && _scheme != 'socks5h') {
          _scheme = 'socks5h';
        }
        final curPort = int.tryParse(_portCtrl.text.trim());
        if (curPort == null ||
            ProxyProtocol.http.knownDefaultPorts.contains(curPort) ||
            ProxyProtocol.https.knownDefaultPorts.contains(curPort)) {
          _portCtrl.text = '${ProxyProtocol.socks5.suggestedPort}';
        }
      } else if (next == _NodeProxyMode.http) {
        if (_scheme != 'http' && _scheme != 'https') {
          _scheme = 'http';
        }
        final curPort = int.tryParse(_portCtrl.text.trim());
        if (curPort == null || ProxyProtocol.socks5.knownDefaultPorts.contains(curPort)) {
          _portCtrl.text = '${_currentProtocol.suggestedPort}';
        }
      }
    });

    if (next == _NodeProxyMode.auto) {
      await work.saveNode(node.copyWith(clientProxyId: ''));
      work.transportForNode(node.id)?.updateProxy(clearProxy: true, direct: false);
      if (mounted) toast(context, t('已切换为自动代理（遵循应用默认网络）', 'Switched to Auto proxy'));
    } else if (next == _NodeProxyMode.direct) {
      await work.saveNode(node.copyWith(clientProxyId: 'direct'));
      work.transportForNode(node.id)?.updateProxy(clearProxy: true, direct: true);
      if (mounted) toast(context, t('已切换为强制直连（绕过全局代理）', 'Switched to Direct connection'));
    }
  }

  void _selectScheme(String nextScheme) {
    setState(() {
      final prevProto = _currentProtocol;
      _scheme = nextScheme;
      final nextProto = _currentProtocol;
      _formError = null;
      _probeResult = null;
      final curPort = int.tryParse(_portCtrl.text.trim());
      if (curPort == null || (prevProto != nextProto && prevProto.knownDefaultPorts.contains(curPort))) {
        _portCtrl.text = '${nextProto.suggestedPort}';
      }
    });
  }

  void _handleHostInputChanged(String raw) {
    final trimmed = raw.trim();
    if (_formError != null || _probeResult != null) {
      setState(() {
        _formError = null;
        _probeResult = null;
      });
    }
    if (!trimmed.contains('://')) return;
    final ep = ProxyEndpoint.tryParse(trimmed, defaultProtocol: _currentProtocol);
    if (ep == null) return;
    setState(() {
      if (ep.isSocks5) {
        _mode = _NodeProxyMode.socks5;
        _scheme = (ep.effectiveScheme == 'socks5' || ep.effectiveScheme == 'socks5h') ? ep.effectiveScheme : 'socks5h';
      } else if (ep.protocol == ProxyProtocol.https) {
        _mode = _NodeProxyMode.http;
        _scheme = 'https';
      } else {
        _mode = _NodeProxyMode.http;
        _scheme = 'http';
      }
      _hostCtrl.value = TextEditingValue(
        text: ep.host,
        selection: TextSelection.collapsed(offset: ep.host.length),
      );
      _portCtrl.text = '${ep.port}';
      if (ep.hasCredentials) {
        _userCtrl.text = ep.username;
        _passCtrl.text = ep.password;
        _showAuth = true;
      }
    });
  }

  ({ProxyEndpoint? endpoint, String? error}) _buildValidatedEndpoint() {
    var host = _hostCtrl.text.trim();
    if (host.isEmpty) {
      return (endpoint: null, error: t('请输入代理服务器地址（IP 或域名）', 'Enter proxy host or IP address'));
    }
    if (host.contains('://')) {
      try {
        host = ProxyEndpoint.parse(host, defaultProtocol: _currentProtocol).host;
      } on FormatException catch (e) {
        return (endpoint: null, error: e.message);
      }
    }
    final port = int.tryParse(_portCtrl.text.trim());
    if (port == null || port < 1 || port > 65535) {
      return (endpoint: null, error: t('请输入有效的代理端口（1–65535）', 'Enter a valid port (1–65535)'));
    }
    try {
      final ep = ProxyEndpoint.build(
        protocol: _currentProtocol,
        host: host,
        port: port,
        username: _showAuth ? _userCtrl.text.trim() : '',
        password: _showAuth ? _passCtrl.text : '',
        scheme: _scheme,
      );
      return (endpoint: ep, error: null);
    } on FormatException catch (e) {
      return (endpoint: null, error: e.message);
    }
  }

  String _previewUrl() {
    final host = _hostCtrl.text.trim();
    final port = _portCtrl.text.trim();
    final displayHost = host.isEmpty ? '127.0.0.1' : (host.contains(':') && !host.startsWith('[') ? '[$host]' : host);
    final displayPort = port.isEmpty ? '${_currentProtocol.suggestedPort}' : port;
    final user = _showAuth ? _userCtrl.text.trim() : '';
    final hasPass = _showAuth && _passCtrl.text.isNotEmpty;
    final auth = user.isNotEmpty ? '$user${hasPass ? ':••••' : ''}@' : (hasPass ? ':••••@' : '');
    return '$_scheme://$auth$displayHost:$displayPort';
  }

  Future<void> _testProxyUrl(String url, {WorkNode? node}) async {
    if (_testing) return;
    setState(() {
      _testing = true;
      _probeResult = null;
      _formError = null;
    });
    try {
      final targetHost = (node != null && node.address.trim().isNotEmpty) ? node.address.trim() : 'example.com';
      final targetPort = node?.port ?? 443;
      final elapsed = await Net.probeProxy(url, targetHost: targetHost, targetPort: targetPort);
      if (!mounted) return;
      final msg = t('代理连接正常 · ${elapsed.inMilliseconds}ms', 'Proxy reachable · ${elapsed.inMilliseconds}ms');
      setState(() => _probeResult = (ok: true, message: msg));
      toast(context, msg);
    } catch (e) {
      if (!mounted) return;
      final msg = t('连接失败：$e', 'Failed: $e');
      setState(() => _probeResult = (ok: false, message: msg));
      toast(context, msg, error: true);
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _saveCustomProxy(WorkAppState work, SettingsStore store, WorkNode node) async {
    if (_saving) return;
    final built = _buildValidatedEndpoint();
    if (built.error != null || built.endpoint == null) {
      setState(() => _formError = built.error);
      return;
    }
    setState(() {
      _saving = true;
      _formError = null;
    });
    try {
      final ep = built.endpoint!;
      final url = ep.toUrl();
      final customName = _nameCtrl.text.trim();
      final existingById = _editingProxyId != null
          ? store.value.proxies.where((p) => p.id == _editingProxyId).firstOrNull
          : null;
      final existingByUrl = store.value.proxies.where((p) => p.url.trim() == url).firstOrNull;

      final ProxyConfig savedProxy;
      if (existingById != null) {
        savedProxy = existingById.copyWith(name: customName, url: url);
        store.upsertProxy(savedProxy);
      } else if (existingByUrl != null) {
        savedProxy = customName.isNotEmpty ? existingByUrl.copyWith(name: customName) : existingByUrl;
        store.upsertProxy(savedProxy);
      } else {
        savedProxy = ProxyConfig.fromEndpoint(
          name: customName.isNotEmpty ? customName : '${ep.schemeLabel} ${ep.node}',
          endpoint: ep,
        );
        store.upsertProxy(savedProxy);
      }
      _editingProxyId = null;
      _loadedProxyName = savedProxy.name;
      await work.saveNode(node.copyWith(clientProxyId: savedProxy.id));
      work.transportForNode(node.id)?.updateProxy(proxy: savedProxy, direct: false);
      if (!mounted) return;
      toast(context, t('已应用 ${ep.schemeLabel} 代理到此节点', 'Applied ${ep.schemeLabel} proxy to this node'));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _applySavedProxy(WorkAppState work, WorkNode node, ProxyConfig proxy) async {
    setState(() => _loadProxyIntoForm(proxy, editingExisting: false));
    await work.saveNode(node.copyWith(clientProxyId: proxy.id));
    work.transportForNode(node.id)?.updateProxy(proxy: proxy, direct: false);
    if (mounted) toast(context, t('已切换节点代理：${proxy.displayName}', 'Using proxy: ${proxy.displayName}'));
  }

  @override
  Widget build(BuildContext context) {
    final work = maybeWatchWorkState(context);
    final store = context.watch<SettingsStore>();
    final settings = store.value;
    final node = findWorkNode(work, widget.nodeId);
    if (work == null || node == null) {
      return NodeNotFoundScaffold(title: t('客户端连接代理', 'Client Connection Proxy'));
    }

    _hydrateOnce(node, settings);

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final mew = MewThemeColors.of(context);
    final dark = theme.brightness == Brightness.dark;
    final palette = NodeSettingsPalette.of(context);
    final currentSummary = describeNodeClientProxy(node, settings);
    final showConfigForm = _mode == _NodeProxyMode.http || _mode == _NodeProxyMode.socks5;

    return Scaffold(
      appBar: AppBar(
        title: Text(t('客户端连接代理', 'Client Connection Proxy')),
        actions: [
          IconButton(
            tooltip: t('全局代理列表', 'Global proxy manager'),
            icon: const Icon(Icons.public_rounded),
            onPressed: () => Navigator.of(context).pushNamed('/settings/network/proxies'),
          ),
        ],
      ),
      body: NodeSettingsScrollView(
        children: [
          // Active Status Summary Banner
          EntranceFx(
            index: 0,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: MewCard(
                padding: const EdgeInsets.all(16),
                borderRadius: MewRadius.rLg,
                color: Color.alphaBlend(palette.teal.withValues(alpha: dark ? 0.14 : 0.06), mew.cardSurface),
                borderColor: palette.teal.withValues(alpha: dark ? 0.30 : 0.22),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    IconBadge(Icons.vpn_lock_outlined, color: palette.teal, size: 38, iconSize: 20),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 8,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                t('当前生效代理', 'Active proxy route'),
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if (currentSummary.proxy?.endpoint != null)
                                KeyedSubtree(
                                  key: const ValueKey('node-proxy-active-protocol-badge'),
                                  child: ProxyProtocolBadge(
                                    protocol: currentSummary.proxy!.protocol,
                                    schemeLabel: currentSummary.proxy!.schemeLabel,
                                  ),
                                )
                              else if (currentSummary.protocolTag != null)
                                MewPillBadge(
                                  key: const ValueKey('node-proxy-active-protocol-badge'),
                                  label: currentSummary.protocolTag!,
                                  color: palette.teal,
                                  compact: true,
                                ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            currentSummary.label,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            t(
                              '仅影响本机连接此云电脑节点的 HTTPS、SSE 与 WebSocket 通道，保存后实时生效。',
                              'Applies to HTTPS, SSE, and WebSocket traffic for this node and takes effect immediately.',
                            ),
                            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),

          // Section 1: Proxy Mode Selector (Auto / Direct / HTTP(S) / SOCKS5)
          SettingsGroup(
            index: 1,
            title: t('连接模式', 'Connection mode'),
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: _ProxyModeGrid(selected: _mode, onSelected: (next) => unawaited(_selectMode(work, node, next))),
              ),
            ],
          ),

          // Section 2: HTTP(S) or SOCKS5 Configuration Card
          if (showConfigForm)
            SettingsGroup(
              index: 2,
              title: _mode == _NodeProxyMode.socks5
                  ? t('SOCKS5 代理配置', 'SOCKS5 proxy configuration')
                  : t('HTTP / HTTPS 代理配置', 'HTTP / HTTPS proxy configuration'),
              trailing: ProxyProtocolBadge(protocol: _currentProtocol, schemeLabel: _scheme.toUpperCase()),
              footer: _mode == _NodeProxyMode.socks5
                  ? t(
                      '推荐使用 SOCKS5H（远端解析域名，防止 DNS 泄漏）。支持标准 RFC 1928 与 RFC 1929 用户名/密码认证，默认端口 1080。',
                      'SOCKS5H resolves DNS on the proxy server (recommended). Supports RFC 1928 & RFC 1929 username/password auth (default port 1080).',
                    )
                  : t(
                      '支持标准 HTTP CONNECT 与 HTTPS TLS 隧道代理，可选 Basic 认证，常见本地端口 7890。',
                      'Supports standard HTTP CONNECT and HTTPS TLS tunnel proxies with optional Basic auth (typical local port 7890).',
                    ),
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Scheme variant selector
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (_mode == _NodeProxyMode.socks5) ...[
                            ChoiceChip(
                              key: const ValueKey('node-proxy-scheme-socks5h'),
                              label: Text(t('SOCKS5H（远端 DNS）', 'SOCKS5H (Remote DNS)')),
                              selected: _scheme == 'socks5h',
                              visualDensity: VisualDensity.compact,
                              onSelected: (_) => _selectScheme('socks5h'),
                            ),
                            ChoiceChip(
                              key: const ValueKey('node-proxy-scheme-socks5'),
                              label: const Text('SOCKS5'),
                              selected: _scheme == 'socks5',
                              visualDensity: VisualDensity.compact,
                              onSelected: (_) => _selectScheme('socks5'),
                            ),
                          ] else ...[
                            ChoiceChip(
                              key: const ValueKey('node-proxy-scheme-http'),
                              label: const Text('HTTP'),
                              selected: _scheme == 'http',
                              visualDensity: VisualDensity.compact,
                              onSelected: (_) => _selectScheme('http'),
                            ),
                            ChoiceChip(
                              key: const ValueKey('node-proxy-scheme-https'),
                              label: const Text('HTTPS'),
                              selected: _scheme == 'https',
                              visualDensity: VisualDensity.compact,
                              onSelected: (_) => _selectScheme('https'),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 14),

                      // Host + Port row (responsive so narrow phones never clip)
                      LayoutBuilder(
                        builder: (context, constraints) {
                          final hostField = TextField(
                            key: const ValueKey('node-proxy-host-field'),
                            controller: _hostCtrl,
                            autocorrect: false,
                            keyboardType: TextInputType.url,
                            textInputAction: TextInputAction.next,
                            onChanged: _handleHostInputChanged,
                            decoration: InputDecoration(
                              isDense: true,
                              labelText: t('代理主机 / IP', 'Proxy host / IP'),
                              hintText: '127.0.0.1',
                              prefixIcon: const Icon(Icons.dns_outlined, size: 19),
                            ),
                          );
                          final portField = TextField(
                            key: const ValueKey('node-proxy-port-field'),
                            controller: _portCtrl,
                            autocorrect: false,
                            keyboardType: TextInputType.number,
                            inputFormatters: [
                              FilteringTextInputFormatter.digitsOnly,
                              LengthLimitingTextInputFormatter(5),
                            ],
                            onChanged: (_) {
                              if (_formError != null || _probeResult != null) {
                                setState(() {
                                  _formError = null;
                                  _probeResult = null;
                                });
                              }
                            },
                            decoration: InputDecoration(
                              isDense: true,
                              labelText: t('端口', 'Port'),
                              hintText: '${_currentProtocol.suggestedPort}',
                            ),
                          );

                          if (constraints.maxWidth >= 340) {
                            return Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(flex: 7, child: hostField),
                                const SizedBox(width: 10),
                                SizedBox(width: 104, child: portField),
                              ],
                            );
                          }
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [hostField, const SizedBox(height: 10), portField],
                          );
                        },
                      ),
                      const SizedBox(height: 10),

                      // Optional alias
                      TextField(
                        key: const ValueKey('node-proxy-name-field'),
                        controller: _nameCtrl,
                        decoration: InputDecoration(
                          isDense: true,
                          labelText: t('代理备注名称（可选）', 'Display name (optional)'),
                          hintText: _mode == _NodeProxyMode.socks5
                              ? t('例如：本地 Clash SOCKS5', 'e.g. Local SOCKS5')
                              : t('例如：公司 HTTP 代理', 'e.g. Office HTTP Proxy'),
                          prefixIcon: const Icon(Icons.label_outline_rounded, size: 19),
                        ),
                      ),
                      const SizedBox(height: 8),

                      // Collapsible authentication toggle
                      SwitchListTile(
                        key: const ValueKey('node-proxy-auth-switch'),
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: Text(
                          t('需要用户名与密码认证', 'Requires username & password'),
                          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        value: _showAuth,
                        onChanged: (v) => setState(() {
                          _showAuth = v;
                          if (!v) {
                            _userCtrl.clear();
                            _passCtrl.clear();
                          }
                        }),
                      ),
                      if (_showAuth) ...[
                        const SizedBox(height: 6),
                        LayoutBuilder(
                          builder: (context, constraints) {
                            final userField = TextField(
                              key: const ValueKey('node-proxy-user-field'),
                              controller: _userCtrl,
                              autocorrect: false,
                              onChanged: (_) => setState(() {}),
                              decoration: InputDecoration(
                                isDense: true,
                                labelText: t('用户名', 'Username'),
                                prefixIcon: const Icon(Icons.person_outline_rounded, size: 18),
                              ),
                            );
                            final passField = TextField(
                              key: const ValueKey('node-proxy-pass-field'),
                              controller: _passCtrl,
                              autocorrect: false,
                              enableSuggestions: false,
                              obscureText: _obscurePass,
                              onChanged: (_) => setState(() {}),
                              decoration: InputDecoration(
                                isDense: true,
                                labelText: t('密码', 'Password'),
                                prefixIcon: const Icon(Icons.lock_outline_rounded, size: 18),
                                suffixIcon: IconButton(
                                  icon: Icon(
                                    _obscurePass ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                                    size: 18,
                                  ),
                                  onPressed: () => setState(() => _obscurePass = !_obscurePass),
                                ),
                              ),
                            );
                            if (constraints.maxWidth >= 420) {
                              return Row(
                                children: [
                                  Expanded(child: userField),
                                  const SizedBox(width: 10),
                                  Expanded(child: passField),
                                ],
                              );
                            }
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [userField, const SizedBox(height: 10), passField],
                            );
                          },
                        ),
                        const SizedBox(height: 10),
                      ],

                      // Live URL preview pill
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                        decoration: BoxDecoration(
                          color: mew.codeSurface,
                          borderRadius: MewRadius.rSm,
                          border: Border.all(color: mew.subtleBorder, width: 0.8),
                        ),
                        child: Row(
                          children: [
                            Icon(Icons.terminal_rounded, size: 15, color: scheme.onSurfaceVariant),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                _previewUrl(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  fontFamily: 'monospace',
                                  fontFamilyFallback: const ['Menlo', 'Courier'],
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),

                      if (_formError != null) ...[
                        const SizedBox(height: 10),
                        Text(_formError!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                      ],
                      if (_probeResult != null) ...[
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          decoration: BoxDecoration(
                            color: (_probeResult!.ok ? mew.success : scheme.error).withValues(
                              alpha: dark ? 0.16 : 0.09,
                            ),
                            borderRadius: MewRadius.rSm,
                            border: Border.all(
                              color: (_probeResult!.ok ? mew.success : scheme.error).withValues(alpha: 0.36),
                              width: 0.8,
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                _probeResult!.ok ? Icons.check_circle_rounded : Icons.error_outline_rounded,
                                size: 16,
                                color: _probeResult!.ok ? mew.success : scheme.error,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  _probeResult!.message,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: _probeResult!.ok ? mew.success : scheme.error,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 14),
                      LayoutBuilder(
                        builder: (context, constraints) {
                          final testBtn = OutlinedButton.icon(
                            key: const ValueKey('node-proxy-test-btn'),
                            onPressed: _testing
                                ? null
                                : () {
                                    final built = _buildValidatedEndpoint();
                                    if (built.error != null || built.endpoint == null) {
                                      setState(() => _formError = built.error);
                                      return;
                                    }
                                    unawaited(_testProxyUrl(built.endpoint!.toUrl(), node: node));
                                  },
                            icon: _testing
                                ? const SizedBox(
                                    width: 15,
                                    height: 15,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(Icons.speed_rounded, size: 17),
                            label: Text(t('测试连通性', 'Test proxy')),
                          );
                          final saveBtn = FilledButton.icon(
                            key: const ValueKey('node-proxy-save-btn'),
                            onPressed: _saving ? null : () => unawaited(_saveCustomProxy(work, store, node)),
                            icon: _saving
                                ? const SizedBox(
                                    width: 15,
                                    height: 15,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : const Icon(Icons.check_rounded, size: 17),
                            label: Text(t('保存并应用到此节点', 'Save & apply')),
                          );
                          if (constraints.maxWidth >= 360) {
                            return Row(
                              children: [
                                Expanded(child: testBtn),
                                const SizedBox(width: 10),
                                Expanded(flex: 2, child: saveBtn),
                              ],
                            );
                          }
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [saveBtn, const SizedBox(height: 8), testBtn],
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),

          // Section 3: Saved Proxies Quick Picker
          SettingsGroup(
            index: 3,
            title: t('已保存的代理列表', 'Saved proxies'),
            dividerIndent: 66,
            footer: t(
              '点击任意已保存的 HTTP / HTTPS / SOCKS5 代理即可快速应用到此节点。',
              'Tap any saved HTTP, HTTPS, or SOCKS5 proxy to assign it to this node immediately.',
            ),
            children: [
              if (settings.proxies.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
                  child: Row(
                    children: [
                      IconBadge(Icons.info_outline_rounded, color: scheme.onSurfaceVariant, size: 34, iconSize: 18),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          t(
                            '尚无已保存代理。选择上方 HTTP 或 SOCKS5 填写后保存，会自动加入代理列表。',
                            'No saved proxies yet. Pick HTTP or SOCKS5 above to create and apply one.',
                          ),
                          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.4),
                        ),
                      ),
                    ],
                  ),
                )
              else
                for (final proxy in settings.proxies)
                  Builder(
                    builder: (context) {
                      final selected = node.clientProxyId == proxy.id;
                      final proto = proxy.protocol;
                      return InkWell(
                        key: ValueKey('node-proxy-saved-${proxy.id}'),
                        onTap: () => unawaited(_applySavedProxy(work, node, proxy)),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              IconBadge(
                                selected ? Icons.check_circle_rounded : Icons.vpn_lock_outlined,
                                color: selected ? scheme.primary : (proto.isSocks5 ? palette.teal : palette.cerulean),
                                size: 36,
                                iconSize: 19,
                              ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            proxy.displayName,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.bodyMedium?.copyWith(
                                              fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                                              color: selected ? scheme.primary : scheme.onSurface,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        ProxyProtocolBadge(protocol: proto, schemeLabel: proxy.schemeLabel),
                                      ],
                                    ),
                                    const SizedBox(height: 2.5),
                                    Text(
                                      proxy.displayAddress,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodySmall?.copyWith(
                                        fontFamily: 'monospace',
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                tooltip: t('测活', 'Test proxy'),
                                visualDensity: VisualDensity.compact,
                                icon: Icon(Icons.speed_rounded, size: 18, color: scheme.onSurfaceVariant),
                                onPressed: _testing ? null : () => unawaited(_testProxyUrl(proxy.url, node: node)),
                              ),
                              IconButton(
                                tooltip: t('编辑参数', 'Edit proxy'),
                                visualDensity: VisualDensity.compact,
                                icon: Icon(Icons.edit_outlined, size: 18, color: scheme.onSurfaceVariant),
                                onPressed: () => setState(() => _loadProxyIntoForm(proxy, editingExisting: true)),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ProxyModeGrid extends StatelessWidget {
  const _ProxyModeGrid({required this.selected, required this.onSelected});

  final _NodeProxyMode selected;
  final ValueChanged<_NodeProxyMode> onSelected;

  @override
  Widget build(BuildContext context) {
    final palette = NodeSettingsPalette.of(context);
    final items = <({_NodeProxyMode mode, Key key, IconData icon, String title, String subtitle, Color tint})>[
      (
        mode: _NodeProxyMode.auto,
        key: const ValueKey('node-proxy-mode-auto'),
        icon: Icons.auto_mode_rounded,
        title: t('自动', 'Auto'),
        subtitle: t('遵循应用默认网络', 'Follow app network'),
        tint: palette.primary,
      ),
      (
        mode: _NodeProxyMode.direct,
        key: const ValueKey('node-proxy-mode-direct'),
        icon: Icons.bolt_rounded,
        title: t('强制直连', 'Direct'),
        subtitle: t('绕过全局代理', 'Bypass global proxy'),
        tint: palette.emerald,
      ),
      (
        mode: _NodeProxyMode.http,
        key: const ValueKey('node-proxy-mode-http'),
        icon: Icons.http_rounded,
        title: 'HTTP / HTTPS',
        subtitle: t('标准 HTTP 隧道', 'HTTP(S) proxy'),
        tint: palette.cerulean,
      ),
      (
        mode: _NodeProxyMode.socks5,
        key: const ValueKey('node-proxy-mode-socks5'),
        icon: Icons.vpn_lock_outlined,
        title: 'SOCKS5',
        subtitle: t('SOCKS5 / 5h 代理', 'SOCKS5 / 5h tunnel'),
        tint: palette.teal,
      ),
    ];

    Widget tile(({_NodeProxyMode mode, Key key, IconData icon, String title, String subtitle, Color tint}) item) {
      final theme = Theme.of(context);
      final scheme = theme.colorScheme;
      final mew = MewThemeColors.of(context);
      final dark = theme.brightness == Brightness.dark;
      final isSelected = selected == item.mode;
      return Material(
        key: item.key,
        color: isSelected ? item.tint.withValues(alpha: dark ? 0.20 : 0.11) : scheme.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: MewRadius.rMd,
          side: BorderSide(color: isSelected ? item.tint : mew.cardBorder, width: isSelected ? 1.4 : 0.85),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => onSelected(item.mode),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                IconBadge(item.icon, color: isSelected ? item.tint : scheme.onSurfaceVariant, size: 32, iconSize: 17),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelLarge?.copyWith(
                          fontWeight: isSelected ? FontWeight.w700 : FontWeight.w600,
                          color: isSelected ? item.tint : scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 1.5),
                      Text(
                        item.subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontSize: 11),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Column(
      children: [
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: tile(items[0])),
              const SizedBox(width: 10),
              Expanded(child: tile(items[1])),
            ],
          ),
        ),
        const SizedBox(height: 10),
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: tile(items[2])),
              const SizedBox(width: 10),
              Expanded(child: tile(items[3])),
            ],
          ),
        ),
      ],
    );
  }
}
