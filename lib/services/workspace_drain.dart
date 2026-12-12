import 'dart:convert';
import 'dart:io';

Uri? workspaceDrainUri(String? url) {
  final uri = url == null ? null : Uri.tryParse(url);
  return uri != null &&
          uri.scheme == 'http' &&
          uri.host == '127.0.0.1' &&
          uri.hasPort &&
          uri.userInfo.isEmpty &&
          !uri.hasFragment &&
          !uri.hasQuery
      ? uri
      : null;
}

Future<bool> readWorkspaceDrain(
  Uri uri,
  Map<String, String> identity, {
  bool initiate = false,
  bool requireDrained = false,
  bool requireTaskEnd = false,
  bool Function()? beforePost,
  void Function()? onPost,
}) async {
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 2)
    ..findProxy = (_) => 'DIRECT';
  try {
    Future<Map?> read([bool post = false]) async {
      final request = await client.openUrl(post ? 'POST' : 'GET', uri);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      if (post) {
        if (beforePost?.call() == false) {
          request.abort();
          await request.done.then<void>((_) {}, onError: (Object _) {});
          return null;
        }
        onPost?.call();
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode({'action': 'drainForRelease', ...identity}));
      }
      final response = await request.close();
      if (response.statusCode != HttpStatus.ok) return null;
      final data = <int>[];
      await for (final chunk in response) {
        if (data.length + chunk.length > 8192) return null;
        data.addAll(chunk);
      }
      final payload = jsonDecode(utf8.decode(data));
      final proof = payload is Map ? payload['workspaceRelease'] : null;
      return proof is Map &&
              identity.entries.every(
                (entry) => proof[entry.key] == entry.value,
              ) &&
              proof['exclusive'] == true
          ? proof
          : null;
    }

    return await (() async {
      var proof = await read();
      if (proof == null) return false;
      bool drained(Map? proof) =>
          proof?['admissionClosed'] == true && proof?['inFlight'] == 0;
      if (requireTaskEnd) {
        return drained(proof) &&
            proof['taskEnded'] == true &&
            proof['rebuildable'] == true;
      }
      if (drained(proof)) return true;
      if (requireDrained) return false;
      if (!initiate) return proof['canDrain'] == true;
      if (proof['canDrain'] != true || await read(true) == null) return false;
      for (var attempt = 0; attempt < 20; attempt++) {
        proof = await read();
        if (proof == null) return false;
        if (drained(proof)) return true;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      return false;
    })().timeout(const Duration(seconds: 6));
  } on Object {
    return false;
  } finally {
    client.close(force: true);
  }
}
