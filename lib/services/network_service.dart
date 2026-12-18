library;

// ignore_for_file: prefer_initializing_formals

import 'dart:convert';
import 'dart:io' show InternetAddress, InternetAddressType;

import '../bridge/container_bridge.dart';
import 'container_models.dart';
import 'container_service.dart';
import 'errors.dart';
import 'system_parser.dart';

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

/// Result of `docker network prune --force`.
class NetworkPruneResult {
  const NetworkPruneResult({
    required this.deletedNetworks,
    required this.rawOutput,
  });

  final List<String> deletedNetworks;
  final String rawOutput;

  Map<String, Object?> toJson() => <String, Object?>{
    'deletedNetworks': deletedNetworks,
    'rawOutput': rawOutput,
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
  static const Set<String> builtinNetworks = <String>{'bridge', 'host', 'none'};
  static final RegExp _namePattern = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]*$');
  static final RegExp _fullIdPattern = RegExp(r'^[0-9a-f]{64}$');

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

  /// Creates a Docker network (`docker network create`).
  Future<NetworkInfo> createNetwork({
    required String name,
    String? driver,
    String? subnet,
    String? gateway,
    bool internal = false,
    Map<String, String> labels = const <String, String>{},
  }) async {
    final validName = _validReference(name, kind: 'network name');
    if (builtinNetworks.contains(validName)) {
      throw GcmException(
        GcmErrorCode.conflict,
        'Built-in network "$validName" cannot be created.',
      );
    }
    final normalizedDriver = driver?.trim();
    if (driver != null &&
        (normalizedDriver!.isEmpty ||
            normalizedDriver.startsWith('-') ||
            RegExp(r'[\s\u0000]').hasMatch(normalizedDriver))) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid network driver "$driver".',
      );
    }
    final normalizedSubnet = subnet == null ? null : _validCidr(subnet);
    final normalizedGateway = gateway == null ? null : _validGateway(gateway);
    if (normalizedGateway != null && normalizedSubnet == null) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Network gateway requires a subnet.',
      );
    }
    final normalizedLabels = validateDockerKeyValueMap(labels, kind: 'label');
    final result = await _bridge.networkCreate(
      name: validName,
      driver: normalizedDriver,
      subnet: normalizedSubnet,
      gateway: normalizedGateway,
      internal: internal,
      labels: normalizedLabels,
    );
    _ensureMutationOk(result, 'network create', id: validName);
    onChanged?.call();
    final inspected = await _bridge.networkInspect(validName);
    if (inspected.ok && !inspected.outputMayBeIncomplete) {
      try {
        final parsed = _parseNetworkInspect(inspected.stdout);
        for (final entry in parsed) {
          if (entry.id == validName) return entry;
        }
      } on GcmException {
        // Fall through to synthesized info when inspect payload is absent.
      }
    }
    final rawId = result.stdout.trim();
    return NetworkInfo(
      id: validName,
      nativeId: rawId.isEmpty ? null : rawId,
      plugin: normalizedDriver ?? 'bridge',
      mode: 'local',
      subnet: normalizedSubnet,
      gateway: normalizedGateway,
      builtin: false,
      labels: normalizedLabels,
      containerCount: 0,
    );
  }

  /// Deletes a Docker network (`docker network rm`).
  ///
  /// Built-in networks (`bridge`, `host`, `none`) are always blocked.
  Future<void> deleteNetwork(String id, {String? expectedNativeId}) async {
    final validId = _validReference(id, kind: 'network');
    if (builtinNetworks.contains(validId)) {
      throw GcmException(
        GcmErrorCode.conflict,
        'Built-in network "$validId" cannot be deleted.',
      );
    }
    if (expectedNativeId != null || _fullIdPattern.hasMatch(validId)) {
      final inspected = await _bridge.networkInspect(validId);
      if (!inspected.ok) {
        _ensureMutationOk(inspected, 'network inspect', id: validId);
      }
      final parsed = _parseNetworkInspect(inspected.stdout);
      final match = parsed
          .where((n) => n.id == validId || n.nativeId == validId)
          .firstOrNull;
      if (match == null) {
        throw GcmException(
          GcmErrorCode.notFound,
          'Network "$validId" was not found.',
        );
      }
      if (match.builtin) {
        throw GcmException(
          GcmErrorCode.conflict,
          'Built-in network "${match.id}" cannot be deleted.',
        );
      }
      if (expectedNativeId != null && match.nativeId != expectedNativeId) {
        throw GcmException(
          GcmErrorCode.conflict,
          'Network "$validId" identity changed before deletion.',
        );
      }
    }
    final result = await _bridge.networkDelete(validId);
    _ensureMutationOk(result, 'network delete', id: validId);
    onChanged?.call();
  }

  /// Connects [container] to [network] (`docker network connect`).
  Future<void> connectContainer(
    String network,
    String container, {
    List<String> aliases = const <String>[],
  }) async {
    final validNetwork = _validReference(network, kind: 'network');
    final validContainer = _validReference(container, kind: 'container');
    final normalizedAliases = <String>[];
    for (final alias in aliases) {
      final trimmed = alias.trim();
      if (trimmed.isEmpty ||
          trimmed.startsWith('-') ||
          RegExp(r'[\s\u0000]').hasMatch(trimmed)) {
        throw GcmException(
          GcmErrorCode.invalidArgument,
          'Invalid network alias "$alias".',
        );
      }
      normalizedAliases.add(trimmed);
    }
    final result = await _bridge.networkConnect(
      validNetwork,
      validContainer,
      aliases: List<String>.unmodifiable(normalizedAliases),
    );
    _ensureMutationOk(result, 'network connect', id: validNetwork);
    onChanged?.call();
  }

  /// Disconnects [container] from [network] (`docker network disconnect`).
  Future<void> disconnectContainer(
    String network,
    String container, {
    bool force = false,
  }) async {
    final validNetwork = _validReference(network, kind: 'network');
    final validContainer = _validReference(container, kind: 'container');
    final result = await _bridge.networkDisconnect(
      validNetwork,
      validContainer,
      force: force,
    );
    _ensureMutationOk(result, 'network disconnect', id: validNetwork);
    onChanged?.call();
  }

  /// Prunes all unused user-defined networks (`docker network prune --force`).
  Future<NetworkPruneResult> pruneNetworks({
    List<String> filters = const <String>[],
  }) async {
    final normalizedFilters = validateDockerFilters(filters);
    final result = await _bridge.networkPrune(filters: normalizedFilters);
    _ensureMutationOk(result, 'network prune');
    onChanged?.call();
    final summary = parseDockerPruneOutput(result.stdout);
    return NetworkPruneResult(
      deletedNetworks: summary.deletedItems,
      rawOutput: summary.rawOutput,
    );
  }

  static String _validReference(String raw, {required String kind}) {
    final value = raw.trim();
    if (!_namePattern.hasMatch(value)) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid $kind "$raw". Must start with an alphanumeric character and contain only letters, numbers, dot, underscore, or dash.',
      );
    }
    return value;
  }

  static String _validCidr(String raw) {
    final value = raw.trim();
    final slash = value.indexOf('/');
    if (slash <= 0 || slash == value.length - 1) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid subnet CIDR "$raw".',
      );
    }
    final address = InternetAddress.tryParse(value.substring(0, slash));
    final prefix = int.tryParse(value.substring(slash + 1));
    final maxPrefix = address?.type == InternetAddressType.IPv6 ? 128 : 32;
    if (address == null || prefix == null || prefix < 0 || prefix > maxPrefix) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid subnet CIDR "$raw".',
      );
    }
    return value;
  }

  static String _validGateway(String raw) {
    final value = raw.trim();
    if (InternetAddress.tryParse(value) == null) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid gateway IP "$raw".',
      );
    }
    return value;
  }

  static void _ensureMutationOk(
    BridgeCommandResult result,
    String operation, {
    String? id,
  }) {
    if (result.ok && !result.outputMayBeIncomplete) return;
    if (result.timedOut) {
      throw GcmException(
        GcmErrorCode.timeout,
        'container $operation timed out.',
        source: 'cli',
      );
    }
    final detail = result.stderr.trim().isNotEmpty
        ? result.stderr.trim()
        : result.stdout.trim();
    final lower = detail.toLowerCase();
    if (lower.contains('not found') || lower.contains('no such')) {
      throw GcmException(
        GcmErrorCode.notFound,
        id == null
            ? '$operation target was not found.'
            : 'Network "$id" was not found.',
        hint: detail.isEmpty ? null : detail,
        source: 'cli',
      );
    }
    if (lower.contains('already exists') ||
        lower.contains('has active endpoints') ||
        lower.contains('is in use') ||
        lower.contains('not connected') ||
        lower.contains('pre-defined network')) {
      throw GcmException(
        GcmErrorCode.conflict,
        'container $operation conflict: $detail',
        source: 'cli',
      );
    }
    _ensureOk(result, operation);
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
