part of 'normal_capture_bridge.dart';

const _savedLegacyAck = '''
(j.ack_status IN ('stored','accepted','transferred','no_change')
 OR (j.ack_status='duplicate' AND EXISTS (
   SELECT 1 FROM meta m WHERE m.key='raw_receipt:'||j.event_id
     AND m.value IN ('stored','accepted','transferred','no_change'))))
''';

typedef _RecoveryOrigin = ({
  NormalObservation observation,
  String id,
  int revision,
});

extension NormalSupersededRecovery on NormalCaptureBridge {
  /// Called after the original upload lane has inspected quarantined requests.
  /// The returned count tells the lane when to refresh its normal queue drain.
  Future<int> recoverSuperseded(
    V3Api api, {
    required DateTime now,
    Future<void> Function()? checkpoint,
  }) async {
    final work = await normalSupersededWork(
      queue.db,
      scope,
      context,
      state.scope,
      dueBy: now.millisecondsSinceEpoch,
    );
    if (work.isEmpty) return 0;
    final ownership = api is OwnershipRulesV3Api
        ? api as OwnershipRulesV3Api
        : null;
    var ready = false;
    var routeUnavailable = false;
    var reserved = 0;
    for (final row in work) {
      final sourceId = row['source_report_id'] as String;
      final journalId = row['event_id'] as String;
      final origin = await _recoveryOrigin(
        queue.db,
        state,
        sourceId,
        journalId,
      );
      if (origin == null) {
        await _delayRecovery(journalId, now, const Duration(hours: 24));
        continue;
      }
      final latest = origin.observation;
      final sourceKey = v3SourceKey(sourceId);
      final budgetKey =
          'superseded_budget:${normalObligationScope(scope)}:$sourceKey:$journalId';
      if (await state.read(budgetKey) != null) continue;
      final adoptionKey = normalAdoptionKey(
        normalObligationScope(scope),
        journalId,
      );
      final previous = await state.read(adoptionKey);
      final previousReceipt = previous?['receipt'];
      if (previousReceipt is Map &&
          previousReceipt['state'] != 'parse_pending') {
        continue;
      }
      if (!ready) {
        await checkpoint?.call();
        await _active();
        if (api is OwnershipAwareV3Api) {
          await (api as OwnershipAwareV3Api).checkOwnership(
            context,
            refresh: false,
          );
        }
        await ownership?.refreshOwnershipRulesIfDue();
        ready = true;
      }
      if (!_recoveryAllowed(
        sourceKey,
        await ownership?.localOwnershipRules(),
      )) {
        await _delayRecovery(journalId, now, const Duration(hours: 24));
        continue;
      }
      final candidates = await _v3RecoveryEvidence(origin);
      final receiptsOnlyEligible =
          previous == null && latest.clientObservationSha == null;
      final receiptCandidates = receiptsOnlyEligible
          ? [...candidates, ...await _batchReceiptCandidates(origin)]
          : candidates;
      final request = {
        'protocol': 3,
        'request_id': newUuidV4(),
        'dataset_key': scope.datasetKey,
        ...compactV3Binding(context),
        'items': [
          {
            'source_report_key': sourceKey,
            'latest': {
              'raw_sha256': latest.rawSha,
              'supplement_sha256': latest.wireSupplementSha,
              'client_observation_sha256': latest.clientObservationSha,
              'captured_at': DateTime.parse(
                latest.capturedAt,
              ).toUtc().toIso8601String(),
            },
            'ancestors': [
              for (final candidate in candidates)
                if (candidate.prior) candidate.asAncestor(),
              ...await _legacyAncestors(latest),
            ].take(8).toList(),
          },
        ],
      };
      await checkpoint?.call();
      Map<String, Object?>? fallback;
      ReportStateDecision decision = const ReportStateHold();
      var requestedReportState = false;
      try {
        if (receiptsOnlyEligible) {
          fallback = await _receiptCandidate(
            api,
            receiptCandidates,
            origin,
            checkpoint,
          );
        }
        if (!routeUnavailable) {
          requestedReportState = true;
          decision = ReportStateDecision.parseSingle(
            await api.post(v3ReportStateRoute, request),
            sourceKey,
          );
        }
      } catch (error) {
        if (error is FormatException) {
          await _delayRecovery(journalId, now, const Duration(minutes: 15));
          continue;
        }
        if (error is! V3Failure ||
            error.httpStatus == 401 ||
            error.httpStatus == 403) {
          rethrow;
        }
        if (requestedReportState &&
            error.httpStatus == 404 &&
            error.code == 'route_unknown') {
          await _delayRecovery('route', now, const Duration(hours: 1));
          routeUnavailable = true;
        } else {
          if (!error.retryable) rethrow;
          await _delayRecovery(journalId, now, error.retryAfter);
          if (error.httpStatus == 429 || (error.httpStatus ?? 0) >= 500) {
            await _delayRecovery('route', now, error.retryAfter);
            break;
          }
          continue;
        }
      }
      if (!_recoveryAllowed(
        sourceKey,
        await ownership?.localOwnershipRules(),
      )) {
        await _delayRecovery(journalId, now, const Duration(hours: 24));
        continue;
      }
      if (routeUnavailable) {
        if (fallback == null ||
            !await _saveAdoption(origin, null, fallback, now)) {
          await _delayRecovery(journalId, now, const Duration(hours: 1));
        }
        continue;
      }
      if (decision case ReportStateAdopt(:final receipt)
          when receipt['event_id'] != origin.id &&
              receiptMatchesNormalObservation(receipt, latest) &&
              (previousReceipt is! Map ||
                  (previousReceipt['event_id'] == receipt['event_id'] &&
                      previousReceipt['receipt_id'] == receipt['receipt_id'] &&
                      v3Hash(previousReceipt['content']) ==
                          v3Hash(receipt['content'])))) {
        if (await _saveAdoption(origin, previous, receipt, now)) continue;
      } else if (previous == null && decision is ReportStateReissue) {
        if (await _reserveReissue(origin, budgetKey, decision, now)) {
          reserved++;
          continue;
        }
      } else if (previous != null) {
        // A valid decision about a different current row cannot finish the
        // adopted pending receipt. Keep the old head as unconfirmed evidence.
        await _saveAdoption(origin, previous, null, now);
      }
      await _delayRecovery(journalId, now, const Duration(minutes: 15));
    }
    return reserved;
  }

  bool _recoveryAllowed(String key, OwnershipLocalRules? live) =>
      !excludedSourceKeys.contains(key) &&
      !reuploadRequiredSourceKeys.contains(key) &&
      !(live?.excluded.contains(key) ?? false) &&
      !(live?.owed.containsKey(key) ?? false);

  Future<void> _delayRecovery(String journalId, DateTime now, Duration wait) =>
      _write(
        (tx) => stateIn(tx).write(
          'superseded_probe_wait:${normalObligationScope(scope)}:$journalId',
          {
            'ms': now
                .add(
                  wait < const Duration(minutes: 1)
                      ? const Duration(minutes: 1)
                      : wait,
                )
                .millisecondsSinceEpoch,
          },
        ),
      );

  Future<_RecoveryOrigin?> _recoveryOrigin(
    DatabaseExecutor db,
    V3State durable,
    String sourceId,
    String journalId,
  ) async {
    final latest = await readNormalObservation(db, scope, sourceId);
    if (latest == null ||
        latest.eventId != journalId ||
        !sameNormalBinding(latest.binding, context) ||
        !_recoveryAllowed(v3SourceKey(sourceId), null) ||
        !isReceiptUuid(context['connection_id']) ||
        !isReceiptUuid(context['consent_grant_id']) ||
        !isReportStateHash(scope.datasetKey) ||
        !isReportStateRevision(context['writer_epoch']) ||
        !isReportStateRevision(latest.revision) ||
        !isReportStateHash(latest.rawSha) ||
        !isReportStateHash(latest.wireSupplementSha) ||
        (latest.clientObservationSha != null &&
            !isReportStateHash(latest.clientObservationSha)) ||
        DateTime.tryParse(latest.capturedAt) == null) {
      return null;
    }
    final head = await durable.read('head:$sourceId');
    final event = head?['event'];
    final id = event is Map ? event['event_id'] : null;
    final rev = head?['revision'];
    if (id is! String ||
        event is! Map ||
        rev is! int ||
        !isReportStateRevision(rev) ||
        event['source_revision'] != rev ||
        event['expected_state_token'] != null ||
        head?['binding'] != v3Hash(compactV3Binding(context)) ||
        await normalSupersededEventForObservation(
              durable,
              scope,
              latest,
              originalEventId: id,
            ) !=
            id) {
      return null;
    }
    final tracking = await validatedV3ServerSuperseded(durable, id);
    final witness = await durable.read('observation:$id');
    final original = tracking?['event'];
    final binding = tracking?['binding'];
    if (binding is! Map ||
        !sameNormalBinding(binding, context) ||
        witness?['binding'] is! Map ||
        !sameNormalBinding(witness!['binding'] as Map, context) ||
        v3Hash(compactV3Observation(witness)) !=
            v3Hash(tracking?['observation']) ||
        original is! Map ||
        original['source_revision'] != rev ||
        original['source_report_id'] != event['source_report_id'] ||
        (event['raw'] is! Map ||
            (event['raw'] as Map)['sha256'] != latest.rawSha) ||
        event['supplement_sha256'] != latest.wireSupplementSha ||
        event['client_observation_sha256'] != latest.clientObservationSha ||
        await durable.read('blocked:$id') != null ||
        !(await RetiredProductOrigins.read(durable)).allows(id) ||
        !await normalRecoveryOwnershipAllows(db, scope, latest) ||
        !await _samePersonal(db, latest)) {
      return null;
    }
    final guard = quarantineGuardKey(
      sourceReportId: sourceId,
      rawSha256: latest.rawSha,
      supplementSha256: latest.wireSupplementSha,
      connectionId: binding['connection_id'],
      consentGrantId: binding['consent_grant_id'],
      writerEpoch: binding['writer_epoch'],
    );
    if (await durable.read(guard) != null) return null;
    return (observation: latest, id: id, revision: rev);
  }

  Future<List<_V3StoredRecoveryEvent>> _v3RecoveryEvidence(
    _RecoveryOrigin origin,
  ) async {
    final latest = origin.observation;
    final rows = await queue.db.rawQuery(
      '''SELECT substr(key,10) id FROM v3_client_state WHERE scope=?
        AND key>='tracking:' AND key<'tracking;'
        AND json_extract(value,'\$.event.source_report_id')=?
        AND json_extract(value,'\$.purpose')='upload'
        AND json_extract(value,'\$.head_namespace')=''
        AND json_extract(value,'\$.account_id')=?
        AND json_extract(value,'\$.dataset_key')=?
        AND json_extract(value,'\$.binding.connection_id')=?
        AND json_extract(value,'\$.binding.consent_grant_id')=?
        AND json_extract(value,'\$.binding.writer_epoch')=?
        AND json_extract(value,'\$.ack.results[0].status') IN
          ('stored','attestation_promoted','duplicate')
        ORDER BY json_extract(value,'\$.event.source_revision') DESC''',
      [
        state.scope,
        latest.sourceId,
        scope.ownerId,
        scope.datasetKey,
        context['connection_id'],
        context['consent_grant_id'],
        context['writer_epoch'],
      ],
    );
    final out = <_V3StoredRecoveryEvent>[];
    for (final row in rows) {
      final id = row['id'];
      if (!isReceiptUuid(id) || id == origin.id) continue;
      final eventId = id as String;
      final tracking = await state.read('tracking:$eventId');
      final witness = await state.read('observation:$eventId');
      final ack = await state.read('ack:$eventId');
      final event = tracking?['event'];
      final receipt = v3SingleAckRow(ack);
      final journalId = witness?['journal_event_id'];
      final journalRev = witness?['journal_revision'];
      final requestId = tracking?['request_id'];
      final digest = tracking?['request_digest'];
      if (tracking?['event_id'] != id ||
          event is! Map ||
          event['event_id'] != id ||
          event['source_report_id'] != latest.sourceId ||
          event['raw'] is! Map ||
          !isReportStateHash((event['raw'] as Map)['sha256']) ||
          !isReportStateHash(event['supplement_sha256']) ||
          (event['client_observation_sha256'] != null &&
              !isReportStateHash(event['client_observation_sha256'])) ||
          !isReportStateRevision(event['source_revision']) ||
          !isReceiptUuid(journalId) ||
          !isReportStateRevision(journalRev) ||
          !isReceiptUuid(requestId) ||
          !isReportStateHash(digest) ||
          ack == null ||
          receipt == null ||
          !const {
            'stored',
            'attestation_promoted',
            'duplicate',
          }.contains(receipt['status']) ||
          receipt['attested'] != true ||
          !isReceiptUuid(receipt['receipt_id']) ||
          receipt['content'] is! Map ||
          (receipt['content'] as Map)['content_revision'] !=
              event['source_revision'] ||
          witness?['source_report_id'] != latest.sourceId ||
          witness?['source_revision'] != event['source_revision'] ||
          witness?['raw_sha256'] != (event['raw'] as Map)['sha256'] ||
          witness?['supplement_sha256'] != event['supplement_sha256'] ||
          witness?['binding'] is! Map ||
          !sameNormalBinding(witness!['binding'] as Map, context) ||
          v3Hash(compactV3Observation(witness)) !=
              v3Hash(tracking?['observation']) ||
          v3Hash(compactV3Ack(ack)) != v3Hash(tracking?['ack']) ||
          await v3IsInactive(state, eventId) ||
          await state.read('repair:$eventId') != null ||
          await state.read('blocked:$eventId') != null) {
        continue;
      }
      try {
        validateV3Ack(ack, {
          'request_id': requestId,
          'events': [event],
        }, digest as String);
      } on FormatException {
        continue;
      }
      final journal = await readNormalObservationsById(queue.db, scope, [
        journalId,
      ]);
      final observed = journal.isEmpty
          ? null
          : NormalObservation.tryRead(journal.single);
      if (observed == null ||
          observed.sourceId != latest.sourceId ||
          observed.revision != journalRev ||
          observed.rawSha != witness['raw_sha256'] ||
          observed.wireSupplementSha != witness['supplement_sha256'] ||
          observed.clientObservationSha != event['client_observation_sha256'] ||
          !sameNormalBinding(observed.binding, context)) {
        continue;
      }
      final prior = observed.revision < latest.revision;
      if (!prior && observed.eventId != latest.eventId) continue;
      out.add(
        _V3StoredRecoveryEvent(
          event.cast<String, Object?>(),
          receipt['receipt_id'] as String,
          context['writer_epoch'] as int,
          observed,
          prior,
        ),
      );
    }
    return out;
  }

  Future<List<_V3StoredRecoveryEvent>> _batchReceiptCandidates(
    _RecoveryOrigin origin,
  ) async {
    final latest = origin.observation;
    final rows = await queue.db.rawQuery(
      '''SELECT substr(key,7) id FROM v3_client_state
        WHERE scope=? AND key>='batch:' AND key<'batch;'
          AND json_valid(value) AND json_extract(value,'\$.events[0].source_report_id')=?
        ORDER BY json_extract(value,'\$.events[0].source_revision') DESC LIMIT 8''',
      [state.scope, latest.sourceId],
    );
    final candidates = <_V3StoredRecoveryEvent>[];
    for (final row in rows) {
      final id = row['id'];
      if (!isReceiptUuid(id) || id == origin.id) continue;
      final original = await _matchingBatch(
        queue.db,
        state,
        origin,
        id as String,
      );
      if (original == null) continue;
      candidates.add(
        _V3StoredRecoveryEvent(
          v3SingleFrozenEvent(original)!,
          null,
          context['writer_epoch'] as int,
          latest,
          false,
          originalBatchDigest: v3HashForRequest(original),
        ),
      );
    }
    return candidates;
  }

  Future<Map<String, Object?>?> _matchingBatch(
    DatabaseExecutor db,
    V3State durable,
    _RecoveryOrigin origin,
    String id, {
    Map<String, Object?>? saved,
  }) async {
    final body = saved ?? await durable.read('batch:$id');
    if (body == null ||
        body['purpose'] != 'upload' ||
        !isReceiptUuid(body['request_id']) ||
        await v3IsInactive(durable, id) ||
        await durable.read('repair:$id') != null ||
        await durable.read('blocked:$id') != null ||
        await durable.read('ack:$id') != null ||
        !(await RetiredProductOrigins.read(durable)).allows(id) ||
        inspectV3FrozenBodyReadOnly(
              id: id,
              body: body,
              ack: null,
              expectedDataset: scope.datasetKey,
              binding: compactV3Binding(context),
              expectedOwner: scope.ownerId,
            ).kind !=
            'resend') {
      return null;
    }
    final event = v3SingleFrozenEvent(body)!;
    final latest = origin.observation;
    if (event['source_report_id'] != latest.sourceId ||
        event['writer_epoch'] != context['writer_epoch'] ||
        !isReportStateRevision(event['source_revision']) ||
        (event['raw'] as Map)['sha256'] != latest.rawSha ||
        event['supplement_sha256'] != latest.wireSupplementSha ||
        event['client_observation_sha256'] != latest.clientObservationSha) {
      return null;
    }
    final witness = await durable.read('observation:$id');
    final binding = witness?['binding'];
    final journalId = witness?['journal_event_id'];
    final journalRev = witness?['journal_revision'];
    if (binding is! Map ||
        !sameNormalBinding(binding, context) ||
        witness?['source_report_id'] != latest.sourceId ||
        witness?['source_revision'] != event['source_revision'] ||
        witness?['raw_sha256'] != latest.rawSha ||
        witness?['supplement_sha256'] != latest.wireSupplementSha ||
        journalId is! String ||
        journalRev is! int ||
        !await matchesNormalJournalLineage(
          db,
          scope,
          latest,
          journalId,
          revision: journalRev,
          requireSavedOrigin: true,
          requiredBinding: latest.binding,
        )) {
      return null;
    }
    try {
      validateV3RawEvents(body);
      v3HashForRequest(body);
    } on FormatException {
      return null;
    }
    return body;
  }

  Future<List<Map<String, Object?>>> _legacyAncestors(
    NormalObservation latest,
  ) async {
    final rows = await queue.db.rawQuery(
      '''SELECT j.event_id,j.source_revision,j.receipt_id,j.payload_sha256,
         j.raw_event_json IS NULL AS fact_only,
         json_extract(CASE WHEN json_valid(j.raw_event_json) THEN j.raw_event_json END,'\$.raw.sha256') raw_sha,
         json_extract(CASE WHEN json_valid(j.raw_event_json) THEN j.raw_event_json END,'\$.supplement_sha256') supplement_sha
         FROM source_journal j WHERE $normalJournalScope
         AND j.source_report_id=? AND j.connection_id=? AND j.writer_epoch=?
         AND (j.source_revision<? OR j.event_id=?)
         AND typeof(j.source_revision)='integer' AND j.source_revision BETWEEN 1 AND ?
         AND $_savedLegacyAck ORDER BY j.source_revision DESC''',
      [
        ...normalJournalArgs(scope),
        latest.sourceId,
        context['connection_id'],
        context['writer_epoch'],
        latest.revision,
        latest.eventId,
        maxV3SourceRevision,
      ],
    );
    final ancestors = <Map<String, Object?>>[];
    for (final row in rows) {
      final prior = (row['source_revision'] as int) < latest.revision;
      final v1 = row['fact_only'] == 1;
      if (!isReceiptUuid(row['event_id']) ||
          !isReceiptUuid(row['receipt_id']) ||
          (v1
              ? !prior || !isReportStateHash(row['payload_sha256'])
              : !isReportStateHash(row['raw_sha']) ||
                    !isReportStateHash(row['supplement_sha']) ||
                    (!prior &&
                        (row['event_id'] != latest.eventId ||
                            row['raw_sha'] != latest.rawSha ||
                            row['supplement_sha'] != latest.wireSupplementSha ||
                            latest.clientObservationSha != null)))) {
        continue;
      }
      ancestors.add({
        'contract': v1 ? 'community-ingest-v1' : 'community-ingest-v2',
        'event_id': row['event_id'],
        'ingest_receipt_id': row['receipt_id'],
        'source_revision': row['source_revision'],
        'writer_epoch': context['writer_epoch'],
        if (v1) 'payload_sha256': row['payload_sha256'],
        if (!v1) ...{
          'raw_sha256': row['raw_sha'],
          'supplement_sha256': row['supplement_sha'],
        },
        'relation': prior ? 'prior' : 'same_v2_promote',
      });
      if (ancestors.length == 8) break;
    }
    return ancestors;
  }

  Future<Map<String, Object?>?> _receiptCandidate(
    V3Api api,
    List<_V3StoredRecoveryEvent> evidence,
    _RecoveryOrigin origin,
    Future<void> Function()? checkpoint,
  ) async {
    final latest = origin.observation;
    final qualified = <String, _V3StoredRecoveryEvent>{};
    for (final candidate in evidence) {
      final event = candidate.event;
      if (candidate.observation.rawSha != latest.rawSha ||
          candidate.observation.wireSupplementSha != latest.wireSupplementSha ||
          event['client_observation_sha256'] != null ||
          (await state.read('receipt:${event['event_id']}'))?['state'] ==
              'parse_pending' ||
          !await matchesNormalJournalLineage(
            queue.db,
            scope,
            latest,
            candidate.observation.eventId,
            revision: candidate.observation.revision,
            requiredBinding: latest.binding,
            requireSavedOrigin: true,
          )) {
        continue;
      }
      qualified[event['event_id'] as String] = candidate;
      if (qualified.length == 8) break;
    }
    if (qualified.isEmpty) return null;
    await checkpoint?.call();
    final response = await api.post('community-ingest-v3/receipts', {
      'protocol': 3,
      'request_id': newUuidV4(),
      'dataset_key': scope.datasetKey,
      'event_ids': qualified.keys.toList(),
    });
    final results = response['results'];
    if (response['protocol'] is! int ||
        response['protocol'] != 3 ||
        results is! List ||
        results.length != qualified.length) {
      throw const FormatException('receipt_invalid');
    }
    final receipts = <String, Map<String, Object?>>{};
    for (final row in results) {
      final id = row is Map ? row['event_id'] : null;
      if (row is! Map ||
          id is! String ||
          !qualified.containsKey(id) ||
          receipts.containsKey(id)) {
        throw const FormatException('receipt_invalid');
      }
      receipts[id] = row.cast<String, Object?>();
    }
    for (final entry in qualified.entries) {
      final candidate = entry.value;
      final receipt = {
        ...receipts[entry.key]!,
        'client_observation_sha256': null,
      };
      if (reportStateTerminal.contains(receipt['state']) &&
          (candidate.receiptId == null ||
              receipt['receipt_id'] == candidate.receiptId) &&
          receiptMatchesNormalObservation(receipt, latest) &&
          (receipt['content'] as Map)['content_revision'] ==
              candidate.event['source_revision']) {
        return {
          ...receipt,
          'original_batch_digest': ?candidate.originalBatchDigest,
        };
      }
    }
    return null;
  }

  Future<bool> _saveAdoption(
    _RecoveryOrigin origin,
    Map<String, Object?>? previous,
    Map<String, Object?>? receipt,
    DateTime now,
  ) async {
    await _active();
    return _write((tx) async {
      final durable = stateIn(tx);
      final latest = origin.observation;
      final live = await _recoveryOrigin(
        tx,
        durable,
        latest.sourceId,
        latest.eventId,
      );
      final key = normalAdoptionKey(
        normalObligationScope(scope),
        latest.eventId,
      );
      if (live?.id != origin.id ||
          live?.revision != origin.revision ||
          !_sameRecoveryObservation(live!.observation, latest) ||
          (await durable.read('rev:${latest.sourceId}'))?['max'] !=
              origin.revision ||
          v3Hash(await durable.read(key)) != v3Hash(previous)) {
        return false;
      }
      final id = receipt?['event_id'] as String?;
      final batch = id == null ? null : await durable.read('batch:$id');
      final batchEvent = batch == null ? null : v3SingleFrozenEvent(batch);
      if (receipt != null) {
        final batchDigest = receipt['original_batch_digest'];
        if (await v3IsInactive(durable, id!) ||
            await durable.read('blocked:$id') != null ||
            await durable.read('repair:$id') != null ||
            !await matchesNormalJournalLineage(
              tx,
              scope,
              latest,
              latest.eventId,
              revision: latest.revision,
              requireSavedOrigin: true,
              requiredBinding: latest.binding,
            ) ||
            (batchDigest != null &&
                (batch == null || v3HashForRequest(batch) != batchDigest))) {
          return false;
        }
        if (batch != null &&
            (await _matchingBatch(tx, durable, origin, id, saved: batch) ==
                    null ||
                batchEvent?['source_revision'] !=
                    (receipt['content'] as Map)['content_revision'] ||
                await durable.read('adopted_batch:$id') != null)) {
          return false;
        }
      }
      final old = previous?['receipt'];
      if (old is Map) {
        final id = old['event_id'];
        await durable.remove('adopted_receipt_poll:$id');
        final due = await durable.read('receipt_due:$id');
        if (due?['report_state'] == true) {
          await durable.remove('receipt_due:$id');
        }
      }
      if (receipt == null) {
        await durable.remove(key);
        return true;
      }
      if (batch != null) {
        // Retain the original request and attested receipt as evidence.
        // No ACK is synthesized for an ambiguous send.
        await writeV3Metadata(
          durable,
          'binding_recovery:$id',
          v3OriginalReceiptEvidence(
            id!,
            batch,
            batchEvent!,
            receipt,
            now.add(const Duration(minutes: 15)),
          ),
        );
        await durable.write('adopted_batch:$id', batch);
        await durable.remove('batch:$id');
      }
      final linkKey = '$linkPrefix${latest.eventId}';
      final link = await durable.read(linkKey);
      if (link?['queue_item_id'] case final String itemId) {
        final changed = await tx.rawUpdate(
          "UPDATE v3_source_queue SET delivery='superseded' "
          "WHERE scope=? AND item_id=? AND source_id=? AND identity=? AND delivery='pending'",
          [
            queue.scope,
            itemId,
            latest.sourceId,
            v3SourceIdentity(
              sourceId: latest.sourceId,
              state: 'ready',
              rawSha256: latest.rawSha,
              supplementSha256: latest.wireSupplementSha,
            ),
          ],
        );
        if (changed == 1) {
          final updated = Map<String, Object?>.of(link!)
            ..remove('queue_item_id')
            ..['resolved_queue_item_id'] = itemId
            ..['server_superseded_event_id'] = origin.id;
          await durable.write(linkKey, updated);
        }
      }
      await writeV3Metadata(durable, key, {
        'head_id': origin.id,
        'head_revision': origin.revision,
        'source_id': latest.sourceId,
        'journal_revision': latest.revision,
        'binding': compactV3Binding(context),
        'receipt': {
          ...compactV3Receipt(receipt),
          'client_observation_sha256': receipt['client_observation_sha256'],
        },
      });
      if (receipt['state'] == 'parse_pending') {
        await durable.write('adopted_receipt_poll:$id', {
          'adoption_key': key,
          'journal_event_id': latest.eventId,
        });
        await durable.write('receipt_due:$id', {
          'ms': now.add(const Duration(minutes: 15)).millisecondsSinceEpoch,
          'report_state': true,
        });
      }
      return true;
    });
  }

  Future<bool> _reserveReissue(
    _RecoveryOrigin origin,
    String budgetKey,
    ReportStateReissue decision,
    DateTime now,
  ) async {
    await _active();
    final latest = origin.observation;
    final sourceId = latest.sourceId;
    final capturedAt = DateTime.parse(latest.capturedAt);
    final loaded = await source.load(sourceId);
    final snapshot = loaded.snapshot;
    if (loaded.state != RawSnapshotState.ready || snapshot == null) {
      return false;
    }
    final input = {
      ...v3ReadyInput(sourceId, snapshot, capturedAt),
      if (latest.clientObservationSha != null)
        ...await _resendComparison(latest),
    };
    if ((input['raw'] as Map)['sha256'] != latest.rawSha ||
        input['supplement_sha256'] != latest.wireSupplementSha ||
        input['client_observation_sha256'] != latest.clientObservationSha) {
      return false;
    }
    return _write((tx) async {
      final durable = stateIn(tx);
      return v3Atomic(durable, (durable) async {
        final live = await _recoveryOrigin(
          tx,
          durable,
          sourceId,
          latest.eventId,
        );
        if (live?.id != origin.id ||
            live?.revision != origin.revision ||
            !_sameRecoveryObservation(live!.observation, latest) ||
            await durable.read(budgetKey) != null ||
            await durable.read(
                  normalAdoptionKey(
                    normalObligationScope(scope),
                    latest.eventId,
                  ),
                ) !=
                null) {
          return false;
        }
        final shared = (await durable.read('rev:$sourceId'))?['max'];
        if (shared != null && shared is! int) return false;
        final legacy = await legacyRevisionFloor(
          sourceId,
          latest.binding,
          executor: tx,
        );
        final floor = [
          shared as int? ?? 0,
          live.revision,
          legacy,
          decision.minimumRevision - 1,
          latest.revision,
        ].reduce(math.max);
        if (floor >= maxV3SourceRevision) return false;
        final revision = floor + 1;
        final id = newUuidV4();
        final event = {
          ...input,
          'event_id': id,
          'source_revision': revision,
          'expected_state_token': decision.token,
        };
        final binding = compactV3Binding(context);
        final queued = await queue.enqueueIn(
          tx,
          V3SourceItem(sourceId, 'ready', event),
          priority: latest.revision,
          retryDelivered: true,
          replacePending: true,
        );
        await durable.write(budgetKey, {'event_id': id});
        await writeV3Metadata(durable, 'reissue_reservation:$budgetKey', {
          ...normalCaptureLinkObservationFields(latest),
          'event_id': id,
          'original_event_id': origin.id,
          'source_revision': revision,
          'expected_state_token': decision.token,
          'captured_at': event['captured_at'],
          'client_observation_sha256': latest.clientObservationSha,
          'binding': binding,
        });
        await writeV3Metadata(durable, 'observation:$id', {
          ...normalCaptureLinkObservationFields(latest),
          'created_at_ms': now.millisecondsSinceEpoch,
          'source_report_id': sourceId,
          'source_revision': revision,
          'supplement_sha256': latest.wireSupplementSha,
          'binding': binding,
        });
        await durable.write('head:$sourceId', {
          'revision': revision,
          'content': v3Hash({
            'source_report_id': sourceId,
            'raw_sha256': latest.rawSha,
            'supplement_sha256': latest.wireSupplementSha,
          }),
          'binding': v3Hash(binding),
          'event': event,
        });
        await durable.write('rev:$sourceId', {'max': revision});
        await durable.write('$linkPrefix${latest.eventId}', {
          ...normalCaptureLinkObservationFields(latest),
          'scope': normalObligationScope(scope),
          'queue_item_id': queued.itemId,
          if (latest.alternateWireSupplementSha != null)
            'wire_hash_checked': true,
          if (latest.clientObservationSha != null)
            'client_observation_sha256': latest.clientObservationSha,
        });
        return true;
      });
    });
  }
}

bool _sameRecoveryObservation(NormalObservation a, NormalObservation b) =>
    a.eventId == b.eventId &&
    a.revision == b.revision &&
    a.rawSha == b.rawSha &&
    a.wireSupplementSha == b.wireSupplementSha &&
    a.clientObservationSha == b.clientObservationSha &&
    a.capturedAt == b.capturedAt;

final class _V3StoredRecoveryEvent {
  const _V3StoredRecoveryEvent(
    this.event,
    this.receiptId,
    this.epoch,
    this.observation,
    this.prior, {
    this.originalBatchDigest,
  });

  final Map<String, Object?> event;
  final String? receiptId;
  final int epoch;
  final NormalObservation observation;
  final bool prior;
  final String? originalBatchDigest;

  Map<String, Object?> asAncestor() => {
    'contract': 'community-ingest-v3',
    'event_id': event['event_id'],
    'v3_receipt_id': receiptId,
    'writer_epoch': epoch,
    'source_revision': event['source_revision'],
    'raw_sha256': (event['raw'] as Map)['sha256'],
    'supplement_sha256': event['supplement_sha256'],
    'client_observation_sha256': event['client_observation_sha256'],
    'relation': 'prior',
  };
}
