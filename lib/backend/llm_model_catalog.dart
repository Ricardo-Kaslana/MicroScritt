/// LLM 端点的「获取模型列表」探测。
///
/// 一次 `GET {base}/models`(OpenAI 兼容)或 `GET {base}/v1/models`
/// (Anthropic)请求,把服务端返回的模型标识归一成 [LlmModelInfo];失败
/// 复用上游故障分类(`classifyUpstreamFailure`)与脱敏(`redactSecrets`),
/// 与「测试连接」共用同一套归因口径。探测使用独立连接,不占用运行链路。
library;

import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import '../models/backend_config.dart';
import '../models/llm_units.dart';
import 'upstream_error.dart';

/// 服务端返回的一个模型条目(只含端点上报的字段,上下文容量等本地配置
/// 仍需用户补齐)。
class LlmModelInfo {
  /// 发送给 API 的模型标识。
  final String id;

  /// 端点上报的展示名;空时调用方回退 [id]。
  final String displayName;

  /// 端点上报的上下文窗口;端点未上报时为 null。
  final int? contextLength;

  const LlmModelInfo({
    required this.id,
    this.displayName = '',
    this.contextLength,
  });
}

/// 获取模型列表的结果:成功时 [models] 非空(端点返回空列表按失败处理),
/// 失败时 [error] 是面向 UI 的中文诊断(已脱敏)。
class LlmModelCatalogReport {
  final List<LlmModelInfo> models;
  final String? error;

  const LlmModelCatalogReport._({this.models = const [], this.error});

  const LlmModelCatalogReport.ok(List<LlmModelInfo> models)
    : this._(models: models);

  const LlmModelCatalogReport.failure(String error) : this._(error: error);
}

/// 一次模型目录探测。[config] 只用到 baseUrl / apiKey / protocol 与自定义
/// 请求头;模型字段不参与请求。
class LlmModelCatalog {
  final BackendConfig config;

  /// 独享 client 的工厂(生产为 null 时自建);探测结束时统一 close。
  final http.Client Function()? clientFactory;

  /// 单级护栏:设置页按钮,网络黑洞时不设防 UI 永远转圈。
  final Duration timeout;

  const LlmModelCatalog({
    required this.config,
    this.clientFactory,
    this.timeout = const Duration(seconds: 20),
  });

  /// 执行探测并返回报告;任何内部异常都归为失败结果,不向 UI 抛出。
  Future<LlmModelCatalogReport> run() async {
    final client = (clientFactory ?? http.Client.new)();
    try {
      final uri = Uri.parse(_modelsUri());
      final request = http.Request('GET', uri)
        ..headers.addAll({
          // 与各后端同款:自定义头在最后合并,可覆盖内置默认。
          if (config.provider == BackendProvider.anthropic)
            'x-api-key': config.apiKey
          else
            'authorization': 'Bearer ${config.apiKey}',
          if (config.provider == BackendProvider.anthropic)
            'anthropic-version': '2023-06-01',
          ...config.extraHeaders,
        });
      final response = await client
          .send(request)
          .timeout(timeout)
          .then(http.Response.fromStream);
      final body = response.body;
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final shape = extractUpstreamErrorShape(body);
        final kind = classifyUpstreamFailure(
          statusCode: response.statusCode,
          errorType: shape.type,
          body: shape.message ?? body,
        );
        return LlmModelCatalogReport.failure(
          '[${kind.label}] ${_redacted(shape.message ?? body)}\n'
          '建议:${kind.hint}',
        );
      }
      final models = _parse(body);
      if (models.isEmpty) {
        return const LlmModelCatalogReport.failure('连接成功,但端点没有返回任何模型。');
      }
      return LlmModelCatalogReport.ok(models);
    } on TimeoutException {
      return LlmModelCatalogReport.failure('获取超时:服务器长时间未响应。');
    } catch (e) {
      return LlmModelCatalogReport.failure(_redacted('网络错误:$e'));
    } finally {
      client.close();
    }
  }

  /// OpenAI 兼容:`{base}/models`;Anthropic:`{base}/v1/models`(后端自身
  /// 拼 `/v1/messages`,根地址不含 `/v1`,模型列表同理)。
  String _modelsUri() {
    final base = config.baseUrl.trim();
    final trimmed = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    return config.provider == BackendProvider.anthropic
        ? '$trimmed/v1/models'
        : '$trimmed/models';
  }

  String _redacted(String text) => redactSecrets(text, apiKey: config.apiKey);

  /// 解析两种形态:OpenAI `{"data":[{"id","object"...}]}`(也容忍裸数组)与
  /// Anthropic `{"data":[{"id","display_name","created_at"}]}`。未知形状返回
  /// 空列表 —— 由调用方按「端点未返回任何模型」处理,不做启发式猜测。
  static List<LlmModelInfo> _parse(String body) {
    Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return const [];
    }
    final list = decoded is Map ? decoded['data'] : decoded;
    if (list is! List) return const [];
    final out = <LlmModelInfo>[];
    final seen = <String>{};
    for (final entry in list) {
      final id = entry is Map ? entry['id'] : null;
      if (id is! String || id.isEmpty || !seen.add(id)) continue;
      final map = entry as Map;
      final name = map['display_name'];
      final context = map['context_length'] ?? map['max_context_length'];
      out.add(
        LlmModelInfo(
          id: id,
          displayName: name is String ? name : '',
          // 端点上报的上下文窗口:非正整数一律丢弃(部分网关给字符串/0)。
          contextLength: context is int && context > 0
              ? context
              : (context is String ? parseTokenShorthand(context) : null),
        ),
      );
    }
    return out;
  }
}
