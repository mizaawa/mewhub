import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';
import 'package:mewhub/core/i18n.dart';
import 'package:mewhub/core/net.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/proxy_config.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/ui/pages/misc_settings.dart';
import 'package:mewhub/ui/settings/network_options.dart';
import 'package:mewhub/ui/theme.dart';
import 'package:mewhub/ui/work/work_server_deploy_page.dart';
import 'package:mewhub/work/work_models.dart';
import 'package:mewhub/work/work_transport.dart';
import 'package:provider/provider.dart';

// Real ECDSA P-256 self-signed cert matching test/work/work_net_spki_test.dart.
const _workCertPem =
    '-----BEGIN CERTIFICATE-----\n'
    'MIIByzCCAXGgAwIBAgIBKjAKBggqhkjOPQQDAjAqMRQwEgYDVQQKEwtNZXdIdWIg\n'
    'VGVzdDESMBAGA1UEAxMJMTI3LjAuMC4xMB4XDTI2MTIyNjE1MDI1MloXDTI3MTIy\n'
    'NjE2MDI1MlowKjEUMBIGA1UEChMLTWV3SHViIFRlc3QxEjAQBgNVBAMTCTEyNy4w\n'
    'LjAuMTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABKk6UUHgSMSK3ujjyDxDoTJr\n'
    'JcNetzaqDRiKAEj/oBo70HC7F4GMvvbxipcG7/YZygJsGxrFkX8qHTUMBu06L+qj\n'
    'gYcwgYQwDgYDVR0PAQH/BAQDAgKkMBMGA1UdJQQMMAoGCCsGAQUFBwMBMA8GA1Ud\n'
    'EwEB/wQFMAMBAf8wHQYDVR0OBBYEFMrcVMVm/Rh0RtMyjZ9mDVbgoFtrMC0GA1Ud\n'
    'EQQmMCSCCWxvY2FsaG9zdIIRbWV3aHViLW5vZGUubG9jYWyHBH8AAAEwCgYIKoZI\n'
    'zj0EAwIDSAAwRQIhAPnJiOge9ZnpexSpPP1LGbNukF9MmQM9x5Epsh86RxhaAiBP\n'
    'xXNBU8Q+w8Rr9eOf8c7jmgyLkbD1l/81y/TsEo3oFg==\n'
    '-----END CERTIFICATE-----\n';

const _workKeyPem =
    '-----BEGIN EC PRIVATE KEY-----\n'
    'MHcCAQEEII9Piv7yzBIDCX9QDTaWhP4HpcwBHkcZ/S3eV98uygqOoAoGCCqGSM49\n'
    'AwEHoUQDQgAEqTpRQeBIxIre6OPIPEOhMmslw163NqoNGIoASP+gGjvQcLsXgYy+\n'
    '9vGKlwbv9hnKAmwbGsWRfyodNQwG7Tov6g==\n'
    '-----END EC PRIVATE KEY-----\n';

const _workExpectedSpkiPin = 'tXavlf1T03xvjLqPSf052CXT1OT4rg9GXUsdm0-srdM';

class _RealHttpOverrides extends HttpOverrides {}

Future<T> _realHttp<T>(Future<T> Function() action) => HttpOverrides.runWithHttpOverrides(action, _RealHttpOverrides());

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    NetConfig.proxy = '';
    NetConfig.providerProxies = {};
    Net.reconfigure();
  });

  group('ProxyConfig & ProxyEndpoint SOCKS5 model', () {
    test('parses, builds, normalizes, and redacts SOCKS5/5h endpoints cleanly', () {
      final bareSocks = ProxyEndpoint.parse('127.0.0.1:1080', defaultProtocol: ProxyProtocol.socks5);
      expect(bareSocks.protocol, ProxyProtocol.socks5);
      expect(bareSocks.isSocks5, isTrue);
      expect(bareSocks.host, '127.0.0.1');
      expect(bareSocks.port, 1080);
      expect(bareSocks.toUrl(), 'socks5://127.0.0.1:1080');

      final omittedPort = ProxyEndpoint.parse('proxy.internal', defaultProtocol: ProxyProtocol.socks5);
      expect(omittedPort.port, 1080);
      expect(omittedPort.toUrl(), 'socks5://proxy.internal:1080');

      final built = ProxyEndpoint.build(
        protocol: ProxyProtocol.socks5,
        host: '[::1]',
        port: 1081,
        username: 'alice',
        password: 'p@ss:word/1',
        scheme: 'socks5h',
      );
      expect(built.host, '::1');
      expect(built.port, 1081);
      expect(built.schemeLabel, 'SOCKS5H');
      expect(built.hasCredentials, isTrue);
      expect(built.redactedUrl, 'socks5h://[::1]:1081');
      expect(built.toString(), isNot(contains('p@ss')));

      final roundTripped = ProxyEndpoint.parse(built.toUrl());
      expect(roundTripped, built);
      expect(roundTripped.username, 'alice');
      expect(roundTripped.password, 'p@ss:word/1');
    });

    test('validates RFC 1929 SOCKS5 credential limits and malformed proxy inputs', () {
      expect(() => ProxyEndpoint.parse(''), throwsFormatException);
      expect(() => ProxyEndpoint.parse('socks5://127.0.0.1 1080'), throwsFormatException);
      expect(() => ProxyEndpoint.parse('socks5://127.0.0.1:0'), throwsFormatException);
      expect(() => ProxyEndpoint.parse('socks5://127.0.0.1:70000'), throwsFormatException);
      expect(() => ProxyEndpoint.parse('socks5://127.0.0.1:abc'), throwsFormatException);
      expect(() => ProxyEndpoint.parse('socks5://127.0.0.1:1080/path'), throwsFormatException);
      expect(() => ProxyEndpoint.parse('socks5://127.0.0.1:1080?foo=bar'), throwsFormatException);
      expect(() => ProxyEndpoint.parse('socks5://127.0.0.1:1080#frag'), throwsFormatException);
      expect(() => ProxyEndpoint.parse('socks5://:secret@127.0.0.1:1080'), throwsFormatException);
      expect(() => ProxyEndpoint.parse('socks5://[::1'), throwsFormatException);

      final overLimit = 'a' * 256;
      expect(
        () => ProxyEndpoint.build(
          protocol: ProxyProtocol.socks5,
          host: '127.0.0.1',
          port: 1080,
          username: overLimit,
          password: 'ok',
        ),
        throwsFormatException,
      );
      expect(
        () => ProxyEndpoint.build(
          protocol: ProxyProtocol.socks5,
          host: '127.0.0.1',
          port: 1080,
          username: 'ok',
          password: overLimit,
        ),
        throwsFormatException,
      );
      expect(ProxyEndpoint.tryParse('ftp://127.0.0.1:21'), isNull);
    });

    test('rewriteScheme swaps suggested ports between HTTP and SOCKS5 while preserving custom ports & auth', () {
      expect(
        ProxyEndpoint.rewriteScheme('http://127.0.0.1:7890', ProxyProtocol.socks5, swapSuggestedPort: true),
        'socks5://127.0.0.1:1080',
      );
      expect(
        ProxyEndpoint.rewriteScheme('socks5://127.0.0.1:1080', ProxyProtocol.http, swapSuggestedPort: true),
        'http://127.0.0.1:7890',
      );
      expect(
        ProxyEndpoint.rewriteScheme(
          'http://alice:p%40ss@127.0.0.1:9999',
          ProxyProtocol.socks5,
          swapSuggestedPort: true,
          remoteDns: true,
        ),
        'socks5h://alice:p%40ss@127.0.0.1:9999',
      );
      expect(
        ProxyEndpoint.rewriteScheme('socks5://127.0.0.1:1080', ProxyProtocol.socks5, remoteDns: true),
        'socks5h://127.0.0.1:1080',
      );
    });

    test('ProxyConfig JSON serialization stays backward-compatible and supports structured fallback', () {
      final cfg = ProxyConfig.build(
        id: 'px-socks5',
        name: 'Tokyo SOCKS5',
        protocol: ProxyProtocol.socks5,
        host: '127.0.0.1',
        port: 1080,
        username: 'user',
        password: 's@cret',
        scheme: 'socks5h',
      );
      expect(cfg.isSocks5, isTrue);
      expect(cfg.hasCredentials, isTrue);
      expect(cfg.schemeLabel, 'SOCKS5H');
      expect(cfg.displaySubtitle, 'SOCKS5H · 127.0.0.1:1080');

      final withSecrets = cfg.toJson(withSecrets: true);
      expect(withSecrets['url'], 'socks5h://user:s%40cret@127.0.0.1:1080');
      final restored = ProxyConfig.fromJson(withSecrets);
      expect(restored.id, cfg.id);
      expect(restored.name, cfg.name);
      expect(restored.url, cfg.url);
      expect(restored.isSocks5, isTrue);

      final redacted = cfg.toJson(withSecrets: false);
      expect(redacted['url'], '');

      final fromStructured = ProxyConfig.fromJson({
        'id': 'px-struct',
        'name': 'Structured',
        'protocol': 'socks5',
        'scheme': 'socks5h',
        'host': '::1',
        'port': 1088,
        'username': 'bob',
        'password': 'pw',
      });
      expect(fromStructured.url, 'socks5h://bob:pw@[::1]:1088');
      expect(fromStructured.isSocks5, isTrue);
    });
  });

  group('End-to-end SOCKS5 RFC 1928 / RFC 1929 networking', () {
    test('tunnels HTTP GET/POST and SSE streaming through unauthenticated SOCKS5 proxy', () async {
      await _realHttp(() async {
        final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => target.close(force: true));
        target.listen((req) async {
          if (req.uri.path == '/echo') {
            final body = await utf8.decoder.bind(req).join();
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({'method': req.method, 'echo': body}));
            await req.response.close();
            return;
          }
          if (req.uri.path == '/sse') {
            req.response.bufferOutput = false;
            req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream');
            for (final part in const ['chunk-1', 'chunk-2', 'chunk-3']) {
              req.response.write('data: $part\n\n');
              await req.response.flush();
              await Future<void>.delayed(const Duration(milliseconds: 20));
            }
            await req.response.close();
            return;
          }
          req.response.statusCode = 404;
          await req.response.close();
        });

        final socks = await _MockSocks5Server.start();
        addTearDown(socks.close);

        NetConfig.proxy = 'socks5://127.0.0.1:${socks.port}';
        Net.reconfigure();

        final echoed = await Net.json(
          'POST',
          Uri.parse('http://127.0.0.1:${target.port}/echo'),
          body: {'hello': 'socks5'},
        );
        expect(echoed, {'method': 'POST', 'echo': '{"hello":"socks5"}'});

        final sseResp = await Net.send('GET', Uri.parse('http://localhost:${target.port}/sse'));
        final sseText = await sseResp.stream.bytesToString();
        expect(sseText, contains('data: chunk-1'));
        expect(sseText, contains('data: chunk-2'));
        expect(sseText, contains('data: chunk-3'));

        expect(socks.records.any((r) => r.atyp == 0x01 && r.host == '127.0.0.1' && r.port == target.port), isTrue);
        expect(socks.records.any((r) => r.atyp == 0x03 && r.host == 'localhost' && r.port == target.port), isTrue);
      });
    });

    test('tunnels HTTPS with TLS SNI through RFC 1929 authenticated SOCKS5 and rejects wrong creds', () async {
      await _realHttp(() async {
        const certificate = 'test/fixtures/proxy_tls/cert.pem';
        SecurityContext.defaultContext.setTrustedCertificates(certificate);
        final ctx = SecurityContext()
          ..useCertificateChain(certificate)
          ..usePrivateKey('test/fixtures/proxy_tls/key.pem');
        final target = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, ctx);
        addTearDown(() => target.close(force: true));
        target.listen((req) async {
          req.response.write('tls-sni-ok');
          await req.response.close();
        });

        final socks = await _MockSocks5Server.start(requiredUsername: 'alice', requiredPassword: 'p@ss:word');
        addTearDown(socks.close);

        NetConfig.proxy = 'socks5h://alice:p%40ss%3Aword@127.0.0.1:${socks.port}';
        Net.reconfigure();

        final okBody = await Net.text('GET', Uri.parse('https://localhost:${target.port}/secure'));
        expect(okBody, 'tls-sni-ok');
        expect(socks.authenticatedCredentials, contains('alice:p@ss:word'));
        expect(socks.records.last.atyp, 0x03);
        expect(socks.records.last.host, 'localhost');

        // Wrong password must fail cleanly.
        NetConfig.proxy = 'socks5://alice:wrong@127.0.0.1:${socks.port}';
        Net.reconfigure();
        await expectLater(
          Net.text('GET', Uri.parse('https://localhost:${target.port}/secure')),
          throwsA(isA<ApiException>()),
        );

        // Missing credentials when server mandates auth (0xFF) must fail clearly.
        await expectLater(
          Net.probeProxy('socks5://127.0.0.1:${socks.port}', targetHost: '127.0.0.1', targetPort: target.port),
          throwsA(isA<SocketException>().having((e) => e.message, 'message', contains('requires authentication'))),
        );
      });
    });

    test('supports IPv6 target ATYP=0x04, domain/IPv6 BND.ADDR replies, and descriptive RFC 1928 errors', () async {
      await _realHttp(() async {
        // Test IPv6 ATYP=0x04 request + IPv6 BND.ADDR reply via probeProxy (no upstream needed when probeOnly=true).
        final ipv6Socks = await _MockSocks5Server.start(probeOnly: true, replyBndAtyp: 0x04);
        addTearDown(ipv6Socks.close);

        final elapsed = await Net.probeProxy(
          'socks5://127.0.0.1:${ipv6Socks.port}',
          targetHost: '[::1]',
          targetPort: 8443,
          timeout: const Duration(seconds: 3),
        );
        expect(elapsed.inMicroseconds, greaterThanOrEqualTo(0));
        expect(ipv6Socks.records.single.atyp, 0x04);
        expect(ipv6Socks.records.single.host, '::1');
        expect(ipv6Socks.records.single.port, 8443);

        // Test domain BND.ADDR reply (ATYP=0x03 in server reply).
        final domainReplySocks = await _MockSocks5Server.start(probeOnly: true, replyBndAtyp: 0x03);
        addTearDown(domainReplySocks.close);
        await Net.probeProxy(
          'socks5://127.0.0.1:${domainReplySocks.port}',
          targetHost: 'work.example.com',
          targetPort: 8443,
          timeout: const Duration(seconds: 3),
        );
        expect(domainReplySocks.records.single.atyp, 0x03);
        expect(domainReplySocks.records.single.host, 'work.example.com');

        // Test RFC 1928 reply code 0x05 (connection refused) message.
        final refusedSocks = await _MockSocks5Server.start(forcedReplyCode: 0x05);
        addTearDown(refusedSocks.close);
        await expectLater(
          Net.probeProxy(
            'socks5://127.0.0.1:${refusedSocks.port}',
            targetHost: '127.0.0.1',
            targetPort: 9,
            timeout: const Duration(seconds: 3),
          ),
          throwsA(isA<SocketException>().having((e) => e.message, 'message', contains('connection refused'))),
        );
      });
    });

    test('connectSocketThroughProxy tunnels raw TCP bytes through authenticated SOCKS5', () async {
      final echoServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(echoServer.close);
      echoServer.listen((sock) {
        sock.listen((data) {
          sock.add(utf8.encode('ECHO:${utf8.decode(data)}'));
        }, onDone: sock.close);
      });

      final socks = await _MockSocks5Server.start(requiredUsername: 'tcp', requiredPassword: 'secret');
      addTearDown(socks.close);

      final tunnel = await Net.connectSocketThroughProxy(
        'socks5://tcp:secret@127.0.0.1:${socks.port}',
        '127.0.0.1',
        echoServer.port,
        timeout: const Duration(seconds: 3),
      );
      addTearDown(tunnel.destroy);
      tunnel.add(utf8.encode('ping-raw'));
      await tunnel.flush();
      final reply = utf8.decode(await tunnel.first.timeout(const Duration(seconds: 3)));
      expect(reply, 'ECHO:ping-raw');
    });

    test('createWorkHttpClient routes ws:// and wss:// (SPKI-pinned) WebSockets through SOCKS5', () async {
      await _realHttp(() async {
        // 1. Plaintext ws:// WebSocket over SOCKS5
        final wsServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => wsServer.close(force: true));
        wsServer.listen((req) async {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((msg) => ws.add('ws-echo:$msg'), onDone: () => unawaited(ws.close()));
        });

        // 2. TLS wss:// WebSocket with Work SPKI certificate over authenticated SOCKS5
        final tlsCtx = SecurityContext()
          ..useCertificateChainBytes(utf8.encode(_workCertPem))
          ..usePrivateKeyBytes(utf8.encode(_workKeyPem));
        final wssServer = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, tlsCtx);
        addTearDown(() => wssServer.close(force: true));
        wssServer.listen((req) async {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((msg) => ws.add('wss-echo:$msg'), onDone: () => unawaited(ws.close()));
        });

        final socks = await _MockSocks5Server.start(requiredUsername: 'wsuser', requiredPassword: 'wspass');
        addTearDown(socks.close);

        final proxy = ProxyConfig.build(
          id: 'px-ws',
          protocol: ProxyProtocol.socks5,
          host: '127.0.0.1',
          port: socks.port,
          username: 'wsuser',
          password: 'wspass',
        );

        final wsClient = createWorkHttpClient(proxy: proxy);
        addTearDown(wsClient.close);
        final ws = await WebSocket.connect('ws://127.0.0.1:${wsServer.port}/ws', customClient: wsClient);
        addTearDown(ws.close);
        ws.add('hello-ws');
        expect(await ws.first.timeout(const Duration(seconds: 3)), 'ws-echo:hello-ws');

        final wssClient = createWorkHttpClient(expectedSpkiPin: _workExpectedSpkiPin, proxy: proxy);
        addTearDown(wssClient.close);
        final wss = await WebSocket.connect('wss://localhost:${wssServer.port}/ws', customClient: wssClient);
        addTearDown(wss.close);
        wss.add('hello-wss');
        expect(await wss.first.timeout(const Duration(seconds: 3)), 'wss-echo:hello-wss');

        expect(socks.records.any((r) => r.port == wsServer.port), isTrue);
        expect(socks.records.any((r) => r.port == wssServer.port && r.host == 'localhost'), isTrue);
      });
    });

    test('createWorkHttpClient Auto mode follows global SOCKS5 NetConfig.proxy while direct bypasses it', () async {
      await _realHttp(() async {
        final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => target.close(force: true));
        target.listen((req) async {
          req.response.write('work-ok');
          await req.response.close();
        });

        final socks = await _MockSocks5Server.start();
        addTearDown(socks.close);
        NetConfig.proxy = 'socks5://127.0.0.1:${socks.port}';

        // Auto mode (proxy == null, direct == false) must route through global SOCKS5 proxy.
        final autoClient = IOClient(createWorkHttpClient());
        addTearDown(autoClient.close);
        final autoResp = await autoClient.get(Uri.parse('http://127.0.0.1:${target.port}/healthz'));
        expect(autoResp.body, 'work-ok');
        expect(socks.records, hasLength(1));

        // Direct mode (direct == true) must bypass global SOCKS5 proxy.
        final directClient = IOClient(createWorkHttpClient(direct: true));
        addTearDown(directClient.close);
        final directResp = await directClient.get(Uri.parse('http://127.0.0.1:${target.port}/healthz'));
        expect(directResp.body, 'work-ok');
        expect(socks.records, hasLength(1));
      });
    });

    test('WorkTransportClient runs REST, WSS RPC, SSE fallback, and updateProxy hot-swap over SOCKS5', () async {
      await _realHttp(() async {
        var rejectWs = false;
        final tlsCtx = SecurityContext()
          ..useCertificateChainBytes(utf8.encode(_workCertPem))
          ..usePrivateKeyBytes(utf8.encode(_workKeyPem));
        final nodeServer = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, tlsCtx);
        addTearDown(() => nodeServer.close(force: true));
        nodeServer.listen((req) async {
          if (req.uri.path == '/api/v1/node/capabilities') {
            req.response.headers.contentType = ContentType.json;
            req.response.write(jsonEncode({'node_id': 'node-socks', 'node_name': 'SocksNode', 'protocol_version': 1}));
            await req.response.close();
            return;
          }
          if (req.uri.path == '/api/v1/ws') {
            if (rejectWs) {
              req.response.statusCode = 403;
              await req.response.close();
              return;
            }
            final ws = await WebSocketTransformer.upgrade(req);
            ws.listen((raw) {
              final frame = jsonDecode(raw as String) as Map<String, dynamic>;
              ws.add(
                jsonEncode({
                  'type': 'rpc.result',
                  'id': frame['id'],
                  'ok': true,
                  'result': {'pong': true},
                }),
              );
            }, onDone: () => unawaited(ws.close()));
            return;
          }
          if (req.uri.path == '/api/v1/events/sse') {
            req.response.bufferOutput = false;
            req.response.headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream');
            req.response.write(
              'data: ${jsonEncode({
                'type': 'node.heartbeat',
                'session_id': '_node',
                'seq': 1,
                'payload': {'ok': true},
              })}\n\n',
            );
            await req.response.flush();
            await Future<void>.delayed(const Duration(seconds: 2));
            await req.response.close();
            return;
          }
          req.response.statusCode = 404;
          await req.response.close();
        });

        final socks1 = await _MockSocks5Server.start(requiredUsername: 'n1', requiredPassword: 'p1');
        final socks2 = await _MockSocks5Server.start(requiredUsername: 'n2', requiredPassword: 'p2');
        addTearDown(socks1.close);
        addTearDown(socks2.close);

        final proxy1 = ProxyConfig.build(
          id: 'px-1',
          protocol: ProxyProtocol.socks5,
          host: '127.0.0.1',
          port: socks1.port,
          username: 'n1',
          password: 'p1',
        );
        final proxy2 = ProxyConfig.build(
          id: 'px-2',
          protocol: ProxyProtocol.socks5,
          host: '127.0.0.1',
          port: socks2.port,
          username: 'n2',
          password: 'p2',
        );

        final node = WorkNode(
          id: 'node-socks',
          name: 'SocksNode',
          address: 'localhost',
          port: nodeServer.port,
          useTls: true,
          spkiPin: _workExpectedSpkiPin,
        );
        const secrets = WorkNodeSecrets(accessToken: 'tok-1', spkiPin: _workExpectedSpkiPin);

        final states = <WorkConnectionState>[];
        final transport = WorkTransportClient(
          node: node,
          secrets: secrets,
          proxy: proxy1,
          onConnectionStateChanged: (s, _) => states.add(s),
          requestTimeout: const Duration(seconds: 5),
        );
        addTearDown(transport.close);

        // 1. REST over SOCKS5 #1
        final caps = await transport.fetchCapabilities();
        expect(caps.nodeName, 'SocksNode');
        expect(socks1.records, isNotEmpty);

        // 2. WSS + RPC over SOCKS5 #1
        await transport.connect();
        expect(transport.connectionState, WorkConnectionState.connected);
        final rpcRes = await transport.sendRpc('ping', const {});
        expect(rpcRes['pong'], isTrue);

        // 3. Hot-swap to SOCKS5 #2 and verify SSE fallback when WS is rejected
        rejectWs = true;
        final sseEventFuture = transport.events.first.timeout(const Duration(seconds: 5));
        transport.updateProxy(proxy: proxy2);
        final ev = await sseEventFuture;
        expect(ev.type, 'node.heartbeat');
        expect(transport.connectionState, WorkConnectionState.degradedSse);
        expect(socks2.authenticatedCredentials, contains('n2:p2'));
        expect(states, containsAll([WorkConnectionState.connected, WorkConnectionState.degradedSse]));
      });
    });
  });

  group('SOCKS5 proxy settings & deploy UI', () {
    late Directory temp;
    late SettingsStore store;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('mewhub_socks5_ui_test');
      AppPaths.support = temp;
      AppPaths.cache = temp;
      FlutterSecureStorage.setMockInitialValues({});
      store = await SettingsStore.load();
      store.update((s) => s.copyWith(language: AppLang.zh));
      await store.flush();
      I18n.apply(AppLang.zh);
    });

    tearDown(() async {
      await temp.delete(recursive: true);
    });

    Widget wrap(Widget child, {bool dark = false, Key? appKey}) => ChangeNotifierProvider.value(
      value: store,
      child: MaterialApp(
        key: appKey,
        theme: dark ? MewTheme.dark(0) : MewTheme.light(0),
        home: child,
        routes: {'/settings/network/proxies': (_) => const ProxyManagerPage()},
      ),
    );

    testWidgets('ProxyEditorSheet supports SOCKS5 selector, port 1080 default, socks5h toggle, auth, and live probe', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final socks = await tester.runAsync(
        () => _MockSocks5Server.start(requiredUsername: 'alice', requiredPassword: 'p@ss', probeOnly: true),
      );
      addTearDown(() => tester.runAsync(() => socks!.close()));

      ProxyConfig? saved;
      await tester.pumpWidget(
        wrap(
          Scaffold(
            body: ProxyEditorSheet(
              probeTargetHost: '127.0.0.1',
              probeTargetPort: 443,
              initialProtocol: ProxyProtocol.http,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Enter HTTP proxy with default port 7890, then switch to SOCKS5 -> port swaps to 1080!
      await tester.enterText(find.byKey(const ValueKey('proxy-editor-url-field')), 'http://127.0.0.1:7890');
      await tester.tap(find.byKey(const ValueKey('proxy-protocol-socks5')));
      await tester.pumpAndSettle();
      final urlField = tester.widget<TextFormField>(find.byKey(const ValueKey('proxy-editor-url-field')));
      expect(urlField.controller!.text, 'socks5://127.0.0.1:1080');

      // Toggle socks5h remote DNS -> scheme becomes socks5h://
      await tester.tap(find.byKey(const ValueKey('proxy-socks5h-toggle')));
      await tester.pumpAndSettle();
      expect(urlField.controller!.text, 'socks5h://127.0.0.1:1080');

      // Enter live mock SOCKS5 address (bare host:port) + auth fields and test live probe!
      await tester.enterText(find.byKey(const ValueKey('proxy-editor-url-field')), '127.0.0.1:${socks!.port}');
      await tester.tap(find.byKey(const ValueKey('proxy-auth-toggle')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('proxy-editor-username-field')), 'alice');
      await tester.enterText(find.byKey(const ValueKey('proxy-editor-password-field')), 'p@ss');
      await tester.pumpAndSettle();

      await tester.runAsync(() async {
        await HttpOverrides.runWithHttpOverrides(() async {
          await tester.tap(find.byKey(const ValueKey('proxy-editor-test-btn')));
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }, _RealHttpOverrides());
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('连接成功'), findsOneWidget);

      // Now open via showProxyEditorSheet to verify returned ProxyConfig.
      await tester.pumpWidget(
        wrap(
          Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () async {
                    saved = await showProxyEditorSheet(ctx, initialProtocol: ProxyProtocol.socks5);
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
          appKey: const ValueKey('sheet-host'),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextFormField, '名称（可选）'), 'My SOCKS5');
      await tester.enterText(find.widgetWithText(TextFormField, '代理地址'), '127.0.0.1:1080');
      await tester.tap(find.byKey(const ValueKey('proxy-editor-save-btn')));
      await tester.pumpAndSettle();

      expect(saved, isNotNull);
      expect(saved!.name, 'My SOCKS5');
      expect(saved!.url, 'socks5://127.0.0.1:1080');
      expect(saved!.isSocks5, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('NetworkSettingsPage & ProxyManagerPage display SOCKS5 badge cleanly with zero overflow', (
      tester,
    ) async {
      final proxy = ProxyConfig.build(
        id: 'px-s5',
        name: 'Osaka SOCKS5',
        protocol: ProxyProtocol.socks5,
        host: '127.0.0.1',
        port: 1080,
        username: 'u',
        password: 'p',
        scheme: 'socks5h',
      );
      await tester.runAsync(() async {
        store.update((s) => s.copyWith(language: AppLang.zh, proxies: [proxy], defaultProxyId: proxy.id));
        await store.flush();
      });

      for (final size in const [Size(360, 800), Size(1280, 800)]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        await tester.pumpWidget(wrap(const NetworkSettingsPage(), appKey: ValueKey('net-$size')));
        await tester.pumpAndSettle();
        expect(find.text('SOCKS5H · Osaka SOCKS5'), findsOneWidget);

        await tester.tap(find.text('HTTP 代理'));
        await tester.pumpAndSettle();
        expect(find.text('网络代理'), findsOneWidget);
        expect(find.text('SOCKS5H'), findsOneWidget);
        expect(find.text('Osaka SOCKS5'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      tester.view.reset();
    });

    testWidgets('WorkServerDeployPage client proxy selector switches cleanly between HTTP and SOCKS5', (tester) async {
      for (final cfg in const [(size: Size(360, 800), dark: false), (size: Size(1280, 800), dark: true)]) {
        tester.view.physicalSize = cfg.size;
        tester.view.devicePixelRatio = 1;
        await tester.pumpWidget(wrap(const WorkServerDeployPage(), dark: cfg.dark, appKey: ValueKey('deploy-$cfg')));
        await tester.pumpAndSettle();

        final advToggle = find.byKey(const ValueKey('deploy-advanced-toggle'));
        await tester.scrollUntilVisible(advToggle, 300, scrollable: find.byType(Scrollable).first);
        await tester.ensureVisible(advToggle);
        await tester.pumpAndSettle();
        await tester.tap(advToggle);
        await tester.pumpAndSettle();

        final socks5Btn = find.byKey(const ValueKey('proxy-protocol-socks5'));
        await tester.scrollUntilVisible(socks5Btn, 250, scrollable: find.byType(Scrollable).first);
        await tester.ensureVisible(socks5Btn);
        await tester.pumpAndSettle();
        await tester.tap(socks5Btn);
        await tester.pumpAndSettle();

        expect(find.text('默认端口 :1080'), findsOneWidget);
        final proxyField = find.byKey(const ValueKey('deploy-proxy-field'));
        await tester.ensureVisible(proxyField);
        await tester.pumpAndSettle();
        await tester.enterText(proxyField, '127.0.0.1:1080');
        await tester.pumpAndSettle();
        expect(find.textContaining('代理格式无效'), findsNothing);
        expect(tester.takeException(), isNull);
      }
      tester.view.reset();
    });
  });
}

class _Socks5ConnectRecord {
  const _Socks5ConnectRecord({required this.atyp, required this.host, required this.port});
  final int atyp;
  final String host;
  final int port;
}

class _MockSocks5Server {
  _MockSocks5Server._(this._server);

  final ServerSocket _server;
  final List<_Socks5ConnectRecord> records = [];
  final List<String> authenticatedCredentials = [];
  final Set<Socket> _activeSockets = {};

  int get port => _server.port;

  static Future<_MockSocks5Server> start({
    String? requiredUsername,
    String? requiredPassword,
    bool probeOnly = false,
    int replyBndAtyp = 0x01,
    int forcedReplyCode = 0x00,
  }) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final mock = _MockSocks5Server._(server);
    server.listen((client) async {
      mock._activeSockets.add(client);
      unawaited(
        client.done.then(
          (_) => mock._activeSockets.remove(client),
          onError: (Object _) => mock._activeSockets.remove(client),
        ),
      );
      Socket? upstream;
      try {
        final reader = _MockSocketBuffer(client);
        final greeting = await reader.readBytes(2);
        if (greeting[0] != 0x05) {
          client.destroy();
          return;
        }
        final methods = await reader.readBytes(greeting[1]);
        final needsAuth = requiredUsername != null;
        if (needsAuth) {
          if (!methods.contains(0x02)) {
            client.add(const [0x05, 0xff]);
            await client.flush();
            client.destroy();
            return;
          }
          client.add(const [0x05, 0x02]);
          await client.flush();
          final authHead = await reader.readBytes(2);
          final user = utf8.decode(await reader.readBytes(authHead[1]));
          final passLen = (await reader.readBytes(1)).single;
          final pass = utf8.decode(await reader.readBytes(passLen));
          if (authHead[0] != 0x01 || user != requiredUsername || pass != (requiredPassword ?? '')) {
            client.add(const [0x01, 0x01]);
            await client.flush();
            client.destroy();
            return;
          }
          mock.authenticatedCredentials.add('$user:$pass');
          client.add(const [0x01, 0x00]);
          await client.flush();
        } else {
          client.add(const [0x05, 0x00]);
          await client.flush();
        }

        final header = await reader.readBytes(4);
        final atyp = header[3];
        final String host;
        if (atyp == 0x01) {
          host = InternetAddress.fromRawAddress(Uint8List.fromList(await reader.readBytes(4))).address;
        } else if (atyp == 0x04) {
          host = InternetAddress.fromRawAddress(Uint8List.fromList(await reader.readBytes(16))).address;
        } else if (atyp == 0x03) {
          final len = (await reader.readBytes(1)).single;
          host = utf8.decode(await reader.readBytes(len));
        } else {
          client.add(const [0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
          await client.flush();
          client.destroy();
          return;
        }
        final portBytes = await reader.readBytes(2);
        final targetPort = (portBytes[0] << 8) | portBytes[1];
        mock.records.add(_Socks5ConnectRecord(atyp: atyp, host: host, port: targetPort));

        if (forcedReplyCode != 0x00) {
          client.add([0x05, forcedReplyCode, 0x00, 0x01, 0, 0, 0, 0, 0, 0]);
          await client.flush();
          client.destroy();
          return;
        }

        if (!probeOnly) {
          final connectHost = host == 'localhost' ? InternetAddress.loopbackIPv4 : host;
          upstream = await Socket.connect(connectHost, targetPort);
          mock._activeSockets.add(upstream);
          final trackedUpstream = upstream;
          unawaited(
            trackedUpstream.done.then(
              (_) => mock._activeSockets.remove(trackedUpstream),
              onError: (Object _) => mock._activeSockets.remove(trackedUpstream),
            ),
          );
        }

        final replyAddr = switch (replyBndAtyp) {
          0x04 => [0x04, ...InternetAddress.loopbackIPv6.rawAddress],
          0x03 => [0x03, 9, ...utf8.encode('proxy.box')],
          _ => [0x01, 127, 0, 0, 1],
        };
        client.add([0x05, 0x00, 0x00, ...replyAddr, 0x00, 0x00]);
        await client.flush();

        if (upstream != null) {
          final targetSock = upstream;
          reader.pipeTo(targetSock);
          unawaited(
            targetSock
                .listen(
                  (data) {
                    try {
                      client.add(data);
                    } catch (_) {}
                  },
                  onError: (Object _) => client.destroy(),
                  onDone: () => unawaited(client.close().catchError((Object _) {})),
                )
                .asFuture<void>()
                .catchError((Object _) {}),
          );
        }
      } catch (_) {
        upstream?.destroy();
        client.destroy();
      }
    });
    return mock;
  }

  Future<void> close() async {
    for (final sock in _activeSockets.toList()) {
      sock.destroy();
    }
    _activeSockets.clear();
    await _server.close();
  }
}

class _MockSocketBuffer {
  _MockSocketBuffer(this.socket) {
    _sub = socket.listen(
      (chunk) {
        final sink = _pipe;
        if (sink != null) {
          try {
            sink.add(chunk);
          } catch (_) {}
        } else {
          _buf.addAll(chunk);
          _wake?.complete();
          _wake = null;
        }
      },
      onError: (Object _) {
        _closed = true;
        _pipe?.destroy();
        _wake?.complete();
        _wake = null;
      },
      onDone: () {
        _closed = true;
        final sink = _pipe;
        if (sink != null) unawaited(sink.close().catchError((Object _) {}));
        _wake?.complete();
        _wake = null;
      },
    );
  }

  final Socket socket;
  late final StreamSubscription<Uint8List> _sub;
  final List<int> _buf = [];
  Completer<void>? _wake;
  Socket? _pipe;
  bool _closed = false;

  Future<List<int>> readBytes(int count) async {
    while (_buf.length < count) {
      if (_closed) throw const SocketException('closed');
      final w = _wake = Completer<void>();
      await w.future;
    }
    final out = _buf.sublist(0, count);
    _buf.removeRange(0, count);
    return out;
  }

  void pipeTo(Socket sink) {
    _pipe = sink;
    if (_buf.isNotEmpty) {
      try {
        sink.add(Uint8List.fromList(_buf));
      } catch (_) {}
      _buf.clear();
    }
    if (_closed) {
      unawaited(_sub.cancel());
      unawaited(sink.close().catchError((Object _) {}));
    }
  }
}
