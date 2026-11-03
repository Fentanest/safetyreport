// Explicit standalone algorithm facade; actual lane implementation is not copied.
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import 'package:sqflite/sqflite.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/campaign/campaign_sender.dart';
import 'package:safetyreport/community/campaign/campaign_coordinator.dart';
import 'package:safetyreport/community/campaign/manifest.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'algorithm_sql_runner.dart';

Future<CampaignSendResult> algorithmCampaignLane({
  required CampaignRunKey key,
  required CampaignStatusInput status,
  required Map<String, Object?>? liveAdvertisement,
  required bool isStaging,
  required List<CampaignItem> Function() listItems,
  required DateTime now,
  required Future<IssuedUploadSession> Function() sessionFactory,
  required Future<Uint8List> Function(Uint8List) sign,
  required CommunityStore store,
  DatabaseFactory? dbFactory,
  V3Api? api,
  http.Client? httpClient,
  Future<String?> Function()? sessionOwner,
  Future<String?> Function()? sessionLoginEpoch,
  Future<int> Function()? sequenceAllocator,
  Future<RawSnapshotLoad> Function(String)? loadRaw,
  required Future<bool> Function() current,
  Future<String?> Function({String? rejected})? token,
  String? leaseToken,
  CampaignSliceBudget? budget,
  int pageSize = 100,
  String clientVersion = '2.7.0',
}) => algorithmUnitBody(
  db: store.db,
  owner: key.accountId,
  body: (session) => runCampaignLane(
    writeRunner: session.write,
    key: key,
    status: status,
    liveAdvertisement: liveAdvertisement,
    isStaging: isStaging,
    listItems: listItems,
    now: now,
    sessionFactory: sessionFactory,
    sign: sign,
    store: store,
    dbFactory: dbFactory,
    api: api,
    httpClient: httpClient,
    sessionOwner: sessionOwner,
    sessionLoginEpoch: sessionLoginEpoch,
    sequenceAllocator: sequenceAllocator,
    loadRaw: loadRaw,
    current: current,
    token: token,
    leaseToken: leaseToken,
    budget: budget,
    pageSize: pageSize,
    clientVersion: clientVersion,
  ),
);
