import { useMemo, useState, FormEvent } from 'react';
import {
  ArrowDownLeft,
  ArrowUpRight,
  Download,
  Plus,
  Printer,
  Settings,
  Wallet,
  X,
} from 'lucide-react';
import {
  CompanyProfile,
  ExpenseCategory,
  ExpenseRecord,
  FinancialAccount,
  FinancialSettings,
  ImportOrder,
  Language,
  LedgerEntry,
  PaymentMethod,
  SaleRecord,
} from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';
import { formatEtb } from '../utils/inventoryLogic';
import { computeFinancialSummary, financialSummaryToCsv } from '../utils/phase234Logic';
import { formatPhase2Error } from '../services/supabasePhase2';
import { RolePermissions } from '../utils/rbac';

interface FinanceAccountingViewProps {
  language: Language;
  company: CompanyProfile;
  sales: SaleRecord[];
  importOrders: ImportOrder[];
  expenses: ExpenseRecord[];
  ledgerEntries: LedgerEntry[];
  financialSettings: FinancialSettings;
  permissions: RolePermissions;
  onCreateExpense: (input: {
    category: ExpenseCategory;
    description: string;
    amountEtb: number;
    paymentMethod: PaymentMethod;
    account: FinancialAccount;
    referenceCode?: string;
    incurredDate: string;
  }) => Promise<void>;
  onUpdateFinancialSettings: (
    vatRatePercent: number,
    periodLockBefore?: string | null,
    clearPeriodLock?: boolean,
  ) => Promise<void>;
}

const EXPENSE_CATEGORIES: ExpenseCategory[] = [
  'Warehouse Rent',
  'Customs & Clearing',
  'Fuel & Logistics',
  'Staff Salaries',
  'Equipment Maintenance',
  'Utilities',
  'Marketing',
  'Other',
];

const PAYMENT_METHODS: PaymentMethod[] = ['Bank Transfer', 'Cash', 'Mobile Money', 'Cheque'];

function triggerCsvDownload(filename: string, csv: string) {
  const blob = new Blob([csv], { type: 'text/csv;charset=utf-8;' });
  const url = URL.createObjectURL(blob);
  const link = document.createElement('a');
  link.href = url;
  link.setAttribute('download', filename);
  document.body.appendChild(link);
  link.click();
  document.body.removeChild(link);
  URL.revokeObjectURL(url);
}

export function FinanceAccountingView({
  language,
  company,
  sales,
  importOrders,
  expenses,
  ledgerEntries,
  financialSettings,
  permissions,
  onCreateExpense,
  onUpdateFinancialSettings,
}: FinanceAccountingViewProps) {
  const [activeTab, setActiveTab] = useState<'pnl' | 'ledger' | 'expenses' | 'settings'>('pnl');
  const [accountFilter, setAccountFilter] = useState<'all' | FinancialAccount>('all');
  const [busy, setBusy] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [savedNotice, setSavedNotice] = useState<string | null>(null);

  // Add Expense Modal
  const [expenseModalOpen, setExpenseModalOpen] = useState(false);
  const [expCategory, setExpCategory] = useState<ExpenseCategory>('Warehouse Rent');
  const [expDesc, setExpDesc] = useState('');
  const [expAmount, setExpAmount] = useState('');
  const [expMethod, setExpMethod] = useState<PaymentMethod>('Bank Transfer');
  const [expAccount, setExpAccount] = useState<FinancialAccount>('Bank');
  const [expRef, setExpRef] = useState('');
  const [expDate, setExpDate] = useState(() => new Date().toISOString().slice(0, 10));

  // VAT Rate & Period Lock Form
  const [vatInput, setVatInput] = useState(String(financialSettings.vatRatePercent));
  const [periodLockInput, setPeriodLockInput] = useState(financialSettings.periodLockBefore ?? '');

  const summary = useMemo(
    () =>
      computeFinancialSummary({
        sales,
        importOrders,
        expenses,
        ledgerEntries,
      }),
    [sales, importOrders, expenses, ledgerEntries],
  );

  const filteredLedger = useMemo(() => {
    return ledgerEntries.filter((e) => {
      if (accountFilter !== 'all' && e.account !== accountFilter) return false;
      return true;
    });
  }, [ledgerEntries, accountFilter]);

  if (!permissions.canViewFinance) {
    return (
      <div className="bg-white border border-neutral-200 rounded-xl p-8">
        <h1 className="font-display text-xl font-bold text-[#0B0C0E]">
          {t(language, 'financeTitle')}
        </h1>
        <p className="text-sm text-neutral-600 mt-2">{t(language, 'permissionDeniedNote')}</p>
      </div>
    );
  }

  const handleExpenseSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    const amt = Number(expAmount);
    if (!expDesc.trim() || !Number.isFinite(amt) || amt <= 0) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }
    setBusy(true);
    try {
      await onCreateExpense({
        category: expCategory,
        description: expDesc,
        amountEtb: amt,
        paymentMethod: expMethod,
        account: expAccount,
        referenceCode: expRef,
        incurredDate: expDate,
      });
      setExpDesc('');
      setExpAmount('');
      setExpRef('');
      setExpenseModalOpen(false);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleSettingsSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    setSavedNotice(null);
    setBusy(true);
    try {
      await onUpdateFinancialSettings(
        Number(vatInput) || 0,
        periodLockInput.trim() || null,
        !periodLockInput.trim(),
      );
      setSavedNotice(t(language, 'taxSettingsSaved'));
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="space-y-6">
      {/* Header */}
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-4 no-print">
        <div>
          <h1 className="font-display text-2xl font-bold text-[#0B0C0E]">
            {t(language, 'financeTitle')}
          </h1>
          <p className="text-sm text-neutral-600 mt-1">{t(language, 'financeSubtitle')}</p>
        </div>

        <div className="flex flex-wrap items-center gap-2.5 shrink-0">
          <button
            type="button"
            onClick={() =>
              triggerCsvDownload(
                'beu_erp_financial_summary.csv',
                financialSummaryToCsv(summary, expenses, company.companyName || 'BEU ERP'),
              )
            }
            className="inline-flex items-center gap-2 px-3 py-2.5 rounded-lg border border-neutral-300 bg-white text-[#0B0C0E] text-xs font-semibold hover:bg-neutral-50 whitespace-nowrap cursor-pointer"
          >
            <Download className="w-4 h-4" />
            <span>{t(language, 'exportPnlCsvBtn')}</span>
          </button>
          <button
            type="button"
            onClick={() => window.print()}
            className="inline-flex items-center gap-2 px-3 py-2.5 rounded-lg border border-neutral-300 bg-white text-[#0B0C0E] text-xs font-semibold hover:bg-neutral-50 whitespace-nowrap cursor-pointer"
          >
            <Printer className="w-4 h-4" />
            <span>{t(language, 'printReport')}</span>
          </button>
          {permissions.canManageExpenses && (
            <button
              type="button"
              onClick={() => {
                setErrorMsg(null);
                setExpenseModalOpen(true);
              }}
              className="inline-flex items-center gap-2 px-4 py-2.5 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] whitespace-nowrap cursor-pointer"
            >
              <Plus className="w-4 h-4" />
              <span>{t(language, 'recordExpenseBtn')}</span>
            </button>
          )}
        </div>
      </div>

      {/* KPI Cards */}
      <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-4 gap-4">
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiNetSales')}</p>
          <p className="font-mono text-xl font-bold text-[#0B0C0E] mt-2.5 tabular-nums whitespace-nowrap">
            {formatEtb(summary.netSalesRevenueEtb)}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiGrossProfit')}</p>
          <p className="font-mono text-xl font-bold text-emerald-700 mt-2.5 tabular-nums whitespace-nowrap">
            {formatEtb(summary.grossProfitEtb)}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiTotalExpenses')}</p>
          <p className="font-mono text-xl font-bold text-red-700 mt-2.5 tabular-nums whitespace-nowrap">
            {formatEtb(summary.totalExpensesEtb)}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiNetProfit')}</p>
          <p
            className={`font-mono text-xl font-bold mt-2.5 tabular-nums whitespace-nowrap ${
              summary.netProfitEtb >= 0 ? 'text-emerald-700' : 'text-red-700'
            }`}
          >
            {formatEtb(summary.netProfitEtb)}
          </p>
        </div>
      </div>

      {/* Tabs */}
      <div className="flex flex-wrap items-center gap-6 border-b border-neutral-200 no-print">
        <button
          type="button"
          onClick={() => setActiveTab('pnl')}
          className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
            activeTab === 'pnl'
              ? 'border-[#0B0C0E] text-[#0B0C0E]'
              : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabProfitAndLoss')}
        </button>
        <button
          type="button"
          onClick={() => setActiveTab('ledger')}
          className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
            activeTab === 'ledger'
              ? 'border-[#0B0C0E] text-[#0B0C0E]'
              : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabCashBankLedger')} ({ledgerEntries.length})
        </button>
        <button
          type="button"
          onClick={() => setActiveTab('expenses')}
          className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
            activeTab === 'expenses'
              ? 'border-[#0B0C0E] text-[#0B0C0E]'
              : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabExpenses')} ({expenses.length})
        </button>
        <button
          type="button"
          onClick={() => setActiveTab('settings')}
          className={`pb-3 text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
            activeTab === 'settings'
              ? 'border-[#0B0C0E] text-[#0B0C0E]'
              : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
          }`}
        >
          {t(language, 'tabTaxSettings')}
        </button>
      </div>

      {/* P&L Statement */}
      {activeTab === 'pnl' && (
        <div className="grid grid-cols-1 lg:grid-cols-12 gap-6">
          <div className="lg:col-span-7 bg-white border border-neutral-200 rounded-xl overflow-hidden">
            <div className="px-6 py-4 border-b border-neutral-200">
              <h2 className="font-display text-base font-bold text-[#0B0C0E]">
                {t(language, 'pnlStatementTitle')} · {company.companyName || 'BEU ERP'}
              </h2>
            </div>
            <div className="divide-y divide-neutral-100 text-sm">
              <div className="px-6 py-3 flex justify-between">
                <span className="text-neutral-600">{t(language, 'pnlGrossSales')}</span>
                <span className="font-mono font-semibold tabular-nums">
                  {formatEtb(summary.grossSalesRevenueEtb)}
                </span>
              </div>
              <div className="px-6 py-3 flex justify-between">
                <span className="text-neutral-600">{t(language, 'pnlVatCollected')}</span>
                <span className="font-mono text-neutral-700 tabular-nums">
                  ({formatEtb(summary.taxCollectedEtb)})
                </span>
              </div>
              <div className="px-6 py-3 flex justify-between bg-[#F9FAFB] font-semibold">
                <span className="text-[#0B0C0E]">{t(language, 'kpiNetSales')}</span>
                <span className="font-mono tabular-nums">{formatEtb(summary.netSalesRevenueEtb)}</span>
              </div>
              <div className="px-6 py-3 flex justify-between">
                <span className="text-neutral-600">{t(language, 'pnlCogs')}</span>
                <span className="font-mono text-neutral-700 tabular-nums">
                  ({formatEtb(summary.cogsEtb)})
                </span>
              </div>
              <div className="px-6 py-3 flex justify-between bg-[#F9FAFB] font-semibold">
                <span className="text-[#0B0C0E]">{t(language, 'kpiGrossProfit')}</span>
                <span className="font-mono text-emerald-700 tabular-nums">
                  {formatEtb(summary.grossProfitEtb)}
                </span>
              </div>
              <div className="px-6 py-3 flex justify-between">
                <span className="text-neutral-600">{t(language, 'kpiTotalExpenses')}</span>
                <span className="font-mono text-red-700 tabular-nums">
                  ({formatEtb(summary.totalExpensesEtb)})
                </span>
              </div>
              <div className="px-6 py-4 flex justify-between bg-[#0B0C0E] text-white font-bold">
                <span>{t(language, 'kpiNetProfit')}</span>
                <span className="font-mono text-[#FACC15] tabular-nums">
                  {formatEtb(summary.netProfitEtb)}
                </span>
              </div>
            </div>
          </div>

          <div className="lg:col-span-5 bg-white border border-neutral-200 rounded-xl overflow-hidden">
            <div className="px-6 py-4 border-b border-neutral-200">
              <h2 className="font-display text-base font-bold text-[#0B0C0E]">
                {t(language, 'cashPositionTitle')}
              </h2>
            </div>
            <div className="divide-y divide-neutral-100 text-sm">
              <div className="px-6 py-3.5 flex justify-between">
                <span className="text-neutral-600">{t(language, 'accountCash')}</span>
                <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                  {formatEtb(summary.cashBalanceEtb)}
                </span>
              </div>
              <div className="px-6 py-3.5 flex justify-between">
                <span className="text-neutral-600">{t(language, 'accountBank')}</span>
                <span className="font-mono font-bold text-[#0B0C0E] tabular-nums">
                  {formatEtb(summary.bankBalanceEtb)}
                </span>
              </div>
              <div className="px-6 py-3.5 flex justify-between">
                <span className="text-neutral-600">{t(language, 'kpiCustomerReceivables')}</span>
                <span className="font-mono font-semibold text-amber-700 tabular-nums">
                  {formatEtb(summary.accountsReceivableEtb)}
                </span>
              </div>
              <div className="px-6 py-3.5 flex justify-between">
                <span className="text-neutral-600">{t(language, 'kpiSupplierPayables')}</span>
                <span className="font-mono font-semibold text-red-700 tabular-nums">
                  {formatEtb(summary.accountsPayableEtb)}
                </span>
              </div>
            </div>
          </div>
        </div>
      )}

      {/* Cash & Bank Ledger */}
      {activeTab === 'ledger' && (
        <div className="space-y-4">
          <div className="flex items-center gap-3">
            <select
              value={accountFilter}
              onChange={(e) => setAccountFilter(e.target.value as 'all' | FinancialAccount)}
              className="px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
            >
              <option value="all">{t(language, 'allAccountsFilter')}</option>
              <option value="Cash">{t(language, 'accountCash')}</option>
              <option value="Bank">{t(language, 'accountBank')}</option>
            </select>
          </div>
          <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
            {filteredLedger.length === 0 ? (
              <div className="p-10 text-center space-y-2">
                <Wallet className="w-8 h-8 text-neutral-400 mx-auto" />
                <p className="text-sm font-semibold text-[#0B0C0E]">{t(language, 'noLedgerEntries')}</p>
              </div>
            ) : (
              <div className="overflow-x-auto">
                <table className="w-full text-left border-collapse">
                  <thead>
                    <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                      <th className="py-3 px-4">{t(language, 'colDate')}</th>
                      <th className="py-3 px-4">{t(language, 'fieldAccountLabel')}</th>
                      <th className="py-3 px-4">{t(language, 'colType')}</th>
                      <th className="py-3 px-4">{t(language, 'colReason')}</th>
                      <th className="py-3 px-4">{t(language, 'colUser')}</th>
                      <th className="py-3 px-4 text-right">{t(language, 'fieldPaymentAmountEtb')}</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-neutral-100 text-xs">
                    {filteredLedger.map((entry) => (
                      <tr key={entry.id} className="hover:bg-neutral-50">
                        <td className="py-3 px-4 font-mono text-neutral-500 whitespace-nowrap tabular-nums">
                          {new Date(entry.createdAt).toLocaleString()}
                        </td>
                        <td className="py-3 px-4 font-semibold text-[#0B0C0E]">{entry.account}</td>
                        <td className="py-3 px-4">
                          <span
                            className={`inline-flex items-center gap-1 font-semibold ${
                              entry.entryType === 'Inflow' ? 'text-emerald-700' : 'text-red-700'
                            }`}
                          >
                            {entry.entryType === 'Inflow' ? (
                              <ArrowDownLeft className="w-3.5 h-3.5" />
                            ) : (
                              <ArrowUpRight className="w-3.5 h-3.5" />
                            )}
                            <span>{entry.entryType}</span>
                          </span>
                        </td>
                        <td className="py-3 px-4 text-neutral-700">
                          <div className="font-medium">{entry.description}</div>
                          <div className="font-mono text-[11px] text-neutral-500">
                            {entry.sourceType} · {entry.reference}
                          </div>
                        </td>
                        <td className="py-3 px-4 text-neutral-600">{entry.recordedByName}</td>
                        <td
                          className={`py-3 px-4 text-right font-mono font-bold tabular-nums whitespace-nowrap ${
                            entry.entryType === 'Inflow' ? 'text-emerald-700' : 'text-red-700'
                          }`}
                        >
                          {entry.entryType === 'Inflow' ? '+' : '-'}
                          {formatEtb(entry.amountEtb)}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </div>
        </div>
      )}

      {/* Operating Expenses */}
      {activeTab === 'expenses' && (
        <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
          {expenses.length === 0 ? (
            <div className="p-10 text-center space-y-2">
              <Wallet className="w-8 h-8 text-neutral-400 mx-auto" />
              <p className="text-sm font-semibold text-[#0B0C0E]">{t(language, 'noExpensesYet')}</p>
            </div>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full text-left border-collapse">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-3 px-4">{t(language, 'colDate')}</th>
                    <th className="py-3 px-4">{t(language, 'fieldCategory')}</th>
                    <th className="py-3 px-4">{t(language, 'colReason')}</th>
                    <th className="py-3 px-4">{t(language, 'fieldAccountLabel')}</th>
                    <th className="py-3 px-4">{t(language, 'colUser')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'fieldPaymentAmountEtb')}</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100 text-xs">
                  {expenses.map((exp) => (
                    <tr key={exp.id} className="hover:bg-neutral-50">
                      <td className="py-3 px-4 font-mono text-neutral-600 whitespace-nowrap tabular-nums">
                        {exp.incurredDate}
                      </td>
                      <td className="py-3 px-4 font-semibold text-[#0B0C0E]">{exp.category}</td>
                      <td className="py-3 px-4 text-neutral-700">
                        <div>{exp.description}</div>
                        {exp.referenceCode && (
                          <div className="font-mono text-[11px] text-neutral-500">
                            Ref: {exp.referenceCode}
                          </div>
                        )}
                      </td>
                      <td className="py-3 px-4 text-neutral-600">
                        {exp.paymentMethod} · {exp.account}
                      </td>
                      <td className="py-3 px-4 text-neutral-600">{exp.recordedByName}</td>
                      <td className="py-3 px-4 text-right font-mono font-bold text-red-700 tabular-nums whitespace-nowrap">
                        {formatEtb(exp.amountEtb)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </div>
      )}

      {/* Tax & Currency Settings */}
      {activeTab === 'settings' && (
        <div className="bg-white border border-neutral-200 rounded-xl p-6 max-w-lg">
          <div className="flex items-center gap-2 mb-4">
            <Settings className="w-4 h-4 text-[#CA8A04]" />
            <h2 className="font-display text-base font-bold text-[#0B0C0E]">
              {t(language, 'tabTaxSettings')}
            </h2>
          </div>
          <form onSubmit={handleSettingsSubmit} className="space-y-4">
            {errorMsg && (
              <div className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                {errorMsg}
              </div>
            )}
            {savedNotice && (
              <div className="p-3 rounded-lg bg-emerald-50 border border-emerald-200 text-xs text-emerald-700">
                {savedNotice}
              </div>
            )}
            <div>
              <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'vatRatePercentLabel')}
              </label>
              <input
                type="number"
                step="0.5"
                min="0"
                max="50"
                value={vatInput}
                onChange={(e) => setVatInput(e.target.value)}
                disabled={!permissions.canManageExpenses}
                className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
              />
            </div>
            <div>
              <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'periodLockBeforeLabel')}
              </label>
              <div className="flex items-center gap-2">
                <input
                  type="date"
                  value={periodLockInput}
                  onChange={(e) => setPeriodLockInput(e.target.value)}
                  disabled={!permissions.canManageExpenses}
                  className="flex-1 px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                />
                {permissions.canManageExpenses && periodLockInput && (
                  <button
                    type="button"
                    onClick={() => setPeriodLockInput('')}
                    className="px-3 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 hover:bg-neutral-50 cursor-pointer"
                  >
                    {t(language, 'clearPeriodLockBtn')}
                  </button>
                )}
              </div>
            </div>
            <div>
              <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                {t(language, 'defaultCurrencyLabel')}
              </label>
              <input
                type="text"
                disabled
                value="ETB (Ethiopian Birr)"
                className="w-full px-3 py-2 text-sm bg-neutral-100 border border-neutral-200 rounded-lg text-neutral-600"
              />
            </div>
            {permissions.canManageExpenses && (
              <button
                type="submit"
                disabled={busy}
                className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
              >
                {t(language, 'saveTaxSettingsBtn')}
              </button>
            )}
          </form>
        </div>
      )}

      {/* Record Expense Modal */}
      {expenseModalOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-lg overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">{t(language, 'recordExpenseBtn')}</h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setExpenseModalOpen(false)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleExpenseSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-4">
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldExpenseCategory')}
                  </label>
                  <select
                    value={expCategory}
                    onChange={(e) => setExpCategory(e.target.value as ExpenseCategory)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                  >
                    {EXPENSE_CATEGORIES.map((c) => (
                      <option key={c} value={c}>{translateEnumLabel(language, c)}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldPaymentAmountEtb')}
                  </label>
                  <input
                    type="number"
                    step="0.01"
                    min="0.01"
                    required
                    value={expAmount}
                    onChange={(e) => setExpAmount(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div className="sm:col-span-2">
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'colReason')}
                  </label>
                  <input
                    type="text"
                    required
                    value={expDesc}
                    onChange={(e) => setExpDesc(e.target.value)}
                    placeholder="e.g. Monthly Kaliti Warehouse Lease"
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldPaymentMethodLabel')}
                  </label>
                  <select
                    value={expMethod}
                    onChange={(e) => setExpMethod(e.target.value as PaymentMethod)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                  >
                    {PAYMENT_METHODS.map((pm) => (
                      <option key={pm} value={pm}>{pm}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldAccountLabel')}
                  </label>
                  <select
                    value={expAccount}
                    onChange={(e) => setExpAccount(e.target.value as FinancialAccount)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                  >
                    <option value="Bank">{t(language, 'accountBank')}</option>
                    <option value="Cash">{t(language, 'accountCash')}</option>
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'fieldRefCode')}
                  </label>
                  <input
                    type="text"
                    value={expRef}
                    onChange={(e) => setExpRef(e.target.value)}
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'colDate')}
                  </label>
                  <input
                    type="date"
                    required
                    value={expDate}
                    onChange={(e) => setExpDate(e.target.value)}
                    className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
              </div>
              <div className="flex justify-end gap-2 pt-2">
                <button
                  type="button"
                  onClick={() => setExpenseModalOpen(false)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold text-neutral-700 cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-60 cursor-pointer"
                >
                  {t(language, 'recordExpenseBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}
    </div>
  );
}
