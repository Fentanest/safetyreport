// 복원 시험 하네스(`waitForRestoreWidget`·`RestoreFixtureProvider`)의 타이밍
// 계약을 지키는 회귀 시험. 제품 복원 경로는 여기서 바꾸지 않는다.
//
// 배경: 복원은 FakeAsync zone 안에서 SQLite FFI isolate·파일 I/O 를 수백 번
// 순차로 await 한다. 각 홉의 완료는 실 event loop 를 거쳐 fake zone 의
// microtask 로 전달되므로, 하네스가 홉을 하나씩만 배출하면 부하에서 600프레임
// 예산을 넘겨 간헐 실패한다. 아래 첫 시험은 그 상황(700홉)을 결정적으로 만든다.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import '../support/restore_widget_fixture.dart';

void main() {
  testWidgets('waitForRestoreWidget drains 700 sequential real I/O hops', (
    tester,
  ) async {
    const hops = 700;
    var completed = 0;
    var done = false;

    // sqflite FFI 응답과 같은 모양의 홉: 완료자는 FakeAsync zone 에서 만들고
    // (그래서 연속이 fake microtask 로 예약된다), 완료는 root event loop 의
    // 실시간 타이머가 한다. runAsync + idle 없이는 한 홉도 진행되지 않는다.
    Future<void> ioHop() {
      final hop = Completer<void>();
      Zone.root.run(() {
        Future<void>.delayed(
          const Duration(microseconds: 500),
          hop.complete,
        );
      });
      return hop.future;
    }

    Future<void> sequentialIo() async {
      for (var i = 0; i < hops; i++) {
        await ioHop();
        completed++;
      }
      done = true;
    }

    unawaited(sequentialIo());
    await waitForRestoreWidget(
      tester,
      () => done,
      'sequential real io',
      loops: 600,
    );
    expect(completed, hops);
  });

  test('RestoreFixtureProvider.gatePassedCompletions counts completed starts', () async {
    final provider = RestoreFixtureProvider();
    expect(provider.gatePassedCompletions, 0);

    final started = provider.onGatePassed();
    expect(
      provider.gatePassedCompletions,
      0,
      reason: 'onGatePassed() 가 끝나기 전에는 완료로 세지 않는다',
    );
    await started;
    expect(provider.gatePassedCompletions, 1);

    await provider.onGatePassed();
    await provider.onGatePassed();
    expect(
      provider.gatePassedCompletions,
      1,
      reason: '게이트 통과 시작은 제품 가드(_gatePassed)로 1회만 센다',
    );
    provider.dispose();
  });

  // `shared home rechecks without rerunning gate startup or sharing` 가 기다리는
  // 시작 신호(persistForBackground 1회 + onGatePassed 완료 1회)를 그대로 검증한다.
  test('shared startup signal combines gate persist and completed start', () async {
    final gate = RestoreFixtureGate(shared: true);
    final provider = RestoreFixtureProvider();
    addTearDown(gate.dispose);
    addTearDown(provider.dispose);

    bool signal() =>
        gate.backgroundPersists == 1 && provider.gatePassedCompletions == 1;

    expect(gate.canEnter, isTrue);
    expect(signal(), isFalse, reason: '기동 전에는 신호가 아직 아니다');
    await gate.persistForBackground();
    final started = provider.onGatePassed();
    expect(signal(), isFalse, reason: '시작 완료 전에는 신호가 아니다');
    await started;
    expect(gate.backgroundPersists, 1);
    expect(provider.gatePassedCompletions, 1);
    expect(signal(), isTrue);
  });
}
