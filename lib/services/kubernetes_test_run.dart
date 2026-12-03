enum KubernetesTestCleanup { accepted, deleting, gone, protected, unavailable }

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
    this.podUids,
    this.cleanup,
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
  final Map<String, String>? podUids;
  final KubernetesTestCleanup? cleanup;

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
  };

  Map<String, Object?> toJson() => {...toWire(), 'podUids': ?podUids};

  KubernetesTestRun recordSubmission({
    String? uid,
    bool rejected = false,
    bool finished = false,
    bool executed = false,
    Map<String, String>? podUids,
    KubernetesTestCleanup? cleanup,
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
    podUids: this.podUids ?? podUids,
    cleanup: cleanup ?? this.cleanup,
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
      final cleanup = raw['cleanupState'];
      final podUids = raw['podUids'];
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
          podUids: (podUids as Map<String, dynamic>?)?.cast<String, String>(),
          cleanup: cleanup == null
              ? null
              : KubernetesTestCleanup.values
                        .where((state) => state.name == cleanup)
                        .firstOrNull ??
                    (throw const FormatException(
                      'Invalid Kubernetes test cleanup state',
                    )),
        );
      }
    }
    throw const FormatException('Invalid Kubernetes test run identity');
  }
}
