/// 语义色 tokens（docs/design.md §2）。页面禁止直接写 Color(0x...)/Colors.x，
/// 一律经 GcmColors 取用，保证运行/停止/合成/失败/未知一致呈现。
library;

import 'package:flutter/material.dart';

/// 容器/镜像/项目状态与操作的语义色。
abstract final class GcmColors {
  static double _contrast(Color a, Color b) {
    final l1 = a.computeLuminance();
    final l2 = b.computeLuminance();
    return l1 >= l2 ? (l1 + 0.05) / (l2 + 0.05) : (l2 + 0.05) / (l1 + 0.05);
  }

  static Color _bestOnColor(Color background) {
    return _contrast(Colors.white, background) >=
            _contrast(Colors.black, background)
        ? Colors.white
        : Colors.black;
  }

  static ThemeData desktopTheme(Brightness brightness, Color? accent) {
    final isDark = brightness == Brightness.dark;
    final effectiveAccent = accent ?? const Color(0xFF007AFF);
    final baseScheme = ColorScheme.fromSeed(
      seedColor: effectiveAccent,
      brightness: brightness,
      dynamicSchemeVariant: DynamicSchemeVariant.neutral,
    );

    // Crisp OrbStack-like neutral surfaces while honoring exact macOS accent.
    final surface = isDark ? const Color(0xFF1C1C1E) : const Color(0xFFFFFFFF);
    final surfaceContainerLowest = surface;
    final surfaceContainerLow = isDark
        ? const Color(0xFF161618)
        : const Color(0xFFF3F3F5);
    final surfaceContainer = isDark
        ? const Color(0xFF242426)
        : const Color(0xFFF8F8FA);
    final surfaceContainerHigh = isDark
        ? const Color(0xFF2C2C2E)
        : const Color(0xFFEAEAEE);
    final onSurface = isDark
        ? const Color(0xFFF2F2F7)
        : const Color(0xFF1C1C1E);
    final onSurfaceVariant = isDark
        ? const Color(0xFFAEAEB2)
        : const Color(0xFF5C5C60);
    final outlineVariant = isDark
        ? const Color(0xFF38383A)
        : const Color(0xFFE2E2E6);

    final scheme = baseScheme.copyWith(
      primary: effectiveAccent,
      onPrimary: _bestOnColor(effectiveAccent),
      surface: surface,
      onSurface: onSurface,
      onSurfaceVariant: onSurfaceVariant,
      surfaceContainerLowest: surfaceContainerLowest,
      surfaceContainerLow: surfaceContainerLow,
      surfaceContainer: surfaceContainer,
      surfaceContainerHigh: surfaceContainerHigh,
      outlineVariant: outlineVariant,
    );

    final base = ThemeData(colorScheme: scheme, useMaterial3: true);
    final buttonShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(6),
    );
    const buttonPadding = EdgeInsets.symmetric(horizontal: 12, vertical: 6);
    const buttonMinSize = Size(0, 30);

    return base.copyWith(
      scaffoldBackgroundColor: scheme.surfaceContainerLowest,
      dividerColor: scheme.outlineVariant,
      dividerTheme: DividerThemeData(
        thickness: 1,
        space: 1,
        color: scheme.outlineVariant,
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        margin: EdgeInsets.zero,
        color: isDark ? surfaceContainer : surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      dialogTheme: DialogThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(6),
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(6),
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: buttonMinSize,
          padding: buttonPadding,
          shape: buttonShape,
          visualDensity: VisualDensity.compact,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: buttonMinSize,
          padding: buttonPadding,
          shape: buttonShape,
          side: BorderSide(color: scheme.outlineVariant),
          visualDensity: VisualDensity.compact,
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: buttonMinSize,
          padding: buttonPadding,
          shape: buttonShape,
          visualDensity: VisualDensity.compact,
        ),
      ),
      textTheme: base.textTheme.copyWith(
        titleLarge: base.textTheme.titleLarge?.copyWith(
          fontSize: 22,
          height: 26 / 22,
          fontWeight: FontWeight.w600,
        ),
        titleMedium: base.textTheme.titleMedium?.copyWith(
          fontSize: 17,
          height: 22 / 17,
          fontWeight: FontWeight.w600,
        ),
        titleSmall: base.textTheme.titleSmall?.copyWith(
          fontSize: 15,
          height: 20 / 15,
          fontWeight: FontWeight.w600,
        ),
        bodyMedium: base.textTheme.bodyMedium?.copyWith(
          fontSize: 13,
          height: 16 / 13,
        ),
        bodySmall: base.textTheme.bodySmall?.copyWith(
          fontSize: 12,
          height: 15 / 12,
        ),
        labelSmall: base.textTheme.labelSmall?.copyWith(
          fontSize: 10,
          height: 13 / 10,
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
  static Color surfaceCard(BuildContext context) {
    final theme = Theme.of(context);
    return theme.brightness == Brightness.dark
        ? theme.colorScheme.surfaceContainer
        : theme.colorScheme.surfaceContainerLowest;
  }

  /// 侧栏背景（导航层材质）。
  static Color surfaceSidebar(BuildContext context) =>
      Theme.of(context).colorScheme.surfaceContainerLow;

  /// Selected lists keep semantic status colors readable against the surface.
  static Color selectedRowSurface(BuildContext context) =>
      Theme.of(context).colorScheme.surfaceContainerHigh;

  /// 无主题上下文时使用固定语义色。
  /// 页面用 [stateColorOf]，停止和未知取主题的 onSurfaceVariant。
  static Color stateColor(String state) {
    return switch (state) {
      'running' || 'started' || 'ready' => stateRunning,
      'starting' ||
      'stopping' ||
      'deleting' ||
      'restarting' ||
      'pending' ||
      'warning' ||
      'degraded' => stateTransition,
      // 失败色需 context；此处返回固定警示色仅供无 context 的映射测试。
      'failed' || 'error' || 'dead' => const Color(0xFFC62828),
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
      'restarting' ||
      'pending' ||
      'warning' ||
      'degraded' => dark ? _stateTransitionDark : stateTransition,
      'failed' || 'error' || 'dead' => stateFailed(context),
      'paused' || 'created' || 'exited' || _ => stateStopped(context),
    };
  }
}
