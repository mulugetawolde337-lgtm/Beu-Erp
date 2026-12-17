import { getSupabaseClient } from '../lib/supabase';
import {
  AccountingPeriodRecord,
  AccountingReconciliationReport,
  AccountType,
  ArApAgingReport,
  BalanceSheetReport,
  CashBankJournalReport,
  ChartOfAccountRecord,
  CustomerStatementReport,
  CustomerType,
  FinancialAccount,
  ImportCurrency,
  ImportOrderStatus,
  InventoryValuationReport,
  JournalEntryRecord,
  LcExpiryAlertRecord,
  LetterOfCreditRecord,
  LetterOfCreditStatus,
  NormalBalance,
  PoLandedCostReport,
  ProfitAndLossJournalReport,
  PurchaseOrderCostLineInput,
  PurchaseOrderCostType,
  SupplierStatementReport,
  TrialBalanceReport,
  UnrealizedFxReport,
} from '../types/erp';
import { assertOnlineForServerConfirmation } from './supabasePhase2';

export async function listCoaAccountsSupabase(): Promise<ChartOfAccountRecord[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('list_coa_accounts_server');
  if (error) throw new Error(error.message);
  if (!Array.isArray(data)) return [];

  return data.map((row) => {
    const r = (row ?? {}) as Record<string, unknown>;
    return {
      code: String(r.code ?? ''),
      name: String(r.name ?? ''),
      nameAm: String(r.name_am ?? r.name ?? ''),
      accountType: (r.account_type as AccountType) ?? 'expense',
      normalBalance: (r.normal_balance as NormalBalance) ?? 'debit',
      isSystem: Boolean(r.is_system),
      isActive: r.is_active !== false,
      description: String(r.description ?? ''),
      lineCount: Number(r.line_count ?? 0),
      debitTotalEtb: Number(r.debit_total_etb ?? 0),
      creditTotalEtb: Number(r.credit_total_etb ?? 0),
      netBalanceEtb: Number(r.net_balance_etb ?? 0),
      updatedAt: String(r.updated_at ?? new Date().toISOString()),
    };
  });
}

export async function upsertCoaAccountSupabase(params: {
  code: string;
  name: string;
  nameAm?: string;
  accountType: AccountType;
  normalBalance?: NormalBalance;
  description?: string;
  isActive?: boolean;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('upsert_coa_account_server', {
    p_code: params.code,
    p_name: params.name,
    p_name_am: params.nameAm ?? '',
    p_account_type: params.accountType,
    p_normal_balance: params.normalBalance ?? null,
    p_description: params.description ?? '',
    p_is_active: params.isActive ?? true,
  });
  if (error) throw new Error(error.message);
}

export async function deleteCoaAccountSupabase(code: string): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('delete_coa_account_server', {
    p_code: code,
  });
  if (error) throw new Error(error.message);
}

export async function listAccountingPeriodsSupabase(): Promise<AccountingPeriodRecord[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('list_accounting_periods_server');
  if (error) throw new Error(error.message);
  if (!Array.isArray(data)) return [];

  return data.map((row) => {
    const r = (row ?? {}) as Record<string, unknown>;
    return {
      periodYear: Number(r.period_year ?? 0),
      periodMonth: Number(r.period_month ?? 1),
      periodLabel: String(r.period_label ?? ''),
      status: r.status === 'closed' ? 'closed' : 'open',
      closedAt: r.closed_at ? String(r.closed_at) : undefined,
      closedByName: String(r.closed_by_name ?? ''),
      reopenedAt: r.reopened_at ? String(r.reopened_at) : undefined,
      reopenedByName: String(r.reopened_by_name ?? ''),
      reopenReason: String(r.reopen_reason ?? ''),
      notes: String(r.notes ?? ''),
      journalCount: Number(r.journal_count ?? 0),
    };
  });
}

export async function closeAccountingPeriodSupabase(params: {
  year: number;
  month: number;
  notes?: string;
  overrideReconciliation?: boolean;
  overrideReason?: string;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('close_accounting_period_server', {
    p_year: params.year,
    p_month: params.month,
    p_notes: params.notes ?? '',
    p_override_reconciliation: Boolean(params.overrideReconciliation),
    p_override_reason: params.overrideReason ?? '',
  });
  if (error) throw new Error(error.message);
}

export async function reopenAccountingPeriodSupabase(params: {
  year: number;
  month: number;
  reason: string;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('reopen_accounting_period_server', {
    p_year: params.year,
    p_month: params.month,
    p_reason: params.reason,
  });
  if (error) throw new Error(error.message);
}

export async function listJournalEntriesSupabase(params?: {
  startDate?: string | null;
  endDate?: string | null;
  sourceType?: string | null;
  accountCode?: string | null;
  limit?: number;
}): Promise<JournalEntryRecord[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('list_journal_entries_server', {
    p_start_date: params?.startDate || null,
    p_end_date: params?.endDate || null,
    p_source_type: params?.sourceType || null,
    p_account_code: params?.accountCode || null,
    p_limit: params?.limit ?? 200,
  });
  if (error) throw new Error(error.message);
  if (!Array.isArray(data)) return [];

  return data.map((row) => {
    const r = (row ?? {}) as Record<string, unknown>;
    const rawLines = Array.isArray(r.lines) ? r.lines : [];
    return {
      id: String(r.id ?? ''),
      entryNumber: String(r.entry_number ?? ''),
      sourceType: String(r.source_type ?? ''),
      sourceId: String(r.source_id ?? ''),
      entryDate: String(r.entry_date ?? ''),
      description: String(r.description ?? ''),
      reversedEntryId: r.reversed_entry_id ? String(r.reversed_entry_id) : undefined,
      reversedByEntryId: r.reversed_by_entry_id ? String(r.reversed_by_entry_id) : undefined,
      reversedByEntryNumber: r.reversed_by_entry_number ? String(r.reversed_by_entry_number) : undefined,
      postedByUid: String(r.posted_by_uid ?? ''),
      postedByName: String(r.posted_by_name ?? ''),
      createdAt: String(r.created_at ?? ''),
      totalDebitEtb: Number(r.total_debit_etb ?? 0),
      totalCreditEtb: Number(r.total_credit_etb ?? 0),
      lines: rawLines.map((l) => {
        const line = (l ?? {}) as Record<string, unknown>;
        return {
          id: line.id ? String(line.id) : undefined,
          accountCode: String(line.account_code ?? ''),
          accountName: String(line.account_name ?? ''),
          debitEtb: Number(line.debit_etb ?? 0),
          creditEtb: Number(line.credit_etb ?? 0),
        };
      }),
    };
  });
}

export async function postManualJournalEntrySupabase(params: {
  entryDate: string;
  description: string;
  sourceType?: 'manual_journal' | 'opening_balance';
  lines: Array<{ accountCode: string; debitEtb: number; creditEtb: number }>;
}): Promise<{ id: string; entryNumber: string; totalEtb: number }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('post_manual_journal_entry_server', {
    p_entry_date: params.entryDate,
    p_description: params.description,
    p_lines: params.lines,
    p_source_type: params.sourceType ?? 'manual_journal',
    p_is_test_data: false,
  });
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;
  return {
    id: String(res.id ?? ''),
    entryNumber: String(res.entry_number ?? ''),
    totalEtb: Number(res.total_etb ?? 0),
  };
}

export async function reverseJournalEntrySupabase(params: {
  entryId: string;
  reason: string;
  reversalDate?: string;
}): Promise<{ id: string; entryNumber: string }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('reverse_journal_entry_server', {
    p_entry_id: params.entryId,
    p_reason: params.reason,
    p_reversal_date: params.reversalDate ?? null,
  });
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;
  return {
    id: String(res.id ?? ''),
    entryNumber: String(res.entry_number ?? ''),
  };
}

export async function getTrialBalanceReportSupabase(params?: {
  asOfDate?: string;
  startDate?: string | null;
}): Promise<TrialBalanceReport> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_trial_balance_report_server', {
    p_as_of_date: params?.asOfDate ?? null,
    p_start_date: params?.startDate || null,
  });
  if (error) throw new Error(error.message);
  const r = (data ?? {}) as Record<string, unknown>;
  const rawAccounts = Array.isArray(r.accounts) ? r.accounts : [];
  return {
    asOfDate: String(r.as_of_date ?? ''),
    startDate: r.start_date ? String(r.start_date) : null,
    totalDebitEtb: Number(r.total_debit_etb ?? 0),
    totalCreditEtb: Number(r.total_credit_etb ?? 0),
    differenceEtb: Number(r.difference_etb ?? 0),
    isBalanced: Boolean(r.is_balanced),
    accounts: rawAccounts.map((a) => {
      const row = (a ?? {}) as Record<string, unknown>;
      return {
        accountCode: String(row.account_code ?? ''),
        accountName: String(row.account_name ?? ''),
        accountNameAm: String(row.account_name_am ?? row.account_name ?? ''),
        accountType: (row.account_type as AccountType) ?? 'asset',
        normalBalance: (row.normal_balance as NormalBalance) ?? 'debit',
        debitTotalEtb: Number(row.debit_total_etb ?? 0),
        creditTotalEtb: Number(row.credit_total_etb ?? 0),
        netDebitEtb: Number(row.net_debit_etb ?? 0),
        netCreditEtb: Number(row.net_credit_etb ?? 0),
      };
    }),
  };
}

export async function getProfitAndLossReportSupabase(params?: {
  startDate?: string | null;
  endDate?: string;
}): Promise<ProfitAndLossJournalReport> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_profit_and_loss_report_server', {
    p_start_date: params?.startDate || null,
    p_end_date: params?.endDate ?? null,
  });
  if (error) throw new Error(error.message);
  const r = (data ?? {}) as Record<string, unknown>;
  const rawAccounts = Array.isArray(r.accounts) ? r.accounts : [];
  return {
    startDate: r.start_date ? String(r.start_date) : null,
    endDate: String(r.end_date ?? ''),
    grossSalesRevenueEtb: Number(r.gross_sales_revenue_etb ?? 0),
    salesReturnsEtb: Number(r.sales_returns_etb ?? 0),
    realizedFxGainEtb: Number(r.realized_fx_gain_etb ?? 0),
    otherRevenueEtb: Number(r.other_revenue_etb ?? 0),
    netRevenueEtb: Number(r.net_revenue_etb ?? 0),
    cogsEtb: Number(r.cogs_etb ?? 0),
    grossProfitEtb: Number(r.gross_profit_etb ?? 0),
    realizedFxLossEtb: Number(r.realized_fx_loss_etb ?? 0),
    operatingExpensesEtb: Number(r.operating_expenses_etb ?? 0),
    netProfitEtb: Number(r.net_profit_etb ?? 0),
    accounts: rawAccounts.map((a) => {
      const row = (a ?? {}) as Record<string, unknown>;
      return {
        accountCode: String(row.account_code ?? ''),
        accountName: String(row.account_name ?? ''),
        accountNameAm: String(row.account_name_am ?? row.account_name ?? ''),
        accountType: (row.account_type as AccountType) ?? 'expense',
        amountEtb: Number(row.amount_etb ?? 0),
      };
    }),
  };
}

export async function getBalanceSheetReportSupabase(asOfDate?: string): Promise<BalanceSheetReport> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_balance_sheet_report_server', {
    p_as_of_date: asOfDate ?? null,
  });
  if (error) throw new Error(error.message);
  const r = (data ?? {}) as Record<string, unknown>;
  const mapRows = (raw: unknown) =>
    (Array.isArray(raw) ? raw : []).map((x) => {
      const row = (x ?? {}) as Record<string, unknown>;
      return {
        accountCode: String(row.account_code ?? ''),
        accountName: String(row.account_name ?? ''),
        accountNameAm: String(row.account_name_am ?? row.account_name ?? ''),
        balanceEtb: Number(row.balance_etb ?? 0),
      };
    });

  return {
    asOfDate: String(r.as_of_date ?? ''),
    assets: mapRows(r.assets),
    liabilities: mapRows(r.liabilities),
    equity: mapRows(r.equity),
    currentNetEarningsEtb: Number(r.current_net_earnings_etb ?? 0),
    totalAssetsEtb: Number(r.total_assets_etb ?? 0),
    totalLiabilitiesEtb: Number(r.total_liabilities_etb ?? 0),
    totalEquityEtb: Number(r.total_equity_etb ?? 0),
    totalLiabilitiesAndEquityEtb: Number(r.total_liabilities_and_equity_etb ?? 0),
    isBalanced: Boolean(r.is_balanced),
  };
}

export async function getCashBankJournalReportSupabase(params?: {
  startDate?: string | null;
  endDate?: string;
}): Promise<CashBankJournalReport> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_cash_bank_journal_report_server', {
    p_start_date: params?.startDate || null,
    p_end_date: params?.endDate ?? null,
  });
  if (error) throw new Error(error.message);
  const r = (data ?? {}) as Record<string, unknown>;
  const rawMoves = Array.isArray(r.movements) ? r.movements : [];
  return {
    startDate: r.start_date ? String(r.start_date) : null,
    endDate: String(r.end_date ?? ''),
    cashBalanceEtb: Number(r.cash_balance_etb ?? 0),
    bankBalanceEtb: Number(r.bank_balance_etb ?? 0),
    lcMarginDepositEtb: Number(r.lc_margin_deposit_etb ?? 0),
    totalLiquidCashBankEtb: Number(r.total_liquid_cash_bank_etb ?? 0),
    movements: rawMoves.map((m) => {
      const row = (m ?? {}) as Record<string, unknown>;
      return {
        entryNumber: String(row.entry_number ?? ''),
        entryDate: String(row.entry_date ?? ''),
        sourceType: String(row.source_type ?? ''),
        accountCode: String(row.account_code ?? ''),
        accountName: String(row.account_name ?? ''),
        description: String(row.description ?? ''),
        inflowEtb: Number(row.inflow_etb ?? 0),
        outflowEtb: Number(row.outflow_etb ?? 0),
      };
    }),
  };
}

export async function getAccountingReconciliationSupabase(): Promise<AccountingReconciliationReport> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_accounting_reconciliation_server');
  if (error) throw new Error(error.message);
  const r = (data ?? {}) as Record<string, unknown>;
  const rawChecks = Array.isArray(r.checks) ? r.checks : [];
  return {
    checkedAt: String(r.checked_at ?? new Date().toISOString()),
    overallStatus: r.overall_status === 'matched' ? 'matched' : 'variance_detected',
    isReconciled: Boolean(r.is_reconciled),
    checks: rawChecks.map((c) => {
      const row = (c ?? {}) as Record<string, unknown>;
      return {
        key: String(row.key ?? ''),
        label: String(row.label ?? ''),
        journalEtb: Number(row.journal_etb ?? 0),
        subledgerEtb: Number(row.subledger_etb ?? 0),
        varianceEtb: Number(row.variance_etb ?? 0),
        matched: Boolean(row.matched),
      };
    }),
  };
}

export async function getArApAgingReportSupabase(asOfDate?: string): Promise<ArApAgingReport> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_ar_ap_aging_report_server', {
    p_as_of_date: asOfDate ?? null,
  });
  if (error) throw new Error(error.message);
  const r = (data ?? {}) as Record<string, unknown>;
  const mapPartyRows = (raw: unknown) =>
    (Array.isArray(raw) ? raw : []).map((x) => {
      const row = (x ?? {}) as Record<string, unknown>;
      return {
        partyId: String(row.party_id ?? ''),
        partyName: String(row.party_name ?? ''),
        creditLimitEtb: row.credit_limit_etb != null ? Number(row.credit_limit_etb) : undefined,
        totalDueEtb: Number(row.total_due_etb ?? 0),
        bucket030Etb: Number(row.bucket_0_30_etb ?? 0),
        bucket3160Etb: Number(row.bucket_31_60_etb ?? 0),
        bucket6190Etb: Number(row.bucket_61_90_etb ?? 0),
        bucket90PlusEtb: Number(row.bucket_90_plus_etb ?? 0),
      };
    });
  const mapTotals = (raw: unknown) => {
    const t = (raw ?? {}) as Record<string, unknown>;
    return {
      totalDueEtb: Number(t.total_due_etb ?? 0),
      bucket030Etb: Number(t.bucket_0_30_etb ?? 0),
      bucket3160Etb: Number(t.bucket_31_60_etb ?? 0),
      bucket6190Etb: Number(t.bucket_61_90_etb ?? 0),
      bucket90PlusEtb: Number(t.bucket_90_plus_etb ?? 0),
    };
  };

  return {
    asOfDate: String(r.as_of_date ?? ''),
    arRows: mapPartyRows(r.ar_rows),
    arTotals: mapTotals(r.ar_totals),
    apRows: mapPartyRows(r.ap_rows),
    apTotals: mapTotals(r.ap_totals),
  };
}

export async function getCustomerStatementSupabase(params: {
  customerId: string;
  startDate?: string | null;
  endDate?: string;
}): Promise<CustomerStatementReport> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_customer_statement_server', {
    p_customer_id: params.customerId,
    p_start_date: params.startDate || null,
    p_end_date: params.endDate ?? null,
  });
  if (error) throw new Error(error.message);
  const r = (data ?? {}) as Record<string, unknown>;
  const rawTx = Array.isArray(r.transactions) ? r.transactions : [];
  return {
    customerId: String(r.customer_id ?? ''),
    customerName: String(r.customer_name ?? ''),
    customerType: (r.customer_type as CustomerType) ?? 'Corporate',
    creditLimitEtb: Number(r.credit_limit_etb ?? 0),
    totalInvoicedEtb: Number(r.total_invoiced_etb ?? 0),
    totalCreditedEtb: Number(r.total_credited_etb ?? 0),
    totalNetCollectedEtb: Number(r.total_net_collected_etb ?? 0),
    openBalanceEtb: Number(r.open_balance_etb ?? 0),
    availableCreditEtb: r.available_credit_etb != null ? Number(r.available_credit_etb) : null,
    transactions: rawTx.map((t) => {
      const row = (t ?? {}) as Record<string, unknown>;
      return {
        txDate: String(row.tx_date ?? ''),
        txType: String(row.tx_type ?? ''),
        docNumber: String(row.doc_number ?? ''),
        description: String(row.description ?? ''),
        debitEtb: Number(row.debit_etb ?? 0),
        creditEtb: Number(row.credit_etb ?? 0),
        runningBalanceEtb: Number(row.running_balance_etb ?? 0),
      };
    }),
  };
}

export async function getSupplierStatementSupabase(params: {
  supplierId: string;
  startDate?: string | null;
  endDate?: string;
}): Promise<SupplierStatementReport> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_supplier_statement_server', {
    p_supplier_id: params.supplierId,
    p_start_date: params.startDate || null,
    p_end_date: params.endDate ?? null,
  });
  if (error) throw new Error(error.message);
  const r = (data ?? {}) as Record<string, unknown>;
  const rawTx = Array.isArray(r.transactions) ? r.transactions : [];
  return {
    supplierId: String(r.supplier_id ?? ''),
    supplierName: String(r.supplier_name ?? ''),
    currency: (r.currency as ImportCurrency) ?? 'USD',
    totalPayableEtb: Number(r.total_payable_etb ?? 0),
    transactions: rawTx.map((t) => {
      const row = (t ?? {}) as Record<string, unknown>;
      return {
        txDate: String(row.tx_date ?? ''),
        txType: String(row.tx_type ?? ''),
        docNumber: String(row.doc_number ?? ''),
        description: String(row.description ?? ''),
        creditEtb: Number(row.credit_etb ?? 0),
        debitEtb: Number(row.debit_etb ?? 0),
        foreignDelta: Number(row.foreign_delta ?? 0),
        runningPayableEtb: Number(row.running_payable_etb ?? 0),
      };
    }),
  };
}

export async function updateCustomerCreditLimitSupabase(params: {
  customerId: string;
  creditLimitEtb: number;
  reason?: string;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('update_customer_credit_limit_server', {
    p_customer_id: params.customerId,
    p_credit_limit_etb: params.creditLimitEtb,
    p_reason: params.reason ?? '',
  });
  if (error) throw new Error(error.message);
}

export async function updateProductWeightSupabase(productId: string, weightKg: number): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('update_product_weight_server', {
    p_product_id: productId,
    p_weight_kg: weightKg,
  });
  if (error) throw new Error(error.message);
}

export async function updateLandedCostAllocationSettingSupabase(method: 'value' | 'weight'): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('update_landed_cost_allocation_setting_server', {
    p_method: method,
  });
  if (error) throw new Error(error.message);
}

export async function createPurchaseOrderV2Supabase(params: {
  supplierId: string;
  currency: ImportCurrency;
  exchangeRateToEtb: number;
  warehouseLocation: string;
  notes?: string;
  allocationMethod?: 'value' | 'weight';
  items: Array<{ productId: string; quantity: number; unitForeignCost: number; unitWeightKg?: number }>;
  costLines: PurchaseOrderCostLineInput[];
}): Promise<{ id: string; poNumber: string; totalLandedCostEtb: number }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('create_purchase_order_v2_server', {
    p_supplier_id: params.supplierId,
    p_currency: params.currency,
    p_exchange_rate_to_etb: params.exchangeRateToEtb,
    p_warehouse_ref: params.warehouseLocation,
    p_notes: params.notes ?? '',
    p_items: params.items,
    p_cost_lines: params.costLines,
    p_allocation_method: params.allocationMethod ?? null,
  });
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;
  return {
    id: String(res.id ?? ''),
    poNumber: String(res.po_number ?? ''),
    totalLandedCostEtb: Number(res.total_landed_cost_etb ?? 0),
  };
}

export async function receivePurchaseOrderPartialSupabase(params: {
  poId: string;
  receivedDate?: string;
  notes?: string;
  receiptItems: Array<{
    poLineId?: string;
    productId: string;
    quantity: number;
    serialNumbers?: string[];
  }>;
}): Promise<{ receiptNumber: string; status: ImportOrderStatus; receiptLandedEtb: number }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();

  const { data: liveLines, error: linesErr } = await supabase
    .from('purchase_order_lines')
    .select('id, product_id, quantity, received_quantity')
    .eq('purchase_order_id', params.poId);
  if (linesErr) throw new Error(linesErr.message);

  const liveLineMap = new Map(
    (liveLines ?? []).map((row) => [
      String(row.id),
      {
        id: String(row.id),
        productId: String(row.product_id),
        remaining: Math.max(0, Number(row.quantity ?? 0) - Number(row.received_quantity ?? 0)),
      },
    ]),
  );

  const normalizedItems = params.receiptItems
    .map((item) => {
      const matchedLine =
        (item.poLineId ? liveLineMap.get(item.poLineId) : undefined) ??
        Array.from(liveLineMap.values()).find(
          (l) => l.productId === item.productId && l.remaining > 0,
        );
      if (matchedLine && item.quantity > matchedLine.remaining) {
        throw new Error(
          `OVER_RECEIPT_BLOCKED: Requested ${item.quantity} units but only ${matchedLine.remaining} remaining on line.`,
        );
      }
      return {
        ...item,
        poLineId: matchedLine?.id ?? item.poLineId,
      };
    })
    .filter((item) => item.quantity > 0);

  if (normalizedItems.length === 0) {
    throw new Error('NO_QUANTITIES_RECEIVED');
  }

  const { data, error } = await supabase.rpc('receive_purchase_order_partial_server', {
    p_po_id: params.poId,
    p_receipt_items: normalizedItems,
    p_received_date: params.receivedDate ?? null,
    p_notes: params.notes ?? '',
  });
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;
  return {
    receiptNumber: String(res.receipt_number ?? ''),
    status: (res.status as ImportOrderStatus) ?? 'Partially Received',
    receiptLandedEtb: Number(res.receipt_landed_etb ?? 0),
  };
}

export async function getPoLandedCostReportSupabase(poId: string): Promise<PoLandedCostReport> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_po_landed_cost_report_server', {
    p_po_id: poId,
  });
  if (error) throw new Error(error.message);
  const r = (data ?? {}) as Record<string, unknown>;
  const rawCosts = Array.isArray(r.cost_lines) ? r.cost_lines : [];
  const rawLines = Array.isArray(r.lines) ? r.lines : [];
  const rawReceipts = Array.isArray(r.receipts) ? r.receipts : [];

  return {
    poId: String(r.po_id ?? ''),
    poNumber: String(r.po_number ?? ''),
    supplierName: String(r.supplier_name ?? ''),
    status: (r.status as ImportOrderStatus) ?? 'Ordered',
    currency: (r.currency as ImportCurrency) ?? 'USD',
    exchangeRateToEtb: Number(r.exchange_rate_to_etb ?? 1),
    foreignTotal: Number(r.foreign_total ?? 0),
    paidForeign: Number(r.paid_foreign ?? 0),
    allocationMethod: r.allocation_method === 'weight' ? 'weight' : 'value',
    totalWeightKg: Number(r.total_weight_kg ?? 0),
    subtotalEtb: Number(r.subtotal_etb ?? 0),
    overheadEtb: Number(r.overhead_etb ?? 0),
    totalLandedCostEtb: Number(r.total_landed_cost_etb ?? 0),
    paidAmountEtb: Number(r.paid_amount_etb ?? 0),
    costLines: rawCosts.map((c) => {
      const row = (c ?? {}) as Record<string, unknown>;
      return {
        id: String(row.id ?? ''),
        costType: (row.cost_type as PurchaseOrderCostType) ?? 'other',
        description: String(row.description ?? ''),
        amountEtb: Number(row.amount_etb ?? 0),
        vatInputEtb: Number(row.vat_input_etb ?? 0),
        paidAmountEtb: Number(row.paid_amount_etb ?? 0),
        paidVatInputEtb: Number(row.paid_vat_input_etb ?? 0),
        paidAt: row.paid_at ? String(row.paid_at) : undefined,
        paymentAccount: row.payment_account ? String(row.payment_account) : undefined,
        paymentReference: row.payment_reference ? String(row.payment_reference) : undefined,
        currency: (row.currency as ImportCurrency) ?? 'ETB',
        foreignAmount: Number(row.foreign_amount ?? 0),
        exchangeRate: Number(row.exchange_rate ?? 1),
      };
    }),
    lines: rawLines.map((l) => {
      const row = (l ?? {}) as Record<string, unknown>;
      return {
        poLineId: String(row.po_line_id ?? ''),
        productId: String(row.product_id ?? ''),
        productName: String(row.product_name ?? ''),
        modelNumber: String(row.model_number ?? ''),
        weightKg: Number(row.weight_kg ?? 0),
        lineWeightKg: Number(row.line_weight_kg ?? 0),
        quantity: Number(row.quantity ?? 0),
        receivedQuantity: Number(row.received_quantity ?? 0),
        unitForeignCost: Number(row.unit_foreign_cost ?? 0),
        merchandiseEtb: Number(row.merchandise_etb ?? 0),
        allocatedOverheadEtb: Number(row.allocated_overhead_etb ?? 0),
        unitLandedCostEtb: Number(row.unit_landed_cost_etb ?? 0),
        lineLandedTotalEtb: Number(row.line_landed_total_etb ?? 0),
      };
    }),
    receipts: rawReceipts.map((grn) => {
      const row = (grn ?? {}) as Record<string, unknown>;
      return {
        id: String(row.id ?? ''),
        receiptNumber: String(row.receipt_number ?? ''),
        receivedDate: String(row.received_date ?? ''),
        subtotalLandedEtb: Number(row.subtotal_landed_etb ?? 0),
        merchandiseEtb: Number(row.merchandise_etb ?? 0),
        overheadEtb: Number(row.overhead_etb ?? 0),
        notes: String(row.notes ?? ''),
      };
    }),
  };
}

export async function recordImportCostPaymentSupabase(params: {
  costLineId: string;
  amountEtb?: number;
  vatInputEtb?: number;
  account: FinancialAccount;
  paymentMethod?: string;
  reference?: string;
  paymentDate?: string;
}): Promise<{
  costLineId: string;
  purchaseOrderId: string;
  paidAmountEtb: number;
  paidVatInputEtb: number;
  cashOutflowEtb: number;
  journalEntryNumber: string;
}> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('record_import_cost_payment_server', {
    p_cost_line_id: params.costLineId,
    p_amount_etb: params.amountEtb ?? null,
    p_vat_input_etb: params.vatInputEtb ?? null,
    p_account: params.account,
    p_payment_method: params.paymentMethod ?? 'Bank Transfer',
    p_reference: params.reference ?? '',
    p_payment_date: params.paymentDate || null,
  });
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;
  return {
    costLineId: String(res.cost_line_id ?? ''),
    purchaseOrderId: String(res.purchase_order_id ?? ''),
    paidAmountEtb: Number(res.paid_amount_etb ?? 0),
    paidVatInputEtb: Number(res.paid_vat_input_etb ?? 0),
    cashOutflowEtb: Number(res.cash_outflow_etb ?? 0),
    journalEntryNumber: String(res.journal_entry_number ?? ''),
  };
}

export async function getInventoryValuationReportSupabase(
  asOfDate?: string | null,
): Promise<InventoryValuationReport> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_inventory_valuation_report_server', {
    p_as_of_date: asOfDate || null,
  });
  if (error) throw new Error(error.message);
  const r = (data ?? {}) as Record<string, unknown>;
  const rawRows = Array.isArray(r.rows) ? r.rows : [];
  return {
    asOfDate: String(r.as_of_date ?? ''),
    glInventoryEtb: Number(r.gl_inventory_etb ?? 0),
    subledgerTotalEtb: Number(r.subledger_total_etb ?? 0),
    varianceEtb: Number(r.variance_etb ?? 0),
    hasVariance: Boolean(r.has_variance),
    totalUnits: Number(r.total_units ?? 0),
    rows: rawRows.map((item) => {
      const row = (item ?? {}) as Record<string, unknown>;
      return {
        productId: String(row.product_id ?? ''),
        productName: String(row.product_name ?? ''),
        modelNumber: String(row.model_number ?? ''),
        warehouseId: String(row.warehouse_id ?? ''),
        warehouseCode: String(row.warehouse_code ?? ''),
        warehouseName: String(row.warehouse_name ?? ''),
        quantityOnHand: Number(row.quantity_on_hand ?? 0),
        weightedUnitCostEtb: Number(row.weighted_unit_cost_etb ?? 0),
        totalValueEtb: Number(row.total_value_etb ?? 0),
      };
    }),
  };
}

export async function recordImportPaymentFxSupabase(params: {
  poId: string;
  foreignAmount: number;
  spotExchangeRate: number;
  account: FinancialAccount;
  paymentMethod?: string;
  reference?: string;
  paymentDate?: string;
}): Promise<{
  foreignPaid: number;
  cashPaidEtb: number;
  apSettledEtb: number;
  realizedFxGainLossEtb: number;
  journalEntryNumber: string;
}> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('record_import_payment_fx_server', {
    p_po_id: params.poId,
    p_foreign_amount: params.foreignAmount,
    p_spot_exchange_rate: params.spotExchangeRate,
    p_account: params.account,
    p_payment_method: params.paymentMethod ?? 'Bank Transfer',
    p_reference: params.reference ?? '',
    p_payment_date: params.paymentDate ?? null,
  });
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;
  return {
    foreignPaid: Number(res.foreign_paid ?? 0),
    cashPaidEtb: Number(res.cash_paid_etb ?? 0),
    apSettledEtb: Number(res.ap_settled_etb ?? 0),
    realizedFxGainLossEtb: Number(res.realized_fx_gain_loss_etb ?? 0),
    journalEntryNumber: String(res.journal_entry_number ?? ''),
  };
}

export async function getUnrealizedFxReportSupabase(
  spotRates: Partial<Record<ImportCurrency, number>>,
): Promise<UnrealizedFxReport> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_unrealized_fx_report_server', {
    p_spot_rates: spotRates ?? {},
  });
  if (error) throw new Error(error.message);
  const r = (data ?? {}) as Record<string, unknown>;
  const rawRows = Array.isArray(r.rows) ? r.rows : [];
  return {
    totalBookedEtb: Number(r.total_booked_etb ?? 0),
    totalRevaluedEtb: Number(r.total_revalued_etb ?? 0),
    totalUnrealizedGainLossEtb: Number(r.total_unrealized_gain_loss_etb ?? 0),
    rows: rawRows.map((x) => {
      const row = (x ?? {}) as Record<string, unknown>;
      return {
        poId: String(row.po_id ?? ''),
        poNumber: String(row.po_number ?? ''),
        supplierName: String(row.supplier_name ?? ''),
        currency: (row.currency as ImportCurrency) ?? 'USD',
        openForeign: Number(row.open_foreign ?? 0),
        bookedRate: Number(row.booked_rate ?? 1),
        spotRate: Number(row.spot_rate ?? 1),
        bookedEtb: Number(row.booked_etb ?? 0),
        spotEtb: Number(row.spot_etb ?? 0),
        unrealizedGainLossEtb: Number(row.unrealized_gain_loss_etb ?? 0),
      };
    }),
  };
}

export async function listLettersOfCreditSupabase(): Promise<LetterOfCreditRecord[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('list_letters_of_credit_server');
  if (error) throw new Error(error.message);
  if (!Array.isArray(data)) return [];
  return data.map((x) => {
    const r = (x ?? {}) as Record<string, unknown>;
    return {
      id: String(r.id ?? ''),
      lcNumber: String(r.lc_number ?? ''),
      purchaseOrderId: r.purchase_order_id ? String(r.purchase_order_id) : undefined,
      poNumber: String(r.po_number ?? ''),
      supplierId: String(r.supplier_id ?? ''),
      supplierName: String(r.supplier_name ?? ''),
      issuingBank: String(r.issuing_bank ?? ''),
      currency: (r.currency as ImportCurrency) ?? 'USD',
      lcAmountForeign: Number(r.lc_amount_foreign ?? 0),
      exchangeRateToEtb: Number(r.exchange_rate_to_etb ?? 1),
      lcAmountEtb: Number(r.lc_amount_etb ?? 0),
      marginPercent: Number(r.margin_percent ?? 0),
      marginAmountEtb: Number(r.margin_amount_etb ?? 0),
      marginPosted: Boolean(r.margin_posted),
      status: (r.status as LetterOfCreditStatus) ?? 'opened',
      issueDate: String(r.issue_date ?? ''),
      expiryDate: String(r.expiry_date ?? ''),
      daysUntilExpiry: Number(r.days_until_expiry ?? 0),
      notes: String(r.notes ?? ''),
      updatedAt: String(r.updated_at ?? ''),
    };
  });
}

export async function upsertLetterOfCreditSupabase(params: {
  id?: string;
  lcNumber: string;
  supplierId: string;
  issuingBank: string;
  currency: ImportCurrency;
  lcAmountForeign: number;
  exchangeRateToEtb: number;
  marginPercent: number;
  issueDate: string;
  expiryDate: string;
  status: LetterOfCreditStatus;
  purchaseOrderId?: string;
  notes?: string;
  postMarginJournal?: boolean;
}): Promise<{ id: string; lcNumber: string; marginAmountEtb: number }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('upsert_letter_of_credit_server', {
    p_lc_number: params.lcNumber,
    p_supplier_id: params.supplierId,
    p_issuing_bank: params.issuingBank,
    p_currency: params.currency,
    p_lc_amount_foreign: params.lcAmountForeign,
    p_exchange_rate_to_etb: params.exchangeRateToEtb,
    p_margin_percent: params.marginPercent,
    p_issue_date: params.issueDate,
    p_expiry_date: params.expiryDate,
    p_status: params.status,
    p_purchase_order_id: params.purchaseOrderId || null,
    p_notes: params.notes ?? '',
    p_post_margin_journal: Boolean(params.postMarginJournal),
    p_id: params.id || null,
  });
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;
  return {
    id: String(res.id ?? ''),
    lcNumber: String(res.lc_number ?? ''),
    marginAmountEtb: Number(res.margin_amount_etb ?? 0),
  };
}

export async function getLcExpiryAlertsSupabase(withinDays = 30): Promise<LcExpiryAlertRecord[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_lc_expiry_alerts_server', {
    p_within_days: withinDays,
  });
  if (error) throw new Error(error.message);
  if (!Array.isArray(data)) return [];
  return data.map((x) => {
    const r = (x ?? {}) as Record<string, unknown>;
    return {
      id: String(r.id ?? ''),
      lcNumber: String(r.lc_number ?? ''),
      supplierName: String(r.supplier_name ?? ''),
      issuingBank: String(r.issuing_bank ?? ''),
      currency: (r.currency as ImportCurrency) ?? 'USD',
      lcAmountForeign: Number(r.lc_amount_foreign ?? 0),
      marginAmountEtb: Number(r.margin_amount_etb ?? 0),
      status: (r.status as LetterOfCreditStatus) ?? 'opened',
      expiryDate: String(r.expiry_date ?? ''),
      daysUntilExpiry: Number(r.days_until_expiry ?? 0),
    };
  });
}
