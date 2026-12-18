/// stdio thin-proxy helper for the in-app MCP server.
///
/// MCP clients that only speak stdio spawn this helper; it forwards
/// newline-delimited JSON-RPC between stdin/stdout and the app's Streamable
/// HTTP endpoint on 127.0.0.1 (default port 35731 or discovered via
/// `mcp-endpoint.json`). It holds no business logic: session-id propagation,
/// initialize serialization, single-shot session recovery, streaming SSE
/// unwrapping, concurrent request dispatch, and clean shutdown.
///
/// Run with: `dart run lib/mcp/stdio_proxy.dart [--port N] [--endpoint-file PATH]`.
library;

// Public named parameters keep their names; the initializing-formals lint
// does not match our private field convention (same as mcp_server.dart).
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';

const int defaultMcpPort = 35731;
const Duration _defaultEofGraceTimeout = Duration(seconds: 2);
const Duration _closeStepTimeout = Duration(seconds: 2);
const Utf8Decoder _lenientUtf8Decoder = Utf8Decoder(allowMalformed: true);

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
  bool Function(int processId)? isPidAlive,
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
      isPidAlive: isPidAlive ?? _defaultIsPidAlive,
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

Uri? _readEndpointFromFile(
  File file, {
  required bool required,
  required bool Function(int processId) isPidAlive,
}) {
  try {
    if (!file.existsSync()) {
      if (required) {
        throw FileSystemException('Endpoint file not found', file.path);
      }
      return null;
    }
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! Map) {
      if (required) {
        throw FormatException('Invalid endpoint file JSON: ${file.path}');
      }
      return null;
    }
    final rawPid = decoded['pid'];
    if (rawPid is int && rawPid > 0 && !isPidAlive(rawPid)) {
      return null;
    }
    final url = decoded['url'];
    if (url is String && url.isNotEmpty) {
      final parsed = Uri.tryParse(url);
      if (parsed == null || !_isAllowedLoopbackEndpoint(parsed)) {
        if (required) {
          throw FormatException(
            'Invalid MCP endpoint URL in ${file.path}: must be an http loopback URL',
          );
        }
        return null;
      }
      return parsed;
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

bool _isAllowedLoopbackEndpoint(Uri uri) {
  if (uri.scheme != 'http') return false;
  if (uri.userInfo.isNotEmpty) return false;
  final host = uri.host.toLowerCase();
  if (host != '127.0.0.1' && host != 'localhost' && host != '::1') {
    return false;
  }
  if (uri.hasPort && (uri.port < 1 || uri.port > 65535)) return false;
  return true;
}

bool _defaultIsPidAlive(int processId) {
  if (processId <= 0) return false;
  if (processId == pid) return true;
  try {
    final result = Process.runSync('/bin/kill', <String>[
      '-0',
      '$processId',
    ], runInShell: false);
    if (result.exitCode == 0) return true;
    final stderrText = '${result.stderr}'.toLowerCase();
    if (stderrText.contains('operation not permitted')) return true;
    return false;
  } on Object {
    return true;
  }
}

Future<void> main(List<String> args) async {
  Uri resolve() => resolveMcpEndpoint(args);
  final proxy = McpStdioProxy(endpoint: resolve(), resolveEndpoint: resolve);
  await proxy.run();
}

/// Forwards newline-delimited JSON-RPC (stdin) to the Streamable HTTP MCP
/// endpoint and writes responses/notifications back (stdout), one JSON object
/// per line.
class McpStdioProxy {
  McpStdioProxy({
    int? port,
    Uri? endpoint,
    HttpClient? client,
    Uri Function()? resolveEndpoint,
    Duration eofGraceTimeout = _defaultEofGraceTimeout,
  }) : _endpoint =
           endpoint ??
           Uri.parse('http://127.0.0.1:${port ?? defaultMcpPort}/mcp'),
       _client = client ?? _createDefaultClient(),
       _resolveEndpoint = resolveEndpoint,
       _eofGraceTimeout = eofGraceTimeout;

  static HttpClient _createDefaultClient() {
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionTimeout = const Duration(seconds: 10);
    return client;
  }

  Uri _endpoint;
  final HttpClient _client;
  final Uri Function()? _resolveEndpoint;
  final Duration _eofGraceTimeout;
  final Set<HttpClientRequest> _activeRequests = <HttpClientRequest>{};

  String? _sessionId;
  String? _protocolVersion;
  bool _hadSession = false;
  int _sessionGeneration = 0;
  String? _cachedInitializeLine;
  String? _cachedInitializedNotificationLine;
  Future<void>? _pendingInit;
  Future<bool>? _recoveryFuture;
  bool _aborting = false;
  bool _closed = false;

  Uri get endpoint => _endpoint;

  int get port => _endpoint.port;

  /// Reads newline-delimited JSON-RPC from [input] (default `stdin`),
  /// dispatches requests concurrently (after initial `initialize` completes),
  /// writes every response and SSE notification to [output] (default `stdout`),
  /// and closes the HTTP session on EOF.
  Future<void> run({
    Stream<List<int>>? input,
    void Function(String line)? onLine,
  }) async {
    final void Function(String) emit = onLine ?? (line) => stdout.writeln(line);
    final lines = _lenientUtf8Decoder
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

    if (inFlight.isNotEmpty) {
      try {
        await Future.wait(inFlight.toList(growable: false))
            .timeout(_eofGraceTimeout);
      } on TimeoutException {
        _abortInFlightRequests();
        await Future.wait(inFlight.toList(growable: false)).timeout(
          const Duration(milliseconds: 200),
          onTimeout: () => const <void>[],
        );
      }
    }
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
  }) {
    final method = _extractMethod(line);
    final isInitialize = method == 'initialize';
    final isInitializedNotification = method == 'notifications/initialized';
    final previousGate = _pendingInit;
    Completer<void>? ownGate;
    if (isInitialize || (isInitializedNotification && previousGate != null)) {
      ownGate = Completer<void>();
      _pendingInit = ownGate.future;
    }

    Future<void> execute() async {
      try {
        if (previousGate != null) {
          await previousGate;
        }
        if (_aborting || _closed) return;
        await _forwardWithRecovery(
          line,
          emit: emit,
          isInitialize: isInitialize,
          isInitializedNotification: isInitializedNotification,
          allowRecovery: true,
        );
      } finally {
        if (ownGate != null) {
          if (!ownGate.isCompleted) ownGate.complete();
          if (identical(_pendingInit, ownGate.future)) {
            _pendingInit = null;
          }
        }
      }
    }

    return execute();
  }

  Future<void> _forwardWithRecovery(
    String line, {
    required void Function(String payload) emit,
    required bool isInitialize,
    required bool isInitializedNotification,
    required bool allowRecovery,
  }) async {
    final requestId = _extractRequestId(line);
    if (isInitialize) {
      _cachedInitializeLine = line;
    }
    final generationBefore = _sessionGeneration;
    final outcome = await _sendOnce(
      line,
      emit: emit,
      trackProtocolVersion: true,
      suppressErrorEmit:
          allowRecovery && !isInitialize && _canAttemptRecovery(),
    );

    if (outcome.succeeded) {
      if (isInitialize) {
        _hadSession = true;
        _sessionGeneration++;
      } else if (isInitializedNotification) {
        _cachedInitializedNotificationLine = line;
      }
      return;
    }

    if (allowRecovery &&
        !isInitialize &&
        !_aborting &&
        !_closed &&
        outcome.recoverable &&
        _canAttemptRecovery()) {
      final recovered = await _recoverSession(generationBefore);
      if (recovered && !_aborting && !_closed) {
        await _forwardWithRecovery(
          line,
          emit: emit,
          isInitialize: false,
          isInitializedNotification: isInitializedNotification,
          allowRecovery: false,
        );
        return;
      }
    }

    final errorMessage = outcome.deferredErrorMessage;
    if (errorMessage != null && requestId != null && !_aborting && !_closed) {
      _emitNormalized(
        emit,
        _jsonRpcError(id: requestId, code: -32000, message: errorMessage),
      );
    }
  }

  bool _canAttemptRecovery() => _hadSession && _cachedInitializeLine != null;

  Future<bool> _recoverSession(int failedGeneration) async {
    if (_aborting || _closed) return false;
    if (_sessionGeneration != failedGeneration) return true;
    final existing = _recoveryFuture;
    if (existing != null) return existing;

    final initLine = _cachedInitializeLine;
    if (initLine == null) return false;

    final future = () async {
      try {
        _sessionId = null;
        _protocolVersion = null;
        final resolver = _resolveEndpoint;
        if (resolver != null) {
          try {
            _endpoint = resolver();
          } on Object {
            // Keep current endpoint if re-resolution fails transiently.
          }
        }
        final initOutcome = await _sendOnce(
          initLine,
          emit: null,
          trackProtocolVersion: true,
          suppressErrorEmit: true,
        );
        if (!initOutcome.succeeded) return false;
        _hadSession = true;

        final notifLine = _cachedInitializedNotificationLine;
        if (notifLine != null) {
          final notifOutcome = await _sendOnce(
            notifLine,
            emit: null,
            trackProtocolVersion: false,
            suppressErrorEmit: true,
          );
          if (!notifOutcome.succeeded) return false;
        }
        _sessionGeneration++;
        return true;
      } on Object {
        return false;
      } finally {
        _recoveryFuture = null;
      }
    }();
    _recoveryFuture = future;
    return future;
  }

  Future<_SendOutcome> _sendOnce(
    String line, {
    required void Function(String payload)? emit,
    required bool trackProtocolVersion,
    required bool suppressErrorEmit,
  }) async {
    final requestId = _extractRequestId(line);
    final mutating = _isPotentiallyMutatingToolCall(line);
    var responseStarted = false;
    HttpClientRequest? request;
    void maybeEmitError(String message) {
      if (emit == null || requestId == null || _aborting || _closed) return;
      _emitNormalized(
        emit,
        _jsonRpcError(id: requestId, code: -32000, message: message),
      );
    }

    try {
      if (_aborting || _closed) return const _SendOutcome.failed();
      request = await _client.postUrl(_endpoint);
      if (_aborting || _closed) {
        request.abort();
        return const _SendOutcome.failed();
      }
      _activeRequests.add(request);
      request.followRedirects = false;
      request.headers
        ..contentType = ContentType.json
        ..set('accept', 'application/json, text/event-stream');
      final sessionId = _sessionId;
      if (sessionId != null) {
        request.headers.set('mcp-session-id', sessionId);
      }
      final protocolVersion = _protocolVersion;
      if (protocolVersion != null) {
        request.headers.set('mcp-protocol-version', protocolVersion);
      }
      request.add(utf8.encode(line));
      final response = await request.close();
      responseStarted = true;

      final sessionValues = response.headers['mcp-session-id'];
      if (sessionValues != null && sessionValues.isNotEmpty) {
        final session = sessionValues.first;
        if (session.isNotEmpty) {
          _sessionId = session;
          _hadSession = true;
        }
      }

      if (response.statusCode == HttpStatus.accepted) {
        await response.drain<void>();
        return const _SendOutcome.ok();
      }

      if (response.statusCode != HttpStatus.ok) {
        final body = await _lenientUtf8Decoder.bind(response).join();
        final message = 'MCP HTTP ${response.statusCode}: $body';
        final recoverable = _isRecoverableHttpFailure(
          response.statusCode,
          body,
        );
        if (suppressErrorEmit && recoverable) {
          return _SendOutcome.recoverableFailure(message);
        }
        maybeEmitError(message);
        return const _SendOutcome.failed();
      }

      final contentType = response.headers.contentType?.mimeType ?? '';
      if (contentType == 'text/event-stream') {
        await _consumeSse(
          response,
          onEvent: (payload) {
            if (trackProtocolVersion) _trackProtocolVersion(payload);
            if (emit != null && !_aborting && !_closed) {
              _emitNormalized(emit, payload);
            }
          },
        );
        return const _SendOutcome.ok();
      }

      final body = (await _lenientUtf8Decoder.bind(response).join()).trim();
      if (body.isEmpty) return const _SendOutcome.ok();
      if (trackProtocolVersion) _trackProtocolVersion(body);
      if (emit != null && !_aborting && !_closed) {
        _emitNormalized(emit, body);
      }
      return const _SendOutcome.ok();
    } on SocketException catch (error) {
      final message =
          '无法连接到 GCM MCP 服务 ($_endpoint)：${error.message}。'
          '请确认 Ghost Container Manager 已启动。';
      final recoverable =
          !responseStarted &&
          (_isConnectionRefused(error) ||
              (!mutating && _isConnectionResetOrPipe(error)));
      if (suppressErrorEmit && recoverable) {
        return _SendOutcome.recoverableFailure(message);
      }
      maybeEmitError(message);
      return const _SendOutcome.failed();
    } on HttpException catch (error) {
      final message = 'MCP HTTP 连接中断 ($_endpoint)：${error.message}';
      final recoverable =
          !responseStarted && !mutating && _isStaleKeepAliveFailure(error);
      if (suppressErrorEmit && recoverable) {
        return _SendOutcome.recoverableFailure(message);
      }
      maybeEmitError(message);
      return const _SendOutcome.failed();
    } on TimeoutException catch (error) {
      maybeEmitError(
        'MCP HTTP 请求超时 ($_endpoint)：${error.message ?? 'timeout'}',
      );
      return const _SendOutcome.failed();
    } on FormatException catch (error) {
      maybeEmitError('MCP HTTP 响应格式错误 ($_endpoint)：${error.message}');
      return const _SendOutcome.failed();
    } on TypeError catch (error) {
      maybeEmitError('MCP HTTP 响应类型错误 ($_endpoint)：$error');
      return const _SendOutcome.failed();
    } finally {
      if (request != null) {
        _activeRequests.remove(request);
      }
    }
  }

  void _abortInFlightRequests() {
    _aborting = true;
    final pending = _activeRequests.toList(growable: false);
    _activeRequests.clear();
    for (final request in pending) {
      try {
        request.abort();
      } on Object {
        // Ignore already-completed or aborted requests.
      }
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
        final request = await _client
            .deleteUrl(_endpoint)
            .timeout(_closeStepTimeout);
        request.followRedirects = false;
        request.headers.set('mcp-session-id', sessionId);
        if (_protocolVersion != null) {
          request.headers.set('mcp-protocol-version', _protocolVersion!);
        }
        final response = await request.close().timeout(_closeStepTimeout);
        await response.drain<void>().timeout(_closeStepTimeout);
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
        in _lenientUtf8Decoder.bind(response).transform(const LineSplitter())) {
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

  static void _emitNormalized(
    void Function(String payload) emit,
    String payload,
  ) {
    final normalized = _normalizeSingleLine(payload);
    if (normalized.isNotEmpty) emit(normalized);
  }

  static String _normalizeSingleLine(String payload) {
    final trimmed = payload.trim();
    if (trimmed.isEmpty) return '';
    try {
      return jsonEncode(jsonDecode(trimmed));
    } on Object {
      return trimmed.replaceAll('\r', ' ').replaceAll('\n', ' ');
    }
  }

  static bool _isPotentiallyMutatingToolCall(String line) {
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map) return true;
      if (decoded['method'] != 'tools/call') return false;
      final params = decoded['params'];
      if (params is! Map) return true;
      final name = params['name'];
      return name != 'gcm_help' && name != 'gcm_query';
    } on Object {
      return true;
    }
  }

  static bool _isRecoverableHttpFailure(int statusCode, String body) {
    if (statusCode == HttpStatus.notFound) return true;
    if (statusCode == HttpStatus.badRequest) {
      final lower = body.toLowerCase();
      return lower.contains('session id') ||
          lower.contains('no valid session') ||
          lower.contains('missing session') ||
          lower.contains('mcp-session-id');
    }
    return false;
  }

  static bool _isConnectionRefused(SocketException error) {
    final code = error.osError?.errorCode;
    if (code == 61 || code == 111) return true;
    final message = error.message.toLowerCase();
    final osMessage = error.osError?.message.toLowerCase() ?? '';
    return message.contains('connection refused') ||
        osMessage.contains('connection refused');
  }

  static bool _isConnectionResetOrPipe(SocketException error) {
    final code = error.osError?.errorCode;
    if (code == 32 || code == 54 || code == 104) return true;
    final message = error.message.toLowerCase();
    final osMessage = error.osError?.message.toLowerCase() ?? '';
    return message.contains('connection reset') ||
        osMessage.contains('connection reset') ||
        message.contains('broken pipe') ||
        osMessage.contains('broken pipe');
  }

  static bool _isStaleKeepAliveFailure(HttpException error) {
    return error.message.toLowerCase().contains(
      'connection closed before full header was received',
    );
  }

  void _trackProtocolVersion(String payload) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map) {
        final result = decoded['result'];
        if (result is Map) {
          final negotiated = result['protocolVersion'];
          if (negotiated is String && negotiated.isNotEmpty) {
            _protocolVersion = negotiated;
          }
        }
      }
    } on Object {
      // Forward the payload verbatim; validation is the client's job.
    }
  }

  String? _extractMethod(String line) {
    try {
      final decoded = jsonDecode(line);
      if (decoded is Map) {
        final method = decoded['method'];
        if (method is String) return method;
      }
    } on Object {
      // Ignore malformed JSON here; server will reject it.
    }
    return null;
  }

  Object? _extractRequestId(String line) {
    try {
      final decoded = jsonDecode(line);
      if (decoded is Map && decoded.containsKey('id')) {
        return decoded['id'];
      }
    } on Object {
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

class _SendOutcome {
  const _SendOutcome._({
    required this.succeeded,
    required this.recoverable,
    this.deferredErrorMessage,
  });

  const _SendOutcome.ok() : this._(succeeded: true, recoverable: false);

  const _SendOutcome.failed() : this._(succeeded: false, recoverable: false);

  const _SendOutcome.recoverableFailure(String message)
    : this._(
        succeeded: false,
        recoverable: true,
        deferredErrorMessage: message,
      );

  final bool succeeded;
  final bool recoverable;
  final String? deferredErrorMessage;
}
