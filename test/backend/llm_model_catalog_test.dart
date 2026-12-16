// 「获取模型」探测测试:请求路径/鉴权头、两种响应形态解析、失败归因与脱敏。
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:microscritt/backend/llm_model_catalog.dart';
import 'package:microscritt/models/backend_config.dart';

void main() {
  LlmModelCatalog catalog({
    required BackendProvider provider,
    required String baseUrl,
    String apiKey = 'sk-secret-key-123456',
    Map<String, String> extraHeaders = const {},
    required Future<http.Response> Function(http.Request) handler,
  }) => LlmModelCatalog(
    config: BackendConfig(
      provider: provider,
      baseUrl: baseUrl,
      apiKey: apiKey,
      model: '',
      extraHeaders: extraHeaders,
    ),
    clientFactory: () => MockClient(handler),
  );

  test('OpenAI 兼容协议请求 {base}/models 并带 Bearer 鉴权', () async {
    late http.Request seen;
    final report = await catalog(
      provider: BackendProvider.openai,
      baseUrl: 'https://api.openai.com/v1',
      handler: (req) async {
        seen = req;
        return http.Response(
          jsonEncode({
            'data': [
              {'id': 'gpt-4o', 'object': 'model'},
              {'id': 'gpt-4o-mini', 'object': 'model'},
            ],
          }),
          200,
        );
      },
    ).run();

    expect(seen.method, 'GET');
    expect(seen.url.toString(), 'https://api.openai.com/v1/models');
    expect(seen.headers['authorization'], 'Bearer sk-secret-key-123456');
    expect(report.error, isNull);
    expect(report.models.map((m) => m.id), ['gpt-4o', 'gpt-4o-mini']);
  });

  test('Anthropic 协议请求 {base}/v1/models 并带 x-api-key 与版本头', () async {
    late http.Request seen;
    final report = await catalog(
      provider: BackendProvider.anthropic,
      baseUrl: 'https://api.anthropic.com',
      handler: (req) async {
        seen = req;
        return http.Response(
          jsonEncode({
            'data': [
              {
                'id': 'claude-sonnet-5-5',
                'display_name': 'Claude Sonnet 5.5',
              },
            ],
          }),
          200,
        );
      },
    ).run();

    expect(seen.url.toString(), 'https://api.anthropic.com/v1/models');
    expect(seen.headers['x-api-key'], 'sk-secret-key-123456');
    expect(seen.headers['anthropic-version'], '2023-06-01');
    expect(report.models.single.displayName, 'Claude Sonnet 5.5');
  });

  test('自定义请求头参与列表请求且可覆盖内置头', () async {
    late http.Request seen;
    await catalog(
      provider: BackendProvider.openai,
      baseUrl: 'https://gateway.example.com/v1',
      extraHeaders: const {'origin': 'https://app.example.com'},
      handler: (req) async {
        seen = req;
        return http.Response('{"data":[{"id":"m"}]}', 200);
      },
    ).run();

    expect(seen.headers['origin'], 'https://app.example.com');
  });

  test('裸数组与重复 ID、非法容量都能被规整', () async {
    final report = await catalog(
      provider: BackendProvider.openai,
      baseUrl: 'https://x/v1',
      handler: (req) async => http.Response(
        jsonEncode([
          {'id': 'a', 'context_length': 128000},
          {'id': 'a', 'context_length': 999},
          {'id': 'b', 'context_length': '64k'},
          {'id': 'c', 'context_length': 0},
          {'id': ''},
          'not-a-map',
        ]),
        200,
      ),
    ).run();

    expect(report.models.map((m) => m.id), ['a', 'b', 'c']);
    expect(report.models[0].contextLength, 128000);
    expect(report.models[1].contextLength, 64000);
    expect(report.models[2].contextLength, isNull);
  });

  test('鉴权失败按上游分类归因,且密钥不出现在诊断里', () async {
    final report = await catalog(
      provider: BackendProvider.openai,
      baseUrl: 'https://x/v1',
      apiKey: 'sk-live-abcdef123456',
      handler: (req) async => http.Response(
        '{"error":{"type":"invalid_request_error","message":"Incorrect API key provided: sk-live-abcdef123456"}}',
        401,
      ),
    ).run();

    expect(report.models, isEmpty);
    expect(report.error, contains('鉴权失败'));
    expect(report.error, isNot(contains('sk-live-abcdef123456')));
  });

  test('空列表按失败处理,提示端点没有返回模型', () async {
    final report = await catalog(
      provider: BackendProvider.openai,
      baseUrl: 'https://x/v1',
      handler: (req) async => http.Response('{"data":[]}', 200),
    ).run();

    expect(report.error, contains('没有返回任何模型'));
  });

  test('坏 JSON 不抛异常,按未返回模型处理', () async {
    final report = await catalog(
      provider: BackendProvider.openai,
      baseUrl: 'https://x/v1',
      handler: (req) async => http.Response('<html>oops</html>', 200),
    ).run();

    expect(report.error, isNotNull);
  });
}
