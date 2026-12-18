part of 'kubernetes_service.dart';

const _previewMode = 'io.ghost233.gcm.rollout.mode';
const _previewUrl = 'io.ghost233.gcm.rollout.url';
const _previewService = 'io.ghost233.gcm.rollout.service';
const _previewContainer = 'io.ghost233.gcm.rollout.container';
const _previewRollback = 'io.ghost233.gcm.rollout.rollback-image';

class _PreviewConfig {
  _PreviewConfig(
    this.name,
    this.container,
    this.image,
    this.url,
    this.service, {
    this.rollback,
  });

  final String name;
  final String container;
  final String image;
  final Uri? url;
  final String? service;
  final String? rollback;

  static _PreviewConfig? from(KubernetesProjectConfig config) {
    Map<String, dynamic> annotations(Map<String, dynamic> body) =>
        _optionalObject(_object(body['metadata'])['annotations']);
    final requested = config.documents
        .where((item) => annotations(item.body).containsKey(_previewMode))
        .toList();
    if (requested.isEmpty) return null;
    if (requested.length != 1 ||
        requested.single.kind != KubernetesKind.deployment) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Preview 换版只接受一个固定角色的 Deployment。',
      );
    }
    final item = requested.single;
    final options = annotations(item.body);
    final mode = options[_previewMode];
    final service = options[_previewService];
    if ((mode != 'web' && mode != 'worker') ||
        (mode == 'web' &&
            (service is! String ||
                !KubernetesService._namespaceName.hasMatch(service))) ||
        (mode == 'worker' && service != null)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Preview 换版须选择 web 与原有 Service，或选择无需 Service 的 worker。',
      );
    }
    final containers = _previewContainers(_object(item.body['spec']));
    final selected = options[_previewContainer];
    final container = selected == null
        ? containers.singleOrNull
        : containers.where((row) => row['name'] == selected).singleOrNull;
    if (container == null) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Preview 换版须指定唯一的容器名称。',
      );
    }
    final raw = options[_previewUrl];
    final uri = raw is String ? Uri.tryParse(raw) : null;
    if (raw != null &&
        (uri == null ||
            uri.scheme != 'http' ||
            uri.host != '127.0.0.1' ||
            !uri.hasPort ||
            uri.userInfo.isNotEmpty ||
            uri.hasFragment ||
            uri.hasQuery)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Preview 接管探针须使用显式端口的 HTTP 回环地址。',
      );
    }
    return _PreviewConfig(
      item.name,
      _text(container['name']),
      _text(container['image']),
      uri,
      service as String?,
      rollback: options[_previewRollback] is String
          ? options[_previewRollback] as String
          : null,
    );
  }
}

List<Map<String, dynamic>> _previewContainers(Map<String, dynamic> spec) =>
    _array(_object(_object(spec['template'])['spec'])['containers'])
        .map(_object)
        .toList();

typedef _PreviewResult = ({
  KubernetesTarget target,
  KubernetesNamespace namespace,
  List<KubernetesResource> resources,
  Map<String, Object?>? previewRollout,
});
typedef _PreviewObservation = ({Set<String> pods, String imageId});

extension _KubernetesPreview on KubernetesService {
  Future<_PreviewResult> _rolloutPreview(
    KubernetesWriteSession session,
    DirectoryRegistry registry,
    KubernetesNamespace namespace,
    String workspace,
    List<String> files,
    _PreviewConfig config,
  ) async {
    final name = namespace.name;
    final path = '/apis/apps/v1/namespaces/$name/deployments/${config.name}';
    final nsPath = '/api/v1/namespaces/$name';
    final projects = projectService;
    final route = config.url;
    Map<String, dynamic>? deployment;
    _PreviewResult report(
      String status,
      String reason, {
      List<Map<String, Object?>> history = const [],
      _PreviewObservation? before,
      _PreviewObservation? after,
    }) => (
      target: session.target,
      namespace: namespace,
      resources: [
        if (deployment case final row?)
          KubernetesService._resource(KubernetesKind.deployment, name, row),
      ],
      previewRollout: {
        'status': status,
        'reason': reason,
        'deployment': config.name,
        if (before != null) 'previousImageId': before.imageId,
        if (after != null) 'currentImageId': after.imageId,
        if (before != null) 'previousPodUids': before.pods.toList()..sort(),
        if (after != null) 'currentPodUids': after.pods.toList()..sort(),
        'imageHistory': history,
      },
    );
    if (route == null) return report('unverified', 'takeoverProbeMissing');
    if (projects == null || session is! KubernetesPreviewSession) {
      return report('unverified', 'previewCapabilityUnavailable');
    }
    final writer = session as KubernetesPreviewSession;
    final identity = await registry.directoryIdentity(workspace);
    if (identity == null) {
      return report('unverified', 'directoryIdentityUnavailable');
    }

    Future<void> assertScope() async {
      if (_disposed ||
          await registry.directoryIdentity(workspace) != identity) {
        throw const GcmException(GcmErrorCode.conflict, 'Preview 管理目录身份已变更。');
      }
      await _assertWorkspaceNamespace(
        session,
        nsPath,
        name,
        workspace,
        namespace.uid,
      );
    }

    final existing = await KubernetesService._getIfPresent(session, path);
    if (existing == null) return report('unverified', 'fixedDeploymentMissing');
    deployment = existing;
    final original = _CleanupKubeObject('Deployment', existing);
    if (original.name != config.name ||
        original.metadata['namespace'] != name ||
        original.metadata['deletionTimestamp'] != null) {
      return report('unverified', 'deploymentIdentityChanged');
    }
    final previousContainer = _previewContainers(original.spec)
        .where((container) => container['name'] == config.container)
        .singleOrNull;
    if (previousContainer == null) {
      return report('unverified', 'fixedContainerMissing');
    }
    final previousReference = _text(previousContainer['image']);
    if (_kubeImageName(previousReference) == _kubeImageName(config.image)) {
      return report('unverified', 'distinctImageReferenceRequired');
    }
    final serviceName = config.service;
    final servicePath = serviceName == null
        ? null
        : '/api/v1/namespaces/$name/services/$serviceName';
    final service = servicePath == null
        ? null
        : await KubernetesService._getIfPresent(session, servicePath);
    final parsedService = service == null
        ? null
        : _CleanupKubeObject('Service', service);
    Future<bool> workerHasService(_CleanupKubeObject current) async {
      if (serviceName != null) return false;
      final services = await KubernetesService._list(
        session,
        '/api/v1/namespaces/$name/services',
      );
      return services.any(
        (row) =>
            _previewServiceSelects(_CleanupKubeObject('Service', row), current),
      );
    }

    if (await workerHasService(original)) {
      return report('unverified', 'workerServiceDetected');
    }
    if (servicePath != null &&
        (parsedService == null ||
            parsedService.name != serviceName ||
            parsedService.metadata['namespace'] != name ||
            parsedService.metadata['deletionTimestamp'] != null ||
            !_previewServiceSelects(parsedService, original))) {
      return report('unverified', 'fixedServiceUnverified');
    }

    Future<_PreviewObservation?> observe(
      _CleanupKubeObject current,
      Set<String> oldPods,
    ) async {
      if (current.uid != original.uid ||
          current.metadata['namespace'] != name ||
          current.metadata['deletionTimestamp'] != null) {
        return null;
      }
      final observed = await _observePreview(
        session,
        name,
        current,
        config.container,
        oldPods,
        projects.resolveKubernetesImageDigest,
      );
      if (observed == null) return null;
      if (await workerHasService(current)) return null;
      if (servicePath != null && parsedService != null) {
        final latest = await session.get(servicePath);
        final currentService = _CleanupKubeObject('Service', latest);
        if (currentService.uid != parsedService.uid ||
            !_previewServiceSelects(currentService, current) ||
            !_previewSameSpec(currentService.spec, parsedService.spec) ||
            !await _previewEndpoints(
              session,
              name,
              currentService,
              observed.pods,
            )) {
          return null;
        }
      }
      if (!await _previewProbe(route, observed.pods, oldPods)) return null;
      final latest = _CleanupKubeObject('Deployment', await session.get(path));
      return latest.uid == current.uid &&
              latest.metadata['generation'] == current.metadata['generation']
          ? observed
          : null;
    }

    await assertScope();
    final before = await observe(original, const {});
    if (before == null) {
      return report('unverified', 'previousRouteOrWorkloadUnverified');
    }
    final builds = await projects.kubernetesBuildReplacement(
      path: workspace,
      directoryIdentity: identity,
      previousImageId: before.imageId,
      previousReference: previousReference,
      currentReference: config.image,
    );
    if (builds == null) {
      return report('unverified', 'buildReplacementUnverified', before: before);
    }

    Future<_CleanupKubeObject> patch(
      _CleanupKubeObject expected,
      String image,
    ) async {
      await assertScope();
      final intended = _object(jsonDecode(jsonEncode(expected.spec)));
      _previewContainers(intended)
              .singleWhere((row) => row['name'] == config.container)['image'] =
          image;
      final existingAnnotations = expected.metadata['annotations'];
      final currentRollback = existingAnnotations is Map
          ? existingAnnotations[_previewRollback]
          : null;
      final applied = _CleanupKubeObject(
        'Deployment',
        await writer.patchPreviewDeployment(path, {
          'metadata': {
            'uid': expected.uid,
            'resourceVersion': _text(expected.metadata['resourceVersion']),
            if (config.rollback != null && currentRollback != config.rollback)
              'annotations': {_previewRollback: config.rollback},
          },
          'spec': {
            'template': {
              'spec': {
                'containers': [
                  {'name': config.container, 'image': image},
                ],
              },
            },
          },
        }),
      );
      if (applied.uid != original.uid ||
          applied.metadata['namespace'] != name ||
          applied.metadata['generation'] is! int ||
          applied.metadata['generation'] == expected.metadata['generation'] ||
          !_previewSameSpec(applied.spec, intended)) {
        throw const FormatException();
      }
      return applied;
    }

    Future<_PreviewObservation?> waitFor(
      _CleanupKubeObject expected,
      String id,
      Set<String> drained,
    ) async {
      final timer = Stopwatch()..start();
      do {
        await assertScope();
        final current = _CleanupKubeObject(
          'Deployment',
          await session.get(path),
        );
        if (current.uid != expected.uid ||
            current.metadata['generation'] != expected.metadata['generation']) {
          return null;
        }
        deployment = current.raw;
        final result = await observe(current, drained);
        if (result?.imageId == id) return result;
        if (timer.elapsed < previewObservationTimeout) {
          await Future<void>.delayed(previewObservationInterval);
        }
      } while (timer.elapsed < previewObservationTimeout);
      return null;
    }

    final _CleanupKubeObject updated;
    try {
      updated = await patch(original, config.image);
    } on Object {
      return report('unverified', 'writeResultUnverified', before: before);
    }
    _PreviewObservation? after;
    try {
      after = await waitFor(updated, builds.currentImageId, before.pods);
    } on Object {
      // A subsequent recovery requires a fresh observation of the same revision.
    }
    if (after == null) {
      try {
        final current = _CleanupKubeObject(
          'Deployment',
          await session.get(path),
        );
        if (current.uid == updated.uid &&
            current.metadata['generation'] == updated.metadata['generation'] &&
            await projects.kubernetesBuildReplacement(
                  path: workspace,
                  directoryIdentity: identity,
                  previousImageId: before.imageId,
                  previousReference: previousReference,
                  currentReference: config.image,
                ) !=
                null) {
          final candidatePods = await _previewOwnedPods(session, name, current);
          final rollback = await patch(current, previousReference);
          final restored = await waitFor(rollback, before.imageId, {
            for (final pod in candidatePods)
              if (!before.pods.contains(pod.uid) && _previewPodReady(pod))
                pod.uid,
          });
          if (restored != null) {
            return report(
              'recovered',
              'takeoverNotVerified',
              before: before,
              after: restored,
            );
          }
        }
      } on Object {
        // Never repeat a patch whose acceptance or native identity is uncertain.
      }
      return report('unverified', 'recoveryUnverified', before: before);
    }
    final verified = after;
    final history = await projects.reclaimImageHistory(
      replacements: [builds.replacement],
      readReplacement: (transition) async {
        if (transition.path != workspace ||
            transition.previousImageId != before.imageId ||
            transition.currentImageId != builds.currentImageId) {
          throw const ImageDeletionBlocked(
            'replacementIdentityMismatch',
            'Preview 换版记录与当前目录或镜像身份不一致。',
          );
        }
        await assertScope();
        final current = _CleanupKubeObject(
          'Deployment',
          await session.get(path),
        );
        if (current.uid != updated.uid ||
            current.metadata['generation'] != updated.metadata['generation']) {
          throw const ImageDeletionBlocked(
            'deploymentGenerationChanged',
            'Deployment 在回收校验期间发生变更。',
          );
        }
        _PreviewObservation? latest;
        for (var attempt = 0; attempt < 3; attempt++) {
          try {
            latest = await observe(current, before.pods);
            if (latest != null &&
                latest.imageId == verified.imageId &&
                latest.pods.isNotEmpty) {
              break;
            }
          } on GcmException {
            if (attempt == 2) rethrow;
          }
          if (attempt < 2) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
        }
        if (latest == null) {
          throw const ImageDeletionBlocked(
            'previewObservationUnverified',
            'Preview 接管探针或 Pod 就绪状态在回收前未能确认。',
          );
        }
        if (latest.imageId != verified.imageId) {
          throw const ImageDeletionBlocked(
            'previewImageChanged',
            '线上 Pod 运行的镜像在回收校验期间发生变更。',
          );
        }
        if (latest.pods.isEmpty) {
          throw const ImageDeletionBlocked(
            'podSetChanged',
            'Preview 接管后的健康 Pod 集合为空。',
          );
        }
        final source = await KubernetesProjectConfig.load(workspace, files);
        final desired = _PreviewConfig.from(source);
        if (desired == null ||
            desired.name != config.name ||
            desired.image != config.image ||
            desired.container != config.container ||
            desired.url != config.url ||
            desired.service != config.service ||
            source.namespaceFor(session.defaultNamespace) != name) {
          throw const ImageDeletionBlocked(
            'manifestDrifted',
            '项目清单在 Preview 换版后发生漂移。',
          );
        }
        final aliases = {
          transition.previousReference,
          transition.previousImageId,
          ...transition.previousAliases,
        }.map(_kubeImageName).toSet();
        final staticUses = _previewStaticReferences(
          source,
          current,
          config,
          aliases,
        );
        if (staticUses.isNotEmpty) return staticUses;
        final composeUses = await readComposeImageReferences?.call(transition);
        if (composeUses == null) {
          throw const ImageDeletionBlocked(
            'composeImageInventoryIncomplete',
            '无法完整核实 Compose 静态镜像引用。',
          );
        }
        return composeUses;
      },
      readKubernetesImages: () => readImageReferences(
        expectedTargetId: session.target.id,
        session: session,
      ),
    );
    return report(
      'verified',
      'takeoverAndDrainVerified',
      before: before,
      after: verified,
      history: history,
    );
  }
}

bool _previewServiceSelects(
  _CleanupKubeObject service,
  _CleanupKubeObject deployment,
) {
  final selector = _optionalObject(service.spec['selector']);
  final labels = _optionalObject(
    _optionalObject(deployment.podTemplate['metadata'])['labels'],
  );
  return selector.isNotEmpty &&
      selector.entries.every((entry) => labels[entry.key] == entry.value);
}

const _admissionDefaultedSpecKeys = {
  'revisionHistoryLimit',
  'progressDeadlineSeconds',
  'strategy',
  'restartPolicy',
  'dnsPolicy',
  'schedulerName',
  'securityContext',
  'terminationGracePeriodSeconds',
  'terminationMessagePath',
  'terminationMessagePolicy',
  'imagePullPolicy',
  'resources',
  'protocol',
  'defaultMode',
};

bool _previewPodReady(_CleanupKubeObject pod) =>
    _array(pod.status['conditions'])
        .map(_object)
        .any((c) => c['type'] == 'Ready' && c['status'] == 'True');

bool _previewSameSpec(Object? a, Object? b) {
  if (a is Map && b is Map) {
    for (final key in b.keys) {
      if (!a.containsKey(key) || !_previewSameSpec(a[key], b[key])) {
        return false;
      }
    }
    for (final key in a.keys) {
      if (!b.containsKey(key) && !_admissionDefaultedSpecKeys.contains(key)) {
        return false;
      }
    }
    return true;
  }
  if (a is List && b is List) {
    return a.length == b.length &&
        a.indexed.every((item) => _previewSameSpec(item.$2, b[item.$1]));
  }
  return a == b;
}

Future<List<_CleanupKubeObject>> _previewOwnedPods(
  KubernetesReadSession session,
  String namespace,
  _CleanupKubeObject deployment, {
  Set<String> mustBeAbsent = const {},
}) async {
  bool ownedBy(
    _CleanupKubeObject item,
    String kind,
    String apiVersion,
    _CleanupKubeObject owner,
  ) => item.owners.any(
    (row) =>
        row['apiVersion'] == apiVersion &&
        row['kind'] == kind &&
        row['controller'] == true &&
        row['name'] == owner.name &&
        row['uid'] == owner.uid,
  );
  final replicas = await KubernetesService._list(
    session,
    '/apis/apps/v1/namespaces/$namespace/replicasets',
  );
  final owned = replicas
      .map((raw) => _CleanupKubeObject('ReplicaSet', raw))
      .where(
        (item) =>
            item.metadata['namespace'] == namespace &&
            ownedBy(item, 'Deployment', 'apps/v1', deployment),
      )
      .toList();
  if (mustBeAbsent.isNotEmpty &&
      deployment.spec['revisionHistoryLimit'] == 0 &&
      owned.length != 1) {
    return [];
  }
  final pods = await KubernetesService._list(
    session,
    '/api/v1/namespaces/$namespace/pods',
  );
  if (pods.any(
    (pod) => mustBeAbsent.contains(_object(pod['metadata'])['uid']),
  )) {
    return [];
  }
  return pods
      .map((raw) => _CleanupKubeObject('Pod', raw))
      .where(
        (item) =>
            item.metadata['namespace'] == namespace &&
            owned.any((owner) => ownedBy(item, 'ReplicaSet', 'apps/v1', owner)),
      )
      .toList();
}

Future<_PreviewObservation?> _observePreview(
  KubernetesReadSession session,
  String namespace,
  _CleanupKubeObject deployment,
  String container,
  Set<String> oldPods,
  Future<String?> Function(String) resolveDigest,
) async {
  final generation = deployment.metadata['generation'];
  final replicas = deployment.spec['replicas'] ?? 1;
  final status = deployment.status;
  if (generation is! int ||
      replicas is! int ||
      replicas < 1 ||
      deployment.spec['paused'] == true ||
      status['observedGeneration'] != generation ||
      status['updatedReplicas'] != replicas ||
      status['replicas'] != replicas ||
      status['readyReplicas'] != replicas ||
      status['availableReplicas'] != replicas) {
    return null;
  }
  final pods = await _previewOwnedPods(
    session,
    namespace,
    deployment,
    mustBeAbsent: oldPods,
  );
  if (pods.length != replicas) return null;
  final identities = <String>{};
  final images = <String>{};
  for (final pod in pods) {
    if (oldPods.contains(pod.uid) ||
        !identities.add(pod.uid) ||
        pod.metadata['deletionTimestamp'] != null ||
        pod.status['phase'] != 'Running' ||
        !_array(pod.status['conditions'])
            .map(_object)
            .any(
              (condition) =>
                  condition['type'] == 'Ready' && condition['status'] == 'True',
            )) {
      return null;
    }
    final selected = _array(pod.status['containerStatuses'])
        .map(_object)
        .where((row) => row['name'] == container)
        .singleOrNull;
    final actual = selected?['imageID'];
    final image = actual is String
        ? _imageDigest(_kubeImageName(actual))
        : null;
    if (selected?['ready'] != true || image == null) return null;
    images.add(image);
  }
  if (images.length != 1) return null;
  final imageId = await resolveDigest(images.single);
  return imageId == null ? null : (pods: identities, imageId: imageId);
}

Future<bool> _previewEndpoints(
  KubernetesReadSession session,
  String namespace,
  _CleanupKubeObject service,
  Set<String> pods,
) async {
  final slices = await KubernetesService._list(
    session,
    '/apis/discovery.k8s.io/v1/namespaces/$namespace/endpointslices',
  );
  final actual = <String>{};
  for (final raw in slices) {
    final slice = _CleanupKubeObject('EndpointSlice', raw);
    if (_optionalObject(
          slice.metadata['labels'],
        )['kubernetes.io/service-name'] !=
        service.name) {
      continue;
    }
    if (slice.metadata['namespace'] != namespace ||
        slice.metadata['deletionTimestamp'] != null ||
        !slice.owners.any(
          (row) =>
              row['kind'] == 'Service' &&
              row['apiVersion'] == 'v1' &&
              row['uid'] == service.uid &&
              row['name'] == service.name &&
              row['controller'] == true,
        )) {
      return false;
    }
    for (final row in _array(raw['endpoints']).map(_object)) {
      final target = _object(row['targetRef']);
      final flags = _object(row['conditions']);
      final uid = _text(target['uid']);
      if (target['kind'] != 'Pod' ||
          target['namespace'] != namespace ||
          !pods.contains(uid) ||
          flags['ready'] != true ||
          flags['terminating'] == true ||
          flags['serving'] == false ||
          _array(row['addresses']).isEmpty) {
        return false;
      }
      actual.add(uid);
    }
  }
  return actual.length == pods.length;
}

Future<bool> _previewProbe(
  Uri route,
  Set<String> current,
  Set<String> old,
) async {
  final client = HttpClient()..findProxy = ((_) => 'DIRECT');
  try {
    return await (() async {
      final marker = List.generate(
        16,
        (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      for (final marked in [false, true]) {
        final request = await client.getUrl(route);
        request.followRedirects = false;
        request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
        if (marked) request.headers.set('X-GCM-Rollout-Probe', marker);
        final response = await request.close();
        if (response.statusCode != HttpStatus.ok) return false;
        final bytes = <int>[];
        await for (final chunk in response) {
          if (bytes.length + chunk.length > 8192) return false;
          bytes.addAll(chunk);
        }
        final value = jsonDecode(utf8.decode(bytes));
        if (value is! Map || !current.contains(value['podUid'])) return false;
        if (marked &&
            (value['marker'] != marker ||
                value['drainedPodUids'] is! List ||
                !old.every(
                  (uid) => (value['drainedPodUids'] as List).contains(uid),
                ))) {
          return false;
        }
      }
      return true;
    })().timeout(const Duration(seconds: 3));
  } on Object {
    return false;
  } finally {
    client.close(force: true);
  }
}

List<String> _previewStaticReferences(
  KubernetesProjectConfig source,
  _CleanupKubeObject deployment,
  _PreviewConfig config,
  Set<String> aliases,
) {
  final liveOptions = _optionalObject(deployment.metadata['annotations']);
  final uses = <String>[
    if (liveOptions[_previewRollback] != null &&
        liveOptions[_previewRollback] != 'none')
      '${config.name}:liveRollback',
    for (final row in deployment.podContainers)
      if (aliases.contains(_kubeImageName(_text(row['image']))))
        '${config.name}:${row['name']}',
  ];
  for (final item in source.documents.where(
    (item) => item.kind == KubernetesKind.deployment,
  )) {
    final metadata = _object(item.body['metadata']);
    final rollback = _optionalObject(metadata['annotations'])[_previewRollback];
    if ((item.name == config.name && rollback != 'none') ||
        (rollback is String && aliases.contains(_kubeImageName(rollback)))) {
      uses.add('${item.name}:rollback');
    }
    final declared = _CleanupKubeObject('Deployment', {
      ...item.body,
      'metadata': {...metadata, 'uid': deployment.uid},
    });
    for (final row in declared.podContainers) {
      if (aliases.contains(_kubeImageName(_text(row['image'])))) {
        uses.add('${item.name}:manifest:${row['name']}');
      }
    }
  }
  return uses;
}
