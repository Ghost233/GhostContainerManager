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

  static const String _corsMaxAgeSeconds = '86400';
  static const List<String> _defaultCorsAllowedHeaders = <String>[
    'Origin',
    'X-Requested-With',
    'Content-Type',
    'Accept',
    'Mcp-Session-Id',
    'Last-Event-ID',
    'Authorization',
    'MCP-Protocol-Version',
    'Mcp-Method',
    'Mcp-Name',
  ];
  static final RegExp _digitsOnly = RegExp(r'^[0-9]+$');
  static final RegExp _httpTokenPattern = RegExp(
    r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$",
  );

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

  HttpServer? _httpServer;
  Zone? _serverZone;
  bool _starting = false;
  Future<void>? _startFuture;
  Future<void>? _stopFuture;
  int _lifecycleEpoch = 0;
  int _startEpoch = 0;
  ToolCallbackRegistry? _cachedAuditedRegistry;
  final LinkedHashMap<String, _McpSession> _sessions =
      LinkedHashMap<String, _McpSession>();
  final Set<_StatelessSession> _activeStatelessSessions =
      Set<_StatelessSession>.identity();
  int _pendingSessionInitializations = 0;
  late final String _encodedPath = Uri(path: path).toString();
  late final Set<String> _normalizedAllowedOrigins = allowedOrigins
      .map(_normalizeOrigin)
      .whereType<String>()
      .toSet();

  /// Port actually bound (differs from [port] when port 0 was requested).
  int get boundPort => _httpServer?.port ?? port;

  /// Number of currently tracked active stateful HTTP sessions (for tests).
  int get debugActiveSessionCount => _sessions.length;

  bool get running => _httpServer != null;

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

  /// Starts a single [HttpServer] on [host]:[port] that enforces HTTP security
  /// gates and session limits before dispatching directly to per-session
  /// [StreamableHTTPServerTransport] instances.
  Future<void> start() {
    if (_starting || _httpServer != null) {
      return Future<void>.error(StateError('MCP server already started'));
    }
    _starting = true;
    final epoch = ++_lifecycleEpoch;
    _startEpoch = epoch;
    final pendingStop = _stopFuture;
    _pendingSessionInitializations = 0;
    late final Future<void> tracked;
    tracked = _startInternal(epoch, pendingStop: pendingStop).whenComplete(() {
      if (identical(_startFuture, tracked)) {
        _startFuture = null;
      }
      _starting = false;
    });
    _startFuture = tracked;
    return tracked;
  }

  Future<void> _startInternal(int epoch, {Future<void>? pendingStop}) async {
    if (pendingStop != null) {
      try {
        await pendingStop;
      } on Object catch (_) {}
      if (_lifecycleEpoch != epoch) {
        throw StateError('MCP server stopped while starting');
      }
    }
    final bound = Completer<({HttpServer server, Zone zone})>();
    runZonedGuarded(
      () {
        final serverZone = Zone.current;
        HttpServer.bind(host, port).then(
          (server) {
            if (!bound.isCompleted) {
              bound.complete((server: server, zone: serverZone));
            } else {
              unawaited(server.close(force: true).catchError((Object _) {}));
            }
          },
          onError: (Object error, StackTrace stack) {
            if (!bound.isCompleted) {
              bound.completeError(error, stack);
            }
          },
        );
      },
      (Object error, StackTrace stack) {
        if (!bound.isCompleted) {
          bound.completeError(error, stack);
        }
        // Trap unhandled async errors from dart:io's HttpServer or mcp_dart's
        // StreamableHTTPServerTransport (e.g. unguarded response.done.then on
        // standalone SSE disconnects or late sends after client abort) so they
        // cannot escape to the root zone.
      },
    );

    HttpServer? server;
    Zone? serverZone;
    try {
      final result = await bound.future;
      server = result.server;
      serverZone = result.zone;
      if (_lifecycleEpoch != epoch) {
        throw StateError('MCP server stopped while starting');
      }
      _httpServer = server;
      _serverZone = serverZone;
      serverZone.run(() {
        server!.listen((request) {
          unawaited(_handleHttpRequest(request, epoch));
        }, onError: (Object _, StackTrace _) {});
      });
    } catch (_) {
      if (identical(_httpServer, server)) {
        _httpServer = null;
        _serverZone = null;
      }
      final toClose = server;
      if (toClose != null) {
        await _runInServerZone(serverZone, () async {
          try {
            await toClose.close(force: true);
          } on Object catch (_) {}
        });
      }
      rethrow;
    }
  }

  Future<void> _runInServerZone(
    Zone? serverZone,
    Future<void> Function() action,
  ) async {
    if (serverZone != null && !Zone.current.inSameErrorZone(serverZone)) {
      final done = Completer<void>();
      serverZone.run(() {
        action().whenComplete(() {
          if (!done.isCompleted) done.complete();
        });
      });
      await done.future;
    } else {
      await action();
    }
  }

  Future<void> stop() {
    final stopEpoch = ++_lifecycleEpoch;
    final previous = _stopFuture;
    // Capture pendingStart synchronously so this stop() only waits for a
    // start() initiated before it, keeping the start/stop wait graph acyclic.
    final pendingStart = _startFuture;
    late final Future<void> current;
    current =
        () async {
          if (previous != null) {
            try {
              await previous;
            } on Object catch (_) {}
            if (_startEpoch > stopEpoch) return;
          }
          if (pendingStart != null) {
            try {
              await pendingStart;
            } on Object catch (_) {}
            if (_startEpoch > stopEpoch) return;
          }

          final server = _httpServer;
          final serverZone = _serverZone;
          _httpServer = null;
          _serverZone = null;
          _pendingSessionInitializations = 0;

          final sessions = _sessions.values.toList(growable: false);
          _sessions.clear();
          for (final session in sessions) {
            session.idleTimer?.cancel();
            session.idleTimer = null;
            session.closed = true;
          }

          final stateless = _activeStatelessSessions.toList(growable: false);
          _activeStatelessSessions.clear();

          await _runInServerZone(serverZone, () async {
            try {
              await server?.close(force: true);
            } on Object catch (_) {}
            await Future.wait(<Future<void>>[
              for (final session in sessions) _closeSession(session),
              for (final entry in stateless) _closeStatelessSession(entry),
            ]);
          });
        }().whenComplete(() {
          if (identical(_stopFuture, current)) {
            _stopFuture = null;
          }
        });
    _stopFuture = current;
    return current;
  }

  bool _isActiveEpoch(int epoch) =>
      _httpServer != null && _lifecycleEpoch == epoch;

  Future<void> _handleHttpRequest(HttpRequest request, int epoch) async {
    var headersCommitted = false;
    try {
      if (!_isActiveEpoch(epoch)) {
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
      final String? protocolVersionHeader;
      try {
        // Note: dart:io HttpServer uses last-Host-wins while parsing (so
        // request.headers['host'] has length 1 even when multiple Host lines
        // are sent); duplicate Origin, Mcp-Session-Id, and other single-valued
        // MCP headers are rejected below before mcp_dart calls headers.value().
        hostHeader = _singleHeaderValue(
          request.headers,
          HttpHeaders.hostHeader,
        );
        origin = _singleHeaderValue(request.headers, 'origin');
        incomingSessionId = _singleHeaderValue(
          request.headers,
          'mcp-session-id',
        );
        protocolVersionHeader = _singleHeaderValue(
          request.headers,
          'mcp-protocol-version',
        );
        _singleHeaderValue(request.headers, 'mcp-method');
        _singleHeaderValue(request.headers, 'mcp-name');
        _singleHeaderValue(request.headers, 'last-event-id');
        _singleHeaderValue(request.headers, HttpHeaders.contentTypeHeader);
        request.headers.forEach((name, values) {
          if (values.length > 1 &&
              name.toLowerCase().startsWith('mcp-param-')) {
            throw _DuplicateHeaderException(name.toLowerCase());
          }
        });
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

      if (request.uri.hasFragment ||
          _rawRequestPath(request.uri) != _encodedPath) {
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

      if (!_isActiveEpoch(epoch)) {
        headersCommitted = true;
        await _writeTextResponse(
          request.response,
          HttpStatus.serviceUnavailable,
          'Service Unavailable',
        );
        return;
      }

      _applyCorsHeaders(
        request,
        request.response,
        originAllowed: originAllowed,
        trimmedOrigin: trimmedOrigin,
      );

      if (request.method == 'OPTIONS') {
        headersCommitted = true;
        request.response.statusCode = HttpStatus.ok;
        await request.response.close();
        return;
      }

      final trimmedProtocolVersion = protocolVersionHeader?.trim();
      final requiresStateless = _requiresStatelessTransport(
        trimmedProtocolVersion,
      );

      if (request.method == 'POST') {
        await _handlePostRequest(
          request,
          epoch,
          bodyBytes: bodyBytes!,
          incomingSessionId: incomingSessionId,
          trimmedProtocolVersion: trimmedProtocolVersion,
        );
      } else if (requiresStateless) {
        await _handleStatelessRequest(request, epoch);
      } else if (request.method == 'GET') {
        await _handleGetRequest(request, incomingSessionId: incomingSessionId);
      } else if (request.method == 'DELETE') {
        await _handleDeleteRequest(
          request,
          incomingSessionId: incomingSessionId,
        );
      } else {
        headersCommitted = true;
        request.response.headers.set(
          HttpHeaders.allowHeader,
          'GET, POST, DELETE, OPTIONS',
        );
        await _writeTextResponse(
          request.response,
          HttpStatus.methodNotAllowed,
          'Method Not Allowed',
        );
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

  Future<void> _handlePostRequest(
    HttpRequest request,
    int epoch, {
    required List<int> bodyBytes,
    required String? incomingSessionId,
    required String? trimmedProtocolVersion,
  }) async {
    if (trimmedProtocolVersion != null &&
        trimmedProtocolVersion.isNotEmpty &&
        !allSupportedProtocolVersions.contains(trimmedProtocolVersion)) {
      Object? parsedForId;
      try {
        parsedForId = jsonDecode(utf8.decode(bodyBytes));
      } on Object {
        // Unsupported-version response takes precedence; id stays null.
      }
      await _writeJsonRpcErrorResponse(
        request.response,
        httpStatus: HttpStatus.badRequest,
        errorCode: ErrorCode.unsupportedProtocolVersion,
        id: _extractRequestId(parsedForId),
        message: 'Unsupported protocol version',
        data: <String, Object?>{
          'requested': trimmedProtocolVersion,
          'supported': allSupportedProtocolVersions,
        },
      );
      return;
    }

    final mediaPreflightError = _postMediaPreflightError(request);

    final Object? body;
    try {
      body = jsonDecode(utf8.decode(bodyBytes));
    } on Object {
      if (mediaPreflightError != null) {
        await _writeJsonRpcErrorResponse(
          request.response,
          httpStatus: mediaPreflightError.httpStatus,
          errorCode: ErrorCode.connectionClosed,
          message: mediaPreflightError.message,
        );
        return;
      }
      if (incomingSessionId != null &&
          !_sessions.containsKey(incomingSessionId) &&
          !_requiresStatelessTransport(trimmedProtocolVersion)) {
        await _writeJsonRpcErrorResponse(
          request.response,
          httpStatus: HttpStatus.notFound,
          errorCode: ErrorCode.connectionClosed,
          message: 'Session not found',
        );
        return;
      }
      await _writeJsonRpcErrorResponse(
        request.response,
        httpStatus: HttpStatus.badRequest,
        errorCode: ErrorCode.parseError,
        message: 'Parse error',
      );
      return;
    }

    final requestId = _extractRequestId(body);
    if (mediaPreflightError != null) {
      await _writeJsonRpcErrorResponse(
        request.response,
        httpStatus: mediaPreflightError.httpStatus,
        errorCode: ErrorCode.connectionClosed,
        id: requestId,
        message: mediaPreflightError.message,
      );
      return;
    }

    if (body is List) {
      await _writeJsonRpcErrorResponse(
        request.response,
        httpStatus: HttpStatus.badRequest,
        errorCode: ErrorCode.invalidRequest,
        message: 'Invalid Request: Batch JSON-RPC payloads are not supported',
      );
      return;
    }

    if (body is! Map) {
      await _writeJsonRpcErrorResponse(
        request.response,
        httpStatus: HttpStatus.badRequest,
        errorCode: ErrorCode.invalidRequest,
        message:
            'Invalid Request: POST body must contain a JSON-RPC message object',
      );
      return;
    }

    final bodyMap = body is Map<String, dynamic>
        ? body
        : body.cast<String, dynamic>();
    final isStateless = _isStatelessRequest(trimmedProtocolVersion, bodyMap);

    if (incomingSessionId != null &&
        !_sessions.containsKey(incomingSessionId) &&
        !isStateless) {
      await _writeJsonRpcErrorResponse(
        request.response,
        httpStatus: HttpStatus.notFound,
        errorCode: ErrorCode.connectionClosed,
        id: requestId,
        message: 'Session not found',
      );
      return;
    }

    if (isStateless) {
      await _handleStatelessRequest(
        request,
        epoch,
        parsedBody: bodyMap,
        connectServer: true,
      );
      return;
    }

    if (incomingSessionId != null) {
      final session = _sessions[incomingSessionId];
      if (session == null || session.closed) {
        await _writeJsonRpcErrorResponse(
          request.response,
          httpStatus: HttpStatus.notFound,
          errorCode: ErrorCode.connectionClosed,
          id: requestId,
          message: 'Session not found',
        );
        return;
      }
      _touchSession(incomingSessionId, session);
      await _dispatchToTransport(session.transport, request, bodyMap);
      return;
    }

    if (bodyMap['method'] == Method.initialize) {
      await _handleInitializeRequest(
        request,
        epoch,
        bodyMap: bodyMap,
        requestId: requestId,
      );
      return;
    }

    await _writeJsonRpcErrorResponse(
      request.response,
      httpStatus: HttpStatus.badRequest,
      errorCode: ErrorCode.connectionClosed,
      id: requestId,
      message: 'Bad Request: No valid session ID provided or not an initialization request',
    );
  }

  Future<void> _handleInitializeRequest(
    HttpRequest request,
    int epoch, {
    required Map<String, dynamic> bodyMap,
    required Object? requestId,
  }) async {
    // Validate the initialize envelope before reserving a session slot so a
    // malformed payload cannot evict an active LRU session or leak parser text.
    final JsonRpcMessage parsedMessage;
    try {
      parsedMessage = JsonRpcMessage.fromJson(bodyMap);
    } on Object {
      final hasRequestEnvelope =
          bodyMap['jsonrpc'] == jsonRpcVersion &&
          bodyMap['method'] is String &&
          requestId != null &&
          !bodyMap.containsKey('result') &&
          !bodyMap.containsKey('error');
      await _writeJsonRpcErrorResponse(
        request.response,
        httpStatus: HttpStatus.badRequest,
        errorCode: hasRequestEnvelope
            ? ErrorCode.invalidParams
            : ErrorCode.invalidRequest,
        id: requestId,
        message: hasRequestEnvelope ? 'Invalid params' : 'Invalid Request',
      );
      return;
    }

    if (parsedMessage is! JsonRpcRequest ||
        parsedMessage.method != Method.initialize) {
      await _writeJsonRpcErrorResponse(
        request.response,
        httpStatus: HttpStatus.badRequest,
        errorCode: ErrorCode.connectionClosed,
        id: requestId,
        message: 'Bad Request: No valid session ID provided or not an initialization request',
      );
      return;
    }

    // Construct server & transport before reserving a slot or evicting an LRU
    // session so a synchronous throw from buildServer() cannot leak a slot.
    var slotConsumed = false;
    var registered = false;
    final mcpServer = buildServer();
    late final StreamableHTTPServerTransport transport;
    late final _McpSession session;

    void releaseReservedSlot() {
      if (slotConsumed) return;
      slotConsumed = true;
      if (_lifecycleEpoch == epoch && _pendingSessionInitializations > 0) {
        _pendingSessionInitializations--;
      }
    }

    void handleClosed() {
      session.transportClosed = true;
      if (session.closeHandled) return;
      session.closeHandled = true;
      final sid = session.sessionId;
      if (sid != null) {
        _removeSessionIfSame(sid, session);
      } else {
        session.idleTimer?.cancel();
        session.idleTimer = null;
        session.closed = true;
      }
      unawaited(_closeSession(session));
    }

    transport = StreamableHTTPServerTransport(
      options: StreamableHTTPServerTransportOptions(
        sessionIdGenerator: generateUUID,
        enableDnsRebindingProtection: false,
        enableJsonResponse: enableJsonResponse,
        strictProtocolVersionHeaderValidation: true,
        rejectBatchJsonRpcPayloads: true,
        onsessioninitialized: (sid) {
          session.sessionId = sid;
          releaseReservedSlot();
          if (!_isActiveEpoch(epoch)) {
            session.closed = true;
            unawaited(_closeSession(session));
            return;
          }
          registered = true;
          _touchSession(sid, session);
          _evictOverflowSessions(keepSessionId: sid);
        },
      ),
    );
    transport.onclose = handleClosed;

    session = _McpSession(server: mcpServer, transport: transport);

    // Protocol.connect replaces transport.onclose with its own handler; hook
    // mcpServer.server.onclose as well so cleanup survives connection wiring.
    final previousOnClose = mcpServer.server.onclose;
    mcpServer.server.onclose = () {
      try {
        previousOnClose?.call();
      } finally {
        handleClosed();
      }
    };

    if (!_tryReserveSessionSlot()) {
      await _writeJsonRpcErrorResponse(
        request.response,
        httpStatus: HttpStatus.serviceUnavailable,
        errorCode: ErrorCode.connectionClosed,
        id: requestId,
        message: 'Service Unavailable: maximum concurrent sessions reached',
      );
      return;
    }

    try {
      await mcpServer.connect(transport);
      if (!_isActiveEpoch(epoch)) {
        await _writeTextResponse(
          request.response,
          HttpStatus.serviceUnavailable,
          'Service Unavailable',
        );
        return;
      }
      await _dispatchToTransport(transport, request, bodyMap);
    } finally {
      releaseReservedSlot();
      if (!registered) {
        session.closed = true;
        unawaited(_closeSession(session));
      }
    }
  }

  Future<void> _handleGetRequest(
    HttpRequest request, {
    required String? incomingSessionId,
  }) async {
    if (incomingSessionId == null) {
      await _writeTextResponse(
        request.response,
        HttpStatus.badRequest,
        'Missing session ID',
      );
      return;
    }
    final session = _sessions[incomingSessionId];
    if (session == null || session.closed) {
      await _writeTextResponse(
        request.response,
        HttpStatus.notFound,
        'Session not found',
      );
      return;
    }
    _touchSession(incomingSessionId, session);
    await _dispatchToTransport(session.transport, request);
  }

  Future<void> _handleDeleteRequest(
    HttpRequest request, {
    required String? incomingSessionId,
  }) async {
    if (incomingSessionId == null) {
      await _writeTextResponse(
        request.response,
        HttpStatus.badRequest,
        'Missing session ID',
      );
      return;
    }
    final session = _sessions[incomingSessionId];
    if (session == null || session.closed) {
      await _writeTextResponse(
        request.response,
        HttpStatus.notFound,
        'Session not found',
      );
      return;
    }
    _removeSessionIfSame(incomingSessionId, session);
    try {
      await _dispatchToTransport(session.transport, request);
    } finally {
      await _closeSession(session);
    }
  }

  Future<void> _handleStatelessRequest(
    HttpRequest request,
    int epoch, {
    Map<String, dynamic>? parsedBody,
    bool connectServer = false,
  }) async {
    if (!_isActiveEpoch(epoch)) {
      await _writeTextResponse(
        request.response,
        HttpStatus.serviceUnavailable,
        'Service Unavailable',
      );
      return;
    }

    final transport = StreamableHTTPServerTransport(
      options: StreamableHTTPServerTransportOptions(
        sessionIdGenerator: () => null,
        enableDnsRebindingProtection: false,
        enableJsonResponse: enableJsonResponse,
        strictProtocolVersionHeaderValidation: true,
        rejectBatchJsonRpcPayloads: true,
      ),
    );
    final mcpServer = connectServer ? buildServer() : null;
    final entry = _StatelessSession(server: mcpServer, transport: transport);
    transport.onclose = () {
      entry.transportClosed = true;
    };
    if (mcpServer != null) {
      final previousOnClose = mcpServer.server.onclose;
      mcpServer.server.onclose = () {
        try {
          previousOnClose?.call();
        } finally {
          entry.transportClosed = true;
        }
      };
    }

    _activeStatelessSessions.add(entry);
    try {
      if (mcpServer != null) {
        await mcpServer.connect(transport);
        if (!_isActiveEpoch(epoch)) {
          await _writeTextResponse(
            request.response,
            HttpStatus.serviceUnavailable,
            'Service Unavailable',
          );
          return;
        }
      }
      await _dispatchToTransport(transport, request, parsedBody);
    } finally {
      void finishCleanup() {
        _activeStatelessSessions.remove(entry);
        unawaited(_closeStatelessSession(entry));
      }

      unawaited(
        request.response.done
            .then<void>((_) {}, onError: (Object _, StackTrace _) {})
            .whenComplete(finishCleanup),
      );
    }
  }

  Future<void> _dispatchToTransport(
    StreamableHTTPServerTransport transport,
    HttpRequest request, [
    Map<String, dynamic>? parsedBody,
  ]) async {
    try {
      await transport.handleRequest(request, parsedBody);
    } on FormatException {
      rethrow;
    } on HttpException {
      rethrow;
    } on Object {
      await _safeAbortOrErrorResponse(
        request.response,
        statusCode: HttpStatus.internalServerError,
        body: 'Internal Server Error',
        headersCommitted: false,
      );
    }
  }

  void _applyCorsHeaders(
    HttpRequest request,
    HttpResponse response, {
    required bool originAllowed,
    required String? trimmedOrigin,
  }) {
    response.headers.set(
      HttpHeaders.varyHeader,
      'Origin, Access-Control-Request-Headers',
    );
    if (!originAllowed || trimmedOrigin == null) return;
    response.headers
      ..set('Access-Control-Allow-Origin', trimmedOrigin)
      ..set('Access-Control-Allow-Credentials', 'true')
      ..set('Access-Control-Allow-Methods', 'GET, POST, DELETE, OPTIONS')
      ..set('Access-Control-Allow-Headers', _corsAllowedHeaders(request))
      ..set('Access-Control-Max-Age', _corsMaxAgeSeconds)
      ..set('Access-Control-Expose-Headers', 'Mcp-Session-Id');
  }

  static String _corsAllowedHeaders(HttpRequest request) {
    final allowedHeaders = <String>[];
    final seenHeaders = <String>{};

    void addAllowedHeader(String headerName) {
      if (seenHeaders.add(headerName.toLowerCase())) {
        allowedHeaders.add(headerName);
      }
    }

    for (final headerName in _defaultCorsAllowedHeaders) {
      addAllowedHeader(headerName);
    }

    final requestedHeaderLines =
        request.headers['access-control-request-headers'];
    if (requestedHeaderLines != null) {
      for (final line in requestedHeaderLines) {
        for (final rawName in line.split(',')) {
          final headerName = rawName.trim();
          if (headerName.isNotEmpty && _httpTokenPattern.hasMatch(headerName)) {
            addAllowedHeader(headerName);
          }
        }
      }
    }

    return allowedHeaders.join(', ');
  }

  static ({int httpStatus, String message})? _postMediaPreflightError(
    HttpRequest request,
  ) {
    final acceptedMediaTypes =
        request.headers[HttpHeaders.acceptHeader]
            ?.expand((value) => value.split(','))
            .map((value) => value.split(';').first.trim().toLowerCase())
            .where((value) => value.isNotEmpty)
            .toSet() ??
        const <String>{};
    if (!acceptedMediaTypes.contains('application/json') ||
        !acceptedMediaTypes.contains('text/event-stream')) {
      return (
        httpStatus: HttpStatus.notAcceptable,
        message:
            'Not Acceptable: Client must accept both application/json '
            'and text/event-stream',
      );
    }

    final contentType = request.headers.contentType?.mimeType.toLowerCase();
    if (contentType != 'application/json') {
      return (
        httpStatus: HttpStatus.unsupportedMediaType,
        message:
            'Unsupported Media Type: Content-Type must be application/json',
      );
    }
    return null;
  }

  static bool _requiresStatelessTransport(String? trimmedProtocolVersion) {
    if (trimmedProtocolVersion == null || trimmedProtocolVersion.isEmpty) {
      return false;
    }
    return isStatelessProtocolVersion(trimmedProtocolVersion) ||
        !allSupportedProtocolVersions.contains(trimmedProtocolVersion);
  }

  static bool _isStatelessRequest(
    String? trimmedProtocolVersion,
    Map<String, dynamic> body,
  ) {
    if (_requiresStatelessTransport(trimmedProtocolVersion)) return true;
    final bodyVersion = _bodyProtocolVersion(body);
    return bodyVersion != null &&
        (isStatelessProtocolVersion(bodyVersion) ||
            !allSupportedProtocolVersions.contains(bodyVersion));
  }

  static String? _bodyProtocolVersion(Map<String, dynamic> body) {
    final params = body['params'];
    if (params is Map) {
      final meta = params['_meta'];
      if (meta is Map) {
        final version = meta[McpMetaKey.protocolVersion];
        if (version is String) return version;
      }
    }
    final topLevelMeta = body['_meta'];
    if (topLevelMeta is Map) {
      final version = topLevelMeta[McpMetaKey.protocolVersion];
      if (version is String) return version;
    }
    return null;
  }

  static Object? _extractRequestId(Object? body) {
    if (body is! Map || !body.containsKey('id')) return null;
    final id = body['id'];
    if (id is String || id is int) return id;
    return null;
  }

  static String _rawRequestPath(Uri uri) {
    final raw = uri.toString();
    final queryIdx = raw.indexOf('?');
    final withoutQuery = queryIdx == -1 ? raw : raw.substring(0, queryIdx);
    final fragmentIdx = withoutQuery.indexOf('#');
    final withoutFragment = fragmentIdx == -1
        ? withoutQuery
        : withoutQuery.substring(0, fragmentIdx);
    if (!uri.hasAuthority) return withoutFragment;
    final schemeSep = withoutFragment.indexOf('://');
    if (schemeSep == -1) return withoutFragment;
    final pathStart = withoutFragment.indexOf('/', schemeSep + 3);
    return pathStart == -1 ? '' : withoutFragment.substring(pathStart);
  }

  static String? _singleHeaderValue(HttpHeaders headers, String name) {
    final values = headers[name];
    if (values == null || values.isEmpty) return null;
    if (values.length > 1) throw _DuplicateHeaderException(name);
    return values.single;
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

  bool _tryReserveSessionSlot() {
    while (_sessions.length + _pendingSessionInitializations >= maxSessions &&
        _sessions.isNotEmpty) {
      _evictSession(_sessions.keys.first);
    }
    if (_sessions.length + _pendingSessionInitializations >= maxSessions) {
      return false;
    }
    _pendingSessionInitializations++;
    return true;
  }

  void _touchSession(String sessionId, _McpSession session) {
    _sessions.remove(sessionId);
    _sessions[sessionId] = session;
    session.idleTimer?.cancel();
    session.idleTimer = Timer(sessionIdleTtl, () {
      if (identical(_sessions[sessionId], session)) {
        _evictSession(sessionId);
      }
    });
  }

  void _evictOverflowSessions({String? keepSessionId}) {
    while (_sessions.length > maxSessions) {
      String? victim;
      for (final key in _sessions.keys) {
        if (key != keepSessionId) {
          victim = key;
          break;
        }
      }
      if (victim == null) break;
      _evictSession(victim);
    }
  }

  void _removeSessionIfSame(String sessionId, _McpSession session) {
    if (identical(_sessions[sessionId], session)) {
      _sessions.remove(sessionId);
    }
    session.idleTimer?.cancel();
    session.idleTimer = null;
    session.closed = true;
  }

  void _evictSession(String sessionId) {
    final session = _sessions.remove(sessionId);
    if (session == null) return;
    session.idleTimer?.cancel();
    session.idleTimer = null;
    session.closed = true;
    unawaited(_closeSession(session));
  }

  Future<void> _closeSession(_McpSession session) async {
    try {
      await session.server.close();
    } on Object catch (_) {}
    if (!session.transportClosed) {
      session.transportClosed = true;
      try {
        await session.transport.close();
      } on Object catch (_) {}
    }
  }

  Future<void> _closeStatelessSession(_StatelessSession entry) async {
    try {
      await entry.server?.close();
    } on Object catch (_) {}
    if (!entry.transportClosed) {
      entry.transportClosed = true;
      try {
        await entry.transport.close();
      } on Object catch (_) {}
    }
  }

  Future<void> _writeJsonRpcErrorResponse(
    HttpResponse response, {
    required int httpStatus,
    required ErrorCode errorCode,
    required String message,
    Object? id,
    Object? data,
  }) async {
    response
      ..statusCode = httpStatus
      ..headers.contentType = ContentType.json
      ..write(
        jsonEncode(
          JsonRpcError(
            id: id,
            error: JsonRpcErrorData(
              code: errorCode.value,
              message: message,
              data: data,
            ),
          ).toJson(),
        ),
      );
    await response.close();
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
    if (!headersCommitted &&
        response.headers.contentType?.mimeType != 'text/event-stream') {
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

class _McpSession {
  _McpSession({required this.server, required this.transport});

  final McpServer server;
  final StreamableHTTPServerTransport transport;
  String? sessionId;
  Timer? idleTimer;
  bool closed = false;
  bool closeHandled = false;
  bool transportClosed = false;
}

class _StatelessSession {
  _StatelessSession({required this.server, required this.transport});

  final McpServer? server;
  final StreamableHTTPServerTransport transport;
  bool transportClosed = false;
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
