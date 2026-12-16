import { getSupabaseClient } from '../lib/supabase';
import {
  Customer,
  DeliveryNoteItemRecord,
  DeliveryNoteRecord,
  DeliveryNoteStatus,
  Language,
  Product,
  SaleRecord,
  SerialTimelinePayload,
  SerialUnit,
  ServiceRecord,
  ServiceSparePartItem,
  ServiceType,
  UserProfile,
  UserRole,
  WarrantyClaimRecord,
  WarrantyClaimResolutionType,
  WarrantyClaimStatus,
  WarrantyExpiryAlertPayload,
  WarrantyRecord,
  WarrantyReplacementMode,
  WarrantyStartMode,
  WarrantyStatus,
} from '../types/erp';
import { roleCanViewCosts } from '../utils/roleMapping';
import { assertOnlineForServerConfirmation, mapPhase2ServerErrorKey } from './supabasePhase2';
import { t } from '../i18n/translations';

/**
 * Normalizes scanned QR/barcode payloads into a clean serial number.
 * QR labels encode ONLY the serial number, but if a scanner captures JSON or URL query params
 * (`?serial=SN-...`), this safely extracts and normalizes the serial code.
 */
export function parseScannedSerialCode(rawText: string): string {
  const trimmed = String(rawText ?? '').trim();
  if (!trimmed) return '';

  if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
    try {
      const parsed = JSON.parse(trimmed) as Record<string, unknown>;
      const candidate =
        parsed.serial ?? parsed.serialNumber ?? parsed.serial_no ?? parsed.sn ?? '';
      if (typeof candidate === 'string' && candidate.trim()) {
        return candidate.trim().toUpperCase();
      }
    } catch {
      // Fall through to plain text handling
    }
  }

  if (trimmed.includes('://') || trimmed.includes('serial=')) {
    try {
      const queryPart = trimmed.includes('?') ? trimmed.split('?')[1] : trimmed;
      const params = new URLSearchParams(queryPart);
      const sn = params.get('serial') ?? params.get('sn') ?? params.get('code');
      if (sn && sn.trim()) {
        return sn.trim().toUpperCase();
      }
    } catch {
      // Fall through
    }
  }

  return trimmed.replace(/[\r\n\t]+/g, ' ').trim().toUpperCase();
}

export function formatPhase4Error(err: unknown, language: Language): string {
  const msg = err instanceof Error ? err.message : String(err ?? '');
  if (msg.includes('SERIAL_ALREADY_ON_ACTIVE_DELIVERY_NOTE')) {
    return t(language, 'errSerialAlreadyOnDeliveryNote');
  }
  if (msg.includes('RECEIVER_NAME_REQUIRED')) {
    return t(language, 'errReceiverNameRequired');
  }
  if (msg.includes('DELIVERY_NOTE_IMMUTABLE')) {
    return t(language, 'errDeliveryNoteImmutable');
  }
  if (msg.includes('WARRANTY_EXPIRED')) {
    return t(language, 'errWarrantyExpired');
  }
  if (msg.includes('WARRANTY_VOID')) {
    return t(language, 'errWarrantyVoid');
  }
  if (msg.includes('WARRANTY_NOT_STARTED')) {
    return t(language, 'errWarrantyPendingDelivery');
  }
  if (msg.includes('DELIVERY_QTY_EXCEEDS_INVOICE')) {
    return t(language, 'errDeliveryQtyExceedsInvoice');
  }
  if (msg.includes('SPARE_PART_MUST_BE_NON_SERIALIZED')) {
    return t(language, 'errSparePartNonSerializedOnly');
  }
  if (msg.includes('SERIAL_NOT_FOUND')) {
    return t(language, 'errSerialNotFound');
  }
  const phase2Key = mapPhase2ServerErrorKey(err);
  if (phase2Key) return t(language, phase2Key);
  return msg || t(language, 'errGeneric');
}

export async function fetchPhase4OperationsData(params: {
  role: UserRole;
  products: Product[];
  serialUnits: SerialUnit[];
  sales: SaleRecord[];
  customers: Customer[];
  usersDir: UserProfile[];
}): Promise<{
  warranties: WarrantyRecord[];
  claims: WarrantyClaimRecord[];
  services: ServiceRecord[];
  deliveryNotes: DeliveryNoteRecord[];
  alerts: WarrantyExpiryAlertPayload;
}> {
  const supabase = getSupabaseClient();
  const canCost = roleCanViewCosts(params.role);
  const claimsView = canCost ? 'warranty_claims_privileged' : 'warranty_claims_public';
  const serviceView = canCost ? 'service_records_privileged' : 'service_records_public';

  const [
    { data: wRows },
    { data: cRows },
    { data: srvRows },
    { data: dnRows },
    { data: dnItemRows },
    { data: whRows },
    { data: alertRes },
  ] = await Promise.all([
    supabase.from('warranties').select('*').order('created_at', { ascending: false }),
    supabase.from(claimsView).select('*').order('reported_at', { ascending: false }),
    supabase.from(serviceView).select('*').order('service_date', { ascending: false }),
    supabase.from('delivery_notes').select('*').order('created_at', { ascending: false }),
    supabase.from('delivery_note_items').select('*').order('created_at', { ascending: true }),
    supabase.from('warehouses').select('id, name'),
    supabase.rpc('get_warranty_expiry_alert_payload', { p_days_ahead: 60 }),
  ]);

  const prodMap = new Map(params.products.map((p) => [p.id, p]));
  const snMap = new Map(params.serialUnits.map((s) => [s.id, s]));
  const saleMap = new Map(params.sales.map((s) => [s.id, s]));
  const custMap = new Map(params.customers.map((c) => [c.id, c]));
  const userMap = new Map(params.usersDir.map((u) => [u.uid, u]));
  const whMap = new Map((whRows ?? []).map((w) => [String(w.id), String(w.name)]));

  const warranties: WarrantyRecord[] = (wRows ?? []).map((w) => {
    const sn = snMap.get(String(w.serial_id));
    const prod = prodMap.get(String(w.product_id));
    const sale = saleMap.get(String(w.sale_id));
    const cust = custMap.get(String(w.customer_id));
    return {
      id: String(w.id),
      serialId: String(w.serial_id),
      serialNumber: sn?.serialNumber ?? '',
      productId: String(w.product_id),
      productName: prod?.name ?? '',
      modelNumber: prod?.modelNumber ?? '',
      saleId: String(w.sale_id),
      invoiceNumber: sale?.documentNumber ?? '',
      customerId: String(w.customer_id),
      customerName: cust?.name ?? '',
      deliveryNoteId: w.delivery_note_id ? String(w.delivery_note_id) : undefined,
      startMode: w.start_mode === 'delivery' ? 'delivery' : 'sale',
      warrantyMonths: Number(w.warranty_months ?? 12),
      startDate: w.start_date ? String(w.start_date) : undefined,
      expiryDate: w.expiry_date ? String(w.expiry_date) : undefined,
      status: (w.status as WarrantyStatus) ?? 'pending_delivery',
      replacedFromWarrantyId: w.replaced_from_warranty_id
        ? String(w.replaced_from_warranty_id)
        : undefined,
      voidReason: String(w.void_reason ?? ''),
      voidedAt: w.voided_at ? String(w.voided_at) : undefined,
      createdAt: String(w.created_at ?? new Date().toISOString()),
      updatedAt: String(w.updated_at ?? new Date().toISOString()),
    };
  });

  const claims: WarrantyClaimRecord[] = (cRows ?? []).map((c) => {
    const sn = snMap.get(String(c.serial_id));
    const repSn = c.replacement_serial_id ? snMap.get(String(c.replacement_serial_id)) : undefined;
    const prod = sn ? prodMap.get(sn.productId) : undefined;
    const cust = custMap.get(String(c.customer_id));
    const reporter = userMap.get(String(c.reported_by_uid));
    return {
      id: String(c.id),
      claimNumber: String(c.claim_number ?? ''),
      warrantyId: String(c.warranty_id),
      serialId: String(c.serial_id),
      serialNumber: sn?.serialNumber ?? '',
      productName: prod?.name ?? sn?.productName ?? '',
      customerId: String(c.customer_id),
      customerName: cust?.name ?? '',
      reportedByUid: String(c.reported_by_uid),
      reportedByName: reporter?.displayName ?? '',
      reportedAt: String(c.reported_at ?? new Date().toISOString()),
      issueDescription: String(c.issue_description ?? ''),
      status: (c.status as WarrantyClaimStatus) ?? 'open',
      decisionNotes: String(c.decision_notes ?? ''),
      decidedByUid: c.decided_by_uid ? String(c.decided_by_uid) : undefined,
      decidedAt: c.decided_at ? String(c.decided_at) : undefined,
      resolutionType: (c.resolution_type as WarrantyClaimResolutionType) ?? '',
      resolutionNotes: String(c.resolution_notes ?? ''),
      replacementSerialId: c.replacement_serial_id ? String(c.replacement_serial_id) : undefined,
      replacementSerialNumber: repSn?.serialNumber,
      claimCostEtb: canCost && c.claim_cost_etb != null ? Number(c.claim_cost_etb) : null,
      resolvedByUid: c.resolved_by_uid ? String(c.resolved_by_uid) : undefined,
      resolvedAt: c.resolved_at ? String(c.resolved_at) : undefined,
      createdAt: String(c.created_at ?? new Date().toISOString()),
      updatedAt: String(c.updated_at ?? new Date().toISOString()),
    };
  });

  const services: ServiceRecord[] = (srvRows ?? []).map((sr) => {
    const sn = snMap.get(String(sr.serial_id));
    const prod = prodMap.get(String(sr.product_id));
    const cust = sr.customer_id ? custMap.get(String(sr.customer_id)) : undefined;
    const partsRaw = Array.isArray(sr.spare_parts_used) ? sr.spare_parts_used : [];
    const sparePartsUsed: ServiceSparePartItem[] = partsRaw.map((p: Record<string, unknown>) => ({
      productId: String(p.productId ?? ''),
      productName: String(p.productName ?? ''),
      modelNumber: String(p.modelNumber ?? ''),
      warehouseId: p.warehouseId ? String(p.warehouseId) : undefined,
      quantity: Number(p.quantity ?? 1),
    }));

    return {
      id: String(sr.id),
      serviceNumber: String(sr.service_number ?? ''),
      serialId: String(sr.serial_id),
      serialNumber: sn?.serialNumber ?? '',
      productId: String(sr.product_id),
      productName: prod?.name ?? sn?.productName ?? '',
      modelNumber: prod?.modelNumber ?? sn?.modelNumber ?? '',
      customerId: sr.customer_id ? String(sr.customer_id) : undefined,
      customerName: cust?.name ?? '',
      serviceType: (sr.service_type as ServiceType) ?? 'inspection',
      serviceDate: String(sr.service_date ?? ''),
      runningHours: sr.running_hours != null ? Number(sr.running_hours) : undefined,
      technicianUid: sr.technician_uid ? String(sr.technician_uid) : undefined,
      technicianName: String(sr.technician_name ?? ''),
      workDescription: String(sr.work_description ?? ''),
      sparePartsUsed,
      partsCostEtb: canCost && sr.parts_cost_etb != null ? Number(sr.parts_cost_etb) : null,
      laborCostEtb: canCost && sr.labor_cost_etb != null ? Number(sr.labor_cost_etb) : null,
      isWarrantyCovered: Boolean(sr.is_warranty_covered),
      warrantyClaimId: sr.warranty_claim_id ? String(sr.warranty_claim_id) : undefined,
      chargeAmountEtb: Number(sr.charge_amount_etb ?? 0),
      linkedSaleId: sr.linked_sale_id ? String(sr.linked_sale_id) : undefined,
      nextServiceDate: sr.next_service_date ? String(sr.next_service_date) : undefined,
      recordedByUid: String(sr.recorded_by_uid ?? ''),
      createdAt: String(sr.created_at ?? new Date().toISOString()),
      updatedAt: String(sr.updated_at ?? new Date().toISOString()),
    };
  });

  const itemsByDn = new Map<string, DeliveryNoteItemRecord[]>();
  for (const it of (dnItemRows ?? []) as Array<Record<string, unknown>>) {
    const dnId = String(it.delivery_note_id);
    const prod = prodMap.get(String(it.product_id));
    const list = itemsByDn.get(dnId) ?? [];
    list.push({
      id: String(it.id),
      deliveryNoteId: dnId,
      saleLineId: String(it.sale_line_id),
      productId: String(it.product_id),
      productName: prod?.name ?? '',
      modelNumber: prod?.modelNumber ?? '',
      serialId: it.serial_id ? String(it.serial_id) : undefined,
      serialNumber: String(it.serial_no ?? ''),
      quantity: Number(it.quantity ?? 1),
      isActive: Boolean(it.is_active),
    });
    itemsByDn.set(dnId, list);
  }

  const deliveryNotes: DeliveryNoteRecord[] = (dnRows ?? []).map((dn) => {
    const sale = saleMap.get(String(dn.sale_id));
    const cust = custMap.get(String(dn.customer_id));
    const prep = userMap.get(String(dn.prepared_by_uid));
    const conf = dn.confirmed_by_uid ? userMap.get(String(dn.confirmed_by_uid)) : undefined;
    return {
      id: String(dn.id),
      dnNumber: String(dn.dn_number ?? ''),
      saleId: String(dn.sale_id),
      invoiceNumber: sale?.documentNumber ?? '',
      customerId: String(dn.customer_id),
      customerName: cust?.name ?? '',
      warehouseId: String(dn.warehouse_id),
      warehouseName: whMap.get(String(dn.warehouse_id)) ?? 'Kaliti Main Hub',
      branchCode: String(dn.branch_code ?? 'HQ'),
      status: (dn.status as DeliveryNoteStatus) ?? 'prepared',
      vehiclePlate: String(dn.vehicle_plate ?? ''),
      driverName: String(dn.driver_name ?? ''),
      deliveryAddress: String(dn.delivery_address ?? ''),
      dispatchedAt: dn.dispatched_at ? String(dn.dispatched_at) : undefined,
      deliveredAt: dn.delivered_at ? String(dn.delivered_at) : undefined,
      receiverName: String(dn.receiver_name ?? ''),
      receiverPhoneLast4: String(dn.receiver_phone_last4 ?? ''),
      deliveryNoteRemarks: String(dn.delivery_note_remarks ?? ''),
      cancelledReason: String(dn.cancelled_reason ?? ''),
      cancelledAt: dn.cancelled_at ? String(dn.cancelled_at) : undefined,
      preparedByUid: String(dn.prepared_by_uid),
      preparedByName: prep?.displayName ?? '',
      confirmedByUid: dn.confirmed_by_uid ? String(dn.confirmed_by_uid) : undefined,
      confirmedByName: conf?.displayName,
      items: itemsByDn.get(String(dn.id)) ?? [],
      createdAt: String(dn.created_at ?? new Date().toISOString()),
      updatedAt: String(dn.updated_at ?? new Date().toISOString()),
    };
  });

  const rawAlerts = (alertRes ?? {}) as Record<string, unknown>;
  const alerts: WarrantyExpiryAlertPayload = {
    generatedAt: String(rawAlerts.generated_at ?? new Date().toISOString()),
    daysAhead: Number(rawAlerts.days_ahead ?? 60),
    expiringWarranties: Array.isArray(rawAlerts.expiring_warranties)
      ? rawAlerts.expiring_warranties.map((a: Record<string, unknown>) => ({
          warrantyId: String(a.warranty_id ?? ''),
          serialId: String(a.serial_id ?? ''),
          serialNo: String(a.serial_no ?? ''),
          productName: String(a.product_name ?? ''),
          modelNumber: String(a.model_number ?? ''),
          customerName: String(a.customer_name ?? ''),
          expiryDate: String(a.expiry_date ?? ''),
          daysRemaining: Number(a.days_remaining ?? 0),
          bucket: a.bucket === '30_days' ? '30_days' : '60_days',
          status: (a.status as WarrantyStatus) ?? 'active',
        }))
      : [],
    serviceDueUnits: Array.isArray(rawAlerts.service_due_units)
      ? rawAlerts.service_due_units.map((s: Record<string, unknown>) => ({
          serialId: String(s.serial_id ?? ''),
          serialNo: String(s.serial_no ?? ''),
          productName: String(s.product_name ?? ''),
          modelNumber: String(s.model_number ?? ''),
          customerName: String(s.customer_name ?? ''),
          nextServiceDate: String(s.next_service_date ?? ''),
          runningHours: Number(s.running_hours ?? 0),
          daysUntilDue: Number(s.days_until_due ?? 0),
        }))
      : [],
  };

  return { warranties, claims, services, deliveryNotes, alerts };
}

export async function fetchWarrantyAndServiceAlertsSupabase(
  daysAhead = 60,
): Promise<WarrantyExpiryAlertPayload> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_warranty_expiry_alert_payload', {
    p_days_ahead: daysAhead,
  });
  if (error || !data) {
    return {
      generatedAt: new Date().toISOString(),
      daysAhead,
      expiringWarranties: [],
      serviceDueUnits: [],
    };
  }
  const raw = data as Record<string, unknown>;
  return {
    generatedAt: String(raw.generated_at ?? new Date().toISOString()),
    daysAhead: Number(raw.days_ahead ?? daysAhead),
    expiringWarranties: Array.isArray(raw.expiring_warranties)
      ? raw.expiring_warranties.map((a: Record<string, unknown>) => ({
          warrantyId: String(a.warranty_id ?? ''),
          serialId: String(a.serial_id ?? ''),
          serialNo: String(a.serial_no ?? ''),
          productName: String(a.product_name ?? ''),
          modelNumber: String(a.model_number ?? ''),
          customerName: String(a.customer_name ?? ''),
          expiryDate: String(a.expiry_date ?? ''),
          daysRemaining: Number(a.days_remaining ?? 0),
          bucket: a.bucket === '30_days' ? '30_days' : '60_days',
          status: (a.status as WarrantyStatus) ?? 'active',
        }))
      : [],
    serviceDueUnits: Array.isArray(raw.service_due_units)
      ? raw.service_due_units.map((s: Record<string, unknown>) => ({
          serialId: String(s.serial_id ?? ''),
          serialNo: String(s.serial_no ?? ''),
          productName: String(s.product_name ?? ''),
          modelNumber: String(s.model_number ?? ''),
          customerName: String(s.customer_name ?? ''),
          nextServiceDate: String(s.next_service_date ?? ''),
          runningHours: Number(s.running_hours ?? 0),
          daysUntilDue: Number(s.days_until_due ?? 0),
        }))
      : [],
  };
}

export async function updateWarrantySettingsSupabase(params: {
  warrantyStartMode?: WarrantyStartMode;
  warrantyReplacementMode?: WarrantyReplacementMode;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('update_phase4_warranty_settings_server', {
    p_warranty_start_mode: params.warrantyStartMode ?? null,
    p_warranty_replacement_mode: params.warrantyReplacementMode ?? null,
  });
  if (error) throw new Error(error.message);
}

export async function updateProductWarrantyConfigSupabase(params: {
  productId: string;
  defaultWarrantyMonths: number;
  serviceIntervalMonths: number | null;
  serviceIntervalHours: number | null;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('update_product_warranty_service_config', {
    p_product_id: params.productId,
    p_default_warranty_months: params.defaultWarrantyMonths,
    p_service_interval_months: params.serviceIntervalMonths,
    p_service_interval_hours: params.serviceIntervalHours,
  });
  if (error) throw new Error(error.message);
}

export async function createDeliveryNoteSupabase(params: {
  saleId: string;
  items: Array<{ saleLineId: string; quantity?: number; serialNumbers?: string[] }>;
  warehouseRef?: string;
  vehiclePlate?: string;
  driverName?: string;
  deliveryAddress?: string;
  remarks?: string;
}): Promise<{ id: string; dn_number: string; status: string; units: number }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('create_delivery_note_server', {
    p_sale_id: params.saleId,
    p_items: params.items,
    p_warehouse_ref: params.warehouseRef ?? null,
    p_vehicle_plate: params.vehiclePlate ?? '',
    p_driver_name: params.driverName ?? '',
    p_delivery_address: params.deliveryAddress ?? '',
    p_remarks: params.remarks ?? '',
  });
  if (error) throw new Error(error.message);
  return data as { id: string; dn_number: string; status: string; units: number };
}

export async function dispatchDeliveryNoteSupabase(params: {
  dnId: string;
  vehiclePlate?: string;
  driverName?: string;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('dispatch_delivery_note_server', {
    p_dn_id: params.dnId,
    p_vehicle_plate: params.vehiclePlate ?? null,
    p_driver_name: params.driverName ?? null,
  });
  if (error) throw new Error(error.message);
}

export async function confirmDeliveryNoteSupabase(params: {
  dnId: string;
  receiverName: string;
  receiverPhone?: string;
  remarks?: string;
}): Promise<{ id: string; dn_number: string; warranties_linked: number }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('confirm_delivery_note_server', {
    p_dn_id: params.dnId,
    p_receiver_name: params.receiverName,
    p_receiver_phone: params.receiverPhone ?? '',
    p_remarks: params.remarks ?? '',
  });
  if (error) throw new Error(error.message);
  return data as { id: string; dn_number: string; warranties_linked: number };
}

export async function cancelDeliveryNoteSupabase(params: {
  dnId: string;
  reason: string;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('cancel_delivery_note_server', {
    p_dn_id: params.dnId,
    p_reason: params.reason,
  });
  if (error) throw new Error(error.message);
}

export async function createWarrantyClaimSupabase(params: {
  serialId: string;
  issueDescription: string;
  claimCostEtb?: number;
  idempotencyKey?: string;
}): Promise<{ id: string; claim_number: string; status: string; idempotent_replay?: boolean }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('create_warranty_claim_server', {
    p_serial_id: params.serialId,
    p_issue_description: params.issueDescription,
    p_claim_cost_etb: params.claimCostEtb ?? 0,
    p_idempotency_key: params.idempotencyKey ?? null,
  });
  if (error) throw new Error(error.message);
  return data as { id: string; claim_number: string; status: string; idempotent_replay?: boolean };
}

export async function decideWarrantyClaimSupabase(params: {
  claimId: string;
  decision: 'under_review' | 'approved' | 'rejected';
  decisionNotes?: string;
  claimCostEtb?: number | null;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('decide_warranty_claim_server', {
    p_claim_id: params.claimId,
    p_decision: params.decision,
    p_decision_notes: params.decisionNotes ?? '',
    p_claim_cost_etb: params.claimCostEtb ?? null,
  });
  if (error) throw new Error(error.message);
}

export async function resolveWarrantyClaimSupabase(params: {
  claimId: string;
  resolutionType: 'repaired' | 'replaced' | 'other';
  resolutionNotes?: string;
  replacementSerialId?: string | null;
  claimCostEtb?: number | null;
}): Promise<void> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('resolve_warranty_claim_server', {
    p_claim_id: params.claimId,
    p_resolution_type: params.resolutionType,
    p_resolution_notes: params.resolutionNotes ?? '',
    p_replacement_serial_id: params.replacementSerialId ?? null,
    p_claim_cost_etb: params.claimCostEtb ?? null,
  });
  if (error) throw new Error(error.message);
}

export async function recordServiceSupabase(params: {
  serialId: string;
  serviceType: ServiceType;
  serviceDate?: string;
  runningHours?: number | null;
  technicianUid?: string | null;
  technicianName?: string;
  workDescription: string;
  spareParts?: Array<{ productId: string; warehouseId?: string; quantity: number }>;
  laborCostEtb?: number;
  isWarrantyCovered?: boolean;
  warrantyClaimId?: string | null;
  chargeAmountEtb?: number;
  createInvoiceDraft?: boolean;
  idempotencyKey?: string;
}): Promise<{ id: string; service_number: string; linked_sale_id?: string | null }> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('record_service_server', {
    p_serial_id: params.serialId,
    p_service_type: params.serviceType,
    p_service_date: params.serviceDate ?? new Date().toISOString().slice(0, 10),
    p_running_hours: params.runningHours ?? null,
    p_technician_uid: params.technicianUid ?? null,
    p_technician_name: params.technicianName ?? '',
    p_work_description: params.workDescription,
    p_spare_parts: params.spareParts ?? [],
    p_labor_cost_etb: params.laborCostEtb ?? 0,
    p_is_warranty_covered: Boolean(params.isWarrantyCovered),
    p_warranty_claim_id: params.warrantyClaimId ?? null,
    p_charge_amount_etb: params.chargeAmountEtb ?? 0,
    p_create_invoice_draft: Boolean(params.createInvoiceDraft),
    p_idempotency_key: params.idempotencyKey ?? null,
  });
  if (error) throw new Error(error.message);
  return data as { id: string; service_number: string; linked_sale_id?: string | null };
}

export async function lookupSerialTimelineSupabase(
  serialNo: string,
): Promise<SerialTimelinePayload> {
  assertOnlineForServerConfirmation();
  const supabase = getSupabaseClient();
  const clean = parseScannedSerialCode(serialNo);
  const { data, error } = await supabase.rpc('lookup_serial_by_code_server', {
    p_serial_no: clean,
  });
  if (error || !data) throw new Error(error?.message ?? 'SERIAL_NOT_FOUND');

  const raw = data as Record<string, unknown>;
  const sn = (raw.serial ?? {}) as Record<string, unknown>;
  const prod = (raw.product ?? {}) as Record<string, unknown>;
  const war = (raw.warranty ?? null) as Record<string, unknown> | null;

  return {
    serial: {
      id: String(sn.id ?? ''),
      serialNo: String(sn.serial_no ?? ''),
      productId: String(sn.product_id ?? ''),
      warehouseId: String(sn.warehouse_id ?? ''),
      warehouseName: String(sn.warehouse_name ?? ''),
      status: String(sn.status ?? ''),
      soldSaleId: sn.sold_sale_id ? String(sn.sold_sale_id) : undefined,
      saleNumber: sn.sale_number ? String(sn.sale_number) : undefined,
      customerName: sn.customer_name ? String(sn.customer_name) : undefined,
      lastServiceDate: sn.last_service_date ? String(sn.last_service_date) : undefined,
      nextServiceDate: sn.next_service_date ? String(sn.next_service_date) : undefined,
      runningHours: Number(sn.running_hours ?? 0),
      purchaseCostEtb: sn.purchase_cost_etb != null ? Number(sn.purchase_cost_etb) : null,
    },
    product: {
      id: String(prod.id ?? ''),
      name: String(prod.name ?? ''),
      brand: String(prod.brand ?? ''),
      modelNumber: String(prod.model_number ?? ''),
      equipmentType: String(prod.equipment_type ?? ''),
      powerKva: Number(prod.power_kva ?? 0),
      sellingPriceEtb: Number(prod.selling_price_etb ?? 0),
      defaultWarrantyMonths: Number(prod.default_warranty_months ?? 12),
      serviceIntervalMonths:
        prod.service_interval_months != null ? Number(prod.service_interval_months) : null,
      serviceIntervalHours:
        prod.service_interval_hours != null ? Number(prod.service_interval_hours) : null,
    },
    warranty: war
      ? {
          id: String(war.id ?? ''),
          status: (war.status as WarrantyStatus) ?? 'pending_delivery',
          startMode: war.start_mode === 'delivery' ? 'delivery' : 'sale',
          warrantyMonths: Number(war.warranty_months ?? 12),
          startDate: war.start_date ? String(war.start_date) : undefined,
          expiryDate: war.expiry_date ? String(war.expiry_date) : undefined,
          voidReason: war.void_reason ? String(war.void_reason) : undefined,
        }
      : null,
    claims: Array.isArray(raw.claims)
      ? raw.claims.map((c: Record<string, unknown>) => ({
          id: String(c.id ?? ''),
          claimNumber: String(c.claim_number ?? ''),
          status: (c.status as WarrantyClaimStatus) ?? 'open',
          issueDescription: String(c.issue_description ?? ''),
          decisionNotes: String(c.decision_notes ?? ''),
          resolutionType: (c.resolution_type as WarrantyClaimResolutionType) ?? '',
          resolutionNotes: String(c.resolution_notes ?? ''),
          replacementSerialId: c.replacement_serial_id
            ? String(c.replacement_serial_id)
            : undefined,
          reportedAt: String(c.reported_at ?? ''),
          resolvedAt: c.resolved_at ? String(c.resolved_at) : undefined,
          claimCostEtb: c.claim_cost_etb != null ? Number(c.claim_cost_etb) : null,
        }))
      : [],
    services: Array.isArray(raw.services)
      ? raw.services.map((sr: Record<string, unknown>) => ({
          id: String(sr.id ?? ''),
          serviceNumber: String(sr.service_number ?? ''),
          serviceType: (sr.service_type as ServiceType) ?? 'inspection',
          serviceDate: String(sr.service_date ?? ''),
          runningHours: sr.running_hours != null ? Number(sr.running_hours) : undefined,
          technicianName: String(sr.technician_name ?? ''),
          workDescription: String(sr.work_description ?? ''),
          sparePartsUsed: Array.isArray(sr.spare_parts_used)
            ? (sr.spare_parts_used as ServiceSparePartItem[])
            : [],
          isWarrantyCovered: Boolean(sr.is_warranty_covered),
          chargeAmountEtb: Number(sr.charge_amount_etb ?? 0),
          nextServiceDate: sr.next_service_date ? String(sr.next_service_date) : undefined,
          partsCostEtb: sr.parts_cost_etb != null ? Number(sr.parts_cost_etb) : null,
          laborCostEtb: sr.labor_cost_etb != null ? Number(sr.labor_cost_etb) : null,
        }))
      : [],
    deliveries: Array.isArray(raw.deliveries)
      ? raw.deliveries.map((dn: Record<string, unknown>) => ({
          id: String(dn.id ?? ''),
          dnNumber: String(dn.dn_number ?? ''),
          status: (dn.status as DeliveryNoteStatus) ?? 'prepared',
          driverName: String(dn.driver_name ?? ''),
          vehiclePlate: String(dn.vehicle_plate ?? ''),
          deliveryAddress: String(dn.delivery_address ?? ''),
          dispatchedAt: dn.dispatched_at ? String(dn.dispatched_at) : undefined,
          deliveredAt: dn.delivered_at ? String(dn.delivered_at) : undefined,
          receiverName: String(dn.receiver_name ?? ''),
          receiverPhoneLast4: String(dn.receiver_phone_last4 ?? ''),
          createdAt: String(dn.created_at ?? ''),
        }))
      : [],
    movements: Array.isArray(raw.movements)
      ? raw.movements.map((mv: Record<string, unknown>) => ({
          id: String(mv.id ?? ''),
          movementType: String(mv.movement_type ?? ''),
          quantityDelta: Number(mv.quantity_delta ?? 0),
          reason: String(mv.reason ?? ''),
          referenceCode: String(mv.reference_code ?? ''),
          createdAt: String(mv.created_at ?? ''),
        }))
      : [],
  };
}
