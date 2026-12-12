import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';

class JointTestCluster implements KubernetesWriteSession {
  String targetId = 'verified-cluster';
  var writes = 0;
  final namespaces = <String, Map<String, dynamic>>{};
  final services = <String, Map<String, dynamic>>{};
  final endpoints = <String, Map<String, dynamic>>{};

  @override
  KubernetesTarget get target => KubernetesTarget(
    context: 'fixture',
    server: Uri.parse('https://localhost'),
    id: targetId,
  );

  @override
  String get defaultNamespace => 'default';

  @override
  void close() {}

  void namespace(String name, String uid) {
    namespaces[name] = {
      'metadata': {'name': name, 'uid': uid},
      'status': {'phase': 'Active'},
    };
  }

  void service(String namespace, String uid) {
    services[namespace] = {
      'metadata': {
        'name': 'api',
        'namespace': namespace,
        'uid': uid,
        'resourceVersion': '1',
      },
      'spec': {'type': 'ClusterIP'},
    };
  }

  Map<String, dynamic> slice(
    String namespace,
    String serviceUid, {
    bool ready = true,
  }) => {
    'metadata': {
      'namespace': namespace,
      'name': 'api-slice',
      'labels': {'kubernetes.io/service-name': 'api'},
      'ownerReferences': [
        {
          'apiVersion': 'v1',
          'kind': 'Service',
          'name': 'api',
          'uid': serviceUid,
          'controller': true,
        },
      ],
    },
    'endpoints': [
      {
        'addresses': ['10.0.0.2'],
        'conditions': {'ready': ready},
      },
    ],
  };

  @override
  Future<Map<String, dynamic>> get(String path) async {
    final uri = Uri.parse(path);
    final parts = uri.pathSegments;
    if (uri.path == '/api/v1/namespaces') {
      return {
        'metadata': <String, dynamic>{},
        'items': namespaces.values.toList(),
      };
    }
    if (parts.contains('endpointslices')) {
      expect(
        uri.queryParameters['labelSelector'],
        'kubernetes.io/service-name=api',
      );
      return {
        'metadata': <String, dynamic>{},
        'items': [?endpoints[parts[4]]],
      };
    }
    final found = parts.length == 4 ? namespaces[parts[3]] : services[parts[3]];
    return found ?? (throw const GcmException(GcmErrorCode.notFound, 'absent'));
  }

  @override
  Future<Map<String, dynamic>> post(
    String path,
    Map<String, dynamic> body,
  ) async {
    writes++;
    final name = body['metadata']['name'] as String;
    if (path != '/api/v1/namespaces') {
      final ns = body['metadata']['namespace'] as String;
      service(ns, '$ns-service');
      return services[ns]!;
    }
    namespace(name, '$name-uid');
    return namespaces[name]!;
  }

  @override
  Future<Map<String, dynamic>> apply(
    String path,
    Map<String, dynamic> body,
  ) async {
    writes++;
    final ns = body['metadata']['namespace'] as String;
    service(ns, '$ns-service');
    return services[ns]!;
  }
}
