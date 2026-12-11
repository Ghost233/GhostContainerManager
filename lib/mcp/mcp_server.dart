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
    McpToolAuditor? auditor,
  }) : _systemService = systemService,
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

  StreamableMcpServer? _transport;

  /// Port actually bound (differs from [port] when port 0 was requested).
  int get boundPort => _transport?.boundPort ?? port;

  bool get running => _transport != null;

  /// Builds a protocol server with the slim two-tool surface registered.
  /// Exposed so the stdio path and tests can attach their own transports.
  ///
  /// 精简注册模式（2026-10-26 用户拍板）：tools/list 只暴露 gcm_help 与
  /// gcm_call；35 个业务工具收集进 [ToolCallbackRegistry]，由 gcm_call
  /// 按名分发。业务工具的 callback 仍经 AuditedMcpServer 审计包装——
  /// 分发时调用的是 registry 里未包装的原始 callback，审计由 gcm_call
  /// 自身注册时的包装覆盖（记录名为 gcm_call；工具粒度的审计见
  /// [GcmMcpServer._auditedRegistry]）。
  McpServer buildServer() {
    final server = AuditedMcpServer(
      serverInfo,
      auditor: auditor,
      options: McpServerOptions(
        instructions:
            'Provides container management on macOS. The selected workflow uses '
            'Docker-compatible interfaces and standard Docker Compose, independent '
            'of the underlying engine. This server '
            'exposes exactly two tools: gcm_help lists every available '
            'management tool (grouped by domain, with parameters and risk '
            'annotations), and gcm_call invokes one of them by name. Always '
            'call gcm_help first to discover tool names and arguments. '
            'Every gcm_help response carries a catalogRevision hash: cache '
            'the catalog by it and re-fetch with gcm_help only when it '
            'changes. For containers belonging to a project, read or create a '
            'project-maintained Docker Compose file and environment configuration to fix '
            'runtime parameters. Validate with docker compose config and prefer '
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
            'ownership, dependencies and replacements per project; return a '
            'cleanup plan for agent approval before deleting approved resources. '
            'Do not forcibly stop running old containers to replace them. '
            'Confirm with the user before calling tools whose catalog entry '
            'has destructiveHint: true.'
            '\n\nFor local Kubernetes tests, record the workspace, target ID, '
            'namespace name and UID, test round ID, and Deployments and '
            'Services applied for the task. Before closing the task, including '
            'after failure or cancellation, check the round with '
            'kubernetes_workspace_test_status and check its services with '
            'kubernetes_resource_list. Collect needed logs with '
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
            'scaling it down via the project Kubernetes workflow. GCM MCP '
            'has no dedicated Deployment stop tool. Report the action as '
            'pending when it cannot be performed or verified.',
      ),
    );
    registerCatalogTools(server, _auditedRegistry(server));
    return server;
  }

  /// Collects business-tool definitions, re-registering each with the same
  /// audit wrapper the direct-registration path produced (tool name,
  /// success, duration — no arguments/results). Metadata is re-registered
  /// verbatim so the audited registry keeps the full definition snapshot.
  ToolCallbackRegistry _auditedRegistry(AuditedMcpServer server) {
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
    return audited;
  }

  /// Starts the Streamable HTTP transport on 127.0.0.1.
  Future<void> start() async {
    if (_transport != null) {
      throw StateError('MCP server already started');
    }
    final transport = StreamableMcpServer(
      serverFactory: (_) => buildServer(),
      host: host,
      port: port,
      path: path,
      enableJsonResponse: enableJsonResponse,
    );
    await transport.start();
    _transport = transport;
  }

  Future<void> stop() async {
    final transport = _transport;
    _transport = null;
    await transport?.stop();
  }
}
