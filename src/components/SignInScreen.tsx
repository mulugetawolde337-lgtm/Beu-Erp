import { useState, type FormEvent } from 'react';
import {
  ArrowLeft,
  ArrowUpRight,
  CheckCircle2,
  Cloud,
  Eye,
  EyeOff,
  HardDrive,
  Lock,
  Mail,
  ShieldCheck,
} from 'lucide-react';
import { Language } from '../types/erp';
import { t, TranslationKey } from '../i18n/translations';
import { tPublic } from '../i18n/publicTranslations';
import { mapFirebaseAuthErrorCode, validateEmailFormat } from '../utils/authSecurity';
import { parseSignInIdentifier } from '../utils/supabaseAuthSecurity';
import { BrandLogo } from './BrandLogo';
import { ResilientImage } from './ResilientImage';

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

const BEU_TECH_URL = 'https://www.beutech.com.et/';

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
    <div className="min-h-screen bg-[#090909] text-white flex flex-col">
      {/* Header */}
      <header className="border-b border-white/15 bg-[#090909]/95 backdrop-blur-md shrink-0 sticky top-0 z-30">
        <div className="max-w-7xl mx-auto px-4 sm:px-6 lg:px-8 h-[72px] flex items-center justify-between gap-3">
          <div className="flex items-center gap-3 min-w-0">
            {onNavigateHome ? (
              <a
                href="/"
                onClick={(e) => {
                  e.preventDefault();
                  onNavigateHome();
                }}
                className="inline-flex items-center min-h-[44px] shrink-0"
              >
                <BrandLogo size="header" surface="dark" />
              </a>
            ) : (
              <BrandLogo size="header" surface="dark" />
            )}
          </div>

          <div className="flex items-center gap-2.5 shrink-0">
            <span
              className={`hidden sm:inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg border text-xs font-semibold ${
                isLocalMode
                  ? 'border-[#FFC400]/50 bg-[#FFC400]/10 text-[#FFC400]'
                  : 'border-white/20 bg-white/5 text-neutral-200'
              }`}
            >
              {isLocalMode ? <HardDrive className="w-3.5 h-3.5" /> : <Cloud className="w-3.5 h-3.5 text-[#FFC400]" />}
              <span>
                {isLocalMode ? t(language, 'localWorkspaceBadge') : t(language, 'syncStatusCloud')}
              </span>
            </span>

            <div
              role="group"
              aria-label={t(language, 'languageLabel')}
              className="inline-flex items-center rounded-lg border border-white/20 bg-white/5 p-0.5"
            >
              <button
                type="button"
                onClick={() => onSelectLanguage('am')}
                aria-pressed={language === 'am'}
                className={`min-h-[40px] min-w-[42px] px-2.5 rounded-md text-xs font-bold transition-colors cursor-pointer ${
                  language === 'am' ? 'bg-[#FFC400] text-[#090909]' : 'text-white hover:bg-white/10'
                }`}
              >
                {t(language, 'langShortAm')}
              </button>
              <button
                type="button"
                onClick={() => onSelectLanguage('en')}
                aria-pressed={language === 'en'}
                className={`min-h-[40px] min-w-[42px] px-2.5 rounded-md text-xs font-bold transition-colors cursor-pointer ${
                  language === 'en' ? 'bg-[#FFC400] text-[#090909]' : 'text-white hover:bg-white/10'
                }`}
              >
                {t(language, 'langShortEn')}
              </button>
            </div>
          </div>
        </div>
      </header>

      {/* Main Split Stage */}
      <main className="flex-1 grid grid-cols-1 lg:grid-cols-12 items-stretch">
        {/* Left Atmospheric Industrial Panel (Desktop) */}
        <section className="hidden lg:flex lg:col-span-6 relative bg-[#090909] overflow-hidden border-r border-white/10 flex-col justify-between p-12 xl:p-16">
          <ResilientImage
            src="/src/assets/images/auth_power_warehouse_bg_1797327224999.jpg"
            alt="Industrial diesel generator warehouse interior"
            ariaHidden
            loading="eager"
            className="absolute inset-0 w-full h-full object-cover pointer-events-none select-none"
          />
          <div
            aria-hidden="true"
            className="absolute inset-0 bg-gradient-to-t from-[#090909] via-[#090909]/82 to-[#090909]/65 pointer-events-none"
          />

          <div className="relative z-10 space-y-5 max-w-lg pt-4">
            <div className="flex items-center gap-3">
              <span className="w-8 h-[2px] bg-[#FFC400]" aria-hidden="true" />
              <span className="text-xs font-bold tracking-[0.18em] text-[#FFC400] uppercase">
                {tPublic(language, 'heroKicker')}
              </span>
            </div>
            <h2 className="font-display text-3xl xl:text-4xl font-extrabold tracking-tight text-white leading-[1.15]">
              {tPublic(language, 'heroTitle')}
            </h2>
            <p className="text-sm xl:text-base text-neutral-300 leading-relaxed">
              {tPublic(language, 'securitySectionSubtitle')}
            </p>
          </div>

          <div className="relative z-10 max-w-lg rounded-2xl border border-white/15 bg-[#090909]/80 backdrop-blur-md p-6 space-y-3">
            <div className="flex items-center gap-2.5 text-xs font-bold tracking-[0.12em] text-[#FFC400] uppercase">
              <ShieldCheck className="w-4 h-4 shrink-0" aria-hidden="true" />
              <span>{tPublic(language, 'secItem3Title')}</span>
            </div>
            <p className="text-sm text-neutral-200 leading-relaxed">
              {tPublic(language, 'secItem3Desc')}
            </p>
            <div className="pt-2 border-t border-white/10 flex items-center justify-between text-xs text-neutral-400">
              <span>{tPublic(language, 'footerLocation')}</span>
              <a
                href={BEU_TECH_URL}
                target="_blank"
                rel="noopener noreferrer"
                className="inline-flex items-center gap-1 text-white hover:text-[#FFC400] transition-colors font-semibold"
              >
                <span>{t(language, 'developedBy')}</span>
                <ArrowUpRight className="w-3.5 h-3.5" aria-hidden="true" />
              </a>
            </div>
          </div>
        </section>

        {/* Right Sign-In Form Surface */}
        <section className="lg:col-span-6 bg-[#151515] flex items-center justify-center px-4 sm:px-8 py-10 sm:py-14">
          <div className="w-full max-w-[460px] bg-white text-[#090909] rounded-2xl border border-neutral-200 p-6 sm:p-9 shadow-2xl space-y-5">
            {onNavigateHome && (
              <button
                type="button"
                onClick={onNavigateHome}
                className="inline-flex items-center gap-2 min-h-[44px] text-xs sm:text-sm font-bold text-[#090909] hover:underline cursor-pointer"
              >
                <ArrowLeft className="w-4 h-4 shrink-0" />
                <span>{t(language, 'navBackHome')}</span>
              </button>
            )}

            <div>
              <h1 className="font-display text-2xl sm:text-[26px] font-extrabold tracking-tight text-[#090909] break-words">
                {cardTitle}
              </h1>
              <p className="text-sm text-neutral-600 mt-1.5 leading-relaxed break-words">
                {cardDesc}
              </p>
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
                    className="block text-xs sm:text-sm font-bold text-[#090909] mb-1.5"
                  >
                    {t(language, 'identifierLabel')}
                  </label>
                  <div className="relative">
                    <Mail className="w-4 h-4 text-neutral-500 absolute left-3.5 top-1/2 -translate-y-1/2 pointer-events-none" />
                    <input
                      id="login-email"
                      type="text"
                      autoComplete="username"
                      required
                      value={email}
                      onChange={(e) => setEmail(e.target.value)}
                      placeholder={t(language, 'identifierPlaceholder')}
                      className="w-full min-h-[48px] pl-10 pr-3.5 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#090909] focus:outline-none focus:ring-2 focus:ring-[#FFC400] focus:border-[#090909]"
                    />
                  </div>
                </div>

                <div>
                  <label
                    htmlFor="login-password"
                    className="block text-xs sm:text-sm font-bold text-[#090909] mb-1.5"
                  >
                    {t(language, 'passwordLabel')}
                  </label>
                  <div className="relative">
                    <Lock className="w-4 h-4 text-neutral-500 absolute left-3.5 top-1/2 -translate-y-1/2 pointer-events-none" />
                    <input
                      id="login-password"
                      type={showPassword ? 'text' : 'password'}
                      autoComplete="current-password"
                      required
                      value={password}
                      onChange={(e) => setPassword(e.target.value)}
                      placeholder={t(language, 'passwordPlaceholder')}
                      className="w-full min-h-[48px] pl-10 pr-12 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#090909] focus:outline-none focus:ring-2 focus:ring-[#FFC400] focus:border-[#090909]"
                    />
                    <button
                      type="button"
                      onClick={() => setShowPassword((prev) => !prev)}
                      aria-label={showPassword ? t(language, 'hidePassword') : t(language, 'showPassword')}
                      className="absolute right-1.5 top-1/2 -translate-y-1/2 p-2.5 text-neutral-600 hover:text-[#090909] cursor-pointer"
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
                      className="w-4 h-4 accent-[#090909] rounded"
                    />
                    <span>{t(language, 'rememberMe')}</span>
                  </label>

                  <button
                    type="button"
                    onClick={() => switchMode('forgot')}
                    className="min-h-[44px] text-xs sm:text-sm font-bold text-[#090909] hover:underline whitespace-nowrap shrink-0 cursor-pointer"
                  >
                    {t(language, 'forgotPasswordLink')}
                  </button>
                </div>

                <button
                  type="submit"
                  disabled={signingIn}
                  className="w-full min-h-[50px] mt-1 inline-flex items-center justify-center px-6 py-3 rounded-lg bg-[#FFC400] text-[#090909] font-extrabold text-sm sm:text-base hover:bg-[#e8b300] disabled:opacity-60 transition-colors cursor-pointer"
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
                    className="block text-xs sm:text-sm font-bold text-[#090909] mb-1.5"
                  >
                    {t(language, 'emailLabel')}
                  </label>
                  <div className="relative">
                    <Mail className="w-4 h-4 text-neutral-500 absolute left-3.5 top-1/2 -translate-y-1/2 pointer-events-none" />
                    <input
                      id="reset-email"
                      type="email"
                      autoComplete="email"
                      required
                      value={email}
                      onChange={(e) => setEmail(e.target.value)}
                      placeholder={t(language, 'emailPlaceholder')}
                      className="w-full min-h-[48px] pl-10 pr-3.5 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#090909] focus:outline-none focus:ring-2 focus:ring-[#FFC400] focus:border-[#090909]"
                    />
                  </div>
                </div>

                <button
                  type="submit"
                  disabled={resetSending}
                  className="w-full min-h-[50px] inline-flex items-center justify-center px-6 py-3 rounded-lg bg-[#FFC400] text-[#090909] font-extrabold text-sm hover:bg-[#e8b300] disabled:opacity-60 transition-colors cursor-pointer"
                >
                  {resetSending ? t(language, 'sendingReset') : t(language, 'sendResetButton')}
                </button>

                <button
                  type="button"
                  onClick={() => switchMode('login')}
                  className="w-full min-h-[48px] inline-flex items-center justify-center gap-2 px-4 py-2.5 rounded-lg border border-neutral-300 text-xs sm:text-sm font-semibold text-[#090909] hover:bg-neutral-50 cursor-pointer"
                >
                  <ArrowLeft className="w-4 h-4" />
                  <span>{t(language, 'backToSignIn')}</span>
                </button>
              </form>
            )}

            {/* Request Access CTA (replaces disabled self-signup) */}
            {onNavigateRequestAccess && mode === 'login' && (
              <div className="pt-4 border-t border-neutral-200 flex flex-col sm:flex-row sm:items-center justify-between gap-2.5 text-xs sm:text-sm">
                <span className="text-neutral-600">{t(language, 'restrictedAccessNote')}</span>
                <button
                  type="button"
                  onClick={onNavigateRequestAccess}
                  className="min-h-[44px] inline-flex items-center justify-center px-4 py-2 rounded-lg border border-[#090909] text-[#090909] font-bold hover:bg-neutral-100 whitespace-nowrap shrink-0 cursor-pointer"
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
                    className="w-full min-h-[48px] inline-flex items-center justify-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 text-xs sm:text-sm font-semibold text-[#090909] hover:bg-neutral-50 transition-colors cursor-pointer"
                  >
                    <Cloud className="w-4 h-4 text-emerald-700 shrink-0" />
                    <span>{t(language, 'switchToCloudLoginLink')}</span>
                  </button>
                )}

                {!isLocalMode && !legacyModesDisabled && hasLocalWorkspace && onSwitchToLocalMode && (
                  <button
                    type="button"
                    onClick={onSwitchToLocalMode}
                    className="w-full min-h-[48px] inline-flex items-center justify-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 text-xs sm:text-sm font-semibold text-[#090909] hover:bg-neutral-50 transition-colors cursor-pointer"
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
        </section>
      </main>

      {/* Footer */}
      <footer className="px-4 sm:px-6 lg:px-8 py-5 border-t border-white/10 bg-[#090909] flex flex-col sm:flex-row items-center justify-between gap-2 text-xs text-neutral-400 shrink-0">
        <p>{t(language, 'loginFooterSupport')}</p>
        <a
          href={BEU_TECH_URL}
          target="_blank"
          rel="noopener noreferrer"
          className="font-semibold text-white hover:text-[#FFC400] transition-colors inline-flex items-center gap-1"
        >
          <span>{t(language, 'developedBy')}</span>
          <ArrowUpRight className="w-3.5 h-3.5" aria-hidden="true" />
        </a>
      </footer>
    </div>
  );
}
