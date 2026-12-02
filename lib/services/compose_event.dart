/// A container lifecycle event retained by the Docker Engine.
class ComposeEvent {
  const ComposeEvent._({
    required this.action,
    required this.containerId,
    required this.time,
    required this.timeNano,
    this.name,
    this.image,
    this.projectName,
    this.service,
    this.exitCode,
    this.execDuration,
  });

  static const actions = {'create', 'start', 'die', 'oom'};

  final String action;
  final String containerId;
  final int time;
  final int timeNano;
  final String? name;
  final String? image;
  final String? projectName;
  final String? service;
  final int? exitCode;
  final String? execDuration;

  static ComposeEvent? fromDocker(Object? value) {
    if (value case {'Type': final String type, 'Action': final String action}) {
      if (type != 'container' || !actions.contains(action)) return null;
      if (value
          case {
            'Actor': {
              'ID': final String id,
              'Attributes': final Map attributes,
            },
            'time': final int time,
            'timeNano': final int timeNano,
          }
          when id.isNotEmpty) {
        String? attribute(String key) => switch (attributes[key]) {
          final String value when value.isNotEmpty => value,
          _ => null,
        };
        final exitCode = attribute('exitCode');
        return ComposeEvent._(
          action: action,
          containerId: id,
          time: time,
          timeNano: timeNano,
          name: attribute('name'),
          image:
              attribute('image') ??
              switch (value['from']) {
                final String image => image,
                _ => null,
              },
          projectName: attribute('com.docker.compose.project'),
          service: attribute('com.docker.compose.service'),
          exitCode: action == 'die' && exitCode != null
              ? int.tryParse(exitCode)
              : null,
          execDuration: action == 'die' ? attribute('execDuration') : null,
        );
      }
    }
    throw const FormatException('Invalid Docker event.');
  }

  Map<String, Object?> toWire() => {
    'action': action,
    'containerId': containerId,
    'time': time,
    // Preserve nanosecond precision across JSON clients with 53-bit integers.
    'timeNano': timeNano.toString(),
    'name': ?name,
    'image': ?image,
    'projectName': ?projectName,
    'service': ?service,
    'exitCode': ?exitCode,
    'execDuration': ?execDuration,
  };
}
