import { Globe, Menu } from 'lucide-react';
import { ActiveView, CompanyProfile, Language } from '../types/erp';
import { t, TranslationKey } from '../i18n/translations';
import { PWAInstallButton } from './PWAInstallButton';
import { BrandLogo } from './BrandLogo';

interface TopBarProps {
  activeView: ActiveView;
  language: Language;
  company: CompanyProfile;
  onToggleLanguage: () => void;
  onOpenMobileMenu: () => void;
}

const VIEW_TITLE_MAP: Record<ActiveView, TranslationKey> = {
  dashboard: 'navDashboard',
  inventory: 'navInventory',
  serials: 'navSerials',
  movements: 'navMovements',
  reports: 'navReports',
  users: 'navUsers',
  phase2_imports: 'navImports',
  phase3_sales: 'navSales',
  phase4_finance: 'navFinance',
};

export function TopBar({
  activeView,
  language,
  company,
  onToggleLanguage,
  onOpenMobileMenu,
}: TopBarProps) {
  const brandLabel = company.isConfigured ? company.companyName : t(language, 'brandName');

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

      {/* Right: PWA Install and Language Switcher */}
      <div className="flex items-center gap-2.5 shrink-0">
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
