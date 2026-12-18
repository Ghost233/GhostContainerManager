enum KubernetesTestCleanup {
  accepted,
  deleting,
  gone,
  protected,
  unavailable;

  bool get needsReadback => this == accepted || this == deleting;
}

enum KubernetesTestCancellation { requested, confirmed }

/// The identity reserved before submitting a native Kubernetes Job.
class KubernetesTestRun {
  const KubernetesTestRun({
    required this.id,
    required this.workspace,
    required this.targetId,
    required this.namespace,
    required this.namespaceUid,
    required this.jobName,
    this.jobUid,
    this.rejected = false,
    this.finished = false,
    this.keep = false,
    this.executed = false,
    this.startupFailure,
    this.podUids,
    this.cleanup,
    this.cancellation,
    this.finalPodUid,
    this.retryPodCleanup = const {},
  });

  static const label = 'io.ghostcontainermanager.test-run';

  final String id;
  final String workspace;
  final String targetId;
  final String namespace;
  final String namespaceUid;
  final String jobName;
  final String? jobUid;
  final bool rejected;
  final bool finished;
  final bool keep;
  final bool executed;
  final String? startupFailure;
  final Map<String, String>? podUids;
  final KubernetesTestCleanup? cleanup;
  final KubernetesTestCancellation? cancellation;
  final String? finalPodUid;
  final Map<String, KubernetesTestCleanup> retryPodCleanup;

  bool get isActive => !finished && !rejected;

  Map<String, Object?> toWire() => {
    'id': id,
    'workspace': workspace,
    'targetId': targetId,
    'namespace': namespace,
    'namespaceUid': namespaceUid,
    'jobName': jobName,
    'jobUid': ?jobUid,
    'rejected': rejected,
    'finished': finished,
    'keep': keep,
    'executed': executed,
    'cleanupState': ?cleanup?.name,
    'cancellation': ?cancellation?.name,
  };

  Map<String, Object?> toJson() => {
    ...toWire(),
    'startupFailure': ?startupFailure,
    'podUids': ?podUids,
    'finalPodUid': ?finalPodUid,
    if (retryPodCleanup.isNotEmpty)
      'retryPodCleanup': retryPodCleanup.map(
        (name, state) => MapEntry(name, state.name),
      ),
  };

  KubernetesTestRun recordSubmission({
    String? uid,
    bool rejected = false,
    bool finished = false,
    bool executed = false,
    String? startupFailure,
    Map<String, String>? podUids,
    KubernetesTestCleanup? cleanup,
    KubernetesTestCancellation? cancellation,
    String? finalPodUid,
    Map<String, KubernetesTestCleanup> retryPodCleanup = const {},
  }) => KubernetesTestRun(
    id: id,
    workspace: workspace,
    targetId: targetId,
    namespace: namespace,
    namespaceUid: namespaceUid,
    jobName: jobName,
    jobUid: uid,
    rejected: rejected,
    finished: finished,
    keep: keep,
    executed: this.executed || executed,
    startupFailure: this.startupFailure ?? startupFailure,
    podUids: this.podUids ?? podUids,
    cleanup: cleanup ?? this.cleanup,
    cancellation: cancellation ?? this.cancellation,
    finalPodUid: this.finalPodUid ?? finalPodUid,
    retryPodCleanup: {...this.retryPodCleanup, ...retryPodCleanup},
  );

  factory KubernetesTestRun.fromJson(String id, Object? raw) {
    if (raw
        case {
          'id': String storedId,
          'workspace': String workspace,
          'targetId': String targetId,
          'namespace': String namespace,
          'namespaceUid': String namespaceUid,
          'jobName': String jobName,
          'rejected': bool rejected,
          'finished': bool finished,
        }
        when storedId == id &&
            RegExp(r'^[a-f0-9]{32}$').hasMatch(id) &&
            jobName == 'gcm-test-$id' &&
            workspace.startsWith('/') &&
            targetId.isNotEmpty &&
            RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$')
                .hasMatch(namespace) &&
            namespaceUid.isNotEmpty) {
      final uid = raw['jobUid'];
      final keep = raw['keep'] ?? false;
      final executed = raw['executed'] ?? false;
      final startupFailure = raw['startupFailure'];
      final cleanup = raw['cleanupState'];
      final cancellation = switch (raw['cancellation']) {
        null => null,
        'requested' => KubernetesTestCancellation.requested,
        'confirmed' when finished => KubernetesTestCancellation.confirmed,
        _ => throw const FormatException(
          'Invalid Kubernetes test cancellation',
        ),
      };
      if (cancellation != null && (uid == null || rejected)) {
        throw const FormatException('Invalid Kubernetes cancellation identity');
      }
      final podUids = raw['podUids'];
      final finalPodUid = raw['finalPodUid'];
      final retryPodCleanup =
          raw['retryPodCleanup'] ?? const <String, dynamic>{};
      if (podUids != null &&
          (podUids is! Map<String, dynamic> ||
              podUids.values.any(
                (value) => value is! String || value.isEmpty,
              ))) {
        throw const FormatException('Invalid Kubernetes test Pod identities');
      }
      if (keep is! bool || executed is! bool || (executed && !finished)) {
        throw const FormatException('Invalid Kubernetes test retention');
      }
      final identities = (podUids as Map<String, dynamic>?)
          ?.cast<String, String>();
      if (startupFailure != null &&
          (startupFailure is! String ||
              startupFailure.isEmpty ||
              uid == null ||
              !finished ||
              executed ||
              identities == null ||
              identities.isEmpty)) {
        throw const FormatException('Invalid Kubernetes test startup failure');
      }
      if ((finalPodUid != null &&
              (finalPodUid is! String ||
                  identities?.containsValue(finalPodUid) != true)) ||
          retryPodCleanup is! Map<String, dynamic> ||
          retryPodCleanup.keys.any(
            (name) =>
                identities?[name] == null || identities?[name] == finalPodUid,
          )) {
        throw const FormatException(
          'Invalid Kubernetes test retry Pod tracking',
        );
      }
      if (uid == null || (uid is String && uid.isNotEmpty && !rejected)) {
        return KubernetesTestRun(
          id: id,
          workspace: workspace,
          targetId: targetId,
          namespace: namespace,
          namespaceUid: namespaceUid,
          jobName: jobName,
          jobUid: uid as String?,
          rejected: rejected,
          finished: finished,
          keep: keep,
          executed: executed,
          startupFailure: startupFailure as String?,
          podUids: identities,
          cleanup: cleanup == null ? null : _cleanupState(cleanup),
          cancellation: cancellation,
          finalPodUid: finalPodUid as String?,
          retryPodCleanup: retryPodCleanup.map(
            (name, state) => MapEntry(name, _cleanupState(state)),
          ),
        );
      }
    }
    throw const FormatException('Invalid Kubernetes test run identity');
  }

  static KubernetesTestCleanup _cleanupState(Object? value) =>
      KubernetesTestCleanup.values
          .where((state) => state.name == value)
          .firstOrNull ??
      (throw const FormatException('Invalid Kubernetes test cleanup state'));
}
