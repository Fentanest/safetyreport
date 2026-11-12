import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/widgets/sr_snack_bar.dart';

class _CloseOnDispose extends StatefulWidget {
  const _CloseOnDispose(this.handle);
  final SrSnackHandle? handle;
  @override
  State<_CloseOnDispose> createState() => _CloseOnDisposeState();
}

class _CloseOnDisposeState extends State<_CloseOnDispose> {
  @override
  void dispose() {
    widget.handle?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const Text('source screen');
}

void main() {
  testWidgets(
    'native handle closed by screen dispose does not mutate the locked widget tree',
    (tester) async {
      final owner = SrSnackOwner();
      addTearDown(owner.dispose);
      final key = GlobalKey<ScaffoldMessengerState>();
      late StateSetter update;
      var visible = true;
      SrSnackHandle? handle;
      await tester.pumpWidget(
        MaterialApp(
          scaffoldMessengerKey: key,
          builder: (_, child) => SrSnackHost(owner: owner, child: child!),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (_, setState) {
                update = setState;
                return visible
                    ? _CloseOnDispose(handle)
                    : const Text('new screen');
              },
            ),
          ),
        ),
      );
      handle = showSrSnackOn(key.currentState!, 'native');
      update(() {});
      await tester.pumpAndSettle();
      update(() => visible = false);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(await handle.closed, SnackBarClosedReason.hide);
      showSrSnackOn(key.currentState!, 'next error', kind: SrSnackKind.error);
      await tester.pumpAndSettle();
      expect(find.text('next error'), findsOneWidget);
    },
  );
}
