/// One-shot JSON interface for project scripts calling the local GCM MCP server.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'mcp_client.dart';

const _usage =
    'Usage: dart scripts/gcm_mcp.dart --endpoint http://127.0.0.1:PORT/mcp '
    'help | call TOOL (stdin: {"arguments":{...}})';

final _endpointPattern = RegExp(r'^http://127\.0\.0\.1:([0-9]{1,5})/mcp$');

void _emit(String outcome, int status, Map<String, Object?> fields) {
  stdout.writeln(jsonEncode({'outcome': outcome, ...fields}));
  exitCode = status;
}

Future<void> main(List<String> args) async {
  final Uri endpoint;
  final String? tool;
  final Map<String, dynamic> arguments;
  try {
    if (args.length < 3 || args[0] != '--endpoint') {
      throw const FormatException(_usage);
    }
    final address = args[1];
    final match = _endpointPattern.firstMatch(address);
    final port = match == null ? 0 : int.parse(match.group(1)!);
    if (match?.end != address.length || port < 1 || port > 65535) {
      throw const FormatException('Expected http://127.0.0.1:PORT/mcp');
    }
    endpoint = Uri.http('127.0.0.1:$port', '/mcp');
    tool = switch (args) {
      [_, _, 'help'] => null,
      [_, _, 'call', final String name] when name.trim().isNotEmpty => name,
      _ => throw const FormatException(_usage),
    };
    final input = jsonDecode(await utf8.decoder.bind(stdin).join());
    if (input case {'arguments': final Map<String, dynamic> value}
        when input.length == 1) {
      arguments = value;
    } else {
      throw const FormatException('stdin must contain one arguments object');
    }
  } on FormatException catch (error) {
    _emit('input_error', 64, {
      'error': {'message': error.message},
    });
    return;
  } on IOException catch (error) {
    _emit('input_error', 64, {
      'error': {'message': error.toString()},
    });
    return;
  }

  final channel = HttpChannel.at(endpoint);
  try {
    await channel.initialize(clientName: 'gcm-project-script');
    final result = tool == null
        ? await channel.callHelp(arguments)
        : await channel.callTool(tool, arguments);
    final isError = result['isError'];
    final structured = result['structuredContent'];
    if (result['content'] is! List ||
        (isError != null && isError is! bool) ||
        (structured != null && structured is! Map<String, dynamic>)) {
      throw McpProtocolException('tools/call: invalid MCP tool result');
    }
    if (isError == true) {
      _emit('tool_error', 65, {'result': result});
      return;
    }

    final businessCode = structured is Map ? structured['exitCode'] : null;
    final failed = businessCode is int && businessCode != 0;
    final status = failed
        ? (businessCode > 0 && businessCode <= 255 ? businessCode : 1)
        : 0;
    _emit(failed ? 'business_exit' : 'success', status, {
      'result': result,
      if (businessCode is int) 'businessExitCode': businessCode,
    });
  } on McpProtocolException catch (error) {
    _emit('protocol_error', 70, {
      'error': error.details ?? {'message': error.message},
    });
  } on FormatException {
    _emit('protocol_error', 70, {
      'error': {'message': 'MCP response is not valid UTF-8 JSON'},
    });
  } on McpHttpException catch (error) {
    _emit('transport_error', 69, {
      'error': {
        'message': error.message,
        'httpStatus': error.statusCode,
        'body': error.body,
      },
    });
  } on IOException catch (error) {
    _emit('transport_error', 69, {
      'error': {'message': error.toString()},
    });
  } finally {
    try {
      await channel.endSession();
    } on IOException catch (error) {
      stderr.writeln('MCP session close: $error');
    } on TimeoutException catch (error) {
      stderr.writeln('MCP session close: $error');
    } finally {
      channel.close(force: true);
    }
  }
}
