// 会话生命周期:原子切换加载、窗口化刷新、贴顶分页、搜索定位与会话列表失效。
part of 'chat_controller.dart';

/// 会话生命周期:原子切换加载/贴顶分页/窗口消息刷新/会话列表失效/token 用量持久化。
abstract class ChatControllerSession extends ChatControllerContext {
  /// 按当前窗口下界刷新消息列表(窗口化;floor 为 null 时等价全量)。
  /// 并发刷新只允许最新一次查询落进 state,晚到的旧快照不得覆盖新图。
  Future<void> _refreshMessages() async {
    final sessionId = state.sessionId;
    if (sessionId == null || !ref.mounted) return;
    final fetch = ++_messageFetchSeq;
    // 会话越长收益越大;从未窗口化的会话(floor=null)行为不变。
    final messages = await ref
        .read(messageRepositoryProvider)
        .bySessionSince(sessionId, sinceSeq: _windowFloor);
    if (!ref.mounted ||
        fetch != _messageFetchSeq ||
        state.sessionId != sessionId) {
      return;
    }
    state = state.copyWith(messages: messages);
    // 消息条数/末条预览变化后,会话列表(sessionInfosProvider)会命中陈旧缓存,
    // 返回(弹回会话列表)时不刷新条数与预览 —— 在消息每次变更后失效它。
    _invalidateSessionList();
  }

  /// 使会话列表的消息数/末条预览失效(消息增删/清空/压缩后调用)。
  /// 桌面侧栏读的是跨角色的 [sessionGroupsProvider],同样要失效,
  /// 否则可见时条数与排序停在进入聊天页那一刻。
  void _invalidateSessionList() {
    final characterId = state.characterId;
    if (characterId == null || !ref.mounted) return;
    ref.invalidate(sessionInfosProvider(characterId));
    ref.invalidate(sessionGroupsProvider);
  }

  /// 加载会话并原子切换聊天页状态。
  ///
  /// 入口先使后台任务失效并递增代数:旧会话的在飞轮随后因归属校验失败而
  /// 丢弃结果;加载链每一步 await 后都复查挂载与代数,任何一步期间发生切换
  /// 即放弃本次装载。会话级元数据立即清空,但消息转录暂存到新数据就绪,
  /// 避免切换瞬间闪出空态(归属见 [ChatState.transcriptSessionId])。
  Future<void> load({
    required int sessionId,
    required CharacterCard character,
  }) async {
    // 切换会话即中止在飞主写:旧流后续的 await 会因代次变化丢弃状态写入,
    // 但先取消令牌能让网络流尽快断开,避免继续消耗用量并跑到新会话里压缩。
    _mainToken.cancel();
    _mainToken = InterruptToken();
    _invalidateBackground();
    // 临时对话的转录属会话级内存态:切会话即整体失效(取消在飞流并丢弃),
    // 绝不把上一会话的支线对话带进新会话。
    _invalidateBtw();
    _sessionEpoch++;
    final epoch = _backgroundEpoch;
    // 原子切换:会话级元数据(sessionId/上下文/token/草稿/流式/后台状态)立即
    // 清空 —— send 靠 sessionId=null 门控,上下文面板/统计条不会显示上个
    // 会话的残留;但**保留消息转录**,旧会话气泡继续显示到新会话数据就绪、
    // 由最终赋值一次性整体替换。旧的"先清空一切"会让切换瞬间闪出
    // 『发一条消息开始对话』空态。首次加载(本来就无消息)不受影响。
    state = state.messages.isEmpty
        ? const ChatState()
        // 暂存的转录连同它的归属会话一起保留:transcriptSessionId 是 UI 判定
        // 「切换窗口里的旧转录该不该隐藏」的依据(重进同一会话时它 == 新
        // sessionId,转录照常显示;切往其它会话时它是旧会话,转录隐藏)。
        : const ChatState().copyWith(
            messages: state.messages,
            transcriptSessionId: state.transcriptSessionId ?? state.sessionId,
          );
    // 草稿属会话级瞬态(独立 provider):切换即刻清零,不让上一会话的生成中
    // 气泡在切换窗口里闪现。
    _setDraft('');
    // 窗口化加载的游标随会话切换重置。
    _windowFloor = null;
    _loadingOlder = false;
    // 消息取**窗口**(单次往返:全部 system 行 + 显示/组装双口径尾部,边界
    // 以内联子查询计算)而非全量 —— 进入延迟与内存不再随会话长度线性涨。
    // 注意保持这里的 await 链顺序形态:每一条查询在前一条落定后才派发,
    // 边界条件与真机/测试的事件循环推进模型都兼容(曾尝试并行起跑,
    // 在无帧推进的等待窗内会饿死后续链路,已回退)。
    final window = await ref
        .read(messageRepositoryProvider)
        .sessionWindow(
          sessionId: sessionId,
          displayCount: ChatControllerBase._historyWindowRows,
        );
    if (!ref.mounted || _backgroundEpoch != epoch) return;
    final messages = window.rows;
    _windowFloor = window.floor;
    final session = await ref.read(sessionRepositoryProvider).get(sessionId);
    if (!ref.mounted || _backgroundEpoch != epoch) return;
    final characterId = session?.characterId;
    final worldbook = characterId == null
        ? <WorldbookEntry>[]
        : await ref.read(worldbookRepositoryProvider).byCharacter(characterId);
    if (!ref.mounted || _backgroundEpoch != epoch) return;
    // 会话级控制器状态复位:记忆冻结副本取库中当前值(会话起点),压缩通知/
    // diff 记账/后台游标全部归零 —— 上一个会话的挂起通知绝不泄漏到
    // 新会话的第一次请求里。
    final memories = await ref
        .read(memoryRepositoryProvider)
        .bySession(sessionId);
    if (!ref.mounted || _backgroundEpoch != epoch) return;
    _frozenMemory = memories.isEmpty ? null : memories.first.content;
    _compactNoticePending = false;
    _memoryDiffNotifiedHash = null;
    _backgroundCursorSeq = null;
    _auditCounter = 0;
    // 基线上下文预览:打开会话即能看到"当前上下文里有什么",不必先发一条消息。
    // 变量默认不参与主写组装(Agentic 注入走附件行),故此处不读 variables;
    // 技能同理不进组装(只有 @ 触发附件,随消息历史进数组)。
    final snapshot = ContextAssembler().assemble(
      character: character,
      items: await ref.read(promptItemRepositoryProvider).allEnabled(),
      history: messages,
      worldbook: worldbook,
      frozenMemory: _frozenMemory,
    );
    if (!ref.mounted || _backgroundEpoch != epoch) return;
    // 真实输入锚点:会话行的 input_tokens 即"最近一轮主写请求"的实际用量
    // (每轮替换而非累加),重启/重进后圆环可立即回到真实口径;无历史用量
    // (全新会话)保持 null,圆环退回字符估算。
    final restoredTokens = session?.inputTokens ?? 0;
    state = ChatState(
      sessionId: sessionId,
      characterId: characterId,
      character: character,
      messages: messages,
      transcriptSessionId: sessionId,
      worldbook: worldbook,
      lastContext: snapshot,
      frozenMemory: _frozenMemory,
      lastSentInputTokens: restoredTokens > 0 ? restoredTokens : null,
      canLoadOlder: window.floor != null,
      inputTokens: restoredTokens,
      outputTokens: session?.outputTokens ?? 0,
      cachedInputTokens: session?.cachedInputTokens ?? 0,
      backgroundInputTokens: session?.backgroundInputTokens ?? 0,
      backgroundOutputTokens: session?.backgroundOutputTokens ?? 0,
      backgroundCachedInputTokens: session?.backgroundCachedInputTokens ?? 0,
      compactInputTokens: session?.compactInputTokens ?? 0,
      compactOutputTokens: session?.compactOutputTokens ?? 0,
      compactCachedInputTokens: session?.compactCachedInputTokens ?? 0,
    );
  }

  /// 角色卡在聊天页内被编辑后同步新设定:更新快照里的角色副本并重算上下文,
  /// 下一次请求与上下文面板立即使用新卡;会话未加载时是安全的 no-op。
  Future<void> updateCharacter(CharacterCard character) async {
    if (state.sessionId == null || state.characterId == null) return;
    state = state.copyWith(character: character);
    await _reassembleContext();
  }

  /// 按当前窗口口径整体重载:删除可能移除了窗口下界所在行,继续用旧
  /// [floor] 会把剩余历史全部滤掉(表现为聊天页空窗口、无法补页)。重算
  /// 边界并同步 `canLoadOlder`;返回 null 表示会话已切换,调用方应放弃。
  Future<List<Message>?> _reloadWindow(int sessionId) async {
    final epoch = _sessionEpoch;
    final window = await ref
        .read(messageRepositoryProvider)
        .sessionWindow(
          sessionId: sessionId,
          displayCount: ChatControllerBase._historyWindowRows,
        );
    if (!_ownsMain(sessionId, epoch)) return null;
    _windowFloor = window.floor;
    final rows = window.rows;
    state = state.copyWith(messages: rows, canLoadOlder: window.floor != null);
    return rows;
  }

  /// 向上分页:在当前窗口之前再补一页历史(显示口径行)。由聊天页贴顶时
  /// 触发;流式/命令进行中拒绝(与发送管线的刷新互斥,避免半页状态)。
  /// 分页行严格老于首屏窗口边界;而组装窗口由「全部未折叠活跃行」独立界定
  /// (不共用分页游标)—— 翻阅历史不改变发给 LLM 的上下文(仓库层有完整论证)。
  Future<void> loadOlder() async {
    final sessionId = state.sessionId;
    if (sessionId == null || !state.canLoadOlder || _loadingOlder) return;
    if (state.streaming || _busy) return;
    final epoch = _sessionEpoch;
    final floor = _windowFloor;
    if (floor == null) return;
    _loadingOlder = true;
    state = state.copyWith(loadingOlder: true);
    try {
      final page = await ref
          .read(messageRepositoryProvider)
          .bySessionPageBefore(
            sessionId,
            beforeSeq: floor,
            limit: ChatControllerBase._historyPageRows,
          );
      if (!_ownsMain(sessionId, epoch)) return;
      if (page.isEmpty) {
        state = state.copyWith(canLoadOlder: false, loadingOlder: false);
        return;
      }
      // 页内不足一页 = 后面再无历史,一并终结分页。
      final noMore = page.length < ChatControllerBase._historyPageRows;
      _windowFloor = page.first.seq;
      // 页与现窗按 seq 不相交(页 < 旧 floor ≤ 现窗非 system 行;system 行
      // 全在现窗),直接前拼即恢复时间序。
      state = state.copyWith(
        messages: [...page, ...state.messages],
        canLoadOlder: noMore ? false : null,
        loadingOlder: false,
      );
    } finally {
      _loadingOlder = false;
      // 异常/容器销毁等未走成功分支时也要把加载状态复位。
      if (ref.mounted && state.loadingOlder) {
        state = state.copyWith(loadingOlder: false);
      }
    }
  }

  /// 定位一条聊天流消息(搜索跳转):确保目标进入当前显示窗口并返回是否成功。
  ///
  /// 目标已在窗口内时只做存在性校验;在更早历史中时才把显示窗口下界下移到
  /// 目标 seq 并重读 —— 这会暂时载入「目标到最新」的整段尾部(搜索跳转的
  /// 显式代价),但**不影响组装窗口**:上下文组装始终独立读
  /// `MessageRepository.activeWindow`(见 `_reassembleContext`),搜索跳转
  /// 不会改变发给 LLM 的内容。目标已被删除、属于其它会话或不是聊天流可见行
  /// (system/附件)时返回 false,绝不把窗口换成半截数据。
  Future<bool> revealMessage(int messageId) async {
    final sessionId = state.sessionId;
    if (sessionId == null || !ref.mounted || _loadingOlder) return false;
    // 连点/并发定位:只允许最新一次请求改写显示窗口。先发请求的 DB 查询
    // 晚到时若仍按自己的结果落库,会把窗口从新目标 B 拉回旧目标 A。
    final request = ++_revealWindowSeq;
    final repo = ref.read(messageRepositoryProvider);
    final target = await repo.locate(messageId);
    if (!ref.mounted ||
        state.sessionId != sessionId ||
        request != _revealWindowSeq) {
      return false;
    }
    if (target == null || target.sessionId != sessionId || !target.visible) {
      return false;
    }
    final floor = _windowFloor;
    if (floor == null || target.seq >= floor) {
      return state.messages.any(
        (m) => m.id == messageId && m.isChat && m.role != 'system',
      );
    }
    final messages = await repo.bySessionSince(sessionId, sinceSeq: target.seq);
    if (!ref.mounted ||
        state.sessionId != sessionId ||
        request != _revealWindowSeq) {
      return false;
    }
    if (!messages.any((m) => m.id == messageId)) return false;
    // 让在飞的旧窗口刷新失效(它按旧 floor 读,晚到会覆盖掉目标)。
    _messageFetchSeq++;
    _windowFloor = target.seq;
    state = state.copyWith(
      messages: messages,
      canLoadOlder: target.seq > 0,
      loadingOlder: false,
    );
    return true;
  }

  /// 把当前累计的 token 用量持久化到会话(重启/重进后恢复)。开销小、失败静默。
  /// 先确认 ref 仍挂载再读 state —— 容器已销毁时读 state 会抛 invalid usage。
  Future<void> _persistTokenUsage() async {
    if (!ref.mounted) return;
    final sessionId = state.sessionId;
    if (sessionId == null) return;
    try {
      await ref
          .read(sessionRepositoryProvider)
          .updateTokenUsage(
            sessionId: sessionId,
            inputTokens: state.inputTokens,
            outputTokens: state.outputTokens,
            cachedInputTokens: state.cachedInputTokens,
            backgroundInputTokens: state.backgroundInputTokens,
            backgroundOutputTokens: state.backgroundOutputTokens,
            backgroundCachedInputTokens: state.backgroundCachedInputTokens,
            compactInputTokens: state.compactInputTokens,
            compactOutputTokens: state.compactOutputTokens,
            compactCachedInputTokens: state.compactCachedInputTokens,
          );
    } catch (_) {}
  }
}
