import 'package:sqflite/sqflite.dart';

/// SQL 식별자(표·열 이름)를 큰따옴표로 감싼다.
/// 식별자 안의 큰따옴표는 두 번 써서 이스케이프한다.
String quoteSqlIdentifier(String identifier) =>
    '"${identifier.replaceAll('"', '""')}"';

/// [table] 의 열 이름 목록을 정의 순서대로 돌려준다(`PRAGMA table_info` 의 `name`).
Future<List<String>> tableColumnNames(
  DatabaseExecutor db,
  String table,
) async {
  final rows = await db.rawQuery(
    'PRAGMA table_info(${quoteSqlIdentifier(table)})',
  );
  return [for (final row in rows) row['name'] as String];
}

/// [table] 에 [column] 열이 있는지.
Future<bool> tableHasColumn(
  DatabaseExecutor db,
  String table,
  String column,
) async => (await tableColumnNames(db, table)).contains(column);

/// 열이 없을 때만 추가한다. 모든 ALTER 오류를 삼키면 열 추가가 실패해도 버전만 올라가
/// 이후 저장이 깨진다. "이미 있음"만 건너뛰고 다른 오류는 그대로 올린다.
Future<void> addColumnIfMissing(
  DatabaseExecutor db,
  String table,
  String column,
  String typeSql,
) async {
  if (await tableHasColumn(db, table, column)) return;
  await db.execute(
    'ALTER TABLE ${quoteSqlIdentifier(table)} ADD COLUMN ${quoteSqlIdentifier(column)} $typeSql',
  );
}
