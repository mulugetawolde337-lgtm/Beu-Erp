import { useState } from 'react';
import { CheckCircle2, Clock, Globe, LogOut, MailCheck, RefreshCw, ShieldAlert } from 'lucide-react';
import { CompanyProfile, Language } from '../types/erp';
import { t } from '../i18n/translations';
import { useScrollToFeedback } from '../utils/scrollFeedback';
import { BrandLogo } from './BrandLogo';

interface AccountStatusScreenProps {
  language: Language;
  company: CompanyProfile;
  onToggleLanguage: () => void;
  variant: 'verify_bootstrap' | 'pending_approval' | 'deactivated';
  email: string;
  onRefreshStatus: () => Promise<void>;
  onResendVerification?: () => Promise<void>;
  onSignOut: () => Promise<void>;
}

export function AccountStatusScreen({
  language,
  company,
  onToggleLanguage,
  variant,
  email,
  onRefreshStatus,
  onResendVerification,
  onSignOut,
}: AccountStatusScreenProps) {
  const [refreshing, setRefreshing] = useState(false);
  const [resending, setResending] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const feedbackRef = useScrollToFeedback<HTMLDivElement>(notice, errorMsg);

  const handleRefresh = async () => {
    setRefreshing(true);
    setErrorMsg(null);
    setNotice(null);
    try {
      await onRefreshStatus();
    } catch (err) {
      setErrorMsg(err instanceof Error ? err.message : t(language, 'errAuthGeneric'));
    } finally {
      setRefreshing(false);
    }
  };

  const handleResend = async () => {
    if (!onResendVerification) return;
    setResending(true);
    setErrorMsg(null);
    setNotice(null);
    try {
      await onResendVerification();
      setNotice(t(language, 'verificationEmailSent'));
    } catch (err) {
      setErrorMsg(err instanceof Error ? err.message : t(language, 'errAuthGeneric'));
    } finally {
      setResending(false);
    }
  };

  const title =
    variant === 'verify_bootstrap'
      ? t(language, 'verifyEmailTitle')
      : variant === 'pending_approval'
        ? t(language, 'pendingApprovalTitle')
        : t(language, 'deactivatedAccountTitle');

  const desc =
    variant === 'verify_bootstrap'
      ? t(language, 'verifyEmailDesc')
      : variant === 'pending_approval'
        ? t(language, 'pendingApprovalDesc')
        : t(language, 'deactivatedAccountDesc');

  const Icon =
    variant === 'verify_bootstrap'
      ? MailCheck
      : variant === 'pending_approval'
        ? Clock
        : ShieldAlert;

  return (
    <div className="relative min-h-screen bg-[#0B0C0E] text-white flex flex-col overflow-hidden">
      <img
        src="/src/assets/images/dashboard_industrial_bay_bg_1797327225112.jpg"
        alt=""
        aria-hidden="true"
        referrerPolicy="no-referrer"
        className="absolute inset-0 w-full h-full object-cover pointer-events-none select-none"
      />
      <div
        aria-hidden="true"
        className="absolute inset-0 bg-gradient-to-b from-[#0B0C0E]/85 via-[#0B0C0E]/80 to-[#0B0C0E]/92 backdrop-blur-[2px] pointer-events-none"
      />

      <header className="relative z-10 h-16 px-6 lg:px-10 border-b border-white/10 flex items-center justify-between gap-6 bg-[#0B0C0E]/60 backdrop-blur-sm">
        <div className="flex items-center gap-3 shrink-0 min-w-0">
          <BrandLogo size="header" surface="dark" />
          {company.isConfigured && (
            <span className="font-display font-bold text-base tracking-tight text-white truncate">
              {company.companyName}
            </span>
          )}
        </div>

        <button
          type="button"
          onClick={onToggleLanguage}
          aria-label={t(language, 'languageLabel')}
          className="inline-flex items-center gap-2 px-3.5 py-2 text-xs font-semibold rounded-lg border border-white/20 bg-white/5 text-white hover:bg-white/15 transition-colors cursor-pointer"
        >
          <Globe className="w-4 h-4 text-[#FACC15]" />
          <span>{t(language, 'switchLanguage')}</span>
        </button>
      </header>

      <main className="relative z-10 flex-1 flex items-center justify-center p-6">
        <div className="bg-white text-[#0B0C0E] border border-neutral-200 rounded-2xl max-w-md w-full p-7 shadow-2xl space-y-5">
          <div className="w-12 h-12 rounded-xl bg-[#0B0C0E] flex items-center justify-center">
            <Icon className="w-6 h-6 text-[#FACC15]" />
          </div>

          <div>
            <h1 className="font-display text-xl font-bold text-[#0B0C0E]">{title}</h1>
            <p className="text-sm text-neutral-600 mt-2 leading-relaxed">{desc}</p>
            <div className="mt-3 px-3 py-2 rounded-lg bg-[#F9FAFB] border border-neutral-200 text-xs font-medium text-[#0B0C0E]">
              {email}
            </div>
          </div>

          {notice && (
            <div
              ref={feedbackRef}
              role="status"
              className="p-3 rounded-lg border border-emerald-200 bg-emerald-50 text-xs text-emerald-900 flex items-start gap-2"
            >
              <CheckCircle2 className="w-4 h-4 text-emerald-700 shrink-0 mt-0.5" />
              <span>{notice}</span>
            </div>
          )}

          {errorMsg && (
            <div ref={feedbackRef} role="alert" className="p-3 rounded-lg border border-red-200 bg-red-50 text-xs text-red-800">
              {errorMsg}
            </div>
          )}

          <div className="space-y-2.5 pt-1">
            {variant !== 'deactivated' && (
              <button
                type="button"
                onClick={handleRefresh}
                disabled={refreshing}
                className="w-full inline-flex items-center justify-center gap-2 px-4 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 transition-colors cursor-pointer"
              >
                <RefreshCw className={`w-4 h-4 ${refreshing ? 'animate-spin' : ''}`} />
                <span>
                  {refreshing ? t(language, 'checkingStatus') : t(language, 'checkStatusButton')}
                </span>
              </button>
            )}

            {variant === 'verify_bootstrap' && onResendVerification && (
              <button
                type="button"
                onClick={handleResend}
                disabled={resending}
                className="w-full inline-flex items-center justify-center gap-2 px-4 py-2.5 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 disabled:opacity-60 transition-colors cursor-pointer"
              >
                <span>{t(language, 'resendVerificationButton')}</span>
              </button>
            )}

            <button
              type="button"
              onClick={onSignOut}
              className="w-full inline-flex items-center justify-center gap-2 px-4 py-2.5 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 transition-colors cursor-pointer"
            >
              <LogOut className="w-4 h-4" />
              <span>{t(language, 'signOut')}</span>
            </button>
          </div>
        </div>
      </main>
    </div>
  );
}
