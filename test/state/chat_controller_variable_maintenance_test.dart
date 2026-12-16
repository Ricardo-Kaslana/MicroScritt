// ChatController 变量主动维护接线契约:门控与可见跳过原因、单槽令牌换发与中断、
// 成功落库 + 视图失效 + 板级摘要、严格模式提案、失败诊断、空板良性跳过、
// **不推 delta 游标 / 不重置审计计数器**。事件脚本化后端 + 真实 FFI 库;
// usage_records 走 raw SQL 断言。
import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:microscritt/backend/llm_backend.dart';
import 'package:microscritt/data/character_repository.dart';
import 'package:microscritt/data/database.dart';
import 'package:microscritt/data/message_repository.dart';
import 'package:microscritt/data/session_repository.dart';
import 'package:microscritt/data/variable_repository.dart';
import 'package:microscritt/engine/background_status.dart';
import 'package:microscritt/engine/hook_runtime.dart';
import 'package:microscritt/models/app_settings.dart';
import 'package:microscritt/models/backend_config.dart';
import 'package:microscritt/models/character_card.dart';
import 'package:microscritt/models/llm_tool.dart';
import 'package:microscritt/models/token_usage.dart';
import 'package:microscritt/models/variable.dart';
import 'package:microscritt/state/chat_controller.dart';
import 'package:microscritt/state/providers.dart';
import '../support/scripted_llm_backend.dart';
import '../support/test_database.dart';

class _NoopRuntime implements HookRuntime {
  @override
  Future<String?> evaluate(String js) async => null;
}

void main() {
  late AppDatabase db;
  late int sessionId;

  setUp(() async {
    db = await openTestDb();
    final charId = await CharacterRepository(
      db,
    ).insert(const CharacterCard(name: 'Alice'));
    sessionId = await SessionRepository(db).create(charId, 's1');
  });

  ProviderContainer makeContainer(
    LlmBackend backend, {
    AppSettings settings = const AppSettings(),
    bool withBackendConfig = true,
  }) => ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(db),
      if (withBackendConfig)
        backendConfigProvider.overrideWith(
          (ref) => const BackendConfig(
            provider: BackendProvider.openai,
            baseUrl: 'https://api.openai.com/v1',
            apiKey: 'sk-test',
            model: 'gpt-4o',
          ),
        ),
      backendProvider.overrideWith((ref) => backend),
      hookRuntimeProvider.overrideWith((ref) => _NoopRuntime()),
      appSettingsProvider.overrideWith((ref) => settings),
    ],
  );

  Future<void> awaitBackground(ProviderContainer container) async {
    final task = container.read(chatControllerProvider.notifier).backgroundTask;
    if (task != null) await task;
  }

  Future<void> waitFor(bool Function() condition, {String? message}) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail(message ?? 'condition not met within 10s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<List<Map<String, Object?>>> bgRows() => db.db.query(
    'usage_records',
    where: "session_id = ? AND kind = 'background'",
    whereArgs: [sessionId],
  );

  Future<List<Map<String, Object?>>> waitRows(int count) async {
    for (var i = 0; i < 300; i++) {
      if ((await bgRows()).length >= count) break;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return bgRows();
  }

  List<LlmEvent> json(String text, {TokenUsage? usage}) => [
    TextDelta(text),
    if (usage != null) UsageEvent(usage),
    const DoneEvent(),
  ];
  List<LlmEvent> replyStep() => [const TextDelta('reply.'), const DoneEvent()];

  Future<void> seedBoard({int turns = 2}) async {
    final msgs = MessageRepository(db);
    for (var i = 0; i < turns; i++) {
      await msgs.append(
        sessionId: sessionId,
        role: i.isEven ? 'user' : 'assistant',
        content: 'turn $i',
      );
    }
    await VariableRepository(
      db,
    ).upsert(sessionId, 'hp', '10', access: VariableAccess.full);
  }

  Future<ChatController> loaded(ProviderContainer container) async {
    final controller = container.read(chatControllerProvider.notifier);
    await controller.load(
      sessionId: sessionId,
      character: const CharacterCard(name: 'Alice'),
    );
    return controller;
  }

  test('成功轮:整理落库、视图失效、板级摘要、后台桶累加、逐请求记账', () async {
    await seedBoard();
    final backend = ScriptedLlmBackend([
      json(
        '{"variables":{"hp":"12"},"removeVariables":[]}',
        usage: const TokenUsage(inputTokens: 30, outputTokens: 9),
      ),
    ]);
    final container = makeContainer(backend);
    addTearDown(container.dispose);
    // 先把变量视图缓存为旧值,验证成功后失效。
    expect(
      (await container.read(
        variableRowsProvider(sessionId).future,
      )).single.value,
      '10',
    );

    final controller = await loaded(container);
    await controller.maintainVariables();
    await awaitBackground(container);

    expect(await VariableRepository(db).bySession(sessionId), {'hp': '12'});
    final state = container.read(chatControllerProvider);
    expect(state.backgroundStatus, BackgroundStatus.succeeded);
    expect(state.backgroundSummary, '变量整理完成:更新 1 键');
    expect(state.backgroundInputTokens, 30);
    expect(state.backgroundOutputTokens, 9);
    // 视图已失效:再读拿到新值。
    expect(
      (await container.read(
        variableRowsProvider(sessionId).future,
      )).single.value,
      '12',
    );
    final rows = await waitRows(1);
    expect(rows, hasLength(1));
    expect(rows.single['reported'], 1);
    expect(rows.single['input_tokens'], 30);
  });

  test('无变化时摘要为「无明显变化」,仍算成功', () async {
    await seedBoard();
    final backend = ScriptedLlmBackend([
      json('{"variables":{},"removeVariables":[]}'),
    ]);
    final container = makeContainer(backend);
    addTearDown(container.dispose);
    final controller = await loaded(container);

    await controller.maintainVariables();
    await awaitBackground(container);

    final state = container.read(chatControllerProvider);
    expect(state.backgroundStatus, BackgroundStatus.succeeded);
    expect(state.backgroundSummary, '变量整理完成(无明显变化)');
  });

  test('严格模式:删除只落提案,待确认视图失效', () async {
    await seedBoard();
    final backend = ScriptedLlmBackend([
      json('{"variables":{},"removeVariables":["hp"]}'),
    ]);
    final container = makeContainer(
      backend,
      settings: const AppSettings(backgroundDeletionConfirm: true),
    );
    addTearDown(container.dispose);
    final controller = await loaded(container);

    await controller.maintainVariables();
    await awaitBackground(container);

    expect(await VariableRepository(db).bySession(sessionId), {'hp': '10'});
    expect(
      container.read(chatControllerProvider).backgroundSummary,
      '变量整理完成:建议删除 1 键待确认',
    );
    expect(
      (await container.read(
        pendingVariableDeletionsProvider(sessionId).future,
      )).map((p) => p.key),
      ['hp'],
    );
  });

  test('未配置 LLM 时静默早退,不发起调用', () async {
    await seedBoard();
    final backend = ScriptedLlmBackend([json('{"variables":{}}')]);
    final container = makeContainer(backend, withBackendConfig: false);
    addTearDown(container.dispose);
    final controller = await loaded(container);

    await controller.maintainVariables();
    await awaitBackground(container);

    expect(backend.calls, 0);
    expect(
      container.read(chatControllerProvider).backgroundStatus,
      BackgroundStatus.idle,
    );
  });

  test('后台在飞时串行化跳过,并给出可见原因', () async {
    await seedBoard();
    final gate = Completer<void>();
    final started = Completer<void>();
    final backend = ScriptedLlmBackend(
      [json('{"variables":{"hp":"12"}}')],
      gates: {0: gate},
      onRequest: (_) => started.complete(),
    );
    final container = makeContainer(backend);
    addTearDown(container.dispose);
    final controller = await loaded(container);

    await controller.maintainVariables();
    await started.future;
    // 第二次点击:在飞轮未结束 → 跳过且不换发令牌、不打断首轮。
    await controller.maintainVariables();
    expect(
      container.read(chatControllerProvider).backgroundSummary,
      contains('主写或后台维护正在运行'),
    );
    expect(
      container.read(chatControllerProvider).backgroundStatus,
      BackgroundStatus.skipped,
    );

    gate.complete();
    await awaitBackground(container);
    // 首轮照常提交(未被第二次点击打断)。
    expect(await VariableRepository(db).bySession(sessionId), {'hp': '12'});
    expect(backend.calls, 1);
  });

  test('空板良性跳过:零 LLM 调用,状态给出原因', () async {
    await MessageRepository(
      db,
    ).append(sessionId: sessionId, role: 'user', content: 'hi');
    final backend = ScriptedLlmBackend([json('{"variables":{}}')]);
    final container = makeContainer(backend);
    addTearDown(container.dispose);
    final controller = await loaded(container);

    await controller.maintainVariables();
    await awaitBackground(container);

    expect(backend.calls, 0);
    final state = container.read(chatControllerProvider);
    expect(state.backgroundStatus, BackgroundStatus.skipped);
    expect(state.backgroundSummary, contains('变量板为空'));
  });

  test('失败轮:状态 failed + 诊断摘要,零写入,记账只计请求次数', () async {
    await seedBoard();
    final backend = ScriptedLlmBackend([
      [const ErrorEvent('bg down')],
    ]);
    final container = makeContainer(backend);
    addTearDown(container.dispose);
    final controller = await loaded(container);

    await controller.maintainVariables();
    await awaitBackground(container);

    final state = container.read(chatControllerProvider);
    expect(state.backgroundStatus, BackgroundStatus.failed);
    expect(state.backgroundSummary, contains('变量维护调用出错'));
    expect(state.backgroundSummary, contains('bg down'));
    expect(await VariableRepository(db).bySession(sessionId), {'hp': '10'});
    final rows = await waitRows(1);
    expect(rows, hasLength(1));
    expect(rows.single['reported'], 0);
  });

  test('interrupt:在飞轮被取消,零写入,状态收敛为已中断', () async {
    await seedBoard();
    final gate = Completer<void>();
    final started = Completer<void>();
    final backend = ScriptedLlmBackend(
      [json('{"variables":{"hp":"12"}}')],
      gates: {0: gate},
      onRequest: (_) => started.complete(),
    );
    final container = makeContainer(backend);
    addTearDown(container.dispose);
    final controller = await loaded(container);

    await controller.maintainVariables();
    await started.future;
    controller.interrupt();
    gate.complete();
    await waitFor(
      () =>
          container.read(chatControllerProvider).backgroundStatus ==
          BackgroundStatus.interrupted,
    );
    await awaitBackground(container);

    expect(
      container.read(chatControllerProvider).backgroundSummary,
      contains('变量维护已中断'),
    );
    expect(await VariableRepository(db).bySession(sessionId), {'hp': '10'});
  });

  test('不重置审计计数器:hybrid 下 4 轮 + 主动维护 + 1 轮仍触发审计', () async {
    final backend = ScriptedLlmBackend([
      for (var i = 0; i < 4; i++) ...[
        replyStep(),
        json('{"variables":{"hp":"$i"}}'),
      ],
      json('{"variables":{"hp":"maintained"}}'), // 主动维护(legacy 单发)
      replyStep(), // 第 5 次发送的主写
      json('{"variables":{"hp":"5"}}'), // 第 5 轮 delta 维护
      // 审计(agentic 两步)
      [
        const ToolCallsEvent([
          ToolCall(
            id: 'c1',
            name: 'setVariables',
            arguments: '{"variables":{"hp":"audited"}}',
          ),
        ]),
        const DoneEvent(),
      ],
      [
        const ToolCallsEvent([
          ToolCall(id: 'c2', name: 'finish', arguments: '{}'),
        ]),
        const DoneEvent(),
      ],
    ]);
    final container = makeContainer(
      backend,
      settings: const AppSettings(backgroundMode: BackgroundMode.hybrid),
    );
    addTearDown(container.dispose);
    final controller = await loaded(container);
    await VariableRepository(
      db,
    ).upsert(sessionId, 'hp', '10', access: VariableAccess.full);

    for (var i = 0; i < 4; i++) {
      await controller.send('hi $i');
      await awaitBackground(container);
    }
    expect(
      container.read(chatControllerProvider).backgroundSummary,
      isNot(contains('审计')),
    );

    await controller.maintainVariables();
    await awaitBackground(container);
    expect(
      container.read(chatControllerProvider).backgroundSummary,
      contains('变量整理完成'),
    );
    expect(await VariableRepository(db).bySession(sessionId), {
      'hp': 'maintained',
    });

    // 计数器未被主动维护重置:第 5 个成功变量轮仍触发审计。
    await controller.send('hi 4');
    await waitFor(
      () => container
          .read(chatControllerProvider)
          .backgroundSummary
          .contains('审计完成'),
    );
    await awaitBackground(container);
    expect(await VariableRepository(db).bySession(sessionId), {
      'hp': 'audited',
    });
  });
}
