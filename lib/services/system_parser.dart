library;

import 'dart:convert';

import '../bridge/container_bridge.dart';
import '../bridge/docker_container_bridge.dart' show DockerContainerBridge;
import 'errors.dart';

final Expando<({String id, DateTime expiresAt})> _engineIdCache =
    Expando<({String id, DateTime expiresAt})>();
const Duration _engineIdCacheTtl = Duration(seconds: 2);

/// Invalidates the cached Docker engine ID for [bridge].
void invalidateDockerEngineIdCache(ContainerBridge bridge) {
  _engineIdCache[bridge] = null;
}

/// A daemon reports its own ID. A socket, context name or data path can be reused.
Future<String?> readDockerEngineId(ContainerBridge bridge) async {
  final now = DateTime.now();
  final cached = _engineIdCache[bridge];
  if (cached != null && now.isBefore(cached.expiresAt)) {
    return cached.id;
  }
  try {
    final result = await bridge.systemStatus();
    if (!result.ok || result.outputMayBeIncomplete) {
      _engineIdCache[bridge] = null;
      return null;
    }
    final data = jsonDecode(result.stdout);
    if (data is Map && dockerServerErrorsFromMap(data).isNotEmpty) {
      _engineIdCache[bridge] = null;
      return null;
    }
    final id = data is Map ? data['ID'] : null;
    if (id is String && id.isNotEmpty && id == id.trim()) {
      _engineIdCache[bridge] = (id: id, expiresAt: now.add(_engineIdCacheTtl));
      return id;
    }
    _engineIdCache[bridge] = null;
    return null;
  } on Object {
    _engineIdCache[bridge] = null;
    return null;
  }
}

String? dockerEngineIdentityIssue(String? recorded, String? current) =>
    switch ((recorded, current)) {
      (null, _) || (_, null) => 'engineIdentityUnverified',
      _ when recorded != current => 'engineChanged',
      _ => null,
    };

/// Minimal semantic version (major.minor.patch, optional suffix ignored).
class RuntimeVersion implements Comparable<RuntimeVersion> {
  const RuntimeVersion(this.major, this.minor, this.patch);

  factory RuntimeVersion.parse(String raw) {
    final match = RegExp(r'^(\d+)\.(\d+)\.(\d+)').firstMatch(raw.trim());
    if (match == null) {
      throw FormatException('not a semantic version: "$raw"');
    }
    return RuntimeVersion(
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
      int.parse(match.group(3)!),
    );
  }

  final int major;
  final int minor;
  final int patch;

  @override
  int compareTo(RuntimeVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    return patch.compareTo(other.patch);
  }

  bool operator <(RuntimeVersion o) => compareTo(o) < 0;
  bool operator >=(RuntimeVersion o) => compareTo(o) >= 0;

  @override
  String toString() => '$major.$minor.$patch';
}

class RuntimeVersions {
  const RuntimeVersions({required this.cli, this.apiServer});

  /// Version of the `container` CLI itself.
  final RuntimeVersion cli;

  final RuntimeVersion? apiServer;

  bool get skewed =>
      apiServer != null && apiServer.toString() != cli.toString();
}

RuntimeVersions parseSystemVersions(String stdout) {
  final Object? decoded;
  try {
    decoded = jsonDecode(stdout);
  } on FormatException catch (e) {
    throw FormatException('system version output is not JSON: ${e.message}');
  }
  if (decoded is! Map || decoded['Client'] is! Map) {
    throw const FormatException('Docker version output has no Client object');
  }
  final server = decoded['Server'];
  return RuntimeVersions(
    cli: RuntimeVersion.parse('${decoded['Client']['Version']}'),
    apiServer: server is Map && server['Version'] is String
        ? RuntimeVersion.parse(server['Version'] as String)
        : null,
  );
}

class SystemResources {
  const SystemResources({
    required this.containersRunning,
    required this.containersTotal,
    required this.images,
  });

  final int containersRunning;
  final int containersTotal;
  final int images;

  Map<String, Object?> toJson() => <String, Object?>{
    'containersRunning': containersRunning,
    'containersTotal': containersTotal,
    'images': images,
  };
}

class SystemStatusData {
  const SystemStatusData({
    required this.status,
    this.appRoot,
    this.installRoot,
    this.resources,
  });

  /// Daemon status string, e.g. "running".
  final String status;
  final String? appRoot;
  final String? installRoot;
  final SystemResources? resources;

  bool get running => status == 'running';
}

/// Extracts non-empty entries from `docker info` JSON `ServerErrors`.
List<String> dockerServerErrorsFromMap(Map<Object?, Object?> decoded) {
  final raw = decoded['ServerErrors'];
  if (raw is! List) return const <String>[];
  return raw
      .whereType<String>()
      .map((entry) => entry.trim())
      .where((entry) => entry.isNotEmpty)
      .toList(growable: false);
}

/// Returns non-empty `ServerErrors` entries from `docker info` JSON output,
/// or an empty list when absent or when [stdout] is not a JSON object.
List<String> dockerInfoServerErrors(String stdout) {
  try {
    final decoded = jsonDecode(stdout);
    if (decoded is Map) return dockerServerErrorsFromMap(decoded);
  } on FormatException {
    // Non-JSON payloads are handled by callers' own parsers.
  }
  return const <String>[];
}

SystemStatusData parseSystemStatus(String stdout) {
  final Object? decoded;
  try {
    decoded = jsonDecode(stdout);
  } on FormatException catch (e) {
    throw FormatException('system status output is not JSON: ${e.message}');
  }
  if (decoded is! Map) {
    throw const FormatException('system status output is not a JSON object');
  }
  final errors = dockerServerErrorsFromMap(decoded);
  if (errors.isNotEmpty) {
    throw FormatException(
      'Docker daemon reported server errors: ${errors.join('; ')}',
    );
  }
  return SystemStatusData(
    status: 'running',
    appRoot: decoded['DockerRootDir'] as String?,
    resources: SystemResources(
      containersRunning: (decoded['ContainersRunning'] as num?)?.toInt() ?? 0,
      containersTotal: (decoded['Containers'] as num?)?.toInt() ?? 0,
      images: (decoded['Images'] as num?)?.toInt() ?? 0,
    ),
  );
}

GcmException mapBridgeFailure(
  String combinedOutput, {
  required String operation,
  bool timedOut = false,
  String? source,
}) {
  if (timedOut) {
    return GcmException(
      GcmErrorCode.timeout,
      '$operation 超时',
      hint: '运行时可能卡住；检查 Docker 端点和引擎状态后重试',
      source: source,
      cause: combinedOutput,
    );
  }
  final text = combinedOutput.toLowerCase();
  if (text.contains('cannot connect') ||
      text.contains('connection refused') ||
      text.contains('is the docker daemon running')) {
    return GcmException(
      GcmErrorCode.runtimeUnavailable,
      'Docker 端点不可达',
      hint: '检查 Docker context、DOCKER_HOST 和引擎状态',
      source: source,
      cause: combinedOutput,
    );
  }
  if (text.contains('permission denied') || text.contains('not privileged')) {
    return GcmException(
      GcmErrorCode.permissionDenied,
      '$operation 权限不足',
      source: source,
      cause: combinedOutput,
    );
  }
  return GcmException(
    GcmErrorCode.internal,
    '$operation 失败',
    hint: combinedOutput.trim().isEmpty ? null : combinedOutput.trim(),
    source: source,
    cause: combinedOutput.trim().isEmpty ? null : combinedOutput,
  );
}

/// Parses a Docker byte size value (integer bytes or CLI unit string such as
/// `0B`, `12.5kB`, `1.5GiB`, or `1.2GB (50%)`).
int? parseDockerByteSize(Object? raw) {
  if (raw is int) return raw >= 0 ? raw : null;
  if (raw is num) return raw >= 0 ? raw.round() : null;
  if (raw is String) return DockerContainerBridge.parseSize(raw);
  return null;
}

/// Decodes Docker CLI `--format json` output, accepting an empty string, a JSON
/// array, a single JSON object, or newline-delimited JSON objects (NDJSON).
List<Map<String, Object?>> decodeJsonLinesOrArray(
  String stdout, {
  required String command,
}) {
  final trimmed = stdout.trim();
  if (trimmed.isEmpty) return const <Map<String, Object?>>[];
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is List) {
      return decoded
          .map((entry) {
            if (entry is! Map) {
              throw FormatException(
                '$command output contains a non-object entry',
              );
            }
            return Map<String, Object?>.from(entry);
          })
          .toList(growable: false);
    }
    if (decoded is Map) {
      return <Map<String, Object?>>[Map<String, Object?>.from(decoded)];
    }
    throw FormatException('$command output has an unexpected JSON shape');
  } on FormatException {
    final rows = <Map<String, Object?>>[];
    for (final line in const LineSplitter().convert(trimmed)) {
      final candidate = line.trim();
      if (candidate.isEmpty) continue;
      final decoded = jsonDecode(candidate);
      if (decoded is! Map) {
        throw FormatException('$command output line is not a JSON object');
      }
      rows.add(Map<String, Object?>.from(decoded));
    }
    return List<Map<String, Object?>>.unmodifiable(rows);
  }
}

/// Validates Docker `--filter key=value` arguments.
List<String> validateDockerFilters(List<String> filters) {
  final normalized = <String>[];
  for (final raw in filters) {
    final value = raw.trim();
    final eq = value.indexOf('=');
    if (value.isEmpty ||
        value.startsWith('-') ||
        eq <= 0 ||
        value.contains('\x00') ||
        value.contains('\r') ||
        value.contains('\n')) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid Docker filter "$raw". Expected key=value without control characters.',
      );
    }
    normalized.add(value);
  }
  return List<String>.unmodifiable(normalized);
}

/// Validates Docker key=value maps such as labels, build args, or driver opts.
Map<String, String> validateDockerKeyValueMap(
  Map<String, String> entries, {
  required String kind,
}) {
  final normalized = <String, String>{};
  for (final entry in entries.entries) {
    final key = entry.key.trim();
    if (key.isEmpty ||
        key.contains('=') ||
        key.contains('\x00') ||
        key.contains('\r') ||
        key.contains('\n') ||
        entry.value.contains('\x00')) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid $kind entry "${entry.key}".',
      );
    }
    normalized[key] = entry.value;
  }
  return Map<String, String>.unmodifiable(normalized);
}

/// Parsed summary of `docker <domain> prune --force` stdout.
class DockerPruneSummary {
  const DockerPruneSummary({
    required this.deletedItems,
    required this.sections,
    this.reclaimedBytes,
    required this.rawOutput,
  });

  final List<String> deletedItems;

  /// Deleted lines grouped by normalized lowercase heading (for example
  /// `containers`, `images`, `volumes`, `networks`, `build cache objects`).
  final Map<String, List<String>> sections;
  final int? reclaimedBytes;
  final String rawOutput;
}

DockerPruneSummary parseDockerPruneOutput(String stdout) {
  final raw = stdout.trimRight();
  final trimmed = raw.trim();
  if (trimmed.startsWith('{')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final sections = <String, List<String>>{};
        final items = <String>[];
        void addList(String section, Object? value) {
          if (value is! List) return;
          final list = <String>[];
          for (final entry in value) {
            if (entry is String && entry.isNotEmpty) {
              list.add(entry);
            } else if (entry is Map) {
              final deleted = entry['Deleted'];
              final untagged = entry['Untagged'];
              if (untagged is String && untagged.isNotEmpty) {
                list.add('untagged: $untagged');
              }
              if (deleted is String && deleted.isNotEmpty) {
                list.add('deleted: $deleted');
              }
            }
          }
          if (list.isNotEmpty) {
            sections[section] = List<String>.unmodifiable(list);
            items.addAll(list);
          }
        }

        addList('containers', decoded['ContainersDeleted']);
        addList('images', decoded['ImagesDeleted']);
        addList('volumes', decoded['VolumesDeleted']);
        addList('networks', decoded['NetworksDeleted']);
        addList('build cache objects', decoded['CachesDeleted']);
        return DockerPruneSummary(
          deletedItems: List<String>.unmodifiable(items),
          sections: Map<String, List<String>>.unmodifiable(sections),
          reclaimedBytes: parseDockerByteSize(decoded['SpaceReclaimed']),
          rawOutput: raw,
        );
      }
    } on FormatException {
      // Fall through to plain-text parsing.
    }
  }

  final items = <String>[];
  final sections = <String, List<String>>{};
  String? currentSection;
  var inBuildxTable = false;
  int? reclaimedBytes;
  final headerPattern = RegExp(r'^Deleted\s+(.+):\s*$', caseSensitive: false);
  final buildxHeaderPattern = RegExp(
    r'^ID\s+RECLAIMABLE\s+SIZE\s+LAST\s+ACCESSED(?:\s+.*)?$',
    caseSensitive: false,
  );
  final totalPattern = RegExp(
    r'^Total(?:\s+reclaimed\s+space)?:\s*(.+)$',
    caseSensitive: false,
  );
  for (final line in const LineSplitter().convert(stdout)) {
    final value = line.trim();
    if (value.isEmpty) {
      currentSection = null;
      inBuildxTable = false;
      continue;
    }
    final header = headerPattern.firstMatch(value);
    if (header != null) {
      currentSection = header.group(1)!.trim().toLowerCase();
      inBuildxTable = false;
      sections.putIfAbsent(currentSection, () => <String>[]);
      continue;
    }
    if (buildxHeaderPattern.hasMatch(value)) {
      currentSection = 'build cache objects';
      inBuildxTable = true;
      sections.putIfAbsent(currentSection, () => <String>[]);
      continue;
    }
    final total = totalPattern.firstMatch(value);
    if (total != null) {
      reclaimedBytes = parseDockerByteSize(total.group(1)!.trim());
      currentSection = null;
      inBuildxTable = false;
      continue;
    }
    if (inBuildxTable && currentSection != null) {
      final id = value.split(RegExp(r'\s+')).first;
      if (id.isNotEmpty) {
        items.add(id);
        sections[currentSection]!.add(id);
      }
      continue;
    }
    if (currentSection != null) {
      items.add(value);
      sections[currentSection]!.add(value);
    }
  }
  return DockerPruneSummary(
    deletedItems: List<String>.unmodifiable(items),
    sections: Map<String, List<String>>.unmodifiable(
      sections.map((k, v) => MapEntry(k, List<String>.unmodifiable(v))),
    ),
    reclaimedBytes: reclaimedBytes,
    rawOutput: raw,
  );
}

/// One summary row returned by `docker system df --format json`.
class SystemDiskUsageEntry {
  const SystemDiskUsageEntry({
    required this.type,
    this.totalCount,
    this.active,
    this.sizeBytes,
    required this.sizeLabel,
    this.reclaimableBytes,
    required this.reclaimableLabel,
    this.sharedSizeBytes,
    this.uniqueSizeBytes,
  });

  final String type;
  final int? totalCount;
  final int? active;
  final int? sizeBytes;
  final String sizeLabel;
  final int? reclaimableBytes;
  final String reclaimableLabel;
  final int? sharedSizeBytes;
  final int? uniqueSizeBytes;

  Map<String, Object?> toJson() => <String, Object?>{
    'type': type,
    'totalCount': ?totalCount,
    'active': ?active,
    'sizeBytes': ?sizeBytes,
    'sizeLabel': sizeLabel,
    'reclaimableBytes': ?reclaimableBytes,
    'reclaimableLabel': reclaimableLabel,
    'sharedSizeBytes': ?sharedSizeBytes,
    'uniqueSizeBytes': ?uniqueSizeBytes,
  };
}

/// Parsed result of `docker system df [--verbose] --format json`.
class SystemDiskUsage {
  const SystemDiskUsage({
    required this.entries,
    required this.totalSizeBytes,
    required this.totalReclaimableBytes,
    this.verbose = false,
    this.raw,
  });

  final List<SystemDiskUsageEntry> entries;
  final int totalSizeBytes;
  final int totalReclaimableBytes;
  final bool verbose;
  final Map<String, Object?>? raw;

  SystemDiskUsageEntry? entryFor(String type) {
    final target = type.toLowerCase();
    for (final entry in entries) {
      if (entry.type.toLowerCase() == target) return entry;
    }
    return null;
  }

  SystemDiskUsageEntry? get images => entryFor('Images');
  SystemDiskUsageEntry? get containers => entryFor('Containers');
  SystemDiskUsageEntry? get volumes => entryFor('Local Volumes');
  SystemDiskUsageEntry? get buildCache => entryFor('Build Cache');

  Map<String, Object?> toJson() => <String, Object?>{
    'entries': entries.map((e) => e.toJson()).toList(growable: false),
    'totalSizeBytes': totalSizeBytes,
    'totalReclaimableBytes': totalReclaimableBytes,
    if (verbose) 'verbose': true,
    'raw': ?raw,
  };
}

int? _parseCount(Object? raw) {
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw.trim());
  return null;
}

SystemDiskUsage parseSystemDiskUsage(String stdout, {bool verbose = false}) {
  final trimmed = stdout.trim();
  if (trimmed.isEmpty) {
    return SystemDiskUsage(
      entries: const <SystemDiskUsageEntry>[],
      totalSizeBytes: 0,
      totalReclaimableBytes: 0,
      verbose: verbose,
    );
  }
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is Map && !decoded.containsKey('Type')) {
      return SystemDiskUsage(
        entries: const <SystemDiskUsageEntry>[],
        totalSizeBytes: 0,
        totalReclaimableBytes: 0,
        verbose: true,
        raw: Map<String, Object?>.from(decoded),
      );
    }
  } on FormatException {
    // Handle NDJSON summary rows below.
  }
  final rows = decodeJsonLinesOrArray(trimmed, command: 'system df');
  final entries = <SystemDiskUsageEntry>[];
  var totalSize = 0;
  var totalReclaimable = 0;
  for (final row in rows) {
    final type = row['Type'] as String?;
    if (type == null || type.isEmpty) {
      throw const FormatException('system df row is missing Type');
    }
    final sizeRaw = row['Size'];
    final reclaimableRaw = row['Reclaimable'];
    final sizeBytes = parseDockerByteSize(sizeRaw);
    final reclaimableBytes = parseDockerByteSize(reclaimableRaw);
    if (sizeBytes != null) totalSize += sizeBytes;
    if (reclaimableBytes != null) totalReclaimable += reclaimableBytes;
    entries.add(
      SystemDiskUsageEntry(
        type: type,
        totalCount: _parseCount(row['TotalCount']),
        active: _parseCount(row['Active']),
        sizeBytes: sizeBytes,
        sizeLabel: sizeRaw == null ? '0B' : '$sizeRaw',
        reclaimableBytes: reclaimableBytes,
        reclaimableLabel: reclaimableRaw == null ? '0B' : '$reclaimableRaw',
        sharedSizeBytes: parseDockerByteSize(row['SharedSize']),
        uniqueSizeBytes: parseDockerByteSize(row['UniqueSize']),
      ),
    );
  }
  return SystemDiskUsage(
    entries: List<SystemDiskUsageEntry>.unmodifiable(entries),
    totalSizeBytes: totalSize,
    totalReclaimableBytes: totalReclaimable,
    verbose: verbose,
  );
}

/// Engine metadata extracted from `docker info --format '{{json .}}'`.
class SystemEngineInfo {
  const SystemEngineInfo({
    this.id,
    this.name,
    this.serverVersion,
    this.operatingSystem,
    this.osType,
    this.architecture,
    this.kernelVersion,
    this.cpus,
    this.memoryTotalBytes,
    this.storageDriver,
    this.dockerRootDir,
    required this.containersTotal,
    required this.containersRunning,
    required this.containersPaused,
    required this.containersStopped,
    required this.images,
    required this.raw,
  });

  final String? id;
  final String? name;
  final String? serverVersion;
  final String? operatingSystem;
  final String? osType;
  final String? architecture;
  final String? kernelVersion;
  final int? cpus;
  final int? memoryTotalBytes;
  final String? storageDriver;
  final String? dockerRootDir;
  final int containersTotal;
  final int containersRunning;
  final int containersPaused;
  final int containersStopped;
  final int images;
  final Map<String, Object?> raw;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': ?id,
    'name': ?name,
    'serverVersion': ?serverVersion,
    'operatingSystem': ?operatingSystem,
    'osType': ?osType,
    'architecture': ?architecture,
    'kernelVersion': ?kernelVersion,
    'cpus': ?cpus,
    'memoryTotalBytes': ?memoryTotalBytes,
    'storageDriver': ?storageDriver,
    'dockerRootDir': ?dockerRootDir,
    'containersTotal': containersTotal,
    'containersRunning': containersRunning,
    'containersPaused': containersPaused,
    'containersStopped': containersStopped,
    'images': images,
  };
}

SystemEngineInfo parseSystemEngineInfo(String stdout) {
  final Object? decoded;
  try {
    decoded = jsonDecode(stdout);
  } on FormatException catch (e) {
    throw FormatException('system info output is not JSON: ${e.message}');
  }
  if (decoded is! Map) {
    throw const FormatException('system info output is not a JSON object');
  }
  final map = Map<String, Object?>.from(decoded);
  String? nonEmptyString(String key) {
    final value = map[key];
    return value is String && value.isNotEmpty ? value : null;
  }

  return SystemEngineInfo(
    id: nonEmptyString('ID'),
    name: nonEmptyString('Name'),
    serverVersion: nonEmptyString('ServerVersion'),
    operatingSystem: nonEmptyString('OperatingSystem'),
    osType: nonEmptyString('OSType'),
    architecture: nonEmptyString('Architecture'),
    kernelVersion: nonEmptyString('KernelVersion'),
    cpus: (map['NCPU'] as num?)?.toInt(),
    memoryTotalBytes: (map['MemTotal'] as num?)?.toInt(),
    storageDriver: nonEmptyString('Driver'),
    dockerRootDir: nonEmptyString('DockerRootDir'),
    containersTotal: (map['Containers'] as num?)?.toInt() ?? 0,
    containersRunning: (map['ContainersRunning'] as num?)?.toInt() ?? 0,
    containersPaused: (map['ContainersPaused'] as num?)?.toInt() ?? 0,
    containersStopped: (map['ContainersStopped'] as num?)?.toInt() ?? 0,
    images: (map['Images'] as num?)?.toInt() ?? 0,
    raw: Map<String, Object?>.unmodifiable(map),
  );
}

/// One context entry returned by `docker context ls --format json`.
class DockerContextInfo {
  const DockerContextInfo({
    required this.name,
    required this.current,
    required this.description,
    required this.dockerEndpoint,
    this.error,
    this.stackOrchestrator,
  });

  final String name;
  final bool current;
  final String description;
  final String dockerEndpoint;
  final String? error;
  final String? stackOrchestrator;

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'current': current,
    'description': description,
    'dockerEndpoint': dockerEndpoint,
    'error': ?error,
    'stackOrchestrator': ?stackOrchestrator,
  };
}

List<DockerContextInfo> parseDockerContexts(String stdout) {
  final rows = decodeJsonLinesOrArray(stdout, command: 'context ls');
  final contexts = <DockerContextInfo>[];
  for (final row in rows) {
    final name = row['Name'] as String?;
    if (name == null || name.isEmpty) {
      throw const FormatException('context ls row is missing Name');
    }
    final error = row['Error'] as String?;
    final orchestrator = row['StackOrchestrator'] as String?;
    contexts.add(
      DockerContextInfo(
        name: name,
        current: row['Current'] == true,
        description: row['Description'] as String? ?? '',
        dockerEndpoint: row['DockerEndpoint'] as String? ?? '',
        error: error == null || error.isEmpty ? null : error,
        stackOrchestrator: orchestrator == null || orchestrator.isEmpty
            ? null
            : orchestrator,
      ),
    );
  }
  return List<DockerContextInfo>.unmodifiable(contexts);
}

/// Parses `docker compose version --format json` (or plain-text fallback).
String? parseComposeVersion(String stdout) {
  final trimmed = stdout.trim();
  if (trimmed.isEmpty) return null;
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is Map) {
      final version = decoded['version'] ?? decoded['Version'];
      if (version is String && version.trim().isNotEmpty) {
        return version.trim();
      }
    }
  } on FormatException {
    // Accept plain-text version lines such as "Docker Compose version v2.32.0".
  }
  final firstLine = const LineSplitter().convert(trimmed).first.trim();
  final match = RegExp(
    r'version\s+(\S+)$',
    caseSensitive: false,
  ).firstMatch(firstLine);
  return match?.group(1) ?? (firstLine.isEmpty ? null : firstLine);
}
