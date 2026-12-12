/// 语义色 tokens（docs/design.md §2）。页面禁止直接写 Color(0x...)/Colors.x，
/// 一律经 GcmColors 取用，保证运行/停止/合成/失败/未知一致呈现。
library;

import 'package:flutter/material.dart';

/// 容器/镜像/项目状态与操作的语义色。
abstract final class GcmColors {
  static ThemeData desktopTheme(Brightness brightness, Color? accent) {
    final scheme = ColorScheme.fromSeed(
      seedColor: accent ?? const Color(0xFF007AFF),
      brightness: brightness,
      dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
    );
    final base = ThemeData(colorScheme: scheme, useMaterial3: true);
    return base.copyWith(
      scaffoldBackgroundColor: scheme.surfaceContainerLowest,
      dividerColor: scheme.outlineVariant,
      textTheme: base.textTheme.copyWith(
        titleLarge: base.textTheme.titleLarge?.copyWith(
          fontSize: 22,
          height: 26 / 22,
        ),
        titleMedium: base.textTheme.titleMedium?.copyWith(
          fontSize: 17,
          height: 22 / 17,
        ),
        titleSmall: base.textTheme.titleSmall?.copyWith(
          fontSize: 15,
          height: 20 / 15,
        ),
        bodyMedium: base.textTheme.bodyMedium?.copyWith(
          fontSize: 13,
          height: 16 / 13,
        ),
        bodySmall: base.textTheme.bodySmall?.copyWith(
          fontSize: 12,
          height: 15 / 12,
        ),
      ),
    );
  }

  /// 运行中（systemGreen 系，浅色）。
  static const Color stateRunning = Color(0xFF196E2E);

  /// 合成/过渡态：starting/stopping/deleting（systemYellow 系）。
  static const Color stateTransition = Color(0xFF7A5F00);

  static const Color _stateRunningDark = Color(0xFF30D158);
  static const Color _stateTransitionDark = Color(0xFFFFD60A);

  /// 成功（构建成功、操作完成）。
  static const Color success = Color(0xFF196E2E);

  /// 停止/未知：走次级文本灰，由 context 解析（随深浅色与对比度设置）。
  static Color stateStopped(BuildContext context) =>
      Theme.of(context).colorScheme.onSurfaceVariant;

  /// 失败/错误：走 colorScheme 错误语义。
  static Color stateFailed(BuildContext context) =>
      Theme.of(context).colorScheme.error;

  /// 破坏性操作（删除/回收）按钮色。
  static Color destructive(BuildContext context) =>
      Theme.of(context).colorScheme.error;

  /// 辅助信息/label/时间的次级文本色。
  static Color textSecondary(BuildContext context) =>
      Theme.of(context).colorScheme.onSurfaceVariant;

  /// 卡片/详情面板背景（内容层材质）。
  static Color surfaceCard(BuildContext context) =>
      Theme.of(context).colorScheme.surfaceContainerLowest;

  /// 侧栏背景（导航层材质）。
  static Color surfaceSidebar(BuildContext context) =>
      Theme.of(context).colorScheme.surfaceContainerLow;

  /// Selected lists keep semantic status colors readable against the surface.
  static Color selectedRowSurface(BuildContext context) {
    final theme = Theme.of(context);
    return theme.brightness == Brightness.dark
        ? theme.colorScheme.surfaceContainerHigh
        : theme.colorScheme.surfaceContainerLow;
  }

  /// 无主题上下文时使用固定语义色。
  /// 页面用 [stateColorOf]，停止和未知取主题的 onSurfaceVariant。
  static Color stateColor(String state) {
    return switch (state) {
      'running' || 'started' || 'ready' => stateRunning,
      'starting' || 'stopping' || 'deleting' || 'restarting' => stateTransition,
      // 失败色需 context；此处返回固定警示色仅供无 context 的映射测试。
      'failed' || 'error' => const Color(0xFFC62828),
      _ => const Color(0xFF6E6E73), // stopped/unknown 中性灰占位
    };
  }

  /// 状态字符串 → 语义色（context 解析版，页面应优先用此）。
  static Color stateColorOf(BuildContext context, String state) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return switch (state) {
      'running' ||
      'started' ||
      'ready' => dark ? _stateRunningDark : stateRunning,
      'starting' ||
      'stopping' ||
      'deleting' ||
      'restarting' => dark ? _stateTransitionDark : stateTransition,
      'failed' || 'error' => stateFailed(context),
      _ => stateStopped(context),
    };
  }
}
