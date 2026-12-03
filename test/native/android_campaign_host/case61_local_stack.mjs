// Case 61 fixture for a disposable Supabase integration project. Auth, writer
// registration, ingestion and manifest requests use the running server.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {createHash, randomInt, randomUUID, webcrypto} from 'node:crypto';
import {readFileSync, realpathSync} from 'node:fs';
import {gzipSync} from 'node:zlib';

const project = 'sr-case61-integ-local';
const origin = 'http://127.0.0.1:57721';
const workdir = realpathSync(process.env.SR_CASE61_STACK ?? '.agent-runs/case61-server');
const config = readFileSync(`${workdir}/supabase/config.toml`, 'utf8');
if (!config.includes(`project_id = "${project}"`) ||
    !config.includes('[api]\nenabled = true\nport = 57721')) {
  throw Error('case61 requires its disposable loopback project');
}
const keys = JSON.parse(execFileSync(process.env.SR_CASE61_SUPABASE ?? 'supabase',
  ['status', '--workdir', workdir, '-o', 'json'], {stdio: ['ignore', 'pipe', 'pipe']}));
if (keys.API_URL !== origin) throw Error('unexpected local stack origin');
const publishable = keys.PUBLISHABLE_KEY ?? keys.ANON_KEY;
const service = keys.SERVICE_ROLE_KEY ?? keys.SECRET_KEY;
if (!publishable || !service) throw Error('local stack keys unavailable');

const input = JSON.parse(readFileSync(0, 'utf8'));
const sha = (value) => createHash('sha256').update(value).digest('hex');
const quote = (value) => "'" + String(value).replaceAll("'", "''") + "'";
const json = (value) => quote(JSON.stringify(value)) + '::jsonb';
const canonical = (value) => {
  if (value === null || typeof value !== 'object') return JSON.stringify(value);
  if (Array.isArray(value)) return '[' + value.map(canonical).join(',') + ']';
  return '{' + Object.keys(value).sort().map((key) =>
    JSON.stringify(key) + ':' + canonical(value[key])).join(',') + '}';
};
const sql = (statement) => execFileSync(
  'docker', ['exec', '-i', `supabase_db_${project}`, 'psql', '-XqAt',
    '-v', 'ON_ERROR_STOP=1', '-U', 'postgres', '-d', 'postgres'],
  {input: statement, encoding: 'utf8', stdio: ['pipe', 'pipe', 'pipe']},
).trim();
const uuid = (value) => {
  if (typeof value !== 'string' ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(value)) {
    throw Error('invalid fixture identity');
  }
  return quote(value) + '::uuid';
};
async function send(path, body, {token = publishable, admin = false, gzip = false,
  method = 'POST'} = {}) {
  const reply = await fetch(origin + path, {
    method,
    headers: {
      apikey: admin ? service : publishable,
      authorization: `Bearer ${admin ? service : token}`,
      'content-type': 'application/json',
      ...(gzip ? {'content-encoding': 'gzip'} : {}),
    },
    ...(body == null ? {} : {
      body: gzip ? gzipSync(JSON.stringify(body)) : JSON.stringify(body),
    }),
  });
  const result = await reply.json();
  if (!reply.ok) {
    const code = result.error?.code ?? result.code;
    const safeCode = /^[a-z0-9_]{1,80}$/.test(code) ? code : 'unknown';
    throw Error(`${path} HTTP ${reply.status} ${safeCode}`);
  }
  return result;
}

function localAuthSession(token) {
  const claims = JSON.parse(Buffer.from(token.split('.')[1], 'base64url'));
  if (claims.iss !== origin + '/auth/v1') throw Error('unexpected fixture issuer');
  return claims.session_id;
}

async function prepare() {
  // The composed migrations leave ingest disabled. Enable it only in the
  // disposable project created for this test.
  sql(`update private.community_v3_config
    set enabled=true, advertise_v3=true, takeover_proof_required=true,
        target_parser_version='fixture-v1',
        parser_compatibility='community-v3-parser-1'
    where singleton`);

  const email = `case61-${randomUUID()}@example.invalid`;
  const password = `Local-${randomUUID()}`;
  const member = String(randomInt(100_000_000, 1_000_000_000));
  const user = await send('/auth/v1/admin/users', {
    email, password, email_confirm: true,
  }, {admin: true});
  try {
    const uid = uuid(user.id);
    sql(`insert into auth.identities(provider_id,user_id,identity_data,provider,created_at,updated_at)
      values(${quote(member)},${uid},${json({sub: member, provider_id: member})},'kakao',now(),now())`);
    const session = await send('/auth/v1/token?grant_type=password', {email, password});
    const token = session.access_token;
    const sessionId = localAuthSession(token);
    const policy = (await send('/functions/v1/community-account/policy',
      {protocol: 1}, {token})).policy;
    const keys = await webcrypto.subtle.generateKey(
      {name: 'ECDSA', namedCurve: 'P-256'}, true, ['sign', 'verify']);
    const signer = await webcrypto.subtle.exportKey('jwk', keys.privateKey);
    const {kty, crv, x, y} = await webcrypto.subtle.exportKey('jwk', keys.publicKey);
    const publicKey = {kty, crv, x, y};
    const fingerprint = sha(canonical(publicKey));
    const keyId = randomUUID();
    const proof = randomUUID();
    sql(`insert into private.community_v3_keys(key_id,user_id,fingerprint,public_jwk)
      values(${uuid(keyId)},${uid},${quote(fingerprint)},${json(publicKey)});
      insert into private.community_v3_sessions(session_id,user_id,auth_session_id,key_id,purpose,scope,
        key_fingerprint,expires_at,attempt_id,verified_verdict,provider,verifier_version)
      values(${uuid(proof)},${uid},${uuid(sessionId)},${uuid(keyId)},'consent',
        ${json({policy_version: policy.version, policy_sha256: policy.consent_text_sha256})},
        ${quote(fingerprint)},now()+interval '10 min',gen_random_uuid(),'{}','play_integrity','case61')`);
    const consent = await send('/functions/v1/community-account/consent', {
      protocol: 3, proof_id: proof, policy_version: policy.version,
      consent_text_sha256: policy.consent_text_sha256, via: 'mobile_standalone', accepted: true,
    }, {token});
    return {
      origin, publishable, session, sessionId, uid: user.id, member,
      signer, publicKey, fingerprint, keyId, grantId: consent.grant_id,
    };
  } catch (error) {
    await send('/auth/v1/admin/users/' + user.id, null, {admin: true, method: 'DELETE'});
    throw error;
  }
}

function issueTakeoverProof({uid, authSessionId, body}) {
  const user = uuid(uid);
  const session = uuid(authSessionId);
  const {integrity_token: token, ...request} = body;
  assert.equal(request.protocol, 3);
  assert.equal(request.provider, 'play_integrity');
  const challenge = JSON.parse(sql(`select json_build_object(
      'keyId', key_id, 'requestHash', request_hash)
    from private.community_v3_nonces
    where challenge_id=${uuid(request.challenge_id)} and user_id=${user}
      and auth_session_id=${session} and purpose='takeover'`));
  assert.match(challenge.requestHash, /^[a-zA-Z0-9_-]{43}$/);
  assert.equal(token, 'case61-' + challenge.requestHash);

  // Supply the result of the synthetic device verifier to the same commit RPC
  // used by the edge handler. PostgreSQL issues and binds the proof to the
  // real nonce, and the registration route must consume it.
  const verified = {
    ...challenge, provider: 'play_integrity', subject: uid,
    trustLevel: 'MEETS_DEVICE_INTEGRITY',
    verifiedVerdict: {fixture: 'case61', requestHashMatches: true},
    verifierVersion: 'case61',
  };
  const proof = JSON.parse(sql(`select public.internal_community_v3_session_commit(
    ${user},${session},${json(request)},${quote(sha(token))},
    ${quote(sha(canonical(body)))},${json(verified)})`));
  assert.equal(proof.purpose, 'takeover');
  return proof;
}

async function upload(fixture, connection, report, revision) {
  const {session, sessionId, uid, keyId, signer, fingerprint, grantId} = fixture;
  const id = uuid(uid);
  const auth = uuid(sessionId);
  const writer = uuid(connection);
  const scope = JSON.parse(sql(`select private.community_v3_scope(${id},${auth},${writer},'upload')`));
  if (scope.error) {
    const code = /^[a-z0-9_]{1,80}$/.test(scope.error) ? scope.error : 'unknown';
    throw Error('upload scope refused: ' + code);
  }
  const uploadId = randomUUID();
  sql(`insert into private.community_v3_sessions(session_id,user_id,auth_session_id,key_id,purpose,scope,
    key_fingerprint,expires_at,attempt_id,verified_verdict,provider,verifier_version)
    values(${uuid(uploadId)},${id},${auth},${uuid(keyId)},'upload',
    ${json({...scope, nonce: 'case61', key_fingerprint: fingerprint})},
    ${quote(fingerprint)},now()+interval '10 min',gen_random_uuid(),'{}','play_integrity','case61')`);
  const body = JSON.parse(readFileSync('contracts/community-ingest-v3/vectors/composed.json'))
    .find((item) => item.name === 'envelope').envelope;
  const event = body.events[0];
  const now = new Date().toISOString();
  Object.assign(body, {
    request_id: randomUUID(), account_id: uid, dataset_key: scope.dataset_key,
    session_id: uploadId, key_id: keyId, connection_id: connection,
    consent_grant_id: grantId, consent_epoch: scope.consent_epoch,
    writer_epoch: scope.writer_epoch, sequence: revision,
    account_control_revision: scope.account_control_revision ?? '0',
    policy_version: scope.policy_version,
  });
  Object.assign(event, {event_id: randomUUID(), source_report_id: report,
    writer_epoch: scope.writer_epoch, source_revision: revision, captured_at: now});
  event.raw.fetched_at = now;
  event.raw.body = JSON.stringify({result: {C_NO: report}});
  event.raw.size = Buffer.byteLength(event.raw.body);
  event.raw.sha256 = sha(event.raw.body);
  const unsigned = structuredClone(body);
  delete unsigned.signature;
  delete unsigned.events[0].raw.body;
  const key = await webcrypto.subtle.importKey(
    'jwk', signer, {name: 'ECDSA', namedCurve: 'P-256'}, false, ['sign']);
  body.signature = Buffer.from(await webcrypto.subtle.sign(
    {name: 'ECDSA', hash: 'SHA-256'}, key, Buffer.from(canonical({
      canonical: 'community-canonical-v3', method: 'POST',
      route: '/community-ingest-v3', body: unsigned,
    })),
  )).toString('base64url');
  const ack = await send('/functions/v1/community-ingest-v3', body,
    {token: session.access_token, gzip: true});
  const observed = JSON.parse(sql(`select json_build_object(
      'fingerprint', (select key_fingerprint from private.community_v3_sessions where session_id=${uuid(uploadId)}),
      'rowCount', (select count(*) from private.community_report_raw
        where contributor_id=${id} and source_report_id=${quote(report)})
    )`));
  return {...observed, accepted: ack.results[0]?.attested === true && ack.results[0]?.durable === true};
}

async function seedPublished(fixture, report) {
  // The initial report belongs to an already completed parse. Seed the local
  // server's published projection from its accepted raw row for manifest reads.
  sql(`insert into private.community_report_facts(contributor_id,dataset_key,source_report_key,source_report_id,
    latest_receipt_id,consent_grant_id,writer_epoch,source_revision,payload_sha256,public_state,
    category,status,disposition,amount_kind,coord_source)
    select contributor_id,dataset_key,source_report_key,source_report_id,latest_receipt_id,
      consent_grant_id,writer_epoch,source_revision,raw_sha256,'completed',
      'other','completed_unknown','none','unknown','none'
    from private.community_report_raw where contributor_id=${uuid(fixture.uid)}
      and source_report_id=${quote(report)}`);
  return true;
}

let result;
try {
  switch (input.op) {
    case 'prepare':
      result = await prepare();
      break;
    case 'issueTakeoverProof':
      result = issueTakeoverProof(input);
      break;
    case 'upload':
      result = await upload(input.fixture, input.connection, input.report, input.revision);
      break;
    case 'publish':
      result = await seedPublished(input.fixture, input.report);
      break;
    case 'remove':
      uuid(input.uid);
      await send('/auth/v1/admin/users/' + input.uid, null, {admin: true, method: 'DELETE'});
      result = true;
      break;
    default:
      throw Error('unknown fixture operation');
  }
  process.stdout.write(JSON.stringify(result));
} catch (error) {
  // subprocess failures can contain auth responses and SQL fixture arguments
  assert(error instanceof Error);
  const safe = /^(?:upload scope refused: [a-z0-9_]+|\/(?:functions|auth)\/v1\/[^ ]+ HTTP \d{3} [a-z0-9_]+)$/.test(error.message);
  process.stderr.write(safe ? error.message + '\n' : `local fixture command failed (${error.name})\n`);
  process.exitCode = 1;
}
