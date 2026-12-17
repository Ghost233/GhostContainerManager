import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/image_deletion_audit.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test(
    'legacy audit stays readable when recording daemon-bound submissions',
    () {
      final scratch = Directory.systemTemp.createTempSync('gcm110-audit');
      addTearDown(() => scratch.deleteSync(recursive: true));
      final file = File('${scratch.path}/audit.sqlite3');
      final id = 'sha256:${'a' * 64}';
      final db = sqlite3.open(file.path);
      try {
        db.execute(
          'CREATE TABLE image_deletion_audit (id INTEGER PRIMARY KEY, '
          'time_us INTEGER NOT NULL, source TEXT NOT NULL, project TEXT, '
          'reference TEXT NOT NULL, image_id TEXT, reason TEXT NOT NULL, result TEXT NOT NULL)',
        );
        db.execute(
          'INSERT INTO image_deletion_audit VALUES (1, 0, ?, ?, ?, ?, ?, ?)',
          [
            'automaticHistory',
            '/fixture',
            id,
            id,
            'verifiedReplacement',
            'pending',
          ],
        );
      } finally {
        db.dispose();
      }
      final audit = ImageDeletionAudit(file);
      final legacy = audit
          .query(limit: 10, offset: 0, includeEngineId: true)
          .entries
          .single;
      expect(legacy['result'], 'pending');
      expect(legacy['engineId'], isNull);
      expect(
        audit.record(
          source: ImageDeletionSource.automaticHistory,
          project: '/fixture',
          reference: id,
          imageId: id,
          reason: 'verifiedReplacement',
          result: ImageDeletionResult.pending,
          engineId: 'fixture-daemon',
        ),
        ImageDeletionAuditStatus.recorded,
      );
      expect(
        audit.settleHistorySubmission(
          path: '/fixture',
          reference: id,
          imageId: id,
          result: ImageDeletionResult.deleted,
          reason: 'verifiedReplacement',
          engineId: 'fixture-daemon',
        ),
        ImageDeletionAuditStatus.recorded,
      );
      final rows = audit.query(limit: 10, offset: 0).entries;
      expect(rows.map((row) => row['result']), ['deleted', 'pending']);
      expect(rows.any((row) => row.containsKey('engineId')), isFalse);
    },
  );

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
      audit.dispose();
    }
  });

  test('reuses single connection with WAL and closes cleanly on dispose', () {
    final scratch = Directory.systemTemp.createTempSync('gcm-audit-wal-');
    addTearDown(() => scratch.deleteSync(recursive: true));
    final file = File('${scratch.path}/audit.sqlite3');
    final audit = ImageDeletionAudit(file);
    expect(
      audit.record(
        source: ImageDeletionSource.ui,
        project: 'demo',
        reference: 'app:v1',
        imageId: 'sha256:${'b' * 64}',
        reason: 'eligible',
        result: ImageDeletionResult.deleted,
      ),
      ImageDeletionAuditStatus.recorded,
    );
    expect(audit.query(limit: 10, offset: 0).total, 1);
    audit.close();
    // Re-opening after close still works.
    expect(audit.query(limit: 10, offset: 0).total, 1);
    audit.dispose();
  });
}
