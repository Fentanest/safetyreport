/// Persist codes only. Exception messages can contain report IDs or raw bodies.
enum BackfillFailureStage { raw, capture, upload, reconcile }

enum BackfillFailureSource { local, official, server }

class BackfillFailure {
  const BackfillFailure({
    required this.stage,
    required this.code,
    required this.source,
    required this.retryable,
  });

  final BackfillFailureStage stage;
  final String code;
  final BackfillFailureSource source;
  final bool retryable;

  Map<String, Object?> toJson() => {
    'stage': stage.name,
    'code': code,
    'source': source.name,
    'retryable': retryable,
  };
}
