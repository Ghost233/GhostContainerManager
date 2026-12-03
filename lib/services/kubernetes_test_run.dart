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
  };

  KubernetesTestRun recordSubmission({
    String? uid,
    bool rejected = false,
    bool finished = false,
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
        );
      }
    }
    throw const FormatException('Invalid Kubernetes test run identity');
  }
}
