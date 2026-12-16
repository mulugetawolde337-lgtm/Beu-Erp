import test from 'node:test';
import assert from 'node:assert/strict';
import { UserRole } from '../types/erp';
import {
  canCreateEmployeeAccount,
  canModifyTargetUser,
  generateStrongTempPassword,
  isInitialAdminAccount,
  isValidOptionalCompanyEmail,
  mapFirebaseAuthErrorCode,
  resolveEntryRoute,
  sanitizeCompanyLogoUrl,
  validateCompanyLogoUrl,
  validateEmailFormat,
  validatePasswordStrength,
} from './authSecurity';
import { TRANSLATIONS } from '../i18n/translations';

test('rejects weak passwords and accepts strong complex passwords', () => {
  assert.equal(validatePasswordStrength('short1!').valid, false);
  assert.equal(validatePasswordStrength('Password123').valid, false);
  assert.equal(validatePasswordStrength('password123!').valid, false);
  assert.equal(validatePasswordStrength('BeuGen@2026#9').valid, true);
});

test('generates unique cryptographically strong temporary passwords', () => {
  const p1 = generateStrongTempPassword();
  const p2 = generateStrongTempPassword();
  assert.notEqual(p1, p2);
  assert.equal(validatePasswordStrength(p1).valid, true);
  assert.equal(validatePasswordStrength(p2).valid, true);
});

test('validates email format strictly', () => {
  assert.equal(validateEmailFormat('admin@addispower.et'), true);
  assert.equal(validateEmailFormat('not-an-email'), false);
  assert.equal(validateEmailFormat('a@b'), false);
});

test('identifies initial founding Super Administrator account without createdByUid', () => {
  assert.equal(
    isInitialAdminAccount({ role: UserRole.SUPER_ADMIN, createdByUid: undefined }),
    true,
  );
  assert.equal(
    isInitialAdminAccount({ role: UserRole.SUPER_ADMIN, createdByUid: '' }),
    true,
  );
  assert.equal(
    isInitialAdminAccount({ role: UserRole.SUPER_ADMIN, createdByUid: 'founder-uid' }),
    false,
  );
  assert.equal(
    isInitialAdminAccount({ role: UserRole.GENERAL_MANAGER, createdByUid: undefined }),
    false,
  );
});

test('only active Super Administrator can create employee accounts', () => {
  assert.equal(canCreateEmployeeAccount(UserRole.SUPER_ADMIN, true), true);
  assert.equal(canCreateEmployeeAccount(UserRole.SUPER_ADMIN, false), false);
  assert.equal(canCreateEmployeeAccount(UserRole.GENERAL_MANAGER, true), false);
  assert.equal(canCreateEmployeeAccount(UserRole.SALES_MANAGER, true), false);
  assert.equal(canCreateEmployeeAccount(UserRole.SALESPERSON, true), false);
  assert.equal(canCreateEmployeeAccount(UserRole.WAREHOUSE_MANAGER, true), false);
  assert.equal(canCreateEmployeeAccount(UserRole.WAREHOUSE_EMPLOYEE, true), false);
  assert.equal(canCreateEmployeeAccount(UserRole.ACCOUNTANT, true), false);
});

test('prevents self-modification and protects initial Super Administrator from downgrade/deactivation', () => {
  const selfAttempt = canModifyTargetUser({
    actorUid: 'admin-1',
    actorRole: UserRole.SUPER_ADMIN,
    actorIsActive: true,
    targetUid: 'admin-1',
    targetRole: UserRole.SUPER_ADMIN,
  });
  assert.equal(selfAttempt.allowed, false);
  if (!selfAttempt.allowed) {
    assert.equal(selfAttempt.code, 'CANNOT_MODIFY_SELF');
  }

  const founderTarget = canModifyTargetUser({
    actorUid: 'admin-2',
    actorRole: UserRole.SUPER_ADMIN,
    actorIsActive: true,
    targetUid: 'admin-1',
    targetRole: UserRole.SUPER_ADMIN,
    targetCreatedByUid: undefined,
  });
  assert.equal(founderTarget.allowed, false);
  if (!founderTarget.allowed) {
    assert.equal(founderTarget.code, 'CANNOT_MODIFY_BOOTSTRAP_ADMIN');
  }

  const secondaryAdminTarget = canModifyTargetUser({
    actorUid: 'admin-1',
    actorRole: UserRole.SUPER_ADMIN,
    actorIsActive: true,
    targetUid: 'admin-2',
    targetRole: UserRole.SUPER_ADMIN,
    targetCreatedByUid: 'admin-1',
  });
  assert.equal(secondaryAdminTarget.allowed, true);

  const nonAdminAttempt = canModifyTargetUser({
    actorUid: 'mgr-1',
    actorRole: UserRole.GENERAL_MANAGER,
    actorIsActive: true,
    targetUid: 'emp-1',
    targetRole: UserRole.SALESPERSON,
    targetCreatedByUid: 'admin-1',
  });
  assert.equal(nonAdminAttempt.allowed, false);
  if (!nonAdminAttempt.allowed) {
    assert.equal(nonAdminAttempt.code, 'UNAUTHORIZED_ROLE');
  }

  const validAttempt = canModifyTargetUser({
    actorUid: 'admin-1',
    actorRole: UserRole.SUPER_ADMIN,
    actorIsActive: true,
    targetUid: 'emp-1',
    targetRole: UserRole.SALESPERSON,
    targetCreatedByUid: 'admin-1',
  });
  assert.equal(validAttempt.allowed, true);
});

test('maps Firebase Auth error codes to localized translation keys', () => {
  assert.equal(mapFirebaseAuthErrorCode({ code: 'auth/invalid-credential' }), 'errInvalidCredentials');
  assert.equal(mapFirebaseAuthErrorCode({ code: 'auth/operation-not-allowed' }), 'errEmailProviderDisabled');
  assert.equal(mapFirebaseAuthErrorCode({ code: 'auth/unauthorized-domain' }), 'errUnauthorizedDomain');
  assert.equal(mapFirebaseAuthErrorCode({ code: 'auth/too-many-requests' }), 'errTooManyRequests');
  assert.equal(mapFirebaseAuthErrorCode({ code: 'auth/weak-password' }), 'errWeakPassword');
  assert.equal(mapFirebaseAuthErrorCode(new Error('WEAK_PASSWORD')), 'errWeakPassword');
  assert.equal(
    mapFirebaseAuthErrorCode(new Error('SETUP_ALREADY_COMPLETED')),
    'errSetupAlreadyCompleted',
  );
  assert.equal(mapFirebaseAuthErrorCode(new Error('ACCOUNT_NOT_PROVISIONED')), 'errAccountNotProvisioned');
  assert.equal(mapFirebaseAuthErrorCode(new Error('ACCOUNT_DEACTIVATED')), 'errAccountDeactivated');
  assert.equal(
    mapFirebaseAuthErrorCode(new Error('BOOTSTRAP_EMAIL_VERIFICATION_REQUIRED')),
    'errBootstrapVerificationRequired',
  );
  assert.equal(
    mapFirebaseAuthErrorCode(new Error('Missing or insufficient permissions.')),
    'errPermissionDenied',
  );
});

test('sanitizes and validates company logo URLs and optional emails safely', () => {
  assert.equal(validateCompanyLogoUrl(''), true);
  assert.equal(validateCompanyLogoUrl('https://cdn.example.com/logo.png'), true);
  assert.equal(sanitizeCompanyLogoUrl('  https://cdn.example.com/logo.png  '), 'https://cdn.example.com/logo.png');
  assert.equal(validateCompanyLogoUrl('/icon.svg'), true);
  assert.equal(validateCompanyLogoUrl('javascript:alert(1)'), false);
  assert.equal(validateCompanyLogoUrl('http://insecure.example.com/logo.png'), false);

  assert.equal(isValidOptionalCompanyEmail(''), true);
  assert.equal(isValidOptionalCompanyEmail('info@abctrading.com'), true);
  assert.equal(isValidOptionalCompanyEmail('invalid-email'), false);
});

test('resolves single-use setup and public entry routes', () => {
  // Unconfigured organization -> public landing on /, setup ONLY via /setup, signin on /signin or /login
  assert.equal(resolveEntryRoute({ orgConfigured: false, isAuthenticated: false, pathname: '/' }), 'landing');
  assert.equal(resolveEntryRoute({ orgConfigured: false, isAuthenticated: false, pathname: '/setup' }), 'setup');
  assert.equal(resolveEntryRoute({ orgConfigured: false, isAuthenticated: false, pathname: '/signin' }), 'signin');
  assert.equal(resolveEntryRoute({ orgConfigured: false, isAuthenticated: false, pathname: '/login' }), 'signin');
  assert.equal(resolveEntryRoute({ orgConfigured: false, isAuthenticated: false, pathname: '/request-access' }), 'request_access');

  // Configured organization -> setup is locked out even if visiting /setup
  assert.equal(resolveEntryRoute({ orgConfigured: true, isAuthenticated: false, pathname: '/' }), 'landing');
  assert.equal(resolveEntryRoute({ orgConfigured: true, isAuthenticated: false, pathname: '/setup' }), 'landing');
  assert.equal(resolveEntryRoute({ orgConfigured: true, isAuthenticated: false, pathname: '/signin' }), 'signin');
  assert.equal(resolveEntryRoute({ orgConfigured: true, isAuthenticated: false, pathname: '/request-access' }), 'request_access');
  assert.equal(resolveEntryRoute({ orgConfigured: true, isAuthenticated: true, pathname: '/setup' }), 'app');
  assert.equal(resolveEntryRoute({ orgConfigured: true, isAuthenticated: true, pathname: '/' }), 'app');
  assert.equal(resolveEntryRoute({ orgConfigured: true, isAuthenticated: true, pathname: '/signin' }), 'app');
});

test('English and Amharic translations stay synchronized with generic login error copy', () => {
  const enKeys = Object.keys(TRANSLATIONS.en).sort();
  const amKeys = Object.keys(TRANSLATIONS.am).sort();
  assert.deepEqual(enKeys, amKeys);
  assert.equal(TRANSLATIONS.en.errInvalidCredentials, 'Wrong email or password');
  assert.equal(TRANSLATIONS.en.signInTitle, 'Welcome Back');
  assert.equal(TRANSLATIONS.en.signInDesc, 'Sign in to your workspace.');
  assert.equal(
    TRANSLATIONS.en.loginFooterSupport,
    'Need an account? Contact your system administrator.',
  );
  assert.equal(TRANSLATIONS.en.developedBy, 'Developed by BEU Tech.');
});
