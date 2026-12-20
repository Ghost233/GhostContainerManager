/// 应用根：构建 Service/Controller 层并按就绪状态分级路由
/// （onboarding.md §4 方案 C）：
/// - CLI 未安装→ 全窗 OnboardingPage
///   （带「跳过并仅查看设置」出口）；
/// - 其余 → AppShell（自修复级在壳内显示降级横幅）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../bridge/container_bridge.dart';
import '../bridge/docker_container_bridge.dart';
import '../bridge/project_cli_adapter.dart';
import '../features/settings/mcp_settings_controller.dart';
import '../features/system/onboarding_page.dart';
import '../features/system/readiness_controller.dart';
import '../launcher/maclauncher_bridge.dart';
import '../services/app_constants.dart';
import '../services/compose_service.dart';
import '../services/container_service.dart';
import '../services/directory_registry.dart';
import '../services/image_deletion_audit.dart';
import '../services/image_service.dart';
import '../services/kubernetes_service.dart';
import '../services/local_kubernetes.dart';
import '../services/mount_service.dart';
import '../services/network_service.dart';
import '../services/project_service.dart';
import '../services/prune_guard.dart';
import '../services/registry_service.dart';
import '../services/resource_events.dart';
import '../services/system_service.dart';
import '../ui/colors.dart';
import '../ui/desktop_layout.dart';
import 'app_shell.dart';
import 'menu_bar_controller.dart';

class GhostContainerManagerApp extends StatefulWidget {
  const GhostContainerManagerApp({
    super.key,
    this.bridge,
    this.kubernetesService,
    this.enableMcp = true,
    this.enableLauncher = true,
    this.menuBarChannel,
    this.directoryRegistry,
    this.mcpPort,
  });

  /// 测试注入点：fake 桥接；缺省用 Docker 适配器。
  final ContainerBridge? bridge;
  final KubernetesService? kubernetesService;

  /// 是否按设置启动 MCP server（测试关闭以避免绑定真实端口）。
  final bool enableMcp;

  /// 是否连接 MacLauncher（测试关闭以避免触碰真实 SDK/主机进程）。
  final bool enableLauncher;

  /// 测试注入点；生产环境由 macOS AppKit 实现状态栏和偏好持久化。
  final MenuBarChannel? menuBarChannel;
  final DirectoryRegistry? directoryRegistry;
  final int? mcpPort;

  @override
  State<GhostContainerManagerApp> createState() =>
      _GhostContainerManagerAppState();
}

class _GhostContainerManagerAppState extends State<GhostContainerManagerApp> {
  late final SystemService _systemService;
  late final DesktopLayout _layout;
  late final ResourceChangeBus _resourceEvents;
  final ValueNotifier<int> _refreshSignal = ValueNotifier<int>(0);
  StreamSubscription<Set<ResourceDomain>>? _resourceEventsSub;
  late final ContainerService _containerService;
  late final ImageService _imageService;
  AppLifecycleListener? _auditLifecycle;
  late final MountService _mountService;
  late final NetworkService _networkService;
  late final ComposeService _composeService;
  late final ProjectService _projectService;
  late final RegistryService _registryService;
  late final KubernetesService _kubernetesService;
  late final ReadinessController _readiness;
  late final McpSettingsController _mcp;
  late final MenuBarController _menuBar;
  MacLauncherBridge? _launcher;
  late final Future<void> _menuInitialization;

  /// 「跳过并仅查看设置」出口（本次会话内有效，不持久化）。
  bool _skipToSettings = false;

  @override
  void initState() {
    super.initState();
    _layout = DesktopLayout();
    unawaited(_layout.restore());
    _resourceEvents = ResourceChangeBus();
    _resourceEventsSub = _resourceEvents.stream.listen((_) {
      if (mounted) _refreshSignal.value++;
    });
    final bridge = widget.bridge ?? DockerContainerBridge();
    final readProtection = buildFailClosedProtectionReader(
      containerService: () => _containerService,
      projectService: () => _projectService,
      kubernetesService: () => _kubernetesService,
    );
    final readProtectedContainerIds = buildProtectedContainerIdsReader(
      () => _projectService,
    );
    _systemService = SystemService(
      bridge: bridge,
      onChanged: () => _resourceEvents.emitOne(ResourceDomain.system),
      guardPrune: buildSystemPruneGuard(
        containerService: () => _containerService,
        imageService: () => _imageService,
        mountService: () => _mountService,
        networkService: () => _networkService,
        readProtection: readProtection,
        readProtectedContainerIds: readProtectedContainerIds,
      ),
    );
    _containerService = ContainerService(
      bridge: bridge,
      events: _resourceEvents,
      readProtectedContainerIds: readProtectedContainerIds,
    );
    final home = Platform.environment['HOME'] ?? '.';
    final audit = widget.bridge == null
        ? ImageDeletionAudit(
            File(
              '$home/Library/Application Support/$applicationBundleId/image-deletion-audit.sqlite3',
            ),
          )
        : null;
    _imageService = ImageService(
      bridge: bridge,
      deletionAudit: audit,
      onChanged: () => _resourceEvents.emitOne(ResourceDomain.images),
      readProtection: readProtection,
    );
    if (audit != null) {
      audit.startMaintenance();
      _auditLifecycle = AppLifecycleListener(onResume: audit.startMaintenance);
    }
    _mountService = MountService(
      containerService: _containerService,
      bridge: bridge,
      onChanged: () => _resourceEvents.emitOne(ResourceDomain.mounts),
      readProtection: readProtection,
    );
    _networkService = NetworkService(
      bridge: bridge,
      containerService: _containerService,
      onChanged: () => _resourceEvents.emitOne(ResourceDomain.networks),
      readProtection: readProtection,
    );
    _readiness = ReadinessController(
      systemService: _systemService,
      bridge: bridge,
    );
    _projectService = ProjectService(
      directoryRegistry: widget.directoryRegistry,
      cli: BridgeProjectCli(bridge),
      containerService: _containerService,
      imageService: _imageService,
      onChanged: () => _resourceEvents.emitOne(ResourceDomain.projects),
      readComposeImageReferences: (transition) =>
          _composeService.readStaticImageReferences(transition),
      readComposeNetworkReferences: (path, project, network) =>
          _composeService.readStaticNetworkReferences(path, project, network),
      readComposeVolumeReferences: (path, project, role, volume) =>
          _composeService.readStaticVolumeReferences(
            path,
            project,
            role,
            volume,
          ),
      verifyComposeVolumeSource:
          (path, source, service, role, volume, destination) =>
              _composeService.verifyWorkspaceVolumeSource(
                path,
                source,
                service,
                role,
                volume,
                destination,
              ),
    );
    _registryService = RegistryService(
      containers: _containerService,
      images: _imageService,
      cli: BridgeProjectCli(bridge),
      onChanged: () => _resourceEvents.emitOne(ResourceDomain.registry),
    );
    _kubernetesService =
        widget.kubernetesService ??
        KubernetesService(
          open: const LocalKubernetes().open,
          directoryRegistry: _projectService.directoryRegistry,
          projectService: _projectService,
          onChanged: () => _resourceEvents.emitOne(ResourceDomain.kubernetes),
          readComposeImageReferences: (transition) =>
              _composeService.readStaticImageReferences(transition),
        );
    _composeService = ComposeService(
      bridge: bridge,
      containerService: _containerService,
      directoryRegistry: _projectService.directoryRegistry,
      projectService: _projectService,
      kubernetes: _kubernetesService,
      onChanged: () => _resourceEvents.emitOne(ResourceDomain.compose),
    );
    _mcp = McpSettingsController(
      systemService: _systemService,
      containerService: _containerService,
      imageService: _imageService,
      mountService: _mountService,
      networkService: _networkService,
      composeService: _composeService,
      projectService: _projectService,
      registryService: _registryService,
      kubernetesService: _kubernetesService,
      onMutation: (domain) => _resourceEvents.emitOne(switch (domain) {
        'container' => ResourceDomain.containers,
        'image' => ResourceDomain.images,
        'mount' => ResourceDomain.mounts,
        'network' => ResourceDomain.networks,
        'compose' => ResourceDomain.compose,
        'project' => ResourceDomain.projects,
        'registry' => ResourceDomain.registry,
        'kubernetes' => ResourceDomain.kubernetes,
        _ => ResourceDomain.system,
      }),
    );
    unawaited(_readiness.refresh());
    _menuBar = MenuBarController(
      containers: _containerService,
      channel: widget.menuBarChannel,
    );
    _menuInitialization = _menuBar.initialize();
    if (widget.enableMcp) {
      if (widget.mcpPort case final port?) _mcp.port = port;
      unawaited(_mcp.sync());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          (widget.bridge == null || widget.directoryRegistry != null)) {
        unawaited(
          _projectService.startInventory(kubernetes: _kubernetesService),
        );
      }
    });
    if (widget.enableLauncher) {
      // MacLauncher 是可选集成：未安装或连接失败不影响主功能。
      final launcher = MacLauncherBridge(
        containers: _containerService,
        mcp: widget.enableMcp ? _mcp : null,
        onOpenWindow: _menuBar.showWindow,
      );
      _launcher = launcher;
      unawaited(
        launcher.connect().catchError((Object error, StackTrace stack) {
          debugPrint('MacLauncher connect failed (ignored): $error');
        }),
      );
    }
  }

  @override
  void dispose() {
    unawaited(_resourceEventsSub?.cancel());
    _resourceEvents.dispose();
    _refreshSignal.dispose();
    // Stop the MCP listener before disposing its shared services.
    _mcp.dispose();
    _kubernetesService.dispose();
    _auditLifecycle?.dispose();
    _imageService.deletionAudit?.dispose();
    _menuBar.dispose();
    _layout.dispose();
    // 先断开 MacLauncher（取消在飞日志、关闭 SDK），再停容器服务。
    unawaited(_launcher?.dispose());
    unawaited(_containerService.dispose());
    _readiness.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Color?>(
      valueListenable: _layout.accent,
      builder: (context, accent, home) => ValueListenableBuilder<ThemeMode>(
        valueListenable: _layout.themeMode,
        builder: (context, themeMode, _) => MaterialApp(
          title: 'Ghost Container Manager',
          theme: GcmColors.desktopTheme(Brightness.light, accent),
          darkTheme: GcmColors.desktopTheme(Brightness.dark, accent),
          themeMode: themeMode,
          debugShowCheckedModeBanner: false,
          home: home,
        ),
      ),
      child: ListenableBuilder(
        listenable: _readiness,
        builder: (context, _) {
          final readiness = _readiness.readiness;
          if (readiness == null && !_skipToSettings) {
            final lastError = _readiness.lastError;
            if (lastError != null && !_readiness.busy) {
              final theme = Theme.of(context);
              return Scaffold(
                body: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 480),
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text('无法完成启动检查', style: theme.textTheme.titleLarge),
                          const SizedBox(height: 12),
                          SelectableText(
                            '${lastError.message}'
                            '${lastError.hint == null ? '' : '\n${lastError.hint}'}',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.colorScheme.error,
                            ),
                          ),
                          if (lastError.cause case final cause?) ...[
                            const SizedBox(height: 6),
                            SelectableText(
                              '$cause',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: GcmColors.textSecondary(context),
                              ),
                            ),
                          ],
                          const SizedBox(height: 16),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              FilledButton(
                                onPressed: () =>
                                    unawaited(_readiness.refresh()),
                                child: const Text('重试检查'),
                              ),
                              OutlinedButton(
                                onPressed: () =>
                                    setState(() => _skipToSettings = true),
                                child: const Text('跳过并仅查看设置'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            }
            return const Scaffold(
              body: Center(child: CircularProgressIndicator()),
            );
          }
          final blocking =
              !_skipToSettings &&
              readiness != null &&
              switch (readiness.level) {
                ReadinessLevel.notInstalled => true,
                _ => false,
              };
          if (blocking) {
            return OnboardingPage(
              controller: _readiness,
              onSkipToSettings: () => setState(() => _skipToSettings = true),
            );
          }
          return FutureBuilder<void>(
            future: _menuInitialization,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Scaffold(
                  body: Center(child: CircularProgressIndicator()),
                );
              }
              final startPage = _skipToSettings
                  ? '设置'
                  : _menuBar.defaultStartPage;
              return AppShell(
                readiness: _readiness,
                mcp: _mcp,
                menuBar: _menuBar,
                containers: _containerService,
                images: _imageService,
                mounts: _mountService,
                networks: _networkService,
                compose: _composeService,
                projects: _projectService,
                kubernetes: _kubernetesService,
                system: _systemService,
                registry: _registryService,
                layout: _layout,
                refreshSignal: _refreshSignal,
                resourceEvents: _resourceEvents,
                initialIndex: kSidebarItems.indexOf(startPage),
              );
            },
          );
        },
      ),
    );
  }
}
