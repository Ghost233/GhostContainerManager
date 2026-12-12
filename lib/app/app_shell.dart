library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../features/compose/compose_page.dart';
import '../features/containers/containers_page.dart';
import '../features/images/images_page.dart';
import '../features/kubernetes/kubernetes_page.dart';
import '../features/mounts/mounts_page.dart';
import '../features/networks/networks_page.dart';
import '../features/projects/directory_cleanup_preview_dialog.dart';
import '../features/projects/projects_page.dart';
import '../features/projects/management_directories_page.dart';
import '../features/projects/reclamation_page.dart';
import '../features/settings/mcp_settings_controller.dart';
import '../features/settings/settings_page.dart';
import '../features/system/readiness_controller.dart';
import '../features/system/runtime_page.dart';
import '../services/compose_service.dart';
import '../services/container_models.dart';
import '../services/container_service.dart';
import '../services/image_service.dart';
import '../services/kubernetes_service.dart';
import '../services/mount_service.dart';
import '../services/network_service.dart';
import '../services/project_service.dart';
import '../services/system_service.dart';
import '../ui/colors.dart';
import '../ui/components.dart';
import '../ui/desktop_layout.dart';
import '../ui/motion.dart';
import 'menu_bar_controller.dart';
import 'placeholders.dart';

/// 主窗口侧栏导航项。
const List<String> kSidebarItems = [
  '容器',
  '项目',
  'Compose 项目',
  '镜像',
  '挂载',
  '网络',
  '运行时',
  '设置',
  'MCP',
  'Kubernetes',
  '资源回收',
];

class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.readiness,
    required this.mcp,
    required this.menuBar,
    required this.containers,
    required this.images,
    required this.mounts,
    required this.networks,
    required this.compose,
    required this.projects,
    required this.kubernetes,
    this.initialIndex = 0,
    this.layout,
  });

  final ReadinessController readiness;
  final McpSettingsController mcp;

  /// 状态栏菜单偏好及原生导航事件。
  final MenuBarController menuBar;

  /// 容器只读通路（T2a service，容器页消费其公开 API）。
  final ContainerService containers;

  /// T5 镜像通路（列表/inspect/pull/delete 页）。
  final ImageService images;

  /// T6 三个资源域服务（挂载/网络/Compose 页）。
  final MountService mounts;
  final NetworkService networks;
  final ComposeService compose;

  /// T8 项目工作流通路（项目页：镜像列表/构建/回收/registry）。
  final ProjectService projects;
  final KubernetesService kubernetes;

  /// 初始选中项（跳过引导进入设置时使用 kSidebarItems.indexOf('设置')）。
  final int initialIndex;
  final DesktopLayout? layout;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  late int _selected = widget.initialIndex;
  late final DesktopLayout _layout = widget.layout ?? DesktopLayout();
  late final StreamSubscription<String> _navigationSubscription;

  @override
  void initState() {
    super.initState();
    _navigationSubscription = widget.menuBar.navigationRequests.listen(
      _handleNavigation,
    );
  }

  void _handleNavigation(String page) {
    if (mounted && kSidebarItems.contains(page)) {
      setState(() => _selected = kSidebarItems.indexOf(page));
    }
  }

  static const _groups = {
    '工作区': [1],
    'Docker': [0, 2, 3, 4, 5],
    'Kubernetes 工作区': [9],
    '系统': [6, 8, 7, 10],
  };
  static const _icons = [
    Icons.inventory_2_outlined,
    Icons.folder_outlined,
    Icons.widgets_outlined,
    Icons.layers_outlined,
    Icons.storage_outlined,
    Icons.hub_outlined,
    Icons.memory_outlined,
    Icons.settings_outlined,
    Icons.cable_outlined,
    Icons.account_tree_outlined,
    Icons.delete_sweep_outlined,
  ];

  Widget _sidebarItem(
    BuildContext context,
    int index,
    bool compact,
    int running,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final selected = index == _selected;
    final page = kSidebarItems[index];
    final label = switch (page) {
      '项目' => '管理目录',
      '挂载' => '数据卷与挂载',
      _ => page,
    };
    final iconColor = switch (index) {
      1 || 2 || 9 => scheme.tertiary,
      6 || 7 || 8 => scheme.onSurfaceVariant,
      _ => scheme.primary,
    };
    final icon = Icon(
      _icons[index],
      size: 16,
      color: selected ? scheme.onPrimary : iconColor,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      child: Material(
        color: selected ? scheme.primary : Colors.transparent,
        borderRadius: BorderRadius.circular(7),
        child: Semantics(
          selected: selected,
          child: compact
              ? IconButton(
                  tooltip: label,
                  onPressed: () => _handleNavigation(page),
                  icon: icon,
                )
              : ListTile(
                  dense: true,
                  selected: selected,
                  selectedColor: scheme.onPrimary,
                  minTileHeight: 32,
                  minVerticalPadding: 4,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                  visualDensity: VisualDensity.compact,
                  horizontalTitleGap: 8,
                  leading: icon,
                  title: Tooltip(
                    message: label,
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  trailing: index == 0 && running > 0
                      ? CountBadge(count: running)
                      : null,
                  onTap: () => _handleNavigation(page),
                ),
        ),
      ),
    );
  }

  Widget _sidebar(BuildContext context, bool compact, bool forcedCompact) {
    return Material(
      color: GcmColors.surfaceSidebar(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: compact ? Alignment.center : Alignment.centerRight,
            child: PopupMenuButton<String>(
              tooltip: '窗口布局',
              icon: const Icon(Icons.view_sidebar_outlined, size: 18),
              onSelected: (action) {
                if (action == 'reset') {
                  _layout.reset();
                } else {
                  _layout.setSidebarCollapsed(!compact);
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(
                  enabled: !forcedCompact,
                  value: 'sidebar',
                  child: Text(compact ? '展开侧栏' : '折叠侧栏'),
                ),
                const PopupMenuItem(value: 'reset', child: Text('恢复默认布局')),
              ],
            ),
          ),
          Expanded(
            child: StreamBuilder<List<ContainerSnapshotInfo>>(
              stream: widget.containers.snapshots,
              initialData: widget.containers.currentContainers,
              builder: (context, snapshot) {
                final running = (snapshot.data ?? const [])
                    .where((c) => c.state == ContainerState.running)
                    .length;
                return ListView(
                  children: [
                    for (final group in _groups.entries) ...[
                      if (compact)
                        const Divider(indent: 10, endIndent: 10)
                      else
                        SidebarSection(title: group.key),
                      for (final index in group.value)
                        _sidebarItem(context, index, compact, running),
                    ],
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    unawaited(_navigationSubscription.cancel());
    if (widget.layout == null) _layout.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: ListenableBuilder(
        listenable: _layout,
        builder: (context, _) => LayoutBuilder(
          builder: (context, constraints) {
            final narrow = constraints.maxWidth < 720;
            final compact = narrow || _layout.sidebarCollapsed;
            return Row(
              children: [
                SizedBox(
                  key: const Key('navigation-pane'),
                  width: compact ? 56 : _layout.sidebarWidth,
                  child: _sidebar(context, compact, narrow),
                ),
                if (compact)
                  const VerticalDivider(width: 1)
                else
                  PaneDivider(
                    key: const Key('navigation-divider'),
                    label: '调整侧栏宽度',
                    onResize: (delta) =>
                        _layout.setSidebarWidth(_layout.sidebarWidth + delta),
                  ),
                Expanded(
                  child: ListenableBuilder(
                    listenable: widget.readiness,
                    builder: (context, _) {
                      return Column(
                        children: [
                          if (_showDegradedBanner)
                            _DegradedBanner(
                              controller: widget.readiness,
                              onOpenRuntime: () => setState(
                                () => _selected = kSidebarItems.indexOf('运行时'),
                              ),
                            ),
                          Expanded(
                            child: AnimatedSwitcher(
                              duration: MediaQuery.disableAnimationsOf(context)
                                  ? Duration.zero
                                  : GcmMotion.pageSwitchDuration,
                              switchInCurve: GcmMotion.pageSwitchCurve,
                              switchOutCurve: GcmMotion.pageSwitchCurve,
                              child: KeyedSubtree(
                                key: ValueKey(
                                  kSidebarItems[_selected] == 'MCP'
                                      ? '设置'
                                      : kSidebarItems[_selected],
                                ),
                                child: _page(context),
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  bool get _showDegradedBanner {
    final level = widget.readiness.readiness?.level;
    return level == ReadinessLevel.serviceNotRunning &&
        kSidebarItems[_selected] != 'Kubernetes';
  }

  Widget _page(BuildContext context) {
    final title = kSidebarItems[_selected];
    switch (title) {
      case '资源回收':
        return ReclamationPage(
          service: widget.projects,
          kubernetes: widget.kubernetes,
        );
      case '容器':
        return ContainersPage(
          service: widget.containers,
          layout: _layout,
          directoryRegistry: widget.projects.directoryRegistry,
          onOpenKubernetes: () => _handleNavigation('Kubernetes'),
          onOpenCompose: () => _handleNavigation('Compose 项目'),
          onOpenProtection: (directory) {
            unawaited(
              showDialog<void>(
                context: context,
                builder: (_) => DirectoryCleanupPreviewDialog(
                  service: widget.projects,
                  kubernetes: widget.kubernetes,
                  initialDirectory: directory,
                ),
              ),
            );
          },
          controller: widget.readiness,
          onOpenRuntime: () =>
              setState(() => _selected = kSidebarItems.indexOf('运行时')),
        );
      case 'Kubernetes':
        return KubernetesPage(
          service: widget.kubernetes,
          containers: widget.containers,
          layout: _layout,
        );
      case 'Compose 项目':
        return ComposePage(
          service: widget.compose,
          layout: _layout,
          controller: widget.readiness,
          onOpenRuntime: () =>
              setState(() => _selected = kSidebarItems.indexOf('运行时')),
        );
      case '镜像':
        return ImagesPage(
          service: widget.images,
          layout: _layout,
          readProtection: (kind) => widget.projects.readResourceProtection(
            kind,
            kubernetes: widget.kubernetes,
          ),
          controller: widget.readiness,
          onOpenRuntime: () =>
              setState(() => _selected = kSidebarItems.indexOf('运行时')),
        );
      case '挂载':
        return MountsPage(
          service: widget.mounts,
          layout: _layout,
          readProtection: (kind) => widget.projects.readResourceProtection(
            kind,
            kubernetes: widget.kubernetes,
          ),
          controller: widget.readiness,
          onOpenRuntime: () =>
              setState(() => _selected = kSidebarItems.indexOf('运行时')),
        );
      case '网络':
        return NetworksPage(
          service: widget.networks,
          layout: _layout,
          readProtection: (kind) => widget.projects.readResourceProtection(
            kind,
            kubernetes: widget.kubernetes,
          ),
          controller: widget.readiness,
          onOpenRuntime: () =>
              setState(() => _selected = kSidebarItems.indexOf('运行时')),
        );
      case '项目':
        return ManagementDirectoriesPage(
          service: widget.projects,
          layout: _layout,
          kubernetes: widget.kubernetes,
          legacyProjects: ProjectsPage(
            service: widget.projects,
            containerService: widget.containers,
            imageService: widget.images,
            kubernetes: widget.kubernetes,
            controller: widget.readiness,
            onOpenRuntime: () =>
                setState(() => _selected = kSidebarItems.indexOf('运行时')),
          ),
        );
      case '运行时':
        return RuntimePage(controller: widget.readiness);
      case '设置':
      case 'MCP': // MCP 是设置页内的区块（ui-ia.md D9）
        return SettingsPage(
          mcp: widget.mcp,
          menuBar: widget.menuBar,
          readiness: widget.readiness,
          mcpFirst: title == 'MCP',
        );
      default:
        return PlaceholderSectionPage(
          title: title,
          controller: widget.readiness,
          onOpenRuntime: () =>
              setState(() => _selected = kSidebarItems.indexOf('运行时')),
        );
    }
  }
}

class _DegradedBanner extends StatelessWidget {
  const _DegradedBanner({
    required this.controller,
    required this.onOpenRuntime,
  });

  final ReadinessController controller;
  final VoidCallback onOpenRuntime;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Material(
      color: theme.colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
        child: Row(
          children: [
            Icon(
              Icons.warning_amber_outlined,
              size: 16,
              color: theme.colorScheme.onSecondaryContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Docker 端点不可达，请检查 context 或引擎状态',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSecondaryContainer,
                ),
              ),
            ),
            TextButton(onPressed: onOpenRuntime, child: const Text('打开引导检查')),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: controller.busy
                  ? null
                  : () => unawaited(controller.refresh()),
              child: Text(controller.busy ? '正在处理…' : '检查连接'),
            ),
          ],
        ),
      ),
    );
  }
}
