import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'errors.dart';
import 'kubernetes_service.dart';

/// Reads the active kubeconfig locally and opens a direct, verified connection.
/// Only endpoints with positive local-runtime evidence are eligible.
class LocalKubernetes {
  const LocalKubernetes({this.kubeconfigPath});

  final String? kubeconfigPath;

  static const _timeout = Duration(seconds: 12);
  static const _unverified = GcmException(
    GcmErrorCode.runtimeUnavailable,
    '无法核实当前 Kubernetes 目标在本机运行。',
    hint: '请选择当前 Mac 上由 OrbStack 提供的 Kubernetes context，再刷新。',
  );

  Future<KubernetesReadSession> open() async {
    final kubectl = await _findKubectl();
    final result = await _readConfig(kubectl, kubeconfigPath);
    if (result.exitCode != 0) {
      throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        '无法读取当前 Kubernetes context。',
        hint: '请在本机检查 kubectl 和 kubeconfig 的当前 context。',
      );
    }
    try {
      final config = _jsonObject(result.stdout);
      final context = config['current-context'];
      final selection = _entry(config['contexts'], 'context');
      final defaultNamespace = selection['namespace'] ?? 'default';
      final cluster = _entry(config['clusters'], 'cluster');
      final server = Uri.tryParse(cluster['server'] as String? ?? '');
      if (server == null ||
          server.scheme != 'https' ||
          server.host != '127.0.0.1' ||
          server.userInfo.isNotEmpty ||
          server.hasQuery ||
          server.hasFragment ||
          (server.path.isNotEmpty && server.path != '/') ||
          cluster.containsKey('proxy-url') ||
          cluster.containsKey('tls-server-name') ||
          cluster['insecure-skip-tls-verify'] == true) {
        throw GcmException(
          GcmErrorCode.runtimeUnavailable,
          '远程或无法核实为本机的 Kubernetes 目标不受支持。',
          hint: _unverified.hint,
        );
      }
      if (context is! String ||
          context.isEmpty ||
          defaultNamespace is! String ||
          !await _matchesOrbStackConfig(kubectl, cluster) ||
          !await _isOrbStackListener(server.port)) {
        throw _unverified;
      }
      final user = _entry(config['users'], 'user');
      if (user.containsKey('exec') || user.containsKey('auth-provider')) {
        throw _unverified;
      }
      final tls = SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificatesBytes(
          _certificateBytes(cluster, 'certificate-authority-data'),
        )
        ..useCertificateChainBytes(
          _certificateBytes(user, 'client-certificate-data'),
        )
        ..usePrivateKeyBytes(_certificateBytes(user, 'client-key-data'));
      final client = HttpClient(context: tls)
        ..connectionTimeout = _timeout
        ..findProxy = (_) => 'DIRECT';
      try {
        final system = await _get(
          client,
          server,
          '/api/v1/namespaces/kube-system',
        );
        final metadata = system['metadata'];
        final uid = metadata is Map && metadata['name'] == 'kube-system'
            ? metadata['uid']
            : null;
        if (uid is! String || uid.isEmpty) throw _unverified;
        return _LocalSession(
          client,
          KubernetesTarget(context: context, server: server, id: uid),
          defaultNamespace,
        );
      } catch (_) {
        client.close(force: true);
        rethrow;
      }
    } on TlsException {
      throw _unverified;
    } on FormatException {
      throw _unverified;
    } on TypeError {
      throw _unverified;
    }
  }

  static Future<({int exitCode, String stdout})> _readConfig(
    String kubectl,
    String? path,
  ) => _run(kubectl, [
    if (path != null) '--kubeconfig=$path',
    'config',
    'view',
    '--minify',
    '--flatten',
    '--raw',
    '-o',
    'json',
  ]);

  static Future<bool> _matchesOrbStackConfig(
    String kubectl,
    Map<String, dynamic> cluster,
  ) async {
    final home = Platform.environment['HOME'];
    if (home == null || !home.startsWith('/')) return false;
    // OrbStack publishes this file separately from the user’s merged kubeconfig.
    final result = await _readConfig(kubectl, '$home/.orbstack/k8s/config.yml');
    if (result.exitCode != 0) return false;
    final official = _entry(_jsonObject(result.stdout)['clusters'], 'cluster');
    return official['server'] == cluster['server'] &&
        official['certificate-authority-data'] ==
            cluster['certificate-authority-data'];
  }

  static Future<String> _findKubectl() async {
    for (final dir in {
      ...?Platform.environment['PATH']?.split(':'),
      '/usr/local/bin',
      '/opt/homebrew/bin',
    }) {
      if (dir.startsWith('/') && await File('$dir/kubectl').exists()) {
        return '$dir/kubectl';
      }
    }
    throw const GcmException(
      GcmErrorCode.runtimeUnavailable,
      '未找到 kubectl，无法读取本机 Kubernetes context。',
    );
  }

  static Future<bool> _isOrbStackListener(int port) async {
    final listeners = await _run('/usr/sbin/lsof', [
      '-nP',
      '-a',
      '-iTCP@127.0.0.1:$port',
      '-sTCP:LISTEN',
      '-Fp',
    ]);
    if (listeners.exitCode != 0) return false;
    final pids = RegExp(
      r'^p([0-9]+)$',
      multiLine: true,
    ).allMatches(listeners.stdout).map((match) => match[1]!).toSet();
    if (pids.length != 1) return false;
    final executable = await _run('/usr/sbin/lsof', [
      '-a',
      '-p',
      pids.single,
      '-d',
      'txt',
      '-Fn',
    ]);
    if (executable.exitCode != 0) return false;
    // LISTEN identifies the actual PID; the first txt mapping is its executable.
    final paths = const LineSplitter()
        .convert(executable.stdout)
        .where((line) => line.startsWith('n/'));
    const helper =
        '/Contents/Frameworks/OrbStack Helper.app/Contents/MacOS/OrbStack Helper';
    if (paths.isEmpty || !paths.first.endsWith(helper)) return false;
    final signature = await _run('/usr/bin/codesign', [
      '--verify',
      '-R=anchor apple generic and identifier "dev.kdrag0n.MacVirt.vmgr" and certificate leaf[subject.OU] = "HUAQ24HBR6"',
      paths.first.substring(1),
    ]);
    return signature.exitCode == 0;
  }

  static Future<({int exitCode, String stdout})> _run(
    String binary,
    List<String> arguments,
  ) async {
    try {
      final process = await Process.start(binary, arguments);
      final output = utf8.decoder.bind(process.stdout).join();
      final discarded = process.stderr.drain<void>();
      try {
        final (code, stdout, _) = await (
          process.exitCode,
          output,
          discarded,
        ).wait.timeout(_timeout);
        return (exitCode: code, stdout: stdout);
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        throw const GcmException(GcmErrorCode.timeout, '读取本机 Kubernetes 配置超时。');
      }
    } on ProcessException {
      throw _unverified;
    }
  }

  static Map<String, dynamic> _entry(Object? values, String key) {
    if (values is! List || values.length != 1) throw const FormatException();
    final entry = values.single;
    return entry is Map && entry[key] is Map<String, dynamic>
        ? entry[key] as Map<String, dynamic>
        : throw const FormatException();
  }

  static List<int> _certificateBytes(Map<String, dynamic> entry, String key) {
    final value = entry[key];
    if (value is! String || value.isEmpty) throw const FormatException();
    return base64Decode(value);
  }

  static Future<Map<String, dynamic>> _get(
    HttpClient client,
    Uri server,
    String path,
  ) => _request(client, server, path, 'GET');

  static Future<Map<String, dynamic>> _request(
    HttpClient client,
    Uri server,
    String path,
    String method, {
    Map<String, dynamic>? body,
    String? patchType,
  }) async => _jsonObject(
    await _response(
      client,
      server,
      path,
      method,
      body: body,
      patchType: patchType,
    ),
  );

  static Future<String> _response(
    HttpClient client,
    Uri server,
    String path,
    String method, {
    Map<String, dynamic>? body,
    bool plainText = false,
    String? patchType,
  }) async {
    final relative = Uri.parse(path);
    if (relative.hasScheme ||
        relative.hasAuthority ||
        !relative.hasAbsolutePath) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Kubernetes 查询路径无效。',
      );
    }
    try {
      return await (() async {
        final request = await client.openUrl(
          method,
          server.resolveUri(relative),
        );
        request.followRedirects = false;
        if (!plainText) {
          request.headers.set(HttpHeaders.acceptHeader, 'application/json');
        }
        if (body != null) {
          request.headers.set(
            HttpHeaders.contentTypeHeader,
            method == 'PATCH'
                ? patchType ?? 'application/apply-patch+yaml'
                : 'application/json',
          );
          request.add(utf8.encode(jsonEncode(body)));
        }
        final response = await request.close();
        if (response.statusCode != HttpStatus.ok &&
            !(method == 'DELETE' &&
                response.statusCode == HttpStatus.accepted) &&
            (body == null || response.statusCode != HttpStatus.created)) {
          final code = switch (response.statusCode) {
            400 || 422 => GcmErrorCode.invalidArgument,
            401 || 403 => GcmErrorCode.permissionDenied,
            404 => GcmErrorCode.notFound,
            409 => GcmErrorCode.conflict,
            _ => GcmErrorCode.runtimeUnavailable,
          };
          await response.drain<void>();
          final action = body == null ? '查询' : '写入';
          throw GcmException(
            code,
            '本机 Kubernetes$action失败（HTTP ${response.statusCode}）：${relative.path}',
          );
        }
        return await (plainText
                ? const Utf8Decoder(allowMalformed: true)
                : utf8.decoder)
            .bind(response)
            .join();
      })().timeout(_timeout);
    } on TimeoutException {
      throw const GcmException(GcmErrorCode.timeout, '本机 Kubernetes API 请求超时。');
    } on HandshakeException {
      throw _unverified;
    } on IOException {
      throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        '无法连接已核实的本机 Kubernetes API。',
      );
    }
  }

  static Map<String, dynamic> _jsonObject(String source) {
    final decoded = jsonDecode(source);
    return decoded is Map<String, dynamic>
        ? decoded
        : throw const FormatException();
  }
}

/// Constructs the constrained native request without performing any I/O.
@visibleForTesting
Map<String, dynamic> kubernetesReleaseDeleteOptions(
  String path,
  String uid,
  String resourceVersion,
) {
  final validPath = RegExp(
    r'^/(?:apis/apps/v1/namespaces/[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/deployments|api/v1/namespaces/[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/(?:services|persistentvolumeclaims))/[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?$',
  ).hasMatch(path);
  if (!validPath || uid.isEmpty || resourceVersion.isEmpty) {
    throw const GcmException(
      GcmErrorCode.invalidArgument,
      'Kubernetes 释放目标或前置条件无效。',
    );
  }
  return {
    'apiVersion': 'v1',
    'kind': 'DeleteOptions',
    'propagationPolicy': 'Foreground',
    'preconditions': {'uid': uid, 'resourceVersion': resourceVersion},
  };
}

class _LocalSession
    implements
        KubernetesWriteSession,
        KubernetesPreviewSession,
        KubernetesLogSession,
        KubernetesTestStopSession,
        KubernetesReleaseDeleteSession {
  _LocalSession(this._client, this.target, this.defaultNamespace);
  final HttpClient _client;
  @override
  final KubernetesTarget target;
  @override
  final String defaultNamespace;

  @override
  Future<Map<String, dynamic>> get(String path) =>
      LocalKubernetes._get(_client, target.server, path);

  @override
  Future<String> readLog(String path) => LocalKubernetes._response(
    _client,
    target.server,
    path,
    'GET',
    plainText: true,
  );

  @override
  Future<Map<String, dynamic>> post(String path, Map<String, dynamic> body) =>
      _write('POST', path, body);

  @override
  Future<Map<String, dynamic>> apply(String path, Map<String, dynamic> body) =>
      _write('PATCH', path, body);

  @override
  Future<Map<String, dynamic>> patchPreviewDeployment(
    String path,
    Map<String, dynamic> body,
  ) => _write(
    'PATCH',
    path,
    body,
    patchType: 'application/strategic-merge-patch+json',
  );

  @override
  Future<void> deleteTestObject(
    String path,
    String uid,
    String? resourceVersion,
  ) async {
    await _write('DELETE', path, {
      'apiVersion': 'v1',
      'kind': 'DeleteOptions',
      'propagationPolicy': 'Orphan',
      'preconditions': {'uid': uid, 'resourceVersion': ?resourceVersion},
    });
  }

  @override
  Future<void> deleteReleaseObject(
    String path,
    String uid,
    String resourceVersion,
  ) async {
    await _write(
      'DELETE',
      path,
      kubernetesReleaseDeleteOptions(path, uid, resourceVersion),
    );
  }

  @override
  Future<void> suspendTestJob(
    String path,
    String uid,
    String resourceVersion,
    String runId,
  ) async {
    await _write('PATCH', path, {
      'metadata': {
        'uid': uid,
        'resourceVersion': resourceVersion,
        'annotations': {KubernetesTestCancellationOperations.annotation: runId},
      },
      'spec': {'suspend': true},
    }, patchType: 'application/merge-patch+json');
  }

  Future<Map<String, dynamic>> _write(
    String method,
    String path,
    Map<String, dynamic> body, {
    String? patchType,
  }) async {
    if (!await LocalKubernetes._isOrbStackListener(target.server.port)) {
      throw LocalKubernetes._unverified;
    }
    final system = await get('/api/v1/namespaces/kube-system');
    final metadata = system['metadata'];
    if (metadata is! Map ||
        metadata['name'] != 'kube-system' ||
        metadata['uid'] != target.id) {
      throw LocalKubernetes._unverified;
    }
    final uri = Uri.parse(path);
    final request = method == 'DELETE'
        ? uri
        : uri.replace(
            queryParameters: {
              ...uri.queryParameters,
              'fieldManager': 'ghost-container-manager',
              'fieldValidation': 'Strict',
            },
          );
    return LocalKubernetes._request(
      _client,
      target.server,
      request.toString(),
      method,
      body: body,
      patchType: patchType,
    );
  }

  @override
  void close() => _client.close(force: true);
}
