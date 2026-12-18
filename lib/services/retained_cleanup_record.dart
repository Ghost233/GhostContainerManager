part of 'directory_registry.dart';

enum RetainedCleanupSource { manual, mcp, desktop, preauthorized }

enum RetainedCleanupStatus {
  submitted,
  pending,
  deleted,
  alreadyAbsent,
  skipped,
  failed;

  bool get needsReadback => this == submitted || this == pending;
}

typedef RetainedCleanupOutcome = ({
  RetainedCleanupStatus status,
  String reason,
});

class RetainedCleanupRecord {
  const RetainedCleanupRecord({
    required this.planId,
    required this.path,
    required this.id,
    required this.reference,
    required this.source,
    required this.time,
    required this.outcome,
    this.directoryIdentity,
    this.engineId,
    this.workspaceKind,
    this.kubernetesTarget,
    this.workspaceVolumes,
    this.volumeTarget,
  });

  final String planId;
  final String path;
  final String id;
  final String reference;
  final RetainedCleanupSource source;
  final DateTime time;
  final RetainedCleanupOutcome outcome;
  final String? directoryIdentity;
  final String? engineId;
  final String? workspaceKind;
  final Map<String, Object?>? kubernetesTarget;
  final List<Map<String, Object?>>? workspaceVolumes;
  final Map<String, Object?>? volumeTarget;

  bool get isKubernetes =>
      kubernetesTarget != null || volumeTarget?['engine'] == 'kubernetes';

  Map<String, Object?> toJson() => {
    'planId': planId,
    'path': path,
    'id': id,
    'reference': reference,
    'source': source.name,
    'time': time.toUtc().toIso8601String(),
    'status': outcome.status.name,
    'reason': outcome.reason,
    'workspaceKind': ?workspaceKind,
    'kubernetes': ?kubernetesTarget,
  };

  static RetainedCleanupRecord fromJson(Object? raw) {
    if (raw
        case {
          'planId': final String planId,
          'path': final String path,
          'id': final String id,
          'reference': final String reference,
          'source': final String source,
          'time': final String time,
          'status': final String status,
          'reason': final String reason,
        }
        when path.startsWith('/') &&
            _validCleanupResource(id, reference, raw)) {
      final parsedSource = RetainedCleanupSource.values.asNameMap()[source];
      final parsedStatus = RetainedCleanupStatus.values.asNameMap()[status];
      final directoryIdentity = raw['directoryIdentity'];
      final engineId = raw['engineId'];
      final workspaceKind = raw['workspaceKind'];
      final kubernetes = raw['kubernetes'];
      final workspaceVolumes = raw['workspaceVolumes'];
      final volumeTarget = raw['volumeTarget'];
      if (parsedSource == null ||
          parsedStatus == null ||
          (directoryIdentity != null && directoryIdentity is! String) ||
          (engineId != null && engineId is! String) ||
          (workspaceKind != null && workspaceKind is! String) ||
          (kubernetes != null && !_isStringKeyedMap(kubernetes)) ||
          (workspaceVolumes != null &&
              (workspaceVolumes is! List ||
                  workspaceVolumes.any((row) => !_isStringKeyedMap(row)))) ||
          (volumeTarget != null && !_isStringKeyedMap(volumeTarget))) {
        throw const FormatException('Invalid retained cleanup record');
      }
      return RetainedCleanupRecord(
        planId: planId,
        path: path,
        id: id,
        reference: reference,
        source: parsedSource,
        time: DateTime.parse(time),
        outcome: (status: parsedStatus, reason: reason),
        directoryIdentity: directoryIdentity as String?,
        engineId: engineId as String?,
        workspaceKind: workspaceKind as String?,
        kubernetesTarget: kubernetes == null
            ? null
            : Map<String, Object?>.from(kubernetes as Map),
        workspaceVolumes: (workspaceVolumes as List?)
            ?.map((row) => Map<String, Object?>.from(row as Map))
            .toList(),
        volumeTarget: volumeTarget == null
            ? null
            : Map<String, Object?>.from(volumeTarget as Map),
      );
    }
    throw const FormatException('Invalid retained cleanup record');
  }

  static bool _isStringKeyedMap(Object? value) =>
      value is Map && value.keys.every((key) => key is String);

  static bool _validCleanupResource(String id, String reference, Map raw) =>
      switch (raw['workspaceKind']) {
        null => _validId(id) && _taskNamePattern.hasMatch(reference),
        'container' || 'network' =>
          _validId(id) &&
              RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]*$').hasMatch(reference),
        'image' =>
          RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(id) && reference.isNotEmpty,
        'volume' => switch (raw['volumeTarget']) {
          {
            'id': final String targetId,
            'reference': final String name,
            'engine': 'docker' || 'kubernetes',
            'identity': final String identity,
          } =>
            id.isNotEmpty &&
                targetId == id &&
                name == reference &&
                reference.isNotEmpty &&
                identity.isNotEmpty,
          _ => false,
        },
        'kubernetes' => switch (raw['kubernetes']) {
          {
            'identity': final String uid,
            'reference': final String name,
            'kind': final String kind,
            'targetId': final String target,
            'namespace': final String namespace,
            'namespaceUid': final String namespaceUid,
            'children': List<Object?> _,
          } =>
            kind.isNotEmpty &&
                uid.isNotEmpty &&
                id == 'kubernetes:$uid' &&
                name.isNotEmpty &&
                name == reference &&
                target.isNotEmpty &&
                namespace.isNotEmpty &&
                namespaceUid.isNotEmpty,
          _ => false,
        },
        _ => false,
      };
}
