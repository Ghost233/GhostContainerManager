part of 'project_cleanup.dart';

const _networkProject = 'com.docker.compose.project';
const _networkRole = 'com.docker.compose.network';

Future<Map<String, Map<String, dynamic>>> _workspaceNetworkInventory(
  Future<BridgeCommandResult> Function(List<String>) run,
) async {
  final list = await run(['network', 'ls', '--quiet', '--no-trunc']);
  if (!list.ok || list.outputMayBeIncomplete) {
    throw const FormatException('network list incomplete');
  }
  final ids = list.stdout
      .split(RegExp(r'\s+'))
      .where((id) => id.isNotEmpty)
      .toList();
  if (ids.any((id) => !_isWorkspaceId(id)) ||
      ids.toSet().length != ids.length) {
    throw const FormatException('network IDs incomplete');
  }
  if (ids.isEmpty) return {};
  final result = await run(['network', 'inspect', ...ids]);
  if (!result.ok || result.outputMayBeIncomplete) {
    throw const FormatException('network inspect incomplete');
  }
  final decoded = jsonDecode(result.stdout);
  if (decoded is! List || decoded.length != ids.length) {
    throw const FormatException('network inspect shape');
  }
  final rows = <String, Map<String, dynamic>>{};
  for (final item in decoded) {
    if (item is! Map ||
        item['Id'] is! String ||
        !ids.contains(item['Id']) ||
        rows.containsKey(item['Id'])) {
      throw const FormatException('network identity mismatch');
    }
    rows[item['Id'] as String] = Map<String, dynamic>.from(item);
  }
  return rows;
}

Set<String> _networkContainerIds(
  Map<String, dynamic> network,
  List<ContainerSnapshotInfo> containers,
) {
  final attachments = network['Containers'];
  if (attachments is! Map ||
      attachments.keys.any((id) => id is! String || !_isWorkspaceId(id))) {
    throw const FormatException('network attachments incomplete');
  }
  final found = <String>{};
  final runningIds = <String>{};
  final networkName = network['Name'];
  for (final container in containers) {
    final raw = container.rawConfiguration['docker'];
    final settings = raw is Map ? raw['NetworkSettings'] : null;
    final networks = settings is Map ? settings['Networks'] : null;
    if (!_isWorkspaceId(container.dockerId) || networks is! Map) {
      throw const FormatException('container network inventory incomplete');
    }
    final dockerId = container.dockerId!;
    final isRunning = container.state == ContainerState.running;
    if (isRunning) runningIds.add(dockerId);
    for (final entry in networks.entries) {
      final value = entry.value;
      if (value is! Map || value['NetworkID'] is! String) {
        throw const FormatException('container network identity incomplete');
      }
      final networkId = value['NetworkID'] as String;
      if (networkId.isEmpty) {
        if (isRunning || attachments.containsKey(dockerId)) {
          throw const FormatException('container network identity incomplete');
        }
        if (networkName is String && entry.key == networkName) {
          found.add(dockerId);
        }
        continue;
      }
      if (!_isWorkspaceId(networkId)) {
        throw const FormatException('container network identity incomplete');
      }
      if (networkId == network['Id']) found.add(dockerId);
    }
  }
  if (!found.containsAll(attachments.keys) ||
      runningIds.any(
        (id) => found.contains(id) && !attachments.containsKey(id),
      )) {
    throw const FormatException('network attachment mismatch');
  }
  return found;
}

bool _dedicatedWorkspaceNetwork(Map<String, dynamic> row) {
  final labels = row['Labels'];
  return _isWorkspaceId(row['Id'] as String?) &&
      row['Name'] is String &&
      (row['Name'] as String).isNotEmpty &&
      !['bridge', 'host', 'none'].contains(row['Name']) &&
      row['Scope'] == 'local' &&
      labels is Map &&
      labels[_networkProject] is String &&
      (labels[_networkProject] as String).isNotEmpty &&
      labels[_networkRole] is String &&
      (labels[_networkRole] as String).isNotEmpty;
}

Future<void> _appendWorkspaceNetworkCandidates({
  required Future<BridgeCommandResult> Function(List<String>) run,
  required DirectoryRegistry registry,
  required String path,
  required List<ContainerSnapshotInfo> containers,
  required Map<String, _Resource> candidates,
  required List<Map<String, Object?>> retained,
  required bool Function(String id, Object? project) isPausedDependency,
  required ReadWorkspaceNetworkReferences? readReferences,
  Map<String, Map<String, dynamic>>? observedInventory,
}) async {
  final registered = (await registry.query(path))
      .where((r) => r.startsWith('compose-network:'))
      .map((r) => r.substring(16))
      .toSet();
  if (registered.isEmpty) return;
  final inventory = observedInventory ?? await _workspaceNetworkInventory(run);
  final owned = await registry.currentContainerIds(path);
  for (final id in registered) {
    final network = inventory[id];
    if (network == null) continue;
    final labels = network['Labels'];
    final project = labels is Map ? labels[_networkProject] : null;
    final reasons = <String>[];
    if (isPausedDependency(id, project)) reasons.add('pausedThisRun');
    if (!_dedicatedWorkspaceNetwork(network)) {
      reasons.add('ownershipUnverified');
    }
    Set<String> attached = {};
    try {
      attached = _networkContainerIds(network, containers);
      if (attached.any(
        (id) =>
            !owned.contains(id) ||
            !containers.any(
              (c) => c.dockerId == id && c.labels[_networkProject] == project,
            ),
      )) {
        reasons.add('sharedNetwork');
      }
      if (attached.any((id) => !candidates.containsKey(id))) {
        reasons.add('dependentProtected');
      }
    } on FormatException {
      reasons.add('attachmentsUnverified');
    }
    final dependencies = attached.toList()..sort();
    List<String>? staticReferences;
    final name = network['Name'];
    if (reasons.isEmpty && project is String && name is String) {
      staticReferences = await readReferences?.call(path, project, name);
      if (staticReferences == null) {
        reasons.add('composeNetworkInventoryIncomplete');
      } else if (staticReferences.isNotEmpty) {
        reasons.add('composeNetworkReference');
      }
    }
    final row = <String, Object?>{
      'id': id,
      'identity': id,
      'kind': 'network',
      'reference': network['Name'] is String ? network['Name'] : id,
      'path': path,
      'composeProject': project,
      'dependsOn': dependencies,
      'references': [...dependencies, ...?staticReferences],
      'dataEffect': '移除专属网络；不删除卷或宿主数据。',
      'action': reasons.isEmpty ? 'removeNetwork' : 'retain',
      'reason': reasons.firstOrNull ?? 'eligible',
      'reasons': reasons.isEmpty ? ['eligible'] : reasons,
    };
    if (reasons.isEmpty) {
      candidates[id] = _Resource(row);
    } else {
      retained.add(row);
    }
  }
}

Future<RetainedCleanupOutcome> _removeWorkspaceNetwork({
  required Future<BridgeCommandResult> Function(List<String>) run,
  required _Resource row,
  required List<ContainerSnapshotInfo> containers,
  required Future<void> Function() beforeDelete,
}) async {
  var submitted = false;
  try {
    final inventory = await _workspaceNetworkInventory(run);
    final network = inventory[row.id];
    if (network == null) {
      if (inventory.values.any((n) => n['Name'] == row.reference)) {
        return (
          status: RetainedCleanupStatus.skipped,
          reason: 'identityChanged',
        );
      }
      return (status: RetainedCleanupStatus.alreadyAbsent, reason: 'missing');
    }
    final labels = network['Labels'];
    if (!_dedicatedWorkspaceNetwork(network) ||
        network['Name'] != row.reference ||
        labels is! Map ||
        labels[_networkProject] != row.data['composeProject']) {
      return (status: RetainedCleanupStatus.skipped, reason: 'identityChanged');
    }
    if (_networkContainerIds(network, containers).isNotEmpty) {
      return (
        status: RetainedCleanupStatus.skipped,
        reason: 'attachedContainer',
      );
    }
    await beforeDelete();
    submitted = true;
    final result = await run(['network', 'rm', row.id]);
    if (!result.ok || result.outputMayBeIncomplete) {
      return (
        status: RetainedCleanupStatus.pending,
        reason: 'submissionUnverified',
      );
    }
    try {
      final after = await _workspaceNetworkInventory(run);
      if (after.containsKey(row.id)) {
        return (status: RetainedCleanupStatus.pending, reason: 'stillPresent');
      }
      if (after.values.any((n) => n['Name'] == row.reference)) {
        return (
          status: RetainedCleanupStatus.pending,
          reason: 'identityChanged',
        );
      }
      return (status: RetainedCleanupStatus.deleted, reason: 'absenceVerified');
    } on Object {
      return (
        status: RetainedCleanupStatus.pending,
        reason: 'readbackUnavailable',
      );
    }
  } on Object {
    return (
      status: submitted
          ? RetainedCleanupStatus.pending
          : RetainedCleanupStatus.skipped,
      reason: 'readbackUnavailable',
    );
  }
}
