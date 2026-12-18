library;

// ignore_for_file: prefer_initializing_formals

import 'dart:convert';

import '../bridge/container_bridge.dart';
import 'container_service.dart';
import 'docker_volume_identity.dart';
import 'errors.dart';
import 'resource_protection.dart';
import 'system_parser.dart';

/// One container's use of a mount source.
class MountUsage {
  const MountUsage({
    required this.containerId,
    required this.destination,
    required this.readOnly,
  });

  final String containerId;

  /// Path inside the container.
  final String destination;

  final bool readOnly;
}

/// Aggregated mount source (host path → all referencing containers).
class MountInfo {
  const MountInfo({
    required this.name,
    required this.type,
    this.source,
    required this.usedBy,
    this.nativeId,
    this.driver,
  });

  /// Stable identifier: host source path, or `tmpfs:<destination>`.
  final String name;

  /// `virtiofs` or `tmpfs` (wire format: `type` is a single-key map).
  final String type;

  /// Host path; null for tmpfs mounts.
  final String? source;

  final List<MountUsage> usedBy;
  final String? nativeId;
  final String? driver;

  /// True when every referencing container mounts this source read-only.
  bool get fullyReadOnly => usedBy.every((usage) => usage.readOnly);

  Map<String, Object?> toWire() => <String, Object?>{
    'name': name,
    'type': type,
    if (source != null) 'source': source,
    'readOnly': fullyReadOnly,
    'usedBy': usedBy
        .map(
          (usage) => <String, Object?>{
            'containerId': usage.containerId,
            'destination': usage.destination,
            'readOnly': usage.readOnly,
          },
        )
        .toList(growable: false),
  };
}

/// Full metadata for a Docker named volume (`docker volume inspect`).
class VolumeInfo {
  const VolumeInfo({
    required this.name,
    required this.driver,
    this.mountpoint,
    this.scope,
    this.createdAt,
    this.labels = const <String, String>{},
    this.options = const <String, String>{},
    this.nativeId,
    this.usedBy = const <MountUsage>[],
    this.raw = const <String, Object?>{},
  });

  final String name;
  final String driver;
  final String? mountpoint;
  final String? scope;
  final DateTime? createdAt;
  final Map<String, String> labels;
  final Map<String, String> options;
  final String? nativeId;
  final List<MountUsage> usedBy;
  final Map<String, Object?> raw;

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'driver': driver,
    'mountpoint': ?mountpoint,
    'scope': ?scope,
    'createdAt': ?createdAt?.toIso8601String(),
    'labels': labels,
    'options': options,
    'nativeId': ?nativeId,
    'usedBy': usedBy
        .map(
          (usage) => <String, Object?>{
            'containerId': usage.containerId,
            'destination': usage.destination,
            'readOnly': usage.readOnly,
          },
        )
        .toList(growable: false),
  };
}

/// Result of `docker volume prune --force`.
class VolumePruneResult {
  const VolumePruneResult({
    required this.deletedVolumes,
    this.reclaimedBytes,
    required this.rawOutput,
  });

  final List<String> deletedVolumes;
  final int? reclaimedBytes;
  final String rawOutput;

  Map<String, Object?> toJson() => <String, Object?>{
    'deletedVolumes': deletedVolumes,
    'reclaimedBytes': ?reclaimedBytes,
    'rawOutput': rawOutput,
  };
}

/// Aggregates container mounts and manages Docker named volumes.
///
/// Mount reads cover every container regardless of state (default
/// [ContainerQuery] includes stopped containers).
class MountService {
  MountService({
    required ContainerService containerService,
    ContainerBridge? bridge,
    this.onChanged,
    ReadResourceProtection? readProtection,
  }) : _containerService = containerService,
       _bridge = bridge,
       _readProtection = readProtection;

  final ContainerService _containerService;
  final ContainerBridge? _bridge;
  final void Function()? onChanged;
  final ReadResourceProtection? _readProtection;

  static const int _inspectBatchSize = 100;
  static const String builtinRoleLabel = 'com.ghost233.resource.role';
  static final RegExp _allFilterPattern = RegExp(
    r'^all=',
    caseSensitive: false,
  );
  static final RegExp _anonymousHexName = RegExp(r'^[0-9a-f]{64}$');

  static Future<BridgeCommandResult> Function(List<String>)
  _completeVolumeRunner(ContainerBridge bridge) =>
      bridge is CompleteOutputContainerBridge
      ? (bridge as CompleteOutputContainerBridge).cliRunForIdentity
      : (List<String> args) => bridge.cliRun(args);

  static bool _isBlockingVolumeProtection(
    ResourceProtection protection, {
    bool ignoreInUse = false,
  }) {
    if (protection.builtin || protection.incomplete) {
      return true;
    }
    if (!ignoreInUse && protection.inUse) {
      return true;
    }
    if (protection.reasons.any(
      (reason) =>
          reason != 'persistentData' &&
          (!ignoreInUse || reason != 'containerReference'),
    )) {
      return true;
    }
    return protection.retained && protection.reasons.isEmpty;
  }

  static bool _isAnonymousVolume(Map<String, dynamic> row) {
    final labels = row['Labels'];
    if (labels is! Map) return true;
    if (labels.containsKey('com.docker.volume.anonymous')) return true;
    final name = row['Name'];
    return labels.isEmpty && name is String && _anonymousHexName.hasMatch(name);
  }

  /// Desktop volume inventory includes volumes with no current mounts.
  Future<List<MountInfo>> listVolumes(List<MountInfo> mounts) async {
    final bridge = _bridge;
    if (bridge == null) {
      return mounts.where((row) => row.type == 'volume').toList();
    }
    final engine = await _containerService.readEngineId();
    final run = _completeVolumeRunner(bridge);
    final names = (await readDockerVolumeNames(run)).toList();
    final volumeMounts = {
      for (final mount in mounts)
        if (mount.type == 'volume') mount.name: mount,
    };
    final inspected = await _inspectDockerVolumes(run, names);
    final volumes = <MountInfo>[];
    for (final name in names) {
      final row = inspected[name]!;
      volumes.add(
        MountInfo(
          name: name,
          type: 'volume',
          source: row['Mountpoint'] as String?,
          driver: row['Driver'] as String?,
          nativeId: engine == null ? null : dockerVolumeIdentity(row, engine),
          usedBy: volumeMounts[name]?.usedBy ?? const [],
        ),
      );
    }
    if (engine != await _containerService.readEngineId() ||
        !names.toSet().containsAll(volumeMounts.keys)) {
      throw const GcmException(GcmErrorCode.conflict, 'Docker 卷清单已改变，请刷新。');
    }
    return volumes;
  }

  /// Creates a Docker named volume (`docker volume create`).
  Future<VolumeInfo> createVolume({
    required String name,
    String? driver,
    Map<String, String> labels = const <String, String>{},
    Map<String, String> opts = const <String, String>{},
  }) async {
    final bridge = _requireBridge();
    final validName = _validVolumeName(name);
    final normalizedDriver = driver?.trim();
    if (driver != null &&
        (normalizedDriver!.isEmpty ||
            normalizedDriver.startsWith('-') ||
            RegExp(r'[\s\u0000]').hasMatch(normalizedDriver))) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid volume driver "$driver".',
      );
    }
    final normalizedLabels = validateDockerKeyValueMap(labels, kind: 'label');
    final normalizedOpts = validateDockerKeyValueMap(opts, kind: 'option');
    final result = await bridge.volumeCreate(
      name: validName,
      driver: normalizedDriver,
      labels: normalizedLabels,
      opts: normalizedOpts,
    );
    _ensureVolumeOk(result, operation: 'volume create', name: validName);
    onChanged?.call();
    return inspectVolume(validName);
  }

  /// Inspects a single Docker named volume (`docker volume inspect`).
  Future<VolumeInfo> inspectVolume(String name) async {
    final bridge = _requireBridge();
    final validName = _validVolumeName(name);
    final result = await bridge.volumeInspect(validName);
    _ensureVolumeOk(result, operation: 'volume inspect', name: validName);
    final Map<String, dynamic> row;
    try {
      final decoded = jsonDecode(result.stdout);
      if (decoded is List && decoded.length == 1 && decoded.single is Map) {
        row = Map<String, dynamic>.from(decoded.single as Map);
      } else if (decoded is Map) {
        row = Map<String, dynamic>.from(decoded);
      } else {
        throw const FormatException('Docker volume inspect shape');
      }
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.internal,
        'Failed to parse Docker volume inspect JSON for "$validName".',
        source: 'cli',
        cause: error,
      );
    }
    final engine = await _containerService.readEngineId();
    final mounts = await listMounts();
    final usedBy = mounts
        .where((mount) => mount.type == 'volume' && mount.name == validName)
        .expand((mount) => mount.usedBy)
        .toList(growable: false);
    final rawLabels = row['Labels'];
    final rawOptions = row['Options'];
    final createdRaw = row['CreatedAt'] as String?;
    return VolumeInfo(
      name: row['Name'] as String? ?? validName,
      driver: row['Driver'] as String? ?? '',
      mountpoint: row['Mountpoint'] as String?,
      scope: row['Scope'] as String?,
      createdAt: createdRaw == null ? null : DateTime.tryParse(createdRaw),
      labels: rawLabels is Map
          ? Map<String, String>.unmodifiable(
              rawLabels.map((k, v) => MapEntry('$k', '$v')),
            )
          : const <String, String>{},
      options: rawOptions is Map
          ? Map<String, String>.unmodifiable(
              rawOptions.map((k, v) => MapEntry('$k', '$v')),
            )
          : const <String, String>{},
      nativeId: engine == null ? null : dockerVolumeIdentity(row, engine),
      usedBy: List<MountUsage>.unmodifiable(usedBy),
      raw: Map<String, Object?>.unmodifiable(row.cast<String, Object?>()),
    );
  }

  /// Deletes a Docker named volume after checking container usage and
  /// configured retention/protection rules. [force] defaults to `false`.
  Future<void> deleteVolume(
    String name, {
    bool force = false,
    ReadResourceProtection? readProtection,
  }) async {
    final bridge = _requireBridge();
    final validName = _validVolumeName(name);
    VolumeInfo? volume;
    try {
      volume = await inspectVolume(validName);
    } on GcmException catch (error) {
      if (error.code == GcmErrorCode.notFound && force) {
        return;
      }
      rethrow;
    }
    if (volume.usedBy.isNotEmpty) {
      final holders = volume.usedBy
          .map((u) => u.containerId)
          .toSet()
          .join(', ');
      throw GcmException(
        GcmErrorCode.conflict,
        'Volume "$validName" is in use by containers: $holders.',
        hint: 'Stop and remove referencing containers before deleting the volume.',
      );
    }
    if (volume.labels[builtinRoleLabel]?.isNotEmpty == true) {
      throw GcmException(
        GcmErrorCode.conflict,
        'Volume "$validName" is marked as a built-in/protected resource.',
      );
    }
    final reader = readProtection ?? _readProtection;
    if (reader != null) {
      final engineId = await _containerService.readEngineId();
      if (engineId == null) {
        throw const GcmException(
          GcmErrorCode.runtimeUnavailable,
          'Unable to verify Docker engine identity before deleting volume.',
          hint: 'Check Docker connection and retry.',
        );
      }
      final protections = await reader('volume');
      final protection =
          (volume.nativeId == null
              ? null
              : protections[(kind: 'volume', identity: volume.nativeId!)]) ??
          protections[(kind: 'volume', identity: validName)];
      if (protection != null && _isBlockingVolumeProtection(protection)) {
        final blockingReasons = protection.reasons
            .where((reason) => reason != 'persistentData')
            .toList(growable: false);
        final reasons = blockingReasons.isEmpty
            ? protection.group.label
            : blockingReasons.join(', ');
        throw GcmException(
          GcmErrorCode.conflict,
          'Volume "$validName" is protected ($reasons).',
          hint: 'Use the explicit directory cleanup flow to release or confirm deletion.',
        );
      }
    }
    final result = await bridge.volumeDelete(validName, force: force);
    _ensureVolumeOk(result, operation: 'volume delete', name: validName);
    onChanged?.call();
  }

  /// Validates that pruning unused Docker volumes is allowed under built-in
  /// role labels and [readProtection].
  ///
  /// When [ignoreContainerIds] is non-empty (used by `system_prune` for
  /// stopped containers about to be deleted in the same command), mounts
  /// belonging solely to those containers do not count as keeping a volume
  /// in use.
  Future<void> ensurePruneVolumesAllowed({
    bool all = false,
    List<String> filters = const <String>[],
    ReadResourceProtection? readProtection,
    Set<String> ignoreContainerIds = const <String>{},
  }) async {
    await _preparePruneVolumes(
      bridge: _requireBridge(),
      all: all,
      filters: filters,
      readProtection: readProtection,
      ignoreContainerIds: ignoreContainerIds,
    );
  }

  Future<List<String>> _preparePruneVolumes({
    required ContainerBridge bridge,
    required bool all,
    required List<String> filters,
    required ReadResourceProtection? readProtection,
    Set<String> ignoreContainerIds = const <String>{},
  }) async {
    final normalizedFilters = validateDockerFilters(filters);
    if (!all && normalizedFilters.any(_allFilterPattern.hasMatch)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Filter "all=" is not allowed when pruneVolumes(all: false).',
        hint: 'Pass all: true explicitly to prune named volumes.',
      );
    }
    final reader = readProtection ?? _readProtection;
    String? engineId;
    if (reader != null) {
      engineId = await _containerService.readEngineId();
      if (engineId == null) {
        throw const GcmException(
          GcmErrorCode.runtimeUnavailable,
          'Unable to verify Docker engine identity before pruning volumes.',
          hint: 'Check Docker connection and retry.',
        );
      }
    }
    final Map<String, Map<String, dynamic>> inspected;
    try {
      final run = _completeVolumeRunner(bridge);
      final names = (await readDockerVolumeNames(run)).toList(growable: false);
      inspected = await _inspectDockerVolumes(run, names);
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.runtimeUnavailable,
        'Unable to verify Docker volume inventory before pruning.',
        source: 'cli',
        cause: error,
      );
    }
    final inspectedByIdentity = <String, Map<String, dynamic>>{};
    final builtinCandidates = <String>[];
    for (final entry in inspected.entries) {
      final row = entry.value;
      if (engineId != null) {
        final identity = dockerVolumeIdentity(row, engineId);
        if (identity != null) inspectedByIdentity[identity] = row;
      }
      if (!all && !_isAnonymousVolume(row)) continue;
      final rawLabels = row['Labels'];
      if (rawLabels is Map &&
          rawLabels[builtinRoleLabel] is String &&
          (rawLabels[builtinRoleLabel] as String).isNotEmpty) {
        builtinCandidates.add(entry.key);
      }
    }
    Set<String>? survivingUsedNames;
    if (builtinCandidates.isNotEmpty ||
        (reader != null && ignoreContainerIds.isNotEmpty)) {
      final mounts = await listMounts();
      survivingUsedNames = <String>{
        for (final mount in mounts)
          if (mount.type == 'volume' &&
              mount.usedBy.any(
                (usage) => !ignoreContainerIds.contains(usage.containerId),
              ))
            mount.name,
      };
    }
    if (builtinCandidates.isNotEmpty) {
      final unusedBuiltins = builtinCandidates
          .where((name) => !survivingUsedNames!.contains(name))
          .toList(growable: false);
      if (unusedBuiltins.isNotEmpty) {
        throw GcmException(
          GcmErrorCode.conflict,
          'Built-in or protected unused volumes exist (${unusedBuiltins.length}); refusing blind volume prune.',
          hint: 'Release or delete specific unprotected volumes instead.',
        );
      }
    }
    if (reader != null) {
      final protections = await reader('volume');
      final blocked = <String>[];
      for (final entry in protections.entries) {
        final protection = entry.value;
        final row =
            inspectedByIdentity[entry.key.identity] ??
            inspected[entry.key.identity];
        final volumeName = row?['Name'] as String? ?? entry.key.identity;
        final stillUsed = ignoreContainerIds.isEmpty
            ? protection.inUse
            : (protection.inUse && survivingUsedNames!.contains(volumeName));
        if (stillUsed ||
            !_isBlockingVolumeProtection(
              protection,
              ignoreInUse: protection.inUse,
            )) {
          continue;
        }
        if (!all && row != null && !_isAnonymousVolume(row)) {
          continue;
        }
        blocked.add(entry.key.identity);
      }
      if (blocked.isNotEmpty) {
        throw GcmException(
          GcmErrorCode.conflict,
          'Protected or retained volumes exist (${blocked.length}); refusing blind volume prune.',
          hint: 'Release or delete specific unprotected volumes instead.',
        );
      }
    }
    return normalizedFilters;
  }

  /// Explicitly prunes unused Docker volumes (`all: false` prunes anonymous
  /// volumes only, matching Docker CLI defaults).
  Future<VolumePruneResult> pruneVolumes({
    bool all = false,
    List<String> filters = const <String>[],
    ReadResourceProtection? readProtection,
  }) async {
    final bridge = _requireBridge();
    final normalizedFilters = await _preparePruneVolumes(
      bridge: bridge,
      all: all,
      filters: filters,
      readProtection: readProtection,
    );
    final result = await bridge.volumePrune(
      all: all,
      filters: normalizedFilters,
    );
    _ensureVolumeOk(result, operation: 'volume prune');
    onChanged?.call();
    final summary = parseDockerPruneOutput(result.stdout);
    return VolumePruneResult(
      deletedVolumes: summary.deletedItems,
      reclaimedBytes: summary.reclaimedBytes,
      rawOutput: summary.rawOutput,
    );
  }

  ContainerBridge _requireBridge() =>
      _bridge ??
      (throw const GcmException(
        GcmErrorCode.internal,
        'Docker volume bridge is unavailable.',
      ));

  static String _validVolumeName(String raw) {
    final value = raw.trim();
    if (!dockerVolumeName.hasMatch(value)) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid volume name "$raw". Must start with an alphanumeric character and contain only letters, numbers, dot, underscore, or dash.',
      );
    }
    return value;
  }

  static void _ensureVolumeOk(
    BridgeCommandResult result, {
    required String operation,
    String? name,
  }) {
    if (result.ok && !result.outputMayBeIncomplete) return;
    if (result.timedOut) {
      throw GcmException(
        GcmErrorCode.timeout,
        'Docker $operation timed out.',
        source: 'cli',
      );
    }
    final detail = result.stderr.trim().isNotEmpty
        ? result.stderr.trim()
        : result.stdout.trim();
    final lower = detail.toLowerCase();
    if (lower.contains('no such volume') || lower.contains('not found')) {
      throw GcmException(
        GcmErrorCode.notFound,
        'Volume "${name ?? ''}" was not found.',
        hint: detail.isEmpty ? null : detail,
        source: 'cli',
      );
    }
    if (lower.contains('in use') ||
        lower.contains('already exists') ||
        lower.contains('conflict')) {
      throw GcmException(
        GcmErrorCode.conflict,
        'Docker $operation conflict: $detail',
        source: 'cli',
      );
    }
    throw GcmException(
      GcmErrorCode.internal,
      'Docker $operation failed (exit ${result.exitCode}).',
      hint: detail.isEmpty ? null : detail,
      source: 'cli',
    );
  }

  static Future<Map<String, Map<String, dynamic>>> _inspectDockerVolumes(
    Future<BridgeCommandResult> Function(List<String>) run,
    List<String> names,
  ) async {
    if (names.isEmpty) return const {};
    final byName = <String, Map<String, dynamic>>{};
    for (var i = 0; i < names.length; i += _inspectBatchSize) {
      final chunk = names
          .skip(i)
          .take(_inspectBatchSize)
          .toList(growable: false);
      final result = await run(['volume', 'inspect', ...chunk]);
      if (!result.ok || result.outputMayBeIncomplete) {
        throw const FormatException('Docker volume inspect incomplete');
      }
      final decoded = jsonDecode(result.stdout);
      if (decoded is! List || decoded.length != chunk.length) {
        throw const FormatException('Docker volume inspect shape');
      }
      final expected = chunk.toSet();
      for (final entry in decoded) {
        if (entry is! Map<String, dynamic>) {
          throw const FormatException('Docker volume inspect shape');
        }
        final name = entry['Name'];
        if (name is! String || !expected.remove(name)) {
          throw const FormatException('Docker volume inspect shape');
        }
        byName[name] = entry;
      }
      if (expected.isNotEmpty) {
        throw const FormatException('Docker volume inspect shape');
      }
    }
    return byName;
  }

  /// All mounts aggregated by source, including stopped containers (mount
  /// config exists independently of run state).
  Future<List<MountInfo>> listMounts() async {
    final containers = await _containerService.listContainers(
      const ContainerQuery(),
    );
    final byName = <(String, String), _MutableMount>{};
    for (final container in containers) {
      for (final parsed in _parseMounts(container.rawConfiguration['mounts'])) {
        final name = parsed.name;
        byName
            .putIfAbsent(
              (parsed.type, name),
              () => _MutableMount(
                name: name,
                type: parsed.type,
                source: parsed.source,
              ),
            )
            .usedBy
            .add(
              MountUsage(
                containerId: container.id,
                destination: parsed.destination,
                readOnly: parsed.readOnly,
              ),
            );
      }
    }
    return byName.values
        .map(
          (entry) => MountInfo(
            name: entry.name,
            type: entry.type,
            source: entry.source,
            usedBy: List.unmodifiable(entry.usedBy),
          ),
        )
        .toList(growable: false);
  }

  /// Detail for one mount [name] (host source path or `tmpfs:<destination>`).
  Future<MountInfo> inspectMount(String name) async {
    final mounts = await listMounts();
    for (final mount in mounts) {
      if (mount.name == name) return mount;
    }
    throw GcmException(
      GcmErrorCode.notFound,
      'Mount "$name" was not found.',
      hint:
          'Mount names are host source paths (or tmpfs:<destination>); '
          'list mounts first to get exact names.',
    );
  }

  /// Parses the wire format (locked against CLI 1.5.0):
  /// `{"destination", "options": ["ro"], "source", "type": {"virtiofs": {}}}`
  static List<_ParsedMount> _parseMounts(Object? value) {
    if (value is! List) return const [];
    final result = <_ParsedMount>[];
    for (final entry in value) {
      if (entry is! Map) continue;
      final map = entry.cast<String, Object?>();
      final destination = map['destination'];
      if (destination is! String) continue;
      final typeMap = map['type'];
      final type = typeMap is Map && typeMap.isNotEmpty
          ? typeMap.keys.first as String
          : 'virtiofs';
      final source = map['source'] as String?;
      final options = map['options'];
      final readOnly = options is List && options.contains('ro');
      result.add(
        _ParsedMount(
          name: source ?? 'tmpfs:$destination',
          type: type,
          source: source,
          destination: destination,
          readOnly: readOnly,
        ),
      );
    }
    return result;
  }
}

class _ParsedMount {
  const _ParsedMount({
    required this.name,
    required this.type,
    required this.source,
    required this.destination,
    required this.readOnly,
  });

  final String name;
  final String type;
  final String? source;
  final String destination;
  final bool readOnly;
}

class _MutableMount {
  _MutableMount({required this.name, required this.type, required this.source});

  final String name;
  final String type;
  final String? source;
  final List<MountUsage> usedBy = <MountUsage>[];
}
