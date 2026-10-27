/** community-canonical-v3. Deliberately separate from the historical v2 hash codec. */
export const CANONICAL_VERSION = 'community-canonical-v3';
const lone = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/;
function quote(s: string): string {
  if (lone.test(s) || s.includes('\0')) throw new Error('canonical_invalid_string');
  return JSON.stringify(s);
}
export function canonicalV3(value: unknown): string {
  const seen = new Set<object>();
  function encode(v: unknown): string {
    if (v === null) return 'null';
    if (typeof v === 'boolean') return v ? 'true' : 'false';
    if (typeof v === 'string') return quote(v);
    if (typeof v === 'number') {
      if (!Number.isSafeInteger(v) || Object.is(v, -0)) throw new Error('canonical_invalid_number');
      return String(v);
    }
    if (typeof v !== 'object' || !v || seen.has(v)) throw new Error('canonical_invalid_value');
    seen.add(v);
    try {
      if (Array.isArray(v)) {
        if (Object.keys(v).length !== v.length) throw new Error('canonical_sparse_array');
        return '[' + Array.from(v, encode).join(',') + ']';
      }
      if (![Object.prototype, null].includes(Object.getPrototypeOf(v))) throw new Error('canonical_invalid_object');
      return '{' + Object.keys(v).sort().map(k => quote(k) + ':' + encode((v as Record<string, unknown>)[k])).join(',') + '}';
    } finally { seen.delete(v); }
  }
  return encode(value);
}
export async function sha256V3(value: string | Uint8Array): Promise<string> {
  const bytes = typeof value === 'string' ? new TextEncoder().encode(value) : value;
  return Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', new Uint8Array(bytes))), b => b.toString(16).padStart(2, '0')).join('');
}
export async function canonicalDigest(value: unknown): Promise<string> { return sha256V3(canonicalV3(value)); }
/** Sign the complete request, omitting signature and events[*].raw.body. The server supplies method and exact route. */
export function signingBytes(method: string, route: string, envelope: Record<string, unknown>): Uint8Array {
  if (method !== 'POST' || !/^\/community-ingest-v3(?:\/[a-z0-9/-]+)?$/.test(route)) throw new Error('signature_route_invalid');
  const body = { ...envelope };
  delete body.signature;
  if (Array.isArray(body.events)) body.events=body.events.map(event=>{
    if (!event || typeof event!=='object' || Array.isArray(event)) throw new Error('signature_event_invalid');
    const item={...event} as Record<string,unknown>;
    if (item.raw && typeof item.raw==='object' && !Array.isArray(item.raw)) {
      const raw={...item.raw} as Record<string,unknown>;delete raw.body;item.raw=raw;
    }
    return item;
  });
  return new TextEncoder().encode(canonicalV3({ canonical: CANONICAL_VERSION, method, route, body }));
}
