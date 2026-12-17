import { useState, type FormEvent } from 'react';
import { Eye, EyeOff, KeyRound, X } from 'lucide-react';
import { Language } from '../types/erp';
import { t } from '../i18n/translations';
import { validatePasswordStrength } from '../utils/authSecurity';
import { mapSupabaseAuthError } from '../utils/supabaseAuthSecurity';
import { useScrollToFeedback } from '../utils/scrollFeedback';

interface ChangePasswordModalProps {
  language: Language;
  required: boolean;
  onClose?: () => void;
  onSubmit: (newPassword: string) => Promise<void>;
}

export function ChangePasswordModal({
  language,
  required,
  onClose,
  onSubmit,
}: ChangePasswordModalProps) {
  const [newPassword, setNewPassword] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');
  const [showPassword, setShowPassword] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const errorRef = useScrollToFeedback<HTMLDivElement>(error);
  const [saving, setSaving] = useState(false);

  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setError(null);

    if (!validatePasswordStrength(newPassword).valid) {
      setError(t(language, 'errWeakPassword'));
      return;
    }
    if (newPassword !== confirmPassword) {
      setError(t(language, 'errPasswordMismatch'));
      return;
    }

    setSaving(true);
    try {
      await onSubmit(newPassword);
      if (onClose) onClose();
    } catch (err) {
      setError(t(language, mapSupabaseAuthError(err)));
    } finally {
      setSaving(false);
    }
  };

  return (
    <div
      className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4"
      role="dialog"
      aria-modal="true"
      aria-labelledby="change-pw-title"
    >
      <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
        <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
          <div className="flex items-center gap-2.5">
            <KeyRound className="w-5 h-5 text-[#FACC15]" />
            <h2 id="change-pw-title" className="font-display text-base font-bold">
              {t(language, 'changePasswordTitle')}
            </h2>
          </div>
          {!required && onClose && (
            <button
              type="button"
              onClick={onClose}
              aria-label={t(language, 'close')}
              className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
            >
              <X className="w-4 h-4" />
            </button>
          )}
        </div>

        <form onSubmit={handleSubmit} noValidate className="p-6 space-y-4">
          <p className="text-xs text-neutral-600 leading-relaxed">
            {required
              ? t(language, 'changePasswordRequiredDesc')
              : t(language, 'changePasswordOptionalDesc')}
          </p>

          {error && (
            <div ref={errorRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-medium">
              {error}
            </div>
          )}

          <div>
            <label htmlFor="new-pw" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
              {t(language, 'newPasswordLabel')} *
            </label>
            <div className="relative">
              <input
                id="new-pw"
                type={showPassword ? 'text' : 'password'}
                required
                value={newPassword}
                onChange={(e) => setNewPassword(e.target.value)}
                className="w-full pl-3 pr-10 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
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
            <p className="text-[11px] text-neutral-500 mt-1">{t(language, 'empPasswordPolicyHint')}</p>
          </div>

          <div>
            <label htmlFor="confirm-pw" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
              {t(language, 'confirmPasswordLabel')} *
            </label>
            <input
              id="confirm-pw"
              type={showPassword ? 'text' : 'password'}
              required
              value={confirmPassword}
              onChange={(e) => setConfirmPassword(e.target.value)}
              className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            />
          </div>

          <div className="pt-3 border-t border-neutral-200 flex items-center justify-end gap-3">
            {!required && onClose && (
              <button
                type="button"
                onClick={onClose}
                className="px-4 py-2 text-xs font-semibold rounded-lg border border-neutral-300 text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
              >
                {t(language, 'cancel')}
              </button>
            )}
            <button
              type="submit"
              disabled={saving}
              className="px-5 py-2 text-xs font-bold rounded-lg bg-[#FACC15] text-[#0B0C0E] hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
            >
              {saving ? '...' : t(language, 'savePasswordButton')}
            </button>
          </div>
        </form>
      </div>
    </div>
  );
}
