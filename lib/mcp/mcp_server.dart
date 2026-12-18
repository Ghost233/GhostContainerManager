/// In-app MCP server (docs/spec/mcp-tools.md §1/§2).
///
/// Same-process design: tools call the Service layer directly (no HTTP
/// self-loop). Transports: Streamable HTTP on 127.0.0.1 (default port 35731)
/// plus a stdio thin proxy (`stdio_proxy.dart`) that forwards newline-
/// delimited JSON-RPC to the HTTP endpoint.
library;

// Public named parameter `systemService` keeps its name; the
// initializing-formals lint cannot apply to private fields.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mcp_dart/mcp_dart.dart';

import '../services/app_constants.dart';
import '../services/compose_service.dart';
import '../services/container_service.dart';
import '../services/image_service.dart';
import '../services/kubernetes_service.dart';
import '../services/mount_service.dart';
import '../services/network_service.dart';
import '../services/project_service.dart';
import '../services/registry_service.dart';
import '../services/system_service.dart';
import 'tool_audit.dart';
import 'tool_catalog.dart';
import 'tool_registrar.dart';
import 'tools/catalog_tools.dart';

/// MCP server embedded in the app. Lifecycle follows the app (start on
/// launch when enabled in settings; stop on quit).
class GcmMcpServer {
  GcmMcpServer({
    required SystemService systemService,
    required ContainerService containerService,
    ImageService? imageService,
    MountService? mountService,
    NetworkService? networkService,
    ComposeService? composeService,
    ProjectService? projectService,
    RegistryService? registryService,
    KubernetesService? kubernetesService,
    this.host = '127.0.0.1',
    this.port = defaultPort,
    this.path = '/mcp',
    this.enableJsonResponse = false,
    this.appVersion = gcmAppVersion,
    this.allowedOrigins = const <String>{},
    this.maxSessions = defaultMaxSessions,
    this.sessionIdleTtl = defaultSessionIdleTtl,
    this.maxRequestBodyBytes = defaultMaxRequestBodyBytes,
    this.bodyReadTimeout = defaultBodyReadTimeout,
    this.onMutation,
    McpToolAuditor? auditor,
  }) : assert(maxSessions > 0),
       assert(maxRequestBodyBytes > 0),
       _systemService = systemService,
       _containerService = containerService,
       _imageService = imageService,
       _mountService = mountService,
       _networkService = networkService,
       _composeService = composeService,
       _projectService = projectService,
       _registryService = registryService,
       _kubernetesService = kubernetesService,
       auditor = auditor ?? McpToolAuditor();

  /// Default MCP HTTP port (settings page default, issue #16 验收 4).
  static const int defaultPort = 35731;

  /// Default maximum concurrent HTTP sessions before LRU idle eviction.
  static const int defaultMaxSessions = 64;

  /// Default session idle TTL.
  static const Duration defaultSessionIdleTtl = Duration(minutes: 30);

  /// Default maximum request body size (4 MiB).
  static const int defaultMaxRequestBodyBytes = 4 * 1024 * 1024;

  /// Default request body read timeout.
  static const Duration defaultBodyReadTimeout = Duration(seconds: 30);

  static const String _internalAuthHeader = 'x-gcm-internal-auth';
  static const Set<String> _backendNoOriginAllowlist = <String>{
    'http://gcm-internal-no-origin.invalid',
  };
  static const Set<String> _hopByHopHeaders = <String>{
    'connection',
    'keep-alive',
    'expect',
    'transfer-encoding',
    'upgrade',
    'proxy-connection',
    'te',
    'trailer',
  };
  static final RegExp _digitsOnly = RegExp(r'^[0-9]+$');

  /// Application version reported in the MCP handshake. Same source as the
  /// settings page「关于」区块（issue #32）：[gcmAppVersion]，构建时由
  /// `--dart-define=GCM_APP_VERSION` 注入；可注入固定版本供测试。
  final String appVersion;

  /// Handshake identity. 实例 getter（不再是 static const '0.0.0'，
  /// issue #32）：version 跟随 [appVersion]，与应用版本同源。
  Implementation get serverInfo => Implementation(
    name: 'ghost-container-manager',
    title: 'Ghost Container Manager',
    version: appVersion,
  );

  final SystemService _systemService;
  final ContainerService _containerService;

  /// Optional tool domains; null = not registered (tests, partial wiring).
  final ImageService? _imageService;
  final MountService? _mountService;
  final NetworkService? _networkService;
  final ComposeService? _composeService;
  final ProjectService? _projectService;
  final RegistryService? _registryService;
  final KubernetesService? _kubernetesService;

  /// Bounded record of tool calls, shared across transport sessions so the
  /// settings page keeps a stable short history (issue #16).
  final McpToolAuditor auditor;

  /// Newest-first snapshot for the settings page.
  List<McpCallRecord> get recentCalls => auditor.records;

  final String host;
  final int port;
  final String path;

  /// Test hook: return plain JSON responses instead of SSE streams.
  final bool enableJsonResponse;

  /// Explicit Origin allowlist. Empty by default: any request carrying an
  /// `Origin` header is rejected with 403.
  final Set<String> allowedOrigins;

  /// Maximum concurrent sessions before LRU eviction.
  final int maxSessions;

  /// Idle TTL after which an inactive session is evicted and closed.
  final Duration sessionIdleTtl;

  /// Maximum request body size in bytes (4 MiB default -> 413).
  final int maxRequestBodyBytes;

  /// Timeout for reading the request body (30s default -> 408).
  final Duration bodyReadTimeout;

  /// Optional callback invoked after any successful non-read-only tool call,
  /// receiving the tool's domain name (e.g. `'container'`, `'project'`).
  final void Function(String domain)? onMutation;

  HttpServer? _frontendServer;
  HttpClient? _proxyClient;
  StreamableMcpServer? _backendTransport;
  String? _internalAuthToken;
  bool _starting = false;
  Future<void>? _startFuture;
  int _lifecycleEpoch = 0;
  ToolCallbackRegistry? _cachedAuditedRegistry;
  final LinkedHashMap<String, Timer> _sessionTimers =
      LinkedHashMap<String, Timer>();
  late final Set<String> _normalizedAllowedOrigins = allowedOrigins
      .map(_normalizeOrigin)
      .whereType<String>()
      .toSet();

  /// Port actually bound (differs from [port] when port 0 was requested).
  int get boundPort => _frontendServer?.port ?? port;

  /// Bound port of the internal loopback backend while running (for tests).
  int? get debugBackendPort => _backendTransport?.boundPort;

  bool get running => _frontendServer != null;

  /// Builds a protocol server with the slim entry surface registered.
  /// Exposed so tests can attach their own transports.
  McpServer buildServer() {
    final server = McpServer(
      serverInfo,
      options: McpServerOptions(
        instructions:
            'Provides container management on macOS. The selected workflow uses '
            'Docker-compatible interfaces and standard Docker Compose, independent '
            'of the underlying engine. This server exposes three entry tools: '
            'gcm_help (catalog discovery), gcm_query (read-only tools only, '
            'enforced server-side via readOnlyHint == true), and gcm_call '
            '(all tools, required for mutating/destructive operations and '
            'kept backward-compatible for read-only calls). Always call '
            'gcm_help first to discover tool names and arguments: omit '
            'arguments for the full grouped catalog, pass domain to filter one '
            'domain, query for case-insensitive keyword search (combinable with '
            'domain), tool for a single full definition with schemas/example, '
            'or tools (1-10 names) for batch full definitions. '
            'Every gcm_help response carries a catalogRevision hash: cache '
            'the catalog by it and re-fetch with gcm_help only when it '
            'changes. Prefer gcm_query for read-only inspection to avoid '
            'destructive approval prompts. '
            'For containers belonging to a project, read or create a '
            'project-maintained Docker Compose file and environment configuration to fix '
            'runtime parameters. Validate with compose_config and prefer '
            'standard Docker Compose for declared services through compose_up. Direct '
            'container_create and project_test remain available, but their effective '
            'project runtime parameters must match that configuration; update it '
            'before changing the environment. Use container_exec for work inside '
            'an existing development container, or recreate it from the same verified '
            'dependency image. Reuse matching toolchain, dependency images and '
            'compilation caches. Prepare and verify SDKs and dependencies before '
            'business builds; do not download or install SDKs during final image '
            'assembly or startup. Keep temporary test data inside containers, '
            'export required results before removal, and mount host paths only '
            'for required persistence or input/output exchange. Track resource '
            'ownership, dependencies and replacements per project. '
            'For directory-scoped A/B/C reclamation, inspect policy with '
            'project_cleanup_policy and read-only previews with '
            'project_cleanup_preview (both callable via gcm_query; neither '
            'issues approval plans): Tier A (mode: history) covers safe '
            'superseded image/test history; Tier B (mode: workspace, '
            'project_cleanup_plan with prepareApproval: true) releases eligible '
            'exclusive, rebuildable Docker and Kubernetes objects while '
            'preserving data volumes and namespaces (preauthorized: true is '
            'valid only when the directory holds Class B preauthorization and '
            'end-of-use evidence is verified); Tier C (mode: deep, '
            'prepareApproval: true) performs per-volume deep cleanup only when '
            'explicitly requested by the user after workspace release and '
            'requires a separate plan with per-volume confirmedVolume (never '
            'auto-escalate from A/B). To stop running workspace objects without '
            'deleting volumes or namespaces, pass workspaceAction: pause with '
            'project_cleanup_plan(path, mode: workspace, prepareApproval: true) '
            'for an item-by-item approval plan; workspaceAction: resume only '
            'restores objects confirmed paused during the current GCM run '
            '(after a restart, start again from project config). '
            'Do not forcibly stop running old containers to replace them. '
            'Standalone Docker and Compose operations (container pause/unpause/'
            'rename/cp/prune/top/diff, image build/tag/push/inspect/history/'
            'prune/deletion audit, volume create/inspect/delete/prune, network '
            'create/delete/connect/disconnect/prune, compose build/pull/restart/'
            'ps/task list, and system info/context list/df/prune/builder prune) '
            'are also discoverable via gcm_help. directory_register and '
            'directory_unregister are metadata-only (they never delete disk '
            'files or Docker/Kubernetes objects, and never claim unassociated '
            'legacy resources). Confirm with the user before calling tools '
            'whose catalog entry has destructiveHint: true (including '
            'container_cp, all *_prune tools, volume/network deletion, and '
            'compose_down with removeVolumes: true).'
            '\n\nFor local Kubernetes tests, record the workspace, target ID, '
            'namespace name and UID, test round ID, and Deployments and '
            'Services applied for the task. Use kubernetes_pod_logs, '
            'kubernetes_event_list, and kubernetes_resource_get (Secret '
            'data/stringData are redacted by default) via gcm_query for general '
            'read-only inspection. Before closing the task, including '
            'after failure or cancellation, check the round with '
            'kubernetes_workspace_test_status and check its services with '
            'kubernetes_resource_list. Collect test-run logs with '
            'kubernetes_workspace_test_logs. Report what is still running, '
            'retained, confirmed reclaimed, or awaiting action, with names and '
            'reasons for anything you could not verify. '
            'Keep the latest test result and any round marked keep. GCM '
            'reclaims eligible older results after a replacement round in the '
            'same workspace actually runs and ends. Cleanup states accepted '
            'and deleting are still pending. '
            'Treat Pending Pods such as ErrImageNeverPull as current workload '
            'issues. Retain services needed for follow-up tests, public '
            'services, persistent volumes, and resources of uncertain ownership. '
            'For a test-only service that is no longer needed, verify its '
            'owning Deployment and dependencies and obtain approval before '
            'scaling it down with kubernetes_workload_scale (or deleting with '
            'kubernetes_resource_delete / cleaning terminal Pods with '
            'kubernetes_terminal_pods_cleanup), supplying the uid and '
            'resourceVersion preconditions from kubernetes_resource_get. '
            'Report the action as pending when it cannot be performed or verified.',
      ),
    );
    registerCatalogTools(server, _auditedRegistry());
    return server;
  }

  /// Collects business-tool definitions once and wraps each with audit
  /// recording (single record per business call, no double-accounting) and
  /// [onMutation] notification for successful non-read-only calls.
  ToolCallbackRegistry _auditedRegistry() {
    final existing = _cachedAuditedRegistry;
    if (existing != null) return existing;

    final raw = buildBusinessToolRegistry(
      systemService: _systemService,
      containerService: _containerService,
      imageService: _imageService,
      mountService: _mountService,
      networkService: _networkService,
      composeService: _composeService,
      projectService: _projectService,
      registryService: _registryService,
      kubernetesService: _kubernetesService,
    );
    final audited = ToolCallbackRegistry();
    for (final tool in raw.tools.values) {
      final domain = catalogEntryByName(tool.name)?.domain;
      final isReadOnly = tool.annotations?.readOnlyHint ?? false;
      audited.registerTool(
        tool.name,
        title: tool.title,
        description: tool.description,
        inputSchema: tool.inputSchema,
        outputSchema: tool.outputSchema,
        annotations: tool.annotations,
        meta: tool.meta,
        callback: (args, extra) async {
          final startedAt = DateTime.now();
          final stopwatch = Stopwatch()..start();
          var succeeded = false;
          try {
            final result = await tool.callback(args, extra);
            succeeded = !result.isError;
            if (succeeded && !isReadOnly && domain != null) {
              onMutation?.call(domain);
            }
            return result;
          } finally {
            stopwatch.stop();
            auditor.record(
              tool: tool.name,
              startedAt: startedAt,
              succeeded: succeeded,
              duration: stopwatch.elapsed,
            );
          }
        },
      );
    }
    _cachedAuditedRegistry = audited;
    return audited;
  }

  /// Starts the Streamable HTTP transport on [host]:[port] behind a security
  /// and session-management HTTP front-end.
  Future<void> start() {
    if (_starting || _frontendServer != null || _backendTransport != null) {
      return Future<void>.error(StateError('MCP server already started'));
    }
    _starting = true;
    final epoch = ++_lifecycleEpoch;
    late final Future<void> tracked;
    tracked = _startInternal(epoch).whenComplete(() {
      if (identical(_startFuture, tracked)) {
        _startFuture = null;
      }
      _starting = false;
    });
    _startFuture = tracked;
    return tracked;
  }

  Future<void> _startInternal(int epoch) async {
    final token = _generateInternalAuthToken();
    StreamableMcpServer? backend;
    HttpServer? frontend;
    try {
      backend = StreamableMcpServer(
        serverFactory: (_) => buildServer(),
        host: '127.0.0.1',
        port: 0,
        path: path,
        enableJsonResponse: enableJsonResponse,
        allowedHosts: const <String>{'127.0.0.1'},
        allowedOrigins: _backendNoOriginAllowlist,
        authenticator: (request) => _hasValidInternalAuth(request, token),
      );
      final backendStart = Completer<void>();
      runZonedGuarded(
        () {
          backend!.start().then(
            (_) {
              if (!backendStart.isCompleted) backendStart.complete();
            },
            onError: (Object error, StackTrace stack) {
              if (!backendStart.isCompleted) {
                backendStart.completeError(error, stack);
              }
            },
          );
        },
        (Object error, StackTrace stack) {
          if (!backendStart.isCompleted) {
            backendStart.completeError(error, stack);
          }
          // Trap post-start unhandled async errors inside mcp_dart's internal
          // HttpServer.listen (e.g. duplicate Origin /
          // Access-Control-Request-Headers on direct loopback hits before
          // authenticator runs) so they cannot crash the root zone.
        },
      );
      await backendStart.future;
      if (_lifecycleEpoch != epoch) {
        throw StateError('MCP server stopped while starting');
      }
      frontend = await HttpServer.bind(host, port);
      if (_lifecycleEpoch != epoch) {
        throw StateError('MCP server stopped while starting');
      }
      _internalAuthToken = token;
      _backendTransport = backend;
      _frontendServer = frontend;
      _proxyClient = HttpClient()..findProxy = (_) => 'DIRECT';
      frontend.listen(_handleHttpRequest, onError: (Object _, StackTrace _) {});
    } catch (_) {
      try {
        await frontend?.close(force: true);
      } on Object catch (_) {}
      try {
        await backend?.stop();
      } on Object catch (_) {}
      rethrow;
    }
  }

  Future<void> stop() async {
    _lifecycleEpoch++;
    final pendingStart = _startFuture;
    if (pendingStart != null) {
      try {
        await pendingStart;
      } on Object catch (_) {}
    }
    _internalAuthToken = null;
    for (final timer in _sessionTimers.values) {
      timer.cancel();
    }
    _sessionTimers.clear();

    final frontend = _frontendServer;
    _frontendServer = null;
    try {
      await frontend?.close(force: true);
    } on Object catch (_) {}

    final client = _proxyClient;
    _proxyClient = null;
    try {
      client?.close(force: true);
    } on Object catch (_) {}

    final backend = _backendTransport;
    _backendTransport = null;
    try {
      await backend?.stop();
    } on Object catch (_) {}
  }

  Future<void> _handleHttpRequest(HttpRequest request) async {
    var headersCommitted = false;
    try {
      final backend = _backendTransport;
      final client = _proxyClient;
      final authToken = _internalAuthToken;
      if (backend == null || client == null || authToken == null) {
        headersCommitted = true;
        await _writeTextResponse(
          request.response,
          HttpStatus.serviceUnavailable,
          'Service Unavailable',
        );
        return;
      }

      final String? hostHeader;
      final String? origin;
      final String? incomingSessionId;
      try {
        // Note: dart:io HttpServer uses last-Host-wins while parsing (so
        // request.headers['host'] has length 1 even when multiple Host lines
        // are sent); duplicate Origin and Mcp-Session-Id are rejected below.
        hostHeader = _singleHeaderValue(
          request.headers,
          HttpHeaders.hostHeader,
        );
        origin = _singleHeaderValue(request.headers, 'origin');
        incomingSessionId = _singleHeaderValue(
          request.headers,
          'mcp-session-id',
        );
      } on _DuplicateHeaderException catch (error) {
        headersCommitted = true;
        await _writeTextResponse(
          request.response,
          HttpStatus.badRequest,
          'Bad Request: duplicate header ${error.name}',
        );
        return;
      }

      if (!_isAllowedHost(hostHeader)) {
        headersCommitted = true;
        await _writeTextResponse(
          request.response,
          HttpStatus.forbidden,
          'Forbidden: blocked by DNS rebinding protection',
        );
        return;
      }

      final trimmedOrigin = origin?.trim();
      final normalizedOrigin = trimmedOrigin == null
          ? null
          : _normalizeOrigin(trimmedOrigin);
      final originAllowed =
          normalizedOrigin != null &&
          _normalizedAllowedOrigins.contains(normalizedOrigin);
      if (origin != null && !originAllowed) {
        headersCommitted = true;
        await _writeTextResponse(
          request.response,
          HttpStatus.forbidden,
          'Forbidden: origin not allowed',
        );
        return;
      }

      if (request.uri.path != path) {
        headersCommitted = true;
        await _writeTextResponse(
          request.response,
          HttpStatus.notFound,
          'Not Found',
        );
        return;
      }

      List<int>? bodyBytes;
      if (request.method == 'POST' || request.method == 'PUT') {
        if (request.contentLength > maxRequestBodyBytes) {
          headersCommitted = true;
          await _writeTextResponse(
            request.response,
            HttpStatus.requestEntityTooLarge,
            'Payload Too Large',
          );
          return;
        }
        try {
          bodyBytes = await _readBodyWithLimits(request);
        } on _BodyReadAbortedException catch (aborted) {
          headersCommitted = true;
          try {
            request.response.persistentConnection = false;
            await _writeTextResponse(
              request.response,
              aborted.statusCode,
              aborted.reason,
            );
          } finally {
            unawaited(aborted.subscription.cancel().catchError((Object _) {}));
          }
          return;
        } on Object {
          await _safeAbortOrErrorResponse(
            request.response,
            statusCode: HttpStatus.badRequest,
            body: 'Bad Request',
            headersCommitted: false,
          );
          headersCommitted = true;
          return;
        }
      }

      final requestHopByHop = _connectionHeaderTokens(request.headers);
      if (requestHopByHop.contains('mcp-session-id') ||
          requestHopByHop.contains('mcp-protocol-version')) {
        headersCommitted = true;
        await _writeTextResponse(
          request.response,
          HttpStatus.badRequest,
          'Bad Request: Connection header must not strip MCP headers',
        );
        return;
      }

      if (incomingSessionId != null &&
          _sessionTimers.containsKey(incomingSessionId)) {
        _touchSession(incomingSessionId);
      }

      final targetUri = _backendUri(
        backend.boundPort,
        query: request.uri.hasQuery ? request.uri.query : null,
      );
      HttpClientRequest? backendReq;
      StreamIterator<List<int>>? backendIter;
      var proxyCompleted = false;
      var clientDisconnected = false;
      void handleClientDisconnect() {
        if (!proxyCompleted) {
          clientDisconnected = true;
          backendReq?.abort();
          final iter = backendIter;
          if (iter != null) {
            unawaited(iter.cancel().catchError((Object _, StackTrace _) {}));
          }
        }
      }

      unawaited(
        request.response.done.then(
          (_) => handleClientDisconnect(),
          onError: (Object _, StackTrace _) => handleClientDisconnect(),
        ),
      );
      try {
        backendReq = await client.openUrl(request.method, targetUri);
        if (clientDisconnected) {
          backendReq.abort();
          return;
        }
        backendReq.followRedirects = false;
        request.headers.forEach((name, values) {
          final lower = name.toLowerCase();
          if (lower == 'host' ||
              lower == 'content-length' ||
              lower == 'origin' ||
              lower == _internalAuthHeader ||
              _hopByHopHeaders.contains(lower) ||
              requestHopByHop.contains(lower)) {
            return;
          }
          for (final value in values) {
            backendReq!.headers.add(name, value);
          }
        });
        backendReq.headers.set('host', '127.0.0.1:${backend.boundPort}');
        backendReq.headers.set(_internalAuthHeader, authToken);
        if (bodyBytes != null) {
          backendReq.contentLength = bodyBytes.length;
          backendReq.add(bodyBytes);
        }

        final backendRes = await backendReq.close();
        if (clientDisconnected) {
          unawaited(
            backendRes
                .listen((_) {}, onError: (Object _, StackTrace _) {})
                .cancel()
                .catchError((Object _, StackTrace _) {}),
          );
          return;
        }
        final responseSessionId = _singleHeaderValueOrFirst(
          backendRes.headers,
          'mcp-session-id',
        );
        if (responseSessionId != null &&
            request.method == 'POST' &&
            backendRes.statusCode < 400 &&
            (incomingSessionId == null ||
                !_sessionTimers.containsKey(responseSessionId))) {
          _registerSession(responseSessionId);
        } else if (request.method == 'DELETE' &&
            incomingSessionId != null &&
            backendRes.statusCode < 400) {
          _sessionTimers.remove(incomingSessionId)?.cancel();
        }

        request.response.statusCode = backendRes.statusCode;
        final isSse =
            backendRes.headers.contentType?.mimeType == 'text/event-stream';
        final responseHopByHop = _connectionHeaderTokens(backendRes.headers);
        backendRes.headers.forEach((name, values) {
          final lower = name.toLowerCase();
          if (lower == 'content-length' ||
              _hopByHopHeaders.contains(lower) ||
              responseHopByHop.contains(lower)) {
            return;
          }
          if (!originAllowed && lower.startsWith('access-control-')) return;
          if (originAllowed &&
              (lower == 'access-control-allow-origin' ||
                  lower == 'access-control-allow-credentials')) {
            return;
          }
          for (final value in values) {
            request.response.headers.add(name, value);
          }
        });
        if (originAllowed && trimmedOrigin != null) {
          request.response.headers.set(
            'access-control-allow-origin',
            trimmedOrigin,
          );
          request.response.headers.set(
            'access-control-allow-credentials',
            'true',
          );
        }

        if (isSse) {
          request.response.bufferOutput = false;
        }

        final iter = StreamIterator<List<int>>(backendRes);
        backendIter = iter;
        try {
          if (clientDisconnected) {
            return;
          }
          while (await iter.moveNext()) {
            if (clientDisconnected) {
              return;
            }
            headersCommitted = true;
            request.response.add(iter.current);
            if (isSse) {
              await request.response.flush();
            }
          }
        } finally {
          backendIter = null;
          unawaited(iter.cancel().catchError((Object _, StackTrace _) {}));
        }
        proxyCompleted = true;
        headersCommitted = true;
        await request.response.close();
      } on Object {
        proxyCompleted = true;
        backendReq?.abort();
        await _safeAbortOrErrorResponse(
          request.response,
          statusCode: HttpStatus.badGateway,
          body: 'Bad Gateway',
          headersCommitted: headersCommitted,
        );
        headersCommitted = true;
      }
    } on FormatException {
      await _safeAbortOrErrorResponse(
        request.response,
        statusCode: HttpStatus.badRequest,
        body: 'Bad Request',
        headersCommitted: headersCommitted,
      );
    } on HttpException {
      await _safeAbortOrErrorResponse(
        request.response,
        statusCode: HttpStatus.badRequest,
        body: 'Bad Request',
        headersCommitted: headersCommitted,
      );
    } on Object {
      await _safeAbortOrErrorResponse(
        request.response,
        statusCode: HttpStatus.internalServerError,
        body: 'Internal Server Error',
        headersCommitted: headersCommitted,
      );
    }
  }

  Uri _backendUri(int backendPort, {String? query}) => Uri(
    scheme: 'http',
    host: '127.0.0.1',
    port: backendPort,
    path: path,
    query: query,
  );

  static String _generateInternalAuthToken() {
    final random = Random.secure();
    final bytes = Uint8List(32);
    for (var i = 0; i < bytes.length; i++) {
      bytes[i] = random.nextInt(256);
    }
    return base64UrlEncode(bytes);
  }

  static bool _hasValidInternalAuth(HttpRequest request, String expectedToken) {
    final values = request.headers[_internalAuthHeader];
    if (values == null || values.length != 1) return false;
    return _constantTimeEquals(values.single, expectedToken);
  }

  static bool _constantTimeEquals(String a, String b) {
    final aUnits = a.codeUnits;
    final bUnits = b.codeUnits;
    var diff = aUnits.length ^ bUnits.length;
    for (var i = 0; i < bUnits.length; i++) {
      final aUnit = i < aUnits.length ? aUnits[i] : 0;
      diff |= aUnit ^ bUnits[i];
    }
    return diff == 0;
  }

  static String? _singleHeaderValue(HttpHeaders headers, String name) {
    final values = headers[name];
    if (values == null || values.isEmpty) return null;
    if (values.length > 1) throw _DuplicateHeaderException(name);
    return values.single;
  }

  static String? _singleHeaderValueOrFirst(HttpHeaders headers, String name) {
    final values = headers[name];
    if (values == null || values.isEmpty) return null;
    return values.first;
  }

  static Set<String> _connectionHeaderTokens(HttpHeaders headers) {
    final values = headers[HttpHeaders.connectionHeader];
    if (values == null || values.isEmpty) return const <String>{};
    final tokens = <String>{};
    for (final value in values) {
      for (final part in value.split(',')) {
        final token = part.trim().toLowerCase();
        if (token.isNotEmpty) tokens.add(token);
      }
    }
    return tokens;
  }

  static String? _normalizeOrigin(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.toLowerCase() == 'null') return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        uri.scheme.isEmpty ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.path.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    final scheme = uri.scheme.toLowerCase();
    final normalizedHost = uri.host.toLowerCase();
    final formattedHost = normalizedHost.contains(':')
        ? '[$normalizedHost]'
        : normalizedHost;
    final isDefaultPort =
        (scheme == 'http' && uri.port == 80) ||
        (scheme == 'https' && uri.port == 443);
    final portPart = uri.hasPort && !isDefaultPort ? ':${uri.port}' : '';
    return '$scheme://$formattedHost$portPart';
  }

  bool _isAllowedHost(String? hostHeader) {
    if (hostHeader == null) return false;
    final trimmed = hostHeader.trim().toLowerCase();
    if (trimmed.isEmpty) return false;
    final String hostname;
    final String? portText;
    if (trimmed.startsWith('[')) {
      final closeIdx = trimmed.indexOf(']');
      if (closeIdx <= 1) return false;
      hostname = trimmed.substring(1, closeIdx);
      final rest = trimmed.substring(closeIdx + 1);
      if (rest.isEmpty) {
        portText = null;
      } else if (rest.startsWith(':')) {
        portText = rest.substring(1);
      } else {
        return false;
      }
    } else {
      if (trimmed.contains('[') || trimmed.contains(']')) return false;
      final colonIdx = trimmed.indexOf(':');
      if (colonIdx == -1) {
        hostname = trimmed;
        portText = null;
      } else {
        if (trimmed.indexOf(':', colonIdx + 1) != -1) return false;
        hostname = trimmed.substring(0, colonIdx);
        portText = trimmed.substring(colonIdx + 1);
      }
    }
    if (portText != null) {
      if (portText.isEmpty || !_digitsOnly.hasMatch(portText)) return false;
      final parsedPort = int.tryParse(portText);
      if (parsedPort == null || parsedPort < 1 || parsedPort > 65535) {
        return false;
      }
    }
    final normalizedBindHost = host.trim().toLowerCase();
    final bareBindHost =
        normalizedBindHost.startsWith('[') &&
            normalizedBindHost.endsWith(']') &&
            normalizedBindHost.length > 2
        ? normalizedBindHost.substring(1, normalizedBindHost.length - 1)
        : normalizedBindHost;
    return hostname == '127.0.0.1' ||
        hostname == 'localhost' ||
        hostname == '::1' ||
        hostname == bareBindHost;
  }

  Future<List<int>> _readBodyWithLimits(HttpRequest request) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    final completer = Completer<List<int>>();
    late final StreamSubscription<List<int>> sub;
    final timer = Timer(bodyReadTimeout, () {
      if (!completer.isCompleted) {
        // Pause while the caller writes 408/413; cancelling immediately in
        // dart:io aborts the underlying socket before response headers flush.
        // The caller cancels this subscription in finally after close().
        sub.pause();
        completer.completeError(
          _BodyReadAbortedException(
            HttpStatus.requestTimeout,
            'Request Timeout',
            sub,
          ),
        );
      }
    });

    sub = request.listen(
      (chunk) {
        total += chunk.length;
        if (total > maxRequestBodyBytes) {
          timer.cancel();
          sub.pause();
          if (!completer.isCompleted) {
            completer.completeError(
              _BodyReadAbortedException(
                HttpStatus.requestEntityTooLarge,
                'Payload Too Large',
                sub,
              ),
            );
          }
          return;
        }
        builder.add(chunk);
      },
      onError: (Object error, StackTrace stack) {
        timer.cancel();
        if (!completer.isCompleted) {
          completer.completeError(error, stack);
        }
      },
      onDone: () {
        timer.cancel();
        if (!completer.isCompleted) {
          completer.complete(builder.takeBytes());
        }
      },
      cancelOnError: true,
    );

    return completer.future;
  }

  void _registerSession(String sessionId) {
    _touchSession(sessionId);
    while (_sessionTimers.length > maxSessions) {
      final oldestId = _sessionTimers.keys.first;
      _evictSession(oldestId);
    }
  }

  void _touchSession(String sessionId) {
    _sessionTimers.remove(sessionId)?.cancel();
    _sessionTimers[sessionId] = Timer(
      sessionIdleTtl,
      () => _evictSession(sessionId),
    );
  }

  void _evictSession(String sessionId) {
    _sessionTimers.remove(sessionId)?.cancel();
    final backend = _backendTransport;
    final client = _proxyClient;
    final authToken = _internalAuthToken;
    if (backend == null || client == null || authToken == null) return;
    unawaited(() async {
      try {
        final req = await client
            .deleteUrl(_backendUri(backend.boundPort))
            .timeout(const Duration(seconds: 2));
        req.headers.set('host', '127.0.0.1:${backend.boundPort}');
        req.headers.set(_internalAuthHeader, authToken);
        req.headers.set('mcp-session-id', sessionId);
        final res = await req.close().timeout(const Duration(seconds: 2));
        await res.drain<void>().timeout(const Duration(seconds: 2));
      } on Object {
        // Best-effort cleanup when evicting idle/overflow sessions.
      }
    }());
  }

  Future<void> _writeTextResponse(
    HttpResponse response,
    int statusCode,
    String body,
  ) async {
    response
      ..statusCode = statusCode
      ..write(body);
    await response.close();
  }

  Future<void> _safeAbortOrErrorResponse(
    HttpResponse response, {
    required int statusCode,
    required String body,
    required bool headersCommitted,
  }) async {
    if (!headersCommitted) {
      try {
        response.statusCode = statusCode;
        response.write(body);
      } on Object {
        // Headers may already have been sent or response already closed.
      }
    }
    try {
      await response.close();
    } on Object {
      // Response may already be closed/aborted by client disconnect.
    }
  }
}

class _BodyReadAbortedException implements Exception {
  const _BodyReadAbortedException(
    this.statusCode,
    this.reason,
    this.subscription,
  );

  final int statusCode;
  final String reason;
  final StreamSubscription<List<int>> subscription;
}

class _DuplicateHeaderException implements Exception {
  const _DuplicateHeaderException(this.name);

  final String name;
}
