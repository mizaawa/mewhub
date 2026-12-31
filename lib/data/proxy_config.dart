import 'dart:convert';

import '../core/util.dart';

enum ProxyProtocol { http, https, socks5, socks4 }

extension ProxyProtocolExt on ProxyProtocol {
  String get label => switch (this) {
    ProxyProtocol.http => 'HTTP',
    ProxyProtocol.https => 'HTTPS',
    ProxyProtocol.socks5 => 'SOCKS5',
    ProxyProtocol.socks4 => 'SOCKS4',
  };

  String get pickerLabel => switch (this) {
    ProxyProtocol.http => 'HTTP',
    ProxyProtocol.https => 'HTTPS',
    ProxyProtocol.socks5 => 'SOCKS5 / 5h',
    ProxyProtocol.socks4 => 'SOCKS4 / 4a',
  };

  String get defaultScheme => switch (this) {
    ProxyProtocol.http => 'http',
    ProxyProtocol.https => 'https',
    ProxyProtocol.socks5 => 'socks5',
    ProxyProtocol.socks4 => 'socks4',
  };

  /// Standard fallback port when a URL omits an explicit port number.
  int get defaultPort => switch (this) {
    ProxyProtocol.http => 80,
    ProxyProtocol.https => 443,
    ProxyProtocol.socks5 => 1080,
    ProxyProtocol.socks4 => 1080,
  };

  /// Common local/client proxy port suggested in UI inputs and protocol switches.
  int get suggestedPort => switch (this) {
    ProxyProtocol.http => 7890,
    ProxyProtocol.https => 443,
    ProxyProtocol.socks5 => 1080,
    ProxyProtocol.socks4 => 1080,
  };

  Set<int> get knownDefaultPorts => switch (this) {
    ProxyProtocol.http => const {80, 7890, 8080},
    ProxyProtocol.https => const {443, 8443},
    ProxyProtocol.socks5 => const {1080, 10808, 7891},
    ProxyProtocol.socks4 => const {1080},
  };

  bool get isSocks5 => this == ProxyProtocol.socks5;

  bool get isSocks => this == ProxyProtocol.socks5 || this == ProxyProtocol.socks4;

  String get exampleUrl => switch (this) {
    ProxyProtocol.http => 'http://127.0.0.1:7890',
    ProxyProtocol.https => 'https://proxy.example.com:443',
    ProxyProtocol.socks5 => 'socks5://127.0.0.1:1080',
    ProxyProtocol.socks4 => 'socks4://127.0.0.1:1080',
  };

  String get authExampleUrl => switch (this) {
    ProxyProtocol.http => 'http://user:pass@127.0.0.1:7890',
    ProxyProtocol.https => 'https://user:pass@proxy.example.com:443',
    ProxyProtocol.socks5 => 'socks5h://user:pass@127.0.0.1:1080',
    ProxyProtocol.socks4 => 'socks4a://user@127.0.0.1:1080',
  };
}

class ProxyEndpoint {
  const ProxyEndpoint({
    required this.protocol,
    required this.host,
    required this.port,
    this.username = '',
    this.password = '',
    this.scheme,
  });

  final ProxyProtocol protocol;
  final String host;
  final int port;
  final String username;
  final String password;
  final String? scheme;

  bool get hasCredentials => username.isNotEmpty || password.isNotEmpty;

  bool get isSocks5 => protocol == ProxyProtocol.socks5;

  bool get usesRemoteDns => protocol == ProxyProtocol.socks5 || effectiveScheme == 'socks4a';

  String get effectiveScheme {
    final normalized = scheme?.trim().toLowerCase() ?? '';
    return normalized.isNotEmpty ? normalized : protocol.defaultScheme;
  }

  String get schemeLabel => effectiveScheme.toUpperCase();

  String get redactedUrl => toUrl(includeCredentials: false);

  String toUrl({bool includeCredentials = true}) {
    final auth = includeCredentials && hasCredentials
        ? '${Uri.encodeComponent(username)}${password.isNotEmpty ? ':${Uri.encodeComponent(password)}' : ''}@'
        : '';
    return '$effectiveScheme://$auth$node';
  }

  static ProxyProtocol? parseProtocolName(String? raw) {
    final normalized = raw?.trim().toLowerCase() ?? '';
    return switch (normalized) {
      'http' => ProxyProtocol.http,
      'https' => ProxyProtocol.https,
      'socks5' || 'socks5h' => ProxyProtocol.socks5,
      'socks4' || 'socks4a' => ProxyProtocol.socks4,
      _ => null,
    };
  }

  static ProxyProtocol detectProtocol(String raw, {ProxyProtocol fallback = ProxyProtocol.http}) {
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.startsWith('https://')) return ProxyProtocol.https;
    if (trimmed.startsWith('socks5://') || trimmed.startsWith('socks5h://')) return ProxyProtocol.socks5;
    if (trimmed.startsWith('socks4://') || trimmed.startsWith('socks4a://')) return ProxyProtocol.socks4;
    if (trimmed.startsWith('http://')) return ProxyProtocol.http;
    return fallback;
  }

  static ProxyEndpoint build({
    required ProxyProtocol protocol,
    required String host,
    int? port,
    String username = '',
    String password = '',
    String? scheme,
  }) {
    var cleanHost = host.trim();
    if (cleanHost.isEmpty) throw const FormatException('Proxy host is empty');
    if (cleanHost.startsWith('[') && cleanHost.endsWith(']') && cleanHost.length > 2) {
      cleanHost = cleanHost.substring(1, cleanHost.length - 1).trim();
    }
    if (cleanHost.isEmpty || RegExp(r'[\s/\?#@\x00-\x1f]').hasMatch(cleanHost)) {
      throw const FormatException('Enter a valid proxy host');
    }
    final resolvedPort = port ?? protocol.defaultPort;
    if (resolvedPort < 1 || resolvedPort > 65535) {
      throw const FormatException('Proxy port must be between 1 and 65535');
    }
    final resolvedScheme = _normalizeSchemeForProtocol(protocol, scheme);
    final candidate = ProxyEndpoint(
      protocol: protocol,
      host: cleanHost,
      port: resolvedPort,
      username: username,
      password: password,
      scheme: resolvedScheme,
    );
    return parse(candidate.toUrl(), defaultProtocol: protocol);
  }

  static String _normalizeSchemeForProtocol(ProxyProtocol protocol, String? scheme) {
    final normalized = scheme?.trim().toLowerCase() ?? '';
    if (normalized.isEmpty) return protocol.defaultScheme;
    final parsed = parseProtocolName(normalized);
    if (parsed != protocol) return protocol.defaultScheme;
    return normalized;
  }

  static ProxyEndpoint? tryParse(String raw, {ProxyProtocol defaultProtocol = ProxyProtocol.http}) {
    try {
      return parse(raw, defaultProtocol: defaultProtocol);
    } on FormatException {
      return null;
    }
  }

  static String normalizeUrl(String raw, {ProxyProtocol defaultProtocol = ProxyProtocol.http}) =>
      parse(raw, defaultProtocol: defaultProtocol).toUrl();

  /// Rewrites the scheme prefix of [raw] to match [next], optionally swapping
  /// well-known default ports (e.g., 7890 <-> 1080) when switching protocols.
  static String rewriteScheme(String raw, ProxyProtocol next, {bool swapSuggestedPort = false, bool? remoteDns}) {
    final targetScheme = (next == ProxyProtocol.socks5 && remoteDns == true) ? 'socks5h' : next.defaultScheme;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '$targetScheme://';

    final currentProtocol = detectProtocol(trimmed);
    final parsed = tryParse(trimmed, defaultProtocol: currentProtocol);
    if (parsed != null) {
      final shouldSwapPort =
          swapSuggestedPort && currentProtocol != next && currentProtocol.knownDefaultPorts.contains(parsed.port);
      final nextPort = shouldSwapPort ? next.suggestedPort : parsed.port;
      return ProxyEndpoint(
        protocol: next,
        host: parsed.host,
        port: nextPort,
        username: parsed.username,
        password: parsed.password,
        scheme: targetScheme,
      ).toUrl();
    }

    final schemeIdx = trimmed.indexOf('://');
    final remainder = schemeIdx >= 0 ? trimmed.substring(schemeIdx + 3) : trimmed;
    return '$targetScheme://$remainder';
  }

  static ProxyEndpoint parse(String raw, {ProxyProtocol defaultProtocol = ProxyProtocol.http}) {
    final value = raw.trim();
    if (value.isEmpty) throw const FormatException('Proxy address is empty');
    if (RegExp(r'[\s\x00-\x1f]').hasMatch(value)) {
      throw const FormatException('Proxy URL cannot contain whitespace');
    }
    final withScheme = value.contains('://') ? value : '${defaultProtocol.defaultScheme}://$value';
    final uri = Uri.tryParse(withScheme);
    if (uri == null || uri.host.isEmpty) throw const FormatException('Enter a valid proxy URL or host:port');
    final normalizedScheme = uri.scheme.toLowerCase();
    final protocol = parseProtocolName(normalizedScheme);
    if (protocol == null) {
      throw const FormatException('Proxy URL must use http://, https://, socks5://, or socks4://');
    }
    if ((uri.path.isNotEmpty && uri.path != '/') || uri.hasQuery || uri.hasFragment) {
      throw const FormatException('A proxy URL cannot include a path, query, or fragment');
    }
    final schemeSep = withScheme.indexOf('://');
    final authorityRaw = withScheme.substring(schemeSep + 3).split(RegExp(r'[/?#]')).first;
    final hostPortRaw = authorityRaw.contains('@')
        ? authorityRaw.substring(authorityRaw.lastIndexOf('@') + 1)
        : authorityRaw;
    final int? explicitPort;
    if (hostPortRaw.startsWith('[')) {
      final closeIdx = hostPortRaw.indexOf(']');
      if (closeIdx < 0) throw const FormatException('Enter a valid proxy URL or host:port');
      final afterBracket = hostPortRaw.substring(closeIdx + 1);
      if (afterBracket.isEmpty) {
        explicitPort = null;
      } else if (afterBracket.startsWith(':')) {
        explicitPort = int.tryParse(afterBracket.substring(1));
        if (explicitPort == null || explicitPort < 1 || explicitPort > 65535) {
          throw const FormatException('Proxy port must be between 1 and 65535');
        }
      } else {
        throw const FormatException('Enter a valid proxy URL or host:port');
      }
    } else {
      final colonIdx = hostPortRaw.indexOf(':');
      if (colonIdx < 0) {
        explicitPort = null;
      } else {
        explicitPort = int.tryParse(hostPortRaw.substring(colonIdx + 1));
        if (explicitPort == null || explicitPort < 1 || explicitPort > 65535) {
          throw const FormatException('Proxy port must be between 1 and 65535');
        }
      }
    }
    final port = explicitPort ?? (uri.hasPort ? uri.port : protocol.defaultPort);
    if (port < 1 || port > 65535) throw const FormatException('Proxy port must be between 1 and 65535');

    var username = '';
    var password = '';
    if (uri.userInfo.isNotEmpty) {
      final colonIndex = uri.userInfo.indexOf(':');
      try {
        if (colonIndex < 0) {
          username = Uri.decodeComponent(uri.userInfo);
        } else {
          username = Uri.decodeComponent(uri.userInfo.substring(0, colonIndex));
          password = Uri.decodeComponent(uri.userInfo.substring(colonIndex + 1));
        }
      } on ArgumentError {
        throw const FormatException('Invalid percent-encoding in proxy credentials');
      }
    }
    if (protocol == ProxyProtocol.socks5 && (username.isNotEmpty || password.isNotEmpty)) {
      if (username.isEmpty) {
        throw const FormatException('SOCKS5 authentication requires a username');
      }
      if (utf8.encode(username).length > 255 || utf8.encode(password).length > 255) {
        throw const FormatException('SOCKS5 username and password must be 255 bytes or fewer');
      }
    }
    return ProxyEndpoint(
      protocol: protocol,
      host: uri.host,
      port: port,
      username: username,
      password: password,
      scheme: normalizedScheme,
    );
  }

  String get node {
    final formattedHost = host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
    return '$formattedHost:$port';
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ProxyEndpoint &&
          protocol == other.protocol &&
          host == other.host &&
          port == other.port &&
          username == other.username &&
          password == other.password &&
          effectiveScheme == other.effectiveScheme;

  @override
  int get hashCode => Object.hash(protocol, host, port, username, password, effectiveScheme);

  @override
  String toString() => 'ProxyEndpoint($redactedUrl)';
}

class ProxyConfig {
  ProxyConfig({String? id, this.name = '', required this.url}) : id = id ?? newId();

  factory ProxyConfig.fromEndpoint({String? id, String name = '', required ProxyEndpoint endpoint}) =>
      ProxyConfig(id: id, name: name, url: endpoint.toUrl());

  factory ProxyConfig.build({
    String? id,
    String name = '',
    required ProxyProtocol protocol,
    required String host,
    int? port,
    String username = '',
    String password = '',
    String? scheme,
  }) => ProxyConfig.fromEndpoint(
    id: id,
    name: name,
    endpoint: ProxyEndpoint.build(
      protocol: protocol,
      host: host,
      port: port,
      username: username,
      password: password,
      scheme: scheme,
    ),
  );

  final String id;
  final String name;
  final String url;

  ProxyEndpoint? get endpoint => ProxyEndpoint.tryParse(url);

  ProxyProtocol get protocol => endpoint?.protocol ?? ProxyProtocol.http;

  String get schemeLabel => endpoint?.schemeLabel ?? ProxyProtocol.http.label;

  bool get isSocks5 => protocol == ProxyProtocol.socks5;

  bool get hasCredentials => endpoint?.hasCredentials ?? false;

  String get displayName {
    final trimmed = name.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return endpoint?.node ?? url.trim();
  }

  String get displayAddress => endpoint?.node ?? url.trim();

  String get displaySubtitle => '$schemeLabel · $displayAddress';

  ProxyConfig copyWith({String? name, String? url}) =>
      ProxyConfig(id: id, name: name ?? this.name, url: url ?? this.url);

  factory ProxyConfig.fromJson(Map<String, dynamic> json) {
    var resolvedUrl = asStr(json['url']);
    if (resolvedUrl.trim().isEmpty) {
      final host = asStr(json['host']).trim();
      if (host.isNotEmpty) {
        final rawScheme = asStr(json['scheme']).trim();
        final rawProtocol = asStr(json['protocol']).trim();
        final protocol =
            ProxyEndpoint.parseProtocolName(rawScheme) ??
            ProxyEndpoint.parseProtocolName(rawProtocol) ??
            ProxyProtocol.http;
        final rawPort = json['port'];
        final port = rawPort is int ? rawPort : (rawPort is String ? int.tryParse(rawPort.trim()) : null);
        try {
          resolvedUrl = ProxyEndpoint.build(
            protocol: protocol,
            host: host,
            port: port,
            username: asStr(json['username']),
            password: asStr(json['password']),
            scheme: rawScheme.isNotEmpty ? rawScheme : null,
          ).toUrl();
        } on FormatException {
          resolvedUrl = '';
        }
      }
    }
    return ProxyConfig(id: asStrOrNull(json['id']), name: asStr(json['name']), url: resolvedUrl);
  }

  Map<String, dynamic> toJson({bool withSecrets = true}) => {'id': id, 'name': name, 'url': withSecrets ? url : ''};
}
