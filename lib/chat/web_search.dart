import '../ai/provider_config.dart';
import '../core/i18n.dart';
import '../core/net.dart';
import '../data/models_misc.dart';

/// Resolve the chat toggle against both the model and its wire protocol.
/// A model capability alone does not mean the adapter can send a native tool.
enum WebSearchRoute {
  builtIn,
  service,
  unsupported,
  unconfigured;

  static WebSearchRoute resolve(ProviderConfig provider, ModelConfig model, SearchServiceConfig? search) {
    if (model.builtInTools.contains(BuiltInTool.search) && provider.supportsBuiltInSearch) return builtIn;
    if (!model.tools) return unsupported;
    if (search == null ||
        (search.needsKey && search.apiKey.trim().isEmpty) ||
        (search.type == SearchServiceType.searxng && search.url.trim().isEmpty)) {
      return unconfigured;
    }
    return service;
  }

  String? get error => switch (this) {
    unsupported => t('当前模型无法联网搜索，请启用工具调用或切换模型', 'Enable tool use or switch to a model with web search'),
    unconfigured => t('请先在设置中配置联网搜索服务', 'Configure a web search service in Settings first'),
    _ => null,
  };

  String get firstRoundHint =>
      'Web search is enabled for this turn. Before answering, '
      '${this == builtIn ? 'use the built-in web search' : 'call search_web'} with a focused query. '
      'Keep private details out of queries. Cite the sources you used; if search fails, say so.';

  /// Respect explicit tool overrides, including null (remove the field).
  static bool canSetChoice(Iterable<CustomBody> overrides) => !overrides.any(
    (b) => const {'tools', 'tool_choice', 'toolConfig', 'tool_config'}.contains(b.key.trim().split('.').first),
  );

  static bool choiceRejected(ApiException error) =>
      (error.status == 400 || error.status == 422) &&
      RegExp(
        r'tool[_ ]?choice|function[_ ]?calling[_ ]?config|allowed[_ ]?function[_ ]?names',
        caseSensitive: false,
      ).hasMatch('${error.message} ${error.body ?? ''}');
}
