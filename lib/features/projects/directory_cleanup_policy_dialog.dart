import 'dart:async';

import 'package:flutter/material.dart';

import '../../services/directory_registry.dart';
import '../../services/project_service.dart';
import '../../ui/text.dart';

enum _WorkspacePolicy { inherited, enabled, disabled }

class DirectoryCleanupPolicyDialog extends StatefulWidget {
  const DirectoryCleanupPolicyDialog({
    super.key,
    required this.path,
    required this.service,
  });

  final String path;
  final ProjectService service;

  @override
  State<DirectoryCleanupPolicyDialog> createState() =>
      _DirectoryCleanupPolicyDialogState();
}

class _DirectoryCleanupPolicyDialogState
    extends State<DirectoryCleanupPolicyDialog> {
  DirectoryCleanupPolicy? _policy;
  bool? _workspace;
  bool _tree = false;
  bool _retain = false;
  bool _busy = true;
  Object? _error;

  @override
  void initState() {
    super.initState();
    unawaited(
      _update(() => widget.service.readDirectoryCleanupPolicy(widget.path)),
    );
  }

  Future<void> _update(Future<DirectoryCleanupPolicy> Function() action) async {
    try {
      final policy = await action();
      if (!mounted) return;
      setState(() {
        _policy = policy;
        _workspace = policy.workspacePreauthorization;
        _tree = policy.treePreauthorization;
        _retain = policy.longTermRetention;
        _busy = false;
        _error = null;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error;
          _busy = false;
        });
      }
    }
  }

  Future<void> _save(DirectoryCleanupPolicy policy) async {
    setState(() => _busy = true);
    await _update(
      () => widget.service.saveDirectoryCleanupPolicy(
        policy,
        workspacePreauthorization: _workspace,
        treePreauthorization: _tree,
        longTermRetention: _retain,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final policy = _policy;
    final changed =
        policy != null &&
        (policy.workspacePreauthorization != _workspace ||
            policy.treePreauthorization != _tree ||
            policy.longTermRetention != _retain);
    final workspace = switch (_workspace) {
      true => _WorkspacePolicy.enabled,
      false => _WorkspacePolicy.disabled,
      null => _WorkspacePolicy.inherited,
    };
    return AlertDialog(
      title: const Text('目录策略'),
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
              Text(switch (policy) {
                DirectoryCleanupPolicy(longTermRetention: true) =>
                  '已长期保留。可以主动暂停，释放前须先解除长期保留。',
                DirectoryCleanupPolicy(workspaceReleasePreauthorized: true) =>
                  '允许按 B 级预授权检查释放',
                _ => '工作区释放需要逐次确认',
              }),
              if (policy case DirectoryCleanupPolicy(
                workspacePreauthorization: null,
                inheritedFrom: final String parent,
              ))
                SelectableText('继承自 $parent'),
              const SizedBox(height: 16),
              Text('本目录 B 级预授权', style: Theme.of(context).textTheme.titleSmall),
              DropdownButton<_WorkspacePolicy>(
                isExpanded: true,
                value: workspace,
                onChanged: _busy
                    ? null
                    : (value) => setState(() {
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
                    : (value) => setState(() => _tree = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('长期保留'),
                subtitle: const Text('保留当前环境。历史清理按其现有授权执行。'),
                value: _retain,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _retain = value),
              ),
            ] else if (_busy)
              const Text('正在读取目录策略…'),
            if (_error case final error?)
              SelectableText(
                '目录策略操作失败：$error',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy && _policy != null
              ? null
              : () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
        FilledButton(
          onPressed: changed && !_busy ? () => _save(policy) : null,
          child: const Text('保存策略'),
        ),
      ],
    );
  }
}
