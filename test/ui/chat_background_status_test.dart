// 聊天页后台状态与主写控制:后台维护收尾的灵岛闪示、流式中断键与部分回复
// 落库、空记忆初始化提示的出现/初始化/关闭。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:microscritt/models/app_settings.dart';
import 'package:microscritt/models/backend_config.dart';
import 'package:microscritt/backend/llm_backend.dart';
import 'package:microscritt/data/character_repository.dart';
import 'package:microscritt/data/database.dart';
import 'package:microscritt/data/memory_repository.dart';
import 'package:microscritt/data/message_repository.dart';
import 'package:microscritt/data/session_repository.dart';
import 'package:microscritt/models/character_card.dart';
import 'package:microscritt/models/llm_tool.dart';
import 'package:microscritt/state/chat_controller.dart';
import 'package:microscritt/state/providers.dart';
import 'package:microscritt/ui/chat_screen.dart';
import '../support/image_fixture.dart';
import '../support/scripted_llm_backend.dart';
import '../support/test_database.dart';

/// 主写返回 reply.,后台调用返回一段状态 JSON —— 模拟真实双写引擎。
class _DualBackend implements LlmBackend {
  int calls = 0;
  @override
  String get id => 'fake';
  @override
  Stream<LlmEvent> generate(LlmRequest request) {
    calls++;
    if (calls == 1) {
      return Stream.fromIterable([
        const TextDelta('reply.'),
        const DoneEvent(),
      ]);
    }
    return Stream.fromIterable([
      const TextDelta('{"variables":{"mood":"calm"},"memory":null}'),
      const DoneEvent(),
    ]);
  }
}

/// 主写流由测试驱动(TextDelta → 关闭),用于验证中断按钮。
class _ControllableBackend implements LlmBackend {
  final _controller = StreamController<LlmEvent>();
  int calls = 0;
  @override
  String get id => 'fake';
  @override
  Stream<LlmEvent> generate(LlmRequest request) {
    calls++;
    return _controller.stream;
  }

  void emit(LlmEvent e) => _controller.add(e);
  void close() => _controller.close();
  StreamController<LlmEvent> get stream => _controller;
}

/// 记忆初始化专用假后端:调用即返回一段初始记忆 JSON。
class _MemoryInitBackend implements LlmBackend {
  @override
  String get id => 'fake';
  @override
  Stream<LlmEvent> generate(LlmRequest request) async* {
    yield const TextDelta('{"memory":"Alice is a silver-haired catgirl from Eldoria."}');
    yield const DoneEvent();
  }
}

/// 等 load 的异步 I/O 落定(sessionId 非空)再继续,否则关闭 DB 会撞
/// database_closed。
Future<void> _pumpUntilLoaded(WidgetTester tester) async {
  await tester.runAsync(() async {
    for (var i = 0; i < 60; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await tester.pump();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
      );
      if (container.read(chatControllerProvider).sessionId != null) break;
    }
    await tester.pump();
  });
}

void main() {
  int sessionId = 1;
  testWidgets(
    'background-agent status strip appears and reports success after a turn',
    (tester) async {
      late final AppDatabase db;
      late final int charId;
      final backend = _DualBackend();
      await tester.runAsync(() async {
        db = await openTestDb();
        charId = await CharacterRepository(
          db,
        ).insert(const CharacterCard(name: 'Alice'));
        sessionId = await SessionRepository(db).create(charId, 's1');
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            backendConfigProvider.overrideWith(
              (ref) => const BackendConfig(
                provider: BackendProvider.openai,
                baseUrl: 'https://x',
                apiKey: 'k',
                model: 'm',
              ),
            ),
            backendProvider.overrideWith((ref) => backend),
          ],
          child: MaterialApp(
            home: ChatScreen(
              sessionId: sessionId,
              characterId: charId,
              character: const CharacterCard(name: 'Alice'),
            ),
          ),
        ),
      );
      await _pumpUntilLoaded(tester);

      // 尚未发消息:灵岛的后台状态粒不显示(处于 idle)。
      expect(find.textContaining('后台引擎'), findsNothing);

      // 发一条消息 → 主回复 + 后台维护都跑完(点击发送按钮触发;输入框为
      // TextInputAction.newline,Enter 不发送)。
      final field = find.byType(TextField);
      await tester.enterText(field, 'hi');
      await tester.pump(); // 发送键随输入启用
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();
      await tester.runAsync(() async {
        for (var i = 0; i < 60; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
          final container = ProviderScope.containerOf(
            tester.element(find.byType(ChatScreen)),
          );
          if (container.read(chatControllerProvider).backgroundStatus.name ==
              'succeeded') {
            break;
          }
        }
      });
      await tester.pumpAndSettle();

      // 状态闪示可见且带维护摘要(技能已迁出后台维护,不再出现在摘要里;
      // 后台返回的 variables 更新仍在)。灵动岛只报变量改动数量,
      // 具体键值明细留给状态面板。
      expect(find.textContaining('后台引擎', findRichText: true), findsOneWidget);
      expect(find.text('新增 1'), findsOneWidget);
      expect(find.textContaining('mood=calm', findRichText: true), findsNothing);

      await tester.runAsync(() => db.db.close());
    },
  );

  testWidgets(
    'interrupt button appears while streaming and stops the main write',
    (tester) async {
      late final AppDatabase db;
      late final int charId;
      final backend = _ControllableBackend();
      await tester.runAsync(() async {
        db = await openTestDb();
        charId = await CharacterRepository(
          db,
        ).insert(const CharacterCard(name: 'Alice'));
        sessionId = await SessionRepository(db).create(charId, 's1');
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            backendConfigProvider.overrideWith(
              (ref) => const BackendConfig(
                provider: BackendProvider.openai,
                baseUrl: 'https://x',
                apiKey: 'k',
                model: 'm',
              ),
            ),
            backendProvider.overrideWith((ref) => backend),
          ],
          child: MaterialApp(
            home: ChatScreen(
              sessionId: sessionId,
              characterId: charId,
              character: const CharacterCard(name: 'Alice'),
            ),
          ),
        ),
      );
      await _pumpUntilLoaded(tester);

      // 输入并发送;发送键在流式中变成中断键。
      await tester.enterText(find.byType(TextField), 'hi');
      await tester.pump(); // 发送键随输入启用
      await tester.tap(find.byTooltip('发送'));
      await tester.runAsync(() async {
        backend.emit(const TextDelta('partial-'));
        // 等草稿真正进入气泡且中断键就绪,再点停止 —— 否则可能停在
        // "已开始流式但 delta 尚未消费"的窗口,截断时草稿为空。
        for (var i = 0; i < 80; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
          if (find.byIcon(Icons.stop_rounded).evaluate().isNotEmpty &&
              find
                  .textContaining('partial-', findRichText: true)
                  .evaluate()
                  .isNotEmpty) {
            break;
          }
        }
      });
      // 流式中发送键变为中断键。
      expect(find.byIcon(Icons.stop_rounded), findsOneWidget);
      expect(
        find.textContaining('partial-', findRichText: true),
        findsOneWidget,
      );

      // 点中断:主写被截断,已生成的部分文本落库保留。
      await tester.tap(find.byIcon(Icons.stop_rounded));
      await tester.runAsync(() async {
        backend.close(); // 让流结束,回合收敛。
        for (var i = 0; i < 80; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
          final rows = await MessageRepository(db).bySession(sessionId);
          if (rows.length >= 2) break;
        }
      });
      await tester.pumpAndSettle();

      // 用户消息与部分回复都在(不想保留可自行删除)。
      await tester.runAsync(() async {
        final messages = await MessageRepository(db).bySession(sessionId);
        expect(messages.map((m) => m.role).toList(), ['user', 'assistant']);
        expect(messages.last.content, 'partial-');
        await db.db.close();
      });
    },
  );

  testWidgets(
    'memory-init strip appears for an empty-memory session, initializes memory on tap, then disappears',
    (tester) async {
      late final AppDatabase db;
      late final int charId;
      final backend = _MemoryInitBackend();
      await tester.runAsync(() async {
        db = await openTestDb();
        charId = await CharacterRepository(
          db,
        ).insert(const CharacterCard(name: 'Alice'));
        sessionId = await SessionRepository(db).create(charId, 's1');
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            backendConfigProvider.overrideWith(
              (ref) => const BackendConfig(
                provider: BackendProvider.openai,
                baseUrl: 'https://x',
                apiKey: 'k',
                model: 'm',
              ),
            ),
            backendProvider.overrideWith((ref) => backend),
          ],
          child: MaterialApp(
            home: ChatScreen(
              sessionId: sessionId,
              characterId: charId,
              character: const CharacterCard(name: 'Alice', description: 'a silver-haired catgirl'),
            ),
          ),
        ),
      );
      await _pumpUntilLoaded(tester);

      // 记忆为空 + 后台 memory 功能开启:初始化提示条出现。
      expect(find.textContaining('新会话记忆为空'), findsOneWidget);
      expect(find.text('初始化记忆'), findsOneWidget);

      // 触发初始化。初始化链路含真实数据库 I/O 与 LLM 流,必须整体在
      // runAsync(真实异步区)里驱动 —— 由控制器直接发起(tap 的 onPressed 只是
      // 转发到同一个入口,控制器级行为已由 chat_controller_test 覆盖)。
      await tester.runAsync(() async {
        final container = ProviderScope.containerOf(
          tester.element(find.byType(ChatScreen)),
        );
        final controller = container.read(chatControllerProvider.notifier);
        await controller.initializeMemory();
        final task = controller.backgroundTask;
        if (task != null) await task;
      });
      await tester.pump();
      // 压过 action → 闪示的模式切换退场动画:旧提示胶囊在淡出期内仍挂在树上,
      // 单帧后 find 仍能找到「新会话记忆为空」。
      await tester.pumpAndSettle();

      // 落库了一条初始记忆;提示条消失(记忆非空);状态闪示展示初始化摘要。
      await tester.runAsync(() async {
        final container = ProviderScope.containerOf(
          tester.element(find.byType(ChatScreen)),
        );
        final memories = await container.read(memoriesProvider(sessionId).future);
        expect(memories.single.content, 'Alice is a silver-haired catgirl from Eldoria.');
      });
      expect(find.textContaining('新会话记忆为空'), findsNothing);
      expect(find.textContaining('记忆已初始化', findRichText: true), findsOneWidget);

      await tester.runAsync(() => db.db.close());
    },
  );

  testWidgets(
    'memory-init strip can be dismissed without initializing',
    (tester) async {
      late final AppDatabase db;
      late final int charId;
      await tester.runAsync(() async {
        db = await openTestDb();
        charId = await CharacterRepository(
          db,
        ).insert(const CharacterCard(name: 'Alice'));
        sessionId = await SessionRepository(db).create(charId, 's1');
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            backendConfigProvider.overrideWith(
              (ref) => const BackendConfig(
                provider: BackendProvider.openai,
                baseUrl: 'https://x',
                apiKey: 'k',
                model: 'm',
              ),
            ),
            backendProvider.overrideWith((ref) => _MemoryInitBackend()),
          ],
          child: MaterialApp(
            home: ChatScreen(
              sessionId: sessionId,
              characterId: charId,
              character: const CharacterCard(name: 'Alice'),
            ),
          ),
        ),
      );
      await _pumpUntilLoaded(tester);
      // 灵岛入场形变(AnimatedSize + AnimatedSwitcher)走完再点关闭键:
      // 全量套件并发时入场动画可能尚未落定,tap 会落在动画中的透明区域。
      await tester.pump(const Duration(milliseconds: 300));

      // 点关闭按钮:提示条消失,且不触发任何 LLM 调用(记忆仍为空)。
      expect(find.text('初始化记忆'), findsOneWidget);
      await tester.tap(find.byTooltip('关闭初始化提示'));
      await tester.pump();
      expect(find.textContaining('新会话记忆为空'), findsNothing);

      await tester.runAsync(() async {
        expect(await MemoryRepository(db).bySession(sessionId), isEmpty);
        await db.db.close();
      });
    },
  );

  testWidgets(
    'dismissed memory-init prompt stays hidden when re-entering the session',
    (tester) async {
      late final AppDatabase db;
      late final int charId;
      late final int sessionId;
      await tester.runAsync(() async {
        db = await openTestDb();
        charId = await CharacterRepository(
          db,
        ).insert(const CharacterCard(name: 'Alice'));
        sessionId = await SessionRepository(db).create(charId, 's1');
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            backendConfigProvider.overrideWith(
              (ref) => const BackendConfig(
                provider: BackendProvider.openai,
                baseUrl: 'https://x',
                apiKey: 'k',
                model: 'm',
              ),
            ),
            backendProvider.overrideWith((ref) => _MemoryInitBackend()),
          ],
          child: MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => ChatScreen(
                          sessionId: sessionId,
                          characterId: charId,
                          character: const CharacterCard(name: 'Alice'),
                        ),
                      ),
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _pumpUntilLoaded(tester);
      // 等灵岛入场形变落定,再点关闭键(并发跑全量时入场动画可能未收敛)。
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('初始化记忆'), findsOneWidget);

      // 关闭提示后返回,再进入同一会话:同一运行期内不再弹出。
      await tester.tap(find.byTooltip('关闭初始化提示'));
      await tester.pump();
      expect(find.textContaining('新会话记忆为空'), findsNothing);

      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _pumpUntilLoaded(tester);
      await tester.pumpAndSettle();
      expect(find.textContaining('新会话记忆为空'), findsNothing);
      expect(find.text('初始化记忆'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => db.db.close());
    },
  );

  testWidgets('agentic suggestions auto-open the sheet and ignore drops the batch', (
    tester,
  ) async {
    late final AppDatabase db;
    late final int charId;
    await tester.runAsync(() async {
      db = await openTestDb();
      charId = await CharacterRepository(
        db,
      ).insert(const CharacterCard(name: 'Alice'));
      sessionId = await SessionRepository(db).create(charId, 's1');
    });

    List<LlmEvent> step(String name, Map<String, Object?> args) => [
      ToolCallsEvent([
        ToolCall(id: name, name: name, arguments: jsonEncode(args)),
      ]),
      const DoneEvent(),
    ];
    final backend = ScriptedLlmBackend([
      [const TextDelta('reply.'), const DoneEvent()],
      step('setNextSuggestions', {
        'suggestions': ['我环顾四周。', '我后退半步。'],
      }),
      step('finish', const {}),
    ]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          backendConfigProvider.overrideWith(
            (ref) => const BackendConfig(
              provider: BackendProvider.openai,
              baseUrl: 'https://x',
              apiKey: 'k',
              model: 'm',
            ),
          ),
          backendProvider.overrideWith((ref) => backend),
          appSettingsProvider.overrideWith(
            (ref) => const AppSettings(
              backgroundMode: BackgroundMode.agentic,
              backgroundNextSuggestions: true,
            ),
          ),
        ],
        child: MaterialApp(
          home: ChatScreen(
            sessionId: sessionId,
            characterId: charId,
            character: const CharacterCard(name: 'Alice'),
          ),
        ),
      ),
    );
    await _pumpUntilLoaded(tester);

    await tester.enterText(find.byType(TextField), 'hi');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();

    // 后台收尾后自动弹底单;轮询等它出现(后台轮是 unawaited)。
    await tester.runAsync(() async {
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        if (find.text('下一步建议').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
    });
    expect(find.text('下一步建议'), findsOneWidget);
    expect(find.text('我环顾四周。'), findsOneWidget);
    expect(find.text('我后退半步。'), findsOneWidget);

    await tester.tap(find.text('忽略本批建议'));
    await tester.pumpAndSettle();
    expect(find.text('下一步建议'), findsNothing);
    expect(find.text('我环顾四周。'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => db.db.close());
  });

  testWidgets('minimizing suggestions keeps the batch and can expand again', (
    tester,
  ) async {
    late final AppDatabase db;
    late final int charId;
    await tester.runAsync(() async {
      db = await openTestDb();
      charId = await CharacterRepository(
        db,
      ).insert(const CharacterCard(name: 'Alice'));
      sessionId = await SessionRepository(db).create(charId, 's1');
    });

    List<LlmEvent> step(String name, Map<String, Object?> args) => [
      ToolCallsEvent([
        ToolCall(id: name, name: name, arguments: jsonEncode(args)),
      ]),
      const DoneEvent(),
    ];
    final backend = ScriptedLlmBackend([
      [const TextDelta('reply.'), const DoneEvent()],
      step('setNextSuggestions', {
        'suggestions': ['我环顾四周。', '我后退半步。'],
      }),
      step('finish', const {}),
    ]);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          backendConfigProvider.overrideWith(
            (ref) => const BackendConfig(
              provider: BackendProvider.openai,
              baseUrl: 'https://x',
              apiKey: 'k',
              model: 'm',
            ),
          ),
          backendProvider.overrideWith((ref) => backend),
          appSettingsProvider.overrideWith(
            (ref) => const AppSettings(
              backgroundMode: BackgroundMode.agentic,
              backgroundNextSuggestions: true,
            ),
          ),
        ],
        child: MaterialApp(
          home: ChatScreen(
            sessionId: sessionId,
            characterId: charId,
            character: const CharacterCard(name: 'Alice'),
          ),
        ),
      ),
    );
    await _pumpUntilLoaded(tester);

    await tester.enterText(find.byType(TextField), 'hi');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();

    await tester.runAsync(() async {
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        if (find.text('下一步建议').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
    });
    expect(find.text('下一步建议'), findsOneWidget);

    // 最小化只收起底单:批次留在输入卡上方的短条里,不算丢弃。
    final areaBefore = tester.getRect(
      find.byKey(const ValueKey('messages-area')),
    );
    await tester.tap(find.text('最小化'));
    await tester.pumpAndSettle();
    expect(find.text('下一步建议'), findsNothing);
    expect(find.text('我环顾四周。'), findsNothing);
    expect(find.text('下一步建议 · 2 条'), findsOneWidget);

    // 短条必须落在输入卡横向范围内,且明显比输入卡窄(不是整行横幅)。
    final bar = tester.getRect(find.text('下一步建议 · 2 条'));
    final card = tester.getRect(find.byKey(const ValueKey('composer_card')));
    expect(bar.left, greaterThanOrEqualTo(card.left));
    expect(bar.right, lessThanOrEqualTo(card.right));
    expect(bar.width, lessThan(card.width * 0.6));
    // 悬浮而非占位:短条在输入卡上方,且消息区高度不因最小化而变化
    // (不顶着气泡把列表顶上去)。
    expect(bar.bottom, lessThanOrEqualTo(card.top));
    expect(
      tester.getRect(find.byKey(const ValueKey('messages-area'))).height,
      areaBefore.height,
    );

    // 点入口条重新展开同一批。
    await tester.tap(find.text('下一步建议 · 2 条'));
    await tester.pumpAndSettle();
    expect(find.text('下一步建议'), findsOneWidget);
    expect(find.text('我环顾四周。'), findsOneWidget);
    expect(find.text('我后退半步。'), findsOneWidget);

    // 下滑收起同样按最小化处理(不丢批),防手滑把整批关掉。
    await tester.drag(find.text('下一步建议'), const Offset(0, 500));
    await tester.pumpAndSettle();
    expect(find.text('下一步建议'), findsNothing);
    expect(find.text('下一步建议 · 2 条'), findsOneWidget);

    // 再展开一次:标题行的「忽略」才彻底关闭,底单与入口条一起消失。
    await tester.tap(find.text('下一步建议 · 2 条'));
    await tester.pumpAndSettle();
    expect(find.text('下一步建议'), findsOneWidget);
    await tester.tap(find.text('忽略'));
    await tester.pumpAndSettle();
    expect(find.text('下一步建议'), findsNothing);
    expect(find.text('下一步建议 · 2 条'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => db.db.close());
  });

  testWidgets(
    'deleting the latest image after minimizing keeps the suggestion strip',
    (tester) async {
      // 回归:最小化后删掉最近的图片消息,`_invalidateBackground` 曾连建议批
      // 一起清空,输入卡上方的短条随之消失。历史改写不应吞掉纯内存的建议批。
      late final AppDatabase db;
      late final int charId;
      late final int imageId;
      await tester.runAsync(() async {
        db = await openTestDb();
        charId = await CharacterRepository(
          db,
        ).insert(const CharacterCard(name: 'Alice'));
        sessionId = await SessionRepository(db).create(charId, 's1');
        // 纯图无正文行:删图即整行移除,走 _invalidateBackground 分支。
        final hash = await putTestImage(db);
        final row = await MessageRepository(db).append(
          sessionId: sessionId,
          role: 'assistant',
          content: '',
          imageHash: hash,
        );
        imageId = row.id!;
      });

      List<LlmEvent> step(String name, Map<String, Object?> args) => [
        ToolCallsEvent([
          ToolCall(id: name, name: name, arguments: jsonEncode(args)),
        ]),
        const DoneEvent(),
      ];
      final backend = ScriptedLlmBackend([
        [const TextDelta('reply.'), const DoneEvent()],
        step('setNextSuggestions', {
          'suggestions': ['我环顾四周。', '我后退半步。'],
        }),
        step('finish', const {}),
      ]);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            backendConfigProvider.overrideWith(
              (ref) => const BackendConfig(
                provider: BackendProvider.openai,
                baseUrl: 'https://x',
                apiKey: 'k',
                model: 'm',
              ),
            ),
            backendProvider.overrideWith((ref) => backend),
            appSettingsProvider.overrideWith(
              (ref) => const AppSettings(
                backgroundMode: BackgroundMode.agentic,
                backgroundNextSuggestions: true,
              ),
            ),
          ],
          child: MaterialApp(
            home: ChatScreen(
              sessionId: sessionId,
              characterId: charId,
              character: const CharacterCard(name: 'Alice'),
            ),
          ),
        ),
      );
      await _pumpUntilLoaded(tester);

      await tester.enterText(find.byType(TextField), 'hi');
      await tester.pump();
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();

      await tester.runAsync(() async {
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
          if (find.text('下一步建议').evaluate().isNotEmpty) break;
        }
      });
      // 底单入场动画按有限帧推进(不用 pumpAndSettle:并行负载下可能等不到
      // 静止;图片占位转圈也会让它永不收敛)。
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('下一步建议'), findsOneWidget);
      await tester.tap(find.text('最小化'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('下一步建议 · 2 条'), findsOneWidget);

      // 最小化态下删掉最近的图片消息(与全屏查看器「删除图片」同一条链路)。
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
      );
      await tester.runAsync(
        () => container
            .read(chatControllerProvider.notifier)
            .deleteMessageImage(imageId),
      );
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        container.read(chatControllerProvider).nextSuggestions,
        hasLength(2),
        reason: '删图不应吞掉建议批',
      );
      expect(find.text('下一步建议 · 2 条'), findsOneWidget);

      // 入口条仍可展开同一批。
      await tester.tap(find.text('下一步建议 · 2 条'));
      await tester.pumpAndSettle();
      expect(find.text('我环顾四周。'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => db.db.close());
    },
  );

  testWidgets(
    'suggestions produced while another route covers the chat page show on return',
    (tester) async {
      late final AppDatabase db;
      late final int charId;
      await tester.runAsync(() async {
        db = await openTestDb();
        charId = await CharacterRepository(
          db,
        ).insert(const CharacterCard(name: 'Alice'));
        sessionId = await SessionRepository(db).create(charId, 's1');
      });

      List<LlmEvent> step(String name, Map<String, Object?> args) => [
        ToolCallsEvent([
          ToolCall(id: name, name: name, arguments: jsonEncode(args)),
        ]),
        const DoneEvent(),
      ];
      // 后台两步都卡在 gate 上:先盖住聊天页,再放行让建议在盖住期间产出。
      final gate1 = Completer<void>();
      final gate2 = Completer<void>();
      final backend = ScriptedLlmBackend(
        [
          [const TextDelta('reply.'), const DoneEvent()],
          step('setNextSuggestions', {
            'suggestions': ['我环顾四周。'],
          }),
          step('finish', const {}),
        ],
        gates: {1: gate1, 2: gate2},
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            backendConfigProvider.overrideWith(
              (ref) => const BackendConfig(
                provider: BackendProvider.openai,
                baseUrl: 'https://x',
                apiKey: 'k',
                model: 'm',
              ),
            ),
            backendProvider.overrideWith((ref) => backend),
            appSettingsProvider.overrideWith(
              (ref) => const AppSettings(
                backgroundMode: BackgroundMode.agentic,
                backgroundNextSuggestions: true,
              ),
            ),
          ],
          child: MaterialApp(
            home: ChatScreen(
              sessionId: sessionId,
              characterId: charId,
              character: const CharacterCard(name: 'Alice'),
            ),
          ),
        ),
      );
      await _pumpUntilLoaded(tester);

      await tester.enterText(find.byType(TextField), 'hi');
      await tester.pump();
      await tester.tap(find.byTooltip('发送'));
      await tester.pump();

      // 等后台轮起步(卡在 gate 上)再盖住页面,避免竞态。
      await tester.runAsync(() async {
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
          if (backend.calls >= 2) break;
        }
      });
      final chatContext = tester.element(find.byType(ChatScreen));
      final container = ProviderScope.containerOf(chatContext);
      unawaited(
        Navigator.of(chatContext).push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Center(child: Text('cover'))),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.runAsync(() async {
        gate1.complete();
        gate2.complete();
        for (var i = 0; i < 100; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
          if (container.read(chatControllerProvider).nextSuggestions.isNotEmpty) {
            break;
          }
        }
        await tester.pump();
      });
      // 盖住期间不弹,但批次必须留着(以前这里直接丢弃)。
      expect(
        container.read(chatControllerProvider).nextSuggestions,
        isNotEmpty,
      );
      expect(find.text('下一步建议'), findsNothing);

      Navigator.of(chatContext).pop();
      await tester.pumpAndSettle();
      expect(find.text('下一步建议'), findsOneWidget);
      expect(find.text('我环顾四周。'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => db.db.close());
    },
  );

  testWidgets('re-entering the session never presents the stale batch', (
    tester,
  ) async {
    late final AppDatabase db;
    late final int charId;
    await tester.runAsync(() async {
      db = await openTestDb();
      charId = await CharacterRepository(
        db,
      ).insert(const CharacterCard(name: 'Alice'));
      sessionId = await SessionRepository(db).create(charId, 's1');
    });

    List<LlmEvent> step(String name, Map<String, Object?> args) => [
      ToolCallsEvent([
        ToolCall(id: name, name: name, arguments: jsonEncode(args)),
      ]),
      const DoneEvent(),
    ];
    final backend = ScriptedLlmBackend([
      [const TextDelta('reply.'), const DoneEvent()],
      step('setNextSuggestions', {
        'suggestions': ['我环顾四周。', '我后退半步。'],
      }),
      step('finish', const {}),
    ]);

    final navKey = GlobalKey<NavigatorState>();
    Widget chat() => ChatScreen(
      sessionId: sessionId,
      characterId: charId,
      character: const CharacterCard(name: 'Alice'),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          backendConfigProvider.overrideWith(
            (ref) => const BackendConfig(
              provider: BackendProvider.openai,
              baseUrl: 'https://x',
              apiKey: 'k',
              model: 'm',
            ),
          ),
          backendProvider.overrideWith((ref) => backend),
          appSettingsProvider.overrideWith(
            (ref) => const AppSettings(
              backgroundMode: BackgroundMode.agentic,
              backgroundNextSuggestions: true,
            ),
          ),
        ],
        child: MaterialApp(
          navigatorKey: navKey,
          home: const Scaffold(body: SizedBox.shrink()),
        ),
      ),
    );
    navKey.currentState!.push(MaterialPageRoute<void>(builder: (_) => chat()));
    await tester.pump();
    await _pumpUntilLoaded(tester);

    await tester.enterText(find.byType(TextField), 'hi');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();

    await tester.runAsync(() async {
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
        if (find.text('下一步建议').evaluate().isNotEmpty) break;
      }
      await tester.pumpAndSettle();
    });
    expect(find.text('下一步建议'), findsOneWidget);

    // 最小化后批次仍留在控制器里(纯内存态),随后退出并重进同一会话。
    await tester.tap(find.text('最小化'));
    await tester.pumpAndSettle();
    expect(find.text('下一步建议 · 2 条'), findsOneWidget);

    navKey.currentState!.pop();
    await tester.pumpAndSettle();

    navKey.currentState!.push(MaterialPageRoute<void>(builder: (_) => chat()));
    // 重进首帧控制器里仍是上一轮的残留批次(load 尚未落定):底单绝不能弹,
    // 否则「最小化」会因为批次已被 load 清空而凭空消失,点条目更会发出过期建议。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('下一步建议'), findsNothing);
    await _pumpUntilLoaded(tester);
    await tester.pumpAndSettle();

    expect(find.text('下一步建议'), findsNothing);
    expect(find.text('下一步建议 · 2 条'), findsNothing);
    expect(find.text('我环顾四周。'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() => db.db.close());
  });
}
