import { useState, type FormEvent } from 'react';
import {
  ArrowLeft,
  CheckCircle2,
  Cloud,
  Eye,
  EyeOff,
  Globe,
  HardDrive,
  Lock,
  Mail,
  User,
} from 'lucide-react';
import { Language } from '../types/erp';
import { t, TranslationKey } from '../i18n/translations';
import {
  mapFirebaseAuthErrorCode,
  validateEmailFormat,
  validatePasswordStrength,
} from '../utils/authSecurity';
import { parseSignInIdentifier } from '../utils/supabaseAuthSecurity';
import { BrandLogo } from './BrandLogo';

interface SignInScreenProps {
  language: Language;
  onToggleLanguage: () => void;
  onSignIn: (email: string, password: string, rememberMe: boolean) => Promise<void>;
  onSignUp?: (displayName: string, email: string, password: string) => Promise<void>;
  onSendPasswordReset: (email: string) => Promise<void>;
  signingIn: boolean;
  authError: string | null;
  onClearError: () => void;
  isLocalMode?: boolean;
  hasLocalWorkspace?: boolean;
  orgConfigured?: boolean;
  supabaseConfigured?: boolean;
  loginCooldownSec?: number;
  onSwitchToCloudSignIn?: () => void;
  onSwitchToLocalMode?: () => void;
  onGoToSetup?: () => void;
}

export function SignInScreen({
  language,
  onToggleLanguage,
  onSignIn,
  onSignUp,
  onSendPasswordReset,
  signingIn,
  authError,
  onClearError,
  isLocalMode = false,
  hasLocalWorkspace = false,
  orgConfigured = true,
  supabaseConfigured = true,
  loginCooldownSec = 0,
  onSwitchToCloudSignIn,
  onSwitchToLocalMode,
  onGoToSetup,
}: SignInScreenProps) {
  const [mode, setMode] = useState<'login' | 'signup' | 'forgot'>('login');
  const [displayName, setDisplayName] = useState('');
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');
  const [showPassword, setShowPassword] = useState(false);
  const [showConfirmPassword, setShowConfirmPassword] = useState(false);
  const [rememberMe, setRememberMe] = useState(true);
  const [localErrorKey, setLocalErrorKey] = useState<TranslationKey | null>(null);
  const [resetSending, setResetSending] = useState(false);
  const [resetSent, setResetSent] = useState(false);

  const displayError = localErrorKey ? t(language, localErrorKey) : authError;

  const switchMode = (nextMode: 'login' | 'signup' | 'forgot') => {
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
    if (!parsed.valid) {
      setLocalErrorKey('errInvalidIdentifier');
      return;
    }
    if (!password) {
      setLocalErrorKey('errPasswordRequired');
      return;
    }

    await onSignIn(parsed.normalized, password, rememberMe);
  };

  const handleSignUpSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setLocalErrorKey(null);
    onClearError();

    if (displayName.trim().length < 2) {
      setLocalErrorKey('errSignUpNameRequired');
      return;
    }
    if (!validateEmailFormat(email)) {
      setLocalErrorKey('errInvalidEmail');
      return;
    }
    if (!validatePasswordStrength(password).valid) {
      setLocalErrorKey('errWeakPassword');
      return;
    }
    if (password !== confirmPassword) {
      setLocalErrorKey('errPasswordMismatch');
      return;
    }
    if (!onSignUp) return;

    await onSignUp(displayName.trim(), email.trim(), password);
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
    mode === 'login'
      ? t(language, 'signInTitle')
      : mode === 'signup'
        ? t(language, 'signUpTitle')
        : t(language, 'resetPasswordTitle');

  const cardDesc =
    mode === 'login'
      ? t(language, 'signInDesc')
      : mode === 'signup'
        ? t(language, 'signUpDesc')
        : t(language, 'resetPasswordDesc');

  return (
    <div className="relative min-h-screen bg-[#0B0C0E] text-white flex flex-col overflow-hidden">
      <img
        src="/src/assets/images/auth_power_warehouse_bg_1797327224999.jpg"
        alt=""
        aria-hidden="true"
        referrerPolicy="no-referrer"
        className="absolute inset-0 w-full h-full object-cover pointer-events-none select-none"
      />
      <div
        aria-hidden="true"
        className="absolute inset-0 bg-gradient-to-b from-[#0B0C0E]/82 via-[#0B0C0E]/74 to-[#0B0C0E]/92 backdrop-blur-[2px] pointer-events-none"
      />

      {/* Minimal Header: BEU ERP Brand + Language Switcher */}
      <header className="relative z-10 h-16 px-5 sm:px-8 border-b border-white/10 bg-[#0B0C0E]/55 backdrop-blur-sm flex items-center justify-between gap-4 shrink-0">
        <div className="flex items-center gap-3 min-w-0">
          <BrandLogo size="header" surface="dark" />
        </div>

        <div className="flex items-center gap-2.5 shrink-0">
          <span
            className={`hidden sm:inline-flex items-center gap-1.5 px-2.5 py-1.5 rounded-lg border text-[11px] font-semibold ${
              isLocalMode
                ? 'border-amber-400/40 bg-amber-400/10 text-[#FACC15]'
                : 'border-emerald-400/40 bg-emerald-500/10 text-emerald-300'
            }`}
          >
            {isLocalMode ? <HardDrive className="w-3.5 h-3.5" /> : <Cloud className="w-3.5 h-3.5" />}
            <span>
              {isLocalMode ? t(language, 'localWorkspaceBadge') : t(language, 'syncStatusCloud')}
            </span>
          </span>

          <button
            type="button"
            onClick={onToggleLanguage}
            aria-label={t(language, 'languageLabel')}
            className="inline-flex items-center gap-2 px-3.5 py-2 text-xs font-semibold rounded-lg border border-white/20 bg-white/5 text-white hover:bg-white/15 transition-colors whitespace-nowrap shrink-0 cursor-pointer"
          >
            <Globe className="w-4 h-4 text-[#FACC15]" />
            <span>{t(language, 'switchLanguage')}</span>
          </button>
        </div>
      </header>

      {/* Main Centered Login / Sign-Up Card */}
      <main className="relative z-10 flex-1 flex items-center justify-center px-4 sm:px-6 py-10">
        <div className="w-full max-w-[430px] bg-white text-[#0B0C0E] rounded-2xl border border-neutral-200 p-7 sm:p-9 shadow-2xl">
          {mode !== 'forgot' && onSignUp && (
            <div className="grid grid-cols-2 gap-1.5 p-1 rounded-xl bg-neutral-100 border border-neutral-200 mb-6">
              <button
                type="button"
                onClick={() => switchMode('login')}
                className={`py-2 px-3 rounded-lg text-xs font-bold transition-colors cursor-pointer ${
                  mode === 'login'
                    ? 'bg-[#0B0C0E] text-[#FACC15] shadow-sm'
                    : 'text-neutral-600 hover:text-[#0B0C0E]'
                }`}
              >
                {t(language, 'tabSignIn')}
              </button>
              <button
                type="button"
                onClick={() => switchMode('signup')}
                className={`py-2 px-3 rounded-lg text-xs font-bold transition-colors cursor-pointer ${
                  mode === 'signup'
                    ? 'bg-[#0B0C0E] text-[#FACC15] shadow-sm'
                    : 'text-neutral-600 hover:text-[#0B0C0E]'
                }`}
              >
                {t(language, 'tabSignUp')}
              </button>
            </div>
          )}

          <div className="mb-6">
            <h1 className="font-display text-2xl font-bold tracking-tight text-[#0B0C0E]">
              {cardTitle}
            </h1>
            <p className="text-sm text-neutral-600 mt-1.5 leading-relaxed">{cardDesc}</p>
          </div>

          {!supabaseConfigured && !isLocalMode && (
            <div className="mb-4 p-3 rounded-lg border border-amber-200 bg-amber-50 text-[11px] text-amber-900">
              {t(language, 'supabaseConfigNotice')}
            </div>
          )}

          {displayError && (
            <div
              role="alert"
              className="mb-5 p-3.5 rounded-lg border border-red-200 bg-red-50 text-xs text-red-800"
            >
              <p className="font-semibold mb-0.5">{t(language, 'authErrorTitle')}</p>
              <p>
                {displayError}
                {loginCooldownSec > 0 ? ` (${loginCooldownSec}s)` : ''}
              </p>
            </div>
          )}

          {mode === 'forgot' && resetSent && (
            <div
              role="status"
              className="mb-5 p-3.5 rounded-lg border border-emerald-200 bg-emerald-50 text-xs text-emerald-900 flex items-start gap-2.5"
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
                  className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                >
                  {t(language, 'identifierLabel')}
                </label>
                <div className="relative">
                  <Mail className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="login-email"
                    type="text"
                    autoComplete="username"
                    required
                    value={email}
                    onChange={(e) => setEmail(e.target.value)}
                    placeholder={t(language, 'identifierPlaceholder')}
                    className="w-full pl-9 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
              </div>

              <div>
                <label
                  htmlFor="login-password"
                  className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                >
                  {t(language, 'passwordLabel')}
                </label>
                <div className="relative">
                  <Lock className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="login-password"
                    type={showPassword ? 'text' : 'password'}
                    autoComplete="current-password"
                    required
                    value={password}
                    onChange={(e) => setPassword(e.target.value)}
                    placeholder={t(language, 'passwordPlaceholder')}
                    className="w-full pl-9 pr-11 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                  <button
                    type="button"
                    onClick={() => setShowPassword((prev) => !prev)}
                    aria-label={showPassword ? t(language, 'hidePassword') : t(language, 'showPassword')}
                    className="absolute right-2.5 top-1/2 -translate-y-1/2 p-1 text-neutral-500 hover:text-[#0B0C0E] cursor-pointer"
                  >
                    {showPassword ? <EyeOff className="w-4 h-4" /> : <Eye className="w-4 h-4" />}
                  </button>
                </div>
              </div>

              <div className="flex items-center justify-between gap-4 pt-1">
                <label className="inline-flex items-center gap-2 text-xs font-medium text-neutral-700 cursor-pointer">
                  <input
                    type="checkbox"
                    checked={rememberMe}
                    onChange={(e) => setRememberMe(e.target.checked)}
                    className="w-4 h-4 accent-[#0B0C0E] rounded"
                  />
                  <span>{t(language, 'rememberMe')}</span>
                </label>

                <button
                  type="button"
                  onClick={() => switchMode('forgot')}
                  className="text-xs font-semibold text-[#0B0C0E] hover:underline whitespace-nowrap shrink-0 cursor-pointer"
                >
                  {t(language, 'forgotPasswordLink')}
                </button>
              </div>

              <button
                type="submit"
                disabled={signingIn}
                className="w-full mt-2 inline-flex items-center justify-center px-6 py-3 rounded-lg bg-[#FACC15] text-[#0B0C0E] font-bold text-sm hover:bg-[#EAB308] disabled:opacity-60 transition-colors whitespace-nowrap cursor-pointer"
              >
                {signingIn ? t(language, 'signingIn') : t(language, 'signInButton')}
              </button>
            </form>
          )}

          {mode === 'signup' && (
            <form onSubmit={handleSignUpSubmit} noValidate className="space-y-4">
              {!isLocalMode && (
                <div className="p-3 rounded-lg bg-[#F6F7F9] border border-neutral-200 text-[11px] text-neutral-700 leading-relaxed">
                  {t(language, 'cloudSignUpProvisionHint')}
                </div>
              )}

              <div>
                <label
                  htmlFor="signup-name"
                  className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                >
                  {t(language, 'fullNameLabel')}
                </label>
                <div className="relative">
                  <User className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="signup-name"
                    type="text"
                    autoComplete="name"
                    required
                    value={displayName}
                    onChange={(e) => setDisplayName(e.target.value)}
                    placeholder={t(language, 'fullNamePlaceholder')}
                    className="w-full pl-9 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
              </div>

              <div>
                <label
                  htmlFor="signup-email"
                  className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                >
                  {t(language, 'emailLabel')}
                </label>
                <div className="relative">
                  <Mail className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="signup-email"
                    type="email"
                    autoComplete="email"
                    required
                    value={email}
                    onChange={(e) => setEmail(e.target.value)}
                    placeholder={t(language, 'emailPlaceholder')}
                    className="w-full pl-9 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
              </div>

              <div>
                <label
                  htmlFor="signup-password"
                  className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                >
                  {t(language, 'passwordLabel')}
                </label>
                <div className="relative">
                  <Lock className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="signup-password"
                    type={showPassword ? 'text' : 'password'}
                    autoComplete="new-password"
                    required
                    value={password}
                    onChange={(e) => setPassword(e.target.value)}
                    placeholder={t(language, 'setupAdminPasswordPlaceholder')}
                    className="w-full pl-9 pr-11 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                  <button
                    type="button"
                    onClick={() => setShowPassword((prev) => !prev)}
                    aria-label={showPassword ? t(language, 'hidePassword') : t(language, 'showPassword')}
                    className="absolute right-2.5 top-1/2 -translate-y-1/2 p-1 text-neutral-500 hover:text-[#0B0C0E] cursor-pointer"
                  >
                    {showPassword ? <EyeOff className="w-4 h-4" /> : <Eye className="w-4 h-4" />}
                  </button>
                </div>
              </div>

              <div>
                <label
                  htmlFor="signup-confirm-password"
                  className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                >
                  {t(language, 'confirmSignUpPasswordLabel')}
                </label>
                <div className="relative">
                  <Lock className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="signup-confirm-password"
                    type={showConfirmPassword ? 'text' : 'password'}
                    autoComplete="new-password"
                    required
                    value={confirmPassword}
                    onChange={(e) => setConfirmPassword(e.target.value)}
                    placeholder={t(language, 'setupAdminConfirmPlaceholder')}
                    className="w-full pl-9 pr-11 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                  <button
                    type="button"
                    onClick={() => setShowConfirmPassword((prev) => !prev)}
                    aria-label={
                      showConfirmPassword ? t(language, 'hidePassword') : t(language, 'showPassword')
                    }
                    className="absolute right-2.5 top-1/2 -translate-y-1/2 p-1 text-neutral-500 hover:text-[#0B0C0E] cursor-pointer"
                  >
                    {showConfirmPassword ? <EyeOff className="w-4 h-4" /> : <Eye className="w-4 h-4" />}
                  </button>
                </div>
              </div>

              <p className="text-[11px] text-neutral-500">{t(language, 'empPasswordPolicyHint')}</p>

              <button
                type="submit"
                disabled={signingIn}
                className="w-full mt-1 inline-flex items-center justify-center px-6 py-3 rounded-lg bg-[#FACC15] text-[#0B0C0E] font-bold text-sm hover:bg-[#EAB308] disabled:opacity-60 transition-colors whitespace-nowrap cursor-pointer"
              >
                {signingIn ? t(language, 'signingUp') : t(language, 'signUpButton')}
              </button>
            </form>
          )}

          {mode === 'forgot' && (
            <form onSubmit={handleResetSubmit} noValidate className="space-y-4">
              <div>
                <label
                  htmlFor="reset-email"
                  className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                >
                  {t(language, 'emailLabel')}
                </label>
                <div className="relative">
                  <Mail className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="reset-email"
                    type="email"
                    autoComplete="email"
                    required
                    value={email}
                    onChange={(e) => setEmail(e.target.value)}
                    placeholder={t(language, 'emailPlaceholder')}
                    className="w-full pl-9 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
              </div>

              <button
                type="submit"
                disabled={resetSending}
                className="w-full inline-flex items-center justify-center px-6 py-3 rounded-lg bg-[#FACC15] text-[#0B0C0E] font-bold text-sm hover:bg-[#EAB308] disabled:opacity-60 transition-colors whitespace-nowrap cursor-pointer"
              >
                {resetSending ? t(language, 'sendingReset') : t(language, 'sendResetButton')}
              </button>

              <button
                type="button"
                onClick={() => switchMode('login')}
                className="w-full inline-flex items-center justify-center gap-2 px-4 py-2.5 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 whitespace-nowrap cursor-pointer"
              >
                <ArrowLeft className="w-3.5 h-3.5" />
                <span>{t(language, 'backToSignIn')}</span>
              </button>
            </form>
          )}

          {/* Mode & Setup Switchers */}
          {(isLocalMode || (!isLocalMode && (hasLocalWorkspace || !orgConfigured))) && (
            <div className="mt-6 pt-5 border-t border-neutral-200 space-y-2.5 text-center">
              {isLocalMode && onSwitchToCloudSignIn && (
                <button
                  type="button"
                  onClick={onSwitchToCloudSignIn}
                  className="w-full inline-flex items-center justify-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 transition-colors cursor-pointer"
                >
                  <Cloud className="w-3.5 h-3.5 text-emerald-700 shrink-0" />
                  <span>{t(language, 'switchToCloudLoginLink')}</span>
                </button>
              )}

              {!isLocalMode && hasLocalWorkspace && onSwitchToLocalMode && (
                <button
                  type="button"
                  onClick={onSwitchToLocalMode}
                  className="w-full inline-flex items-center justify-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 transition-colors cursor-pointer"
                >
                  <HardDrive className="w-3.5 h-3.5 text-amber-700 shrink-0" />
                  <span>{t(language, 'switchToLocalLoginLink')}</span>
                </button>
              )}

              {!isLocalMode && !orgConfigured && onGoToSetup && (
                <button
                  type="button"
                  onClick={onGoToSetup}
                  className="text-xs font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                >
                  {t(language, 'backToSetupLink')}
                </button>
              )}
            </div>
          )}
        </div>
      </main>

      {/* Minimal Footer */}
      <footer className="relative z-10 px-5 sm:px-8 py-5 border-t border-white/10 bg-[#0B0C0E]/55 flex flex-col sm:flex-row items-center justify-between gap-2 text-xs text-neutral-300 shrink-0">
        <p>{t(language, 'loginFooterSupport')}</p>
        <p className="font-medium text-neutral-200">{t(language, 'developedBy')}</p>
      </footer>
    </div>
  );
}
