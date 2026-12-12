import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:safetyreport/services/db_export_location.dart';

class _TempPaths extends PathProviderPlatform {
  _TempPaths(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const tempRoot = '/synthetic/temporary';
  late PathProviderPlatform previousPaths;

  setUp(() {
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TempPaths(tempRoot);
  });

  tearDown(() {
    PathProviderPlatform.instance = previousPaths;
  });

  test('stage rejects a parent traversal', () async {
    await expectLater(
      DbExportLocation.stage('../escape.db'),
      throwsArgumentError,
    );
  });

  test('stage rejects a forward slash separator', () async {
    await expectLater(
      DbExportLocation.stage('sub/file.db'),
      throwsArgumentError,
    );
  });

  test('stage rejects a backslash separator', () async {
    await expectLater(
      DbExportLocation.stage(r'sub\file.db'),
      throwsArgumentError,
    );
  });

  test('stage rejects traversal in the middle of a name', () async {
    await expectLater(DbExportLocation.stage('a/../b.db'), throwsArgumentError);
  });

  test('stage rejects an empty stem', () async {
    await expectLater(DbExportLocation.stage('.db'), throwsArgumentError);
  });

  test('stage rejects a NUL character', () async {
    await expectLater(
      DbExportLocation.stage('bad\x00name.db'),
      throwsArgumentError,
    );
  });

  test(
    'stage keeps a plain file name directly under the temporary folder',
    () async {
      final file = await DbExportLocation.stage('fixture.db');
      expect(file.path, '$tempRoot/fixture.db');
    },
  );

  test('stage keeps a generated backup file name', () async {
    final file = await DbExportLocation.stage(
      'safetyreport_20261212_154500.db',
    );
    expect(file.path, '$tempRoot/safetyreport_20261212_154500.db');
  });

  test('stage still rejects a non .db file name', () async {
    await expectLater(
      DbExportLocation.stage('fixture.txt'),
      throwsArgumentError,
    );
  });

  test('stage keeps the existing error message for non .db input', () async {
    await expectLater(
      DbExportLocation.stage('fixture.txt'),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          'DB 내보내기 파일이 아니에요.',
        ),
      ),
    );
  });

  test('stage returns a File type', () async {
    final file = await DbExportLocation.stage('fixture.db');
    expect(file, isA<File>());
  });
}
