import { useState, type FormEvent } from 'react';
import { Lock, LogOut, ShieldAlert, X } from 'lucide-react';
import { Language, UserProfile } from '../types/erp';
import { t } from '../i18n/translations';
import {
  MAX_PIN_ATTEMPTS,
  readPinMetaForUser,
  validatePinFormat,
} from '../utils/pinCryptoCache';
import { useScrollToFeedback } from '../utils/scrollFeedback';

interface PinLockOverlayProps {
  mode: 'unlock' | 'setup';
  language: Language;
  user: UserProfile;
  onUnlockWithPin: (pin: string) => Promise<{ ok: boolean; wiped?: boolean; remainingAttempts?: number }>;
  onSaveNewPin: (pin: string) => Promise<void>;
  onCancelSetup?: () => void;
  onSignOut: () => Promise<void>;
}

export function PinLockOverlay({
  mode,
  language,
  user,
  onUnlockWithPin,
  onSaveNewPin,
  onCancelSetup,
  onSignOut,
}: PinLockOverlayProps) {
  const [pin, setPin] = useState('');
  const [confirmPin, setConfirmPin] = useState('');
  const [error, setError] = useState<string | null>(null);
  const errorRef = useScrollToFeedback<HTMLDivElement>(error);
  const [busy, setBusy] = useState(false);

  const meta = readPinMetaForUser(user.uid);
  const remaining = Math.max(0, MAX_PIN_ATTEMPTS - meta.failedAttempts);

  const handleSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setError(null);

    if (!validatePinFormat(pin)) {
      setError(t(language, 'pinFormatErr'));
      return;
    }

    if (mode === 'setup') {
      if (pin.trim() !== confirmPin.trim()) {
        setError(t(language, 'pinMismatchErr'));
        return;
      }
      setBusy(true);
      try {
        await onSaveNewPin(pin.trim());
        setPin('');
        setConfirmPin('');
      } finally {
        setBusy(false);
      }
      return;
    }

    setBusy(true);
    try {
      const result = await onUnlockWithPin(pin.trim());
      if (!result.ok) {
        setPin('');
        if (result.wiped) {
          setError(t(language, 'pinWipedSignOut'));
        } else {
          setError(`${t(language, 'pinWrongRemaining')} ${result.remainingAttempts ?? remaining - 1}`);
        }
      }
    } finally {
      setBusy(false);
    }
  };

  return (
    <div
      className="fixed inset-0 z-[70] bg-[#0B0C0E]/92 backdrop-blur-sm flex items-center justify-center p-4"
      role="dialog"
      aria-modal="true"
      aria-labelledby="pin-lock-title"
    >
      <div className="w-full max-w-sm bg-white text-[#0B0C0E] rounded-2xl border border-neutral-200 p-6 shadow-2xl space-y-4">
        <div className="flex items-start justify-between gap-3">
          <div className="flex items-center gap-3">
            <div className="w-10 h-10 rounded-xl bg-[#0B0C0E] text-[#FACC15] flex items-center justify-center shrink-0">
              <Lock className="w-5 h-5" />
            </div>
            <div>
              <h2 id="pin-lock-title" className="font-display text-base font-bold">
                {mode === 'setup' ? t(language, 'pinSetupTitle') : t(language, 'pinLockTitle')}
              </h2>
              <p className="text-xs text-neutral-500 truncate max-w-[210px]">{user.displayName}</p>
            </div>
          </div>

          {mode === 'setup' && onCancelSetup && (
            <button
              type="button"
              onClick={onCancelSetup}
              aria-label={t(language, 'close')}
              className="p-1 text-neutral-400 hover:text-[#0B0C0E] cursor-pointer"
            >
              <X className="w-4 h-4" />
            </button>
          )}
        </div>

        <p className="text-xs text-neutral-600 leading-relaxed">
          {mode === 'setup' ? t(language, 'pinSetupDesc') : t(language, 'pinLockDesc')}
        </p>

        {error && (
          <div
            ref={errorRef}
            role="alert"
            className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 flex items-start gap-2"
          >
            <ShieldAlert className="w-4 h-4 shrink-0 mt-0.5 text-red-700" />
            <span>{error}</span>
          </div>
        )}

        <form onSubmit={handleSubmit} className="space-y-3.5">
          <div>
            <label htmlFor="app-pin-input" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
              {t(language, 'pinCodeLabel')}
            </label>
            <input
              id="app-pin-input"
              type="password"
              inputMode="numeric"
              autoFocus
              maxLength={8}
              value={pin}
              onChange={(e) => setPin(e.target.value.replace(/[^0-9]/g, ''))}
              placeholder="••••"
              className="w-full px-3 py-2.5 text-center font-mono text-lg tracking-[0.35em] border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
            />
          </div>

          {mode === 'setup' && (
            <div>
              <label htmlFor="app-pin-confirm" className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'pinConfirmLabel')}
              </label>
              <input
                id="app-pin-confirm"
                type="password"
                inputMode="numeric"
                maxLength={8}
                value={confirmPin}
                onChange={(e) => setConfirmPin(e.target.value.replace(/[^0-9]/g, ''))}
                placeholder="••••"
                className="w-full px-3 py-2.5 text-center font-mono text-lg tracking-[0.35em] border border-neutral-300 rounded-lg focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
              />
            </div>
          )}

          <button
            type="submit"
            disabled={busy}
            className="w-full py-2.5 px-4 rounded-lg bg-[#FACC15] text-[#0B0C0E] font-bold text-sm hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
          >
            {mode === 'setup' ? t(language, 'pinSaveBtn') : t(language, 'pinUnlockBtn')}
          </button>
        </form>

        {mode === 'unlock' && (
          <div className="pt-2 border-t border-neutral-200 flex items-center justify-between text-[11px] text-neutral-500">
            <span>
              {remaining}/{MAX_PIN_ATTEMPTS}
            </span>
            <button
              type="button"
              onClick={() => void onSignOut()}
              className="inline-flex items-center gap-1.5 font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
            >
              <LogOut className="w-3.5 h-3.5" />
              <span>{t(language, 'signOut')}</span>
            </button>
          </div>
        )}
      </div>
    </div>
  );
}
