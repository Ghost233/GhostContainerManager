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

  Map<String, Object?> toJson() => {
    'planId': planId,
    'path': path,
    'id': id,
    'reference': reference,
    'source': source.name,
    'time': time.toUtc().toIso8601String(),
    'status': outcome.status.name,
    'reason': outcome.reason,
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
            _validId(id) &&
            _taskNamePattern.hasMatch(reference)) {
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
      );
    }
    throw const FormatException('Invalid retained cleanup record');
  }
}
