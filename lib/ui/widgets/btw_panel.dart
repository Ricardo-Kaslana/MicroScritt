/// `/btw` 临时对话面板:非模态,渲染在输入区上方,主输入区照常可用。
///
/// 面板与输入卡**同宽同缘**(同一套 `kComposerEdgeInset` + `chatColumnMaxWidth`
/// 封顶),避免宽窗下比输入框宽出一截;转录纯内存,不落库、不进主写上下文。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/chat_message.dart';
import '../../state/chat_controller.dart';
import '../common/chat_layout.dart';
import 'chat_composer.dart';

/// 临时对话面板:标题行(清空/关闭)+ 转录列表 + 独立输入行。
class BtwPanel extends ConsumerStatefulWidget {
  /// 内存转录(用户/助手轮);空 = 尚未开始。
  final List<ChatMessage> turns;

  /// 本支线是否正在流式生成(只门控面板自己的发送键)。
  final bool streaming;

  /// 最近一次失败原因;null = 无。
  final String? error;

  /// 提交一条临时对话输入;返回是否受理(受理才清空输入框)。
  final bool Function(String text) onSend;

  /// 停止本支线的在飞流(不影响主写与后台)。
  final VoidCallback onStop;

  /// 清空转录但保持面板展开。
  final VoidCallback onClear;

  /// 彻底关闭:丢弃转录并收起面板。
  final VoidCallback onClose;

  const BtwPanel({
    super.key,
    required this.turns,
    required this.streaming,
    required this.error,
    required this.onSend,
    required this.onStop,
    required this.onClear,
    required this.onClose,
  });

  @override
  ConsumerState<BtwPanel> createState() => _BtwPanelState();
}

class _BtwPanelState extends ConsumerState<BtwPanel> {
  final TextEditingController _input = TextEditingController();
  final FocusNode _focus = FocusNode();
  final ScrollController _scroll = ScrollController();

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// 新轮/流式增量到达后贴到底部(面板是固定高度的小列表,始终跟随最新)。
  void _stickToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  void _send() {
    final text = _input.text.trim();
    if (text.isEmpty) return;
    if (widget.onSend(text)) {
      _input.clear();
      _stickToBottom();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    // 流式草稿独立 provider:只有本面板 watch,不拖整页重建。
    final draft = ref.watch(btwDraftProvider);
    _stickToBottom();
    // 与输入卡同宽同缘:先经 Align 松开紧约束再封顶(紧约束下 ConstrainedBox
    // 的上限会被 enforce 钳回全宽,封顶静默失效 —— 与输入卡同一陷阱)。
    final maxWidth =
        chatColumnMaxWidth(MediaQuery.sizeOf(context).width) -
        kComposerEdgeInset * 2;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        kComposerEdgeInset,
        4,
        kComposerEdgeInset,
        0,
      ),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: Material(
            key: const ValueKey('btw-card'),
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(14),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.forum_outlined,
                        size: 18,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '临时对话 · 不落库,不影响正常对话',
                          style: text.labelLarge,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      IconButton(
                        tooltip: '清空临时对话',
                        visualDensity: VisualDensity.compact,
                        iconSize: 18,
                        onPressed: widget.turns.isEmpty && !widget.streaming
                            ? null
                            : widget.onClear,
                        icon: const Icon(Icons.delete_sweep_outlined),
                      ),
                      IconButton(
                        tooltip: '关闭并丢弃',
                        visualDensity: VisualDensity.compact,
                        iconSize: 18,
                        onPressed: widget.onClose,
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                  if (widget.error != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        widget.error!,
                        style: text.bodySmall?.copyWith(color: scheme.error),
                      ),
                    ),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 220),
                    child: widget.turns.isEmpty && !widget.streaming
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            child: Text(
                              '从当前完整上下文起笔的支线对话;内容不会进入聊天记录。',
                              style: text.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          )
                        : ListView(
                            controller: _scroll,
                            shrinkWrap: true,
                            children: [
                              for (final turn in widget.turns)
                                _BtwBubble(turn: turn),
                              // 生成中始终有动画:未吐字时跳点,吐字后闪烁光标,
                              // 让用户看得出「正在生成」而不是卡住。
                              if (widget.streaming)
                                _BtwGenerating(draft: draft),
                            ],
                          ),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('btw-input'),
                          controller: _input,
                          focusNode: _focus,
                          minLines: 1,
                          maxLines: 4,
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => _send(),
                          decoration: const InputDecoration(
                            isDense: true,
                            hintText: '临时说点什么(不会进入聊天记录)…',
                            border: OutlineInputBorder(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      IconButton.filled(
                        tooltip: widget.streaming ? '停止' : '发送',
                        onPressed: widget.streaming ? widget.onStop : _send,
                        icon: Icon(
                          widget.streaming
                              ? Icons.stop_rounded
                              : Icons.arrow_upward_rounded,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 临时对话的一轮:用户右对齐、助手左对齐的轻量气泡(不套聊天气泡的富文本)。
class _BtwBubble extends StatelessWidget {
  final ChatMessage turn;

  const _BtwBubble({required this.turn});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final isUser = turn.role == ChatRole.user;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Align(
        alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * 0.8,
          ),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: isUser
                  ? scheme.primaryContainer
                  : scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(12),
            ),
            child: SelectableText(
              turn.content,
              style: text.bodyMedium?.copyWith(
                color: isUser
                    ? scheme.onPrimaryContainer
                    : scheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 生成中的助手轮:未吐字时三颗错峰跳动的圆点,吐字后草稿末尾跟闪烁光标。
///
/// 动画只在本组件内跑(自带 controller),不重建面板其余部分。
class _BtwGenerating extends StatefulWidget {
  final String draft;

  const _BtwGenerating({required this.draft});

  @override
  State<_BtwGenerating> createState() => _BtwGeneratingState();
}

class _BtwGeneratingState extends State<_BtwGenerating>
    with TickerProviderStateMixin {
  late final AnimationController _dots = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat();

  late final AnimationController _caret = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 800),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _dots.dispose();
    _caret.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final hasDraft = widget.draft.trim().isNotEmpty;
    return Padding(
      key: const ValueKey('btw-generating'),
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Align(
        alignment: Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * 0.8,
          ),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(12),
            ),
            child: hasDraft
                ? AnimatedBuilder(
                    animation: _caret,
                    builder: (context, _) => SelectableText.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: widget.draft,
                            style: text.bodyMedium?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                          TextSpan(
                            text: '▍',
                            style: text.bodyMedium?.copyWith(
                              color: scheme.primary.withValues(
                                alpha: _caret.value,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < 3; i++)
                        AnimatedBuilder(
                          animation: _dots,
                          builder: (context, _) {
                            // 三颗圆点错峰起落:每颗占 1/3 周期,先升后降。
                            final phase = (_dots.value * 3 - i).clamp(0.0, 1.0);
                            final wave = phase < 0.5
                                ? phase * 2
                                : (1 - phase) * 2;
                            return Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 2.5,
                              ),
                              child: Transform.translate(
                                offset: Offset(0, -3 * wave),
                                child: Container(
                                  width: 6,
                                  height: 6,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: scheme.primary.withValues(
                                      alpha: 0.4 + 0.6 * wave,
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}
