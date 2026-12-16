// 编排器 maintainVariables 测试(真实 sqflite FFI):端到端原子提交(cursorSeq 恒
// null、无生图)、宽历史窗 30、revision 冲突、严格提案、空板/空对话良性跳过
// (零 LLM 调用)、权限终裁、预取消。变量主动维护是独立入口,不经 runAfterTurn 的
// mode 分流,提交仍走 VariableRepository.compareAndApply。
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:microscritt/backend/image_backend.dart';
import 'package:microscritt/backend/llm_backend.dart';
import 'package:microscritt/data/character_repository.dart';
import 'package:microscritt/data/database.dart';
import 'package:microscritt/data/image_guide_repository.dart';
import 'package:microscritt/data/memory_repository.dart';
import 'package:microscritt/data/message_repository.dart';
import 'package:microscritt/data/session_repository.dart';
import 'package:microscritt/data/variable_repository.dart';
import 'package:microscritt/engine/background_engine.dart';
import 'package:microscritt/engine/orchestrator.dart';
import 'package:microscritt/models/character_card.dart';
import 'package:microscritt/models/image_result.dart';
import 'package:microscritt/models/token_usage.dart';
import 'package:microscritt/models/variable.dart';
import '../support/scripted_llm_backend.dart';
import '../support/test_database.dart';

class _RecordingImageBackend extends FakeImageBackend {
  final prompts = <String>[];
  _RecordingImageBackend() : super('aGVsbG8=');
  @override
  Future<ImageResult> generateImage(String prompt) {
    prompts.add(prompt);
    return super.generateImage(prompt);
  }
}

void main() {
  const usage = TokenUsage(inputTokens: 11, outputTokens: 4);

  List<LlmEvent> json(String text, {TokenUsage? u}) => [
    TextDelta(text),
    if (u != null) UsageEvent(u),
    const DoneEvent(),
  ];

  Future<
    ({
      AppDatabase db,
      int sessionId,
      VariableRepository vars,
      MessageRepository msgs,
    })
  >
  seed({int turns = 3}) async {
    final db = await openTestDb();
    final charId = await CharacterRepository(
      db,
    ).insert(const CharacterCard(name: 'A'));
    final sessionId = await SessionRepository(db).create(charId, 's');
    final msgs = MessageRepository(db);
    for (var i = 0; i < turns; i++) {
      await msgs.append(
        sessionId: sessionId,
        role: i.isEven ? 'user' : 'assistant',
        content: 'turn $i',
      );
    }
    return (
      db: db,
      sessionId: sessionId,
      vars: VariableRepository(db),
      msgs: msgs,
    );
  }

  Orchestrator orchOf(
    ScriptedLlmBackend backend,
    ({
      AppDatabase db,
      int sessionId,
      VariableRepository vars,
      MessageRepository msgs,
    })
    s, {
    ImageBackend? imageBackend,
  }) => Orchestrator(
    BackgroundEngine(backend),
    s.vars,
    MemoryRepository(s.db),
    s.msgs,
    ImageGuideRepository(s.db),
    imageBackend: imageBackend,
  );

  test('端到端:整理结果原子提交,cursorSeq 恒 null,不生图', () async {
    final s = await seed();
    await s.vars.upsert(s.sessionId, 'hp', '10', access: VariableAccess.full);
    final backend = ScriptedLlmBackend([
      json('{"variables":{"hp":"12"},"removeVariables":[]}', u: usage),
    ]);
    final turn = await orchOf(
      backend,
      s,
    ).maintainVariables(sessionId: s.sessionId, model: 'm');
    expect(turn.skipped, isFalse);
    expect(turn.result, isNotNull);
    expect(await s.vars.bySession(s.sessionId), {'hp': '12'});
    // 主动维护永不推进 delta 游标、不标生图、不给 rerun 窗口。
    expect(turn.cursorSeq, isNull);
    expect(turn.hasMoreVariables, isFalse);
    expect(turn.processedAfterSeq, isNull);
    expect(turn.processedThroughSeq, isNull);
    expect(turn.imageHandled, isFalse);
    expect(turn.imageTask, isNull);
    expect(turn.result!.usage.inputTokens, 11);
    expect(turn.result!.usage.outputTokens, 4);
    expect(backend.calls, 1);
    await s.db.db.close();
  });

  test('宽历史窗保留最新 30 条', () async {
    final s = await seed(turns: 40);
    await s.vars.upsert(s.sessionId, 'hp', '10', access: VariableAccess.full);
    final backend = ScriptedLlmBackend([json('{"variables":{}}')]);
    await orchOf(
      backend,
      s,
    ).maintainVariables(sessionId: s.sessionId, model: 'm');
    final prompt = backend.requests.first.systemPrompt;
    expect(prompt, contains('<audit_history>'));
    expect(prompt, contains('turn 39')); // 最新在窗内
    expect(prompt, contains('turn 10')); // 第 30 条边界
    expect(prompt, isNot(contains('turn 9'))); // 更旧的被裁掉
    await s.db.db.close();
  });

  test('权限由仓库事务终裁:readonly 键的更新被丢弃,protected 键不可删', () async {
    final s = await seed();
    await s.vars.upsert(
      s.sessionId,
      'ro',
      '1',
      access: VariableAccess.readonly,
    );
    await s.vars.upsert(
      s.sessionId,
      'prot',
      '2',
      access: VariableAccess.protected,
    );
    final backend = ScriptedLlmBackend([
      json('{"variables":{"ro":"9"},"removeVariables":["prot"]}'),
    ]);
    final turn = await orchOf(
      backend,
      s,
    ).maintainVariables(sessionId: s.sessionId, model: 'm');
    expect(turn.result, isNotNull);
    // 摘要与落库一致:被拒的更新/删除不得冒充「已应用」。
    expect(turn.result!.variableUpdates, isEmpty);
    expect(turn.result!.variableRemovals, isEmpty);
    expect(await s.vars.bySession(s.sessionId), {'ro': '1', 'prot': '2'});
    await s.db.db.close();
  });

  test('维护期间人工改板 → revision 冲突,零写入', () async {
    final s = await seed();
    await s.vars.upsert(s.sessionId, 'hp', '10', access: VariableAccess.full);
    final started = Completer<void>();
    final gate = Completer<void>();
    final backend = ScriptedLlmBackend(
      [json('{"variables":{"hp":"12"}}')],
      gates: {0: gate},
      onRequest: (_) => started.complete(),
    );
    final future = orchOf(
      backend,
      s,
    ).maintainVariables(sessionId: s.sessionId, model: 'm');
    await started.future;
    await s.vars.upsert(s.sessionId, 'hp', 'human');
    gate.complete();
    final turn = await future;
    expect(turn.skipped, isTrue);
    expect(turn.variableConflict, isTrue);
    expect(turn.result, isNull);
    expect(turn.cursorSeq, isNull);
    expect(await s.vars.bySession(s.sessionId), {'hp': 'human'});
    await s.db.db.close();
  });

  test('严格模式:删除只落待确认提案,板不动', () async {
    final s = await seed();
    await s.vars.upsert(s.sessionId, 'hp', '10', access: VariableAccess.full);
    final backend = ScriptedLlmBackend([
      json('{"variables":{},"removeVariables":["hp"]}'),
    ]);
    final turn = await orchOf(backend, s).maintainVariables(
      sessionId: s.sessionId,
      model: 'm',
      confirmVariableDeletions: true,
    );
    expect(turn.result!.variableRemovals, isEmpty);
    expect(turn.result!.variableRemovalProposals, ['hp']);
    expect(await s.vars.bySession(s.sessionId), {'hp': '10'});
    await s.db.db.close();
  });

  test('非严格模式:删除进回收站(可恢复)', () async {
    final s = await seed();
    await s.vars.upsert(s.sessionId, 'hp', '10', access: VariableAccess.full);
    final backend = ScriptedLlmBackend([
      json('{"variables":{},"removeVariables":["hp"]}'),
    ]);
    final turn = await orchOf(
      backend,
      s,
    ).maintainVariables(sessionId: s.sessionId, model: 'm');
    expect(turn.result!.variableRemovals, ['hp']);
    expect(await s.vars.bySession(s.sessionId), isEmpty);
    expect((await s.vars.trash(s.sessionId)).map((e) => e.key), ['hp']);
    await s.db.db.close();
  });

  test('空板良性跳过,零 LLM 调用', () async {
    final s = await seed();
    final backend = ScriptedLlmBackend([json('{"variables":{}}')]);
    final turn = await orchOf(
      backend,
      s,
    ).maintainVariables(sessionId: s.sessionId, model: 'm');
    expect(turn.skipped, isTrue);
    expect(turn.variableConflict, isFalse);
    expect(turn.skippedReason, contains('变量板为空'));
    expect(backend.calls, 0);
    await s.db.db.close();
  });

  test('空对话良性跳过,零 LLM 调用', () async {
    final s = await seed(turns: 0);
    await s.vars.upsert(s.sessionId, 'hp', '10', access: VariableAccess.full);
    final backend = ScriptedLlmBackend([json('{"variables":{}}')]);
    final turn = await orchOf(
      backend,
      s,
    ).maintainVariables(sessionId: s.sessionId, model: 'm');
    expect(turn.skipped, isTrue);
    expect(turn.skippedReason, contains('无对话'));
    expect(backend.calls, 0);
    await s.db.db.close();
  });

  test('即使存在生图后端也永不生图', () async {
    final s = await seed();
    await s.vars.upsert(s.sessionId, 'hp', '10', access: VariableAccess.full);
    final imageBackend = _RecordingImageBackend();
    final backend = ScriptedLlmBackend([
      json('{"variables":{"hp":"12"},"imagePrompt":"a cave"}'),
    ]);
    final turn = await orchOf(
      backend,
      s,
      imageBackend: imageBackend,
    ).maintainVariables(sessionId: s.sessionId, model: 'm');
    expect(turn.imageHandled, isFalse);
    expect(turn.imageTask, isNull);
    expect(imageBackend.prompts, isEmpty);
    await s.db.db.close();
  });

  test('预取消:不调用后端', () async {
    final s = await seed();
    await s.vars.upsert(s.sessionId, 'hp', '10', access: VariableAccess.full);
    final backend = ScriptedLlmBackend([json('{"variables":{}}')]);
    final turn = await orchOf(backend, s).maintainVariables(
      sessionId: s.sessionId,
      model: 'm',
      shouldCancel: () => true,
    );
    expect(turn.failureReason, BackgroundFailureReason.cancelled);
    expect(backend.calls, 0);
    await s.db.db.close();
  });

  test('引擎解析失败:带诊断摘要与已烧用量,零写入', () async {
    final s = await seed();
    await s.vars.upsert(s.sessionId, 'hp', '10', access: VariableAccess.full);
    final backend = ScriptedLlmBackend([json('not json', u: usage)]);
    final turn = await orchOf(
      backend,
      s,
    ).maintainVariables(sessionId: s.sessionId, model: 'm');
    expect(turn.result, isNull);
    expect(turn.failureReason, BackgroundFailureReason.parseFailure);
    expect(turn.usage.inputTokens, greaterThan(0));
    expect(await s.vars.bySession(s.sessionId), {'hp': '10'});
    await s.db.db.close();
  });

  test('技能 token 从宽窗转录中剥离', () async {
    final s = await seed(turns: 0);
    await s.msgs.append(
      sessionId: s.sessionId,
      role: 'user',
      content: 'cast @fireball now',
    );
    await s.vars.upsert(s.sessionId, 'hp', '10', access: VariableAccess.full);
    final backend = ScriptedLlmBackend([json('{"variables":{}}')]);
    await orchOf(backend, s).maintainVariables(
      sessionId: s.sessionId,
      model: 'm',
      stripSkillNames: const {'fireball'},
    );
    final prompt = backend.requests.first.systemPrompt;
    expect(prompt, contains('cast'));
    expect(prompt, isNot(contains('@fireball')));
    await s.db.db.close();
  });
}
