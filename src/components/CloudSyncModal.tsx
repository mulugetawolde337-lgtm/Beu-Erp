import { useState } from 'react';
import { Cloud, RefreshCw, WifiOff, X } from 'lucide-react';
import { Language } from '../types/erp';
import { t } from '../i18n/translations';
import { useOnlineStatus } from '../hooks/useOnlineStatus';
import { mapSupabaseAuthError } from '../utils/supabaseAuthSecurity';
import { useScrollToFeedback } from '../utils/scrollFeedback';

interface CloudSyncModalProps {
  language: Language;
  isLocalMode: boolean;
  hasPendingCloudWrites: boolean;
  lastCloudSyncAt?: string;
  onClose: () => void;
  onSwitchToCloudSignIn: () => Promise<void>;
  onRefreshCloudNow: () => Promise<void>;
}

export function CloudSyncModal({
  language,
  isLocalMode,
  hasPendingCloudWrites,
  lastCloudSyncAt,
  onClose,
  onSwitchToCloudSignIn,
  onRefreshCloudNow,
}: CloudSyncModalProps) {
  const isOnline = useOnlineStatus();
  const [refreshing, setRefreshing] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const errorRef = useScrollToFeedback<HTMLDivElement>(error);

  const handleRefreshNow = async () => {
    setError(null);
    setRefreshing(true);
    try {
      await onRefreshCloudNow();
    } catch (err) {
      setError(t(language, mapSupabaseAuthError(err)));
    } finally {
      setRefreshing(false);
    }
  };

  return (
    <div
      className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4 overflow-y-auto"
      role="dialog"
      aria-modal="true"
      aria-labelledby="cloud-sync-title"
    >
      <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-lg max-h-[92vh] flex flex-col overflow-hidden shadow-2xl">
        <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between bg-[#0B0C0E] text-white">
          <div className="flex items-center gap-2.5">
            {isOnline ? (
              <Cloud className="w-5 h-5 text-[#FACC15]" />
            ) : (
              <WifiOff className="w-5 h-5 text-[#FACC15]" />
            )}
            <h2 id="cloud-sync-title" className="font-display text-base font-bold">
              {t(language, 'syncModalTitle')}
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

        <div className="p-6 overflow-y-auto space-y-5">
          {error && (
            <div
              ref={errorRef}
              role="alert"
              className="p-3.5 rounded-lg bg-red-50 border border-red-200 text-xs text-red-800 font-medium"
            >
              {error}
            </div>
          )}

          {isLocalMode ? (
            <div className="space-y-4">
              <p className="text-xs text-neutral-600 leading-relaxed">
                {t(language, 'syncModalLocalDesc')}
              </p>

              <div className="flex items-center justify-end gap-3 pt-2 border-t border-neutral-200">
                <button
                  type="button"
                  onClick={onClose}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
                >
                  {t(language, 'close')}
                </button>
                <button
                  type="button"
                  disabled={!isOnline}
                  onClick={() => void onSwitchToCloudSignIn()}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 cursor-pointer"
                >
                  {t(language, 'syncSwitchToCloudBtn')}
                </button>
              </div>
            </div>
          ) : (
            <div className="space-y-4">
              <p className="text-xs text-neutral-600 leading-relaxed">
                {t(language, 'syncModalCloudDesc')}
              </p>

              <div className="rounded-xl border border-neutral-200 bg-[#F9FAFB] p-4 space-y-2 text-xs">
                <div className="flex items-center justify-between">
                  <span className="text-neutral-600">{t(language, 'colAccountStatus')}</span>
                  <span className="font-semibold text-[#0B0C0E]">
                    {!isOnline
                      ? t(language, 'syncStatusOfflineQueued')
                      : hasPendingCloudWrites
                        ? t(language, 'syncStatusSyncing')
                        : t(language, 'syncStatusCloud')}
                  </span>
                </div>
                {lastCloudSyncAt && (
                  <div className="flex items-center justify-between">
                    <span className="text-neutral-600">{t(language, 'colUpdated')}</span>
                    <span className="font-mono text-neutral-700 tabular-nums">
                      {new Date(lastCloudSyncAt).toLocaleString()}
                    </span>
                  </div>
                )}
              </div>

              <div className="flex items-center justify-end gap-3 pt-2 border-t border-neutral-200">
                <button
                  type="button"
                  onClick={onClose}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
                >
                  {t(language, 'close')}
                </button>
                <button
                  type="button"
                  disabled={refreshing || !isOnline}
                  onClick={handleRefreshNow}
                  className="inline-flex items-center gap-2 px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 cursor-pointer"
                >
                  <RefreshCw className={`w-3.5 h-3.5 ${refreshing ? 'animate-spin' : ''}`} />
                  <span>{refreshing ? t(language, 'syncSyncingNow') : t(language, 'syncNowButton')}</span>
                </button>
              </div>
            </div>
          )}
        </div>
      </div>
    </div>
  );
}
