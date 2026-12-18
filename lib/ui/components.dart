/// lib/ui/ 共享组件（docs/design.md §5）。API 小而稳，P1 详情页重做复用。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'colors.dart';
import 'text.dart';

/// 语义卡片：标题 + 内容区 + 可选操作行。
class SectionCard extends StatelessWidget {
  const SectionCard({
    super.key,
    required this.title,
    required this.child,
    this.actions,
  });

  final String title;
  final Widget child;

  /// 标题行右侧的操作按钮（可选）。
  final List<Widget>? actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasActions = actions != null && actions!.isNotEmpty;
    final largeText = MediaQuery.textScalerOf(context).scale(1) >= 1.5;
    final titleText = Tooltip(
      message: title,
      child: Text(
        title,
        style: theme.textTheme.titleSmall,
        maxLines: largeText ? 2 : 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
    return Card(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: GcmColors.surfaceCard(context),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!hasActions)
              titleText
            else
              LayoutBuilder(
                builder: (context, constraints) {
                  if (largeText || constraints.maxWidth < 340) {
                    return Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        titleText,
                        Wrap(
                          spacing: 4,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: actions!,
                        ),
                      ],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: titleText),
                      const SizedBox(width: 8),
                      ...?actions,
                    ],
                  );
                },
              ),
            const SizedBox(height: 12),
            child,
          ],
        ),
      ),
    );
  }
}

/// 标识值 + 悬浮 Copy 按钮 + 复制反馈。等宽字体，长值省略后可复制全文。
class CopyValue extends StatelessWidget {
  const CopyValue({super.key, required this.value, this.display});

  /// 复制到剪贴板的完整值。
  final String value;

  /// 显示文本（省略/截断版）；缺省显示 [value]。
  final String? display;

  Future<void> _copy(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('已复制'), duration: Duration(seconds: 1)),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            display ?? value,
            style: monoTextStyle(context),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 4),
        Tooltip(
          message: '复制',
          child: InkWell(
            key: Key('copy-value-$value'),
            onTap: () => _copy(context),
            borderRadius: BorderRadius.circular(4),
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(
                Icons.copy,
                size: 14,
                color: GcmColors.textSecondary(context),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 敏感值（环境变量等）默认打码 ⦿⦿⦿ + Show/Copy 切换。
class MaskedValue extends StatefulWidget {
  const MaskedValue({super.key, required this.value});

  final String value;

  @override
  State<MaskedValue> createState() => _MaskedValueState();
}

class _MaskedValueState extends State<MaskedValue> {
  bool _shown = false;

  @override
  void didUpdateWidget(covariant MaskedValue oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value && _shown) {
      _shown = false;
    }
  }

  Future<void> _copy(BuildContext context) async {
    await Clipboard.setData(ClipboardData(text: widget.value));
    if (context.mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('已复制'), duration: Duration(seconds: 1)),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            _shown ? widget.value : '⦿⦿⦿⦿⦿⦿',
            style: monoTextStyle(context),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 4),
        Tooltip(
          message: _shown ? '隐藏' : '显示',
          child: InkWell(
            key: const Key('masked-toggle'),
            onTap: () => setState(() => _shown = !_shown),
            borderRadius: BorderRadius.circular(4),
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(
                _shown ? Icons.visibility_off : Icons.visibility,
                size: 14,
                color: GcmColors.textSecondary(context),
              ),
            ),
          ),
        ),
        const SizedBox(width: 2),
        Tooltip(
          message: '复制',
          child: InkWell(
            key: const Key('masked-copy'),
            onTap: () => _copy(context),
            borderRadius: BorderRadius.circular(4),
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: Icon(
                Icons.copy,
                size: 14,
                color: GcmColors.textSecondary(context),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 状态点：语义色圆点（配文字标签使用，不单独传达状态）。
class StateDot extends StatelessWidget {
  const StateDot({super.key, required this.state, this.size = 10, this.label});

  /// 状态字符串（running/stopping/failed/…），经 GcmColors 映射。
  final String state;
  final double size;
  final String? label;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: label ?? state,
      child: Container(
        key: const Key('state-dot'),
        width: size,
        height: size,
        decoration: BoxDecoration(
          color: GcmColors.stateColorOf(context, state),
          shape: BoxShape.circle,
        ),
      ),
    );
  }
}

/// 侧栏分组标题（工作/资源/系统）。
class SidebarSection extends StatelessWidget {
  const SidebarSection({super.key, required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
      child: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: GcmColors.textSecondary(context),
          fontWeight: FontWeight.w600,
          letterSpacing: 0.4,
        ),
      ),
    );
  }
}

/// 侧栏计数徽章（如容器运行中数）。
class CountBadge extends StatelessWidget {
  const CountBadge({
    super.key,
    required this.count,
    this.tone,
    this.foreground,
  });

  final int count;

  /// 徽章底色；缺省用强调色容器。
  final Color? tone;

  /// 徽章文字色；缺省按底色匹配高对比度语义前景色。
  final Color? foreground;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final background = tone ?? theme.colorScheme.secondaryContainer;
    final textColor =
        foreground ??
        (tone == theme.colorScheme.errorContainer
            ? theme.colorScheme.onErrorContainer
            : theme.colorScheme.onSecondaryContainer);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        '$count',
        style: theme.textTheme.labelSmall?.copyWith(
          color: textColor,
          fontWeight: FontWeight.w600,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}
