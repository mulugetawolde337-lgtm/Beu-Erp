import { useState, type FormEvent } from 'react';
import {
  ArrowLeft,
  CheckCircle2,
  Cloud,
  Eye,
  EyeOff,
  HardDrive,
  Lock,
  Mail,
} from 'lucide-react';
import { Language } from '../types/erp';
import { t, TranslationKey } from '../i18n/translations';
import { mapFirebaseAuthErrorCode, validateEmailFormat } from '../utils/authSecurity';
import { parseSignInIdentifier } from '../utils/supabaseAuthSecurity';
import { BrandLogo } from './BrandLogo';

interface SignInScreenProps {
  language: Language;
  onSelectLanguage: (lang: Language) => void;
  onSignIn: (email: string, password: string, rememberMe: boolean) => Promise<void>;
  onSendPasswordReset: (email: string) => Promise<void>;
  onNavigateHome?: () => void;
  onNavigateRequestAccess?: () => void;
  signingIn: boolean;
  authError: string | null;
  onClearError: () => void;
  isLocalMode?: boolean;
  hasLocalWorkspace?: boolean;
  legacyModesDisabled?: boolean;
  loginCooldownSec?: number;
  onSwitchToCloudSignIn?: () => void;
  onSwitchToLocalMode?: () => void;
}

export function SignInScreen({
  language,
  onSelectLanguage,
  onSignIn,
  onSendPasswordReset,
  onNavigateHome,
  onNavigateRequestAccess,
  signingIn,
  authError,
  onClearError,
  isLocalMode = false,
  hasLocalWorkspace = false,
  legacyModesDisabled = false,
  loginCooldownSec = 0,
  onSwitchToCloudSignIn,
  onSwitchToLocalMode,
}: SignInScreenProps) {
  const [mode, setMode] = useState<'login' | 'forgot'>('login');
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [showPassword, setShowPassword] = useState(false);
  const [rememberMe, setRememberMe] = useState(true);
  const [localErrorKey, setLocalErrorKey] = useState<TranslationKey | null>(null);
  const [resetSending, setResetSending] = useState(false);
  const [resetSent, setResetSent] = useState(false);

  const displayError = localErrorKey ? t(language, localErrorKey) : authError;

  const switchMode = (nextMode: 'login' | 'forgot') => {
    setLocalErrorKey(null);
    setResetSent(false);
    onClearError();
    setMode(nextMode);
  };

  const handleLoginSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setLocalErrorKey(null);
    onClearError();

    if (loginCooldownSec > 0) {
      setLocalErrorKey('errLoginRateLimited');
      return;
    }

    const parsed = parseSignInIdentifier(email);
    if (!parsed.valid || !password) {
      setLocalErrorKey('errInvalidCredentials');
      return;
    }

    await onSignIn(parsed.normalized, password, rememberMe);
  };

  const handleResetSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setLocalErrorKey(null);
    setResetSent(false);
    onClearError();

    if (!validateEmailFormat(email)) {
      setLocalErrorKey('errInvalidEmail');
      return;
    }

    setResetSending(true);
    try {
      await onSendPasswordReset(email.trim());
      setResetSent(true);
    } catch (err) {
      setLocalErrorKey(mapFirebaseAuthErrorCode(err));
    } finally {
      setResetSending(false);
    }
  };

  const cardTitle =
    mode === 'login' ? t(language, 'signInTitle') : t(language, 'resetPasswordTitle');

  const cardDesc =
    mode === 'login' ? t(language, 'signInDesc') : t(language, 'resetPasswordDesc');

  return (
    <div className="min-h-screen bg-[#0A0A0A] text-white flex flex-col">
      {/* Header */}
      <header className="border-b border-white/15 bg-[#0A0A0A] shrink-0">
        <div className="max-w-6xl mx-auto px-4 sm:px-6 min-h-[68px] py-2 flex items-center justify-between gap-2">
          <div className="flex items-center gap-3 min-w-0">
            {onNavigateHome ? (
              <a
                href="/"
                onClick={(e) => {
                  e.preventDefault();
                  onNavigateHome();
                }}
                className="inline-flex items-center min-h-[48px] shrink-0"
              >
                <BrandLogo size="header" surface="dark" />
              </a>
            ) : (
              <BrandLogo size="header" surface="dark" />
            )}
          </div>

          <div className="flex items-center gap-2.5 shrink-0">
            <span
              className={`hidden sm:inline-flex items-center gap-1.5 px-2.5 py-1.5 rounded-lg border text-xs font-semibold ${
                isLocalMode
                  ? 'border-[#FFC800]/50 bg-[#FFC800]/10 text-[#FFC800]'
                  : 'border-emerald-400/40 bg-emerald-500/10 text-emerald-300'
              }`}
            >
              {isLocalMode ? <HardDrive className="w-3.5 h-3.5" /> : <Cloud className="w-3.5 h-3.5" />}
              <span>
                {isLocalMode ? t(language, 'localWorkspaceBadge') : t(language, 'syncStatusCloud')}
              </span>
            </span>

            <div
              role="group"
              aria-label={t(language, 'languageLabel')}
              className="inline-flex items-center rounded-lg border border-white/25 bg-white/5 p-0.5"
            >
              <button
                type="button"
                onClick={() => onSelectLanguage('am')}
                aria-pressed={language === 'am'}
                className={`min-h-[44px] min-w-[44px] px-2.5 rounded-md text-xs sm:text-sm font-bold transition-colors cursor-pointer ${
                  language === 'am' ? 'bg-[#FFC800] text-[#0A0A0A]' : 'text-white hover:bg-white/10'
                }`}
              >
                {t(language, 'langShortAm')}
              </button>
              <button
                type="button"
                onClick={() => onSelectLanguage('en')}
                aria-pressed={language === 'en'}
                className={`min-h-[44px] min-w-[44px] px-2.5 rounded-md text-xs sm:text-sm font-bold transition-colors cursor-pointer ${
                  language === 'en' ? 'bg-[#FFC800] text-[#0A0A0A]' : 'text-white hover:bg-white/10'
                }`}
              >
                {t(language, 'langShortEn')}
              </button>
            </div>
          </div>
        </div>
      </header>

      {/* Main Centered Login Card */}
      <main className="flex-1 flex items-center justify-center px-4 sm:px-6 py-8 sm:py-12">
        <div className="w-full max-w-[440px] bg-white text-[#0A0A0A] rounded-2xl border-2 border-neutral-200 p-6 sm:p-8 shadow-2xl space-y-5">
          {onNavigateHome && (
            <button
              type="button"
              onClick={onNavigateHome}
              className="inline-flex items-center gap-2 min-h-[44px] text-xs sm:text-sm font-bold text-[#0A0A0A] hover:underline cursor-pointer"
            >
              <ArrowLeft className="w-4 h-4 shrink-0" />
              <span>{t(language, 'navBackHome')}</span>
            </button>
          )}

          <div>
            <h1 className="font-display text-2xl font-extrabold tracking-tight text-[#0A0A0A] break-words">
              {cardTitle}
            </h1>
            <p className="text-sm text-neutral-700 mt-1.5 leading-relaxed break-words">{cardDesc}</p>
          </div>

          {displayError && (
            <div
              role="alert"
              className="p-3.5 rounded-lg border border-red-300 bg-red-50 text-xs sm:text-sm text-red-900"
            >
              <p className="font-bold mb-0.5">{t(language, 'authErrorTitle')}</p>
              <p>
                {displayError}
                {loginCooldownSec > 0 ? ` (${loginCooldownSec}s)` : ''}
              </p>
            </div>
          )}

          {mode === 'forgot' && resetSent && (
            <div
              role="status"
              className="p-3.5 rounded-lg border border-emerald-200 bg-emerald-50 text-xs sm:text-sm text-emerald-900 flex items-start gap-2.5"
            >
              <CheckCircle2 className="w-4 h-4 text-emerald-700 shrink-0 mt-0.5" />
              <span>{t(language, 'resetEmailSent')}</span>
            </div>
          )}

          {mode === 'login' && (
            <form onSubmit={handleLoginSubmit} noValidate className="space-y-4">
              <div>
                <label
                  htmlFor="login-email"
                  className="block text-xs sm:text-sm font-bold text-[#0A0A0A] mb-1.5"
                >
                  {t(language, 'identifierLabel')}
                </label>
                <div className="relative">
                  <Mail className="w-4 h-4 text-neutral-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="login-email"
                    type="text"
                    autoComplete="username"
                    required
                    value={email}
                    onChange={(e) => setEmail(e.target.value)}
                    placeholder={t(language, 'identifierPlaceholder')}
                    className="w-full min-h-[48px] pl-10 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0A0A0A] focus:outline-none focus:ring-2 focus:ring-[#FFC800]"
                  />
                </div>
              </div>

              <div>
                <label
                  htmlFor="login-password"
                  className="block text-xs sm:text-sm font-bold text-[#0A0A0A] mb-1.5"
                >
                  {t(language, 'passwordLabel')}
                </label>
                <div className="relative">
                  <Lock className="w-4 h-4 text-neutral-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="login-password"
                    type={showPassword ? 'text' : 'password'}
                    autoComplete="current-password"
                    required
                    value={password}
                    onChange={(e) => setPassword(e.target.value)}
                    placeholder={t(language, 'passwordPlaceholder')}
                    className="w-full min-h-[48px] pl-10 pr-12 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0A0A0A] focus:outline-none focus:ring-2 focus:ring-[#FFC800]"
                  />
                  <button
                    type="button"
                    onClick={() => setShowPassword((prev) => !prev)}
                    aria-label={showPassword ? t(language, 'hidePassword') : t(language, 'showPassword')}
                    className="absolute right-1.5 top-1/2 -translate-y-1/2 p-2.5 text-neutral-600 hover:text-[#0A0A0A] cursor-pointer"
                  >
                    {showPassword ? <EyeOff className="w-4 h-4" /> : <Eye className="w-4 h-4" />}
                  </button>
                </div>
              </div>

              <div className="flex items-center justify-between gap-4 pt-1">
                <label className="inline-flex items-center gap-2 min-h-[44px] text-xs sm:text-sm font-medium text-neutral-800 cursor-pointer">
                  <input
                    type="checkbox"
                    checked={rememberMe}
                    onChange={(e) => setRememberMe(e.target.checked)}
                    className="w-4 h-4 accent-[#0A0A0A] rounded"
                  />
                  <span>{t(language, 'rememberMe')}</span>
                </label>

                <button
                  type="button"
                  onClick={() => switchMode('forgot')}
                  className="min-h-[44px] text-xs sm:text-sm font-bold text-[#0A0A0A] hover:underline whitespace-nowrap shrink-0 cursor-pointer"
                >
                  {t(language, 'forgotPasswordLink')}
                </button>
              </div>

              <button
                type="submit"
                disabled={signingIn}
                className="w-full min-h-[48px] mt-1 inline-flex items-center justify-center px-6 py-3 rounded-lg bg-[#FFC800] text-[#0A0A0A] font-extrabold text-sm sm:text-base hover:bg-[#e6b400] disabled:opacity-60 transition-colors cursor-pointer"
              >
                {signingIn ? t(language, 'signingIn') : t(language, 'signInButton')}
              </button>
            </form>
          )}

          {mode === 'forgot' && (
            <form onSubmit={handleResetSubmit} noValidate className="space-y-4">
              <div>
                <label
                  htmlFor="reset-email"
                  className="block text-xs sm:text-sm font-bold text-[#0A0A0A] mb-1.5"
                >
                  {t(language, 'emailLabel')}
                </label>
                <div className="relative">
                  <Mail className="w-4 h-4 text-neutral-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="reset-email"
                    type="email"
                    autoComplete="email"
                    required
                    value={email}
                    onChange={(e) => setEmail(e.target.value)}
                    placeholder={t(language, 'emailPlaceholder')}
                    className="w-full min-h-[48px] pl-10 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0A0A0A] focus:outline-none focus:ring-2 focus:ring-[#FFC800]"
                  />
                </div>
              </div>

              <button
                type="submit"
                disabled={resetSending}
                className="w-full min-h-[48px] inline-flex items-center justify-center px-6 py-3 rounded-lg bg-[#FFC800] text-[#0A0A0A] font-extrabold text-sm hover:bg-[#e6b400] disabled:opacity-60 transition-colors cursor-pointer"
              >
                {resetSending ? t(language, 'sendingReset') : t(language, 'sendResetButton')}
              </button>

              <button
                type="button"
                onClick={() => switchMode('login')}
                className="w-full min-h-[48px] inline-flex items-center justify-center gap-2 px-4 py-2.5 rounded-lg border border-neutral-300 text-xs sm:text-sm font-semibold text-[#0A0A0A] hover:bg-neutral-50 cursor-pointer"
              >
                <ArrowLeft className="w-4 h-4" />
                <span>{t(language, 'backToSignIn')}</span>
              </button>
            </form>
          )}

          {/* Request Access CTA (replaces disabled self-signup) */}
          {onNavigateRequestAccess && mode === 'login' && (
            <div className="pt-4 border-t border-neutral-200 flex flex-col sm:flex-row sm:items-center justify-between gap-2 text-xs sm:text-sm">
              <span className="text-neutral-700">{t(language, 'restrictedAccessNote')}</span>
              <button
                type="button"
                onClick={onNavigateRequestAccess}
                className="min-h-[44px] inline-flex items-center justify-center px-3.5 py-2 rounded-lg border border-[#0A0A0A] text-[#0A0A0A] font-bold hover:bg-neutral-100 whitespace-nowrap shrink-0 cursor-pointer"
              >
                {t(language, 'heroRequestAccessCta')}
              </button>
            </div>
          )}

          {/* Mode Switchers */}
          {(isLocalMode || (!isLocalMode && hasLocalWorkspace)) && (
            <div className="pt-4 border-t border-neutral-200 space-y-2.5 text-center">
              {isLocalMode && onSwitchToCloudSignIn && (
                <button
                  type="button"
                  onClick={onSwitchToCloudSignIn}
                  className="w-full min-h-[48px] inline-flex items-center justify-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 text-xs sm:text-sm font-semibold text-[#0A0A0A] hover:bg-neutral-50 transition-colors cursor-pointer"
                >
                  <Cloud className="w-4 h-4 text-emerald-700 shrink-0" />
                  <span>{t(language, 'switchToCloudLoginLink')}</span>
                </button>
              )}

              {!isLocalMode && !legacyModesDisabled && hasLocalWorkspace && onSwitchToLocalMode && (
                <button
                  type="button"
                  onClick={onSwitchToLocalMode}
                  className="w-full min-h-[48px] inline-flex items-center justify-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 text-xs sm:text-sm font-semibold text-[#0A0A0A] hover:bg-neutral-50 transition-colors cursor-pointer"
                >
                  <HardDrive className="w-4 h-4 text-amber-700 shrink-0" />
                  <span>{t(language, 'switchToLocalLoginLink')}</span>
                </button>
              )}

              {!isLocalMode && legacyModesDisabled && hasLocalWorkspace && (
                <p className="text-xs text-neutral-600">{t(language, 'legacyModesDisabledNotice')}</p>
              )}
            </div>
          )}
        </div>
      </main>

      {/* Footer */}
      <footer className="px-4 sm:px-6 py-5 border-t border-white/10 bg-[#0A0A0A] flex flex-col sm:flex-row items-center justify-between gap-2 text-xs text-neutral-300 shrink-0">
        <p>{t(language, 'loginFooterSupport')}</p>
        <p className="font-semibold text-white">{t(language, 'developedBy')}</p>
      </footer>
    </div>
  );
}
