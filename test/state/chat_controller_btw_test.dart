// `/btw` 临时对话契约:从主写当前完整上下文起笔、转录纯内存不落库、
// 不触发后台维护、可与主写流式并行、彻底关闭/切会话即丢弃。
// 事件脚本化后端 + 真实 FFI 库;usage_records 走 raw SQL 断言。
import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:microscritt/backend/llm_backend.dart';
import 'package:microscritt/data/character_repository.dart';
import 'package:microscritt/data/database.dart';
import 'package:microscritt/data/message_repository.dart';
import 'package:microscritt/data/session_repository.dart';
import 'package:microscritt/engine/hook_runtime.dart';
import 'package:microscritt/models/app_settings.dart';
import 'package:microscritt/models/backend_config.dart';
import 'package:microscritt/models/character_card.dart';
import 'package:microscritt/models/chat_message.dart';
import 'package:microscritt/models/token_usage.dart';
import 'package:microscritt/state/chat_controller.dart';
import 'package:microscritt/state/providers.dart';
import 'package:microscritt/state/slash_commands.dart';
import '../support/scripted_llm_backend.dart';
import '../support/test_database.dart';

class _NoopRuntime implements HookRuntime {
  @override
  Future<String?> evaluate(String js) async => null;
}

void main() {
  late AppDatabase db;
  late int characterId;
  late int sessionId;

  setUp(() async {
    db = await openTestDb();
    characterId = await CharacterRepository(
      db,
    ).insert(const CharacterCard(name: 'Alice'));
    sessionId = await SessionRepository(db).create(characterId, 's1');
  });

  tearDown(() => db.db.close());

  // 后台总开关关闭:任何多余的 LLM 调用都只能是临时对话自己发出的。
  ProviderContainer makeContainer(LlmBackend backend) => ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(db),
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
      appSettingsProvider.overrideWith(
        (ref) => const AppSettings(backgroundEnabled: false),
      ),
    ],
  );

  Future<void> waitFor(bool Function() condition, {String? message}) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail(message ?? 'condition not met within 10s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> seedMainHistory() async {
    final repo = MessageRepository(db);
    await repo.append(sessionId: sessionId, role: 'user', content: '主写输入');
    await repo.append(sessionId: sessionId, role: 'assistant', content: '主写回复');
  }

  List<LlmEvent> sideStep() => [
    const TextDelta('side reply'),
    const UsageEvent(TokenUsage(inputTokens: 5, outputTokens: 2)),
    const DoneEvent(),
  ];

  test('btw 从主写当前完整上下文起笔,转录不落库、不触发后台', () async {
    await seedMainHistory();
    final backend = ScriptedLlmBackend([sideStep()]);
    final container = makeContainer(backend);
    addTearDown(container.dispose);
    final controller = container.read(chatControllerProvider.notifier);
    await controller.load(
      sessionId: sessionId,
      character: const CharacterCard(name: 'Alice'),
    );

    expect(controller.trySendBtw('插一句'), isTrue);
    await waitFor(
      () => container.read(chatControllerProvider).btwTurns.length == 2,
      message: '临时对话未收敛',
    );

    final state = container.read(chatControllerProvider);
    expect(state.btwOpen, isTrue);
    expect(state.btwStreaming, isFalse);
    expect(state.btwTurns.map((t) => t.role), [
      ChatRole.user,
      ChatRole.assistant,
    ]);
    expect(state.btwTurns.map((t) => t.content), ['插一句', 'side reply']);

    // 请求 = 主写完整上下文(system + 全部历史)+ 本支线用户轮。
    final request = backend.requests.single;
    expect(request.systemPrompt, isNotEmpty);
    final contents = request.messages.map((m) => m.content).toList();
    expect(contents, containsAll(['主写输入', '主写回复']));
    expect(request.messages.last.role, ChatRole.user);
    expect(request.messages.last.content, '插一句');

    // 不落库、不触发后台:只有这一次 LLM 调用,messages 表行数不变。
    expect(backend.calls, 1);
    final rows = await MessageRepository(db).bySession(sessionId);
    expect(rows.map((m) => m.content), ['主写输入', '主写回复']);

    // 用量只进逐请求统计(kind=btw),不动主写锚点。
    final usage = await db.db.query(
      'usage_records',
      where: "session_id = ? AND kind = 'btw'",
      whereArgs: [sessionId],
    );
    expect(usage, hasLength(1));
    expect(state.inputTokens, 0);
    expect(state.lastSentInputTokens, isNull);
  });

  test('btw 不影响正常对话:后续主写请求看不到临时对话转录', () async {
    await seedMainHistory();
    final backend = ScriptedLlmBackend([
      sideStep(),
      [const TextDelta('main reply'), const DoneEvent()],
    ]);
    final container = makeContainer(backend);
    addTearDown(container.dispose);
    final controller = container.read(chatControllerProvider.notifier);
    await controller.load(
      sessionId: sessionId,
      character: const CharacterCard(name: 'Alice'),
    );

    expect(controller.trySendBtw('插一句'), isTrue);
    await waitFor(
      () => container.read(chatControllerProvider).btwTurns.length == 2,
    );
    await controller.send('正式提问');

    final mainRequest = backend.requests[1];
    final contents = mainRequest.messages.map((m) => m.content).toList();
    expect(contents, contains('正式提问'));
    expect(contents, isNot(contains('插一句')));
    expect(contents, isNot(contains('side reply')));
    // 主写历史里也没有临时对话的痕迹。
    final rows = await MessageRepository(db).bySession(sessionId);
    final persisted = rows.map((m) => m.content).toList();
    expect(persisted, isNot(contains('插一句')));
    expect(persisted, isNot(contains('side reply')));
  });

  test('/btw 命令绕过忙碌门控,可与主写流式并行', () async {
    await seedMainHistory();
    final mainGate = Completer<void>();
    final backend = ScriptedLlmBackend(
      [
        [const TextDelta('main reply'), const DoneEvent()],
        sideStep(),
      ],
      gates: {0: mainGate},
    );
    final container = makeContainer(backend);
    addTearDown(container.dispose);
    final controller = container.read(chatControllerProvider.notifier);
    await controller.load(
      sessionId: sessionId,
      character: const CharacterCard(name: 'Alice'),
    );

    // 主写流式卡在 gate 上:此时忙碌门控本会拒绝任何命令。
    unawaited(controller.send('主写在飞'));
    await waitFor(
      () => container.read(chatControllerProvider).streaming,
      message: '主写未进入流式',
    );

    // /btw 仍被受理(绕过门控),且在主写仍在飞时就收敛。
    await controller.runCommand(SlashCommand.btw, args: '插一句');
    await waitFor(
      () => container.read(chatControllerProvider).btwTurns.length == 2,
      message: '临时对话未与主写并行收敛',
    );
    expect(container.read(chatControllerProvider).streaming, isTrue);

    mainGate.complete();
    await waitFor(() => !container.read(chatControllerProvider).streaming);
    expect(backend.calls, 2);
  });

  test('彻底关闭与切会话都会丢弃临时对话转录', () async {
    await seedMainHistory();
    final backend = ScriptedLlmBackend([sideStep()]);
    final container = makeContainer(backend);
    addTearDown(container.dispose);
    final controller = container.read(chatControllerProvider.notifier);
    await controller.load(
      sessionId: sessionId,
      character: const CharacterCard(name: 'Alice'),
    );

    expect(controller.trySendBtw('插一句'), isTrue);
    await waitFor(
      () => container.read(chatControllerProvider).btwTurns.length == 2,
    );
    controller.closeBtw();
    var state = container.read(chatControllerProvider);
    expect(state.btwOpen, isFalse);
    expect(state.btwTurns, isEmpty);

    // 再开一轮,然后切到别的会话:转录不得跨会话泄漏。
    expect(controller.trySendBtw('再来一句'), isTrue);
    await waitFor(
      () => container.read(chatControllerProvider).btwTurns.length == 2,
    );
    final other = await SessionRepository(db).create(characterId, 's2');
    await controller.load(
      sessionId: other,
      character: const CharacterCard(name: 'Alice'),
    );
    state = container.read(chatControllerProvider);
    expect(state.btwOpen, isFalse);
    expect(state.btwTurns, isEmpty);
    expect(state.btwStreaming, isFalse);
  });
}
