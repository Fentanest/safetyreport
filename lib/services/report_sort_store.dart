import 'package:sqflite/sqflite.dart';

import '../models/report_sort.dart';

Future<void> createReportSortTable(
  DatabaseExecutor d,
  String table, {
  bool temporary = false,
  bool payload = false,
}) => d.execute(
  'CREATE ${temporary ? 'TEMP' : ''} TABLE IF NOT EXISTS $table('
  'sort_id TEXT PRIMARY KEY,report_no TEXT,fine INTEGER,rating INTEGER,supplement INTEGER,'
  'report_date TEXT,occurrence_date TEXT,response_date TEXT,supplement_requested_at TEXT${payload ? ', payload TEXT NOT NULL' : ''})',
);
Future<void> indexReportSortTable(
  DatabaseExecutor d,
  String table, {
  bool temporary = false,
}) async {
  for (final field in ReportSortField.values.where(
    (f) => f != ReportSortField.duplicateCount,
  )) {
    final col = field.column;
    await d.execute(
      'CREATE INDEX IF NOT EXISTS ${temporary ? 'temp.' : ''}${table}_$col '
      'ON $table(($col IS NULL), $col,report_no DESC,sort_id DESC)',
    );
  }
}
