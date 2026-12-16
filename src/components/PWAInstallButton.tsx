import { useState } from 'react';
import { Download, X } from 'lucide-react';
import { usePWAInstall } from '../hooks/usePWAInstall';
import { Language } from '../types/erp';
import { tPublic } from '../i18n/publicTranslations';

interface PWAInstallButtonProps {
  language: Language;
}

export function PWAInstallButton({ language }: PWAInstallButtonProps) {
  const { isInstallable, isInstalled, isIOS, install } = usePWAInstall();
  const [showIOSGuide, setShowIOSGuide] = useState(false);

  if (isInstalled) {
    return null;
  }

  if (isInstallable) {
    return (
      <button
        type="button"
        onClick={install}
        className="inline-flex items-center justify-center gap-2 min-h-[48px] px-4 py-2.5 rounded-lg bg-[#0A0A0A] text-[#FFC800] text-sm font-bold hover:bg-neutral-800 transition-colors whitespace-nowrap shrink-0 cursor-pointer"
      >
        <Download className="w-4 h-4" />
        <span>{tPublic(language, 'installAppButton')}</span>
      </button>
    );
  }

  if (isIOS) {
    return (
      <>
        <button
          type="button"
          onClick={() => setShowIOSGuide(true)}
          className="inline-flex items-center justify-center gap-2 min-h-[48px] px-4 py-2.5 rounded-lg border border-neutral-300 bg-white text-sm font-semibold text-[#0A0A0A] hover:bg-neutral-100 transition-colors whitespace-nowrap shrink-0 cursor-pointer"
        >
          <Download className="w-4 h-4" />
          <span>{tPublic(language, 'installAppButton')}</span>
        </button>

        {showIOSGuide && (
          <div
            className="fixed inset-0 z-50 flex items-center justify-center bg-black/60 p-4"
            role="dialog"
            aria-modal="true"
          >
            <div className="w-full max-w-sm rounded-xl bg-white border border-neutral-200 p-6 space-y-4">
              <div className="flex items-center justify-between">
                <h3 className="font-display text-base font-bold text-[#0A0A0A]">
                  {tPublic(language, 'installIosTitle')}
                </h3>
                <button
                  type="button"
                  onClick={() => setShowIOSGuide(false)}
                  aria-label={tPublic(language, 'close')}
                  className="p-2 text-neutral-500 hover:text-[#0A0A0A] cursor-pointer"
                >
                  <X className="w-4 h-4" />
                </button>
              </div>
              <p className="text-sm text-neutral-700 leading-relaxed">
                {tPublic(language, 'installIosDesc')}
              </p>
              <button
                type="button"
                onClick={() => setShowIOSGuide(false)}
                className="w-full min-h-[48px] py-2.5 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-sm font-bold hover:bg-[#e5b400] cursor-pointer"
              >
                {tPublic(language, 'close')}
              </button>
            </div>
          </div>
        )}
      </>
    );
  }

  return null;
}
