/// 工作区、管理目录与资源回收的统一中文文案与语义映射。
library;

import '../../services/directory_registry.dart';
import '../../services/project_cleanup.dart';
import '../../ui/text.dart';

/// 清理预览分组标题（保持固定展示顺序）。
const Map<String, String> cleanupGroupLabels = {
  'candidates': '清理候选',
  'retained': '保留',
  'confirmationRequired': '需要明确确认',
  'unavailable': '无法检查',
  'unassociated': '未关联',
};

/// 清理模式标题。
String cleanupModeLabel(CleanupPreviewMode mode) => switch (mode) {
  CleanupPreviewMode.history => '历史清理',
  CleanupPreviewMode.workspace => '工作区清理',
  CleanupPreviewMode.deep => '深度清理',
};

/// 清理模式平实说明。
String cleanupModeDescription(CleanupPreviewMode mode) => switch (mode) {
  CleanupPreviewMode.history => '检查历史镜像与已退出留存容器，保留运行中资源与持久数据。',
  CleanupPreviewMode.workspace => '检查可释放的容器、网络与镜像，或暂停/恢复工作负载。',
  CleanupPreviewMode.deep => '检查持久化数据卷与 PVC；删除须逐卷核对并单独确认。',
};

/// 工作区电源操作名称。
String workspacePowerLabel(WorkspacePowerAction action) => switch (action) {
  WorkspacePowerAction.pause => '暂停',
  WorkspacePowerAction.resume => '恢复',
};

/// 目录登记状态短标签（统一口径，避免跨页漂移）。
String directoryStatusLabel(Object? status) => switch (status) {
  'available' => '目录已核实',
  'missing' => '目录已不存在',
  'identityChanged' => '目录身份已变化',
  'unavailable' => '无法检查目录',
  _ => '目录身份待核实',
};

/// 目录登记状态提示横幅文案。
String? directoryStatusBanner(Object? status) => switch (status) {
  'missing' => '目录已不存在，以下仍显示已登记资源。',
  'identityChanged' => '目录身份已变化，以下仍显示原有登记。',
  'identityUnverified' => '无法核实当前目录与历史登记是否为同一目录。相关资源保留。',
  _ => null,
};

/// 目录状态映射到 `GcmColors.stateColorOf` 的语义键。
String directoryStatusSeverity(Object? status) => switch (status) {
  'available' => 'ready',
  'missing' || 'unavailable' => 'failed',
  _ => 'warning',
};

/// 拟议清理操作名称。
String? cleanupActionLabel(Object? action) => switch (action) {
  'delete' => '删除',
  'stopAndRemoveContainer' => '停止并移除容器',
  'removeStoppedContainer' => '移除已退出容器',
  'removeNetwork' => '移除网络',
  'deleteImage' => '删除镜像',
  'removeVolume' => '删除 Docker 数据卷',
  'deletePersistentVolumeClaim' => '删除 PVC',
  'stopContainer' => '停止此容器',
  'startContainer' => '启动此容器',
  'scaleDeploymentToZero' => '将 Deployment 缩至零副本',
  'restoreDeploymentReplicas' => '将 Deployment 恢复到原副本数',
  'suspendCronJob' => '暂停 CronJob 调度',
  'resumeCronJob' => '恢复 CronJob 调度',
  'drainAndDeleteKubernetesObject' => '排空并删除 Kubernetes 对象',
  _ => null,
};

/// 资源类型中文显示。
String cleanupKindLabel(Object? kind) => switch (kind) {
  null => '盘点状态',
  'container' => '容器',
  'image' => '镜像',
  'network' => '网络',
  'volume' => '数据卷',
  'PersistentVolumeClaim' => 'PVC',
  'PersistentVolume' => 'PV',
  'Deployment' => 'Deployment',
  'ReplicaSet' => 'ReplicaSet',
  'StatefulSet' => 'StatefulSet',
  'DaemonSet' => 'DaemonSet',
  'Pod' => 'Pod',
  'Service' => 'Service',
  'Namespace' => '命名空间',
  'directory' => '目录',
  _ => kind.toString(),
};

/// 回收记录来源中文标签。
String reclamationSourceLabel(Object? source) => switch (source) {
  'automaticHistory' => '自动回收',
  'desktop' || 'ui' => '桌面',
  'mcp' => 'MCP',
  'preauthorized' => '预授权回收',
  'manual' || 'approvedCleanup' => '人工批准',
  'projectReclaim' => '项目回收',
  'publishDeleteLocal' || 'publishRollback' => '镜像归档',
  _ => '来源未知',
};

/// 回收记录结果中文标签（统一兼容 `status` 与 `result` 字段）。
String reclamationResultLabel(Map<String, Object?> row) =>
    switch (row['status'] ?? row['result']) {
      'deleted' when row['reason'] == 'eligible' => '删除请求已成功',
      'deleted' => '已删除',
      'alreadyAbsent' => '原生对象已不存在',
      'tagRemoved' => '仅移除标签',
      'skipped' => '已跳过',
      'retained' || 'denied' || 'protected' => '已保留',
      'drifted' => '条件已变化',
      'failed' => '失败',
      'submitted' || 'pending' => '待核对',
      _ => '结果未知',
    };

/// 回收结果映射到 `GcmColors.stateColorOf` 的语义键。
String reclamationResultSeverity(Map<String, Object?> row) =>
    switch (row['status'] ?? row['result']) {
      'deleted' || 'alreadyAbsent' || 'tagRemoved' => 'ready',
      'submitted' || 'pending' || 'deleting' || 'drifted' => 'warning',
      'failed' => 'failed',
      _ => 'stopped',
    };

/// 镜像历史记录结果详细文案（用于清理预览内回看）。
String imageHistoryResultDetail(Object? result) => switch (result) {
  'deleted' => '镜像 ID 已不存在',
  'tagRemoved' => '已移除标签，镜像仍存在',
  'pending' => '删除后待核对',
  'retained' => '已保留',
  _ => '回收失败',
};

/// B 级工作区对象分类标签。
String workspaceKindLabel(Object? kind) => switch (kind) {
  'network' => 'B 级网络释放',
  'image' => 'B 级镜像释放',
  'kubernetes' => 'B 级 Kubernetes 对象释放',
  'volume' => 'C 级数据卷清理',
  _ => 'B 级容器释放',
};

/// 卷执行状态标签。
String volumeStatusLabel(Object? status) => switch (status) {
  'deleted' => '已删除',
  'alreadyAbsent' => '已不存在',
  'submitted' || 'accepted' => '已受理',
  'pending' || 'deleting' => '等待删除完成',
  'denied' || 'protected' || 'skipped' => '已保留',
  'drifted' => '条件已变化',
  'failed' => '失败',
  _ => '状态未知',
};

/// 卷与数据影响字段的人类可读文本。
String volumeDetailText(Object? value) => switch (value) {
  null || 'unknown' => '未知',
  'unverified' => '未经核实',
  'persistentVolumeRetainPolicy' => '删除 PVC，保留 PV 及其数据。',
  'identityChanged' || 'changed' => '原生身份已变化',
  'retained' => '已保留',
  'providerDataUnverified' => '无法独立核实存储后端数据',
  'unavailable' => '无法检查',
  'present' => '仍存在',
  'absent' => '已不存在',
  'deleting' => '仍在删除',
  List<Object?> values => values.isEmpty ? '无' : values.join('、'),
  Map<String, Object?> fields => [
    for (final entry in fields.entries)
      '${switch (entry.key) {
        'reference' => '名称',
        'identity' => '身份',
        'observation' || 'status' => '状态',
        'uid' => 'UID',
        'namespace' => '命名空间',
        'phase' => '阶段',
        'reason' => '原因',
        'reclaimPolicy' => '回收策略',
        'finalizers' => 'Finalizer',
        _ => entry.key,
      }} ${volumeDetailText(entry.value)}',
  ].join(' · '),
  _ => value.toString(),
};

/// 批量/计划错误码说明。
String batchErrorLabel(String code) => switch (code) {
  'CONFLICT' => '计划已失效或目录已变化，请重新预览。',
  'PERMISSION_DENIED' => '目录历史回收当前不可用。',
  'INVALID_ARGUMENT' || 'NOT_FOUND' => '无法核实已登记目录。',
  _ => '无法核对此目录，请查看回收记录。',
};

/// 格式化 ISO 时间字符串或 [DateTime] 为本地时间。
String? formatLocalTimestamp(Object? raw) {
  final parsed = switch (raw) {
    final DateTime dt => dt.toLocal(),
    final String text => DateTime.tryParse(text)?.toLocal(),
    _ => null,
  };
  return parsed == null ? null : formatDateTime(parsed);
}

/// 解析时间戳用于倒序归并排序。
DateTime parseRecordTimestamp(Object? raw) => switch (raw) {
  final DateTime dt => dt.toUtc(),
  final String text =>
    DateTime.tryParse(text)?.toUtc() ?? DateTime.fromMillisecondsSinceEpoch(0),
  _ => DateTime.fromMillisecondsSinceEpoch(0),
};

/// 严格判定是否为可跨目录批量处理的 A 级已退出留存容器候选。
bool isALevelRetainedCandidate(Map<String, Object?> item) =>
    item['action'] == 'removeStoppedContainer';

/// 严格判定是否为单目录 B 级工作区释放候选（禁止跨目录批量）。
bool isBLevelWorkspaceCandidate(Map<String, Object?> item) => const {
  'stopAndRemoveContainer',
  'removeStoppedContainer',
  'removeNetwork',
  'deleteImage',
  'drainAndDeleteKubernetesObject',
}.contains(item['action']);

/// 从批量计划分组中提取候选列表。
List<Map<String, Object?>> batchGroupCandidates(Map<String, Object?> group) =>
    (group['candidates'] as List? ?? const [])
        .whereType<Map<String, Object?>>()
        .toList();

/// 从清理报告中提取指定分组行。
List<Map<String, Object?>> cleanupReportRows(
  Map<String, Object?>? report,
  String key,
) => (report?[key] as List? ?? const [])
    .whereType<Map<String, Object?>>()
    .toList();

/// 将 [RetainedCleanupRecord] 与镜像历史记录按时间倒序归并为统一视图行。
List<Map<String, Object?>> mergeReclamationRecords(
  List<RetainedCleanupRecord> records,
  List<Map<String, Object?>> imageRecords,
) {
  final merged = <Map<String, Object?>>[
    for (final record in records) record.toJson()..remove('kubernetes'),
    for (final image in imageRecords)
      <String, Object?>{
        ...image,
        'source': image['source'] ?? 'automaticHistory',
      },
  ];
  merged.sort(
    (a, b) =>
        parseRecordTimestamp(b['time'])
            .compareTo(parseRecordTimestamp(a['time'])),
  );
  return merged;
}

/// 保护/清理原因中文标签（保留原始 code 供审计核对）。
String cleanupReasonLabel(Object reason) {
  final label = switch (reason) {
    'verifiedReplacement' => '已核对替代版本与引用',
    'dependency' => '仍有依赖引用',
    'persistentData' => '持久数据受保护',
    'identityChanged' => '原生身份已变化',
    'inventoryIncomplete' => '资源盘点不完整',
    'builtin' => 'Docker 内置网络',
    'keep' => '资源已显式保留',
    'containerReference' || 'attachedContainer' => '仍有容器引用',
    'pausedThisRun' => '本次运行已暂停，保留恢复所需资源',
    'longTermRetention' => '管理目录已设置长期保留',
    'deletePending' => '删除操作尚待核实',
    'operationPending' => '仍有操作待处理',
    'attachmentsUnverified' => '网络关联尚未核实',
    'identityUnverified' || 'ownershipUnverified' => '资源身份或归属尚未核实',
    'replacementUnverified' => '尚未核实替代版本',
    'composeImageReference' ||
    'composeNetworkReference' ||
    'composeVolumeReference' => '仍有 Compose 配置引用',
    'kubernetesTemplateImage' => 'Kubernetes 工作负载模板引用',
    'kubernetesNeverImage' => 'Kubernetes 使用禁止拉取策略的镜像',
    'kubernetesPodImageId' => 'Kubernetes 实例正在引用镜像',
    'kubernetesRollbackImage' => 'Kubernetes 回滚版本引用',
    _ => null,
  };
  return label == null ? reason.toString() : '$label（$reason）';
}
