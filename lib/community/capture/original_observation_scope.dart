/// Value comparison only. This is NOT upload/native authority or a completion
/// receipt. Callers separately require saved state, exact raw/lineage and the
/// original writer/current permission before publishing any mutation.
///
/// The expected context comes from the original confirmed grant/owner scope,
/// never from filling missing fields in a historical row with today's values.
bool sameGrantObservationScope({
  required Map<String, Object?> observation,
  required String localDatasetId,
  required Map<String, Object?> context,
  String? projectNamespace,
}) {
  final fields = ['dataset_key', 'contributor_fingerprint', 'consent_grant_id'];
  if (localDatasetId.isEmpty ||
      fields.any(
        (key) => context[key] is! String || (context[key] as String).isEmpty,
      )) {
    return false;
  }
  return observation['local_dataset_id'] == localDatasetId &&
      fields.every((key) => observation[key] == context[key]) &&
      (projectNamespace == null ||
          (projectNamespace.isNotEmpty &&
              observation['project_namespace'] == projectNamespace));
}
