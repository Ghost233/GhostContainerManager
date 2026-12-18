import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';

import '../../services/container_models.dart';
import '../../ui/colors.dart';

/// 将统计样本转换为以 Unix 毫秒为 x 轴的图表点。
List<FlSpot> statsChartSpots(
  Iterable<ContainerStatsSample> samples,
  double? Function(ContainerStatsSample sample) value,
) {
  final spots = <FlSpot>[];
  for (final sample in samples) {
    final y = value(sample);
    if (y == null || !y.isFinite) continue;
    spots.add(
      FlSpot(
        sample.timestamp.millisecondsSinceEpoch.toDouble(),
        y < 0 ? 0.0 : y,
      ),
    );
  }
  return spots;
}

/// 返回 `[now - window, now]` 内的样本，保持原有时间顺序。
List<ContainerStatsSample> statsSamplesInWindow(
  Iterable<ContainerStatsSample> samples, {
  required DateTime now,
  required Duration window,
}) {
  final cutoff = now.subtract(window);
  return samples
      .where(
        (sample) =>
            !sample.timestamp.isBefore(cutoff) &&
            !sample.timestamp.isAfter(now),
      )
      .toList(growable: false);
}

/// 将超过三个默认 2 秒采样周期的空段拆成独立折线。
List<List<FlSpot>> splitStatsChartSpots(
  List<FlSpot> spots, {
  Duration maxGap = const Duration(seconds: 6),
}) {
  if (spots.isEmpty) return const [];
  final segments = <List<FlSpot>>[];
  var current = <FlSpot>[spots.first];
  for (final spot in spots.skip(1)) {
    final gap = spot.x - current.last.x;
    if (gap > maxGap.inMilliseconds) {
      segments.add(current);
      current = <FlSpot>[];
    }
    current.add(spot);
  }
  segments.add(current);
  return segments;
}

/// Theme-derived series colors for container resource charts (no raw colors).
class StatsChartPalette {
  const StatsChartPalette({
    required this.cpu,
    required this.memory,
    required this.networkRx,
    required this.networkTx,
    required this.diskRead,
    required this.diskWrite,
    required this.grid,
    required this.axisLabel,
  });

  factory StatsChartPalette.of(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return StatsChartPalette(
      cpu: GcmColors.stateColorOf(context, 'running'),
      memory: scheme.primary,
      networkRx: GcmColors.stateColorOf(context, 'starting'),
      networkTx: scheme.secondary,
      diskRead: GcmColors.stateFailed(context),
      diskWrite: scheme.tertiary,
      grid: scheme.outlineVariant.withValues(alpha: 0.45),
      axisLabel: GcmColors.textSecondary(context),
    );
  }

  final Color cpu;
  final Color memory;
  final Color networkRx;
  final Color networkTx;
  final Color diskRead;
  final Color diskWrite;
  final Color grid;
  final Color axisLabel;
}

/// Single named line series plotted inside [StatsChartPanel].
class StatsChartSeries {
  const StatsChartSeries({
    required this.label,
    required this.current,
    required this.spots,
    required this.color,
    this.fillArea = false,
  });

  final String label;
  final String current;
  final List<FlSpot> spots;
  final Color color;
  final bool fillArea;
}

/// Single resource chart card with theme colors, legend, Y-axis and time ticks.
class StatsChartPanel extends StatelessWidget {
  const StatsChartPanel({
    super.key,
    required this.title,
    required this.current,
    required this.series,
    required this.cutoff,
    required this.end,
    required this.formatY,
  });

  final String title;
  final String current;
  final List<StatsChartSeries> series;
  final DateTime cutoff;
  final DateTime end;
  final String Function(double value) formatY;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = StatsChartPalette.of(context);
    final bars = <LineChartBarData>[];
    var maxY = 0.0;
    for (final item in series) {
      final cleanSpots = item.spots
          .where((spot) => spot.x.isFinite && spot.y.isFinite)
          .map((spot) => spot.y < 0 ? FlSpot(spot.x, 0.0) : spot)
          .toList(growable: false);
      for (final segment in splitStatsChartSpots(cleanSpots)) {
        if (segment.length < 2) continue;
        for (final spot in segment) {
          if (spot.y > maxY) maxY = spot.y;
        }
        bars.add(
          LineChartBarData(
            spots: segment,
            isCurved: true,
            preventCurveOverShooting: true,
            color: item.color,
            barWidth: 2,
            dotData: const FlDotData(show: false),
            belowBarData: BarAreaData(
              show: item.fillArea,
              color: item.color.withValues(alpha: 0.12),
            ),
          ),
        );
      }
    }
    final scaledMaxY = maxY * 1.15;
    final chartMaxY = !maxY.isFinite || maxY <= 0
        ? 1.0
        : (scaledMaxY.isFinite ? scaledMaxY : maxY);
    final yInterval = chartMaxY / 2;
    final window = end.difference(cutoff);
    final tickInterval = window == const Duration(minutes: 5)
        ? const Duration(minutes: 2)
        : const Duration(minutes: 5);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              title,
              style: theme.textTheme.labelSmall?.copyWith(
                color: palette.axisLabel,
              ),
            ),
            Text(current, style: theme.textTheme.titleMedium),
          ],
        ),
        if (series.length > 1) ...[
          const SizedBox(height: 4),
          Wrap(
            spacing: 12,
            runSpacing: 2,
            children: [
              for (final item in series)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: item.color,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '${item.label} ${item.current}',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: palette.axisLabel,
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ],
        const SizedBox(height: 8),
        SizedBox(
          height: 92,
          child: bars.isEmpty
              ? Center(
                  child: Text(
                    '数据不足',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: palette.axisLabel,
                    ),
                  ),
                )
              : LineChart(
                  LineChartData(
                    minX: cutoff.millisecondsSinceEpoch.toDouble(),
                    maxX: end.millisecondsSinceEpoch.toDouble(),
                    minY: 0,
                    maxY: chartMaxY,
                    gridData: FlGridData(
                      show: true,
                      drawVerticalLine: false,
                      horizontalInterval: yInterval,
                      getDrawingHorizontalLine: (_) =>
                          FlLine(color: palette.grid, strokeWidth: 1),
                    ),
                    titlesData: FlTitlesData(
                      show: true,
                      topTitles: const AxisTitles(
                        sideTitles: SideTitles(showTitles: false),
                      ),
                      rightTitles: const AxisTitles(
                        sideTitles: SideTitles(showTitles: false),
                      ),
                      leftTitles: AxisTitles(
                        sideTitles: SideTitles(
                          showTitles: true,
                          reservedSize: 48,
                          interval: yInterval,
                          getTitlesWidget: (value, meta) {
                            if (value < 0 || value > chartMaxY * 0.99) {
                              return const SizedBox.shrink();
                            }
                            return SideTitleWidget(
                              meta: meta,
                              space: 4,
                              child: Text(
                                formatY(value),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: palette.axisLabel,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                      bottomTitles: AxisTitles(
                        sideTitles: SideTitles(
                          showTitles: true,
                          reservedSize: 22,
                          interval: tickInterval.inMilliseconds.toDouble(),
                          getTitlesWidget: (value, meta) => SideTitleWidget(
                            meta: meta,
                            space: 4,
                            child: Text(
                              formatStatsTimeTick(value),
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: palette.axisLabel,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    borderData: FlBorderData(show: false),
                    lineTouchData: const LineTouchData(enabled: false),
                    lineBarsData: bars,
                  ),
                ),
        ),
      ],
    );
  }
}

/// Formats a Unix-millisecond chart tick as `HH:mm`.
String formatStatsTimeTick(double milliseconds) {
  if (!milliseconds.isFinite) return '';
  final time = DateTime.fromMillisecondsSinceEpoch(milliseconds.toInt());
  final hour = time.hour.toString().padLeft(2, '0');
  final minute = time.minute.toString().padLeft(2, '0');
  return '$hour:$minute';
}
