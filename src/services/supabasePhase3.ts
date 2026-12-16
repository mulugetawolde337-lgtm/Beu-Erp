import { getSupabaseClient } from '../lib/supabase';
import {
  ExpenseCategory,
  ExpenseRecord,
  FinancialAccount,
  FinancialSettings,
  ImportCurrency,
  ImportOrder,
  ImportOrderItem,
  ImportOrderStatus,
  LedgerEntry,
  PaymentMethod,
  Product,
  Supplier,
} from '../types/erp';
import { assertOnlineForServerConfirmation } from './supabasePhase2';
import { loadLocalWorkspace } from './localErpDb';
import {
  fetchCustomers,
  fetchExpenses,
  fetchProducts,
  fetchSerialUnits,
  fetchStockMovements,
  fetchSuppliers,
  fetchSales,
} from './erpFirestore';
import type { CsvEntityType, CsvValidationIssue } from '../utils/csvImportExport';

export interface StorageAndDbMetrics {
  dbSizeBytes: number;
  dbLimitBytes: number;
  dbWarningBytes: number;
  isDbWarning: boolean;
  storageSizeBytes: number;
  storageLimitBytes: number;
  storageWarningBytes: number;
  isStorageWarning: boolean;
  lastBackupAt: string | null;
  daysSinceBackup: number | null;
  isBackupOverdue: boolean;
  tableSizes: Array<{ table: string; bytes: number; approxRows: number }>;
}

export interface BackupExportPayload {
  format: 'BEU_ERP_BACKUP_V1';
  exported_at: string;
  exported_by: string;
  counts: Record<string, number>;
  totals_etb: Record<string, number>;
  tables: Record<string, unknown[]>;
}

export interface BackupHistoryEntry {
  id: string;
  filename: string;
  backupType: string;
  payloadSha256: string;
  dbSizeBytes: number;
  recordCounts: Record<string, number>;
  totalsEtb: Record<string, number>;
  createdAt: string;
}

export interface RestoreValidationReport {
  dryRun: boolean;
  expectedFromBackup: {
    counts: Record<string, number>;
    totalsEtb: Record<string, number>;
  };
  countsBefore: Record<string, number>;
  totalsBefore: Record<string, number>;
  countsAfter: Record<string, number>;
  totalsAfter: Record<string, number>;
  processed: Record<string, number>;
  piiRecordsDecryptable: number;
  errors: CsvValidationIssue[];
}

export interface SafeCleanupPreview {
  hasFreshBackup: boolean;
  lastBackupAt: string | null;
  staleUnnumberedDrafts: number;
  cancelledUnnumberedQuotes: number;
  testDrafts: number;
  oldLoginAttempts: number;
  tempStorageFiles: number;
  expiredRejectedAccessRequests: number;
  protectedTables: string[];
}

export interface SafeCleanupResult {
  deletedDraftsOrCancelled: number;
  deletedLoginAttempts: number;
  deletedTempFiles: number;
  deletedRejectedAccessRequests: number;
}

export interface LegacyMigrationSourceData {
  sourceSystem: 'local_indexeddb' | 'firebase_firestore';
  products: unknown[];
  suppliers: unknown[];
  customers: unknown[];
  serialUnits: unknown[];
  movements: unknown[];
  sales: unknown[];
  expenses: unknown[];
}

export interface LegacyMigrationReport {
  dryRun: boolean;
  countsBefore: Record<string, number>;
  totalsBefore: Record<string, number>;
  countsAfter: Record<string, number>;
  totalsAfter: Record<string, number>;
  importedCounts: Record<string, number>;
  skippedCounts: Record<string, number>;
  errors: CsvValidationIssue[];
}

export interface CsvImportReport {
  dryRun: boolean;
  entityType: CsvEntityType;
  inserted: number;
  skipped: number;
  countsBefore: Record<string, number>;
  countsAfter: Record<string, number>;
  errors: CsvValidationIssue[];
}

function normalizeIssueList(raw: unknown): CsvValidationIssue[] {
  if (!Array.isArray(raw)) return [];
  return raw.map((item, idx) => {
    const r = (item ?? {}) as Record<string, unknown>;
    return {
      row: Number(r.row ?? idx + 1),
      entity: String(r.entity ?? ''),
      identifier: String(r.identifier ?? r.legacyId ?? ''),
      error: String(r.error ?? 'Unknown error'),
    };
  });
}

export async function fetchSupabaseSuppliers(canViewCosts = false): Promise<Supplier[]> {
  const supabase = getSupabaseClient();
  const viewName = canViewCosts ? 'suppliers_privileged' : 'suppliers_public';
  const { data, error } = await supabase
    .from(viewName)
    .select('*')
    .order('name');
  if (error || !data) return [];

  return data.map((row) => ({
    id: String(row.id),
    name: String(row.name ?? ''),
    country: String(row.country ?? ''),
    contactPerson: String(row.contact_person ?? ''),
    phone: row.phone_last4 ? `***${row.phone_last4}` : '',
    email: String(row.email ?? ''),
    currency: (row.currency as ImportCurrency) ?? 'USD',
    paymentTerms: String(row.payment_terms ?? ''),
    totalPayableEtb: canViewCosts ? Number(row.total_payable_etb ?? 0) : 0,
    createdByUid: String(row.created_by_uid ?? ''),
    createdAt: String(row.created_at ?? new Date().toISOString()),
    updatedAt: String(row.updated_at ?? new Date().toISOString()),
  }));
}

export async function fetchSupabaseImportOrders(
  products: Product[],
  canViewCosts = false,
): Promise<ImportOrder[]> {
  const supabase = getSupabaseClient();
  const poView = canViewCosts ? 'purchase_orders_privileged' : 'purchase_orders_public';
  const linesView = canViewCosts ? 'purchase_order_lines' : 'purchase_order_lines_public';
  const [{ data: poRows, error: poErr }, { data: lineRows }] = await Promise.all([
    supabase
      .from(poView)
      .select('*')
      .order('created_at', { ascending: false }),
    supabase.from(linesView).select('*'),
  ]);
  if (poErr || !poRows) return [];

  const prodMap = new Map(products.map((p) => [p.id, p]));
  const linesByPo = new Map<string, ImportOrderItem[]>();

  for (const l of lineRows ?? []) {
    const poId = String(l.purchase_order_id);
    const prod = prodMap.get(String(l.product_id));
    const list = linesByPo.get(poId) ?? [];
    list.push({
      id: String(l.id ?? ''),
      productId: String(l.product_id),
      productName: prod?.name ?? 'Equipment',
      modelNumber: prod?.modelNumber ?? '',
      isSerialized: prod ? prod.isSerialized : true,
      quantity: Number(l.quantity ?? 0),
      receivedQuantity: Number(l.received_quantity ?? 0),
      unitForeignCost: canViewCosts ? Number(l.unit_foreign_cost ?? 0) : 0,
      unitLandedCostEtb: canViewCosts ? Number(l.unit_landed_cost_etb ?? 0) : 0,
      allocatedOverheadEtb: canViewCosts && l.allocated_overhead_etb != null ? Number(l.allocated_overhead_etb) : undefined,
      lineLandedTotalEtb: canViewCosts && l.line_landed_total_etb != null ? Number(l.line_landed_total_etb) : undefined,
      receivedSerials: Array.isArray(l.received_serials)
        ? l.received_serials.map(String)
        : undefined,
    });
    linesByPo.set(poId, list);
  }

  return poRows.map((row) => ({
    id: String(row.id),
    poNumber: String(row.po_number ?? ''),
    supplierId: String(row.supplier_id ?? ''),
    supplierName: String(row.supplier_name ?? ''),
    status: (row.status as ImportOrderStatus) ?? 'Ordered',
    currency: (row.currency as ImportCurrency) ?? 'USD',
    exchangeRateToEtb: canViewCosts ? Number(row.exchange_rate_to_etb ?? 1) : 1,
    foreignTotal: canViewCosts && row.foreign_total != null ? Number(row.foreign_total) : undefined,
    paidForeign: canViewCosts && row.paid_foreign != null ? Number(row.paid_foreign) : undefined,
    freightCostEtb: canViewCosts ? Number(row.freight_cost_etb ?? 0) : 0,
    customsDutyEtb: canViewCosts ? Number(row.customs_duty_etb ?? 0) : 0,
    clearingCostEtb: canViewCosts && row.clearing_cost_etb != null ? Number(row.clearing_cost_etb) : 0,
    portChargesEtb: canViewCosts && row.port_charges_etb != null ? Number(row.port_charges_etb) : 0,
    otherCostsEtb: canViewCosts ? Number(row.other_costs_etb ?? 0) : 0,
    allocationMethod: row.allocation_method === 'weight' ? 'weight' : 'value',
    items: linesByPo.get(String(row.id)) ?? [],
    warehouseLocation: String(row.warehouse_location ?? 'Kaliti Main Hub'),
    subtotalEtb: canViewCosts ? Number(row.subtotal_etb ?? 0) : 0,
    totalLandedCostEtb: canViewCosts ? Number(row.total_landed_cost_etb ?? 0) : 0,
    paidAmountEtb: canViewCosts ? Number(row.paid_amount_etb ?? 0) : 0,
    notes: String(row.notes ?? ''),
    createdByUid: String(row.created_by_uid ?? ''),
    createdByName: String(row.created_by_name ?? ''),
    createdByEmail: String(row.created_by_email ?? ''),
    receivedAt: row.received_at ? String(row.received_at) : undefined,
    createdAt: String(row.created_at ?? new Date().toISOString()),
    updatedAt: String(row.updated_at ?? new Date().toISOString()),
  }));
}

export async function fetchSupabaseExpenses(): Promise<ExpenseRecord[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase
    .from('expenses_privileged')
    .select('*')
    .order('incurred_date', { ascending: false });
  if (error || !data) return [];

  return data.map((row) => ({
    id: String(row.id),
    category: (row.category as ExpenseCategory) ?? 'Other',
    description: String(row.description ?? ''),
    amountEtb: Number(row.amount_etb ?? 0),
    paymentMethod: (row.payment_method as PaymentMethod) ?? 'Bank Transfer',
    account: (row.account as FinancialAccount) ?? 'Bank',
    referenceCode: String(row.reference_code ?? ''),
    incurredDate: String(row.incurred_date ?? ''),
    vatInputEtb: Number(row.vat_input_etb ?? 0),
    recordedByUid: String(row.recorded_by_uid ?? ''),
    recordedByName: String(row.recorded_by_name ?? ''),
    recordedByEmail: String(row.recorded_by_email ?? ''),
    createdAt: String(row.created_at ?? new Date().toISOString()),
  }));
}

export async function fetchSupabaseCashBankLedger(): Promise<LedgerEntry[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase
    .from('cash_bank_ledger_privileged')
    .select('*')
    .order('created_at', { ascending: false })
    .limit(500);
  if (error || !data) return [];

  return data.map((row) => ({
    id: String(row.id),
    account: (row.account as FinancialAccount) ?? 'Bank',
    entryType: row.entry_type === 'Inflow' ? 'Inflow' : 'Outflow',
    sourceType: (row.source_type as LedgerEntry['sourceType']) ?? 'Manual',
    sourceId: String(row.source_id ?? ''),
    reference: String(row.reference ?? ''),
    description: String(row.description ?? ''),
    amountEtb: Number(row.amount_etb ?? 0),
    recordedByUid: String(row.recorded_by_uid ?? ''),
    recordedByName: String(row.recorded_by_name ?? ''),
    createdAt: String(row.created_at ?? new Date().toISOString()),
  }));
}

export async function createSupplierSupabase(input: {
  name: string;
  country: string;
  contactPerson: string;
  phone: string;
  email: string;
  currency: ImportCurrency;
  paymentTerms: string;
}): Promise<string> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('create_supplier_secure', {
    p_name: input.name,
    p_country: input.country,
    p_contact_person: input.contactPerson,
    p_phone: input.phone,
    p_email: input.email,
    p_currency: input.currency,
    p_payment_terms: input.paymentTerms,
  });
  if (error) throw new Error(error.message);
  return String(data);
}

export async function createImportOrderSupabase(input: {
  supplierId: string;
  currency: ImportCurrency;
  exchangeRateToEtb: number;
  freightCostEtb: number;
  customsDutyEtb: number;
  otherCostsEtb: number;
  warehouseLocation: string;
  notes?: string;
  items: Array<{ productId: string; quantity: number; unitForeignCost: number }>;
}): Promise<{ id: string; po_number: string }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('create_purchase_order_server', {
    p_supplier_id: input.supplierId,
    p_currency: input.currency,
    p_exchange_rate_to_etb: input.exchangeRateToEtb,
    p_freight_cost_etb: input.freightCostEtb,
    p_customs_duty_etb: input.customsDutyEtb,
    p_other_costs_etb: input.otherCostsEtb,
    p_warehouse_ref: input.warehouseLocation,
    p_notes: input.notes ?? '',
    p_items: input.items,
  });
  if (error) throw new Error(error.message);
  return data as { id: string; po_number: string };
}

export async function advanceImportOrderStatusSupabase(
  poId: string,
  nextStatus: Exclude<ImportOrderStatus, 'Received'>,
): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('advance_purchase_order_status', {
    p_po_id: poId,
    p_next_status: nextStatus,
  });
  if (error) throw new Error(error.message);
}

export async function receiveImportOrderSupabase(
  poId: string,
  serialsByProductId: Record<string, string[]>,
): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('receive_purchase_order_server', {
    p_po_id: poId,
    p_serials_by_product: serialsByProductId,
  });
  if (error) throw new Error(error.message);
}

export async function recordImportPaymentSupabase(params: {
  poId: string;
  amountEtb: number;
  account: FinancialAccount;
  paymentMethod?: string;
  reference?: string;
  paymentDate?: string;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('record_import_payment_server', {
    p_po_id: params.poId,
    p_amount_etb: params.amountEtb,
    p_account: params.account,
    p_payment_method: params.paymentMethod ?? 'Bank Transfer',
    p_reference: params.reference ?? '',
    p_payment_date: params.paymentDate || null,
  });
  if (error) throw new Error(error.message);
}

export async function createExpenseSupabase(input: {
  category: ExpenseCategory;
  description: string;
  amountEtb: number;
  paymentMethod: PaymentMethod;
  account: FinancialAccount;
  referenceCode?: string;
  incurredDate: string;
  expenseAccountCode?: string;
  vatInputEtb?: number;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('create_expense_server', {
    p_category: input.category,
    p_description: input.description,
    p_amount_etb: input.amountEtb,
    p_payment_method: input.paymentMethod,
    p_account: input.account,
    p_reference_code: input.referenceCode ?? '',
    p_incurred_date: input.incurredDate,
    p_expense_account_code: input.expenseAccountCode ?? '6000',
    p_vat_input_etb: input.vatInputEtb ?? 0,
  });
  if (error) throw new Error(error.message);
}

export async function updateFinancialSettingsSupabase(params: {
  vatRatePercent?: number;
  periodLockBefore?: string | null;
  clearPeriodLock?: boolean;
  backupPublicKeyPem?: string | null;
  vatInputEnabled?: boolean;
  disableLegacyOfflineModes?: boolean;
}): Promise<FinancialSettings> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('update_financial_settings_server', {
    p_vat_rate_percent: params.vatRatePercent ?? null,
    p_period_lock_before: params.periodLockBefore ?? null,
    p_clear_period_lock: Boolean(params.clearPeriodLock),
    p_backup_public_key_pem: params.backupPublicKeyPem ?? null,
    p_vat_input_enabled:
      typeof params.vatInputEnabled === 'boolean' ? params.vatInputEnabled : null,
    p_disable_legacy_offline_modes:
      typeof params.disableLegacyOfflineModes === 'boolean'
        ? params.disableLegacyOfflineModes
        : null,
  });
  if (error) throw new Error(error.message);
  const row = (data ?? {}) as Record<string, unknown>;
  return {
    vatRatePercent: Number(row.vat_rate_percent ?? 15),
    vatInputEnabled: Boolean(row.vat_input_enabled),
    defaultCurrency: 'ETB',
    quoteExpiryHours: row.quote_expiry_hours != null ? Number(row.quote_expiry_hours) : undefined,
    maxUnapprovedDiscountPercent:
      row.max_unapproved_discount_percent != null ? Number(row.max_unapproved_discount_percent) : undefined,
    periodLockBefore: row.period_lock_before ? String(row.period_lock_before) : undefined,
    lastBackupAt: row.last_backup_at ? String(row.last_backup_at) : undefined,
    backupPublicKeyPem: row.backup_public_key_pem ? String(row.backup_public_key_pem) : undefined,
    warrantyStartMode: row.warranty_start_mode === 'delivery' ? 'delivery' : 'sale',
    warrantyReplacementMode: row.warranty_replacement_mode === 'restart' ? 'restart' : 'carry_over',
    landedCostAllocationMethod: row.landed_cost_allocation_method === 'weight' ? 'weight' : 'value',
    disableLegacyOfflineModes: Boolean(row.disable_legacy_offline_modes),
    updatedByUid: row.updated_by_uid ? String(row.updated_by_uid) : undefined,
    updatedAt: String(row.updated_at ?? new Date().toISOString()),
  };
}

export async function fetchStorageMetricsSupabase(): Promise<StorageAndDbMetrics> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_storage_and_db_metrics');
  if (error) throw new Error(error.message);
  const row = (data ?? {}) as Record<string, unknown>;
  const rawTables = Array.isArray(row.table_sizes) ? row.table_sizes : [];

  return {
    dbSizeBytes: Number(row.db_size_bytes ?? 0),
    dbLimitBytes: Number(row.db_limit_bytes ?? 524288000),
    dbWarningBytes: Number(row.db_warning_bytes ?? 419430400),
    isDbWarning: Boolean(row.is_db_warning),
    storageSizeBytes: Number(row.storage_size_bytes ?? 0),
    storageLimitBytes: Number(row.storage_limit_bytes ?? 1073741824),
    storageWarningBytes: Number(row.storage_warning_bytes ?? 838860800),
    isStorageWarning: Boolean(row.is_storage_warning),
    lastBackupAt: row.last_backup_at ? String(row.last_backup_at) : null,
    daysSinceBackup: row.days_since_backup != null ? Number(row.days_since_backup) : null,
    isBackupOverdue: Boolean(row.is_backup_overdue),
    tableSizes: rawTables.map((tItem) => {
      const rec = (tItem ?? {}) as Record<string, unknown>;
      return {
        table: String(rec.table ?? ''),
        bytes: Number(rec.bytes ?? 0),
        approxRows: Number(rec.approx_rows ?? 0),
      };
    }),
  };
}

export async function exportFullBackupPayloadSupabase(): Promise<BackupExportPayload> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('export_full_erp_backup_payload');
  if (error) throw new Error(error.message);
  return data as BackupExportPayload;
}

export async function recordBackupExportMetadataSupabase(params: {
  filename: string;
  payloadSha256: string;
  counts: Record<string, number>;
  totalsEtb: Record<string, number>;
}): Promise<string> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('record_backup_export_metadata', {
    p_filename: params.filename,
    p_payload_sha256: params.payloadSha256,
    p_counts: params.counts,
    p_totals_etb: params.totalsEtb,
  });
  if (error) throw new Error(error.message);
  return String(data);
}

export async function fetchBackupHistorySupabase(): Promise<BackupHistoryEntry[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase
    .from('backup_history')
    .select('*')
    .order('created_at', { ascending: false })
    .limit(20);
  if (error || !data) return [];

  return data.map((row) => ({
    id: String(row.id),
    filename: String(row.filename ?? ''),
    backupType: String(row.backup_type ?? ''),
    payloadSha256: String(row.payload_sha256 ?? ''),
    dbSizeBytes: Number(row.db_size_bytes ?? 0),
    recordCounts: (row.record_counts ?? {}) as Record<string, number>,
    totalsEtb: (row.totals_etb ?? {}) as Record<string, number>,
    createdAt: String(row.created_at ?? new Date().toISOString()),
  }));
}

export async function restoreBackupPayloadSupabase(
  payload: Record<string, unknown>,
  dryRun: boolean,
  confirmOverwrite = false,
): Promise<RestoreValidationReport> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('restore_erp_backup_payload', {
    p_payload: payload,
    p_dry_run: dryRun,
    p_confirm_overwrite: confirmOverwrite,
  });
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;
  const expected = (res.expected_from_backup ?? {}) as Record<string, unknown>;

  return {
    dryRun: Boolean(res.dry_run),
    expectedFromBackup: {
      counts: (expected.counts ?? {}) as Record<string, number>,
      totalsEtb: (expected.totals_etb ?? {}) as Record<string, number>,
    },
    countsBefore: (res.counts_before ?? {}) as Record<string, number>,
    totalsBefore: (res.totals_before ?? {}) as Record<string, number>,
    countsAfter: (res.counts_after ?? {}) as Record<string, number>,
    totalsAfter: (res.totals_after ?? {}) as Record<string, number>,
    processed: (res.processed ?? {}) as Record<string, number>,
    piiRecordsDecryptable: Number(res.pii_records_decryptable ?? 0),
    errors: normalizeIssueList(res.errors),
  };
}

export async function previewSafeCleanupSupabase(): Promise<SafeCleanupPreview> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('preview_safe_cleanup');
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;
  return {
    hasFreshBackup: Boolean(res.has_fresh_backup),
    lastBackupAt: res.last_backup_at ? String(res.last_backup_at) : null,
    staleUnnumberedDrafts: Number(res.stale_unnumbered_drafts ?? 0),
    cancelledUnnumberedQuotes: Number(res.cancelled_unnumbered_quotes ?? 0),
    testDrafts: Number(res.test_drafts ?? 0),
    oldLoginAttempts: Number(res.old_login_attempts ?? 0),
    tempStorageFiles: Number(res.temp_storage_files ?? 0),
    expiredRejectedAccessRequests: Number(res.expired_rejected_access_requests ?? 0),
    protectedTables: Array.isArray(res.protected_tables)
      ? res.protected_tables.map(String)
      : [],
  };
}

export async function executeSafeCleanupSupabase(): Promise<SafeCleanupResult> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('execute_safe_cleanup', {
    p_confirm: true,
  });
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;
  return {
    deletedDraftsOrCancelled: Number(res.deleted_drafts_or_cancelled ?? 0),
    deletedLoginAttempts: Number(res.deleted_login_attempts ?? 0),
    deletedTempFiles: Number(res.deleted_temp_files ?? 0),
    deletedRejectedAccessRequests: Number(res.deleted_rejected_access_requests ?? 0),
  };
}

export async function gatherLegacyMigrationSource(
  sourceSystem: 'local_indexeddb' | 'firebase_firestore',
): Promise<LegacyMigrationSourceData> {
  if (sourceSystem === 'local_indexeddb') {
    const ws = await loadLocalWorkspace();
    if (!ws) {
      throw new Error('NO_LOCAL_WORKSPACE_DATA');
    }
    return {
      sourceSystem: 'local_indexeddb',
      products: ws.products ?? [],
      suppliers: ws.suppliers ?? [],
      customers: ws.customers ?? [],
      serialUnits: ws.serialUnits ?? [],
      movements: ws.movements ?? [],
      sales: ws.sales ?? [],
      expenses: ws.expenses ?? [],
    };
  }

  const [products, suppliers, customers, serialUnits, movements, sales, expenses] =
    await Promise.all([
      fetchProducts(),
      fetchSuppliers(),
      fetchCustomers(),
      fetchSerialUnits(),
      fetchStockMovements(),
      fetchSales(),
      fetchExpenses(),
    ]);

  return {
    sourceSystem: 'firebase_firestore',
    products,
    suppliers,
    customers,
    serialUnits,
    movements,
    sales,
    expenses,
  };
}

export async function importLegacyBatchSupabase(
  source: LegacyMigrationSourceData,
  dryRun: boolean,
): Promise<LegacyMigrationReport> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('import_legacy_batch_server', {
    p_payload: {
      source_system: source.sourceSystem,
      products: source.products,
      suppliers: source.suppliers,
      customers: source.customers,
      serialUnits: source.serialUnits,
      movements: source.movements,
      sales: source.sales,
      expenses: source.expenses,
    },
    p_dry_run: dryRun,
  });
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;

  return {
    dryRun: Boolean(res.dry_run),
    countsBefore: (res.counts_before ?? {}) as Record<string, number>,
    totalsBefore: (res.totals_before ?? {}) as Record<string, number>,
    countsAfter: (res.counts_after ?? {}) as Record<string, number>,
    totalsAfter: (res.totals_after ?? {}) as Record<string, number>,
    importedCounts: (res.imported_counts ?? {}) as Record<string, number>,
    skippedCounts: (res.skipped_counts ?? {}) as Record<string, number>,
    errors: normalizeIssueList(res.errors),
  };
}

export async function importCsvEntitiesSupabase(params: {
  entityType: CsvEntityType;
  rows: Array<Record<string, string>>;
  dryRun: boolean;
}): Promise<CsvImportReport> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('import_csv_entities_server', {
    p_entity_type: params.entityType,
    p_rows: params.rows,
    p_dry_run: params.dryRun,
  });
  if (error) throw new Error(error.message);
  const res = (data ?? {}) as Record<string, unknown>;

  return {
    dryRun: Boolean(res.dry_run),
    entityType: (res.entity_type as CsvEntityType) ?? params.entityType,
    inserted: Number(res.inserted ?? 0),
    skipped: Number(res.skipped ?? 0),
    countsBefore: (res.counts_before ?? {}) as Record<string, number>,
    countsAfter: (res.counts_after ?? {}) as Record<string, number>,
    errors: normalizeIssueList(res.errors),
  };
}
