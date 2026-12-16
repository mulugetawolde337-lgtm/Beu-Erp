import { AlertTriangle, ArrowRight, Building2, Database, PackagePlus, Warehouse } from 'lucide-react';
import {
  ActiveView,
  CompanyProfile,
  FinancialSummary,
  ImportOrder,
  Language,
  LcExpiryAlertRecord,
  Product,
  SaleRecord,
  SerialUnit,
  StockMovement,
  WarrantyExpiryAlertPayload,
} from '../types/erp';
import {
  computeDashboardMetrics,
  formatEtb,
  formatInteger,
} from '../utils/inventoryLogic';
import { t, translateEnumLabel } from '../i18n/translations';

interface DashboardViewProps {
  language: Language;
  company: CompanyProfile;
  products: Product[];
  serialUnits: SerialUnit[];
  movements: StockMovement[];
  sales?: SaleRecord[];
  importOrders?: ImportOrder[];
  financialSummary?: FinancialSummary;
  warrantyAlerts?: WarrantyExpiryAlertPayload | null;
  lcAlerts?: LcExpiryAlertRecord[];
  canViewPurchaseCosts: boolean;
  canRegisterProduct: boolean;
  canViewImports?: boolean;
  canViewSales?: boolean;
  canViewFinance?: boolean;
  isSuperAdmin?: boolean;
  supabaseMode?: boolean;
  lastBackupAt?: string;
  seeding: boolean;
  onSeedCatalog: () => void;
  onOpenRegisterProduct: () => void;
  onQuickStockAction: (product: Product) => void;
  onNavigate: (view: ActiveView) => void;
}

export function DashboardView({
  language,
  company,
  products,
  serialUnits,
  movements,
  sales = [],
  importOrders = [],
  financialSummary,
  warrantyAlerts,
  lcAlerts = [],
  canViewPurchaseCosts,
  canRegisterProduct,
  canViewImports = false,
  canViewSales = false,
  canViewFinance = false,
  isSuperAdmin = false,
  supabaseMode = false,
  lastBackupAt,
  seeding,
  onSeedCatalog,
  onOpenRegisterProduct,
  onQuickStockAction,
  onNavigate,
}: DashboardViewProps) {
  const metrics = computeDashboardMetrics(products, serialUnits, canViewPurchaseCosts);
  const recentSales = sales.filter((s) => s.docType === 'Invoice').slice(0, 5);
  const activeShipmentsCount = importOrders.filter((o) => o.status !== 'Received').length;
  const maxWarehouseValue = Math.max(1, ...metrics.warehouseBreakdown.map((w) => w.valueEtb));
  const maxWarehouseUnits = Math.max(1, ...metrics.warehouseBreakdown.map((w) => w.units));
  const maxCategoryValue = Math.max(1, ...metrics.categoryBreakdown.map((c) => c.valueEtb));
  const maxCategoryUnits = Math.max(1, ...metrics.categoryBreakdown.map((c) => c.units));
  const recentMovements = movements.slice(0, 6);

  const backupAgeMs = lastBackupAt ? Date.now() - Date.parse(lastBackupAt) : Number.POSITIVE_INFINITY;
  const daysSinceBackup = Number.isFinite(backupAgeMs)
    ? Math.max(0, Math.floor(backupAgeMs / 86_400_000))
    : null;
  const isBackupOverdue = !lastBackupAt || backupAgeMs > 86_400_000;
  const backupBanner =
    supabaseMode && isSuperAdmin ? (
      <div
        className={`rounded-xl border px-4 py-3 flex flex-wrap items-center justify-between gap-3 text-xs font-semibold ${
          isBackupOverdue
            ? 'bg-red-50 border-red-300 text-red-800'
            : 'bg-emerald-50 border-emerald-200 text-emerald-800'
        }`}
      >
        <div className="flex items-center gap-2">
          <AlertTriangle
            className={`w-4 h-4 shrink-0 ${
              isBackupOverdue ? 'text-red-600' : 'text-emerald-600'
            }`}
          />
          <span>
            {t(language, 'dashboardLastBackupLabel')}:{' '}
            {daysSinceBackup === null
              ? t(language, 'dashboardBackupNever')
              : daysSinceBackup === 0
                ? t(language, 'dashboardBackupToday')
                : `${daysSinceBackup} ${t(language, 'dashboardBackupDaysAgo')}`}
          </span>
        </div>
        <button
          type="button"
          onClick={() => onNavigate('admin_backup')}
          className={`px-3 py-1.5 rounded-lg text-xs font-bold cursor-pointer ${
            isBackupOverdue
              ? 'bg-red-600 text-white hover:bg-red-700'
              : 'bg-[#0B0C0E] text-[#FACC15] hover:bg-neutral-800'
          }`}
        >
          {t(language, 'dashboardOpenBackupBtn')}
        </button>
      </div>
    ) : null;

  if (products.length === 0) {
    return (
      <div className="space-y-6">
        {backupBanner}
        <div>
          <div className="flex items-center gap-2 mb-1">
            {company.isConfigured && company.logoUrl ? (
              <img
                src={company.logoUrl}
                alt={company.companyName}
                className="w-5 h-5 rounded object-contain border border-neutral-200 bg-white shrink-0"
              />
            ) : (
              <Building2 className="w-3.5 h-3.5 text-[#CA8A04] shrink-0" />
            )}
            <p className="text-xs font-semibold text-neutral-500">
              {company.isConfigured ? company.companyName : t(language, 'brandName')}
            </p>
          </div>
          <h1 className="font-display text-2xl font-bold text-[#0B0C0E]">
            {t(language, 'dashboardTitle')}
          </h1>
          <p className="text-sm text-neutral-600 mt-1">{t(language, 'dashboardSubtitle')}</p>
        </div>

        <div className="bg-white border border-neutral-200 rounded-xl p-8 sm:p-10 grid grid-cols-1 lg:grid-cols-12 gap-8 items-center">
          <div className="lg:col-span-7 space-y-4">
            <div className="w-10 h-1 bg-[#FACC15]" />
            <h2 className="font-display text-xl font-bold text-[#0B0C0E]">
              {t(language, 'emptyInventoryTitle')}
            </h2>
            <p className="text-sm text-neutral-600 leading-relaxed max-w-xl">
              {t(language, 'emptyInventoryDesc')}
            </p>
            {canRegisterProduct && (
              <div className="flex flex-wrap items-center gap-3 pt-2">
                <button
                  type="button"
                  onClick={onOpenRegisterProduct}
                  className="inline-flex items-center gap-2 px-4 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-sm font-bold hover:bg-[#EAB308] transition-colors cursor-pointer"
                >
                  <PackagePlus className="w-4 h-4" />
                  <span>{t(language, 'registerProduct')}</span>
                </button>
                <button
                  type="button"
                  onClick={onSeedCatalog}
                  disabled={seeding}
                  className="inline-flex items-center gap-2 px-4 py-2.5 rounded-lg border border-neutral-300 bg-white text-[#0B0C0E] text-sm font-semibold hover:bg-neutral-50 disabled:opacity-60 transition-colors cursor-pointer"
                >
                  <Database className="w-4 h-4" />
                  <span>
                    {seeding ? t(language, 'loadingCatalog') : t(language, 'loadStarterCatalog')}
                  </span>
                </button>
              </div>
            )}
          </div>
          <div className="lg:col-span-5">
            <img
              src="/src/assets/images/hero_diesel_generator_1797185680153.jpg"
              alt="Industrial generator warehouse"
              referrerPolicy="no-referrer"
              className="w-full h-56 object-cover rounded-lg border border-neutral-200"
            />
          </div>
        </div>
      </div>
    );
  }

  return (
    <div className="space-y-6">
      {backupBanner}
      {/* Visual Hero Header */}
      <div className="relative rounded-2xl overflow-hidden bg-[#0B0C0E] text-white border border-neutral-800 shadow-sm">
        <img
          src="/src/assets/images/dashboard_industrial_bay_bg_1797327225112.jpg"
          alt=""
          aria-hidden="true"
          referrerPolicy="no-referrer"
          className="absolute inset-0 w-full h-full object-cover pointer-events-none select-none"
        />
        <div
          aria-hidden="true"
          className="absolute inset-0 bg-gradient-to-r from-[#0B0C0E]/92 via-[#0B0C0E]/82 to-[#0B0C0E]/60 pointer-events-none"
        />
        <div className="relative z-10 px-6 py-6 sm:px-7 sm:py-7 flex flex-col sm:flex-row sm:items-end justify-between gap-4">
          <div className="min-w-0">
            <div className="flex items-center gap-2 mb-1.5">
              {company.isConfigured && company.logoUrl ? (
                <img
                  src={company.logoUrl}
                  alt={company.companyName}
                  referrerPolicy="no-referrer"
                  className="w-6 h-6 rounded object-contain border border-white/20 bg-white shrink-0"
                />
              ) : (
                <Building2 className="w-4 h-4 text-[#FACC15] shrink-0" />
              )}
              <p className="text-xs font-semibold text-[#FACC15] truncate">
                {company.isConfigured ? company.companyName : t(language, 'brandName')}
              </p>
            </div>
            <h1 className="font-display text-2xl font-bold text-white tracking-tight">
              {t(language, 'dashboardTitle')}
            </h1>
            <p className="text-sm text-neutral-300 mt-1 max-w-2xl">
              {t(language, 'dashboardSubtitle')}
            </p>
          </div>
          <div className="flex flex-wrap items-center gap-2.5 shrink-0">
            {canRegisterProduct && (
              <button
                type="button"
                onClick={onOpenRegisterProduct}
                className="inline-flex items-center gap-2 px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] transition-colors whitespace-nowrap cursor-pointer"
              >
                <PackagePlus className="w-3.5 h-3.5" />
                <span>{t(language, 'registerProduct')}</span>
              </button>
            )}
            <button
              type="button"
              onClick={() => onNavigate('inventory')}
              className="inline-flex items-center gap-2 px-3.5 py-2 rounded-lg border border-white/25 bg-white/10 text-xs font-semibold text-white hover:bg-white/20 transition-colors whitespace-nowrap cursor-pointer"
            >
              <span>{t(language, 'navInventory')}</span>
              <ArrowRight className="w-3.5 h-3.5" />
            </button>
          </div>
        </div>
      </div>

      {/* 4-Column KPI Grid */}
      <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-4 gap-4">
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiTotalUnits')}</p>
          <p className="font-mono text-3xl font-bold text-[#0B0C0E] mt-2 tabular-nums">
            {formatInteger(metrics.totalGeneratorsOnHand)}
          </p>
          <p className="text-xs text-neutral-600 mt-2 tabular-nums">
            {t(language, 'kpiAvailableUnits')}:{' '}
            <span className="font-semibold text-[#0B0C0E]">
              {formatInteger(metrics.totalAvailableGenerators)}
            </span>{' '}
            · {t(language, 'kpiReservedUnits')}:{' '}
            <span className="font-semibold text-[#0B0C0E]">
              {formatInteger(metrics.totalReservedGenerators)}
            </span>
          </p>
        </div>

        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">
            {canViewPurchaseCosts ? t(language, 'kpiInventoryValue') : t(language, 'kpiRetailValue')}
          </p>
          <p className="font-mono text-xl xl:text-[22px] font-bold text-[#0B0C0E] mt-2.5 tabular-nums whitespace-nowrap">
            {formatEtb(
              canViewPurchaseCosts ? metrics.totalInventoryValueEtb : metrics.totalRetailValueEtb,
            )}
          </p>
          <p className="text-xs text-neutral-600 mt-2.5 tabular-nums truncate">
            {canViewPurchaseCosts
              ? `${t(language, 'kpiRetailValue')}: ${formatEtb(metrics.totalRetailValueEtb)}`
              : `${formatInteger(metrics.activeSkuCount)} ${t(language, 'kpiActiveModels')}`}
          </p>
        </div>

        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiActiveModels')}</p>
          <p className="font-mono text-3xl font-bold text-[#0B0C0E] mt-2 tabular-nums">
            {formatInteger(metrics.activeSkuCount)}
          </p>
          <p className="text-xs text-neutral-600 mt-2 tabular-nums">
            {t(language, 'navSerials')}:{' '}
            <span className="font-semibold text-[#0B0C0E]">
              {formatInteger(metrics.serializedUnitCount)}
            </span>
          </p>
        </div>

        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiLowStock')}</p>
          <p
            className={`font-mono text-3xl font-bold mt-2 tabular-nums ${
              metrics.lowStockProducts.length > 0 ? 'text-amber-700' : 'text-[#0B0C0E]'
            }`}
          >
            {formatInteger(metrics.lowStockProducts.length)}
          </p>
          <p className="text-xs text-neutral-600 mt-2 tabular-nums">
            {translateEnumLabel(language, 'Out of Stock')}:{' '}
            <span className="font-semibold text-red-700">
              {formatInteger(metrics.outOfStockCount)}
            </span>
          </p>
        </div>
      </div>

      {/* Live Commercial & Finance Strip */}
      {(canViewImports || canViewSales || canViewFinance) && (
        <div className="bg-[#0B0C0E] text-white rounded-xl p-5 flex flex-col lg:flex-row lg:items-center justify-between gap-4">
          <div className="grid grid-cols-2 sm:grid-cols-4 gap-4 flex-1">
            {canViewSales && (
              <div>
                <p className="text-[11px] font-medium text-neutral-400">
                  {t(language, 'kpiInvoicedRevenue')}
                </p>
                <p className="font-mono text-base font-bold text-[#FACC15] mt-1 tabular-nums whitespace-nowrap">
                  {formatEtb(financialSummary?.grossSalesRevenueEtb ?? 0)}
                </p>
              </div>
            )}
            {canViewSales && (
              <div>
                <p className="text-[11px] font-medium text-neutral-400">
                  {t(language, 'kpiCustomerReceivables')}
                </p>
                <p className="font-mono text-base font-bold text-white mt-1 tabular-nums whitespace-nowrap">
                  {formatEtb(financialSummary?.accountsReceivableEtb ?? 0)}
                </p>
              </div>
            )}
            {canViewImports && (
              <div>
                <p className="text-[11px] font-medium text-neutral-400">
                  {t(language, 'kpiActiveShipments')}
                </p>
                <p className="font-mono text-base font-bold text-white mt-1 tabular-nums">
                  {formatInteger(activeShipmentsCount)}
                </p>
              </div>
            )}
            {canViewFinance && (
              <div>
                <p className="text-[11px] font-medium text-neutral-400">
                  {t(language, 'kpiNetProfit')}
                </p>
                <p className="font-mono text-base font-bold text-emerald-400 mt-1 tabular-nums whitespace-nowrap">
                  {formatEtb(financialSummary?.netProfitEtb ?? 0)}
                </p>
              </div>
            )}
          </div>
          <div className="flex flex-wrap items-center gap-2 shrink-0">
            {canViewImports && (
              <button
                type="button"
                onClick={() => onNavigate('phase2_imports')}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-md bg-white/10 hover:bg-white/20 text-xs font-semibold text-white whitespace-nowrap cursor-pointer"
              >
                <span>{t(language, 'navImports')}</span>
                <ArrowRight className="w-3.5 h-3.5" />
              </button>
            )}
            {canViewSales && (
              <button
                type="button"
                onClick={() => onNavigate('phase3_sales')}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-md bg-[#FACC15] hover:bg-[#EAB308] text-xs font-bold text-[#0B0C0E] whitespace-nowrap cursor-pointer"
              >
                <span>{t(language, 'navSales')}</span>
                <ArrowRight className="w-3.5 h-3.5" />
              </button>
            )}
            {canViewFinance && (
              <button
                type="button"
                onClick={() => onNavigate('phase4_finance')}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-md bg-white/10 hover:bg-white/20 text-xs font-semibold text-white whitespace-nowrap cursor-pointer"
              >
                <span>{t(language, 'navFinance')}</span>
                <ArrowRight className="w-3.5 h-3.5" />
              </button>
            )}
          </div>
        </div>
      )}

      {/* Phase 4 Warranty Expiries & Service Due Strip */}
      {supabaseMode &&
        warrantyAlerts &&
        (warrantyAlerts.expiringWarranties.length > 0 || warrantyAlerts.serviceDueUnits.length > 0) && (
          <div className="bg-white border border-neutral-200 rounded-xl p-4 flex flex-wrap items-center justify-between gap-4">
            <div className="flex flex-wrap items-center gap-6 text-xs">
              <div className="font-bold text-[#0B0C0E]">{t(language, 'warrantyServiceAlertsTitle')}</div>
              <div>
                <span className="text-neutral-500">{t(language, 'expiring30DaysLabel')}:</span>{' '}
                <span className="font-mono font-bold text-red-700 tabular-nums">
                  {warrantyAlerts.expiringWarranties.filter((w) => w.bucket === '30_days').length}
                </span>
              </div>
              <div>
                <span className="text-neutral-500">{t(language, 'expiring60DaysLabel')}:</span>{' '}
                <span className="font-mono font-bold text-amber-700 tabular-nums">
                  {warrantyAlerts.expiringWarranties.filter((w) => w.bucket === '60_days').length}
                </span>
              </div>
              <div>
                <span className="text-neutral-500">{t(language, 'serviceDueUnitsLabel')}:</span>{' '}
                <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                  {warrantyAlerts.serviceDueUnits.length}
                </span>
              </div>
            </div>
            <button
              type="button"
              onClick={() => onNavigate('warranty_service')}
              className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold hover:bg-neutral-800 whitespace-nowrap cursor-pointer"
            >
              <span>{t(language, 'navWarrantyService')}</span>
              <ArrowRight className="w-3.5 h-3.5" />
            </button>
          </div>
        )}

      {/* Phase 5 LC Expiry Alerts Strip (Strictly Finance Roles Only) */}
      {supabaseMode && canViewFinance && lcAlerts.length > 0 && (
        <div className="bg-amber-50 border border-amber-300 rounded-xl p-4 flex flex-wrap items-center justify-between gap-4">
          <div className="flex items-center gap-2.5 text-xs text-amber-950 font-semibold">
            <AlertTriangle className="w-4 h-4 text-amber-700 shrink-0" />
            <span>
              {t(language, 'lcExpiryAlertsBanner')}:{' '}
              <span className="font-mono font-bold tabular-nums">{lcAlerts.length}</span> (
              {lcAlerts
                .slice(0, 3)
                .map((lc) => `${lc.lcNumber} (${lc.daysUntilExpiry}d)`)
                .join(', ')}
              )
            </span>
          </div>
          <button
            type="button"
            onClick={() => onNavigate('phase2_imports')}
            className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold hover:bg-neutral-800 whitespace-nowrap cursor-pointer"
          >
            <span>{t(language, 'tabLettersOfCredit')}</span>
            <ArrowRight className="w-3.5 h-3.5" />
          </button>
        </div>
      )}

      {/* 2-Column Breakdown + Alerts */}
      <div className="grid grid-cols-1 lg:grid-cols-12 gap-6 items-stretch">
        {/* Warehouse & Category Charts */}
        <div className="lg:col-span-7 bg-white border border-neutral-200 rounded-xl p-6 space-y-6">
          <div>
            <div className="flex items-center justify-between mb-4">
              <h2 className="font-display text-base font-bold text-[#0B0C0E]">
                {t(language, 'warehouseBreakdownTitle')}
              </h2>
              <Warehouse className="w-4 h-4 text-neutral-400" />
            </div>
            <div className="space-y-3.5">
              {metrics.warehouseBreakdown.map((item) => {
                const ratio = canViewPurchaseCosts
                  ? item.valueEtb / maxWarehouseValue
                  : item.units / maxWarehouseUnits;
                const widthPct = item.units === 0 ? 0 : Math.max(4, Math.round(ratio * 100));
                return (
                  <div key={item.warehouse} className="space-y-1.5">
                    <div className="flex items-center justify-between text-xs">
                      <span className="font-medium text-[#0B0C0E] truncate pr-4">
                        {item.warehouse}
                      </span>
                      <span className="font-mono text-neutral-600 whitespace-nowrap tabular-nums">
                        {formatInteger(item.units)} units
                        {canViewPurchaseCosts ? ` · ${formatEtb(item.valueEtb)}` : ''}
                      </span>
                    </div>
                    <div className="h-2 bg-neutral-100 rounded-sm overflow-hidden">
                      <div
                        className="h-full bg-[#0B0C0E]"
                        style={{ width: `${widthPct}%` }}
                      />
                    </div>
                  </div>
                );
              })}
            </div>
          </div>

          <div className="pt-5 border-t border-neutral-200">
            <h3 className="font-display text-sm font-bold text-[#0B0C0E] mb-3">
              {canViewPurchaseCosts
                ? t(language, 'categoryBreakdownTitle')
                : t(language, 'categoryUnitsBreakdownTitle')}
            </h3>
            <div className="space-y-3">
              {metrics.categoryBreakdown.map((cat) => {
                const ratio = canViewPurchaseCosts
                  ? cat.valueEtb / maxCategoryValue
                  : cat.units / maxCategoryUnits;
                const widthPct = cat.units === 0 ? 0 : Math.max(4, Math.round(ratio * 100));
                return (
                  <div key={cat.category} className="space-y-1">
                    <div className="flex items-center justify-between text-xs">
                      <span className="text-neutral-700 font-medium">{cat.category}</span>
                      <span className="font-mono text-neutral-600 tabular-nums">
                        {formatInteger(cat.units)} units
                      </span>
                    </div>
                    <div className="h-2 bg-neutral-100 rounded-sm overflow-hidden">
                      <div
                        className="h-full bg-[#FACC15]"
                        style={{ width: `${widthPct}%` }}
                      />
                    </div>
                  </div>
                );
              })}
            </div>
          </div>
        </div>

        {/* Low Stock Alerts */}
        <div className="lg:col-span-5 bg-white border border-neutral-200 rounded-xl p-6 flex flex-col">
          <div className="flex items-center justify-between mb-4">
            <h2 className="font-display text-base font-bold text-[#0B0C0E]">
              {t(language, 'lowStockAlertsTitle')}
            </h2>
            <AlertTriangle className="w-4 h-4 text-amber-600" />
          </div>

          {metrics.lowStockProducts.length === 0 ? (
            <p className="text-sm text-neutral-600 my-auto">{t(language, 'noLowStock')}</p>
          ) : (
            <div className="divide-y divide-neutral-100 flex-1">
              {metrics.lowStockProducts.slice(0, 6).map((item) => {
                const available = Math.max(0, item.quantityOnHand - item.quantityReserved);
                return (
                  <div
                    key={item.id}
                    className="py-3 flex items-center justify-between gap-3 first:pt-0 last:pb-0"
                  >
                    <div className="min-w-0">
                      <p className="text-sm font-semibold text-[#0B0C0E] truncate">{item.name}</p>
                      <p className="text-xs text-neutral-500 truncate mt-0.5">
                        {item.modelNumber} · {item.warehouseLocation}
                      </p>
                    </div>
                    <div className="flex items-center gap-3 shrink-0">
                      <div className="text-right">
                        <p
                          className={`text-xs font-mono font-bold tabular-nums ${
                            available === 0 ? 'text-red-700' : 'text-amber-700'
                          }`}
                        >
                          {available} / {item.minStockLevel} min
                        </p>
                        <p className="text-[11px] text-neutral-500">
                          {translateEnumLabel(language, item.stockStatus)}
                        </p>
                      </div>
                      {canRegisterProduct && (
                        <button
                          type="button"
                          onClick={() => onQuickStockAction(item)}
                          aria-label={`Restock ${item.modelNumber}`}
                          className="px-2.5 py-1.5 rounded-md bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] cursor-pointer"
                        >
                          +
                        </button>
                      )}
                    </div>
                  </div>
                );
              })}
            </div>
          )}
        </div>
      </div>

      {/* Recent Stock Activity Table */}
      <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
        <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between">
          <h2 className="font-display text-base font-bold text-[#0B0C0E]">
            {t(language, 'recentMovementsTitle')}
          </h2>
          <button
            type="button"
            onClick={() => onNavigate('movements')}
            className="text-xs font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
          >
            {t(language, 'navMovements')}
          </button>
        </div>

        {recentMovements.length === 0 ? (
          <div className="p-6 text-sm text-neutral-500">{t(language, 'noMovementsYet')}</div>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-left border-collapse">
              <thead>
                <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                  <th className="py-2.5 px-4">{t(language, 'colType')}</th>
                  <th className="py-2.5 px-4">{t(language, 'colProduct')}</th>
                  <th className="py-2.5 px-4">{t(language, 'colRoute')}</th>
                  <th className="py-2.5 px-4 text-right">{t(language, 'colDelta')}</th>
                  <th className="py-2.5 px-4">{t(language, 'colReason')}</th>
                  <th className="py-2.5 px-4">{t(language, 'colUser')}</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-100 text-xs">
                {recentMovements.map((m) => (
                  <tr key={m.id} className="hover:bg-neutral-50">
                    <td className="py-2.5 px-4 font-semibold text-[#0B0C0E] whitespace-nowrap">
                      {translateEnumLabel(language, m.movementType)}
                    </td>
                    <td className="py-2.5 px-4 text-[#0B0C0E]">
                      <div className="font-medium">{m.productName}</div>
                      {m.serialNumber && (
                        <div className="font-mono text-[11px] text-neutral-500">
                          {m.serialNumber}
                        </div>
                      )}
                    </td>
                    <td className="py-2.5 px-4 text-neutral-600 whitespace-nowrap">
                      {m.fromLocation} → {m.toLocation}
                    </td>
                    <td className="py-2.5 px-4 text-right font-mono font-semibold tabular-nums">
                      {m.quantityDelta > 0 ? `+${m.quantityDelta}` : m.quantityDelta}
                    </td>
                    <td className="py-2.5 px-4 text-neutral-600 max-w-xs truncate">{m.reason}</td>
                    <td className="py-2.5 px-4 text-neutral-500 whitespace-nowrap">
                      {m.performedByEmail}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>

      {/* Recent Sales Invoices with Seller Attribution */}
      {canViewSales && recentSales.length > 0 && (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
          <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between">
            <h2 className="font-display text-base font-bold text-[#0B0C0E]">
              {t(language, 'recentSalesTitle')}
            </h2>
            <button
              type="button"
              onClick={() => onNavigate('phase3_sales')}
              className="text-xs font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
            >
              {t(language, 'navSales')}
            </button>
          </div>
          <div className="overflow-x-auto">
            <table className="w-full text-left border-collapse">
              <thead>
                <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                  <th className="py-2.5 px-4">{t(language, 'colDocNumber')}</th>
                  <th className="py-2.5 px-4">{t(language, 'colCustomer')}</th>
                  <th className="py-2.5 px-4">{t(language, 'colSoldBy')}</th>
                  <th className="py-2.5 px-4 text-right">{t(language, 'colTotalEtb')}</th>
                  <th className="py-2.5 px-4">{t(language, 'colStatus')}</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-100 text-xs">
                {recentSales.map((inv) => (
                  <tr key={inv.id} className="hover:bg-neutral-50">
                    <td className="py-2.5 px-4 font-mono font-bold text-[#0B0C0E] whitespace-nowrap">
                      {inv.documentNumber}
                    </td>
                    <td className="py-2.5 px-4 font-medium text-[#0B0C0E]">{inv.customerName}</td>
                    <td className="py-2.5 px-4 text-neutral-700">
                      <div className="font-semibold text-[#0B0C0E]">{inv.soldByName}</div>
                      <div className="text-neutral-500 text-[11px]">{inv.soldByEmail}</div>
                    </td>
                    <td className="py-2.5 px-4 text-right font-mono font-semibold tabular-nums whitespace-nowrap">
                      {formatEtb(inv.totalAmountEtb)}
                    </td>
                    <td className="py-2.5 px-4 font-semibold whitespace-nowrap">
                      {translateEnumLabel(language, inv.paymentStatus)}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      )}
    </div>
  );
}
