import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/errors.dart';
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

  test('P1-4: failed query rolls back without poisoning cached connection', () {
    final scratch = Directory.systemTemp.createTempSync('gcm-audit-qrb-');
    addTearDown(() => scratch.deleteSync(recursive: true));
    final file = File('${scratch.path}/audit.sqlite3');
    final audit = ImageDeletionAudit(file);
    addTearDown(audit.dispose);

    // Seed read-write cached connection.
    expect(
      audit.record(
        source: ImageDeletionSource.ui,
        project: 'demo',
        reference: 'app:v1',
        imageId: 'sha256:${'a' * 64}',
        reason: 'eligible',
        result: ImageDeletionResult.deleted,
      ),
      ImageDeletionAuditStatus.recorded,
    );

    // Drop the table externally so SELECT inside BEGIN fails.
    final ext = sqlite3.open(file.path);
    try {
      ext.execute('DROP TABLE image_deletion_audit');
    } finally {
      ext.dispose();
    }

    expect(
      () => audit.query(limit: 10, offset: 0),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.internal,
        ),
      ),
    );

    // Recreate table externally; if BEGIN leaked, subsequent query fails with
    // "cannot start a transaction within a transaction".
    final ext2 = sqlite3.open(file.path);
    try {
      ext2.execute(
        'CREATE TABLE image_deletion_audit (id INTEGER PRIMARY KEY, '
        'time_us INTEGER NOT NULL, source TEXT NOT NULL, project TEXT, '
        'reference TEXT NOT NULL, image_id TEXT, reason TEXT NOT NULL, '
        'result TEXT NOT NULL, engine_id TEXT)',
      );
    } finally {
      ext2.dispose();
    }

    expect(audit.query(limit: 10, offset: 0).total, 0);
    expect(
      audit.record(
        source: ImageDeletionSource.ui,
        project: 'demo',
        reference: 'app:v2',
        imageId: 'sha256:${'b' * 64}',
        reason: 'eligible',
        result: ImageDeletionResult.deleted,
      ),
      ImageDeletionAuditStatus.recorded,
    );
    expect(audit.query(limit: 10, offset: 0).total, 1);
  });

  test('P1-4: failed prune rolls back write transaction on cached connection', () {
    final scratch = Directory.systemTemp.createTempSync('gcm-audit-prb-');
    addTearDown(() => scratch.deleteSync(recursive: true));
    final file = File('${scratch.path}/audit.sqlite3');
    var now = DateTime.utc(2026, 12, 1);
    final audit = ImageDeletionAudit(file, clock: () => now);
    addTearDown(audit.dispose);

    expect(
      audit.record(
        source: ImageDeletionSource.ui,
        project: 'demo',
        reference: 'old:v1',
        imageId: 'sha256:${'c' * 64}',
        reason: 'eligible',
        result: ImageDeletionResult.deleted,
      ),
      ImageDeletionAuditStatus.recorded,
    );

    final ext = sqlite3.open(file.path);
    try {
      ext.execute(
        'CREATE TRIGGER fail_prune BEFORE DELETE ON image_deletion_audit '
        'BEGIN SELECT RAISE(ABORT, "boom"); END',
      );
    } finally {
      ext.dispose();
    }

    // Advance past 7-day retention so _prune executes DELETE and hits the trigger.
    now = DateTime.utc(2026, 12, 15);
    audit.startMaintenance();
    audit.stopMaintenance();

    // If BEGIN IMMEDIATE leaked, another connection could not write and query()
    // would fail with "cannot start a transaction within a transaction".
    final ext2 = sqlite3.open(file.path);
    try {
      ext2.execute('PRAGMA busy_timeout = 100');
      ext2.execute('DROP TRIGGER fail_prune');
      // Maintenance marker must also have rolled back.
      final markers = ext2.select(
        'SELECT day FROM image_deletion_audit_maintenance',
      );
      expect(markers, isEmpty);
    } finally {
      ext2.dispose();
    }

    expect(audit.query(limit: 10, offset: 0).total, 1);
    expect(
      audit.record(
        source: ImageDeletionSource.ui,
        project: 'demo',
        reference: 'new:v2',
        imageId: 'sha256:${'d' * 64}',
        reason: 'eligible',
        result: ImageDeletionResult.deleted,
      ),
      ImageDeletionAuditStatus.recorded,
    );
    expect(audit.query(limit: 10, offset: 0).total, 2);
  });

  test('P1-4: busy_timeout is set before enabling WAL mode', () async {
    final scratch = Directory.systemTemp.createTempSync('gcm-audit-busy-');
    addTearDown(() => scratch.deleteSync(recursive: true));
    final file = File('${scratch.path}/audit.sqlite3');
    final seed = sqlite3.open(file.path);
    seed.execute('CREATE TABLE seed (id INTEGER PRIMARY KEY)');
    seed.dispose();

    final locked = ReceivePort();
    addTearDown(locked.close);
    final sendPort = locked.sendPort;
    final dbPath = file.path;
    final holder = Isolate.run(() {
      final db = sqlite3.open(dbPath);
      try {
        db.execute('BEGIN EXCLUSIVE');
        sendPort.send(true);
        sleep(const Duration(milliseconds: 200));
        db.execute('COMMIT');
      } finally {
        db.dispose();
      }
    });
    await locked.first;

    final audit = ImageDeletionAudit(file);
    addTearDown(audit.dispose);
    expect(
      audit.record(
        source: ImageDeletionSource.ui,
        project: 'demo',
        reference: 'app:v1',
        imageId: 'sha256:${'e' * 64}',
        reason: 'eligible',
        result: ImageDeletionResult.deleted,
      ),
      ImageDeletionAuditStatus.recorded,
    );
    await holder;

    final check = sqlite3.open(file.path);
    try {
      expect(check.select('PRAGMA journal_mode').single.values.single, 'wal');
    } finally {
      check.dispose();
    }
  });
}
