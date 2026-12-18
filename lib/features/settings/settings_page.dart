/// 设置页：通用偏好与内置 MCP 服务。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/menu_bar_controller.dart';
import '../../app/refresh_scope.dart';
import '../../mcp/tool_audit.dart';
import '../../services/app_constants.dart';
import '../../services/errors.dart';
import '../../services/project_service.dart';
import '../../services/resource_events.dart';
import '../../ui/colors.dart';
import '../../ui/components.dart';
import '../../ui/desktop_layout.dart';
import '../../ui/text.dart';
import '../system/readiness_controller.dart';
import 'mcp_settings_controller.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.mcp,
    required this.menuBar,
    this.readiness,
    this.layout,
    this.projects,
    this.selectDirectory,
    this.mcpFirst = false,
  });

  final McpSettingsController mcp;
  final MenuBarController menuBar;
  final ReadinessController? readiness;
  final DesktopLayout? layout;
  final ProjectService? projects;
  final Future<String?> Function()? selectDirectory;
  final bool mcpFirst;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final _scroll = ScrollController();

  @override
  void didUpdateWidget(covariant SettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mcpFirst != widget.mcpFirst && _scroll.hasClients) {
      _scroll.jumpTo(0);
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final general = _GeneralSection(
      key: const ValueKey('general'),
      menuBar: widget.menuBar,
      layout: widget.layout,
    );
    final mcpSection = _McpSection(key: const ValueKey('mcp'), mcp: widget.mcp);
    return LayoutBuilder(
      builder: (context, constraints) => SizedBox.expand(
        child: SingleChildScrollView(
          controller: _scroll,
          padding: EdgeInsets.all(constraints.maxWidth < 600 ? 16 : 24),
          child: Align(
            alignment: Alignment.topLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: FocusTraversalGroup(
                policy: WidgetOrderTraversalPolicy(),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      widget.mcpFirst ? 'MCP' : '设置',
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    const SizedBox(height: 24),
                    if (widget.mcpFirst) ...[
                      mcpSection,
                      const SizedBox(height: 24),
                    ],
                    general,
                    const SizedBox(height: 24),
                    if (widget.projects case final projects?) ...[
                      _ReclamationPolicySection(
                        key: const ValueKey('reclamation-policy'),
                        projects: projects,
                      ),
                      const SizedBox(height: 24),
                    ],
                    if (!widget.mcpFirst) ...[
                      mcpSection,
                      const SizedBox(height: 24),
                    ],
                    if (widget.readiness != null) ...[
                      const SectionCard(
                        title: 'Docker 连接',
                        child: Text(
                          '沿用当前 Docker context、DOCKER_HOST 与 TLS 配置。数据目录由所选引擎管理。',
                        ),
                      ),
                      const SizedBox(height: 24),
                    ],
                    const _AboutSection(),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GeneralSection extends StatelessWidget {
  const _GeneralSection({super.key, required this.menuBar, this.layout});

  final MenuBarController menuBar;
  final DesktopLayout? layout;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: menuBar,
      builder: (context, _) => SectionCard(
        title: '通用',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '外观',
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
            if (layout case final desktopLayout?) ...[
              const SizedBox(height: 8),
              ValueListenableBuilder<ThemeMode>(
                valueListenable: desktopLayout.themeMode,
                builder: (context, mode, _) => LayoutBuilder(
                  builder: (context, constraints) => SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        minWidth: constraints.maxWidth,
                      ),
                      child: SegmentedButton<ThemeMode>(
                        key: const Key('settings-theme-mode'),
                        segments: const [
                          ButtonSegment(
                            value: ThemeMode.system,
                            label: Text('跟随系统'),
                          ),
                          ButtonSegment(
                            value: ThemeMode.light,
                            label: Text('浅色'),
                          ),
                          ButtonSegment(
                            value: ThemeMode.dark,
                            label: Text('深色'),
                          ),
                        ],
                        selected: {mode},
                        onSelectionChanged: (selection) {
                          if (selection.isNotEmpty) {
                            desktopLayout.setThemeMode(selection.first);
                          }
                        },
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
            SwitchListTile(
              key: const Key('settings-menu-bar-visible'),
              contentPadding: EdgeInsets.zero,
              title: const Text('显示菜单栏图标'),
              subtitle: const Text('在 macOS 菜单栏显示运行状态和快捷操作'),
              value: menuBar.visible,
              onChanged: menuBar.savingPreferences
                  ? null
                  : (value) => unawaited(menuBar.setVisible(value)),
            ),
            const SizedBox(height: 16),
            Text(
              '行为',
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
            const SizedBox(height: 12),
            InputDecorator(
              key: const Key('settings-default-start-page'),
              decoration: const InputDecoration(
                labelText: '默认启动页',
                helperText: '下次启动主窗口时显示',
                helperMaxLines: 2,
                border: OutlineInputBorder(),
                isDense: true,
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  value: menuBar.defaultStartPage,
                  isExpanded: true,
                  isDense: true,
                  itemHeight: null,
                  items: [
                    for (final page in kDefaultStartPages)
                      DropdownMenuItem(value: page, child: Text(page)),
                  ],
                  onChanged: menuBar.savingPreferences
                      ? null
                      : (page) {
                          if (page != null) {
                            unawaited(menuBar.setDefaultStartPage(page));
                          }
                        },
                ),
              ),
            ),
            if (menuBar.savingPreferences)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text('正在保存偏好…'),
              ),
            if (menuBar.lastError case final message?)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: _SettingsError(message: message),
              ),
            const SizedBox(height: 12),
            Text(
              '关闭主窗口时会保留在 macOS 菜单栏运行；如需完全退出，请从菜单栏选择退出或按 ⌘Q。',
              key: const Key('settings-window-close-note'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: GcmColors.textSecondary(context),
              ),
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<String>(
              key: const Key('settings-language'),
              initialValue: 'zh',
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: '语言',
                helperText: '当前仅支持中文',
                helperMaxLines: 2,
                border: OutlineInputBorder(),
                isDense: true,
              ),
              items: const [
                DropdownMenuItem<String>(value: 'zh', child: Text('中文')),
              ],
              onChanged: null,
            ),
          ],
        ),
      ),
    );
  }
}

class _ReclamationPolicySection extends StatefulWidget {
  const _ReclamationPolicySection({super.key, required this.projects});

  final ProjectService projects;

  @override
  State<_ReclamationPolicySection> createState() =>
      _ReclamationPolicySectionState();
}

class _ReclamationPolicySectionState extends State<_ReclamationPolicySection>
    with AppRefreshSubscriber<_ReclamationPolicySection> {
  int _generation = 0;
  bool _loading = true;
  bool _busy = false;
  bool? _enabled;
  String? _error;

  @override
  Set<ResourceDomain> get refreshDomains => const {ResourceDomain.projects};

  @override
  void onAppRefresh(Set<ResourceDomain> domains) {
    if (_loading || _busy) return;
    unawaited(_loadPolicy());
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadPolicy(notify: false));
  }

  @override
  void didUpdateWidget(covariant _ReclamationPolicySection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.projects != widget.projects) {
      _enabled = null;
      unawaited(_loadPolicy(notify: false));
    }
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  Future<void> _loadPolicy({bool notify = true}) async {
    final generation = ++_generation;
    _loading = true;
    _error = null;
    if (notify && mounted) setState(() {});
    try {
      final paths = await widget.projects.registeredCleanupDirectories();
      if (!mounted || generation != _generation) return;
      final fallbackHome = Platform.environment['HOME'] ?? '/';
      final probes = <String>[
        ...paths,
        if (!paths.contains(fallbackHome)) fallbackHome,
      ];
      Object? lastError;
      for (final probe in probes) {
        if (probe.isEmpty) continue;
        try {
          final policy = await widget.projects.readDirectoryCleanupPolicy(
            probe,
          );
          if (!mounted || generation != _generation) return;
          setState(() {
            _enabled = policy.imageHistoryGlobalEnabled;
            _loading = false;
          });
          return;
        } on Object catch (error) {
          // 某个目录缺失或不可核实时尝试下一个候选。
          lastError = error;
        }
      }
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        _error = lastError == null
            ? '当前无法读取全局 A 级自动回收策略'
            : '读取全局 A 级自动回收策略失败：'
                  '${lastError is GcmException ? lastError.message : '$lastError'}';
      });
    } on Object catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _loading = false;
        _error =
            '读取全局 A 级自动回收策略失败：'
            '${error is GcmException ? error.message : '$error'}';
      });
    }
  }

  Future<void> _toggle(bool enabled) async {
    if (_busy || _loading) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.projects.setImageHistoryGlobalEnabled(enabled);
      if (!mounted) return;
      setState(() => _enabled = enabled);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _error =
            '更新全局 A 级自动回收失败：'
            '${error is GcmException ? error.message : '$error'}';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SectionCard(
      title: '资源回收',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            key: const Key('settings-global-auto-reclaim'),
            contentPadding: EdgeInsets.zero,
            title: const Text('全局 A 级自动回收'),
            subtitle: Text(
              _loading
                  ? '正在读取全局自动回收策略…'
                  : '自动清理已被新版本替换的旧镜像（全应用生效）。关闭后，尚未提交的回收停止。',
            ),
            value: _enabled ?? false,
            onChanged: _loading || _busy || _enabled == null
                ? null
                : (value) => unawaited(_toggle(value)),
          ),
          if (_busy)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '正在保存回收策略…',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: GcmColors.textSecondary(context),
                ),
              ),
            ),
          if (_error case final message?)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: _SettingsError(message: message)),
                  if (!_loading && !_busy && _enabled == null) ...[
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: () => unawaited(_loadPolicy()),
                      child: const Text('重试'),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _SettingsError extends StatelessWidget {
  const _SettingsError({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Text(
      message,
      style: Theme.of(context).textTheme.bodySmall
          ?.copyWith(color: GcmColors.stateFailed(context)),
    ),
  );
}

class _McpSection extends StatelessWidget {
  const _McpSection({super.key, required this.mcp});

  final McpSettingsController mcp;

  static const String _stdioProxyPath =
      '/Applications/Ghost Container Manager.app/Contents/MacOS/gcm-mcp-proxy';

  static String get _endpointFilePath {
    final home = Platform.environment['HOME'] ?? '';
    return '${home.isEmpty ? '~' : home}/Library/Application Support/'
        '$applicationBundleId/mcp-endpoint.json';
  }

  static String _claudeConfigSnippet(String endpoint) {
    return const JsonEncoder.withIndent('  ').convert(<String, Object?>{
      'mcpServers': <String, Object?>{
        'ghost-container-manager': <String, Object?>{
          'type': 'http',
          'url': endpoint,
        },
      },
    });
  }

  static String _codexConfigSnippet(String endpoint) {
    return '[mcp_servers.ghost-container-manager]\n'
        'url = ${jsonEncode(endpoint)}';
  }

  Future<void> _copyText(BuildContext context, String text) async {
    await Clipboard.setData(ClipboardData(text: text));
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
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: mcp,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionCard(
            title: 'MCP 服务',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('启用内置 MCP server'),
                  subtitle: const Text('HTTP（仅 127.0.0.1）+ stdio 瘦代理'),
                  value: mcp.enabled,
                  onChanged: mcp.busy ? null : mcp.setEnabled,
                ),
                const SizedBox(height: 8),
                _PortField(mcp: mcp, port: mcp.boundPort ?? mcp.port),
                const SizedBox(height: 12),
                Row(
                  children: [
                    StateDot(state: mcp.running ? 'running' : 'stopped'),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        mcp.running ? '运行中' : (mcp.enabled ? '未运行' : '已停用'),
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
                if (mcp.running) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Tooltip(
                        message: mcp.endpoint,
                        child: CopyValue(value: mcp.endpoint),
                      ),
                      OutlinedButton.icon(
                        key: const Key('mcp-copy-endpoint'),
                        onPressed: () => _copyText(context, mcp.endpoint),
                        icon: const Icon(Icons.link, size: 14),
                        label: const Text('复制端点 URL'),
                      ),
                      OutlinedButton.icon(
                        key: const Key('mcp-copy-config'),
                        onPressed: () => _copyText(
                          context,
                          _claudeConfigSnippet(mcp.endpoint),
                        ),
                        icon: const Icon(Icons.code, size: 14),
                        label: const Text('复制 Claude JSON'),
                      ),
                      OutlinedButton.icon(
                        key: const Key('mcp-copy-codex-config'),
                        onPressed: () => _copyText(
                          context,
                          _codexConfigSnippet(mcp.endpoint),
                        ),
                        icon: const Icon(Icons.code, size: 14),
                        label: const Text('复制 Codex TOML'),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 12),
                Text(
                  'stdio 瘦代理 (gcm-mcp-proxy)',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: GcmColors.textSecondary(context),
                  ),
                ),
                const SizedBox(height: 2),
                const Tooltip(
                  message: _stdioProxyPath,
                  child: CopyValue(value: _stdioProxyPath),
                ),
                const SizedBox(height: 8),
                Text(
                  '端点发现文件 (mcp-endpoint.json)',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: GcmColors.textSecondary(context),
                  ),
                ),
                const SizedBox(height: 2),
                Tooltip(
                  message: _endpointFilePath,
                  child: CopyValue(value: _endpointFilePath),
                ),
                if (mcp.busy) const Text('正在应用 MCP 设置…'),
                if (mcp.lastError case final message?) ...[
                  const SizedBox(height: 8),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.error_outline,
                        size: 16,
                        color: GcmColors.stateFailed(context),
                      ),
                      const SizedBox(width: 6),
                      Expanded(child: _SettingsError(message: message)),
                      if (mcp.enabled && !mcp.running && !mcp.busy) ...[
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: () => unawaited(mcp.setEnabled(true)),
                          child: const Text('重试启动'),
                        ),
                      ],
                    ],
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),
          SectionCard(
            title: '最近调用',
            child: mcp.recentCalls.isEmpty
                ? Text('暂无 MCP 调用记录', style: theme.textTheme.bodySmall)
                : _RecentCallsList(records: mcp.recentCalls),
          ),
        ],
      ),
    );
  }
}

/// 最近 MCP 调用简表（issue #16）：工具名、时间、成败与耗时。
/// 数据来自 [McpToolAuditor]，有界（默认 20 条），不记录参数与结果。
class _RecentCallsList extends StatelessWidget {
  const _RecentCallsList({required this.records});

  final List<McpCallRecord> records;

  static String _two(int v) => v.toString().padLeft(2, '0');

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mono = monoTextStyle(context)
        ?.copyWith(fontSize: theme.textTheme.bodySmall?.fontSize);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final record in records)
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 32),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Tooltip(
                    message: record.succeeded ? '成功' : '失败',
                    child: Icon(
                      record.succeeded
                          ? Icons.check_circle_outline
                          : Icons.error_outline,
                      size: 16,
                      color: GcmColors.stateColorOf(
                        context,
                        record.succeeded ? 'running' : 'failed',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        Tooltip(
                          message: record.tool,
                          child: Text(record.tool, style: mono),
                        ),
                        Text(
                          '${_two(record.startedAt.hour)}:'
                          '${_two(record.startedAt.minute)}:'
                          '${_two(record.startedAt.second)}',
                          style: theme.textTheme.bodySmall,
                        ),
                        Text(
                          '${record.duration.inMilliseconds}ms',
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
      ],
    );
  }
}

class _PortField extends StatefulWidget {
  const _PortField({required this.mcp, required this.port});

  final McpSettingsController mcp;
  final int port;

  @override
  State<_PortField> createState() => _PortFieldState();
}

class _PortFieldState extends State<_PortField> {
  late final TextEditingController _controller = TextEditingController(
    text: '${widget.port}',
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String? _validationError;

  @override
  void didUpdateWidget(covariant _PortField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.port != widget.port) {
      _controller.text = '${widget.port}';
      _validationError = null;
    }
  }

  Future<void> _submit() async {
    if (!widget.mcp.enabled || widget.mcp.busy) return;
    final value = int.tryParse(_controller.text);
    if (value == null || value < 1 || value > 65535) {
      setState(() => _validationError = '请输入 1–65535 之间的端口');
      return;
    }
    setState(() => _validationError = null);
    final mcp = widget.mcp;
    await mcp.setPort(value);
    if (mounted && mcp.lastError == null) {
      _controller.text = '${mcp.boundPort ?? mcp.port}';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.start,
      children: [
        SizedBox(
          width: 220,
          child: TextField(
            decoration: InputDecoration(
              labelText: '端口',
              errorText: _validationError,
              errorMaxLines: 3,
              border: const OutlineInputBorder(),
              isDense: true,
            ),
            keyboardType: TextInputType.number,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            controller: _controller,
            enabled: widget.mcp.enabled,
            readOnly: widget.mcp.busy,
            onChanged: (_) {
              if (_validationError != null) {
                setState(() => _validationError = null);
              }
            },
            onEditingComplete:
                () {}, // Keep focus so a failed edit can be corrected.
            onSubmitted: (_) => unawaited(_submit()),
          ),
        ),
        OutlinedButton(
          onPressed: widget.mcp.enabled && !widget.mcp.busy
              ? () => unawaited(_submit())
              : null,
          child: const Text('应用端口'),
        ),
      ],
    );
  }
}

class _AboutSection extends StatelessWidget {
  const _AboutSection();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SectionCard(
      title: '关于',
      child: Text(
        '$applicationDisplayName '
        '${gcmAppVersion == 'dev' ? '开发版' : gcmAppVersion}',
        style: theme.textTheme.bodySmall,
      ),
    );
  }
}
