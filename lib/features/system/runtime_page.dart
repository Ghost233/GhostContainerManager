import 'dart:async';

import 'package:flutter/material.dart';

import '../../ui/colors.dart';
import '../../ui/components.dart';
import 'readiness_controller.dart';

class RuntimePage extends StatelessWidget {
  const RuntimePage({super.key, required this.controller});
  final ReadinessController controller;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final status = controller.statusData;
      final readiness = controller.readiness;
      final connected = readiness?.ready == true;
      final checking = controller.busy;
      final theme = Theme.of(context);
      final diagnostics = {?readiness?.detail, ?controller.lastError?.message};
      return LayoutBuilder(
        builder: (context, constraints) => SizedBox.expand(
          child: SingleChildScrollView(
            padding: EdgeInsets.all(constraints.maxWidth < 600 ? 16 : 24),
            child: Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 640),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text('Docker 运行时', style: theme.textTheme.titleLarge),
                    const SizedBox(height: 24),
                    SectionCard(
                      title: 'Docker 连接',
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              StateDot(
                                state: checking
                                    ? 'starting'
                                    : (connected ? 'running' : 'stopped'),
                              ),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Semantics(
                                  liveRegion: true,
                                  child: Text(
                                    checking
                                        ? '正在检查 Docker 端点…'
                                        : (connected
                                              ? 'Docker 端点已连接'
                                              : 'Docker 端点未就绪'),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Text(
                            'CLI ${readiness?.cliVersion ?? '—'} / Engine ${readiness?.apiServerVersion ?? '—'}',
                          ),
                          if (readiness?.installPath case final path?)
                            Tooltip(
                              message: path,
                              child: CopyValue(value: path),
                            )
                          else
                            const Text('未找到 Docker CLI'),
                          if (status?.resources case final resources?) ...[
                            const SizedBox(height: 8),
                            Text(
                              '容器 ${resources.containersRunning} 运行中 / ${resources.containersTotal} 共，镜像 ${resources.images} 个',
                            ),
                          ],
                          for (final message in diagnostics) ...[
                            const SizedBox(height: 8),
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                message,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: GcmColors.stateFailed(context),
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(height: 16),
                          OutlinedButton.icon(
                            onPressed: checking
                                ? null
                                : () => unawaited(controller.refresh()),
                            icon: const Icon(Icons.refresh),
                            label: const Text('重新检查连接'),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            '沿用当前 Docker context、DOCKER_HOST 和 TLS 配置。引擎启停与数据目录由引擎自身管理。',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: GcmColors.textSecondary(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
