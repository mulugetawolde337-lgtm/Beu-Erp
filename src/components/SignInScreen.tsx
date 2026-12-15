import { useState, type FormEvent } from 'react';
import { ArrowLeft, CheckCircle2, Eye, EyeOff, Globe, Lock, Mail } from 'lucide-react';
import { Language } from '../types/erp';
import { t, TranslationKey } from '../i18n/translations';
import { mapFirebaseAuthErrorCode, validateEmailFormat } from '../utils/authSecurity';
import { BrandLogo } from './BrandLogo';

interface SignInScreenProps {
  language: Language;
  onToggleLanguage: () => void;
  onSignIn: (email: string, password: string, rememberMe: boolean) => Promise<void>;
  onSendPasswordReset: (email: string) => Promise<void>;
  signingIn: boolean;
  authError: string | null;
  onClearError: () => void;
}

export function SignInScreen({
  language,
  onToggleLanguage,
  onSignIn,
  onSendPasswordReset,
  signingIn,
  authError,
  onClearError,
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

    if (!validateEmailFormat(email)) {
      setLocalErrorKey('errInvalidEmail');
      return;
    }
    if (!password) {
      setLocalErrorKey('errPasswordRequired');
      return;
    }

    await onSignIn(email.trim(), password, rememberMe);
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

  return (
    <div className="min-h-screen bg-[#0B0C0E] text-white flex flex-col">
      {/* Minimal Header: BEU ERP Brand + Language Switcher */}
      <header className="h-16 px-5 sm:px-8 border-b border-white/10 flex items-center justify-between gap-4 shrink-0">
        <div className="flex items-center gap-3 min-w-0">
          <BrandLogo size="header" surface="dark" />
        </div>

        <button
          type="button"
          onClick={onToggleLanguage}
          aria-label={t(language, 'languageLabel')}
          className="inline-flex items-center gap-2 px-3.5 py-2 text-xs font-semibold rounded-lg border border-white/20 bg-white/5 text-white hover:bg-white/15 transition-colors whitespace-nowrap shrink-0 cursor-pointer"
        >
          <Globe className="w-4 h-4 text-[#FACC15]" />
          <span>{t(language, 'switchLanguage')}</span>
        </button>
      </header>

      {/* Main Centered Login Card */}
      <main className="flex-1 flex items-center justify-center px-4 sm:px-6 py-10">
        <div className="w-full max-w-[420px] bg-white text-[#0B0C0E] rounded-2xl border border-neutral-200 p-7 sm:p-9 shadow-2xl">
          <div className="mb-6">
            <h1 className="font-display text-2xl font-bold tracking-tight text-[#0B0C0E]">
              {mode === 'login' ? t(language, 'signInTitle') : t(language, 'resetPasswordTitle')}
            </h1>
            <p className="text-sm text-neutral-600 mt-1.5 leading-relaxed">
              {mode === 'login' ? t(language, 'signInDesc') : t(language, 'resetPasswordDesc')}
            </p>
          </div>

          {displayError && (
            <div
              role="alert"
              className="mb-5 p-3.5 rounded-lg border border-red-200 bg-red-50 text-xs text-red-800"
            >
              <p className="font-semibold mb-0.5">{t(language, 'authErrorTitle')}</p>
              <p>{displayError}</p>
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

          {mode === 'login' ? (
            <form onSubmit={handleLoginSubmit} noValidate className="space-y-4">
              <div>
                <label
                  htmlFor="login-email"
                  className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                >
                  {t(language, 'emailLabel')}
                </label>
                <div className="relative">
                  <Mail className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="login-email"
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
          ) : (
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
        </div>
      </main>

      {/* Minimal Footer */}
      <footer className="px-5 sm:px-8 py-5 border-t border-white/10 flex flex-col sm:flex-row items-center justify-between gap-2 text-xs text-neutral-400 shrink-0">
        <p>{t(language, 'loginFooterSupport')}</p>
        <p className="font-medium text-neutral-300">{t(language, 'developedBy')}</p>
      </footer>
    </div>
  );
}
