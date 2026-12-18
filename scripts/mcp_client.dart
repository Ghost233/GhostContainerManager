/// Shared JSON-RPC client for the GCM acceptance and project script entries.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

const String kProtocolVersion = '2025-06-18';

class McpProtocolException extends StateError {
  McpProtocolException(super.message, {this.details});

  final Map<String, dynamic>? details;
}

class McpHttpException extends StateError {
  McpHttpException(this.statusCode, this.body) : super('HTTP $statusCode');

  final int statusCode;
  final String body;
}

class _Session {
  String? sessionId;
  String? protocolVersion;
  int nextId = 1;
}

/// One MCP channel: sends JSON-RPC requests, returns decoded result maps.
abstract class Channel {
  final session = _Session();

  /// Sends one request/notification; returns the decoded response body, or
  /// null for notifications. Throws on transport-level failure.
  Future<Map<String, dynamic>?> sendRaw(Map<String, dynamic> message);

  Future<Map<String, dynamic>> request(String method, [Object? params]) async {
    final id = session.nextId++;
    final body = await sendRaw(<String, dynamic>{
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': ?params,
    });
    if (body == null) {
      throw McpProtocolException('$method: expected a response, got none');
    }
    if (body['jsonrpc'] != '2.0') {
      throw McpProtocolException('$method: unexpected JSON-RPC envelope');
    }
    final error = body['error'];
    if (error is Map<String, dynamic> &&
        (body['id'] == id || (body.containsKey('id') && body['id'] == null)) &&
        !body.containsKey('result')) {
      throw McpProtocolException(
        '$method failed: ${jsonEncode(error)}',
        details: error,
      );
    }
    final result = body['result'];
    if (body['id'] != id ||
        body.containsKey('error') ||
        result is! Map<String, dynamic>) {
      throw McpProtocolException('$method: invalid JSON-RPC result');
    }
    return result;
  }

  Future<Map<String, dynamic>> initialize({
    String clientName = 'gcm-t5-acceptance',
  }) async {
    final result = await request('initialize', <String, dynamic>{
      'protocolVersion': kProtocolVersion,
      'capabilities': <String, dynamic>{},
      'clientInfo': <String, dynamic>{'name': clientName, 'version': '1.0.0'},
    });
    final version = result['protocolVersion'];
    if (version is! String || version.isEmpty) {
      throw McpProtocolException('initialize: missing protocolVersion');
    }
    session.protocolVersion = version;
    await sendRaw(<String, dynamic>{
      'jsonrpc': '2.0',
      'method': 'notifications/initialized',
    });
    return result;
  }

  Future<Map<String, dynamic>> callTool(
    String tool,
    Map<String, dynamic> arguments,
  ) => request('tools/call', <String, dynamic>{
    'name': 'gcm_call',
    'arguments': <String, dynamic>{'tool': tool, 'arguments': arguments},
  });

  Future<Map<String, dynamic>> callHelp(Map<String, dynamic> arguments) =>
      request('tools/call', {'name': 'gcm_help', 'arguments': arguments});

  /// structuredContent of a gcm_call result (throws when isError).
  Future<Map<String, dynamic>> callStructured(
    String tool,
    Map<String, dynamic> arguments,
  ) async {
    final result = await callTool(tool, arguments);
    if (result['isError'] == true) {
      throw StateError(
        '$tool returned isError: '
        '${jsonEncode(result['structuredContent'] ?? result['content'])}',
      );
    }
    return (result['structuredContent'] as Map).cast<String, dynamic>();
  }
}

class HttpChannel extends Channel {
  HttpChannel(int port) : this.at(Uri.http('127.0.0.1:$port', '/mcp'));

  HttpChannel.at(this.endpoint);

  final Uri endpoint;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10)
    ..findProxy = ((_) => 'DIRECT');

  Future<HttpClientRequest> _open(String method) async {
    final request = await _client.openUrl(method, endpoint);
    request.followRedirects = false;
    request.headers.set('accept', 'application/json, text/event-stream');
    final sessionId = session.sessionId;
    if (sessionId != null) request.headers.set('mcp-session-id', sessionId);
    final protocolVersion = session.protocolVersion;
    if (protocolVersion != null) {
      request.headers.set('mcp-protocol-version', protocolVersion);
    }
    return request;
  }

  @override
  Future<Map<String, dynamic>?> sendRaw(Map<String, dynamic> message) async {
    final request = await _open('POST');
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(message));
    final response = await request.close();
    final sessionHeader = response.headers.value('mcp-session-id');
    if (sessionHeader != null) session.sessionId = sessionHeader;
    final body = await utf8.decoder.bind(response).join();
    if (response.statusCode == 202) return null;
    final mime = response.headers.contentType?.mimeType;
    if (response.statusCode != 200) {
      if (mime == 'application/json' && message.containsKey('id')) {
        try {
          final decoded = jsonDecode(body);
          if (decoded case {
            'jsonrpc': '2.0',
            'error': Map<String, dynamic>(),
          }) {
            return Map<String, dynamic>.from(decoded);
          }
        } on FormatException {
          // Keep the HTTP response when the body has no JSON-RPC error.
        }
      }
      throw McpHttpException(response.statusCode, body);
    }
    if (mime == 'text/event-stream') {
      // Notifications (for example progress) have no request ID.
      // SSE events are delimited by blank lines; ignore empty priming `data:`.
      final dataLines = <String>[];
      Map<String, dynamic>? flushEvent() {
        if (dataLines.isEmpty) return null;
        final payload = dataLines.join('\n');
        dataLines.clear();
        if (payload.trim().isEmpty) return null;
        final event = _decodeObject(payload);
        if (event.containsKey('id') && event['id'] == message['id']) {
          return event;
        }
        return null;
      }

      for (final line in const LineSplitter().convert(body)) {
        if (line.isEmpty) {
          final matched = flushEvent();
          if (matched != null) return matched;
        } else if (line.startsWith('data:')) {
          var value = line.substring(5);
          if (value.startsWith(' ')) value = value.substring(1);
          dataLines.add(value);
        }
      }
      return flushEvent();
    }
    return body.trim().isEmpty ? null : _decodeObject(body);
  }

  Map<String, dynamic> _decodeObject(String payload) {
    final decoded = jsonDecode(payload);
    if (decoded is! Map<String, dynamic>) {
      throw McpProtocolException('Expected a JSON-RPC object');
    }
    return decoded;
  }

  Future<void> endSession() async {
    if (session.sessionId == null) return;
    const timeout = Duration(seconds: 3);
    final request = await _open('DELETE').timeout(timeout);
    final response = await request.close().timeout(timeout);
    await response.drain<void>().timeout(timeout);
  }

  void close({bool force = false}) => _client.close(force: force);
}

class StdioChannel extends Channel {
  StdioChannel({required this.port, required this.repo, required this.dartExe});

  final int port;
  final String repo;
  final String dartExe;

  Process? _process;
  final _rawPending = <int, Completer<Map<String, dynamic>?>>{};
  StreamSubscription<String>? _lines;

  /// Serializes stdin writes: a Process stdin sink rejects concurrent writes
  /// ("StreamSink is bound to a stream"), so concurrent callers queue up.
  Future<void> _writeChain = Future<void>.value();

  Future<void> _ensureStarted() async {
    if (_process != null) return;
    final process = await Process.start(dartExe, <String>[
      'lib/mcp/stdio_proxy.dart',
      '--port',
      '$port',
    ], workingDirectory: repo);
    _process = process;
    _lines = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          if (line.trim().isEmpty) return;
          final Map<String, dynamic> decoded;
          try {
            final parsed = jsonDecode(line);
            if (parsed is! Map<String, dynamic>) {
              throw const FormatException('Expected a JSON object');
            }
            decoded = parsed;
          } on Object catch (error) {
            if (_rawPending.isEmpty) {
              stderr.writeln('stdio proxy emitted invalid JSON: $error');
            } else {
              final pending = _rawPending.values.toList();
              _rawPending.clear();
              for (final completer in pending) {
                if (!completer.isCompleted) {
                  completer.completeError(
                    McpProtocolException(
                      'Invalid JSON from stdio proxy: $error',
                    ),
                  );
                }
              }
            }
            return;
          }
          final id = decoded['id'];
          final completer = id is int ? _rawPending.remove(id) : null;
          completer?.complete(decoded);
        });
    unawaited(process.stderr.drain<void>());
    unawaited(
      process.exitCode.then((code) {
        final pending = _rawPending.values.toList();
        _rawPending.clear();
        for (final completer in pending) {
          if (!completer.isCompleted) {
            completer.completeError(StateError('stdio proxy exited ($code)'));
          }
        }
      }),
    );
  }

  @override
  Future<Map<String, dynamic>?> sendRaw(Map<String, dynamic> message) async {
    await _ensureStarted();
    final id = message['id'];
    Completer<Map<String, dynamic>?>? completer;
    if (id is int) {
      completer = Completer<Map<String, dynamic>?>();
      _rawPending[id] = completer;
    }
    final process = _process!;
    _writeChain = _writeChain.then((_) async {
      process.stdin.writeln(jsonEncode(message));
      await process.stdin.flush();
    });
    try {
      await _writeChain;
    } on Object {
      if (id is int) _rawPending.remove(id);
      rethrow;
    }
    if (completer == null) return null; // notification
    return completer.future.timeout(
      const Duration(seconds: 30),
      onTimeout: () {
        _rawPending.remove(id);
        throw TimeoutException('stdio response timeout');
      },
    );
  }

  Future<void> close() async {
    final process = _process;
    _process = null;
    if (process != null) {
      try {
        await _writeChain.timeout(const Duration(seconds: 2));
      } on Object {
        // Ignore prior write failures while closing stdin.
      }
      try {
        await process.stdin.close().timeout(const Duration(seconds: 2));
      } on Object {
        // Proceed to wait/kill if stdin cannot be closed cleanly.
      }
      final exited = await process.exitCode
          .then((_) => true)
          .timeout(const Duration(seconds: 3), onTimeout: () => false);
      if (!exited) {
        process.kill();
        await process.exitCode.timeout(
          const Duration(seconds: 2),
          onTimeout: () => -1,
        );
      }
    }
    await _lines?.cancel();
    _lines = null;
  }
}
