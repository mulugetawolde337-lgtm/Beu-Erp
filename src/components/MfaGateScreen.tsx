import { useEffect, useState, type FormEvent } from 'react';
import { Globe, KeyRound, LogOut, ShieldCheck } from 'lucide-react';
import { CompanyProfile, Language, UserProfile } from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';
import {
  enrollSupabaseTotpMfa,
  getSupabaseMfaState,
  verifySupabaseTotpCode,
} from '../services/supabaseAuth';
import { mapSupabaseAuthError } from '../utils/supabaseAuthSecurity';
import { useScrollToFeedback } from '../utils/scrollFeedback';
import { BrandLogo } from './BrandLogo';

interface MfaGateScreenProps {
  language: Language;
  company: CompanyProfile;
  user: UserProfile;
  onToggleLanguage: () => void;
  onMfaVerified: () => Promise<void>;
  onSignOut: () => Promise<void>;
}

export function MfaGateScreen({
  language,
  company,
  user,
  onToggleLanguage,
  onMfaVerified,
  onSignOut,
}: MfaGateScreenProps) {
  const [loading, setLoading] = useState(true);
  const [factorId, setFactorId] = useState<string>('');
  const [qrCode, setQrCode] = useState<string | null>(null);
  const [secret, setSecret] = useState<string | null>(null);
  const [isEnrollment, setIsEnrollment] = useState(false);
  const [code, setCode] = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const errorRef = useScrollToFeedback<HTMLDivElement>(error);

  useEffect(() => {
    let active = true;
    const init = async () => {
      setLoading(true);
      setError(null);
      try {
        const state = await getSupabaseMfaState();
        if (!active) return;

        if (state.currentLevel === 'aal2') {
          await onMfaVerified();
          return;
        }

        if (state.verifiedTotpFactors.length > 0) {
          setIsEnrollment(false);
          setFactorId(state.verifiedTotpFactors[0].id);
        } else {
          const enrolled = await enrollSupabaseTotpMfa('BEU ERP Authenticator');
          if (!active) return;
          setIsEnrollment(true);
          setFactorId(enrolled.factorId);
          setQrCode(enrolled.qrCode);
          setSecret(enrolled.secret);
        }
      } catch (err) {
        if (active) {
          setError(t(language, mapSupabaseAuthError(err)));
        }
      } finally {
        if (active) setLoading(false);
      }
    };
    init();
    return () => {
      active = false;
    };
  }, [language, onMfaVerified]);

  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!factorId) return;
    setError(null);
    const cleaned = code.replace(/\s+/g, '').trim();
    if (!/^[0-9]{6}$/.test(cleaned)) {
      setError(t(language, 'errMfaInvalidCode'));
      return;
    }

    setSubmitting(true);
    try {
      await verifySupabaseTotpCode(factorId, cleaned, isEnrollment);
      await onMfaVerified();
    } catch (err) {
      setError(t(language, mapSupabaseAuthError(err)));
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <div className="min-h-screen bg-[#0B0C0E] text-white flex flex-col">
      <header className="h-16 px-5 sm:px-8 border-b border-white/10 flex items-center justify-between gap-4">
        <div className="flex items-center gap-3">
          <BrandLogo size="header" surface="dark" />
          {company.isConfigured && (
            <span className="hidden sm:inline text-xs font-semibold text-neutral-300">
              {company.companyName}
            </span>
          )}
        </div>
        <div className="flex items-center gap-2.5">
          <button
            type="button"
            onClick={onToggleLanguage}
            className="inline-flex items-center gap-2 px-3 py-1.5 rounded-lg border border-white/20 text-xs font-semibold hover:bg-white/10 cursor-pointer"
          >
            <Globe className="w-4 h-4 text-[#FACC15]" />
            <span>{t(language, 'switchLanguage')}</span>
          </button>
          <button
            type="button"
            onClick={() => void onSignOut()}
            className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg border border-white/20 text-xs font-semibold text-neutral-200 hover:bg-white/10 cursor-pointer"
          >
            <LogOut className="w-3.5 h-3.5" />
            <span>{t(language, 'signOut')}</span>
          </button>
        </div>
      </header>

      <main className="flex-1 flex items-center justify-center p-4">
        <div className="w-full max-w-md bg-white text-[#0B0C0E] rounded-2xl border border-neutral-200 p-7 shadow-2xl space-y-5">
          <div className="flex items-start gap-3">
            <div className="w-10 h-10 rounded-xl bg-[#0B0C0E] text-[#FACC15] flex items-center justify-center shrink-0">
              <ShieldCheck className="w-5 h-5" />
            </div>
            <div>
              <h1 className="font-display text-lg font-bold">
                {isEnrollment ? t(language, 'mfaTitleEnroll') : t(language, 'mfaTitleVerify')}
              </h1>
              <p className="text-xs text-neutral-600 mt-1">
                {user.displayName} · {translateEnumLabel(language, user.role)}
              </p>
            </div>
          </div>

          <p className="text-xs text-neutral-600 leading-relaxed">
            {isEnrollment ? t(language, 'mfaDescEnroll') : t(language, 'mfaDescVerify')}
          </p>

          {error && (
            <div ref={errorRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800">
              {error}
            </div>
          )}

          {loading ? (
            <div className="py-8 text-center text-xs text-neutral-500">{t(language, 'loadingSystem')}</div>
          ) : (
            <form onSubmit={handleSubmit} className="space-y-4">
              {isEnrollment && qrCode && (
                <div className="p-4 rounded-xl bg-[#F6F7F9] border border-neutral-200 flex flex-col items-center gap-3">
                  <img
                    src={qrCode}
                    alt="TOTP QR Code"
                    className="w-40 h-40 rounded-lg bg-white p-2 border border-neutral-200"
                  />
                  {secret && (
                    <div className="w-full text-center">
                      <span className="block text-[11px] font-semibold text-neutral-500 mb-1">
                        {t(language, 'mfaManualSecretLabel')}
                      </span>
                      <code className="inline-block px-2.5 py-1 rounded bg-white border border-neutral-300 text-xs font-mono select-all break-all">
                        {secret}
                      </code>
                    </div>
                  )}
                </div>
              )}

              <div>
                <label htmlFor="mfa-totp-code" className="block text-xs font-semibold text-[#0B0C0E] mb-1.5">
                  {t(language, 'mfaCodeLabel')}
                </label>
                <div className="relative">
                  <KeyRound className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                  <input
                    id="mfa-totp-code"
                    type="text"
                    inputMode="numeric"
                    autoComplete="one-time-code"
                    maxLength={6}
                    value={code}
                    onChange={(e) => setCode(e.target.value.replace(/[^0-9]/g, ''))}
                    placeholder="000000"
                    className="w-full pl-9 pr-3 py-2.5 text-center font-mono text-base tracking-[0.25em] border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>
              </div>

              <button
                type="submit"
                disabled={submitting || !factorId}
                className="w-full py-2.5 px-4 rounded-lg bg-[#FACC15] text-[#0B0C0E] font-bold text-sm hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
              >
                {submitting ? t(language, 'mfaVerifying') : t(language, 'mfaVerifyButton')}
              </button>
            </form>
          )}
        </div>
      </main>
    </div>
  );
}
