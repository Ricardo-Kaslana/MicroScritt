// `/btw` 临时对话:从主写当前完整上下文起笔的内存态支线对话。
//
// 不变量(与主写单写不变量同构):
// - 转录纯内存,**绝不落 `messages` 表**,不参与主写组装、不进归档;
// - 只读组装主写当前完整上下文(不落库、不跑 hook、不压缩、不触发后台维护、
//   不推进后台游标、不产生下一步建议);
// - 与主写流式、后台维护**并行**:独立中断令牌、不碰 [_busy] 与
//   [ChatState.streaming],全局 [ChatControllerBase.interrupt] 也不动它;
// - 会话切换([ChatControllerSession.load])即整体失效,转录不跨会话。
part of 'chat_controller.dart';

/// `/btw` 临时对话:面板开关、内存转录与一次性流式请求。
abstract class ChatControllerBtw extends ChatControllerCommands {
  /// `/btw [内容]`:展开面板(带参数时立即发第一轮)。
  ///
  /// 覆盖命令层入口并**绕过忙碌门控** —— 临时对话必须能与主写流式、后台
  /// 维护、压缩并行;其余命令仍走原门控。
  @override
  Future<String?> runCommand(SlashCommand cmd, {String args = ''}) async {
    if (cmd == SlashCommand.btw) {
      openBtw();
      if (args.trim().isNotEmpty) trySendBtw(args);
      return null;
    }
    return super.runCommand(cmd, args: args);
  }

  /// 展开临时对话面板(纯内存;不影响主写与后台)。
  void openBtw() {
    if (!ref.mounted || state.btwOpen) return;
    state = state.copyWith(btwOpen: true);
  }

  /// 彻底关闭:丢弃内存转录、取消在飞流并收起面板。
  void closeBtw() => _invalidateBtw();

  /// 清空转录但保持面板展开(在飞流一并取消)。
  void clearBtw() {
    _btwToken.cancel();
    _btwToken = InterruptToken();
    if (!ref.mounted) return;
    ref.read(btwDraftProvider.notifier).set('');
    state = state.copyWith(btwTurns: const [], btwStreaming: false, btwError: null);
  }

  /// 只停止本支线的在飞流(面板停止键);主写与后台不受影响。
  void interruptBtw() => _btwToken.cancel();

  /// 同步发送门:接受返回 true(UI 据此清空输入框)。只门控本支线 —— 主写
  /// 流式、后台维护、压缩期间都允许发起临时对话。
  bool trySendBtw(String text) {
    final input = text.trim();
    if (input.isEmpty) return false;
    if (state.btwStreaming) {
      state = state.copyWith(btwError: '临时对话正在生成,请稍候或先停止');
      return false;
    }
    if (state.sessionId == null ||
        state.character == null ||
        ref.read(backendProvider) == null ||
        ref.read(backendConfigProvider) == null) {
      state = state.copyWith(btwError: '会话尚未加载完成或未配置 LLM');
      return false;
    }
    unawaited(_sendBtw(input));
    return true;
  }

  /// 异步发送入口(与 [trySendBtw] 对偶,不返回是否受理)。
  Future<void> sendBtw(String text) async {
    if (text.trim().isEmpty || state.btwStreaming) return;
    await _sendBtw(text.trim());
  }

  /// 一轮临时对话:只读组装主写当前完整上下文 → 追加本支线转录 → 流式生成
  /// → 追加助手轮到内存转录。全程不写 `messages` 表、不触发后台维护。
  Future<void> _sendBtw(String text) async {
    final sessionId = state.sessionId;
    final backend = ref.read(backendProvider);
    final config = ref.read(backendConfigProvider);
    if (sessionId == null ||
        state.character == null ||
        backend == null ||
        config == null) {
      if (ref.mounted) {
        state = state.copyWith(btwError: '会话尚未加载完成或未配置 LLM');
      }
      return;
    }

    // 本轮令牌:入口换发并捕获,取消判定只认这个实例。
    _btwToken = InterruptToken();
    final token = _btwToken;
    final epoch = _sessionEpoch;
    // 归属:会话/代次未变且令牌仍是本轮实例时才允许写 UI 状态。切会话
    // (load → _invalidateBtw)或彻底关闭都会让这里失败,在飞流随即丢弃。
    bool owns() =>
        ref.mounted &&
        _sessionEpoch == epoch &&
        state.sessionId == sessionId &&
        identical(_btwToken, token);

    state = state.copyWith(
      btwOpen: true,
      btwTurns: [...state.btwTurns, ChatMessage(ChatRole.user, text)],
      btwStreaming: true,
      btwError: null,
    );
    ref.read(btwDraftProvider.notifier).set('');

    final buffer = StringBuffer();
    var inTok = 0, outTok = 0, cachedTok = 0;
    Timer? throttleTimer;
    var lastFlushMs = 0;
    const throttleIntervalMs = 40; // 与主写同款约 25FPS 节流

    void flushDraft() {
      if (!owns() || token.cancelled) return;
      ref.read(btwDraftProvider.notifier).set(buffer.toString());
      lastFlushMs = DateTime.now().millisecondsSinceEpoch;
    }

    void onTextDelta(String delta) {
      buffer.write(delta);
      final now = DateTime.now().millisecondsSinceEpoch;
      final elapsed = now - lastFlushMs;
      if (elapsed >= throttleIntervalMs) {
        throttleTimer?.cancel();
        throttleTimer = null;
        flushDraft();
      } else {
        throttleTimer ??= Timer(
          Duration(milliseconds: throttleIntervalMs - elapsed),
          () {
            throttleTimer = null;
            flushDraft();
          },
        );
      }
    }

    try {
      // 只读组装:与主写同一把尺子(_assembleSnapshot),拿到当前完整上下文;
      // 不落库、不跑 hook、不做预算压缩(临时对话不改动历史,超限由上游报错)。
      final history = await ref
          .read(messageRepositoryProvider)
          .activeWindow(sessionId);
      if (!owns()) return;
      final snapshot = await _assembleSnapshot(history);
      if (snapshot == null || !owns()) return;

      final request = LlmRequest(
        model: config.model,
        systemPrompt: snapshot.systemPrompt,
        // 主写上下文 + 本支线转录:临时对话看得到主写的全部历史,但主写
        // 永远看不到临时对话(转录不落库、不进组装)。
        messages: [...snapshot.messages, ...state.btwTurns],
        temperature: config.temperature,
        maxTokens: config.maxTokens,
        reasoningLevel: ref.read(appSettingsProvider).reasoningLevel,
        cacheContext: true,
        stableSystemPart: snapshot.stableSystemPrompt,
      );

      // 与主写同款竞速:零事件期(首字节未到)按停止也要立即唤醒。
      final finished = Completer<void>();
      final sub = backend
          .generate(request)
          .listen(
            (event) {
              if (token.cancelled) return;
              switch (event) {
                case TextDelta(:final text):
                  onTextDelta(text);
                case UsageEvent(:final usage):
                  inTok += usage.inputTokens;
                  outTok += usage.outputTokens;
                  cachedTok += usage.cachedInputTokens;
                case ErrorEvent(:final message):
                  throttleTimer?.cancel();
                  throttleTimer = null;
                  if (owns()) state = state.copyWith(btwError: message);
                case ToolCallsEvent():
                  break; // 临时对话无工具面,忽略。
                case DoneEvent():
                  break;
              }
            },
            onError: (Object e) {
              throttleTimer?.cancel();
              throttleTimer = null;
              if (owns()) state = state.copyWith(btwError: '网络错误:$e');
              finished.complete();
            },
            onDone: () {
              throttleTimer?.cancel();
              throttleTimer = null;
              flushDraft();
              finished.complete();
            },
            cancelOnError: true,
          );
      await Future.any([finished.future, token.whenCancelled]);
      // 取消订阅但不等待其完成(与主写同款:避免把"打断"拖回"等请求自然结束")。
      unawaited(sub.cancel());
      if (!token.cancelled) flushDraft();
    } finally {
      throttleTimer?.cancel();
      throttleTimer = null;
      if (owns()) state = state.copyWith(btwStreaming: false);
    }
    if (!owns()) return;

    final reply = buffer.toString();
    ref.read(btwDraftProvider.notifier).set('');
    if (reply.trim().isNotEmpty) {
      state = state.copyWith(
        btwTurns: [...state.btwTurns, ChatMessage(ChatRole.assistant, reply)],
      );
    }
    // 用量只进逐请求统计(kind=btw):不写会话级 token 桶、不动主写锚点。
    // 被中断的请求同样消耗了上游计算,按已到达的用量记账。
    final usage = TokenUsage(
      inputTokens: inTok,
      outputTokens: outTok,
      cachedInputTokens: cachedTok,
    );
    await _recordUsage(
      sessionId: sessionId,
      kind: UsageKind.btw,
      config: config,
      usage: usage,
      reported: usage.hasAny,
    );
  }
}
