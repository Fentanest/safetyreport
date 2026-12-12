import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/storage/schema_utils.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Database db;

  setUp(() async {
    db = await databaseFactory.openDatabase(inMemoryDatabasePath);
    await db.execute('CREATE TABLE sample (ID TEXT PRIMARY KEY, name TEXT)');
  });

  tearDown(() async {
    await db.close();
  });

  test('quoteSqlIdentifier wraps and escapes double quotes', () {
    expect(quoteSqlIdentifier('reports'), '"reports"');
    expect(quoteSqlIdentifier('a"b'), '"a""b"');
    expect(quoteSqlIdentifier(''), '""');
  });

  test('tableColumnNames returns column names in definition order', () async {
    await db.execute('ALTER TABLE sample ADD COLUMN extra INTEGER');
    expect(await tableColumnNames(db, 'sample'), ['ID', 'name', 'extra']);
  });

  test('tableColumnNames quotes identifiers safely', () async {
    await db.execute('CREATE TABLE "odd""name" (value TEXT)');
    expect(await tableColumnNames(db, 'odd"name'), ['value']);
  });

  test('tableHasColumn distinguishes present and absent columns', () async {
    expect(await tableHasColumn(db, 'sample', 'name'), isTrue);
    expect(await tableHasColumn(db, 'sample', 'missing'), isFalse);
  });

  test('addColumnIfMissing adds an absent column', () async {
    await addColumnIfMissing(db, 'sample', 'note', 'TEXT');
    expect(await tableColumnNames(db, 'sample'), ['ID', 'name', 'note']);
    final rows = await db.rawQuery('PRAGMA table_info("sample")');
    expect(rows.firstWhere((r) => r['name'] == 'note')['type'], 'TEXT');
  });

  test('addColumnIfMissing leaves an existing column untouched', () async {
    await addColumnIfMissing(db, 'sample', 'name', 'INTEGER');
    expect(await tableColumnNames(db, 'sample'), ['ID', 'name']);
    final rows = await db.rawQuery('PRAGMA table_info("sample")');
    expect(rows.firstWhere((r) => r['name'] == 'name')['type'], 'TEXT');
  });
}
