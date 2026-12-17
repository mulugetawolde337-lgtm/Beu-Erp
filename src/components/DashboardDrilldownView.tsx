import { useEffect, useState } from 'react';
import { ArrowLeft, Download } from 'lucide-react';
import {
  DashboardDrilldownMetric,
  DashboardDrilldownPayload,
  DashboardPeriod,
  ExpenseRecord,
  FinancialSummary,
  ImportOrder,
  Language,
  Product,
  SaleRecord,
} from '../types/erp';
import { t, TranslationKey } from '../i18n/translations';
import { formatExactEtb } from '../utils/dashboardFormatters';
import { fetchDashboardDrilldownSupabase } from '../services/supabaseDashboard';
import { buildLocalDashboardDrilldown } from '../utils/localDashboardEngine';
import { scrollToTop, useScrollToFeedback } from '../utils/scrollFeedback';

interface DashboardDrilldownViewProps {
  language: Language;
  metric: DashboardDrilldownMetric;
  period: DashboardPeriod;
  supabaseMode: boolean;
  products: Product[];
  sales: SaleRecord[];
  importOrders: ImportOrder[];
  expenses: ExpenseRecord[];
  financialSummary: FinancialSummary;
  onChangeMetric: (metric: DashboardDrilldownMetric) => void;
  onChangePeriod: (period: DashboardPeriod) => void;
  onBack: () => void;
}

const METRIC_OPTIONS: Array<{ id: DashboardDrilldownMetric; labelKey: TranslationKey }> = [
  { id: 'sales', labelKey: 'ownerKpiSales' },
  { id: 'profit', labelKey: 'ownerKpiProfit' },
  { id: 'gross_profit', labelKey: 'ownerKpiGrossProfit' },
  { id: 'receivables', labelKey: 'ownerKpiReceivables' },
  { id: 'cash_bank', labelKey: 'ownerKpiCashBank' },
  { id: 'payables', labelKey: 'ownerKpiPayables' },
];

const PERIOD_OPTIONS: Array<{ id: DashboardPeriod; labelKey: TranslationKey }> = [
  { id: 'today', labelKey: 'periodToday' },
  { id: 'week', labelKey: 'periodWeek' },
  { id: 'month', labelKey: 'periodMonth' },
  { id: 'year', labelKey: 'periodYear' },
];

function escapeCsvCell(value: string | number | boolean | null | undefined): string {
  const str = String(value ?? '');
  const safe = /^[=+\-@\t\r]/.test(str) ? `'${str}` : str;
  return `"${safe.replace(/"/g, '""')}"`;
}

export function DashboardDrilldownView({
  language,
  metric,
  period,
  supabaseMode,
  products,
  sales,
  importOrders,
  expenses,
  financialSummary,
  onChangeMetric,
  onChangePeriod,
  onBack,
}: DashboardDrilldownViewProps) {
  const [startDate, setStartDate] = useState('');
  const [endDate, setEndDate] = useState('');
  const [salesSubTab, setSalesSubTab] = useState<'customer' | 'product' | 'salesperson' | 'docs'>('customer');
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const errorRef = useScrollToFeedback<HTMLDivElement>(error);
  const [payload, setPayload] = useState<DashboardDrilldownPayload | null>(null);

  const loadDrilldown = async (overrideStart?: string, overrideEnd?: string) => {
    setError(null);
    const s = overrideStart ?? startDate;
    const e = overrideEnd ?? endDate;

    if (!supabaseMode) {
      setPayload(
        buildLocalDashboardDrilldown({
          metric,
          period,
          startDate: s || null,
          endDate: e || null,
          sales,
          products,
          importOrders,
          expenses,
          financialSummary,
        }),
      );
      return;
    }

    setLoading(true);
    try {
      const res = await fetchDashboardDrilldownSupabase({
        metric,
        period,
        startDate: s || null,
        endDate: e || null,
      });
      setPayload(res);
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Failed to load drilldown');
    } finally {
      setLoading(false);
    }
  };

  useEffect(() => {
    setStartDate('');
    setEndDate('');
    void loadDrilldown('', '');
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [metric, period, supabaseMode]);

  const handleExportCsv = () => {
    if (!payload) return;
    const rows: string[] = [];

    if (metric === 'sales' && salesSubTab === 'customer') {
      rows.push(['Customer', 'Invoices', 'Net Sales (ETB)'].map(escapeCsvCell).join(','));
      for (const r of payload.by_customer) {
        rows.push([r.customer_name, r.invoice_count, r.net_sales_etb].map(escapeCsvCell).join(','));
      }
    } else if (metric === 'sales' && salesSubTab === 'product') {
      rows.push(['Product', 'Model', 'Qty Sold', 'Net Sales (ETB)'].map(escapeCsvCell).join(','));
      for (const r of payload.by_product) {
        rows.push(
          [r.product_name, r.model_number, r.quantity_sold, r.net_sales_etb]
            .map(escapeCsvCell)
            .join(','),
        );
      }
    } else if (metric === 'sales' && salesSubTab === 'salesperson') {
      rows.push(['Salesperson', 'Invoices', 'Net Sales (ETB)'].map(escapeCsvCell).join(','));
      for (const r of payload.by_salesperson) {
        rows.push(
          [r.salesperson_name, r.invoice_count, r.net_sales_etb].map(escapeCsvCell).join(','),
        );
      }
    } else if ((metric === 'profit' || metric === 'gross_profit') && payload.accounts.length > 0) {
      rows.push(['Account Code', 'Account Name', 'Type', 'Amount (ETB)'].map(escapeCsvCell).join(','));
      for (const a of payload.accounts) {
        rows.push(
          [a.account_code, language === 'am' && a.account_name_am ? a.account_name_am : a.account_name, a.account_type, a.amount_etb]
            .map(escapeCsvCell)
            .join(','),
        );
      }
    } else {
      rows.push(
        ['Document', 'Type', 'Date', 'Party', 'Total (ETB)', 'Paid (ETB)', 'Balance Due (ETB)']
          .map(escapeCsvCell)
          .join(','),
      );
      for (const d of payload.documents) {
        rows.push(
          [
            d.doc_number,
            d.doc_type,
            d.doc_date,
            d.party_name,
            d.total_amount_etb ?? d.net_amount_etb ?? d.inflow_etb ?? 0,
            d.paid_amount_etb ?? d.outflow_etb ?? 0,
            d.balance_due_etb ?? 0,
          ]
            .map(escapeCsvCell)
            .join(','),
        );
      }
    }

    const blob = new Blob([rows.join('\n')], { type: 'text/csv;charset=utf-8;' });
    const url = URL.createObjectURL(blob);
    const link = document.createElement('a');
    link.href = url;
    link.download = `beu-erp-${metric}-${payload.start_date}-to-${payload.end_date}.csv`;
    link.click();
    URL.revokeObjectURL(url);
  };

  const currentMetricMeta = METRIC_OPTIONS.find((m) => m.id === metric) ?? METRIC_OPTIONS[0];
  const summary = payload?.summary ?? {};

  return (
    <div className="space-y-6">
      {/* Top Bar */}
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4">
        <div className="space-y-1">
          <button
            type="button"
            onClick={onBack}
            className="inline-flex items-center gap-1.5 text-xs font-bold text-[#0A0A0A] hover:underline cursor-pointer"
          >
            <ArrowLeft className="w-4 h-4" />
            <span>{t(language, 'backToDashboard')}</span>
          </button>
          <h1 className="font-display text-2xl font-bold text-[#0A0A0A]">
            {t(language, currentMetricMeta.labelKey)}
          </h1>
          <p className="text-sm text-neutral-600">{t(language, 'drilldownSubtitle')}</p>
        </div>

        <button
          type="button"
          onClick={handleExportCsv}
          disabled={!payload}
          className="inline-flex items-center justify-center gap-2 min-h-[42px] px-4 py-2 rounded-lg bg-[#0A0A0A] text-[#FFC800] text-xs font-bold hover:bg-neutral-800 disabled:opacity-50 cursor-pointer self-start sm:self-auto"
        >
          <Download className="w-4 h-4" />
          <span>{t(language, 'exportCsvBtn')}</span>
        </button>
      </div>

      {/* Metric Switcher & Period + Date Controls */}
      <div className="bg-white border border-neutral-200 rounded-xl p-4 space-y-4">
        <div className="flex flex-wrap gap-2">
          {METRIC_OPTIONS.map((opt) => {
            const active = opt.id === metric;
            return (
              <button
                key={opt.id}
                type="button"
                onClick={() => {
                  onChangeMetric(opt.id);
                  scrollToTop();
                }}
                className={`min-h-[38px] px-3.5 py-1.5 rounded-lg text-xs font-bold transition-colors cursor-pointer ${
                  active
                    ? 'bg-[#FFC800] text-[#0A0A0A]'
                    : 'bg-neutral-100 text-neutral-700 hover:bg-neutral-200'
                }`}
              >
                {t(language, opt.labelKey)}
              </button>
            );
          })}
        </div>

        <div className="flex flex-col lg:flex-row lg:items-end justify-between gap-4 pt-3 border-t border-neutral-200">
          <div className="inline-flex flex-wrap gap-1.5">
            {PERIOD_OPTIONS.map((p) => {
              const active = p.id === period;
              return (
                <button
                  key={p.id}
                  type="button"
                  onClick={() => onChangePeriod(p.id)}
                  className={`min-h-[38px] px-3 py-1.5 rounded-lg text-xs font-semibold transition-colors cursor-pointer ${
                    active
                      ? 'bg-[#0A0A0A] text-white'
                      : 'border border-neutral-300 bg-white text-neutral-700 hover:bg-neutral-50'
                  }`}
                >
                  {t(language, p.labelKey)}
                </button>
              );
            })}
          </div>

          <form
            onSubmit={(e) => {
              e.preventDefault();
              void loadDrilldown();
            }}
            className="flex flex-wrap items-end gap-2.5"
          >
            <div>
              <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
                {t(language, 'startDateLabel')}
              </label>
              <input
                type="date"
                value={startDate || payload?.start_date || ''}
                onChange={(e) => setStartDate(e.target.value)}
                className="min-h-[38px] px-3 py-1.5 border border-neutral-300 rounded-lg text-xs bg-white text-[#0A0A0A]"
              />
            </div>
            <div>
              <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
                {t(language, 'endDateLabel')}
              </label>
              <input
                type="date"
                value={endDate || payload?.end_date || ''}
                onChange={(e) => setEndDate(e.target.value)}
                className="min-h-[38px] px-3 py-1.5 border border-neutral-300 rounded-lg text-xs bg-white text-[#0A0A0A]"
              />
            </div>
            <button
              type="submit"
              className="min-h-[38px] px-4 py-1.5 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-xs font-bold hover:bg-[#e6b400] cursor-pointer"
            >
              {t(language, 'applyDatesBtn')}
            </button>
          </form>
        </div>
      </div>

      {error && (
        <div ref={errorRef} role="alert" className="p-4 rounded-xl border border-red-300 bg-red-50 text-sm text-red-900">
          {error}
        </div>
      )}

      {loading && !payload ? (
        <div className="h-48 bg-white border border-neutral-200 rounded-xl animate-pulse" />
      ) : (
        payload && (
          <div className="space-y-6">
            {/* Summary Strip */}
            {(metric === 'profit' || metric === 'gross_profit') && (
              <div className="grid grid-cols-2 lg:grid-cols-5 gap-3.5">
                {[
                  { key: 'ownerKpiSales', val: summary.net_sales_etb ?? 0 },
                  { key: 'summaryCogs', val: summary.cogs_etb ?? 0 },
                  { key: 'summaryGrossProfit', val: summary.gross_profit_etb ?? 0 },
                  { key: 'summaryOpExpenses', val: summary.operating_expenses_etb ?? 0 },
                  { key: 'summaryNetProfit', val: summary.net_profit_etb ?? 0 },
                ].map((item) => (
                  <div key={item.key} className="bg-white border border-neutral-200 rounded-xl p-4">
                    <p className="text-xs text-neutral-600">{t(language, item.key as TranslationKey)}</p>
                    <p
                      className={`mt-1.5 font-mono text-base font-bold tabular-nums ${
                        item.val < 0 ? 'text-red-700' : 'text-[#0A0A0A]'
                      }`}
                    >
                      {formatExactEtb(item.val, language)}
                    </p>
                  </div>
                ))}
              </div>
            )}

            {metric === 'receivables' && (
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                <div className="bg-white border border-neutral-200 rounded-xl p-4">
                  <p className="text-xs text-neutral-600">{t(language, 'summaryGlAr')}</p>
                  <p className="mt-1.5 font-mono text-xl font-bold text-[#0A0A0A] tabular-nums">
                    {formatExactEtb(summary.gl_ar_etb ?? 0, language)}
                  </p>
                </div>
                <div className="bg-white border border-neutral-200 rounded-xl p-4">
                  <p className="text-xs text-neutral-600">{t(language, 'summaryOverdue')}</p>
                  <p className="mt-1.5 font-mono text-xl font-bold text-red-700 tabular-nums">
                    {formatExactEtb(summary.overdue_etb ?? 0, language)}
                  </p>
                </div>
              </div>
            )}

            {metric === 'cash_bank' && (
              <div className="grid grid-cols-1 sm:grid-cols-3 gap-4">
                <div className="bg-white border border-neutral-200 rounded-xl p-4">
                  <p className="text-xs text-neutral-600">{t(language, 'summaryCash')}</p>
                  <p className="mt-1.5 font-mono text-xl font-bold text-[#0A0A0A] tabular-nums">
                    {formatExactEtb(summary.cash_etb ?? 0, language)}
                  </p>
                </div>
                <div className="bg-white border border-neutral-200 rounded-xl p-4">
                  <p className="text-xs text-neutral-600">{t(language, 'summaryBank')}</p>
                  <p className="mt-1.5 font-mono text-xl font-bold text-[#0A0A0A] tabular-nums">
                    {formatExactEtb(summary.bank_etb ?? 0, language)}
                  </p>
                </div>
                <div className="bg-white border border-neutral-200 rounded-xl p-4">
                  <p className="text-xs text-neutral-600">{t(language, 'summaryLcMargin')}</p>
                  <p className="mt-1.5 font-mono text-xl font-bold text-[#0A0A0A] tabular-nums">
                    {formatExactEtb(summary.lc_margin_etb ?? 0, language)}
                  </p>
                </div>
              </div>
            )}

            {metric === 'payables' && (
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                <div className="bg-white border border-neutral-200 rounded-xl p-4">
                  <p className="text-xs text-neutral-600">{t(language, 'summaryMerchandiseAp')}</p>
                  <p className="mt-1.5 font-mono text-xl font-bold text-[#0A0A0A] tabular-nums">
                    {formatExactEtb(summary.merchandise_ap_etb ?? 0, language)}
                  </p>
                </div>
                <div className="bg-white border border-neutral-200 rounded-xl p-4">
                  <p className="text-xs text-neutral-600">{t(language, 'summaryAccruedCosts')}</p>
                  <p className="mt-1.5 font-mono text-xl font-bold text-[#0A0A0A] tabular-nums">
                    {formatExactEtb(summary.accrued_costs_etb ?? 0, language)}
                  </p>
                </div>
              </div>
            )}

            {/* Sales Sub-tabs */}
            {metric === 'sales' && (
              <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
                <div className="px-4 py-3 border-b border-neutral-200 flex flex-wrap gap-2">
                  {[
                    { id: 'customer', key: 'tabByCustomer' },
                    { id: 'product', key: 'tabByProduct' },
                    { id: 'salesperson', key: 'tabBySalesperson' },
                    { id: 'docs', key: 'tabDocuments' },
                  ].map((tab) => (
                    <button
                      key={tab.id}
                      type="button"
                      onClick={() =>
                        setSalesSubTab(tab.id as 'customer' | 'product' | 'salesperson' | 'docs')
                      }
                      className={`px-3 py-1.5 rounded-lg text-xs font-bold cursor-pointer ${
                        salesSubTab === tab.id
                          ? 'bg-[#0A0A0A] text-[#FFC800]'
                          : 'bg-neutral-100 text-neutral-700 hover:bg-neutral-200'
                      }`}
                    >
                      {t(language, tab.key as TranslationKey)}
                    </button>
                  ))}
                </div>

                <div className="overflow-x-auto">
                  {salesSubTab === 'customer' && (
                    <table className="w-full text-left border-collapse text-xs sm:text-sm">
                      <thead>
                        <tr className="bg-neutral-50 border-b border-neutral-200 text-neutral-600">
                          <th className="py-3 px-4 font-semibold">{t(language, 'colCustomer')}</th>
                          <th className="py-3 px-4 font-semibold text-right">
                            {t(language, 'colInvoiceCount')}
                          </th>
                          <th className="py-3 px-4 font-semibold text-right">
                            {t(language, 'colNetSalesEtb')}
                          </th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100">
                        {payload.by_customer.length === 0 ? (
                          <tr>
                            <td colSpan={3} className="py-6 px-4 text-neutral-500">
                              {t(language, 'noDrilldownRows')}
                            </td>
                          </tr>
                        ) : (
                          payload.by_customer.map((r) => (
                            <tr key={r.customer_id} className="hover:bg-neutral-50">
                              <td className="py-3 px-4 font-semibold text-[#0A0A0A]">
                                {r.customer_name}
                              </td>
                              <td className="py-3 px-4 text-right font-mono tabular-nums">
                                {r.invoice_count}
                              </td>
                              <td className="py-3 px-4 text-right font-mono font-bold tabular-nums">
                                {formatExactEtb(r.net_sales_etb, language)}
                              </td>
                            </tr>
                          ))
                        )}
                      </tbody>
                    </table>
                  )}

                  {salesSubTab === 'product' && (
                    <table className="w-full text-left border-collapse text-xs sm:text-sm">
                      <thead>
                        <tr className="bg-neutral-50 border-b border-neutral-200 text-neutral-600">
                          <th className="py-3 px-4 font-semibold">{t(language, 'colProduct')}</th>
                          <th className="py-3 px-4 font-semibold text-right">
                            {t(language, 'colQtySold')}
                          </th>
                          <th className="py-3 px-4 font-semibold text-right">
                            {t(language, 'colNetSalesEtb')}
                          </th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100">
                        {payload.by_product.length === 0 ? (
                          <tr>
                            <td colSpan={3} className="py-6 px-4 text-neutral-500">
                              {t(language, 'noDrilldownRows')}
                            </td>
                          </tr>
                        ) : (
                          payload.by_product.map((r) => (
                            <tr key={r.product_id} className="hover:bg-neutral-50">
                              <td className="py-3 px-4">
                                <p className="font-semibold text-[#0A0A0A]">{r.product_name}</p>
                                <p className="text-xs text-neutral-500 font-mono">{r.model_number}</p>
                              </td>
                              <td className="py-3 px-4 text-right font-mono tabular-nums">
                                {r.quantity_sold}
                              </td>
                              <td className="py-3 px-4 text-right font-mono font-bold tabular-nums">
                                {formatExactEtb(r.net_sales_etb, language)}
                              </td>
                            </tr>
                          ))
                        )}
                      </tbody>
                    </table>
                  )}

                  {salesSubTab === 'salesperson' && (
                    <table className="w-full text-left border-collapse text-xs sm:text-sm">
                      <thead>
                        <tr className="bg-neutral-50 border-b border-neutral-200 text-neutral-600">
                          <th className="py-3 px-4 font-semibold">{t(language, 'colSoldBy')}</th>
                          <th className="py-3 px-4 font-semibold text-right">
                            {t(language, 'colInvoiceCount')}
                          </th>
                          <th className="py-3 px-4 font-semibold text-right">
                            {t(language, 'colNetSalesEtb')}
                          </th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100">
                        {payload.by_salesperson.length === 0 ? (
                          <tr>
                            <td colSpan={3} className="py-6 px-4 text-neutral-500">
                              {t(language, 'noDrilldownRows')}
                            </td>
                          </tr>
                        ) : (
                          payload.by_salesperson.map((r, i) => (
                            <tr key={r.salesperson_uid ?? i} className="hover:bg-neutral-50">
                              <td className="py-3 px-4 font-semibold text-[#0A0A0A]">
                                {r.salesperson_name}
                              </td>
                              <td className="py-3 px-4 text-right font-mono tabular-nums">
                                {r.invoice_count}
                              </td>
                              <td className="py-3 px-4 text-right font-mono font-bold tabular-nums">
                                {formatExactEtb(r.net_sales_etb, language)}
                              </td>
                            </tr>
                          ))
                        )}
                      </tbody>
                    </table>
                  )}

                  {salesSubTab === 'docs' && (
                    <table className="w-full text-left border-collapse text-xs sm:text-sm">
                      <thead>
                        <tr className="bg-neutral-50 border-b border-neutral-200 text-neutral-600">
                          <th className="py-3 px-4 font-semibold">{t(language, 'colDocNumber')}</th>
                          <th className="py-3 px-4 font-semibold">{t(language, 'colDate')}</th>
                          <th className="py-3 px-4 font-semibold">{t(language, 'colCustomer')}</th>
                          <th className="py-3 px-4 font-semibold text-right">
                            {t(language, 'colNetSalesEtb')}
                          </th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100">
                        {payload.documents.length === 0 ? (
                          <tr>
                            <td colSpan={4} className="py-6 px-4 text-neutral-500">
                              {t(language, 'noDrilldownRows')}
                            </td>
                          </tr>
                        ) : (
                          payload.documents.map((d) => (
                            <tr key={d.id} className="hover:bg-neutral-50">
                              <td className="py-3 px-4 font-mono font-bold text-[#0A0A0A]">
                                {d.doc_number}
                              </td>
                              <td className="py-3 px-4 text-neutral-600 whitespace-nowrap">
                                {d.doc_date}
                              </td>
                              <td className="py-3 px-4">{d.party_name}</td>
                              <td className="py-3 px-4 text-right font-mono font-bold tabular-nums">
                                {formatExactEtb(d.net_amount_etb ?? 0, language)}
                              </td>
                            </tr>
                          ))
                        )}
                      </tbody>
                    </table>
                  )}
                </div>
              </div>
            )}

            {/* Profit / Gross Profit Accounts Table */}
            {(metric === 'profit' || metric === 'gross_profit') && (
              <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
                <div className="px-5 py-3.5 border-b border-neutral-200">
                  <h2 className="font-display text-base font-bold text-[#0A0A0A]">
                    {t(language, 'tabAccounts')}
                  </h2>
                </div>
                <div className="overflow-x-auto">
                  <table className="w-full text-left border-collapse text-xs sm:text-sm">
                    <thead>
                      <tr className="bg-neutral-50 border-b border-neutral-200 text-neutral-600">
                        <th className="py-3 px-4 font-semibold">{t(language, 'colAccountCode')}</th>
                        <th className="py-3 px-4 font-semibold">{t(language, 'colAccountName')}</th>
                        <th className="py-3 px-4 font-semibold text-right">
                          {t(language, 'colAmountEtb')}
                        </th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-neutral-100">
                      {payload.accounts.length === 0 ? (
                        <tr>
                          <td colSpan={3} className="py-6 px-4 text-neutral-500">
                            {t(language, 'noDrilldownRows')}
                          </td>
                        </tr>
                      ) : (
                        payload.accounts.map((acc) => (
                          <tr key={acc.account_code} className="hover:bg-neutral-50">
                            <td className="py-3 px-4 font-mono font-semibold text-[#0A0A0A]">
                              {acc.account_code}
                            </td>
                            <td className="py-3 px-4">
                              {language === 'am' && acc.account_name_am
                                ? acc.account_name_am
                                : acc.account_name}
                            </td>
                            <td className="py-3 px-4 text-right font-mono font-bold tabular-nums">
                              {formatExactEtb(acc.amount_etb, language)}
                            </td>
                          </tr>
                        ))
                      )}
                    </tbody>
                  </table>
                </div>
              </div>
            )}

            {/* Receivables / Payables / Cash & Bank Documents */}
            {(metric === 'receivables' || metric === 'payables' || metric === 'cash_bank') && (
              <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
                <div className="px-5 py-3.5 border-b border-neutral-200">
                  <h2 className="font-display text-base font-bold text-[#0A0A0A]">
                    {t(language, 'tabDocuments')}
                  </h2>
                </div>
                <div className="overflow-x-auto">
                  {metric === 'cash_bank' ? (
                    <table className="w-full text-left border-collapse text-xs sm:text-sm">
                      <thead>
                        <tr className="bg-neutral-50 border-b border-neutral-200 text-neutral-600">
                          <th className="py-3 px-4 font-semibold">{t(language, 'colDocNumber')}</th>
                          <th className="py-3 px-4 font-semibold">{t(language, 'colDate')}</th>
                          <th className="py-3 px-4 font-semibold">{t(language, 'colAccountName')}</th>
                          <th className="py-3 px-4 font-semibold">{t(language, 'colDescription')}</th>
                          <th className="py-3 px-4 font-semibold text-right">
                            {t(language, 'colInflow')}
                          </th>
                          <th className="py-3 px-4 font-semibold text-right">
                            {t(language, 'colOutflow')}
                          </th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100">
                        {payload.documents.length === 0 ? (
                          <tr>
                            <td colSpan={6} className="py-6 px-4 text-neutral-500">
                              {t(language, 'noDrilldownRows')}
                            </td>
                          </tr>
                        ) : (
                          payload.documents.map((d, idx) => (
                            <tr key={`${d.id}-${idx}`} className="hover:bg-neutral-50">
                              <td className="py-3 px-4 font-mono font-bold text-[#0A0A0A]">
                                {d.doc_number}
                              </td>
                              <td className="py-3 px-4 text-neutral-600 whitespace-nowrap">
                                {d.doc_date}
                              </td>
                              <td className="py-3 px-4">{d.party_name}</td>
                              <td className="py-3 px-4 text-neutral-600 max-w-xs truncate">
                                {d.description}
                              </td>
                              <td className="py-3 px-4 text-right font-mono tabular-nums text-emerald-700 font-semibold">
                                {formatExactEtb(d.inflow_etb ?? 0, language)}
                              </td>
                              <td className="py-3 px-4 text-right font-mono tabular-nums text-red-700 font-semibold">
                                {formatExactEtb(d.outflow_etb ?? 0, language)}
                              </td>
                            </tr>
                          ))
                        )}
                      </tbody>
                    </table>
                  ) : (
                    <table className="w-full text-left border-collapse text-xs sm:text-sm">
                      <thead>
                        <tr className="bg-neutral-50 border-b border-neutral-200 text-neutral-600">
                          <th className="py-3 px-4 font-semibold">{t(language, 'colDocNumber')}</th>
                          <th className="py-3 px-4 font-semibold">{t(language, 'colDate')}</th>
                          <th className="py-3 px-4 font-semibold">{t(language, 'colCustomer')}</th>
                          {metric === 'receivables' && (
                            <th className="py-3 px-4 font-semibold text-right">
                              {t(language, 'colDaysOpen')}
                            </th>
                          )}
                          <th className="py-3 px-4 font-semibold text-right">
                            {t(language, 'colBalanceDue')}
                          </th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100">
                        {payload.documents.length === 0 ? (
                          <tr>
                            <td colSpan={metric === 'receivables' ? 5 : 4} className="py-6 px-4 text-neutral-500">
                              {t(language, 'noDrilldownRows')}
                            </td>
                          </tr>
                        ) : (
                          payload.documents.map((d) => (
                            <tr key={d.id} className="hover:bg-neutral-50">
                              <td className="py-3 px-4 font-mono font-bold text-[#0A0A0A]">
                                {d.doc_number}
                              </td>
                              <td className="py-3 px-4 text-neutral-600 whitespace-nowrap">
                                {d.doc_date}
                              </td>
                              <td className="py-3 px-4 font-medium">{d.party_name}</td>
                              {metric === 'receivables' && (
                                <td className="py-3 px-4 text-right font-mono tabular-nums">
                                  <span className={d.is_overdue ? 'text-red-700 font-bold' : 'text-neutral-600'}>
                                    {d.days_open ?? 0}d {d.is_overdue ? `· ${t(language, 'overdueTag')}` : ''}
                                  </span>
                                </td>
                              )}
                              <td className="py-3 px-4 text-right font-mono font-bold tabular-nums">
                                {formatExactEtb(d.balance_due_etb ?? 0, language)}
                              </td>
                            </tr>
                          ))
                        )}
                      </tbody>
                    </table>
                  )}
                </div>
              </div>
            )}
          </div>
        )
      )}
    </div>
  );
}
