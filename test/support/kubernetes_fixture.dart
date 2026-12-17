import 'package:ghost_container_manager/services/kubernetes_service.dart';

class KubernetesFixture implements KubernetesReadSession {
  KubernetesFixture({this.onGet});
  final void Function(String)? onGet;
  var closes = 0;
  @override
  final target = KubernetesTarget(
    context: 'fixture-local',
    server: Uri.parse('https://127.0.0.1:16443'),
    id: 'cluster-uid',
  );

  KubernetesService get service => KubernetesService(
    open: () async => this,
    lookupOwnership: (targetId, namespaceUid) async {
      if (targetId != 'cluster-uid') return null;
      return switch (namespaceUid) {
        'workspace-uid' => const KubernetesOwnership.workspace(
          '/工程/很长的工作区名称/项目 α 及测试工程',
        ),
        'shared-uid' => const KubernetesOwnership.public(),
        _ => null,
      };
    },
  );

  @override
  Future<Map<String, dynamic>> get(String path) async {
    onGet?.call(path);
    final uri = Uri.parse(path);
    final parts = uri.pathSegments;
    if (parts.length == 4 &&
        parts[0] == 'api' &&
        parts[1] == 'v1' &&
        parts[2] == 'namespaces' &&
        parts[3] != 'workspace') {
      return _namespace(parts[3]);
    }
    final namespaceIndex = parts.indexOf('namespaces');
    if (namespaceIndex >= 0 &&
        parts.length == namespaceIndex + 3 &&
        parts[namespaceIndex + 1] != 'workspace') {
      return _list([]);
    }
    return switch (uri.path) {
      '/api/v1/namespaces'
          when uri.queryParameters['continue'] == 'next+page' =>
        _list([_namespace('external'), _namespace('workspace')]),
      '/api/v1/namespaces' => _list([
        _namespace('shared'),
        _namespace('kube-system'),
      ], 'next+page'),
      '/api/v1/namespaces/workspace' => _namespace('workspace'),
      '/api/v1/namespaces/workspace/services' => _list([]),
      '/api/v1/namespaces/workspace/configmaps' => _list([]),
      '/api/v1/namespaces/workspace/secrets' => _list([]),
      '/api/v1/namespaces/workspace/persistentvolumeclaims' => _list([]),
      '/apis/networking.k8s.io/v1/namespaces/workspace/ingresses' => _list([]),
      '/apis/apps/v1/namespaces/workspace/statefulsets' => _list([]),
      '/apis/apps/v1/namespaces/workspace/daemonsets' => _list([]),
      '/apis/batch/v1/namespaces/workspace/cronjobs' => _list([]),
      '/apis/autoscaling/v2/namespaces/workspace/horizontalpodautoscalers' =>
        _list([]),
      '/apis/apps/v1/namespaces/workspace/deployments' => _list([
        _resource('web'),
      ]),
      '/apis/apps/v1/namespaces/workspace/replicasets' => _list([
        _resource('web-rs', owner: _owner('apps/v1', 'Deployment', 'web')),
      ]),
      '/apis/batch/v1/namespaces/workspace/jobs' => _list([_resource('tests')]),
      '/api/v1/namespaces/workspace/pods' => _list([
        _resource(
          'web-pod',
          owner: _owner('apps/v1', 'ReplicaSet', 'web-rs'),
          phase: 'Running',
        ),
        _resource(
          'test-pod',
          owner: _owner('batch/v1', 'Job', 'tests'),
          phase: 'Succeeded',
        ),
        _resource(
          'replacement-orphan',
          owner: _owner('batch/v1', 'Job', 'tests', uid: 'replaced-job-uid'),
          phase: 'Failed',
        ),
        _resource(
          'older-replica-pod',
          owner: _owner('apps/v1', 'ReplicaSet', 'web-rs'),
          phase: 'Failed',
        ),
      ]),
      _ => throw StateError('Unexpected read $path'),
    };
  }

  @override
  void close() => closes++;
}

Map<String, dynamic> _namespace(String name) => {
  'metadata': {'name': name, 'uid': '$name-uid'},
  'status': {'phase': 'Active'},
};

Map<String, dynamic> _list(List<Map<String, dynamic>> items, [String? token]) =>
    {
      'metadata': {'continue': ?token},
      'items': items,
    };

Map<String, dynamic> _resource(
  String name, {
  Map<String, dynamic>? owner,
  String? phase,
}) => {
  'metadata': {
    'name': name,
    'uid': '$name-uid',
    'namespace': 'workspace',
    if (owner != null) 'ownerReferences': [owner],
  },
  if (phase != null)
    'status': {
      'phase': phase,
      'conditions': [
        {'type': 'Ready', 'status': phase == 'Running' ? 'True' : 'False'},
      ],
    },
};

Map<String, dynamic> _owner(
  String apiVersion,
  String kind,
  String name, {
  String? uid,
}) => {
  'apiVersion': apiVersion,
  'kind': kind,
  'name': name,
  'uid': uid ?? '$name-uid',
  'controller': true,
};
