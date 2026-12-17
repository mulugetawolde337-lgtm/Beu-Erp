import { useState, type FormEvent } from 'react';
import { Building2, X } from 'lucide-react';
import { CompanyProfile, Language } from '../types/erp';
import { t } from '../i18n/translations';
import { SaveCompanyProfilePayload } from '../types/erpPayloads';
import { isValidOptionalCompanyEmail } from '../utils/authSecurity';
import { useScrollToFeedback } from '../utils/scrollFeedback';

interface CompanySettingsModalProps {
  language: Language;
  company: CompanyProfile;
  onClose: () => void;
  onSave: (payload: SaveCompanyProfilePayload) => Promise<void>;
}

export function CompanySettingsModal({
  language,
  company,
  onClose,
  onSave,
}: CompanySettingsModalProps) {
  const [companyName, setCompanyName] = useState(
    company.isConfigured ? company.companyName : '',
  );
  const [companyEmail, setCompanyEmail] = useState(company.companyEmail ?? '');
  const [phone, setPhone] = useState(company.phone ?? '');
  const [address, setAddress] = useState(company.address ?? '');
  const [error, setError] = useState<string | null>(null);
  const errorRef = useScrollToFeedback<HTMLDivElement>(error);
  const [saving, setSaving] = useState(false);

  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setError(null);
    if (companyName.trim().length < 2) {
      setError(t(language, 'errCompanyNameRequired'));
      return;
    }
    if (!isValidOptionalCompanyEmail(companyEmail)) {
      setError(t(language, 'errInvalidCompanyEmail'));
      return;
    }

    setSaving(true);
    try {
      await onSave({
        companyName: companyName.trim(),
        businessSubtitle: '',
        logoUrl: '',
        companyEmail: companyEmail.trim().toLowerCase(),
        registrationNumber: '',
        phone: phone.trim(),
        address: address.trim(),
      });
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : t(language, 'errCompanyNameRequired'));
    } finally {
      setSaving(false);
    }
  };

  return (
    <div
      className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4 overflow-y-auto"
      role="dialog"
      aria-modal="true"
      aria-labelledby="company-modal-title"
    >
      <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-lg overflow-hidden shadow-xl">
        <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
          <div className="flex items-center gap-2.5">
            <Building2 className="w-5 h-5 text-[#FACC15]" />
            <h2 id="company-modal-title" className="font-display text-base font-bold">
              {t(language, 'companyProfileTitle')}
            </h2>
          </div>
          <button
            type="button"
            onClick={onClose}
            aria-label={t(language, 'close')}
            className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
          >
            <X className="w-5 h-5" />
          </button>
        </div>

        <form onSubmit={handleSubmit} className="p-6 space-y-4">
          <p className="text-xs text-neutral-600 leading-relaxed">
            {t(language, 'companyProfileDesc')}
          </p>

          {error && (
            <div
              ref={errorRef}
              role="alert"
              className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-medium"
            >
              {error}
            </div>
          )}

          <div>
            <label htmlFor="comp-name" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
              {t(language, 'companyNameLabel')} *
            </label>
            <input
              id="comp-name"
              type="text"
              required
              value={companyName}
              onChange={(e) => setCompanyName(e.target.value)}
              placeholder={t(language, 'companyNamePlaceholder')}
              className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            />
          </div>

          <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
            <div>
              <label htmlFor="comp-email" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'companyEmailLabel')}
              </label>
              <input
                id="comp-email"
                type="email"
                value={companyEmail}
                onChange={(e) => setCompanyEmail(e.target.value)}
                placeholder={t(language, 'companyEmailPlaceholder')}
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>

            <div>
              <label htmlFor="comp-phone" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'companyPhoneLabel')}
              </label>
              <input
                id="comp-phone"
                type="tel"
                value={phone}
                onChange={(e) => setPhone(e.target.value)}
                placeholder="+251 11 550 0000"
                className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>
          </div>

          <div>
            <label htmlFor="comp-address" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
              {t(language, 'companyAddressLabel')}
            </label>
            <input
              id="comp-address"
              type="text"
              value={address}
              onChange={(e) => setAddress(e.target.value)}
              placeholder="Bole Sub City, Addis Ababa"
              className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            />
          </div>

          <div className="pt-3 border-t border-neutral-200 flex items-center justify-end gap-3">
            <button
              type="button"
              onClick={onClose}
              className="px-4 py-2 text-xs font-semibold rounded-lg border border-neutral-300 text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
            >
              {t(language, 'cancel')}
            </button>
            <button
              type="submit"
              disabled={saving}
              className="px-5 py-2 text-xs font-bold rounded-lg bg-[#FACC15] text-[#0B0C0E] hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
            >
              {saving ? '...' : t(language, 'saveCompanyProfile')}
            </button>
          </div>
        </form>
      </div>
    </div>
  );
}
