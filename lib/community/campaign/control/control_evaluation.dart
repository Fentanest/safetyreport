import 'control_v2_transport.dart';

/// The legacy wake source owns one outstanding evaluation intent. A later wake
/// joins/resumes that exact consumer until ACK, rather than issuing a new UUID
/// after an uncertain reply. Different sources still create separate intents.
final class ControlEvaluationRequester {
  ControlEvaluationRequester(this.transport);
  final ControlV2Transport transport;
  ControlRequestIntent? _pending;
  Future<void>? _flight;

  Future<void> request() {
    final current = _flight;
    if (current != null) return current;
    final future = _run();
    _flight = future;
    return future;
  }

  Future<void> _run() async {
    try {
      var intent = _pending;
      if (intent == null) {
        final status = await transport.status();
        final database = status['boundDbUuid'] as String?;
        if (database == null) return;
        intent = transport.intent(
          method: 'requestEvaluation',
          payload: {'dbUuid': database},
          consumerOwner: controlV2NewNonce(),
          consume: (_, _) => ControlConsumption.metadataRegistered,
        );
        _pending = intent;
      }
      await transport.execute(intent);
      _pending = null;
    } finally {
      _flight = null;
    }
  }
}
