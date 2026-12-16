import { getSupabaseClient, isSupabaseConfigured } from '../lib/supabase';
import {
  AccessRequestRecord,
  AccessRequestStatus,
  AuditLog,
  CompanyProfile,
  EquipmentType,
  FinancialSettings,
  FuelType,
  Language,
  Product,
  SerialStatus,
  SerialUnit,
  StockStatus,
  UserProfile,
  UserRole,
} from '../types/erp';
import { mapDbRoleToUiRole, mapUiRoleToDbRole, roleCanViewCosts } from '../utils/roleMapping';
import { parseSignInIdentifier } from '../utils/supabaseAuthSecurity';

export interface SupabaseMfaState {
  currentLevel: 'aal1' | 'aal2' | null;
  nextLevel: 'aal1' | 'aal2' | null;
  verifiedTotpFactors: Array<{ id: string; friendlyName?: string }>;
}

export interface AuditChainVerificationResult {
  isValid: boolean;
  totalRows: number;
  brokenSeq: number | null;
  detail: string;
}

function mapDbSerialStatusToUi(status: string): SerialStatus {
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

export interface WorkspaceBootStatus {
  isConfigured: boolean;
  disableLegacyOfflineModes: boolean;
}

export async function fetchSupabaseWorkspaceBootStatus(): Promise<WorkspaceBootStatus> {
  if (!isSupabaseConfigured()) {
    return { isConfigured: false, disableLegacyOfflineModes: false };
  }
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_workspace_boot_status');
  if (!error && data && typeof data === 'object') {
    const rec = data as Record<string, unknown>;
    return {
      isConfigured: Boolean(rec.is_configured),
      disableLegacyOfflineModes: Boolean(rec.disable_legacy_offline_modes),
    };
  }
  const { data: cfg, error: cfgErr } = await supabase.rpc('is_workspace_configured');
  if (cfgErr) return { isConfigured: false, disableLegacyOfflineModes: false };
  return { isConfigured: Boolean(cfg), disableLegacyOfflineModes: false };
}

export async function checkSupabaseWorkspaceConfigured(): Promise<boolean> {
  const boot = await fetchSupabaseWorkspaceBootStatus();
  return boot.isConfigured;
}

export async function signInWithSupabaseIdentifier(
  rawIdentifier: string,
  password: string,
): Promise<UserProfile> {
  const supabase = getSupabaseClient();
  const parsed = parseSignInIdentifier(rawIdentifier);
  if (!parsed.valid) {
    throw new Error(parsed.type === 'email' ? 'INVALID_EMAIL' : 'INVALID_CREDENTIALS');
  }

  // Server-side rate limit check before attempting auth
  const { data: limitCheck } = await supabase.rpc('check_and_record_login_attempt', {
    p_identifier: parsed.normalized,
    p_action: 'check',
    p_succeeded: false,
  });
  const limitRow = Array.isArray(limitCheck) ? limitCheck[0] : limitCheck;
  if (limitRow?.is_locked) {
    throw new Error('RATE_LIMIT_LOCKED');
  }

  const credentials =
    parsed.type === 'email'
      ? { email: parsed.normalized, password }
      : { phone: parsed.normalized, password };

  const { data, error } = await supabase.auth.signInWithPassword(credentials);

  await supabase
    .rpc('check_and_record_login_attempt', {
      p_identifier: parsed.normalized,
      p_action: 'record',
      p_succeeded: !error && Boolean(data?.user),
    })
    .then(() => undefined, () => undefined);

  if (error || !data?.user) {
    throw error ?? new Error('Invalid login credentials');
  }

  const profile = await fetchSupabaseProfile(data.user.id);
  if (!profile) {
    await supabase.auth.signOut();
    throw new Error('ACCOUNT_NOT_PROVISIONED');
  }
  if (!profile.isActive) {
    return profile;
  }

  await logSupabaseSecurityEvent(
    'AUTH_LOGIN_SUCCESS',
    'session',
    profile.uid,
    `User ${profile.email || profile.uid} signed in (${parsed.type})`,
  );

  return profile;
}

export async function signOutSupabase(): Promise<void> {
  if (!isSupabaseConfigured()) return;
  const supabase = getSupabaseClient();
  await logSupabaseSecurityEvent('AUTH_LOGOUT', 'session', '', 'User signed out').catch(() => {});
  await supabase.auth.signOut();
}

export async function fetchSupabaseProfile(uid: string): Promise<UserProfile | null> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase
    .from('profiles')
    .select(
      'id, email, phone_last4, display_name, role, department, status, must_change_password, preferred_language, created_by_uid, created_at, updated_at',
    )
    .eq('id', uid)
    .maybeSingle();

  if (error || !data) return null;
  return {
    uid: String(data.id),
    email: String(data.email ?? (data.phone_last4 ? `***${data.phone_last4}` : '')),
    displayName: String(data.display_name ?? ''),
    role: mapDbRoleToUiRole(data.role),
    department: String(data.department ?? 'Operations'),
    isActive: data.status === 'active',
    mustChangePassword: Boolean(data.must_change_password),
    createdByUid: data.created_by_uid ? String(data.created_by_uid) : undefined,
    preferredLanguage: data.preferred_language === 'am' ? 'am' : 'en',
    createdAt: String(data.created_at ?? new Date().toISOString()),
    updatedAt: String(data.updated_at ?? new Date().toISOString()),
  };
}

export async function fetchSupabaseUsersDirectory(actor: UserProfile): Promise<UserProfile[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase
    .from('profiles')
    .select(
      'id, email, phone_last4, display_name, role, department, status, must_change_password, preferred_language, created_by_uid, created_at, updated_at',
    )
    .order('created_at', { ascending: true });

  if (error || !data) {
    return [actor];
  }

  return data.map((row) => ({
    uid: String(row.id),
    email: String(row.email ?? (row.phone_last4 ? `***${row.phone_last4}` : '')),
    displayName: String(row.display_name ?? ''),
    role: mapDbRoleToUiRole(row.role),
    department: String(row.department ?? 'Operations'),
    isActive: row.status === 'active',
    mustChangePassword: Boolean(row.must_change_password),
    createdByUid: row.created_by_uid ? String(row.created_by_uid) : undefined,
    preferredLanguage: row.preferred_language === 'am' ? 'am' : 'en',
    createdAt: String(row.created_at ?? new Date().toISOString()),
    updatedAt: String(row.updated_at ?? new Date().toISOString()),
  }));
}

export async function fetchSupabaseCompanyAndSettings(): Promise<{
  company: CompanyProfile | null;
  settings: FinancialSettings;
}> {
  const supabase = getSupabaseClient();
  const [{ data: companyRow }, { data: settingsRow }] = await Promise.all([
    supabase
      .from('companies')
      .select(
        'company_name, business_subtitle, logo_url, company_email, registration_number, phone_last4, address, is_configured, updated_by_uid, updated_at',
      )
      .limit(1)
      .maybeSingle(),
    supabase
      .from('settings')
      .select(
        'vat_rate_percent, vat_input_enabled, quote_expiry_hours, max_unapproved_discount_percent, period_lock_before, last_backup_at, backup_public_key_pem, warranty_start_mode, warranty_replacement_mode, landed_cost_allocation_method, disable_legacy_offline_modes, updated_by_uid, updated_at',
      )
      .limit(1)
      .maybeSingle(),
  ]);

  const company: CompanyProfile | null = companyRow
    ? {
        companyName: String(companyRow.company_name ?? 'BEU ERP'),
        businessSubtitle: String(companyRow.business_subtitle ?? ''),
        logoUrl: String(companyRow.logo_url ?? ''),
        companyEmail: String(companyRow.company_email ?? ''),
        registrationNumber: String(companyRow.registration_number ?? ''),
        phone: companyRow.phone_last4 ? `***${companyRow.phone_last4}` : '',
        address: String(companyRow.address ?? ''),
        isConfigured: Boolean(companyRow.is_configured),
        updatedByUid: companyRow.updated_by_uid ? String(companyRow.updated_by_uid) : undefined,
        updatedAt: String(companyRow.updated_at ?? new Date().toISOString()),
      }
    : null;

  const settings: FinancialSettings = {
    vatRatePercent: settingsRow ? Number(settingsRow.vat_rate_percent ?? 15) : 15,
    vatInputEnabled: Boolean(settingsRow?.vat_input_enabled),
    defaultCurrency: 'ETB',
    quoteExpiryHours: settingsRow?.quote_expiry_hours != null ? Number(settingsRow.quote_expiry_hours) : undefined,
    maxUnapprovedDiscountPercent:
      settingsRow?.max_unapproved_discount_percent != null
        ? Number(settingsRow.max_unapproved_discount_percent)
        : undefined,
    periodLockBefore: settingsRow?.period_lock_before ? String(settingsRow.period_lock_before) : undefined,
    lastBackupAt: settingsRow?.last_backup_at ? String(settingsRow.last_backup_at) : undefined,
    backupPublicKeyPem: settingsRow?.backup_public_key_pem ? String(settingsRow.backup_public_key_pem) : undefined,
    warrantyStartMode: settingsRow?.warranty_start_mode === 'delivery' ? 'delivery' : 'sale',
    warrantyReplacementMode: settingsRow?.warranty_replacement_mode === 'restart' ? 'restart' : 'carry_over',
    landedCostAllocationMethod: settingsRow?.landed_cost_allocation_method === 'weight' ? 'weight' : 'value',
    disableLegacyOfflineModes: Boolean(settingsRow?.disable_legacy_offline_modes),
    updatedByUid: settingsRow?.updated_by_uid ? String(settingsRow.updated_by_uid) : undefined,
    updatedAt: String(settingsRow?.updated_at ?? new Date().toISOString()),
  };

  return { company, settings };
}

/**
 * Role-isolated product & serial loading:
 * Salesperson and Warehouse Employee ONLY read `products_public` and `serial_numbers_public`
 * (zero cost columns exist on those views, and base cost columns are revoked at DB level).
 */
export async function fetchSupabaseProductsForRole(role: UserRole): Promise<Product[]> {
  const supabase = getSupabaseClient();
  const canCost = roleCanViewCosts(role);
  const viewName = canCost ? 'products_privileged' : 'products_public';

  const { data, error } = await supabase.from(viewName).select('*').order('name');
  if (error || !data) return [];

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
    quantityOnHand: 0,
    quantityReserved: 0,
    minStockLevel: Number(row.min_stock_level ?? 0),
    warehouseLocation: 'Kaliti Main Hub',
    imageUrl: String(row.image_url ?? ''),
    isSerialized: Boolean(row.is_serialized),
    stockStatus: StockStatus.IN_STOCK,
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

export async function fetchSupabaseSerialUnitsForRole(role: UserRole): Promise<SerialUnit[]> {
  const supabase = getSupabaseClient();
  const canCost = roleCanViewCosts(role);
  const viewName = canCost ? 'serial_numbers_privileged' : 'serial_numbers_public';

  const { data, error } = await supabase.from(viewName).select('*').order('created_at', { ascending: false });
  if (error || !data) return [];

  return data.map((row) => ({
    id: String(row.id),
    serialNumber: String(row.serial_no ?? ''),
    productId: String(row.product_id ?? ''),
    productName: '',
    modelNumber: '',
    powerKva: 0,
    warehouseLocation: 'Kaliti Main Hub',
    status: mapDbSerialStatusToUi(String(row.status ?? 'in_stock')),
    purchaseCostEtb: canCost ? Number(row.purchase_cost_etb ?? 0) : 0,
    notes: String(row.notes ?? ''),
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
  }));
}

export async function fetchSupabaseAuditLogs(): Promise<AuditLog[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase
    .from('audit_log')
    .select('id, actor_uid, actor_email, actor_role, action, entity_type, entity_id, summary, created_at')
    .order('seq', { ascending: false })
    .limit(100);

  if (error || !data) return [];
  return data.map((row) => ({
    id: String(row.id),
    actorUid: String(row.actor_uid ?? ''),
    actorEmail: String(row.actor_email ?? 'system'),
    actorRole: mapDbRoleToUiRole(row.actor_role),
    action: String(row.action ?? ''),
    entityType: String(row.entity_type ?? ''),
    entityId: String(row.entity_id ?? ''),
    summary: String(row.summary ?? ''),
    createdAt: String(row.created_at ?? new Date().toISOString()),
  }));
}

export async function verifySupabaseAuditChain(): Promise<AuditChainVerificationResult> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('verify_audit_chain');
  if (error) throw error;
  const row = Array.isArray(data) ? data[0] : data;
  return {
    isValid: Boolean(row?.is_valid),
    totalRows: Number(row?.total_rows ?? 0),
    brokenSeq: row?.broken_seq != null ? Number(row.broken_seq) : null,
    detail: String(row?.detail ?? ''),
  };
}

export async function logSupabaseSecurityEvent(
  action:
    | 'AUTH_LOGIN_SUCCESS'
    | 'AUTH_LOGOUT'
    | 'AUTH_MFA_ENROLLED'
    | 'AUTH_MFA_VERIFIED'
    | 'AUTH_PASSWORD_CHANGED'
    | 'PIN_LOCK_ACTIVATED'
    | 'PIN_LOCKOUT_WIPE'
    | 'BACKUP_EXPORTED'
    | 'BACKUP_RESTORED',
  entityType: string,
  entityId: string,
  summary: string,
): Promise<void> {
  if (!isSupabaseConfigured()) return;
  const supabase = getSupabaseClient();
  await supabase.rpc('log_security_audit_event', {
    p_action: action,
    p_entity_type: entityType,
    p_entity_id: entityId,
    p_summary: summary,
    p_metadata: {},
  });
}

export async function completeSupabasePasswordChange(
  uid: string,
  newPassword: string,
): Promise<void> {
  const supabase = getSupabaseClient();
  const { error: authErr } = await supabase.auth.updateUser({ password: newPassword });
  if (authErr) throw authErr;

  const { error: profErr } = await supabase
    .from('profiles')
    .update({ must_change_password: false })
    .eq('id', uid);
  if (profErr) throw profErr;

  await logSupabaseSecurityEvent(
    'AUTH_PASSWORD_CHANGED',
    'profile',
    uid,
    'Staff user completed password update',
  ).catch(() => {});
}

export async function updateSupabaseUserLanguage(uid: string, lang: Language): Promise<void> {
  const supabase = getSupabaseClient();
  await supabase.from('profiles').update({ preferred_language: lang }).eq('id', uid);
}

export async function getSupabaseMfaState(): Promise<SupabaseMfaState> {
  const supabase = getSupabaseClient();
  const [{ data: aal }, { data: factors }] = await Promise.all([
    supabase.auth.mfa.getAuthenticatorAssuranceLevel(),
    supabase.auth.mfa.listFactors(),
  ]);

  const verifiedTotpFactors = (factors?.totp ?? [])
    .filter((f) => f.status === 'verified')
    .map((f) => ({ id: f.id, friendlyName: f.friendly_name }));

  return {
    currentLevel: (aal?.currentLevel as 'aal1' | 'aal2' | null) ?? null,
    nextLevel: (aal?.nextLevel as 'aal1' | 'aal2' | null) ?? null,
    verifiedTotpFactors,
  };
}

export async function enrollSupabaseTotpMfa(friendlyName = 'BEU ERP Authenticator'): Promise<{
  factorId: string;
  qrCode: string;
  secret: string;
}> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.auth.mfa.enroll({
    factorType: 'totp',
    friendlyName,
  });
  if (error || !data) {
    throw error ?? new Error('Unable to enroll TOTP MFA factor');
  }
  return {
    factorId: data.id,
    qrCode: data.totp.qr_code,
    secret: data.totp.secret,
  };
}

export async function verifySupabaseTotpCode(
  factorId: string,
  code: string,
  isFirstEnrollment = false,
): Promise<void> {
  const supabase = getSupabaseClient();
  const cleanCode = code.replace(/\s+/g, '').trim();
  const { error } = await supabase.auth.mfa.challengeAndVerify({
    factorId,
    code: cleanCode,
  });
  if (error) throw error;

  await logSupabaseSecurityEvent(
    isFirstEnrollment ? 'AUTH_MFA_ENROLLED' : 'AUTH_MFA_VERIFIED',
    'mfa_totp',
    factorId,
    isFirstEnrollment ? 'Enrolled and verified TOTP MFA factor' : 'Verified TOTP MFA session',
  ).catch(() => {});
}

export async function bootstrapCompanyViaEdgeFunction(payload: {
  companyName: string;
  companyEmail: string;
  phone: string;
  address: string;
  adminDisplayName: string;
  adminEmail: string;
  adminPassword: string;
  preferredLanguage: Language;
}): Promise<UserProfile> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.functions.invoke('bootstrap-company', {
    body: payload,
  });
  if (error) throw error;
  if (data?.error) throw new Error(String(data.error));

  return signInWithSupabaseIdentifier(payload.adminEmail, payload.adminPassword);
}

export async function createStaffViaEdgeFunction(payload: {
  displayName: string;
  email?: string;
  phone?: string;
  role: UserRole;
  department: string;
  setupMode: 'initial_password' | 'email_setup';
  initialPassword?: string;
  preferredLanguage?: Language;
  accessRequestId?: string;
  decisionNote?: string;
}): Promise<{ userId: string; temporaryPassword: string | null }> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.functions.invoke('staff-admin', {
    body: {
      action: 'create_staff',
      displayName: payload.displayName,
      email: payload.email,
      phone: payload.phone,
      role: mapUiRoleToDbRole(payload.role),
      department: payload.department,
      setupMode: payload.setupMode,
      initialPassword: payload.initialPassword,
      preferredLanguage: payload.preferredLanguage ?? 'am',
      accessRequestId: payload.accessRequestId,
      decisionNote: payload.decisionNote,
    },
  });
  if (error) throw error;
  if (data?.error) throw new Error(String(data.error));
  return {
    userId: String(data.userId),
    temporaryPassword: data.temporaryPassword ? String(data.temporaryPassword) : null,
  };
}

export async function updateStaffRoleStatusViaEdgeFunction(params: {
  targetUid: string;
  role: UserRole;
  department: string;
  isActive: boolean;
}): Promise<void> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.functions.invoke('staff-admin', {
    body: {
      action: 'update_role_status',
      targetUid: params.targetUid,
      role: mapUiRoleToDbRole(params.role),
      department: params.department,
      isActive: params.isActive,
    },
  });
  if (error) throw error;
  if (data?.error) throw new Error(String(data.error));
}

export async function resetStaffPasswordViaEdgeFunction(targetUid: string): Promise<string> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.functions.invoke('staff-admin', {
    body: {
      action: 'reset_password',
      targetUid,
    },
  });
  if (error) throw error;
  if (data?.error) throw new Error(String(data.error));
  return String(data.temporaryPassword ?? '');
}

export async function submitAccessRequestPublic(payload: {
  fullName: string;
  phone: string;
  email?: string;
  requestedDepartment: string;
  message?: string;
  website?: string;
  turnstileToken: string;
}): Promise<{ ok: true; message: string }> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.functions.invoke('request-access', {
    body: {
      fullName: payload.fullName,
      phone: payload.phone,
      email: payload.email ?? '',
      requestedDepartment: payload.requestedDepartment,
      message: payload.message ?? '',
      website: payload.website ?? '',
      turnstileToken: payload.turnstileToken,
    },
  });
  if (error) {
    const context = (error as { context?: { status?: number } })?.context;
    if (context?.status === 429) {
      throw new Error('RATE_LIMIT_LOCKED');
    }
    throw error;
  }
  if (data?.error) {
    throw new Error(String(data.error));
  }
  return {
    ok: true,
    message: String(data?.message ?? 'We received your request. The administrator will contact you.'),
  };
}

export async function fetchAccessRequestsServer(): Promise<AccessRequestRecord[]> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('list_access_requests_server');
  if (error) throw error;
  if (!Array.isArray(data)) return [];

  return data.map((row: Record<string, unknown>) => ({
    id: String(row.id ?? ''),
    fullName: String(row.full_name ?? ''),
    phone: String(row.phone ?? ''),
    phoneLast4: String(row.phone_last4 ?? ''),
    email: String(row.email ?? ''),
    requestedDepartment: String(row.requested_department ?? ''),
    message: String(row.message ?? ''),
    status: (row.status as AccessRequestStatus) ?? 'pending',
    createdAt: String(row.created_at ?? new Date().toISOString()),
    decidedBy: row.decided_by ? String(row.decided_by) : undefined,
    decidedByName: row.decided_by_name ? String(row.decided_by_name) : undefined,
    decidedAt: row.decided_at ? String(row.decided_at) : undefined,
    decisionNote: String(row.decision_note ?? ''),
    provisionedUserId: row.provisioned_user_id ? String(row.provisioned_user_id) : undefined,
  }));
}

export async function rejectAccessRequestServer(
  requestId: string,
  decisionNote?: string,
): Promise<void> {
  const supabase = getSupabaseClient();
  const { error } = await supabase.rpc('reject_access_request_server', {
    p_request_id: requestId,
    p_decision_note: decisionNote ?? '',
  });
  if (error) throw error;
}

