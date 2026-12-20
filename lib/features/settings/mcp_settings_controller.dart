/// Settings-side controller for the in-app MCP server block
/// (issue #16 验收 4；ui-ia.md D9）。
///
/// Owns the [GcmMcpServer] lifecycle (start/stop/restart on port change) and
/// exposes presentation state for the settings page. The server instance is
/// created lazily so a port edit takes effect on the next start.
///
/// 注意：「最近 MCP 调用简表」的数据由 [GcmMcpServer.auditor] 记录，本控制器
/// 只暴露只读快照并在有新调用时 notifyListeners。
library;

// Public named parameters keep their names; the initializing-formals lint
// cannot apply to private fields (same pattern as mcp_server.dart).
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../mcp/mcp_server.dart';
import '../../mcp/tool_audit.dart';
import '../../services/app_constants.dart';
import '../../services/compose_service.dart';
import '../../services/container_service.dart';
import '../../services/image_service.dart';
import '../../services/kubernetes_service.dart';
import '../../services/mount_service.dart';
import '../../services/network_service.dart';
import '../../services/project_service.dart';
import '../../services/registry_service.dart';
import '../../services/system_service.dart';

class McpSettingsController extends ChangeNotifier {
  McpSettingsController({
    required SystemService systemService,
    required ContainerService containerService,
    ImageService? imageService,
    MountService? mountService,
    NetworkService? networkService,
    ComposeService? composeService,
    ProjectService? projectService,
    RegistryService? registryService,
    KubernetesService? kubernetesService,
    McpToolAuditor? auditor,
    File? settingsFile,
    File? endpointFile,
    this.onMutation,
  }) : _systemService = systemService,
       _containerService = containerService,
       _imageService = imageService,
       _mountService = mountService,
       _networkService = networkService,
       _composeService = composeService,
       _projectService = projectService,
       _registryService = registryService,
       _kubernetesService = kubernetesService,
       _auditor = auditor ?? McpToolAuditor(),
       _ownsAuditor = auditor == null,
       _settingsFile =
           settingsFile ?? _defaultAppSupportFile('mcp-settings.json'),
       _endpointFile =
           endpointFile ?? _defaultAppSupportFile('mcp-endpoint.json') {
    _loadSettings();
    _auditorSub = _auditor.changes.listen((_) {
      if (!_disposed) notifyListeners();
    });
  }

  static File? _defaultAppSupportFile(String fileName) {
    if (Platform.environment['FLUTTER_TEST'] == 'true') return null;
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return null;
    return File(
      '$home/Library/Application Support/com.ghost233.ghostcontainermanager/$fileName',
    );
  }

  final SystemService _systemService;
  final ContainerService _containerService;
  final ImageService? _imageService;
  final MountService? _mountService;
  final NetworkService? _networkService;
  final ComposeService? _composeService;
  final ProjectService? _projectService;
  final RegistryService? _registryService;
  final KubernetesService? _kubernetesService;
  final McpToolAuditor _auditor;

  /// 缺省自建 auditor 时由本控制器负责释放（E04）。
  final bool _ownsAuditor;
  final File? _settingsFile;
  final File? _endpointFile;
  final void Function(String domain)? onMutation;
  StreamSubscription<void>? _auditorSub;
  bool _disposed = false;
  GcmMcpServer? _server;

  /// 开关状态（MCP-first：默认开启）。
  bool enabled = true;

  /// 监听端口（issue #16：默认 35731）。
  int port = GcmMcpServer.defaultPort;

  bool get running => _server?.running ?? false;

  /// 实际绑定端口（启动后有效）。
  int? get boundPort => _server?.boundPort;

  /// 最近一次启动/停止失败原因。
  String? lastError;

  /// Newest-first call history (bounded by [McpToolAuditor.capacity]).
  List<McpCallRecord> get recentCalls => _auditor.records;

  String get endpoint => 'http://127.0.0.1:${boundPort ?? port}/mcp';

  bool _busy = false;
  bool get busy => _busy;
  Future<void>? _syncFuture;

  /// 同步监听状态。应用启动和 Launcher 的并发请求共用同一轮同步。
  Future<void> sync() => _syncFuture ??=
      _run(enabled ? '启动' : '停止', () async {
        if (enabled) {
          if (!running) await _start(port);
        } else {
          await _stop();
        }
      }).whenComplete(() {
        _syncFuture = null;
      });

  /// Launcher 启动请求需要得到真实的监听结果。
  Future<void> ensureRunning() async {
    if (!enabled) {
      throw StateError('GCM 设置中的 MCP 服务已关闭');
    }
    await sync();
    if (!running || lastError != null) {
      throw StateError(lastError ?? 'GCM MCP 服务尚未开始监听');
    }
  }

  Future<void> setEnabled(bool value) async {
    if (_busy || _disposed || enabled == value) return;
    final previous = enabled;
    enabled = value;
    try {
      _persistSettings();
    } catch (error) {
      enabled = previous;
      lastError = 'MCP server 保存设置失败：$error';
      if (!_disposed) notifyListeners();
      return;
    }
    await sync();
  }

  Future<void> setPort(int value) async {
    if (_busy || _disposed) return;
    if (value < 1 || value > 65535) {
      lastError = 'MCP server 端口无效：$value（须为 1–65535）';
      notifyListeners();
      return;
    }
    final bind = enabled && (running || lastError != null);
    await _run('启动', () async {
      if (bind && value != boundPort) {
        await _start(value);
      } else {
        port = value;
      }
      _persistSettings();
    });
  }

  Future<void> _run(String action, Future<void> Function() operation) async {
    if (_busy || _disposed) return;
    _busy = true;
    lastError = null;
    notifyListeners();
    try {
      await operation();
    } catch (error) {
      lastError = 'MCP server $action失败：$error';
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _start(int requestedPort) async {
    final server = GcmMcpServer(
      systemService: _systemService,
      containerService: _containerService,
      imageService: _imageService,
      mountService: _mountService,
      networkService: _networkService,
      composeService: _composeService,
      projectService: _projectService,
      registryService: _registryService,
      kubernetesService: _kubernetesService,
      port: requestedPort,
      auditor: _auditor,
      onMutation: onMutation,
    );
    // Bind the replacement first so a conflict keeps existing sessions live.
    await server.start();
    if (_disposed) {
      await server.stop();
      return;
    }
    final previous = _server;
    _server = server;
    port = requestedPort;
    try {
      _writeEndpointFile(server.boundPort);
    } finally {
      await previous?.stop();
    }
  }

  Future<void> _stop() async {
    final server = _server;
    _server = null;
    _deleteEndpointFileIfOwned();
    await server?.stop();
  }

  void _loadSettings() {
    final file = _settingsFile;
    if (file == null || !file.existsSync()) return;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return;
      final savedEnabled = decoded['enabled'];
      if (savedEnabled is bool) enabled = savedEnabled;
      final savedPort = decoded['port'];
      if (savedPort is int && savedPort >= 1 && savedPort <= 65535) {
        port = savedPort;
      }
    } on Object {
      // Ignore corrupt settings file and keep safe defaults.
    }
  }

  void _persistSettings() {
    final file = _settingsFile;
    if (file == null) return;
    _writeFileAtomic(
      file,
      jsonEncode(<String, Object?>{'enabled': enabled, 'port': port}),
    );
  }

  void _writeEndpointFile(int actualPort) {
    final file = _endpointFile;
    if (file == null) return;
    _writeFileAtomic(
      file,
      jsonEncode(<String, Object?>{
        'url': 'http://127.0.0.1:$actualPort/mcp',
        'port': actualPort,
        'pid': pid,
        'version': gcmAppVersion,
      }),
    );
  }

  void _deleteEndpointFileIfOwned() {
    final file = _endpointFile;
    if (file == null || !file.existsSync()) return;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is Map && decoded['pid'] == pid) {
        file.deleteSync();
      }
    } on Object {
      // Best-effort cleanup; ignore concurrent deletion or corrupt JSON.
    }
  }

  void _writeFileAtomic(File target, String contents) {
    target.parent.createSync(recursive: true);
    final temp = File(
      '${target.path}.tmp.$pid.${DateTime.now().microsecondsSinceEpoch}',
    );
    var renamed = false;
    try {
      temp.writeAsStringSync(contents, flush: true);
      temp.renameSync(target.path);
      renamed = true;
    } finally {
      if (!renamed) {
        try {
          if (temp.existsSync()) temp.deleteSync();
        } on Object {
          // Best-effort cleanup of temp file when write or rename fails.
        }
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _deleteEndpointFileIfOwned();
    unawaited(
      _stop().catchError((Object error) {
        debugPrint('MCP server 停止失败：$error');
      }),
    );
    unawaited(_auditorSub?.cancel());
    _auditorSub = null;
    if (_ownsAuditor) unawaited(_auditor.dispose());
    super.dispose();
  }
}
