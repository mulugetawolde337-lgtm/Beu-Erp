import { useState, type FormEvent } from 'react';
import {
  ArrowLeft,
  ArrowRight,
  Building2,
  Eye,
  EyeOff,
  Globe,
  Lock,
  Mail,
  User,
} from 'lucide-react';
import { Language } from '../types/erp';
import { t, TranslationKey } from '../i18n/translations';
import {
  isValidOptionalCompanyEmail,
  mapFirebaseAuthErrorCode,
  validateEmailFormat,
  validatePasswordStrength,
} from '../utils/authSecurity';
import { mapSupabaseAuthError } from '../utils/supabaseAuthSecurity';
import { CompleteFirstTimeSetupPayload } from '../services/erpFirestore';
import { BrandLogo } from './BrandLogo';

interface FirstTimeSetupWizardProps {
  language: Language;
  onToggleLanguage: () => void;
  onCompleteSetup: (payload: CompleteFirstTimeSetupPayload) => Promise<void>;
  onGoToLogin: () => void;
  supabaseConfigured?: boolean;
  legacyModesDisabled?: boolean;
}

export function FirstTimeSetupWizard({
  language,
  onToggleLanguage,
  onCompleteSetup,
  onGoToLogin,
  supabaseConfigured = false,
  legacyModesDisabled = false,
}: FirstTimeSetupWizardProps) {
  const [step, setStep] = useState<1 | 2 | 3>(1);

  // Step 1: Company Information
  const [companyName, setCompanyName] = useState('');
  const [companyEmail, setCompanyEmail] = useState('');
  const [phone, setPhone] = useState('');
  const [address, setAddress] = useState('');
  const [step1ErrorKey, setStep1ErrorKey] = useState<TranslationKey | null>(null);

  // Step 2: New Super Administrator Account
  const [adminDisplayName, setAdminDisplayName] = useState('');
  const [adminEmail, setAdminEmail] = useState('');
  const [adminPassword, setAdminPassword] = useState('');
  const [adminConfirmPassword, setAdminConfirmPassword] = useState('');
  const [showPassword, setShowPassword] = useState(false);
  const [showConfirmPassword, setShowConfirmPassword] = useState(false);
  const [step2ErrorKey, setStep2ErrorKey] = useState<TranslationKey | null>(null);

  // Step 3: Finish (server-authoritative Supabase when configured, else offline fallback)
  const [useLocalOnly, setUseLocalOnly] = useState(!supabaseConfigured && !legacyModesDisabled);
  const [saving, setSaving] = useState(false);
  const [step3Error, setStep3Error] = useState<string | null>(null);

  const brandMonogram = (companyName.trim().charAt(0) || 'B').toUpperCase();

  const handleStep1Submit = (e: FormEvent) => {
    e.preventDefault();
    setStep1ErrorKey(null);
    if (companyName.trim().length < 2) {
      setStep1ErrorKey('errCompanyNameRequired');
      return;
    }
    if (!isValidOptionalCompanyEmail(companyEmail)) {
      setStep1ErrorKey('errInvalidCompanyEmail');
      return;
    }
    setStep(2);
  };

  const handleStep2Submit = (e: FormEvent) => {
    e.preventDefault();
    setStep2ErrorKey(null);

    if (adminDisplayName.trim().length < 2) {
      setStep2ErrorKey('errSignUpNameRequired');
      return;
    }
    if (!validateEmailFormat(adminEmail)) {
      setStep2ErrorKey('errInvalidEmail');
      return;
    }
    if (!validatePasswordStrength(adminPassword).valid) {
      setStep2ErrorKey('errWeakPassword');
      return;
    }
    if (adminPassword !== adminConfirmPassword) {
      setStep2ErrorKey('errPasswordMismatch');
      return;
    }

    setStep3Error(null);
    setStep(3);
  };

  const handleFinishSetup = async () => {
    setSaving(true);
    setStep3Error(null);
    try {
      await onCompleteSetup({
        companyName: companyName.trim(),
        companyEmail: companyEmail.trim().toLowerCase(),
        phone: phone.trim(),
        address: address.trim(),
        adminDisplayName: adminDisplayName.trim(),
        adminEmail: adminEmail.trim().toLowerCase(),
        adminPassword,
        preferredLanguage: language,
        useLocalOnly: !supabaseConfigured && !legacyModesDisabled ? useLocalOnly : false,
      });
    } catch (err) {
      const fbKey = mapFirebaseAuthErrorCode(err);
      const mappedKey = fbKey !== 'errAuthGeneric' ? fbKey : mapSupabaseAuthError(err);
      setStep3Error(t(language, mappedKey));
    } finally {
      setSaving(false);
    }
  };

  const steps: Array<{ id: 1 | 2 | 3; label: string }> = [
    { id: 1, label: t(language, 'setupStep1') },
    { id: 2, label: t(language, 'setupStep2') },
    { id: 3, label: t(language, 'setupStep3') },
  ];

  return (
    <div className="relative min-h-screen bg-[#0B0C0E] text-white flex flex-col overflow-hidden">
      <img
        src="/src/assets/images/logistics_depot_backdrop_1797327223709.jpg"
        alt=""
        aria-hidden="true"
        referrerPolicy="no-referrer"
        className="absolute inset-0 w-full h-full object-cover pointer-events-none select-none"
      />
      <div
        aria-hidden="true"
        className="absolute inset-0 bg-gradient-to-b from-[#0B0C0E]/85 via-[#0B0C0E]/78 to-[#0B0C0E]/92 backdrop-blur-[2px] pointer-events-none"
      />

      {/* Header */}
      <header className="relative z-10 h-16 px-5 sm:px-8 border-b border-white/10 bg-[#0B0C0E]/50 backdrop-blur-sm flex items-center justify-between gap-4 shrink-0">
        <div className="flex items-center gap-3 min-w-0">
          <BrandLogo size="header" surface="dark" />
        </div>

        <div className="flex items-center gap-2.5 shrink-0">
          <button
            type="button"
            onClick={onGoToLogin}
            className="px-3.5 py-2 text-xs font-semibold rounded-lg border border-white/20 text-white hover:bg-white/15 transition-colors whitespace-nowrap cursor-pointer"
          >
            {t(language, 'setupSwitchToLogin')}
          </button>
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

      {/* Main Wizard Container */}
      <main className="relative z-10 flex-1 flex items-center justify-center px-4 sm:px-6 py-10">
        <div className="w-full max-w-xl bg-white text-[#0B0C0E] rounded-2xl border border-neutral-200 shadow-2xl overflow-hidden">
          {/* Wizard Header and 3 Step Indicator */}
          <div className="px-7 pt-7 pb-5 border-b border-neutral-200 bg-[#F9FAFB]">
            <h1 className="font-display text-2xl font-bold tracking-tight text-[#0B0C0E]">
              {t(language, 'setupPageTitle')}
            </h1>
            <p className="text-sm text-neutral-600 mt-1">{t(language, 'setupPageDesc')}</p>

            <div className="grid grid-cols-3 gap-2 sm:gap-2.5 mt-5">
              {steps.map((item) => {
                const isActive = step === item.id;
                const isDone = step > item.id;
                return (
                  <div
                    key={item.id}
                    className={`flex flex-col sm:flex-row items-center justify-center sm:justify-start gap-1 sm:gap-2 px-2 sm:px-3 py-2 rounded-lg border text-[11px] sm:text-xs font-semibold text-center sm:text-left ${
                      isActive
                        ? 'bg-[#0B0C0E] text-[#FACC15] border-[#0B0C0E]'
                        : isDone
                          ? 'bg-emerald-50 text-emerald-900 border-emerald-200'
                          : 'bg-white text-neutral-500 border-neutral-200'
                    }`}
                  >
                    <span
                      className={`w-5 h-5 rounded-full flex items-center justify-center text-[11px] font-bold shrink-0 ${
                        isActive
                          ? 'bg-[#FACC15] text-[#0B0C0E]'
                          : isDone
                            ? 'bg-emerald-600 text-white'
                            : 'bg-neutral-200 text-neutral-600'
                      }`}
                    >
                      {item.id}
                    </span>
                    <span className="leading-tight break-words">{item.label}</span>
                  </div>
                );
              })}
            </div>
          </div>

          <div className="p-7">
            {/* Step 1: Company Information */}
            {step === 1 && (
              <form onSubmit={handleStep1Submit} noValidate className="space-y-4">
                {step1ErrorKey && (
                  <div
                    role="alert"
                    className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-medium"
                  >
                    {t(language, step1ErrorKey)}
                  </div>
                )}

                <div>
                  <label
                    htmlFor="setup-company-name"
                    className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                  >
                    {t(language, 'companyNameLabel')} *
                  </label>
                  <div className="relative">
                    <Building2 className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                    <input
                      id="setup-company-name"
                      type="text"
                      required
                      value={companyName}
                      onChange={(e) => setCompanyName(e.target.value)}
                      placeholder={t(language, 'companyNamePlaceholder')}
                      className="w-full pl-9 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                    />
                  </div>
                </div>

                <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                  <div>
                    <label
                      htmlFor="setup-company-email"
                      className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                    >
                      {t(language, 'companyEmailLabel')}
                    </label>
                    <input
                      id="setup-company-email"
                      type="email"
                      value={companyEmail}
                      onChange={(e) => setCompanyEmail(e.target.value)}
                      placeholder={t(language, 'companyEmailPlaceholder')}
                      className="w-full px-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                    />
                  </div>

                  <div>
                    <label
                      htmlFor="setup-company-phone"
                      className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                    >
                      {t(language, 'companyPhoneLabel')}
                    </label>
                    <input
                      id="setup-company-phone"
                      type="tel"
                      value={phone}
                      onChange={(e) => setPhone(e.target.value)}
                      placeholder="+251 11 550 0000"
                      className="w-full px-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                    />
                  </div>
                </div>

                <div>
                  <label
                    htmlFor="setup-company-address"
                    className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                  >
                    {t(language, 'companyAddressLabel')}
                  </label>
                  <input
                    id="setup-company-address"
                    type="text"
                    value={address}
                    onChange={(e) => setAddress(e.target.value)}
                    placeholder="Bole Sub City, Addis Ababa"
                    className="w-full px-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                  />
                </div>

                <div className="pt-3 flex items-center justify-end">
                  <button
                    type="submit"
                    className="inline-flex items-center gap-2 px-5 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-sm font-bold hover:bg-[#EAB308] transition-colors whitespace-nowrap cursor-pointer"
                  >
                    <span>{t(language, 'setupStepNext')}</span>
                    <ArrowRight className="w-4 h-4" />
                  </button>
                </div>
              </form>
            )}

            {/* Step 2: Create New Super Administrator */}
            {step === 2 && (
              <form onSubmit={handleStep2Submit} noValidate className="space-y-4">
                <div>
                  <h2 className="font-display text-lg font-bold text-[#0B0C0E]">
                    {t(language, 'setupAdminTitle')}
                  </h2>
                  <p className="text-xs text-neutral-600 mt-1 leading-relaxed">
                    {t(language, 'setupAdminDesc')}
                  </p>
                </div>

                {step2ErrorKey && (
                  <div
                    role="alert"
                    className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-medium"
                  >
                    {t(language, step2ErrorKey)}
                  </div>
                )}

                <div>
                  <label
                    htmlFor="setup-admin-name"
                    className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                  >
                    {t(language, 'fullNameLabel')} *
                  </label>
                  <div className="relative">
                    <User className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                    <input
                      id="setup-admin-name"
                      type="text"
                      autoComplete="name"
                      required
                      value={adminDisplayName}
                      onChange={(e) => setAdminDisplayName(e.target.value)}
                      placeholder={t(language, 'setupAdminNamePlaceholder')}
                      className="w-full pl-9 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                    />
                  </div>
                </div>

                <div>
                  <label
                    htmlFor="setup-admin-email"
                    className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                  >
                    {t(language, 'emailLabel')} *
                  </label>
                  <div className="relative">
                    <Mail className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                    <input
                      id="setup-admin-email"
                      type="email"
                      autoComplete="email"
                      required
                      value={adminEmail}
                      onChange={(e) => setAdminEmail(e.target.value)}
                      placeholder={t(language, 'setupAdminEmailPlaceholder')}
                      className="w-full pl-9 pr-3 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                    />
                  </div>
                </div>

                <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                  <div>
                    <label
                      htmlFor="setup-admin-password"
                      className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                    >
                      {t(language, 'passwordLabel')} *
                    </label>
                    <div className="relative">
                      <Lock className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                      <input
                        id="setup-admin-password"
                        type={showPassword ? 'text' : 'password'}
                        autoComplete="new-password"
                        required
                        value={adminPassword}
                        onChange={(e) => setAdminPassword(e.target.value)}
                        placeholder={t(language, 'setupAdminPasswordPlaceholder')}
                        className="w-full pl-9 pr-10 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                      />
                      <button
                        type="button"
                        onClick={() => setShowPassword((prev) => !prev)}
                        aria-label={
                          showPassword ? t(language, 'hidePassword') : t(language, 'showPassword')
                        }
                        className="absolute right-2.5 top-1/2 -translate-y-1/2 p-1 text-neutral-500 hover:text-[#0B0C0E] cursor-pointer"
                      >
                        {showPassword ? (
                          <EyeOff className="w-4 h-4" />
                        ) : (
                          <Eye className="w-4 h-4" />
                        )}
                      </button>
                    </div>
                  </div>

                  <div>
                    <label
                      htmlFor="setup-admin-confirm"
                      className="block text-xs font-semibold text-[#0B0C0E] mb-1.5"
                    >
                      {t(language, 'confirmSignUpPasswordLabel')} *
                    </label>
                    <div className="relative">
                      <Lock className="w-4 h-4 text-neutral-400 absolute left-3 top-1/2 -translate-y-1/2 pointer-events-none" />
                      <input
                        id="setup-admin-confirm"
                        type={showConfirmPassword ? 'text' : 'password'}
                        autoComplete="new-password"
                        required
                        value={adminConfirmPassword}
                        onChange={(e) => setAdminConfirmPassword(e.target.value)}
                        placeholder={t(language, 'setupAdminConfirmPlaceholder')}
                        className="w-full pl-9 pr-10 py-2.5 text-sm border border-neutral-300 rounded-lg bg-white text-[#0B0C0E] focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
                      />
                      <button
                        type="button"
                        onClick={() => setShowConfirmPassword((prev) => !prev)}
                        aria-label={
                          showConfirmPassword
                            ? t(language, 'hidePassword')
                            : t(language, 'showPassword')
                        }
                        className="absolute right-2.5 top-1/2 -translate-y-1/2 p-1 text-neutral-500 hover:text-[#0B0C0E] cursor-pointer"
                      >
                        {showConfirmPassword ? (
                          <EyeOff className="w-4 h-4" />
                        ) : (
                          <Eye className="w-4 h-4" />
                        )}
                      </button>
                    </div>
                  </div>
                </div>

                <p className="text-[11px] text-neutral-500">
                  {t(language, 'empPasswordPolicyHint')}
                </p>

                <div className="pt-3 border-t border-neutral-200 flex items-center justify-between gap-3">
                  <button
                    type="button"
                    onClick={() => setStep(1)}
                    className="inline-flex items-center gap-1.5 px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
                  >
                    <ArrowLeft className="w-3.5 h-3.5" />
                    <span>{t(language, 'setupStepBack')}</span>
                  </button>

                  <button
                    type="submit"
                    className="inline-flex items-center gap-2 px-5 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-sm font-bold hover:bg-[#EAB308] transition-colors cursor-pointer"
                  >
                    <span>{t(language, 'setupStepNext')}</span>
                    <ArrowRight className="w-4 h-4" />
                  </button>
                </div>
              </form>
            )}

            {/* Step 3: Finish */}
            {step === 3 && (
              <div className="space-y-5">
                <div>
                  <h2 className="font-display text-lg font-bold text-[#0B0C0E]">
                    {t(language, 'setupFinishTitle')}
                  </h2>
                  <p className="text-xs text-neutral-600 mt-1 leading-relaxed">
                    {t(language, 'setupFinishDesc')}
                  </p>
                </div>

                {step3Error && (
                  <div
                    role="alert"
                    className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-medium"
                  >
                    {step3Error}
                  </div>
                )}

                <div className="rounded-xl border border-neutral-200 bg-[#F9FAFB] p-4 space-y-3 text-xs">
                  <div className="flex items-center gap-3 pb-3 border-b border-neutral-200">
                    <div className="w-10 h-10 rounded-lg bg-[#0B0C0E] flex items-center justify-center shrink-0">
                      <span className="text-[#FACC15] font-display font-extrabold text-base">
                        {brandMonogram}
                      </span>
                    </div>
                    <div className="min-w-0">
                      <p className="font-display text-sm font-bold text-[#0B0C0E] truncate">
                        {companyName.trim()}
                      </p>
                    </div>
                  </div>

                  <div className="grid grid-cols-1 sm:grid-cols-2 gap-2.5 text-neutral-700">
                    <div>
                      <span className="font-semibold text-[#0B0C0E] block">
                        {t(language, 'companyEmailLabel')}
                      </span>
                      <span>{companyEmail.trim() || t(language, 'notProvided')}</span>
                    </div>
                    <div>
                      <span className="font-semibold text-[#0B0C0E] block">
                        {t(language, 'companyPhoneLabel')}
                      </span>
                      <span>{phone.trim() || t(language, 'notProvided')}</span>
                    </div>
                    <div className="sm:col-span-2">
                      <span className="font-semibold text-[#0B0C0E] block">
                        {t(language, 'companyAddressLabel')}
                      </span>
                      <span>{address.trim() || t(language, 'notProvided')}</span>
                    </div>
                  </div>

                  <div className="pt-2.5 border-t border-neutral-200 flex items-center justify-between gap-3">
                    <span className="font-semibold text-[#0B0C0E]">
                      {t(language, 'setupAdminAccountLabel')}
                    </span>
                    <span className="font-medium text-emerald-800 truncate">
                      {adminDisplayName.trim()} ({adminEmail.trim().toLowerCase()})
                    </span>
                  </div>
                </div>

                {!supabaseConfigured && !legacyModesDisabled && (
                  <label className="flex items-start gap-3 p-3.5 rounded-xl border border-neutral-200 bg-[#F9FAFB] cursor-pointer">
                    <input
                      id="setup-offline-local"
                      type="checkbox"
                      checked={useLocalOnly}
                      onChange={(e) => setUseLocalOnly(e.target.checked)}
                      className="w-4 h-4 mt-0.5 accent-[#0B0C0E] rounded shrink-0"
                    />
                    <span className="text-xs leading-relaxed">
                      <span className="font-semibold text-[#0B0C0E] block">
                        {t(language, 'setupOfflineToggleLabel')}
                      </span>
                      <span className="text-neutral-600 block mt-0.5">
                        {t(language, 'setupOfflineToggleHint')}
                      </span>
                    </span>
                  </label>
                )}

                <div className="pt-2 flex items-center justify-between gap-3">
                  <button
                    type="button"
                    onClick={() => setStep(2)}
                    disabled={saving}
                    className="inline-flex items-center gap-1.5 px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 disabled:opacity-60 cursor-pointer"
                  >
                    <ArrowLeft className="w-3.5 h-3.5" />
                    <span>{t(language, 'setupStepBack')}</span>
                  </button>

                  <button
                    type="button"
                    onClick={handleFinishSetup}
                    disabled={saving}
                    className="inline-flex items-center gap-2 px-5 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-sm font-bold hover:bg-[#EAB308] disabled:opacity-60 transition-colors whitespace-nowrap cursor-pointer"
                  >
                    <span>{saving ? t(language, 'setupSaving') : t(language, 'setupFinishButton')}</span>
                    <ArrowRight className="w-4 h-4" />
                  </button>
                </div>
              </div>
            )}
          </div>
        </div>
      </main>

      {/* Footer */}
      <footer className="relative z-10 px-5 sm:px-8 py-5 border-t border-white/10 bg-[#0B0C0E]/50 flex flex-col sm:flex-row items-center justify-between gap-2 text-xs text-neutral-300 shrink-0">
        <p>{t(language, 'setupCompleteOnceNote')}</p>
        <p className="font-medium text-neutral-200">{t(language, 'developedBy')}</p>
      </footer>
    </div>
  );
}
