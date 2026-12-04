import 'errors.dart';

enum JointTestOwnership { workspace, public, unassociated }

class JointTestMember {
  const JointTestMember({
    required this.namespace,
    required this.service,
    required this.ownership,
    this.directory,
    this.namespaceUid,
    this.serviceUid,
  });

  final String namespace;
  final String service;
  final JointTestOwnership ownership;
  final String? directory;
  final String? namespaceUid;
  final String? serviceUid;

  (String, String, String?) get key => (namespace, service, directory);

  JointTestMember pinNamespace(String uid) => JointTestMember(
    namespace: namespace,
    service: service,
    ownership: ownership,
    directory: directory,
    namespaceUid: uid,
    serviceUid: serviceUid,
  );

  JointTestMember withOwnership(JointTestOwnership category) => JointTestMember(
    namespace: namespace,
    service: service,
    ownership: category,
    directory: directory,
    namespaceUid: namespaceUid,
    serviceUid: serviceUid,
  );

  Map<String, Object> toJson() => {
    'namespace': namespace,
    'service': service,
    'ownership': ownership.name,
    'directory': ?directory,
    'namespaceUid': ?namespaceUid,
    'serviceUid': ?serviceUid,
  };

  factory JointTestMember.fromJson(Object? value) {
    if (value
        case {
          'namespace': final String namespace,
          'service': final String service,
          'ownership': final String category,
        }
        when isNamespaceName(namespace) && isServiceName(service)) {
      final ownership = JointTestOwnership.values.asNameMap()[category];
      final directory = value['directory'];
      final namespaceUid = value['namespaceUid'];
      final serviceUid = value['serviceUid'];
      if (ownership != null &&
          (namespaceUid == null ||
              namespaceUid is String && namespaceUid.isNotEmpty) &&
          (ownership == JointTestOwnership.workspace
              ? directory is String &&
                    directory.startsWith('/') &&
                    serviceUid == null
              : directory == null &&
                    namespaceUid != null &&
                    serviceUid is String &&
                    serviceUid.isNotEmpty)) {
        return JointTestMember(
          namespace: namespace,
          service: service,
          ownership: ownership,
          directory: directory as String?,
          namespaceUid: namespaceUid as String?,
          serviceUid: serviceUid as String?,
        );
      }
    }
    throw const FormatException('Invalid Kubernetes joint test member');
  }

  static final _dnsLabel = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
  static bool isNamespaceName(String name) => _dnsLabel.hasMatch(name);
  static bool isServiceName(String name) => _dnsLabel.hasMatch(name);
}

class JointTestGroup {
  JointTestGroup(this.name, this.targetId, Iterable<JointTestMember> members)
    : members = List.unmodifiable(members);

  final String name;
  final String targetId;
  final List<JointTestMember> members;

  static const maxMembers = 32;
  static final _controlCharacters = RegExp(r'[\x00-\x1f\x7f]');
  static bool validName(String name) =>
      name.isNotEmpty &&
      name.length <= 80 &&
      name == name.trim() &&
      !_controlCharacters.hasMatch(name);

  Map<String, Object> toJson() => {
    'targetId': targetId,
    'members': members.map((member) => member.toJson()).toList(),
  };

  factory JointTestGroup.fromJson(String name, Object? value) {
    if (value
        case {
          'targetId': final String targetId,
          'members': final List<dynamic> rawMembers,
        }
        when validName(name) &&
            targetId.isNotEmpty &&
            rawMembers.isNotEmpty &&
            rawMembers.length <= maxMembers) {
      final members = rawMembers.map(JointTestMember.fromJson).toList();
      if (members.map((member) => member.key).toSet().length ==
          members.length) {
        return JointTestGroup(name, targetId, members);
      }
    }
    throw const FormatException('Invalid Kubernetes joint test group');
  }

  JointTestGroup bind(String expectedTargetId, JointTestMember member) {
    if (expectedTargetId != targetId) {
      throw const GcmException(
        GcmErrorCode.conflict,
        '联测组已绑定另一 Kubernetes 目标。',
      );
    }
    for (final old in members) {
      if (old.key != member.key) continue;
      if (old.namespaceUid != member.namespaceUid ||
          old.serviceUid != member.serviceUid ||
          old.ownership != member.ownership) {
        throw const GcmException(GcmErrorCode.conflict, '联测成员身份已变更，请使用新的联测组。');
      }
      return this;
    }
    if (members.length >= maxMembers) {
      throw const GcmException(GcmErrorCode.conflict, '联测组已达到成员上限。');
    }
    return JointTestGroup(name, targetId, [...members, member]);
  }
}

enum JointTestReason {
  ready,
  targetChanged,
  namespaceNotStarted,
  namespaceChanged,
  namespaceTerminating,
  ownershipChanged,
  serviceNotStarted,
  serviceChanged,
  serviceTerminating,
  noReadyEndpoints,
  observationUnavailable,
}

typedef JointTestMemberStatus = ({
  JointTestMember member,
  JointTestReason reason,
});

class JointTestStatus {
  const JointTestStatus(this.group, this.members);

  final JointTestGroup group;
  final List<JointTestMemberStatus> members;
  bool get ready =>
      members.every((status) => status.reason == JointTestReason.ready);

  Map<String, Object> toWire() => {
    'group': group.name,
    'targetId': group.targetId,
    'state': ready ? 'ready' : 'waiting',
    'members': [
      for (final status in members)
        {
          ...status.member.toJson(),
          'state': status.reason == JointTestReason.ready ? 'ready' : 'waiting',
          'reason': status.reason.name,
        },
    ],
  };
}
