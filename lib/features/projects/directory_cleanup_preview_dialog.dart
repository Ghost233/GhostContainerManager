/// 目录清理响应式弹窗壳（委托给 [CleanupPreviewPanel]，保持既有导入与构造签名兼容）。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../services/kubernetes_service.dart';
import '../../services/project_cleanup.dart';
import '../../services/project_service.dart';
import '../../ui/colors.dart';
import 'cleanup_preview_panel.dart';

export 'cleanup_candidate_list.dart'
    show CleanupPreviewItem, CleanupPreviewResults;
export 'cleanup_labels.dart' show cleanupReasonLabel;

/// 响应式目录清理弹窗；传入 [initialDirectory] 时打开即自动加载预览（除非已提供 [initialReport]）。
class DirectoryCleanupPreviewDialog extends StatefulWidget {
  const DirectoryCleanupPreviewDialog({
    super.key,
    required this.service,
    this.kubernetes,
    this.selectDirectory,
    this.initialDirectory,
    this.initialMode = CleanupPreviewMode.history,
    this.initialReport,
    this.initialPowerAction,
    this.autoLoad,
    this.onChanged,
  });

  final ProjectService service;
  final KubernetesService? kubernetes;
  final Future<String?> Function()? selectDirectory;
  final String? initialDirectory;
  final CleanupPreviewMode initialMode;
  final Map<String, Object?>? initialReport;
  final WorkspacePowerAction? initialPowerAction;
  final bool? autoLoad;
  final VoidCallback? onChanged;

  @override
  State<DirectoryCleanupPreviewDialog> createState() =>
      _DirectoryCleanupPreviewDialogState();
}

class _DirectoryCleanupPreviewDialogState
    extends State<DirectoryCleanupPreviewDialog> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final screen = MediaQuery.sizeOf(context);
    final width = math.min(960.0, math.max(280.0, screen.width - 48.0));
    final height = math.min(760.0, math.max(320.0, screen.height - 48.0));
    final shouldAutoLoad =
        widget.autoLoad ??
        (widget.initialDirectory != null && widget.initialReport == null);

    return PopScope(
      canPop: !_busy,
      child: Dialog(
        insetPadding: const EdgeInsets.all(24),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: width,
          height: height,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 12, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('目录清理', style: theme.textTheme.titleMedium),
                          const SizedBox(height: 2),
                          Text(
                            '预览候选资源与数据影响，按需批准清理或暂停/恢复工作区',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: GcmColors.textSecondary(context),
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: _busy
                          ? null
                          : () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close, size: 18),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: CleanupPreviewPanel(
                  service: widget.service,
                  kubernetes: widget.kubernetes,
                  selectDirectory: widget.selectDirectory,
                  initialDirectory: widget.initialDirectory,
                  initialMode: widget.initialMode,
                  initialReport: widget.initialReport,
                  initialPowerAction: widget.initialPowerAction,
                  autoLoad: shouldAutoLoad,
                  onChanged: widget.onChanged,
                  onBusyChanged: (busy) {
                    if (mounted && _busy != busy) {
                      setState(() => _busy = busy);
                    }
                  },
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => Navigator.of(context).pop(),
                      child: const Text('关闭'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
