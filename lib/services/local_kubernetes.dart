import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:yaml/yaml.dart';

import 'errors.dart';
import 'kubernetes_service.dart';

/// Thrown when no local kubeconfig is configured (neither an explicit path,
/// `KUBECONFIG`, nor any default kubeconfig entry exists).
class LocalKubernetesUnconfiguredException extends GcmException {
  const LocalKubernetesUnconfiguredException()
    : super(
        GcmErrorCode.runtimeUnavailable,
        '未找到可用的本机 kubeconfig 文件。',
        hint: '请检查 KUBECONFIG 或 ~/.kube/config。',
      );
}

/// Reads the active kubeconfig locally and opens a direct, verified connection.
/// Only loopback endpoints with valid TLS trust and supported local auth are eligible.
class LocalKubernetes {
  const LocalKubernetes({this.kubeconfigPath, this.environment});

  final String? kubeconfigPath;
  final Map<String, String>? environment;

  static const _timeout = Duration(seconds: 12);
  static const _sessionTtl = Duration(seconds: 15);
  static const _defaultMaxJsonBytes = 16 * 1024 * 1024;
  static const _defaultMaxLogBytes = 2 * 1024 * 1024;
  static const _maxErrorBodyBytes = 64 * 1024;
  static const _retryDelays = [
    Duration(milliseconds: 150),
    Duration(milliseconds: 400),
  ];
  static const _loopbackHosts = {'127.0.0.1', 'localhost', '::1', '[::1]'};
  static const _unverified = GcmException(
    GcmErrorCode.runtimeUnavailable,
    '无法核实当前 Kubernetes 目标在本机运行。',
    hint: '请在本机检查 kubeconfig 的当前 loopback context，再刷新。',
  );

  static final Map<String, _CachedSession> _cache = {};

  /// Visible for testing only.
  static void clearCache() => closeCachedSessions();

  static void closeCachedSessions() {
    for (final entry in _cache.values.toList()) {
      entry.invalidated = true;
      entry.disposeIfIdle();
    }
    _cache.clear();
  }

  Future<KubernetesReadSession> open() async {
    try {
      final env = environment ?? Platform.environment;
      final resolved = await _loadKubeconfig(kubeconfigPath, env);
      final now = DateTime.now();
      final cached = _cache[resolved.cacheKey];
      if (cached != null &&
          !cached.invalidated &&
          cached.fingerprint == resolved.fingerprint &&
          now.isBefore(cached.expiresAt)) {
        return _LocalSession(cached);
      }
      if (cached != null) {
        cached.invalidate();
      }

      final config = resolved.config;
      final contextName = config['current-context'];
      if (contextName is! String || contextName.isEmpty) {
        throw _unverified;
      }
      final context = _namedEntry(config['contexts'], contextName, 'context');
      final defaultNamespace = context['namespace'] ?? 'default';
      if (defaultNamespace is! String || defaultNamespace.isEmpty) {
        throw _unverified;
      }
      final clusterName = context['cluster'];
      final userName = context['user'];
      if (clusterName is! String ||
          clusterName.isEmpty ||
          userName is! String ||
          userName.isEmpty) {
        throw _unverified;
      }
      final cluster = _namedEntry(config['clusters'], clusterName, 'cluster');
      final user = _namedEntry(config['users'], userName, 'user');

      final server = Uri.tryParse(cluster['server'] as String? ?? '');
      if (server == null ||
          server.scheme != 'https' ||
          !_loopbackHosts.contains(server.host.toLowerCase()) ||
          server.userInfo.isNotEmpty ||
          server.hasQuery ||
          server.hasFragment ||
          (server.path.isNotEmpty && server.path != '/') ||
          (cluster['proxy-url'] is String &&
              (cluster['proxy-url'] as String).isNotEmpty) ||
          cluster.containsKey('proxy-url') && cluster['proxy-url'] != null ||
          cluster['insecure-skip-tls-verify'] == true) {
        throw GcmException(
          GcmErrorCode.runtimeUnavailable,
          '远程或无法核实为本机的 Kubernetes 目标不受支持。',
          hint: _unverified.hint,
        );
      }

      if (user.containsKey('exec') || user.containsKey('auth-provider')) {
        throw _unverified;
      }

      final caBytes = await _loadBytesOrFile(
        cluster,
        dataKey: 'certificate-authority-data',
        fileKey: 'certificate-authority',
        baseDir: resolved.clusterDirs[clusterName],
        env: env,
      );
      if (caBytes == null) throw _unverified;

      final certBytes = await _loadBytesOrFile(
        user,
        dataKey: 'client-certificate-data',
        fileKey: 'client-certificate',
        baseDir: resolved.userDirs[userName],
        env: env,
      );
      final keyBytes = await _loadBytesOrFile(
        user,
        dataKey: 'client-key-data',
        fileKey: 'client-key',
        baseDir: resolved.userDirs[userName],
        env: env,
      );
      final hasClientCert = certBytes != null && keyBytes != null;
      if ((certBytes != null) != (keyBytes != null)) {
        throw _unverified;
      }
      final bearerToken = await _loadToken(
        user,
        baseDir: resolved.userDirs[userName],
        env: env,
      );
      if (!hasClientCert && bearerToken == null) {
        throw _unverified;
      }

      final tls = SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificatesBytes(caBytes);
      if (hasClientCert) {
        tls
          ..useCertificateChainBytes(certBytes)
          ..usePrivateKeyBytes(keyBytes);
      }
      final client = HttpClient(context: tls)
        ..connectionTimeout = _timeout
        ..findProxy = (_) => 'DIRECT';
      try {
        final system = await _get(
          client,
          server,
          '/api/v1/namespaces/kube-system',
          bearerToken: bearerToken,
        );
        final metadata = system['metadata'];
        final uid = metadata is Map && metadata['name'] == 'kube-system'
            ? metadata['uid']
            : null;
        if (uid is! String || uid.isEmpty) throw _unverified;
        final entry = _CachedSession(
          cacheKey: resolved.cacheKey,
          fingerprint: resolved.fingerprint,
          client: client,
          target: KubernetesTarget(
            context: contextName,
            server: server,
            id: uid,
          ),
          defaultNamespace: defaultNamespace,
          bearerToken: bearerToken,
          expiresAt: DateTime.now().add(_sessionTtl),
        );
        final previous = _cache[resolved.cacheKey];
        if (previous != null && !identical(previous, entry)) {
          previous.invalidated = true;
          previous.disposeIfIdle();
        }
        _cache[resolved.cacheKey] = entry;
        return _LocalSession(entry);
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
    } on FileSystemException {
      throw _unverified;
    }
  }

  static Future<_ResolvedKubeconfig> _loadKubeconfig(
    String? explicitPath,
    Map<String, String> env,
  ) async {
    final rawExplicit = explicitPath ?? env['KUBECONFIG'];
    final hasExplicit =
        explicitPath != null || (rawExplicit != null && rawExplicit.isNotEmpty);
    final paths = _candidateKubeconfigPaths(explicitPath, env);
    if (paths.isEmpty) {
      throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        '未找到可用的本机 kubeconfig 文件。',
        hint: '请检查 KUBECONFIG 或 ~/.kube/config。',
      );
    }
    final existing = <File>[];
    final fingerprintParts = <String>[];
    var defaultEntryPresent = false;
    for (final path in paths) {
      final file = File(path);
      if (!hasExplicit) {
        if (await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          defaultEntryPresent = true;
        } else {
          try {
            final handle = await file.open(mode: FileMode.read);
            await handle.close();
            defaultEntryPresent = true;
          } on FileSystemException catch (error) {
            final code = error.osError?.errorCode;
            // Only ENOENT (2) and ENOTDIR (20) prove genuine absence; EACCES,
            // ELOOP, etc. stay fail-closed.
            if (code != 2 && code != 20) {
              defaultEntryPresent = true;
            }
          }
        }
      }
      final stat = await file.stat();
      if (stat.type == FileSystemEntityType.notFound ||
          stat.type == FileSystemEntityType.directory) {
        continue;
      }
      existing.add(file);
      fingerprintParts.add(
        '$path:${stat.modified.microsecondsSinceEpoch}:${stat.size}',
      );
    }
    if (existing.isEmpty) {
      if (!hasExplicit && !defaultEntryPresent) {
        throw const LocalKubernetesUnconfiguredException();
      }
      throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        '未找到可用的本机 kubeconfig 文件。',
        hint: '请检查 KUBECONFIG 或 ~/.kube/config。',
      );
    }

    String? currentContext;
    final contexts = <String, Map<String, dynamic>>{};
    final clusters = <String, Map<String, dynamic>>{};
    final users = <String, Map<String, dynamic>>{};
    final clusterDirs = <String, String>{};
    final userDirs = <String, String>{};

    for (final file in existing) {
      final raw = await file.readAsString();
      final decoded = _yamlToPlain(loadYaml(raw));
      if (decoded is! Map<String, dynamic>) continue;
      if ((currentContext == null || currentContext.isEmpty) &&
          decoded['current-context'] is String) {
        currentContext = decoded['current-context'] as String;
      }
      final dir = file.parent.path;
      for (final item in _mapList(decoded['contexts'])) {
        final name = item['name'];
        final body = item['context'];
        if (name is String &&
            name.isNotEmpty &&
            body is Map<String, dynamic> &&
            !contexts.containsKey(name)) {
          contexts[name] = body;
        }
      }
      for (final item in _mapList(decoded['clusters'])) {
        final name = item['name'];
        final body = item['cluster'];
        if (name is String &&
            name.isNotEmpty &&
            body is Map<String, dynamic> &&
            !clusters.containsKey(name)) {
          clusters[name] = body;
          clusterDirs[name] = dir;
        }
      }
      for (final item in _mapList(decoded['users'])) {
        final name = item['name'];
        final body = item['user'];
        if (name is String &&
            name.isNotEmpty &&
            body is Map<String, dynamic> &&
            !users.containsKey(name)) {
          users[name] = body;
          userDirs[name] = dir;
        }
      }
    }

    if (currentContext != null && currentContext.isNotEmpty) {
      final activeContext = contexts[currentContext];
      final clusterName = activeContext?['cluster'];
      final userName = activeContext?['user'];
      final activeCluster = clusterName is String
          ? clusters[clusterName]
          : null;
      final activeUser = userName is String ? users[userName] : null;
      final clusterDir = clusterName is String
          ? clusterDirs[clusterName]
          : null;
      final userDir = userName is String ? userDirs[userName] : null;

      Future<void> addAssetFingerprint(
        Map<String, dynamic>? section,
        String dataKey,
        String fileKey,
        String? baseDir,
      ) async {
        if (section == null) return;
        final inline = section[dataKey];
        if (inline is String && inline.trim().isNotEmpty) return;
        final filePath = section[fileKey];
        if (filePath is! String || filePath.isEmpty) return;
        final resolved = _resolvePath(filePath, baseDir, env);
        final stat = await File(resolved).stat();
        final kind = switch (stat.type) {
          FileSystemEntityType.file => 'file',
          FileSystemEntityType.directory => 'dir',
          FileSystemEntityType.link => 'link',
          FileSystemEntityType.unixDomainSock => 'sock',
          FileSystemEntityType.pipe => 'pipe',
          FileSystemEntityType.notFound => 'missing',
          _ => 'other',
        };
        fingerprintParts.add(
          '$fileKey=$resolved:$kind:'
          '${stat.modified.microsecondsSinceEpoch}:${stat.size}',
        );
      }

      await addAssetFingerprint(
        activeCluster,
        'certificate-authority-data',
        'certificate-authority',
        clusterDir,
      );
      await addAssetFingerprint(
        activeUser,
        'client-certificate-data',
        'client-certificate',
        userDir,
      );
      await addAssetFingerprint(
        activeUser,
        'client-key-data',
        'client-key',
        userDir,
      );
      await addAssetFingerprint(activeUser, 'token', 'tokenFile', userDir);
    }

    final merged = <String, dynamic>{
      'current-context': currentContext,
      'contexts': [
        for (final e in contexts.entries) {'name': e.key, 'context': e.value},
      ],
      'clusters': [
        for (final e in clusters.entries) {'name': e.key, 'cluster': e.value},
      ],
      'users': [
        for (final e in users.entries) {'name': e.key, 'user': e.value},
      ],
    };
    return _ResolvedKubeconfig(
      cacheKey: paths.join(':'),
      fingerprint: fingerprintParts.join('|'),
      config: merged,
      clusterDirs: clusterDirs,
      userDirs: userDirs,
    );
  }

  static List<String> _candidateKubeconfigPaths(
    String? explicitPath,
    Map<String, String> env,
  ) {
    final raw = explicitPath ?? env['KUBECONFIG'];
    if (raw != null && (explicitPath != null || raw.isNotEmpty)) {
      return raw
          .split(':')
          .map((p) => p.trim())
          .where((p) => p.isNotEmpty)
          .map((p) => _resolvePath(p, null, env))
          .toList();
    }
    final home = env['HOME'];
    if (home == null || !home.startsWith('/')) return const [];
    final defaultConfig = '$home/.kube/config';
    final orbStackConfig = '$home/.orbstack/k8s/config.yml';
    if (File(defaultConfig).existsSync()) {
      return [defaultConfig];
    }
    if (File(orbStackConfig).existsSync()) {
      return [orbStackConfig];
    }
    return [defaultConfig, orbStackConfig];
  }

  static List<Map<String, dynamic>> _mapList(Object? value) {
    if (value is! List) return const [];
    return [
      for (final item in value)
        if (item is Map<String, dynamic>) item,
    ];
  }

  static Map<String, dynamic> _namedEntry(
    Object? values,
    String name,
    String key,
  ) {
    if (values is! List) throw const FormatException();
    for (final entry in values) {
      if (entry is Map &&
          entry['name'] == name &&
          entry[key] is Map<String, dynamic>) {
        return entry[key] as Map<String, dynamic>;
      }
    }
    throw const FormatException();
  }

  static Future<List<int>?> _loadBytesOrFile(
    Map<String, dynamic> entry, {
    required String dataKey,
    required String fileKey,
    String? baseDir,
    required Map<String, String> env,
  }) async {
    final data = entry[dataKey];
    if (data is String && data.isNotEmpty) {
      final normalized = data.replaceAll(RegExp(r'\s+'), '');
      if (normalized.isEmpty) throw const FormatException();
      return base64Decode(normalized);
    }
    final filePath = entry[fileKey];
    if (filePath is String && filePath.isNotEmpty) {
      final resolved = _resolvePath(filePath, baseDir, env);
      final bytes = await File(resolved).readAsBytes();
      if (bytes.isEmpty) throw const FormatException();
      return bytes;
    }
    return null;
  }

  static Future<String?> _loadToken(
    Map<String, dynamic> user, {
    String? baseDir,
    required Map<String, String> env,
  }) async {
    final token = user['token'];
    if (token is String && token.trim().isNotEmpty) {
      return token.trim();
    }
    final tokenFile = user['tokenFile'];
    if (tokenFile is String && tokenFile.isNotEmpty) {
      final resolved = _resolvePath(tokenFile, baseDir, env);
      final contents = (await File(resolved).readAsString()).trim();
      if (contents.isEmpty) throw const FormatException();
      return contents;
    }
    return null;
  }

  static String _resolvePath(
    String filePath,
    String? baseDir,
    Map<String, String> env,
  ) {
    if (filePath.startsWith('/')) return filePath;
    if (filePath.startsWith('~/')) {
      final home = env['HOME'];
      if (home != null && home.startsWith('/')) {
        return '$home/${filePath.substring(2)}';
      }
    }
    if (baseDir != null && baseDir.isNotEmpty) {
      return '$baseDir/$filePath';
    }
    return filePath;
  }

  static Object? _yamlToPlain(Object? value) {
    if (value is YamlMap) {
      return <String, dynamic>{
        for (final entry in value.entries)
          if (entry.key is String)
            entry.key as String: _yamlToPlain(entry.value),
      };
    }
    if (value is YamlList) {
      return [for (final item in value) _yamlToPlain(item)];
    }
    if (value is Map) {
      return <String, dynamic>{
        for (final entry in value.entries)
          if (entry.key is String)
            entry.key as String: _yamlToPlain(entry.value),
      };
    }
    if (value is List) {
      return [for (final item in value) _yamlToPlain(item)];
    }
    return value;
  }

  static Future<Map<String, dynamic>> _get(
    HttpClient client,
    Uri server,
    String path, {
    String? bearerToken,
    void Function()? onTransientFailure,
  }) => _request(
    client,
    server,
    path,
    'GET',
    bearerToken: bearerToken,
    onTransientFailure: onTransientFailure,
  );

  static Future<Map<String, dynamic>> _request(
    HttpClient client,
    Uri server,
    String path,
    String method, {
    Map<String, dynamic>? body,
    String? patchType,
    String? bearerToken,
    void Function()? onTransientFailure,
  }) async => _jsonObject(
    await _response(
      client,
      server,
      path,
      method,
      body: body,
      patchType: patchType,
      bearerToken: bearerToken,
      onTransientFailure: onTransientFailure,
    ),
  );

  static Future<String> _response(
    HttpClient client,
    Uri server,
    String path,
    String method, {
    Map<String, dynamic>? body,
    bool plainText = false,
    int? maxBytes,
    String? patchType,
    String? bearerToken,
    void Function()? onTransientFailure,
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
    final maxAttempts = method == 'GET' ? _retryDelays.length + 1 : 1;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      HttpClientRequest? activeRequest;
      try {
        return await (() async {
          final request = await client.openUrl(
            method,
            server.resolveUri(relative),
          );
          activeRequest = request;
          request.followRedirects = false;
          if (!plainText) {
            request.headers.set(HttpHeaders.acceptHeader, 'application/json');
          }
          if (bearerToken != null) {
            request.headers.set(
              HttpHeaders.authorizationHeader,
              'Bearer $bearerToken',
            );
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
            final status = response.statusCode;
            final errorBody = await _readBoundedBody(
              response,
              _maxErrorBodyBytes,
              allowMalformed: true,
            );
            if (method == 'GET' &&
                (status == 502 || status == 503 || status == 504) &&
                attempt + 1 < maxAttempts) {
              throw _RetryableHttpStatus(status);
            }
            final code = switch (status) {
              400 || 422 => GcmErrorCode.invalidArgument,
              401 || 403 => GcmErrorCode.permissionDenied,
              404 => GcmErrorCode.notFound,
              409 => GcmErrorCode.conflict,
              _ => GcmErrorCode.runtimeUnavailable,
            };
            if (code == GcmErrorCode.runtimeUnavailable ||
                code == GcmErrorCode.permissionDenied) {
              onTransientFailure?.call();
            }
            final action = switch (method) {
              'GET' => '查询',
              'POST' => '创建',
              'DELETE' => '删除',
              'PATCH' => '更新',
              _ => '操作',
            };
            String? hint;
            try {
              final decoded = jsonDecode(errorBody);
              if (decoded is Map && decoded['message'] is String) {
                hint = decoded['message'] as String;
              }
            } catch (_) {}
            throw GcmException(
              code,
              '本机 Kubernetes$action失败（HTTP $status）：${relative.path}',
              hint: hint,
            );
          }
          return await _readBoundedBody(
            response,
            maxBytes ??
                (plainText ? _defaultMaxLogBytes : _defaultMaxJsonBytes),
            allowMalformed: plainText,
            failOnOverflow: !plainText,
          );
        })().timeout(_timeout);
      } on _RetryableHttpStatus {
        await Future<void>.delayed(_retryDelays[attempt]);
        continue;
      } on TimeoutException {
        activeRequest?.abort();
        onTransientFailure?.call();
        if (attempt + 1 < maxAttempts) {
          await Future<void>.delayed(_retryDelays[attempt]);
          continue;
        }
        throw const GcmException(
          GcmErrorCode.timeout,
          '本机 Kubernetes API 请求超时。',
        );
      } on HandshakeException catch (error) {
        onTransientFailure?.call();
        throw GcmException(
          GcmErrorCode.runtimeUnavailable,
          _unverified.message,
          hint: error.message,
        );
      } on IOException {
        onTransientFailure?.call();
        if (attempt + 1 < maxAttempts) {
          await Future<void>.delayed(_retryDelays[attempt]);
          continue;
        }
        throw const GcmException(
          GcmErrorCode.runtimeUnavailable,
          '无法连接已核实的本机 Kubernetes API。',
        );
      }
    }
    throw const GcmException(
      GcmErrorCode.runtimeUnavailable,
      '无法连接已核实的本机 Kubernetes API。',
    );
  }

  static Future<String> _readBoundedBody(
    Stream<List<int>> stream,
    int maxBytes, {
    required bool allowMalformed,
    bool failOnOverflow = false,
  }) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      final remaining = maxBytes - builder.length;
      if (chunk.length > remaining) {
        if (failOnOverflow) {
          throw const GcmException(
            GcmErrorCode.runtimeUnavailable,
            '本机 Kubernetes API 响应体超过大小限制。',
          );
        }
        if (remaining > 0) {
          builder.add(chunk.sublist(0, remaining));
        }
        break;
      }
      builder.add(chunk);
    }
    return (allowMalformed
            ? const Utf8Decoder(allowMalformed: true)
            : utf8.decoder)
        .convert(builder.takeBytes());
  }

  static Map<String, dynamic> _jsonObject(String source) {
    final decoded = jsonDecode(source);
    return decoded is Map<String, dynamic>
        ? decoded
        : throw const FormatException();
  }
}

class _RetryableHttpStatus implements Exception {
  const _RetryableHttpStatus(this.statusCode);
  final int statusCode;
}

class _ResolvedKubeconfig {
  const _ResolvedKubeconfig({
    required this.cacheKey,
    required this.fingerprint,
    required this.config,
    required this.clusterDirs,
    required this.userDirs,
  });

  final String cacheKey;
  final String fingerprint;
  final Map<String, dynamic> config;
  final Map<String, String> clusterDirs;
  final Map<String, String> userDirs;
}

class _CachedSession {
  _CachedSession({
    required this.cacheKey,
    required this.fingerprint,
    required this.client,
    required this.target,
    required this.defaultNamespace,
    required this.bearerToken,
    required this.expiresAt,
  });

  final String cacheKey;
  final String fingerprint;
  final HttpClient client;
  final KubernetesTarget target;
  final String defaultNamespace;
  final String? bearerToken;
  final DateTime expiresAt;
  int activeHandles = 0;
  bool invalidated = false;
  bool _closed = false;

  void invalidate() {
    invalidated = true;
    if (identical(LocalKubernetes._cache[cacheKey], this)) {
      LocalKubernetes._cache.remove(cacheKey);
    }
    disposeIfIdle();
  }

  void disposeIfIdle() {
    if (_closed) return;
    if (activeHandles <= 0 &&
        (invalidated || !DateTime.now().isBefore(expiresAt))) {
      _closed = true;
      client.close(force: true);
    }
  }
}

/// Constructs the constrained native request without performing any I/O.
///
/// Visible for testing only.
Map<String, dynamic> kubernetesReleaseDeleteOptions(
  String path,
  String uid,
  String resourceVersion,
) {
  const ns = r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?';
  const name = r'[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?';
  final validPath = RegExp(
    '^/(?:'
    'api/v1/namespaces/$ns/(?:services|configmaps|secrets|persistentvolumeclaims)'
    '|apis/apps/v1/namespaces/$ns/(?:deployments|statefulsets|daemonsets)'
    '|apis/batch/v1/namespaces/$ns/cronjobs'
    '|apis/networking\\.k8s\\.io/v1/namespaces/$ns/ingresses'
    '|apis/autoscaling/v2/namespaces/$ns/horizontalpodautoscalers'
    ')/$name\$',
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
        KubernetesReleaseDeleteSession,
        KubernetesResourceManageSession {
  _LocalSession(this._entry) {
    _entry.activeHandles++;
  }

  final _CachedSession _entry;
  bool _closed = false;

  @override
  KubernetesTarget get target => _entry.target;
  @override
  String get defaultNamespace => _entry.defaultNamespace;

  @override
  Future<Map<String, dynamic>> get(String path) => LocalKubernetes._get(
    _entry.client,
    target.server,
    path,
    bearerToken: _entry.bearerToken,
    onTransientFailure: _entry.invalidate,
  );

  @override
  Future<String> readLog(String path) => LocalKubernetes._response(
    _entry.client,
    target.server,
    path,
    'GET',
    plainText: true,
    maxBytes: LocalKubernetes._defaultMaxLogBytes,
    bearerToken: _entry.bearerToken,
    onTransientFailure: _entry.invalidate,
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
  Future<Map<String, dynamic>> patchResource(
    String path,
    Map<String, dynamic> body,
  ) => _write(
    'PATCH',
    path,
    body,
    patchType: 'application/strategic-merge-patch+json',
  );

  @override
  Future<void> deleteResourceObject(
    String path,
    String uid,
    String resourceVersion, {
    String propagationPolicy = 'Background',
  }) async {
    final validPath = RegExp(
      r'^/(?:api/v1|apis/[a-z0-9.-]+/v[a-z0-9]+)/namespaces/[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/[a-z]+/[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?$',
    ).hasMatch(path);
    if (!validPath || uid.isEmpty || resourceVersion.isEmpty) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Kubernetes 删除目标或前置条件无效。',
      );
    }
    await _write('DELETE', path, {
      'apiVersion': 'v1',
      'kind': 'DeleteOptions',
      'propagationPolicy': propagationPolicy,
      'preconditions': {'uid': uid, 'resourceVersion': resourceVersion},
    });
  }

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
    final system = await get('/api/v1/namespaces/kube-system');
    final metadata = system['metadata'];
    if (metadata is! Map ||
        metadata['name'] != 'kube-system' ||
        metadata['uid'] != target.id) {
      _entry.invalidate();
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
      _entry.client,
      target.server,
      request.toString(),
      method,
      body: body,
      patchType: patchType,
      bearerToken: _entry.bearerToken,
      onTransientFailure: _entry.invalidate,
    );
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _entry.activeHandles--;
    _entry.disposeIfIdle();
  }
}
