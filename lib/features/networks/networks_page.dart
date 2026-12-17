/// 网络页（ui-ia.md D7）：网络表（名称/子网/模式/容器数），行展开显示
/// 接入的成员容器。只读页，无写入口（网络创建于 v2）。
library;

// ignore_for_file: prefer_initializing_formals

import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/errors.dart';
import '../../services/network_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart';
import '../../ui/desktop_layout.dart';
import '../../services/resource_protection.dart';
import '../resource_browser.dart';
import '../system/readiness_controller.dart';
import '../../app/placeholders.dart';
import '../../app/section_widgets.dart';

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
  });

  final NetworkService service;
  final ReadinessController controller;
  final VoidCallback onOpenRuntime;
  final DesktopLayout? layout;
  final ReadResourceProtection? readProtection;

  @override
  State<NetworksPage> createState() => _NetworksPageState();
}

class _NetworksPageState extends State<NetworksPage> {
  late final NetworksController _networks;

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

  bool _ready = false;

  void _readinessChanged() {
    final ready = widget.controller.readiness?.ready ?? false;
    if (ready == _ready) return;
    setState(() => _ready = ready);
    if (widget.controller.readiness?.ready ?? false) {
      unawaited(_networks.refresh());
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_readinessChanged);
    _networks.dispose();
    super.dispose();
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
              subtitle: '只读视图（网络创建于后续版本）',
              loading: _networks.loading,
              onRefresh: _networks.refresh,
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
        return ResourceDetailTabs(
          onBack: back,
          backLabel: '返回网络列表',
          tabs: {
            '信息': ListView(
              padding: const EdgeInsets.all(16),
              children: [
                SectionCard(
                  title: network.id,
                  child: Column(
                    children: [
                      if (network.nativeId case final id?)
                        _KvRow('原生 ID', id, mono: true),
                      _KvRow('作用域', network.mode),
                      _KvRow('驱动', network.plugin),
                      _KvRow('子网', network.subnet ?? '无子网', mono: true),
                      if (network.gateway case final gateway?)
                        _KvRow('网关', gateway, mono: true),
                      _KvRow('容器数', '${network.containerCount} 个容器'),
                    ],
                  ),
                ),
              ],
            ),
            '关联容器': _NetworkMembers(network: network, service: widget.service),
            '引用与保护': ResourceProtectionDetail(row: row),
          },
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
  const _NetworkMembers({required this.network, required this.service});
  final NetworkInfo network;
  final NetworkService service;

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
    if (oldWidget.network != widget.network) _detail = _load();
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
    return FutureBuilder(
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
          return const Center(child: Text('没有关联容器'));
        }
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            for (final member in detail.containers)
              SectionCard(
                title: member.hostname,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    CopyValue(value: member.containerId),
                    if (member.address.isNotEmpty)
                      CopyValue(value: member.address),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

class _KvRow extends StatelessWidget {
  const _KvRow(this.label, this.value, {this.mono = false});

  final String label;
  final String value;
  final bool mono;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110,
            child: Text(
              label,
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
          ),
          Expanded(
            child: SelectableText(
              value.isEmpty ? '—' : value,
              style: mono ? monoTextStyle(context) : theme.textTheme.bodyMedium,
            ),
          ),
        ],
      ),
    );
  }
}
