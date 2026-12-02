import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/image_deletion_audit.dart';

void main() {
  testWidgets('startup and local midnight prune once per day across restarts', (
    tester,
  ) async {
    final scratch = Directory.systemTemp.createTempSync('gcm75-midnight-');
    addTearDown(() => scratch.deleteSync(recursive: true));
    final file = File('${scratch.path}/audit.sqlite3');
    final midnight = DateTime(2026, 12, 3);
    final startup = midnight.subtract(const Duration(seconds: 2));
    var now = startup.subtract(const Duration(days: 8));
    ImageDeletionAudit newAudit() => ImageDeletionAudit(file, clock: () => now);
    var audit = newAudit();
    void write(String reference) {
      expect(
        audit.record(
          source: ImageDeletionSource.ui,
          project: 'gcm75',
          reference: reference,
          imageId: 'sha256:${'f' * 64}',
          reason: 'eligible',
          result: ImageDeletionResult.deleted,
        ),
        ImageDeletionAuditStatus.recorded,
      );
    }

    List<Object?> references() => audit
        .query(limit: 10, offset: 0)
        .entries
        .map((item) => item['reference'])
        .toList();
    write('old:latest');
    now = startup.subtract(const Duration(days: 7));
    write('boundary:latest');
    now = midnight.subtract(const Duration(days: 6));
    write('recent:latest');
    now = startup;
    audit.startMaintenance();
    try {
      expect(references(), ['recent:latest', 'boundary:latest']);
      audit.stopMaintenance();
      now = now.add(const Duration(seconds: 1));
      audit = newAudit()..startMaintenance();
      expect(references(), ['recent:latest', 'boundary:latest']);
      now = midnight;
      await tester.pump(const Duration(seconds: 1));
      expect(references(), ['recent:latest']);
    } finally {
      audit.stopMaintenance();
    }
  });
}
