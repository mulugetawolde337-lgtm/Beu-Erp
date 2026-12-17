import { getSupabaseClient } from '../lib/supabase';
import {
  Customer,
  CustomerType,
  EquipmentType,
  FinancialAccount,
  FuelType,
  Language,
  MovementType,
  Product,
  SaleDocType,
  SaleLineItem,
  SalePaymentStatus,
  SaleRecord,
  SerialStatus,
  SerialUnit,
  StockMovement,
  StockStatus,
  UserProfile,
  UserRole,
} from '../types/erp';
import { roleCanViewCosts } from '../utils/roleMapping';
import { mapInventoryErrorCode } from '../utils/localStateEngine';
import { t, TranslationKey } from '../i18n/translations';
import type { ExecuteStockMovementPayload, RegisterProductPayload } from '../types/erpPayloads';

function mapDbSerialStatus(status: string): SerialStatus {
  switch (status) {
    case 'in_stock':
      return SerialStatus.IN_STOCK;
    case 'reserved':
      return SerialStatus.RESERVED;
    case 'in_transit':
      return SerialStatus.IN_TRANSIT;
    case 'sold':
      return SerialStatus.SOLD;
    case 'damaged':
      return SerialStatus.DAMAGED;
    case 'returned':
      return SerialStatus.RETURNED;
    default:
      return SerialStatus.IN_STOCK;
  }
}

function mapDbMovementType(mvType: string): MovementType {
  switch (mvType) {
    case 'receive':
    case 'transfer_in':
      return mvType === 'transfer_in' ? MovementType.TRANSFER : MovementType.RECEIVE;
    case 'transfer_out':
      return MovementType.TRANSFER;
    case 'adjustment':
      return MovementType.ADJUSTMENT;
    case 'reserve':
      return MovementType.RESERVE;
    case 'release':
      return MovementType.RELEASE;
    case 'sale':
      return MovementType.SALE;
    case 'return':
      return MovementType.RETURN;
    default:
      return MovementType.ADJUSTMENT;
  }
}

export function isDeviceOnline(): boolean {
  return typeof navigator === 'undefined' || navigator.onLine !== false;
}

export function assertOnlineForServerConfirmation(): void {
  if (!isDeviceOnline()) {
    throw new Error('OFFLINE_SERVER_CONFIRMATION_REQUIRED');
  }
}

export function mapPhase2ServerErrorKey(err: unknown): TranslationKey | null {
  const msg = err instanceof Error ? err.message : String(err ?? '');
  if (!msg) return null;

  if (
    msg.includes('Already reserved by another document') ||
    msg.includes('SERIAL_ALREADY_RESERVED')
  ) {
    return 'errSerialAlreadyReservedByOtherDoc';
  }
  if (msg.includes('CREDIT_LIMIT_EXCEEDED')) {
    return 'errCreditLimitExceeded';
  }
  if (msg.includes('DISCOUNT_APPROVAL_REQUIRED')) {
    return 'errDiscountApprovalRequired';
  }
  if (msg.includes('PERIOD_LOCKED')) {
    return 'errPeriodLocked';
  }
  if (msg.includes('FINALIZED_INVOICE_IMMUTABLE')) {
    return 'errFinalizedInvoiceImmutable';
  }
  if (msg.includes('OFFLINE_SERVER_CONFIRMATION_REQUIRED')) {
    return 'errOfflineServerConfirmationRequired';
  }
  if (msg.includes('COUNT_MISMATCH')) {
    return 'errSerialCountMismatch';
  }
  if (
    msg.includes('INSUFFICIENT_AVAILABLE_STOCK') ||
    msg.includes('SERIAL_NOT_AVAILABLE')
  ) {
    return 'errInsufficientStock';
  }
  if (msg.includes('INSUFFICIENT_RESERVED_STOCK')) {
    return 'errInsufficientReserved';
  }
  if (msg.includes('SAME_WAREHOUSE')) {
    return 'errSameWarehouse';
  }
  if (msg.includes('NEGATIVE_STOCK_BLOCKED')) {
    return 'errNegativeStock';
  }
  if (msg.includes('REASON_REQUIRED')) {
    return 'errReasonRequired';
  }
  if (msg.includes('FRESH_BACKUP_REQUIRED')) {
    return 'errFreshBackupRequired';
  }
  if (msg.includes('PO_ALREADY_RECEIVED')) {
    return 'errPoAlreadyReceived';
  }
  if (msg.includes('UNBALANCED_JOURNAL_ENTRY')) {
    return 'errUnbalancedJournal';
  }
  if (msg.includes('SYSTEM_ACCOUNT_PROTECTED')) {
    return 'errSystemAccountProtected';
  }
  if (msg.includes('ACCOUNT_IN_USE')) {
    return 'errAccountInUse';
  }
  if (msg.includes('ACCOUNT_INACTIVE')) {
    return 'errAccountInactive';
  }
  if (msg.includes('CANNOT_REVERSE_REVERSAL')) {
    return 'errCannotReverseReversal';
  }
  if (msg.includes('JOURNAL_ALREADY_REVERSED')) {
    return 'errJournalAlreadyReversed';
  }
  if (msg.includes('OVER_RECEIPT_BLOCKED')) {
    return 'errOverReceiptBlocked';
  }
  if (msg.includes('PO_ALREADY_SETTLED')) {
    return 'errPoAlreadySettled';
  }
  if (msg.includes('LC_NUMBER_AND_BANK_REQUIRED')) {
    return 'errLcFieldsRequired';
  }
  if (msg.includes('VAT_INPUT_DISABLED')) {
    return 'errVatInputDisabled';
  }
  if (msg.includes('RECONCILIATION_VARIANCE_BLOCKS_CLOSE')) {
    return 'errReconciliationBlocksClose';
  }
  if (msg.includes('COST_LINE_ALREADY_PAID')) {
    return 'errCostLineAlreadyPaid';
  }
  if (msg.includes('COST_LINE_NOT_FOUND')) {
    return 'errCostLineNotFound';
  }
  if (msg.includes('MFA_REQUIRED')) {
    return 'errMfaRequired';
  }
  if (msg.includes('INVALID_SERVICE_TYPE')) {
    return 'errInvalidServiceType';
  }
  if (msg.includes('ALREADY_FINALIZED')) {
    return 'errAlreadyFinalized';
  }
  if (msg.includes('CUSTOMER_NOT_FOUND')) {
    return 'errCustomerNotFound';
  }
  if (msg.includes('SUPPLIER_NOT_FOUND')) {
    return 'errSupplierNotFound';
  }
  if (msg.includes('PRODUCT_NOT_FOUND')) {
    return 'errProductNotFound';
  }
  if (msg.includes('WAREHOUSE_NOT_FOUND')) {
    return 'errWarehouseNotFound';
  }
  if (msg.includes('WARRANTY_NOT_FOUND')) {
    return 'errWarrantyNotFound';
  }
  if (msg.includes('WARRANTY_NOT_STARTED')) {
    return 'errWarrantyPendingDelivery';
  }
  if (msg.includes('WARRANTY_EXPIRED')) {
    return 'errWarrantyExpired';
  }
  if (msg.includes('WARRANTY_VOID')) {
    return 'errWarrantyVoid';
  }
  if (msg.includes('SERIAL_NOT_FOUND')) {
    return 'errSerialNotFound';
  }
  if (msg.includes('SPARE_PART_MUST_BE_NON_SERIALIZED')) {
    return 'errSparePartNonSerializedOnly';
  }
  if (msg.includes('SERIAL_ALREADY_ON_ACTIVE_DELIVERY_NOTE')) {
    return 'errSerialAlreadyOnDeliveryNote';
  }
  if (msg.includes('RECEIVER_NAME_REQUIRED')) {
    return 'errReceiverNameRequired';
  }
  if (msg.includes('DELIVERY_NOTE_IMMUTABLE')) {
    return 'errDeliveryNoteImmutable';
  }
  if (msg.includes('DELIVERY_QTY_EXCEEDS_INVOICE')) {
    return 'errDeliveryQtyExceedsInvoice';
  }
  if (msg.includes('UNAUTHORIZED')) {
    return 'errNoPermission';
  }
  return null;
}

export function formatPhase2Error(err: unknown, language: Language): string {
  const key = mapPhase2ServerErrorKey(err);
  if (key) return t(language, key);

  const invKey = mapInventoryErrorCode(err);
  if (invKey !== 'errRequiredFields') {
    return t(language, invKey);
  }

  const msg = (err instanceof Error ? err.message : String(err ?? '')).trim();
  if (
    !msg ||
    /REQUIRED_FIELDS|INVALID_QUANTITY|INVALID_AMOUNT|ITEMS_REQUIRED|WORK_DESCRIPTION_REQUIRED|ISSUE_DESCRIPTION_REQUIRED|SUPPLIER_NAME_REQUIRED|CUSTOMER_NAME_REQUIRED/i.test(
      msg,
    )
  ) {
    return t(language, 'errRequiredFields');
  }
  return msg || t(language, 'errGeneric');
}

export async function fetchSupabaseCatalogWithStock(role: UserRole): Promise<Product[]> {
  const supabase = getSupabaseClient();
  const canCost = roleCanViewCosts(role);
  const viewName = canCost ? 'products_catalog_privileged' : 'products_catalog_public';

  const [{ data, error }, { data: weightRows }] = await Promise.all([
    supabase.from(viewName).select('*').order('name'),
    supabase.from('products').select('id, weight_kg'),
  ]);
  if (error || !data) return [];

  const weightMap = new Map(
    (weightRows ?? []).map((w) => [String(w.id), Number(w.weight_kg ?? 0)]),
  );

  return data.map((row) => ({
    id: String(row.id),
    equipmentType: (row.equipment_type as EquipmentType) ?? EquipmentType.GENERATOR,
    name: String(row.name ?? ''),
    brand: String(row.brand ?? ''),
    modelNumber: String(row.model_number ?? ''),
    category: String(row.category ?? ''),
    specifications: String(row.specifications ?? ''),
    powerKva: Number(row.power_kva ?? 0),
    fuelType: (row.fuel_type as FuelType) ?? FuelType.DIESEL,
    manufacturer: String(row.manufacturer ?? ''),
    purchaseCostEtb: canCost ? Number(row.purchase_cost_etb ?? 0) : 0,
    sellingPriceEtb: Number(row.selling_price_etb ?? 0),
    quantityOnHand: Number(row.quantity_on_hand ?? 0),
    quantityReserved: Number(row.quantity_reserved ?? 0),
    minStockLevel: Number(row.min_stock_level ?? 0),
    warehouseLocation: String(row.warehouse_location ?? 'Kaliti Main Hub'),
    imageUrl: String(row.image_url ?? ''),
    isSerialized: Boolean(row.is_serialized),
    weightKg: weightMap.get(String(row.id)) ?? Number(row.weight_kg ?? 0),
    stockStatus: (row.stock_status as StockStatus) ?? StockStatus.IN_STOCK,
    defaultWarrantyMonths:
      row.default_warranty_months != null ? Number(row.default_warranty_months) : 12,
    serviceIntervalMonths:
      row.service_interval_months != null ? Number(row.service_interval_months) : null,
    serviceIntervalHours:
      row.service_interval_hours != null ? Number(row.service_interval_hours) : null,
    createdByUid: String(row.created_by_uid ?? ''),
    createdAt: String(row.created_at ?? new Date().toISOString()),
    updatedAt: String(row.updated_at ?? new Date().toISOString()),
  }));
}

export async function fetchSupabaseSerialUnitsWithProducts(
  role: UserRole,
  products: Product[],
): Promise<SerialUnit[]> {
  const supabase = getSupabaseClient();
  const canCost = roleCanViewCosts(role);
  const viewName = canCost ? 'serial_numbers_privileged' : 'serial_numbers_public';

  const [{ data: serialRows, error }, { data: whRows }] = await Promise.all([
    supabase.from(viewName).select('*').order('created_at', { ascending: false }),
    supabase.from('warehouses').select('id, name'),
  ]);

  if (error || !serialRows) return [];

  const prodMap = new Map(products.map((p) => [p.id, p]));
  const whMap = new Map((whRows ?? []).map((w) => [String(w.id), String(w.name)]));

  return serialRows.map((row) => {
    const prod = prodMap.get(String(row.product_id));
    return {
      id: String(row.id),
      serialNumber: String(row.serial_no ?? ''),
      productId: String(row.product_id ?? ''),
      productName: prod?.name ?? '',
      modelNumber: prod?.modelNumber ?? '',
      powerKva: prod?.powerKva ?? 0,
      warehouseLocation: whMap.get(String(row.warehouse_id)) ?? 'Kaliti Main Hub',
      status: mapDbSerialStatus(String(row.status ?? 'in_stock')),
      purchaseCostEtb: canCost ? Number(row.purchase_cost_etb ?? 0) : 0,
      notes: String(row.notes ?? ''),
      reservedDocId: row.reserved_doc_id ? String(row.reserved_doc_id) : undefined,
      reservedExpiresAt: row.reserved_expires_at ? String(row.reserved_expires_at) : undefined,
      soldSaleId: undefined,
      saleInvoiceId: row.sold_sale_id ? String(row.sold_sale_id) : undefined,
      warrantyStartsAt: row.warranty_starts_at ? String(row.warranty_starts_at) : undefined,
      warrantyMonths: row.warranty_months != null ? Number(row.warranty_months) : undefined,
      lastServiceDate: row.last_service_date ? String(row.last_service_date) : undefined,
      nextServiceDate: row.next_service_date ? String(row.next_service_date) : undefined,
      runningHours: row.running_hours != null ? Number(row.running_hours) : 0,
      supplierPurchaseOrderId: row.supplier_po_id ? String(row.supplier_po_id) : undefined,
      createdByUid: String(row.created_by_uid ?? ''),
      createdAt: String(row.created_at ?? new Date().toISOString()),
      updatedAt: String(row.updated_at ?? new Date().toISOString()),
    };
  });
}

export async function fetchSupabaseMovementsEnriched(): Promise<StockMovement[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase
    .from('stock_movements_enriched')
    .select('*')
    .order('created_at', { ascending: false })
    .limit(200);

  if (error || !data) return [];

  return data.map((row) => ({
    id: String(row.id),
    productId: String(row.product_id),
    productName: String(row.product_name ?? ''),
    serialNumber: String(row.serial_number ?? ''),
    movementType: mapDbMovementType(String(row.movement_type ?? 'adjustment')),
    quantityDelta: Number(row.quantity_delta ?? 0),
    quantityAfter: 0,
    fromLocation: String(row.warehouse_name ?? 'Kaliti Main Hub'),
    toLocation: String(row.target_warehouse_name ?? row.warehouse_name ?? 'Kaliti Main Hub'),
    reason: String(row.reason ?? ''),
    referenceCode: String(row.reference_code ?? ''),
    performedByUid: String(row.performed_by_uid ?? ''),
    performedByEmail: String(row.performed_by_email ?? ''),
    createdAt: String(row.created_at ?? new Date().toISOString()),
  }));
}

export async function fetchSupabaseCustomersAndSales(params: {
  role: UserRole;
  usersDir: UserProfile[];
  products: Product[];
}): Promise<{ customers: Customer[]; sales: SaleRecord[] }> {
  const supabase = getSupabaseClient();
  const canCost = roleCanViewCosts(params.role);
  const saleLinesQuery = canCost
    ? supabase
        .from('sale_lines_privileged')
        .select('id, sale_id, product_id, warehouse_id, quantity, unit_price_etb, unit_cost_etb, serial_numbers, warranty_months, line_total_etb')
    : supabase
        .from('sale_lines')
        .select('id, sale_id, product_id, warehouse_id, quantity, unit_price_etb, serial_numbers, warranty_months, line_total_etb');

  const [{ data: custRows }, { data: saleRows }, { data: lineRows }, { data: cnRows }] =
    await Promise.all([
      supabase.from('customers_public').select('*').order('name'),
      supabase.from('sales').select('*').order('created_at', { ascending: false }),
      saleLinesQuery,
      supabase.from('credit_notes').select('id, original_sale_id, credit_note_number'),
    ]);

  const userMap = new Map(params.usersDir.map((u) => [u.uid, u]));
  const prodMap = new Map(params.products.map((p) => [p.id, p]));
  const cnBySaleId = new Map(
    (cnRows ?? []).map((cn) => [String(cn.original_sale_id), String(cn.credit_note_number)]),
  );

  const rawCustomers: Customer[] = (custRows ?? []).map((c) => ({
    id: String(c.id),
    name: String(c.name ?? ''),
    customerType: (c.customer_type as CustomerType) ?? 'Corporate',
    tinNumber: String(c.tin_number ?? ''),
    phone: String(c.phone ?? ''),
    email: String(c.email ?? ''),
    address: String(c.address ?? ''),
    creditLimitEtb: Number(c.credit_limit_etb ?? 0),
    totalPurchasedEtb: 0,
    outstandingBalanceEtb: 0,
    createdByUid: String(c.created_by_uid ?? ''),
    createdByName: userMap.get(String(c.created_by_uid ?? ''))?.displayName ?? '',
    createdAt: String(c.created_at ?? new Date().toISOString()),
    updatedAt: String(c.updated_at ?? new Date().toISOString()),
  }));

  const custMap = new Map(rawCustomers.map((c) => [c.id, c]));

  const linesBySaleId = new Map<string, SaleLineItem[]>();
  for (const l of (lineRows ?? []) as Array<Record<string, unknown>>) {
    const saleId = String(l.sale_id);
    const prod = prodMap.get(String(l.product_id));
    const list = linesBySaleId.get(saleId) ?? [];
    list.push({
      id: String(l.id),
      productId: String(l.product_id),
      productName: prod?.name ?? '',
      modelNumber: prod?.modelNumber ?? '',
      quantity: Number(l.quantity ?? 1),
      unitPriceEtb: Number(l.unit_price_etb ?? 0),
      unitCostEtb: canCost ? Number(l.unit_cost_etb ?? 0) : 0,
      serialNumbers: Array.isArray(l.serial_numbers)
        ? l.serial_numbers.map((x) => String(x))
        : [],
      warrantyMonths: l.warranty_months != null ? Number(l.warranty_months) : undefined,
      lineTotalEtb: Number(l.line_total_etb ?? 0),
    });
    linesBySaleId.set(saleId, list);
  }

  const sales: SaleRecord[] = (saleRows ?? []).map((s) => {
    const cust = custMap.get(String(s.customer_id));
    const seller = userMap.get(String(s.sold_by_uid));
    const registrar = userMap.get(String(s.registered_by_uid));
    const dbStatus = String(s.status ?? 'draft') as SaleRecord['status'];
    const docType = (s.doc_type as SaleDocType) ?? 'Invoice';
    const total = Number(s.total_amount_etb ?? 0);
    const paid = Number(s.paid_amount_etb ?? 0);

    let paymentStatus: SalePaymentStatus;
    if (dbStatus === 'credited') {
      paymentStatus = 'Credited';
    } else if (dbStatus === 'draft') {
      paymentStatus = docType === 'Quotation' ? 'Quotation' : 'Draft';
    } else if (docType === 'Quotation') {
      paymentStatus = 'Quotation';
    } else if (paid >= total && total > 0) {
      paymentStatus = 'Paid';
    } else if (paid > 0) {
      paymentStatus = 'Partial';
    } else {
      paymentStatus = 'Unpaid';
    }

    if (cust && docType === 'Invoice' && dbStatus === 'finalized') {
      cust.totalPurchasedEtb += total;
      cust.outstandingBalanceEtb += Math.max(0, total - paid);
    }

    const draftToken = s.draft_token ? String(s.draft_token) : undefined;
    const displayDocNumber = s.document_number
      ? String(s.document_number)
      : `DRAFT-${(draftToken ?? String(s.id)).slice(0, 8).toUpperCase()}`;

    return {
      id: String(s.id),
      documentNumber: displayDocNumber,
      draftToken,
      docType,
      status: dbStatus,
      customerId: String(s.customer_id),
      customerName: cust?.name ?? '',
      customerTin: cust?.tinNumber ?? '',
      items: linesBySaleId.get(String(s.id)) ?? [],
      subtotalEtb: Number(s.subtotal_etb ?? 0),
      discountPercent: Number(s.discount_percent ?? 0),
      discountApprovedBy: s.discount_approved_by ? String(s.discount_approved_by) : undefined,
      taxRatePercent: Number(s.tax_rate_percent ?? 15),
      taxAmountEtb: Number(s.tax_amount_etb ?? 0),
      totalAmountEtb: total,
      paidAmountEtb: paid,
      paymentStatus,
      paymentAccount: s.payment_account === 'Cash' ? 'Cash' : 'Bank',
      soldByUid: String(s.sold_by_uid),
      soldByName: seller?.displayName ?? '',
      soldByEmail: seller?.email ?? '',
      soldByRole: seller?.role ?? UserRole.SALESPERSON,
      registeredByUid: String(s.registered_by_uid),
      registeredByName: registrar?.displayName ?? '',
      expiresAt: s.expires_at ? String(s.expires_at) : undefined,
      finalizedAt: s.finalized_at ? String(s.finalized_at) : undefined,
      creditNoteNumber: cnBySaleId.get(String(s.id)),
      notes: String(s.notes ?? ''),
      createdAt: String(s.created_at ?? new Date().toISOString()),
      updatedAt: String(s.updated_at ?? new Date().toISOString()),
    };
  });

  return { customers: rawCustomers, sales };
}

export async function registerProductSupabase(payload: RegisterProductPayload): Promise<string> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('register_product_and_opening_stock', {
    p_equipment_type: payload.equipmentType ?? 'Generator',
    p_name: payload.name,
    p_brand: payload.brand,
    p_model_number: payload.modelNumber,
    p_category: payload.category,
    p_specifications: payload.specifications,
    p_power_kva: payload.powerKva,
    p_fuel_type: payload.fuelType,
    p_manufacturer: payload.manufacturer,
    p_purchase_cost_etb: payload.purchaseCostEtb,
    p_selling_price_etb: payload.sellingPriceEtb,
    p_min_stock_level: payload.minStockLevel,
    p_is_serialized: payload.isSerialized,
    p_warehouse_ref: payload.warehouseLocation,
    p_image_url: payload.imageUrl,
    p_opening_qty: payload.quantityOnHand,
    p_serial_numbers: payload.serialNumbers,
    p_default_warranty_months: payload.defaultWarrantyMonths ?? 12,
    p_service_interval_months: payload.serviceIntervalMonths ?? null,
    p_service_interval_hours: payload.serviceIntervalHours ?? null,
  });
  if (error) throw new Error(error.message);
  const productId = String(data);
  if (payload.weightKg !== undefined && payload.weightKg > 0) {
    const { error: wErr } = await supabase.rpc('update_product_weight_server', {
      p_product_id: productId,
      p_weight_kg: payload.weightKg,
    });
    if (wErr) throw new Error(wErr.message);
  }
  return productId;
}

export async function updateProductSupabase(
  role: UserRole,
  product: Product,
  updates: Partial<Product>,
): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const patch: Record<string, unknown> = {
    name: updates.name ?? product.name,
    brand: updates.brand ?? product.brand,
    model_number: updates.modelNumber ?? product.modelNumber,
    equipment_type: updates.equipmentType ?? product.equipmentType ?? 'Generator',
    category: updates.category ?? product.category,
    specifications: updates.specifications ?? product.specifications,
    power_kva: updates.powerKva ?? product.powerKva,
    fuel_type: updates.fuelType ?? product.fuelType,
    manufacturer: updates.manufacturer ?? product.manufacturer,
    selling_price_etb: updates.sellingPriceEtb ?? product.sellingPriceEtb,
    min_stock_level: updates.minStockLevel ?? product.minStockLevel,
    image_url: updates.imageUrl ?? product.imageUrl,
    weight_kg: updates.weightKg ?? product.weightKg ?? 0,
    default_warranty_months:
      updates.defaultWarrantyMonths ?? product.defaultWarrantyMonths ?? 12,
    service_interval_months:
      updates.serviceIntervalMonths !== undefined
        ? updates.serviceIntervalMonths
        : (product.serviceIntervalMonths ?? null),
    service_interval_hours:
      updates.serviceIntervalHours !== undefined
        ? updates.serviceIntervalHours
        : (product.serviceIntervalHours ?? null),
  };
  if (roleCanViewCosts(role) && updates.purchaseCostEtb !== undefined) {
    patch.purchase_cost_etb = updates.purchaseCostEtb;
  }

  const { error } = await supabase.from('products').update(patch).eq('id', product.id);
  if (error) throw new Error(error.message);
}

export async function executeStockMovementSupabase(
  payload: ExecuteStockMovementPayload,
): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const serials =
    payload.movementType === MovementType.RECEIVE ||
    (payload.movementType === MovementType.ADJUSTMENT && payload.quantity > 0)
      ? payload.newSerials
      : payload.selectedSerials;

  const { error } = await supabase.rpc('execute_stock_movement', {
    p_product_id: payload.product.id,
    p_movement_type: payload.movementType,
    p_quantity: payload.quantity,
    p_warehouse_ref: payload.product.warehouseLocation,
    p_to_warehouse_ref: payload.toLocation ?? null,
    p_serial_numbers: serials,
    p_reason: payload.reason,
    p_reference_code: payload.referenceCode,
    p_document_id: null,
  });
  if (error) throw new Error(error.message);
}

export async function expireStaleReservationsSupabase(): Promise<number> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('expire_stale_reservations');
  if (error) throw new Error(error.message);
  return Number(data ?? 0);
}

export async function createCustomerSupabase(input: {
  name: string;
  customerType: CustomerType;
  tinNumber: string;
  phone: string;
  email: string;
  address: string;
  creditLimitEtb?: number;
}): Promise<string> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('create_customer_secure', {
    p_name: input.name,
    p_customer_type: input.customerType,
    p_tin_number: input.tinNumber,
    p_phone: input.phone,
    p_email: input.email,
    p_address: input.address,
    p_credit_limit_etb: input.creditLimitEtb ?? 0,
  });
  if (error) throw new Error(error.message);
  return String(data);
}

export async function saveSaleDraftSupabase(input: {
  docType: SaleDocType;
  customerId: string;
  soldByUid?: string;
  applyTax: boolean;
  discountPercent?: number;
  notes?: string;
  reserveSerials?: boolean;
  draftId?: string;
  idempotencyKey?: string;
  items: Array<{
    productId: string;
    quantity: number;
    unitPriceEtb: number;
    serialNumbers: string[];
    warrantyMonths?: number;
  }>;
}): Promise<{ id: string; draft_token: string }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('save_sale_draft', {
    p_doc_type: input.docType,
    p_customer_id: input.customerId,
    p_items: input.items,
    p_apply_tax: input.applyTax,
    p_discount_percent: input.discountPercent ?? 0,
    p_sold_by_uid: input.soldByUid ?? null,
    p_branch_code: 'HQ',
    p_notes: input.notes ?? '',
    p_reserve_serials: Boolean(input.reserveSerials),
    p_draft_id: input.draftId ?? null,
    p_idempotency_key: input.idempotencyKey ?? null,
  });
  if (error) throw new Error(error.message);
  return data as { id: string; draft_token: string };
}

export async function finalizeInvoiceSupabase(params: {
  draftId: string;
  initialPaidEtb: number;
  paymentAccount: FinancialAccount;
  paymentMethod?: string;
  reference?: string;
}): Promise<{ id: string; document_number: string }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('finalize_invoice', {
    p_draft_id: params.draftId,
    p_initial_paid_etb: params.initialPaidEtb,
    p_payment_account: params.paymentAccount,
    p_payment_method: params.paymentMethod ?? 'Bank Transfer',
    p_reference: params.reference ?? '',
  });
  if (error) throw new Error(error.message);
  return data as { id: string; document_number: string };
}

export async function approveSaleDiscountSupabase(saleId: string): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('approve_sale_discount', { p_sale_id: saleId });
  if (error) throw new Error(error.message);
}

export async function recordSalePaymentSupabase(params: {
  saleId: string;
  amountEtb: number;
  account: FinancialAccount;
  paymentMethod?: string;
  reference?: string;
  paymentDate?: string;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('record_sale_payment_server', {
    p_sale_id: params.saleId,
    p_amount_etb: params.amountEtb,
    p_account: params.account,
    p_payment_method: params.paymentMethod ?? 'Bank Transfer',
    p_reference: params.reference ?? '',
    p_payment_date: params.paymentDate || null,
  });
  if (error) throw new Error(error.message);
}

export async function issueCreditNoteSupabase(params: {
  saleId: string;
  reason: string;
  refundAccount: FinancialAccount;
  restock: boolean;
}): Promise<{ id: string; credit_note_number: string }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('issue_credit_note', {
    p_sale_id: params.saleId,
    p_reason: params.reason,
    p_refund_account: params.refundAccount,
    p_restock: params.restock,
  });
  if (error) throw new Error(error.message);
  return data as { id: string; credit_note_number: string };
}
