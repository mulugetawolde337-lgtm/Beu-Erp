import {
  Activity,
  LayoutDashboard,
  Package,
  Hash,
  ArrowLeftRight,
  FileBarChart,
  Users,
  Ship,
  Receipt,
  Wallet,
  Warehouse,
  Archive,
  Building2,
  Cloud,
  CloudUpload,
  KeyRound,
  Lock,
  LogOut,
  Wrench,
  X,
} from 'lucide-react';
import { ActiveView, CompanyProfile, Language, UserProfile, UserRole } from '../types/erp';
import { t, translateEnumLabel, TranslationKey } from '../i18n/translations';
import { RolePermissions } from '../utils/rbac';
import { canViewOwnerActivityFeed } from '../utils/dashboardFormatters';
import { BrandLogo } from './BrandLogo';

interface SidebarProps {
  activeView: ActiveView;
  onSelectView: (view: ActiveView) => void;
  language: Language;
  user: UserProfile;
  company: CompanyProfile;
  canManageCompany: boolean;
  onOpenCompanySettings: () => void;
  onOpenChangePassword: () => void;
  onLockOrSetupPin?: () => void;
  pinEnabled?: boolean;
  onSignOut: () => void;
  mobileOpen: boolean;
  onCloseMobile: () => void;
  isLocalMode?: boolean;
  pendingOfflineSyncCount?: number;
  onOpenCloudSync?: () => void;
  permissions?: RolePermissions;
}

interface NavItem {
  id: ActiveView;
  labelKey: TranslationKey;
  icon: typeof LayoutDashboard;
}

const MAIN_NAV: NavItem[] = [
  { id: 'dashboard', labelKey: 'navDashboard', icon: LayoutDashboard },
  { id: 'stock_overview', labelKey: 'navStockOverview', icon: Warehouse },
  { id: 'inventory', labelKey: 'navInventory', icon: Package },
  { id: 'serials', labelKey: 'navSerials', icon: Hash },
  { id: 'warranty_service', labelKey: 'navWarrantyService', icon: Wrench },
  { id: 'movements', labelKey: 'navMovements', icon: ArrowLeftRight },
  { id: 'reports', labelKey: 'navReports', icon: FileBarChart },
];

const COMMERCIAL_NAV: NavItem[] = [
  { id: 'phase2_imports', labelKey: 'navImports', icon: Ship },
  { id: 'phase3_sales', labelKey: 'navSales', icon: Receipt },
  { id: 'phase4_finance', labelKey: 'navFinance', icon: Wallet },
];

export function Sidebar({
  activeView,
  onSelectView,
  language,
  user,
  company,
  canManageCompany,
  onOpenCompanySettings,
  onOpenChangePassword,
  onLockOrSetupPin,
  pinEnabled = false,
  onSignOut,
  mobileOpen,
  onCloseMobile,
  isLocalMode = false,
  pendingOfflineSyncCount = 0,
  onOpenCloudSync,
  permissions,
}: SidebarProps) {
  const brandTitle = company.isConfigured ? company.companyName : t(language, 'brandName');
  const visibleAdminNav: NavItem[] = [
    ...(canViewOwnerActivityFeed(user.role)
      ? [{ id: 'activity' as ActiveView, labelKey: 'navActivity' as TranslationKey, icon: Activity }]
      : []),
    ...(user.role === UserRole.SUPER_ADMIN || user.role === UserRole.GENERAL_MANAGER
      ? [{ id: 'users' as ActiveView, labelKey: 'navUsers' as TranslationKey, icon: Users }]
      : []),
    ...(user.role === UserRole.SUPER_ADMIN
      ? [{ id: 'admin_backup' as ActiveView, labelKey: 'navBackup' as TranslationKey, icon: Archive }]
      : []),
  ];

  const visibleCommercialNav = COMMERCIAL_NAV.filter((item) => {
    if (!permissions) return true;
    if (item.id === 'phase2_imports') return permissions.canViewImports;
    if (item.id === 'phase3_sales') return permissions.canViewSales;
    if (item.id === 'phase4_finance') return permissions.canViewFinance;
    return true;
  });

  const renderNavList = (items: NavItem[]) => (
    <div className="space-y-1">
      {items.map((item) => {
        const Icon = item.icon;
        const active = activeView === item.id;
        return (
          <button
            key={item.id}
            type="button"
            onClick={() => {
              onSelectView(item.id);
              onCloseMobile();
            }}
            className={`w-full flex items-center justify-between gap-3 px-3 py-2.5 rounded-lg text-sm font-medium transition-colors cursor-pointer text-left ${
              active
                ? 'bg-[#FFC800] text-[#0A0A0A] font-semibold'
                : 'text-neutral-300 hover:bg-white/10 hover:text-white'
            }`}
          >
            <span className="flex items-center gap-3 min-w-0">
              <Icon className={`w-4 h-4 shrink-0 ${active ? 'text-[#0A0A0A]' : 'text-neutral-400'}`} />
              <span className="truncate">{t(language, item.labelKey)}</span>
            </span>
          </button>
        );
      })}
    </div>
  );

  const sidebarBody = (
    <div className="flex flex-col h-full bg-[#0A0A0A] text-white w-[240px]">
      {/* Brand Block */}
      <div className="h-16 px-4 border-b border-white/10 flex items-center justify-between gap-2 shrink-0">
        <div className="flex items-center gap-2.5 min-w-0">
          {company.isConfigured && company.logoUrl ? (
            <div className="w-8 h-8 rounded-md bg-white flex items-center justify-center shrink-0 overflow-hidden">
              <img
                src={company.logoUrl}
                alt={brandTitle}
                className="w-full h-full object-contain bg-white"
              />
            </div>
          ) : (
            <BrandLogo size="compact" surface="dark" />
          )}
          {company.isConfigured && (
            <div className="leading-tight min-w-0">
              <div
                className="font-display font-bold text-sm tracking-tight text-white truncate"
                title={brandTitle}
              >
                {brandTitle}
              </div>
              <div className="text-[11px] text-neutral-400 truncate">
                {t(language, 'developedBy')}
              </div>
            </div>
          )}
        </div>
        <button
          type="button"
          onClick={onCloseMobile}
          aria-label="Close navigation"
          className="lg:hidden p-1.5 rounded-md text-neutral-400 hover:text-white hover:bg-white/10 shrink-0"
        >
          <X className="w-5 h-5" />
        </button>
      </div>

      {/* Navigation Sections */}
      <nav aria-label="Main navigation" className="flex-1 overflow-y-auto px-3 py-5 space-y-6">
        <div>
          <p className="px-3 mb-2 text-[11px] font-semibold text-neutral-400 tracking-wide">
            {t(language, 'navOverview')}
          </p>
          {renderNavList(MAIN_NAV)}
        </div>

        {visibleAdminNav.length > 0 && (
          <div>
            <p className="px-3 mb-2 text-[11px] font-semibold text-neutral-400 tracking-wide">
              {t(language, 'navAdmin')}
            </p>
            {renderNavList(visibleAdminNav)}
          </div>
        )}

        {visibleCommercialNav.length > 0 && (
          <div>
            <p className="px-3 mb-2 text-[11px] font-semibold text-neutral-400 tracking-wide">
              {t(language, 'navUpcoming')}
            </p>
            {renderNavList(visibleCommercialNav)}
          </div>
        )}
      </nav>

      {/* Signed-in User Footer */}
      <div className="p-4 border-t border-white/10 bg-[#121418]">
        <div className="mb-3">
          <p className="text-sm font-semibold text-white truncate">{user.displayName}</p>
          <p className="text-xs text-[#FACC15] truncate mt-0.5">
            {translateEnumLabel(language, user.role)}
          </p>
          <p className="text-[11px] text-neutral-400 truncate mt-0.5">{user.email}</p>
          {isLocalMode && (
            <p className="text-[11px] text-emerald-400 truncate mt-1">
              {t(language, 'localWorkspaceBadge')}
            </p>
          )}
        </div>
        <div className="space-y-2">
          {onOpenCloudSync && (
            <button
              type="button"
              onClick={() => {
                onOpenCloudSync();
                onCloseMobile();
              }}
              className={`w-full flex items-center justify-center gap-2 px-3 py-2 rounded-lg text-xs font-bold transition-colors cursor-pointer ${
                isLocalMode
                  ? 'bg-[#FACC15] text-[#0B0C0E] hover:bg-[#EAB308]'
                  : 'border border-white/15 text-neutral-200 hover:bg-white/10 hover:text-white'
              }`}
            >
              {isLocalMode ? (
                <CloudUpload className="w-3.5 h-3.5 shrink-0" />
              ) : (
                <Cloud className="w-3.5 h-3.5 text-[#FACC15] shrink-0" />
              )}
              <span className="truncate">
                {isLocalMode ? t(language, 'syncPushButton') : t(language, 'syncStatusCloud')}
              </span>
              {isLocalMode && pendingOfflineSyncCount > 0 && (
                <span className="px-1.5 py-0.5 rounded bg-[#0B0C0E] text-[#FACC15] font-mono text-[10px] tabular-nums">
                  {pendingOfflineSyncCount}
                </span>
              )}
            </button>
          )}
          {canManageCompany && (
            <button
              type="button"
              onClick={() => {
                onOpenCompanySettings();
                onCloseMobile();
              }}
              className="w-full flex items-center justify-center gap-2 px-3 py-2 rounded-lg border border-white/15 text-xs font-semibold text-neutral-200 hover:bg-white/10 hover:text-white transition-colors cursor-pointer"
            >
              <Building2 className="w-3.5 h-3.5 text-[#FACC15]" />
              <span>{t(language, 'editCompanyBtn')}</span>
            </button>
          )}
          <button
            type="button"
            onClick={() => {
              onOpenChangePassword();
              onCloseMobile();
            }}
            className="w-full flex items-center justify-center gap-2 px-3 py-2 rounded-lg border border-white/15 text-xs font-semibold text-neutral-200 hover:bg-white/10 hover:text-white transition-colors cursor-pointer"
          >
            <KeyRound className="w-3.5 h-3.5 text-[#FACC15]" />
            <span>{t(language, 'changePasswordButton')}</span>
          </button>
          {onLockOrSetupPin && (
            <button
              type="button"
              onClick={() => {
                onLockOrSetupPin();
                onCloseMobile();
              }}
              className="w-full flex items-center justify-center gap-2 px-3 py-2 rounded-lg border border-white/15 text-xs font-semibold text-neutral-200 hover:bg-white/10 hover:text-white transition-colors cursor-pointer"
            >
              <Lock className="w-3.5 h-3.5 text-[#FACC15]" />
              <span>{pinEnabled ? t(language, 'pinLockNowBtn') : t(language, 'pinManageBtn')}</span>
            </button>
          )}
          <button
            type="button"
            onClick={onSignOut}
            className="w-full flex items-center justify-center gap-2 px-3 py-2 rounded-lg border border-white/15 text-xs font-semibold text-neutral-200 hover:bg-white/10 hover:text-white transition-colors cursor-pointer"
          >
            <LogOut className="w-3.5 h-3.5" />
            <span>{t(language, 'signOut')}</span>
          </button>
        </div>
      </div>
    </div>
  );

  return (
    <>
      {/* Desktop fixed rail */}
      <aside className="hidden lg:block shrink-0 border-r border-neutral-800 no-print">
        {sidebarBody}
      </aside>

      {/* Mobile drawer */}
      {mobileOpen && (
        <div className="fixed inset-0 z-50 lg:hidden flex no-print">
          <div
            className="fixed inset-0 bg-black/60"
            onClick={onCloseMobile}
            aria-hidden="true"
          />
          <aside className="relative z-10 h-full shadow-2xl">{sidebarBody}</aside>
        </div>
      )}
    </>
  );
}
