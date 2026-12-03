// Observe the existing disposable fixture's real ingress response without signing
// a different packet or changing its original case 61 test code.
import { gunzipSync } from 'node:zlib';

const fetchOriginal = globalThis.fetch;
let observed;
globalThis.fetch = async (url, options) => {
  const reply = await fetchOriginal(url, options);
  if (String(url) !== 'http://127.0.0.1:57721/functions/v1/community-ingest-v3' || !reply.ok) {
    return reply;
  }
  const envelope = JSON.parse(gunzipSync(options.body).toString('utf8'));
  const response = await reply.clone().json();
  if (envelope.events.length !== 1 || response.results.length !== 1) {
    throw Error('unexpected fixture observation cardinality');
  }
  const event = envelope.events[0];
  const ack = response.results[0];
  observed = {
    rawHash: event.raw.sha256,
    supplementHash: event.supplement_sha256,
    status: ack.status,
    receiptId: ack.receipt_id ?? null,
    parse: ack.parse_status ?? null,
    publication: ack.publication_status ?? null,
    durable: ack.durable === true,
    attested: ack.attested === true,
  };
  return reply;
};
await import('./case61_local_stack.mjs');
if (observed) process.stderr.write('V4_INGRESS_MEASUREMENT:' + JSON.stringify(observed) + '\n');
