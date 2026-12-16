import { useEffect, useRef, useState, type FormEvent } from 'react';
import { ArrowLeft, CheckCircle2, Mail, MessageSquare, Phone, ShieldCheck, User } from 'lucide-react';
import { Language } from '../types/erp';
import { t } from '../i18n/translations';
import { validateEmailFormat } from '../utils/serverPolicy';
import { normalizePhoneToE164 } from '../utils/supabaseAuthSecurity';
import { submitAccessRequestPublic } from '../services/supabaseAuth';
import { BrandLogo } from './BrandLogo';

interface RequestAccessPageProps {
  language: Language;
  onSelectLanguage: (lang: Language) => void;
  onNavigateHome: () => void;
  onNavigateSignIn: () => void;
}

declare global {
  interface Window {
    turnstile?: {
      render: (
        container: HTMLElement,
        options: {
          sitekey: string;
          theme?: 'light' | 'dark' | 'auto';
          callback: (token: string) => void;
          'expired-callback'?: () => void;
          'error-callback'?: () => void;
        },
      ) => string;
      reset: (widgetId?: string) => void;
      remove: (widgetId?: string) => void;
    };
  }
}

function getTurnstileSiteKey(): string {
  const env = (import.meta as unknown as { env?: Record<string, string | undefined> }).env;
  return (env?.VITE_TURNSTILE_SITE_KEY ?? '').trim();
}

export function RequestAccessPage({
  language,
  onSelectLanguage,
  onNavigateHome,
  onNavigateSignIn,
}: RequestAccessPageProps) {
  const [fullName, setFullName] = useState('');
  const [phone, setPhone] = useState('');
  const [email, setEmail] = useState('');
  const [requestedDepartment, setRequestedDepartment] = useState('Salesperson');
  const [message, setMessage] = useState('');
  const [honeypot, setHoneypot] = useState('');

  const siteKey = getTurnstileSiteKey();
  const [turnstileToken, setTurnstileToken] = useState('');
  const turnstileContainerRef = useRef<HTMLDivElement | null>(null);
  const turnstileWidgetIdRef = useRef<string | undefined>(undefined);

  const [submitting, setSubmitting] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [submittedMessage, setSubmittedMessage] = useState<string | null>(null);

  useEffect(() => {
    if (!siteKey || submittedMessage) return;
    let active = true;

    const mountWidget = () => {
      if (!active || !turnstileContainerRef.current || !window.turnstile) return;
      if (turnstileWidgetIdRef.current) {
        try {
          window.turnstile.remove(turnstileWidgetIdRef.current);
        } catch {
          // ignore cleanup failure
        }
      }
      turnstileWidgetIdRef.current = window.turnstile.render(turnstileContainerRef.current, {
        sitekey: siteKey,
        theme: 'light',
        callback: (token: string) => {
          if (active) setTurnstileToken(token);
        },
        'expired-callback': () => {
          if (active) setTurnstileToken('');
        },
        'error-callback': () => {
          if (active) setTurnstileToken('');
        },
      });
    };

    if (window.turnstile) {
      mountWidget();
    } else {
      const existingScript = document.querySelector<HTMLScriptElement>(
        'script[src^="https://challenges.cloudflare.com/turnstile/v0/api.js"]',
      );
      if (existingScript) {
        existingScript.addEventListener('load', mountWidget);
      } else {
        const script = document.createElement('script');
        script.src = 'https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit';
        script.async = true;
        script.defer = true;
        script.onload = mountWidget;
        document.head.appendChild(script);
      }
    }

    return () => {
      active = false;
      if (turnstileWidgetIdRef.current && window.turnstile) {
        try {
          window.turnstile.remove(turnstileWidgetIdRef.current);
        } catch {
          // ignore
        }
        turnstileWidgetIdRef.current = undefined;
      }
    };
  }, [siteKey, submittedMessage]);

  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);

    const cleanName = fullName.trim();
    const cleanPhone = phone.trim();
    const cleanEmail = email.trim().toLowerCase();

    const phoneOk = cleanPhone ? normalizePhoneToE164(cleanPhone) !== null : false;
    const emailOk = cleanEmail ? validateEmailFormat(cleanEmail) : false;

    if (cleanName.length < 2 || (!phoneOk && !emailOk)) {
      setErrorMsg(t(language, 'reqValidationContact'));
      return;
    }
    if (cleanEmail && !emailOk) {
      setErrorMsg(t(language, 'errInvalidEmail'));
      return;
    }
    if (!siteKey) {
      setErrorMsg(t(language, 'reqTurnstileNotConfigured'));
      return;
    }
    if (!turnstileToken) {
      setErrorMsg(t(language, 'reqTurnstileMissing'));
      return;
    }

    setSubmitting(true);
    try {
      const res = await submitAccessRequestPublic({
        fullName: cleanName,
        phone: cleanPhone,
        email: cleanEmail,
        requestedDepartment,
        message: message.trim(),
        website: honeypot,
        turnstileToken,
      });
      setSubmittedMessage(res.message || t(language, 'reqSuccessMessage'));
      setFullName('');
      setPhone('');
      setEmail('');
      setMessage('');
      setHoneypot('');
      setTurnstileToken('');
    } catch (err) {
      const raw = err instanceof Error ? err.message : String(err ?? '');
      if (raw.includes('RATE_LIMIT')) {
        setErrorMsg(t(language, 'reqRateLimitedError'));
      } else if (raw.includes('CAPTCHA')) {
        setErrorMsg(t(language, 'reqTurnstileMissing'));
      } else if (raw.includes('SUPABASE_NOT_CONFIGURED')) {
        setErrorMsg(t(language, 'errSupabaseNotConfigured'));
      } else {
        setErrorMsg(t(language, 'connectionWarning'));
      }
      setTurnstileToken('');
      if (turnstileWidgetIdRef.current && window.turnstile) {
        try {
          window.turnstile.reset(turnstileWidgetIdRef.current);
        } catch {
          // ignore
        }
      }
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <div className="min-h-screen bg-[#0A0A0A] text-white flex flex-col">
      {/* Header */}
      <header className="border-b border-white/15 bg-[#0A0A0A]">
        <div className="max-w-6xl mx-auto px-4 sm:px-6 min-h-[68px] py-2 flex items-center justify-between gap-2">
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

          <div className="flex items-center gap-2 shrink-0">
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

            <button
              type="button"
              onClick={onNavigateSignIn}
              className="inline-flex items-center justify-center min-h-[48px] px-4 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-xs sm:text-sm font-bold hover:bg-[#e6b400] transition-colors whitespace-nowrap cursor-pointer"
            >
              {t(language, 'heroSignInCta')}
            </button>
          </div>
        </div>
      </header>

      <main className="flex-1 flex items-center justify-center px-4 sm:px-6 py-8 sm:py-12">
        <div className="w-full max-w-lg bg-white text-[#0A0A0A] rounded-2xl border-2 border-neutral-200 p-6 sm:p-8 shadow-2xl space-y-6">
          <button
            type="button"
            onClick={onNavigateHome}
            className="inline-flex items-center gap-2 min-h-[44px] text-xs sm:text-sm font-bold text-[#0A0A0A] hover:underline cursor-pointer"
          >
            <ArrowLeft className="w-4 h-4 shrink-0" />
            <span>{t(language, 'navBackHome')}</span>
          </button>

          {submittedMessage ? (
            <div className="py-4 space-y-5" role="status">
              <div className="w-12 h-12 rounded-xl bg-[#0A0A0A] flex items-center justify-center">
                <CheckCircle2 className="w-6 h-6 text-[#FFC800]" />
              </div>
              <div className="space-y-2">
                <h1 className="font-display text-2xl font-extrabold text-[#0A0A0A]">
                  {t(language, 'reqSuccessTitle')}
                </h1>
                <p className="text-sm sm:text-base text-neutral-700 leading-relaxed">
                  {t(language, 'reqSuccessMessage')}
                </p>
              </div>
              <div className="flex flex-col sm:flex-row gap-3 pt-2">
                <button
                  type="button"
                  onClick={onNavigateSignIn}
                  className="inline-flex items-center justify-center min-h-[48px] px-5 py-3 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-sm font-bold hover:bg-[#e6b400] cursor-pointer"
                >
                  {t(language, 'heroSignInCta')}
                </button>
                <button
                  type="button"
                  onClick={() => setSubmittedMessage(null)}
                  className="inline-flex items-center justify-center min-h-[48px] px-5 py-3 rounded-lg border border-neutral-300 text-sm font-semibold text-[#0A0A0A] hover:bg-neutral-50 cursor-pointer"
                >
                  {t(language, 'reqSubmitAnother')}
                </button>
              </div>
            </div>
          ) : (
            <>
              <div className="space-y-2">
                <h1 className="font-display text-2xl font-extrabold text-[#0A0A0A] break-words">
                  {t(language, 'requestAccessTitle')}
                </h1>
                <p className="text-sm text-neutral-700 leading-relaxed break-words">
                  {t(language, 'requestAccessSubtitle')}
                </p>
              </div>

              {errorMsg && (
                <div
                  role="alert"
                  className="p-3.5 rounded-lg border border-red-300 bg-red-50 text-xs sm:text-sm text-red-900 font-medium"
                >
                  {errorMsg}
                </div>
              )}

              <form onSubmit={handleSubmit} noValidate className="space-y-4">
                {/* Honeypot anti-bot field (hidden from real users) */}
                <div className="sr-only" aria-hidden="true">
                  <label htmlFor="req-company-website">Website</label>
                  <input
                    id="req-company-website"
                    name="website"
                    type="text"
                    tabIndex={-1}
                    autoComplete="off"
                    value={honeypot}
                    onChange={(e) => setHoneypot(e.target.value)}
                  />
                </div>

                <div>
                  <label
                    htmlFor="req-full-name"
                    className="block text-xs sm:text-sm font-bold text-[#0A0A0A] mb-1.5"
                  >
                    {t(language, 'reqFullNameLabel')}
                  </label>
                  <div className="relative">
                    <User className="w-4 h-4 text-neutral-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                    <input
                      id="req-full-name"
                      type="text"
                      required
                      maxLength={120}
                      value={fullName}
                      onChange={(e) => setFullName(e.target.value)}
                      placeholder={t(language, 'reqFullNamePlaceholder')}
                      className="w-full min-h-[48px] pl-10 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0A0A0A] focus:outline-none focus:ring-2 focus:ring-[#FFC800]"
                    />
                  </div>
                </div>

                <div>
                  <label
                    htmlFor="req-phone"
                    className="block text-xs sm:text-sm font-bold text-[#0A0A0A] mb-1.5"
                  >
                    {t(language, 'reqPhoneLabel')}
                  </label>
                  <div className="relative">
                    <Phone className="w-4 h-4 text-neutral-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                    <input
                      id="req-phone"
                      type="tel"
                      required
                      maxLength={32}
                      value={phone}
                      onChange={(e) => setPhone(e.target.value)}
                      placeholder={t(language, 'reqPhonePlaceholder')}
                      className="w-full min-h-[48px] pl-10 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0A0A0A] focus:outline-none focus:ring-2 focus:ring-[#FFC800]"
                    />
                  </div>
                </div>

                <div>
                  <label
                    htmlFor="req-email"
                    className="block text-xs sm:text-sm font-bold text-[#0A0A0A] mb-1.5"
                  >
                    {t(language, 'reqEmailLabel')}
                  </label>
                  <div className="relative">
                    <Mail className="w-4 h-4 text-neutral-500 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                    <input
                      id="req-email"
                      type="email"
                      maxLength={200}
                      value={email}
                      onChange={(e) => setEmail(e.target.value)}
                      placeholder={t(language, 'reqEmailPlaceholder')}
                      className="w-full min-h-[48px] pl-10 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0A0A0A] focus:outline-none focus:ring-2 focus:ring-[#FFC800]"
                    />
                  </div>
                </div>

                <div>
                  <label
                    htmlFor="req-department"
                    className="block text-xs sm:text-sm font-bold text-[#0A0A0A] mb-1.5"
                  >
                    {t(language, 'reqDepartmentLabel')}
                  </label>
                  <select
                    id="req-department"
                    value={requestedDepartment}
                    onChange={(e) => setRequestedDepartment(e.target.value)}
                    className="w-full min-h-[48px] px-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0A0A0A] focus:outline-none focus:ring-2 focus:ring-[#FFC800]"
                  >
                    <option value="Salesperson">{t(language, 'reqDeptSalesperson')}</option>
                    <option value="Sales Manager">{t(language, 'reqDeptSalesManager')}</option>
                    <option value="Warehouse Employee">{t(language, 'reqDeptWarehouseEmployee')}</option>
                    <option value="Warehouse Manager">{t(language, 'reqDeptWarehouseManager')}</option>
                    <option value="Accountant">{t(language, 'reqDeptAccountant')}</option>
                    <option value="General Manager">{t(language, 'reqDeptGeneralManager')}</option>
                  </select>
                </div>

                <div>
                  <label
                    htmlFor="req-message"
                    className="block text-xs sm:text-sm font-bold text-[#0A0A0A] mb-1.5"
                  >
                    {t(language, 'reqMessageLabel')}
                  </label>
                  <div className="relative">
                    <MessageSquare className="w-4 h-4 text-neutral-500 absolute left-3 top-3.5 pointer-events-none" />
                    <textarea
                      id="req-message"
                      rows={3}
                      maxLength={500}
                      value={message}
                      onChange={(e) => setMessage(e.target.value)}
                      placeholder={t(language, 'reqMessagePlaceholder')}
                      className="w-full pl-10 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0A0A0A] focus:outline-none focus:ring-2 focus:ring-[#FFC800]"
                    />
                  </div>
                </div>

                {/* Cloudflare Turnstile CAPTCHA */}
                <div className="space-y-2 pt-1">
                  <p className="text-xs font-bold text-[#0A0A0A] flex items-center gap-1.5">
                    <ShieldCheck className="w-4 h-4 text-[#0A0A0A]" />
                    <span>{t(language, 'reqTurnstileLabel')}</span>
                  </p>
                  {siteKey ? (
                    <div ref={turnstileContainerRef} className="min-h-[66px]" />
                  ) : (
                    <div className="p-3 rounded-lg border border-neutral-300 bg-neutral-50 text-xs text-neutral-700">
                      {t(language, 'reqTurnstileNotConfigured')}
                    </div>
                  )}
                </div>

                <button
                  type="submit"
                  disabled={submitting}
                  className="w-full min-h-[48px] px-6 py-3 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-sm sm:text-base font-extrabold hover:bg-[#e6b400] disabled:opacity-60 transition-colors cursor-pointer"
                >
                  {submitting ? t(language, 'reqSubmitting') : t(language, 'reqSubmitButton')}
                </button>
              </form>
            </>
          )}
        </div>
      </main>

      <footer className="px-4 sm:px-6 py-5 border-t border-white/10 bg-[#0A0A0A] flex flex-col sm:flex-row items-center justify-between gap-2 text-xs text-neutral-300">
        <p>{t(language, 'restrictedAccessNote')}</p>
        <p className="font-semibold text-white">{t(language, 'developedBy')}</p>
      </footer>
    </div>
  );
}
