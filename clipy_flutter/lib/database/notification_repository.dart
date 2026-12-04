import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../models.dart';
import 'app_database.dart';

class NotificationPackageGroup {
  final String packageName;
  final String appName;
  final int count;
  final int latestPostTime;

  const NotificationPackageGroup({
    required this.packageName,
    required this.appName,
    required this.count,
    required this.latestPostTime,
  });
}

/// Result of [NotificationRepository.upsert].
class NotificationUpsertResult {
  final bool accepted;

  /// Local entries removed because this post replaces them (same slot / WeChat
  /// conversation). Callers should dismiss these on peers before posting new.
  final List<NotificationEntry> replaced;

  const NotificationUpsertResult({
    required this.accepted,
    this.replaced = const [],
  });

  static const rejected = NotificationUpsertResult(accepted: false);
}

class NotificationRepository {
  NotificationRepository._() : _database = null;
  NotificationRepository.forDatabase(Database database) : _database = database;
  final Database? _database;
  static final NotificationRepository instance = NotificationRepository._();

  static const duplicateWindowMs = 30000;

  /// Hard cap so long-running installs don't grow the DB without bound.
  static const maxRows = 5000;

  /// WeChat updates the same conversation notification in-place (same person /
  /// same chat title). Treat those as replacements, not new history rows.
  static const wechatPackageName = 'com.tencent.mm';
  int _insertsSinceTrim = 0;

  Future<Database> get _db async =>
      _database ?? await AppDatabase.instance.database;

  NotificationEntry _fromRow(Map<String, Object?> row) {
    Map<String, dynamic> extras = const {};
    try {
      final decoded = jsonDecode(row['extras_json'] as String? ?? '{}');
      if (decoded is Map) {
        extras = Map<String, dynamic>.from(decoded);
      }
    } catch (_) {
      extras = const {};
    }
    final archivedCol = (row['is_archived'] as int? ?? 0) == 1;
    final archivedExtra =
        extras['clipyArchived'] == true ||
        extras['clipyArchived']?.toString() == 'true';
    return NotificationEntry(
      id: row['id'] as String,
      notificationKey: row['notification_key'] as String?,
      packageName: row['package_name'] as String,
      appName: row['app_name'] as String,
      title: row['title'] as String,
      subtitle: row['subtitle'] as String?,
      body: row['body'] as String,
      postTime: row['post_time'] as int,
      groupKey: row['group_key'] as String?,
      isClearable: (row['is_clearable'] as int? ?? 1) == 1,
      isArchived: archivedCol || archivedExtra,
      syncState: (row['sync_state'] as int? ?? 0),
      extras: extras,
    );
  }

  Map<String, Object?> _toRow(NotificationEntry entry) {
    final extras = Map<String, dynamic>.from(entry.extras);
    if (entry.isArchived) {
      extras['clipyArchived'] = true;
    } else {
      extras.remove('clipyArchived');
    }
    return {
      'id': entry.id,
      'notification_key': entry.notificationKey,
      'package_name': entry.packageName,
      'app_name': entry.appName,
      'title': entry.title,
      'subtitle': entry.subtitle,
      'body': entry.body,
      'post_time': entry.postTime,
      'group_key': entry.groupKey,
      'is_clearable': entry.isClearable ? 1 : 0,
      'is_archived': entry.isArchived ? 1 : 0,
      'sync_state': entry.syncState,
      'extras_json': jsonEncode(extras),
    };
  }

  bool _isEmpty(NotificationEntry entry) {
    return entry.title.trim().isEmpty &&
        (entry.subtitle ?? '').trim().isEmpty &&
        entry.body.trim().isEmpty &&
        entry.extras.entries
            .where((entry) => !entry.key.startsWith('clipyWindows'))
            .every((entry) => entry.value.toString().trim().isEmpty);
  }

  /// Upserts a notification entry.
  ///
  /// Returns [NotificationUpsertResult.rejected] when the entry is an exact
  /// re-send of something we already have (identical content).
  ///
  /// WeChat (`com.tencent.mm`) in-place updates: the previous snapshot is kept
  /// with [NotificationEntry.isArchived]=true and a unique notificationKey, so
  /// every message stays in history. Other apps still replace the same slot.
  ///
  /// [NotificationUpsertResult.replaced] lists entries that were deleted (and
  /// should be dismissed on peers). Archived WeChat snapshots are not listed.
  Future<NotificationUpsertResult> upsert(NotificationEntry entry) async {
    if (_isEmpty(entry)) return NotificationUpsertResult.rejected;
    final db = await _db;
    return db.transaction((txn) async {
      final replaced = <NotificationEntry>[];

      final byId = await txn.query(
        'notifications',
        where: 'id = ?',
        whereArgs: [entry.id],
        limit: 1,
      );
      if (byId.isNotEmpty) {
        final existing = _fromRow(byId.first);
        if (_isDuplicate(existing, entry)) {
          return NotificationUpsertResult.rejected;
        }
        await txn.update(
          'notifications',
          _toRow(entry),
          where: 'id = ?',
          whereArgs: [entry.id],
        );
        return const NotificationUpsertResult(accepted: true);
      }

      // Same notification slot (stable Android sbn.key).
      final key = entry.notificationKey;
      if (key != null && key.isNotEmpty) {
        final byKey = await txn.query(
          'notifications',
          where: 'notification_key = ?',
          whereArgs: [key],
          limit: 1,
        );
        if (byKey.isNotEmpty) {
          final existing = _fromRow(byKey.first);
          if (_isDuplicate(existing, entry)) {
            return NotificationUpsertResult.rejected;
          }
          if (entry.packageName == wechatPackageName) {
            // Keep prior WeChat message as archived history; free the live key.
            await _archiveInPlace(txn, existing);
          } else {
            replaced.add(existing);
            await txn.delete(
              'notifications',
              where: 'id = ?',
              whereArgs: [existing.id],
            );
          }
        }
      }

      final dupRows = await txn.query(
        'notifications',
        where: 'package_name = ?',
        whereArgs: [entry.packageName],
        orderBy: 'post_time DESC',
        limit: 50,
      );
      for (final row in dupRows) {
        final existing = _fromRow(row);
        if (_isDuplicate(existing, entry)) {
          // Exact content re-send — ignore. Never delete archived WeChat history.
          return NotificationUpsertResult.rejected;
        }
      }

      await txn.insert(
        'notifications',
        _toRow(entry),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      _insertsSinceTrim++;
      if (_insertsSinceTrim >= 50) {
        _insertsSinceTrim = 0;
        await _trimToLimit(txn);
      }
      return NotificationUpsertResult(accepted: true, replaced: replaced);
    });
  }

  /// Detach a live notification slot so a newer WeChat update can use the same
  /// Android key, while keeping the old message as a distinct history row.
  Future<void> _archiveInPlace(
    DatabaseExecutor db,
    NotificationEntry existing,
  ) async {
    if (existing.isArchived) return;
    final archived = existing.copyWith(
      notificationKey: 'clipy-archived:${existing.id}',
      isArchived: true,
    );
    await db.update(
      'notifications',
      _toRow(archived),
      where: 'id = ?',
      whereArgs: [existing.id],
    );
  }

  Future<void> _trimToLimit(DatabaseExecutor db) async {
    final thresholdRow = await db.rawQuery(
      'SELECT post_time FROM notifications ORDER BY post_time DESC LIMIT 1 OFFSET ?',
      [maxRows],
    );
    if (thresholdRow.isEmpty) return;
    final threshold = thresholdRow.first['post_time'] as int;
    await db.delete(
      'notifications',
      where: 'post_time < ?',
      whereArgs: [threshold],
    );
  }

  /// True when [incoming] is an exact content re-send of [existing].
  ///
  /// IMPORTANT: same Android `notificationKey` alone is NOT a duplicate.
  /// Messaging apps reuse the StatusBarNotification key when a second message
  /// arrives and the system folds/stacks the notification — content changes
  /// but the key stays the same. Treating key equality as duplicate dropped
  /// those folded updates on Xiaomi and similar OEMs.
  bool _isDuplicate(NotificationEntry existing, NotificationEntry incoming) {
    return existing.title.trim() == incoming.title.trim() &&
        (existing.subtitle ?? '').trim() == (incoming.subtitle ?? '').trim() &&
        existing.body.trim() == incoming.body.trim() &&
        existing.groupKey == incoming.groupKey;
  }

  Future<int> count() async {
    final result = await (await _db).rawQuery(
      'SELECT COUNT(*) AS c FROM notifications',
    );
    return Sqflite.firstIntValue(result) ?? 0;
  }

  Future<List<NotificationPackageGroup>> fetchPackageGroups({
    required int offset,
    required int limit,
  }) async {
    final rows = await (await _db).rawQuery(
      '''
      SELECT package_name, app_name, COUNT(*) AS cnt, MAX(post_time) AS latest
      FROM notifications
      GROUP BY package_name
      ORDER BY latest DESC
      LIMIT ? OFFSET ?
    ''',
      [limit, offset],
    );
    return rows
        .map(
          (row) => NotificationPackageGroup(
            packageName: row['package_name'] as String,
            appName: row['app_name'] as String,
            count: row['cnt'] as int,
            latestPostTime: row['latest'] as int,
          ),
        )
        .toList();
  }

  Future<int> packageGroupCount() async {
    final result = await (await _db).rawQuery(
      'SELECT COUNT(DISTINCT package_name) AS c FROM notifications',
    );
    return Sqflite.firstIntValue(result) ?? 0;
  }

  Future<List<NotificationEntry>> fetchByPackage(
    String packageName, {
    required int offset,
    required int limit,
  }) async {
    final rows = await (await _db).query(
      'notifications',
      where: 'package_name = ?',
      whereArgs: [packageName],
      orderBy: 'post_time DESC',
      limit: limit,
      offset: offset,
    );
    return rows.map(_fromRow).toList();
  }

  Future<List<NotificationEntry>> fetchPage({
    required int offset,
    required int limit,
    String query = '',
    bool unreadOnly = false,
  }) async {
    final trimmed = query.trim();
    final escaped = trimmed
        .replaceAll(r'\', r'\\')
        .replaceAll('%', r'\%')
        .replaceAll('_', r'\_');
    final pattern = '%$escaped%';
    final conditions = [
      if (unreadOnly)
        "COALESCE(json_extract(extras_json, '\$.clipyWindowsRead'), 0) = 0",
      if (trimmed.isNotEmpty)
        "(app_name LIKE ? ESCAPE '\\' OR package_name LIKE ? ESCAPE '\\' OR title LIKE ? ESCAPE '\\' OR subtitle LIKE ? ESCAPE '\\' OR body LIKE ? ESCAPE '\\')",
    ];
    final rows = await (await _db).query(
      'notifications',
      where: conditions.isEmpty ? null : conditions.join(' AND '),
      whereArgs: trimmed.isEmpty ? null : List.filled(5, pattern),
      orderBy: 'post_time DESC, id DESC',
      limit: limit,
      offset: offset,
    );
    return rows.map(_fromRow).toList();
  }

  /// Local read state lives with its notification, so deletion/retention also
  /// removes it. No separate ever-growing ID cache or cross-platform sync bit.
  Future<void> markWindowsRead(String id) async {
    await (await _db).rawUpdate(
      "UPDATE notifications SET extras_json = json_set(extras_json, '\$.clipyWindowsRead', 1) WHERE id = ?",
      [id],
    );
  }

  Future<List<Map<String, Object?>>> windowsSourceSummary() async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
    return (await _db).rawQuery(
      '''
      SELECT json_extract(extras_json, '\$.clipyWindowsSourceId') AS sourceId,
        json_extract(extras_json, '\$.clipyWindowsSourceName') AS sourceName,
        COUNT(*) AS total,
        SUM(CASE WHEN COALESCE(json_extract(extras_json, '\$.clipyWindowsRead'), 0) = 0 THEN 1 ELSE 0 END) AS unread,
        SUM(CASE WHEN COALESCE(json_extract(extras_json, '\$.clipyWindowsReceivedAt'), post_time) >= ? THEN 1 ELSE 0 END) AS today
      FROM notifications GROUP BY sourceId ORDER BY MAX(post_time) DESC
    ''',
      [today],
    );
  }

  Future<void> removeById(String id) async {
    await (await _db).delete('notifications', where: 'id = ?', whereArgs: [id]);
  }

  Future<void> removeByNotificationKey(String key) async {
    await (await _db).delete(
      'notifications',
      where: 'notification_key = ?',
      whereArgs: [key],
    );
  }

  /// Apply a remote dismiss only to the notification identified by the sender.
  /// A request without a key must not erase an entire application's history.
  Future<int> removeMatching(NotificationDismissRequest request) async {
    final key = request.notificationKey;
    final group = request.groupKey;
    if (request.packageName.isEmpty) return 0;
    if (key != null && key.isNotEmpty) {
      return (await _db).delete(
        'notifications',
        where: 'package_name = ? AND notification_key = ?',
        whereArgs: [request.packageName, key],
      );
    }
    if (group != null && group.isNotEmpty) {
      return (await _db).delete(
        'notifications',
        where: 'package_name = ? AND group_key = ?',
        whereArgs: [request.packageName, group],
      );
    }
    return 0;
  }

  Future<void> clearAll() async {
    await (await _db).delete('notifications');
  }

  Future<List<String>> distinctPackageNames() async {
    final rows = await (await _db).rawQuery(
      'SELECT DISTINCT package_name FROM notifications ORDER BY package_name',
    );
    return rows.map((r) => r['package_name'] as String).toList();
  }

  // ---- Sync state tracking ----

  /// Mac ack 确认送达后，把对应通知标记为已同步（sync_state=1）。
  /// 已标记的通知不会被 backfill 重复补发。
  Future<void> markSynced(String id) async {
    await (await _db).update(
      'notifications',
      {'sync_state': 1},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// 返回当前 pending 同步队列里的全部 notification_id 集合。
  /// backfill 时用它排除"已在队列里、无需重复补"的通知。
  Future<Set<String>> fetchPendingSyncIds() async {
    final rows = await (await _db).query(
      'pending_notification_sync',
      columns: ['notification_id'],
    );
    return rows.map((r) => r['notification_id'] as String).toSet();
  }

  /// backfill 数据源：返回 sync_state=0（尚未被 Mac ack）且符合同步条件
  /// 且在 [withinDays] 天内的通知，按时间正序（先发先补）。
  ///
  /// 调用方（NotificationManager._backfillMissingToPendingSync）会进一步
  /// 过滤掉已在 pending_notification_sync 队列里的条目。
  Future<List<NotificationEntry>> fetchUnsynced({
    required bool Function(String packageName) shouldSync,
    int withinDays = 2,
    String? selfPackageName,
  }) async {
    final cutoff = DateTime.now()
        .subtract(Duration(days: withinDays))
        .millisecondsSinceEpoch;
    final rows = await (await _db).query(
      'notifications',
      where: 'sync_state = 0 AND post_time >= ?',
      whereArgs: [cutoff],
      orderBy: 'post_time ASC',
      limit: 200,
    );
    final result = <NotificationEntry>[];
    for (final row in rows) {
      final entry = _fromRow(row);
      if (entry.isArchived) continue; // 归档的历史快照不补发
      if (selfPackageName != null && entry.packageName == selfPackageName) {
        continue;
      }
      if (!shouldSync(entry.packageName)) continue;
      result.add(entry);
    }
    return result;
  }

  // ---- Pending notification sync (offline delivery queue) ----

  Future<void> insertPendingSync({
    required String notificationId,
    required String content,
    required String hash,
  }) async {
    final db = await _db;
    await db.insert('pending_notification_sync', {
      'notification_id': notificationId,
      'content': content,
      'hash': hash,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> removePendingSync(String notificationId) async {
    await (await _db).delete(
      'pending_notification_sync',
      where: 'notification_id = ?',
      whereArgs: [notificationId],
    );
  }

  Future<List<Map<String, dynamic>>> fetchAllPendingSync() async {
    return (await _db).query(
      'pending_notification_sync',
      orderBy: 'created_at ASC',
    );
  }

  /// Cheap EXISTS probe for the flush fast path — fetchAllPendingSync would
  /// materialize up to 500 rows on every syncTick.
  Future<bool> hasPendingSync() async {
    final rows = await (await _db).rawQuery(
      'SELECT 1 FROM pending_notification_sync LIMIT 1',
    );
    return rows.isNotEmpty;
  }

  /// Remove entries older than [maxAgeDays] and trim to [maxRows].
  Future<void> cleanOldPendingSync({
    int maxAgeDays = 7,
    int maxRows = 500,
  }) async {
    final db = await _db;
    final cutoff = DateTime.now()
        .subtract(Duration(days: maxAgeDays))
        .millisecondsSinceEpoch;
    await db.delete(
      'pending_notification_sync',
      where: 'created_at < ?',
      whereArgs: [cutoff],
    );
    final count =
        Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM pending_notification_sync'),
        ) ??
        0;
    if (count > maxRows) {
      await db.rawDelete(
        'DELETE FROM pending_notification_sync WHERE notification_id IN '
        '(SELECT notification_id FROM pending_notification_sync '
        'ORDER BY created_at ASC LIMIT ?)',
        [count - maxRows],
      );
    }
  }
}
