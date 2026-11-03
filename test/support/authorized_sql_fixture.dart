// Common test helper: real product bridge + core + file SQLite. Only external
// session/native lifetime transport is doubled; no SQL auth validator is copied.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import 'package:safetyreport/community/auth/prepared_auth_unit.dart';
import '../community/auth/auth_fence_fixture.dart';

class NamedWritePort extends WritePort {
  NamedWritePort(this.handle);
  final String handle;
  bool failClose = false;
  @override
  core.AuthExecutionIdentity get identity => core.AuthExecutionIdentity(
    ledgerEpoch: 'ledger',
    processEpoch: process,
    engineId: 'engine',
    handle: handle,
    dbUuid: uuid,
  );
  @override
  Future<void> actualTxnEnd(String permitId, String requestId) {
    if (failClose) throw const core.AuthFenceWait('permit_close_unconfirmed');
    return super.actualTxnEnd(permitId, requestId);
  }
}

class FixtureSessionReader implements AuthSessionReader {
  FixtureSessionReader(this.fixture);
  final AuthorizedSqlFixture fixture;
  int calls = 0;
  @override
  Future<AuthSessionIdentity?> readIdentity() async {
    calls++;
    final session = await fixture.base.readSession();
    return session == null
        ? null
        : AuthSessionIdentity(
            owner: session.ownerId!,
            loginInstance: session.loginInstance!,
            usable: session.usable,
          );
  }
}

class AuthorizedSqlFixture {
  final base = FenceFixture();
  late ProductAuthFence authority;
  late FixtureSessionReader reader;
  late Map<String, Object?> scope;
  final ports = <String, NamedWritePort>{};
  final active = <String>{}, ended = <String>{};
  final actuals = <Future<Object?>>[];
  Future<void> open() async {
    await base.open();
    await base.store.setContext({
      'contributor_fingerprint': 'fp',
      'dataset_key': 'dataset',
      'connection_id': 'connection',
      'consent_grant_id': 'grant',
      'writer_epoch': 1,
    });
    authority = ProductAuthFence(base.store, 'db-1');
    reader = FixtureSessionReader(this);
    scope = {
      'fingerprint': 'fp',
      'dataset': 'dataset',
      'local': await base.store.localDatasetId(),
      'connection': 'connection',
      'grant': 'grant',
      'epoch': 1,
    };
  }

  NamedWritePort port(String handle) =>
      ports.putIfAbsent(handle, () => NamedWritePort(handle));
  Future<T> inUnit<T>(
    String handle,
    Future<T> Function(core.AuthExecutionContext) body,
  ) async {
    active.add(handle);
    try {
      return await core.AuthExecutionContext.run(port(handle), body);
    } finally {
      active.remove(handle);
      ended.add(handle);
    }
  }

  Future<AuthTicket> capture(core.AuthExecutionContext execution) =>
      authority.captureTicket(reader, execution: execution, scope: scope);
  PreparedAuthUnit<T> prepare<T>(
    String handle,
    Future<T> Function(UnitAuthSession) body, {
    AuthSessionReader? sessionReader,
  }) => PreparedAuthUnit.launch<T>(
    enter: (action) => inUnit(handle, (e) => action(e, <Future<Object?>>[])),
    authority: authority,
    reader: sessionReader ?? reader,
    scope: () async => scope,
    body: body,
    track: actuals.add,
  );
  Future<void> close() async {
    for (final port in ports.values) {
      expect(port.open, 0);
    }
    expect(active, isEmpty);
    await base.close();
  }
}
