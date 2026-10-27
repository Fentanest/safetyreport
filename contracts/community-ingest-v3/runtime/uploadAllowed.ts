/** Shared operation-specific gate. Times/revisions/bindings must come from the server. */
export interface UploadContext {
  authenticated: boolean;
  capabilityAvailable: boolean;
  contracts: number[];
  ingestPaused: boolean;
  consent: null | { version: string; current: boolean; revoked: boolean };
  policyPublishedAt: number | null;
  now: number;
  hiddenReasons: string[];
  purpose: 'upload' | 'campaign' | 'recovery';
  recoveryRequired: boolean;
  connectionActive: boolean;
  activeWriter: boolean;
  authSessionBound: boolean;
  officialAccountBound: boolean;
  uploadSession: 'valid' | 'missing' | 'expired';
}
export type Operation = 'can_register_connection' | 'can_rebind' | 'can_issue_upload_session' | 'can_upload_batch';
export interface Decision { allowed: boolean; code: string }
function atLeast(version: string, minimum: string): boolean {
  const match = /^(\d{4})-(\d{2})-(\d{2})\.(\d{1,3})$/;
  if (!match.test(version)) return false;
  const a = version.match(match)!.slice(1).map(Number), b = minimum.match(match)!.slice(1).map(Number);
  for (let i = 0; i < 4; i++) if (a[i] !== b[i]) return a[i] > b[i];
  return true;
}
export function uploadAllowed(c: UploadContext): Record<Operation, Decision> {
  function decide(op: Operation): Decision {
    const deny = (code: string) => ({ allowed: false, code });
    if (!c.authenticated) return deny('authentication_required');
    if (!c.consent) return deny('consent_required');
    if (c.consent.revoked || c.hiddenReasons.includes('user_withdrawal')) return deny('consent_revoked');
    const grace = c.policyPublishedAt !== null && c.now >= c.policyPublishedAt &&
      c.now < c.policyPublishedAt + 14 * 86400000 && atLeast(c.consent.version, '2026-10-21.1');
    if (!c.consent.current && !grace) return deny('consent_outdated');
    if (c.hiddenReasons.includes('upgrade_reconsent_required')) return deny('upgrade_reconsent_required');
    if ((c.recoveryRequired || c.hiddenReasons.includes('challenge_sanction')) && c.purpose !== 'recovery') return deny('recovery_required');
    // Registration and rebind repair their own prerequisites; neither needs a prior upload session.
    if (op === 'can_register_connection' || op === 'can_rebind') return { allowed: true, code: 'allowed' };
    if (!c.capabilityAvailable) return deny('capability_unavailable');
    if (c.ingestPaused) return deny('ingest_paused');
    if (c.contracts.length === 0) return deny('ingest_stopped');
    if (!c.contracts.includes(3)) return deny('contract_unsupported');
    if (!c.connectionActive) return deny('connection_required');
    if (!c.activeWriter) return deny('writer_superseded');
    if (!c.authSessionBound) return deny('session_binding_mismatch');
    if (!c.officialAccountBound) return deny('official_binding_mismatch');
    if (op === 'can_upload_batch' && c.uploadSession !== 'valid') return deny(c.uploadSession === 'expired' ? 'upload_session_expired' : 'upload_session_required');
    return { allowed: true, code: 'allowed' };
  }
  return Object.fromEntries(['can_register_connection','can_rebind','can_issue_upload_session','can_upload_batch'].map(op => [op, decide(op as Operation)])) as Record<Operation, Decision>;
}
