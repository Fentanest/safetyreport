// Schema-shaped native double for transport fault tests only. This is not the
// Kotlin/SQLite golden adapter and cannot establish native runtime correctness.
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';

const v2Ledger = '00000000-0000-4000-8000-000000000001';
const v2Process = '00000000-0000-4000-8000-000000000002';
const v2Root = '00000000-0000-4000-8000-000000000003';
const v2Participant = '00000000-0000-4000-8000-000000000008';
const v2Engine = '00000000-0000-4000-8000-000000000004';
const v2Session = '00000000-0000-4000-8000-000000000006';
const v2Consumer = '00000000-0000-4000-8000-000000000005';
const v2Db = '00000000-0000-4000-8000-000000000007';

final class ControlV2TestNative {
  // Pre-existing native resource carrier for metadata-only heartbeat tests.
  // Business admission/ownership correctness belongs to the actual Kotlin host.
  final contract = ControlV2Contract.instance;
  final calls = <String>[];
  final issued = <String, Map<String, Object?>>{};
  final heads = <String, Map<String, Object?>>{};
  final commands = <String, Map<String, Object?>>{};
  final receipts = <String, Map<String, Object?>>{};
  final consumed = <String>{};
  final cancelled = <String>{};
  final accepted = {'work': 0, 'settle': 0};
  final ordinals = {'work': 1, 'settle': 1};
  String? dropReply;
  String? rollbackMethod;
  bool competeAtStage = false;
  bool ackRollback = false;
  bool malformedResult = false;
  bool wrongHandle = false;
  bool wrongTicket = false;
  bool wrongUnassignedProof = false;
  String? resolveDisposition;
  int heartbeats = 0;
  String? boundDbUuid = v2Db;
  int bodies = 0;
  int _nonce = 10;

  String nonce() =>
      '00000000-0000-4000-8000-${(_nonce++).toString().padLeft(12, '0')}';

  Map<String, Object?> lane(String name) => {
    'acceptedThrough': accepted[name],
    'nextSeq': accepted[name]! + 1,
    'headState': receipts.containsKey(name)
        ? 'accepted'
        : heads.containsKey(name)
        ? 'prepared'
        : 'empty',
    'sequenceExhausted': false,
  };

  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    calls.add(method);
    contract.validate('args_$method', args);
    final reply = _act(method, controlV2Freeze(args) as Map<String, Object?>);
    final frozen = controlV2Freeze(reply) as Map<String, Object?>;
    if (dropReply == method) {
      dropReply = null;
      throw StateError('test_delivery_lost_after_commit');
    }
    return frozen;
  }

  Map<String, Object?> _act(String method, Map<String, Object?> args) {
    if (method == 'status') {
      return {
        'code': 'Ready',
        'grant': false,
        'health': 'Ready',
        'ledgerEpoch': v2Ledger,
        'processEpoch': v2Process,
        'engineId': v2Engine,
        'rootId': v2Root,
        'generation': 1,
        'boundDbUuid': boundDbUuid,
        'resetState': 'Ready',
        'completionSession': {
          'sessionId': v2Session,
          'engineId': v2Engine,
          'kind': 'engine',
          'runId': null,
        },
        'capacityWait': false,
        'producerCapability': 'test-only-capability',
        'nextIntentOrdinal': {...ordinals},
        'lanes': {
          for (final l in ['work', 'settle']) l: lane(l),
        },
      };
    }
    if (method == 'laneSnapshot') {
      return {
        for (final key in [
          'protocol',
          'ledgerEpoch',
          'processEpoch',
          'rootId',
          'lane',
        ])
          key: args[key],
        'code': 'Ready',
        'grant': false,
        'state': lane(args['lane'] as String),
      };
    }
    if (method == 'issueIntentTicket') {
      final l = args['lane'] as String;
      final prior = issued[l];
      if (prior != null) {
        if (prior['intentNonce'] != args['intentNonce']) {
          return {
            'code': 'IntentOwnerMismatch',
            'accepted': false,
            'retryable': false,
          };
        }
        return {'disposition': 'IssuedMine', 'grant': false, 'ticket': prior};
      }
      final core = contract.ticketCore(args);
      if (wrongTicket) core['consumerOwner'] = v2Db;
      final bytes = utf8.encode(controlV2Canonical(core));
      // Test-only key, never used in production code.
      final mac = Hmac(sha256, List<int>.generate(32, (i) => i)).convert(bytes);
      final ticket = {
        ...args,
        'intentTicket':
            'ct2.${base64Url.encode(bytes).replaceAll('=', '')}.$mac',
      };
      issued[l] = ticket;
      return {'disposition': 'IssuedMine', 'grant': false, 'ticket': ticket};
    }
    if (method == 'stageRequest') {
      final ticket = args['ticket'] as Map<String, Object?>;
      final l = ticket['lane'] as String;
      if (competeAtStage) {
        accepted[l] = accepted[l]! + 1; // native producer commits first
        competeAtStage = false;
      }
      if (args['expectedNext'] != accepted[l]! + 1) {
        return _notPrepared(ticket);
      }
      final seq = args['expectedNext'] as int;
      final command = args['command'] as Map<String, Object?>;
      final handle = {
        ...ticket,
        'seq': seq,
        'requestId': 'r2:$v2Root:${l == 'work' ? 'w' : 's'}:$seq',
        'digest': contract.digest(ticket, seq, command),
      };
      heads[l] = handle;
      commands[l] = command;
      return {
        'disposition': 'PreparedMine',
        'grant': false,
        'handle': wrongHandle ? {...handle, 'digest': '0' * 64} : handle,
      };
    }
    if (method == 'resolveRequest') {
      if (resolveDisposition != null) {
        return {'disposition': resolveDisposition, 'grant': false};
      }
      final ticket = args['ticket'] as Map<String, Object?>;
      final l = ticket['lane'] as String;
      if (!heads.containsKey(l)) return _notPrepared(ticket);
      if (cancelled.contains(l)) {
        return {'disposition': 'Cancelled', 'grant': false, 'handle': heads[l]};
      }
      return {
        'disposition': receipts.containsKey(l)
            ? 'AcceptedMine'
            : 'PreparedMine',
        'grant': false,
        'handle': heads[l],
        if (receipts.containsKey(l)) 'reply': _replay(receipts[l]!),
      };
    }
    final handle = args['handle'] as Map<String, Object?>;
    final l = handle['lane'] as String;
    if (method == 'cancelUnaccepted') {
      if (receipts.containsKey(l)) {
        return {
          'disposition': 'AcceptedMine',
          'grant': false,
          'handle': handle,
          'reply': _replay(receipts[l]!),
        };
      }
      cancelled.add(l);
      accepted[l] = handle['seq'] as int;
      return {'disposition': 'Cancelled', 'grant': false, 'handle': handle};
    }
    if (method == 'executeRequest') {
      if (receipts.containsKey(l)) return _replay(receipts[l]!);
      if (rollbackMethod == method) {
        rollbackMethod = null;
        return {'code': 'StorageWait', 'accepted': false, 'retryable': true};
      }
      final command = commands[l]!;
      final business = command['businessMethod'] as String;
      final result = <String, Object?>{
        'code': switch (business) {
          'heartbeat' => 'Running',
          'bootstrapActualEnd' => 'Ended',
          'enterUnit' => 'Running',
          _ => throw StateError('unsupported_test_business'),
        },
        'grant': business == 'enterUnit',
        'replayed': false,
      };
      if (business == 'heartbeat') heartbeats++;
      if (business == 'enterUnit') bodies++;
      final reply = {'businessMethod': business, 'result': result};
      accepted[l] = handle['seq'] as int;
      receipts[l] = reply;
      return malformedResult
          ? {
              ...reply,
              'result': {...result, 'grant': 'true'},
            }
          : reply;
    }
    if (method == 'consumeRequest') {
      consumed.add(l);
      return {'disposition': 'Consumed', 'grant': false};
    }
    if (method == 'ackRequest') {
      if (ackRollback) {
        return {'code': 'StorageWait', 'accepted': false, 'retryable': true};
      }
      if (!heads.containsKey(l)) {
        return {'disposition': 'AlreadyAcked', 'grant': false};
      }
      if (!consumed.contains(l)) throw StateError('ack_before_consumption');
      heads.remove(l);
      commands.remove(l);
      receipts.remove(l);
      consumed.remove(l);
      cancelled.remove(l);
      issued.remove(l);
      ordinals[l] = ordinals[l]! + 1;
      return {'disposition': 'Acked', 'grant': false};
    }
    throw StateError('unsupported_test_rpc');
  }

  Map<String, Object?> _notPrepared(Map<String, Object?> ticket) => {
    'disposition': 'NotPreparedThisIntent',
    'grant': false,
    'intentState': 'unassigned',
    'ticket': wrongUnassignedProof
        ? {...ticket, 'consumerOwner': v2Db}
        : ticket,
    'laneState': lane(ticket['lane'] as String),
  };

  Map<String, Object?> _replay(Map<String, Object?> original) => {
    ...original,
    'result': {...original['result'] as Map, 'grant': false, 'replayed': true},
  };
}
