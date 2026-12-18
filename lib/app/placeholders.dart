/// 数据区未就绪占位页：运行时未就绪时由各资源页在 `!ready` 分支展示
/// （主按钮「检查连接」+ 次按钮「打开引导检查」）。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../features/system/readiness_controller.dart';
import '../services/system_service.dart';
import '../ui/colors.dart';

class PlaceholderSectionPage extends StatelessWidget {
  const PlaceholderSectionPage({
    super.key,
    required this.title,
    required this.controller,
    required this.onOpenRuntime,
  });

  final String title;
  final ReadinessController controller;

  /// 「打开引导检查」次按钮：跳到「运行时」页。
  final VoidCallback onOpenRuntime;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final level = controller.readiness?.level;
    final detail = controller.readiness?.detail;
    final selfFixable = level == ReadinessLevel.serviceNotRunning;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.cloud_off_outlined,
                size: 40,
                color: GcmColors.textSecondary(context),
              ),
              const SizedBox(height: 12),
              Text(
                '运行时未就绪，$title暂不可用',
                style: theme.textTheme.bodyMedium,
                textAlign: TextAlign.center,
              ),
              if (level != null) ...[
                if (detail != null && detail.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    detail,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: GcmColors.textSecondary(context),
                    ),
                    textAlign: TextAlign.center,
                  ),
                ],
                const SizedBox(height: 16),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    if (selfFixable)
                      FilledButton(
                        onPressed: controller.busy
                            ? null
                            : () => unawaited(controller.refresh()),
                        child: const Text('检查连接'),
                      ),
                    OutlinedButton(
                      onPressed: onOpenRuntime,
                      child: const Text('打开引导检查'),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
