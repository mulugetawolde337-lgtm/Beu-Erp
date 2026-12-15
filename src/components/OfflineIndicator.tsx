import { WifiOff } from 'lucide-react';
import { useOnlineStatus } from '../hooks/useOnlineStatus';
import { Language } from '../types/erp';
import { t } from '../i18n/translations';

interface OfflineIndicatorProps {
  language: Language;
  isLocalMode?: boolean;
}

export function OfflineIndicator({ language, isLocalMode = false }: OfflineIndicatorProps) {
  const isOnline = useOnlineStatus();

  if (isOnline) return null;

  return (
    <div
      role="status"
      className="fixed bottom-4 right-4 z-50 flex items-center gap-2 max-w-[calc(100vw-2rem)] rounded-lg bg-[#0B0C0E] border border-[#FACC15]/40 px-3.5 py-2 text-xs font-semibold text-white shadow-lg no-print"
    >
      <WifiOff className="w-3.5 h-3.5 text-[#FACC15] shrink-0" />
      <span>{t(language, isLocalMode ? 'offlineLocalBannerText' : 'offlineBannerText')}</span>
    </div>
  );
}
