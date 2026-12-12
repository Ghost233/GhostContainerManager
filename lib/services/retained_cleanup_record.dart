part of 'directory_registry.dart';

enum RetainedCleanupSource { manual, mcp, desktop }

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
      return RetainedCleanupRecord(
        planId: planId,
        path: path,
        id: id,
        reference: reference,
        source: RetainedCleanupSource.values.byName(source),
        time: DateTime.parse(time),
        outcome: (
          status: RetainedCleanupStatus.values.byName(status),
          reason: reason,
        ),
        directoryIdentity: (raw as Map)['directoryIdentity'] as String?,
        engineId: raw['engineId'] as String?,
        workspaceKind: raw['workspaceKind'] as String?,
      );
    }
    throw const FormatException('Invalid retained cleanup record');
  }

  static bool _validCleanupResource(String id, String reference, Map raw) =>
      switch (raw['workspaceKind']) {
        null => _validId(id) && _taskNamePattern.hasMatch(reference),
        'container' || 'network' =>
          _validId(id) &&
              RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]*$').hasMatch(reference),
        'image' =>
          RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(id) && reference.isNotEmpty,
        _ => false,
      };
}
