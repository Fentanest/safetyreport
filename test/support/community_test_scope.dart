import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/local_db_service.dart';

/// 시험용 community scope 루트 주입 (강제 복원).
///
/// [_open() → resetLegacyDatabase] 내부 회전이 쓸 루트를 지정한다.
/// 직접 여는 호출(`CommunityStore.open` 등)은 매 호출의 `scopeRoot` 명시
/// 인자로 넘기고, 이 헬퍼는 인자를 흘릴 수 없는 내부 경로 전용이다.
/// `addTearDown`으로 null 복원을 보장하므로 setUp/tearDown 누락에도 같은
/// isolate의 다른 시험으로 새지 않는다. 제품 기본값(null = 플랫폼 확정
/// 경로, 데스크탑은 typed 거절)을 가리지 않는다.
Future<String> useCommunityScopeRoot(Directory dir) async {
  final scope = '${dir.path}/scope';
  LocalDbService.communityScopeRootForTest = scope;
  addTearDown(() {
    if (identical(LocalDbService.communityScopeRootForTest, scope)) {
      LocalDbService.communityScopeRootForTest = null;
    }
  });
  return scope;
}
