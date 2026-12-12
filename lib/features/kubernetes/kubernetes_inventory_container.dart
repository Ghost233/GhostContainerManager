import '../../services/container_models.dart';
import '../../services/kubernetes_service.dart';

typedef KubernetesInventoryContainer = ({
  KubernetesContainer? native,
  ContainerSnapshotInfo? runtime,
  bool historical,
});

extension KubernetesInventoryContainerDetails on KubernetesInventoryContainer {
  bool get sandbox => isKubernetesSandbox(runtime);
  String get name =>
      native?.name ??
      runtime?.labels['io.kubernetes.container.name'] ??
      runtime!.id;
  String? get id => native?.id ?? runtime?.dockerId ?? runtime?.id;
  Object get key => id ?? (name, native?.initializing, historical);
  String get kind => sandbox
      ? '沙箱'
      : native?.initializing == true
      ? '初始化容器'
      : '容器';
  bool get abnormal => native?.abnormal == true || runtime?.failure != null;
  String get status => [
    if (historical) '历史实例',
    native?.state ?? runtime!.state.name,
    ?native?.reason,
    if (native?.exitCode case final code?) '退出码 $code',
    ?runtime?.failure,
  ].join(' · ');
}

bool isKubernetesSandbox(ContainerSnapshotInfo? runtime) =>
    runtime?.labels['io.kubernetes.docker.type'] == 'podsandbox' ||
    runtime?.labels['io.kubernetes.container.name'] == 'POD';

bool matchesKubernetesPod(
  ContainerSnapshotInfo instance,
  KubernetesNamespace namespace,
  KubernetesResource pod,
) {
  final labels = instance.labels;
  final podName = labels['io.kubernetes.pod.name'];
  return labels['io.kubernetes.pod.uid'] == pod.uid &&
      labels['io.kubernetes.pod.namespace'] == namespace.name &&
      (podName == null || podName == pod.name);
}

List<KubernetesInventoryContainer> podInventoryContainers(
  KubernetesResource pod,
  List<ContainerSnapshotInfo> instances,
) {
  final byId = {
    for (final instance in instances)
      instance.dockerId ?? instance.id: instance,
  };
  final result = <KubernetesInventoryContainer>[];
  for (final container in pod.containers) {
    final id = container.id;
    final runtime = id != null && id.startsWith('docker://')
        ? byId.remove(id.substring('docker://'.length))
        : null;
    result.add((
      native: container,
      runtime: runtime,
      historical: container.historical,
    ));
  }
  for (final instance in byId.values) {
    final entry = (native: null, runtime: instance, historical: false);
    result.add((
      native: null,
      runtime: instance,
      historical:
          !entry.sandbox &&
          pod.containers.any(
            (native) =>
                !native.historical &&
                native.name == entry.name &&
                (native.id?.startsWith('docker://') ?? false),
          ),
    ));
  }
  return result;
}
