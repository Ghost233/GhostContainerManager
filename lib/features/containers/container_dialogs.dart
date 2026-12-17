/// Confirmation and create dialogs for container lifecycle actions.
library;

import 'package:flutter/material.dart' hide ImageInfo;

import '../../services/container_models.dart';
import '../../services/errors.dart';
import '../../services/image_models.dart';
import '../../ui/colors.dart';

class ContainerCreateDraft {
  const ContainerCreateDraft({
    required this.id,
    required this.image,
    required this.command,
    required this.env,
    required this.ports,
    required this.network,
    required this.mounts,
    required this.labels,
    required this.start,
  });

  final String? id;
  final String image;
  final List<String> command;
  final List<String> env;
  final List<String> ports;
  final String? network;
  final List<Map<String, Object?>> mounts;
  final Map<String, String> labels;
  final bool start;
}

Future<ContainerCreateDraft?> showContainerCreateDialog(
  BuildContext context, {
  required Future<List<ImageInfo>> Function() loadLocalImages,
  Future<void> Function(ContainerCreateDraft draft)? onSubmit,
  String? initialImage,
}) {
  return showDialog<ContainerCreateDraft>(
    context: context,
    builder: (context) => _CreateContainerDialog(
      loadLocalImages: loadLocalImages,
      onSubmit: onSubmit,
      initialImage: initialImage,
    ),
  );
}

/// Public alias for [showContainerCreateDialog] used by cross-page callers.
Future<ContainerCreateDraft?> showCreateContainerDialog(
  BuildContext context, {
  required Future<List<ImageInfo>> Function() loadLocalImages,
  Future<void> Function(ContainerCreateDraft draft)? onSubmit,
  String? initialImage,
}) => showContainerCreateDialog(
  context,
  loadLocalImages: loadLocalImages,
  onSubmit: onSubmit,
  initialImage: initialImage,
);

Future<bool> showContainerConfirmation(
  BuildContext context, {
  required String title,
  required String message,
  required String confirmText,
  bool destructive = false,
}) async {
  return await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: SizedBox(width: 480, child: Text(message)),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: destructive
                  ? FilledButton.styleFrom(
                      backgroundColor: GcmColors.destructive(context),
                      foregroundColor: Theme.of(context).colorScheme.onError,
                    )
                  : null,
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(confirmText),
            ),
          ],
        ),
      ) ??
      false;
}

/// Prompts for a new container name. Returns null when cancelled.
Future<String?> showContainerRenameDialog(
  BuildContext context,
  ContainerSnapshotInfo container,
) => showDialog<String>(
  context: context,
  builder: (_) => _RenameContainerDialog(container: container),
);

/// Prompts for a POSIX signal to send to a running container.
Future<String?> showContainerKillDialog(
  BuildContext context,
  ContainerSnapshotInfo container,
) => showDialog<String>(
  context: context,
  builder: (_) => _KillContainerDialog(container: container),
);

/// Confirms pruning stopped containers with an optional label filter.
Future<({String? labelFilter})?> showContainerPruneDialog(
  BuildContext context,
) => showDialog<({String? labelFilter})>(
  context: context,
  builder: (_) => const _PruneContainersDialog(),
);

/// Confirms a batch lifecycle action on eligible standalone containers.
Future<({bool force})?> showContainerBatchConfirmDialog(
  BuildContext context, {
  required String title,
  required String confirmText,
  required List<ContainerSnapshotInfo> containers,
  bool destructive = false,
  bool allowForce = false,
}) => showDialog<({bool force})>(
  context: context,
  builder: (_) => _BatchContainerConfirmDialog(
    title: title,
    confirmText: confirmText,
    containers: containers,
    destructive: destructive,
    allowForce: allowForce,
  ),
);

/// Returns null on cancel; otherwise the requested force value.
Future<bool?> showContainerDeleteConfirmation(
  BuildContext context,
  ContainerSnapshotInfo container,
) {
  return showDialog<bool>(
    context: context,
    builder: (context) => _DeleteContainerDialog(container: container),
  );
}

class _DeleteContainerDialog extends StatefulWidget {
  const _DeleteContainerDialog({required this.container});

  final ContainerSnapshotInfo container;

  @override
  State<_DeleteContainerDialog> createState() => _DeleteContainerDialogState();
}

class _DeleteContainerDialogState extends State<_DeleteContainerDialog> {
  bool _force = false;

  @override
  Widget build(BuildContext context) {
    final running = widget.container.state == ContainerState.running;
    return AlertDialog(
      title: const Text('删除容器'),
      scrollable: true,
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('确定删除容器「${widget.container.id}」吗？此操作不可撤销。'),
            if (running) ...[
              const SizedBox(height: 12),
              const Text('容器正在运行，必须显式允许强制删除。'),
              CheckboxListTile(
                value: _force,
                onChanged: (value) => setState(() => _force = value ?? false),
                title: const Text('强制停止并删除'),
                subtitle: const Text('默认不勾选；停止中的容器仍不能删除'),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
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
            backgroundColor: Theme.of(context).colorScheme.error,
            foregroundColor: Theme.of(context).colorScheme.onError,
          ),
          onPressed: running && !_force
              ? null
              : () => Navigator.of(context).pop(_force),
          child: const Text('删除'),
        ),
      ],
    );
  }
}

class _CreateContainerDialog extends StatefulWidget {
  const _CreateContainerDialog({
    required this.loadLocalImages,
    this.onSubmit,
    this.initialImage,
  });

  final Future<List<ImageInfo>> Function() loadLocalImages;
  final Future<void> Function(ContainerCreateDraft draft)? onSubmit;
  final String? initialImage;

  @override
  State<_CreateContainerDialog> createState() => _CreateContainerDialogState();
}

class _CreateContainerDialogState extends State<_CreateContainerDialog> {
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _command = TextEditingController();
  final _env = TextEditingController();
  final _ports = TextEditingController();
  final _network = TextEditingController();
  final _mounts = TextEditingController();
  final _labels = TextEditingController();
  late Future<List<ImageInfo>> _localImages;
  String? _imageReference;
  bool _start = false;
  bool _submitting = false;
  String? _submitError;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialImage?.trim();
    if (initial != null && initial.isNotEmpty) {
      _imageReference = initial;
    }
    _localImages = widget.loadLocalImages();
  }

  @override
  void dispose() {
    _name.dispose();
    _command.dispose();
    _env.dispose();
    _ports.dispose();
    _network.dispose();
    _mounts.dispose();
    _labels.dispose();
    super.dispose();
  }

  List<String> _lines(String value) => value
      .split('\n')
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .toList(growable: false);

  List<String> _portEntries(String value) => value
      .split(RegExp(r'[\n,]'))
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .toList(growable: false);

  bool _validPort(String value) {
    final match = RegExp(
      r'^(\d{1,5}):(\d{1,5})(?:/(tcp|udp))?$',
      caseSensitive: false,
    ).firstMatch(value);
    if (match == null) return false;
    final host = int.tryParse(match.group(1)!);
    final container = int.tryParse(match.group(2)!);
    return host != null &&
        container != null &&
        host >= 1 &&
        host <= 65535 &&
        container >= 1 &&
        container <= 65535;
  }

  String? _validatePorts(String? value) {
    final entries = _portEntries(value ?? '');
    for (var index = 0; index < entries.length; index += 1) {
      if (!_validPort(entries[index])) {
        return '第 ${index + 1} 个端口无效：须为 host:container[/tcp|udp]，'
            '范围 1–65535';
      }
    }
    return null;
  }

  List<String> _parseCommand(String value) {
    final result = <String>[];
    final current = StringBuffer();
    String? quote;
    var escaping = false;
    var tokenStarted = false;

    for (final character in value.characters) {
      if (escaping) {
        current.write(character);
        escaping = false;
        tokenStarted = true;
        continue;
      }
      if (character == '\\' && quote != "'") {
        escaping = true;
        tokenStarted = true;
        continue;
      }
      if (quote != null) {
        if (character == quote) {
          quote = null;
        } else {
          current.write(character);
        }
        continue;
      }
      if (character == '"' || character == "'") {
        quote = character;
        tokenStarted = true;
      } else if (character.trim().isEmpty) {
        if (tokenStarted) {
          result.add(current.toString());
          current.clear();
          tokenStarted = false;
        }
      } else {
        current.write(character);
        tokenStarted = true;
      }
    }
    if (escaping) current.write('\\');
    if (quote != null) throw const FormatException('命令存在未闭合引号');
    if (tokenStarted) result.add(current.toString());
    return result;
  }

  List<Map<String, Object?>> _parseMounts(String value) {
    final result = <Map<String, Object?>>[];
    final entries = _lines(value);
    for (var index = 0; index < entries.length; index += 1) {
      final parts = entries[index].split(':');
      final readonly = parts.length == 3 && parts[2].trim() == 'ro';
      if (parts.length < 2 ||
          parts.length > 3 ||
          (parts.length == 3 && !readonly) ||
          parts[0].trim().isEmpty ||
          !parts[1].trim().startsWith('/')) {
        throw FormatException(
          '第 ${index + 1} 个挂载无效：须为 source:/absolute/target[:ro]',
        );
      }
      result.add(<String, Object?>{
        'source': parts[0].trim(),
        'target': parts[1].trim(),
        'readonly': readonly,
      });
    }
    return result;
  }

  Map<String, String> _parseLabels(String value) {
    final result = <String, String>{};
    final entries = _lines(value);
    for (var index = 0; index < entries.length; index += 1) {
      final separator = entries[index].indexOf('=');
      if (separator <= 0) {
        throw FormatException('第 ${index + 1} 个标签无效：须为 KEY=VALUE');
      }
      final key = entries[index].substring(0, separator).trim();
      if (key.isEmpty) {
        throw FormatException('第 ${index + 1} 个标签的 KEY 不能为空');
      }
      result[key] = entries[index].substring(separator + 1).trim();
    }
    return result;
  }

  String? _validateCommand(String? value) {
    try {
      _parseCommand(value ?? '');
      return null;
    } on FormatException catch (error) {
      return error.message;
    }
  }

  String? _validateMounts(String? value) {
    try {
      _parseMounts(value ?? '');
      return null;
    } on FormatException catch (error) {
      return error.message;
    }
  }

  String? _validateLabels(String? value) {
    try {
      _parseLabels(value ?? '');
      return null;
    } on FormatException catch (error) {
      return error.message;
    }
  }

  Future<void> _submit() async {
    if (_submitting) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final name = _name.text.trim();
    final network = _network.text.trim();
    final draft = ContainerCreateDraft(
      id: name.isEmpty ? null : name,
      image: _imageReference!,
      command: _parseCommand(_command.text),
      env: _lines(_env.text),
      ports: _portEntries(_ports.text),
      network: network.isEmpty ? null : network,
      mounts: _parseMounts(_mounts.text),
      labels: _parseLabels(_labels.text),
      start: _start,
    );
    final onSubmit = widget.onSubmit;
    if (onSubmit == null) {
      Navigator.of(context).pop(draft);
      return;
    }
    setState(() {
      _submitting = true;
      _submitError = null;
    });
    try {
      await onSubmit(draft);
      if (mounted) Navigator.of(context).pop(draft);
    } on GcmException catch (error) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError =
            '${error.message}${error.hint == null ? '' : '\n${error.hint}'}';
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError = '$error';
      });
    }
  }

  Widget _sectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 10),
      child: Text(title, style: Theme.of(context).textTheme.titleMedium),
    );
  }

  Widget _imagePicker() {
    return FutureBuilder<List<ImageInfo>>(
      future: _localImages,
      builder: (context, snapshot) {
        final images = snapshot.data ?? const <ImageInfo>[];
        final refs = <String>{
          for (final image in images) image.reference,
          ?_imageReference,
        }.toList(growable: false);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DropdownButtonFormField<String>(
              key: const Key('create-image-field'),
              initialValue: _imageReference,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: '本地镜像',
                hintText: '选择已拉取的镜像',
              ),
              items: refs
                  .map(
                    (ref) => DropdownMenuItem<String>(
                      value: ref,
                      child: Text(ref, overflow: TextOverflow.ellipsis),
                    ),
                  )
                  .toList(growable: false),
              onChanged: refs.isEmpty
                  ? null
                  : (value) => setState(() => _imageReference = value),
              validator: (_) => _imageReference == null ? '请选择本地镜像' : null,
              autovalidateMode: AutovalidateMode.onUserInteraction,
            ),
            if (snapshot.connectionState == ConnectionState.waiting)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text('正在读取本地镜像…'),
              )
            else if (snapshot.hasError)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Row(
                  children: [
                    const Expanded(child: Text('本地镜像加载失败，请重试。')),
                    TextButton(
                      onPressed: () => setState(
                        () => _localImages = widget.loadLocalImages(),
                      ),
                      child: const Text('重试'),
                    ),
                  ],
                ),
              )
            else if (images.isEmpty)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text('暂无本地镜像，请先在镜像页拉取或调用 image_pull。'),
              ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_submitting,
      child: AlertDialog(
        title: const Text('新建容器'),
        content: SizedBox(
          width: 560,
          child: SingleChildScrollView(
            child: Form(
              key: _formKey,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_submitError != null) ...[
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.errorContainer,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        _submitError!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onErrorContainer,
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  _sectionTitle('镜像与名称'),
                  _imagePicker(),
                  const SizedBox(height: 12),
                  TextFormField(
                    key: const Key('create-name-field'),
                    controller: _name,
                    decoration: const InputDecoration(
                      labelText: '名称（可选）',
                      hintText: '省略时自动生成；最长 63 字符',
                    ),
                  ),
                  _sectionTitle('网络与挂载'),
                  TextFormField(
                    key: const Key('create-ports-field'),
                    controller: _ports,
                    maxLines: 2,
                    autovalidateMode: AutovalidateMode.onUserInteraction,
                    validator: _validatePorts,
                    decoration: const InputDecoration(
                      labelText: '端口映射（逗号或每行分隔）',
                      hintText: '8080:80/tcp',
                      helperText: '仅 host:container[/tcp|udp]，范围 1–65535',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    key: const Key('create-network-field'),
                    controller: _network,
                    decoration: const InputDecoration(labelText: '网络（可选）'),
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    key: const Key('create-mounts-field'),
                    controller: _mounts,
                    maxLines: 3,
                    minLines: 2,
                    validator: _validateMounts,
                    decoration: const InputDecoration(
                      labelText: '挂载（每行 source:target[:ro]）',
                      hintText: '/tmp/data:/data:ro',
                    ),
                  ),
                  _sectionTitle('进程与环境'),
                  TextFormField(
                    key: const Key('create-env-field'),
                    controller: _env,
                    maxLines: 3,
                    minLines: 2,
                    decoration: const InputDecoration(
                      labelText: '环境变量（每行 KEY=VALUE）',
                      hintText: 'MODE=production',
                      helperText: '仅按行分隔；值中的逗号会保留',
                    ),
                  ),
                  ExpansionTile(
                    title: const Text('高级'),
                    tilePadding: EdgeInsets.zero,
                    childrenPadding: const EdgeInsets.only(top: 8),
                    children: [
                      TextFormField(
                        key: const Key('create-command-field'),
                        controller: _command,
                        validator: _validateCommand,
                        decoration: const InputDecoration(
                          labelText: '启动命令（支持单引号和双引号）',
                          hintText: '留空使用镜像默认命令',
                        ),
                      ),
                    ],
                  ),
                  _sectionTitle('标签与启动'),
                  TextFormField(
                    key: const Key('create-labels-field'),
                    controller: _labels,
                    maxLines: 3,
                    minLines: 2,
                    validator: _validateLabels,
                    decoration: const InputDecoration(
                      labelText: '标签（每行 KEY=VALUE）',
                      hintText: 'com.example.role=web',
                    ),
                  ),
                  CheckboxListTile(
                    value: _start,
                    onChanged: (value) =>
                        setState(() => _start = value ?? false),
                    title: const Text('创建后立即启动'),
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: EdgeInsets.zero,
                  ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: _submitting ? null : () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _submitting ? null : _submit,
            child: _submitting
                ? const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('创建'),
          ),
        ],
      ),
    );
  }
}

class _RenameContainerDialog extends StatefulWidget {
  const _RenameContainerDialog({required this.container});

  final ContainerSnapshotInfo container;

  @override
  State<_RenameContainerDialog> createState() => _RenameContainerDialogState();
}

class _RenameContainerDialogState extends State<_RenameContainerDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _controller = TextEditingController(
    text: widget.container.id,
  );
  static final _namePattern = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}$');

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    Navigator.of(context).pop(_controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('重命名容器'),
      content: SizedBox(
        width: 440,
        child: Form(
          key: _formKey,
          child: TextFormField(
            key: const Key('rename-container-field'),
            controller: _controller,
            decoration: const InputDecoration(
              labelText: '新名称',
              hintText: '以字母或数字开头，可含 . _ -',
            ),
            validator: (value) {
              final next = (value ?? '').trim();
              if (next.isEmpty) return '请输入新的容器名称';
              if (next == widget.container.id) return '新名称不能与当前名称相同';
              if (!_namePattern.hasMatch(next)) {
                return '名称须以字母或数字开头，仅含字母、数字、.、_ 或 -（最长 63 位）';
              }
              return null;
            },
            onFieldSubmitted: (_) => _submit(),
          ),
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('重命名')),
      ],
    );
  }
}

class _KillContainerDialog extends StatefulWidget {
  const _KillContainerDialog({required this.container});

  final ContainerSnapshotInfo container;

  @override
  State<_KillContainerDialog> createState() => _KillContainerDialogState();
}

class _KillContainerDialogState extends State<_KillContainerDialog> {
  static const _presets = <String>[
    'SIGKILL',
    'SIGTERM',
    'SIGINT',
    'SIGHUP',
    'SIGUSR1',
    'SIGUSR2',
  ];
  final _signalController = TextEditingController(text: 'SIGKILL');
  String? _error;

  @override
  void dispose() {
    _signalController.dispose();
    super.dispose();
  }

  void _submit() {
    final signal = _signalController.text.trim().toUpperCase();
    if (signal.isEmpty || !RegExp(r'^[A-Z0-9]+$').hasMatch(signal)) {
      setState(() => _error = '请输入有效的信号名或编号（例如 SIGKILL / SIGTERM / 9）');
      return;
    }
    Navigator.of(context).pop(signal);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      title: const Text('发送信号 (kill)'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('向容器「${widget.container.id}」主进程发送信号。'),
            const SizedBox(height: 12),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final preset in _presets)
                  ChoiceChip(
                    label: Text(preset),
                    selected:
                        _signalController.text.trim().toUpperCase() == preset,
                    onSelected: (_) => setState(() {
                      _signalController.text = preset;
                      _error = null;
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              key: const Key('kill-container-signal-field'),
              controller: _signalController,
              decoration: InputDecoration(
                labelText: '信号',
                hintText: 'SIGKILL',
                errorText: _error,
              ),
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
              onSubmitted: (_) => _submit(),
            ),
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
          onPressed: _submit,
          child: const Text('发送信号'),
        ),
      ],
    );
  }
}

class _PruneContainersDialog extends StatefulWidget {
  const _PruneContainersDialog();

  @override
  State<_PruneContainersDialog> createState() => _PruneContainersDialogState();
}

class _PruneContainersDialogState extends State<_PruneContainersDialog> {
  final _labelController = TextEditingController();

  @override
  void dispose() {
    _labelController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      scrollable: true,
      title: const Text('清理已停止容器'),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('将永久删除所有已停止的容器（不会影响运行中的容器）。此操作不可撤销。'),
            const SizedBox(height: 12),
            TextField(
              key: const Key('prune-containers-label-field'),
              controller: _labelController,
              decoration: const InputDecoration(
                labelText: '按标签筛选（可选）',
                hintText: '例如 com.example.env=test',
                helperText: '留空将清理全部已停止容器',
              ),
            ),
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
          onPressed: () {
            final filter = _labelController.text.trim();
            Navigator.of(context)
                .pop((labelFilter: filter.isEmpty ? null : filter));
          },
          child: const Text('确认清理'),
        ),
      ],
    );
  }
}

class _BatchContainerConfirmDialog extends StatefulWidget {
  const _BatchContainerConfirmDialog({
    required this.title,
    required this.confirmText,
    required this.containers,
    required this.destructive,
    required this.allowForce,
  });

  final String title;
  final String confirmText;
  final List<ContainerSnapshotInfo> containers;
  final bool destructive;
  final bool allowForce;

  @override
  State<_BatchContainerConfirmDialog> createState() =>
      _BatchContainerConfirmDialogState();
}

class _BatchContainerConfirmDialogState
    extends State<_BatchContainerConfirmDialog> {
  bool _force = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasRunning = widget.containers.any(
      (c) => c.state == ContainerState.running,
    );
    return AlertDialog(
      scrollable: true,
      title: Text(widget.title),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('将对以下 ${widget.containers.length} 个未受保护的独立容器执行操作：'),
            const SizedBox(height: 8),
            Container(
              constraints: const BoxConstraints(maxHeight: 200),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: theme.colorScheme.outlineVariant),
              ),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final item in widget.containers)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(
                          '• ${item.id}（${item.paused ? '已暂停' : item.state.wireName}）',
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            if (widget.allowForce && hasRunning) ...[
              const SizedBox(height: 12),
              CheckboxListTile(
                value: _force,
                onChanged: (value) => setState(() => _force = value ?? false),
                title: const Text('强制停止并删除运行中容器'),
                subtitle: const Text('默认不勾选；勾选后才能删除选中项中的运行中容器'),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                dense: true,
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
          style: widget.destructive
              ? FilledButton.styleFrom(
                  backgroundColor: GcmColors.destructive(context),
                  foregroundColor: theme.colorScheme.onError,
                )
              : null,
          onPressed: widget.allowForce && hasRunning && !_force
              ? null
              : () => Navigator.of(context).pop((force: _force)),
          child: Text(widget.confirmText),
        ),
      ],
    );
  }
}
