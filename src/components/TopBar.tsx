import { Cloud, CloudUpload, Globe, Lock, Menu, RefreshCw, WifiOff } from 'lucide-react';
import { ActiveView, CompanyProfile, Language } from '../types/erp';
import { t, TranslationKey } from '../i18n/translations';
import { useOnlineStatus } from '../hooks/useOnlineStatus';
import { PWAInstallButton } from './PWAInstallButton';
import { BrandLogo } from './BrandLogo';

interface TopBarProps {
  activeView: ActiveView;
  language: Language;
  company: CompanyProfile;
  onToggleLanguage: () => void;
  onOpenMobileMenu: () => void;
  isLocalMode?: boolean;
  hasPendingCloudWrites?: boolean;
  pendingOfflineSyncCount?: number;
  onOpenCloudSync?: () => void;
  pinEnabled?: boolean;
  onLockOrSetupPin?: () => void;
}

const VIEW_TITLE_MAP: Record<ActiveView, TranslationKey> = {
  dashboard: 'navDashboard',
  stock_overview: 'navStockOverview',
  dashboard_drilldown: 'navDashboardDrilldown',
  activity: 'navActivity',
  inventory: 'navInventory',
  serials: 'navSerials',
  movements: 'navMovements',
  reports: 'navReports',
  users: 'navUsers',
  phase2_imports: 'navImports',
  phase3_sales: 'navSales',
  phase4_finance: 'navFinance',
  warranty_service: 'navWarrantyService',
  admin_backup: 'navBackup',
};

export function TopBar({
  activeView,
  language,
  company,
  onToggleLanguage,
  onOpenMobileMenu,
  isLocalMode = false,
  hasPendingCloudWrites = false,
  pendingOfflineSyncCount = 0,
  onOpenCloudSync,
  pinEnabled = false,
  onLockOrSetupPin,
}: TopBarProps) {
  const isOnline = useOnlineStatus();
  const brandLabel = company.isConfigured ? company.companyName : t(language, 'brandName');

  const syncLabel = isLocalMode
    ? t(language, 'syncStatusLocal')
    : !isOnline
      ? t(language, 'syncStatusOfflineQueued')
      : hasPendingCloudWrites
        ? t(language, 'syncStatusSyncing')
        : t(language, 'syncStatusCloud');

  const syncButtonStyle = isLocalMode
    ? 'border-amber-300 bg-amber-50 text-[#0B0C0E] hover:bg-amber-100'
    : !isOnline
      ? 'border-amber-300 bg-amber-50 text-amber-900 hover:bg-amber-100'
      : hasPendingCloudWrites
        ? 'border-neutral-300 bg-neutral-50 text-[#0B0C0E] hover:bg-neutral-100'
        : 'border-emerald-300 bg-emerald-50 text-emerald-900 hover:bg-emerald-100';

  return (
    <header className="h-16 bg-white border-b border-neutral-200 px-4 sm:px-6 lg:px-8 flex items-center justify-between gap-4 shrink-0 no-print">
      {/* Left: Mobile Trigger + Breadcrumb */}
      <div className="flex items-center gap-3 min-w-0">
        <button
          type="button"
          onClick={onOpenMobileMenu}
          aria-label="Open menu"
          className="lg:hidden p-2 -ml-2 rounded-lg text-[#0B0C0E] hover:bg-neutral-100 cursor-pointer shrink-0"
        >
          <Menu className="w-5 h-5" />
        </button>

        <div className="flex items-center gap-2.5 text-sm min-w-0">
          {company.isConfigured && company.logoUrl ? (
            <img
              src={company.logoUrl}
              alt={brandLabel}
              referrerPolicy="no-referrer"
              className="w-6 h-6 rounded object-contain border border-neutral-200 bg-white hidden sm:block shrink-0"
            />
          ) : (
            <BrandLogo size="compact" surface="light" className="lg:hidden" />
          )}
          <span className="font-display font-bold text-[#0B0C0E] whitespace-nowrap truncate max-w-[220px] hidden sm:inline">
            {brandLabel}
          </span>
          <span className="text-neutral-400 hidden sm:inline" aria-hidden="true">
            /
          </span>
          <span className="font-semibold text-neutral-700 truncate">
            {t(language, VIEW_TITLE_MAP[activeView])}
          </span>
        </div>
      </div>

      {/* Right: Cloud Sync Status, PWA Install, and Language Switcher */}
      <div className="flex items-center gap-2.5 shrink-0">
        {onOpenCloudSync && (
          <button
            type="button"
            onClick={onOpenCloudSync}
            className={`inline-flex items-center gap-2 px-3 py-2 rounded-lg border text-xs font-semibold transition-colors whitespace-nowrap shrink-0 cursor-pointer ${syncButtonStyle}`}
          >
            {isLocalMode ? (
              <CloudUpload className="w-3.5 h-3.5 text-amber-700 shrink-0" />
            ) : !isOnline ? (
              <WifiOff className="w-3.5 h-3.5 text-amber-700 shrink-0" />
            ) : hasPendingCloudWrites ? (
              <RefreshCw className="w-3.5 h-3.5 text-[#0B0C0E] animate-spin shrink-0" />
            ) : (
              <Cloud className="w-3.5 h-3.5 text-emerald-700 shrink-0" />
            )}
            <span className="hidden md:inline">{syncLabel}</span>
            {isLocalMode && pendingOfflineSyncCount > 0 && (
              <span className="px-1.5 py-0.5 rounded bg-[#0B0C0E] text-[#FACC15] font-mono text-[10px] font-bold tabular-nums">
                {pendingOfflineSyncCount}
              </span>
            )}
          </button>
        )}
        {onLockOrSetupPin && (
          <button
            type="button"
            onClick={onLockOrSetupPin}
            title={pinEnabled ? t(language, 'pinLockNowBtn') : t(language, 'pinManageBtn')}
            aria-label={pinEnabled ? t(language, 'pinLockNowBtn') : t(language, 'pinManageBtn')}
            className="inline-flex items-center gap-1.5 px-3 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-100 transition-colors whitespace-nowrap shrink-0 cursor-pointer"
          >
            <Lock className="w-3.5 h-3.5 text-[#0B0C0E]" />
            <span className="hidden lg:inline">
              {pinEnabled ? t(language, 'pinLockNowBtn') : t(language, 'pinManageBtn')}
            </span>
          </button>
        )}
        <PWAInstallButton language={language} />
        <button
          type="button"
          onClick={onToggleLanguage}
          aria-label={t(language, 'languageLabel')}
          className="inline-flex items-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-100 transition-colors whitespace-nowrap shrink-0 cursor-pointer"
        >
          <Globe className="w-4 h-4 text-[#0B0C0E]" />
          <span>{t(language, 'switchLanguage')}</span>
        </button>
      </div>
    </header>
  );
}
