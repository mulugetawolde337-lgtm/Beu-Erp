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
