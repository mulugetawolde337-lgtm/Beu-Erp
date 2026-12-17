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

test('Entry route resolver keeps /setup locked after bootstrap and removes /request-access', () => {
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
    'landing',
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

test('Simplified entry flow: single Sign In CTA, zero Request Access, forced password change before MFA', () => {
  const root = process.cwd();
  const indexHtml = fs.readFileSync(path.join(root, 'index.html'), 'utf8');
  const indexCss = fs.readFileSync(path.join(root, 'src/index.css'), 'utf8');
  const landing = fs.readFileSync(path.join(root, 'src/components/PublicLandingPage.tsx'), 'utf8');
  const signIn = fs.readFileSync(path.join(root, 'src/components/SignInScreen.tsx'), 'utf8');
  const appShell = fs.readFileSync(path.join(root, 'src/components/AuthenticatedErpApp.tsx'), 'utf8');
  const serverTs = fs.readFileSync(path.join(root, 'server.ts'), 'utf8');
  const mig021 = fs.readFileSync(
    path.join(root, 'supabase/migrations/021_simplify_entry_and_owner_dashboard.sql'),
    'utf8',
  );

  // Request Access artifacts must be completely deleted
  assert.equal(fs.existsSync(path.join(root, 'src/components/RequestAccessPage.tsx')), false);
  assert.equal(fs.existsSync(path.join(root, 'supabase/functions/request-access/index.ts')), false);

  // Default lang="am" & self-hosted fonts only (zero Google Fonts CDN or Turnstile)
  assert.match(indexHtml, /<html\s+lang="am"/);
  assert.doesNotMatch(indexHtml, /fonts\.googleapis\.com|fonts\.gstatic\.com/);
  assert.doesNotMatch(serverTs, /fonts\.googleapis\.com|fonts\.gstatic\.com|challenges\.cloudflare\.com/);
  assert.match(indexCss, /@fontsource\/noto-sans-ethiopic/);
  assert.match(indexCss, /@fontsource\/plus-jakarta-sans/);

  // Brand colors, single Sign In CTA, no demo URL, no stock photos, BEU Tech identity
  assert.match(landing, /#0A0A0A/);
  assert.match(landing, /#FFC800/);
  assert.match(landing, /heroSignInCta/);
  assert.doesNotMatch(landing, /VITE_DEMO_URL|request-access|onNavigateRequestAccess/i);
  assert.match(landing, /PWAInstallButton/);
  assert.match(landing, /https:\/\/www\.beutech\.com\.et\//);
  assert.doesNotMatch(landing, /pexels|unsplash|info@beuerp\.et|\+251 11 000 0000/i);
  assert.doesNotMatch(
    signIn,
    /tabSignUp|mode\s*===?\s*['"]signup['"]|Create Employee|signUpButton|onNavigateRequestAccess|request-access/i,
  );

  // Never link to /setup from public pages or sign-in
  assert.doesNotMatch(landing, /\/setup/);
  assert.doesNotMatch(signIn, /\/setup/);

  // Strict post-sign-in order: forced password change BEFORE MFA gate
  const pwGateIdx = appShell.indexOf('if (userProfile.mustChangePassword)');
  const mfaGateIdx = appShell.indexOf('if (supabaseEnabled && !isLocalMode && mfaGateRequired)');
  assert.ok(pwGateIdx > 0, 'mustChangePassword gate missing in AuthenticatedErpApp');
  assert.ok(mfaGateIdx > pwGateIdx, 'mustChangePassword must execute before mfaGateRequired');

  // Migration 021 drops access_requests & defines Owner Dashboard RPCs with SET search_path = ''
  assert.match(mig021, /DROP TABLE IF EXISTS public\.access_requests CASCADE/);
  assert.match(mig021, /DROP TABLE IF EXISTS public\.access_request_rate_limits CASCADE/);
  assert.match(mig021, /CREATE OR REPLACE FUNCTION public\.get_owner_dashboard_server/);
  assert.match(mig021, /CREATE OR REPLACE FUNCTION public\.get_dashboard_drilldown_server/);
  assert.match(mig021, /CREATE OR REPLACE FUNCTION public\.list_activity_feed_server/);
  assert.match(mig021, /SET search_path = ''/);

  // Firebase, Turnstile, and Demo URL artifacts must be completely deleted
  assert.equal(fs.existsSync(path.join(root, 'firebase-applet-config.json')), false);
  assert.equal(fs.existsSync(path.join(root, 'firebase-blueprint.json')), false);
  assert.equal(fs.existsSync(path.join(root, 'firestore.rules')), false);
  assert.equal(fs.existsSync(path.join(root, 'DRAFT_firestore.rules')), false);
  assert.equal(fs.existsSync(path.join(root, 'src/lib/firebase.ts')), false);
  assert.equal(fs.existsSync(path.join(root, 'src/services/erpFirestore.ts')), false);

  const pkgJson = fs.readFileSync(path.join(root, 'package.json'), 'utf8');
  const viteConfig = fs.readFileSync(path.join(root, 'vite.config.ts'), 'utf8');
  const envExample = fs.readFileSync(path.join(root, '.env.example'), 'utf8');
  assert.doesNotMatch(pkgJson, /firebase/i);
  assert.doesNotMatch(viteConfig, /vendor-firebase|firebase/i);
  assert.doesNotMatch(serverTs, /firebase|TURNSTILE|VITE_DEMO_URL|ADMIN_BOOTSTRAP_SECRET|SESSION_SIGNING_KEY/i);
  assert.doesNotMatch(envExample, /firebase|TURNSTILE|VITE_DEMO_URL|ADMIN_BOOTSTRAP_SECRET|SESSION_SIGNING_KEY/i);
  assert.match(envExample, /VITE_SUPABASE_URL=/);
  assert.match(envExample, /VITE_SUPABASE_ANON_KEY=/);
});

test('scrollToTop and scrollElementToFeedback operate cleanly with reduced-motion support', async () => {
  const { scrollToTop, scrollElementToFeedback } = await import('./scrollFeedback');
  const originalWindow = (globalThis as { window?: unknown }).window;
  const originalDocument = (globalThis as { document?: unknown }).document;
  const calls: Array<{ type: string; arg: unknown }> = [];

  (globalThis as { window?: unknown }).window = {
    scrollTo: (opts: unknown) => calls.push({ type: 'scrollTo', arg: opts }),
    matchMedia: () => ({ matches: true }),
  };
  (globalThis as { document?: unknown }).document = {
    documentElement: { scrollTop: 320 },
    body: { scrollTop: 120 },
  };

  try {
    scrollToTop();
    assert.deepEqual(calls[0], {
      type: 'scrollTo',
      arg: { top: 0, left: 0, behavior: 'auto' },
    });
    assert.equal((globalThis as { document: { documentElement: { scrollTop: number } } }).document.documentElement.scrollTop, 0);
    assert.equal((globalThis as { document: { body: { scrollTop: number } } }).document.body.scrollTop, 0);

    let scrolledIntoView: unknown = null;
    scrollElementToFeedback({
      scrollIntoView: (opts?: unknown) => {
        scrolledIntoView = opts;
      },
    } as unknown as HTMLElement);
    assert.deepEqual(scrolledIntoView, { behavior: 'auto', block: 'center', inline: 'nearest' });
  } finally {
    if (originalWindow === undefined) {
      delete (globalThis as { window?: unknown }).window;
    } else {
      (globalThis as { window?: unknown }).window = originalWindow;
    }
    if (originalDocument === undefined) {
      delete (globalThis as { document?: unknown }).document;
    } else {
      (globalThis as { document?: unknown }).document = originalDocument;
    }
  }
});

test('Session resilience and scroll-to-top / feedback scrolling are wired in App shell', () => {
  const root = process.cwd();
  const appTsx = fs.readFileSync(path.join(root, 'src/App.tsx'), 'utf8');
  const erpApp = fs.readFileSync(path.join(root, 'src/components/AuthenticatedErpApp.tsx'), 'utf8');
  const supaAuth = fs.readFileSync(path.join(root, 'src/services/supabaseAuth.ts'), 'utf8');
  const salesView = fs.readFileSync(path.join(root, 'src/components/SalesCustomersView.tsx'), 'utf8');

  assert.match(appTsx, /onSessionAuthenticated=/);
  assert.match(appTsx, /onSessionCleared=/);
  assert.match(appTsx, /scrollToTop\(\)/);
  assert.match(erpApp, /TOKEN_REFRESHED.*SIGNED_IN|SIGNED_IN.*TOKEN_REFRESHED/);
  assert.match(erpApp, /errSessionExpired/);
  assert.match(erpApp, /handleSelectView/);
  assert.match(supaAuth, /if \(error\) throw error;/);
  assert.match(supaAuth, /if \(aalErr\) throw aalErr;/);
  assert.match(salesView, /modalFeedbackRef/);
});

