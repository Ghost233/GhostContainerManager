import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'errors.dart';
import 'image_models.dart';

enum ImageDeletionSource {
  mcp,
  ui,
  approvedCleanup,
  projectReclaim,
  publishDeleteLocal,
  publishRollback,
  service,
  automaticHistory,
}

enum ImageDeletionResult { deleted, retained, failed, tagRemoved, pending }

enum ImageDeletionAuditStatus { recorded, failed }

/// Receipts accompany the operation outcome, including when storage fails.
void addImageDeletionAuditStatus(
  List<Map<String, Object?>> receipts,
  String reference,
  String? status,
) {
  if (status != null) {
    receipts.add({'reference': reference, 'status': status});
  }
}

class ImageDeletionAudit {
  ImageDeletionAudit(File file, {DateTime Function()? clock})
    : _file = file,
      _clock = clock ?? DateTime.now;

  final File _file;
  final DateTime Function() _clock;
  Timer? _midnight;
  Database? _db;
  bool _dbReadOnly = false;
  bool _schemaInitialized = false;

  /// Check at startup and schedule the next local calendar midnight.
  /// The app also calls this on resume to account for sleep or a zone change.
  void startMaintenance() {
    stopMaintenance();
    try {
      _prune(_clock());
    } catch (error, stack) {
      _log('cleanup', error, stack);
    } finally {
      final now = _clock().toLocal();
      final midnight = DateTime(now.year, now.month, now.day + 1);
      _midnight = Timer(midnight.difference(now), startMaintenance);
    }
  }

  void stopMaintenance() => _midnight?.cancel();

  /// Closes only the cached SQLite handle without cancelling maintenance.
  void _closeDatabase() {
    _db?.dispose();
    _db = null;
    _dbReadOnly = false;
    _schemaInitialized = false;
  }

  /// Closes the cached SQLite connection and stops scheduled maintenance.
  void close() {
    stopMaintenance();
    _closeDatabase();
  }

  /// Alias for [close] matching standard Dart service lifecycle.
  void dispose() => close();

  ImageDeletionAuditStatus record({
    required ImageDeletionSource source,
    required String? project,
    required String reference,
    required String? imageId,
    required String reason,
    required ImageDeletionResult result,
    String? engineId,
  }) {
    try {
      _withDatabase((db) {
        db.execute(
          'INSERT INTO image_deletion_audit '
          '(time_us, source, project, reference, image_id, reason, result, engine_id) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [
            _clock().microsecondsSinceEpoch,
            source.name,
            project,
            reference,
            imageId != null && isFullImageId(imageId) ? imageId : null,
            reason,
            result.name,
            engineId,
          ],
        );
      });
      return ImageDeletionAuditStatus.recorded;
    } catch (error, stack) {
      _log('write', error, stack);
      return ImageDeletionAuditStatus.failed;
    }
  }

  ImageDeletionAuditStatus settleHistorySubmission({
    required String path,
    required String reference,
    required String imageId,
    required ImageDeletionResult result,
    required String reason,
    String? engineId,
  }) {
    try {
      _withDatabase((db) {
        db.execute(
          'UPDATE image_deletion_audit SET result = ?, reason = ? '
          'WHERE source = ? AND project = ? AND reference = ? AND image_id = ? AND result = ? AND engine_id IS ?',
          [
            result.name,
            reason,
            ImageDeletionSource.automaticHistory.name,
            path,
            reference,
            imageId,
            ImageDeletionResult.pending.name,
            engineId,
          ],
        );
      });
      return ImageDeletionAuditStatus.recorded;
    } catch (error, stack) {
      _log('settle', error, stack);
      return ImageDeletionAuditStatus.failed;
    }
  }

  ({List<Map<String, Object?>> entries, int total}) query({
    DateTime? since,
    DateTime? until,
    String? project,
    String? reference,
    String? imageId,
    String? result,
    ImageDeletionSource? source,
    bool includeEngineId = false,
    required int limit,
    required int offset,
  }) {
    final filters = <String, Object>{
      if (since != null) 'time_us >= ?': since.microsecondsSinceEpoch,
      if (until != null) 'time_us <= ?': until.microsecondsSinceEpoch,
      'project = ?': ?project,
      'reference = ?': ?reference,
      'image_id = ?': ?imageId,
      'result = ?': ?result,
      'source = ?': ?source?.name,
    };
    final where = filters.isEmpty ? '' : ' WHERE ${filters.keys.join(' AND ')}';
    final params = filters.values.toList();
    try {
      // Distinguish a missing database from permission or other path errors.
      try {
        _file.resolveSymbolicLinksSync();
      } on FileSystemException catch (error) {
        // The synchronous resolver can return a plain exception for ENOENT.
        if (error is! PathNotFoundException && error.osError?.errorCode != 2) {
          rethrow;
        }
        return (entries: const [], total: 0);
      }
      return _withDatabase((db) {
        db.execute('BEGIN');
        try {
          final total =
              db
                      .select(
                        'SELECT COUNT(*) AS total FROM image_deletion_audit$where',
                        params,
                      )
                      .single['total']
                  as int;
          final entries = db
              .select(
                'SELECT * FROM image_deletion_audit$where '
                'ORDER BY time_us DESC, id DESC LIMIT ? OFFSET ?',
                [...params, limit, offset],
              )
              .map(
                (row) => <String, Object?>{
                  'time': DateTime.fromMicrosecondsSinceEpoch(
                    row['time_us'] as int,
                    isUtc: true,
                  ).toIso8601String(),
                  'source': row['source'],
                  'project': row['project'],
                  'reference': row['reference'],
                  'imageId': row['image_id'],
                  'reason': row['reason'],
                  'result': row['result'],
                  if (includeEngineId && row.keys.contains('engine_id'))
                    'engineId': row['engine_id'],
                },
              )
              .toList(growable: false);
          db.execute('COMMIT');
          return (entries: entries, total: total);
        } on Object {
          try {
            db.execute('ROLLBACK');
          } on Object catch (_) {
            _closeDatabase();
          }
          rethrow;
        }
      }, readOnly: true);
    } catch (error, stack) {
      _log('read', error, stack);
      throw GcmException(GcmErrorCode.internal, '无法读取镜像删除审计。', cause: error);
    }
  }

  void _prune(DateTime now) {
    final local = now.toLocal();
    final day = local.year * 10000 + local.month * 100 + local.day;
    final cutoff = now.subtract(const Duration(days: 7));
    _withDatabase((db) {
      // Taking the write lock before reading the marker prevents a second
      // app instance or a restart from repeating that day's cleanup.
      db.execute('BEGIN IMMEDIATE');
      try {
        db.execute(
          'INSERT INTO image_deletion_audit_maintenance (id, day) VALUES (1, ?) '
          'ON CONFLICT(id) DO UPDATE SET day = excluded.day WHERE day < excluded.day',
          [day],
        );
        if (db.updatedRows != 0) {
          db.execute(
            'DELETE FROM image_deletion_audit WHERE time_us < ? AND result != ?',
            [cutoff.microsecondsSinceEpoch, ImageDeletionResult.pending.name],
          );
        }
        db.execute('COMMIT');
      } on Object {
        try {
          db.execute('ROLLBACK');
        } on Object catch (_) {
          _closeDatabase();
        }
        rethrow;
      }
    });
  }

  T _withDatabase<T>(T Function(Database) use, {bool readOnly = false}) {
    if (!readOnly && _db != null && _dbReadOnly) {
      _db!.dispose();
      _db = null;
      _dbReadOnly = false;
    }
    var db = _db;
    if (db == null) {
      if (!readOnly) _file.parent.createSync(recursive: true);
      db = sqlite3.open(
        _file.path,
        mode: readOnly ? OpenMode.readOnly : OpenMode.readWriteCreate,
      );
      try {
        db.execute('PRAGMA busy_timeout = 5000');
        if (!readOnly) {
          db.execute('PRAGMA journal_mode = WAL');
        }
        if (!readOnly && !_schemaInitialized) {
          _initializeSchema(db);
          _schemaInitialized = true;
        }
      } catch (_) {
        db.dispose();
        rethrow;
      }
      _db = db;
      _dbReadOnly = readOnly;
    } else if (!readOnly && !_schemaInitialized) {
      _initializeSchema(db);
      _schemaInitialized = true;
    }
    return use(db);
  }

  void _initializeSchema(Database db) {
    db.execute('''
        CREATE TABLE IF NOT EXISTS image_deletion_audit (
          id INTEGER PRIMARY KEY,
          time_us INTEGER NOT NULL, source TEXT NOT NULL, project TEXT,
          reference TEXT NOT NULL, image_id TEXT, reason TEXT NOT NULL,
          result TEXT NOT NULL, engine_id TEXT
        )
      ''');
    bool hasEngineId() => db
        .select('PRAGMA table_info(image_deletion_audit)')
        .any((row) => row['name'] == 'engine_id');
    if (!hasEngineId()) {
      db.execute('BEGIN IMMEDIATE');
      try {
        if (!hasEngineId()) {
          db.execute(
            'ALTER TABLE image_deletion_audit ADD COLUMN engine_id TEXT',
          );
        }
        db.execute('COMMIT');
      } on Object {
        try {
          db.execute('ROLLBACK');
        } on Object catch (_) {
          _closeDatabase();
        }
        rethrow;
      }
    }
    db.execute('''
        CREATE INDEX IF NOT EXISTS image_deletion_audit_recent
        ON image_deletion_audit (time_us DESC, id DESC)
      ''');
    db.execute('''
        CREATE TABLE IF NOT EXISTS image_deletion_audit_maintenance (
          id INTEGER PRIMARY KEY CHECK (id = 1), day INTEGER NOT NULL
        )
      ''');
  }

  static void _log(String action, Object error, StackTrace stack) {
    developer.log(
      'Image deletion audit $action failed',
      name: 'ImageDeletionAudit',
      error: error,
      stackTrace: stack,
    );
  }
}
