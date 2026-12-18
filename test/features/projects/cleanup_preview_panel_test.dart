import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/features/projects/cleanup_approval_bar.dart';
import 'package:ghost_container_manager/features/projects/cleanup_candidate_list.dart';
import 'package:ghost_container_manager/features/projects/cleanup_labels.dart';
import 'package:ghost_container_manager/features/projects/cleanup_preview_panel.dart';
import 'package:ghost_container_manager/features/projects/cleanup_result_view.dart';
import 'package:ghost_container_manager/features/projects/directory_build_images_tab.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_deletion_audit.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/project_build_log_store.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';
import 'package:ghost_container_manager/services/project_service.dart';

Future<void> _pumpTransition(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
}

Future<void> _setSurface(WidgetTester tester, Size size) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
}

class _FakeBuildLogStore implements ProjectBuildLogStore {
  final Map<String, String> logs = {};

  @override
  Future<String?> readLatest({
    required String project,
    required String imageName,
  }) async => logs['$project/$imageName'];

  @override
  Future<String> write({
    required String project,
    required String imageName,
    required String dockerfile,
    required String stage,
    required String reason,
    required String logTail,
  }) async => '/tmp/$project-$imageName.log';
}

class _FakeImageService implements ImageService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  final List<({String reference, String? expectedImageId, String? project})>
  deletions = [];

  @override
  Future<ImageDeletionAuditStatus?> delete(
    String reference, {
    String? expectedImageId,
    String? expectedProject,
    String? project,
    ImageDeletionSource source = ImageDeletionSource.service,
  }) async {
    deletions.add((
      reference: reference,
      expectedImageId: expectedImageId,
      project: project,
    ));
    return null;
  }
}

class _CleanupPanelService implements ProjectService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  final _FakeBuildLogStore _logStore = _FakeBuildLogStore();

  @override
  ProjectBuildLogStore get buildLogStore => _logStore;

  List<String> registeredDirectories = const ['/workspace/demo'];
  final List<({String path, CleanupPreviewMode mode})> previewCalls = [];
  Future<Map<String, Object?>> Function(String path, CleanupPreviewMode mode)?
  onPreview;
  Future<Map<String, Object?>> Function(String path)? onPlanDeep;
  Future<Map<String, Object?>> Function(String path)? onPlanRetained;
  Future<Map<String, Object?>> Function(String path)? onPlanWorkspaceRelease;
  Future<List<Map<String, Object?>>> Function(List<String> paths)? onPlanBatch;
  Future<ProjectBuildResult> Function(String? path, String name)? onBuild;
  Future<Map<String, Object?>> Function({
    required String? path,
    required String planId,
    required List<String> approved,
    required String? confirmedVolume,
    required RetainedCleanupSource source,
  })?
  onExecute;
  Future<ProjectDetails> Function(String? path)? onGetProject;
  final List<({String? path, String name, bool deleteLocal, String? digest})>
  publishCalls = [];

  @override
  Future<List<String>> registeredCleanupDirectories() async =>
      registeredDirectories;

  @override
  Future<Map<String, Object?>> previewDirectoryCleanup({
    required String path,
    required CleanupPreviewMode mode,
    KubernetesService? kubernetes,
  }) async {
    previewCalls.add((path: path, mode: mode));
    return onPreview!(path, mode);
  }

  @override
  Future<Map<String, Object?>> planDeepCleanup({
    required String path,
    KubernetesService? kubernetes,
  }) async => onPlanDeep!(path);

  @override
  Future<Map<String, Object?>> planRetainedContainerCleanup(
    String path,
  ) async => onPlanRetained!(path);

  @override
  Future<Map<String, Object?>> planWorkspaceRelease({
    required String path,
    KubernetesService? kubernetes,
    bool preauthorized = false,
  }) async => onPlanWorkspaceRelease!(path);

  @override
  Future<List<Map<String, Object?>>> planCleanupHistoryBatch(
    List<String> paths,
  ) async => onPlanBatch!(paths);

  @override
  Future<ProjectBuildResult> buildProject({
    String? project,
    String? path,
    required String name,
    String? dockerfile,
    String? context,
    Map<String, String> buildArgs = const <String, String>{},
    bool skipTests = true,
    List<String>? testCommand,
    bool noCache = false,
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) async => onBuild!(path, name);

  @override
  Future<Map<String, Object?>> executeProjectCleanup({
    String? project,
    String? path,
    required String planId,
    required List<String> approved,
    String? confirmedVolume,
    RetainedCleanupSource source = RetainedCleanupSource.manual,
    bool preauthorized = false,
  }) async => onExecute!(
    path: path,
    planId: planId,
    approved: approved,
    confirmedVolume: confirmedVolume,
    source: source,
  );

  @override
  Future<ProjectDetails> getProject({String? project, String? path}) async =>
      onGetProject!(path);

  @override
  Future<ProjectPublishResult> publishProject({
    String? project,
    String? path,
    required String name,
    bool deleteLocal = false,
    String? expectedImageId,
    void Function(String line)? onProgress,
    Stream<void>? cancellation,
  }) async {
    publishCalls.add((
      path: path,
      name: name,
      deleteLocal: deleteLocal,
      digest: expectedImageId,
    ));
    onProgress?.call('pushed $name');
    return ProjectPublishResult(project: project ?? 'demo', pushed: const []);
  }
}

void main() {
  group('CleanupPreviewPanel & CleanupCandidateDetailPane', () {
    testWidgets(
      'autoLoad loads preview, notifies busy transitions, shows A-level vs protected/blocked items and detail pane',
      (tester) async {
        await _setSurface(tester, const Size(1120, 760));
        final completer = Completer<Map<String, Object?>>();
        final busyEvents = <bool>[];
        final service = _CleanupPanelService()
          ..onPreview = (path, mode) => completer.future;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: CleanupPreviewPanel(
                service: service,
                initialDirectory: '/workspace/demo',
                autoLoad: true,
                lockDirectory: true,
                showPolicyButton: false,
                showRecordsButton: false,
                onBusyChanged: busyEvents.add,
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        expect(busyEvents, [true]);
        expect(service.previewCalls, [
          (path: '/workspace/demo', mode: CleanupPreviewMode.history),
        ]);

        completer.complete({
          'path': '/workspace/demo',
          'directoryStatus': 'identityUnverified',
          'candidates': [
            {
              'id': 'img-old',
              'kind': 'image',
              'reference': 'demo-old:latest',
              'identity': 'sha256:${'1' * 12}',
              'action': 'deleteImage',
              'reason': 'verifiedReplacement',
            },
          ],
          'confirmationRequired': [
            {
              'id': 'ctr-a',
              'kind': 'container',
              'reference': 'demo-task-old',
              'identity': 'cid-a-123',
              'action': 'removeStoppedContainer',
              'reason': 'replacementUnverified',
            },
          ],
          'retained': [
            {
              'id': 'vol-protected',
              'kind': 'volume',
              'reference': 'demo-pgdata',
              'identity': 'vol-native-1',
              'reason': 'persistentData',
              'reasons': ['dependency'],
              'dataEffect': 'providerDataUnverified',
              'dependsOn': ['container/demo-db'],
              'references': ['compose/demo'],
              'cascade': ['backup/nightly'],
            },
          ],
          'unavailable': [
            {
              'id': 'net-blocked',
              'kind': 'network',
              'reference': 'demo-net',
              'reason': 'attachmentsUnverified',
            },
          ],
        });
        await _pumpTransition(tester);

        expect(busyEvents, [true, false]);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(find.text('无法核实当前目录与历史登记是否为同一目录。相关资源保留。'), findsOneWidget);
        // Locked directory hides policy/records/cross-directory batch actions.
        expect(find.text('目录策略…'), findsNothing);
        expect(find.text('读取回收记录'), findsNothing);
        expect(find.text('跨目录历史清理…'), findsNothing);
        // A-level retained candidate enables the retained container approval button.
        expect(find.text('选择要回收的容器…'), findsOneWidget);
        // Detail pane shows overview counts before selection.
        expect(find.text('详情检查'), findsOneWidget);
        expect(find.text('点击左侧任一条目查看完整引用、保护原因、级联与数据影响。'), findsOneWidget);

        // Select the protected/retained candidate to inspect reason, dataEffect, deps, and cascade.
        final protectedRow = find.text('demo-pgdata');
        await tester.ensureVisible(protectedRow);
        await tester.tap(protectedRow);
        await _pumpTransition(tester);

        final detailPane = find.byType(CleanupCandidateDetailPane);
        expect(
          find.descendant(of: detailPane, matching: find.text('资源属性')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: detailPane, matching: find.text('vol-native-1')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: detailPane, matching: find.text('无法独立核实存储后端数据')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: detailPane,
            matching: find.text('持久数据受保护（persistentData）'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: detailPane,
            matching: find.text('仍有依赖引用（dependency）'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: detailPane,
            matching: find.text('container/demo-db'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: detailPane, matching: find.text('compose/demo')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: detailPane,
            matching: find.text('backup/nightly'),
          ),
          findsOneWidget,
        );

        // Select the A-level candidate without dataEffect to verify fallback text.
        final aLevelRow = find.text('demo-task-old');
        await tester.ensureVisible(aLevelRow);
        await tester.tap(aLevelRow);
        await _pumpTransition(tester);
        expect(
          find.descendant(
            of: detailPane,
            matching: find.text('未报告额外数据影响（以实际执行核对为准）。'),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: detailPane,
            matching: find.text('尚未核实替代版本（replacementUnverified）'),
          ),
          findsOneWidget,
        );

        // Unavailable/blocked candidate also appears and shows its reason.
        final blockedRow = find.text('demo-net');
        await tester.ensureVisible(blockedRow);
        await tester.tap(blockedRow);
        await _pumpTransition(tester);
        expect(
          find.descendant(
            of: detailPane,
            matching: find.text('网络关联尚未核实（attachmentsUnverified）'),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'history mode hides retained approval button when confirmationRequired has only non-A-level or blocked items',
      (tester) async {
        await _setSurface(tester, const Size(900, 700));
        final service = _CleanupPanelService();

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: CleanupPreviewPanel(
                service: service,
                initialDirectory: '/workspace/demo',
                lockDirectory: true,
                initialReport: const {
                  'path': '/workspace/demo',
                  'directoryStatus': 'available',
                  'confirmationRequired': [
                    {
                      'id': 'vol-1',
                      'kind': 'volume',
                      'reference': 'demo-data',
                      'action': 'removeVolume',
                    },
                    {
                      'id': 'net-1',
                      'kind': 'network',
                      'reference': 'demo-net',
                      'action': 'removeNetwork',
                    },
                  ],
                  'retained': [
                    {
                      'id': 'ctr-keep',
                      'kind': 'container',
                      'reference': 'demo-keep',
                      'reason': 'keep',
                    },
                  ],
                },
              ),
            ),
          ),
        );
        await _pumpTransition(tester);

        expect(find.text('选择要回收的容器…'), findsNothing);
        expect(find.text('需要明确确认（2）'), findsOneWidget);
        expect(find.text('保留（1）'), findsOneWidget);
      },
    );

    testWidgets(
      'C-level Docker volume confirmation dialog requires explicit confirmation, autofocuses 取消, ignores barrier tap, and renders readback',
      (tester) async {
        await _setSurface(tester, const Size(1100, 760));
        final executions =
            <
              ({
                String? path,
                String planId,
                List<String> approved,
                String? vol,
                RetainedCleanupSource source,
              })
            >[];
        var changedCount = 0;
        final service = _CleanupPanelService();
        service.onPlanDeep = (path) async => {
          'planId': 'deep-plan-1',
          'candidates': [
            {
              'id': 'vol-a',
              'kind': 'volume',
              'reference': 'demo-cache-vol',
              'action': 'removeVolume',
              'engine': 'docker',
              'engineId': 'docker-vol-aaa',
              'references': const <Object?>[],
              'previousMounts': const ['demo-worker'],
              'snapshots': 'none',
              'recoverability': '不可恢复',
              'dataEffect': '删除 Docker 卷及其全部文件',
            },
            {
              'id': 'vol-b',
              'kind': 'volume',
              'reference': 'demo-logs-vol',
              'action': 'removeVolume',
              'dataEffect': '删除日志卷',
            },
          ],
          'retained': [
            {
              'id': 'vol-shared',
              'kind': 'volume',
              'reference': 'shared-vol',
              'reason': 'persistentData',
            },
          ],
        };
        service.onExecute =
            ({
              required path,
              required planId,
              required approved,
              required confirmedVolume,
              required source,
            }) async {
              executions.add((
                path: path,
                planId: planId,
                approved: approved,
                vol: confirmedVolume,
                source: source,
              ));
              return {
                'planId': planId,
                'volumes': [
                  {
                    'id': 'vol-a',
                    'reference': 'demo-cache-vol',
                    'status': 'deleted',
                    'reason': 'eligible',
                  },
                ],
              };
            };

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: CleanupPreviewPanel(
                service: service,
                initialDirectory: '/workspace/demo',
                initialMode: CleanupPreviewMode.deep,
                lockDirectory: true,
                onChanged: () => changedCount++,
              ),
            ),
          ),
        );
        await _pumpTransition(tester);

        await tester.tap(find.text('准备卷清理计划'));
        await _pumpTransition(tester);

        // No batch select-all button is offered for C-level volumes.
        expect(find.text('全选候选'), findsNothing);
        expect(find.text('核对并确认 demo-cache-vol…'), findsOneWidget);
        expect(find.text('核对并确认 demo-logs-vol…'), findsOneWidget);

        await tester.tap(find.text('核对并确认 demo-cache-vol…'));
        await _pumpTransition(tester);

        expect(find.text('确认删除单个数据卷'), findsOneWidget);
        expect(find.text('运行时：docker'), findsOneWidget);
        expect(find.text('引擎身份：docker-vol-aaa'), findsOneWidget);
        expect(find.text('历史挂载方：demo-worker'), findsOneWidget);
        expect(find.text('可恢复性：不可恢复'), findsOneWidget);
        expect(find.text('数据影响：删除 Docker 卷及其全部文件'), findsOneWidget);

        final cancelFinder = find.widgetWithText(TextButton, '取消');
        expect(tester.widget<TextButton>(cancelFinder).autofocus, isTrue);

        // Tapping outside the barrier must not dismiss the dialog or execute.
        await tester.tapAt(const Offset(10, 10));
        await _pumpTransition(tester);
        expect(find.text('确认删除单个数据卷'), findsOneWidget);
        expect(executions, isEmpty);

        // Cancelling leaves the volume intact and executes nothing.
        await tester.tap(cancelFinder);
        await _pumpTransition(tester);
        expect(find.text('确认删除单个数据卷'), findsNothing);
        expect(executions, isEmpty);
        expect(changedCount, 0);

        // Re-open and explicitly confirm deletion.
        await tester.tap(find.text('核对并确认 demo-cache-vol…'));
        await _pumpTransition(tester);
        await tester.tap(find.widgetWithText(FilledButton, '删除此卷'));
        await _pumpTransition(tester);

        expect(executions, hasLength(1));
        expect(executions.single.path, '/workspace/demo');
        expect(executions.single.planId, 'deep-plan-1');
        expect(executions.single.approved, ['vol-a']);
        expect(executions.single.vol, 'vol-a');
        expect(executions.single.source, RetainedCleanupSource.desktop);
        expect(changedCount, 1);

        // Missing volumeResult renders explicit uncheckable readback fallback.
        expect(find.text('卷清理结果'), findsOneWidget);
        expect(find.text('执行结果：已删除'), findsOneWidget);
        expect(find.text('实际读回：无法检查'), findsOneWidget);
        expect(find.text('重查此计划'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'CleanupApprovalBar shows mode-specific actions and disables controls when busy or missing path',
      (tester) async {
        await _setSurface(tester, const Size(1000, 300));
        var previews = 0;

        Widget buildBar({
          required CleanupPreviewMode mode,
          required bool hasPath,
          required bool busy,
          int retainedCount = 0,
          int workspaceCount = 0,
          bool showBatch = false,
          bool showRecords = true,
        }) => MaterialApp(
          home: Scaffold(
            body: CleanupApprovalBar(
              mode: mode,
              hasPath: hasPath,
              busy: busy,
              retainedCount: retainedCount,
              workspaceCount: workspaceCount,
              showCrossDirectoryBatch: showBatch,
              showRecordsButton: showRecords,
              onPreview: () => previews++,
              onPrepareVolumePlan: () {},
              onApproveRetained: () {},
              onApproveWorkspace: () {},
              onWorkspacePower: (_) {},
              onOpenHistoryBatch: () {},
              onReadRecords: () {},
            ),
          ),
        );

        await tester.pumpWidget(
          buildBar(
            mode: CleanupPreviewMode.history,
            hasPath: false,
            busy: false,
          ),
        );
        await tester.pump();
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '生成预览'))
              .onPressed,
          isNull,
        );
        expect(find.text('读取回收记录'), findsNothing);
        expect(find.text('选择要回收的容器…'), findsNothing);

        await tester.pumpWidget(
          buildBar(
            mode: CleanupPreviewMode.history,
            hasPath: true,
            busy: false,
            retainedCount: 2,
            showBatch: true,
          ),
        );
        await tester.pump();
        expect(find.text('选择要回收的容器…'), findsOneWidget);
        expect(find.text('跨目录历史清理…'), findsOneWidget);
        expect(find.text('读取回收记录'), findsOneWidget);
        await tester.tap(find.text('生成预览'));
        expect(previews, 1);

        await tester.pumpWidget(
          buildBar(
            mode: CleanupPreviewMode.workspace,
            hasPath: true,
            busy: true,
            workspaceCount: 1,
          ),
        );
        await tester.pump();
        expect(find.text('选择要释放的资源…'), findsOneWidget);
        expect(find.text('暂停工作区…'), findsOneWidget);
        expect(find.text('恢复工作区…'), findsOneWidget);
        expect(
          tester
              .widget<OutlinedButton>(
                find.widgetWithText(OutlinedButton, '选择要释放的资源…'),
              )
              .onPressed,
          isNull,
        );

        await tester.pumpWidget(
          buildBar(
            mode: CleanupPreviewMode.deep,
            hasPath: true,
            busy: false,
            showRecords: false,
          ),
        );
        await tester.pump();
        expect(find.text('准备卷清理计划'), findsOneWidget);
        expect(find.text('读取回收记录'), findsNothing);
        expect(find.text('跨目录历史清理…'), findsNothing);
      },
    );

    testWidgets(
      'InlineRetainedApprovalSection autofocuses 暂时保留, disables confirm at 0, and filters initial selection',
      (tester) async {
        await _setSurface(tester, const Size(900, 700));
        Map<int, Set<String>>? confirmed;
        var cancelled = false;
        final groups = <Map<String, Object?>>[
          {
            'path': '/workspace/a',
            'planId': 'plan-a',
            'candidates': [
              {
                'id': 'c-1',
                'reference': 'old-a-1',
                'action': 'removeStoppedContainer',
              },
              {
                'id': 'c-2',
                'reference': 'old-a-2',
                'action': 'removeStoppedContainer',
              },
            ],
          },
          {
            'path': '/workspace/b',
            'planId': 'plan-b',
            'candidates': const <Map<String, Object?>>[],
          },
        ];

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: InlineRetainedApprovalSection(
                  groups: groups,
                  initialSelectedByPath: const {
                    '/workspace/a': {'c-1', 'stale-unseen-id'},
                    '/workspace/missing': {'x'},
                  },
                  onCancel: () => cancelled = true,
                  onConfirm: (selection) => confirmed = selection,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          tester
              .widget<TextButton>(find.widgetWithText(TextButton, '暂时保留'))
              .autofocus,
          isTrue,
        );
        expect(find.text('回收已选（1）'), findsOneWidget);
        expect(find.text('无可批准的历史候选。'), findsOneWidget);

        await tester.tap(find.text('取消全选'));
        await tester.pump();
        final confirmBtn = tester.widget<FilledButton>(
          find.widgetWithText(FilledButton, '回收已选（0）'),
        );
        expect(confirmBtn.onPressed, isNull);

        await tester.tap(find.text('全选候选'));
        await tester.pump();
        await tester.tap(find.text('回收已选（2）'));
        await tester.pump();
        expect(confirmed, {
          0: {'c-1', 'c-2'},
        });
        final approvals = resolveBatchApprovals(groups, confirmed!);
        expect(approvals, hasLength(1));
        expect(approvals.single.path, '/workspace/a');
        expect(approvals.single.planId, 'plan-a');
        expect(approvals.single.approved, ['c-1', 'c-2']);

        await tester.tap(find.text('暂时保留'));
        await tester.pump();
        expect(cancelled, isTrue);
      },
    );

    testWidgets(
      'Kubernetes workspace release candidate (drainAndDeleteKubernetesObject) can be selected and approved',
      (tester) async {
        await _setSurface(tester, const Size(1100, 760));
        final approvedLists = <List<String>>[];
        final service = _CleanupPanelService();
        service.onPlanWorkspaceRelease = (path) async => {
          'planId': 'ws-k8s-1',
          'candidates': [
            {
              'id': 'k8s-deploy-web',
              'kind': 'Deployment',
              'reference': 'demo/web',
              'action': 'drainAndDeleteKubernetesObject',
            },
          ],
        };
        service.onExecute =
            ({
              required path,
              required planId,
              required approved,
              required confirmedVolume,
              required source,
            }) async {
              expect(planId, 'ws-k8s-1');
              approvedLists.add(approved);
              return {'deleted': approved};
            };

        expect(
          isBLevelWorkspaceCandidate(const {
            'action': 'drainAndDeleteKubernetesObject',
          }),
          isTrue,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: CleanupPreviewPanel(
                service: service,
                initialDirectory: '/workspace/demo',
                initialMode: CleanupPreviewMode.workspace,
                lockDirectory: true,
                initialReport: const {
                  'path': '/workspace/demo',
                  'directoryStatus': 'available',
                  'confirmationRequired': [
                    {
                      'id': 'k8s-deploy-web',
                      'kind': 'Deployment',
                      'reference': 'demo/web',
                      'action': 'drainAndDeleteKubernetesObject',
                    },
                  ],
                },
              ),
            ),
          ),
        );
        await _pumpTransition(tester);

        expect(find.text('选择要释放的资源…'), findsOneWidget);
        await tester.tap(find.text('选择要释放的资源…'));
        await _pumpTransition(tester);

        expect(find.text('批准释放工作区资源'), findsOneWidget);
        expect(find.textContaining('拟议操作：排空并删除 Kubernetes 对象'), findsOneWidget);
        await tester.tap(find.text('全选候选'));
        await tester.pump();
        await tester.tap(find.text('回收已选（1）'));
        await _pumpTransition(tester);

        expect(approvedLists, [
          ['k8s-deploy-web'],
        ]);
      },
    );

    testWidgets(
      'deduplicates registered directories, forwards InlineHistoryBatchSection busy state, and hides volume confirm for retained rows',
      (tester) async {
        await _setSurface(tester, const Size(1100, 760));
        final batchCompleter = Completer<List<Map<String, Object?>>>();
        final busyEvents = <bool>[];
        final service = _CleanupPanelService()
          ..registeredDirectories = const [
            '/workspace/demo',
            '/workspace/demo',
            '/workspace/other',
          ];
        service.onPlanBatch = (_) => batchCompleter.future;
        service.onPlanDeep = (_) async => {
          'planId': 'deep-2',
          'candidates': [
            {
              'id': 'vol-cand',
              'kind': 'volume',
              'reference': 'cache-vol',
              'action': 'removeVolume',
            },
          ],
          'retained': [
            {
              'id': 'vol-ret',
              'kind': 'volume',
              'reference': 'keep-vol',
              'reason': 'persistentData',
            },
          ],
        };

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: CleanupPreviewPanel(
                service: service,
                initialDirectory: '/workspace/demo',
                onBusyChanged: busyEvents.add,
              ),
            ),
          ),
        );
        await _pumpTransition(tester);

        final dropdown = tester.widget<DropdownButton<String>>(
          find.byType(DropdownButton<String>),
        );
        expect(dropdown.items!.map((item) => item.value).toList(), [
          '/workspace/demo',
          '/workspace/other',
        ]);

        await tester.tap(find.text('跨目录历史清理…'));
        await _pumpTransition(tester);
        await tester.tap(find.text('全选目录'));
        await tester.pump();
        busyEvents.clear();
        await tester.tap(find.text('预览历史候选'));
        await tester.pump();
        expect(busyEvents, [true]);

        batchCompleter.complete(const []);
        await _pumpTransition(tester);
        expect(busyEvents, [true, false]);

        // Switch to deep mode: retained volume must not expose single-volume confirm button.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: CleanupPreviewPanel(
                key: const ValueKey('deep-retained-check'),
                service: service,
                initialDirectory: '/workspace/demo',
                initialMode: CleanupPreviewMode.deep,
                lockDirectory: true,
                initialReport: const {
                  'path': '/workspace/demo',
                  'directoryStatus': 'available',
                  'confirmationRequired': [
                    {
                      'id': 'vol-cand',
                      'kind': 'volume',
                      'reference': 'cache-vol',
                      'action': 'removeVolume',
                    },
                  ],
                  'retained': [
                    {
                      'id': 'vol-ret',
                      'kind': 'volume',
                      'reference': 'keep-vol',
                      'reason': 'persistentData',
                    },
                  ],
                },
              ),
            ),
          ),
        );
        await _pumpTransition(tester);
        await tester.tap(find.text('准备卷清理计划'));
        await _pumpTransition(tester);

        await tester.tap(find.text('keep-vol').first);
        await _pumpTransition(tester);
        expect(find.text('单卷核对与删除：keep-vol…'), findsNothing);

        final cacheRow = find.text('cache-vol').first;
        await tester.ensureVisible(cacheRow);
        await tester.tap(cacheRow);
        await _pumpTransition(tester);
        expect(find.text('单卷核对与删除：cache-vol…'), findsOneWidget);
      },
    );
  });

  group('cleanup_result_view & mergeReclamationRecords', () {
    testWidgets(
      'CleanupOutcomeView, CleanupRecheckView, and CleanupRecordsSection render statuses and deduplicate recheck',
      (tester) async {
        await _setSurface(tester, const Size(900, 900));
        final recheckedPlans = <String>[];
        var reapproved = false;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const CleanupOutcomeView(
                      execution: {
                        'error': 'CONFLICT',
                        'workspaceAction': 'pause',
                        'changed': [
                          {'reference': 'web', 'originalReplicas': 2},
                        ],
                        'deleted': ['ctr-1'],
                        'alreadyAbsent': ['ctr-2'],
                        'pending': [
                          {'id': 'ctr-3', 'reason': 'deleting'},
                        ],
                        'skipped': [
                          {'id': 'ctr-4', 'reason': 'keep'},
                        ],
                        'failed': [
                          {'id': 'ctr-5', 'error': 'boom'},
                        ],
                      },
                    ),
                    CleanupRecheckView(
                      recheck: const {
                        'planId': 'plan-retry',
                        'records': [
                          {
                            'id': 'ctr-3',
                            'progress': 'alreadyAbsent',
                            'reconciliation': 'deferred',
                          },
                          {'id': 'ctr-5', 'progress': 'submissionUnverified'},
                        ],
                      },
                      busy: false,
                      onReapprove: () => reapproved = true,
                    ),
                    CleanupRecheckView(
                      recheck: const {'records': <Object?>[]},
                      busy: false,
                      onReapprove: () {},
                    ),
                    CleanupRecordsSection(
                      records: const [
                        {
                          'planId': 'plan-dup',
                          'id': 'r-1',
                          'status': 'failed',
                          'reason': 'boom',
                          'source': 'desktop',
                          'time': '2026-12-01T10:00:00Z',
                        },
                        {
                          'planId': 'plan-dup',
                          'id': 'r-2',
                          'status': 'pending',
                          'reason': 'wait',
                          'source': 'desktop',
                          'time': '2026-12-01T09:59:00Z',
                        },
                        {
                          'planId': 'plan-vol',
                          'id': 'v-1',
                          'workspaceKind': 'volume',
                          'status': 'failed',
                          'source': 'desktop',
                          'time': '2026-12-01T09:58:00Z',
                        },
                      ],
                      imageRecords: const [
                        {
                          'reference': 'demo-go1:latest',
                          'imageId': 'sha256:abc123',
                          'result': 'tagRemoved',
                          'reason': 'verifiedReplacement',
                          'time': '2026-12-01T11:00:00Z',
                        },
                      ],
                      existingRecheckPlans: const {},
                      busy: false,
                      onRecheck: recheckedPlans.add,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('计划已失效或目录已变化，请重新预览。'), findsOneWidget);
        expect(find.text('已暂停（1）'), findsOneWidget);
        expect(find.text('已删除（1）'), findsOneWidget);
        expect(find.text('已不存在（1）'), findsOneWidget);
        expect(find.text('待核对（1）'), findsOneWidget);
        expect(find.text('已跳过（1）'), findsOneWidget);
        expect(find.text('失败（1）'), findsOneWidget);

        expect(find.text('原生容器已不存在，原登记未结算'), findsOneWidget);
        expect(find.text('提交结果未确认，容器仍存在'), findsOneWidget);
        expect(find.text('没有可重新批准的失败项。'), findsOneWidget);

        await tester.tap(find.text('选择要重新批准的容器…'));
        await tester.pump();
        expect(reapproved, isTrue);

        // Image history record renders mapped result and imageId.
        expect(find.text('sha256:abc123'), findsOneWidget);
        expect(find.text('已移除标签，镜像仍存在'), findsOneWidget);

        // Only one recheck button for plan-dup; volume plan-vol has none.
        final recheckBtn = find.text('重查此计划');
        expect(recheckBtn, findsOneWidget);
        await tester.ensureVisible(recheckBtn);
        await tester.tap(recheckBtn);
        await tester.pump();
        expect(recheckedPlans, ['plan-dup']);
      },
    );

    test(
      'mergeReclamationRecords sorts newest-first and strips kubernetes',
      () {
        final retained = RetainedCleanupRecord(
          planId: 'p-1',
          path: '/workspace/demo',
          id: 'ctr-1',
          reference: 'demo-worker',
          source: RetainedCleanupSource.desktop,
          time: DateTime.utc(2026, 12, 1, 12, 0),
          outcome: (status: RetainedCleanupStatus.deleted, reason: 'eligible'),
          kubernetesTarget: const {'namespace': 'demo'},
        );
        final merged = mergeReclamationRecords(
          [retained],
          const [
            {
              'reference': 'demo-old:latest',
              'imageId': 'sha256:old',
              'result': 'tagRemoved',
              'time': '2026-12-01T11:00:00Z',
            },
            {
              'reference': 'demo-new:latest',
              'imageId': 'sha256:new',
              'result': 'deleted',
              'time': '2026-12-01T13:00:00Z',
            },
          ],
        );

        expect(merged.map((row) => row['reference']).toList(), [
          'demo-new:latest',
          'demo-worker',
          'demo-old:latest',
        ]);
        expect(merged[0]['source'], 'automaticHistory');
        expect(merged[0]['imageId'], 'sha256:new');
        expect(merged[0]['result'], 'deleted');
        expect(merged[1].containsKey('kubernetes'), isFalse);
        expect(merged[2]['source'], 'automaticHistory');
      },
    );
  });

  group('DirectoryBuildImagesTab', () {
    testWidgets('shows Dockerfile init card when unconfigured', (tester) async {
      await _setSurface(tester, const Size(900, 600));
      final service = _CleanupPanelService();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DirectoryBuildImagesTab(
              path: '/workspace/My App',
              service: service,
              hasProjectConfig: false,
              hasDockerfile: true,
              onProjectInitialized: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.textContaining('检测到 Dockerfile'), findsOneWidget);
      expect(
        find.byWidgetPredicate((widget) => widget is FilledButton),
        findsOneWidget,
      );
      expect(find.byKey(const Key('directory-build-button')), findsNothing);
      expect(
        find.byKey(const Key('directory-failure-log-button')),
        findsNothing,
      );
    });

    testWidgets(
      'retries failed load, displays failure log, and autofocuses 取消 on local copy delete dialogs',
      (tester) async {
        await _setSurface(tester, const Size(1000, 720));
        var shouldFail = true;
        final service = _CleanupPanelService()
          .._logStore.logs['demo/go1'] = 'step 1 failed\nexit code 1'
          ..onGetProject = (path) async {
            if (shouldFail) {
              throw const GcmException(
                GcmErrorCode.runtimeUnavailable,
                'engine down',
              );
            }
            return ProjectDetails(
              project: 'demo',
              path: path,
              containers: const [],
              images: [
                ProjectImageStatus(
                  reference: 'demo-go1:latest',
                  inUse: false,
                  pushedToRegistry: true,
                  digest: 'sha256:${'d' * 12}',
                  sizeBytes: 1024 * 1024,
                  createdAt: DateTime.utc(2026, 12, 1, 10),
                ),
                const ProjectImageStatus(
                  reference: 'demo-inuse:latest',
                  inUse: true,
                  pushedToRegistry: true,
                ),
                const ProjectImageStatus(
                  reference: 'demo-local:latest',
                  inUse: false,
                  pushedToRegistry: false,
                ),
              ],
            );
          };

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DirectoryBuildImagesTab(
                path: '/workspace/demo',
                service: service,
                hasProjectConfig: true,
                hasDockerfile: true,
                onProjectInitialized: () {},
              ),
            ),
          ),
        );
        await _pumpTransition(tester);

        expect(find.text('无法读取项目构建信息'), findsOneWidget);
        expect(find.text('engine down'), findsOneWidget);

        shouldFail = false;
        await tester.tap(find.text('重试'));
        await _pumpTransition(tester);

        expect(find.byKey(const Key('directory-build-button')), findsOneWidget);
        expect(find.byKey(const Key('directory-push-button')), findsOneWidget);
        expect(
          find.byKey(const Key('directory-failure-log-button')),
          findsOneWidget,
        );

        // Only unused + pushed image exposes 删除本地副本….
        expect(find.text('删除本地副本…'), findsOneWidget);

        // Failure log opens from buildLogStore and can be closed.
        await tester.tap(find.byKey(const Key('directory-failure-log-button')));
        await _pumpTransition(tester);
        expect(find.text('上次失败日志 · 失败'), findsOneWidget);
        expect(find.text('step 1 failed'), findsOneWidget);
        await tester.tap(find.byTooltip('关闭日志'));
        await tester.pump();
        expect(find.text('上次失败日志 · 失败'), findsNothing);

        // Without imageService: 2-option archive-and-delete dialog autofocuses 取消.
        await tester.tap(find.text('删除本地副本…'));
        await _pumpTransition(tester);
        expect(find.text('归档并删除本地副本'), findsOneWidget);
        expect(
          tester
              .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
              .autofocus,
          isTrue,
        );
        await tester.tap(find.widgetWithText(TextButton, '取消'));
        await _pumpTransition(tester);
        expect(service.publishCalls, isEmpty);

        // Confirming calls publishProject(deleteLocal: true, expectedImageId: digest).
        await tester.tap(find.text('删除本地副本…'));
        await _pumpTransition(tester);
        await tester.tap(find.widgetWithText(FilledButton, '归档并删除'));
        await _pumpTransition(tester);
        expect(service.publishCalls, [
          (
            path: '/workspace/demo',
            name: 'go1',
            deleteLocal: true,
            digest: 'sha256:${'d' * 12}',
          ),
        ]);

        // With imageService: 3-option dialog autofocuses 取消 and does not delete on cancel.
        final imageService = _FakeImageService();
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DirectoryBuildImagesTab(
                key: const ValueKey('with-image-service'),
                path: '/workspace/demo',
                service: service,
                imageService: imageService,
                hasProjectConfig: true,
                hasDockerfile: true,
                onProjectInitialized: () {},
              ),
            ),
          ),
        );
        await _pumpTransition(tester);

        await tester.tap(find.text('删除本地副本…'));
        await _pumpTransition(tester);
        expect(find.text('删除本地副本'), findsOneWidget);
        expect(find.text('仅删除'), findsOneWidget);
        expect(find.text('归档并删除'), findsOneWidget);
        expect(
          tester
              .widget<TextButton>(find.widgetWithText(TextButton, '取消'))
              .autofocus,
          isTrue,
        );
        await tester.tap(find.widgetWithText(TextButton, '取消'));
        await _pumpTransition(tester);
        expect(imageService.deletions, isEmpty);
        expect(service.publishCalls, hasLength(1));

        // Confirming 仅删除 invokes imageService.delete.
        await tester.tap(find.text('删除本地副本…'));
        await _pumpTransition(tester);
        await tester.tap(find.widgetWithText(OutlinedButton, '仅删除'));
        await _pumpTransition(tester);
        expect(imageService.deletions, [
          (
            reference: 'demo-go1:latest',
            expectedImageId: 'sha256:${'d' * 12}',
            project: 'demo',
          ),
        ]);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'closing log panel during active build keeps actions disabled and offers reopen button',
      (tester) async {
        await _setSurface(tester, const Size(1000, 720));
        final buildCompleter = Completer<ProjectBuildResult>();
        final service = _CleanupPanelService();
        service.onGetProject = (path) async => ProjectDetails(
          project: 'demo',
          path: path,
          containers: const [],
          images: const [
            ProjectImageStatus(
              reference: 'demo-go1:latest',
              inUse: false,
              pushedToRegistry: false,
            ),
          ],
        );
        service.onBuild = (_, _) => buildCompleter.future;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DirectoryBuildImagesTab(
                path: '/workspace/demo',
                service: service,
                hasProjectConfig: true,
                hasDockerfile: true,
                onProjectInitialized: () {},
              ),
            ),
          ),
        );
        await _pumpTransition(tester);

        await tester.tap(find.byKey(const Key('directory-build-button')));
        await _pumpTransition(tester);
        await tester.tap(find.widgetWithText(FilledButton, '开始构建'));
        await _pumpTransition(tester);

        await tester.tap(find.byTooltip('关闭日志'));
        await tester.pump();

        expect(
          tester
              .widget<ButtonStyleButton>(
                find.byKey(const Key('directory-build-button')),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<ButtonStyleButton>(
                find.byKey(const Key('directory-push-button')),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<ButtonStyleButton>(
                find.byKey(const Key('directory-failure-log-button')),
              )
              .onPressed,
          isNull,
        );
        expect(find.text('查看构建日志'), findsOneWidget);

        await tester.tap(find.text('查看构建日志'));
        await tester.pump();
        expect(find.byTooltip('关闭日志'), findsOneWidget);

        buildCompleter.complete(
          const ProjectBuildResult(
            project: 'demo',
            image: 'demo-go2:latest',
            exitCode: 0,
            durationMs: 120,
          ),
        );
        await _pumpTransition(tester);
        expect(
          tester
              .widget<ButtonStyleButton>(
                find.byKey(const Key('directory-build-button')),
              )
              .onPressed,
          isNotNull,
        );
      },
    );
  });
}
