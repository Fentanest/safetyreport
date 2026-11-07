import 'app_storage_scope.dart';
import 'file_storage.dart';

import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// `mysafetyreport` 산출물 디렉토리 단일 소스.
///
/// Reading uses side-effect-free descriptors. Stage-A writes use the storage
/// module; the two legacy directory creators remain pinned for stages B/C.
class AppStoragePaths {
  AppStoragePaths._();

  /// 상세 원본 사본(사람이 보는 JSON) 하위 디렉터리 이름(명세 1-4·4절).
  /// 앱 내부 application support 아래 `raw_details/<ID>.json`.
  static const rawDetailsSubdir = 'raw_details';

  /// 모든 새 원본 쓰기의 기본 경로. 예전 공용 폴더의 조건부 정리는 저장 모듈이 따로 맡는다.
  static Future<Directory> rawDetailsDirectory() async {
    final support = await getApplicationSupportDirectory();
    return PrivateFiles.ensureDirectory(
      Directory('${support.path}/$rawDetailsSubdir'),
    );
  }

  static const _exportsFolder = isStagingBuild
      ? 'mysafetyreport-staging'
      : 'mysafetyreport';
  static const _documentsRoot = '/storage/emulated/0/$exportsDisplayLabel';
  static const _downloadRoot = '/storage/emulated/0/Download/$_exportsFolder';

  /// B/C 호환 경로. Documents 생성만 유지하고 다른 폴더로 바꾸지 않는다.
  /// A단계 저장은 이 경로를 쓰지 않고 PublicFileStorage.publish를 호출한다.
  static Directory exportsRoot() =>
      PublicFileStorage.legacyPublicDirectory(_documentsRoot);

  /// Read both public roots without creating, moving or removing legacy files.
  static List<Directory> get exportRootsForReading => [
    Directory(_documentsRoot),
    Directory(_downloadRoot),
  ];

  /// sunwi/ 처럼 기능별 하위 디렉토리. [subdir] 는 슬래시 없는 단일 이름이어야 한다.
  static Directory subDir(String subdir) {
    if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(subdir)) {
      throw ArgumentError.value(subdir, 'subdir');
    }
    return PublicFileStorage.legacyPublicDirectory('$_documentsRoot/$subdir');
  }

  /// UI 안내 문구용 표시 경로 ("Documents/mysafetyreport").
  static const exportsDisplayLabel = 'Documents/$_exportsFolder';
}
