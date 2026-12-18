/// 网络页：Docker 网络列表、创建/删除/清理、IPAM/标签详情与容器连接管理。
library;

// ignore_for_file: prefer_initializing_formals

import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/placeholders.dart';
import '../../app/refresh_scope.dart';
import '../../app/section_widgets.dart';
import '../../services/container_models.dart';
import '../../services/container_service.dart';
import '../../services/errors.dart';
import '../../services/network_service.dart';
import '../../services/resource_events.dart';
import '../../services/resource_protection.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/desktop_layout.dart';
import '../../ui/motion.dart';
import '../../ui/text.dart' hide formatBytes;
import '../resource_browser.dart';
import '../system/readiness_controller.dart';

/// 网络页数据状态（页面级 ChangeNotifier）。
class NetworksController extends ChangeNotifier {
  NetworksController({required NetworkService service, this.readProtection})
    : _service = service;

  final NetworkService _service;

  List<NetworkInfo> networks = const [];

  final ReadResourceProtection? readProtection;
  Map<ResourceKey, ResourceProtection> protections = const {};
  bool _disposed = false;
  bool loading = false;
  GcmException? lastError;
  GcmException? protectionError;

  Future<void> refresh() async {
    if (loading) return;
    loading = true;
    lastError = null;
    protectionError = null;
    notifyListeners();
    try {
      networks = await _service.listNetworks();
      try {
        protections = await readProtection?.call('network') ?? const {};
      } on GcmException catch (error) {
        protectionError = error;
      } catch (error) {
        protectionError = GcmException(
          GcmErrorCode.internal,
          '无法读取网络保护状态',
          cause: error,
        );
      }
    } on GcmException catch (error) {
      lastError = error;
      networks = const [];
    } catch (error) {
      lastError = GcmException(GcmErrorCode.internal, '未预期的错误', cause: error);
      networks = const [];
    } finally {
      loading = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class NetworksPage extends StatefulWidget {
  const NetworksPage({
    super.key,
    required this.service,
    required this.controller,
    required this.onOpenRuntime,
    this.layout,
    this.readProtection,
    this.containerService,
    this.onOpenContainer,
  });

  final NetworkService service;
  final ReadinessController controller;
  final VoidCallback onOpenRuntime;
  final DesktopLayout? layout;
  final ReadResourceProtection? readProtection;

  /// Optional container service populating the connect-container dropdown.
  final ContainerService? containerService;

  /// Optional callback invoked when user opens a connected container.
  final ValueChanged<String>? onOpenContainer;

  @override
  State<NetworksPage> createState() => _NetworksPageState();
}

class _NetworksPageState extends State<NetworksPage>
    with AppRefreshSubscriber<NetworksPage> {
  late final NetworksController _networks;
  bool _ready = false;
  bool _mutating = false;
  int _memberRevision = 0;

  @override
  Set<ResourceDomain> get refreshDomains => const {
    ResourceDomain.networks,
    ResourceDomain.containers,
    ResourceDomain.compose,
    ResourceDomain.projects,
    ResourceDomain.system,
  };

  @override
  void onAppRefresh(Set<ResourceDomain> domains) {
    if (!_ready || _networks.loading) return;
    setState(() => _memberRevision++);
    unawaited(_networks.refresh());
  }

  @override
  void initState() {
    super.initState();
    _networks = NetworksController(
      service: widget.service,
      readProtection: widget.readProtection,
    );
    widget.controller.addListener(_readinessChanged);
    _readinessChanged();
  }

  void _readinessChanged() {
    final ready = widget.controller.readiness?.ready ?? false;
    if (ready == _ready) return;
    setState(() => _ready = ready);
    if (ready) {
      unawaited(_networks.refresh());
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_readinessChanged);
    _networks.dispose();
    super.dispose();
  }

  bool _isBuiltin(NetworkInfo network) =>
      network.builtin || NetworkService.builtinNetworks.contains(network.id);

  bool _hasIpv6(NetworkInfo network) =>
      (network.subnet?.contains(':') ?? false) ||
      (network.gateway?.contains(':') ?? false);

  Future<void> _createNetwork() async {
    if (_mutating) return;
    final request = await showDialog<_CreateNetworkRequest>(
      context: context,
      builder: (_) => const _CreateNetworkDialog(),
    );
    if (!mounted || request == null) return;
    setState(() => _mutating = true);
    try {
      await widget.service.createNetwork(
        name: request.name,
        driver: request.driver,
        subnet: request.subnet,
        gateway: request.gateway,
        internal: request.internal,
        labels: request.labels,
      );
      if (!mounted) return;
      setState(() => _mutating = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已创建网络：${request.name}')));
      await _networks.refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() => _mutating = false);
      await _showNetworkError(context, '创建网络失败', error);
    }
  }

  Future<void> _deleteNetwork(NetworkInfo network) async {
    if (_mutating || _isBuiltin(network)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除网络'),
        content: SizedBox(
          width: 460,
          child: Text('确定删除网络「${network.id}」吗？此操作不可撤销。'),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: GcmColors.destructive(dialogContext),
              foregroundColor: Theme.of(dialogContext).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() => _mutating = true);
    try {
      await widget.service.deleteNetwork(
        network.id,
        expectedNativeId: network.nativeId,
      );
      if (!mounted) return;
      setState(() => _mutating = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('已删除网络：${network.id}')));
      await _networks.refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() => _mutating = false);
      await _showNetworkError(context, '删除网络失败', error);
    }
  }

  Future<void> _pruneNetworks() async {
    if (_mutating) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清理未使用网络'),
        content: const SizedBox(
          width: 460,
          child: Text('将删除所有未被容器连接的自定义网络（内置网络不受影响）。此操作不可撤销。'),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: GcmColors.destructive(dialogContext),
              foregroundColor: Theme.of(dialogContext).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认清理'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() => _mutating = true);
    try {
      final result = await widget.service.pruneNetworks();
      if (!mounted) return;
      setState(() => _mutating = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已清理 ${result.deletedNetworks.length} 个未使用网络')),
      );
      await _networks.refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() => _mutating = false);
      await _showNetworkError(context, '清理网络失败', error);
    }
  }

  Future<void> _connectContainer(NetworkInfo network) async {
    if (_mutating) return;
    final request =
        await showDialog<({String container, List<String> aliases})>(
          context: context,
          builder: (_) => _ConnectContainerDialog(
            networkName: network.id,
            containerService: widget.containerService,
          ),
        );
    if (!mounted || request == null) return;
    setState(() => _mutating = true);
    try {
      await widget.service.connectContainer(
        network.id,
        request.container,
        aliases: request.aliases,
      );
      if (!mounted) return;
      setState(() {
        _mutating = false;
        _memberRevision++;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已将 ${request.container} 连接到 ${network.id}')),
      );
      await _networks.refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() => _mutating = false);
      await _showNetworkError(context, '连接容器失败', error);
    }
  }

  Future<void> _disconnectContainer(
    NetworkInfo network,
    NetworkMember member,
  ) async {
    if (_mutating) return;
    final choice = await showDialog<({bool force})>(
      context: context,
      builder: (_) => _DisconnectContainerDialog(
        networkName: network.id,
        containerId: member.containerId,
      ),
    );
    if (!mounted || choice == null) return;
    setState(() => _mutating = true);
    try {
      await widget.service.disconnectContainer(
        network.id,
        member.containerId,
        force: choice.force,
      );
      if (!mounted) return;
      setState(() {
        _mutating = false;
        _memberRevision++;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已断开 ${member.containerId} 与 ${network.id} 的连接'),
        ),
      );
      await _networks.refresh();
    } catch (error) {
      if (!mounted) return;
      setState(() => _mutating = false);
      await _showNetworkError(context, '断开连接失败', error);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!(widget.controller.readiness?.ready ?? false)) {
      return PlaceholderSectionPage(
        title: '网络',
        controller: widget.controller,
        onOpenRuntime: widget.onOpenRuntime,
      );
    }
    return ListenableBuilder(
      listenable: _networks,
      builder: (context, _) {
        final theme = Theme.of(context);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SectionHeader(
              title: '网络',
              subtitle: 'Docker 网络与容器连接管理',
              loading: _networks.loading,
              onRefresh: _networks.refresh,
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: _mutating ? null : _createNetwork,
                    icon: _mutating
                        ? const GcmInlineSpinner()
                        : const Icon(Icons.add, size: 17),
                    label: const Text('新建网络'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _mutating ? null : _pruneNetworks,
                    icon: const Icon(
                      Icons.cleaning_services_outlined,
                      size: 17,
                    ),
                    label: const Text('清理未使用网络'),
                  ),
                ],
              ),
            ),
            if (_networks.lastError case final error?)
              SectionErrorBanner(error: error, onRetry: _networks.refresh)
            else if (_networks.protectionError case final error?)
              SectionErrorBanner(error: error, onRetry: _networks.refresh),
            Expanded(
              child: switch ((
                _networks.loading,
                _networks.networks.isEmpty,
                _networks.lastError,
              )) {
                (true, true, _) => const Center(
                  child: CircularProgressIndicator(),
                ),
                (_, true, final _?) => const SizedBox.shrink(),
                _ => _browser(theme),
              },
            ),
          ],
        );
      },
    );
  }

  Widget _browser(ThemeData theme) {
    final networks = {
      for (final network in _networks.networks)
        _networkIdentity(network): network,
    };
    return ResourceBrowser(
      page: '网络',
      layout: widget.layout,
      empty: Center(child: Text('没有任何网络', style: theme.textTheme.bodyMedium)),
      rows: [
        for (final entry in networks.entries) _row(entry.key, entry.value),
      ],
      detail: (row, back) {
        final network = networks[row.id]!;
        final builtin = _isBuiltin(network);
        final canConnect = network.id != 'host' && network.id != 'none';
        return DetailTabScaffold(
          title: network.id,
          subtitle: [
            if (network.plugin.isNotEmpty) network.plugin,
            if (network.mode.isNotEmpty) network.mode,
            if (builtin) '内置',
            '${network.containerCount} 个容器',
          ].join(' · '),
          onBack: back,
          backLabel: '返回网络列表',
          actions: [
            Tooltip(
              message: canConnect ? '将容器连接到此网络' : '内置 ${network.id} 网络不支持附加连接',
              child: OutlinedButton.icon(
                onPressed: _mutating || !canConnect
                    ? null
                    : () => _connectContainer(network),
                icon: const Icon(Icons.link, size: 17),
                label: const Text('连接容器'),
              ),
            ),
            Tooltip(
              message: builtin ? '内置网络（bridge / host / none）不可删除' : '删除此网络',
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: GcmColors.destructive(context),
                ),
                onPressed: _mutating || builtin
                    ? null
                    : () => _deleteNetwork(network),
                icon: const Icon(Icons.delete_outline, size: 17),
                label: const Text('删除网络'),
              ),
            ),
          ],
          tabs: [
            DetailTab(
              label: '信息',
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  SectionCard(
                    title: network.id,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (network.nativeId case final id?)
                          KeyValueRow(
                            label: '原生 ID',
                            value: id,
                            mono: true,
                            copyable: true,
                          ),
                        KeyValueRow(
                          label: '类型',
                          value: builtin ? '内置网络' : '自定义网络',
                        ),
                        KeyValueRow(label: '作用域', value: network.mode),
                        KeyValueRow(label: '驱动', value: network.plugin),
                        KeyValueRow(
                          label: '容器数',
                          value: '${network.containerCount} 个容器',
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  SectionCard(
                    title: 'IPAM 与地址',
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        KeyValueRow(
                          label: '子网',
                          value: network.subnet ?? '无子网',
                          mono: true,
                          copyable: network.subnet != null,
                        ),
                        KeyValueRow(
                          label: '网关',
                          value: network.gateway ?? '—',
                          mono: true,
                          copyable: network.gateway != null,
                        ),
                        KeyValueRow(
                          label: 'IPv6',
                          value: _hasIpv6(network) ? '已配置' : '未启用或未返回',
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  SectionCard(
                    title: '标签',
                    child: network.labels.isEmpty
                        ? Text(
                            '—',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: GcmColors.textSecondary(context),
                            ),
                          )
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final entry in network.labels.entries)
                                KeyValueRow(
                                  label: entry.key,
                                  value: entry.value,
                                  mono: true,
                                  copyable: true,
                                ),
                            ],
                          ),
                  ),
                ],
              ),
            ),
            DetailTab(
              label: '关联容器',
              badge: network.containerCount > 0 ? network.containerCount : null,
              child: _NetworkMembers(
                network: network,
                service: widget.service,
                refreshToken: _memberRevision,
                canConnect: canConnect,
                busy: _mutating,
                onConnect: () => _connectContainer(network),
                onDisconnect: (member) => _disconnectContainer(network, member),
                onOpenContainer: widget.onOpenContainer,
              ),
            ),
            DetailTab(
              label: '引用与保护',
              badge: row.protection.references.isNotEmpty
                  ? row.protection.references.length
                  : null,
              child: ResourceProtectionDetail(row: row),
            ),
          ],
        );
      },
    );
  }

  String _networkIdentity(NetworkInfo network) =>
      network.nativeId ?? 'unknown:${network.id}';

  ResourceRow _row(String id, NetworkInfo network) {
    final evidence = _networks.protections[(kind: 'network', identity: id)];
    return ResourceRow(
      id: id,
      name: network.id,
      type: network.plugin.isEmpty ? '驱动未知' : network.plugin,
      searchTerms: [
        network.mode,
        network.plugin,
        ?network.subnet,
        ?network.gateway,
        ?network.nativeId,
      ],
      protection:
          evidence ??
          ResourceProtection(
            builtin: network.builtin,
            inUse: network.containerCount > 0,
            incomplete: true,
            directoryKnown: false,
            reasons: {
              if (network.builtin) 'builtin',
              if (network.containerCount > 0) 'containerReference',
              'attachmentsUnverified',
            },
          ),
      subtitle: Wrap(
        spacing: 8,
        children: [
          Text(network.mode),
          if (network.subnet case final subnet?) Text(subnet),
          Text('${network.containerCount} 个容器'),
          if (evidence?.incomplete ?? true) const Text('待核实'),
        ],
      ),
    );
  }
}

class _NetworkMembers extends StatefulWidget {
  const _NetworkMembers({
    required this.network,
    required this.service,
    required this.refreshToken,
    required this.canConnect,
    required this.busy,
    required this.onConnect,
    required this.onDisconnect,
    this.onOpenContainer,
  });

  final NetworkInfo network;
  final NetworkService service;
  final int refreshToken;
  final bool canConnect;
  final bool busy;
  final VoidCallback onConnect;
  final ValueChanged<NetworkMember> onDisconnect;
  final ValueChanged<String>? onOpenContainer;

  @override
  State<_NetworkMembers> createState() => _NetworkMembersState();
}

class _NetworkMembersState extends State<_NetworkMembers>
    with AutomaticKeepAliveClientMixin {
  late Future<NetworkDetail> _detail = _load();

  @override
  bool get wantKeepAlive => true;

  @override
  void didUpdateWidget(covariant _NetworkMembers oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.network != widget.network ||
        oldWidget.refreshToken != widget.refreshToken) {
      _detail = _load();
    }
  }

  Future<NetworkDetail> _load() {
    final id = widget.network.nativeId;
    if (id == null) {
      return Future.error(
        const GcmException(GcmErrorCode.conflict, '缺少原生网络 ID，请刷新。'),
      );
    }
    return widget.service.getNetwork(widget.network.id, expectedNativeId: id);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return FutureBuilder<NetworkDetail>(
      future: _detail,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: TextButton(
              onPressed: () => setState(() => _detail = _load()),
              child: Text('无法核实关联容器 · 重试\n${snapshot.error}'),
            ),
          );
        }
        final detail = snapshot.connectionState == ConnectionState.done
            ? snapshot.data
            : null;
        if (detail == null) {
          return const Center(child: CircularProgressIndicator());
        }
        if (detail.containers.isEmpty) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('没有关联容器'),
                if (widget.canConnect) ...[
                  const SizedBox(height: 10),
                  OutlinedButton.icon(
                    onPressed: widget.busy ? null : widget.onConnect,
                    icon: const Icon(Icons.link, size: 16),
                    label: const Text('连接容器'),
                  ),
                ],
              ],
            ),
          );
        }
        return ListView.separated(
          padding: const EdgeInsets.all(16),
          itemCount: detail.containers.length,
          separatorBuilder: (_, _) => const SizedBox(height: 10),
          itemBuilder: (context, index) {
            final member = detail.containers[index];
            final title = member.hostname.isEmpty
                ? member.containerId
                : member.hostname;
            return SectionCard(
              title: title,
              actions: [
                if (widget.onOpenContainer != null)
                  IconButton(
                    tooltip: '打开容器 ${member.containerId}',
                    icon: const Icon(Icons.open_in_new, size: 16),
                    onPressed: () =>
                        widget.onOpenContainer!(member.containerId),
                  ),
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: GcmColors.destructive(context),
                  ),
                  onPressed: widget.busy
                      ? null
                      : () => widget.onDisconnect(member),
                  child: const Text('断开'),
                ),
              ],
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  CopyValue(value: member.containerId),
                  if (member.address.isNotEmpty)
                    CopyValue(value: member.address),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class _CreateNetworkRequest {
  const _CreateNetworkRequest({
    required this.name,
    this.driver,
    this.subnet,
    this.gateway,
    this.internal = false,
    this.labels = const <String, String>{},
  });

  final String name;
  final String? driver;
  final String? subnet;
  final String? gateway;
  final bool internal;
  final Map<String, String> labels;
}

class _CreateNetworkDialog extends StatefulWidget {
  const _CreateNetworkDialog();

  @override
  State<_CreateNetworkDialog> createState() => _CreateNetworkDialogState();
}

class _CreateNetworkDialogState extends State<_CreateNetworkDialog> {
  static final _namePattern = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]*$');
  static const _drivers = <String>['bridge', 'overlay', 'macvlan', 'ipvlan'];
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _subnet = TextEditingController();
  final _gateway = TextEditingController();
  final _labels = TextEditingController();
  String _driver = 'bridge';
  bool _internal = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    _subnet.dispose();
    _gateway.dispose();
    _labels.dispose();
    super.dispose();
  }

  Map<String, String> _parseLabels(String raw) {
    final result = <String, String>{};
    final lines = raw.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.isEmpty) continue;
      final sep = line.indexOf('=');
      if (sep <= 0) {
        throw FormatException('第 ${i + 1} 行标签无效：须为 KEY=VALUE');
      }
      final key = line.substring(0, sep).trim();
      if (key.isEmpty) {
        throw FormatException('第 ${i + 1} 行标签键名不能为空');
      }
      result[key] = line.substring(sep + 1);
    }
    return result;
  }

  void _submit() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final subnet = _subnet.text.trim();
    final gateway = _gateway.text.trim();
    if (gateway.isNotEmpty && subnet.isEmpty) {
      setState(() => _error = '指定网关时必须同时填写子网 CIDR');
      return;
    }
    final Map<String, String> labels;
    try {
      labels = _parseLabels(_labels.text);
    } on FormatException catch (error) {
      setState(() => _error = error.message);
      return;
    }
    Navigator.of(context).pop(
      _CreateNetworkRequest(
        name: _name.text.trim(),
        driver: _driver,
        subnet: subnet.isEmpty ? null : subnet,
        gateway: gateway.isEmpty ? null : gateway,
        internal: _internal,
        labels: labels,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      title: const Text('新建网络'),
      content: SizedBox(
        width: 480,
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                key: const Key('create-network-name'),
                controller: _name,
                decoration: const InputDecoration(
                  labelText: '网络名称',
                  hintText: 'app-net',
                ),
                validator: (value) {
                  final name = (value ?? '').trim();
                  if (name.isEmpty) return '请输入网络名称';
                  if (NetworkService.builtinNetworks.contains(name)) {
                    return '不能使用内置网络名称（bridge / host / none）';
                  }
                  if (!_namePattern.hasMatch(name)) {
                    return '须以字母或数字开头，仅含字母、数字、.、_ 或 -';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField<String>(
                key: const Key('create-network-driver'),
                initialValue: _driver,
                decoration: const InputDecoration(labelText: '驱动'),
                items: [
                  for (final driver in _drivers)
                    DropdownMenuItem(value: driver, child: Text(driver)),
                ],
                onChanged: (value) {
                  if (value != null) setState(() => _driver = value);
                },
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const Key('create-network-subnet'),
                controller: _subnet,
                style: monoTextStyle(context),
                decoration: const InputDecoration(
                  labelText: '子网 CIDR（可选）',
                  hintText: '172.28.0.0/16',
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const Key('create-network-gateway'),
                controller: _gateway,
                style: monoTextStyle(context),
                decoration: const InputDecoration(
                  labelText: '网关 IP（可选，需同时填写子网）',
                  hintText: '172.28.0.1',
                ),
              ),
              const SizedBox(height: 6),
              CheckboxListTile(
                value: _internal,
                onChanged: (value) =>
                    setState(() => _internal = value ?? false),
                title: const Text('内部网络 (--internal，禁止访问外部网络)'),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                dense: true,
              ),
              const SizedBox(height: 6),
              TextFormField(
                key: const Key('create-network-labels'),
                controller: _labels,
                minLines: 2,
                maxLines: 3,
                style: monoTextStyle(context),
                decoration: const InputDecoration(
                  labelText: '标签（每行 KEY=VALUE，可选）',
                ),
              ),
              if (_error case final error?) ...[
                const SizedBox(height: 8),
                Text(
                  error,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('创建')),
      ],
    );
  }
}

class _ConnectContainerDialog extends StatefulWidget {
  const _ConnectContainerDialog({
    required this.networkName,
    this.containerService,
  });

  final String networkName;
  final ContainerService? containerService;

  @override
  State<_ConnectContainerDialog> createState() =>
      _ConnectContainerDialogState();
}

class _ConnectContainerDialogState extends State<_ConnectContainerDialog> {
  final _containerText = TextEditingController();
  final _aliases = TextEditingController();
  List<ContainerSnapshotInfo> _containers = const [];
  String? _selectedContainer;
  bool _loadingContainers = false;
  bool _manualInput = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final service = widget.containerService;
    if (service == null) {
      _manualInput = true;
    } else {
      final cached = service.currentContainers;
      if (cached.isNotEmpty) {
        _containers = cached;
        _selectedContainer = cached.first.id;
      } else {
        unawaited(_loadContainers(service));
      }
    }
  }

  Future<void> _loadContainers(ContainerService service) async {
    setState(() => _loadingContainers = true);
    try {
      final found = await service.listContainers(const ContainerQuery());
      if (!mounted) return;
      setState(() {
        _containers = found;
        _selectedContainer = found.firstOrNull?.id;
        _manualInput = found.isEmpty;
        _loadingContainers = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _manualInput = true;
        _loadingContainers = false;
      });
    }
  }

  @override
  void dispose() {
    _containerText.dispose();
    _aliases.dispose();
    super.dispose();
  }

  void _submit() {
    final target = _manualInput
        ? _containerText.text.trim()
        : (_selectedContainer ?? '').trim();
    if (target.isEmpty) {
      setState(() => _error = '请选择或输入容器名称/ID');
      return;
    }
    final aliases = _aliases.text
        .split(RegExp(r'[\n,]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    Navigator.of(context).pop((container: target, aliases: aliases));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      title: Text('连接容器到 ${widget.networkName}'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_loadingContainers)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: LinearProgressIndicator(),
              )
            else if (!_manualInput && _containers.isNotEmpty)
              DropdownButtonFormField<String>(
                key: const Key('connect-container-dropdown'),
                initialValue: _containers.any((c) => c.id == _selectedContainer)
                    ? _selectedContainer
                    : _containers.first.id,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '选择容器'),
                items: [
                  for (final container in _containers)
                    DropdownMenuItem(
                      value: container.id,
                      child: Text(
                        '${container.id}（${container.state.wireName}）',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (value) => setState(() {
                  _selectedContainer = value;
                  _error = null;
                }),
              )
            else
              TextField(
                key: const Key('connect-container-input'),
                controller: _containerText,
                style: monoTextStyle(context),
                decoration: const InputDecoration(
                  labelText: '容器名称或 ID',
                  hintText: 'web',
                ),
                onChanged: (_) {
                  if (_error != null) setState(() => _error = null);
                },
              ),
            if (widget.containerService != null && _containers.isNotEmpty)
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton(
                  onPressed: () => setState(() => _manualInput = !_manualInput),
                  child: Text(_manualInput ? '从列表选择' : '手动输入'),
                ),
              ),
            const SizedBox(height: 10),
            TextField(
              key: const Key('connect-container-aliases'),
              controller: _aliases,
              style: monoTextStyle(context),
              decoration: const InputDecoration(
                labelText: '网络别名（可选，逗号或换行分隔）',
                hintText: 'api, backend',
              ),
            ),
            if (_error case final error?) ...[
              const SizedBox(height: 8),
              Text(
                error,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('连接')),
      ],
    );
  }
}

class _DisconnectContainerDialog extends StatefulWidget {
  const _DisconnectContainerDialog({
    required this.networkName,
    required this.containerId,
  });

  final String networkName;
  final String containerId;

  @override
  State<_DisconnectContainerDialog> createState() =>
      _DisconnectContainerDialogState();
}

class _DisconnectContainerDialogState
    extends State<_DisconnectContainerDialog> {
  bool _force = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('断开容器网络'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('确定将容器「${widget.containerId}」从网络「${widget.networkName}」断开吗？'),
            const SizedBox(height: 8),
            CheckboxListTile(
              value: _force,
              onChanged: (value) => setState(() => _force = value ?? false),
              title: const Text('强制断开 (--force)'),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              dense: true,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: GcmColors.destructive(context),
            foregroundColor: theme.colorScheme.onError,
          ),
          onPressed: () => Navigator.of(context).pop((force: _force)),
          child: const Text('确认断开'),
        ),
      ],
    );
  }
}

Future<void> _showNetworkError(
  BuildContext context,
  String title,
  Object error,
) => showDialog<void>(
  context: context,
  builder: (dialogContext) => AlertDialog(
    title: Text(title),
    content: SizedBox(
      width: 480,
      child: Text(
        error is GcmException
            ? '${error.message}\n错误码：${error.code.wireName}'
                  '${error.hint == null ? '' : '\n${error.hint}'}'
            : '$error',
      ),
    ),
    actions: [
      TextButton(
        autofocus: true,
        onPressed: () => Navigator.of(dialogContext).pop(),
        child: const Text('好'),
      ),
    ],
  ),
);
