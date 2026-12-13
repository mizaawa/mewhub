import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mewhub/ai/message.dart';
import 'package:mewhub/ai/provider_config.dart';
import 'package:mewhub/chat/chat_controller.dart';
import 'package:mewhub/chat/web_search.dart';
import 'package:mewhub/core/net.dart';
import 'package:mewhub/core/paths.dart';
import 'package:mewhub/data/conversation.dart';
import 'package:mewhub/data/models_misc.dart';
import 'package:mewhub/state/settings_store.dart';
import 'package:mewhub/tools/mcp.dart';

import 'chat_edit_resend_test.dart' show MemoryDatabase;

class _LoopbackHttpOverrides extends HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('native search needs a compatible protocol but not local function calling', () {
    final chat = ProviderConfig(kind: ProviderKind.openai, name: 'chat', baseUrl: 'https://example.org/v1');
    final native = ModelConfig(modelId: 'fixture', builtInTools: {BuiltInTool.search});
    final functions = native.copyWith(abilities: {ModelAbility.tool});
    final service = SearchServiceConfig(type: SearchServiceType.bing);

    for (final provider in [
      chat.copyWith(useResponsesApi: true),
      chat.copyWith(baseUrl: 'https://openrouter.ai/api/v1'),
      chat.copyWith(kind: ProviderKind.anthropic),
      chat.copyWith(kind: ProviderKind.google),
    ]) {
      expect(WebSearchRoute.resolve(provider, native, null), WebSearchRoute.builtIn);
    }
    expect(WebSearchRoute.resolve(chat, native, service).error, isNotNull);
    expect(WebSearchRoute.resolve(chat, functions, null).error, isNotNull);
    expect(WebSearchRoute.resolve(chat, functions, service), WebSearchRoute.service);
    expect(WebSearchRoute.canSetChoice(const [CustomBody('tool_choice', 'null')]), isFalse);
    expect(WebSearchRoute.canSetChoice(const [CustomBody('toolConfig.functionCallingConfig.mode', 'AUTO')]), isFalse);
    expect(WebSearchRoute.choiceRejected(ApiException('invalid tools', status: 400)), isFalse);
    expect(WebSearchRoute.choiceRejected(ApiException('tool_choice', status: 401)), isFalse);
  });

  test('chat captures search at send, falls back once, uses the configured service and releases the choice', () async {
    final temp = await Directory.systemTemp.createTemp('mewhub_search');
    AppPaths.support = temp;
    AppPaths.cache = temp;
    FlutterSecureStorage.setMockInitialValues({});
    final store = await SettingsStore.load();
    final mcp = McpManager();
    final requests = <Map<String, dynamic>>[];
    final queries = <String?>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      final res = request.response;
      res.headers.contentType = ContentType.json;
      if (request.uri.path == '/search') {
        queries.add(request.uri.queryParameters['q']);
        res.write('{"results":[{"title":"Fixture result","url":"https://example.org"}]}');
      } else {
        requests.add(jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>);
        if (requests.length == 1) {
          res.statusCode = 400;
          res.write('{"error":{"message":"tool_choice is unsupported"}}');
        } else if (requests.length == 2) {
          res.write(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'tool_calls': [
                      {
                        'id': 'search1',
                        'function': {'name': 'search_web', 'arguments': '{"query":"fixture"}'},
                      },
                    ],
                  },
                },
              ],
            }),
          );
        } else {
          res.write('{"choices":[{"message":{"content":"done"}}]}');
        }
      }
      await res.close();
    });
    final model = ModelConfig(modelId: 'fixture', abilities: {ModelAbility.tool}, builtInTools: {BuiltInTool.search});
    final provider = ProviderConfig(kind: ProviderKind.openai, name: 'fixture', baseUrl: base, models: [model]);
    store.update(
      (s) => s.copyWith(
        providers: [provider],
        chatModelId: model.id,
        autoRetry: false,
        searchServices: [SearchServiceConfig(type: SearchServiceType.searxng, url: base)],
        assistants: [s.currentAssistant.copyWith(enableWebSearch: true, stream: false, localTools: const {})],
      ),
    );
    final chat = ChatController(
      store: store,
      db: MemoryDatabase(),
      mcp: mcp,
      conversation: Conversation(assistantId: store.value.currentAssistantId),
    );
    try {
      await HttpOverrides.runWithHttpOverrides(() async {
        Net.reconfigure();
        final reply = chat.send([const TextPart('Look this up')]);
        store.upsertAssistant(chat.assistant.copyWith(enableWebSearch: false));
        await reply;
        expect(chat.lastError, isNull);
        expect(queries, ['fixture']);
        expect(requests, hasLength(3));
        expect(requests.first['tool_choice'], {
          'type': 'function',
          'function': {'name': 'search_web'},
        });
        expect(requests[1], {...requests.first}..remove('tool_choice'));
        expect(requests[1]['messages'].first['content'], contains('call search_web'));
        expect(requests[2], isNot(contains('tool_choice')));
        expect(requests[2]['messages'].last['content'], contains('Fixture result'));
        expect(jsonEncode(requests[2]['messages']), isNot(contains('call search_web')));

        await chat.send([const TextPart('Next turn')]);
        expect(chat.lastError, isNull);
        expect(requests, hasLength(4));
        expect(requests.last, isNot(contains('tools')));
        expect(requests.last, isNot(contains('tool_choice')));
      }, _LoopbackHttpOverrides());
    } finally {
      chat.dispose();
      mcp.dispose();
      await server.close(force: true);
      Net.reconfigure();
      store.dispose();
      // dispose queues its own asynchronous write. Drain it before deleting the fixture.
      await store.flush();
      await temp.delete(recursive: true);
    }
  });
}
