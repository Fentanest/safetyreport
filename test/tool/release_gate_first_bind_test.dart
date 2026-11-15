// Review F6 P2: `tool/release_gate_first_bind.py` is the release-blocking check that the first native bind goes
// through creation activation (CREATION-SCOPE §4). It is run before release, not here, because it fails by design
// until the integration. This test proves the gate itself on fixture trees: it blocks today's shape and passes only
// the integrated shape (no DirectFirstBind under lib/, firstBind required).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

Future<ProcessResult> _gate(Map<String, String> files) async {
  final root = await Directory.systemTemp.createTemp('first_bind_gate');
  addTearDown(() => root.delete(recursive: true));
  for (final e in files.entries) {
    final f = File('${root.path}/${e.key}');
    await f.parent.create(recursive: true);
    await f.writeAsString(e.value);
  }
  return Process.run('python3', ['tool/release_gate_first_bind.py', root.path]);
}

const _gateway = 'lib/community/auth/auth_control_bootstrap.dart';
const _strategy = 'lib/community/auth/bootstrap_first_bind.dart';
const _integrated = '''
class AuthControlBootstrap {
  AuthControlBootstrap({required this.firstBind});
  final BootstrapFirstBind firstBind;
}
''';

void main() {
  test(
    'blocks while DirectFirstBind is the optional default (today)',
    () async {
      final r = await _gate({
        _gateway: '''
class AuthControlBootstrap {
  AuthControlBootstrap({this.firstBind = const DirectFirstBind()});
  final BootstrapFirstBind firstBind;
}
''',
        _strategy:
            'final class DirectFirstBind implements BootstrapFirstBind {}',
      });
      expect(r.exitCode, 1, reason: '${r.stdout}');
      expect('${r.stdout}', contains('RELEASE BLOCKED'));
      expect('${r.stdout}', contains('firstBind is not required'));
      expect(
        '${r.stdout}',
        contains('$_strategy: DirectFirstBind still present'),
      );
    },
  );

  test(
    'blocks when firstBind is required but DirectFirstBind still exists anywhere in lib',
    () async {
      final r = await _gate({
        _gateway: _integrated,
        'lib/main.dart': 'final f = DirectFirstBind();',
      });
      expect(r.exitCode, 1, reason: '${r.stdout}');
      expect(
        '${r.stdout}',
        contains('lib/main.dart: DirectFirstBind still present'),
      );
    },
  );

  test(
    'blocks when DirectFirstBind is gone but firstBind is still optional',
    () async {
      final r = await _gate({
        _gateway: '''
class AuthControlBootstrap {
  AuthControlBootstrap({BootstrapFirstBind? firstBind});
}
''',
      });
      expect(r.exitCode, 1, reason: '${r.stdout}');
      expect('${r.stdout}', contains('firstBind is not required'));
    },
  );

  test('passes only the integrated shape', () async {
    final r = await _gate({
      _gateway: _integrated,
      _strategy: 'final class ActivationFirstBind {}',
    });
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect('${r.stdout}', contains('PASS release gate'));
  });
}
