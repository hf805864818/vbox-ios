/// 数据层：搜索历史仓储实现（SQLite）。
///
/// 契约：`contract/schema/schema_v1.sql` 的 `search_history` 表。
library;

import '../../core/errors/failures.dart';
import '../../core/utils/result.dart';
import '../../core/utils/time_utils.dart';
import '../../domain/repositories/search_history_repository.dart';
import '../datasources/local/database_manager.dart';
import '../models/models.dart';

/// 搜索历史仓储实现。
class SearchHistoryRepositoryImpl implements SearchHistoryRepository {
  /// 构造（[database] 便于单测注入）。
  SearchHistoryRepositoryImpl({DatabaseManager? database})
      : _db = database ?? DatabaseManager.instance;

  final DatabaseManager _db;

  static const String _table = SearchHistory.table;

  @override
  Future<Result<List<String>>> recent({int limit = 20}) async {
    try {
      final List<SearchHistory> rows = await _db.recentSearches(limit: limit);
      final List<String> seen = <String>[];
      final List<String> out = <String>[];
      for (final SearchHistory s in rows) {
        final String kw = s.keyword.trim();
        if (kw.isEmpty || seen.contains(kw)) continue;
        seen.add(kw);
        out.add(kw);
      }
      return Success<List<String>>(out);
    } catch (e) {
      return Err<List<String>>(Failure.from(e));
    }
  }

  @override
  Future<Result<int>> add(String keyword) async {
    try {
      final SearchHistory entry = SearchHistory(
        keyword: keyword.trim(),
        searchedAt: TimeUtils.nowUnixSeconds(),
      );
      // 同词去重（对齐 iOS：`if !searchHistory.contains(searchText)` 才写入）：
      // 先删同关键词旧行再插入，使「最近 10 条」的槽位不被重复词占满。
      await _db.delete(
        _table,
        where: 'keyword = ?',
        whereArgs: <Object?>[entry.keyword],
      );
      final int id = await _db.insertSearchHistory(entry);
      // 对齐 iOS `SearchView.performSearch`（MainViews.swift L1712-L1719）：
      // 写入即裁剪，历史只留最近 [maxEntries] 条。旧实现不裁剪，库内无限增长。
      await _pruneBeyondLimit();
      return Success<int>(id);
    } catch (e) {
      return Err<int>(Failure.from(e));
    }
  }

  /// 历史保留条数（对齐 iOS 的 10 条上限）。
  static const int maxEntries = 10;

  /// 裁剪超出 [maxEntries] 的旧记录（按 `searchedAt` 倒序保留最新）。
  Future<void> _pruneBeyondLimit() async {
    // 一次扫 1000 条：正常用户历史最多几十条，一次即可收敛；
    // 极老库里超过 1000 条时，下一次搜索会继续裁剪（不会卡住，只是分几次清完）。
    final List<Map<String, Object?>> stale = await _db.queryAll(
      _table,
      orderBy: 'searchedAt DESC, id DESC',
      limit: 1000,
      offset: maxEntries,
    );
    final List<Object?> ids = stale
        .map((Map<String, Object?> r) => r['id'])
        .whereType<int>()
        .toList(growable: false);
    if (ids.isEmpty) return;
    final String placeholders = List<String>.filled(ids.length, '?').join(',');
    await _db.delete(_table, where: 'id IN ($placeholders)', whereArgs: ids);
  }

  @override
  Future<Result<int>> clear() async {
    try {
      return Success<int>(await _db.delete(
        _table,
        where: '1 = 1',
        whereArgs: const <Object?>[],
      ));
    } catch (e) {
      return Err<int>(Failure.from(e));
    }
  }
}