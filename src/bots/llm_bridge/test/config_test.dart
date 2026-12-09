import 'package:llm_bridge/llm_bridge.dart';
import 'package:test/test.dart';

void main() {
  const base = {
    'CALLTYPE_API_URL': 'https://api.example.invalid/',
    'ALLOWED_HANDLES': 'ct-aaaa-0001, CT-BBBB-0002',
    'BOT_STORE_PATH': '/tmp/x/bot.store',
  };

  LlmConfig parse(Map<String, String> extra) =>
      LlmConfig.fromEnvironment({...base, ...extra});

  /// The provider under the first-output guard (spec F11).
  /// ... and under the K7 error scrubber.
  LlmProvider unwrap(LlmProvider p) {
    final q = p is FirstOutputGuard ? p.inner : p;
    return q is ScrubbingProvider ? q.inner : q;
  }

  Matcher configError(String text) => throwsA(
    isA<ConfigException>().having((e) => e.message, 'message', contains(text)),
  );

  test('anthropic defaults', () {
    final c = parse({'LLM_PROVIDER': 'anthropic', 'ANTHROPIC_API_KEY': 'k'});
    expect(c.provider, LlmProviderKind.anthropic);
    expect(c.model, 'claude-sonnet-5-5');
    expect(c.effort, 'low');
    expect(c.baseUrl, 'https://api.anthropic.com');
    expect(c.apiUrl, 'https://api.example.invalid');
    expect(c.allowedHandles, {'CT-AAAA-0001', 'CT-BBBB-0002'});
    expect(c.historyMessages, 20);
    expect(c.maxTokens, 8192);
    expect(c.displayName, 'Jay bot');
    expect(c.systemPrompt, contains('Jay bot'));
    expect(c.statePath, '/tmp/x/bot.store.llm');
    expect(c.greeting, isTrue);
    expect(unwrap(buildProvider(c)), isA<AnthropicProvider>());
  });

  test('anthropic without a key is refused with a hint', () {
    expect(
      () => parse({'LLM_PROVIDER': 'anthropic'}),
      configError('ANTHROPIC_API_KEY'),
    );
  });

  test('openai official: key required, default model and effort', () {
    expect(
      () => parse({'LLM_PROVIDER': 'openai'}),
      configError('OPENAI_API_KEY'),
    );
    final c = parse({'LLM_PROVIDER': 'openai', 'OPENAI_API_KEY': 'k'});
    expect(c.model, 'gpt-6.1-sol');
    expect(c.effort, 'low');
    expect(c.baseUrl, 'https://api.openai.com/v1');
  });

  test('openai-compatible: no key needed, model required, no effort', () {
    expect(
      () => parse({
        'LLM_PROVIDER': 'openai',
        'OPENAI_BASE_URL': 'http://localhost:11434/v1',
      }),
      configError('LLM_MODEL'),
    );
    final c = parse({
      'LLM_PROVIDER': 'openai',
      'OPENAI_BASE_URL': 'http://localhost:11434/v1/',
      'LLM_MODEL': 'llama3.3',
    });
    expect(c.apiKey, isNull);
    expect(c.effort, isNull);
    expect(c.baseUrl, 'http://localhost:11434/v1');
    final o = unwrap(buildProvider(c)) as OpenAiProvider;
    expect(o.model, 'llama3.3');
  });

  test('LLM_EFFORT overrides; none switches it off', () {
    expect(
      parse({
        'LLM_PROVIDER': 'anthropic',
        'ANTHROPIC_API_KEY': 'k',
        'LLM_EFFORT': 'medium',
      }).effort,
      'medium',
    );
    expect(
      parse({
        'LLM_PROVIDER': 'anthropic',
        'ANTHROPIC_API_KEY': 'k',
        'LLM_EFFORT': 'none',
      }).effort,
      isNull,
    );
  });

  test('cli providers need no key; binaries and work dir default', () {
    final claude = parse({'LLM_PROVIDER': 'claude-cli'});
    expect(claude.apiKey, isNull);
    expect(claude.model, isNull);
    expect(claude.cliBinary, 'claude');
    expect(claude.cliWorkDir, '/tmp/x.work/cli');
    expect(unwrap(buildProvider(claude)), isA<ClaudeCliProvider>());
    final codex = parse({
      'LLM_PROVIDER': 'codex-cli',
      'CODEX_BIN': '/opt/codex',
    });
    expect(codex.cliBinary, '/opt/codex');
    expect(unwrap(buildProvider(codex)), isA<CodexCliProvider>());
  });

  test('missing or unknown provider names the valid ones', () {
    expect(
      () => parse({}),
      configError('anthropic, openai, claude-cli, codex-cli'),
    );
    expect(
      () => parse({'LLM_PROVIDER': 'gemini'}),
      configError('"gemini" is unknown'),
    );
  });

  test('ALLOWED_HANDLES is fail-closed', () {
    expect(
      () => LlmConfig.fromEnvironment({
        ...base,
        'ALLOWED_HANDLES': ' , ',
        'LLM_PROVIDER': 'claude-cli',
      }),
      configError('refusing to start'),
    );
    expect(
      () => LlmConfig.fromEnvironment({
        ...base,
        'ALLOWED_HANDLES': 'CT-AAAA-0001,martin',
        'LLM_PROVIDER': 'claude-cli',
      }),
      configError('"MARTIN" is not a Jay handle'),
    );
  });

  test('missing API URL and bad numbers are clear errors', () {
    expect(
      () => LlmConfig.fromEnvironment({
        'ALLOWED_HANDLES': 'CT-AAAA-0001',
        'LLM_PROVIDER': 'claude-cli',
      }),
      configError('CALLTYPE_API_URL'),
    );
    expect(
      () => parse({'LLM_PROVIDER': 'claude-cli', 'LLM_HISTORY_MESSAGES': '-1'}),
      configError('LLM_HISTORY_MESSAGES'),
    );
    expect(
      () =>
          parse({'LLM_PROVIDER': 'claude-cli', 'CALLTYPE_API_URL': 'ftp://x'}),
      configError('http(s) URL'),
    );
    expect(
      () => parse({'LLM_PROVIDER': 'claude-cli', 'BOT_GREETING': 'maybe'}),
      configError('BOT_GREETING'),
    );
  });

  test('ACK_REACTIONS: on by default, off, typo refused', () {
    expect(parse({'LLM_PROVIDER': 'claude-cli'}).ackReactions, isTrue);
    expect(
      parse({
        'LLM_PROVIDER': 'claude-cli',
        'ACK_REACTIONS': 'off',
      }).ackReactions,
      isFalse,
    );
    expect(
      () => parse({'LLM_PROVIDER': 'claude-cli', 'ACK_REACTIONS': 'yes'}),
      configError('ACK_REACTIONS'),
    );
  });

  test('custom prompt, name, history, greeting off', () {
    final c = parse({
      'LLM_PROVIDER': 'claude-cli',
      'BOT_DISPLAY_NAME': 'Pepa',
      'LLM_SYSTEM_PROMPT': 'Mluv jako pirát.',
      'LLM_HISTORY_MESSAGES': '0',
      'BOT_GREETING': 'off',
    });
    expect(c.displayName, 'Pepa');
    expect(c.systemPrompt, 'Mluv jako pirát.');
    expect(c.historyMessages, 0);
    expect(c.greeting, isFalse);
  });

  test('resolveAllowedHandles: unknown skipped, none known refused', () async {
    final logs = <String>[];
    final ids = await resolveAllowedHandles(
      {'CT-AAAA-0001', 'CT-ZZZZ-9999'},
      (h) async => h == 'CT-AAAA-0001' ? 'ABC-ID' : null,
      log: logs.add,
    );
    expect(ids, {'abc-id': 'CT-AAAA-0001'});
    expect(logs.single, contains('CT-ZZZZ-9999'));
    await expectLater(
      resolveAllowedHandles({'CT-ZZZZ-9999'}, (_) async => null),
      throwsA(isA<ConfigException>()),
    );
  });

  test('public 1:1 (spec 2026-11-27-bot-public-dm): defaults off', () {
    final c = parse({'LLM_PROVIDER': 'claude-cli'});
    expect(c.publicDm, isFalse);
    expect(c.inbound, isNull);
    expect(c.publicRate, 20);
    expect(c.publicDaily, 200);
    expect(c.publicBotRate, 5);
  });

  test('public 1:1: PUBLIC_DM=on publishes open, limits parsed', () {
    final cli = {'LLM_PROVIDER': 'claude-cli'};
    final c = parse({
      ...cli,
      'PUBLIC_DM': 'on',
      'LLM_PUBLIC_RATE': '3',
      'LLM_PUBLIC_DAILY': '50',
      'LLM_PUBLIC_BOT_RATE': '0',
    });
    expect(c.publicDm, isTrue);
    expect(c.inbound, 'open');
    expect(c.publicRate, 3);
    expect(c.publicDaily, 50);
    expect(c.publicBotRate, 0);
    // Groups are untouched by the mode.
    expect(c.groupReplies, GroupReplies.owners);
    expect(parse({...cli, 'PUBLIC_DM': 'true'}).publicDm, isTrue);
    expect(parse({...cli, 'PUBLIC_DM': 'off'}).publicDm, isFalse);
    expect(
      parse({...cli, 'PUBLIC_DM': 'on', 'BOT_INBOUND': 'open'}).inbound,
      'open',
    );
    expect(
      () => parse({...cli, 'PUBLIC_DM': 'yes please'}),
      configError('PUBLIC_DM must be on or off'),
    );
    expect(
      () => parse({...cli, 'PUBLIC_DM': 'on', 'BOT_INBOUND': 'owners'}),
      configError('BOT_INBOUND=owners is set'),
    );
    expect(
      () => parse({...cli, 'LLM_PUBLIC_RATE': '0'}),
      configError('LLM_PUBLIC_RATE must be an integer >= 1'),
    );
    expect(
      () => parse({...cli, 'LLM_PUBLIC_DAILY': 'many'}),
      configError('LLM_PUBLIC_DAILY must be an integer >= 1'),
    );
    expect(
      () => parse({...cli, 'LLM_PUBLIC_BOT_RATE': '-1'}),
      configError('LLM_PUBLIC_BOT_RATE must be an integer >= 0'),
    );
  });

  test('bot access: GROUP_REPLIES, BOT_INBOUND, PEER_MAX_TURNS_CAP', () {
    final cli = {'LLM_PROVIDER': 'claude-cli'};
    final d = parse(cli);
    // Subscription CLIs answer only owners unless opted in; API keys
    // answer members of owner groups by default.
    expect(d.groupReplies, GroupReplies.owners);
    expect(
      parse({
        'LLM_PROVIDER': 'anthropic',
        'ANTHROPIC_API_KEY': 'k',
      }).groupReplies,
      GroupReplies.members,
    );
    expect(
      parse({...cli, 'GROUP_REPLIES': 'members'}).groupReplies,
      GroupReplies.members,
    );
    expect(d.inbound, isNull);
    expect(d.peerTurnsCap, 50);
    final c = parse({
      ...cli,
      'GROUP_REPLIES': 'Owners',
      'BOT_INBOUND': 'open',
      'PEER_MAX_TURNS_CAP': '0',
    });
    expect(c.groupReplies, GroupReplies.owners);
    expect(c.inbound, 'open');
    expect(c.peerTurnsCap, 0);
    expect(
      () => parse({...cli, 'GROUP_REPLIES': 'all'}),
      configError('GROUP_REPLIES must be members or owners'),
    );
    expect(
      () => parse({...cli, 'BOT_INBOUND': 'everyone'}),
      configError('BOT_INBOUND must be owners or open'),
    );
  });

  group('LLM_FALLBACK (spec 2026-11-12-llm-bridge-fallback-rescue)', () {
    test('F1: unset or empty = no chain, the plain provider', () {
      for (final env in [
        {'LLM_PROVIDER': 'claude-cli'},
        {'LLM_PROVIDER': 'claude-cli', 'LLM_FALLBACK': ' , '},
      ]) {
        final c = parse(env);
        expect(c.fallbacks, isEmpty);
        final p = buildProvider(c);
        expect(p, isA<FirstOutputGuard>());
        expect(unwrap(p), isA<ClaudeCliProvider>());
      }
    });

    test('F1/F7: ordered chain, label joined by ->', () {
      final c = parse({
        'LLM_PROVIDER': 'claude-cli',
        'LLM_FALLBACK': 'codex-cli, anthropic',
        'ANTHROPIC_API_KEY': 'k',
        'CODEX_BIN': '/opt/codex',
      });
      expect(c.fallbacks.map((f) => f.kind), [
        LlmProviderKind.codexCli,
        LlmProviderKind.anthropic,
      ]);
      expect(c.fallbacks.first.cliBinary, '/opt/codex');
      expect(c.fallbacks.first.cliWorkDir, '/tmp/x.work/cli');
      final p = buildProvider(c) as FallbackProvider;
      expect(p.providers.map(unwrap), [
        isA<ClaudeCliProvider>(),
        isA<CodexCliProvider>(),
        isA<AnthropicProvider>(),
      ]);
      expect(
        p.label,
        'Claude Code CLI -> Codex CLI -> Anthropic claude-sonnet-5-5',
      );
    });

    test('F2: unknown, duplicate, primary repeated', () {
      expect(
        () => parse({'LLM_PROVIDER': 'claude-cli', 'LLM_FALLBACK': 'gemini'}),
        configError('LLM_FALLBACK: "gemini" is unknown'),
      );
      expect(
        () => parse({
          'LLM_PROVIDER': 'claude-cli',
          'LLM_FALLBACK': 'codex-cli,codex-cli',
        }),
        configError('codex-cli is listed twice'),
      );
      expect(
        () =>
            parse({'LLM_PROVIDER': 'claude-cli', 'LLM_FALLBACK': 'Claude-CLI'}),
        configError('already LLM_PROVIDER'),
      );
    });

    test('F2: a fallback without its key fails at start', () {
      expect(
        () =>
            parse({'LLM_PROVIDER': 'claude-cli', 'LLM_FALLBACK': 'anthropic'}),
        configError('ANTHROPIC_API_KEY'),
      );
      expect(
        () => parse({'LLM_PROVIDER': 'codex-cli', 'LLM_FALLBACK': 'openai'}),
        configError('OPENAI_API_KEY'),
      );
    });

    test('F3: model and effort only on the primary', () {
      final c = parse({
        'LLM_PROVIDER': 'claude-cli',
        'LLM_MODEL': 'opus',
        'LLM_EFFORT': 'high',
        'LLM_FALLBACK': 'codex-cli,anthropic,openai',
        'ANTHROPIC_API_KEY': 'k',
        'OPENAI_API_KEY': 'o',
      });
      expect(c.model, 'opus');
      expect(c.fallbacks[0].model, isNull);
      expect(c.fallbacks[1].model, 'claude-sonnet-5-5');
      expect(c.fallbacks[1].effort, 'low');
      expect(c.fallbacks[2].model, 'gpt-6.1-sol');
      expect(c.fallbacks[2].effort, 'low');
    });

    test('F3: openai fallback with a custom base URL is refused', () {
      expect(
        () => parse({
          'LLM_PROVIDER': 'claude-cli',
          'LLM_FALLBACK': 'openai',
          'OPENAI_BASE_URL': 'http://localhost:11434/v1',
        }),
        configError('LLM_FALLBACK=openai with a custom OPENAI_BASE_URL'),
      );
    });

    test('F8: a CLI anywhere in the chain defaults groups to owners', () {
      final c = parse({
        'LLM_PROVIDER': 'anthropic',
        'ANTHROPIC_API_KEY': 'k',
        'LLM_FALLBACK': 'codex-cli',
      });
      expect(c.groupReplies, GroupReplies.owners);
      final api = parse({
        'LLM_PROVIDER': 'anthropic',
        'ANTHROPIC_API_KEY': 'k',
        'LLM_FALLBACK': 'openai',
        'OPENAI_API_KEY': 'o',
      });
      expect(api.groupReplies, GroupReplies.members);
    });

    test('F11: LLM_FIRST_OUTPUT_SECONDS default 60, 0 = no guard', () {
      expect(
        parse({'LLM_PROVIDER': 'claude-cli'}).firstOutputTimeout,
        const Duration(seconds: 60),
      );
      final off = parse({
        'LLM_PROVIDER': 'claude-cli',
        'LLM_FIRST_OUTPUT_SECONDS': '0',
      });
      expect(off.firstOutputTimeout, Duration.zero);
      expect(buildProvider(off), isA<ClaudeCliProvider>());
      expect(
        () => parse({
          'LLM_PROVIDER': 'claude-cli',
          'LLM_FIRST_OUTPUT_SECONDS': 'x',
        }),
        configError('LLM_FIRST_OUTPUT_SECONDS'),
      );
    });
  });
}
