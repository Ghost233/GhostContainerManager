/// Dialogs for image build, tag, push, prune, and raw inspection.
library;

import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/image_service.dart';
import '../../ui/colors.dart';
import '../../ui/text.dart' hide formatBytes;

/// Form submission payload for `ImageService.buildImage`.
class ImageBuildRequest {
  const ImageBuildRequest({
    required this.contextDir,
    this.dockerfile,
    this.tag,
    this.target,
    this.platform,
    this.buildArgs = const <String, String>{},
    this.noCache = false,
  });

  final String contextDir;
  final String? dockerfile;
  final String? tag;
  final String? target;
  final String? platform;
  final Map<String, String> buildArgs;
  final bool noCache;
}

Future<ImageBuildRequest?> showImageBuildDialog(BuildContext context) =>
    showDialog<ImageBuildRequest>(
      context: context,
      builder: (_) => const _ImageBuildDialog(),
    );

Future<String?> showImageTagDialog(
  BuildContext context, {
  required String source,
}) => showDialog<String>(
  context: context,
  builder: (_) => _ImageTagDialog(source: source),
);

Future<bool> showImagePushConfirmDialog(
  BuildContext context, {
  required String reference,
}) async {
  return await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('推送镜像'),
          content: SizedBox(
            width: 460,
            child: Text('确定将镜像 $reference 推送到目标仓库吗？'),
          ),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('推送'),
            ),
          ],
        ),
      ) ??
      false;
}

Future<({bool all})?> showImagePruneConfirmDialog(BuildContext context) =>
    showDialog<({bool all})>(
      context: context,
      builder: (_) => const _ImagePruneDialog(),
    );

Future<void> showImageRawInspectDialog(
  BuildContext context, {
  required String reference,
  required ImageService service,
}) => showDialog<void>(
  context: context,
  builder: (_) =>
      _ImageRawInspectDialog(reference: reference, service: service),
);

Future<void> showImageOutputDialog(
  BuildContext context, {
  required String title,
  required String output,
  int? exitCode,
  bool truncated = false,
}) => showDialog<void>(
  context: context,
  builder: (dialogContext) {
    final theme = Theme.of(dialogContext);
    return AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 600,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (exitCode != null || truncated)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Wrap(
                  spacing: 8,
                  children: [
                    if (exitCode != null)
                      Text(
                        'exit $exitCode',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: exitCode == 0
                              ? GcmColors.stateColorOf(dialogContext, 'running')
                              : GcmColors.stateFailed(dialogContext),
                        ),
                      ),
                    if (truncated)
                      Text(
                        '（前段输出已截断）',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                  ],
                ),
              ),
            Container(
              constraints: const BoxConstraints(maxHeight: 360),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: theme.colorScheme.outlineVariant),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  output.isEmpty ? '（无输出）' : output,
                  style: monoTextStyle(dialogContext),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton.icon(
          onPressed: output.isEmpty
              ? null
              : () => Clipboard.setData(ClipboardData(text: output)),
          icon: const Icon(Icons.copy, size: 16),
          label: const Text('复制'),
        ),
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  },
);

class _ImageBuildDialog extends StatefulWidget {
  const _ImageBuildDialog();

  @override
  State<_ImageBuildDialog> createState() => _ImageBuildDialogState();
}

class _ImageBuildDialogState extends State<_ImageBuildDialog> {
  final _formKey = GlobalKey<FormState>();
  final _contextDir = TextEditingController();
  final _dockerfile = TextEditingController();
  final _tag = TextEditingController();
  final _target = TextEditingController();
  final _platform = TextEditingController();
  final _buildArgs = TextEditingController();
  bool _noCache = false;
  String? _error;

  @override
  void dispose() {
    _contextDir.dispose();
    _dockerfile.dispose();
    _tag.dispose();
    _target.dispose();
    _platform.dispose();
    _buildArgs.dispose();
    super.dispose();
  }

  Future<void> _pickContextDir() async {
    try {
      final path = await getDirectoryPath();
      if (mounted && path != null && path.isNotEmpty) {
        setState(() => _contextDir.text = path);
      }
    } on Object {
      // File picker unavailable in headless widget tests.
    }
  }

  Map<String, String> _parseBuildArgs(String raw) {
    final result = <String, String>{};
    final lines = raw.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (line.isEmpty) continue;
      final sep = line.indexOf('=');
      if (sep <= 0) {
        throw FormatException('第 ${i + 1} 行构建参数无效：须为 KEY=VALUE');
      }
      final key = line.substring(0, sep).trim();
      if (key.isEmpty) {
        throw FormatException('第 ${i + 1} 行构建参数键名不能为空');
      }
      result[key] = line.substring(sep + 1);
    }
    return result;
  }

  void _submit() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final Map<String, String> args;
    try {
      args = _parseBuildArgs(_buildArgs.text);
    } on FormatException catch (error) {
      setState(() => _error = error.message);
      return;
    }
    String? opt(TextEditingController c) {
      final v = c.text.trim();
      return v.isEmpty ? null : v;
    }

    Navigator.of(context).pop(
      ImageBuildRequest(
        contextDir: _contextDir.text.trim(),
        dockerfile: opt(_dockerfile),
        tag: opt(_tag),
        target: opt(_target),
        platform: opt(_platform),
        buildArgs: args,
        noCache: _noCache,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      title: const Text('构建镜像'),
      content: SizedBox(
        width: 520,
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextFormField(
                      key: const Key('image-build-context'),
                      controller: _contextDir,
                      style: monoTextStyle(context),
                      decoration: const InputDecoration(
                        labelText: '构建上下文目录（绝对路径）',
                        hintText: '/Users/you/app',
                      ),
                      validator: (value) {
                        final dir = (value ?? '').trim();
                        if (dir.isEmpty) return '请填写构建上下文目录';
                        if (!dir.startsWith('/')) return '构建上下文目录必须为绝对路径';
                        return null;
                      },
                    ),
                  ),
                  IconButton(
                    tooltip: '选择目录',
                    onPressed: _pickContextDir,
                    icon: const Icon(Icons.folder_open, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const Key('image-build-tag'),
                controller: _tag,
                style: monoTextStyle(context),
                decoration: const InputDecoration(
                  labelText: '目标标签（可选）',
                  hintText: 'myapp:dev',
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const Key('image-build-dockerfile'),
                controller: _dockerfile,
                style: monoTextStyle(context),
                decoration: const InputDecoration(
                  labelText: 'Dockerfile 路径（可选）',
                  hintText: '默认使用上下文目录中的 Dockerfile',
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const Key('image-build-target'),
                controller: _target,
                decoration: const InputDecoration(labelText: '目标阶段 target（可选）'),
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const Key('image-build-platform'),
                controller: _platform,
                decoration: const InputDecoration(
                  labelText: '平台（可选）',
                  hintText: 'linux/arm64',
                ),
              ),
              const SizedBox(height: 10),
              TextFormField(
                key: const Key('image-build-args'),
                controller: _buildArgs,
                minLines: 2,
                maxLines: 4,
                style: monoTextStyle(context),
                decoration: const InputDecoration(
                  labelText: '构建参数（每行 KEY=VALUE，可选）',
                  hintText: 'ENV=prod',
                ),
              ),
              const SizedBox(height: 6),
              CheckboxListTile(
                value: _noCache,
                onChanged: (value) => setState(() => _noCache = value ?? false),
                title: const Text('不使用缓存 (--no-cache)'),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                dense: true,
              ),
              if (_error case final error?) ...[
                const SizedBox(height: 8),
                Text(
                  error,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('开始构建')),
      ],
    );
  }
}

class _ImageTagDialog extends StatefulWidget {
  const _ImageTagDialog({required this.source});

  final String source;

  @override
  State<_ImageTagDialog> createState() => _ImageTagDialogState();
}

class _ImageTagDialogState extends State<_ImageTagDialog> {
  final _formKey = GlobalKey<FormState>();
  final _target = TextEditingController();

  @override
  void dispose() {
    _target.dispose();
    super.dispose();
  }

  void _submit() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    Navigator.of(context).pop(_target.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('为镜像添加标签'),
      content: SizedBox(
        width: 460,
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('源镜像：${widget.source}'),
              const SizedBox(height: 12),
              TextFormField(
                key: const Key('image-tag-target'),
                controller: _target,
                style: monoTextStyle(context),
                decoration: const InputDecoration(
                  labelText: '目标标签',
                  hintText: 'repo/name:tag',
                ),
                validator: (value) {
                  final text = (value ?? '').trim();
                  if (text.isEmpty) return '请输入目标标签';
                  if (RegExp(r'\s').hasMatch(text)) return '标签不能包含空白字符';
                  return null;
                },
                onFieldSubmitted: (_) => _submit(),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('添加标签')),
      ],
    );
  }
}

class _ImagePruneDialog extends StatefulWidget {
  const _ImagePruneDialog();

  @override
  State<_ImagePruneDialog> createState() => _ImagePruneDialogState();
}

class _ImagePruneDialogState extends State<_ImagePruneDialog> {
  bool _all = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      title: const Text('清理镜像'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('默认仅清理悬空（dangling）镜像。受项目 keep 保留记录保护的镜像会阻止批量清理。'),
            const SizedBox(height: 8),
            CheckboxListTile(
              value: _all,
              onChanged: (value) => setState(() => _all = value ?? false),
              title: const Text('同时清理所有未被引用的已标记镜像 (--all)'),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              dense: true,
            ),
            if (_all) ...[
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: theme.colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '警告：勾选后将删除所有未被容器引用的镜像（包括已标记的本地镜像）。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onErrorContainer,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: GcmColors.destructive(context),
            foregroundColor: theme.colorScheme.onError,
          ),
          onPressed: () => Navigator.of(context).pop((all: _all)),
          child: const Text('确认清理'),
        ),
      ],
    );
  }
}

class _ImageRawInspectDialog extends StatefulWidget {
  const _ImageRawInspectDialog({
    required this.reference,
    required this.service,
  });

  final String reference;
  final ImageService service;

  @override
  State<_ImageRawInspectDialog> createState() => _ImageRawInspectDialogState();
}

class _ImageRawInspectDialogState extends State<_ImageRawInspectDialog> {
  late final Future<Map<String, Object?>> _future = widget.service.inspectImage(
    widget.reference,
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text('原始 Inspect · ${widget.reference}'),
      content: SizedBox(
        width: 620,
        height: 400,
        child: FutureBuilder<Map<String, Object?>>(
          future: _future,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(child: Text('加载失败：${snapshot.error}'));
            }
            final data = snapshot.data;
            if (data == null) {
              return const Center(child: CircularProgressIndicator());
            }
            final formatted = const JsonEncoder.withIndent('  ').convert(data);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton.icon(
                    onPressed: () =>
                        Clipboard.setData(ClipboardData(text: formatted)),
                    icon: const Icon(Icons.copy, size: 16),
                    label: const Text('复制'),
                  ),
                ),
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerLow,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: SingleChildScrollView(
                      child: SelectableText(
                        formatted,
                        style: monoTextStyle(context),
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
