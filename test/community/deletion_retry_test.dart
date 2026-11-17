// D309: 삭제 대기 폰의 "삭제 요청 다시 보내기" 동작. 실제 community.db 표시와 실제
// CommunityUploadHooks.requestDeletion 순서(로컬 표시 → 중앙 삭제 → 성공이면 확정·적용)를 쓴다.
// 중앙은 가짜 HTTP(community-account/contributions-delete)다. 값은 모두 합성 값이다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/capture/server_completed.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/deletion_retry.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _done = '공유한 자료 삭제를 요청했어요. 다음에 연결을 확인할 때 새 연결을 등록해요.';
const _unconfirmed =
    '삭제 요청 결과를 확인하지 못했어요. 확인될 때까지 공유를 멈췄어요. 네트워크를 확인한 뒤 다시 요청해 주세요.';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tmp;
  late String dbPath;
  late CommunityStore store;
  late int central;
  late int handled;
  late http.Response Function() reply;
  Completer<void>? hold;

  CommunityAccountClient client() => CommunityAccountClient(
    supabaseUrl: 'https://proj.supabase.test',
    publishableKey: 'sb_publishable_test',
    client: MockClient((req) async {
      expect(req.url.path, endsWith('/contributions-delete'));
      central++;
      if (hold != null) await hold!.future;
      return reply();
    }),
  );

  Future<List<String>> marks() async => [
    for (final r in await store.db.rawQuery(
      "SELECT value FROM meta WHERE key LIKE 'deletion_pending:%' ORDER BY key",
    ))
      (jsonDecode(r['value'] as String) as Map)['state'] as String,
  ];

  Future<String> resend({String? token = 'synthetic-token'}) {
    final c = client();
    return DeletionRetry.resend(
      accessToken: () async => token,
      deleteContributions: (t) => c.deleteContributions(accessToken: t),
      handleContributionsDeleted: () async {
        handled++;
        return CommunityUploadHooks.contributionsDeletedNow();
      },
    );
  }

  http.Response ok() => http.Response(jsonEncode({'deletion_id': 'd-1'}), 200);
  http.Response busy() => http.Response(
    jsonEncode({
      'error': {'code': 'busy', 'retryable': true},
    }),
    503,
  );
  http.Response forbidden() => http.Response(
    jsonEncode({
      'error': {'code': 'contributor_suspended'},
    }),
    403,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('deletion_retry_test');
    dbPath = '${tmp.path}/community.db';
    store = await CommunityStore.open(
      scopeRoot: '$dbPath.scope',
      path: dbPath,
      factory: databaseFactoryFfi,
    );
    central = 0;
    handled = 0;
    hold = null;
    reply = ok;
    DeletionRetry.resetForTest();
    CommunityUploadHooks.beginDeletion = () => beginDeletion(store: store);
    CommunityUploadHooks.cancelDeletion = (id) =>
        cancelDeletion(id, store: store);
    CommunityUploadHooks.confirmDeletion = () => confirmDeletion(store: store);
    CommunityUploadHooks.onContributionsDeleted = () =>
        applyPendingDeletion(store: store);
    // 처음 요청(공식 계정 변경의 연결 해제)의 결과를 모른 채 남은 표시.
    await beginDeletion(store: store);
  });

  tearDown(() async {
    CommunityUploadHooks.beginDeletion = null;
    CommunityUploadHooks.cancelDeletion = null;
    CommunityUploadHooks.confirmDeletion = null;
    CommunityUploadHooks.onContributionsDeleted = null;
    DeletionRetry.resetForTest();
    await CommunityStore.closeForTest(dbPath);
    await tmp.delete(recursive: true);
  });

  test(
    'the stuck phone is blocked from uploading while the mark is there',
    () async {
      expect(await marks(), ['prepared']);
      expect(
        await readDeletionMarkState(store: store),
        DeletionMarkState.unconfirmed,
      );
      // 업로드 실행(community_uploader.dart의 첫 막음)과 같은 판정.
      expect(await deletionCleanupPending(store: store), isTrue);
    },
  );

  test(
    'server deleted, only the phone cleanup left: state is cleanupPending',
    () async {
      // 처음 표시를 confirmed로(중앙 성공) 두고, 적용을 아직 못 한 폰.
      await store.db.update('meta', {
        'value': jsonEncode({'state': 'confirmed'}),
      }, where: "key LIKE 'deletion_pending:%'");
      expect(
        await readDeletionMarkState(store: store),
        DeletionMarkState.cleanupPending,
      );
      // 이 상태에서도 다시 보내기로 끝난다.
      expect(await resend(), _done);
      expect(await marks(), isEmpty);
    },
  );

  test('success: one request, marks cleared, uploads open again', () async {
    expect(await resend(), _done);
    expect(central, 1);
    expect(handled, 1);
    expect(
      await marks(),
      isEmpty,
      reason: 'the old unknown mark is cleared too',
    );
    expect(await readDeletionMarkState(store: store), DeletionMarkState.none);
    expect(await deletionCleanupPending(store: store), isFalse);
  });

  test(
    'unknown answer again: the mark stays and the button can be pressed again',
    () async {
      reply = busy;
      expect(await resend(), _unconfirmed);
      expect(central, 1);
      expect(handled, 0, reason: 'nothing is applied as "deleted" on a guess');
      expect(await marks(), ['prepared', 'prepared']);
      expect(await deletionCleanupPending(store: store), isTrue);
      reply = ok;
      expect(await resend(), _done);
      expect(await marks(), isEmpty);
    },
  );

  test('a network failure is also "unknown", never success', () async {
    final c = CommunityAccountClient(
      supabaseUrl: 'https://proj.supabase.test',
      publishableKey: 'sb_publishable_test',
      client: MockClient((req) async {
        central++;
        throw http.ClientException('offline');
      }),
    );
    final message = await DeletionRetry.resend(
      accessToken: () async => 'synthetic-token',
      deleteContributions: (t) => c.deleteContributions(accessToken: t),
      handleContributionsDeleted: () async {
        handled++;
        return true;
      },
    );
    expect(message, _unconfirmed);
    expect(handled, 0);
    expect(await deletionCleanupPending(store: store), isTrue);
  });

  test(
    'a definite refusal (4xx) removes only this request\'s mark and shows why',
    () async {
      reply = forbidden;
      expect(await resend(), serverErrorMessage('contributor_suspended'));
      expect(central, 1);
      expect(handled, 0);
      // 기존 규칙: 거절은 이번 요청의 표시만 지운다. 결과를 모르는 처음 표시는 남는다.
      expect(await marks(), ['prepared']);
      expect(await deletionCleanupPending(store: store), isTrue);
    },
  );

  test('no login: nothing is sent, the Kakao login message is shown', () async {
    expect(await resend(token: null), kakaoSignInRequiredMessage);
    expect(central, 0);
    expect(await marks(), ['prepared']);
  });

  test(
    'pressing again while a request is running joins it (one request)',
    () async {
      hold = Completer<void>();
      final first = resend();
      final second = resend();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      hold!.complete();
      expect(await first, _done);
      expect(await second, _done);
      expect(central, 1);
      expect(handled, 1);
      expect(await marks(), isEmpty);
    },
  );
}
