import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../ai/provider_config.dart';
import '../core/desktop_secret_vault.dart';
import '../core/i18n.dart';
import '../core/net.dart';
import '../core/paths.dart';
import '../core/util.dart';
import '../data/assistant.dart';
import '../data/defaults.dart';
import '../data/provider_branding.dart';
import '../data/models_misc.dart';
import '../data/proxy_config.dart';
import '../data/settings.dart';
import '../work/work_models.dart';

/// Holds [AppSettings] and persists them.
///
/// Non-secret settings go to a JSON file in the app sandbox. Secrets (API
/// keys, passwords, auth headers) are split out and kept in the platform
/// keystore (iOS Keychain, Android Keystore, macOS Keychain) or the AES-256-GCM
/// [DesktopSecretVault] on Linux and Windows.
class SettingsStore extends ChangeNotifier {
  SettingsStore._(
    this._settings, {
    String? settingsPath,
    this._desktopVault,
    Map<String, WorkNodeSecrets>? workNodeSecrets,
    String? persistedWorkWebhookToken,
    String? persistedGithubToken,
  }) : _settingsPath = settingsPath ?? AppPaths.settingsPath,
       _workNodeSecrets = workNodeSecrets ?? <String, WorkNodeSecrets>{},
       _persistedWorkWebhookToken = persistedWorkWebhookToken ?? '',
       _persistedGithubToken = persistedGithubToken ?? '';

  static const _secretsKey = 'mewhub.secrets.v1';
  static const _workSecretsKey = 'mewhub.work.secrets.v1';
  static const _nonDesktopKeystoreTimeout = Duration(seconds: 3);
  static const _secure = FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
    mOptions: MacOsOptions(usesDataProtectionKeychain: false),
  );
  static DesktopSecretVault? _cachedDesktopVault;
  static String? _cachedDesktopVaultDir;

  final String _settingsPath;
  final Zone _ioZone = Zone.current;
  final DesktopSecretVault? _desktopVault;
  AppSettings _settings;
  AppSettings get value => _settings;
  final Map<String, WorkNodeSecrets> _workNodeSecrets;
  String _persistedWorkWebhookToken;
  String _persistedGithubToken;
  Timer? _saveTimer;
  bool _dirty = false;
  bool _disposed = false;
  Future<void> _flushQueue = Future<void>.value();
  Future<void> _workSecretsQueue = Future<void>.value();

  static DesktopSecretVault? _resolveDesktopVault() {
    if (kIsWeb || (!Platform.isLinux && !Platform.isWindows)) return null;
    final dir = AppPaths.support.path;
    if (_cachedDesktopVault == null || _cachedDesktopVaultDir != dir) {
      _cachedDesktopVault = DesktopSecretVault(supportDir: dir);
      _cachedDesktopVaultDir = dir;
    }
    return _cachedDesktopVault;
  }

  static Future<String?> _readSecret(String key, DesktopSecretVault? vault) {
    if (vault != null) return vault.read(key);
    return _secure.read(key: key).timeout(_nonDesktopKeystoreTimeout);
  }

  static Future<void> _writeSecret(String key, String value, DesktopSecretVault? vault) {
    if (vault != null) return vault.write(key, value);
    return _secure.write(key: key, value: value).timeout(_nonDesktopKeystoreTimeout);
  }

  static Future<SettingsStore> load() async {
    final file = File(AppPaths.settingsPath);
    Map<String, dynamic> json = {};
    if (await file.exists()) {
      try {
        json = asMap(jsonDecode(await file.readAsString()));
      } catch (e) {
        // Corrupt file: keep a copy for recovery and start fresh.
        await file.copy('${file.path}.corrupt-${DateTime.now().millisecondsSinceEpoch}');
      }
    }
    final desktopVault = _resolveDesktopVault();
    Map<String, dynamic> secrets = {};
    try {
      final raw = await _readSecret(_secretsKey, desktopVault);
      if (raw != null) secrets = asMap(jsonDecode(raw));
    } catch (_) {}

    final workSecrets = await _readWorkSecretsPayload(desktopVault);
    final rawNodes = asMap(workSecrets['nodes']);
    final nodeSecrets = <String, WorkNodeSecrets>{
      for (final entry in rawNodes.entries) entry.key: WorkNodeSecrets.fromJson(asMap(entry.value)),
    };
    final webhookToken = asStr(workSecrets['webhookToken']);
    final githubToken = asStr(workSecrets['githubToken']);

    var s = _injectSecrets(AppSettings.fromJson(json), secrets);
    if (webhookToken.isNotEmpty) {
      s = s.copyWith(
        work: s.work.copyWith(globalWebhook: s.work.globalWebhook.copyWith(token: webhookToken)),
      );
    }
    final store = SettingsStore._(
      s,
      settingsPath: file.path,
      desktopVault: desktopVault,
      workNodeSecrets: nodeSecrets,
      persistedWorkWebhookToken: webhookToken,
      persistedGithubToken: githubToken,
    );
    store._applyRuntime();
    return store;
  }

  void update(AppSettings Function(AppSettings s) fn) {
    final next = fn(_settings);
    _settings = next.copyWith(providers: normalizeProviders(next.providers));
    _applyRuntime();
    notifyListeners();
    _scheduleSave();
  }

  void replace(AppSettings s) => update((_) => s);

  void _applyRuntime() {
    I18n.apply(_settings.language);
    final proxyById = {for (final proxy in _settings.proxies) proxy.id: proxy.url};
    final defaultProxy = proxyById[_settings.defaultProxyId] ?? _settings.proxy;
    final providerProxies = <String, String>{};
    for (final provider in _settings.providers) {
      final url = proxyById[provider.proxyId];
      if (provider.proxyId.isNotEmpty && url != null && url.isNotEmpty) providerProxies[provider.id] = url;
    }
    final changed =
        NetConfig.userAgent != _settings.userAgent ||
        NetConfig.proxy != defaultProxy ||
        NetConfig.connectTimeout != Duration(seconds: _settings.network.connectTimeoutSeconds) ||
        NetConfig.responseTimeout != Duration(seconds: _settings.network.responseTimeoutSeconds) ||
        !_sameMap(NetConfig.providerProxies, providerProxies);
    NetConfig.userAgent = _settings.userAgent;
    NetConfig.proxy = defaultProxy;
    NetConfig.providerProxies = providerProxies;
    NetConfig.connectTimeout = Duration(seconds: _settings.network.connectTimeoutSeconds);
    NetConfig.responseTimeout = Duration(seconds: _settings.network.responseTimeoutSeconds);
    if (changed) Net.reconfigure();
  }

  static bool _sameMap(Map<String, String> a, Map<String, String> b) =>
      a.length == b.length && a.entries.every((entry) => b[entry.key] == entry.value);

  void _scheduleSave() {
    _dirty = true;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), flush);
  }

  Future<void> flush() {
    _dirty = false;
    _saveTimer?.cancel();
    _saveTimer = null;
    final s = _settings;
    return _ioZone.run(() {
      final write = _flushQueue.then((_) async {
        await _writeSnapshot(s);
        await _workSecretsQueue;
      });
      _flushQueue = write.catchError((Object _) {});
      return write;
    });
  }

  Future<void> _writeSnapshot(AppSettings s) async {
    final json = s.toJson(withSecrets: false);
    _stripSecrets(json);
    final file = File(_settingsPath);
    if (_disposed && !await file.parent.exists()) return;
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(json), flush: true);
    await tmp.rename(file.path);
    if (_disposed && !await file.parent.exists()) return;
    try {
      await _writeSecret(_secretsKey, jsonEncode(_extractSecrets(s)), _desktopVault);
    } catch (e) {
      debugPrint('secure storage write failed: $e');
    }
    final token = s.work.globalWebhook.token;
    if (token != _persistedWorkWebhookToken) {
      _persistedWorkWebhookToken = token;
      await _persistWorkSecrets();
    }
  }

  // ------------------------------------------------------------------ secrets

  static Map<String, dynamic> _extractSecrets(AppSettings s) => {
    'providers': {
      for (final p in s.providers)
        if (p.apiKey.isNotEmpty) p.id: p.apiKey,
    },
    'search': {
      for (final e in s.searchServices)
        if (e.apiKey.isNotEmpty) e.id: e.apiKey,
    },
    'mcp': {
      for (final m in s.mcpServers)
        if (m.headers.isNotEmpty) m.id: m.headers,
    },
    'webdav': s.webDav.password,
    'proxy': s.proxy,
    'proxies': {
      for (final proxy in s.proxies)
        if (proxy.url.isNotEmpty) proxy.id: proxy.url,
    },
  };

  static void _stripSecrets(Map<String, dynamic> json) {
    for (final e in asList(json['searchServices'])) {
      (e as Map)['apiKey'] = '';
    }
    for (final e in asList(json['mcpServers'])) {
      (e as Map)['headers'] = <String, String>{};
    }
    json['proxy'] = '';
    for (final e in asList(json['proxies'])) {
      if (e is Map) e['url'] = '';
    }
    final work = json['work'];
    if (work is Map) {
      final webhook = work['globalWebhook'];
      if (webhook is Map) webhook['token'] = '';
    }
  }

  static AppSettings _injectSecrets(AppSettings s, Map<String, dynamic> secrets) {
    final pk = asMap(secrets['providers']);
    final sk = asMap(secrets['search']);
    final mk = asMap(secrets['mcp']);
    final proxySecrets = asMap(secrets['proxies']);
    final proxies = [
      for (final proxy in s.proxies)
        proxy.copyWith(url: proxySecrets[proxy.id] is String ? proxySecrets[proxy.id] as String : proxy.url),
    ];
    final legacyProxy = secrets['proxy'] is String ? secrets['proxy'] as String : s.proxy;
    var defaultProxyId = s.defaultProxyId;
    if (proxies.isEmpty && legacyProxy.trim().isNotEmpty) {
      proxies.add(ProxyConfig(id: 'legacy-proxy', url: legacyProxy));
      defaultProxyId = 'legacy-proxy';
    }
    return s.copyWith(
      providers: [for (final p in s.providers) pk[p.id] is String ? p.copyWith(apiKey: pk[p.id] as String) : p],
      searchServices: [
        for (final e in s.searchServices) sk[e.id] is String ? e.copyWith(apiKey: sk[e.id] as String) : e,
      ],
      mcpServers: [
        for (final m in s.mcpServers)
          mk[m.id] is Map ? m.copyWith(headers: asMap(mk[m.id]).map((k, v) => MapEntry(k, v.toString()))) : m,
      ],
      webDav: secrets['webdav'] is String ? s.webDav.copyWith(password: secrets['webdav'] as String) : null,
      proxy: '',
      proxies: proxies,
      defaultProxyId: proxies.any((e) => e.id == defaultProxyId) ? defaultProxyId : '',
    );
  }

  // ------------------------------------------------------------- work secrets

  static Future<Map<String, dynamic>> _readWorkSecretsPayload(DesktopSecretVault? desktopVault) async {
    try {
      final raw = await _readSecret(_workSecretsKey, desktopVault);
      if (raw != null && raw.trim().isNotEmpty) return asMap(jsonDecode(raw));
    } catch (_) {}
    return <String, dynamic>{};
  }

  Future<void> _persistWorkSecrets() {
    final payload = jsonEncode({
      'webhookToken': _persistedWorkWebhookToken,
      'githubToken': _persistedGithubToken,
      'nodes': {for (final entry in _workNodeSecrets.entries) entry.key: entry.value.toJson()},
    });
    return _ioZone.run(() {
      final write = _workSecretsQueue.then((_) async {
        if (_disposed && !await File(_settingsPath).parent.exists()) return;
        try {
          await _writeSecret(_workSecretsKey, payload, _desktopVault);
        } catch (e) {
          debugPrint('work secure storage write failed: $e');
        }
      });
      _workSecretsQueue = write.catchError((Object _) {});
      return write;
    });
  }

  /// Reads sensitive credentials for a single remote Work node from `mewhub.work.secrets.v1`.
  Future<WorkNodeSecrets?> getWorkNodeSecrets(String nodeId) async {
    await _workSecretsQueue;
    return _workNodeSecrets[nodeId];
  }

  /// Returns a snapshot of all persisted remote Work node credentials.
  Future<Map<String, WorkNodeSecrets>> allWorkNodeSecrets() async {
    await _workSecretsQueue;
    return Map<String, WorkNodeSecrets>.unmodifiable(_workNodeSecrets);
  }

  /// Saves sensitive credentials for a single remote Work node into `mewhub.work.secrets.v1`.
  Future<void> saveWorkNodeSecrets(String nodeId, WorkNodeSecrets secrets) {
    _workNodeSecrets[nodeId] = secrets;
    return _persistWorkSecrets();
  }

  /// Deletes stored credentials for a single remote Work node.
  Future<void> deleteWorkNodeSecrets(String nodeId) {
    _workNodeSecrets.remove(nodeId);
    return _persistWorkSecrets();
  }

  /// Reads the global Work Mode webhook token from `mewhub.work.secrets.v1`.
  Future<String> getWorkWebhookToken() async {
    await _workSecretsQueue;
    return _persistedWorkWebhookToken;
  }

  /// Persists the global Work Mode webhook token in `mewhub.work.secrets.v1`.
  Future<void> saveWorkWebhookToken(String token) async {
    _persistedWorkWebhookToken = token;
    if (_settings.work.globalWebhook.token != token) {
      _settings = _settings.copyWith(
        work: _settings.work.copyWith(globalWebhook: _settings.work.globalWebhook.copyWith(token: token)),
      );
      notifyListeners();
    }
    await _persistWorkSecrets();
  }

  /// Clears the stored global Work Mode webhook token.
  Future<void> deleteWorkWebhookToken() => saveWorkWebhookToken('');

  /// Cached GitHub Personal Access Token loaded from `mewhub.work.secrets.v1`.
  String get githubToken => _persistedGithubToken;

  /// Reads the GitHub Personal Access Token from `mewhub.work.secrets.v1`.
  Future<String> getGithubToken() async {
    await _workSecretsQueue;
    return _persistedGithubToken;
  }

  /// Persists the GitHub Personal Access Token exclusively inside `mewhub.work.secrets.v1`.
  Future<void> saveGithubToken(String token) async {
    _persistedGithubToken = token.trim();
    notifyListeners();
    await _persistWorkSecrets();
  }

  /// Removes all Work Mode node credentials, webhook token, and GitHub PAT from `mewhub.work.secrets.v1`.
  Future<void> clearAllWorkSecrets() async {
    _workNodeSecrets.clear();
    _persistedWorkWebhookToken = '';
    _persistedGithubToken = '';
    if (_settings.work.globalWebhook.token.isNotEmpty) {
      _settings = _settings.copyWith(
        work: _settings.work.copyWith(globalWebhook: _settings.work.globalWebhook.copyWith(token: '')),
      );
    }
    notifyListeners();
    await _persistWorkSecrets();
  }

  // ------------------------------------------------------------- conveniences

  void upsertProvider(ProviderConfig p) => update((s) {
    final list = [...s.providers];
    final i = list.indexWhere((e) => e.id == p.id);
    if (i >= 0) {
      list[i] = p;
    } else {
      list.add(p);
    }
    return s.copyWith(providers: list);
  });

  void removeProvider(String id) {
    if (id == zakoProviderId) return;
    update((s) => s.copyWith(providers: s.providers.where((e) => e.id != id).toList()));
  }

  void upsertProxy(ProxyConfig proxy) => update((s) {
    final list = [...s.proxies];
    final index = list.indexWhere((e) => e.id == proxy.id);
    if (index >= 0) {
      list[index] = proxy;
    } else {
      list.add(proxy);
    }
    return s.copyWith(proxies: list);
  });

  void removeProxy(String id) => update(
    (s) => s.copyWith(
      proxies: s.proxies.where((e) => e.id != id).toList(),
      defaultProxyId: s.defaultProxyId == id ? '' : s.defaultProxyId,
      providers: [for (final p in s.providers) p.proxyId == id ? p.copyWith(proxyId: '') : p],
    ),
  );

  void upsertAssistant(Assistant a) => update((s) {
    final list = [...s.assistants];
    final i = list.indexWhere((e) => e.id == a.id);
    if (i >= 0) {
      list[i] = a;
    } else {
      list.add(a);
    }
    return s.copyWith(assistants: list);
  });

  void removeAssistant(String id) => update((s) {
    if (s.assistants.length <= 1) return s;
    final list = s.assistants.where((e) => e.id != id).toList();
    return s.copyWith(assistants: list, currentAssistantId: s.currentAssistantId == id ? list.first.id : null);
  });

  void upsertMcp(McpServerConfig m) => update((s) {
    final list = [...s.mcpServers];
    final i = list.indexWhere((e) => e.id == m.id);
    if (i >= 0) {
      list[i] = m;
    } else {
      list.add(m);
    }
    return s.copyWith(mcpServers: list);
  });

  void upsertLorebook(Lorebook b) => update((s) {
    final list = [...s.lorebooks];
    final i = list.indexWhere((e) => e.id == b.id);
    if (i >= 0) {
      list[i] = b;
    } else {
      list.add(b);
    }
    return s.copyWith(lorebooks: list);
  });

  void upsertPromptTemplate(PromptTemplate template) => update((s) {
    final list = [...s.customPromptTemplates];
    final saved = template.copyWith(isBuiltIn: false);
    final index = list.indexWhere((e) => e.id == saved.id);
    if (index >= 0) {
      list[index] = saved;
    } else {
      list.insert(0, saved);
    }
    return s.copyWith(customPromptTemplates: list);
  });

  void removePromptTemplate(String id) =>
      update((s) => s.copyWith(customPromptTemplates: s.customPromptTemplates.where((e) => e.id != id).toList()));

  @override
  void dispose() {
    _disposed = true;
    final hadPendingSave = _dirty || (_saveTimer?.isActive ?? false);
    _saveTimer?.cancel();
    _saveTimer = null;
    if (hadPendingSave) {
      unawaited(flush().catchError((Object _) {}));
    }
    super.dispose();
  }
}
