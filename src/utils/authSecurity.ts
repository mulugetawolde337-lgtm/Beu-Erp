import type { TranslationKey } from '../i18n/translations';
export {
  canCreateEmployeeAccount,
  canModifyTargetUser,
  isInitialAdminAccount,
  isValidOptionalCompanyEmail,
  resolveEntryRoute,
  sanitizeCompanyLogoUrl,
  validateCompanyLogoUrl,
  validateEmailFormat,
  type UserMutationCheckResult,
} from './serverPolicy';

const WEAK_PASSWORDS = new Set([
  'password',
  'password123',
  'password123!',
  '1234567890',
  'qwerty1234',
  'admin12345',
  'beuerp1234',
  'changeme123',
]);

export interface PasswordValidationResult {
  valid: boolean;
  reasons: Array<'min_length' | 'uppercase' | 'lowercase' | 'digit' | 'symbol' | 'common_weak'>;
}

export function validatePasswordStrength(password: string): PasswordValidationResult {
  const reasons: PasswordValidationResult['reasons'] = [];
  if (password.length < 10) reasons.push('min_length');
  if (!/[A-Z]/.test(password)) reasons.push('uppercase');
  if (!/[a-z]/.test(password)) reasons.push('lowercase');
  if (!/[0-9]/.test(password)) reasons.push('digit');
  if (!/[^A-Za-z0-9]/.test(password)) reasons.push('symbol');
  if (WEAK_PASSWORDS.has(password.trim().toLowerCase())) reasons.push('common_weak');
  return {
    valid: reasons.length === 0,
    reasons,
  };
}

export function generateStrongTempPassword(length = 14): string {
  const upper = 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  const lower = 'abcdefghijkmnopqrstuvwxyz';
  const digits = '23456789';
  const symbols = '!@#$%^&*-_';
  const all = upper + lower + digits + symbols;

  const pickChar = (charset: string): string => {
    const buf = new Uint32Array(1);
    crypto.getRandomValues(buf);
    return charset[buf[0] % charset.length];
  };

  const chars: string[] = [
    pickChar(upper),
    pickChar(lower),
    pickChar(digits),
    pickChar(symbols),
  ];

  while (chars.length < Math.max(12, length)) {
    chars.push(pickChar(all));
  }

  // Fisher-Yates shuffle using CSPRNG
  for (let i = chars.length - 1; i > 0; i--) {
    const buf = new Uint32Array(1);
    crypto.getRandomValues(buf);
    const j = buf[0] % (i + 1);
    const tmp = chars[i];
    chars[i] = chars[j];
    chars[j] = tmp;
  }

  return chars.join('');
}



export function mapFirebaseAuthErrorCode(error: unknown): TranslationKey {
  const rawCode =
    typeof error === 'object' && error !== null && 'code' in error
      ? String((error as { code: unknown }).code)
      : error instanceof Error
        ? error.message
        : String(error ?? '');

  if (rawCode.includes('LOCAL_PASSWORD_RESET_UNSUPPORTED')) {
    return 'errLocalPasswordReset';
  }
  if (
    rawCode.includes('auth/operation-not-allowed') ||
    rawCode.includes('PASSWORD_LOGIN_DISABLED')
  ) {
    return 'errEmailProviderDisabled';
  }
  if (rawCode.includes('auth/unauthorized-domain')) {
    return 'errUnauthorizedDomain';
  }
  if (rawCode.includes('BOOTSTRAP_EMAIL_VERIFICATION_REQUIRED')) {
    return 'errBootstrapVerificationRequired';
  }
  if (
    rawCode.includes('auth/invalid-credential') ||
    rawCode.includes('auth/wrong-password') ||
    rawCode.includes('auth/user-not-found')
  ) {
    return 'errInvalidCredentials';
  }
  if (rawCode.includes('auth/too-many-requests')) {
    return 'errTooManyRequests';
  }
  if (rawCode.includes('auth/user-disabled') || rawCode.includes('ACCOUNT_DEACTIVATED')) {
    return 'errAccountDeactivated';
  }
  if (rawCode.includes('ACCOUNT_NOT_PROVISIONED')) {
    return 'errAccountNotProvisioned';
  }
  if (rawCode.includes('auth/email-already-in-use')) {
    return 'errEmailAlreadyInUse';
  }
  if (rawCode.includes('auth/weak-password') || rawCode.includes('WEAK_PASSWORD')) {
    return 'errWeakPassword';
  }
  if (rawCode.includes('SETUP_ALREADY_COMPLETED')) {
    return 'errSetupAlreadyCompleted';
  }
  if (rawCode.includes('auth/invalid-email')) {
    return 'errInvalidEmail';
  }
  if (rawCode.includes('auth/requires-recent-login')) {
    return 'errRequiresRecentLogin';
  }
  if (rawCode.includes('auth/network-request-failed')) {
    return 'connectionWarning';
  }
  if (
    rawCode.includes('permission-denied') ||
    rawCode.includes('Missing or insufficient permissions')
  ) {
    return 'errPermissionDenied';
  }
  return 'errAuthGeneric';
}
