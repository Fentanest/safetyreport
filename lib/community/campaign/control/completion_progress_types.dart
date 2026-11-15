// Wire observation only. Parsing does not apply a terminal result, acknowledge
// it as received, prove source closure, or authorize a new native operation.
import 'control_v2_codec.dart';
import 'ownership.dart' show NativeCompletionBinding;

enum CompletionProgressDisposition { received, ignored, closed, resultReceived }

final class CompletionProgressEvent {
  CompletionProgressEvent._(this._wire);
  factory CompletionProgressEvent.fromWire(Object? raw) {
    ControlV2Contract.instance.validate('completionProgressEvent', raw);
    return CompletionProgressEvent._(
      controlV2Freeze(raw) as Map<String, Object?>,
    );
  }
  final Map<String, Object?> _wire;
  String get sessionId => _wire['sessionId'] as String;
  String get engineId => _wire['engineId'] as String;
  String? get runId => _wire['runId'] as String?;
  int get revision => _wire['revision'] as int;
  Map<String, Object?>? get terminalResult =>
      _wire['terminalResult'] as Map<String, Object?>?;
  bool matches(NativeCompletionBinding binding) =>
      sessionId == binding.sessionId &&
      engineId == binding.engineId &&
      runId == binding.runId;
  Map<String, Object?> toWire() => _wire;
  Map<String, Object?> ack(CompletionProgressDisposition disposition) {
    final name = switch (disposition) {
      CompletionProgressDisposition.received => 'Received',
      CompletionProgressDisposition.ignored => 'Ignored',
      CompletionProgressDisposition.closed => 'Closed',
      CompletionProgressDisposition.resultReceived => 'ResultReceived',
    };
    final ack = <String, Object?>{
      'kind': 'completionProgressAck',
      'protocol': 2,
      'sessionId': sessionId,
      'engineId': engineId,
      'runId': runId,
      'revision': revision,
      'disposition': name,
    };
    ControlV2Contract.instance.validate('completionProgressAck', ack);
    return ack;
  }

  @override
  String toString() =>
      'CompletionProgressEvent(revision=$revision, terminal=${terminalResult != null})';
}
