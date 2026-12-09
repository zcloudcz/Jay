import 'package:calltype_bot/calltype_bot.dart'
    show ModelLauncher, SteerSupport, scrubSecrets;

import 'cli_providers.dart';
import 'config.dart';
import 'fallback.dart';
import 'http_providers.dart';
import 'images.dart';
import 'provider.dart';

/// The provider [config] asks for: the primary alone, or the chain with
/// `LLM_FALLBACK` (spec F1), each attempt under the first-output limit
/// (F11; zero = none).
LlmProvider buildProvider(
  LlmConfig config, {
  void Function(String) log = _noLog,
  ModelLauncher? launcher,
  Set<LlmProviderKind> exclude = const {},
}) {
  LlmProvider guarded(ProviderSettings s) {
    final single = buildSingleProvider(
      s,
      maxTokens: config.maxTokens,
      launcher: launcher,
    );
    final p = config.secretValues.isEmpty
        ? single
        : ScrubbingProvider(single, config.secretValues);
    return config.firstOutputTimeout > Duration.zero
        ? FirstOutputGuard(p, config.firstOutputTimeout)
        : p;
  }

  final primary = guarded(config.primary);
  final fallbacks = [
    for (final f in config.fallbacks)
      if (!exclude.contains(f.kind)) f,
  ];
  if (fallbacks.isEmpty) return primary;
  return FallbackProvider([
    primary,
    for (final f in fallbacks) guarded(f),
  ], log: log);
}

void _noLog(String _) {}

/// One provider from its settings.
LlmProvider buildSingleProvider(
  ProviderSettings s, {
  int maxTokens = LlmDefaults.maxTokens,
  ModelLauncher? launcher,
}) => switch (s.kind) {
  LlmProviderKind.anthropic => AnthropicProvider(
    apiKey: s.apiKey!,
    model: s.model!,
    baseUrl: s.baseUrl!,
    maxTokens: maxTokens,
    effort: s.effort,
  ),
  LlmProviderKind.openai => OpenAiProvider(
    apiKey: s.apiKey,
    model: s.model!,
    baseUrl: s.baseUrl!,
    maxTokens: maxTokens,
    effort: s.effort,
  ),
  LlmProviderKind.claudeCli => ClaudeCliProvider(
    executable: s.cliBinary!,
    workDir: s.cliWorkDir!,
    model: s.model,
    loginDir: s.loginDir,
    launcher: launcher,
  ),
  LlmProviderKind.codexCli => CodexCliProvider(
    executable: s.cliBinary!,
    workDir: s.cliWorkDir!,
    model: s.model,
    loginDir: s.loginDir,
    launcher: launcher,
  ),
};

/// The image generator [config] opts into (`LLM_IMAGE_MODEL`, provider
/// openai only, spec 2026-11-10-bot-media M8), or null.
ImageGenerator? buildImageGenerator(LlmConfig config) {
  final model = config.imageModel;
  if (model == null || config.provider != LlmProviderKind.openai) return null;
  return OpenAiImageGenerator(
    model: model,
    apiKey: config.apiKey,
    baseUrl: config.baseUrl!,
  );
}

/// Hides key material in a provider's error texts (spec arch-key-isolation
/// K7): an error message is logged and may be quoted to the user, and an
/// endpoint or a CLI could echo a key back.
class ScrubbingProvider implements LlmProvider, SteerCapable {
  ScrubbingProvider(this.inner, this.secrets);

  final LlmProvider inner;
  final Iterable<String> secrets;

  @override
  SteerSupport get steerSupport => steerSupportOf(inner);

  @override
  String get label => inner.label;

  @override
  Stream<String> reply(List<ChatTurn> conversation, {required String system}) =>
      inner
          .reply(conversation, system: system)
          .handleError(
            (Object e, StackTrace st) => Error.throwWithStackTrace(
              e is LlmException
                  ? LlmException(
                      scrubSecrets(e.message, secrets),
                      status: e.status,
                      retryAfter: e.retryAfter,
                    )
                  : e,
              st,
            ),
          );

  @override
  Future<void> close() => inner.close();
}

/// Finds the primary Claude Code provider behind the wrappers and checks
/// its version against [ClaudeCliProvider.verifiedNativeSteer]; returns the
/// steering level of [provider] afterwards (arch-steering-model.md 3.3).
Future<SteerSupport> detectProviderSteer(
  LlmProvider provider, {
  List<String> verified = ClaudeCliProvider.verifiedNativeSteer,
}) async {
  var p = provider;
  while (true) {
    switch (p) {
      case FirstOutputGuard(:final inner):
        p = inner;
      case ScrubbingProvider(:final inner):
        p = inner;
      case FallbackProvider(:final providers):
        p = providers.first;
      case ClaudeCliProvider():
        await p.detectSteer(verified: verified);
        return steerSupportOf(provider);
      default:
        return steerSupportOf(provider);
    }
  }
}
