import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

// Deliberately broken paint contract: the inherited paintsChild/semantic visit
// says the child is present, but paint suppresses it. This faults preflight.
class _UnreliableSurface extends SingleChildRenderObjectWidget {
  const _UnreliableSurface({required this.suppress, required super.child});
  final bool suppress;
  @override
  RenderObject createRenderObject(BuildContext context) =>
      _SuppressPaint(suppress);
  @override
  void updateRenderObject(BuildContext context, _SuppressPaint renderObject) =>
      renderObject.suppress = suppress;
}

class _SuppressPaint extends RenderProxyBox {
  _SuppressPaint(this._suppress);
  bool _suppress;
  set suppress(bool value) {
    if (_suppress == value) return;
    _suppress = value;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!_suppress) super.paint(context, offset);
  }
}

void main() {
  testWidgets(
    'wrong visible preflight cannot acknowledge an unpainted error or keep retrying idle frames',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      var suppress = true;
      late StateSetter update;
      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: key,
          builder: (_, child) => SrSnackHost(owner: owner, child: child!),
          home: StatefulBuilder(
            builder: (_, setState) {
              update = setState;
              return _UnreliableSurface(
                suppress: suppress,
                child: const Scaffold(body: Text('screen')),
              );
            },
          ),
        ),
      );
      final handle = showSrSnackOn(
        key.currentState!,
        'unseen error',
        kind: SrSnackKind.error,
      );
      var finished = false;
      handle.closed.then((_) => finished = true);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 20));
      await tester.pumpAndSettle();
      expect(
        finished,
        isFalse,
        reason: 'preflight is not proof that a user could see the error',
      );
      expect(owner.debugNoticeCount, 1);
      expect(
        tester.binding.hasScheduledFrame,
        isFalse,
        reason: 'an unproven surface must not create an automatic replay loop',
      );
      update(() => suppress = false);
      await tester.pumpAndSettle();
      expect(find.text('unseen error'), findsOneWidget);
      expect(owner.debugNoticeCount, 1);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(await handle.closed, SnackBarClosedReason.timeout);
      expect(finished, isTrue);
      expect(owner.debugNoticeCount, 0);
      expect(owner.debugObservationCount, 0);
    },
  );
}
