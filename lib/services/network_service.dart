library;

// ignore_for_file: prefer_initializing_formals

import 'dart:convert';

import '../bridge/container_bridge.dart';
import 'container_models.dart';
import 'container_service.dart';
import 'errors.dart';

/// One network as reported by `container network ls`.
class NetworkInfo {
  const NetworkInfo({
    required this.id,
    this.nativeId,
    required this.plugin,
    required this.mode,
    this.subnet,
    this.gateway,
    required this.builtin,
    required this.labels,
    required this.containerCount,
  });

  final String id;
  final String? nativeId;
  final String plugin;
  final String mode;

  /// IPv4 subnet CIDR (e.g. "192.168.64.0/24"); null when absent.
  final String? subnet;

  final String? gateway;

  final bool builtin;

  final Map<String, String> labels;

  /// Containers currently attached (from snapshot join).
  final int containerCount;

  Map<String, Object?> toWire() => <String, Object?>{
    'id': id,
    'plugin': plugin,
    'mode': mode,
    if (subnet != null) 'subnet': subnet,
    if (gateway != null) 'gateway': gateway,
    'builtin': builtin,
    'containerCount': containerCount,
  };
}

/// One container attached to a network (for `network_get`).
class NetworkMember {
  const NetworkMember({
    required this.containerId,
    required this.hostname,
    required this.address,
  });

  final String containerId;
  final String hostname;

  /// IPv4 without prefix; empty when absent.
  final String address;

  Map<String, Object?> toWire() => <String, Object?>{
    'id': containerId,
    'hostname': hostname,
    'ip': address,
  };
}

/// `network_get` payload: network fields plus member containers.
class NetworkDetail {
  const NetworkDetail({required this.info, required this.containers});

  final NetworkInfo info;
  final List<NetworkMember> containers;

  Map<String, Object?> toWire() => <String, Object?>{
    ...info.toWire(),
    'containers': containers
        .map((member) => member.toWire())
        .toList(growable: false),
  };
}

class NetworkService {
  NetworkService({
    required ContainerBridge bridge,
    required ContainerService containerService,
    this.onChanged,
  }) : _bridge = bridge,
       _containerService = containerService;

  final ContainerBridge _bridge;
  final ContainerService _containerService;
  final void Function()? onChanged;

  static const String builtinRoleLabel = 'com.ghost233.resource.role';

  /// All networks with member counts. Includes `default` even when no
  /// container is attached.
  Future<List<NetworkInfo>> listNetworks() async {
    final raw = await _bridge.networkList();
    _ensureOk(raw, 'network list');
    final infos = parseNetworkList(raw.stdout);
    final containers = await _containerService.listContainers(
      const ContainerQuery(),
    );
    return infos
        .map(
          (info) => NetworkInfo(
            id: info.id,
            nativeId: info.nativeId,
            plugin: info.plugin,
            mode: info.mode,
            subnet: info.subnet,
            gateway: info.gateway,
            builtin: info.builtin,
            labels: info.labels,
            containerCount: containers
                .where(
                  (container) => container.networks.any(
                    (attachment) =>
                        _matchesNetwork(container, attachment, info),
                  ),
                )
                .length,
          ),
        )
        .toList(growable: false);
  }

  /// One network plus its member containers ([id] is the network name).
  Future<NetworkDetail> getNetwork(
    String id, {
    String? expectedNativeId,
  }) async {
    final raw = await _bridge.networkInspect(id);
    if (!raw.ok) {
      final lower = raw.combinedOutput.toLowerCase();
      if (!raw.timedOut &&
          (lower.contains('not found') || lower.contains('no such'))) {
        throw GcmException(
          GcmErrorCode.notFound,
          'Network "$id" was not found.',
          hint: 'Run network_list for the exact name.',
        );
      }
      _ensureOk(raw, 'network inspect');
    }
    if (raw.outputMayBeIncomplete) {
      _ensureOk(raw, 'network inspect');
    }
    final parsed = _parseNetworkInspect(raw.stdout);
    NetworkInfo? match;
    for (final network in parsed) {
      if ((network.id == id || network.nativeId == id) &&
          (expectedNativeId == null || network.nativeId == expectedNativeId)) {
        match = network;
        break;
      }
    }
    if (match == null) {
      throw GcmException(
        GcmErrorCode.notFound,
        'Network "$id" was not found.',
        hint: 'Run network_list for the exact name.',
      );
    }
    final containers = await _containerService.listContainers(
      const ContainerQuery(),
    );
    final members = <NetworkMember>[];
    for (final container in containers) {
      for (final attachment in container.networks) {
        if (_matchesNetwork(container, attachment, match)) {
          members.add(
            NetworkMember(
              containerId: container.id,
              hostname: attachment.hostname,
              address: attachment.address,
            ),
          );
        }
      }
    }
    final detailInfo = NetworkInfo(
      id: match.id,
      nativeId: match.nativeId,
      plugin: match.plugin,
      mode: match.mode,
      subnet: match.subnet,
      gateway: match.gateway,
      builtin: match.builtin,
      labels: match.labels,
      containerCount: members.length,
    );
    return NetworkDetail(
      info: detailInfo,
      containers: List.unmodifiable(members),
    );
  }

  static List<NetworkInfo> _parseNetworkInspect(String stdout) {
    Object? decoded;
    try {
      decoded = jsonDecode(stdout);
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.internal,
        'container network inspect returned non-JSON output.',
        cause: error,
      );
    }
    if (decoded is Map) {
      return _parseNetworkEntries([decoded]);
    }
    if (decoded is List) {
      return _parseNetworkEntries(decoded);
    }
    throw const GcmException(
      GcmErrorCode.internal,
      'container network inspect returned an unexpected JSON shape.',
    );
  }

  static bool _matchesNetwork(
    ContainerSnapshotInfo container,
    ContainerNetworkAttachment attachment,
    NetworkInfo network,
  ) {
    if (attachment.network != network.id) return false;
    final nativeId = network.nativeId;
    if (nativeId == null) return true;
    final raw = container.rawConfiguration['docker'];
    final settings = raw is Map ? raw['NetworkSettings'] : null;
    final networks = settings is Map ? settings['Networks'] : null;
    final attached = networks is Map ? networks[network.id] : null;
    return attached is Map && attached['NetworkID'] == nativeId;
  }

  /// Parses the `network ls --format json` array (wire locked against CLI
  /// 1.5.0: `configuration{name,mode,plugin,labels}` +
  /// `status{ipv4Subnet,ipv4Gateway}`).
  static List<NetworkInfo> parseNetworkList(String stdout) {
    Object? decoded;
    try {
      decoded = jsonDecode(stdout);
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.internal,
        'container network ls returned non-JSON output.',
        cause: error,
      );
    }
    if (decoded is! List) {
      throw const GcmException(
        GcmErrorCode.internal,
        'container network ls returned an unexpected JSON shape.',
      );
    }
    return _parseNetworkEntries(decoded);
  }

  static List<NetworkInfo> _parseNetworkEntries(List<Object?> decoded) {
    final result = <NetworkInfo>[];
    for (final entry in decoded) {
      if (entry is! Map) continue;
      final map = entry.cast<String, Object?>();
      final config = map;
      final ipam = map['IPAM'] as Map?;
      final configurations = ipam?['Config'] as List? ?? [];
      final status = configurations.isEmpty
          ? <String, Object?>{}
          : Map<String, Object?>.from(configurations.first as Map);
      final id = config['Name'] as String?;
      if (id == null) continue;
      final rawLabels = config['Labels'];
      final labels = rawLabels is Map
          ? rawLabels.map((k, v) => MapEntry(k.toString(), v.toString()))
          : <String, String>{};
      result.add(
        NetworkInfo(
          id: id,
          nativeId: config['Id'] as String?,
          plugin: config['Driver'] as String? ?? '',
          mode: config['Scope'] as String? ?? '',
          subnet: status['Subnet'] as String?,
          gateway: status['Gateway'] as String?,
          builtin: const {'bridge', 'host', 'none'}.contains(id),
          labels: labels,
          containerCount: 0,
        ),
      );
    }
    return result;
  }

  static void _ensureOk(BridgeCommandResult result, String operation) {
    if (result.ok && !result.outputMayBeIncomplete) return;
    throw GcmException(
      GcmErrorCode.internal,
      'container $operation failed (exit ${result.exitCode}).',
      hint: result.stderr.trim().isEmpty ? null : result.stderr.trim(),
      source: 'cli',
    );
  }
}
