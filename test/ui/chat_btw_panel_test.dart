// `/btw` 临时对话的 UI 契约:非模态面板(主输入区照常可用)、面板内发送
// 只进内存转录不落库、主写流式期间 `/btw` 仍走发送而不是中断键。
import 'dart:async';
import 'package:flutter/material.dart';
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
import 'package:microscritt/models/token_usage.dart';
import 'package:microscritt/state/chat_controller.dart';
import 'package:microscritt/state/providers.dart';
import 'package:microscritt/ui/chat_screen.dart';
import 'package:microscritt/ui/widgets/btw_panel.dart';
import 'package:microscritt/ui/widgets/chat_composer.dart';
import '../support/scripted_llm_backend.dart';
import '../support/test_database.dart';

class _NoopRuntime implements HookRuntime {
  @override
  Future<String?> evaluate(String js) async => null;
}

void main() {
  List<LlmEvent> sideStep() => [
    const TextDelta('side reply'),
    const UsageEvent(TokenUsage(inputTokens: 5, outputTokens: 2)),
    const DoneEvent(),
  ];

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() async {
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        final container = ProviderScope.containerOf(
          tester.element(find.byType(ChatScreen)),
        );
        if (container.read(chatControllerProvider).sessionId != null) break;
      }
    });
    await tester.pumpAndSettle();
  }

  Finder mainInput() => find.descendant(
    of: find.byType(ChatComposer),
    matching: find.byType(TextField),
  );

  testWidgets('/btw 面板非模态:面板内对话只进内存转录,不落库', (tester) async {
    late final AppDatabase db;
    late final int charId;
    late final int sid;
    await tester.runAsync(() async {
      db = await openTestDb();
      charId = await CharacterRepository(
        db,
      ).insert(const CharacterCard(name: 'Alice'));
      sid = await SessionRepository(db).create(charId, 's');
    });
    // 第一轮临时对话卡在 gate 上:借机断言「生成中」动画与面板宽度。
    final gate = Completer<void>();
    final backend = ScriptedLlmBackend([sideStep()], gates: {0: gate});
    await tester.pumpWidget(
      ProviderScope(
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
        child: MaterialApp(
          home: ChatScreen(
            sessionId: sid,
            characterId: charId,
            character: const CharacterCard(name: 'Alice'),
          ),
        ),
      ),
    );
    await settle(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChatScreen)),
    );

    await tester.enterText(mainInput(), '/btw');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(find.byType(BtwPanel), findsOneWidget);
    // 非模态:主输入区仍在,面板不挡住它。
    expect(mainInput(), findsOneWidget);
    // 面板与输入卡同宽同缘(composer_card 位于输入卡 1px 描边内侧,故容差 1.5)。
    final panel = tester.getRect(find.byKey(const ValueKey('btw-card')));
    final card = tester.getRect(find.byKey(const ValueKey('composer_card')));
    expect(panel.left, moreOrLessEquals(card.left, epsilon: 1.5));
    expect(panel.right, moreOrLessEquals(card.right, epsilon: 1.5));
    expect(panel.width, moreOrLessEquals(card.width, epsilon: 3));

    await tester.enterText(find.byKey(const ValueKey('btw-input')), '插一句');
    await tester.pump();
    await tester.tap(
      find.descendant(
        of: find.byType(BtwPanel),
        matching: find.byTooltip('发送'),
      ),
    );
    await tester.runAsync(() async {
      for (var i = 0; i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        if (container.read(chatControllerProvider).btwStreaming) break;
      }
    });
    // 生成中必须有可见动画(未吐字时是跳动圆点);不能 pumpAndSettle
    // —— 循环动画会让它超时。
    expect(find.byKey(const ValueKey('btw-generating')), findsOneWidget);
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 120));
    }

    gate.complete();
    await tester.runAsync(() async {
      for (var i = 0; i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        if (container.read(chatControllerProvider).btwTurns.length == 2) {
          break;
        }
      }
    });
    expect(
      container.read(chatControllerProvider).btwTurns.map((t) => t.content),
      ['插一句', 'side reply'],
    );
    // 收敛后动画消失。
    expect(find.byKey(const ValueKey('btw-generating')), findsNothing);
    final rows = await tester.runAsync(
      () => MessageRepository(db).bySession(sid),
    );
    expect(rows, isEmpty);

    // 关闭即彻底丢弃:面板与转录一起消失。
    await tester.tap(find.byTooltip('关闭并丢弃'));
    await tester.pumpAndSettle();
    expect(find.byType(BtwPanel), findsNothing);
    expect(container.read(chatControllerProvider).btwTurns, isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => db.db.close());
  });

  testWidgets('主写流式期间 /btw 仍走发送键而不是中断键', (tester) async {
    late final AppDatabase db;
    late final int charId;
    late final int sid;
    await tester.runAsync(() async {
      db = await openTestDb();
      charId = await CharacterRepository(
        db,
      ).insert(const CharacterCard(name: 'Alice'));
      sid = await SessionRepository(db).create(charId, 's');
    });
    final gate = Completer<void>();
    final backend = ScriptedLlmBackend(
      [
        [const TextDelta('main reply'), const DoneEvent()],
        sideStep(),
      ],
      gates: {0: gate},
    );
    await tester.pumpWidget(
      ProviderScope(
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
        child: MaterialApp(
          home: ChatScreen(
            sessionId: sid,
            characterId: charId,
            character: const CharacterCard(name: 'Alice'),
          ),
        ),
      ),
    );
    await settle(tester);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChatScreen)),
    );
    final controller = container.read(chatControllerProvider.notifier);

    // 主写卡在 gate 上:输入区进入忙碌态(发送键换成中断键)。
    await tester.runAsync(() async {
      controller.trySend('主写在飞');
      for (var i = 0; i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        if (container.read(chatControllerProvider).streaming) break;
      }
    });
    expect(container.read(chatControllerProvider).streaming, isTrue);
    await tester.pump();
    expect(find.byTooltip('中断生成'), findsOneWidget);

    // 输入 /btw 后发送键必须切回「发送」:否则流式期间根本没法发起临时对话。
    await tester.enterText(mainInput(), '/btw 插一句');
    await tester.pump();
    expect(find.byTooltip('中断生成'), findsNothing);
    await tester.tap(find.byTooltip('发送'));
    await tester.runAsync(() async {
      for (var i = 0; i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        if (container.read(chatControllerProvider).btwTurns.length == 2) {
          break;
        }
      }
    });
    // 临时对话与主写并行:主写仍在飞,支线已收敛。
    expect(container.read(chatControllerProvider).streaming, isTrue);
    expect(
      container.read(chatControllerProvider).btwTurns.map((t) => t.content),
      ['插一句', 'side reply'],
    );

    gate.complete();
    await tester.runAsync(() async {
      for (var i = 0; i < 200; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        if (!container.read(chatControllerProvider).streaming) break;
      }
    });

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => db.db.close());
  });
}
