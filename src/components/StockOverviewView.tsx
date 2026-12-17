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
import { computeDashboardMetrics, formatEtb, formatInteger } from '../utils/inventoryLogic';
import { t, translateEnumLabel } from '../i18n/translations';

interface StockOverviewViewProps {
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
  canViewMovements?: boolean;
  supabaseMode?: boolean;
  seeding: boolean;
  onSeedCatalog: () => void;
  canSeedSampleCompany?: boolean;
  sampleNotice?: string | null;
  sampleError?: string | null;
  onSeedSampleCompany?: () => void;
  onOpenRegisterProduct: () => void;
  onQuickStockAction: (product: Product) => void;
  onNavigate: (view: ActiveView) => void;
}

export function StockOverviewView({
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
  canViewMovements = true,
  supabaseMode = false,
  seeding,
  onSeedCatalog,
  canSeedSampleCompany = false,
  sampleNotice = null,
  sampleError = null,
  onSeedSampleCompany,
  onOpenRegisterProduct,
  onQuickStockAction,
  onNavigate,
}: StockOverviewViewProps) {
  const metrics = computeDashboardMetrics(products, serialUnits, canViewPurchaseCosts);
  const recentSales = sales.filter((s) => s.docType === 'Invoice').slice(0, 5);
  const activeShipmentsCount = importOrders.filter((o) => o.status !== 'Received').length;
  const maxWarehouseValue = Math.max(1, ...metrics.warehouseBreakdown.map((w) => w.valueEtb));
  const maxWarehouseUnits = Math.max(1, ...metrics.warehouseBreakdown.map((w) => w.units));
  const maxCategoryValue = Math.max(1, ...metrics.categoryBreakdown.map((c) => c.valueEtb));
  const maxCategoryUnits = Math.max(1, ...metrics.categoryBreakdown.map((c) => c.units));
  const recentMovements = movements.slice(0, 8);

  if (products.length === 0) {
    return (
      <div className="space-y-6">
        <div className="flex flex-wrap items-center justify-between gap-3">
          <div>
            <h1 className="font-display text-2xl font-bold text-[#0A0A0A]">
              {t(language, 'stockOverviewTitle')}
            </h1>
            <p className="text-sm text-neutral-600 mt-1">{t(language, 'stockOverviewSubtitle')}</p>
          </div>
          <button
            type="button"
            onClick={() => onNavigate('dashboard')}
            className="px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0A0A0A] hover:bg-neutral-50 cursor-pointer"
          >
            {t(language, 'backToDashboard')}
          </button>
        </div>

        {sampleNotice && (
          <div
            role="status"
            className="p-3.5 rounded-xl bg-emerald-50 border border-emerald-200 text-xs sm:text-sm text-emerald-900 font-medium"
          >
            {sampleNotice}
          </div>
        )}

        {sampleError && (
          <div
            role="alert"
            className="p-3.5 rounded-xl bg-red-50 border border-red-200 text-xs sm:text-sm text-red-900 font-medium"
          >
            {sampleError}
          </div>
        )}

        <div className="bg-white border border-neutral-200 rounded-xl p-8 sm:p-10 grid grid-cols-1 lg:grid-cols-12 gap-8 items-center">
          <div className="lg:col-span-7 space-y-4">
            <div className="w-10 h-1 bg-[#FFC800]" />
            <h2 className="font-display text-xl font-bold text-[#0A0A0A]">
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
                  className="inline-flex items-center gap-2 px-4 py-2.5 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-sm font-bold hover:bg-[#e6b400] transition-colors cursor-pointer"
                >
                  <PackagePlus className="w-4 h-4" />
                  <span>{t(language, 'registerProduct')}</span>
                </button>
                {!supabaseMode && (
                  <button
                    type="button"
                    onClick={onSeedCatalog}
                    disabled={seeding}
                    className="inline-flex items-center gap-2 px-4 py-2.5 rounded-lg border border-neutral-300 bg-white text-[#0A0A0A] text-sm font-semibold hover:bg-neutral-50 disabled:opacity-60 transition-colors cursor-pointer"
                  >
                    <Database className="w-4 h-4" />
                    <span>
                      {seeding ? t(language, 'loadingCatalog') : t(language, 'loadStarterCatalog')}
                    </span>
                  </button>
                )}
                {canSeedSampleCompany && onSeedSampleCompany && (
                  <button
                    type="button"
                    onClick={onSeedSampleCompany}
                    disabled={seeding}
                    className="inline-flex items-center gap-2 px-4 py-2.5 rounded-lg border border-neutral-300 bg-white text-[#0A0A0A] text-sm font-semibold hover:bg-neutral-50 disabled:opacity-60 transition-colors cursor-pointer"
                  >
                    <Database className="w-4 h-4" />
                    <span>
                      {seeding
                        ? t(language, 'loadingSampleCompany')
                        : t(language, 'loadSampleCompanyBtn')}
                    </span>
                  </button>
                )}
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
      {/* Header */}
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4">
        <div>
          <div className="flex items-center gap-2 mb-1">
            {company.isConfigured && company.logoUrl ? (
              <img
                src={company.logoUrl}
                alt={company.companyName}
                referrerPolicy="no-referrer"
                className="w-5 h-5 rounded object-contain border border-neutral-200 bg-white shrink-0"
              />
            ) : (
              <Building2 className="w-4 h-4 text-[#0A0A0A] shrink-0" />
            )}
            <span className="text-xs font-semibold text-neutral-600">
              {company.isConfigured ? company.companyName : t(language, 'brandName')}
            </span>
          </div>
          <h1 className="font-display text-2xl font-bold text-[#0A0A0A]">
            {t(language, 'stockOverviewTitle')}
          </h1>
          <p className="text-sm text-neutral-600 mt-1">{t(language, 'stockOverviewSubtitle')}</p>
        </div>
        <div className="flex flex-wrap items-center gap-2.5">
          {canRegisterProduct && (
            <button
              type="button"
              onClick={onOpenRegisterProduct}
              className="inline-flex items-center gap-2 px-4 py-2 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-xs font-bold hover:bg-[#e6b400] transition-colors cursor-pointer"
            >
              <PackagePlus className="w-3.5 h-3.5" />
              <span>{t(language, 'registerProduct')}</span>
            </button>
          )}
          <button
            type="button"
            onClick={() => onNavigate('inventory')}
            className="inline-flex items-center gap-1.5 px-3.5 py-2 rounded-lg bg-[#0A0A0A] text-white text-xs font-semibold hover:bg-neutral-800 transition-colors cursor-pointer"
          >
            <span>{t(language, 'navInventory')}</span>
            <ArrowRight className="w-3.5 h-3.5" />
          </button>
        </div>
      </div>

      {/* Operational KPI Grid */}
      <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-4 gap-4">
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiTotalUnits')}</p>
          <p className="font-mono text-3xl font-bold text-[#0A0A0A] mt-2 tabular-nums">
            {formatInteger(metrics.totalGeneratorsOnHand)}
          </p>
          <p className="text-xs text-neutral-600 mt-2 tabular-nums">
            {t(language, 'kpiAvailableUnits')}:{' '}
            <span className="font-semibold text-[#0A0A0A]">
              {formatInteger(metrics.totalAvailableGenerators)}
            </span>{' '}
            · {t(language, 'kpiReservedUnits')}:{' '}
            <span className="font-semibold text-[#0A0A0A]">
              {formatInteger(metrics.totalReservedGenerators)}
            </span>
          </p>
        </div>

        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">
            {canViewPurchaseCosts ? t(language, 'kpiInventoryValue') : t(language, 'kpiRetailValue')}
          </p>
          <p className="font-mono text-xl xl:text-[22px] font-bold text-[#0A0A0A] mt-2.5 tabular-nums whitespace-nowrap">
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
          <p className="font-mono text-3xl font-bold text-[#0A0A0A] mt-2 tabular-nums">
            {formatInteger(metrics.activeSkuCount)}
          </p>
          <p className="text-xs text-neutral-600 mt-2 tabular-nums">
            {t(language, 'navSerials')}:{' '}
            <span className="font-semibold text-[#0A0A0A]">
              {formatInteger(metrics.serializedUnitCount)}
            </span>
          </p>
        </div>

        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiLowStock')}</p>
          <p
            className={`font-mono text-3xl font-bold mt-2 tabular-nums ${
              metrics.lowStockProducts.length > 0 ? 'text-amber-700' : 'text-[#0A0A0A]'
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

      {/* Quick Commercial Strip */}
      {(canViewImports || canViewSales || canViewFinance) && (
        <div className="bg-[#0A0A0A] text-white rounded-xl p-5 flex flex-col lg:flex-row lg:items-center justify-between gap-4">
          <div className="grid grid-cols-2 sm:grid-cols-3 gap-4 flex-1">
            {canViewSales && (
              <div>
                <p className="text-[11px] font-medium text-neutral-400">
                  {t(language, 'kpiInvoicedRevenue')}
                </p>
                <p className="font-mono text-base font-bold text-[#FFC800] mt-1 tabular-nums whitespace-nowrap">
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
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-md bg-[#FFC800] hover:bg-[#e6b400] text-xs font-bold text-[#0A0A0A] whitespace-nowrap cursor-pointer"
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

      {/* Warranty Expiries & Service Due Strip */}
      {supabaseMode &&
        warrantyAlerts &&
        (warrantyAlerts.expiringWarranties.length > 0 || warrantyAlerts.serviceDueUnits.length > 0) && (
          <div className="bg-white border border-neutral-200 rounded-xl p-4 flex flex-wrap items-center justify-between gap-4">
            <div className="flex flex-wrap items-center gap-6 text-xs">
              <div className="font-bold text-[#0A0A0A]">{t(language, 'warrantyServiceAlertsTitle')}</div>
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
                <span className="font-mono font-bold text-[#0A0A0A] tabular-nums">
                  {warrantyAlerts.serviceDueUnits.length}
                </span>
              </div>
            </div>
            <button
              type="button"
              onClick={() => onNavigate('warranty_service')}
              className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg bg-[#0A0A0A] text-[#FFC800] text-xs font-bold hover:bg-neutral-800 whitespace-nowrap cursor-pointer"
            >
              <span>{t(language, 'navWarrantyService')}</span>
              <ArrowRight className="w-3.5 h-3.5" />
            </button>
          </div>
        )}

      {/* LC Expiry Alerts Strip */}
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
            className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg bg-[#0A0A0A] text-[#FFC800] text-xs font-bold hover:bg-neutral-800 whitespace-nowrap cursor-pointer"
          >
            <span>{t(language, 'tabLettersOfCredit')}</span>
            <ArrowRight className="w-3.5 h-3.5" />
          </button>
        </div>
      )}

      {/* Warehouse & Category Breakdowns + Low Stock */}
      <div className="grid grid-cols-1 lg:grid-cols-12 gap-6 items-stretch">
        <div className="lg:col-span-7 bg-white border border-neutral-200 rounded-xl p-6 space-y-6">
          <div>
            <div className="flex items-center justify-between mb-4">
              <h2 className="font-display text-base font-bold text-[#0A0A0A]">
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
                      <span className="font-medium text-[#0A0A0A] truncate pr-4">
                        {item.warehouse}
                      </span>
                      <span className="font-mono text-neutral-600 whitespace-nowrap tabular-nums">
                        {formatInteger(item.units)} units
                        {canViewPurchaseCosts ? ` · ${formatEtb(item.valueEtb)}` : ''}
                      </span>
                    </div>
                    <div className="h-2 bg-neutral-100 rounded-sm overflow-hidden">
                      <div className="h-full bg-[#0A0A0A]" style={{ width: `${widthPct}%` }} />
                    </div>
                  </div>
                );
              })}
            </div>
          </div>

          <div className="pt-5 border-t border-neutral-200">
            <h3 className="font-display text-sm font-bold text-[#0A0A0A] mb-3">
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
                      <div className="h-full bg-[#FFC800]" style={{ width: `${widthPct}%` }} />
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
            <h2 className="font-display text-base font-bold text-[#0A0A0A]">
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
                      <p className="text-sm font-semibold text-[#0A0A0A] truncate">{item.name}</p>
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
                          className="px-2.5 py-1.5 rounded-md bg-[#FFC800] text-[#0A0A0A] text-xs font-bold hover:bg-[#e6b400] cursor-pointer"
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

      {/* Recent Stock Movements */}
      {canViewMovements && (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
          <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between">
            <h2 className="font-display text-base font-bold text-[#0A0A0A]">
              {t(language, 'recentMovementsTitle')}
            </h2>
            <button
              type="button"
              onClick={() => onNavigate('movements')}
              className="text-xs font-semibold text-[#0A0A0A] hover:underline cursor-pointer"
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
                      <td className="py-2.5 px-4 font-semibold text-[#0A0A0A] whitespace-nowrap">
                        {translateEnumLabel(language, m.movementType)}
                      </td>
                      <td className="py-2.5 px-4 text-[#0A0A0A]">
                        <div className="font-medium">{m.productName}</div>
                        {m.serialNumber && (
                          <div className="font-mono text-[11px] text-neutral-500">{m.serialNumber}</div>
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
      )}

      {/* Recent Sales */}
      {canViewSales && recentSales.length > 0 && (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
          <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between">
            <h2 className="font-display text-base font-bold text-[#0A0A0A]">
              {t(language, 'recentSalesTitle')}
            </h2>
            <button
              type="button"
              onClick={() => onNavigate('phase3_sales')}
              className="text-xs font-semibold text-[#0A0A0A] hover:underline cursor-pointer"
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
                    <td className="py-2.5 px-4 font-mono font-bold text-[#0A0A0A] whitespace-nowrap">
                      {inv.documentNumber}
                    </td>
                    <td className="py-2.5 px-4 font-medium text-[#0A0A0A]">{inv.customerName}</td>
                    <td className="py-2.5 px-4 text-neutral-700">
                      <div className="font-semibold text-[#0A0A0A]">{inv.soldByName}</div>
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
