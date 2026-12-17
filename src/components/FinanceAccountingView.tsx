import { useCallback, useEffect, useMemo, useState, type FormEvent } from 'react';
import {
  AlertTriangle,
  ArrowDownLeft,
  ArrowUpRight,
  BookOpen,
  CheckCircle2,
  Download,
  Lock,
  Plus,
  Printer,
  RefreshCw,
  RotateCcw,
  Scale,
  Settings,
  Trash2,
  Unlock,
  Wallet,
  X,
} from 'lucide-react';
import {
  AccountingPeriodRecord,
  AccountingReconciliationReport,
  AccountType,
  ArApAgingReport,
  BalanceSheetReport,
  CashBankJournalReport,
  ChartOfAccountRecord,
  CompanyProfile,
  CustomerStatementReport,
  ExpenseCategory,
  ExpenseRecord,
  FinancialAccount,
  FinancialSettings,
  ImportCurrency,
  ImportOrder,
  InventoryValuationReport,
  JournalEntryRecord,
  Language,
  LedgerEntry,
  NormalBalance,
  PaymentMethod,
  ProfitAndLossJournalReport,
  SaleRecord,
  SupplierStatementReport,
  TrialBalanceReport,
  UnrealizedFxReport,
} from '../types/erp';
import { t, translateEnumLabel } from '../i18n/translations';
import { formatEtb, formatInteger } from '../utils/inventoryLogic';
import { computeFinancialSummary, financialSummaryToCsv, roundEtb } from '../utils/phase234Logic';
import { formatPhase2Error } from '../services/supabasePhase2';
import { scrollToTop, useScrollToFeedback } from '../utils/scrollFeedback';
import {
  closeAccountingPeriodSupabase,
  deleteCoaAccountSupabase,
  getAccountingReconciliationSupabase,
  getArApAgingReportSupabase,
  getBalanceSheetReportSupabase,
  getCashBankJournalReportSupabase,
  getCustomerStatementSupabase,
  getInventoryValuationReportSupabase,
  getProfitAndLossReportSupabase,
  getSupplierStatementSupabase,
  getTrialBalanceReportSupabase,
  getUnrealizedFxReportSupabase,
  listAccountingPeriodsSupabase,
  listCoaAccountsSupabase,
  listJournalEntriesSupabase,
  postManualJournalEntrySupabase,
  reopenAccountingPeriodSupabase,
  reverseJournalEntrySupabase,
  updateLandedCostAllocationSettingSupabase,
  upsertCoaAccountSupabase,
} from '../services/supabasePhase5';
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
  supabaseMode?: boolean;
  isSuperAdmin?: boolean;
  onCreateExpense: (input: {
    category: ExpenseCategory;
    description: string;
    amountEtb: number;
    paymentMethod: PaymentMethod;
    account: FinancialAccount;
    referenceCode?: string;
    incurredDate: string;
    expenseAccountCode?: string;
    vatInputEtb?: number;
  }) => Promise<void>;
  onUpdateFinancialSettings: (
    vatRatePercent: number,
    periodLockBefore?: string | null,
    clearPeriodLock?: boolean,
    vatInputEnabled?: boolean,
    disableLegacyOfflineModes?: boolean,
  ) => Promise<void>;
  onRefreshData?: () => Promise<void>;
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
const ACCOUNT_TYPES: AccountType[] = ['asset', 'liability', 'equity', 'revenue', 'cogs', 'expense'];
const FOREIGN_CURRENCIES: ImportCurrency[] = ['USD', 'EUR', 'CNY', 'AED'];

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

function csvCell(val: unknown): string {
  const raw = String(val ?? '');
  return `"${raw.replace(/"/g, '""')}"`;
}

function defaultNormalBalanceForType(type: AccountType): NormalBalance {
  return type === 'asset' || type === 'cogs' || type === 'expense' ? 'debit' : 'credit';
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
  supabaseMode = false,
  isSuperAdmin = false,
  onCreateExpense,
  onUpdateFinancialSettings,
  onRefreshData,
}: FinanceAccountingViewProps) {
  const [activeTab, setActiveTab] = useState<
    | 'statements'
    | 'journal'
    | 'coa'
    | 'periods'
    | 'reconciliation'
    | 'aging'
    | 'expenses'
    | 'settings'
  >('statements');
  const [statementView, setStatementView] = useState<'pnl' | 'balance' | 'trial' | 'cashbank' | 'valuation'>('pnl');
  const [accountFilter, setAccountFilter] = useState<'all' | FinancialAccount>('all');
  const [busy, setBusy] = useState(false);
  const [loadingReports, setLoadingReports] = useState(false);
  const [errorMsg, setErrorMsg] = useState<string | null>(null);
  const [savedNotice, setSavedNotice] = useState<string | null>(null);
  const feedbackRef = useScrollToFeedback<HTMLDivElement>(errorMsg, savedNotice);
  const modalFeedbackRef = useScrollToFeedback<HTMLDivElement>(errorMsg);

  // Date & journal filters
  const [startDate, setStartDate] = useState('');
  const [endDate, setEndDate] = useState(() => new Date().toISOString().slice(0, 10));
  const [journalSourceFilter, setJournalSourceFilter] = useState('');
  const [journalAccountFilter, setJournalAccountFilter] = useState('');

  // Phase 5 server-computed accounting datasets
  const [coaAccounts, setCoaAccounts] = useState<ChartOfAccountRecord[]>([]);
  const [journalEntries, setJournalEntries] = useState<JournalEntryRecord[]>([]);
  const [accountingPeriods, setAccountingPeriods] = useState<AccountingPeriodRecord[]>([]);
  const [pnlReport, setPnlReport] = useState<ProfitAndLossJournalReport | null>(null);
  const [balanceSheet, setBalanceSheet] = useState<BalanceSheetReport | null>(null);
  const [trialBalance, setTrialBalance] = useState<TrialBalanceReport | null>(null);
  const [cashBankReport, setCashBankReport] = useState<CashBankJournalReport | null>(null);
  const [inventoryValuation, setInventoryValuation] = useState<InventoryValuationReport | null>(null);
  const [reconciliation, setReconciliation] = useState<AccountingReconciliationReport | null>(null);
  const [arApAging, setArApAging] = useState<ArApAgingReport | null>(null);
  const [unrealizedFx, setUnrealizedFx] = useState<UnrealizedFxReport | null>(null);
  const [spotRates, setSpotRates] = useState<Partial<Record<ImportCurrency, number>>>({
    USD: 125,
    EUR: 135,
    CNY: 17.5,
    AED: 34,
  });

  // Statement Modals
  const [customerStatement, setCustomerStatement] = useState<CustomerStatementReport | null>(null);
  const [supplierStatement, setSupplierStatement] = useState<SupplierStatementReport | null>(null);

  // Add Expense Modal
  const [expenseModalOpen, setExpenseModalOpen] = useState(false);
  const [expCategory, setExpCategory] = useState<ExpenseCategory>('Warehouse Rent');
  const [expDesc, setExpDesc] = useState('');
  const [expAmount, setExpAmount] = useState('');
  const [expVatInput, setExpVatInput] = useState('0');
  const [expMethod, setExpMethod] = useState<PaymentMethod>('Bank Transfer');
  const [expAccount, setExpAccount] = useState<FinancialAccount>('Bank');
  const [expAccountCode, setExpAccountCode] = useState('6000');
  const [expRef, setExpRef] = useState('');
  const [expDate, setExpDate] = useState(() => new Date().toISOString().slice(0, 10));

  // Manual Journal Modal
  const [manualJeOpen, setManualJeOpen] = useState(false);
  const [jeDate, setJeDate] = useState(() => new Date().toISOString().slice(0, 10));
  const [jeDesc, setJeDesc] = useState('');
  const [jeSourceType, setJeSourceType] = useState<'manual_journal' | 'opening_balance'>('manual_journal');
  const [jeLines, setJeLines] = useState<Array<{ accountCode: string; debit: string; credit: string }>>([
    { accountCode: '1020', debit: '0', credit: '0' },
    { accountCode: '3000', debit: '0', credit: '0' },
  ]);

  // Reverse Journal Modal
  const [reverseTarget, setReverseTarget] = useState<JournalEntryRecord | null>(null);
  const [reverseReason, setReverseReason] = useState('');
  const [reverseDate, setReverseDate] = useState(() => new Date().toISOString().slice(0, 10));

  // COA Modal
  const [coaModalOpen, setCoaModalOpen] = useState(false);
  const [coaEditing, setCoaEditing] = useState<ChartOfAccountRecord | null>(null);
  const [coaCode, setCoaCode] = useState('');
  const [coaName, setCoaName] = useState('');
  const [coaNameAm, setCoaNameAm] = useState('');
  const [coaType, setCoaType] = useState<AccountType>('expense');
  const [coaNormal, setCoaNormal] = useState<NormalBalance>('debit');
  const [coaDesc, setCoaDesc] = useState('');

  // Close / Reopen Period State
  const [closeYear, setCloseYear] = useState(() => String(new Date().getFullYear()));
  const [closeMonth, setCloseMonth] = useState(() => String(new Date().getMonth() + 1));
  const [closeNotes, setCloseNotes] = useState('');
  const [closeOverride, setCloseOverride] = useState(false);
  const [closeOverrideReason, setCloseOverrideReason] = useState('');
  const [reopenTarget, setReopenTarget] = useState<AccountingPeriodRecord | null>(null);
  const [reopenReason, setReopenReason] = useState('');

  // Settings Form
  const [vatInput, setVatInput] = useState(String(financialSettings.vatRatePercent));
  const [vatInputEnabledState, setVatInputEnabledState] = useState(
    Boolean(financialSettings.vatInputEnabled),
  );
  const [periodLockInput, setPeriodLockInput] = useState(financialSettings.periodLockBefore ?? '');
  const [allocationMethodInput, setAllocationMethodInput] = useState<'value' | 'weight'>(
    financialSettings.landedCostAllocationMethod ?? 'value',
  );
  const [disableLegacyModesState, setDisableLegacyModesState] = useState(
    Boolean(financialSettings.disableLegacyOfflineModes),
  );

  useEffect(() => {
    setVatInput(String(financialSettings.vatRatePercent));
    setVatInputEnabledState(Boolean(financialSettings.vatInputEnabled));
    setPeriodLockInput(financialSettings.periodLockBefore ?? '');
    setAllocationMethodInput(financialSettings.landedCostAllocationMethod ?? 'value');
    setDisableLegacyModesState(Boolean(financialSettings.disableLegacyOfflineModes));
  }, [financialSettings]);

  const loadAccountingData = useCallback(async () => {
    if (!supabaseMode || !permissions.canViewFinance) return;
    setLoadingReports(true);
    try {
      const cleanStart = startDate.trim() || null;
      const cleanEnd = endDate.trim() || undefined;
      const [coa, journals, periods, pnl, bs, tb, cb, valRpt, recon, aging, fx] = await Promise.all([
        listCoaAccountsSupabase(),
        listJournalEntriesSupabase({
          startDate: cleanStart,
          endDate: cleanEnd ?? null,
          sourceType: journalSourceFilter || null,
          accountCode: journalAccountFilter || null,
          limit: 200,
        }),
        listAccountingPeriodsSupabase(),
        getProfitAndLossReportSupabase({ startDate: cleanStart, endDate: cleanEnd }),
        getBalanceSheetReportSupabase(cleanEnd),
        getTrialBalanceReportSupabase({ asOfDate: cleanEnd, startDate: cleanStart }),
        getCashBankJournalReportSupabase({ startDate: cleanStart, endDate: cleanEnd }),
        getInventoryValuationReportSupabase(cleanEnd),
        getAccountingReconciliationSupabase(),
        getArApAgingReportSupabase(cleanEnd),
        getUnrealizedFxReportSupabase(spotRates),
      ]);
      setCoaAccounts(coa);
      setJournalEntries(journals);
      setAccountingPeriods(periods);
      setPnlReport(pnl);
      setBalanceSheet(bs);
      setTrialBalance(tb);
      setCashBankReport(cb);
      setInventoryValuation(valRpt);
      setReconciliation(recon);
      setArApAging(aging);
      setUnrealizedFx(fx);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setLoadingReports(false);
    }
  }, [
    supabaseMode,
    permissions.canViewFinance,
    startDate,
    endDate,
    journalSourceFilter,
    journalAccountFilter,
    spotRates,
    language,
  ]);

  useEffect(() => {
    void loadAccountingData();
  }, [loadAccountingData]);

  // Offline/local fallback summary only when NOT in Supabase mode
  const localSummary = useMemo(
    () =>
      computeFinancialSummary({
        sales,
        importOrders,
        expenses,
        ledgerEntries,
      }),
    [sales, importOrders, expenses, ledgerEntries],
  );

  // In Supabase mode, KPIs come strictly from Journal P&L RPC
  const kpiNetRevenue = supabaseMode ? (pnlReport?.netRevenueEtb ?? 0) : localSummary.netSalesRevenueEtb;
  const kpiGrossProfit = supabaseMode ? (pnlReport?.grossProfitEtb ?? 0) : localSummary.grossProfitEtb;
  const kpiOperatingExpenses = supabaseMode
    ? (pnlReport?.operatingExpensesEtb ?? 0)
    : localSummary.totalExpensesEtb;
  const kpiNetProfit = supabaseMode ? (pnlReport?.netProfitEtb ?? 0) : localSummary.netProfitEtb;

  const activeExpenseAccounts = useMemo(
    () => coaAccounts.filter((a) => a.isActive && a.accountType === 'expense'),
    [coaAccounts],
  );
  const activeCoaAccounts = useMemo(() => coaAccounts.filter((a) => a.isActive), [coaAccounts]);

  const filteredLocalLedger = useMemo(() => {
    return ledgerEntries.filter((e) => {
      if (accountFilter !== 'all' && e.account !== accountFilter) return false;
      return true;
    });
  }, [ledgerEntries, accountFilter]);

  const manualJeTotals = useMemo(() => {
    const debit = roundEtb(jeLines.reduce((acc, l) => acc + Math.max(0, Number(l.debit) || 0), 0));
    const credit = roundEtb(jeLines.reduce((acc, l) => acc + Math.max(0, Number(l.credit) || 0), 0));
    return {
      debit,
      credit,
      balanced: debit > 0 && Math.abs(debit - credit) < 0.01,
    };
  }, [jeLines]);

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

  const handleExportStatementsCsv = () => {
    if (!supabaseMode || !pnlReport) {
      triggerCsvDownload(
        'beu_erp_financial_summary.csv',
        financialSummaryToCsv(localSummary, expenses, company.companyName || 'BEU ERP'),
      );
      return;
    }
    const rows: string[] = [
      [csvCell(company.companyName || 'BEU ERP'), csvCell('Journal Financial Reports')].join(','),
      '',
      [csvCell('PROFIT & LOSS'), csvCell('ETB')].join(','),
      [csvCell('Gross Sales Revenue'), csvCell(pnlReport.grossSalesRevenueEtb)].join(','),
      [csvCell('Sales Returns'), csvCell(pnlReport.salesReturnsEtb)].join(','),
      [csvCell('Realized FX Gain'), csvCell(pnlReport.realizedFxGainEtb)].join(','),
      [csvCell('Other Revenue'), csvCell(pnlReport.otherRevenueEtb)].join(','),
      [csvCell('Net Revenue'), csvCell(pnlReport.netRevenueEtb)].join(','),
      [csvCell('COGS'), csvCell(pnlReport.cogsEtb)].join(','),
      [csvCell('Gross Profit'), csvCell(pnlReport.grossProfitEtb)].join(','),
      [csvCell('Operating Expenses'), csvCell(pnlReport.operatingExpensesEtb)].join(','),
      [csvCell('Realized FX Loss'), csvCell(pnlReport.realizedFxLossEtb)].join(','),
      [csvCell('Net Profit'), csvCell(pnlReport.netProfitEtb)].join(','),
    ];
    if (trialBalance) {
      rows.push('');
      rows.push(
        [
          csvCell('TRIAL BALANCE'),
          csvCell('Code'),
          csvCell('Account'),
          csvCell('Debit'),
          csvCell('Credit'),
          csvCell('Net Debit'),
          csvCell('Net Credit'),
        ].join(','),
      );
      for (const acc of trialBalance.accounts) {
        rows.push(
          [
            csvCell(''),
            csvCell(acc.accountCode),
            csvCell(acc.accountName),
            csvCell(acc.debitTotalEtb),
            csvCell(acc.creditTotalEtb),
            csvCell(acc.netDebitEtb),
            csvCell(acc.netCreditEtb),
          ].join(','),
        );
      }
      rows.push(
        [
          csvCell('TOTALS'),
          csvCell(''),
          csvCell(''),
          csvCell(trialBalance.totalDebitEtb),
          csvCell(trialBalance.totalCreditEtb),
          csvCell(''),
          csvCell(''),
        ].join(','),
      );
    }
    triggerCsvDownload('beu_erp_journal_statements.csv', rows.join('\n'));
  };

  const handleExpenseSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    const amt = Number(expAmount);
    const vatIn = financialSettings.vatInputEnabled ? Math.max(0, Number(expVatInput) || 0) : 0;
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
        expenseAccountCode: expAccountCode,
        vatInputEtb: vatIn,
      });
      setExpDesc('');
      setExpAmount('');
      setExpVatInput('0');
      setExpRef('');
      setExpenseModalOpen(false);
      await loadAccountingData();
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleManualJournalSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    if (!jeDesc.trim() || !manualJeTotals.balanced) {
      setErrorMsg(t(language, 'errUnbalancedJournal'));
      return;
    }
    const cleanLines = jeLines
      .map((l) => ({
        accountCode: l.accountCode,
        debitEtb: roundEtb(Math.max(0, Number(l.debit) || 0)),
        creditEtb: roundEtb(Math.max(0, Number(l.credit) || 0)),
      }))
      .filter((l) => l.accountCode && (l.debitEtb > 0 || l.creditEtb > 0));
    setBusy(true);
    try {
      await postManualJournalEntrySupabase({
        entryDate: jeDate,
        description: jeDesc.trim(),
        sourceType: jeSourceType,
        lines: cleanLines,
      });
      setManualJeOpen(false);
      setJeDesc('');
      await Promise.all([loadAccountingData(), onRefreshData ? onRefreshData() : Promise.resolve()]);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleReverseJournalSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!reverseTarget) return;
    setErrorMsg(null);
    if (reverseReason.trim().length < 2) {
      setErrorMsg(t(language, 'errReasonRequired'));
      return;
    }
    setBusy(true);
    try {
      await reverseJournalEntrySupabase({
        entryId: reverseTarget.id,
        reason: reverseReason.trim(),
        reversalDate: reverseDate,
      });
      setReverseTarget(null);
      setReverseReason('');
      await Promise.all([loadAccountingData(), onRefreshData ? onRefreshData() : Promise.resolve()]);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleCoaSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    if (!coaCode.trim() || !coaName.trim()) {
      setErrorMsg(t(language, 'errRequiredFields'));
      return;
    }
    setBusy(true);
    try {
      await upsertCoaAccountSupabase({
        code: coaCode.trim(),
        name: coaName.trim(),
        nameAm: coaNameAm.trim() || coaName.trim(),
        accountType: coaType,
        normalBalance: coaNormal,
        description: coaDesc.trim(),
        isActive: coaEditing ? coaEditing.isActive : true,
      });
      setCoaModalOpen(false);
      setCoaEditing(null);
      await loadAccountingData();
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleToggleCoaActive = async (acc: ChartOfAccountRecord) => {
    setErrorMsg(null);
    setBusy(true);
    try {
      await upsertCoaAccountSupabase({
        code: acc.code,
        name: acc.name,
        nameAm: acc.nameAm,
        accountType: acc.accountType,
        normalBalance: acc.normalBalance,
        description: acc.description,
        isActive: !acc.isActive,
      });
      await loadAccountingData();
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleDeleteCoa = async (code: string) => {
    setErrorMsg(null);
    setBusy(true);
    try {
      await deleteCoaAccountSupabase(code);
      await loadAccountingData();
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleClosePeriodSubmit = async (e: FormEvent) => {
    e.preventDefault();
    setErrorMsg(null);
    setBusy(true);
    try {
      await closeAccountingPeriodSupabase({
        year: Math.trunc(Number(closeYear)),
        month: Math.trunc(Number(closeMonth)),
        notes: closeNotes.trim(),
        overrideReconciliation: closeOverride,
        overrideReason: closeOverrideReason.trim(),
      });
      setCloseNotes('');
      setCloseOverride(false);
      setCloseOverrideReason('');
      await Promise.all([loadAccountingData(), onRefreshData ? onRefreshData() : Promise.resolve()]);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleReopenPeriodSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!reopenTarget) return;
    setErrorMsg(null);
    if (reopenReason.trim().length < 2) {
      setErrorMsg(t(language, 'errReasonRequired'));
      return;
    }
    setBusy(true);
    try {
      await reopenAccountingPeriodSupabase({
        year: reopenTarget.periodYear,
        month: reopenTarget.periodMonth,
        reason: reopenReason.trim(),
      });
      setReopenTarget(null);
      setReopenReason('');
      await Promise.all([loadAccountingData(), onRefreshData ? onRefreshData() : Promise.resolve()]);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleOpenCustomerStatement = async (customerId: string) => {
    if (!supabaseMode) return;
    setErrorMsg(null);
    setBusy(true);
    try {
      const report = await getCustomerStatementSupabase({
        customerId,
        startDate: startDate || null,
        endDate: endDate || undefined,
      });
      setCustomerStatement(report);
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const handleOpenSupplierStatement = async (supplierId: string) => {
    if (!supabaseMode) return;
    setErrorMsg(null);
    setBusy(true);
    try {
      const report = await getSupplierStatementSupabase({
        supplierId,
        startDate: startDate || null,
        endDate: endDate || undefined,
      });
      setSupplierStatement(report);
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
        vatInputEnabledState,
        supabaseMode && isSuperAdmin ? disableLegacyModesState : undefined,
      );
      if (supabaseMode) {
        await updateLandedCostAllocationSettingSupabase(allocationMethodInput);
      }
      setSavedNotice(t(language, 'taxSettingsSaved'));
      await loadAccountingData();
    } catch (err) {
      setErrorMsg(formatPhase2Error(err, language));
    } finally {
      setBusy(false);
    }
  };

  const tabButton = (id: typeof activeTab, label: string) => (
    <button
      key={id}
      type="button"
      onClick={() => {
        setErrorMsg(null);
        setActiveTab(id);
        scrollToTop();
      }}
      className={`pb-3 text-xs sm:text-sm font-semibold border-b-2 transition-colors whitespace-nowrap cursor-pointer ${
        activeTab === id
          ? 'border-[#0B0C0E] text-[#0B0C0E]'
          : 'border-transparent text-neutral-500 hover:text-[#0B0C0E]'
      }`}
    >
      {label}
    </button>
  );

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
          {supabaseMode && (
            <button
              type="button"
              disabled={loadingReports}
              onClick={() => void loadAccountingData()}
              className="inline-flex items-center gap-2 px-3 py-2.5 rounded-lg border border-neutral-300 bg-white text-[#0B0C0E] text-xs font-semibold hover:bg-neutral-50 whitespace-nowrap cursor-pointer"
            >
              <RefreshCw className={`w-4 h-4 ${loadingReports ? 'animate-spin' : ''}`} />
              <span>{t(language, 'refreshReportBtn')}</span>
            </button>
          )}
          <button
            type="button"
            onClick={handleExportStatementsCsv}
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
          {supabaseMode && permissions.canManageExpenses && (
            <button
              type="button"
              onClick={() => {
                setErrorMsg(null);
                setManualJeOpen(true);
              }}
              className="inline-flex items-center gap-2 px-3.5 py-2.5 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold hover:bg-neutral-800 whitespace-nowrap cursor-pointer"
            >
              <BookOpen className="w-4 h-4" />
              <span>{t(language, 'postManualJournalBtn')}</span>
            </button>
          )}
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

      {errorMsg &&
        !expenseModalOpen &&
        !manualJeOpen &&
        !reverseTarget &&
        !coaModalOpen &&
        !reopenTarget && (
          <div
            ref={feedbackRef}
            role="alert"
            className="p-3.5 rounded-xl bg-red-50 border border-red-200 text-xs text-red-800 font-medium no-print"
          >
            {errorMsg}
          </div>
        )}

      {/* KPI Cards (Strictly Journal-Driven in Supabase Mode) */}
      <div className="grid grid-cols-1 sm:grid-cols-2 xl:grid-cols-4 gap-4">
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiNetSales')}</p>
          <p className="font-mono text-xl font-bold text-[#0B0C0E] mt-2.5 tabular-nums whitespace-nowrap">
            {formatEtb(kpiNetRevenue)}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiGrossProfit')}</p>
          <p className="font-mono text-xl font-bold text-emerald-700 mt-2.5 tabular-nums whitespace-nowrap">
            {formatEtb(kpiGrossProfit)}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiTotalExpenses')}</p>
          <p className="font-mono text-xl font-bold text-red-700 mt-2.5 tabular-nums whitespace-nowrap">
            {formatEtb(kpiOperatingExpenses)}
          </p>
        </div>
        <div className="bg-white border border-neutral-200 rounded-xl p-5">
          <p className="text-xs font-medium text-neutral-500">{t(language, 'kpiNetProfit')}</p>
          <p
            className={`font-mono text-xl font-bold mt-2.5 tabular-nums whitespace-nowrap ${
              kpiNetProfit >= 0 ? 'text-emerald-700' : 'text-red-700'
            }`}
          >
            {formatEtb(kpiNetProfit)}
          </p>
        </div>
      </div>

      {/* Tabs */}
      <div className="flex flex-wrap items-center gap-5 border-b border-neutral-200 no-print">
        {tabButton('statements', t(language, 'tabFinancialStatements'))}
        {supabaseMode && tabButton('journal', `${t(language, 'tabJournal')} (${journalEntries.length})`)}
        {supabaseMode && tabButton('coa', `${t(language, 'tabChartOfAccounts')} (${coaAccounts.length})`)}
        {supabaseMode && tabButton('periods', t(language, 'tabAccountingPeriods'))}
        {supabaseMode && tabButton('reconciliation', t(language, 'tabReconciliation'))}
        {supabaseMode && tabButton('aging', t(language, 'tabArApAging'))}
        {tabButton('expenses', `${t(language, 'tabExpenses')} (${expenses.length})`)}
        {tabButton('settings', t(language, 'tabTaxSettings'))}
      </div>

      {/* Date Filter Bar for Reports & Journals */}
      {supabaseMode && (activeTab === 'statements' || activeTab === 'journal' || activeTab === 'aging') && (
        <div className="bg-white border border-neutral-200 rounded-xl p-4 flex flex-wrap items-end gap-3 no-print">
          <div>
            <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
              {t(language, 'startDateLabel')}
            </label>
            <input
              type="date"
              value={startDate}
              onChange={(e) => setStartDate(e.target.value)}
              className="px-3 py-1.5 text-xs font-mono border border-neutral-300 rounded-lg"
            />
          </div>
          <div>
            <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
              {activeTab === 'aging' || statementView === 'balance'
                ? t(language, 'asOfDateLabel')
                : t(language, 'endDateLabel')}
            </label>
            <input
              type="date"
              value={endDate}
              onChange={(e) => setEndDate(e.target.value)}
              className="px-3 py-1.5 text-xs font-mono border border-neutral-300 rounded-lg"
            />
          </div>
          {activeTab === 'journal' && (
            <>
              <div>
                <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
                  {t(language, 'journalSourceLabel')}
                </label>
                <select
                  value={journalSourceFilter}
                  onChange={(e) => setJournalSourceFilter(e.target.value)}
                  className="px-3 py-1.5 text-xs border border-neutral-300 rounded-lg bg-white"
                >
                  <option value="">{t(language, 'allSourcesFilter')}</option>
                  <option value="sale_invoice">sale_invoice</option>
                  <option value="customer_payment">customer_payment</option>
                  <option value="credit_note">credit_note</option>
                  <option value="po_receipt">po_receipt</option>
                  <option value="supplier_payment">supplier_payment</option>
                  <option value="expense">expense</option>
                  <option value="lc_margin">lc_margin</option>
                  <option value="manual_journal">manual_journal</option>
                  <option value="opening_balance">opening_balance</option>
                  <option value="reversal">reversal</option>
                </select>
              </div>
              <div>
                <label className="block text-[11px] font-semibold text-neutral-600 mb-1">
                  {t(language, 'accountCodeLabel')}
                </label>
                <select
                  value={journalAccountFilter}
                  onChange={(e) => setJournalAccountFilter(e.target.value)}
                  className="px-3 py-1.5 text-xs border border-neutral-300 rounded-lg bg-white"
                >
                  <option value="">{t(language, 'allAccountsFilter')}</option>
                  {coaAccounts.map((a) => (
                    <option key={a.code} value={a.code}>
                      {a.code} · {language === 'am' ? a.nameAm : a.name}
                    </option>
                  ))}
                </select>
              </div>
            </>
          )}
          <button
            type="button"
            onClick={() => void loadAccountingData()}
            className="px-3.5 py-1.5 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold hover:bg-neutral-800 cursor-pointer"
          >
            {t(language, 'applyDatesBtn')}
          </button>
        </div>
      )}

      {/* Financial Statements Tab */}
      {activeTab === 'statements' && (
        <div className="space-y-4">
          {supabaseMode ? (
            <>
              <div className="flex flex-wrap items-center gap-2 no-print">
                {(
                  [
                    ['pnl', t(language, 'pnlReportLabel')],
                    ['balance', t(language, 'balanceSheetLabel')],
                    ['trial', t(language, 'trialBalanceLabel')],
                    ['cashbank', t(language, 'cashBankReportLabel')],
                    ['valuation', t(language, 'inventoryValuationLabel')],
                  ] as const
                ).map(([key, label]) => (
                  <button
                    key={key}
                    type="button"
                    onClick={() => setStatementView(key)}
                    className={`px-3.5 py-2 rounded-lg text-xs font-bold border cursor-pointer ${
                      statementView === key
                        ? 'bg-[#0B0C0E] text-[#FACC15] border-[#0B0C0E]'
                        : 'bg-white text-neutral-700 border-neutral-300 hover:bg-neutral-50'
                    }`}
                  >
                    {label}
                  </button>
                ))}
              </div>

              {statementView === 'pnl' && pnlReport && (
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
                          {formatEtb(pnlReport.grossSalesRevenueEtb)}
                        </span>
                      </div>
                      <div className="px-6 py-3 flex justify-between">
                        <span className="text-neutral-600">{t(language, 'salesReturnsLabel')}</span>
                        <span className="font-mono text-red-700 tabular-nums">
                          ({formatEtb(pnlReport.salesReturnsEtb)})
                        </span>
                      </div>
                      <div className="px-6 py-3 flex justify-between">
                        <span className="text-neutral-600">{t(language, 'realizedFxGainLabel')}</span>
                        <span className="font-mono text-emerald-700 tabular-nums">
                          {formatEtb(pnlReport.realizedFxGainEtb)}
                        </span>
                      </div>
                      <div className="px-6 py-3 flex justify-between">
                        <span className="text-neutral-600">{t(language, 'otherRevenueLabel')}</span>
                        <span className="font-mono tabular-nums">{formatEtb(pnlReport.otherRevenueEtb)}</span>
                      </div>
                      <div className="px-6 py-3 flex justify-between bg-[#F9FAFB] font-semibold">
                        <span className="text-[#0B0C0E]">{t(language, 'kpiNetSales')}</span>
                        <span className="font-mono tabular-nums">{formatEtb(pnlReport.netRevenueEtb)}</span>
                      </div>
                      <div className="px-6 py-3 flex justify-between">
                        <span className="text-neutral-600">{t(language, 'pnlCogs')}</span>
                        <span className="font-mono text-neutral-700 tabular-nums">
                          ({formatEtb(pnlReport.cogsEtb)})
                        </span>
                      </div>
                      <div className="px-6 py-3 flex justify-between bg-[#F9FAFB] font-semibold">
                        <span className="text-[#0B0C0E]">{t(language, 'kpiGrossProfit')}</span>
                        <span className="font-mono text-emerald-700 tabular-nums">
                          {formatEtb(pnlReport.grossProfitEtb)}
                        </span>
                      </div>
                      <div className="px-6 py-3 flex justify-between">
                        <span className="text-neutral-600">{t(language, 'kpiTotalExpenses')}</span>
                        <span className="font-mono text-red-700 tabular-nums">
                          ({formatEtb(pnlReport.operatingExpensesEtb)})
                        </span>
                      </div>
                      <div className="px-6 py-3 flex justify-between">
                        <span className="text-neutral-600">{t(language, 'realizedFxLossLabel')}</span>
                        <span className="font-mono text-red-700 tabular-nums">
                          ({formatEtb(pnlReport.realizedFxLossEtb)})
                        </span>
                      </div>
                      <div className="px-6 py-4 flex justify-between bg-[#0B0C0E] text-white font-bold">
                        <span>{t(language, 'kpiNetProfit')}</span>
                        <span className="font-mono text-[#FACC15] tabular-nums">
                          {formatEtb(pnlReport.netProfitEtb)}
                        </span>
                      </div>
                    </div>
                  </div>

                  <div className="lg:col-span-5 bg-white border border-neutral-200 rounded-xl overflow-hidden">
                    <div className="px-6 py-4 border-b border-neutral-200">
                      <h2 className="font-display text-base font-bold text-[#0B0C0E]">
                        {t(language, 'tabChartOfAccounts')}
                      </h2>
                    </div>
                    <div className="divide-y divide-neutral-100 text-xs">
                      {pnlReport.accounts.map((acc) => (
                        <div key={acc.accountCode} className="px-6 py-3 flex items-center justify-between">
                          <div>
                            <span className="font-mono font-bold text-[#0B0C0E] mr-2">{acc.accountCode}</span>
                            <span className="text-neutral-700">
                              {language === 'am' ? acc.accountNameAm : acc.accountName}
                            </span>
                          </div>
                          <span className="font-mono font-semibold tabular-nums">{formatEtb(acc.amountEtb)}</span>
                        </div>
                      ))}
                    </div>
                  </div>
                </div>
              )}

              {statementView === 'balance' && balanceSheet && (
                <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
                  <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between">
                    <h2 className="font-display text-base font-bold text-[#0B0C0E]">
                      {t(language, 'balanceSheetLabel')} ({balanceSheet.asOfDate})
                    </h2>
                    <span
                      className={`inline-flex items-center gap-1.5 px-2.5 py-1 rounded text-xs font-bold ${
                        balanceSheet.isBalanced
                          ? 'bg-emerald-50 text-emerald-700'
                          : 'bg-red-50 text-red-700'
                      }`}
                    >
                      <Scale className="w-3.5 h-3.5" />
                      {balanceSheet.isBalanced
                        ? t(language, 'journalBalancedLabel')
                        : t(language, 'journalUnbalancedLabel')}
                    </span>
                  </div>
                  <div className="grid grid-cols-1 md:grid-cols-2 divide-y md:divide-y-0 md:divide-x divide-neutral-200">
                    <div className="p-6 space-y-2 text-xs">
                      <h3 className="font-bold text-sm text-[#0B0C0E] mb-3">{t(language, 'accountTypeAsset')}</h3>
                      {balanceSheet.assets.map((r) => (
                        <div key={r.accountCode} className="flex justify-between py-1 border-b border-neutral-100">
                          <span>
                            <span className="font-mono font-semibold mr-2">{r.accountCode}</span>
                            {language === 'am' ? r.accountNameAm : r.accountName}
                          </span>
                          <span className="font-mono font-semibold tabular-nums">{formatEtb(r.balanceEtb)}</span>
                        </div>
                      ))}
                      <div className="flex justify-between pt-3 font-bold text-sm text-[#0B0C0E]">
                        <span>{t(language, 'totalAssetsLabel')}</span>
                        <span className="font-mono tabular-nums">{formatEtb(balanceSheet.totalAssetsEtb)}</span>
                      </div>
                    </div>
                    <div className="p-6 space-y-4 text-xs">
                      <div className="space-y-2">
                        <h3 className="font-bold text-sm text-[#0B0C0E]">
                          {t(language, 'accountTypeLiability')}
                        </h3>
                        {balanceSheet.liabilities.map((r) => (
                          <div key={r.accountCode} className="flex justify-between py-1 border-b border-neutral-100">
                            <span>
                              <span className="font-mono font-semibold mr-2">{r.accountCode}</span>
                              {language === 'am' ? r.accountNameAm : r.accountName}
                            </span>
                            <span className="font-mono font-semibold tabular-nums">
                              {formatEtb(r.balanceEtb)}
                            </span>
                          </div>
                        ))}
                        <div className="flex justify-between pt-2 font-semibold text-[#0B0C0E]">
                          <span>{t(language, 'totalLiabilitiesLabel')}</span>
                          <span className="font-mono tabular-nums">
                            {formatEtb(balanceSheet.totalLiabilitiesEtb)}
                          </span>
                        </div>
                      </div>
                      <div className="space-y-2 pt-3 border-t border-neutral-200">
                        <h3 className="font-bold text-sm text-[#0B0C0E]">{t(language, 'accountTypeEquity')}</h3>
                        {balanceSheet.equity.map((r) => (
                          <div key={r.accountCode} className="flex justify-between py-1 border-b border-neutral-100">
                            <span>
                              <span className="font-mono font-semibold mr-2">{r.accountCode}</span>
                              {language === 'am' ? r.accountNameAm : r.accountName}
                            </span>
                            <span className="font-mono font-semibold tabular-nums">
                              {formatEtb(r.balanceEtb)}
                            </span>
                          </div>
                        ))}
                        <div className="flex justify-between py-1 border-b border-neutral-100">
                          <span className="font-semibold">{t(language, 'currentNetEarningsLabel')}</span>
                          <span className="font-mono font-semibold tabular-nums">
                            {formatEtb(balanceSheet.currentNetEarningsEtb)}
                          </span>
                        </div>
                        <div className="flex justify-between pt-3 font-bold text-sm text-[#0B0C0E]">
                          <span>{t(language, 'totalLiabilitiesEquityLabel')}</span>
                          <span className="font-mono tabular-nums">
                            {formatEtb(balanceSheet.totalLiabilitiesAndEquityEtb)}
                          </span>
                        </div>
                      </div>
                    </div>
                  </div>
                </div>
              )}

              {statementView === 'trial' && trialBalance && (
                <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
                  <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between">
                    <h2 className="font-display text-base font-bold text-[#0B0C0E]">
                      {t(language, 'trialBalanceLabel')} ({trialBalance.asOfDate})
                    </h2>
                    <span
                      className={`inline-flex items-center gap-1.5 px-2.5 py-1 rounded text-xs font-bold ${
                        trialBalance.isBalanced ? 'bg-emerald-50 text-emerald-700' : 'bg-red-50 text-red-700'
                      }`}
                    >
                      {trialBalance.isBalanced
                        ? t(language, 'journalBalancedLabel')
                        : `${t(language, 'journalUnbalancedLabel')} (${formatEtb(trialBalance.differenceEtb)})`}
                    </span>
                  </div>
                  <div className="overflow-x-auto">
                    <table className="w-full text-left border-collapse">
                      <thead>
                        <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                          <th className="py-3 px-4">{t(language, 'accountCodeLabel')}</th>
                          <th className="py-3 px-4">{t(language, 'accountNameEnLabel')}</th>
                          <th className="py-3 px-4">{t(language, 'accountTypeLabel')}</th>
                          <th className="py-3 px-4 text-right">{t(language, 'debitEtbLabel')}</th>
                          <th className="py-3 px-4 text-right">{t(language, 'creditEtbLabel')}</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100 text-xs">
                        {trialBalance.accounts.map((row) => (
                          <tr key={row.accountCode} className="hover:bg-neutral-50">
                            <td className="py-2.5 px-4 font-mono font-bold text-[#0B0C0E]">
                              {row.accountCode}
                            </td>
                            <td className="py-2.5 px-4 text-neutral-700">
                              {language === 'am' ? row.accountNameAm : row.accountName}
                            </td>
                            <td className="py-2.5 px-4 uppercase text-[11px] text-neutral-500">
                              {row.accountType}
                            </td>
                            <td className="py-2.5 px-4 text-right font-mono tabular-nums">
                              {formatEtb(row.debitTotalEtb)}
                            </td>
                            <td className="py-2.5 px-4 text-right font-mono tabular-nums">
                              {formatEtb(row.creditTotalEtb)}
                            </td>
                          </tr>
                        ))}
                        <tr className="bg-[#0B0C0E] text-white font-bold">
                          <td colSpan={3} className="py-3 px-4">
                            TOTALS
                          </td>
                          <td className="py-3 px-4 text-right font-mono text-[#FACC15] tabular-nums">
                            {formatEtb(trialBalance.totalDebitEtb)}
                          </td>
                          <td className="py-3 px-4 text-right font-mono text-[#FACC15] tabular-nums">
                            {formatEtb(trialBalance.totalCreditEtb)}
                          </td>
                        </tr>
                      </tbody>
                    </table>
                  </div>
                </div>
              )}

              {statementView === 'cashbank' && cashBankReport && (
                <div className="space-y-4">
                  <div className="grid grid-cols-1 sm:grid-cols-4 gap-4">
                    <div className="bg-white border border-neutral-200 rounded-xl p-4">
                      <p className="text-xs text-neutral-500">{t(language, 'accountCash')} (1010)</p>
                      <p className="font-mono text-lg font-bold text-[#0B0C0E] mt-1 tabular-nums">
                        {formatEtb(cashBankReport.cashBalanceEtb)}
                      </p>
                    </div>
                    <div className="bg-white border border-neutral-200 rounded-xl p-4">
                      <p className="text-xs text-neutral-500">{t(language, 'accountBank')} (1020)</p>
                      <p className="font-mono text-lg font-bold text-[#0B0C0E] mt-1 tabular-nums">
                        {formatEtb(cashBankReport.bankBalanceEtb)}
                      </p>
                    </div>
                    <div className="bg-white border border-neutral-200 rounded-xl p-4">
                      <p className="text-xs text-neutral-500">LC Margin (1500)</p>
                      <p className="font-mono text-lg font-bold text-amber-700 mt-1 tabular-nums">
                        {formatEtb(cashBankReport.lcMarginDepositEtb)}
                      </p>
                    </div>
                    <div className="bg-[#0B0C0E] text-white rounded-xl p-4">
                      <p className="text-xs text-neutral-300">{t(language, 'cashPositionTitle')}</p>
                      <p className="font-mono text-lg font-bold text-[#FACC15] mt-1 tabular-nums">
                        {formatEtb(cashBankReport.totalLiquidCashBankEtb)}
                      </p>
                    </div>
                  </div>
                  <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
                    <div className="overflow-x-auto">
                      <table className="w-full text-left border-collapse">
                        <thead>
                          <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                            <th className="py-3 px-4">{t(language, 'colDate')}</th>
                            <th className="py-3 px-4">JE #</th>
                            <th className="py-3 px-4">{t(language, 'fieldAccountLabel')}</th>
                            <th className="py-3 px-4">{t(language, 'colReason')}</th>
                            <th className="py-3 px-4 text-right">{t(language, 'debitEtbLabel')}</th>
                            <th className="py-3 px-4 text-right">{t(language, 'creditEtbLabel')}</th>
                          </tr>
                        </thead>
                        <tbody className="divide-y divide-neutral-100 text-xs">
                          {cashBankReport.movements.map((mv, idx) => (
                            <tr key={`${mv.entryNumber}-${idx}`} className="hover:bg-neutral-50">
                              <td className="py-2.5 px-4 font-mono text-neutral-500">{mv.entryDate}</td>
                              <td className="py-2.5 px-4 font-mono font-bold">{mv.entryNumber}</td>
                              <td className="py-2.5 px-4">
                                <span className="font-mono font-semibold mr-1">{mv.accountCode}</span>
                                {mv.accountName}
                              </td>
                              <td className="py-2.5 px-4 text-neutral-700">{mv.description}</td>
                              <td className="py-2.5 px-4 text-right font-mono text-emerald-700 tabular-nums">
                                {mv.inflowEtb > 0 ? `+${formatEtb(mv.inflowEtb)}` : '—'}
                              </td>
                              <td className="py-2.5 px-4 text-right font-mono text-red-700 tabular-nums">
                                {mv.outflowEtb > 0 ? `-${formatEtb(mv.outflowEtb)}` : '—'}
                              </td>
                            </tr>
                          ))}
                        </tbody>
                      </table>
                    </div>
                  </div>
                </div>
              )}

              {statementView === 'valuation' && inventoryValuation && (
                <div className="space-y-4">
                  <div
                    className={`rounded-xl border p-4 flex flex-wrap items-center justify-between gap-3 ${
                      inventoryValuation.hasVariance
                        ? 'bg-red-50 border-red-300 text-red-900'
                        : 'bg-emerald-50 border-emerald-200 text-emerald-900'
                    }`}
                  >
                    <div className="flex items-center gap-2 text-xs font-bold">
                      {inventoryValuation.hasVariance ? (
                        <AlertTriangle className="w-4 h-4 text-red-700" />
                      ) : (
                        <CheckCircle2 className="w-4 h-4 text-emerald-700" />
                      )}
                      <span>
                        {t(language, 'inventoryValuationLabel')} ({inventoryValuation.asOfDate}) ·{' '}
                        {inventoryValuation.hasVariance
                          ? t(language, 'varianceDetectedBadge')
                          : t(language, 'reconciledBadge')}
                      </span>
                    </div>
                    <button
                      type="button"
                      onClick={() => {
                        const csvRows = [
                          [
                            csvCell('Product'),
                            csvCell('Model'),
                            csvCell('Warehouse'),
                            csvCell('Qty On Hand'),
                            csvCell('Weighted Cost (ETB)'),
                            csvCell('Total Value (ETB)'),
                          ].join(','),
                          ...inventoryValuation.rows.map((r) =>
                            [
                              csvCell(r.productName),
                              csvCell(r.modelNumber),
                              csvCell(r.warehouseName),
                              csvCell(r.quantityOnHand),
                              csvCell(r.weightedUnitCostEtb),
                              csvCell(r.totalValueEtb),
                            ].join(','),
                          ),
                          [
                            csvCell('SUBLEDGER TOTAL'),
                            csvCell(''),
                            csvCell(''),
                            csvCell(inventoryValuation.totalUnits),
                            csvCell(''),
                            csvCell(inventoryValuation.subledgerTotalEtb),
                          ].join(','),
                          [
                            csvCell('GL INVENTORY (1400)'),
                            csvCell(''),
                            csvCell(''),
                            csvCell(''),
                            csvCell(''),
                            csvCell(inventoryValuation.glInventoryEtb),
                          ].join(','),
                          [
                            csvCell('VARIANCE'),
                            csvCell(''),
                            csvCell(''),
                            csvCell(''),
                            csvCell(''),
                            csvCell(inventoryValuation.varianceEtb),
                          ].join(','),
                        ].join('\n');
                        triggerCsvDownload('beu_erp_inventory_valuation_gl1400.csv', csvRows);
                      }}
                      className="inline-flex items-center gap-1.5 px-3 py-1.5 rounded-lg bg-white border border-neutral-300 text-xs font-semibold text-[#0B0C0E] hover:bg-neutral-50 cursor-pointer"
                    >
                      <Download className="w-3.5 h-3.5" />
                      <span>{t(language, 'exportProductsCsv')}</span>
                    </button>
                  </div>

                  <div className="grid grid-cols-1 sm:grid-cols-3 gap-4">
                    <div className="bg-white border border-neutral-200 rounded-xl p-4">
                      <p className="text-xs text-neutral-500">{t(language, 'glInventory1400Label')}</p>
                      <p className="font-mono text-lg font-bold text-[#0B0C0E] mt-1 tabular-nums">
                        {formatEtb(inventoryValuation.glInventoryEtb)}
                      </p>
                    </div>
                    <div className="bg-white border border-neutral-200 rounded-xl p-4">
                      <p className="text-xs text-neutral-500">{t(language, 'subledgerValuationLabel')}</p>
                      <p className="font-mono text-lg font-bold text-[#0B0C0E] mt-1 tabular-nums">
                        {formatEtb(inventoryValuation.subledgerTotalEtb)}
                      </p>
                    </div>
                    <div className="bg-white border border-neutral-200 rounded-xl p-4">
                      <p className="text-xs text-neutral-500">{t(language, 'varianceLabel')}</p>
                      <p
                        className={`font-mono text-lg font-bold mt-1 tabular-nums ${
                          inventoryValuation.hasVariance ? 'text-red-700' : 'text-emerald-700'
                        }`}
                      >
                        {formatEtb(inventoryValuation.varianceEtb)}
                      </p>
                    </div>
                  </div>

                  <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
                    <div className="overflow-x-auto">
                      <table className="w-full text-left border-collapse">
                        <thead>
                          <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                            <th className="py-3 px-4">{t(language, 'colProduct')}</th>
                            <th className="py-3 px-4">{t(language, 'colWarehouse')}</th>
                            <th className="py-3 px-4 text-right">{t(language, 'colOnHand')}</th>
                            <th className="py-3 px-4 text-right">{t(language, 'weightedCostLabel')}</th>
                            <th className="py-3 px-4 text-right">{t(language, 'colTotalEtb')}</th>
                          </tr>
                        </thead>
                        <tbody className="divide-y divide-neutral-100 text-xs">
                          {inventoryValuation.rows.map((row) => (
                            <tr key={`${row.productId}-${row.warehouseId}`} className="hover:bg-neutral-50">
                              <td className="py-2.5 px-4">
                                <div className="font-semibold text-[#0B0C0E]">{row.productName}</div>
                                <div className="font-mono text-[11px] text-neutral-500">{row.modelNumber}</div>
                              </td>
                              <td className="py-2.5 px-4 text-neutral-700">{row.warehouseName}</td>
                              <td className="py-2.5 px-4 text-right font-mono tabular-nums">
                                {formatInteger(row.quantityOnHand)}
                              </td>
                              <td className="py-2.5 px-4 text-right font-mono tabular-nums">
                                {formatEtb(row.weightedUnitCostEtb)}
                              </td>
                              <td className="py-2.5 px-4 text-right font-mono font-bold tabular-nums">
                                {formatEtb(row.totalValueEtb)}
                              </td>
                            </tr>
                          ))}
                          <tr className="bg-[#0B0C0E] text-white font-bold">
                            <td colSpan={2} className="py-3 px-4">TOTALS</td>
                            <td className="py-3 px-4 text-right font-mono text-[#FACC15] tabular-nums">
                              {formatInteger(inventoryValuation.totalUnits)}
                            </td>
                            <td className="py-3 px-4 text-right font-mono text-neutral-400">—</td>
                            <td className="py-3 px-4 text-right font-mono text-[#FACC15] tabular-nums">
                              {formatEtb(inventoryValuation.subledgerTotalEtb)}
                            </td>
                          </tr>
                        </tbody>
                      </table>
                    </div>
                  </div>
                </div>
              )}
            </>
          ) : (
            /* Offline / Local Mode Fallback */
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
                      {formatEtb(localSummary.grossSalesRevenueEtb)}
                    </span>
                  </div>
                  <div className="px-6 py-3 flex justify-between">
                    <span className="text-neutral-600">{t(language, 'pnlVatCollected')}</span>
                    <span className="font-mono text-neutral-700 tabular-nums">
                      ({formatEtb(localSummary.taxCollectedEtb)})
                    </span>
                  </div>
                  <div className="px-6 py-3 flex justify-between bg-[#F9FAFB] font-semibold">
                    <span className="text-[#0B0C0E]">{t(language, 'kpiNetSales')}</span>
                    <span className="font-mono tabular-nums">{formatEtb(localSummary.netSalesRevenueEtb)}</span>
                  </div>
                  <div className="px-6 py-3 flex justify-between">
                    <span className="text-neutral-600">{t(language, 'pnlCogs')}</span>
                    <span className="font-mono text-neutral-700 tabular-nums">
                      ({formatEtb(localSummary.cogsEtb)})
                    </span>
                  </div>
                  <div className="px-6 py-3 flex justify-between bg-[#F9FAFB] font-semibold">
                    <span className="text-[#0B0C0E]">{t(language, 'kpiGrossProfit')}</span>
                    <span className="font-mono text-emerald-700 tabular-nums">
                      {formatEtb(localSummary.grossProfitEtb)}
                    </span>
                  </div>
                  <div className="px-6 py-3 flex justify-between">
                    <span className="text-neutral-600">{t(language, 'kpiTotalExpenses')}</span>
                    <span className="font-mono text-red-700 tabular-nums">
                      ({formatEtb(localSummary.totalExpensesEtb)})
                    </span>
                  </div>
                  <div className="px-6 py-4 flex justify-between bg-[#0B0C0E] text-white font-bold">
                    <span>{t(language, 'kpiNetProfit')}</span>
                    <span className="font-mono text-[#FACC15] tabular-nums">
                      {formatEtb(localSummary.netProfitEtb)}
                    </span>
                  </div>
                </div>
              </div>
              <div className="lg:col-span-5 bg-white border border-neutral-200 rounded-xl overflow-hidden">
                <div className="px-6 py-4 border-b border-neutral-200 flex items-center justify-between">
                  <h2 className="font-display text-base font-bold text-[#0B0C0E]">
                    {t(language, 'tabCashBankLedger')}
                  </h2>
                  <select
                    value={accountFilter}
                    onChange={(e) => setAccountFilter(e.target.value as 'all' | FinancialAccount)}
                    className="px-2.5 py-1 text-xs border border-neutral-300 rounded-lg bg-white"
                  >
                    <option value="all">{t(language, 'allAccountsFilter')}</option>
                    <option value="Cash">{t(language, 'accountCash')}</option>
                    <option value="Bank">{t(language, 'accountBank')}</option>
                  </select>
                </div>
                <div className="divide-y divide-neutral-100 text-xs max-h-96 overflow-y-auto">
                  {filteredLocalLedger.map((entry) => (
                    <div key={entry.id} className="px-5 py-3 flex justify-between gap-3">
                      <div>
                        <div className="font-semibold text-[#0B0C0E]">{entry.description}</div>
                        <div className="text-[11px] text-neutral-500">
                          {entry.account} · {entry.sourceType}
                        </div>
                      </div>
                      <span
                        className={`font-mono font-bold whitespace-nowrap ${
                          entry.entryType === 'Inflow' ? 'text-emerald-700' : 'text-red-700'
                        }`}
                      >
                        {entry.entryType === 'Inflow' ? (
                          <ArrowDownLeft className="w-3 h-3 inline mr-1" />
                        ) : (
                          <ArrowUpRight className="w-3 h-3 inline mr-1" />
                        )}
                        {formatEtb(entry.amountEtb)}
                      </span>
                    </div>
                  ))}
                </div>
              </div>
            </div>
          )}
        </div>
      )}

      {/* General Journal Tab */}
      {supabaseMode && activeTab === 'journal' && (
        <div className="space-y-4">
          {journalEntries.length === 0 ? (
            <div className="bg-white border border-neutral-200 rounded-xl p-10 text-center">
              <p className="text-sm font-semibold text-[#0B0C0E]">{t(language, 'noLedgerEntries')}</p>
            </div>
          ) : (
            journalEntries.map((je) => {
              const canReverse =
                permissions.canManageExpenses &&
                !je.reversedByEntryId &&
                je.sourceType !== 'reversal';
              return (
                <div key={je.id} className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
                  <div className="px-5 py-3 bg-[#F9FAFB] border-b border-neutral-200 flex flex-wrap items-center justify-between gap-2 text-xs">
                    <div className="flex flex-wrap items-center gap-3">
                      <span className="font-mono font-bold text-[#0B0C0E]">{je.entryNumber}</span>
                      <span className="font-mono text-neutral-500">{je.entryDate}</span>
                      <span className="px-2 py-0.5 rounded bg-neutral-200 text-neutral-800 font-mono text-[11px]">
                        {je.sourceType}
                      </span>
                      <span className="font-semibold text-[#0B0C0E]">{je.description}</span>
                    </div>
                    <div className="flex items-center gap-3">
                      {je.reversedByEntryNumber && (
                        <span className="px-2 py-0.5 rounded bg-purple-50 text-purple-700 font-mono text-[11px] font-semibold">
                          Reversed by {je.reversedByEntryNumber}
                        </span>
                      )}
                      <span className="text-neutral-500">{je.postedByName}</span>
                      {canReverse && (
                        <button
                          type="button"
                          onClick={() => {
                            setReverseTarget(je);
                            setReverseReason('');
                            setReverseDate(new Date().toISOString().slice(0, 10));
                          }}
                          className="inline-flex items-center gap-1 px-2.5 py-1 rounded border border-neutral-300 bg-white text-[11px] font-semibold text-neutral-700 hover:bg-neutral-100 cursor-pointer"
                        >
                          <RotateCcw className="w-3 h-3" />
                          <span>{t(language, 'reverseEntryBtn')}</span>
                        </button>
                      )}
                    </div>
                  </div>
                  <div className="overflow-x-auto">
                    <table className="w-full text-left border-collapse text-xs">
                      <thead>
                        <tr className="border-b border-neutral-100 text-[11px] text-neutral-500">
                          <th className="py-2 px-5">{t(language, 'accountCodeLabel')}</th>
                          <th className="py-2 px-5">{t(language, 'accountNameEnLabel')}</th>
                          <th className="py-2 px-5 text-right">{t(language, 'debitEtbLabel')}</th>
                          <th className="py-2 px-5 text-right">{t(language, 'creditEtbLabel')}</th>
                        </tr>
                      </thead>
                      <tbody className="divide-y divide-neutral-100">
                        {je.lines.map((line, i) => (
                          <tr key={line.id ?? `${je.id}-${i}`}>
                            <td className="py-2 px-5 font-mono font-semibold text-[#0B0C0E]">
                              {line.accountCode}
                            </td>
                            <td className="py-2 px-5 text-neutral-700">{line.accountName}</td>
                            <td className="py-2 px-5 text-right font-mono tabular-nums">
                              {line.debitEtb > 0 ? formatEtb(line.debitEtb) : '—'}
                            </td>
                            <td className="py-2 px-5 text-right font-mono tabular-nums">
                              {line.creditEtb > 0 ? formatEtb(line.creditEtb) : '—'}
                            </td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                </div>
              );
            })
          )}
        </div>
      )}

      {/* Chart of Accounts Tab */}
      {supabaseMode && activeTab === 'coa' && (
        <div className="space-y-4">
          <div className="flex justify-end no-print">
            {permissions.canManageExpenses && (
              <button
                type="button"
                onClick={() => {
                  setCoaEditing(null);
                  setCoaCode('');
                  setCoaName('');
                  setCoaNameAm('');
                  setCoaType('expense');
                  setCoaNormal('debit');
                  setCoaDesc('');
                  setCoaModalOpen(true);
                }}
                className="inline-flex items-center gap-2 px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] cursor-pointer"
              >
                <Plus className="w-4 h-4" />
                <span>{t(language, 'addCoaAccountBtn')}</span>
              </button>
            )}
          </div>
          <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
            <div className="overflow-x-auto">
              <table className="w-full text-left border-collapse">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-3 px-4">{t(language, 'accountCodeLabel')}</th>
                    <th className="py-3 px-4">{t(language, 'accountNameEnLabel')}</th>
                    <th className="py-3 px-4">{t(language, 'accountTypeLabel')}</th>
                    <th className="py-3 px-4">{t(language, 'normalBalanceLabel')}</th>
                    <th className="py-3 px-4 text-right">Postings</th>
                    <th className="py-3 px-4 text-right">Net Balance</th>
                    <th className="py-3 px-4">{t(language, 'colStatus')}</th>
                    <th className="py-3 px-4 text-right">{t(language, 'colActions')}</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100 text-xs">
                  {coaAccounts.map((acc) => (
                    <tr key={acc.code} className="hover:bg-neutral-50">
                      <td className="py-3 px-4 font-mono font-bold text-[#0B0C0E]">{acc.code}</td>
                      <td className="py-3 px-4">
                        <div className="font-semibold text-[#0B0C0E]">{acc.name}</div>
                        <div className="text-[11px] text-neutral-500">{acc.nameAm}</div>
                      </td>
                      <td className="py-3 px-4 uppercase text-[11px] text-neutral-600">{acc.accountType}</td>
                      <td className="py-3 px-4 uppercase text-[11px] text-neutral-600">{acc.normalBalance}</td>
                      <td className="py-3 px-4 text-right font-mono tabular-nums">{acc.lineCount}</td>
                      <td className="py-3 px-4 text-right font-mono font-semibold tabular-nums whitespace-nowrap">
                        {formatEtb(acc.netBalanceEtb)}
                      </td>
                      <td className="py-3 px-4 space-x-1 whitespace-nowrap">
                        <span
                          className={`px-2 py-0.5 rounded text-[11px] font-semibold ${
                            acc.isSystem
                              ? 'bg-neutral-200 text-neutral-800'
                              : 'bg-blue-50 text-blue-700'
                          }`}
                        >
                          {acc.isSystem ? t(language, 'coaSystemBadge') : t(language, 'coaCustomBadge')}
                        </span>
                        <span
                          className={`px-2 py-0.5 rounded text-[11px] font-semibold ${
                            acc.isActive ? 'bg-emerald-50 text-emerald-700' : 'bg-red-50 text-red-700'
                          }`}
                        >
                          {acc.isActive ? t(language, 'coaActiveBadge') : t(language, 'coaInactiveBadge')}
                        </span>
                      </td>
                      <td className="py-3 px-4 text-right whitespace-nowrap space-x-1.5">
                        {permissions.canManageExpenses && (
                          <>
                            <button
                              type="button"
                              onClick={() => {
                                setCoaEditing(acc);
                                setCoaCode(acc.code);
                                setCoaName(acc.name);
                                setCoaNameAm(acc.nameAm);
                                setCoaType(acc.accountType);
                                setCoaNormal(acc.normalBalance);
                                setCoaDesc(acc.description);
                                setCoaModalOpen(true);
                              }}
                              className="px-2 py-1 rounded border border-neutral-300 text-[11px] font-semibold hover:bg-neutral-100 cursor-pointer"
                            >
                              {t(language, 'editCoaAccountBtn')}
                            </button>
                            {!acc.isSystem && (
                              <button
                                type="button"
                                disabled={busy}
                                onClick={() => void handleToggleCoaActive(acc)}
                                className="px-2 py-1 rounded border border-neutral-300 text-[11px] font-semibold hover:bg-neutral-100 cursor-pointer"
                              >
                                {acc.isActive
                                  ? t(language, 'deactivateAccountBtn')
                                  : t(language, 'reactivateAccountBtn')}
                              </button>
                            )}
                            {!acc.isSystem && acc.lineCount === 0 && (
                              <button
                                type="button"
                                disabled={busy}
                                onClick={() => void handleDeleteCoa(acc.code)}
                                className="inline-flex items-center gap-1 px-2 py-1 rounded border border-red-200 text-[11px] font-semibold text-red-700 hover:bg-red-50 cursor-pointer"
                              >
                                <Trash2 className="w-3 h-3" />
                                <span>{t(language, 'deleteAccountBtn')}</span>
                              </button>
                            )}
                          </>
                        )}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      )}

      {/* Accounting Periods Tab */}
      {supabaseMode && activeTab === 'periods' && (
        <div className="space-y-4">
          {permissions.canManageExpenses && (
            <form
              onSubmit={handleClosePeriodSubmit}
              className="bg-white border border-neutral-200 rounded-xl p-5 space-y-4"
            >
              {reconciliation && !reconciliation.isReconciled && (
                <div className="p-3.5 rounded-lg bg-red-50 border border-red-200 text-xs text-red-900 space-y-2">
                  <div className="flex items-center gap-2 font-bold">
                    <AlertTriangle className="w-4 h-4 text-red-700 shrink-0" />
                    <span>{t(language, 'periodCloseVarianceWarning')}</span>
                  </div>
                  {isSuperAdmin && (
                    <div className="space-y-2 pt-1">
                      <label className="flex items-center gap-2 font-semibold cursor-pointer">
                        <input
                          type="checkbox"
                          checked={closeOverride}
                          onChange={(e) => setCloseOverride(e.target.checked)}
                          className="w-4 h-4 accent-red-700"
                        />
                        <span>{t(language, 'periodCloseOverrideCheck')}</span>
                      </label>
                      {closeOverride && (
                        <div>
                          <label className="block text-[11px] font-semibold mb-1">
                            {t(language, 'periodCloseOverrideReasonLabel')}
                          </label>
                          <input
                            type="text"
                            required={closeOverride}
                            value={closeOverrideReason}
                            onChange={(e) => setCloseOverrideReason(e.target.value)}
                            placeholder="Audited super_admin override justification..."
                            className="w-full px-3 py-2 text-xs bg-white border border-red-300 rounded-lg"
                          />
                        </div>
                      )}
                    </div>
                  )}
                </div>
              )}
              <div className="flex flex-wrap items-end gap-3">
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'periodYearLabel')}
                  </label>
                  <input
                    type="number"
                    min="2000"
                    max="2100"
                    required
                    value={closeYear}
                    onChange={(e) => setCloseYear(e.target.value)}
                    className="w-24 px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'periodMonthLabel')}
                  </label>
                  <input
                    type="number"
                    min="1"
                    max="12"
                    required
                    value={closeMonth}
                    onChange={(e) => setCloseMonth(e.target.value)}
                    className="w-20 px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div className="flex-1 min-w-[200px]">
                  <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                    {t(language, 'colReason')}
                  </label>
                  <input
                    type="text"
                    value={closeNotes}
                    onChange={(e) => setCloseNotes(e.target.value)}
                    placeholder="Month-end close verified"
                    className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg"
                  />
                </div>
                <button
                  type="submit"
                  disabled={
                    busy ||
                    (Boolean(reconciliation && !reconciliation.isReconciled) &&
                      (!isSuperAdmin || !closeOverride || closeOverrideReason.trim().length < 3))
                  }
                  className="inline-flex items-center gap-1.5 px-4 py-2.5 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold hover:bg-neutral-800 disabled:opacity-50 cursor-pointer"
                >
                  <Lock className="w-3.5 h-3.5" />
                  <span>{t(language, 'closePeriodBtn')}</span>
                </button>
              </div>
            </form>
          )}

          <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
            <table className="w-full text-left border-collapse">
              <thead>
                <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                  <th className="py-3 px-4">{t(language, 'tabAccountingPeriods')}</th>
                  <th className="py-3 px-4">{t(language, 'colStatus')}</th>
                  <th className="py-3 px-4 text-right">Journals</th>
                  <th className="py-3 px-4">{t(language, 'colUser')}</th>
                  <th className="py-3 px-4">{t(language, 'colReason')}</th>
                  <th className="py-3 px-4 text-right">{t(language, 'colActions')}</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-100 text-xs">
                {accountingPeriods.map((p) => (
                  <tr key={p.periodLabel} className="hover:bg-neutral-50">
                    <td className="py-3 px-4 font-mono font-bold text-[#0B0C0E]">{p.periodLabel}</td>
                    <td className="py-3 px-4">
                      <span
                        className={`px-2 py-0.5 rounded font-semibold ${
                          p.status === 'closed'
                            ? 'bg-red-50 text-red-700'
                            : 'bg-emerald-50 text-emerald-700'
                        }`}
                      >
                        {p.status === 'closed'
                          ? t(language, 'periodStatusClosed')
                          : t(language, 'periodStatusOpen')}
                      </span>
                    </td>
                    <td className="py-3 px-4 text-right font-mono tabular-nums">{p.journalCount}</td>
                    <td className="py-3 px-4 text-neutral-600">
                      {p.status === 'closed' ? p.closedByName || '—' : p.reopenedByName || '—'}
                    </td>
                    <td className="py-3 px-4 text-neutral-600">
                      {p.status === 'closed' ? p.notes || '—' : p.reopenReason || p.notes || '—'}
                    </td>
                    <td className="py-3 px-4 text-right">
                      {isSuperAdmin && p.status === 'closed' && (
                        <button
                          type="button"
                          onClick={() => {
                            setReopenTarget(p);
                            setReopenReason('');
                          }}
                          className="inline-flex items-center gap-1 px-2.5 py-1 rounded border border-neutral-300 text-xs font-semibold hover:bg-neutral-100 cursor-pointer"
                        >
                          <Unlock className="w-3.5 h-3.5" />
                          <span>{t(language, 'reopenPeriodBtn')}</span>
                        </button>
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      )}

      {/* Reconciliation Check Tab */}
      {supabaseMode && activeTab === 'reconciliation' && reconciliation && (
        <div className="space-y-4">
          <div
            className={`rounded-xl border p-4 flex items-center justify-between ${
              reconciliation.isReconciled
                ? 'bg-emerald-50 border-emerald-200 text-emerald-800'
                : 'bg-red-50 border-red-200 text-red-800'
            }`}
          >
            <div className="flex items-center gap-2 text-sm font-bold">
              {reconciliation.isReconciled ? (
                <CheckCircle2 className="w-5 h-5" />
              ) : (
                <AlertTriangle className="w-5 h-5" />
              )}
              <span>
                {reconciliation.isReconciled
                  ? t(language, 'reconciledBadge')
                  : t(language, 'varianceDetectedBadge')}
              </span>
            </div>
            <span className="font-mono text-xs">{new Date(reconciliation.checkedAt).toLocaleString()}</span>
          </div>

          <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
            <table className="w-full text-left border-collapse">
              <thead>
                <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                  <th className="py-3 px-4">{t(language, 'tabReconciliation')}</th>
                  <th className="py-3 px-4 text-right">{t(language, 'journalTotalLabel')}</th>
                  <th className="py-3 px-4 text-right">{t(language, 'subledgerTotalLabel')}</th>
                  <th className="py-3 px-4 text-right">{t(language, 'varianceLabel')}</th>
                  <th className="py-3 px-4">{t(language, 'colStatus')}</th>
                </tr>
              </thead>
              <tbody className="divide-y divide-neutral-100 text-xs">
                {reconciliation.checks.map((chk) => (
                  <tr key={chk.key} className="hover:bg-neutral-50">
                    <td className="py-3 px-4 font-semibold text-[#0B0C0E]">{chk.label}</td>
                    <td className="py-3 px-4 text-right font-mono tabular-nums">
                      {formatEtb(chk.journalEtb)}
                    </td>
                    <td className="py-3 px-4 text-right font-mono tabular-nums">
                      {formatEtb(chk.subledgerEtb)}
                    </td>
                    <td
                      className={`py-3 px-4 text-right font-mono font-bold tabular-nums ${
                        chk.matched ? 'text-emerald-700' : 'text-red-700'
                      }`}
                    >
                      {formatEtb(chk.varianceEtb)}
                    </td>
                    <td className="py-3 px-4">
                      <span
                        className={`px-2 py-0.5 rounded font-semibold ${
                          chk.matched ? 'bg-emerald-50 text-emerald-700' : 'bg-red-50 text-red-700'
                        }`}
                      >
                        {chk.matched ? t(language, 'reconciledBadge') : t(language, 'varianceDetectedBadge')}
                      </span>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      )}

      {/* AR / AP Aging & Unrealized FX Tab */}
      {supabaseMode && activeTab === 'aging' && (
        <div className="space-y-6">
          {arApAging && (
            <>
              <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
                <div className="px-6 py-4 border-b border-neutral-200">
                  <h2 className="font-display text-base font-bold text-[#0B0C0E]">
                    {t(language, 'arAgingTitle')} ({arApAging.asOfDate})
                  </h2>
                </div>
                <div className="overflow-x-auto">
                  <table className="w-full text-left border-collapse text-xs">
                    <thead>
                      <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                        <th className="py-3 px-4">{t(language, 'colCustomer')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'creditLimitLabel')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'bucket030')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'bucket3160')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'bucket6190')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'bucket90Plus')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'colTotalEtb')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'colActions')}</th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-neutral-100">
                      {arApAging.arRows.map((row) => (
                        <tr key={row.partyId} className="hover:bg-neutral-50">
                          <td className="py-3 px-4 font-semibold text-[#0B0C0E]">{row.partyName}</td>
                          <td className="py-3 px-4 text-right font-mono tabular-nums">
                            {row.creditLimitEtb ? formatEtb(row.creditLimitEtb) : '—'}
                          </td>
                          <td className="py-3 px-4 text-right font-mono tabular-nums">
                            {formatEtb(row.bucket030Etb)}
                          </td>
                          <td className="py-3 px-4 text-right font-mono tabular-nums">
                            {formatEtb(row.bucket3160Etb)}
                          </td>
                          <td className="py-3 px-4 text-right font-mono tabular-nums">
                            {formatEtb(row.bucket6190Etb)}
                          </td>
                          <td className="py-3 px-4 text-right font-mono tabular-nums text-red-700">
                            {formatEtb(row.bucket90PlusEtb)}
                          </td>
                          <td className="py-3 px-4 text-right font-mono font-bold tabular-nums">
                            {formatEtb(row.totalDueEtb)}
                          </td>
                          <td className="py-3 px-4 text-right">
                            <button
                              type="button"
                              onClick={() => void handleOpenCustomerStatement(row.partyId)}
                              className="px-2.5 py-1 rounded border border-neutral-300 text-[11px] font-semibold hover:bg-neutral-100 cursor-pointer"
                            >
                              {t(language, 'customerStatementBtn')}
                            </button>
                          </td>
                        </tr>
                      ))}
                      <tr className="bg-[#F6F7F9] font-bold">
                        <td colSpan={2} className="py-3 px-4">TOTAL AR</td>
                        <td className="py-3 px-4 text-right font-mono tabular-nums">
                          {formatEtb(arApAging.arTotals.bucket030Etb)}
                        </td>
                        <td className="py-3 px-4 text-right font-mono tabular-nums">
                          {formatEtb(arApAging.arTotals.bucket3160Etb)}
                        </td>
                        <td className="py-3 px-4 text-right font-mono tabular-nums">
                          {formatEtb(arApAging.arTotals.bucket6190Etb)}
                        </td>
                        <td className="py-3 px-4 text-right font-mono tabular-nums">
                          {formatEtb(arApAging.arTotals.bucket90PlusEtb)}
                        </td>
                        <td className="py-3 px-4 text-right font-mono tabular-nums">
                          {formatEtb(arApAging.arTotals.totalDueEtb)}
                        </td>
                        <td />
                      </tr>
                    </tbody>
                  </table>
                </div>
              </div>

              <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
                <div className="px-6 py-4 border-b border-neutral-200">
                  <h2 className="font-display text-base font-bold text-[#0B0C0E]">
                    {t(language, 'apAgingTitle')} ({arApAging.asOfDate})
                  </h2>
                </div>
                <div className="overflow-x-auto">
                  <table className="w-full text-left border-collapse text-xs">
                    <thead>
                      <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                        <th className="py-3 px-4">{t(language, 'colSupplier')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'bucket030')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'bucket3160')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'bucket6190')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'bucket90Plus')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'colTotalEtb')}</th>
                        <th className="py-3 px-4 text-right">{t(language, 'colActions')}</th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-neutral-100">
                      {arApAging.apRows.map((row) => (
                        <tr key={row.partyId} className="hover:bg-neutral-50">
                          <td className="py-3 px-4 font-semibold text-[#0B0C0E]">{row.partyName}</td>
                          <td className="py-3 px-4 text-right font-mono tabular-nums">
                            {formatEtb(row.bucket030Etb)}
                          </td>
                          <td className="py-3 px-4 text-right font-mono tabular-nums">
                            {formatEtb(row.bucket3160Etb)}
                          </td>
                          <td className="py-3 px-4 text-right font-mono tabular-nums">
                            {formatEtb(row.bucket6190Etb)}
                          </td>
                          <td className="py-3 px-4 text-right font-mono tabular-nums text-red-700">
                            {formatEtb(row.bucket90PlusEtb)}
                          </td>
                          <td className="py-3 px-4 text-right font-mono font-bold tabular-nums">
                            {formatEtb(row.totalDueEtb)}
                          </td>
                          <td className="py-3 px-4 text-right">
                            <button
                              type="button"
                              onClick={() => void handleOpenSupplierStatement(row.partyId)}
                              className="px-2.5 py-1 rounded border border-neutral-300 text-[11px] font-semibold hover:bg-neutral-100 cursor-pointer"
                            >
                              {t(language, 'supplierStatementBtn')}
                            </button>
                          </td>
                        </tr>
                      ))}
                      <tr className="bg-[#F6F7F9] font-bold">
                        <td className="py-3 px-4">TOTAL AP</td>
                        <td className="py-3 px-4 text-right font-mono tabular-nums">
                          {formatEtb(arApAging.apTotals.bucket030Etb)}
                        </td>
                        <td className="py-3 px-4 text-right font-mono tabular-nums">
                          {formatEtb(arApAging.apTotals.bucket3160Etb)}
                        </td>
                        <td className="py-3 px-4 text-right font-mono tabular-nums">
                          {formatEtb(arApAging.apTotals.bucket6190Etb)}
                        </td>
                        <td className="py-3 px-4 text-right font-mono tabular-nums">
                          {formatEtb(arApAging.apTotals.bucket90PlusEtb)}
                        </td>
                        <td className="py-3 px-4 text-right font-mono tabular-nums">
                          {formatEtb(arApAging.apTotals.totalDueEtb)}
                        </td>
                        <td />
                      </tr>
                    </tbody>
                  </table>
                </div>
              </div>
            </>
          )}

          {/* Unrealized FX Revaluation Report */}
          <div className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
            <div className="px-6 py-4 border-b border-neutral-200 flex flex-wrap items-center justify-between gap-3">
              <h2 className="font-display text-base font-bold text-[#0B0C0E]">
                {t(language, 'unrealizedFxTitle')}
              </h2>
              <div className="flex flex-wrap items-center gap-2">
                {FOREIGN_CURRENCIES.map((cur) => (
                  <label key={cur} className="inline-flex items-center gap-1 text-xs">
                    <span className="font-mono font-bold">{cur}:</span>
                    <input
                      type="number"
                      step="0.01"
                      min="0.01"
                      value={spotRates[cur] ?? ''}
                      onChange={(e) =>
                        setSpotRates((prev) => ({
                          ...prev,
                          [cur]: Math.max(0.01, Number(e.target.value) || 1),
                        }))
                      }
                      className="w-20 px-2 py-1 text-xs font-mono border border-neutral-300 rounded"
                    />
                  </label>
                ))}
                <button
                  type="button"
                  onClick={() => void loadAccountingData()}
                  className="px-3 py-1.5 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold cursor-pointer"
                >
                  {t(language, 'recalculateFxBtn')}
                </button>
              </div>
            </div>
            {unrealizedFx && (
              <div className="overflow-x-auto">
                <table className="w-full text-left border-collapse text-xs">
                  <thead>
                    <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                      <th className="py-3 px-4">{t(language, 'colPoNumber')}</th>
                      <th className="py-3 px-4">{t(language, 'colSupplier')}</th>
                      <th className="py-3 px-4 text-right">{t(language, 'foreignAmountLabel')}</th>
                      <th className="py-3 px-4 text-right">{t(language, 'bookedRateLabel')}</th>
                      <th className="py-3 px-4 text-right">{t(language, 'spotRateLabel')}</th>
                      <th className="py-3 px-4 text-right">{t(language, 'unrealizedFxVarianceLabel')}</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-neutral-100">
                    {unrealizedFx.rows.map((row) => (
                      <tr key={row.poId} className="hover:bg-neutral-50">
                        <td className="py-2.5 px-4 font-mono font-bold">{row.poNumber}</td>
                        <td className="py-2.5 px-4">{row.supplierName}</td>
                        <td className="py-2.5 px-4 text-right font-mono tabular-nums">
                          {row.openForeign.toFixed(2)} {row.currency}
                        </td>
                        <td className="py-2.5 px-4 text-right font-mono tabular-nums">
                          {row.bookedRate.toFixed(2)}
                        </td>
                        <td className="py-2.5 px-4 text-right font-mono tabular-nums">
                          {row.spotRate.toFixed(2)}
                        </td>
                        <td
                          className={`py-2.5 px-4 text-right font-mono font-bold tabular-nums ${
                            row.unrealizedGainLossEtb >= 0 ? 'text-emerald-700' : 'text-red-700'
                          }`}
                        >
                          {formatEtb(row.unrealizedGainLossEtb)}
                        </td>
                      </tr>
                    ))}
                    <tr className="bg-[#0B0C0E] text-white font-bold">
                      <td colSpan={5} className="py-3 px-4">
                        {t(language, 'unrealizedFxVarianceLabel')}
                      </td>
                      <td className="py-3 px-4 text-right font-mono text-[#FACC15] tabular-nums">
                        {formatEtb(unrealizedFx.totalUnrealizedGainLossEtb)}
                      </td>
                    </tr>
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
                        <div>{formatEtb(exp.amountEtb)}</div>
                        {(exp.vatInputEtb ?? 0) > 0 && (
                          <div className="text-[10px] font-normal text-neutral-500">
                            + VAT Input (1350): {formatEtb(exp.vatInputEtb ?? 0)}
                          </div>
                        )}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </div>
      )}

      {/* Tax, Period Lock & Landed Cost Allocation Settings */}
      {activeTab === 'settings' && (
        <div className="bg-white border border-neutral-200 rounded-xl p-6 max-w-lg">
          <div className="flex items-center gap-2 mb-4">
            <Settings className="w-4 h-4 text-[#CA8A04]" />
            <h2 className="font-display text-base font-bold text-[#0B0C0E]">
              {t(language, 'tabTaxSettings')}
            </h2>
          </div>
          <form onSubmit={handleSettingsSubmit} className="space-y-4">
            {savedNotice && (
              <div
                ref={feedbackRef}
                role="status"
                className="p-3 rounded-lg bg-emerald-50 border border-emerald-200 text-xs text-emerald-700"
              >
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
            {supabaseMode && (
              <div>
                <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                  {t(language, 'landedCostAllocationLabel')}
                </label>
                <select
                  value={allocationMethodInput}
                  onChange={(e) => setAllocationMethodInput(e.target.value as 'value' | 'weight')}
                  disabled={!permissions.canManageExpenses}
                  className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                >
                  <option value="value">{t(language, 'allocationByValue')}</option>
                  <option value="weight">{t(language, 'allocationByWeight')}</option>
                </select>
              </div>
            )}
            {supabaseMode && (
              <div className="p-3.5 rounded-lg bg-[#F6F7F9] border border-neutral-200 space-y-1.5">
                <label className="flex items-center gap-2 text-xs font-semibold text-[#0B0C0E] cursor-pointer">
                  <input
                    type="checkbox"
                    checked={vatInputEnabledState}
                    onChange={(e) => setVatInputEnabledState(e.target.checked)}
                    disabled={!permissions.canManageExpenses}
                    className="w-4 h-4 accent-[#0B0C0E]"
                  />
                  <span>{t(language, 'vatInputEnabledLabel')}</span>
                </label>
                <p className="text-[11px] text-neutral-600 pl-6">{t(language, 'vatInputEnabledHint')}</p>
              </div>
            )}
            {supabaseMode && isSuperAdmin && (
              <div className="p-3.5 rounded-lg bg-amber-50 border border-amber-200 space-y-1.5">
                <label className="flex items-center gap-2 text-xs font-semibold text-[#0B0C0E] cursor-pointer">
                  <input
                    type="checkbox"
                    checked={disableLegacyModesState}
                    onChange={(e) => setDisableLegacyModesState(e.target.checked)}
                    className="w-4 h-4 accent-[#0B0C0E]"
                  />
                  <span>{t(language, 'legacyModesLockLabel')}</span>
                </label>
                <p className="text-[11px] text-neutral-700 pl-6">{t(language, 'legacyModesLockHint')}</p>
              </div>
            )}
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
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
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
                {supabaseMode && financialSettings.vatInputEnabled && (
                  <div className="sm:col-span-2">
                    <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                      {t(language, 'vatInputEtbLabel')}
                    </label>
                    <input
                      type="number"
                      step="0.01"
                      min="0"
                      value={expVatInput}
                      onChange={(e) => setExpVatInput(e.target.value)}
                      className="w-full px-3 py-2 text-sm font-mono border border-neutral-300 rounded-lg"
                    />
                  </div>
                )}
                {supabaseMode && activeExpenseAccounts.length > 0 && (
                  <div className="sm:col-span-2">
                    <label className="block text-xs font-semibold text-[#0B0C0E] mb-1">
                      {t(language, 'expenseAccountLabel')}
                    </label>
                    <select
                      value={expAccountCode}
                      onChange={(e) => setExpAccountCode(e.target.value)}
                      className="w-full px-3 py-2 text-sm border border-neutral-300 rounded-lg bg-white"
                    >
                      {activeExpenseAccounts.map((acc) => (
                        <option key={acc.code} value={acc.code}>
                          {acc.code} · {language === 'am' ? acc.nameAm : acc.name}
                        </option>
                      ))}
                    </select>
                  </div>
                )}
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

      {/* Manual Journal Modal */}
      {manualJeOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-2xl max-h-[90vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">{t(language, 'postManualJournalBtn')}</h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setManualJeOpen(false)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleManualJournalSubmit} className="p-6 overflow-y-auto space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div className="grid grid-cols-1 sm:grid-cols-3 gap-3">
                <div>
                  <label className="block text-xs font-semibold mb-1">{t(language, 'colDate')}</label>
                  <input
                    type="date"
                    required
                    value={jeDate}
                    onChange={(e) => setJeDate(e.target.value)}
                    className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg"
                  />
                </div>
                <div>
                  <label className="block text-xs font-semibold mb-1">{t(language, 'journalSourceLabel')}</label>
                  <select
                    value={jeSourceType}
                    onChange={(e) => setJeSourceType(e.target.value as 'manual_journal' | 'opening_balance')}
                    className="w-full px-3 py-2 text-xs border border-neutral-300 rounded-lg bg-white"
                  >
                    <option value="manual_journal">{t(language, 'manualJournalOption')}</option>
                    <option value="opening_balance">{t(language, 'openingBalanceOption')}</option>
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold mb-1">{t(language, 'colReason')}</label>
                  <input
                    type="text"
                    required
                    value={jeDesc}
                    onChange={(e) => setJeDesc(e.target.value)}
                    className="w-full px-3 py-2 text-xs border border-neutral-300 rounded-lg"
                  />
                </div>
              </div>

              <div className="space-y-2">
                <div className="flex justify-between items-center">
                  <span className="text-xs font-bold">{t(language, 'tabJournal')}</span>
                  <button
                    type="button"
                    onClick={() =>
                      setJeLines((prev) => [
                        ...prev,
                        { accountCode: activeCoaAccounts[0]?.code ?? '1010', debit: '0', credit: '0' },
                      ])
                    }
                    className="text-xs font-semibold text-[#0B0C0E] hover:underline cursor-pointer"
                  >
                    + {t(language, 'addJournalLineBtn')}
                  </button>
                </div>
                {jeLines.map((line, idx) => (
                  <div key={idx} className="grid grid-cols-12 gap-2 items-center">
                    <div className="col-span-6">
                      <select
                        value={line.accountCode}
                        onChange={(e) =>
                          setJeLines((prev) =>
                            prev.map((row, i) => (i === idx ? { ...row, accountCode: e.target.value } : row)),
                          )
                        }
                        className="w-full px-2.5 py-1.5 text-xs border border-neutral-300 rounded-lg bg-white"
                      >
                        {activeCoaAccounts.map((acc) => (
                          <option key={acc.code} value={acc.code}>
                            {acc.code} · {language === 'am' ? acc.nameAm : acc.name}
                          </option>
                        ))}
                      </select>
                    </div>
                    <div className="col-span-2">
                      <input
                        type="number"
                        min="0"
                        step="0.01"
                        value={line.debit}
                        onChange={(e) =>
                          setJeLines((prev) =>
                            prev.map((row, i) => (i === idx ? { ...row, debit: e.target.value } : row)),
                          )
                        }
                        placeholder="Dr"
                        className="w-full px-2 py-1.5 text-xs font-mono border border-neutral-300 rounded-lg"
                      />
                    </div>
                    <div className="col-span-3">
                      <input
                        type="number"
                        min="0"
                        step="0.01"
                        value={line.credit}
                        onChange={(e) =>
                          setJeLines((prev) =>
                            prev.map((row, i) => (i === idx ? { ...row, credit: e.target.value } : row)),
                          )
                        }
                        placeholder="Cr"
                        className="w-full px-2 py-1.5 text-xs font-mono border border-neutral-300 rounded-lg"
                      />
                    </div>
                    <div className="col-span-1 text-right">
                      {jeLines.length > 2 && (
                        <button
                          type="button"
                          onClick={() => setJeLines((prev) => prev.filter((_, i) => i !== idx))}
                          className="p-1 text-neutral-500 hover:text-red-700 cursor-pointer"
                        >
                          <X className="w-4 h-4" />
                        </button>
                      )}
                    </div>
                  </div>
                ))}
              </div>

              <div className="p-3 rounded-lg bg-[#F6F7F9] border border-neutral-200 flex items-center justify-between text-xs">
                <div className="font-mono">
                  Dr: {formatEtb(manualJeTotals.debit)} | Cr: {formatEtb(manualJeTotals.credit)}
                </div>
                <span
                  className={`font-bold ${manualJeTotals.balanced ? 'text-emerald-700' : 'text-red-700'}`}
                >
                  {manualJeTotals.balanced
                    ? t(language, 'journalBalancedLabel')
                    : t(language, 'journalUnbalancedLabel')}
                </span>
              </div>

              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setManualJeOpen(false)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy || !manualJeTotals.balanced}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold hover:bg-[#EAB308] disabled:opacity-50 cursor-pointer"
                >
                  {t(language, 'postManualJournalBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Reverse Journal Modal */}
      {reverseTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {t(language, 'reverseEntryBtn')} · {reverseTarget.entryNumber}
              </h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setReverseTarget(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleReverseJournalSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold mb-1">{t(language, 'reversalDateLabel')}</label>
                <input
                  type="date"
                  required
                  value={reverseDate}
                  onChange={(e) => setReverseDate(e.target.value)}
                  className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg"
                />
              </div>
              <div>
                <label className="block text-xs font-semibold mb-1">{t(language, 'reversalReasonLabel')}</label>
                <textarea
                  rows={2}
                  required
                  value={reverseReason}
                  onChange={(e) => setReverseReason(e.target.value)}
                  className="w-full px-3 py-2 text-xs border border-neutral-300 rounded-lg"
                />
              </div>
              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setReverseTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#0B0C0E] text-[#FACC15] text-xs font-bold cursor-pointer"
                >
                  {t(language, 'reverseEntryBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Add / Edit COA Account Modal */}
      {coaModalOpen && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {coaEditing ? t(language, 'editCoaAccountBtn') : t(language, 'addCoaAccountBtn')}
              </h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setCoaModalOpen(false)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleCoaSubmit} className="p-6 space-y-3">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold mb-1">{t(language, 'accountCodeLabel')}</label>
                <input
                  type="text"
                  required
                  disabled={Boolean(coaEditing)}
                  value={coaCode}
                  onChange={(e) => setCoaCode(e.target.value)}
                  placeholder="6400"
                  className="w-full px-3 py-2 text-xs font-mono border border-neutral-300 rounded-lg disabled:bg-neutral-100"
                />
              </div>
              <div>
                <label className="block text-xs font-semibold mb-1">{t(language, 'accountNameEnLabel')}</label>
                <input
                  type="text"
                  required
                  value={coaName}
                  onChange={(e) => setCoaName(e.target.value)}
                  className="w-full px-3 py-2 text-xs border border-neutral-300 rounded-lg"
                />
              </div>
              <div>
                <label className="block text-xs font-semibold mb-1">{t(language, 'accountNameAmLabel')}</label>
                <input
                  type="text"
                  value={coaNameAm}
                  onChange={(e) => setCoaNameAm(e.target.value)}
                  className="w-full px-3 py-2 text-xs border border-neutral-300 rounded-lg"
                />
              </div>
              <div className="grid grid-cols-2 gap-3">
                <div>
                  <label className="block text-xs font-semibold mb-1">{t(language, 'accountTypeLabel')}</label>
                  <select
                    value={coaType}
                    disabled={Boolean(coaEditing)}
                    onChange={(e) => {
                      const nextType = e.target.value as AccountType;
                      setCoaType(nextType);
                      setCoaNormal(defaultNormalBalanceForType(nextType));
                    }}
                    className="w-full px-3 py-2 text-xs border border-neutral-300 rounded-lg bg-white disabled:bg-neutral-100"
                  >
                    {ACCOUNT_TYPES.map((tp) => (
                      <option key={tp} value={tp}>{tp.toUpperCase()}</option>
                    ))}
                  </select>
                </div>
                <div>
                  <label className="block text-xs font-semibold mb-1">{t(language, 'normalBalanceLabel')}</label>
                  <select
                    value={coaNormal}
                    disabled={Boolean(coaEditing)}
                    onChange={(e) => setCoaNormal(e.target.value as NormalBalance)}
                    className="w-full px-3 py-2 text-xs border border-neutral-300 rounded-lg bg-white disabled:bg-neutral-100"
                  >
                    <option value="debit">{t(language, 'normalBalanceDebit')}</option>
                    <option value="credit">{t(language, 'normalBalanceCredit')}</option>
                  </select>
                </div>
              </div>
              <div className="flex justify-end gap-2 pt-2">
                <button
                  type="button"
                  onClick={() => setCoaModalOpen(false)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-[#FACC15] text-[#0B0C0E] text-xs font-bold cursor-pointer"
                >
                  {t(language, 'saveChanges')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Reopen Period Modal (Super Admin Only) */}
      {reopenTarget && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-md overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <h2 className="font-display text-base font-bold">
                {t(language, 'reopenPeriodBtn')} · {reopenTarget.periodLabel}
              </h2>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setReopenTarget(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <form onSubmit={handleReopenPeriodSubmit} className="p-6 space-y-4">
              {errorMsg && (
                <div ref={modalFeedbackRef} role="alert" className="p-3 rounded-lg bg-red-50 border border-red-200 text-xs text-red-700">
                  {errorMsg}
                </div>
              )}
              <div>
                <label className="block text-xs font-semibold mb-1">{t(language, 'reopenReasonLabel')}</label>
                <textarea
                  rows={2}
                  required
                  value={reopenReason}
                  onChange={(e) => setReopenReason(e.target.value)}
                  className="w-full px-3 py-2 text-xs border border-neutral-300 rounded-lg"
                />
              </div>
              <div className="flex justify-end gap-2">
                <button
                  type="button"
                  onClick={() => setReopenTarget(null)}
                  className="px-4 py-2 rounded-lg border border-neutral-300 text-xs font-semibold cursor-pointer"
                >
                  {t(language, 'cancel')}
                </button>
                <button
                  type="submit"
                  disabled={busy}
                  className="px-4 py-2 rounded-lg bg-red-600 text-white text-xs font-bold cursor-pointer"
                >
                  {t(language, 'reopenPeriodBtn')}
                </button>
              </div>
            </form>
          </div>
        </div>
      )}

      {/* Customer Statement Modal */}
      {customerStatement && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-3xl max-h-[88vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <div>
                <h2 className="font-display text-base font-bold">
                  {t(language, 'customerStatementBtn')} · {customerStatement.customerName}
                </h2>
                <p className="text-xs text-neutral-300">
                  {t(language, 'creditLimitLabel')}: {formatEtb(customerStatement.creditLimitEtb)} ·{' '}
                  {t(language, 'availableCreditLabel')}:{' '}
                  {customerStatement.availableCreditEtb != null
                    ? formatEtb(customerStatement.availableCreditEtb)
                    : 'Unlimited'}
                </p>
              </div>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setCustomerStatement(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <div className="p-6 overflow-y-auto space-y-4">
              <div className="grid grid-cols-2 sm:grid-cols-4 gap-3 text-xs">
                <div className="p-3 rounded-lg bg-[#F6F7F9]">
                  <div className="text-neutral-500">Invoiced</div>
                  <div className="font-mono font-bold mt-1">{formatEtb(customerStatement.totalInvoicedEtb)}</div>
                </div>
                <div className="p-3 rounded-lg bg-[#F6F7F9]">
                  <div className="text-neutral-500">Credited</div>
                  <div className="font-mono font-bold mt-1">{formatEtb(customerStatement.totalCreditedEtb)}</div>
                </div>
                <div className="p-3 rounded-lg bg-[#F6F7F9]">
                  <div className="text-neutral-500">Net Collected</div>
                  <div className="font-mono font-bold text-emerald-700 mt-1">
                    {formatEtb(customerStatement.totalNetCollectedEtb)}
                  </div>
                </div>
                <div className="p-3 rounded-lg bg-[#0B0C0E] text-white">
                  <div className="text-neutral-300">Open Balance</div>
                  <div className="font-mono font-bold text-[#FACC15] mt-1">
                    {formatEtb(customerStatement.openBalanceEtb)}
                  </div>
                </div>
              </div>
              <table className="w-full text-left border-collapse text-xs">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-2.5 px-3">{t(language, 'colDate')}</th>
                    <th className="py-2.5 px-3">Doc #</th>
                    <th className="py-2.5 px-3">{t(language, 'colReason')}</th>
                    <th className="py-2.5 px-3 text-right">{t(language, 'debitEtbLabel')}</th>
                    <th className="py-2.5 px-3 text-right">{t(language, 'creditEtbLabel')}</th>
                    <th className="py-2.5 px-3 text-right">Balance</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100">
                  {customerStatement.transactions.map((tx, idx) => (
                    <tr key={`${tx.docNumber}-${idx}`}>
                      <td className="py-2 px-3 font-mono">{tx.txDate}</td>
                      <td className="py-2 px-3 font-mono font-semibold">{tx.docNumber}</td>
                      <td className="py-2 px-3">{tx.description}</td>
                      <td className="py-2 px-3 text-right font-mono">{formatEtb(tx.debitEtb)}</td>
                      <td className="py-2 px-3 text-right font-mono">{formatEtb(tx.creditEtb)}</td>
                      <td className="py-2 px-3 text-right font-mono font-bold">
                        {formatEtb(tx.runningBalanceEtb)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      )}

      {/* Supplier Statement Modal */}
      {supplierStatement && (
        <div className="fixed inset-0 z-50 bg-black/60 flex items-center justify-center p-4" role="dialog" aria-modal="true">
          <div className="bg-white border border-neutral-200 rounded-xl w-full max-w-3xl max-h-[88vh] flex flex-col overflow-hidden">
            <div className="px-6 py-4 bg-[#0B0C0E] text-white flex items-center justify-between">
              <div>
                <h2 className="font-display text-base font-bold">
                  {t(language, 'supplierStatementBtn')} · {supplierStatement.supplierName}
                </h2>
                <p className="text-xs text-neutral-300">
                  {supplierStatement.currency} · {formatEtb(supplierStatement.totalPayableEtb)}
                </p>
              </div>
              <button
                type="button"
                aria-label={t(language, 'close')}
                onClick={() => setSupplierStatement(null)}
                className="p-1.5 rounded-md text-neutral-300 hover:text-white hover:bg-white/10 cursor-pointer"
              >
                <X className="w-5 h-5" />
              </button>
            </div>
            <div className="p-6 overflow-y-auto">
              <table className="w-full text-left border-collapse text-xs">
                <thead>
                  <tr className="border-b border-neutral-200 bg-[#F9FAFB] text-[11px] font-semibold text-neutral-500">
                    <th className="py-2.5 px-3">{t(language, 'colDate')}</th>
                    <th className="py-2.5 px-3">Doc #</th>
                    <th className="py-2.5 px-3">{t(language, 'colReason')}</th>
                    <th className="py-2.5 px-3 text-right">{t(language, 'creditEtbLabel')}</th>
                    <th className="py-2.5 px-3 text-right">{t(language, 'debitEtbLabel')}</th>
                    <th className="py-2.5 px-3 text-right">Balance</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-neutral-100">
                  {supplierStatement.transactions.map((tx, idx) => (
                    <tr key={`${tx.docNumber}-${idx}`}>
                      <td className="py-2 px-3 font-mono">{tx.txDate}</td>
                      <td className="py-2 px-3 font-mono font-semibold">{tx.docNumber}</td>
                      <td className="py-2 px-3">{tx.description}</td>
                      <td className="py-2 px-3 text-right font-mono">{formatEtb(tx.creditEtb)}</td>
                      <td className="py-2 px-3 text-right font-mono">{formatEtb(tx.debitEtb)}</td>
                      <td className="py-2 px-3 text-right font-mono font-bold">
                        {formatEtb(tx.runningPayableEtb)}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
