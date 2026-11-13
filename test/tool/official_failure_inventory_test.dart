// 아이폰의 공식 연결 실패(전송 오류·지원 대기)를 삼키는 처리 지점의 재고 검사.
//
// ── 이 검사가 보는 범위 ──
// 두 가지 방법의 합집합이다. 둘 다 `lib/` 전체를 구문으로 파싱한다(AST, analyzer).
// (A) 직접 import: [_roots] 중 하나를 import 하는 파일에서, try 안에서 [_officialCall] 식별자를 부르는 지점.
// (B) 도달 계산(전이 2단계, 사람이 적은 목록이 아니다): [_reachRoots] 파일이 선언한 공개 함수·메서드를
//     'Class.name'(전역 함수는 '.name')으로 뽑아 시작 집합으로 삼고, lib 전체에서 그 키를 부르는 함수를 1단계씩
//     두 번 더해 간다. 호출은 `Class.name(...)`(한정 호출), 같은 클래스 안의 한정 없는 호출, 생성자 `Class.new`
//     로 매칭한다. 이 집합의 호출을 try 본문·Future 대상·콜백에 담은 지점이 대상이다.
// 지점의 종류: 넓은 catch(형식 없음·Object·Exception·UserFacingError), catchError, unawaited(...) 의 인자,
// onError 인자, Timer 의 async 콜백.
// 규칙: 대상 지점은 (1) 오류 종류·안내를 보존하거나(isOfficialIosFailure/officialFailureMessage/userMessage/
// UserFacingError/userErrorMessage/describeLoginFailure 를 쓰거나 rethrow), (2) [_manifest]에 지점별 이유·owner·
// 검증 시험 이름과 함께 올라 있어야 한다. 새 지점·본문이 바뀐 지점·사라진 지점은 목록과 달라져 실패한다.
// 파일 전체 예외는 없다. 지점 식별은 파일+감싸는 선언+종류+순번+본문 해시다(줄 번호가 아니다).
// ── 이 검사가 못 보는 범위(빠짐없다고 읽지 말 것) ──
// 구문만 본다(형식 해석·진짜 호출 그래프 없음). 변수를 통한 인스턴스 호출(`client.send(...)`)은 이름으로
// 이어지지 않아 (B)에서 놓친다(전송 계층 안의 그런 지점은 (A)와 사람이 판정한 표로 다룬다). 콜백 인자로
// 넘긴 함수·동적 호출·다른 패키지의 간접 호출, 오류를 삼키는 다른 모양(onError 없는 then 의 두 번째 인자 등)은 보지 않는다.
// 새 공식 연결 진입점은 [_reachRoots] 파일에 선언되면 자동으로 들어오지만, 그 밖 파일에 생기면 (A) 식별자 또는
// [_reachRoots] 를 함께 넓혀야 한다. (Astra 설계의 'AST 경로' 대신 'file+선언+종류+순번+본문 해시'를 쓴 이유:
// AST 경로는 무관한 편집에도 바뀌어 유지 비용이 크고, 본문 해시와 선언 안 순번이 같은 변경 감지를 한다.)
// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const _roots = [
  'official_ios_transport.dart',
  'official_ios_failure.dart',
  'safepeople_client_identity.dart',
  'standalone_api_service.dart',
  'standalone_auth_service.dart',
  'safepeople_api_service.dart',
  'photo_capture_time.dart',
  'attachment_cache.dart',
];

/// (B) 도달 계산의 시작: 공식 연결을 직접 만드는 모듈. 이 파일들이 선언한 공개 함수가 시작 집합이다.
const _reachRoots = [
  'official_ios_transport.dart',
  'safepeople_client_identity.dart',
  'standalone_api_service.dart',
  'standalone_auth_service.dart',
  'safepeople_api_service.dart',
  'photo_capture_time.dart',
  'attachment_cache.dart',
  'sunwi_service.dart',
  'ios_video_download.dart',
];

final _officialCall = RegExp(
  r'StandaloneApiService\.|SafepeopleApiService\.|'
  r'StandaloneAuthService\.(login|relogin|ensureValid|refresh|readNative|nativeCred|saveNative)|'
  r'OfficialIos|fetchCaptureTime|collectPhotoCapture|AttachmentCache\.|IosVideoDownload|'
  r'SunwiService\.|fetchAttachment|openAttachment|fetchOfficial|\bclient\.(send|get|post)|'
  r'\.fetchDetail|\.fetchTotalCount|_getWithRetry|_postJson|_read\(|_post\(|_session\(|'
  r'fetchStandalone|refreshSessionIfNeeded|relogin\(',
);
final _preserves = RegExp(
  r'isOfficialIosFailure|officialFailureMessage|userErrorMessage|UserFacingError|'
  r'userMessage|describeLoginFailure|\brethrow\b',
);

class Site {
  Site(this.file, this.decl, this.ordinal, this.kind, this.hash, this.line);
  final String file, decl, kind, hash;
  final int ordinal, line;
  String get id => '$file#$decl#$kind#$ordinal#$hash';
}

class _Collector extends RecursiveAstVisitor<void> {
  _Collector(this.file, this.lines);
  final String file;
  final dynamic lines;
  final sites = <Site>[];
  final _counts = <String, int>{};

  String _decl(AstNode n) {
    for (AstNode? p = n.parent; p != null; p = p.parent) {
      if (p is MethodDeclaration) return p.name.lexeme;
      if (p is FunctionDeclaration) return p.name.lexeme;
      if (p is ConstructorDeclaration) return p.name?.lexeme ?? '<new>';
    }
    return '<top>';
  }

  String _hash(String source) => sha256
      .convert(utf8.encode(source.replaceAll(RegExp(r'\s+'), ' ')))
      .toString()
      .substring(0, 12);

  void _add(AstNode n, String kind, String hashed) {
    final decl = _decl(n);
    final ordinal = _counts.update(
      '$decl#$kind',
      (v) => v + 1,
      ifAbsent: () => 0,
    );
    sites.add(
      Site(file, decl, ordinal, kind, _hash(hashed), lines.getLocation(n.offset).lineNumber),
    );
  }

  @override
  void visitCatchClause(CatchClause n) {
    final type = n.exceptionType?.toString();
    final generic =
        type == null || {'Object', 'Exception', 'UserFacingError'}.contains(type);
    final tryBody = n.parent is TryStatement
        ? (n.parent as TryStatement).body.toSource()
        : '';
    if (generic &&
        _officialCall.hasMatch(tryBody) &&
        !_preserves.hasMatch(n.body.toSource())) {
      _add(n, 'catch', n.toSource());
    }
    super.visitCatchClause(n);
  }

  @override
  void visitMethodInvocation(MethodInvocation n) {
    if (n.methodName.name == 'catchError') {
      final text = n.toSource();
      final target = n.target?.toSource() ?? '';
      if (_officialCall.hasMatch(target) && !_preserves.hasMatch(text)) {
        _add(n, 'catchError', text);
      }
    }
    if (n.methodName.name == 'periodic' || n.methodName.name == 'Timer') {
      for (final a in n.argumentList.arguments) {
        if (a is FunctionExpression && a.body.isAsynchronous) {
          final text = a.toSource();
          if (_officialCall.hasMatch(text) && !_preserves.hasMatch(text)) {
            _add(n, 'timer-async', text);
          }
        }
      }
    }
    super.visitMethodInvocation(n);
  }
}


String? _enclosingClass(AstNode n) {
  for (AstNode? p = n.parent; p != null; p = p.parent) {
    if (p is ClassDeclaration) return p.namePart.typeName.lexeme;
    if (p is ExtensionDeclaration || p is MixinDeclaration) return null;
  }
  return null;
}

class _Decls extends RecursiveAstVisitor<void> {
  final out = <String, AstNode>{};
  @override
  void visitMethodDeclaration(MethodDeclaration n) {
    out['${_enclosingClass(n) ?? ''}.${n.name.lexeme}'] = n;
    super.visitMethodDeclaration(n);
  }

  @override
  void visitFunctionDeclaration(FunctionDeclaration n) {
    if (n.parent is CompilationUnit) out['.${n.name.lexeme}'] = n;
    super.visitFunctionDeclaration(n);
  }
}

class _Calls extends RecursiveAstVisitor<void> {
  _Calls(this.cls);
  final String? cls;
  final keys = <String>{};
  @override
  void visitMethodInvocation(MethodInvocation n) {
    final t = n.target;
    final name = n.methodName.name;
    if (t is SimpleIdentifier) {
      keys.add('${t.name}.$name');
    } else if (t == null) {
      keys.add('${cls ?? ''}.$name');
      keys.add('.$name');
    }
    super.visitMethodInvocation(n);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression n) {
    keys.add('${n.constructorName.type.name.lexeme}.new');
    super.visitInstanceCreationExpression(n);
  }
}

/// 시작 집합에서 [rounds] 단계 전이한 도달 키 집합.
Set<String> computeReach(Map<String, CompilationUnit> units, {int rounds = 2}) {
  var reach = <String>{};
  for (final e in units.entries) {
    if (!_reachRoots.any((r) => e.key.endsWith('/$r'))) continue;
    final d = _Decls();
    e.value.accept(d);
    reach.addAll(d.out.keys.where((k) => !k.contains('._')));
  }
  for (var r = 0; r < rounds; r++) {
    final next = <String>{...reach};
    for (final e in units.entries) {
      final d = _Decls();
      e.value.accept(d);
      for (final en in d.out.entries) {
        if (en.key.contains('._')) continue;
        final cls = en.key.split('.').first;
        final c = _Calls(cls.isEmpty ? null : cls);
        en.value.accept(c);
        if (c.keys.any(reach.contains)) next.add(en.key);
      }
    }
    reach = next;
  }
  return reach;
}

class _ReachCollector extends RecursiveAstVisitor<void> {
  _ReachCollector(this.file, this.lines, this.reach);
  final String file;
  final dynamic lines;
  final Set<String> reach;
  final sites = <Site>[];
  final _counts = <String, int>{};

  bool _reaches(AstNode n) {
    final c = _Calls(_enclosingClass(n));
    n.accept(c);
    return c.keys.any(reach.contains);
  }

  String _decl(AstNode n) {
    for (AstNode? p = n.parent; p != null; p = p.parent) {
      if (p is MethodDeclaration) return p.name.lexeme;
      if (p is FunctionDeclaration) return p.name.lexeme;
      if (p is ConstructorDeclaration) return p.name?.lexeme ?? '<new>';
    }
    return '<top>';
  }

  void _add(AstNode n, String kind, String source) {
    final decl = _decl(n);
    final ordinal = _counts.update('$decl#$kind', (v) => v + 1, ifAbsent: () => 0);
    final hash = sha256
        .convert(utf8.encode(source.replaceAll(RegExp(r'\s+'), ' ')))
        .toString()
        .substring(0, 12);
    sites.add(Site(file, decl, ordinal, kind, hash, lines.getLocation(n.offset).lineNumber));
  }

  @override
  void visitCatchClause(CatchClause n) {
    final type = n.exceptionType?.toString();
    final generic =
        type == null || {'Object', 'Exception', 'UserFacingError'}.contains(type);
    final t = n.parent;
    if (generic &&
        t is TryStatement &&
        _reaches(t.body) &&
        !_preserves.hasMatch(n.body.toSource())) {
      _add(n, 'reach-catch', n.toSource());
    }
    super.visitCatchClause(n);
  }

  @override
  void visitMethodInvocation(MethodInvocation n) {
    final name = n.methodName.name;
    if (name == 'catchError' &&
        n.target != null &&
        _reaches(n.target!) &&
        !_preserves.hasMatch(n.toSource())) {
      _add(n, 'reach-catchError', n.toSource());
    }
    if (name == 'unawaited') {
      final a = n.argumentList.arguments;
      if (a.isNotEmpty && _reaches(a.first)) _add(n, 'reach-unawaited', n.toSource());
    }
    if (name == 'periodic' || name == 'Timer') {
      for (final a in n.argumentList.arguments) {
        if (a is FunctionExpression &&
            a.body.isAsynchronous &&
            _reaches(a) &&
            !_preserves.hasMatch(a.toSource())) {
          _add(n, 'reach-timer-async', a.toSource());
        }
      }
    }
    super.visitMethodInvocation(n);
  }

  @override
  void visitNamedExpression(NamedExpression n) {
    if (n.name.label.name == 'onError' && n.parent?.parent != null && _reaches(n.parent!.parent!)) {
      _add(n, 'reach-onError', n.toSource());
    }
    super.visitNamedExpression(n);
  }
}

List<Site> scan() {
  final out = <Site>[];
  final files =
      Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  final parsed = {
    for (final f in files)
      f.path: parseString(content: f.readAsStringSync(), throwIfDiagnostics: false),
  };
  final reach = computeReach({for (final e in parsed.entries) e.key: e.value.unit});
  for (final e in parsed.entries) {
    final src = File(e.key).readAsStringSync();
    if (_roots.any((r) => src.contains("/$r'") || src.contains("'$r'"))) {
      final c = _Collector(e.key, e.value.lineInfo);
      e.value.unit.accept(c);
      out.addAll(c.sites);
    }
    final r = _ReachCollector(e.key, e.value.lineInfo, reach);
    e.value.unit.accept(r);
    out.addAll(r.sites);
  }
  // 같은 지점을 두 방법이 모두 잡으면 하나로 센다(파일+선언+본문 해시가 같은 것).
  final seen = <String>{};
  final unique = <Site>[];
  for (final site in out) {
    if (seen.add('${site.file}#${site.decl}#${site.hash}')) unique.add(site);
  }
  return unique;
}

/// 의도된 무시/별도 소유 — 지점별 이유·owner·검증 시험. id 는 file#선언#종류#순번#본문해시.
const _manifest = <Map<String, String>>[
  {
    'id': 'lib/community/raw_backfill_runtime.dart#_loginPause#reach-catch#0#c8a11817cb86',
    'reason': 'StandaloneAuthService.lastReloginStatus()는 마지막 로그인 결과를 SharedPreferences 에서 읽는 로컬 처리다(공식 연결 없음). 이름이 도달 집합과 겹쳐 잡힌 것이다.',
    'owner': 'RawBackfillRuntime',
    'test': 'needsManualLogin: paused for an hour and flagged',
  },
  {
    'id': 'lib/community/raw_backfill_runtime.dart#_plan#reach-catchError#0#20a0160e854f',
    'reason': 'run()의 결과를 버리는 예약용 호출이다. 오류는 run() 안에서 marker(중단 사유·안내)로 기록되고, 아이폰의 공식 연결 실패는 BackfillPaused(notice)로 올라와 그 marker 에 남는다. catchError 는 run() 밖으로 새는 예외가 처리되지 않은 오류가 되지 않게만 한다.',
    'owner': 'RawBackfillRuntime.run (marker·BackfillProgress)',
    'test': 'in the list step pauses with its notice',
  },
  {
    'id': 'lib/community/raw_backfill_runtime.dart#_plan#reach-unawaited#0#5e776ddaa793',
    'reason': 'run()의 결과를 버리는 예약용 호출이다. 오류는 run() 안에서 marker(중단 사유·안내)로 기록되고, 아이폰의 공식 연결 실패는 BackfillPaused(notice)로 올라와 그 marker 에 남는다. catchError 는 run() 밖으로 새는 예외가 처리되지 않은 오류가 되지 않게만 한다.',
    'owner': 'RawBackfillRuntime.run (marker·BackfillProgress)',
    'test': 'in the list step pauses with its notice',
  },
  {
    'id': 'lib/community/raw_backfill_runtime.dart#run#reach-catch#0#c8a11817cb86',
    'reason': 'StandaloneAuthService.lastReloginStatus()는 마지막 로그인 결과를 SharedPreferences 에서 읽는 로컬 처리다(공식 연결 없음). 이름이 도달 집합과 겹쳐 잡힌 것이다.',
    'owner': 'RawBackfillRuntime',
    'test': 'needsManualLogin: paused for an hour and flagged',
  },
  {
    'id': 'lib/community/raw_backfill_runtime.dart#start#reach-catchError#0#20a0160e854f',
    'reason': 'run()의 결과를 버리는 예약용 호출이다. 오류는 run() 안에서 marker(중단 사유·안내)로 기록되고, 아이폰의 공식 연결 실패는 BackfillPaused(notice)로 올라와 그 marker 에 남는다. catchError 는 run() 밖으로 새는 예외가 처리되지 않은 오류가 되지 않게만 한다.',
    'owner': 'RawBackfillRuntime.run (marker·BackfillProgress)',
    'test': 'in the list step pauses with its notice',
  },
  {
    'id': 'lib/community/raw_backfill_runtime.dart#start#reach-unawaited#0#5e776ddaa793',
    'reason': 'run()의 결과를 버리는 예약용 호출이다. 오류는 run() 안에서 marker(중단 사유·안내)로 기록되고, 아이폰의 공식 연결 실패는 BackfillPaused(notice)로 올라와 그 marker 에 남는다. catchError 는 run() 밖으로 새는 예외가 처리되지 않은 오류가 되지 않게만 한다.',
    'owner': 'RawBackfillRuntime.run (marker·BackfillProgress)',
    'test': 'in the list step pauses with its notice',
  },
  {
    'id': 'lib/community/raw_backfill_runtime.dart#wake#reach-catchError#0#20a0160e854f',
    'reason': 'run()의 결과를 버리는 예약용 호출이다. 오류는 run() 안에서 marker(중단 사유·안내)로 기록되고, 아이폰의 공식 연결 실패는 BackfillPaused(notice)로 올라와 그 marker 에 남는다. catchError 는 run() 밖으로 새는 예외가 처리되지 않은 오류가 되지 않게만 한다.',
    'owner': 'RawBackfillRuntime.run (marker·BackfillProgress)',
    'test': 'in the list step pauses with its notice',
  },
  {
    'id': 'lib/community/raw_backfill_runtime.dart#wake#reach-unawaited#0#5e776ddaa793',
    'reason': 'run()의 결과를 버리는 예약용 호출이다. 오류는 run() 안에서 marker(중단 사유·안내)로 기록되고, 아이폰의 공식 연결 실패는 BackfillPaused(notice)로 올라와 그 marker 에 남는다. catchError 는 run() 밖으로 새는 예외가 처리되지 않은 오류가 되지 않게만 한다.',
    'owner': 'RawBackfillRuntime.run (marker·BackfillProgress)',
    'test': 'in the list step pauses with its notice',
  },
  {
    'id': 'lib/community/soft_reset.dart#attempt#reach-catch#0#b002d463dabb',
    'reason': '커뮤니티 계정 탈퇴 처리의 재시도다. 안전신문고 공식 연결이 아니라 이름이 겹쳐 잡혔다.',
    'owner': 'CommunityReset.attempt',
    'test': 'withdrawal_confirmation_pending',
  },
  {
    'id': 'lib/main.dart#_retryHeldReports#reach-catch#0#c8a11817cb86',
    'reason': 'RawBackfillRuntime.retry() 는 보류를 되돌리고 run() 을 깨우는 일이며 결과·실패는 run() 의 marker 가 소유한다. 이 catch 는 알림 해제 실패만 삼킨다.',
    'owner': 'RawBackfillRuntime.run (marker)',
    'test': 'pauses without counting against the report',
  },
  {
    'id': 'lib/providers/report_provider.dart#onGatePassed#reach-catch#0#bc234beee2d2',
    'reason': '앱 시작 마지막 경계. 안내문 끝의 \$e 는 정해진 안내(UserFacingError.toString == userMessage)를 그대로 낸다.',
    'owner': 'ReportProvider.onGatePassed',
    'test': '이 기기에서는 안전신문고 연결을 아직 지원하지 않아요.',
  },
  {
    'id': 'lib/services/background_login_check.dart#_dispatchFixedBackgroundTask#reach-catch#0#d68b8471948c',
    'reason': 'Android WorkManager·알림 백그라운드 작업의 진입점이다. 아이폰에는 백그라운드 예약·headless engine 연결이 없다(지원 대기, 아키텍처 문서). 도달할 수 없다.',
    'owner': 'Android 네이티브 작업 스케줄러',
    'test': 'runCommunityUploadTask',
  },
  {
    'id': 'lib/services/background_login_check.dart#runCommunityUploadTask#reach-catch#0#f40cf65ac24d',
    'reason': 'Android WorkManager·알림 백그라운드 작업의 진입점이다. 아이폰에는 백그라운드 예약·headless engine 연결이 없다(지원 대기, 아키텍처 문서). 도달할 수 없다.',
    'owner': 'Android 네이티브 작업 스케줄러',
    'test': 'runCommunityUploadTask',
  },
  {
    'id': 'lib/services/ios_video_download.dart#_download#reach-catch#0#f2d1866ddb6c',
    'reason': '무효화 감시 Timer 의 콜백이다. 안내 전달·정리 실패를 이 콜백 안에서 끝까지 소유해 _reportCleanup 으로 보고한다(처리되지 않은 오류로 사라지지 않음).',
    'owner': 'IosVideoDownload._reportCleanup',
    'test': 'invalidation callback failure inside the poll timer is reported, not uncaught',
  },
  {
    'id': 'lib/services/ios_video_download.dart#_download#reach-onError#0#afdbec3a6cc9',
    'reason': '5분 마감 타이머가 닫기를 시작하는 호출이다. 닫기 실패는 _reportCleanup 으로 따로 보고하고, 마감의 1차 결과(timeout)는 load 가 그대로 던진다.',
    'owner': 'IosVideoDownload._reportCleanup',
    'test': 'cleanup failure before headers keeps the primary failure and is reported',
  },
  {
    'id': 'lib/services/ios_video_download.dart#_download#reach-timer-async#0#c898ee93664d',
    'reason': '무효화 감시 Timer 의 콜백이다. 안내 전달·정리 실패를 이 콜백 안에서 끝까지 소유해 _reportCleanup 으로 보고한다(처리되지 않은 오류로 사라지지 않음).',
    'owner': 'IosVideoDownload._reportCleanup',
    'test': 'invalidation callback failure inside the poll timer is reported, not uncaught',
  },
  {
    'id': 'lib/services/ios_video_download.dart#_download#reach-unawaited#0#8d92f0a5a030',
    'reason': '5분 마감 타이머가 닫기를 시작하는 호출이다. 닫기 실패는 _reportCleanup 으로 따로 보고하고, 마감의 1차 결과(timeout)는 load 가 그대로 던진다.',
    'owner': 'IosVideoDownload._reportCleanup',
    'test': 'cleanup failure before headers keeps the primary failure and is reported',
  },
  {
    'id': 'lib/services/notification_background.dart#runNotificationBackground#reach-catch#0#928f9c04cc9f',
    'reason': 'Android WorkManager·알림 백그라운드 작업의 진입점이다. 아이폰에는 백그라운드 예약·headless engine 연결이 없다(지원 대기, 아키텍처 문서). 도달할 수 없다.',
    'owner': 'Android 네이티브 작업 스케줄러',
    'test': 'runCommunityUploadTask',
  },
  {
    'id': 'lib/services/official_ios_transport.dart#_cancelOrFail#reach-onError#0#6f70d04e2156',
    'reason': '규약 위반 취소가 실패하면 그 요청의 소비자(헤더·본문 Future)에게 fail(error) 로 전달한다.',
    'owner': '_IosTask.fail → 요청 소비자',
    'test': 'a protocol violation whose cancel fails reaches the consumer',
  },
  {
    'id': 'lib/services/official_ios_transport.dart#_cancelOrFail#reach-unawaited#0#36cd442b5476',
    'reason': '규약 위반 취소가 실패하면 그 요청의 소비자(헤더·본문 Future)에게 fail(error) 로 전달한다.',
    'owner': '_IosTask.fail → 요청 소비자',
    'test': 'a protocol violation whose cancel fails reaches the consumer',
  },
  {
    'id': 'lib/services/official_ios_transport.dart#close#reach-onError#0#1324dfb67d03',
    'reason': 'close() 는 오류를 기억된 _closing Future 에 두고, 같은 클라이언트의 closeAndWait() 를 기다리는 소유자가 그대로 받는다. 여기서는 받는 곳 없는 Future 의 처리되지 않은 오류만 막는다.',
    'owner': 'OfficialIosClient.closeAndWait 호출자',
    'test': 'close() with a failing cancel leaves no uncaught error',
  },
  {
    'id': 'lib/services/official_ios_transport.dart#close#reach-unawaited#0#74f2dd1718ef',
    'reason': 'close() 는 오류를 기억된 _closing Future 에 두고, 같은 클라이언트의 closeAndWait() 를 기다리는 소유자가 그대로 받는다. 여기서는 받는 곳 없는 Future 의 처리되지 않은 오류만 막는다.',
    'owner': 'OfficialIosClient.closeAndWait 호출자',
    'test': 'close() with a failing cancel leaves no uncaught error',
  },
  {
    'id': 'lib/services/official_ios_transport.dart#event#reach-catchError#0#8f22738fb6b5',
    'reason': '본문 수신 확인(ack) 실패는 fail(error) 로 본문 스트림 소비자에게 전달한다.',
    'owner': '_IosTask.fail → 본문 소비자',
    'test': 'a failing body acknowledgement reaches the body consumer as the same kind',
  },
  {
    'id': 'lib/services/official_ios_transport.dart#event#reach-unawaited#0#d943b5a857e0',
    'reason': '본문 수신 확인(ack) 실패는 fail(error) 로 본문 스트림 소비자에게 전달한다.',
    'owner': '_IosTask.fail → 본문 소비자',
    'test': 'a failing body acknowledgement reaches the body consumer as the same kind',
  },
  {
    'id': 'lib/services/repositories/sunwi_repository.dart#_writeLatestCsvs#reach-catch#0#c8a11817cb86',
    'reason': '공식 응답을 받은 뒤 CSV 를 로컬에 쓰는 부가 처리다(공식 연결을 부르지 않는다). 다운로드 실패는 이 catch 앞에서 이미 올라간다.',
    'owner': '_StandaloneSunwiRepository.fetch',
    'test': 'exportStandaloneCsv',
  },
  {
    'id': 'lib/services/standalone_auth_service.dart#_refreshWithCookie#reach-catch#0#bcf77b78e16a',
    'reason': '저장된 포털 세션을 읽는 로컬 처리(storedSession)의 실패만 null 로 둔다. 연결은 이 try 뒤에서 하며 전송 오류는 아래 catch 가 다시 던진다.',
    'owner': 'StandaloneAuthService._refreshWithCookie',
    'test': 'rejected refresh falls back to password login',
  },
  {
    'id': 'lib/services/standalone_auth_service.dart#portalCookieHeader#reach-catch#0#657212139891',
    'reason': '저장 세션의 쿠키 문자열을 읽는 로컬 처리다(연결 없음). 읽기 실패는 쿠키 없음으로 두는 이전 동작 그대로이며 아이폰은 이 함수를 쓰지 않는다(ensureValidSession).',
    'owner': 'StandaloneAuthService.portalCookieHeader',
    'test': 'portalCookieHeader',
  },
  {
    'id': 'lib/services/standalone_api_service.dart#fetchReportDetail#catch#0#c8a11817cb86',
    'reason':
        '포털 보강 응답에서 기관 코드를 배우는 로컬 처리(SharedPreferences)뿐이다. 공식 연결을 부르지 않으므로 T/P가 올 수 없고, 실패해도 상세 결과에 영향이 없다.',
    'owner': 'StandaloneApiService.fetchReportDetail',
    'test': 'learnAgencyCodesFromPortal({',
  },
  {
    'id': 'lib/widgets/report_detail_sheet.dart#_prepareHeaders#catch#0#db645f23c5f4',
    'reason':
        '오류를 _setFailure 한 곳으로 넘긴다. 아이폰의 정해진 안내(_supportWait)를 두고 멈추며 자동 재시도하지 않는다(인증 재조회 경로 _onError 도 같은 함수).',
    'owner': '_RetryableImageState._setFailure',
    'test': 'iPhone: bare official host photo starts no native request and no NetworkImage',
  },
];

void main() {
  test('every official-connection handling site is verified or explicitly owned', () {
    final found = {for (final s in scan()) s.id: s};
    final listed = {for (final m in _manifest) m['id']!: m};
    final unlisted = found.keys.where((k) => !listed.containsKey(k)).toList()..sort();
    final stale = listed.keys.where((k) => !found.containsKey(k)).toList()..sort();
    expect(
      unlisted,
      isEmpty,
      reason:
          '새 지점이거나 본문이 바뀌었어요. 오류의 종류·안내를 보존하게 고치거나(rethrow·'
          'isOfficialIosFailure 등), 이유·owner·시험과 함께 목록에 올리세요:\n'
          '${unlisted.map((k) => '${found[k]!.file}:${found[k]!.line}  $k').join('\n')}',
    );
    expect(stale, isEmpty, reason: '목록에만 있는 지점(사라졌거나 본문이 바뀜): $stale');
  });

  test('every manifest entry names a reason, an owner and an existing test', () {
    final tests = Directory('test')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .map((f) => f.readAsStringSync())
        .join('\n');
    for (final m in _manifest) {
      expect(m['reason'], isNotEmpty, reason: m['id']);
      expect(m['owner'], isNotEmpty, reason: m['id']);
      final test = m['test'] ?? '';
      expect(test, isNotEmpty, reason: m['id']);
      expect(tests, contains(test), reason: 'no such test text for ${m['id']}: $test');
    }
    // 파일 전체 예외 금지: 같은 파일의 항목이 지점 id 로만 구별된다.
    expect(_manifest.map((m) => m['id']).toSet().length, _manifest.length);
  });
}
