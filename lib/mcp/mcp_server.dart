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
  ToolCallbackRegistry? _cachedAuditedRegistry;
  final LinkedHashMap<String, Timer> _sessionTimers =
      LinkedHashMap<String, Timer>();

  /// Port actually bound (differs from [port] when port 0 was requested).
  int get boundPort => _frontendServer?.port ?? port;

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
  Future<void> start() async {
    if (_frontendServer != null || _backendTransport != null) {
      throw StateError('MCP server already started');
    }
    final backend = StreamableMcpServer(
      serverFactory: (_) => buildServer(),
      host: '127.0.0.1',
      port: 0,
      path: path,
      enableJsonResponse: enableJsonResponse,
    );
    await backend.start();
    try {
      final frontend = await HttpServer.bind(host, port);
      _backendTransport = backend;
      _frontendServer = frontend;
      _proxyClient = HttpClient()..findProxy = (_) => 'DIRECT';
      frontend.listen(_handleHttpRequest);
    } catch (_) {
      await backend.stop();
      rethrow;
    }
  }

  Future<void> stop() async {
    for (final timer in _sessionTimers.values) {
      timer.cancel();
    }
    _sessionTimers.clear();

    final frontend = _frontendServer;
    _frontendServer = null;
    await frontend?.close(force: true);

    final client = _proxyClient;
    _proxyClient = null;
    client?.close(force: true);

    final backend = _backendTransport;
    _backendTransport = null;
    await backend?.stop();
  }

  Future<void> _handleHttpRequest(HttpRequest request) async {
    final backend = _backendTransport;
    final client = _proxyClient;
    if (backend == null || client == null) {
      await _writeTextResponse(
        request.response,
        HttpStatus.serviceUnavailable,
        'Service Unavailable',
      );
      return;
    }

    if (!_isAllowedHost(request.headers.value(HttpHeaders.hostHeader))) {
      await _writeTextResponse(
        request.response,
        HttpStatus.forbidden,
        'Forbidden: blocked by DNS rebinding protection',
      );
      return;
    }

    final origin = request.headers.value('origin');
    final originAllowed = origin != null && allowedOrigins.contains(origin);
    if (origin != null && !originAllowed) {
      await _writeTextResponse(
        request.response,
        HttpStatus.forbidden,
        'Forbidden: origin not allowed',
      );
      return;
    }

    List<int>? bodyBytes;
    if (request.method == 'POST' || request.method == 'PUT') {
      if (request.contentLength > maxRequestBodyBytes) {
        await _writeTextResponse(
          request.response,
          HttpStatus.requestEntityTooLarge,
          'Payload Too Large',
        );
        return;
      }
      try {
        bodyBytes = await _readBodyWithLimits(request);
      } on _BodyTooLargeException {
        await _writeTextResponse(
          request.response,
          HttpStatus.requestEntityTooLarge,
          'Payload Too Large',
        );
        return;
      } on TimeoutException {
        await _writeTextResponse(
          request.response,
          HttpStatus.requestTimeout,
          'Request Timeout',
        );
        return;
      }
    }

    final incomingSessionId = request.headers.value('mcp-session-id');
    if (incomingSessionId != null &&
        _sessionTimers.containsKey(incomingSessionId)) {
      _touchSession(incomingSessionId);
    }

    final query = request.uri.hasQuery ? '?${request.uri.query}' : '';
    final targetUri = Uri.parse(
      'http://127.0.0.1:${backend.boundPort}${request.uri.path}$query',
    );
    HttpClientRequest? backendReq;
    try {
      backendReq = await client.openUrl(request.method, targetUri);
      backendReq.followRedirects = false;
      request.headers.forEach((name, values) {
        final lower = name.toLowerCase();
        if (lower == 'host' || lower == 'content-length') return;
        if (lower == 'origin' && !originAllowed) return;
        for (final value in values) {
          backendReq!.headers.add(name, value);
        }
      });
      backendReq.headers.set('host', '127.0.0.1:${backend.boundPort}');
      if (bodyBytes != null) {
        backendReq.contentLength = bodyBytes.length;
        backendReq.add(bodyBytes);
      }

      final backendRes = await backendReq.close();
      final responseSessionId = backendRes.headers.value('mcp-session-id');
      if (responseSessionId != null &&
          request.method == 'POST' &&
          incomingSessionId == null) {
        _registerSession(responseSessionId);
      } else if (request.method == 'DELETE' &&
          incomingSessionId != null &&
          backendRes.statusCode < 400) {
        _sessionTimers.remove(incomingSessionId)?.cancel();
      }

      request.response.statusCode = backendRes.statusCode;
      final isSse =
          backendRes.headers.contentType?.mimeType == 'text/event-stream';
      backendRes.headers.forEach((name, values) {
        final lower = name.toLowerCase();
        if (lower == 'transfer-encoding' || lower == 'content-length') return;
        if (!originAllowed && lower.startsWith('access-control-')) return;
        for (final value in values) {
          request.response.headers.add(name, value);
        }
      });

      if (isSse) {
        request.response.bufferOutput = false;
      }

      await for (final chunk in backendRes) {
        request.response.add(chunk);
        if (isSse) {
          await request.response.flush();
        }
      }
      await request.response.close();
    } on Object {
      backendReq?.abort();
      try {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
      } on Object {
        // Response may already be closed/aborted by client disconnect.
      }
    }
  }

  bool _isAllowedHost(String? hostHeader) {
    if (hostHeader == null || hostHeader.trim().isEmpty) return false;
    final trimmed = hostHeader.trim().toLowerCase();
    final String hostname;
    if (trimmed.startsWith('[')) {
      final closeIdx = trimmed.indexOf(']');
      if (closeIdx <= 1) return false;
      hostname = trimmed.substring(1, closeIdx);
    } else {
      final colonIdx = trimmed.indexOf(':');
      hostname = colonIdx == -1 ? trimmed : trimmed.substring(0, colonIdx);
    }
    return hostname == '127.0.0.1' ||
        hostname == 'localhost' ||
        hostname == '::1' ||
        hostname == host.toLowerCase();
  }

  Future<List<int>> _readBodyWithLimits(HttpRequest request) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    final completer = Completer<List<int>>();
    late final StreamSubscription<List<int>> sub;
    final timer = Timer(bodyReadTimeout, () {
      if (!completer.isCompleted) {
        sub.pause();
        completer.completeError(TimeoutException('Body read timeout'));
      }
    });

    sub = request.listen(
      (chunk) {
        total += chunk.length;
        if (total > maxRequestBodyBytes) {
          timer.cancel();
          sub.pause();
          if (!completer.isCompleted) {
            completer.completeError(const _BodyTooLargeException());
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
    if (backend == null || client == null) return;
    unawaited(() async {
      try {
        final req = await client.deleteUrl(
          Uri.parse('http://127.0.0.1:${backend.boundPort}$path'),
        );
        req.headers.set('host', '127.0.0.1:${backend.boundPort}');
        req.headers.set('mcp-session-id', sessionId);
        final res = await req.close().timeout(const Duration(seconds: 2));
        await res.drain<void>();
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
}

class _BodyTooLargeException implements Exception {
  const _BodyTooLargeException();
}
