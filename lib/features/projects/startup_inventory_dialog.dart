import 'package:flutter/material.dart';

import '../../services/project_service.dart';

Future<void> showStartupInventory(
  BuildContext context,
  ProjectService projects,
) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: const Text('启动盘点'),
    content: SizedBox(
      width: 620,
      child: FutureBuilder<void>(
        future: projects.startupInventoryCompletion,
        builder: (context, _) {
          final (:status, :records) = projects.startupInventory;
          final groups = <String?, List<Map<String, Object?>>>{};
          for (final row in records) {
            groups.putIfAbsent(row['path'] as String?, () => []).add(row);
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(switch (status) {
                'running' => '正在核对已登记的目录和在途操作。',
                'partial' => '盘点完成，部分对象无法核实。',
                'complete' when records.isEmpty => '没有已登记的目录或在途操作。',
                'complete' => '盘点完成。',
                _ => '尚未运行启动盘点。',
              }),
              if (groups.isNotEmpty)
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final entry in groups.entries) ...[
                        const SizedBox(height: 12),
                        SelectableText(
                          entry.key ?? '全局',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        for (final row in entry.value)
                          SelectableText(_describe(row)),
                      ],
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  ),
);

String _describe(Map<String, Object?> row) {
  final kind = switch (row['kind']) {
    'directory' => '目录',
    'containerCreation' => '容器创建',
    'containerDeletion' => '容器回收',
    'networkDeletion' => '网络回收',
    'imageDeletion' => '镜像回收',
    'imageHistory' => '历史镜像',
    'kubernetesTest' => 'Kubernetes 测试',
    'kubernetesTestPod' => 'Kubernetes 测试 Pod',
    _ => '登记',
  };
  final reference = row['reference'];
  final identity =
      row['identity'] ?? row['containerId'] ?? row['imageId'] ?? row['id'];
  final state = row['progress'] ?? row['result'] ?? row['status'];
  return [
    kind,
    ?reference,
    if (identity != null && identity != reference) identity,
    _statusText(state),
    if (row['reason'] case final String reason) _statusText(reason),
  ].join(' · ');
}

String _statusText(Object? value) => switch (value) {
  'available' => '目录有效',
  'missing' => '目录已不存在',
  'identityChanged' => '身份已变化',
  'identityUnverified' || 'directoryOwnershipUnverified' => '身份未核实',
  'unavailable' || 'readbackUnavailable' => '无法核实',
  'capabilityUnavailable' => '未连接到对应服务',
  'pending' || 'accepted' => '待核实',
  'absent' || 'alreadyAbsent' || 'absenceVerified' => '已核实不存在',
  'present' || 'stillPresent' => '原对象仍存在',
  'deleting' => '删除中',
  'submissionUnverified' => '受理状态未核实',
  'deleted' => '已删除',
  'tagRemoved' => '标签已移除',
  'retained' => '已保留',
  'verifiedReplacement' => '已核实替代关系',
  'replacementUnverified' => '缺少可核实的换版接管和排空证据',
  'imageHistoryDisabled' => '目录未启用 A 级历史回收',
  'auditUnavailable' => '无法更新回收记录',
  'engineIdentityUnverified' => '无法核实原 Docker 引擎身份',
  'engineChanged' => '当前 Docker 引擎与提交时不同',
  _ => value?.toString() ?? '待核实',
};
