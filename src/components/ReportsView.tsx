import { useEffect, useMemo, useRef, useState, type ChangeEvent } from 'react';
import { AlertTriangle, Building2, CheckCircle2, Download, HardDrive, Printer, Upload } from 'lucide-react';
import { CompanyProfile, InventoryValuationReport, Language, Product, StockMovement } from '../types/erp';
import {
  computeDashboardMetrics,
  formatEtb,
  formatInteger,
  getAvailableQuantity,
  getPowerUnitLabel,
  movementsToCsv,
  productsToCsv,
} from '../utils/inventoryLogic';
import { t, translateEnumLabel } from '../i18n/translations';
import { RolePermissions } from '../utils/rbac';
import { getInventoryValuationReportSupabase } from '../services/supabasePhase5';
import { BrandLogo } from './BrandLogo';
import { useScrollToFeedback } from '../utils/scrollFeedback';

interface ReportsViewProps {
  language: Language;
  company: CompanyProfile;
  products: Product[];
  movements: StockMovement[];
  permissions: RolePermissions;
  supabaseMode?: boolean;
  isLocalMode?: boolean;
  onExportLocalBackup?: () => void;
  onImportLocalBackup?: (rawJson: string) => Promise<boolean>;
}

function downloadCsv(filename: string, csvContent: string) {
  const blob = new Blob([csvContent], { type: 'text/csv;charset=utf-8;' });
  const url = URL.createObjectURL(blob);
  const link = document.createElement('a');
  link.href = url;
  link.download = filename;
  document.body.appendChild(link);
  link.click();
  document.body.removeChild(link);
  URL.revokeObjectURL(url);
}

export function ReportsView({
  language,
  company,
  products,
  movements,
  permissions,
  supabaseMode = false,
  isLocalMode = false,
  onExportLocalBackup,
  onImportLocalBackup,
}: ReportsViewProps) {
  const [warehouseFilter, setWarehouseFilter] = useState('all');
  const [backupNotice, setBackupNotice] = useState<string | null>(null);
  const [backupError, setBackupError] = useState<string | null>(null);
  const feedbackRef = useScrollToFeedback<HTMLDivElement>(backupNotice, backupError);
  const [valuationReport, setValuationReport] = useState<InventoryValuationReport | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    if (!supabaseMode || !permissions.canViewFinance || !permissions.canViewPurchaseCosts) {
      setValuationReport(null);
      return;
    }
    let active = true;
    getInventoryValuationReportSupabase()
      .then((res) => {
        if (active) setValuationReport(res);
      })
      .catch(() => {
        if (active) setValuationReport(null);
      });
    return () => {
      active = false;
    };
  }, [supabaseMode, permissions.canViewFinance, permissions.canViewPurchaseCosts, products]);
  const companySlug = (company.companyName || 'beu-erp')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/^-|-$/g, '') || 'beu-erp';

  const handleRestoreFile = async (e: ChangeEvent<HTMLInputElement>) => {
    const file = e.target.files?.[0];
    e.target.value = '';
    if (!file || !onImportLocalBackup) return;
    setBackupNotice(null);
    setBackupError(null);
    try {
      const text = await file.text();
      const ok = await onImportLocalBackup(text);
      if (ok) {
        setBackupNotice(t(language, 'backupRestoredSuccess'));
      } else {
        setBackupError(t(language, 'errBackupInvalid'));
      }
    } catch {
      setBackupError(t(language, 'errBackupInvalid'));
    }
  };

  const warehouses = useMemo(
    () => Array.from(new Set(products.map((p) => p.warehouseLocation))).sort(),
    [products],
  );

  const filteredProducts = useMemo(() => {
    if (warehouseFilter === 'all') return products;
    return products.filter((p) => p.warehouseLocation === warehouseFilter);
  }, [products, warehouseFilter]);

  const summary = useMemo(
    () => computeDashboardMetrics(filteredProducts, [], permissions.canViewPurchaseCosts),
    [filteredProducts, permissions.canViewPurchaseCosts],
  );

  const estimatedMargin = permissions.canViewPurchaseCosts
    ? summary.totalRetailValueEtb - summary.totalInventoryValueEtb
    : 0;

  return (
    <div className="space-y-6">
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4">
        <div>
          <h1 className="font-display text-2xl font-bold text-[#0B0C0E]">
            {t(language, 'reportsTitle')}
          </h1>
          <p className="text-sm text-neutral-600 mt-1">{t(language, 'reportsSubtitle')}</p>
        </div>

        <div className="flex flex-wrap items-center gap-2 no-print">
          {permissions.canExportReports ? (
            <>
              <button
                type="button"
                onClick={() =>
                  downloadCsv(
                    `${companySlug}-inventory-valuation.csv`,
                    productsToCsv(filteredProducts, permissions.canViewPurchaseCosts, company.companyName),
                  )
                }
                className="inline-flex items-center gap-2 px-3.5 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] cursor-pointer"
              >
                <Download className="w-3.5 h-3.5" />
                <span>{t(language, 'exportProductsCsv')}</span>
              </button>
              <button
                type="button"
                onClick={() =>
                  downloadCsv(`${companySlug}-stock-movements.csv`, movementsToCsv(movements))
                }
                className="inline-flex items-center gap-2 px-3.5 py-2 rounded-lg border border-neutral-300 bg-white text-[#0B0C0E] text-xs font-semibold hover:bg-neutral-50 cursor-pointer"
              >
                <Download className="w-3.5 h-3.5" />
                <span>{t(language, 'exportMovementsCsv')}</span>
              </button>
              <button
                type="button"
                onClick={() => window.print()}
                className="inline-flex items-center gap-2 px-3.5 py-2 rounded-lg bg-[#0B0C0E] text-white text-xs font-semibold hover:bg-neutral-800 cursor-pointer"
              >
                <Printer className="w-3.5 h-3.5" />
                <span>{t(language, 'printReport')}</span>
              </button>
            </>
          ) : (
            <p className="text-xs text-neutral-500">{t(language, 'permissionDeniedNote')}</p>
          )}
        </div>
      </div>

      {/* Company Header Banner (screen, printable report & invoice-ready header) */}
      <div className="bg-white border border-neutral-200 rounded-xl p-5 flex flex-col sm:flex-row sm:items-center justify-between gap-4">
        <div className="flex items-start gap-3">
          <div className="w-11 h-11 rounded-lg bg-[#0B0C0E] text-[#FACC15] flex items-center justify-center shrink-0 overflow-hidden border border-neutral-200">
            {company.isConfigured && company.logoUrl ? (
              <img
                src={company.logoUrl}
                alt={company.companyName}
                className="w-full h-full object-contain bg-white"
              />
            ) : (
              <Building2 className="w-5 h-5" />
            )}
          </div>
          <div>
            <h2 className="font-display text-base font-bold text-[#0B0C0E]">
              {company.isConfigured ? company.companyName : t(language, 'brandName')}
            </h2>
            {company.businessSubtitle && (
              <p className="text-xs text-neutral-600">{company.businessSubtitle}</p>
            )}
            {(company.registrationNumber ||
              company.companyEmail ||
              company.phone ||
              company.address) && (
              <p className="text-[11px] text-neutral-500 mt-1">
                {[
                  company.registrationNumber,
                  company.companyEmail,
                  company.phone,
                  company.address,
                ]
                  .filter(Boolean)
                  .join(' · ')}
              </p>
            )}
          </div>
        </div>
        <div className="flex items-center justify-between sm:justify-end gap-3 shrink-0">
          <BrandLogo size="compact" surface="light" />
          <div className="text-xs text-neutral-500 font-mono tabular-nums sm:text-right">
            {new Date().toLocaleDateString()}
          </div>
        </div>
      </div>

      {isLocalMode && (onExportLocalBackup || onImportLocalBackup) && (
        <div className="bg-white border border-neutral-200 rounded-xl p-4 flex flex-col sm:flex-row sm:items-center justify-between gap-3 no-print">
          <div className="flex items-center gap-2.5 text-xs text-neutral-700">
            <HardDrive className="w-4 h-4 text-[#CA8A04] shrink-0" />
            <span>{t(language, 'localOfflineModeHint')}</span>
          </div>
          <div className="flex flex-wrap items-center gap-2 shrink-0">
            {onExportLocalBackup && (
              <button
                type="button"
                onClick={onExportLocalBackup}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
              >
                <Download className="w-3.5 h-3.5" />
                <span>{t(language, 'exportBackupBtn')}</span>
              </button>
            )}
            {onImportLocalBackup && (
              <>
                <input
                  ref={fileInputRef}
                  type="file"
                  accept="application/json,.json"
                  onChange={handleRestoreFile}
                  className="hidden"
                />
                <button
                  type="button"
                  onClick={() => fileInputRef.current?.click()}
                  className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg border border-neutral-300 bg-white text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
                >
                  <Upload className="w-3.5 h-3.5" />
                  <span>{t(language, 'importBackupBtn')}</span>
                </button>
              </>
            )}
          </div>
        </div>
      )}

      {backupNotice && (
        <div
          ref={feedbackRef}
          role="status"
          className="p-3.5 rounded-lg border border-emerald-200 bg-emerald-50 text-xs text-emerald-900 flex items-center gap-2 no-print"
        >
          <CheckCircle2 className="w-4 h-4 text-emerald-700 shrink-0" />
          <span>{backupNotice}</span>
        </div>
      )}

      {backupError && (
        <div
          ref={feedbackRef}
          role="alert"
          className="p-3.5 rounded-lg border border-red-200 bg-red-50 text-xs text-red-800 no-print"
        >
          {backupError}
        </div>
      )}

      {/* Filter */}
      <div className="bg-white border border-neutral-200 rounded-xl p-4 flex items-center justify-between gap-4 no-print">
        <label htmlFor="report-wh" className="text-xs font-semibold text-[#0B0C0E]">
          {t(language, 'colWarehouse')}
        </label>
        <select
          id="report-wh"
          value={warehouseFilter}
          onChange={(e) => setWarehouseFilter(e.target.value)}
          className="px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white focus:outline-none focus:ring-2 focus:ring-[#FACC15]"
        >
          <option value="all">{t(language, 'allWarehouses')}</option>
          {warehouses.map((w) => (
            <option key={w} value={w}>
              {w}
            </option>
          ))}
        </select>
      </div>

      {/* Server Inventory Valuation GL 1400 Verification (Finance Roles in Cloud Mode) */}
      {supabaseMode && permissions.canViewFinance && permissions.canViewPurchaseCosts && valuationReport && (
        <div
          className={`rounded-xl border p-4 space-y-3 ${
            valuationReport.hasVariance
              ? 'bg-red-50 border-red-300 text-red-900'
              : 'bg-emerald-50 border-emerald-200 text-emerald-900'
          }`}
        >
          <div className="flex flex-wrap items-center justify-between gap-2">
            <div className="flex items-center gap-2 text-xs font-bold">
              {valuationReport.hasVariance ? (
                <AlertTriangle className="w-4 h-4 text-red-700" />
              ) : (
                <CheckCircle2 className="w-4 h-4 text-emerald-700" />
              )}
              <span>
                {t(language, 'inventoryValuationLabel')} · {t(language, 'glInventory1400Label')}:{' '}
                {formatEtb(valuationReport.glInventoryEtb)} vs {t(language, 'subledgerValuationLabel')}:{' '}
                {formatEtb(valuationReport.subledgerTotalEtb)}
              </span>
            </div>
            <span className="font-mono text-xs font-bold">
              {t(language, 'varianceLabel')}: {formatEtb(valuationReport.varianceEtb)}
            </span>
          </div>
        </div>
      )}

      {/* Valuation Summary Cards */}
      <div className="grid grid-cols-1 sm:grid-cols-3 gap-4">
        {permissions.canViewPurchaseCosts && (
          <div className="bg-white border border-neutral-200 rounded-xl p-5">
            <p className="text-xs font-medium text-neutral-500">{t(language, 'reportTotalCost')}</p>
            <p className="font-mono text-2xl font-bold text-[#0B0C0E] mt-2 tabular-nums">
              {formatEtb(
                supabaseMode && permissions.canViewFinance && valuationReport && warehouseFilter === 'all'
                  ? valuationReport.subledgerTotalEtb
                  : summary.totalInventoryValueEtb,
              )}
            </p>
          </div>
        )}
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'reportTotalRetail')}</p>
          <p className="font-mono text-2xl font-bold text-[#0B0C0E] mt-2 tabular-nums">
            {formatEtb(summary.totalRetailValueEtb)}
          </p>
        </div>
        {permissions.canViewPurchaseCosts && (
          <div className="bg-white border border-neutral-200 rounded-xl p-5">
            <p className="text-xs font-medium text-neutral-500">
              {t(language, 'reportEstimatedMargin')}
            </p>
            <p className="font-mono text-2xl font-bold text-emerald-700 mt-2 tabular-nums">
              {formatEtb(estimatedMargin)}
            </p>
          </div>
        )}
      </div>

      {/* Valuation Table */}
      <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
        <div className="overflow-x-auto">
          <table className="w-full text-left border-collapse">
            <thead>
              <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                <th className="py-3 px-4">{t(language, 'colProduct')}</th>
                <th className="py-3 px-4">{t(language, 'colWarehouse')}</th>
                <th className="py-3 px-4 text-right">{t(language, 'colOnHand')}</th>
                <th className="py-3 px-4 text-right">{t(language, 'colAvailable')}</th>
                {permissions.canViewPurchaseCosts && (
                  <th className="py-3 px-4 text-right">{t(language, 'reportTotalCost')}</th>
                )}
                <th className="py-3 px-4 text-right">{t(language, 'reportTotalRetail')}</th>
                <th className="py-3 px-4">{t(language, 'colStatus')}</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-neutral-100 text-xs">
              {filteredProducts.map((p) => (
                <tr key={p.id}>
                  <td className="py-3 px-4">
                    <div className="font-semibold text-[#0B0C0E]">{p.name}</div>
                    <div className="font-mono text-[11px] text-neutral-500">
                      {p.modelNumber} · {p.powerKva} {getPowerUnitLabel(p)}
                    </div>
                  </td>
                  <td className="py-3 px-4 text-neutral-600">{p.warehouseLocation}</td>
                  <td className="py-3 px-4 text-right font-mono tabular-nums">
                    {formatInteger(p.quantityOnHand)}
                  </td>
                  <td className="py-3 px-4 text-right font-mono tabular-nums">
                    {formatInteger(getAvailableQuantity(p.quantityOnHand, p.quantityReserved))}
                  </td>
                  {permissions.canViewPurchaseCosts && (
                    <td className="py-3 px-4 text-right font-mono tabular-nums whitespace-nowrap">
                      {formatEtb(p.quantityOnHand * p.purchaseCostEtb)}
                    </td>
                  )}
                  <td className="py-3 px-4 text-right font-mono font-semibold tabular-nums whitespace-nowrap">
                    {formatEtb(p.quantityOnHand * p.sellingPriceEtb)}
                  </td>
                  <td className="py-3 px-4 whitespace-nowrap font-medium">
                    {translateEnumLabel(language, p.stockStatus)}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </div>
    </div>
  );
}
