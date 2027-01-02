import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../core/net.dart';
import '../core/sse.dart';
import '../core/util.dart';
import '../data/proxy_config.dart';
import 'work_crypto.dart';
import 'work_models.dart';

/// Result returned by [WorkTransportClient.probeAndConnect].
class WorkConnectResult {
  const WorkConnectResult({
    this.requiresTofuConfirmation = false,
    this.observedSpkiPin = '',
    this.shortFingerprint = '',
    this.latencyMs,
    this.node,
    this.secrets,
    this.capabilities,
  });

  /// True when a self-signed certificate was encountered without an expected pin
  /// and [allowTofuProbe] was false; the UI should display [shortFingerprint]
  /// and retry with `expectedSpkiPin: observedSpkiPin` after user approval.
  final bool requiresTofuConfirmation;
  final String observedSpkiPin;
  final String shortFingerprint;
  final int? latencyMs;
  final WorkNode? node;
  final WorkNodeSecrets? secrets;
  final WorkNodeCapabilities? capabilities;
}

/// Response from `POST /api/v1/sync/snapshot` or `POST /api/v1/sync/delta`.
class WorkSyncResponse {
  const WorkSyncResponse({required this.revision, this.conflicts = const [], this.mergeReport});

  final int revision;
  final List<WorkSyncConflict> conflicts;
  final WorkSyncMergeReport? mergeReport;

  factory WorkSyncResponse.fromJson(Map<String, dynamic> j) {
    final rawReport = asMapOrNull(j['merge_report'] ?? j['mergeReport']);
    return WorkSyncResponse(
      revision: asInt(j['revision']),
      conflicts: mapList(j['conflicts'], WorkSyncConflict.fromJson),
      mergeReport: rawReport == null ? null : WorkSyncMergeReport.fromJson(rawReport),
    );
  }
}

/// Remote workspace file contents returned by [WorkTransportClient.readFile].
class WorkFileContent {
  const WorkFileContent({
    required this.path,
    required this.content,
    this.size = 0,
    this.etag = '',
    this.mimeType = 'text/plain',
    this.isBinary = false,
    this.truncated = false,
  });

  final String path;
  final String content;
  final int size;
  final String etag;
  final String mimeType;
  final bool isBinary;
  final bool truncated;
}

/// Transport client for a single remote MewHub Work Daemon node.
///
/// Combines DPoP-authenticated REST endpoints, a persistent multiplexed WSS
/// channel with 25-second heartbeat and exponential backoff reconnect, and
/// automatic SSE (`lib/core/sse.dart`) + HTTP RPC fallback when WebSockets are
/// blocked by middleboxes.
class WorkTransportClient {
  WorkTransportClient({
    required this._node,
    required this._secrets,
    this._proxy,
    this._direct = false,
    this._onTokenRefreshed,
    this._onLatencyMeasured,
    this._onConnectionStateChanged,
    this._pingInterval = const Duration(seconds: 25),
    this._requestTimeout = const Duration(seconds: 20),
  }) {
    _rebuildHttpClient();
  }

  WorkNode _node;
  WorkNodeSecrets _secrets;
  ProxyConfig? _proxy;
  bool _direct;
  final Future<void> Function(String newToken)? _onTokenRefreshed;
  final void Function(int latencyMs)? _onLatencyMeasured;
  final void Function(WorkConnectionState state, String? error)? _onConnectionStateChanged;
  final Duration _pingInterval;
  final Duration _requestTimeout;

  late HttpClient _rawHttp;
  late IOClient _http;

  final _eventsController = StreamController<WorkEvent>.broadcast();
  final _pendingRpc = <String, Completer<Map<String, dynamic>>>{};
  final _subscriptions = <String, int>{};

  WebSocket? _ws;
  StreamSubscription<dynamic>? _wsSub;
  StreamSubscription<SseEvent>? _sseSub;
  CancelToken? _sseCancel;
  Timer? _pingTimer;
  Timer? _reconnectTimer;
  WorkConnectionState _connectionState = WorkConnectionState.disconnected;
  int _reconnectAttempt = 0;
  bool _closed = false;
  bool _wantConnected = false;
  Future<bool>? _refreshInFlight;

  WorkNode get node => _node;
  WorkNodeSecrets get secrets => _secrets;
  ProxyConfig? get proxy => _proxy;
  bool get direct => _direct;
  WorkConnectionState get connectionState => _connectionState;
  bool get isConnected =>
      _connectionState == WorkConnectionState.connected || _connectionState == WorkConnectionState.degradedSse;
  int? subscribedSeq(String sessionId) => _subscriptions[sessionId];

  /// Broadcast stream of normalized [WorkEvent] envelopes received over WSS or SSE.
  Stream<WorkEvent> get events => _eventsController.stream;

  void updateNodeAndSecrets(WorkNode node, WorkNodeSecrets secrets) {
    final pinChanged = normalizeSpkiPin(_node.spkiPin) != normalizeSpkiPin(node.spkiPin);
    final baseUriChanged = _node.baseUri.toString() != node.baseUri.toString();
    _node = node;
    _secrets = secrets;
    if (pinChanged) {
      _swapHttpClient();
    }
    if ((pinChanged || baseUriChanged) && _wantConnected && !_closed) {
      _reconnectAttempt = 0;
      unawaited(_connectInternal());
    }
  }

  /// Dynamically updates the client proxy configuration (e.g., switching
  /// between Auto, Direct, HTTP, and SOCKS5) and reconnects active streams.
  void updateProxy({ProxyConfig? proxy, bool? direct, bool clearProxy = false}) {
    final nextProxy = clearProxy ? null : (proxy ?? _proxy);
    final nextDirect = direct ?? _direct;
    final proxyChanged = (_proxy?.url.trim() ?? '') != (nextProxy?.url.trim() ?? '') || _direct != nextDirect;
    _proxy = nextProxy;
    _direct = nextDirect;
    if (!proxyChanged) return;
    _swapHttpClient();
    if (_wantConnected && !_closed) {
      _reconnectAttempt = 0;
      unawaited(_connectInternal());
    }
  }

  void _swapHttpClient() {
    // Allow in-flight requests to drain gracefully instead of abruptly tearing down shared sockets.
    final oldClient = _http;
    final oldRaw = _rawHttp;
    _rebuildHttpClient();
    unawaited(
      Future<void>.delayed(const Duration(seconds: 5), () {
        try {
          oldClient.close();
          oldRaw.close();
        } catch (_) {}
      }),
    );
  }

  void _rebuildHttpClient() {
    final pin = _node.spkiPin.isNotEmpty ? _node.spkiPin : _secrets.spkiPin;
    _rawHttp = createWorkHttpClient(
      expectedSpkiPin: pin.isEmpty ? null : pin,
      proxy: _proxy,
      direct: _direct,
      connectTimeout: _requestTimeout,
    );
    _http = IOClient(_rawHttp);
  }

  /// Probes TLS connectivity and SPKI fingerprint (TOFU) on [address] and, once
  /// verified, binds this device via `POST /api/v1/auth/connect`.
  static Future<WorkConnectResult> probeAndConnect(
    String address,
    String accessSecret, {
    int port = 8443,
    bool useTls = true,
    String? expectedSpkiPin,
    bool allowTofuProbe = false,
    String? nodeName,
    String? deviceName,
    String? platform,
    WorkDeviceKeys? existingKeys,
    ProxyConfig? proxy,
    bool direct = false,
    void Function(String spkiPin)? onCertificateObserved,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final baseUri = _resolveBaseUri(address, port, useTls: useTls);
    final normalizedExpected = expectedSpkiPin == null ? '' : normalizeSpkiPin(expectedSpkiPin);
    String observedPin = '';

    final probeHc = createWorkHttpClient(
      expectedSpkiPin: normalizedExpected.isEmpty ? null : normalizedExpected,
      allowTofuProbe: normalizedExpected.isEmpty,
      onCertificateObserved: (pin) {
        observedPin = pin;
        onCertificateObserved?.call(pin);
      },
      proxy: proxy,
      direct: direct,
      connectTimeout: timeout,
    );
    final probeClient = IOClient(probeHc);
    final sw = Stopwatch()..start();
    try {
      final healthUri = _joinPath(baseUri, '/healthz');
      final probeResp = await probeClient.get(healthUri).timeout(timeout);
      sw.stop();
      if (probeResp.statusCode >= 500) {
        throw ApiException('Remote node health check failed', status: probeResp.statusCode, body: probeResp.body);
      }

      // Enforce TOFU confirmation before transmitting accessSecret over an
      // unpinned self-signed certificate.
      if (useTls && normalizedExpected.isEmpty && observedPin.isNotEmpty && !allowTofuProbe) {
        return WorkConnectResult(
          requiresTofuConfirmation: true,
          observedSpkiPin: observedPin,
          shortFingerprint: formatShortFingerprint(observedPin),
          latencyMs: sw.elapsedMilliseconds,
        );
      }

      final keys = existingKeys ?? await generateDeviceKeys();
      final connectUri = _joinPath(baseUri, '/api/v1/auth/connect');
      final body = jsonEncode({
        'access_secret': accessSecret.trim(),
        'device_id': keys.deviceId,
        'name': (deviceName != null && deviceName.trim().isNotEmpty) ? deviceName.trim() : Platform.localHostname,
        'platform': (platform != null && platform.trim().isNotEmpty) ? platform.trim() : Platform.operatingSystem,
        'ed25519_pub': keys.ed25519PubB64,
        'x25519_pub': keys.x25519PubB64,
      });

      final connectResp = await probeClient
          .post(connectUri, headers: const {'Content-Type': 'application/json'}, body: body)
          .timeout(timeout);
      if (connectResp.statusCode < 200 || connectResp.statusCode >= 300) {
        throw ApiException(
          extractErrorMessage(connectResp.body, connectResp.reasonPhrase),
          status: connectResp.statusCode,
          body: connectResp.body,
        );
      }

      final json = asMap(jsonDecode(connectResp.body));
      final pinFromServer = normalizeSpkiPin(asStr(json['cert_pin']));
      final effectivePin = observedPin.isNotEmpty
          ? observedPin
          : (normalizedExpected.isNotEmpty ? normalizedExpected : pinFromServer);
      final capsMap = asMap(json['capabilities']);
      final caps = capsMap.isEmpty
          ? WorkNodeCapabilities(
              nodeId: asStr(json['node_id']),
              nodeName: asStr(json['node_name']),
              protocolVersion: asInt(json['protocol_version'], 1),
            )
          : WorkNodeCapabilities.fromJson({
              ...capsMap,
              if (capsMap['node_id'] == null) 'node_id': json['node_id'],
              if (capsMap['node_name'] == null) 'node_name': json['node_name'],
              if (capsMap['protocol_version'] == null) 'protocol_version': json['protocol_version'],
            });

      final resolvedNodeId = asStr(json['node_id'], newId());
      final resolvedName = (nodeName != null && nodeName.trim().isNotEmpty)
          ? nodeName.trim()
          : asStr(json['node_name'], baseUri.host);

      final resolvedAgentKind = caps.agentKind.isNotEmpty
          ? caps.agentKind
          : asStr(json['agent_kind'], caps.effectiveDeployAgent.wire);
      final resolvedDefaultEngineId = caps.defaultEngineId.isNotEmpty ? caps.defaultEngineId : caps.effectiveEngine.id;
      final resolvedClaudeVersion = caps.claudeVersion.isNotEmpty
          ? caps.claudeVersion
          : (caps.packStatus?.claudeVersion ?? '');
      final resolvedOpenCodeVersion = caps.opencodeVersion.isNotEmpty
          ? caps.opencodeVersion
          : (caps.packStatus?.opencodeVersion ?? '');
      final resolvedAgentCliVersion = caps.effectiveAgentCliVersion;

      final node = WorkNode(
        id: resolvedNodeId,
        name: resolvedName,
        address: baseUri.host,
        port: baseUri.hasPort ? baseUri.port : (useTls ? 443 : 80),
        useTls: baseUri.scheme == 'https',
        spkiPin: effectivePin,
        securityTier: caps.securityTier,
        vaultMode: caps.vaultMode,
        packVersion: caps.packVersion,
        codexVersion: caps.codexVersion,
        protocolVersion: asInt(json['protocol_version'], caps.protocolVersion),
        online: true,
        latencyMs: sw.elapsedMilliseconds,
        availablePackVersion: caps.availablePackVersion,
        defaultEngineId: resolvedDefaultEngineId,
        sandboxNetwork: caps.sandboxNetwork ?? true,
        agentKind: resolvedAgentKind,
        claudeVersion: resolvedClaudeVersion,
        opencodeVersion: resolvedOpenCodeVersion,
        agentCliVersion: resolvedAgentCliVersion,
        defaultWorkspace: caps.workspaces.isEmpty
            ? ''
            : (caps.workspaces.first.id.isNotEmpty ? caps.workspaces.first.id : caps.workspaces.first.path),
        lastSeenAt: DateTime.now(),
      );

      final secrets = WorkNodeSecrets(
        accessSecret: accessSecret.trim(),
        deviceId: asStr(json['device_id'], keys.deviceId),
        deviceEd25519PrivB64: keys.ed25519PrivB64,
        deviceEd25519PubB64: keys.ed25519PubB64,
        deviceX25519PrivB64: keys.x25519PrivB64,
        deviceX25519PubB64: keys.x25519PubB64,
        nodeX25519PubB64: asStr(json['e2ee_pub']),
        accessToken: asStr(json['access_token']),
        spkiPin: effectivePin,
      );

      return WorkConnectResult(
        requiresTofuConfirmation: false,
        observedSpkiPin: effectivePin,
        shortFingerprint: effectivePin.isEmpty ? asStr(json['cert_pin_short']) : formatShortFingerprint(effectivePin),
        latencyMs: sw.elapsedMilliseconds,
        node: node,
        secrets: secrets,
        capabilities: caps,
      );
    } finally {
      probeClient.close();
    }
  }

  // ------------------------------------------------------------- WSS & SSE

  /// Starts the persistent WSS connection (with automatic SSE fallback and
  /// exponential backoff reconnection).
  Future<void> connect() async {
    if (_closed) return;
    _wantConnected = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _connectInternal();
  }

  /// Gracefully disconnects WSS/SSE without closing the reusable REST client.
  Future<void> disconnect() async {
    _wantConnected = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _teardownStreams();
    _setConnectionState(WorkConnectionState.disconnected);
  }

  Future<void> _connectInternal({bool allowWsRefreshRetry = true}) async {
    if (_closed || !_wantConnected) return;
    await _teardownStreams();
    _setConnectionState(_reconnectAttempt == 0 ? WorkConnectionState.connecting : WorkConnectionState.reconnecting);

    final wsUri = _node.wsUri;
    try {
      final headers = await _authHeaders('GET', wsUri.path);
      final socket = await WebSocket.connect(
        wsUri.toString(),
        headers: headers,
        customClient: _rawHttp,
      ).timeout(_requestTimeout);
      if (_closed || !_wantConnected) {
        await socket.close();
        return;
      }
      _ws = socket;
      _reconnectAttempt = 0;
      _setConnectionState(WorkConnectionState.connected);

      _wsSub = socket.listen(
        _handleWsFrame,
        onError: (Object err) => _handleDisconnect('WebSocket error: $err'),
        onDone: () => _handleDisconnect('WebSocket closed'),
        cancelOnError: true,
      );

      _startPingLoop();
      await _resubscribeAllOverWs();
    } on WebSocketException catch (e) {
      if (allowWsRefreshRetry && _looksLikeHttp401(e.message) && !_isDpopAuthError(e.message)) {
        final refreshed = await _tryRefreshToken();
        if (refreshed && !_closed && _wantConnected) {
          await _connectInternal(allowWsRefreshRetry: false);
          return;
        }
      }
      // Middlebox or reverse proxy blocked WebSocket upgrade -> fall back to SSE.
      await _startSseFallback('WebSocket upgrade failed ($e), switching to SSE');
    } on HttpException catch (e) {
      if (allowWsRefreshRetry && _looksLikeHttp401(e.message) && !_isDpopAuthError(e.message)) {
        final refreshed = await _tryRefreshToken();
        if (refreshed && !_closed && _wantConnected) {
          await _connectInternal(allowWsRefreshRetry: false);
          return;
        }
      }
      await _startSseFallback('WebSocket HTTP error ($e), switching to SSE');
    } catch (e) {
      _handleDisconnect(e.toString());
    }
  }

  Future<void> _cancelSseStream() async {
    final oldCancel = _sseCancel;
    _sseCancel = null;
    oldCancel?.cancel();
    final oldSub = _sseSub;
    _sseSub = null;
    try {
      await oldSub?.cancel();
    } catch (_) {}
  }

  Future<void> _startSseFallback(String reason, {bool allowRefreshRetry = true}) async {
    if (_closed || !_wantConnected) return;
    await _cancelSseStream();
    if (_closed || !_wantConnected) return;
    final cancel = CancelToken();
    _sseCancel = cancel;
    try {
      final ssePath = '/api/v1/events/sse';
      final query = <String, String>{};
      if (_subscriptions.isNotEmpty) {
        query['sessions'] = _subscriptions.entries.map((e) => '${e.key}:${e.value}').join(',');
      }
      final uri = _joinPath(_node.baseUri, ssePath).replace(queryParameters: query.isEmpty ? null : query);
      final headers = await _authHeaders('GET', uri.path);
      headers['Accept'] = 'text/event-stream';

      final req = http.AbortableRequest('GET', uri, abortTrigger: cancel.future)..headers.addAll(headers);
      final streamed = await _http.send(req).timeout(_requestTimeout);
      if (_closed || !_wantConnected || cancel.isCancelled || _sseCancel != cancel) {
        try {
          await streamed.stream.drain<void>();
        } catch (_) {}
        return;
      }
      if (streamed.statusCode == 401) {
        final errBytes = await streamed.stream.toBytes().catchError((_) => Uint8List(0));
        final errBody = utf8.decode(errBytes, allowMalformed: true);
        if (allowRefreshRetry && !_isDpopAuthError(errBody) && await _tryRefreshToken()) {
          if (_sseCancel == cancel) {
            await _startSseFallback(reason, allowRefreshRetry: false);
          }
          return;
        }
        throw ApiException(extractErrorMessage(errBody, streamed.reasonPhrase), status: 401, body: errBody);
      }
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        final errBytes = await streamed.stream.toBytes().catchError((_) => Uint8List(0));
        final errBody = utf8.decode(errBytes, allowMalformed: true);
        throw ApiException(
          extractErrorMessage(errBody, streamed.reasonPhrase),
          status: streamed.statusCode,
          body: errBody,
        );
      }

      _reconnectAttempt = 0;
      _setConnectionState(WorkConnectionState.degradedSse);

      final safeByteStream = streamed.stream.handleError((Object err, StackTrace st) {
        if (_closed || !_wantConnected || cancel.isCancelled || _sseCancel != cancel) return;
        _handleDisconnect('SSE stream error: $err');
      }, test: (_) => _closed || !_wantConnected || cancel.isCancelled || _sseCancel != cancel);

      _sseSub = parseSse(safeByteStream).listen(
        (sse) {
          if (_closed || !_wantConnected || cancel.isCancelled || _sseCancel != cancel) return;
          final raw = sse.data.trim();
          if (raw.isEmpty || raw == '[DONE]') return;
          final parsed = tryJsonDecode(raw);
          if (parsed is Map) {
            final ev = WorkEvent.fromJson(asMap(parsed));
            _trackReceivedEvent(ev);
            if (!_eventsController.isClosed) _eventsController.add(ev);
          }
        },
        onError: (Object err) {
          if (_closed || !_wantConnected || cancel.isCancelled || _sseCancel != cancel) return;
          _handleDisconnect('SSE error: $err');
        },
        onDone: () {
          if (_closed || !_wantConnected || cancel.isCancelled || _sseCancel != cancel) return;
          _handleDisconnect('SSE stream closed');
        },
        cancelOnError: true,
      );
    } catch (e) {
      if (_closed || !_wantConnected || cancel.isCancelled || _sseCancel != cancel) return;
      _handleDisconnect('$reason; SSE fallback failed: $e');
    }
  }

  void _startPingLoop() {
    _pingTimer?.cancel();
    _pingTimer = Timer.periodic(_pingInterval, (_) {
      unawaited(_sendPing());
    });
  }

  Future<void> _sendPing() async {
    if (_ws == null || _closed) return;
    final sw = Stopwatch()..start();
    try {
      await sendRpc('ping', const {});
      sw.stop();
      _onLatencyMeasured?.call(sw.elapsedMilliseconds);
    } catch (_) {
      // Failure will trigger reconnect via socket error/close.
    }
  }

  void _handleWsFrame(dynamic raw) {
    if (raw is! String) return;
    final decoded = tryJsonDecode(raw);
    if (decoded is! Map) return;
    final map = asMap(decoded);
    final type = asStr(map['type']);
    if (type == 'rpc.result' || type == 'pong') {
      final id = asStr(map['id']);
      final pending = _pendingRpc.remove(id);
      if (pending != null && !pending.isCompleted) {
        if (asBool(map['ok'], true)) {
          pending.complete(asMap(map['result']));
        } else {
          pending.completeError(ApiException(asStr(map['error'], 'RPC call failed')));
        }
      }
      return;
    }

    if (type.isNotEmpty) {
      final ev = WorkEvent.fromJson(map);
      _trackReceivedEvent(ev);
      if (!_eventsController.isClosed) _eventsController.add(ev);
    }
  }

  void _trackReceivedEvent(WorkEvent ev) {
    if (ev.sessionId.isNotEmpty && ev.sessionId != '_node') {
      final prev = _subscriptions[ev.sessionId] ?? 0;
      if (ev.seq > prev) _subscriptions[ev.sessionId] = ev.seq;
    }
  }

  Future<void> _resubscribeAllOverWs() async {
    for (final entry in _subscriptions.entries.toList()) {
      try {
        await sendRpc('session.subscribe', {'session_id': entry.key, 'last_seq': entry.value});
      } catch (_) {}
    }
  }

  void _handleDisconnect(String reason) {
    if (_closed) return;
    unawaited(_teardownStreams());
    if (!_wantConnected) {
      _setConnectionState(WorkConnectionState.disconnected);
      return;
    }
    _setConnectionState(WorkConnectionState.reconnecting, reason);
    final backoffSec = min(30, 1 << min(_reconnectAttempt, 5));
    _reconnectAttempt++;
    final jitterMs = Random().nextInt(400);
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(seconds: backoffSec, milliseconds: jitterMs), () {
      unawaited(_connectInternal());
    });
  }

  Future<void> _teardownStreams() async {
    _pingTimer?.cancel();
    _pingTimer = null;
    final sseCancel = _sseCancel;
    _sseCancel = null;
    sseCancel?.cancel();
    try {
      await _sseSub?.cancel();
    } catch (_) {}
    _sseSub = null;
    try {
      await _wsSub?.cancel();
    } catch (_) {}
    _wsSub = null;
    final ws = _ws;
    _ws = null;
    if (ws != null) {
      try {
        await ws.close();
      } catch (_) {}
    }
    for (final completer in _pendingRpc.values) {
      if (!completer.isCompleted) {
        completer.completeError(ApiException('Connection closed'));
      }
    }
    _pendingRpc.clear();
  }

  void _setConnectionState(WorkConnectionState next, [String? error]) {
    if (_connectionState == next && error == null) return;
    _connectionState = next;
    _onConnectionStateChanged?.call(next, error);
  }

  /// Subscribes to live + replay events for [sessionId] starting after [lastSeq].
  Future<void> subscribeSession(String sessionId, {int lastSeq = 0}) async {
    _subscriptions[sessionId] = lastSeq;
    if (_ws != null) {
      await sendRpc('session.subscribe', {'session_id': sessionId, 'last_seq': lastSeq});
    } else if (_connectionState == WorkConnectionState.degradedSse) {
      // Refresh SSE stream with updated subscription cursor list.
      await _startSseFallback('Updating SSE subscriptions');
    }
  }

  /// Unsubscribes from events for [sessionId].
  Future<void> unsubscribeSession(String sessionId) async {
    _subscriptions.remove(sessionId);
    if (_ws != null) {
      try {
        await sendRpc('session.unsubscribe', {'session_id': sessionId});
      } catch (_) {}
    }
  }

  /// Sends a `stream.ack` cursor update so the daemon cancels pending push webhooks.
  Future<void> sendAck(String sessionId, int seq) async {
    final prev = _subscriptions[sessionId] ?? 0;
    if (seq > prev) _subscriptions[sessionId] = seq;
    try {
      await sendRpc('stream.ack', {'session_id': sessionId, 'seq': seq});
    } catch (_) {}
  }

  /// Sends an RPC control frame over active WSS, falling back to `POST /api/v1/rpc`.
  Future<Map<String, dynamic>> sendRpc(String method, Map<String, dynamic> params, {String? clientMsgId}) async {
    final id = newId();
    final frame = <String, dynamic>{
      'id': id,
      if (clientMsgId != null && clientMsgId.isNotEmpty) 'client_msg_id': clientMsgId,
      'method': method,
      'params': params,
    };

    final ws = _ws;
    if (ws != null && ws.readyState == WebSocket.open) {
      final completer = Completer<Map<String, dynamic>>();
      _pendingRpc[id] = completer;
      ws.add(jsonEncode(frame));
      return completer.future.timeout(
        _requestTimeout,
        onTimeout: () {
          _pendingRpc.remove(id);
          throw TimeoutException('RPC "$method" timed out', _requestTimeout);
        },
      );
    }

    // Fallback to HTTP POST /api/v1/rpc.
    final decoded = await _requestJson('POST', '/api/v1/rpc', body: frame);
    if (decoded is Map) {
      final map = asMap(decoded);
      if (map.containsKey('ok') && !asBool(map['ok'])) {
        throw ApiException(asStr(map['error'], 'RPC "$method" failed'));
      }
      return asMap(map['result'] ?? map);
    }
    return <String, dynamic>{};
  }

  // ------------------------------------------------------------- REST APIs

  Future<WorkNodeCapabilities> fetchCapabilities() async {
    final data = await _requestJson('GET', '/api/v1/node/capabilities');
    return WorkNodeCapabilities.fromJson(asMap(data));
  }

  /// Updates node-level sandbox network access via `PUT /api/v1/node/config`.
  ///
  /// Returns the server-confirmed value, or `null` when an older daemon
  /// responds with HTTP 404 or 405.
  Future<bool?> updateNodeSandboxNetwork(bool enabled) async {
    try {
      final data = await _requestJson('PUT', '/api/v1/node/config', body: {'sandbox_network': enabled});
      final res = asMap(data);
      return asBool(res['sandbox_network'] ?? res['sandboxNetwork'], enabled);
    } on ApiException catch (e) {
      if (e.status == 404 || e.status == 405) return null;
      rethrow;
    }
  }

  /// Fetches cloud-persisted Git/GitHub configuration and binary status via
  /// `GET /api/v1/node/git`.
  ///
  /// Throws [ApiException] with `status == 404` on older servers prior to v2.9.3.
  Future<WorkNodeGitConfig> getNodeGitConfig() async {
    final data = await _requestJson('GET', '/api/v1/node/git');
    return WorkNodeGitConfig.fromJson(asMap(data));
  }

  /// Updates cloud-persisted Git identity, GitHub PAT, and runtime options via
  /// `PUT /api/v1/node/git`.
  ///
  /// Throws [ApiException] with HTTP 400 when live verification rejects an
  /// invalid token, or HTTP 404 on older servers.
  Future<WorkNodeGitConfig> updateNodeGitConfig({
    String? token,
    bool keepExistingToken = false,
    String? authorName,
    String? email,
    String? gitHost,
    String? apiBase,
    bool? preferHttps,
    bool? configureGhCli,
    bool verify = true,
    bool allowUnverified = false,
  }) async {
    final data = await _requestJson(
      'PUT',
      '/api/v1/node/git',
      body: <String, dynamic>{
        if (token != null) 'token': token.trim(),
        if (keepExistingToken) 'keep_existing_token': true,
        if (authorName != null) 'author_name': authorName.trim(),
        if (email != null) 'email': email.trim(),
        if (gitHost != null) 'git_host': gitHost.trim(),
        if (apiBase != null) 'api_base': apiBase.trim(),
        'prefer_https': ?preferHttps,
        'configure_gh_cli': ?configureGhCli,
        'verify': verify,
        'allow_unverified': allowUnverified,
      },
      timeout: const Duration(seconds: 25),
    );
    return WorkNodeGitConfig.fromJson(asMap(data));
  }

  /// Clears cloud-persisted GitHub credentials across all contributor buckets via
  /// `DELETE /api/v1/node/git`.
  Future<WorkNodeGitConfig> clearNodeGitConfig() async {
    final data = await _requestJson('DELETE', '/api/v1/node/git');
    return WorkNodeGitConfig.fromJson(asMap(data));
  }

  /// Runs the 4-stage cloud Git diagnostic (`git_binary`, `git_identity`,
  /// `github_token`, `git_remote`) via `POST /api/v1/node/git/check`.
  Future<WorkNodeGitCheckResult> checkNodeGitConfig({String? candidateToken}) async {
    final trimmed = candidateToken?.trim() ?? '';
    final data = await _requestJson(
      'POST',
      '/api/v1/node/git/check',
      body: trimmed.isEmpty ? const <String, dynamic>{} : {'token': trimmed},
      timeout: const Duration(seconds: 40),
    );
    return WorkNodeGitCheckResult.fromJson(asMap(data));
  }

  /// Attempts non-interactive Git installation on the remote node via
  /// `POST /api/v1/node/git/install`.
  Future<Map<String, dynamic>> installNodeGit() async {
    final data = await _requestJson(
      'POST',
      '/api/v1/node/git/install',
      body: const <String, dynamic>{},
      timeout: const Duration(seconds: 120),
    );
    return asMap(data);
  }

  Future<WorkSyncResponse> syncSnapshot(WorkEnvelopeV1 envelope) async {
    final data = await _requestJson('POST', '/api/v1/sync/snapshot', body: envelope.toJson());
    return WorkSyncResponse.fromJson(asMap(data));
  }

  Future<WorkSyncResponse> syncDelta(WorkEnvelopeV1 envelope) async {
    final data = await _requestJson('POST', '/api/v1/sync/delta', body: envelope.toJson());
    return WorkSyncResponse.fromJson(asMap(data));
  }

  Future<void> revokeSync(List<String> entityIds) async {
    await _requestJson('POST', '/api/v1/sync/revoke', body: {'entity_ids': entityIds});
  }

  Future<List<WorkSyncConflict>> listSyncConflicts() async {
    final data = await _requestJson('GET', '/api/v1/sync/conflicts');
    if (data is List) return mapList(data, WorkSyncConflict.fromJson);
    return mapList(asMap(data)['conflicts'], WorkSyncConflict.fromJson);
  }

  Future<WorkVaultSyncStatus> fetchSyncStatus() async {
    final data = await _requestJson('GET', '/api/v1/sync/status');
    return WorkVaultSyncStatus.fromJson(asMap(data));
  }

  Future<void> resolveSyncConflict(String entityId, String resolution) async {
    await _requestJson(
      'POST',
      '/api/v1/sync/conflicts/resolve',
      body: {'entity_id': entityId, 'resolution': resolution},
    );
  }

  Future<List<WorkWorkspaceInfo>> listWorkspaces() async {
    final data = await _requestJson('GET', '/api/v1/workspaces');
    if (data is List) return mapList(data, WorkWorkspaceInfo.fromJson);
    return mapList(asMap(data)['workspaces'], WorkWorkspaceInfo.fromJson);
  }

  Future<WorkWorkspaceInfo> createWorkspace({
    String mode = 'existing',
    String? name,
    String? path,
    String? repoUrl,
    String? branch,
    bool gitInit = false,
    String? githubToken,
    String? adoptKey,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/workspaces',
      body: {
        'mode': mode,
        if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
        if (path != null && path.trim().isNotEmpty) 'path': path.trim(),
        if (repoUrl != null && repoUrl.trim().isNotEmpty) 'repo_url': repoUrl.trim(),
        if (branch != null && branch.trim().isNotEmpty) 'branch': branch.trim(),
        if (gitInit) 'git_init': true,
        if (githubToken != null && githubToken.trim().isNotEmpty) 'github_token': githubToken.trim(),
        if (adoptKey != null && adoptKey.trim().isNotEmpty) 'adopt_key': adoptKey.trim(),
      },
    );
    final map = asMap(data);
    final wsMap = map['workspace'] is Map ? asMap(map['workspace']) : map;
    return WorkWorkspaceInfo.fromJson(wsMap);
  }

  Future<WorkWorkspaceInfo> updateWorkspace(
    String workspaceId, {
    String? name,
    String? path,
    bool createIfMissing = false,
    bool moveFiles = false,
    String? defaultEngine,
    String? defaultModel,
    String? approvalPolicy,
    bool? sandboxNetwork,
    bool? pinned,
  }) async {
    final wid = Uri.encodeComponent(workspaceId);
    final data = await _requestJson(
      'PATCH',
      '/api/v1/workspaces/$wid',
      body: {
        if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
        if (path != null && path.trim().isNotEmpty) 'path': path.trim(),
        if (createIfMissing) 'create_if_missing': true,
        if (moveFiles) 'move_files': true,
        if (defaultEngine != null && defaultEngine.trim().isNotEmpty) 'default_engine': defaultEngine.trim(),
        if (defaultModel != null && defaultModel.trim().isNotEmpty) 'default_model': defaultModel.trim(),
        if (approvalPolicy != null && approvalPolicy.trim().isNotEmpty) 'approval_policy': approvalPolicy.trim(),
        'sandbox_network': ?sandboxNetwork,
        'pinned': ?pinned,
      },
    );
    final map = asMap(data);
    final wsMap = map['workspace'] is Map ? asMap(map['workspace']) : map;
    return WorkWorkspaceInfo.fromJson(wsMap);
  }

  Future<WorkWorkspaceInfo> adoptWorkspace({
    required String workspaceKey,
    String? name,
    String? path,
    bool createIfMissing = false,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/workspaces/adopt',
      body: {
        'workspace_key': workspaceKey.trim(),
        if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
        if (path != null && path.trim().isNotEmpty) 'path': path.trim(),
        if (createIfMissing) 'create_if_missing': true,
      },
    );
    final map = asMap(data);
    final wsMap = map['workspace'] is Map ? asMap(map['workspace']) : map;
    return WorkWorkspaceInfo.fromJson(wsMap);
  }

  Future<WorkRemoteDirListing> listRemoteDirs({String? path, bool includeHidden = false}) async {
    final query = <String, String>{
      if (path != null && path.trim().isNotEmpty) 'path': path.trim(),
      if (includeHidden) 'include_hidden': '1',
    };
    final data = await _requestJson('GET', '/api/v1/fs/dirs', query: query.isEmpty ? null : query);
    return WorkRemoteDirListing.fromJson(asMap(data));
  }

  Future<void> deleteWorkspace(String workspaceId, {bool deleteFiles = false, bool deleteSessions = false}) async {
    final wid = Uri.encodeComponent(workspaceId);
    final query = <String, String>{if (deleteFiles) 'delete_files': '1', if (deleteSessions) 'delete_sessions': '1'};
    await _requestJson('DELETE', '/api/v1/workspaces/$wid', query: query.isEmpty ? null : query);
  }

  Future<Map<String, dynamic>> purgeOrphanWorkspace(
    String workspaceKey, {
    bool deleteFiles = true,
    bool deleteSessions = true,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/workspaces/purge-orphan',
      body: {'workspace_key': workspaceKey, 'delete_files': deleteFiles, 'delete_sessions': deleteSessions},
    );
    return asMap(data);
  }

  Future<List<WorkFileEntry>> listFiles(String workspaceId, {String path = '', int depth = 2}) async {
    final wid = Uri.encodeComponent(workspaceId);
    final data = await _requestJson(
      'GET',
      '/api/v1/workspaces/$wid/tree',
      query: {if (path.isNotEmpty) 'path': path, 'depth': '$depth'},
    );
    if (data is List) return mapList(data, WorkFileEntry.fromJson);
    final map = asMap(data);
    return mapList(map['entries'] ?? map['files'], WorkFileEntry.fromJson);
  }

  Future<WorkFileContent> readFile(String workspaceId, String path, {int? start, int? end}) async {
    final wid = Uri.encodeComponent(workspaceId);
    final query = <String, String>{'path': path};
    final extraHeaders = <String, String>{};
    if (start != null) {
      extraHeaders['Range'] = 'bytes=$start-${end ?? ''}';
    }
    final resp = await _requestRaw('GET', '/api/v1/workspaces/$wid/file', query: query, extraHeaders: extraHeaders);
    final contentType = resp.headers['content-type'] ?? 'text/plain';
    if (contentType.contains('application/json')) {
      final map = asMap(tryJsonDecode(resp.body));
      final rawContent = asStr(map['content']);
      return WorkFileContent(
        path: asStr(map['path'], path),
        content: rawContent,
        size: asInt(map['size'], resp.bodyBytes.length),
        etag: asStr(map['etag'], resp.headers['etag'] ?? ''),
        mimeType: asStr(map['mime_type'], contentType),
        isBinary: asBool(map['is_binary']),
        truncated: asBool(map['truncated']),
      );
    }
    return WorkFileContent(
      path: path,
      content: utf8.decode(resp.bodyBytes, allowMalformed: true),
      size: resp.bodyBytes.length,
      etag: resp.headers['etag'] ?? '',
      mimeType: contentType,
      isBinary: contentType.startsWith('application/octet-stream'),
    );
  }

  Future<DownloadedWorkFile> downloadWorkspaceFile(
    String workspaceId,
    String path, {
    void Function(int received, int? total)? onProgress,
  }) async {
    final wid = Uri.encodeComponent(workspaceId);
    try {
      return await _downloadFileRaw(
        '/api/v1/workspaces/$wid/download',
        query: {'path': path},
        fallbackPath: path,
        onProgress: onProgress,
      );
    } on ApiException catch (e) {
      if (e.status != 404 && e.status != 405) rethrow;
      final file = await readFile(workspaceId, path);
      if (file.isBinary) {
        throw ApiException('Binary file download is not supported by this server version', status: 404);
      }
      final bytes = Uint8List.fromList(utf8.encode(file.content));
      onProgress?.call(bytes.length, bytes.length);
      final resolvedPath = file.path.isNotEmpty ? file.path : path;
      return DownloadedWorkFile(
        filename: _basenameOf(resolvedPath),
        bytes: bytes,
        mimeType: file.mimeType.isNotEmpty ? file.mimeType : 'text/plain',
        path: resolvedPath,
      );
    }
  }

  Future<Map<String, dynamic>> gitInit(String workspaceId) async {
    final wid = Uri.encodeComponent(workspaceId);
    final data = await _requestJson('POST', '/api/v1/workspaces/$wid/git/init', body: const <String, dynamic>{});
    return asMap(data);
  }

  Future<WorkGitStatus> gitStatus(String workspaceId) async {
    final wid = Uri.encodeComponent(workspaceId);
    final data = await _requestJson('GET', '/api/v1/workspaces/$wid/git/status');
    return WorkGitStatus.fromJson(asMap(data));
  }

  Future<List<WorkDiffFile>> gitDiff(String workspaceId, {String? path}) async {
    final res = await gitDiffSummary(workspaceId, path: path);
    return res.files;
  }

  Future<({List<WorkDiffFile> files, WorkDiffSummary summary})> gitDiffSummary(
    String workspaceId, {
    String? path,
  }) async {
    final wid = Uri.encodeComponent(workspaceId);
    final dynamic data;
    try {
      data = await _requestJson(
        'GET',
        '/api/v1/workspaces/$wid/git/diff',
        query: {if (path != null && path.isNotEmpty) 'path': path},
      );
    } on ApiException catch (e) {
      if (_isNotGitRepoError(e)) {
        return (files: const <WorkDiffFile>[], summary: const WorkDiffSummary());
      }
      rethrow;
    }
    if (data is List) {
      final files = mapList(data, WorkDiffFile.fromJson);
      final additions = files.fold<int>(0, (sum, f) => sum + f.additions);
      final deletions = files.fold<int>(0, (sum, f) => sum + f.deletions);
      return (
        files: files,
        summary: WorkDiffSummary(filesChanged: files.length, additions: additions, deletions: deletions),
      );
    }
    final map = asMap(data);
    if (map['is_git_repo'] == false) {
      return (files: const <WorkDiffFile>[], summary: const WorkDiffSummary());
    }
    final files = mapList(map['files'], WorkDiffFile.fromJson);
    final additions = asInt(
      map['total_additions'] ?? map['additions'],
      files.fold<int>(0, (sum, f) => sum + f.additions),
    );
    final deletions = asInt(
      map['total_deletions'] ?? map['deletions'],
      files.fold<int>(0, (sum, f) => sum + f.deletions),
    );
    final filesChanged = asInt(map['files_changed'] ?? map['filesChanged'], files.length);
    return (
      files: files,
      summary: WorkDiffSummary(filesChanged: filesChanged, additions: additions, deletions: deletions),
    );
  }

  Future<void> gitStage(String wid, {List<String> paths = const [], bool all = false}) async {
    final encoded = Uri.encodeComponent(wid);
    await _requestJson('POST', '/api/v1/workspaces/$encoded/git/stage', body: {'paths': paths, 'all': all});
  }

  Future<WorkGitCommitResult> gitCommit(String wid, {required String message}) async {
    final encoded = Uri.encodeComponent(wid);
    final data = await _requestJson('POST', '/api/v1/workspaces/$encoded/git/commit', body: {'message': message});
    return WorkGitCommitResult.fromJson(asMap(data));
  }

  Future<Map<String, dynamic>> gitPush(String wid, {String? branch, bool setUpstream = true}) async {
    final encoded = Uri.encodeComponent(wid);
    final data = await _requestJson(
      'POST',
      '/api/v1/workspaces/$encoded/git/push',
      body: {if (branch != null && branch.trim().isNotEmpty) 'branch': branch.trim(), 'set_upstream': setUpstream},
    );
    return asMap(data);
  }

  Future<Map<String, dynamic>> gitPull(String wid) async {
    final encoded = Uri.encodeComponent(wid);
    final data = await _requestJson('POST', '/api/v1/workspaces/$encoded/git/pull', body: const <String, dynamic>{});
    return asMap(data);
  }

  Future<List<WorkGitBranch>> gitBranches(String wid) async {
    final encoded = Uri.encodeComponent(wid);
    final dynamic data;
    try {
      data = await _requestJson('GET', '/api/v1/workspaces/$encoded/git/branches');
    } on ApiException catch (e) {
      if (_isNotGitRepoError(e)) return const [];
      rethrow;
    }
    if (data is List) return mapList(data, WorkGitBranch.fromJson);
    final map = asMap(data);
    if (map['is_git_repo'] == false) return const [];
    return mapList(map['branches'], WorkGitBranch.fromJson);
  }

  Future<Map<String, dynamic>> gitCheckout(String wid, {required String branch, bool create = false}) async {
    final encoded = Uri.encodeComponent(wid);
    final data = await _requestJson(
      'POST',
      '/api/v1/workspaces/$encoded/git/checkout',
      body: {'branch': branch.trim(), 'create': create},
    );
    return asMap(data);
  }

  Future<WorkGitCommitResult> gitSync(String wid, {required String message, String? branch}) async {
    final encoded = Uri.encodeComponent(wid);
    final data = await _requestJson(
      'POST',
      '/api/v1/workspaces/$encoded/git/sync',
      body: {'message': message, if (branch != null && branch.trim().isNotEmpty) 'branch': branch.trim()},
    );
    return WorkGitCommitResult.fromJson(asMap(data));
  }

  Future<WorkGitHubPrResult> createGitHubPr(
    String wid, {
    required String title,
    String body = '',
    String? base,
    String? head,
  }) async {
    final encoded = Uri.encodeComponent(wid);
    final data = await _requestJson(
      'POST',
      '/api/v1/workspaces/$encoded/github/pr',
      body: {
        'title': title.trim(),
        'body': body,
        if (base != null && base.trim().isNotEmpty) 'base': base.trim(),
        if (head != null && head.trim().isNotEmpty) 'head': head.trim(),
      },
    );
    final map = asMap(data);
    return WorkGitHubPrResult.fromJson(map['pr'] is Map ? asMap(map['pr']) : map);
  }

  Future<List<WorkAgentInfo>> listAgents(String sessionId) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson('GET', '/api/v1/sessions/$sid/agents');
    final rawList = data is List ? data : asList(asMap(data)['agents']);
    return rawList
        .whereType<Map<dynamic, dynamic>>()
        .map((raw) => WorkAgentInfo.fromJson(asMap(raw), sessionId: sessionId))
        .toList();
  }

  Future<List<WorkAgentInfo>> listAllNodeAgents() async {
    final data = await _requestJson('GET', '/api/v1/agents');
    final rawList = data is List ? data : asList(asMap(data)['agents']);
    return rawList.whereType<Map<dynamic, dynamic>>().map((raw) => WorkAgentInfo.fromJson(asMap(raw))).toList();
  }

  Future<WorkAgentInfo> spawnAgent(
    String sessionId, {
    required String name,
    required String role,
    required String prompt,
    String? modelRef,
    String? reasoningEffort,
  }) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson(
      'POST',
      '/api/v1/sessions/$sid/agents',
      body: {
        'name': name.trim(),
        'role': role.trim(),
        'prompt': prompt.trim(),
        if (modelRef != null && modelRef.trim().isNotEmpty) 'model_ref': modelRef.trim(),
        if (reasoningEffort != null && reasoningEffort.trim().isNotEmpty) 'reasoning_effort': reasoningEffort.trim(),
      },
    );
    final map = asMap(data);
    final agentMap = map['agent'] is Map ? asMap(map['agent']) : map;
    return WorkAgentInfo.fromJson(agentMap, sessionId: sessionId);
  }

  Future<void> cancelAgent(String sessionId, String agentId) async {
    final sid = Uri.encodeComponent(sessionId);
    final aid = Uri.encodeComponent(agentId);
    await _requestJson('POST', '/api/v1/sessions/$sid/agents/$aid/cancel', body: const <String, dynamic>{});
  }

  Future<({WorkAgentInfo? agent, List<WorkEvent> events})> fetchAgentEvents(String sessionId, String agentId) async {
    final sid = Uri.encodeComponent(sessionId);
    final aid = Uri.encodeComponent(agentId);
    final dynamic data;
    try {
      data = await _requestJson('GET', '/api/v1/sessions/$sid/agents/$aid/events');
    } on ApiException catch (e) {
      if (e.status == 404 || e.status == 405) {
        return (agent: null, events: const <WorkEvent>[]);
      }
      rethrow;
    }
    if (data is List) {
      final events = data.whereType<Map<dynamic, dynamic>>().map((raw) {
        final evMap = asMap(raw);
        return WorkEvent.fromJson({
          ...evMap,
          if (asStr(evMap['session_id'] ?? evMap['sessionId']).isEmpty) 'session_id': sessionId,
          if (asStr(evMap['node_id'] ?? evMap['nodeId']).isEmpty) 'node_id': _node.id,
        });
      }).toList();
      return (agent: null, events: events);
    }
    final map = asMap(data);
    final agentMap = asMapOrNull(map['agent']);
    final agent = agentMap == null ? null : WorkAgentInfo.fromJson(agentMap, sessionId: sessionId);
    final rawEvents = asList(map['events']);
    final events = rawEvents.whereType<Map<dynamic, dynamic>>().map((raw) {
      final evMap = asMap(raw);
      return WorkEvent.fromJson({
        ...evMap,
        if (asStr(evMap['session_id'] ?? evMap['sessionId']).isEmpty) 'session_id': sessionId,
        if (asStr(evMap['node_id'] ?? evMap['nodeId']).isEmpty) 'node_id': _node.id,
      });
    }).toList();
    return (agent: agent, events: events);
  }

  Future<List<WorkSkillInfo>> listSkills({String? workspaceId}) async {
    final trimmed = workspaceId?.trim() ?? '';
    final sendWorkspace = trimmed.isNotEmpty && trimmed != '_none' && trimmed != '.';
    final data = await _requestJson('GET', '/api/v1/skills', query: {if (sendWorkspace) 'workspace_id': trimmed});
    if (data is List) return mapList(data, WorkSkillInfo.fromJson);
    return mapList(asMap(data)['skills'], WorkSkillInfo.fromJson);
  }

  Future<WorkSkillInfo> createSkill({
    required String slug,
    required String name,
    String description = '',
    required String content,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/skills',
      body: {'slug': slug.trim(), 'name': name.trim(), 'description': description.trim(), 'content': content},
    );
    final map = asMap(data);
    return WorkSkillInfo.fromJson(map['skill'] is Map ? asMap(map['skill']) : map);
  }

  Future<WorkSkillInfo> updateSkill(
    String slug, {
    String? name,
    String? description,
    String? content,
    bool? enabled,
  }) async {
    final encoded = Uri.encodeComponent(slug);
    final data = await _requestJson(
      'PUT',
      '/api/v1/skills/$encoded',
      body: {'name': ?name, 'description': ?description, 'content': ?content, 'enabled': ?enabled},
    );
    final map = asMap(data);
    return WorkSkillInfo.fromJson(map['skill'] is Map ? asMap(map['skill']) : map);
  }

  Future<void> deleteSkill(String slug) async {
    final encoded = Uri.encodeComponent(slug);
    await _requestJson('DELETE', '/api/v1/skills/$encoded');
  }

  Future<WorkCheckpoint> createCheckpoint(String workspaceId, {String label = ''}) async {
    final wid = Uri.encodeComponent(workspaceId);
    final sanitized = label
        .trim()
        .replaceAll(RegExp(r'[^a-zA-Z0-9._-]+'), '-')
        .replaceAll(RegExp(r'\.{2,}'), '.')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    final turnId = sanitized.length > 64 ? sanitized.substring(0, 64) : sanitized;
    final data = await _requestJson(
      'POST',
      '/api/v1/workspaces/$wid/git/checkpoint',
      body: {if (turnId.isNotEmpty) 'turn_id': turnId},
    );
    final map = asMap(data);
    final id = asStr(map['checkpoint_id'] ?? map['checkpointId'] ?? map['turn_id'] ?? map['turnId']);
    final ref = asStr(map['git_ref'] ?? map['gitRef'] ?? map['ref_name'] ?? map['tree_oid']);
    return WorkCheckpoint(
      checkpointId: id,
      turnId: asStrOrNull(map['turn_id'] ?? map['turnId']),
      gitRef: ref,
      summary: label.trim().isNotEmpty ? label.trim() : asStr(map['summary']),
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  Future<void> rollbackCheckpoint(String workspaceId, String checkpointId) async {
    final wid = Uri.encodeComponent(workspaceId);
    await _requestJson(
      'POST',
      '/api/v1/workspaces/$wid/git/rollback',
      body: {'checkpoint_id': checkpointId, 'turn_id': checkpointId},
    );
  }

  Future<void> revertHunk(String workspaceId, {required String path, required int hunkIndex}) async {
    final wid = Uri.encodeComponent(workspaceId);
    await _requestJson(
      'POST',
      '/api/v1/workspaces/$wid/git/revert-hunk',
      body: {'path': path, 'hunk_index': hunkIndex},
    );
  }

  Future<WorkNodeMetrics> fetchNodeMetrics() async {
    final data = await _requestJson('GET', '/api/v1/node/metrics');
    return WorkNodeMetrics.fromJson(asMap(data));
  }

  Future<WorkStorageOverview> fetchStorageOverview() async {
    final data = await _requestJson('GET', '/api/v1/storage/overview');
    return WorkStorageOverview.fromJson(asMap(data));
  }

  Future<List<WorkScratchFile>> listScratchFiles() async {
    final data = await _requestJson('GET', '/api/v1/storage/scratch');
    if (data is List) return mapList(data, WorkScratchFile.fromJson);
    return mapList(asMap(data)['files'], WorkScratchFile.fromJson);
  }

  Future<WorkFileContent> readScratchFile(String relPath) async {
    final data = await _requestJson('GET', '/api/v1/storage/scratch/file', query: {'path': relPath});
    final map = asMap(data);
    return WorkFileContent(
      path: asStr(map['path'], relPath),
      content: asStr(map['content']),
      size: asInt(map['size_bytes'] ?? map['size']),
      isBinary: asBool(map['is_binary'] ?? map['isBinary']),
      truncated: asBool(map['truncated']),
    );
  }

  Future<DownloadedWorkFile> downloadScratchFile(
    String relPath, {
    void Function(int received, int? total)? onProgress,
  }) async {
    try {
      return await _downloadFileRaw(
        '/api/v1/storage/scratch/download',
        query: {'path': relPath},
        fallbackPath: relPath,
        onProgress: onProgress,
      );
    } on ApiException catch (e) {
      if (e.status != 404 && e.status != 405) rethrow;
      final file = await readScratchFile(relPath);
      if (file.isBinary) {
        throw ApiException('Binary scratch file download is not supported by this server version', status: 404);
      }
      final bytes = Uint8List.fromList(utf8.encode(file.content));
      onProgress?.call(bytes.length, bytes.length);
      final resolvedPath = file.path.isNotEmpty ? file.path : relPath;
      return DownloadedWorkFile(
        filename: _basenameOf(resolvedPath),
        bytes: bytes,
        mimeType: file.mimeType.isNotEmpty ? file.mimeType : 'text/plain',
        path: resolvedPath,
      );
    }
  }

  Future<Map<String, dynamic>> deleteScratchFile(String relPath) async {
    final data = await _requestJson('DELETE', '/api/v1/storage/scratch', query: {'path': relPath});
    return asMap(data);
  }

  Future<Map<String, dynamic>> clearAllScratchFiles() async {
    final data = await _requestJson('DELETE', '/api/v1/storage/scratch', query: const {'all': '1'});
    return asMap(data);
  }

  Future<WorkCleanResult> cleanWorkspaceCache(String workspaceId, {List<String>? categories}) async {
    final wid = Uri.encodeComponent(workspaceId);
    final data = await _requestJson(
      'POST',
      '/api/v1/storage/workspaces/$wid/clean',
      body: {if (categories != null && categories.isNotEmpty) 'categories': categories},
    );
    return WorkCleanResult.fromJson(asMap(data));
  }

  Future<WorkPruneResult> pruneNodeStorage({
    bool blobs = false,
    bool staging = false,
    bool archivedSessions = false,
    bool scratch = false,
    bool vacuumDb = false,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/storage/prune',
      body: {
        'blobs': blobs,
        'staging': staging,
        'archived_sessions': archivedSessions,
        'scratch': scratch,
        'vacuum_db': vacuumDb,
      },
    );
    return WorkPruneResult.fromJson(asMap(data));
  }

  Future<({int deletedCount, int freedEvents})> bulkDeleteSessions(
    List<String> sessionIds, {
    bool hardDelete = false,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/sessions/bulk-delete',
      body: {'session_ids': sessionIds, 'hard_delete': hardDelete},
    );
    final map = asMap(data);
    return (
      deletedCount: asInt(map['deleted_count'] ?? map['deletedCount']),
      freedEvents: asInt(map['freed_events'] ?? map['freedEvents']),
    );
  }

  Future<Map<String, dynamic>> compactSession(String sessionId) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson(
      'POST',
      '/api/v1/sessions/$sid/compact',
      body: const <String, dynamic>{},
      timeout: const Duration(seconds: 60),
    );
    return asMap(data);
  }

  Future<Map<String, dynamic>> reviewSession(
    String sessionId, {
    String instructions = '',
    String baseBranch = '',
    String commitSha = '',
  }) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson(
      'POST',
      '/api/v1/sessions/$sid/review',
      body: {
        if (instructions.trim().isNotEmpty) 'instructions': instructions.trim(),
        if (baseBranch.trim().isNotEmpty) 'base_branch': baseBranch.trim(),
        if (commitSha.trim().isNotEmpty) 'commit_sha': commitSha.trim(),
      },
    );
    return asMap(data);
  }

  Future<WorkUploadedAttachment> uploadSessionAttachment(
    String sessionId, {
    required String filename,
    required Uint8List bytes,
    String mimeType = 'application/octet-stream',
  }) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson(
      'POST',
      '/api/v1/sessions/$sid/attachments',
      body: {'filename': filename, 'mime_type': mimeType, 'data_base64': base64Encode(bytes)},
    );
    return WorkUploadedAttachment.fromJson(asMap(data));
  }

  Future<Map<String, dynamic>> revertSession(
    String sessionId, {
    String beforeTurnId = '',
    bool revertFiles = false,
  }) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson(
      'POST',
      '/api/v1/sessions/$sid/revert',
      body: {if (beforeTurnId.trim().isNotEmpty) 'before_turn_id': beforeTurnId.trim(), 'revert_files': revertFiles},
    );
    return asMap(data);
  }

  Future<Map<String, dynamic>> runSessionShell(String sessionId, String command, {int timeoutMs = 60000}) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson(
      'POST',
      '/api/v1/sessions/$sid/shell',
      body: {'command': command, if (timeoutMs > 0) 'timeout_ms': timeoutMs},
    );
    return asMap(data);
  }

  Future<List<WorkMcpServerStatus>> fetchSessionMcpStatus(String sessionId) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson('GET', '/api/v1/sessions/$sid/mcp');
    if (data is List) return mapList(data, WorkMcpServerStatus.fromJson);
    final map = asMap(data);
    return mapList(map['servers'] ?? map['data'] ?? map['mcp_servers'], WorkMcpServerStatus.fromJson);
  }

  Future<({List<WorkMcpServerStatus> servers, bool reloaded, String reloadError, String liveError})> reloadSessionMcp(
    String sessionId,
  ) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson('POST', '/api/v1/sessions/$sid/mcp/reload', body: const <String, dynamic>{});
    if (data is List) {
      return (servers: mapList(data, WorkMcpServerStatus.fromJson), reloaded: true, reloadError: '', liveError: '');
    }
    final map = asMap(data);
    final servers = mapList(map['servers'] ?? map['data'] ?? map['mcp_servers'], WorkMcpServerStatus.fromJson);
    final reloadError = asStr(map['reload_error'] ?? map['reloadError']);
    final liveError = asStr(map['live_error'] ?? map['liveError']);
    final reloaded = map.containsKey('reloaded') ? asBool(map['reloaded']) : reloadError.isEmpty;
    return (servers: servers, reloaded: reloaded, reloadError: reloadError, liveError: liveError);
  }

  Future<List<WorkBackgroundTerminal>> listBackgroundTerminals(String sessionId) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson('GET', '/api/v1/sessions/$sid/terminals');
    if (data is List) return mapList(data, WorkBackgroundTerminal.fromJson);
    final map = asMap(data);
    return mapList(map['terminals'] ?? map['data'], WorkBackgroundTerminal.fromJson);
  }

  Future<void> terminateBackgroundTerminal(String sessionId, String processId) async {
    final sid = Uri.encodeComponent(sessionId);
    final pid = Uri.encodeComponent(processId);
    await _requestJson('DELETE', '/api/v1/sessions/$sid/terminals/$pid');
  }

  Future<void> cleanBackgroundTerminals(String sessionId) async {
    final sid = Uri.encodeComponent(sessionId);
    await _requestJson('POST', '/api/v1/sessions/$sid/terminals/clean', body: const <String, dynamic>{});
  }

  Future<({WorkUpdatePolicy policy, WorkPackStatus status})> fetchUpdatePolicy() async {
    final map = asMap(await _requestJson('GET', '/api/v1/admin/update-policy'));
    final statusMap = asMap(map['pack_status'] ?? map['status']);
    final status = WorkPackStatus.fromJson(statusMap);
    final policyMap = asMap(map['policy']);
    final policy = policyMap.isNotEmpty
        ? WorkUpdatePolicy.fromJson(policyMap)
        : (status.policy ?? const WorkUpdatePolicy());
    return (policy: policy, status: status.policy != null ? status : status.copyWith(policy: policy));
  }

  Future<({WorkUpdatePolicy policy, WorkPackStatus status})> saveUpdatePolicy(WorkUpdatePolicy policy) async {
    final map = asMap(await _requestJson('PUT', '/api/v1/admin/update-policy', body: policy.toJson()));
    final statusMap = asMap(map['pack_status'] ?? map['status']);
    final status = WorkPackStatus.fromJson(statusMap);
    final policyMap = asMap(map['policy']);
    final resolvedPolicy = policyMap.isNotEmpty ? WorkUpdatePolicy.fromJson(policyMap) : (status.policy ?? policy);
    return (policy: resolvedPolicy, status: status.policy != null ? status : status.copyWith(policy: resolvedPolicy));
  }

  Future<WorkPackStatus> checkNodeUpdate({bool force = false, String? mirrorPrefix}) async {
    final trimmedMirror = mirrorPrefix?.trim() ?? '';
    try {
      final data = await _requestJson(
        'POST',
        '/api/v1/admin/upgrade/check',
        body: {'force': force, if (trimmedMirror.isNotEmpty) 'mirror': trimmedMirror},
        timeout: const Duration(seconds: 45),
      );
      final map = asMap(data);
      final statusMap = map['pack_status'] is Map ? asMap(map['pack_status']) : map;
      return WorkPackStatus.fromJson(statusMap);
    } on ApiException catch (e) {
      if (e.status != 404 && e.status != 405) rethrow;
      final fallback = await _requestJson(
        'GET',
        '/api/v1/admin/pack/status',
        query: {'check': '1', if (trimmedMirror.isNotEmpty) 'mirror': trimmedMirror},
        timeout: const Duration(seconds: 45),
      );
      return WorkPackStatus.fromJson(asMap(fallback));
    }
  }

  Future<WorkPackStatus> checkWorkPackUpdate({String? mirrorPrefix}) async {
    final data = await _requestJson(
      'GET',
      '/api/v1/pack/status',
      query: {'check': '1', if (mirrorPrefix != null && mirrorPrefix.trim().isNotEmpty) 'mirror': mirrorPrefix.trim()},
      timeout: const Duration(seconds: 45),
    );
    return WorkPackStatus.fromJson(asMap(data));
  }

  static final Expando<WorkRemoteUpgradeResult> _lastUpgradeResults = Expando<WorkRemoteUpgradeResult>(
    'work_last_upgrade_result',
  );

  /// Returns the structured response metadata from the most recent
  /// [triggerRemoteUpgrade] call on [client], or `null` when unavailable
  /// (for example on a test `Fake` override).
  static WorkRemoteUpgradeResult? lastUpgradeResultFor(WorkTransportClient client) => _lastUpgradeResults[client];

  /// Clears cached upgrade metadata for [client] before issuing a new upgrade.
  static void clearLastUpgradeResult(WorkTransportClient client) {
    _lastUpgradeResults[client] = null;
  }

  Future<WorkPackStatus?> triggerRemoteUpgrade({
    String? channel,
    String? mirrorPrefix,
    bool force = false,
    String? targetVersion,
  }) async {
    _lastUpgradeResults[this] = null;
    final data = await _requestJson(
      'POST',
      '/api/v1/admin/upgrade',
      body: {
        if (channel != null && channel.isNotEmpty) 'channel': channel,
        if (mirrorPrefix != null && mirrorPrefix.trim().isNotEmpty) 'mirror': mirrorPrefix.trim(),
        'force': force,
        if (targetVersion != null && targetVersion.trim().isNotEmpty) 'target_version': targetVersion.trim(),
      },
      timeout: const Duration(minutes: 5),
    );
    final map = asMap(data);
    final statusMap = asMap(map['pack_status']);
    final packStatus = statusMap.isEmpty ? null : WorkPackStatus.fromJson(statusMap);
    final alreadyUpToDate = map.containsKey('already_up_to_date') ? asBool(map['already_up_to_date']) : false;
    final restarting = map.containsKey('restarting') ? asBool(map['restarting']) : !alreadyUpToDate;
    final ok = map.containsKey('ok') ? asBool(map['ok'], true) : true;
    final message = asStr(map['message'] ?? map['msg']);
    _lastUpgradeResults[this] = WorkRemoteUpgradeResult(
      ok: ok,
      alreadyUpToDate: alreadyUpToDate,
      restarting: restarting,
      message: message,
      packStatus: packStatus,
      raw: map,
    );
    return packStatus;
  }

  /// Triggers a remote upgrade and returns the full parsed response metadata
  /// (`already_up_to_date`, `restarting`, `message`, and `pack_status`).
  Future<WorkRemoteUpgradeResult> triggerRemoteUpgradeDetailed({
    String? channel,
    String? mirrorPrefix,
    bool force = false,
    String? targetVersion,
  }) async {
    final packStatus = await triggerRemoteUpgrade(
      channel: channel,
      mirrorPrefix: mirrorPrefix,
      force: force,
      targetVersion: targetVersion,
    );
    return _lastUpgradeResults[this] ?? WorkRemoteUpgradeResult(packStatus: packStatus);
  }

  /// Uploads a WorkPack `.tar.gz` bundle in resumable chunks for air-gapped
  /// servers without direct GitHub access, matching Go `updater.HandleChunkUpload`.
  Future<WorkPackStatus> uploadWorkPackChunked(
    Stream<List<int>> byteStream, {
    required int totalSize,
    required String expectedSha256,
    String? manifestJson,
    String? manifestSigB64,
    int chunkSize = 1024 * 1024,
    void Function(double progress, int sentBytes, int totalBytes)? onProgress,
  }) async {
    final uploadId = 'up-${DateTime.now().millisecondsSinceEpoch}-${randomHex(4)}';
    final effectiveChunkSize = chunkSize.clamp(64 * 1024, 4 * 1024 * 1024);
    final buffer = BytesBuilder(copy: false);
    var offset = 0;
    Map<String, dynamic> lastResponse = const {};

    Future<void> sendChunk(Uint8List chunk, {required bool finalize}) async {
      final extraHeaders = <String, String>{
        'Content-Type': 'application/octet-stream',
        'X-Upload-Id': uploadId,
        'X-Chunk-Offset': '$offset',
        'X-Total-Size': '$totalSize',
        'X-Expected-SHA256': expectedSha256.trim().toLowerCase(),
        if (finalize) 'X-Finalize': '1',
        if (finalize && manifestJson != null && manifestJson.isNotEmpty)
          'X-Manifest-Base64': encodeBase64UrlNoPad(utf8.encode(manifestJson)),
        if (finalize && manifestSigB64 != null && manifestSigB64.isNotEmpty) 'X-Manifest-Sig': manifestSigB64.trim(),
      };
      final resp = await _requestRaw('PUT', '/api/v1/admin/upgrade/upload', extraHeaders: extraHeaders, rawBody: chunk);
      lastResponse = asMap(tryJsonDecode(resp.body));
      offset += chunk.length;
      final progress = totalSize > 0 ? (offset / totalSize).clamp(0.0, 1.0) : (finalize ? 1.0 : 0.5);
      onProgress?.call(progress, offset, totalSize);
    }

    await for (final part in byteStream) {
      buffer.add(part);
      while (buffer.length >= effectiveChunkSize) {
        final all = buffer.takeBytes();
        final chunk = Uint8List.sublistView(all, 0, effectiveChunkSize);
        final remaining = Uint8List.sublistView(all, effectiveChunkSize);
        if (remaining.isNotEmpty) buffer.add(remaining);
        final isLast = totalSize > 0 && offset + chunk.length >= totalSize && buffer.isEmpty;
        await sendChunk(chunk, finalize: isLast);
      }
    }

    if (buffer.isNotEmpty || offset == 0) {
      await sendChunk(buffer.takeBytes(), finalize: true);
    }

    final statusJson = asMap(lastResponse['pack_status']);
    return statusJson.isEmpty ? WorkPackStatus.fromJson(lastResponse) : WorkPackStatus.fromJson(statusJson);
  }

  Future<WorkPackStatus> rollbackWorkPack() async {
    final data = await _requestJson('POST', '/api/v1/admin/rollback', body: const <String, dynamic>{});
    final map = asMap(data);
    final statusJson = asMap(map['pack_status']);
    return statusJson.isEmpty ? WorkPackStatus.fromJson(map) : WorkPackStatus.fromJson(statusJson);
  }

  Future<Map<String, dynamic>> sendTestWebhook({WorkWebhookConfig? webhook}) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/notify/test',
      body: webhook == null ? const <String, dynamic>{} : {'webhook': webhook.toJson(withSecrets: true)},
    );
    return asMap(data);
  }

  Future<Map<String, dynamic>> remoteWipe({String scope = 'secrets_only'}) async {
    final data = await _requestJson('POST', '/api/v1/admin/wipe', body: {'scope': scope});
    return asMap(data);
  }

  Future<List<WorkSession>> listRemoteSessions({bool includeArchived = false}) async {
    final data = await _requestJson(
      'GET',
      '/api/v1/sessions',
      query: includeArchived ? const {'include_archived': '1'} : null,
    );
    final rawList = data is List ? data : asList(asMap(data)['sessions']);
    return rawList.whereType<Map<dynamic, dynamic>>().map((raw) {
      final map = asMap(raw);
      return WorkSession.fromJson({...map, if (asStr(map['node_id'] ?? map['nodeId']).isEmpty) 'node_id': _node.id});
    }).toList();
  }

  Future<WorkSession> createRemoteSession({
    required String workspaceId,
    String? title,
    String? modelRef,
    WorkApprovalPolicy? approvalPolicy,
    WorkReasoningEffort? reasoningEffort,
    WorkExecutionTier? executionTier,
    bool? pinned,
    String? engineId,
  }) async {
    final data = await _requestJson(
      'POST',
      '/api/v1/sessions',
      body: {
        'workspace_id': workspaceId,
        if (title != null && title.isNotEmpty) 'title': title,
        if (modelRef != null && modelRef.isNotEmpty) 'model_ref': modelRef,
        if (approvalPolicy != null) 'approval_policy': approvalPolicy.wire,
        if (reasoningEffort != null) 'reasoning_effort': reasoningEffort.wire,
        if (executionTier != null) 'execution_tier': executionTier.wire,
        'pinned': ?pinned,
        if (engineId != null && engineId.isNotEmpty) 'engine_id': engineId,
      },
    );
    final map = asMap(data);
    return WorkSession.fromJson({
      ...map,
      if (asStr(map['node_id'] ?? map['nodeId']).isEmpty) 'node_id': _node.id,
      if (map['workspace_path'] == null && map['workspace_id'] == null && map['workspacePath'] == null)
        'workspace_id': workspaceId,
    });
  }

  Future<WorkSession> forkRemoteSession(String sessionId, {String? title, bool createGitWorktree = false}) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson(
      'POST',
      '/api/v1/sessions/$sid/fork',
      body: {
        if (title != null && title.trim().isNotEmpty) 'title': title.trim(),
        'create_git_worktree': createGitWorktree,
      },
    );
    final map = asMap(data);
    final sessMap = map['session'] is Map ? asMap(map['session']) : map;
    return WorkSession.fromJson({
      ...sessMap,
      if (asStr(sessMap['node_id'] ?? sessMap['nodeId']).isEmpty) 'node_id': _node.id,
    });
  }

  Future<Map<String, dynamic>> topUpSessionBudget(String sessionId, double deltaUsd) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson('POST', '/api/v1/sessions/$sid/budget/topup', body: {'delta_usd': deltaUsd});
    return asMap(data);
  }

  Future<({List<WorkEvent> events, int headSeq, bool hasMore})> fetchSessionEvents(
    String sessionId, {
    int afterSeq = 0,
    int limit = 500,
  }) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson(
      'GET',
      '/api/v1/sessions/$sid/events',
      query: {'after_seq': '$afterSeq', 'limit': '$limit'},
    );
    if (data is List) {
      final events = mapList(data, WorkEvent.fromJson);
      final maxSeq = events.fold<int>(afterSeq, (m, e) => e.seq > m ? e.seq : m);
      return (events: events, headSeq: maxSeq, hasMore: events.length >= limit);
    }
    final map = asMap(data);
    final events = mapList(map['events'], WorkEvent.fromJson);
    final maxSeq = events.fold<int>(afterSeq, (m, e) => e.seq > m ? e.seq : m);
    final headSeq = asInt(map['head_seq'] ?? map['headSeq'], maxSeq);
    final hasMore = map.containsKey('has_more') || map.containsKey('hasMore')
        ? asBool(map['has_more'] ?? map['hasMore'])
        : (events.length >= limit || (events.isNotEmpty && headSeq > maxSeq));
    return (events: events, headSeq: headSeq, hasMore: hasMore);
  }

  Future<WorkSession?> updateRemoteSession(
    String sessionId, {
    String? title,
    String? modelRef,
    WorkApprovalPolicy? approvalPolicy,
    WorkReasoningEffort? reasoningEffort,
    WorkExecutionTier? executionTier,
    bool? pinned,
    String? workspaceId,
    String? gitBranch,
  }) async {
    final sid = Uri.encodeComponent(sessionId);
    final body = <String, dynamic>{
      'title': ?title,
      'model_ref': ?modelRef,
      if (approvalPolicy != null) 'approval_policy': approvalPolicy.wire,
      if (reasoningEffort != null) 'reasoning_effort': reasoningEffort.wire,
      if (executionTier != null) 'execution_tier': executionTier.wire,
      'pinned': ?pinned,
      if (workspaceId != null && workspaceId.trim().isNotEmpty) 'workspace_id': workspaceId.trim(),
      if (gitBranch != null) 'git_branch': gitBranch.trim(),
    };
    if (body.isEmpty) return null;
    try {
      final data = await _requestJson('PATCH', '/api/v1/sessions/$sid', body: body);
      final map = asMap(data);
      final sessMap = map['session'] is Map ? asMap(map['session']) : map;
      if (sessMap.isEmpty) return null;
      return WorkSession.fromJson({
        ...sessMap,
        if (asStr(sessMap['session_id'] ?? sessMap['id']).isEmpty) 'session_id': sessionId,
        if (asStr(sessMap['node_id'] ?? sessMap['nodeId']).isEmpty) 'node_id': _node.id,
      });
    } on ApiException catch (e) {
      if (e.status != 404 && e.status != 405) rethrow;
      final rpcRes = await sendRpc('session.update', {'session_id': sessionId, ...body});
      final sessMap = rpcRes['session'] is Map ? asMap(rpcRes['session']) : rpcRes;
      if (sessMap.isEmpty || (sessMap['session_id'] == null && sessMap['id'] == null)) return null;
      return WorkSession.fromJson({
        ...sessMap,
        if (asStr(sessMap['node_id'] ?? sessMap['nodeId']).isEmpty) 'node_id': _node.id,
      });
    }
  }

  Future<void> markSessionRead(String sessionId, {int? lastReadSeq}) async {
    final sid = Uri.encodeComponent(sessionId);
    try {
      await _requestJson(
        'POST',
        '/api/v1/sessions/$sid/read',
        body: {if (lastReadSeq != null && lastReadSeq > 0) 'last_read_seq': lastReadSeq},
      );
    } on ApiException catch (e) {
      if (e.status == 404 || e.status == 405) return;
      rethrow;
    }
  }

  Future<void> archiveRemoteSession(String sessionId) async {
    final sid = Uri.encodeComponent(sessionId);
    await _requestJson('DELETE', '/api/v1/sessions/$sid');
  }

  Future<WorkSession?> unarchiveRemoteSession(String sessionId) async {
    final sid = Uri.encodeComponent(sessionId);
    dynamic data;
    try {
      data = await _requestJson('POST', '/api/v1/sessions/$sid/unarchive', body: const <String, dynamic>{});
    } on ApiException catch (e) {
      if (e.status != 404 && e.status != 405) rethrow;
      data = await _requestJson('PATCH', '/api/v1/sessions/$sid', body: const {'archived': false});
    }
    if (data == null) return null;
    final map = asMap(data);
    final sessMap = map['session'] is Map ? asMap(map['session']) : map;
    if (sessMap.isEmpty || (sessMap['session_id'] == null && sessMap['id'] == null)) return null;
    return WorkSession.fromJson({
      ...sessMap,
      if (asStr(sessMap['session_id'] ?? sessMap['id']).isEmpty) 'session_id': sessionId,
      if (asStr(sessMap['node_id'] ?? sessMap['nodeId']).isEmpty) 'node_id': _node.id,
    });
  }

  // ------------------------------------------------------------- Cloud Queue

  Future<List<WorkQueuedMessage>> fetchSessionQueue(String sessionId) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson('GET', '/api/v1/sessions/$sid/queue');
    return _parseQueuedMessageList(data);
  }

  Future<({WorkQueuedMessage item, List<WorkQueuedMessage> items})> enqueueSessionTurn(
    String sessionId, {
    required String prompt,
    List<String> images = const [],
    String? modelRef,
    String? reasoningEffort,
    String? executionTier,
    String? approvalPolicy,
    String? clientMsgId,
  }) async {
    final sid = Uri.encodeComponent(sessionId);
    final data = await _requestJson(
      'POST',
      '/api/v1/sessions/$sid/queue',
      body: {
        'prompt': prompt,
        if (images.isNotEmpty) 'images': images,
        if (modelRef != null && modelRef.trim().isNotEmpty) 'model_ref': modelRef.trim(),
        if (reasoningEffort != null && reasoningEffort.trim().isNotEmpty) 'reasoning_effort': reasoningEffort.trim(),
        if (executionTier != null && executionTier.trim().isNotEmpty) 'execution_tier': executionTier.trim(),
        if (approvalPolicy != null && approvalPolicy.trim().isNotEmpty) 'approval_policy': approvalPolicy.trim(),
        if (clientMsgId != null && clientMsgId.trim().isNotEmpty) 'client_msg_id': clientMsgId.trim(),
      },
    );
    final items = _parseQueuedMessageList(data);
    final parsedItem = _parseQueuedMessageItem(data, fallbackItems: items, clientMsgId: clientMsgId);
    final item =
        parsedItem ??
        (items.isNotEmpty
            ? items.last
            : WorkQueuedMessage(
                queueId: '',
                sessionId: sessionId,
                clientMsgId: clientMsgId ?? '',
                prompt: prompt,
                images: images,
                modelRef: modelRef ?? '',
                reasoningEffort: reasoningEffort ?? '',
                executionTier: executionTier ?? '',
                approvalPolicy: approvalPolicy ?? '',
              ));
    return (item: item, items: items.isNotEmpty ? items : [item]);
  }

  Future<({WorkQueuedMessage item, List<WorkQueuedMessage> items})> editQueuedTurn(
    String sessionId,
    String queueId, {
    String? prompt,
    List<String>? images,
    String? modelRef,
    String? reasoningEffort,
    String? executionTier,
    String? approvalPolicy,
  }) async {
    final sid = Uri.encodeComponent(sessionId);
    final qid = Uri.encodeComponent(queueId);
    final data = await _requestJson(
      'PATCH',
      '/api/v1/sessions/$sid/queue/$qid',
      body: {
        'prompt': ?prompt,
        'images': ?images,
        'model_ref': ?modelRef,
        'reasoning_effort': ?reasoningEffort,
        'execution_tier': ?executionTier,
        'approval_policy': ?approvalPolicy,
      },
    );
    final items = _parseQueuedMessageList(data);
    final parsedItem = _parseQueuedMessageItem(data, fallbackItems: items, queueId: queueId);
    final item =
        parsedItem ??
        WorkQueuedMessage(
          queueId: queueId,
          sessionId: sessionId,
          prompt: prompt ?? '',
          images: images ?? const [],
          modelRef: modelRef ?? '',
          reasoningEffort: reasoningEffort ?? '',
          executionTier: executionTier ?? '',
          approvalPolicy: approvalPolicy ?? '',
        );
    return (item: item, items: items);
  }

  Future<({WorkQueuedMessage? item, List<WorkQueuedMessage> items})> popQueuedTurn(
    String sessionId,
    String queueId,
  ) async {
    final sid = Uri.encodeComponent(sessionId);
    final qid = Uri.encodeComponent(queueId);
    final data = await _requestJson('POST', '/api/v1/sessions/$sid/queue/$qid/pop', body: const <String, dynamic>{});
    final items = _parseQueuedMessageList(data);
    final item = _parseQueuedMessageItem(data, fallbackItems: items, queueId: queueId);
    return (item: item, items: items);
  }

  Future<List<WorkQueuedMessage>> deleteQueuedTurn(String sessionId, String queueId) async {
    final sid = Uri.encodeComponent(sessionId);
    final qid = Uri.encodeComponent(queueId);
    final data = await _requestJson('DELETE', '/api/v1/sessions/$sid/queue/$qid');
    return _parseQueuedMessageList(data);
  }

  Future<List<WorkQueuedMessage>> steerQueuedTurn(String sessionId, String queueId) async {
    final sid = Uri.encodeComponent(sessionId);
    final qid = Uri.encodeComponent(queueId);
    final data = await _requestJson('POST', '/api/v1/sessions/$sid/queue/$qid/steer', body: const <String, dynamic>{});
    return _parseQueuedMessageList(data);
  }

  // ------------------------------------------------------------- internals

  Future<DownloadedWorkFile> _downloadFileRaw(
    String path, {
    Map<String, String>? query,
    required String fallbackPath,
    void Function(int received, int? total)? onProgress,
    bool allowRefreshRetry = true,
  }) async {
    final uri = _joinPath(_node.baseUri, path).replace(queryParameters: query == null || query.isEmpty ? null : query);
    final headers = await _authHeaders('GET', uri.path);
    final req = http.Request('GET', uri)..headers.addAll(headers);
    final streamed = await _http.send(req).timeout(_requestTimeout);

    if (streamed.statusCode == 401) {
      final errBytes = await streamed.stream.toBytes();
      final errBody = utf8.decode(errBytes, allowMalformed: true);
      if (allowRefreshRetry && !_isDpopAuthError(errBody) && await _tryRefreshToken()) {
        return _downloadFileRaw(
          path,
          query: query,
          fallbackPath: fallbackPath,
          onProgress: onProgress,
          allowRefreshRetry: false,
        );
      }
      throw ApiException(
        extractErrorMessage(errBody, streamed.reasonPhrase),
        status: streamed.statusCode,
        body: errBody,
        retryAfter: parseRetryAfter(streamed.headers['retry-after']),
      );
    }

    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      final errBytes = await streamed.stream.toBytes();
      final errBody = utf8.decode(errBytes, allowMalformed: true);
      throw ApiException(
        extractErrorMessage(errBody, streamed.reasonPhrase),
        status: streamed.statusCode,
        body: errBody,
        retryAfter: parseRetryAfter(streamed.headers['retry-after']),
      );
    }

    final total = streamed.contentLength != null && streamed.contentLength! > 0 ? streamed.contentLength : null;
    final builder = BytesBuilder(copy: false);
    var received = 0;
    await for (final chunk in streamed.stream.timeout(const Duration(minutes: 5))) {
      builder.add(chunk);
      received += chunk.length;
      onProgress?.call(received, total);
    }
    if (received == 0) {
      onProgress?.call(0, total ?? 0);
    }

    final rawContentType = streamed.headers['content-type'] ?? 'application/octet-stream';
    final mimeType = rawContentType.split(';').first.trim();
    final filename =
        _parseContentDispositionFilename(streamed.headers['content-disposition']) ?? _basenameOf(fallbackPath);
    return DownloadedWorkFile(
      filename: filename,
      bytes: builder.takeBytes(),
      mimeType: mimeType.isEmpty ? 'application/octet-stream' : mimeType,
      path: fallbackPath,
    );
  }

  Future<dynamic> _requestJson(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    Duration? timeout,
  }) async {
    final resp = await _requestRaw(
      method,
      path,
      query: query,
      extraHeaders: body == null ? const {} : const {'Content-Type': 'application/json'},
      rawBody: body == null ? null : utf8.encode(body is String ? body : jsonEncode(body)),
      timeout: timeout,
    );
    if (resp.body.trim().isEmpty) return null;
    return jsonDecode(resp.body);
  }

  Future<http.Response> _requestRaw(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, String> extraHeaders = const {},
    List<int>? rawBody,
    bool allowRefreshRetry = true,
    Duration? timeout,
  }) async {
    final effectiveTimeout = timeout ?? _requestTimeout;
    final uri = _joinPath(_node.baseUri, path).replace(queryParameters: query == null || query.isEmpty ? null : query);
    final headers = await _authHeaders(method, uri.path);
    headers.addAll(extraHeaders);

    final req = http.Request(method, uri)..headers.addAll(headers);
    if (rawBody != null) req.bodyBytes = rawBody;
    final streamed = await _http.send(req).timeout(effectiveTimeout);
    final resp = await http.Response.fromStream(streamed).timeout(effectiveTimeout);

    if (resp.statusCode == 401 && allowRefreshRetry && !_isDpopAuthError(resp.body) && await _tryRefreshToken()) {
      return _requestRaw(
        method,
        path,
        query: query,
        extraHeaders: extraHeaders,
        rawBody: rawBody,
        allowRefreshRetry: false,
        timeout: timeout,
      );
    }

    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw ApiException(
        extractErrorMessage(resp.body, resp.reasonPhrase),
        status: resp.statusCode,
        body: resp.body,
        retryAfter: parseRetryAfter(resp.headers['retry-after']),
      );
    }
    return resp;
  }

  Future<bool> _tryRefreshToken() {
    final existing = _refreshInFlight;
    if (existing != null) return existing;
    final future = _performRefreshToken();
    _refreshInFlight = future;
    future.whenComplete(() {
      if (identical(_refreshInFlight, future)) {
        _refreshInFlight = null;
      }
    });
    return future;
  }

  Future<bool> _performRefreshToken() async {
    if (_secrets.deviceId.isEmpty || _secrets.deviceEd25519PrivB64.isEmpty) return false;
    try {
      final uri = _joinPath(_node.baseUri, '/api/v1/auth/refresh');
      final dpop = await buildDpopHeader(_secrets.deviceId, _secrets.deviceEd25519PrivB64, 'POST', uri.path);
      final resp = await _http
          .post(uri, headers: {'X-MewHub-DPoP': dpop, 'Content-Type': 'application/json'})
          .timeout(_requestTimeout);
      if (resp.statusCode < 200 || resp.statusCode >= 300) return false;
      final map = asMap(jsonDecode(resp.body));
      final token = asStr(map['access_token']);
      if (token.isEmpty) return false;
      _secrets = _secrets.copyWith(accessToken: token);
      await _onTokenRefreshed?.call(token);
      return true;
    } catch (_) {
      return false;
    }
  }

  static bool _looksLikeHttp401(String message) =>
      message.contains('401') || message.toLowerCase().contains('unauthorized');

  static bool _isDpopAuthError(String body) {
    final lower = body.toLowerCase();
    return lower.contains('dpop') ||
        lower.contains('replayed') ||
        lower.contains('allowed window') ||
        lower.contains('clock skew');
  }

  Future<Map<String, String>> _authHeaders(String method, String path) async {
    final headers = <String, String>{};
    if (_secrets.accessToken.isNotEmpty) {
      headers['Authorization'] = 'Bearer ${_secrets.accessToken}';
    }
    if (_secrets.deviceId.isNotEmpty && _secrets.deviceEd25519PrivB64.isNotEmpty) {
      headers['X-MewHub-DPoP'] = await buildDpopHeader(_secrets.deviceId, _secrets.deviceEd25519PrivB64, method, path);
    }
    return headers;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _wantConnected = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _teardownStreams();
    _http.close();
    await _eventsController.close();
  }
}

bool _isNotGitRepoError(ApiException e) {
  if (e.status != 400) return false;
  return e.message.toLowerCase().contains('not a git repository') ||
      (e.body ?? '').toLowerCase().contains('not a git repository');
}

List<WorkQueuedMessage> _parseQueuedMessageList(dynamic data) {
  if (data == null) return const [];
  if (data is List) return mapList(data, WorkQueuedMessage.fromJson);
  final map = asMap(data);
  final rawList = map['items'] ?? map['queued_messages'] ?? map['queue'] ?? map['queued'];
  return mapList(rawList, WorkQueuedMessage.fromJson);
}

WorkQueuedMessage? _parseQueuedMessageItem(
  dynamic data, {
  List<WorkQueuedMessage> fallbackItems = const [],
  String? queueId,
  String? clientMsgId,
}) {
  if (data is Map) {
    final map = asMap(data);
    final rawItem = asMapOrNull(map['queue_item'] ?? map['item'] ?? map['queued_message'] ?? map['message']);
    if (rawItem != null && rawItem.isNotEmpty) {
      return WorkQueuedMessage.fromJson(rawItem);
    }
    if (map.containsKey('queue_id') || map.containsKey('queueId')) {
      return WorkQueuedMessage.fromJson(map);
    }
  }
  final targetQueueId = queueId?.trim() ?? '';
  if (targetQueueId.isNotEmpty) {
    for (final entry in fallbackItems) {
      if (entry.queueId == targetQueueId) return entry;
    }
  }
  final targetClientMsgId = clientMsgId?.trim() ?? '';
  if (targetClientMsgId.isNotEmpty) {
    for (final entry in fallbackItems) {
      if (entry.clientMsgId == targetClientMsgId) return entry;
    }
  }
  return null;
}

String _basenameOf(String rawPath) {
  final normalized = rawPath.trim().replaceAll('\\', '/');
  final parts = normalized.split('/').where((s) => s.isNotEmpty).toList();
  return parts.isEmpty ? 'download.bin' : parts.last;
}

String? _parseContentDispositionFilename(String? header) {
  if (header == null || header.trim().isEmpty) return null;
  final starMatch = RegExp(
    r'''filename\*\s*=\s*(?:[A-Za-z0-9_-]+'[^']*'|UTF-8'')?([^;\r\n]+)''',
    caseSensitive: false,
  ).firstMatch(header);
  if (starMatch != null) {
    var value = (starMatch.group(1) ?? '').trim();
    if (value.startsWith('"') && value.endsWith('"') && value.length >= 2) {
      value = value.substring(1, value.length - 1);
    }
    if (value.isNotEmpty) {
      try {
        final decoded = Uri.decodeComponent(value).trim();
        if (decoded.isNotEmpty) return _basenameOf(decoded);
      } catch (_) {
        return _basenameOf(value);
      }
    }
  }
  final plainMatch = RegExp(r'''filename\s*=\s*(?:"([^"]*)"|([^;\r\n]+))''', caseSensitive: false).firstMatch(header);
  if (plainMatch != null) {
    final value = (plainMatch.group(1) ?? plainMatch.group(2) ?? '').trim();
    if (value.isNotEmpty) return _basenameOf(value);
  }
  return null;
}

Uri _resolveBaseUri(String rawAddress, int port, {required bool useTls}) {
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
  return parsed.hasPort ? parsed : parsed.replace(port: port);
}

Uri _joinPath(Uri base, String suffix) {
  final cleanBase = base.path.endsWith('/') ? base.path.substring(0, base.path.length - 1) : base.path;
  final cleanSuffix = suffix.startsWith('/') ? suffix : '/$suffix';
  return base.replace(path: '$cleanBase$cleanSuffix');
}
