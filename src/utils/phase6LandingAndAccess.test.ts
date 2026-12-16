import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { PUBLIC_TRANSLATIONS, tPublic } from '../i18n/publicTranslations';
import { TRANSLATIONS } from '../i18n/translations';
import { resolveEntryRoute } from './authSecurity';
import { mapSupabaseAuthError } from './supabaseAuthSecurity';
import { readStoredUiLanguage, writeStoredUiLanguage } from './uiLanguage';

// Install minimal window/localStorage mock for Node unit test runner if missing
function withMockLocalStorage(fn: (store: Map<string, string>) => void) {
  const originalWindow = (globalThis as { window?: unknown }).window;
  const store = new Map<string, string>();
  const mockStorage = {
    get length() {
      return store.size;
    },
    clear() {
      store.clear();
    },
    getItem(key: string) {
      return store.has(key) ? store.get(key)! : null;
    },
    setItem(key: string, value: string) {
      store.set(key, String(value));
    },
    removeItem(key: string) {
      store.delete(key);
    },
    key(idx: number) {
      return Array.from(store.keys())[idx] ?? null;
    },
  };
  (globalThis as { window?: unknown }).window = { localStorage: mockStorage };
  try {
    fn(store);
  } finally {
    if (originalWindow === undefined) {
      delete (globalThis as { window?: unknown }).window;
    } else {
      (globalThis as { window?: unknown }).window = originalWindow;
    }
  }
}

test('Default UI language is Amharic and stores only language key per device', () => {
  withMockLocalStorage((store) => {
    assert.equal(readStoredUiLanguage(), 'am');
    assert.equal(store.size, 0);

    writeStoredUiLanguage('en');
    assert.equal(readStoredUiLanguage(), 'en');
    assert.deepEqual(Array.from(store.entries()), [['beu_erp_lang_v1', 'en']]);

    writeStoredUiLanguage('am');
    assert.equal(readStoredUiLanguage(), 'am');
    assert.deepEqual(Array.from(store.entries()), [['beu_erp_lang_v1', 'am']]);
  });
});

test('Public landing translations and full ERP translations keep strict 1:1 EN/AM parity', () => {
  const pubEnKeys = Object.keys(PUBLIC_TRANSLATIONS.en).sort();
  const pubAmKeys = Object.keys(PUBLIC_TRANSLATIONS.am).sort();
  assert.deepEqual(pubEnKeys, pubAmKeys);

  const enKeys = Object.keys(TRANSLATIONS.en).sort();
  const amKeys = Object.keys(TRANSLATIONS.am).sort();
  assert.deepEqual(enKeys, amKeys);

  assert.equal(tPublic('am', 'langShortAm'), 'አማ');
  assert.equal(tPublic('en', 'langShortEn'), 'EN');
  assert.equal(TRANSLATIONS.en.errInvalidCredentials, 'Wrong email or password');
});

test('Auth error mapper normalizes login failures to generic non-enumerating message', () => {
  assert.equal(mapSupabaseAuthError(new Error('Invalid login credentials')), 'errInvalidCredentials');
  assert.equal(mapSupabaseAuthError(new Error('Email not confirmed')), 'errInvalidCredentials');
  assert.equal(mapSupabaseAuthError(new Error('User not found')), 'errInvalidCredentials');
  assert.equal(mapSupabaseAuthError(new Error('Invalid email or phone format')), 'errInvalidCredentials');
  assert.equal(mapSupabaseAuthError(new Error('MFA_REQUIRED')), 'errMfaRequired');
});

test('Entry route resolver keeps /setup locked after bootstrap and isolates public routes', () => {
  assert.equal(
    resolveEntryRoute({ orgConfigured: true, isAuthenticated: false, pathname: '/' }),
    'landing',
  );
  assert.equal(
    resolveEntryRoute({ orgConfigured: true, isAuthenticated: true, pathname: '/' }),
    'app',
  );
  assert.equal(
    resolveEntryRoute({ orgConfigured: true, isAuthenticated: false, pathname: '/signin' }),
    'signin',
  );
  assert.equal(
    resolveEntryRoute({ orgConfigured: true, isAuthenticated: false, pathname: '/login' }),
    'signin',
  );
  assert.equal(
    resolveEntryRoute({ orgConfigured: true, isAuthenticated: false, pathname: '/request-access' }),
    'request_access',
  );
  assert.equal(
    resolveEntryRoute({ orgConfigured: true, isAuthenticated: false, pathname: '/setup' }),
    'landing',
  );
  assert.equal(
    resolveEntryRoute({ orgConfigured: false, isAuthenticated: false, pathname: '/setup' }),
    'setup',
  );
});

test('Public landing, signin, and request-access uphold brand, CSP, and anti-enumeration hygiene', () => {
  const root = process.cwd();
  const indexHtml = fs.readFileSync(path.join(root, 'index.html'), 'utf8');
  const indexCss = fs.readFileSync(path.join(root, 'src/index.css'), 'utf8');
  const landing = fs.readFileSync(path.join(root, 'src/components/PublicLandingPage.tsx'), 'utf8');
  const reqPage = fs.readFileSync(path.join(root, 'src/components/RequestAccessPage.tsx'), 'utf8');
  const signIn = fs.readFileSync(path.join(root, 'src/components/SignInScreen.tsx'), 'utf8');
  const serverTs = fs.readFileSync(path.join(root, 'server.ts'), 'utf8');
  const mig020 = fs.readFileSync(
    path.join(root, 'supabase/migrations/020_access_requests_and_security.sql'),
    'utf8',
  );
  const edgeReq = fs.readFileSync(
    path.join(root, 'supabase/functions/request-access/index.ts'),
    'utf8',
  );

  // Default lang="am" & self-hosted fonts only (zero Google Fonts CDN)
  assert.match(indexHtml, /<html\s+lang="am"/);
  assert.doesNotMatch(indexHtml, /fonts\.googleapis\.com|fonts\.gstatic\.com/);
  assert.doesNotMatch(serverTs, /fonts\.googleapis\.com|fonts\.gstatic\.com/);
  assert.match(indexCss, /@fontsource\/noto-sans-ethiopic/);
  assert.match(indexCss, /@fontsource\/plus-jakarta-sans/);
  assert.match(serverTs, /https:\/\/challenges\.cloudflare\.com/);

  // Brand colors, no stock photos, conditional VITE_DEMO_URL, mobile sticky bar, PWA button, BEU Tech identity
  assert.match(landing, /#090909/);
  assert.match(landing, /#FFC400/);
  assert.match(landing, /VITE_DEMO_URL/);
  assert.match(landing, /PWAInstallButton/);
  assert.match(landing, /md:hidden fixed inset-x-0 bottom-0/);
  assert.match(landing, /https:\/\/www\.beutech\.com\.et\//);
  assert.doesNotMatch(landing, /pexels|unsplash|info@beuerp\.et|\+251 11 000 0000/i);
  assert.doesNotMatch(signIn, /tabSignUp|mode\s*===?\s*['"]signup['"]|Create Employee|signUpButton/i);

  // Never link to /setup from public pages or sign-in
  assert.doesNotMatch(landing, /\/setup/);
  assert.doesNotMatch(reqPage, /\/setup/);
  assert.doesNotMatch(signIn, /\/setup/);

  // Request access includes honeypot + Turnstile verification + service-role Edge Function
  assert.match(reqPage, /tabIndex=\{-1\}|autoComplete="off"/);
  assert.match(reqPage, /challenges\.cloudflare\.com\/turnstile/);
  assert.match(edgeReq, /siteverify/);
  assert.match(edgeReq, /TURNSTILE_SECRET_KEY/);
  assert.match(edgeReq, /submit_access_request_server/);

  // Migration 020 checks
  assert.match(mig020, /CREATE TABLE IF NOT EXISTS public\.access_requests/);
  assert.match(mig020, /encrypt_pii/);
  assert.match(mig020, /SET search_path = ''/);
  assert.match(mig020, /FORCE ROW LEVEL SECURITY/);
});
