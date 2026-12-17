import type { TranslationKey } from '../i18n/translations';
import { validateEmailFormat } from './serverPolicy';

export const SESSION_INACTIVITY_TIMEOUT_MS = 15 * 60 * 1000; // 15 minutes
export const MAX_LOGIN_FAILURES_BEFORE_COOLDOWN = 5;
export const BASE_LOGIN_COOLDOWN_MS = 30_000;

export interface ParsedIdentifier {
  valid: boolean;
  type: 'email' | 'phone';
  normalized: string;
}

/**
 * Accepts E.164 phone numbers (+251911223344) or local Ethiopian numbers (0911223344 / 0711223344)
 */
export function normalizePhoneToE164(raw: string): string | null {
  const cleaned = raw.replace(/[\s\-().]/g, '').trim();
  if (!cleaned) return null;
  if (/^\+[1-9][0-9]{7,14}$/.test(cleaned)) {
    return cleaned;
  }
  if (/^0[79][0-9]{8}$/.test(cleaned)) {
    return `+251${cleaned.slice(1)}`;
  }
  if (/^251[79][0-9]{8}$/.test(cleaned)) {
    return `+${cleaned}`;
  }
  return null;
}

export function validatePhoneFormat(raw: string): boolean {
  return normalizePhoneToE164(raw) !== null;
}

export function parseSignInIdentifier(raw: string): ParsedIdentifier {
  const trimmed = raw.trim();
  if (trimmed.includes('@')) {
    return {
      valid: validateEmailFormat(trimmed),
      type: 'email',
      normalized: trimmed.toLowerCase(),
    };
  }
  const e164 = normalizePhoneToE164(trimmed);
  return {
    valid: e164 !== null,
    type: 'phone',
    normalized: e164 ?? trimmed,
  };
}

/**
 * Unwraps Supabase Edge Function invocation errors (`FunctionsHttpError`,
 * `FunctionsFetchError`, `FunctionsRelayError`) so callers receive the server's
 * `{ error }` code/message instead of `"Edge Function returned a non-2xx status code"`.
 */
export async function extractEdgeFunctionError(error: unknown): Promise<Error> {
  if (!error || typeof error !== 'object') {
    return new Error(String(error ?? 'EDGE_FUNCTION_ERROR'));
  }

  const errObj = error as {
    name?: unknown;
    message?: unknown;
    context?: unknown;
  };
  const errName = typeof errObj.name === 'string' ? errObj.name : '';
  const rawMessage = typeof errObj.message === 'string' ? errObj.message : '';
  const lowerRaw = rawMessage.toLowerCase();

  // Inspect Response stored on FunctionsHttpError.context
  const ctx = errObj.context as
    | {
        status?: unknown;
        clone?: () => { text: () => Promise<string> };
        text?: () => Promise<string>;
      }
    | undefined;

  if (ctx && (typeof ctx.text === 'function' || typeof ctx.clone === 'function')) {
    const status = typeof ctx.status === 'number' ? ctx.status : 0;
    let bodyText = '';
    try {
      const readable = typeof ctx.clone === 'function' ? ctx.clone() : ctx;
      if (typeof readable.text === 'function') {
        bodyText = await readable.text();
      }
    } catch {
      bodyText = '';
    }

    let extracted = '';
    if (bodyText.trim()) {
      try {
        const parsed = JSON.parse(bodyText) as Record<string, unknown>;
        const candidate = parsed?.error ?? parsed?.message ?? parsed?.msg ?? parsed?.code;
        if (typeof candidate === 'string' && candidate.trim()) {
          extracted = candidate.trim();
        }
      } catch {
        extracted = bodyText.trim().slice(0, 240);
      }
    }

    const lowerExtracted = extracted.toLowerCase();
    if (
      status === 404 ||
      lowerExtracted.includes('requested function was not found') ||
      lowerExtracted.includes('function not found') ||
      lowerExtracted === 'not_found'
    ) {
      return new Error('EDGE_FUNCTION_NOT_DEPLOYED');
    }
    if (
      status === 401 ||
      lowerExtracted.includes('invalid jwt') ||
      lowerExtracted.includes('missing authorization') ||
      lowerExtracted.includes('invalid or expired authentication session')
    ) {
      return new Error(extracted && extracted !== 'Invalid JWT' ? extracted : 'SESSION_EXPIRED');
    }
    if (extracted) {
      return new Error(extracted);
    }
  }

  if (
    errName === 'FunctionsFetchError' ||
    errName === 'FunctionsRelayError' ||
    lowerRaw.includes('failed to send a request to the edge function') ||
    lowerRaw.includes('relay error invoking the edge function')
  ) {
    return new Error('EDGE_FUNCTION_UNREACHABLE');
  }

  if (error instanceof Error) {
    return error;
  }
  return new Error(rawMessage || 'EDGE_FUNCTION_ERROR');
}

/**
 * Sanitizes Supabase Auth / Edge Function errors so internal SQL/JWT details
 * never leak to the UI.
 */
export function mapSupabaseAuthError(error: unknown): TranslationKey {
  const raw =
    typeof error === 'object' && error !== null && 'message' in error
      ? String((error as { message: unknown }).message)
      : error instanceof Error
        ? error.message
        : String(error ?? '');

  const msg = raw.toLowerCase();

  if (msg.includes('local_password_reset_unsupported')) return 'errLocalPasswordReset';
  if (msg.includes('supabase_not_configured')) return 'errSupabaseNotConfigured';
  if (msg.includes('edge_function_not_deployed')) return 'errEdgeFunctionNotDeployed';
  if (msg.includes('edge_function_unreachable')) return 'errEdgeFunctionUnreachable';
  if (msg.includes('server_not_configured') || msg.includes('server environment is not configured')) {
    return 'errEdgeFunctionNotConfigured';
  }
  if (
    msg.includes('session_expired') ||
    msg.includes('invalid or expired authentication session') ||
    msg.includes('missing authentication token') ||
    msg.includes('invalid jwt')
  ) {
    return 'errSessionExpired';
  }
  if (
    msg.includes('invalid login credentials') ||
    msg.includes('invalid_credentials') ||
    msg.includes('account_not_provisioned') ||
    msg.includes('email not confirmed') ||
    msg.includes('user not found') ||
    msg.includes('user_not_found')
  ) {
    return 'errInvalidCredentials';
  }
  if (msg.includes('too many requests') || msg.includes('rate_limit') || msg.includes('rate limit')) {
    return 'errTooManyRequests';
  }
  if (msg.includes('user_banned') || msg.includes('account_deactivated') || msg.includes('suspended')) {
    return 'errInvalidCredentials';
  }
  if (msg.includes('weak_password') || msg.includes('password should be')) return 'errWeakPassword';
  if (msg.includes('phone_already_exists') || msg.includes('phone_exists')) return 'errPhoneAlreadyInUse';
  if (msg.includes('phone_auth_disabled')) return 'errPhoneAuthDisabled';
  if (
    msg.includes('already registered') ||
    msg.includes('already_exists') ||
    msg.includes('email_already_exists') ||
    msg.includes('email-already-in-use') ||
    msg.includes('email_exists')
  ) {
    return 'errEmailAlreadyInUse';
  }
  if (msg.includes('setup_already_completed')) return 'errSetupAlreadyCompleted';
  if (msg.includes('missing_identifier') || msg.includes('invalid_employee_details')) {
    return 'errInvalidIdentifier';
  }
  if (
    msg.includes('invalid_email') ||
    msg.includes('invalid email') ||
    msg.includes('unable to validate email')
  ) {
    return 'errInvalidCredentials';
  }
  if (msg.includes('unauthorized_role') || msg.includes('insufficient') || msg.includes('permission')) {
    return 'errPermissionDenied';
  }
  if (msg.includes('mfa_required') || msg.includes('aal2')) return 'errMfaRequired';
  if (msg.includes('invalid mfa') || msg.includes('invalid totp') || msg.includes('verification code')) {
    return 'errMfaInvalidCode';
  }
  if (msg.includes('failed to fetch') || msg.includes('network')) {
    return 'connectionWarning';
  }
  return 'errAuthGeneric';
}

/**
 * Employee-provisioning-specific error mapper: avoids misleading sign-in copy
 * ("Wrong email or password" / "Authentication failed") inside admin modals.
 */
export function mapEmployeeProvisionError(error: unknown): TranslationKey {
  const raw =
    typeof error === 'object' && error !== null && 'message' in error
      ? String((error as { message: unknown }).message)
      : error instanceof Error
        ? error.message
        : String(error ?? '');
  const msg = raw.toLowerCase();

  if (
    msg.includes('invalid_email') ||
    msg.includes('invalid email') ||
    msg.includes('unable to validate email')
  ) {
    return 'errInvalidEmail';
  }
  if (msg.includes('unauthorized_role')) {
    return 'errNoPermission';
  }
  if (msg.includes('account_deactivated')) {
    return 'errAccountDeactivated';
  }
  if (msg.includes('account_not_provisioned')) {
    return 'errAccountNotProvisioned';
  }
  if (msg.includes('cannot_modify_self')) {
    return 'errCannotModifySelf';
  }
  if (msg.includes('cannot_modify_bootstrap_admin')) {
    return 'errCannotModifyBootstrapAdmin';
  }
  const mapped = mapSupabaseAuthError(error);
  if (mapped === 'errAuthGeneric' || mapped === 'errInvalidCredentials') {
    return 'errEmployeeCreateFailed';
  }
  return mapped;
}

export interface RateLimitEntry {
  failures: number;
  lockedUntilMs: number;
}

const memoryLimiter = new Map<string, RateLimitEntry>();

export function checkClientLoginRateLimit(
  identifier: string,
  nowMs = Date.now(),
): { locked: boolean; retryAfterSec: number; failures: number } {
  const key = identifier.trim().toLowerCase();
  const entry = memoryLimiter.get(key);
  if (!entry) return { locked: false, retryAfterSec: 0, failures: 0 };

  if (entry.lockedUntilMs > nowMs) {
    return {
      locked: true,
      retryAfterSec: Math.ceil((entry.lockedUntilMs - nowMs) / 1000),
      failures: entry.failures,
    };
  }
  return { locked: false, retryAfterSec: 0, failures: entry.failures };
}

export function recordClientLoginAttempt(
  identifier: string,
  succeeded: boolean,
  nowMs = Date.now(),
): { locked: boolean; retryAfterSec: number; failures: number } {
  const key = identifier.trim().toLowerCase();
  if (succeeded) {
    memoryLimiter.delete(key);
    return { locked: false, retryAfterSec: 0, failures: 0 };
  }

  const prev = memoryLimiter.get(key) ?? { failures: 0, lockedUntilMs: 0 };
  const failures = prev.failures + 1;
  let lockedUntilMs = 0;

  if (failures >= MAX_LOGIN_FAILURES_BEFORE_COOLDOWN) {
    const exponent = Math.min(4, failures - MAX_LOGIN_FAILURES_BEFORE_COOLDOWN);
    lockedUntilMs = nowMs + BASE_LOGIN_COOLDOWN_MS * Math.pow(2, exponent);
  }

  memoryLimiter.set(key, { failures, lockedUntilMs });
  return {
    locked: lockedUntilMs > nowMs,
    retryAfterSec: lockedUntilMs > nowMs ? Math.ceil((lockedUntilMs - nowMs) / 1000) : 0,
    failures,
  };
}

export function resetClientLoginRateLimiterForTest(): void {
  memoryLimiter.clear();
}
