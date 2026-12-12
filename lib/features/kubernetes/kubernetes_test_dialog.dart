import 'package:flutter/material.dart';

import '../../services/errors.dart';
import '../../services/kubernetes_service.dart';
import '../../ui/text.dart';

class KubernetesTestDialog extends StatefulWidget {
  const KubernetesTestDialog({
    super.key,
    required this.service,
    required this.target,
    required this.observedNamespaceUids,
    this.workspace,
    this.initialRunId,
    this.recordsOnly = false,
  });

  final KubernetesService service;
  final KubernetesTarget target;
  final Map<String, String> observedNamespaceUids;
  final String? workspace;
  final String? initialRunId;
  final bool recordsOnly;

  @override
  State<KubernetesTestDialog> createState() => _KubernetesTestDialogState();
}

class _KubernetesTestDialogState extends State<KubernetesTestDialog> {
  late final _directory = TextEditingController(text: widget.workspace);
  final _file = TextEditingController();
  late final _runId = TextEditingController(text: widget.initialRunId);
  final _container = TextEditingController();
  KubernetesTestStatus? _status;
  String? _error;
  ({KubernetesResource pod, String text})? _logs;
  bool _busy = false;
  bool _keep = false;
  String? _statusDirectory;

  @override
  void initState() {
    super.initState();
    if (widget.initialRunId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _query();
      });
    }
  }

  @override
  void dispose() {
    _directory.dispose();
    _file.dispose();
    _runId.dispose();
    _container.dispose();
    super.dispose();
  }

  Future<void> _execute(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is GcmException
              ? [error.message, ?error.hint].join('\n')
              : '无法处理 Kubernetes 测试请求。';
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _query({bool start = false}) => _execute(() async {
    final directory = _directory.text.trim();
    final file = _file.text.trim();
    if (!directory.startsWith('/') || (start && !file.startsWith('/'))) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        start ? '请输入管理目录和 Job 配置文件的绝对路径。' : '请输入管理目录的绝对路径。',
      );
    }
    final id = _runId.text.trim();
    final status = start
        ? await widget.service.startWorkspaceTest(
            directory: directory,
            file: file,
            keep: _keep,
            expectedTargetId: widget.target.id,
            observedNamespaceUids: widget.observedNamespaceUids,
          )
        : await widget.service.workspaceTestStatus(
            directory,
            runId: id.isEmpty ? null : id,
          );
    if (!mounted) return;
    setState(() {
      if (_status?.run.id != status.run.id) _logs = null;
      _runId.text = status.run.id;
      _statusDirectory = directory;
      _status = status;
    });
  });

  Future<void> _cancel(KubernetesTestStatus current) => _execute(() async {
    final status = await widget.service.cancelWorkspaceTest(
      directory: current.run.workspace,
      runId: current.run.id,
    );
    if (mounted) {
      setState(() {
        _status = status;
        if (status.state == KubernetesTestState.cancelled) _logs = null;
      });
    }
  });

  Future<void> _readLogs(KubernetesTestStatus status, KubernetesResource pod) =>
      _execute(() async {
        setState(() => _logs = null);
        final container = _container.text.trim();
        final logs = await widget.service.workspaceTestLogs(
          status.run.workspace,
          runId: status.run.id,
          podUid: pod.uid,
          container: container.isEmpty ? null : container,
        );
        if (mounted) setState(() => _logs = (pod: logs.pod, text: logs.logs));
      });

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final canCancel =
        !widget.recordsOnly &&
        status != null &&
        !status.run.finished &&
        !status.run.rejected &&
        status.run.targetId == widget.target.id &&
        _runId.text.trim() == status.run.id &&
        _directory.text.trim() == _statusDirectory;
    final logs = _logs;
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        constraints: const BoxConstraints(maxWidth: 480),
        insetPadding: const EdgeInsets.all(24),
        scrollable: true,
        title: Text(widget.recordsOnly ? '测试记录' : '工作区测试'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _field(_directory, '管理目录', autofocus: true, updateActions: true),
            const SizedBox(height: 12),
            if (!widget.recordsOnly) ...[
              _field(_file, 'Job 配置文件'),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('保留本轮测试结果'),
                value: _keep,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _keep = value!),
              ),
              const SizedBox(height: 12),
            ],
            _field(_runId, '轮次 ID', hint: '留空查看最近一轮', updateActions: true),
            if (_busy) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
            if (_error case final error?) ...[
              const SizedBox(height: 12),
              Semantics(
                liveRegion: true,
                child: SelectableText(
                  error,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
            ],
            if (status != null) ...[
              const SizedBox(height: 24),
              Semantics(
                liveRegion: true,
                child: Text(
                  _stateLabel(status.state),
                  style: theme.textTheme.titleSmall,
                ),
              ),
              SelectableText(
                '${status.run.namespace}/${status.run.jobName}',
                style: monoTextStyle(context),
              ),
              if (status.reason case final reason?) SelectableText(reason),
              if (status.run.keep)
                const Text('保留停止后仍存在的 Job 和已结束的 Pod，可查看其可用日志。'),
              if (canCancel) const Text('取消会挂起 Job，由 Kubernetes 终止活动 Pod。'),
              if (canCancel)
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton(
                    onPressed: _busy ? null : () => _cancel(status),
                    child: const Text('取消本轮'),
                  ),
                ),
              if (status.run.cleanup case final state?)
                Text(_cleanupLabel(state)),
              for (final item in status.cleanup)
                SelectableText(
                  '${item.jobName} · ${_cleanupLabel(item.state)}',
                ),
              for (final item in status.retryPodCleanup.entries)
                SelectableText('${item.key} · ${_cleanupLabel(item.value)}'),
              if (status.hasCleanupFeedback) const Text('节点容器和磁盘状态未核实。'),
              if (status.pods.isNotEmpty) ...[
                const SizedBox(height: 12),
                _field(_container, '日志容器', hint: '单容器 Pod 可留空'),
                for (final pod in status.pods)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SelectableText(pod.name, style: monoTextStyle(context)),
                        Text(
                          [
                            if (pod.uid == status.finalPod?.uid) '最终 Pod',
                            pod.phase ?? '状态未知',
                            ?pod.reason,
                          ].join(' · '),
                        ),
                        TextButton(
                          onPressed: _busy
                              ? null
                              : () => _readLogs(status, pod),
                          child: const Text('查看日志'),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
            if (logs != null) ...[
              const SizedBox(height: 12),
              Text('原生日志', style: theme.textTheme.titleSmall),
              SelectableText(logs.pod.name, style: monoTextStyle(context)),
              SelectableText(
                logs.text.isEmpty ? '当前日志为空。' : logs.text,
                style: monoTextStyle(context),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
          OutlinedButton(
            onPressed: _busy ? null : () => _query(),
            child: const Text('查看状态'),
          ),
          if (!widget.recordsOnly)
            FilledButton(
              onPressed: _busy ? null : () => _query(start: true),
              child: const Text('运行'),
            ),
        ],
      ),
    );
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    String? hint,
    bool autofocus = false,
    bool updateActions = false,
  }) => TextField(
    controller: controller,
    readOnly: _busy,
    autofocus: autofocus,
    onChanged: updateActions ? (_) => setState(() {}) : null,
    style: monoTextStyle(context),
    decoration: InputDecoration(labelText: label, hintText: hint),
  );

  String _stateLabel(KubernetesTestState state) => switch (state) {
    KubernetesTestState.submissionUnknown => '提交待确认',
    KubernetesTestState.submitted => '已提交',
    KubernetesTestState.running => '运行中',
    KubernetesTestState.succeeded => '测试成功',
    KubernetesTestState.failed => '测试失败',
    KubernetesTestState.startupFailed => '测试启动失败',
    KubernetesTestState.cancellationUnconfirmed => '停止尚未确认',
    KubernetesTestState.cancelled => '已取消',
    KubernetesTestState.rejected => '提交被拒绝',
    KubernetesTestState.unavailable => '状态暂无法确认',
  };

  String _cleanupLabel(KubernetesTestCleanup state) => switch (state) {
    KubernetesTestCleanup.accepted => '回收请求已受理',
    KubernetesTestCleanup.deleting => '删除中',
    KubernetesTestCleanup.gone => '原对象已不存在',
    KubernetesTestCleanup.protected => '结果继续保留',
    KubernetesTestCleanup.unavailable => '暂无法核实回收状态',
  };
}
