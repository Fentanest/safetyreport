// Measures receipt and publication effects on case 61's authenticated disposable stack.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { readFileSync, realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const origin = 'http://127.0.0.1:57721';
const project = 'sr-case61-integ-local';
const root = realpathSync(process.env.SR_CASE61_STACK);
const config = readFileSync(root + '/supabase/config.toml', 'utf8');
assert(config.includes(`project_id = "${project}"`));
assert(config.includes('[api]\nenabled = true\nport = 57721'));
const child = fileURLToPath(new URL('./case61_v4_observe.mjs', import.meta.url));
const observation = 'V4_INGRESS_MEASUREMENT:';

function local(op, input = {}) {
  const run = spawnSync(process.execPath, [child], {
    input: JSON.stringify({op, ...input}), encoding: 'utf8', timeout: 90000,
  });
  if (run.status !== 0) {
    const failure = run.stderr.split('\n').find(line =>
      /^(?:\/functions\/v1\/|\/auth\/v1\/|upload scope refused: )/.test(line));
    throw Error(`fixture ${op}: ${failure ?? 'failed'}`);
  }
  const wire = JSON.parse(run.stdout);
  const measured = run.stderr.split('\n').find(line => line.startsWith(observation));
  return {wire, ack: measured == null ? null : JSON.parse(measured.slice(observation.length))};
}

async function register(fixture, dataset, secretByte) {
  const reply = await fetch(origin + '/functions/v1/community-account/connections', {
    method: 'POST',
    headers: {
      'apikey': fixture.publishable,
      'authorization': 'Bearer ' + fixture.session.access_token,
      'content-type': 'application/json',
    },
    body: JSON.stringify({
      protocol: 1,
      source_app: 'safetyreport-mobile',
      source_mode: 'standalone',
      platform: 'android',
      device_label: 'local restart duplicate probe',
      dataset_key: dataset,
      connection_secret: Buffer.alloc(32, secretByte).toString('base64url'),
      takeover: false,
    }),
  });
  return {status: reply.status, body: await reply.json()};
}

async function manifest(fixture, connection) {
  const reply = await fetch(origin + '/functions/v1/community-ingest/manifest', {
    method: 'POST',
    headers: {
      'apikey': fixture.publishable,
      'authorization': 'Bearer ' + fixture.session.access_token,
      'content-type': 'application/json',
    },
    body: JSON.stringify({protocol: 1, connection_id: connection, after: null, limit: 20}),
  });
  const page = await reply.json();
  assert.equal(reply.status, 200, 'local manifest HTTP failure');
  assert.equal(page.next_after, null);
  return page;
}

function scanWithApp(page, old, fresh) {
  const flutter = process.env.SR_V4_COLLECTOR_FLUTTER;
  if (!flutter) return [old, fresh];
  const run = spawnSync('python3', ['test/native/android_campaign_host/test_sharing_restart_v2_process_cuts.py',
    '--collection', '--flutter', flutter], {
    env: {...process.env, SR_V4_COLLECTION_FIXTURE: JSON.stringify({page, old, fresh})},
    encoding: 'utf8', timeout: 420000,
  });
  if (run.status !== 0) throw Error('collector host test failed\n' + run.stdout + run.stderr);
  const line = run.stdout.split('\n').find(entry => entry.startsWith('V4_COLLECTOR:'));
  assert(line);
  return JSON.parse(line.slice('V4_COLLECTOR:'.length));
}

function sql(statement) {
  return execFileSync('docker', ['exec', '-i', `supabase_db_${project}`, 'psql',
    '-XqAt', '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', 'postgres'], {
    input: statement, encoding: 'utf8', stdio: ['pipe', 'pipe', 'pipe'],
  });
}

function reportFilter(fixture, report) {
  assert(/^[0-9a-f-]{36}$/.test(fixture.uid));
  assert(/^V4[A-Z0-9]+$/.test(report));
  return `contributor_id = '${fixture.uid}'::uuid and source_report_id = '${report}'`;
}

function seedCompletedParse(fixture, report) {
  // Model a report whose previous writer finished the server parser before
  // restart. Current writes still run through the genuine ingress endpoint.
  const source = reportFilter(fixture, report);
  sql(`begin;
    update private.community_report_facts set report_date='2026-11-01' where ${source};
    insert into private.community_report_parsed(contributor_id,dataset_key,source_report_key,parser_version)
      select contributor_id,dataset_key,source_report_key,'fixture-v1'
      from private.community_report_raw where ${source};
    update private.community_report_raw set parse_state='parsed',parsed_parser_version='fixture-v1',
      parsed_registry_version=(select version from private.community_registry_state where id=1) where ${source};
    delete from private.community_parse_queue q using private.community_report_raw r
      where (q.contributor_id,q.dataset_key,q.source_report_key)=(r.contributor_id,r.dataset_key,r.source_report_key)
      and r.contributor_id='${fixture.uid}'::uuid and r.source_report_id='${report}';
    commit;`);
}

function facts(fixture, report) {
  const source = reportFilter(fixture, report);
  const statement = `select json_build_object(
    'rows', (select count(*) from private.community_report_facts where ${source}),
    'published', (select count(*) from private.community_report_facts f where ${source} and private.community_fact_publicly_listed(f)),
    'receipt', (select min(latest_receipt_id::text) from private.community_report_facts where ${source}),
    'receiptCount', (select count(*) from private.community_v3_receipts v join private.community_report_raw r
       on (v.user_id,v.dataset_key,v.source_report_key)=(r.contributor_id,r.dataset_key,r.source_report_key)
       where r.contributor_id = '${fixture.uid}'::uuid and r.source_report_id = '${report}'),
    'rawReceipt', (select min(latest_receipt_id::text) from private.community_report_raw where ${source})
  )`;
  return JSON.parse(sql(statement));
}

let fixture;
try {
  fixture = local('prepare').wire;
  const dataset = createHash('sha256').update('v4-test-dataset-' + fixture.uid).digest('hex');
  const first = await register(fixture, dataset, 9);
  assert.equal(first.status, 200, 'local writer registration failed');
  const connection = first.body.connection?.connection_id ?? first.body.connection_id;
  assert(/^[0-9a-f-]{36}$/.test(connection));
  const conflict = await register(fixture, dataset, 10);
  assert.equal(conflict.status, 409);
  assert.equal(conflict.body.error?.code, 'writer_conflict');
  const target = conflict.body.error?.active_writer?.target_token ??
    conflict.body.active_writer?.target_token;
  const suffix = randomUUID().replaceAll('-', '').toUpperCase();
  const old = 'V4OLD' + suffix;
  const fresh = 'V4NEW' + suffix;
  const oldFirst = local('upload', {fixture, connection, report: old, revision: 1});
  assert(oldFirst.wire.accepted && oldFirst.ack?.durable && oldFirst.wire.rowCount === 1);
  local('publish', {fixture, report: old});
  seedCompletedParse(fixture, old);
  const before = facts(fixture, old);
  assert.equal(before.rows, 1);
  assert.equal(before.published, 1, 'old report must be visible before a retry');
  const page = await manifest(fixture, connection);
  const prefix = createHash('sha256').update('safetyreport|' + old).digest('hex').slice(0, 24);
  assert(page.key_prefixes.includes(prefix));
  const selected = scanWithApp(page, old, fresh);
  assert.deepEqual(new Set(selected), new Set([old, fresh]));
  const uploaded = new Map(selected.map((report, i) =>
    [report, local('upload', {fixture, connection, report, revision: 2 + i})]));
  const duplicate = uploaded.get(old);
  const newReport = uploaded.get(fresh);
  const after = facts(fixture, old);
  const created = facts(fixture, fresh);
  assert(duplicate.ack && newReport.ack);
  assert.match(oldFirst.ack.rawHash, /^[0-9a-f]{64}$/);
  assert.match(oldFirst.ack.supplementHash, /^[0-9a-f]{64}$/);
  assert.equal(oldFirst.ack.rawHash, duplicate.ack.rawHash);
  assert.equal(oldFirst.ack.supplementHash, duplicate.ack.supplementHash);
  console.log(JSON.stringify({
    manifestKeys: page.key_prefixes.length,
    collectorUsed: Boolean(process.env.SR_V4_COLLECTOR_FLUTTER),
    selectedExisting: selected.includes(old),
    selectedNew: selected.includes(fresh),
    writerConflictHttp: conflict.status,
    writerConflictHasTargetToken: /^[0-9a-f]{64}$/.test(target),
    duplicateStatus: duplicate.ack.status,
    duplicateParse: duplicate.ack.parse,
    duplicatePublication: duplicate.ack.publication,
    duplicateDurable: duplicate.ack.durable,
    duplicateReceiptReused: oldFirst.ack.receiptId !== null && oldFirst.ack.receiptId === duplicate.ack.receiptId,
    duplicateNewRawRows: duplicate.wire.rowCount - oldFirst.wire.rowCount,
    duplicateNewFactRows: after.rows - before.rows,
    duplicateNewPublications: after.published - before.published,
    duplicateNewReceipts: after.receiptCount - before.receiptCount,
    rawReceiptChanged: before.rawReceipt !== after.rawReceipt,
    existingPublicationReceiptRetained: before.receipt === after.receipt,
    newStatus: newReport.ack.status,
    newParse: newReport.ack.parse,
    newPublication: newReport.ack.publication,
    newRawRows: newReport.wire.rowCount,
    newPublicationsBeforeParser: created.published,
  }));
} finally {
  if (fixture) local('remove', {uid: fixture.uid});
}
