import 'dart:io';

import 'package:yaml/yaml.dart';

import 'errors.dart';
import 'kubernetes_service.dart';

/// Native project manifests for supported namespaced Kubernetes resources.
class KubernetesProjectConfig {
  KubernetesProjectConfig._(this.documents);

  final List<({KubernetesKind kind, String name, Map<String, dynamic> body})>
  documents;

  static final _objectName = RegExp(
    r'^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*$',
  );

  static Future<KubernetesProjectConfig> load(
    String directory,
    List<String> files, {
    bool testJob = false,
  }) async {
    if (files.isEmpty) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        '请指定至少一个 Kubernetes 项目配置文件。',
      );
    }
    final manifests =
        <({KubernetesKind kind, String name, Map<String, dynamic> body})>[];
    final prefix = directory.endsWith('/') ? directory : '$directory/';
    for (final path in files) {
      try {
        if (!path.startsWith('/') || path.contains('\x00')) {
          throw const FormatException();
        }
        final canonicalFile = await File(path).resolveSymbolicLinks();
        if (!canonicalFile.startsWith(prefix) ||
            await FileSystemEntity.type(canonicalFile) !=
                FileSystemEntityType.file) {
          throw const FormatException();
        }
        final content = await File(canonicalFile).readAsString();
        for (final document in loadYamlDocuments(content)) {
          if (document.contents.value == null) continue;
          final body = _jsonValue(document.contents.value);
          if (body is! Map<String, dynamic>) throw const FormatException();
          final kind = switch (body) {
            {'apiVersion': 'batch/v1', 'kind': 'Job'} when testJob =>
              KubernetesKind.job,
            _ when testJob => throw const GcmException(
              GcmErrorCode.invalidArgument,
              '测试配置仅接受一个原生 batch/v1 Job。',
            ),
            {'apiVersion': 'apps/v1', 'kind': 'Deployment'} =>
              KubernetesKind.deployment,
            {'apiVersion': 'v1', 'kind': 'Service'} => KubernetesKind.service,
            {'apiVersion': 'v1', 'kind': 'ConfigMap'} =>
              KubernetesKind.configMap,
            {'apiVersion': 'v1', 'kind': 'Secret'} => KubernetesKind.secret,
            {'apiVersion': 'v1', 'kind': 'PersistentVolumeClaim'} =>
              KubernetesKind.persistentVolumeClaim,
            {'apiVersion': 'networking.k8s.io/v1', 'kind': 'Ingress'} =>
              KubernetesKind.ingress,
            {'apiVersion': 'apps/v1', 'kind': 'StatefulSet'} =>
              KubernetesKind.statefulSet,
            {'apiVersion': 'apps/v1', 'kind': 'DaemonSet'} =>
              KubernetesKind.daemonSet,
            {'apiVersion': 'batch/v1', 'kind': 'CronJob'} =>
              KubernetesKind.cronJob,
            {
              'apiVersion': 'autoscaling/v2',
              'kind': 'HorizontalPodAutoscaler',
            } =>
              KubernetesKind.horizontalPodAutoscaler,
            _ => throw const GcmException(
              GcmErrorCode.invalidArgument,
              '服务配置仅接受受支持的原生命名空间工作负载与配置资源（Deployment/Service/ConfigMap/Secret/PVC/Ingress/StatefulSet/DaemonSet/CronJob/HPA），拒绝集群级资源。',
            ),
          };
          final metadata = body['metadata'];
          final name = metadata is Map<String, dynamic>
              ? metadata['name']
              : null;
          final requiresSpec =
              kind != KubernetesKind.configMap && kind != KubernetesKind.secret;
          if (name is! String ||
              name.length > 253 ||
              !_objectName.hasMatch(name) ||
              (requiresSpec &&
                  (!body.containsKey('spec') ||
                      body['spec'] is! Map<String, dynamic>)) ||
              body.containsKey('status') ||
              metadata.keys.any(
                const {
                  'generateName',
                  'uid',
                  'resourceVersion',
                  'generation',
                  'ownerReferences',
                  'managedFields',
                  'deletionTimestamp',
                  'finalizers',
                }.contains,
              )) {
            throw const FormatException();
          }
          manifests.add((kind: kind, name: name, body: body));
        }
      } on FormatException {
        throw _invalidFile(testJob);
      } on FileSystemException {
        throw _invalidFile(testJob);
      }
    }
    if (testJob) {
      if (manifests.length != 1) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          '测试配置须包含一个原生 batch/v1 Job。',
        );
      }
      _checkJob(manifests.single.body);
      return KubernetesProjectConfig._(manifests);
    }
    if (manifests.isEmpty ||
        manifests.map((item) => (item.kind, item.name)).toSet().length !=
            manifests.length) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Kubernetes 服务配置须包含至少一个对象，且同类型对象名称不可重复。',
      );
    }
    return KubernetesProjectConfig._(manifests);
  }

  static GcmException _invalidFile(bool testJob) => GcmException(
    GcmErrorCode.invalidArgument,
    '无法读取 Kubernetes ${testJob ? '测试' : '服务'}配置。请检查文件位于管理目录内，且内容为有效清单。',
  );

  static void _checkJob(Map<String, dynamic> body) {
    final spec = body['spec'] as Map<String, dynamic>;
    final completions = spec['completions'] ?? 1;
    if (spec['ttlSecondsAfterFinished'] != null) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'ttlSecondsAfterFinished 会自动删除 Job 和测试 Pod，与测试结果留存冲突。',
      );
    }
    if (spec['selector'] != null ||
        spec['manualSelector'] == true ||
        (spec['managedBy'] != null &&
            spec['managedBy'] != 'kubernetes.io/job-controller') ||
        spec['suspend'] == true ||
        (spec['parallelism'] ?? 1) != 1 ||
        (spec['completionMode'] ?? 'NonIndexed') != 'NonIndexed' ||
        completions is! int ||
        completions < 1) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        '测试 Job 须由 Kubernetes 管理并立即启动，只支持 parallelism 为 1、正整数 completions 和 NonIndexed 模式。',
      );
    }
    final template = spec['template'];
    if (template is! Map<String, dynamic> ||
        template['spec'] is! Map<String, dynamic>) {
      throw _invalidFile(true);
    }
  }

  String namespaceFor(String fallback) {
    final names = {
      for (final document in documents)
        (document.body['metadata'] as Map<String, dynamic>)['namespace'] ??
            fallback,
    };
    if (names.length != 1 || names.single is! String) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        '一次服务启动只能写入一个 Kubernetes 命名空间。',
      );
    }
    return names.single as String;
  }
}

Object? _jsonValue(Object? value) {
  return switch (value) {
    Map() => <String, dynamic>{
      for (final entry in value.entries)
        (entry.key is String
            ? entry.key as String
            : throw const FormatException()): _jsonValue(
          entry.value,
        ),
    },
    List() => value.map(_jsonValue).toList(),
    double() when !value.isFinite => throw const FormatException(),
    String() || bool() || num() || null => value,
    _ => throw const FormatException(),
  };
}
