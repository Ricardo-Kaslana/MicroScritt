/// 「获取模型」结果弹层:让用户勾选要从端点拉取到的模型目录中导入哪些。
///
/// 端点上报的只有模型 ID(与可选的上下文窗口);上下文容量是本地必填项,
/// 端点没给时按 0 占位,用户可在导入后用现有「编辑模型」补全 —— 弹层里
/// 对缺容量的条目给出可见提示,而不是替用户猜一个数字。
library;

import 'package:flutter/material.dart';
import '../backend/llm_model_catalog.dart';
import '../models/llm_provider.dart';
import 'common/sheet_header.dart';

/// 展示端点返回的模型并返回用户勾选要导入的条目;关闭/下滑返回 null。
///
/// [existingIds] 是当前表单里已有的模型 ID:已存在的条目置灰且不可勾选,
/// 避免同一模型在目录里出现两次。
class ModelCatalogSheet extends StatefulWidget {
  final List<LlmModelInfo> models;
  final Set<String> existingIds;

  const ModelCatalogSheet({
    super.key,
    required this.models,
    required this.existingIds,
  });

  @override
  State<ModelCatalogSheet> createState() => _ModelCatalogSheetState();
}

class _ModelCatalogSheetState extends State<ModelCatalogSheet> {
  late final Set<String> _selected;

  /// 可勾选的条目(排除已存在的模型 ID)。
  List<LlmModelInfo> get _importable => [
    for (final m in widget.models)
      if (!widget.existingIds.contains(m.id)) m,
  ];

  @override
  void initState() {
    super.initState();
    // 默认全选可导入项:拉取列表的目的通常就是一次性补齐目录。
    _selected = {for (final m in _importable) m.id};
  }

  void _toggle(String id) {
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  void _toggleAll() {
    setState(() {
      if (_selected.length == _importable.length) {
        _selected.clear();
      } else {
        _selected = {for (final m in _importable) m.id};
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final importable = _importable;
    final allSelected = importable.isNotEmpty && _selected.length == importable.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHeader(
            title: '获取到的模型(${widget.models.length})',
            actions: [
              TextButton(
                onPressed: importable.isEmpty ? null : _toggleAll,
                child: Text(allSelected ? '取消全选' : '全选'),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 10),
            child: Text(
              importable.isEmpty
                  ? '这些模型都已存在,没有可导入的新条目。'
                  : '勾选要加入模型目录的模型;上下文容量端点未提供时需导入后手动补全。',
              style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: widget.models.length,
              itemBuilder: (context, i) {
                final model = widget.models[i];
                final exists = widget.existingIds.contains(model.id);
                final checked = _selected.contains(model.id);
                final title = model.displayName.isEmpty
                    ? model.id
                    : model.displayName;
                return CheckboxListTile(
                  dense: true,
                  value: exists ? true : checked,
                  onChanged: exists ? null : (_) => _toggle(model.id),
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: exists
                        ? text.bodyMedium?.copyWith(color: scheme.outline)
                        : text.bodyMedium,
                  ),
                  subtitle: Text(
                    [
                      if (title != model.id) model.id,
                      if (exists) '已在目录中',
                      if (!exists && model.contextLength == null) '上下文容量待填',
                      if (model.contextLength != null)
                        '上下文 ${model.contextLength} tokens',
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodySmall?.copyWith(color: scheme.outline),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: _selected.isEmpty
                ? null
                : () => Navigator.pop(
                    context,
                    [
                      for (final m in importable)
                        if (_selected.contains(m.id))
                          LlmModelEntry(
                            id: 0,
                            providerId: 0,
                            modelId: m.id,
                            displayName: m.displayName.isEmpty
                                ? m.id
                                : m.displayName,
                            // 端点未上报上下文窗口时留 0 占位:导入后由用户在
                            // 模型编辑里补全,不在拉取阶段编造数字。
                            contextCapacity: m.contextLength ?? 0,
                          ),
                    ],
                  ),
            child: Text('导入 ${_selected.length} 个模型'),
          ),
        ],
      ),
    );
  }
}
