// 聊天状态与流式草稿 Provider。本 part 不发起 I/O,状态写入一律经
// ChatController;草稿独立成 Provider,避免流式高频刷新拖垮整页 watch。
part of 'chat_controller.dart';

/// 聊天页的不可变状态快照。
///
/// [messages] 是按时间序(旧→新)的**显示窗口**,不是全量转录;发送/重生成
/// 期间可能暂存组装窗口的活跃行,收尾刷新回到显示窗口。聊天页以 reverse 列表
/// 渲染(下标 0 在底部),上下文组装另读 `MessageRepository.activeWindow` ——
/// 两者刻意分离,翻阅历史不改变发给 LLM 的内容。会话切换窗口内转录可能暂存,
/// 归属由 [transcriptSessionId] 标记。
class ChatState {
  /// 当前会话 id;未加载与切换窗口内为 null,发送管线靠它门控。
  final int? sessionId;

  /// 当前会话所属角色 id。
  final int? characterId;

  /// 当前角色卡(发送与组装使用的最新副本)。
  final CharacterCard? character;

  /// 当前展示的消息(时间序旧→新;UI 以 reverse 列表渲染,下标 0 为最新)。
  /// 通常为显示窗口;流式期间可能短暂持有组装窗口的活跃行。
  final List<Message> messages;

  /// [messages] 这份转录归属的会话 id。与 [sessionId] 的区别只在 load 的
  /// 切换窗口内有意义:元数据清空后 [sessionId] 为 null,但转录按原子切换
  /// 语义被暂存 —— 本字段记下暂存转录真正属于谁,UI 据此区分
  /// 「切往其它会话时的旧转录(须隐藏,防串味)」与「重进同一会话时暂存的
  /// 就是本屏会话的转录(内容与新窗口一致,照常显示,不得再触发隐藏)」。
  final int? transcriptSessionId;

  /// 世界书快照;load 与发送前经 [_syncWorldbook] 与库对齐,引擎只读它。
  final List<WorldbookEntry> worldbook;

  /// 主写流式生成中(忙碌门控与输入区状态依据)。
  final bool streaming;

  /// 最近一次可展示的错误(错误横幅);null 表示无。
  final String? error;

  /// 一次性瞬态通知:非错误的轻量状态提示(如自动压缩未完成),由 UI 在
  /// 闪示后调用 `clearNotice()` 消费。null 表示无待展示通知。
  final String? notice;

  /// 备用模型建议:生成失败且错误属于"换模型可能有用"
  /// (contentFlag/quota/gatewayPolicy)、当前 provider 目录还有其它模型时,
  /// 控制器在此放入备用模型的展示名 —— 灵动岛错误横幅随之给出「切换备用
  /// 模型」一键动作。null = 无建议(错误不可换模型修复/没有其它模型)。
  /// 切换执行、清除错误或开始新一轮生成时置空。
  final String? fallbackModelHint;

  /// 契约漂移预警:主写连续 ≥3 轮以 contractViolation 失败时置位 ——
  /// 上游协议疑似变更,横幅在错误原文前加"疑似变更"导语提示用户用分级探测
  /// 复核。成功一轮、其它类别失败、清除错误或一键切换模型时复位。
  final bool contractDriftWarning;

  /// 最近一轮主写请求的 token(输入/输出/命中缓存),取服务端上报的精确值;
  /// 网关未上报时保留上一次快照。
  final int inputTokens;
  final int outputTokens;
  final int cachedInputTokens;

  /// 后台维护独立的 token 计数:自动维护轮写回本轮用量,重跑累加进该桶。
  final int backgroundInputTokens;
  final int backgroundOutputTokens;
  final int backgroundCachedInputTokens;

  /// 压缩摘要(compact)调用的 token 用量,与主写/后台分开记账。
  final int compactInputTokens;
  final int compactOutputTokens;
  final int compactCachedInputTokens;

  /// 后台 agent 最近一轮的运行状态(状态面板/聊天页顶部展示)。
  final BackgroundStatus backgroundStatus;

  /// 后台 agent 最近一轮维护的一句话摘要(如"新增技能 战斗 · 变量 hp→9")。
  final String backgroundSummary;

  /// 最近一次含变量改动的后台维护/重跑成功轮的计数(实际落库口径)。
  /// 灵动岛只在当前 [backgroundSummary] 解析出变量段时读取,用于以数量替代
  /// 具体的键值明细;状态面板仍按摘要逐键回看。
  final BackgroundVariableStats? backgroundVariableStats;

  /// Agentic 后台产出的下一步建议(用户口吻、可直接发送)。非空时聊天页自动
  /// 弹出底单;关闭/忽略即清空。纯内存态,不跨会话/重启。
  final List<String> nextSuggestions;

  /// Agentic 后台产出的记忆提议(完整替换文本,纯内存态):只给用户审阅,
  /// 采用后写入记忆库,应用到上下文仍走显式按钮。null = 无待审阅提议。
  final String? memoryProposal;

  /// 最近一次组装出的上下文快照(发送时更新;load 时给出基线预览)。
  /// 供上下文面板实时展示分段组成与消息数。
  final ContextSnapshot? lastContext;

  /// 上下文当前冻结的"第 0 条记忆"(null = 上下文无记忆)。库中记忆被改写后
  /// 这里仍是旧版本,直到压缩或用户主动「应用到上下文」才整体换新;状态面板
  /// 据此高亮应用入口,提醒还有未应用的修改。
  final String? frozenMemory;

  /// 上一轮的稳定 system 前缀哈希([lastContext.stableSystemHash] 的上一次取值)。
  /// 上下文面板据此与当前快照比对,提示"稳定前缀本轮未变化(可缓存命中)"或
  /// "稳定前缀已变化(缓存区漂移)"。null 表示尚无上一轮(首轮/刚加载)。
  final int? prevStableSystemHash;

  /// 最近一次主写请求的**实际输入 token**(服务端 UsageEvent 计数,精确值)。
  /// 供上下文使用率圆环作真实锚点 —— 字符估算(÷3.2)只在无锚点时兜底。
  ///
  /// null = 尚无真实锚点:尚未发送过,或网关一直未上报用量。**一旦拿到真实值
  /// 就尽量沿用**:编辑/删除单条消息、删图、记忆应用到上下文这类局部改写不再
  /// 清空锚点(改动通常远小于字符估算的误差);只有上下文被整体重写(`/clear`、
  /// `/compact`)才失效 —— 那时旧值对下一次请求已无意义。随每轮主写请求完成而
  /// 重锚;会话行的 `input_tokens` 同为"最近一轮"口径,load 时据此恢复。
  final int? lastSentInputTokens;

  /// 消息窗口之上是否还有更早的历史:true 时聊天页贴顶触发
  /// [ChatController.loadOlder] 向上分页。会话全部消息装进窗口时为
  /// false(绝大多数会话如此,行为与全量加载完全一致)。
  final bool canLoadOlder;

  /// 正在向上补页(列表远端的「正在加载更早消息」行)。与 [canLoadOlder]
  /// 分开:后者表示"还有更早历史",前者表示"这一页正在读库"。
  final bool loadingOlder;

  /// 正在重新生成图片的消息 id(null = 空闲)。单张串行:生成期间操作行
  /// 拒绝重复触发,气泡图片叠加转圈遮罩。
  final int? regeneratingImageId;

  /// 各消息图片内容的本地修订号:每次原地替换后递增,气泡据此绕过旧解码
  /// 缓存重新读库(库里的图片/描述不变时保持原值)。
  final Map<int, int> imageRevisions;

  /// `/btw` 临时对话面板是否展开(纯内存态,不跨会话/重启)。
  final bool btwOpen;

  /// `/btw` 临时对话的转录(纯内存,**绝不落 `messages` 表**):从主写当前
  /// 完整上下文起笔的支线对话,每轮请求 = 主写上下文 + 本转录。
  final List<ChatMessage> btwTurns;

  /// `/btw` 临时对话正在流式生成(只门控本支线,不影响主写与后台)。
  final bool btwStreaming;

  /// `/btw` 临时对话最近一次失败原因(面板内展示;null = 无)。
  final String? btwError;

  /// 耗时命令进行中的标识(当前仅 'compact'):/compact、软挡自动压缩与发送
  /// 管线内的硬挡压缩在 LLM 摘要期间置位 —— 灵岛进入「压缩中」活动态、发送
  /// 键切换为可中断(压缩请求响应取消信号,网络黑洞时用户不再是"连停止键
  /// 都没有")。null = 无耗时命令在飞。
  final String? busyCommand;

  const ChatState({
    this.sessionId,
    this.characterId,
    this.character,
    this.messages = const [],
    this.transcriptSessionId,
    this.worldbook = const [],
    this.streaming = false,
    this.error,
    this.notice,
    this.fallbackModelHint,
    this.contractDriftWarning = false,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.cachedInputTokens = 0,
    this.backgroundInputTokens = 0,
    this.backgroundOutputTokens = 0,
    this.backgroundCachedInputTokens = 0,
    this.compactInputTokens = 0,
    this.compactOutputTokens = 0,
    this.compactCachedInputTokens = 0,
    this.backgroundStatus = BackgroundStatus.idle,
    this.backgroundSummary = '',
    this.backgroundVariableStats,
    this.nextSuggestions = const [],
    this.memoryProposal,
    this.lastContext,
    this.frozenMemory,
    this.lastSentInputTokens,
    this.canLoadOlder = false,
    this.loadingOlder = false,
    this.prevStableSystemHash,
    this.regeneratingImageId,
    this.imageRevisions = const {},
    this.busyCommand,
    this.btwOpen = false,
    this.btwTurns = const [],
    this.btwStreaming = false,
    this.btwError,
  });

  // 哨兵:让 `copyWith(error: null)` 能清除已有错误,而不是保留旧值。
  static const _unset = Object();

  /// 复制并覆盖字段;可空字段用哨兵区分"未提供"与"显式置 null"。
  ChatState copyWith({
    int? sessionId,
    int? characterId,
    CharacterCard? character,
    List<Message>? messages,
    int? transcriptSessionId,
    List<WorldbookEntry>? worldbook,
    bool? streaming,
    Object? error = _unset,
    Object? notice = _unset,
    Object? fallbackModelHint = _unset,
    bool? contractDriftWarning,
    int? inputTokens,
    int? outputTokens,
    int? cachedInputTokens,
    int? backgroundInputTokens,
    int? backgroundOutputTokens,
    int? backgroundCachedInputTokens,
    int? compactInputTokens,
    int? compactOutputTokens,
    int? compactCachedInputTokens,
    BackgroundStatus? backgroundStatus,
    String? backgroundSummary,
    Object? backgroundVariableStats = _unset,
    List<String>? nextSuggestions,
    Object? memoryProposal = _unset,
    ContextSnapshot? lastContext,
    Object? frozenMemory = _unset,
    Object? lastSentInputTokens = _unset,
    bool? canLoadOlder,
    bool? loadingOlder,
    Object? prevStableSystemHash = _unset,
    Object? regeneratingImageId = _unset,
    Map<int, int>? imageRevisions,
    Object? busyCommand = _unset,
    bool? btwOpen,
    List<ChatMessage>? btwTurns,
    bool? btwStreaming,
    Object? btwError = _unset,
  }) => ChatState(
    sessionId: sessionId ?? this.sessionId,
    characterId: characterId ?? this.characterId,
    character: character ?? this.character,
    messages: messages ?? this.messages,
    transcriptSessionId: transcriptSessionId ?? this.transcriptSessionId,
    worldbook: worldbook ?? this.worldbook,
    streaming: streaming ?? this.streaming,
    error: identical(error, _unset) ? this.error : error as String?,
    notice: identical(notice, _unset) ? this.notice : notice as String?,
    fallbackModelHint: identical(fallbackModelHint, _unset)
        ? this.fallbackModelHint
        : fallbackModelHint as String?,
    contractDriftWarning: contractDriftWarning ?? this.contractDriftWarning,
    inputTokens: inputTokens ?? this.inputTokens,
    outputTokens: outputTokens ?? this.outputTokens,
    cachedInputTokens: cachedInputTokens ?? this.cachedInputTokens,
    backgroundInputTokens: backgroundInputTokens ?? this.backgroundInputTokens,
    backgroundOutputTokens:
        backgroundOutputTokens ?? this.backgroundOutputTokens,
    backgroundCachedInputTokens:
        backgroundCachedInputTokens ?? this.backgroundCachedInputTokens,
    compactInputTokens: compactInputTokens ?? this.compactInputTokens,
    compactOutputTokens: compactOutputTokens ?? this.compactOutputTokens,
    compactCachedInputTokens:
        compactCachedInputTokens ?? this.compactCachedInputTokens,
    backgroundStatus: backgroundStatus ?? this.backgroundStatus,
    backgroundSummary: backgroundSummary ?? this.backgroundSummary,
    backgroundVariableStats: identical(backgroundVariableStats, _unset)
        ? this.backgroundVariableStats
        : backgroundVariableStats as BackgroundVariableStats?,
    nextSuggestions: nextSuggestions ?? this.nextSuggestions,
    memoryProposal: identical(memoryProposal, _unset)
        ? this.memoryProposal
        : memoryProposal as String?,
    lastContext: lastContext ?? this.lastContext,
    frozenMemory: identical(frozenMemory, _unset)
        ? this.frozenMemory
        : frozenMemory as String?,
    lastSentInputTokens: identical(lastSentInputTokens, _unset)
        ? this.lastSentInputTokens
        : lastSentInputTokens as int?,
    canLoadOlder: canLoadOlder ?? this.canLoadOlder,
    loadingOlder: loadingOlder ?? this.loadingOlder,
    prevStableSystemHash: identical(prevStableSystemHash, _unset)
        ? this.prevStableSystemHash
        : prevStableSystemHash as int?,
    regeneratingImageId: identical(regeneratingImageId, _unset)
        ? this.regeneratingImageId
        : regeneratingImageId as int?,
    imageRevisions: imageRevisions ?? this.imageRevisions,
    busyCommand: identical(busyCommand, _unset)
        ? this.busyCommand
        : busyCommand as String?,
    btwOpen: btwOpen ?? this.btwOpen,
    btwTurns: btwTurns ?? this.btwTurns,
    btwStreaming: btwStreaming ?? this.btwStreaming,
    btwError: identical(btwError, _unset) ? this.btwError : btwError as String?,
  );
}

/// 后台一轮维护的变量改动计数(灵动岛精简摘要用)。
///
/// 取**实际落库结果**口径:新增 = 本轮新建的键;修改 = 既有键被改写;
/// 删除 = 真正移入回收站的键;待确认 = 严格模式下只生成提案、尚未删除的键。
class BackgroundVariableStats {
  final int added;
  final int updated;
  final int removed;
  final int proposed;

  const BackgroundVariableStats({
    this.added = 0,
    this.updated = 0,
    this.removed = 0,
    this.proposed = 0,
  });
}

/// 流式草稿/命令反馈文本的独立 provider(自 ChatState 拆出)。
/// 它是全状态里唯一的高频字段(流式期间约 25FPS 一刷),而消费面很窄 ——
/// 只有消息列表的"生成中气泡"与贴底跟随逻辑。独立之后,chat_screen 的页面级
/// watch 不再被它拖着走:每个流式块只重建消息列表一小块,AppBar/输入区/
/// 灵动岛/上下文面板整页陪跑重建的历史就此结束。会话切换时由
/// [ChatController.load] 清零。
class ChatDraftNotifier extends Notifier<String> {
  @override
  String build() => '';

  /// 覆盖草稿文本;流式路径经节流写入,不触碰 [ChatState]。
  void set(String value) => state = value;
}

/// 流式草稿/命令反馈文本;高频写入,消费面仅生成中气泡与贴底跟随。
final chatDraftProvider = NotifierProvider<ChatDraftNotifier, String>(
  ChatDraftNotifier.new,
);

/// `/btw` 临时对话的流式草稿;与 [chatDraftProvider] 同理独立成 provider,
/// 只有临时对话面板消费它,主写流式不会拖着整页重建。
final btwDraftProvider = NotifierProvider<ChatDraftNotifier, String>(
  ChatDraftNotifier.new,
);
