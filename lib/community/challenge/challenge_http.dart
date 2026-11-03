/// Dedicated HTTP transport for `/challenge/{uuid}/received` (M1e §1.4).
///
/// The shared [V3Http] route pattern forbids digits, so it cannot carry the
/// challenge route (GE3). This class never imports the uploader. The
/// credential is bound to the **row's account**: the signed-in identity is read
/// before and after the token is obtained and again immediately before every
/// physical send (including the 401 retry); any change or a passed deadline
/// stops the call before it leaves the device (Yield / Expired, no server
/// verdict).
library;

import '../gate/community_account_client.dart';
import '../ownership/send_coordinator.dart';
import '../ownership/upload_gate.dart';
import '../v3/client.dart' show V3Failure;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'challenge_errors.dart';
import 'challenge_store.dart';
import 'challenge_worker.dart';

typedef ChallengeIdentity = ({String owner, String loginEpoch});

final _challengeUuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _utcStamp = RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$');

const challengeOutcomes = {
  'passed',
  'pending_retry',
  'timeout',
  'identity_mismatch',
  'source_unavailable',
  'inconclusive',
  'infra_exempt',
  'undelivered',
  'login_unavailable',
  'cancelled',
};

class ChallengeHttpTransport implements ChallengeTransport {
  ChallengeHttpTransport({
    required this.origin,
    required this.publicKey,
    required this.client,
    required this.identity,
    required this.token,
    DateTime Function()? clock,
    this.timeout = const Duration(seconds: 30),
    this.maxResponseBytes = 1024 * 1024,
  }) : _clock = clock ?? DateTime.now;

  final String origin, publicKey;
  final http.Client client;

  /// Signed-in identity (owner + login epoch), or null.
  final Future<ChallengeIdentity?> Function() identity;

  /// Access token for the signed-in session; [rejected] asks for a refresh.
  final Future<String?> Function({String? rejected}) token;
  final DateTime Function() _clock;
  final Duration timeout;
  final int maxResponseBytes;

  @override
  Future<ReceivedOutcome> sendReceived(
    ChallengeJob job,
    String requestId,
  ) async {
    final challengeId = job.challenge.id;
    if (!_challengeUuid.hasMatch(challengeId)) {
      return const ReceivedRetry('route_invalid');
    }
    final first = await identity();
    if (first == null || first.owner != job.challenge.accountId) {
      return const ReceivedYield('account_changed');
    }
    String? access = await token();
    final second = await identity();
    if (second == null ||
        second.owner != first.owner ||
        second.loginEpoch != first.loginEpoch) {
      return const ReceivedYield('account_changed');
    }
    if (access == null || access.isEmpty) {
      return const ReceivedRetry('login_unavailable');
    }
    final ownership = OwnershipUploadGate.forCurrentUnit();
    bool? recovery;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        await ownership?.requireAllowed();
      } on OwnershipUploadHold {
        return const ReceivedRetry('ownership_blocked');
      }

      // Synchronous-looking recheck right before the physical send.
      final live = await identity();
      if (live == null ||
          live.owner != first.owner ||
          live.loginEpoch != first.loginEpoch) {
        return const ReceivedYield('account_changed');
      }
      if (!job.challenge.expiresAt.isAfter(_clock().toUtc())) {
        return const ReceivedExpired();
      }
      // D90: ONE exact body per durable request ID. A pinned ID replays its
      // pinned bytes (unknown-outcome retries, 401 retry); an ID from before
      // D90 keeps its three-field shape; only a NEW ID is built from the
      // applied complete snapshot (read first when none/refresh pending).
      final Map<String, Object?> payload;
      if (ownership == null) {
        payload = _body(requestId, challengeId, '0');
      } else {
        var pin = await ownership.receivedPin(requestId);
        recovery ??= pin != null || job.receivedRequestId != null;
        if (pin == null && job.receivedRequestId != null) {
          pin = await ownership.pinReceived(
            requestId,
            const OwnershipReceivedPin.legacy(),
          );
        } else if (pin == null) {
          var acr = await ownership.signingRevision();
          if (acr == null) {
            try {
              await ownership.refreshSnapshotIfDue(
                () => CommunityAccountClient(
                  supabaseUrl: origin,
                  publishableKey: publicKey,
                  client: client,
                ).ownershipSnapshot(accessToken: access!),
              );
            } catch (_) {}
            acr = await ownership.signingRevision();
          }
          if (acr == null) {
            return const ReceivedRetry('ownership_snapshot_pending');
          }
          pin = await ownership.pinReceived(
            requestId,
            OwnershipReceivedPin(acr),
          );
        }
        if (pin == null) {
          return const ReceivedRetry('ownership_control_unavailable');
        }
        if (pin.retired) {
          return const ReceivedRetry(
            'ownership_refresh_required',
            newRequest: true,
          );
        }
        payload = pin.legacyShape
            ? {
                'protocol': 3,
                'request_id': requestId,
                'challenge_id': challengeId,
              }
            : _body(requestId, challengeId, pin.acr!);
      }
      final http.Response response;
      try {
        if (ownership == null) {
          response = await client
              .post(
                Uri.parse(
                  '$origin/functions/v1/community-ingest-v3/challenge/$challengeId/received',
                ),
                headers: {
                  'authorization': 'Bearer $access',
                  'apikey': publicKey,
                  'content-type': 'application/json',
                },
                body: jsonEncode(payload),
              )
              .timeout(timeout);
        } else {
          // D95: prepare (token/identity) -> fenced synchronous commit through
          // the ONE egress; the response is read outside the fence.
          final route = 'community-ingest-v3/challenge/$challengeId/received';
          final packet = FrozenPacket(
            kind: EgressKind.received,
            route: route,
            body: payload,
            jsonEncoding: true,
            recovery: recovery ?? false,
          );
          final egress = OwnershipEgress(
            sink: client,
            origin: origin,
            publicKey: publicKey,
            readiness: ownership.readiness,
            fenceKey: ownership.dbNamespace,
          );
          final accessNow = access!;
          final prepared = await egress.prepareAttempt(
            packet,
            current: () async => true,
            token: ({rejected}) async => accessNow,
          );
          final submission = await egress.submit(packet, prepared);
          response = await http.Response.fromStream(
            await submission.response,
          ).timeout(timeout);
        }
      } on V3Failure catch (e) {
        // Held / rebuild at the final boundary: nothing left the device. A
        // never-submitted body that no longer matches the applied view is
        // retired: a NEW request ID + NEW body after the view is current.
        if (e.code == 'ownership_rebuild_required') {
          await ownership?.retireReceivedPin(requestId);
          return const ReceivedRetry(
            'ownership_rebuild_required',
            newRequest: true,
          );
        }
        return ReceivedRetry(e.reason ?? e.code);
      } catch (_) {
        return const ReceivedRetry('network');
      }
      if (response.bodyBytes.length > maxResponseBytes) {
        return const ReceivedRetry('response_too_large');
      }
      Object? decoded;
      try {
        decoded = jsonDecode(utf8.decode(response.bodyBytes));
      } catch (_) {
        decoded = null;
      }
      if (decoded is Map && decoded.containsKey('account_upload')) {
        try {
          await ownership?.accept(decoded, OwnershipControlSource.denial);
        } on FormatException {
          return const ReceivedRetry('ownership_control_unavailable');
        }
      }
      if (decoded is Map &&
          decoded['error'] is Map &&
          (decoded['error'] as Map)['code'] == 'ownership_refresh_required') {
        // Refused before any write: the pinned stale body is retired; the next
        // attempt reads a complete snapshot first and uses a NEW request ID.
        await ownership?.markRefreshNeeded();
        await ownership?.retireReceivedPin(requestId);
        return const ReceivedRetry(
          'ownership_refresh_required',
          newRequest: true,
        );
      }
      if (response.statusCode == 401 && attempt == 0) {
        access = await token(rejected: access);
        if (access == null || access.isEmpty) {
          return const ReceivedRetry('login_unavailable');
        }
        continue;
      }
      if (response.statusCode == 200) {
        final acked = _ack(decoded, challengeId);
        if (acked is ReceivedAck) await ownership?.dropReceivedPin(requestId);
        return acked;
      }
      return receivedOutcomeForError(
        parseChallengeError(response.statusCode, decoded),
      );
    }
    return const ReceivedRetry('login_unavailable');
  }

  Map<String, Object?> _body(
    String requestId,
    String challengeId,
    String acr,
  ) => {
    'protocol': 3,
    'request_id': requestId,
    'challenge_id': challengeId,
    // D90: authenticated (unsigned route) body + request digest.
    'account_control_revision': acr,
  };

  /// B5: a 200 whose body is not the contract shape is a retry with the same
  /// request id, never a receipt.
  ReceivedOutcome _ack(Object? body, String challengeId) {
    if (body is! Map ||
        body['protocol'] != 3 ||
        body['challenge_id'] != challengeId ||
        body['received_at'] is! String ||
        !_utcStamp.hasMatch(body['received_at'] as String) ||
        body['finalized'] is! bool ||
        !body.containsKey('outcome')) {
      return const ReceivedRetry('ack_invalid');
    }
    final outcome = body['outcome'];
    if (outcome != null &&
        (outcome is! String || !challengeOutcomes.contains(outcome))) {
      return const ReceivedRetry('ack_invalid');
    }
    return ReceivedAck(
      finalized: body['finalized'] as bool,
      outcome: outcome as String?,
    );
  }
}
