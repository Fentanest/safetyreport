import { canonicalDigest, sha256V3 } from './canonical.ts';
export const VERIFIER_VERSION = 'play-integrity-v3.3';
export class AttestationError extends Error {
  constructor(readonly code: 'attestation_failed' | 'attestation_unavailable' | 'attestation_configuration_error' | 'attestation_clock_skew', readonly reasonCode: string = code, readonly verdictSummary: Record<string, unknown> = {}) { super(code); }
}
export interface AttestationExpectation {
  subject: string; keyId: string; requestHash: string; packageName: string;
  certificateDigests: string[]; versionCodes: string[]; now: number; maxAgeMs: number; futureSkewMs?: number;
}
export interface VerifiedAttestation {
  provider: 'play_integrity'; subject: string; keyId: string; build: string;
  attestedAt: string; requestHash: string; trustLevel: 'MEETS_DEVICE_INTEGRITY';
  verifiedVerdict: Record<string, unknown>; verifierVersion: string;
}
export interface AttestationProvider {
  readonly id: 'play_integrity';
  verify(token: string, expectation: AttestationExpectation): Promise<VerifiedAttestation>;
}
const object = (x: unknown): x is Record<string, unknown> => !!x && typeof x === 'object' && !Array.isArray(x);
/** Decoder MUST call Google's authenticated decode endpoint; never accept client decoded verdicts. */
export class PlayIntegrityProvider implements AttestationProvider {
  readonly id = 'play_integrity' as const;
  constructor(private readonly decode: (token: string, packageName: string) => Promise<unknown>) {}
  async verify(token: string, e: AttestationExpectation): Promise<VerifiedAttestation> {
    let decoded: unknown;
    try { decoded = await this.decode(token, e.packageName); } catch (error) { if (error instanceof AttestationError) throw error; throw new AttestationError('attestation_unavailable'); }
    let summary: Record<string, unknown> = {};
    const deny = (reason = 'verdict_invalid'): never => { throw new AttestationError('attestation_failed',reason,summary); };
    if (!object(decoded) || !object(decoded.tokenPayloadExternal)) throw new AttestationError('attestation_unavailable','verdict_invalid');
    const payload = decoded.tokenPayloadExternal;
    const req = payload.requestDetails, app = payload.appIntegrity, device = payload.deviceIntegrity;
    if (!object(req) || !object(app) || !object(device)) throw new AttestationError('attestation_unavailable','verdict_invalid');
    const bounded=(v:unknown,max=256)=>typeof v==='string'&&v.length<=max?v:null;
    const account=object(payload.accountDetails)?payload.accountDetails:{};
    summary={classificationVersion:VERIFIER_VERSION,provider:this.id,
      appRecognitionVerdict:bounded(app.appRecognitionVerdict,80),
      deviceRecognitionVerdict:Array.isArray(device.deviceRecognitionVerdict)?device.deviceRecognitionVerdict.filter(v=>['MEETS_BASIC_INTEGRITY','MEETS_DEVICE_INTEGRITY','MEETS_STRONG_INTEGRITY','MEETS_VIRTUAL_INTEGRITY'].includes(v as string)):[],
      deviceVerdictPresent:Object.hasOwn(device,'deviceRecognitionVerdict'),
      appLicensingVerdict:bounded(account.appLicensingVerdict,80),
      requestPackageName:bounded(req.requestPackageName),requestPackageMatches:req.requestPackageName===e.packageName,
      requestHashMatches:req.requestHash===e.requestHash,timestampMillis:bounded(req.timestampMillis,20),
      packageName:bounded(app.packageName),versionCode:bounded(app.versionCode,24),
      certificateSha256Digest:Array.isArray(app.certificateSha256Digest)?app.certificateSha256Digest.filter(v=>typeof v==='string'&&v.length<=128).slice(0,10):[]};
    if (req.requestPackageName !== e.packageName || req.requestHash !== e.requestHash ||
        typeof req.timestampMillis !== 'string' || !/^\d+$/.test(req.timestampMillis)) throw new AttestationError('attestation_unavailable','request_binding_invalid',summary);
    const timestamp = Number(req.timestampMillis);
    // Google/server clocks only. A large future skew is a server diagnostic, not a device failure.
    if (!Number.isSafeInteger(timestamp) || e.now - timestamp > e.maxAgeMs) throw new AttestationError('attestation_unavailable','attestation_expired',summary);
    if (timestamp > e.now + (e.futureSkewMs ?? 60000)) throw new AttestationError('attestation_clock_skew','clock_skew',summary);
    if (Object.hasOwn(device,'deviceRecognitionVerdict') && !Array.isArray(device.deviceRecognitionVerdict)) throw new AttestationError('attestation_unavailable','verdict_invalid',summary);
    const labels=Array.isArray(device.deviceRecognitionVerdict)?device.deviceRecognitionVerdict:[];
    // Device failure is primary; an unevaluated app can be a downstream consequence.
    if (!labels.includes('MEETS_DEVICE_INTEGRITY')) {
      summary={...summary,classificationVersion:VERIFIER_VERSION,
        detailReasonCode:labels.length===0?'no_attested_device_labels':'device_integrity_level_not_met',deviceVerdictPresent:Object.hasOwn(device,'deviceRecognitionVerdict'),
        secondaryReasons:app.appRecognitionVerdict==='UNEVALUATED'?['app_unevaluated']:app.appRecognitionVerdict!=='PLAY_RECOGNIZED'?['app_unrecognized']:[]};
      return deny('device_integrity_failed');
    }
    if (app.appRecognitionVerdict !== 'PLAY_RECOGNIZED') return deny('app_unrecognized');
    if (app.packageName !== e.packageName) return deny('package_mismatch');
    if (typeof app.versionCode !== 'string' || !e.versionCodes.includes(app.versionCode)) throw new AttestationError('attestation_configuration_error','build_not_allowed',summary);
    if (!Array.isArray(app.certificateSha256Digest) || app.certificateSha256Digest.length===0 || !app.certificateSha256Digest.every(v=>typeof v==='string'&&e.certificateDigests.includes(v))) return deny('certificate_mismatch');
    return { provider:this.id, subject:e.subject, keyId:e.keyId, build:app.versionCode,
      attestedAt:new Date(timestamp).toISOString(), requestHash:e.requestHash, trustLevel:'MEETS_DEVICE_INTEGRITY',
      verifiedVerdict:summary, verifierVersion:VERIFIER_VERSION };
  }
}
export function base64url(bytes: Uint8Array): string {
  let text = ''; for (const b of bytes) text += String.fromCharCode(b);
  return btoa(text).replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,'');
}
export function decodeBase64url(text: string, length: number): Uint8Array {
  if (!/^[A-Za-z0-9_-]+$/.test(text)) throw new Error('key_invalid');
  const bytes = Uint8Array.from(atob(text.replace(/-/g,'+').replace(/_/g,'/')), c => c.charCodeAt(0));
  if (bytes.length !== length || base64url(bytes) !== text) throw new Error('key_invalid');
  return bytes;
}
export async function importDeviceKey(jwk: JsonWebKey): Promise<CryptoKey> {
  if (jwk.kty !== 'EC' || jwk.crv !== 'P-256' || typeof jwk.x !== 'string' || typeof jwk.y !== 'string' ||
      Object.keys(jwk).sort().join(',') !== 'crv,kty,x,y') throw new Error('key_invalid');
  decodeBase64url(jwk.x,32); decodeBase64url(jwk.y,32);
  return crypto.subtle.importKey('jwk',jwk,{name:'ECDSA',namedCurve:'P-256'},false,['verify']);
}
export async function verifyDeviceSignature(jwk: JsonWebKey, bytes: Uint8Array, signature: string): Promise<boolean> {
  try {
    return await crypto.subtle.verify({name:'ECDSA',hash:'SHA-256'},await importDeviceKey(jwk),
      new Uint8Array(decodeBase64url(signature,64)),new Uint8Array(bytes));
  } catch { return false; }
}
export async function keyFingerprint(jwk: JsonWebKey): Promise<string> {
  await importDeviceKey(jwk);
  return canonicalDigest(jwk);
}
export const tokenHash = sha256V3;

/** Coarse client explanation. Detailed Google grades and secondary causes stay server-side. */
export function publicAttestationReason(error: AttestationError): string {
  if(error.code==='attestation_configuration_error')return 'attestation_configuration_error';
  if(error.code==='attestation_unavailable'||error.code==='attestation_clock_skew')return 'attestation_temporary';
  return error.reasonCode==='device_integrity_failed'?'device_integrity_failed':'app_unrecognized';
}

export function attestationDiagnosticSummary(error: AttestationError): Record<string, unknown> {
 const source=error.verdictSummary;
 return Object.fromEntries(['classificationVersion','detailReasonCode','secondaryReasons','deviceVerdictPresent','provider','appRecognitionVerdict','deviceRecognitionVerdict','appLicensingVerdict','requestPackageName','requestPackageMatches','requestHashMatches','timestampMillis','packageName','versionCode','certificateSha256Digest'].filter(k=>Object.hasOwn(source,k)).map(k=>[k,source[k]]));
}
