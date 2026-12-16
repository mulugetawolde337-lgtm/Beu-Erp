import { lazy, Suspense, useCallback, useEffect, useState } from 'react';
import type { Language } from './types/erp';
import { tPublic } from './i18n/publicTranslations';
import { readStoredUiLanguage, writeStoredUiLanguage } from './utils/uiLanguage';
import { ErrorBoundary } from './components/ErrorBoundary';
import { BrandLogo } from './components/BrandLogo';
import { PublicLandingPage } from './components/PublicLandingPage';

const RequestAccessPage = lazy(() =>
  import('./components/RequestAccessPage').then((m) => ({ default: m.RequestAccessPage })),
);
const AuthenticatedErpApp = lazy(() => import('./components/AuthenticatedErpApp'));

function hasSyncAuthSessionHint(): boolean {
  if (typeof window === 'undefined') return false;
  try {
    if (
      window.localStorage.getItem('beu_erp_local_session_uid') ||
      window.sessionStorage.getItem('beu_erp_local_session_uid')
    ) {
      return true;
    }
    for (let i = 0; i < window.localStorage.length; i++) {
      const key = window.localStorage.key(i);
      if (!key) continue;
      if (/^sb-.*-auth-token$/.test(key) && window.localStorage.getItem(key)) {
        return true;
      }
      if (key.startsWith('firebase:authUser:') && window.localStorage.getItem(key)) {
        return true;
      }
    }
  } catch {
    return false;
  }
  return false;
}

function RouteFallbackSplash({ language }: { language: Language }) {
  return (
    <div className="min-h-screen bg-[#0A0A0A] text-white flex items-center justify-center p-6">
      <div className="text-center space-y-4">
        <BrandLogo size="splash" surface="dark" className="mx-auto" />
        <p className="text-sm font-medium text-neutral-300">{tPublic(language, 'loadingSystem')}</p>
      </div>
    </div>
  );
}

function AppShell() {
  const [language, setLanguage] = useState<Language>(() => readStoredUiLanguage());
  const [pathname, setPathname] = useState<string>(() =>
    typeof window !== 'undefined' ? window.location.pathname : '/',
  );
  const [authHintActive, setAuthHintActive] = useState<boolean>(() => hasSyncAuthSessionHint());

  useEffect(() => {
    document.documentElement.lang = language === 'am' ? 'am' : 'en';
  }, [language]);

  useEffect(() => {
    const onPopState = () => {
      setPathname(window.location.pathname);
    };
    window.addEventListener('popstate', onPopState);
    return () => window.removeEventListener('popstate', onPopState);
  }, []);

  const handleSelectLanguage = useCallback((next: Language) => {
    setLanguage(next);
    writeStoredUiLanguage(next);
  }, []);

  const navigatePath = useCallback((nextPath: string, replace = false) => {
    if (typeof window !== 'undefined' && window.location.pathname !== nextPath) {
      if (replace) {
        window.history.replaceState({}, '', nextPath);
      } else {
        window.history.pushState({}, '', nextPath);
      }
    }
    setPathname(nextPath);
  }, []);

  const normalizedPath = pathname.replace(/\/+$/, '') || '/';
  const shouldLoadAuthenticatedApp =
    authHintActive ||
    normalizedPath === '/signin' ||
    normalizedPath === '/login' ||
    normalizedPath === '/setup';

  if (shouldLoadAuthenticatedApp) {
    return (
      <Suspense fallback={<RouteFallbackSplash language={language} />}>
        <AuthenticatedErpApp
          language={language}
          onSelectLanguage={handleSelectLanguage}
          pathname={pathname}
          navigatePath={navigatePath}
          onSessionCleared={() => setAuthHintActive(false)}
        />
      </Suspense>
    );
  }

  if (normalizedPath === '/request-access') {
    return (
      <Suspense fallback={<RouteFallbackSplash language={language} />}>
        <RequestAccessPage
          language={language}
          onSelectLanguage={handleSelectLanguage}
          onNavigateHome={() => navigatePath('/')}
          onNavigateSignIn={() => navigatePath('/signin')}
        />
      </Suspense>
    );
  }

  return (
    <PublicLandingPage
      language={language}
      onSelectLanguage={handleSelectLanguage}
      onNavigateSignIn={() => navigatePath('/signin')}
      onNavigateRequestAccess={() => navigatePath('/request-access')}
    />
  );
}

export default function App() {
  return (
    <ErrorBoundary>
      <AppShell />
    </ErrorBoundary>
  );
}
