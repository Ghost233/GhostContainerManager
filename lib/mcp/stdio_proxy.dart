/// stdio thin-proxy helper for the in-app MCP server.
///
/// MCP clients that only speak stdio spawn this helper; it forwards
/// newline-delimited JSON-RPC between stdin/stdout and the app's Streamable
/// HTTP endpoint on 127.0.0.1 (default port 35731 or discovered via
/// `mcp-endpoint.json`). It holds no business logic: session-id propagation,
/// streaming SSE unwrapping, concurrent request dispatch, and clean shutdown.
///
/// Run with: `dart run lib/mcp/stdio_proxy.dart [--port N] [--endpoint-file PATH]`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

const int defaultMcpPort = 35731;

/// Default location of the endpoint discovery file written by GCM.
File defaultMcpEndpointFile({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  final home = env['HOME'] ?? '';
  return File(
    '$home/Library/Application Support/com.ghost233.ghostcontainermanager/mcp-endpoint.json',
  );
}

/// Resolves the target MCP endpoint URI from CLI args, environment, or
/// the endpoint discovery file, falling back to `http://127.0.0.1:35731/mcp`.
Uri resolveMcpEndpoint(
  List<String> args, {
  Map<String, String>? environment,
  File? defaultEndpointFile,
}) {
  final env = environment ?? Platform.environment;
  int? cliPort;
  String? endpointFilePath;
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--port' && i + 1 < args.length) {
      final parsed = int.tryParse(args[i + 1]);
      if (parsed == null || parsed < 1 || parsed > 65535) {
        throw FormatException('Invalid --port value: ${args[i + 1]}');
      }
      cliPort = parsed;
      i++;
    } else if (args[i] == '--endpoint-file' && i + 1 < args.length) {
      endpointFilePath = args[i + 1];
      i++;
    }
  }
  if (cliPort != null) {
    return Uri.parse('http://127.0.0.1:$cliPort/mcp');
  }

  final file = endpointFilePath != null
      ? File(endpointFilePath)
      : (defaultEndpointFile ?? defaultMcpEndpointFile(environment: env));

  if (endpointFilePath != null || file.existsSync()) {
    final discovered = _readEndpointFromFile(
      file,
      required: endpointFilePath != null,
    );
    if (discovered != null) return discovered;
  }

  final envPortRaw = env['GCM_MCP_PORT'];
  if (envPortRaw != null && envPortRaw.isNotEmpty) {
    final envPort = int.tryParse(envPortRaw);
    if (envPort != null && envPort >= 1 && envPort <= 65535) {
      return Uri.parse('http://127.0.0.1:$envPort/mcp');
    }
  }

  return Uri.parse('http://127.0.0.1:$defaultMcpPort/mcp');
}

Uri? _readEndpointFromFile(File file, {required bool required}) {
  try {
    if (!file.existsSync()) {
      if (required) {
        throw FileSystemException('Endpoint file not found', file.path);
      }
      return null;
    }
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! Map) return null;
    final url = decoded['url'];
    if (url is String && url.isNotEmpty) {
      return Uri.parse(url);
    }
    final port = decoded['port'];
    if (port is int && port >= 1 && port <= 65535) {
      return Uri.parse('http://127.0.0.1:$port/mcp');
    }
    return null;
  } on Object {
    if (required) rethrow;
    return null;
  }
}

Future<void> main(List<String> args) async {
  final endpoint = resolveMcpEndpoint(args);
  final proxy = McpStdioProxy(endpoint: endpoint);
  await proxy.run();
}

/// Forwards newline-delimited JSON-RPC (stdin) to the Streamable HTTP MCP
/// endpoint and writes responses/notifications back (stdout), one JSON object
/// per line.
class McpStdioProxy {
  McpStdioProxy({int? port, Uri? endpoint, HttpClient? client})
    : endpoint =
          endpoint ??
          Uri.parse('http://127.0.0.1:${port ?? defaultMcpPort}/mcp'),
      _client = client ?? _createDefaultClient();

  static HttpClient _createDefaultClient() {
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionTimeout = const Duration(seconds: 10);
    return client;
  }

  final Uri endpoint;
  final HttpClient _client;
  String? _sessionId;
  String? _protocolVersion;
  bool _closed = false;

  int get port => endpoint.port;

  /// Reads newline-delimited JSON-RPC from [input] (default `stdin`),
  /// dispatches requests concurrently, writes every response and SSE
  /// notification to [output] (default `stdout`), and closes the HTTP session
  /// on EOF.
  Future<void> run({
    Stream<List<int>>? input,
    void Function(String line)? onLine,
  }) async {
    final void Function(String) emit = onLine ?? (line) => stdout.writeln(line);
    final lines = utf8.decoder
        .bind(input ?? stdin)
        .transform(const LineSplitter());
    final inFlight = <Future<void>>{};

    await for (final line in lines) {
      if (line.trim().isEmpty) continue;
      late final Future<void> task;
      task = _forwardStreaming(line, emit: emit).whenComplete(() {
        inFlight.remove(task);
      });
      inFlight.add(task);
    }

    await Future.wait(inFlight);
    await close();
  }

  /// Forwards one JSON-RPC message line; returns the final response line, or
  /// null for notifications (HTTP 202).
  Future<String?> forward(String line) async {
    String? last;
    await _forwardStreaming(line, emit: (payload) => last = payload);
    return last;
  }

  Future<void> _forwardStreaming(
    String line, {
    required void Function(String payload) emit,
  }) async {
    final requestId = _extractRequestId(line);
    try {
      final request = await _client.postUrl(endpoint);
      request.followRedirects = false;
      request.headers
        ..contentType = ContentType.json
        ..set('accept', 'application/json, text/event-stream');
      if (_sessionId != null) {
        request.headers.set('mcp-session-id', _sessionId!);
      }
      if (_protocolVersion != null) {
        request.headers.set('mcp-protocol-version', _protocolVersion!);
      }
      request.add(utf8.encode(line));
      final response = await request.close();

      final session = response.headers.value('mcp-session-id');
      if (session != null) _sessionId = session;

      if (response.statusCode == 202) {
        await response.drain<void>();
        return;
      }

      if (response.statusCode != 200) {
        final body = await utf8.decoder.bind(response).join();
        emit(
          _jsonRpcError(
            id: requestId,
            code: -32000,
            message: 'MCP HTTP ${response.statusCode}: $body',
          ),
        );
        return;
      }

      final contentType = response.headers.contentType?.mimeType ?? '';
      if (contentType == 'text/event-stream') {
        await _consumeSse(
          response,
          onEvent: (payload) {
            _trackProtocolVersion(payload);
            emit(payload);
          },
        );
        return;
      }

      final body = (await utf8.decoder.bind(response).join()).trim();
      if (body.isEmpty) return;
      _trackProtocolVersion(body);
      emit(body);
    } on SocketException catch (error) {
      if (requestId == null) return;
      emit(
        _jsonRpcError(
          id: requestId,
          code: -32000,
          message:
              '无法连接到 GCM MCP 服务 ($endpoint)：${error.message}。'
              '请确认 Ghost Container Manager 已启动。',
        ),
      );
    } on HttpException catch (error) {
      if (requestId == null) return;
      emit(
        _jsonRpcError(
          id: requestId,
          code: -32000,
          message: 'MCP HTTP 连接中断 ($endpoint)：${error.message}',
        ),
      );
    } on TimeoutException catch (error) {
      if (requestId == null) return;
      emit(
        _jsonRpcError(
          id: requestId,
          code: -32000,
          message: 'MCP HTTP 请求超时 ($endpoint)：${error.message ?? 'timeout'}',
        ),
      );
    }
  }

  /// Sends `DELETE` to terminate the active HTTP session (if any) and closes
  /// the underlying HTTP client.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final sessionId = _sessionId;
    _sessionId = null;
    if (sessionId != null) {
      try {
        final request = await _client.deleteUrl(endpoint);
        request.followRedirects = false;
        request.headers.set('mcp-session-id', sessionId);
        if (_protocolVersion != null) {
          request.headers.set('mcp-protocol-version', _protocolVersion!);
        }
        final response = await request.close().timeout(
          const Duration(seconds: 2),
        );
        await response.drain<void>();
      } on Object {
        // Best-effort session cleanup on EOF.
      }
    }
    _client.close(force: true);
  }

  Future<void> _consumeSse(
    HttpClientResponse response, {
    required void Function(String payload) onEvent,
  }) async {
    final dataLines = <String>[];
    void flushEvent() {
      if (dataLines.isEmpty) return;
      final payload = dataLines.join('\n').trim();
      dataLines.clear();
      if (payload.isNotEmpty) onEvent(payload);
    }

    await for (final line
        in utf8.decoder.bind(response).transform(const LineSplitter())) {
      if (line.isEmpty) {
        flushEvent();
      } else if (line.startsWith('data:')) {
        var value = line.substring(5);
        if (value.startsWith(' ')) value = value.substring(1);
        dataLines.add(value);
      }
    }
    flushEvent();
  }

  void _trackProtocolVersion(String payload) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map && decoded['result'] is Map) {
        final negotiated =
            (decoded['result'] as Map)['protocolVersion'] as String?;
        if (negotiated != null) _protocolVersion = negotiated;
      }
    } on FormatException {
      // Forward the payload verbatim; validation is the client's job.
    }
  }

  Object? _extractRequestId(String line) {
    try {
      final decoded = jsonDecode(line);
      if (decoded is Map && decoded.containsKey('id')) {
        return decoded['id'];
      }
    } on FormatException {
      // Ignore malformed JSON here; server will reject it.
    }
    return null;
  }

  String _jsonRpcError({
    required Object? id,
    required int code,
    required String message,
  }) => jsonEncode(<String, Object?>{
    'jsonrpc': '2.0',
    'id': id,
    'error': <String, Object?>{'code': code, 'message': message},
  });
}
