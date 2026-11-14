import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';

void main() {
  ShareUploadScope scope({
    String namespace = 'synthetic-project',
    String owner = 'synthetic-owner',
    String dataset = 'synthetic-dataset',
    String local = 'synthetic-local',
    String grant = 'synthetic-grant',
  }) => ShareUploadScope(
    projectNamespace: namespace,
    ownerId: owner,
    datasetKey: dataset,
    localDatasetId: local,
    consentGrantId: grant,
  );

  ShareUploadProgress progress({
    int checked = 4,
    int completed = 3,
    int pending = 1,
    bool collected = true,
    ShareUploadPhase phase = ShareUploadPhase.confirming,
  }) => ShareUploadProgress(
    scope: scope(),
    phase: phase,
    checkedReports: checked,
    completedReports: completed,
    pendingReports: pending,
    collectionComplete: collected,
    updatedAt: DateTime.utc(2026, 11, 14),
  );

  test(
    'job identity separates project, owner, dataset, local DB and grant',
    () {
      expect(scope(), scope());
      expect(scope().hashCode, scope().hashCode);
      for (final different in [
        scope(namespace: 'other-project'),
        scope(owner: 'other-owner'),
        scope(dataset: 'other-dataset'),
        scope(local: 'other-local'),
        scope(grant: 'other-grant'),
      ]) {
        expect(scope(), isNot(different));
      }
    },
  );

  test('invalid scope does not disclose identity values in its error', () {
    Object? error;
    try {
      scope(owner: 'sensitive-value ');
    } catch (caught) {
      error = caught;
    }
    expect(error, isArgumentError);
    expect(error.toString(), isNot(contains('sensitive-value')));
    expect(() => scope(grant: ''), throwsArgumentError);
  });

  test('collection complete with a pending receipt is not job complete', () {
    final snapshot = progress();
    expect(snapshot.collectionComplete, isTrue);
    expect(snapshot.isComplete, isFalse);
    expect(snapshot.pendingReports, 1);
    expect(
      () => progress(phase: ShareUploadPhase.complete),
      throwsArgumentError,
    );
  });

  test('job completion cannot precede collection completion', () {
    expect(
      () => progress(
        completed: 4,
        pending: 0,
        collected: false,
        phase: ShareUploadPhase.complete,
      ),
      throwsArgumentError,
    );
    expect(
      progress(
        completed: 4,
        pending: 0,
        phase: ShareUploadPhase.complete,
      ).isComplete,
      isTrue,
    );
  });

  test(
    'nonshareable checked reports are not fabricated delivery successes',
    () {
      final snapshot = progress(completed: 2, pending: 1);
      expect(snapshot.checkedReports, 4);
      expect(snapshot.completedReports + snapshot.pendingReports, 3);
    },
  );

  test('negative or double-counted source counters are rejected', () {
    expect(() => progress(checked: -1), throwsArgumentError);
    expect(() => progress(completed: -1), throwsArgumentError);
    expect(() => progress(pending: -1), throwsArgumentError);
    expect(() => progress(completed: 4, pending: 1), throwsArgumentError);
  });
}
