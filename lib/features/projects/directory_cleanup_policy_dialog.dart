/// 管理目录清理策略弹窗：统一为显式「保存策略 / 取消」草稿模型，带清晰未保存指示。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/directory_registry.dart';
import '../../services/project_service.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/text.dart';

enum _WorkspacePolicy { inherited, enabled, disabled }

class DirectoryCleanupPolicyDialog extends StatefulWidget {
  const DirectoryCleanupPolicyDialog({
    super.key,
    required this.path,
    required this.service,
    this.onChanged,
  });

  final String path;
  final ProjectService service;
  final VoidCallback? onChanged;

  @override
  State<DirectoryCleanupPolicyDialog> createState() =>
      _DirectoryCleanupPolicyDialogState();
}

class _DirectoryCleanupPolicyDialogState
    extends State<DirectoryCleanupPolicyDialog> {
  DirectoryCleanupPolicy? _policy;
  bool _globalImageHistory = false;
  bool _directoryImageHistory = false;
  bool? _workspace;
  bool _tree = false;
  bool _retain = false;
  bool _busy = true;
  bool _savedNotice = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load(initial: true));
  }

  void _applyPolicy(DirectoryCleanupPolicy policy) {
    _policy = policy;
    _globalImageHistory = policy.imageHistoryGlobalEnabled;
    _directoryImageHistory = policy.imageHistoryDirectoryEnabled;
    _workspace = policy.workspacePreauthorization;
    _tree = policy.treePreauthorization;
    _retain = policy.longTermRetention;
  }

  bool get _dirty {
    final policy = _policy;
    if (policy == null) return false;
    return policy.imageHistoryGlobalEnabled != _globalImageHistory ||
        (policy.imageHistorySupported &&
            policy.imageHistoryDirectoryEnabled != _directoryImageHistory) ||
        policy.workspacePreauthorization != _workspace ||
        policy.treePreauthorization != _tree ||
        policy.longTermRetention != _retain;
  }

  Future<void> _load({bool initial = false}) async {
    if (!initial) {
      setState(() {
        _busy = true;
        _error = null;
      });
    }
    try {
      final policy = await widget.service.readDirectoryCleanupPolicy(
        widget.path,
      );
      if (!mounted) return;
      setState(() {
        _applyPolicy(policy);
        _busy = false;
        _savedNotice = false;
      });
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _error = error;
          _busy = false;
        });
      }
    }
  }

  Future<void> _save(DirectoryCleanupPolicy initial) async {
    setState(() {
      _busy = true;
      _error = null;
      _savedNotice = false;
    });
    final globalChanged =
        initial.imageHistoryGlobalEnabled != _globalImageHistory;
    final directoryChanged =
        initial.imageHistorySupported &&
        initial.imageHistoryDirectoryEnabled != _directoryImageHistory;
    final workspaceChanged =
        initial.workspacePreauthorization != _workspace ||
        initial.treePreauthorization != _tree ||
        initial.longTermRetention != _retain;
    var anyPersisted = false;
    try {
      var current = initial;
      if (globalChanged) {
        await widget.service.setImageHistoryGlobalEnabled(_globalImageHistory);
        anyPersisted = true;
      }
      if (directoryChanged) {
        current = await widget.service.setDirectoryImageHistoryEnabled(
          current,
          _directoryImageHistory,
        );
        anyPersisted = true;
      }
      if (workspaceChanged) {
        current = await widget.service.saveDirectoryCleanupPolicy(
          current,
          workspacePreauthorization: _workspace,
          treePreauthorization: _tree,
          longTermRetention: _retain,
        );
        anyPersisted = true;
      }
      if (globalChanged && !directoryChanged && !workspaceChanged) {
        current = await widget.service.readDirectoryCleanupPolicy(current.path);
      }
      if (!mounted) return;
      setState(() {
        _applyPolicy(current);
        _busy = false;
        _savedNotice = anyPersisted;
      });
      if (anyPersisted) widget.onChanged?.call();
    } on Object catch (error) {
      // 若多步保存中已有部分写入，回读服务端最新基准但保留用户未保存的草稿值。
      DirectoryCleanupPolicy? refreshed;
      if (anyPersisted) {
        try {
          refreshed = await widget.service.readDirectoryCleanupPolicy(
            initial.path,
          );
        } on Object {
          refreshed = null;
        }
      }
      if (!mounted) return;
      setState(() {
        if (refreshed != null) _policy = refreshed;
        _error = error;
        _busy = false;
      });
      if (anyPersisted) widget.onChanged?.call();
    }
  }

  void _edit(VoidCallback update) {
    setState(() {
      _savedNotice = false;
      update();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = GcmColors.textSecondary(context);
    final policy = _policy;
    final dirty = _dirty;
    final workspace = switch (_workspace) {
      true => _WorkspacePolicy.enabled,
      false => _WorkspacePolicy.disabled,
      null => _WorkspacePolicy.inherited,
    };

    return PopScope(
      canPop: !_busy || policy == null,
      child: AlertDialog(
        title: Row(
          children: [
            const Expanded(child: Text('目录策略')),
            if (dirty)
              _PolicyBadge(
                label: '有未保存更改',
                severity: 'warning',
                key: const Key('policy-dirty-indicator'),
              )
            else if (_savedNotice)
              const _PolicyBadge(label: '已保存', severity: 'ready'),
          ],
        ),
        scrollable: true,
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SelectableText(
                policy?.path ?? widget.path,
                style: monoTextStyle(context),
              ),
              const SizedBox(height: 12),
              if (policy != null) ...[
                if (_busy) ...[
                  const LinearProgressIndicator(),
                  const SizedBox(height: 8),
                ],
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('全局 A 级自动回收'),
                  subtitle: const Text(
                    '自动清理已被新版本替换的旧镜像（全应用生效）。点击「保存策略」后生效；关闭后停止尚未提交的回收。',
                  ),
                  value: _globalImageHistory,
                  onChanged: _busy
                      ? null
                      : (enabled) => _edit(() => _globalImageHistory = enabled),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('本目录 A 级自动回收'),
                  subtitle: Text(
                    !policy.imageHistorySupported
                        ? '该目录沿用既有授权。'
                        : _globalImageHistory
                        ? '仅处理已确认替换且通过保护检查的 GCM 新建镜像。'
                        : '全局已关闭，当前仅预览。',
                  ),
                  value: _directoryImageHistory,
                  onChanged: _busy || !policy.imageHistorySupported
                      ? null
                      : (enabled) =>
                            _edit(() => _directoryImageHistory = enabled),
                ),
                const Divider(height: 20),
                Text(switch (policy) {
                  DirectoryCleanupPolicy(longTermRetention: true) =>
                    '已长期保留。可以主动暂停，释放前须先解除长期保留。',
                  DirectoryCleanupPolicy(workspaceReleasePreauthorized: true) =>
                    '允许按 B 级预授权检查释放',
                  _ => '工作区释放需要逐次确认',
                }, style: theme.textTheme.bodyMedium),
                if (policy case DirectoryCleanupPolicy(
                  workspacePreauthorization: null,
                  inheritedFrom: final String parent,
                ))
                  SelectableText(
                    '继承自 $parent',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: secondary,
                    ),
                  ),
                const SizedBox(height: 14),
                Text('本目录 B 级预授权', style: theme.textTheme.titleSmall),
                Text(
                  '控制工作区释放（停止/删除容器、网络与镜像）是否允许免逐次确认。',
                  style: theme.textTheme.bodySmall?.copyWith(color: secondary),
                ),
                DropdownButton<_WorkspacePolicy>(
                  isExpanded: true,
                  value: workspace,
                  onChanged: _busy
                      ? null
                      : (value) => _edit(() {
                          _workspace = switch (value) {
                            _WorkspacePolicy.enabled => true,
                            _WorkspacePolicy.disabled => false,
                            _ => null,
                          };
                        }),
                  items: const [
                    DropdownMenuItem(
                      value: _WorkspacePolicy.inherited,
                      child: Text('沿用登记时的继承'),
                    ),
                    DropdownMenuItem(
                      value: _WorkspacePolicy.enabled,
                      child: Text('开启'),
                    ),
                    DropdownMenuItem(
                      value: _WorkspacePolicy.disabled,
                      child: Text('关闭'),
                    ),
                  ],
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('子目录树 B 级预授权'),
                  subtitle: const Text('适用于启用后首次登记的子目录。'),
                  value: _tree,
                  onChanged: _busy
                      ? null
                      : (value) => _edit(() => _tree = value),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('长期保留'),
                  subtitle: const Text('保留当前环境。历史清理按其现有授权执行。'),
                  value: _retain,
                  onChanged: _busy
                      ? null
                      : (value) => _edit(() => _retain = value),
                ),
              ] else if (_busy) ...[
                const Row(
                  children: [
                    SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    SizedBox(width: 10),
                    Text('正在读取目录策略…'),
                  ],
                ),
              ],
              if (_error case final error?) ...[
                const SizedBox(height: 10),
                SelectableText(
                  '目录策略操作失败：$error',
                  style: TextStyle(color: theme.colorScheme.error),
                ),
                if (policy == null && !_busy)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton(
                      onPressed: _load,
                      child: const Text('重试'),
                    ),
                  ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy && policy != null
                ? null
                : () => Navigator.of(context).pop(),
            child: Text(dirty ? '取消' : '关闭'),
          ),
          FilledButton(
            onPressed: dirty && !_busy ? () => _save(policy!) : null,
            child: const Text('保存策略'),
          ),
        ],
      ),
    );
  }
}

class _PolicyBadge extends StatelessWidget {
  const _PolicyBadge({super.key, required this.label, required this.severity});

  final String label;
  final String severity;

  @override
  Widget build(BuildContext context) {
    final color = GcmColors.stateColorOf(context, severity);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          StateDot(state: severity, size: 6, label: label),
          const SizedBox(width: 6),
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(color: color, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}
