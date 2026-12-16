import {
  collection,
  doc,
  getDoc,
  getDocs,
  limit,
  onSnapshot,
  orderBy,
  query,
  runTransaction,
  serverTimestamp,
  setDoc,
  Timestamp,
  updateDoc,
  waitForPendingWrites,
  where,
  writeBatch,
} from 'firebase/firestore';
import { User } from 'firebase/auth';
import {
  auth,
  changeCurrentUserPassword,
  createInitialAdminUser,
  db,
  handleFirestoreError,
  logOut,
  OperationType,
  provisionAuthAccountAsAdmin,
  sendPasswordReset,
  signInWithEmail,
  testFirestoreConnection,
} from '../lib/firebase';
import {
  AuditLog,
  CompanyProfile,
  Customer,
  CustomerType,
  EquipmentType,
  ExpenseCategory,
  ExpenseRecord,
  FinancialAccount,
  FinancialSettings,
  FuelType,
  ImportCurrency,
  ImportOrder,
  ImportOrderStatus,
  Language,
  LedgerEntry,
  MovementType,
  PaymentMethod,
  Product,
  SaleDocType,
  SaleRecord,
  SerialStatus,
  SerialUnit,
  StockMovement,
  StockStatus,
  Supplier,
  UserProfile,
  UserRole,
} from '../types/erp';
import {
  calculateStockOperation,
  computeStockStatus,
  getAvailableQuantity,
  inferEquipmentType,
  normalizeSerialNumber,
  validateSerialList,
} from '../utils/inventoryLogic';
import {
  allocateImportLandedCosts,
  calculateSaleTotals,
  computeSalePaymentStatus,
  createDefaultFinancialSettings,
  roundEtb,
} from '../utils/phase234Logic';
import { getPermissionsForRole } from '../utils/serverPolicy';
import {
  canCreateEmployeeAccount,
  canModifyTargetUser,
  generateStrongTempPassword,
  isValidOptionalCompanyEmail,
  sanitizeCompanyLogoUrl,
  validateCompanyLogoUrl,
  validateEmailFormat,
  validatePasswordStrength,
} from '../utils/authSecurity';
import { buildStarterDataset } from '../data/starterCatalog';
import type { LocalWorkspaceData } from '../utils/localStateEngine';
import {
  chunkArray,
  getSyncableLocalEmployees,
  remapLocalActorUid,
  stripUndefinedFields,
} from '../utils/syncEngine';

function tsToIso(value: unknown): string {
  if (value instanceof Timestamp) {
    return value.toDate().toISOString();
  }
  if (typeof value === 'string') return value;
  return new Date().toISOString();
}

function makeDocId(prefix: string): string {
  const rand = Math.random().toString(36).slice(2, 8);
  return `${prefix}-${Date.now()}-${rand}`;
}

async function authorizeOnBackend(payload: Record<string, unknown>): Promise<void> {
  const current = auth.currentUser;
  if (!current) {
    throw new Error('NO_AUTHENTICATED_USER');
  }
  const idToken = await current.getIdToken();
  const res = await fetch('/api/rbac/authorize', {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Authorization: `Bearer ${idToken}`,
    },
    body: JSON.stringify(payload),
  });
  if (!res.ok) {
    const body = (await res.json().catch(() => ({}))) as { code?: string; error?: string };
    throw new Error(body.code || body.error || 'UNAUTHORIZED_ACTION');
  }
}

export async function ensureUserProfile(
  firebaseUser: User,
  preferredLang: Language,
): Promise<UserProfile> {
  const ref = doc(db, 'users', firebaseUser.uid);
  try {
    const snap = await getDoc(ref);
    if (snap.exists()) {
      const data = snap.data();
      return {
        uid: data.uid,
        email: data.email,
        displayName: data.displayName,
        role: data.role as UserRole,
        department: data.department ?? '',
        isActive: Boolean(data.isActive),
        mustChangePassword: Boolean(data.mustChangePassword),
        createdByUid: data.createdByUid,
        preferredLanguage: (data.preferredLanguage as Language) ?? preferredLang,
        createdAt: tsToIso(data.createdAt),
        updatedAt: tsToIso(data.updatedAt),
      };
    }

    // Public self-signup is disabled: unprovisioned accounts receive zero ERP data access
    throw new Error('ACCOUNT_NOT_PROVISIONED');
  } catch (error) {
    if (
      error instanceof Error &&
      (error.message === 'ACCOUNT_NOT_PROVISIONED' ||
        error.message === 'ACCOUNT_DEACTIVATED' ||
        error.message === 'BOOTSTRAP_EMAIL_VERIFICATION_REQUIRED')
    ) {
      throw error;
    }
    handleFirestoreError(error, OperationType.GET, `users/${firebaseUser.uid}`);
  }
}

export async function updateUserLanguage(uid: string, preferredLanguage: Language): Promise<void> {
  try {
    await updateDoc(doc(db, 'users', uid), {
      preferredLanguage,
      updatedAt: serverTimestamp(),
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.UPDATE, `users/${uid}`);
  }
}

export async function requestCloudEmployeeAccess(params: {
  displayName: string;
  email: string;
  password: string;
  preferredLanguage: Language;
}): Promise<UserProfile> {
  const cleanName = params.displayName.trim().slice(0, 120);
  const cleanEmail = params.email.trim().toLowerCase().slice(0, 200);
  if (cleanName.length < 2) {
    throw new Error('INVALID_SIGNUP_NAME');
  }
  if (!validateEmailFormat(cleanEmail)) {
    throw new Error('auth/invalid-email');
  }
  if (!validatePasswordStrength(params.password).valid) {
    throw new Error('WEAK_PASSWORD');
  }

  const fbUser = await createInitialAdminUser(cleanEmail, params.password, cleanName);
  try {
    await setDoc(doc(db, 'users', fbUser.uid), {
      uid: fbUser.uid,
      email: cleanEmail,
      displayName: cleanName,
      role: UserRole.WAREHOUSE_EMPLOYEE,
      department: 'Pending Approval',
      isActive: false,
      mustChangePassword: false,
      preferredLanguage: params.preferredLanguage,
      createdAt: serverTimestamp(),
      updatedAt: serverTimestamp(),
    });
    const nowIso = new Date().toISOString();
    return {
      uid: fbUser.uid,
      email: cleanEmail,
      displayName: cleanName,
      role: UserRole.WAREHOUSE_EMPLOYEE,
      department: 'Pending Approval',
      isActive: false,
      mustChangePassword: false,
      preferredLanguage: params.preferredLanguage,
      createdAt: nowIso,
      updatedAt: nowIso,
    };
  } catch (err) {
    await fbUser.delete().catch(() => logOut().catch(() => {}));
    const msg = err instanceof Error ? err.message : String(err ?? '');
    if (msg.includes('permission-denied') || msg.includes('Missing or insufficient permissions')) {
      throw new Error('ACCOUNT_NOT_PROVISIONED');
    }
    throw err;
  }
}

export interface CreateEmployeePayload {
  displayName: string;
  email: string;
  role: UserRole;
  department: string;
  setupMode: 'initial_password' | 'email_setup';
  initialPassword?: string;
}

export async function createEmployeeAccountAtomic(
  actor: UserProfile,
  payload: CreateEmployeePayload,
): Promise<string> {
  if (!canCreateEmployeeAccount(actor.role, actor.isActive)) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanName = payload.displayName.trim().slice(0, 120);
  const cleanEmail = payload.email.trim().toLowerCase().slice(0, 200);
  const cleanDept = payload.department.trim().slice(0, 80) || 'Operations';

  if (cleanName.length < 2 || !validateEmailFormat(cleanEmail)) {
    throw new Error('INVALID_EMPLOYEE_DETAILS');
  }

  const passwordToProvision =
    payload.setupMode === 'initial_password'
      ? (payload.initialPassword ?? '')
      : generateStrongTempPassword(16);

  if (payload.setupMode === 'initial_password') {
    const strength = validatePasswordStrength(passwordToProvision);
    if (!strength.valid) {
      throw new Error('WEAK_PASSWORD');
    }
  }

  await authorizeOnBackend({
    action: 'create_employee',
    actorRole: actor.role,
    actorIsActive: actor.isActive,
    targetEmail: cleanEmail,
    targetRole: payload.role,
  });

  const newUid = await provisionAuthAccountAsAdmin({
    email: cleanEmail,
    displayName: cleanName,
    initialPassword: passwordToProvision,
    sendSetupEmail: payload.setupMode === 'email_setup',
  });

  try {
    const batch = writeBatch(db);
    batch.set(doc(db, 'users', newUid), {
      uid: newUid,
      email: cleanEmail,
      displayName: cleanName,
      role: payload.role,
      department: cleanDept,
      isActive: true,
      mustChangePassword: payload.setupMode === 'initial_password',
      createdByUid: actor.uid,
      preferredLanguage: 'en',
      createdAt: serverTimestamp(),
      updatedAt: serverTimestamp(),
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'CREATE_EMPLOYEE',
      entityType: 'user',
      entityId: newUid,
      summary: `Created account for ${cleanName} (${cleanEmail}) as ${payload.role} via ${
        payload.setupMode === 'email_setup' ? 'password setup email' : 'initial temporary password'
      }`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
    return newUid;
  } catch (error) {
    handleFirestoreError(error, OperationType.CREATE, `users/${newUid}`);
  }
}

export async function updateEmployeeRoleAndStatus(
  actor: UserProfile,
  targetUser: UserProfile,
  role: UserRole,
  department: string,
  isActive: boolean,
): Promise<void> {
  const check = canModifyTargetUser({
    actorUid: actor.uid,
    actorRole: actor.role,
    actorIsActive: actor.isActive,
    targetUid: targetUser.uid,
    targetEmail: targetUser.email,
    targetRole: targetUser.role,
    targetCreatedByUid: targetUser.createdByUid,
  });
  if (!check.allowed) {
    throw new Error(check.code);
  }

  await authorizeOnBackend({
    action: 'update_employee',
    actorRole: actor.role,
    actorIsActive: actor.isActive,
    targetUid: targetUser.uid,
    targetEmail: targetUser.email,
    targetRole: role,
    targetCreatedByUid: targetUser.createdByUid,
  });

  const auditAction =
    isActive !== targetUser.isActive
      ? isActive
        ? 'ACTIVATE_USER'
        : 'DEACTIVATE_USER'
      : 'UPDATE_USER_ROLE';

  try {
    const batch = writeBatch(db);
    batch.update(doc(db, 'users', targetUser.uid), {
      role,
      department: department.trim().slice(0, 80),
      isActive,
      updatedAt: serverTimestamp(),
    });
    const logId = makeDocId('log');
    batch.set(doc(db, 'audit_logs', logId), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: auditAction,
      entityType: 'user',
      entityId: targetUser.uid,
      summary: `${targetUser.email}: role ${role}, status ${isActive ? 'Active' : 'Deactivated'}`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
  } catch (error) {
    handleFirestoreError(error, OperationType.UPDATE, `users/${targetUser.uid}`);
  }
}

export async function resetEmployeeAccess(
  actor: UserProfile,
  targetUser: UserProfile,
): Promise<void> {
  if (!canCreateEmployeeAccount(actor.role, actor.isActive)) {
    throw new Error('UNAUTHORIZED_ROLE');
  }

  await authorizeOnBackend({
    action: 'reset_employee_access',
    actorRole: actor.role,
    actorIsActive: actor.isActive,
    targetUid: targetUser.uid,
  });

  await sendPasswordReset(targetUser.email);

  try {
    const batch = writeBatch(db);
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'RESET_EMPLOYEE_ACCESS',
      entityType: 'user',
      entityId: targetUser.uid,
      summary: `Sent password reset email to ${targetUser.email}`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
  } catch (error) {
    handleFirestoreError(error, OperationType.CREATE, 'audit_logs');
  }
}

export async function completePasswordChange(
  actor: UserProfile,
  newPassword: string,
): Promise<void> {
  const strength = validatePasswordStrength(newPassword);
  if (!strength.valid) {
    throw new Error('WEAK_PASSWORD');
  }
  await changeCurrentUserPassword(newPassword);
  try {
    const batch = writeBatch(db);
    batch.update(doc(db, 'users', actor.uid), {
      mustChangePassword: false,
      updatedAt: serverTimestamp(),
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'PASSWORD_UPDATED',
      entityType: 'user',
      entityId: actor.uid,
      summary: `User ${actor.email} updated account password`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
  } catch (error) {
    handleFirestoreError(error, OperationType.UPDATE, `users/${actor.uid}`);
  }
}

export async function fetchOrgSetupStatus(): Promise<boolean> {
  try {
    const snap = await getDoc(doc(db, 'meta', 'org_status'));
    if (!snap.exists()) return false;
    return Boolean(snap.data()?.isConfigured);
  } catch {
    return false;
  }
}

export async function fetchCompanyProfile(): Promise<CompanyProfile | null> {
  try {
    const snap = await getDoc(doc(db, 'company', 'profile'));
    if (!snap.exists()) return null;
    const data = snap.data();
    return {
      companyName: String(data.companyName ?? 'BEU ERP'),
      businessSubtitle: typeof data.businessSubtitle === 'string' ? data.businessSubtitle : '',
      logoUrl: typeof data.logoUrl === 'string' ? sanitizeCompanyLogoUrl(data.logoUrl) : '',
      companyEmail: typeof data.companyEmail === 'string' ? data.companyEmail : '',
      registrationNumber: data.registrationNumber ? String(data.registrationNumber) : '',
      phone: data.phone ? String(data.phone) : '',
      address: data.address ? String(data.address) : '',
      isConfigured: Boolean(data.isConfigured),
      updatedByUid: data.updatedByUid ? String(data.updatedByUid) : undefined,
      updatedAt: tsToIso(data.updatedAt),
    };
  } catch (error) {
    handleFirestoreError(error, OperationType.GET, 'company/profile');
  }
}

export interface SaveCompanyProfilePayload {
  companyName: string;
  businessSubtitle?: string;
  logoUrl?: string;
  companyEmail?: string;
  registrationNumber?: string;
  phone?: string;
  address?: string;
  isInitialSetup?: boolean;
}

export interface CompleteFirstTimeSetupPayload {
  companyName: string;
  companyEmail?: string;
  phone?: string;
  address?: string;
  adminDisplayName: string;
  adminEmail: string;
  adminPassword: string;
  preferredLanguage: Language;
  useLocalOnly?: boolean;
}

export async function completeFirstTimeSetupAtomic(
  payload: CompleteFirstTimeSetupPayload,
): Promise<{ profile: UserProfile; company: CompanyProfile }> {
  const cleanCompanyName = payload.companyName.trim().slice(0, 120);
  if (cleanCompanyName.length < 2) {
    throw new Error('COMPANY_NAME_REQUIRED');
  }
  const cleanCompanyEmail = (payload.companyEmail ?? '').trim().toLowerCase().slice(0, 200);
  if (!isValidOptionalCompanyEmail(cleanCompanyEmail)) {
    throw new Error('INVALID_COMPANY_EMAIL');
  }
  const cleanPhone = (payload.phone ?? '').trim().slice(0, 40);
  const cleanAddress = (payload.address ?? '').trim().slice(0, 160);

  const cleanAdminName = payload.adminDisplayName.trim().slice(0, 120);
  const cleanAdminEmail = payload.adminEmail.trim().toLowerCase().slice(0, 200);
  if (cleanAdminName.length < 2) {
    throw new Error('INVALID_ADMIN_NAME');
  }
  if (!validateEmailFormat(cleanAdminEmail)) {
    throw new Error('auth/invalid-email');
  }
  if (!validatePasswordStrength(payload.adminPassword).valid) {
    throw new Error('WEAK_PASSWORD');
  }

  const alreadyConfigured = await fetchOrgSetupStatus();
  if (alreadyConfigured) {
    throw new Error('SETUP_ALREADY_COMPLETED');
  }

  const fbUser = await createInitialAdminUser(cleanAdminEmail, payload.adminPassword, cleanAdminName);

  try {
    const batch = writeBatch(db);
    batch.set(doc(db, 'users', fbUser.uid), {
      uid: fbUser.uid,
      email: cleanAdminEmail,
      displayName: cleanAdminName,
      role: UserRole.SUPER_ADMIN,
      department: 'Executive Management',
      isActive: true,
      mustChangePassword: false,
      preferredLanguage: payload.preferredLanguage,
      createdAt: serverTimestamp(),
      updatedAt: serverTimestamp(),
    });
    batch.set(doc(db, 'company', 'profile'), {
      companyName: cleanCompanyName,
      businessSubtitle: '',
      logoUrl: '',
      companyEmail: cleanCompanyEmail,
      registrationNumber: '',
      phone: cleanPhone,
      address: cleanAddress,
      isConfigured: true,
      updatedByUid: fbUser.uid,
      updatedAt: serverTimestamp(),
    });
    batch.set(doc(db, 'meta', 'org_status'), {
      isConfigured: true,
      configuredAt: serverTimestamp(),
      updatedByUid: fbUser.uid,
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: fbUser.uid,
      actorEmail: cleanAdminEmail,
      actorRole: UserRole.SUPER_ADMIN,
      action: 'INITIAL_COMPANY_SETUP',
      entityType: 'company',
      entityId: 'profile',
      summary: `Completed initial company setup for ${cleanCompanyName} and created Super Administrator ${cleanAdminEmail}`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();

    const nowIso = new Date().toISOString();
    return {
      profile: {
        uid: fbUser.uid,
        email: cleanAdminEmail,
        displayName: cleanAdminName,
        role: UserRole.SUPER_ADMIN,
        department: 'Executive Management',
        isActive: true,
        mustChangePassword: false,
        preferredLanguage: payload.preferredLanguage,
        createdAt: nowIso,
        updatedAt: nowIso,
      },
      company: {
        companyName: cleanCompanyName,
        businessSubtitle: '',
        logoUrl: '',
        companyEmail: cleanCompanyEmail,
        registrationNumber: '',
        phone: cleanPhone,
        address: cleanAddress,
        isConfigured: true,
        updatedByUid: fbUser.uid,
        updatedAt: nowIso,
      },
    };
  } catch (error) {
    if (auth.currentUser?.uid === fbUser.uid) {
      await logOut().catch(() => {});
    }
    handleFirestoreError(error, OperationType.WRITE, 'company/profile');
  }
}

export async function saveCompanyProfile(
  actor: UserProfile,
  payload: SaveCompanyProfilePayload,
): Promise<CompanyProfile> {
  const cleanName = payload.companyName.trim().slice(0, 120);
  if (cleanName.length < 2) {
    throw new Error('COMPANY_NAME_REQUIRED');
  }
  const rawLogo = (payload.logoUrl ?? '').trim();
  if (!validateCompanyLogoUrl(rawLogo)) {
    throw new Error('INVALID_LOGO_URL');
  }
  const cleanLogoUrl = sanitizeCompanyLogoUrl(rawLogo);
  const rawCompanyEmail = (payload.companyEmail ?? '').trim().toLowerCase();
  if (!isValidOptionalCompanyEmail(rawCompanyEmail)) {
    throw new Error('INVALID_COMPANY_EMAIL');
  }
  const cleanCompanyEmail = rawCompanyEmail.slice(0, 200);
  const cleanSubtitle = (payload.businessSubtitle ?? '').trim().slice(0, 160);
  const cleanReg = (payload.registrationNumber ?? '').trim().slice(0, 60);
  const cleanPhone = (payload.phone ?? '').trim().slice(0, 40);
  const cleanAddress = (payload.address ?? '').trim().slice(0, 160);

  try {
    const batch = writeBatch(db);
    batch.set(doc(db, 'company', 'profile'), {
      companyName: cleanName,
      businessSubtitle: cleanSubtitle,
      logoUrl: cleanLogoUrl,
      companyEmail: cleanCompanyEmail,
      registrationNumber: cleanReg,
      phone: cleanPhone,
      address: cleanAddress,
      isConfigured: true,
      updatedByUid: actor.uid,
      updatedAt: serverTimestamp(),
    });
    batch.set(doc(db, 'meta', 'org_status'), {
      isConfigured: true,
      configuredAt: serverTimestamp(),
      updatedByUid: actor.uid,
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: payload.isInitialSetup ? 'INITIAL_COMPANY_SETUP' : 'UPDATE_COMPANY_PROFILE',
      entityType: 'company',
      entityId: 'profile',
      summary: `${
        payload.isInitialSetup ? 'Completed initial company setup' : 'Updated company profile'
      }: ${cleanName}`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
    return {
      companyName: cleanName,
      businessSubtitle: cleanSubtitle,
      logoUrl: cleanLogoUrl,
      companyEmail: cleanCompanyEmail,
      registrationNumber: cleanReg,
      phone: cleanPhone,
      address: cleanAddress,
      isConfigured: true,
      updatedByUid: actor.uid,
      updatedAt: new Date().toISOString(),
    };
  } catch (error) {
    handleFirestoreError(error, OperationType.WRITE, 'company/profile');
  }
}

export async function fetchProducts(): Promise<Product[]> {
  try {
    const q = query(collection(db, 'products'), orderBy('name', 'asc'), limit(200));
    const snap = await getDocs(q);
    return snap.docs.map((d) => {
      const data = d.data();
      const category = String(data.category ?? '');
      const equipmentType = inferEquipmentType({
        equipmentType: data.equipmentType as EquipmentType | undefined,
        category,
      });
      return {
        id: d.id,
        name: data.name,
        brand: data.brand,
        modelNumber: data.modelNumber,
        equipmentType,
        category,
        specifications: data.specifications ?? '',
        powerKva: Number(data.powerKva),
        fuelType: data.fuelType as FuelType,
        manufacturer: data.manufacturer,
        purchaseCostEtb: Number(data.purchaseCostEtb),
        sellingPriceEtb: Number(data.sellingPriceEtb),
        quantityOnHand: Number(data.quantityOnHand),
        quantityReserved: Number(data.quantityReserved),
        minStockLevel: Number(data.minStockLevel),
        warehouseLocation: data.warehouseLocation,
        imageUrl: data.imageUrl ?? '',
        isSerialized: Boolean(data.isSerialized),
        stockStatus: data.stockStatus as StockStatus,
        createdByUid: data.createdByUid,
        createdAt: tsToIso(data.createdAt),
        updatedAt: tsToIso(data.updatedAt),
      };
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.LIST, 'products');
  }
}

export async function fetchSerialUnits(): Promise<SerialUnit[]> {
  try {
    const q = query(collection(db, 'serial_units'), orderBy('updatedAt', 'desc'), limit(400));
    const snap = await getDocs(q);
    return snap.docs.map((d) => {
      const data = d.data();
      return {
        id: d.id,
        serialNumber: data.serialNumber,
        productId: data.productId,
        productName: data.productName,
        modelNumber: data.modelNumber,
        powerKva: Number(data.powerKva),
        warehouseLocation: data.warehouseLocation,
        status: data.status as SerialStatus,
        purchaseCostEtb: Number(data.purchaseCostEtb),
        notes: data.notes ?? '',
        soldToCustomerName: data.soldToCustomerName ? String(data.soldToCustomerName) : undefined,
        soldByUid: data.soldByUid ? String(data.soldByUid) : undefined,
        soldByName: data.soldByName ? String(data.soldByName) : undefined,
        soldByEmail: data.soldByEmail ? String(data.soldByEmail) : undefined,
        saleInvoiceId: data.saleInvoiceId ? String(data.saleInvoiceId) : undefined,
        soldAt: data.soldAt ? String(data.soldAt) : undefined,
        supplierPurchaseOrderId: data.supplierPurchaseOrderId ? String(data.supplierPurchaseOrderId) : undefined,
        createdByUid: data.createdByUid,
        createdAt: tsToIso(data.createdAt),
        updatedAt: tsToIso(data.updatedAt),
      };
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.LIST, 'serial_units');
  }
}

export async function fetchStockMovements(): Promise<StockMovement[]> {
  try {
    const q = query(collection(db, 'stock_movements'), orderBy('createdAt', 'desc'), limit(250));
    const snap = await getDocs(q);
    return snap.docs.map((d) => {
      const data = d.data();
      return {
        id: d.id,
        productId: data.productId,
        productName: data.productName,
        serialNumber: data.serialNumber ?? '',
        movementType: data.movementType as MovementType,
        quantityDelta: Number(data.quantityDelta),
        quantityAfter: Number(data.quantityAfter),
        fromLocation: data.fromLocation ?? '',
        toLocation: data.toLocation ?? '',
        reason: data.reason,
        referenceCode: data.referenceCode ?? '',
        performedByUid: data.performedByUid,
        performedByEmail: data.performedByEmail,
        createdAt: tsToIso(data.createdAt),
      };
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.LIST, 'stock_movements');
  }
}

export async function fetchUsersDirectory(currentUser: UserProfile): Promise<UserProfile[]> {
  try {
    const canListAll =
      currentUser.role === UserRole.SUPER_ADMIN || currentUser.role === UserRole.GENERAL_MANAGER;
    const q = canListAll
      ? query(collection(db, 'users'), limit(100))
      : query(collection(db, 'users'), where('uid', '==', currentUser.uid), limit(1));
    const snap = await getDocs(q);
    return snap.docs.map((d) => {
      const data = d.data();
      return {
        uid: data.uid,
        email: data.email,
        displayName: data.displayName,
        role: data.role as UserRole,
        department: data.department ?? '',
        isActive: Boolean(data.isActive),
        mustChangePassword: Boolean(data.mustChangePassword),
        createdByUid: data.createdByUid,
        preferredLanguage: (data.preferredLanguage as Language) ?? 'en',
        createdAt: tsToIso(data.createdAt),
        updatedAt: tsToIso(data.updatedAt),
      };
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.LIST, 'users');
  }
}

export async function fetchAuditLogs(): Promise<AuditLog[]> {
  try {
    const q = query(collection(db, 'audit_logs'), orderBy('createdAt', 'desc'), limit(150));
    const snap = await getDocs(q);
    return snap.docs.map((d) => {
      const data = d.data();
      return {
        id: d.id,
        actorUid: data.actorUid,
        actorEmail: data.actorEmail,
        actorRole: data.actorRole as UserRole,
        action: data.action,
        entityType: data.entityType,
        entityId: data.entityId,
        summary: data.summary,
        createdAt: tsToIso(data.createdAt),
      };
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.LIST, 'audit_logs');
  }
}

export interface RegisterProductPayload {
  name: string;
  brand: string;
  modelNumber: string;
  equipmentType?: EquipmentType;
  category: string;
  specifications: string;
  powerKva: number;
  fuelType: FuelType;
  manufacturer: string;
  purchaseCostEtb: number;
  sellingPriceEtb: number;
  quantityOnHand: number;
  minStockLevel: number;
  warehouseLocation: string;
  imageUrl: string;
  isSerialized: boolean;
  serialNumbers: string[];
  weightKg?: number;
  defaultWarrantyMonths?: number;
  serviceIntervalMonths?: number | null;
  serviceIntervalHours?: number | null;
}

export async function registerProductAtomic(
  actor: UserProfile,
  payload: RegisterProductPayload,
  existingSerialNumbers: Set<string>,
): Promise<string> {
  if (payload.isSerialized && payload.quantityOnHand > 0) {
    const check = validateSerialList(payload.serialNumbers, payload.quantityOnHand, existingSerialNumbers);
    if (!check.valid) {
      throw new Error(check.errorCode ?? 'SERIAL_VALIDATION_FAILED');
    }
  }

  const productId = makeDocId('prod');
  const stockStatus = computeStockStatus(payload.quantityOnHand, 0, payload.minStockLevel);
  const equipmentType = inferEquipmentType({
    equipmentType: payload.equipmentType,
    category: payload.category,
  });

  try {
    const batch = writeBatch(db);
    const prodRef = doc(db, 'products', productId);

    batch.set(prodRef, {
      name: payload.name.trim().slice(0, 160),
      brand: payload.brand.trim().slice(0, 80),
      modelNumber: payload.modelNumber.trim().slice(0, 80),
      equipmentType,
      category: payload.category.trim().slice(0, 80),
      specifications: payload.specifications.trim().slice(0, 1000),
      powerKva: Number(payload.powerKva),
      fuelType: payload.fuelType,
      manufacturer: payload.manufacturer.trim().slice(0, 120),
      purchaseCostEtb: Number(payload.purchaseCostEtb),
      sellingPriceEtb: Number(payload.sellingPriceEtb),
      quantityOnHand: Math.trunc(payload.quantityOnHand),
      quantityReserved: 0,
      minStockLevel: Math.trunc(payload.minStockLevel),
      warehouseLocation: payload.warehouseLocation.trim().slice(0, 120),
      imageUrl: payload.imageUrl.trim().slice(0, 500),
      isSerialized: payload.isSerialized,
      stockStatus,
      createdByUid: actor.uid,
      createdAt: serverTimestamp(),
      updatedAt: serverTimestamp(),
    });

    if (payload.isSerialized && payload.quantityOnHand > 0) {
      for (const rawSerial of payload.serialNumbers) {
        const sn = normalizeSerialNumber(rawSerial);
        batch.set(doc(db, 'serial_units', sn), {
          serialNumber: sn,
          productId,
          productName: payload.name.trim().slice(0, 160),
          modelNumber: payload.modelNumber.trim().slice(0, 80),
          powerKva: Number(payload.powerKva),
          warehouseLocation: payload.warehouseLocation.trim().slice(0, 120),
          status: SerialStatus.IN_STOCK,
          purchaseCostEtb: Number(payload.purchaseCostEtb),
          notes: 'Initial registration',
          createdByUid: actor.uid,
          createdAt: serverTimestamp(),
          updatedAt: serverTimestamp(),
        });
      }
    }

    if (payload.quantityOnHand > 0) {
      batch.set(doc(db, 'stock_movements', makeDocId('mov')), {
        productId,
        productName: payload.name.trim().slice(0, 160),
        serialNumber: payload.isSerialized
          ? payload.serialNumbers.map(normalizeSerialNumber).slice(0, 2).join(', ')
          : '',
        movementType: MovementType.RECEIVE,
        quantityDelta: Math.trunc(payload.quantityOnHand),
        quantityAfter: Math.trunc(payload.quantityOnHand),
        fromLocation: 'Initial Registration',
        toLocation: payload.warehouseLocation.trim().slice(0, 120),
        reason: 'Opening inventory registration',
        referenceCode: `INIT-${payload.modelNumber.trim().slice(0, 20)}`,
        performedByUid: actor.uid,
        performedByEmail: actor.email,
        createdAt: serverTimestamp(),
      });
    }

    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'CREATE_PRODUCT',
      entityType: 'product',
      entityId: productId,
      summary: `Registered ${payload.name.trim()} (${payload.modelNumber.trim()}) with qty ${payload.quantityOnHand}`,
      createdAt: serverTimestamp(),
    });

    await batch.commit();
    return productId;
  } catch (error) {
    handleFirestoreError(error, OperationType.WRITE, `products/${productId}`);
  }
}

export async function updateProductDetails(
  actor: UserProfile,
  product: Product,
  updates: Pick<
    Product,
    | 'name'
    | 'brand'
    | 'modelNumber'
    | 'equipmentType'
    | 'category'
    | 'specifications'
    | 'powerKva'
    | 'fuelType'
    | 'manufacturer'
    | 'purchaseCostEtb'
    | 'sellingPriceEtb'
    | 'minStockLevel'
    | 'imageUrl'
  >,
): Promise<void> {
  const nextStatus = computeStockStatus(
    product.quantityOnHand,
    product.quantityReserved,
    updates.minStockLevel,
  );
  const equipmentType = inferEquipmentType({
    equipmentType: updates.equipmentType ?? product.equipmentType,
    category: updates.category,
  });
  try {
    const batch = writeBatch(db);
    batch.update(doc(db, 'products', product.id), {
      name: updates.name.trim().slice(0, 160),
      brand: updates.brand.trim().slice(0, 80),
      modelNumber: updates.modelNumber.trim().slice(0, 80),
      equipmentType,
      category: updates.category.trim().slice(0, 80),
      specifications: updates.specifications.trim().slice(0, 1000),
      powerKva: Number(updates.powerKva),
      fuelType: updates.fuelType,
      manufacturer: updates.manufacturer.trim().slice(0, 120),
      purchaseCostEtb: Number(updates.purchaseCostEtb),
      sellingPriceEtb: Number(updates.sellingPriceEtb),
      minStockLevel: Math.trunc(updates.minStockLevel),
      imageUrl: updates.imageUrl.trim().slice(0, 500),
      stockStatus: nextStatus,
      updatedAt: serverTimestamp(),
    });

    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'UPDATE_PRODUCT',
      entityType: 'product',
      entityId: product.id,
      summary: `Updated details for ${updates.name.trim()} (${updates.modelNumber.trim()})`,
      createdAt: serverTimestamp(),
    });

    await batch.commit();
  } catch (error) {
    handleFirestoreError(error, OperationType.UPDATE, `products/${product.id}`);
  }
}

export interface ExecuteStockMovementPayload {
  product: Product;
  movementType: MovementType;
  quantity: number;
  toLocation?: string;
  reason: string;
  referenceCode?: string;
  selectedSerials: string[];
  newSerials: string[];
}

export async function executeStockMovementAtomic(
  actor: UserProfile,
  payload: ExecuteStockMovementPayload,
  existingSerialNumbers: Set<string>,
): Promise<void> {
  const { product, movementType, quantity, toLocation, reason, referenceCode, selectedSerials, newSerials } =
    payload;

  const isAddingSerials =
    product.isSerialized &&
    (movementType === MovementType.RECEIVE || (movementType === MovementType.ADJUSTMENT && quantity > 0));

  if (isAddingSerials && (movementType === MovementType.RECEIVE || newSerials.length > 0)) {
    const check = validateSerialList(newSerials, Math.abs(quantity), existingSerialNumbers);
    if (!check.valid) {
      throw new Error(check.errorCode ?? 'SERIAL_VALIDATION_FAILED');
    }
  }

  const applyStockChanges = (
    writer: {
      update: (ref: ReturnType<typeof doc>, data: Record<string, unknown>) => unknown;
      set: (ref: ReturnType<typeof doc>, data: Record<string, unknown>) => unknown;
    },
    prodRef: ReturnType<typeof doc>,
    liveProduct: Product,
  ) => {
    const calc = calculateStockOperation(liveProduct, {
      movementType,
      quantity,
      toLocation,
      reason,
    });

    if (!calc.ok) {
      throw new Error(calc.errorCode ?? 'STOCK_OPERATION_REJECTED');
    }

    writer.update(prodRef, {
      quantityOnHand: calc.nextQuantityOnHand,
      quantityReserved: calc.nextQuantityReserved,
      warehouseLocation: calc.nextWarehouseLocation,
      stockStatus: calc.nextStockStatus,
      updatedAt: serverTimestamp(),
    });

    if (product.isSerialized) {
      if (isAddingSerials && newSerials.length > 0) {
        for (const rawSn of newSerials) {
          const sn = normalizeSerialNumber(rawSn);
          writer.set(doc(db, 'serial_units', sn), {
            serialNumber: sn,
            productId: product.id,
            productName: product.name,
            modelNumber: product.modelNumber,
            powerKva: product.powerKva,
            warehouseLocation: calc.nextWarehouseLocation,
            status: SerialStatus.IN_STOCK,
            purchaseCostEtb: product.purchaseCostEtb,
            notes: reason.trim().slice(0, 400),
            createdByUid: actor.uid,
            createdAt: serverTimestamp(),
            updatedAt: serverTimestamp(),
          });
        }
      } else {
        for (const sn of selectedSerials) {
          const snRef = doc(db, 'serial_units', sn);
          if (movementType === MovementType.TRANSFER && toLocation) {
            writer.update(snRef, {
              warehouseLocation: toLocation.trim().slice(0, 120),
              notes: reason.trim().slice(0, 400),
              updatedAt: serverTimestamp(),
            });
          } else if (movementType === MovementType.RESERVE) {
            writer.update(snRef, {
              status: SerialStatus.RESERVED,
              notes: reason.trim().slice(0, 400),
              updatedAt: serverTimestamp(),
            });
          } else if (movementType === MovementType.RELEASE) {
            writer.update(snRef, {
              status: SerialStatus.IN_STOCK,
              notes: reason.trim().slice(0, 400),
              updatedAt: serverTimestamp(),
            });
          } else if (movementType === MovementType.ADJUSTMENT && quantity < 0) {
            writer.update(snRef, {
              status: SerialStatus.DAMAGED,
              notes: reason.trim().slice(0, 400),
              updatedAt: serverTimestamp(),
            });
          }
        }
      }
    }

    const serialSummary = isAddingSerials
      ? newSerials.map(normalizeSerialNumber).slice(0, 2).join(', ')
      : selectedSerials.slice(0, 2).join(', ');

    writer.set(doc(db, 'stock_movements', makeDocId('mov')), {
      productId: product.id,
      productName: product.name,
      serialNumber: serialSummary.slice(0, 80),
      movementType,
      quantityDelta: calc.quantityDelta,
      quantityAfter: calc.nextQuantityOnHand,
      fromLocation: liveProduct.warehouseLocation,
      toLocation:
        movementType === MovementType.TRANSFER
          ? (toLocation ?? '').trim().slice(0, 120)
          : calc.nextWarehouseLocation,
      reason: reason.trim().slice(0, 300),
      referenceCode: (referenceCode ?? '').trim().slice(0, 80),
      performedByUid: actor.uid,
      performedByEmail: actor.email,
      createdAt: serverTimestamp(),
    });

    writer.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: `STOCK_${movementType.toUpperCase()}`,
      entityType: 'product',
      entityId: product.id,
      summary: `${movementType} (${quantity}) on ${product.modelNumber}: ${reason.trim().slice(0, 120)}`,
      createdAt: serverTimestamp(),
    });
  };

  try {
    if (typeof navigator !== 'undefined' && !navigator.onLine) {
      const batch = writeBatch(db);
      applyStockChanges(batch, doc(db, 'products', product.id), product);
      await batch.commit();
      return;
    }

    await runTransaction(db, async (tx) => {
      const prodRef = doc(db, 'products', product.id);
      const prodSnap = await tx.get(prodRef);
      if (!prodSnap.exists()) {
        throw new Error('PRODUCT_NOT_FOUND');
      }
      const liveData = prodSnap.data();
      const liveProduct: Product = {
        ...product,
        quantityOnHand: Number(liveData.quantityOnHand),
        quantityReserved: Number(liveData.quantityReserved),
        minStockLevel: Number(liveData.minStockLevel),
        warehouseLocation: liveData.warehouseLocation,
      };
      applyStockChanges(tx, prodRef, liveProduct);
    });
  } catch (error) {
    if (error instanceof Error && !error.message.includes('permission')) {
      if (
        [
          'INSUFFICIENT_AVAILABLE_STOCK',
          'INSUFFICIENT_RESERVED_STOCK',
          'SAME_WAREHOUSE',
          'NEGATIVE_STOCK_BLOCKED',
          'REASON_REQUIRED',
          'INVALID_QUANTITY',
          'DESTINATION_REQUIRED',
        ].includes(error.message)
      ) {
        throw error;
      }
    }
    handleFirestoreError(error, OperationType.WRITE, `products/${product.id}`);
  }
}

export async function seedStarterCatalogOnce(actor: UserProfile): Promise<boolean> {
  const sentinelRef = doc(db, 'meta', 'seed_v1');
  try {
    const sentinel = await getDoc(sentinelRef);
    if (sentinel.exists()) {
      return false;
    }

    const starter = buildStarterDataset(actor.uid, actor.email);
    const batch = writeBatch(db);

    for (const p of starter.products) {
      batch.set(doc(db, 'products', p.id), {
        name: p.name,
        brand: p.brand,
        modelNumber: p.modelNumber,
        equipmentType: inferEquipmentType(p),
        category: p.category,
        specifications: p.specifications,
        powerKva: p.powerKva,
        fuelType: p.fuelType,
        manufacturer: p.manufacturer,
        purchaseCostEtb: p.purchaseCostEtb,
        sellingPriceEtb: p.sellingPriceEtb,
        quantityOnHand: p.quantityOnHand,
        quantityReserved: p.quantityReserved,
        minStockLevel: p.minStockLevel,
        warehouseLocation: p.warehouseLocation,
        imageUrl: p.imageUrl,
        isSerialized: p.isSerialized,
        stockStatus: p.stockStatus,
        createdByUid: actor.uid,
        createdAt: serverTimestamp(),
        updatedAt: serverTimestamp(),
      });
    }

    for (const u of starter.serialUnits) {
      batch.set(doc(db, 'serial_units', u.id), {
        serialNumber: u.serialNumber,
        productId: u.productId,
        productName: u.productName,
        modelNumber: u.modelNumber,
        powerKva: u.powerKva,
        warehouseLocation: u.warehouseLocation,
        status: u.status,
        purchaseCostEtb: u.purchaseCostEtb,
        notes: u.notes,
        createdByUid: actor.uid,
        createdAt: serverTimestamp(),
        updatedAt: serverTimestamp(),
      });
    }

    for (const m of starter.movements) {
      batch.set(doc(db, 'stock_movements', m.id), {
        productId: m.productId,
        productName: m.productName,
        serialNumber: m.serialNumber,
        movementType: m.movementType,
        quantityDelta: m.quantityDelta,
        quantityAfter: m.quantityAfter,
        fromLocation: m.fromLocation,
        toLocation: m.toLocation,
        reason: m.reason,
        referenceCode: m.referenceCode,
        performedByUid: actor.uid,
        performedByEmail: actor.email,
        createdAt: serverTimestamp(),
      });
    }

    batch.set(sentinelRef, {
      seededByUid: actor.uid,
      seededAt: serverTimestamp(),
    });

    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'LOAD_STARTER_CATALOG',
      entityType: 'system',
      entityId: 'seed_v1',
      summary: 'Loaded 8 starter generator & water pump models and initial serial units',
      createdAt: serverTimestamp(),
    });

    await batch.commit();
    return true;
  } catch (error) {
    handleFirestoreError(error, OperationType.WRITE, 'meta/seed_v1');
  }
}

// ============================================================================
// Phase 2-4 Cloud Firestore Readers & Atomic Writers
// ============================================================================

export async function fetchSuppliers(): Promise<Supplier[]> {
  try {
    const q = query(collection(db, 'suppliers'), orderBy('createdAt', 'desc'), limit(200));
    const snap = await getDocs(q);
    return snap.docs.map((d) => {
      const data = d.data();
      return {
        id: d.id,
        name: String(data.name ?? ''),
        country: String(data.country ?? ''),
        contactPerson: String(data.contactPerson ?? ''),
        phone: String(data.phone ?? ''),
        email: String(data.email ?? ''),
        currency: (data.currency as ImportCurrency) ?? 'USD',
        paymentTerms: String(data.paymentTerms ?? ''),
        totalPayableEtb: Number(data.totalPayableEtb ?? 0),
        createdByUid: String(data.createdByUid ?? ''),
        createdAt: tsToIso(data.createdAt),
        updatedAt: tsToIso(data.updatedAt),
      };
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.LIST, 'suppliers');
  }
}

export async function fetchImportOrders(): Promise<ImportOrder[]> {
  try {
    const q = query(collection(db, 'import_orders'), orderBy('createdAt', 'desc'), limit(200));
    const snap = await getDocs(q);
    return snap.docs.map((d) => {
      const data = d.data();
      return {
        id: d.id,
        poNumber: String(data.poNumber ?? ''),
        supplierId: String(data.supplierId ?? ''),
        supplierName: String(data.supplierName ?? ''),
        status: (data.status as ImportOrderStatus) ?? 'Ordered',
        currency: (data.currency as ImportCurrency) ?? 'USD',
        exchangeRateToEtb: Number(data.exchangeRateToEtb ?? 1),
        freightCostEtb: Number(data.freightCostEtb ?? 0),
        customsDutyEtb: Number(data.customsDutyEtb ?? 0),
        otherCostsEtb: Number(data.otherCostsEtb ?? 0),
        items: Array.isArray(data.items) ? data.items : [],
        warehouseLocation: String(data.warehouseLocation ?? ''),
        subtotalEtb: Number(data.subtotalEtb ?? 0),
        totalLandedCostEtb: Number(data.totalLandedCostEtb ?? 0),
        paidAmountEtb: Number(data.paidAmountEtb ?? 0),
        notes: String(data.notes ?? ''),
        receivedAt: data.receivedAt ? String(data.receivedAt) : undefined,
        createdByUid: String(data.createdByUid ?? ''),
        createdByName: String(data.createdByName ?? ''),
        createdByEmail: String(data.createdByEmail ?? ''),
        createdAt: tsToIso(data.createdAt),
        updatedAt: tsToIso(data.updatedAt),
      };
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.LIST, 'import_orders');
  }
}

export async function fetchCustomers(): Promise<Customer[]> {
  try {
    const q = query(collection(db, 'customers'), orderBy('createdAt', 'desc'), limit(250));
    const snap = await getDocs(q);
    return snap.docs.map((d) => {
      const data = d.data();
      return {
        id: d.id,
        name: String(data.name ?? ''),
        customerType: (data.customerType as CustomerType) ?? 'Corporate',
        tinNumber: String(data.tinNumber ?? ''),
        phone: String(data.phone ?? ''),
        email: String(data.email ?? ''),
        address: String(data.address ?? ''),
        totalPurchasedEtb: Number(data.totalPurchasedEtb ?? 0),
        outstandingBalanceEtb: Number(data.outstandingBalanceEtb ?? 0),
        createdByUid: String(data.createdByUid ?? ''),
        createdByName: String(data.createdByName ?? ''),
        createdAt: tsToIso(data.createdAt),
        updatedAt: tsToIso(data.updatedAt),
      };
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.LIST, 'customers');
  }
}

export async function fetchSales(): Promise<SaleRecord[]> {
  try {
    const q = query(collection(db, 'sales'), orderBy('createdAt', 'desc'), limit(300));
    const snap = await getDocs(q);
    return snap.docs.map((d) => {
      const data = d.data();
      return {
        id: d.id,
        documentNumber: String(data.documentNumber ?? ''),
        docType: (data.docType as SaleDocType) ?? 'Invoice',
        customerId: String(data.customerId ?? ''),
        customerName: String(data.customerName ?? ''),
        customerTin: String(data.customerTin ?? ''),
        items: Array.isArray(data.items) ? data.items : [],
        subtotalEtb: Number(data.subtotalEtb ?? 0),
        taxRatePercent: Number(data.taxRatePercent ?? 0),
        taxAmountEtb: Number(data.taxAmountEtb ?? 0),
        totalAmountEtb: Number(data.totalAmountEtb ?? 0),
        paidAmountEtb: Number(data.paidAmountEtb ?? 0),
        paymentStatus: data.paymentStatus,
        paymentAccount: (data.paymentAccount as FinancialAccount) ?? 'Bank',
        soldByUid: String(data.soldByUid ?? ''),
        soldByName: String(data.soldByName ?? ''),
        soldByEmail: String(data.soldByEmail ?? ''),
        soldByRole: (data.soldByRole as UserRole) ?? UserRole.SALESPERSON,
        registeredByUid: String(data.registeredByUid ?? ''),
        registeredByName: String(data.registeredByName ?? ''),
        notes: String(data.notes ?? ''),
        createdAt: tsToIso(data.createdAt),
        updatedAt: tsToIso(data.updatedAt),
      };
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.LIST, 'sales');
  }
}

export async function fetchExpenses(): Promise<ExpenseRecord[]> {
  try {
    const q = query(collection(db, 'expenses'), orderBy('createdAt', 'desc'), limit(250));
    const snap = await getDocs(q);
    return snap.docs.map((d) => {
      const data = d.data();
      return {
        id: d.id,
        category: data.category as ExpenseCategory,
        description: String(data.description ?? ''),
        amountEtb: Number(data.amountEtb ?? 0),
        paymentMethod: data.paymentMethod as PaymentMethod,
        account: (data.account as FinancialAccount) ?? 'Cash',
        referenceCode: String(data.referenceCode ?? ''),
        incurredDate: String(data.incurredDate ?? ''),
        recordedByUid: String(data.recordedByUid ?? ''),
        recordedByName: String(data.recordedByName ?? ''),
        recordedByEmail: String(data.recordedByEmail ?? ''),
        createdAt: tsToIso(data.createdAt),
      };
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.LIST, 'expenses');
  }
}

export async function fetchLedgerEntries(): Promise<LedgerEntry[]> {
  try {
    const q = query(collection(db, 'ledger_entries'), orderBy('createdAt', 'desc'), limit(400));
    const snap = await getDocs(q);
    return snap.docs.map((d) => {
      const data = d.data();
      return {
        id: d.id,
        account: (data.account as FinancialAccount) ?? 'Cash',
        entryType: data.entryType === 'Outflow' ? 'Outflow' : 'Inflow',
        sourceType: data.sourceType,
        sourceId: String(data.sourceId ?? ''),
        reference: String(data.reference ?? ''),
        description: String(data.description ?? ''),
        amountEtb: Number(data.amountEtb ?? 0),
        recordedByUid: String(data.recordedByUid ?? ''),
        recordedByName: String(data.recordedByName ?? ''),
        createdAt: tsToIso(data.createdAt),
      };
    });
  } catch (error) {
    handleFirestoreError(error, OperationType.LIST, 'ledger_entries');
  }
}

export async function fetchFinancialSettings(): Promise<FinancialSettings> {
  try {
    const snap = await getDoc(doc(db, 'settings', 'financial'));
    if (!snap.exists()) {
      return createDefaultFinancialSettings();
    }
    const data = snap.data();
    return {
      vatRatePercent: Number(data.vatRatePercent ?? 15),
      defaultCurrency: 'ETB',
      updatedByUid: data.updatedByUid ? String(data.updatedByUid) : undefined,
      updatedAt: tsToIso(data.updatedAt),
    };
  } catch {
    return createDefaultFinancialSettings();
  }
}

export async function createSupplierAtomic(
  actor: UserProfile,
  input: {
    name: string;
    country: string;
    contactPerson: string;
    phone: string;
    email: string;
    currency: ImportCurrency;
    paymentTerms: string;
  },
): Promise<string> {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageImports) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanName = input.name.trim().slice(0, 160);
  if (cleanName.length < 2) throw new Error('SUPPLIER_NAME_REQUIRED');
  const supplierId = makeDocId('sup');
  try {
    const batch = writeBatch(db);
    batch.set(doc(db, 'suppliers', supplierId), {
      name: cleanName,
      country: input.country.trim().slice(0, 80) || 'International',
      contactPerson: input.contactPerson.trim().slice(0, 120),
      phone: input.phone.trim().slice(0, 40),
      email: input.email.trim().toLowerCase().slice(0, 200),
      currency: input.currency,
      paymentTerms: input.paymentTerms.trim().slice(0, 160) || 'LC / Wire Transfer',
      totalPayableEtb: 0,
      createdByUid: actor.uid,
      createdAt: serverTimestamp(),
      updatedAt: serverTimestamp(),
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'CREATE_SUPPLIER',
      entityType: 'supplier',
      entityId: supplierId,
      summary: `Registered supplier ${cleanName}`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
    return supplierId;
  } catch (error) {
    handleFirestoreError(error, OperationType.CREATE, `suppliers/${supplierId}`);
  }
}

export async function createImportOrderAtomic(
  actor: UserProfile,
  supplier: Supplier,
  products: Product[],
  existingOrderCount: number,
  input: {
    currency: ImportCurrency;
    exchangeRateToEtb: number;
    freightCostEtb: number;
    customsDutyEtb: number;
    otherCostsEtb: number;
    warehouseLocation: string;
    notes?: string;
    items: Array<{ productId: string; quantity: number; unitForeignCost: number }>;
  },
): Promise<string> {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageImports) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  if (!input.items.length) throw new Error('IMPORT_ITEMS_REQUIRED');

  const resolvedItems = input.items.map((row) => {
    const p = products.find((item) => item.id === row.productId);
    if (!p) throw new Error('PRODUCT_NOT_FOUND');
    if (!Number.isFinite(row.quantity) || row.quantity <= 0) throw new Error('INVALID_QUANTITY');
    return {
      productId: p.id,
      productName: p.name,
      modelNumber: p.modelNumber,
      isSerialized: p.isSerialized,
      quantity: Math.trunc(row.quantity),
      unitForeignCost: Math.max(0, Number(row.unitForeignCost) || 0),
    };
  });

  const allocated = allocateImportLandedCosts({
    items: resolvedItems,
    exchangeRateToEtb: input.exchangeRateToEtb,
    freightCostEtb: input.freightCostEtb,
    customsDutyEtb: input.customsDutyEtb,
    otherCostsEtb: input.otherCostsEtb,
  });

  const orderId = makeDocId('po');
  const poNumber = `PO-${new Date().getUTCFullYear()}-${String(existingOrderCount + 101)}`;

  try {
    const batch = writeBatch(db);
    batch.set(doc(db, 'import_orders', orderId), {
      poNumber,
      supplierId: supplier.id,
      supplierName: supplier.name,
      status: 'Ordered',
      currency: input.currency,
      exchangeRateToEtb: Math.max(0.0001, Number(input.exchangeRateToEtb) || 1),
      freightCostEtb: roundEtb(Math.max(0, Number(input.freightCostEtb) || 0)),
      customsDutyEtb: roundEtb(Math.max(0, Number(input.customsDutyEtb) || 0)),
      otherCostsEtb: roundEtb(Math.max(0, Number(input.otherCostsEtb) || 0)),
      items: allocated.items,
      warehouseLocation: input.warehouseLocation.trim().slice(0, 120) || 'Addis Ababa Main Hub (Kaliti)',
      subtotalEtb: allocated.subtotalEtb,
      totalLandedCostEtb: allocated.totalLandedCostEtb,
      paidAmountEtb: 0,
      notes: (input.notes ?? '').trim().slice(0, 400),
      createdByUid: actor.uid,
      createdByName: actor.displayName,
      createdByEmail: actor.email,
      createdAt: serverTimestamp(),
      updatedAt: serverTimestamp(),
    });
    batch.update(doc(db, 'suppliers', supplier.id), {
      totalPayableEtb: roundEtb(supplier.totalPayableEtb + allocated.totalLandedCostEtb),
      updatedAt: serverTimestamp(),
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'CREATE_IMPORT_PO',
      entityType: 'import_order',
      entityId: orderId,
      summary: `Created ${poNumber} for ${supplier.name} (${allocated.totalLandedCostEtb.toFixed(2)} ETB landed)`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
    return orderId;
  } catch (error) {
    handleFirestoreError(error, OperationType.CREATE, `import_orders/${orderId}`);
  }
}

export async function advanceImportOrderStatusAtomic(
  actor: UserProfile,
  order: ImportOrder,
  nextStatus: Exclude<ImportOrderStatus, 'Received'>,
): Promise<void> {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageImports) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  if (order.status === 'Received') throw new Error('IMPORT_ORDER_LOCKED');
  try {
    const batch = writeBatch(db);
    batch.update(doc(db, 'import_orders', order.id), {
      status: nextStatus,
      updatedAt: serverTimestamp(),
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'UPDATE_IMPORT_STATUS',
      entityType: 'import_order',
      entityId: order.id,
      summary: `${order.poNumber} updated to ${nextStatus}`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
  } catch (error) {
    handleFirestoreError(error, OperationType.UPDATE, `import_orders/${order.id}`);
  }
}

export async function receiveImportOrderAtomic(
  actor: UserProfile,
  order: ImportOrder,
  products: Product[],
  existingSerialNumbers: Set<string>,
  serialsByProductId: Record<string, string[]>,
): Promise<void> {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageImports) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  if (order.status === 'Received') throw new Error('IMPORT_ALREADY_RECEIVED');

  const batchSerialSet = new Set<string>();
  const batch = writeBatch(db);
  const nowIso = new Date().toISOString();

  const updatedItems = order.items.map((item) => {
    const product = products.find((p) => p.id === item.productId);
    if (!product) throw new Error('PRODUCT_NOT_FOUND');

    let normalizedItemSerials: string[] = [];
    if (product.isSerialized) {
      const rawSerials = serialsByProductId[item.productId] ?? [];
      const unionCheck = new Set([...existingSerialNumbers, ...batchSerialSet]);
      const check = validateSerialList(rawSerials, item.quantity, unionCheck);
      if (!check.valid) throw new Error(check.errorCode ?? 'SERIAL_VALIDATION_FAILED');
      normalizedItemSerials = check.normalized;
      for (const sn of normalizedItemSerials) {
        batchSerialSet.add(sn);
        batch.set(doc(db, 'serial_units', sn), {
          serialNumber: sn,
          productId: product.id,
          productName: product.name,
          modelNumber: product.modelNumber,
          powerKva: product.powerKva,
          warehouseLocation: order.warehouseLocation,
          status: SerialStatus.IN_STOCK,
          purchaseCostEtb: item.unitLandedCostEtb,
          notes: `Imported via ${order.poNumber} from ${order.supplierName}`,
          supplierPurchaseOrderId: order.id,
          createdByUid: actor.uid,
          createdAt: serverTimestamp(),
          updatedAt: serverTimestamp(),
        });
      }
    }

    const prevQty = product.quantityOnHand;
    const nextQty = prevQty + item.quantity;
    const weightedCost =
      nextQty > 0
        ? roundEtb((prevQty * product.purchaseCostEtb + item.quantity * item.unitLandedCostEtb) / nextQty)
        : item.unitLandedCostEtb;

    batch.update(doc(db, 'products', product.id), {
      quantityOnHand: nextQty,
      purchaseCostEtb: weightedCost,
      stockStatus: computeStockStatus(nextQty, product.quantityReserved, product.minStockLevel),
      updatedAt: serverTimestamp(),
    });

    batch.set(doc(db, 'stock_movements', makeDocId('mov')), {
      productId: product.id,
      productName: product.name,
      serialNumber: normalizedItemSerials.slice(0, 2).join(', '),
      movementType: MovementType.RECEIVE,
      quantityDelta: item.quantity,
      quantityAfter: nextQty,
      fromLocation: `${order.supplierName} (Port Clearance)`,
      toLocation: order.warehouseLocation,
      reason: `Received Import PO ${order.poNumber}`,
      referenceCode: order.poNumber,
      performedByUid: actor.uid,
      performedByEmail: actor.email,
      createdAt: serverTimestamp(),
    });

    return {
      ...item,
      receivedSerials: normalizedItemSerials,
    };
  });

  batch.update(doc(db, 'import_orders', order.id), {
    status: 'Received',
    items: updatedItems,
    receivedAt: nowIso,
    updatedAt: serverTimestamp(),
  });
  batch.set(doc(db, 'audit_logs', makeDocId('log')), {
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'RECEIVE_IMPORT_PO',
    entityType: 'import_order',
    entityId: order.id,
    summary: `Received ${order.poNumber} into ${order.warehouseLocation}`,
    createdAt: serverTimestamp(),
  });

  try {
    await batch.commit();
  } catch (error) {
    handleFirestoreError(error, OperationType.WRITE, `import_orders/${order.id}`);
  }
}

export async function recordImportPaymentAtomic(
  actor: UserProfile,
  order: ImportOrder,
  supplier: Supplier | undefined,
  amountEtb: number,
  account: FinancialAccount,
  reference?: string,
): Promise<void> {
  if (!getPermissionsForRole(actor.role, actor.isActive).canRecordPayments) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanAmount = roundEtb(amountEtb);
  const remaining = Math.max(0, roundEtb(order.totalLandedCostEtb - order.paidAmountEtb));
  if (!Number.isFinite(cleanAmount) || cleanAmount <= 0 || cleanAmount > remaining + 0.01) {
    throw new Error('INVALID_PAYMENT_AMOUNT');
  }
  const applied = Math.min(cleanAmount, remaining);

  try {
    const batch = writeBatch(db);
    batch.update(doc(db, 'import_orders', order.id), {
      paidAmountEtb: roundEtb(order.paidAmountEtb + applied),
      updatedAt: serverTimestamp(),
    });
    if (supplier) {
      batch.update(doc(db, 'suppliers', supplier.id), {
        totalPayableEtb: Math.max(0, roundEtb(supplier.totalPayableEtb - applied)),
        updatedAt: serverTimestamp(),
      });
    }
    batch.set(doc(db, 'ledger_entries', makeDocId('led')), {
      account,
      entryType: 'Outflow',
      sourceType: 'Import Payment',
      sourceId: order.id,
      reference: (reference ?? '').trim().slice(0, 80) || order.poNumber,
      description: `Supplier settlement to ${order.supplierName} (${order.poNumber})`,
      amountEtb: applied,
      recordedByUid: actor.uid,
      recordedByName: actor.displayName,
      createdAt: serverTimestamp(),
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'RECORD_IMPORT_PAYMENT',
      entityType: 'import_order',
      entityId: order.id,
      summary: `Paid ${applied.toFixed(2)} ETB for ${order.poNumber} (${account})`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
  } catch (error) {
    handleFirestoreError(error, OperationType.WRITE, `import_orders/${order.id}`);
  }
}

export async function createCustomerAtomic(
  actor: UserProfile,
  input: {
    name: string;
    customerType: CustomerType;
    tinNumber: string;
    phone: string;
    email: string;
    address: string;
  },
): Promise<string> {
  if (!getPermissionsForRole(actor.role, actor.isActive).canRegisterSales) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanName = input.name.trim().slice(0, 160);
  if (cleanName.length < 2) throw new Error('CUSTOMER_NAME_REQUIRED');
  const customerId = makeDocId('cust');
  try {
    const batch = writeBatch(db);
    batch.set(doc(db, 'customers', customerId), {
      name: cleanName,
      customerType: input.customerType,
      tinNumber: input.tinNumber.trim().slice(0, 60),
      phone: input.phone.trim().slice(0, 40),
      email: input.email.trim().toLowerCase().slice(0, 200),
      address: input.address.trim().slice(0, 200),
      totalPurchasedEtb: 0,
      outstandingBalanceEtb: 0,
      createdByUid: actor.uid,
      createdByName: actor.displayName,
      createdAt: serverTimestamp(),
      updatedAt: serverTimestamp(),
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'CREATE_CUSTOMER',
      entityType: 'customer',
      entityId: customerId,
      summary: `Registered customer ${cleanName}`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
    return customerId;
  } catch (error) {
    handleFirestoreError(error, OperationType.CREATE, `customers/${customerId}`);
  }
}

export async function createSaleAtomic(
  actor: UserProfile,
  users: UserProfile[],
  customers: Customer[],
  products: Product[],
  serialUnits: SerialUnit[],
  existingSalesCount: number,
  vatRatePercent: number,
  input: {
    docType: SaleDocType;
    customerId: string;
    soldByUid?: string;
    applyTax: boolean;
    initialPaidEtb: number;
    paymentAccount: FinancialAccount;
    notes?: string;
    items: Array<{ productId: string; quantity: number; unitPriceEtb: number; serialNumbers: string[] }>;
  },
): Promise<string> {
  const actorPerms = getPermissionsForRole(actor.role, actor.isActive);
  if (!actorPerms.canRegisterSales) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const customer = customers.find((c) => c.id === input.customerId);
  if (!customer) throw new Error('CUSTOMER_NOT_FOUND');
  if (!input.items.length) throw new Error('SALE_ITEMS_REQUIRED');

  const requestedSeller =
    input.soldByUid && actorPerms.canReassignSeller
      ? users.find((u) => u.uid === input.soldByUid && u.isActive) ?? actor
      : actor;

  const saleId = makeDocId(input.docType === 'Invoice' ? 'inv' : 'qt');
  const prefix = input.docType === 'Invoice' ? 'INV' : 'QT';
  const documentNumber = `${prefix}-${new Date().getUTCFullYear()}-${String(existingSalesCount + 1001)}`;
  const nowIso = new Date().toISOString();
  const batch = writeBatch(db);

  const resolvedLineInputs = input.items.map((line) => {
    const product = products.find((p) => p.id === line.productId);
    if (!product) throw new Error('PRODUCT_NOT_FOUND');
    const qty = Math.trunc(line.quantity);
    if (!Number.isFinite(qty) || qty <= 0) throw new Error('INVALID_QUANTITY');
    const chosenSerials = line.serialNumbers.map((s) => normalizeSerialNumber(s)).filter(Boolean);

    if (input.docType === 'Invoice') {
      if (product.isSerialized) {
        if (chosenSerials.length !== qty) throw new Error('COUNT_MISMATCH');
        const uniqueChosen = new Set(chosenSerials);
        if (uniqueChosen.size !== chosenSerials.length) throw new Error('DUPLICATE_IN_INPUT');

        let reservedSoldCount = 0;
        let availableSoldCount = 0;
        for (const sn of chosenSerials) {
          const unit = serialUnits.find((u) => u.serialNumber === sn && u.productId === product.id);
          if (!unit) throw new Error('SERIAL_NOT_FOUND');
          if (unit.status !== SerialStatus.IN_STOCK && unit.status !== SerialStatus.RESERVED) {
            throw new Error('SERIAL_NOT_AVAILABLE');
          }
          if (unit.status === SerialStatus.RESERVED) {
            reservedSoldCount += 1;
          } else {
            availableSoldCount += 1;
          }
        }
        const freeAvailable = getAvailableQuantity(product.quantityOnHand, product.quantityReserved);
        if (availableSoldCount > freeAvailable || qty > product.quantityOnHand) {
          throw new Error('INSUFFICIENT_AVAILABLE_STOCK');
        }

        for (const sn of chosenSerials) {
          batch.update(doc(db, 'serial_units', sn), {
            status: SerialStatus.SOLD,
            notes: `Sold to ${customer.name} (${documentNumber}) by ${requestedSeller.displayName}`.slice(0, 400),
            soldToCustomerName: customer.name,
            soldByUid: requestedSeller.uid,
            soldByName: requestedSeller.displayName,
            soldByEmail: requestedSeller.email,
            saleInvoiceId: documentNumber,
            soldAt: nowIso,
            updatedAt: serverTimestamp(),
          });
        }

        const nextOnHand = product.quantityOnHand - qty;
        const nextReserved = Math.max(0, product.quantityReserved - reservedSoldCount);
        batch.update(doc(db, 'products', product.id), {
          quantityOnHand: nextOnHand,
          quantityReserved: nextReserved,
          stockStatus: computeStockStatus(nextOnHand, nextReserved, product.minStockLevel),
          updatedAt: serverTimestamp(),
        });

        batch.set(doc(db, 'stock_movements', makeDocId('mov')), {
          productId: product.id,
          productName: product.name,
          serialNumber: chosenSerials.slice(0, 3).join(', ').slice(0, 80),
          movementType: MovementType.SALE,
          quantityDelta: -qty,
          quantityAfter: nextOnHand,
          fromLocation: product.warehouseLocation,
          toLocation: customer.name,
          reason: `Sold to ${customer.name} (${documentNumber}) · Seller: ${requestedSeller.displayName}`.slice(0, 300),
          referenceCode: documentNumber,
          performedByUid: actor.uid,
          performedByEmail: requestedSeller.email,
          createdAt: serverTimestamp(),
        });
      } else {
        const freeAvailable = getAvailableQuantity(product.quantityOnHand, product.quantityReserved);
        if (qty > freeAvailable) throw new Error('INSUFFICIENT_AVAILABLE_STOCK');
        const nextOnHand = product.quantityOnHand - qty;
        batch.update(doc(db, 'products', product.id), {
          quantityOnHand: nextOnHand,
          stockStatus: computeStockStatus(nextOnHand, product.quantityReserved, product.minStockLevel),
          updatedAt: serverTimestamp(),
        });
        batch.set(doc(db, 'stock_movements', makeDocId('mov')), {
          productId: product.id,
          productName: product.name,
          serialNumber: '',
          movementType: MovementType.SALE,
          quantityDelta: -qty,
          quantityAfter: nextOnHand,
          fromLocation: product.warehouseLocation,
          toLocation: customer.name,
          reason: `Sold to ${customer.name} (${documentNumber}) · Seller: ${requestedSeller.displayName}`.slice(0, 300),
          referenceCode: documentNumber,
          performedByUid: actor.uid,
          performedByEmail: requestedSeller.email,
          createdAt: serverTimestamp(),
        });
      }
    }

    return {
      productId: product.id,
      productName: product.name,
      modelNumber: product.modelNumber,
      quantity: qty,
      unitPriceEtb: Math.max(0, Number(line.unitPriceEtb) || product.sellingPriceEtb),
      unitCostEtb: product.purchaseCostEtb,
      serialNumbers: chosenSerials,
    };
  });

  const totals = calculateSaleTotals({
    items: resolvedLineInputs,
    taxRatePercent: vatRatePercent,
    applyTax: input.applyTax,
  });

  const paidAmountEtb =
    input.docType === 'Invoice'
      ? Math.min(totals.totalAmountEtb, Math.max(0, roundEtb(input.initialPaidEtb)))
      : 0;
  const paymentStatus = computeSalePaymentStatus(input.docType, totals.totalAmountEtb, paidAmountEtb);

  batch.set(doc(db, 'sales', saleId), {
    documentNumber,
    docType: input.docType,
    customerId: customer.id,
    customerName: customer.name,
    customerTin: customer.tinNumber,
    items: totals.items,
    subtotalEtb: totals.subtotalEtb,
    taxRatePercent: totals.taxRatePercent,
    taxAmountEtb: totals.taxAmountEtb,
    totalAmountEtb: totals.totalAmountEtb,
    paidAmountEtb,
    paymentStatus,
    paymentAccount: input.paymentAccount,
    soldByUid: requestedSeller.uid,
    soldByName: requestedSeller.displayName,
    soldByEmail: requestedSeller.email,
    soldByRole: requestedSeller.role,
    registeredByUid: actor.uid,
    registeredByName: actor.displayName,
    notes: (input.notes ?? '').trim().slice(0, 400),
    createdAt: serverTimestamp(),
    updatedAt: serverTimestamp(),
  });

  if (input.docType === 'Invoice') {
    const unpaidDelta = Math.max(0, roundEtb(totals.totalAmountEtb - paidAmountEtb));
    batch.update(doc(db, 'customers', customer.id), {
      totalPurchasedEtb: roundEtb(customer.totalPurchasedEtb + totals.totalAmountEtb),
      outstandingBalanceEtb: roundEtb(customer.outstandingBalanceEtb + unpaidDelta),
      updatedAt: serverTimestamp(),
    });
    if (paidAmountEtb > 0) {
      batch.set(doc(db, 'ledger_entries', makeDocId('led')), {
        account: input.paymentAccount,
        entryType: 'Inflow',
        sourceType: 'Sale Payment',
        sourceId: saleId,
        reference: documentNumber,
        description: `Invoice payment from ${customer.name} (Seller: ${requestedSeller.displayName})`.slice(0, 300),
        amountEtb: paidAmountEtb,
        recordedByUid: actor.uid,
        recordedByName: actor.displayName,
        createdAt: serverTimestamp(),
      });
    }
  }

  batch.set(doc(db, 'audit_logs', makeDocId('log')), {
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: input.docType === 'Invoice' ? 'CREATE_SALE_INVOICE' : 'CREATE_QUOTATION',
    entityType: 'sale',
    entityId: saleId,
    summary: `${documentNumber} for ${customer.name} (${totals.totalAmountEtb.toFixed(2)} ETB) sold by ${requestedSeller.displayName}`,
    createdAt: serverTimestamp(),
  });

  try {
    await batch.commit();
    return saleId;
  } catch (error) {
    handleFirestoreError(error, OperationType.WRITE, `sales/${saleId}`);
  }
}

export async function convertQuotationToInvoiceAtomic(
  actor: UserProfile,
  quotation: SaleRecord,
  products: Product[],
  serialUnits: SerialUnit[],
  existingSalesCount: number,
  serialsByProductId: Record<string, string[]>,
): Promise<void> {
  const actorPerms = getPermissionsForRole(actor.role, actor.isActive);
  if (!actorPerms.canRegisterSales) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  if (quotation.docType !== 'Quotation') {
    throw new Error('QUOTATION_NOT_FOUND');
  }

  const invoiceNumber = `INV-${new Date().getUTCFullYear()}-${String(existingSalesCount + 1001)}`;
  const nowIso = new Date().toISOString();
  const batch = writeBatch(db);
  const sellerName = quotation.soldByName || actor.displayName;
  const sellerEmail = quotation.soldByEmail || actor.email;
  const sellerUid = quotation.soldByUid || actor.uid;

  const updatedItems = quotation.items.map((line) => {
    const product = products.find((p) => p.id === line.productId);
    if (!product) throw new Error('PRODUCT_NOT_FOUND');
    const qty = Math.trunc(line.quantity);
    const rawChosen =
      serialsByProductId[line.productId] && serialsByProductId[line.productId].length > 0
        ? serialsByProductId[line.productId]
        : line.serialNumbers;
    const chosenSerials = rawChosen.map((s) => normalizeSerialNumber(s)).filter(Boolean);

    if (product.isSerialized) {
      if (chosenSerials.length !== qty) throw new Error('COUNT_MISMATCH');
      const uniqueChosen = new Set(chosenSerials);
      if (uniqueChosen.size !== chosenSerials.length) throw new Error('DUPLICATE_IN_INPUT');

      let reservedSoldCount = 0;
      let availableSoldCount = 0;
      for (const sn of chosenSerials) {
        const unit = serialUnits.find((u) => u.serialNumber === sn && u.productId === product.id);
        if (!unit) throw new Error('SERIAL_NOT_FOUND');
        if (unit.status !== SerialStatus.IN_STOCK && unit.status !== SerialStatus.RESERVED) {
          throw new Error('SERIAL_NOT_AVAILABLE');
        }
        if (unit.status === SerialStatus.RESERVED) {
          reservedSoldCount += 1;
        } else {
          availableSoldCount += 1;
        }
      }
      const freeAvailable = getAvailableQuantity(product.quantityOnHand, product.quantityReserved);
      if (availableSoldCount > freeAvailable || qty > product.quantityOnHand) {
        throw new Error('INSUFFICIENT_AVAILABLE_STOCK');
      }

      for (const sn of chosenSerials) {
        batch.update(doc(db, 'serial_units', sn), {
          status: SerialStatus.SOLD,
          notes: `Sold to ${quotation.customerName} (${invoiceNumber}) by ${sellerName}`.slice(0, 400),
          soldToCustomerName: quotation.customerName,
          soldByUid: sellerUid,
          soldByName: sellerName,
          soldByEmail: sellerEmail,
          saleInvoiceId: invoiceNumber,
          soldAt: nowIso,
          updatedAt: serverTimestamp(),
        });
      }

      const nextOnHand = product.quantityOnHand - qty;
      const nextReserved = Math.max(0, product.quantityReserved - reservedSoldCount);
      batch.update(doc(db, 'products', product.id), {
        quantityOnHand: nextOnHand,
        quantityReserved: nextReserved,
        stockStatus: computeStockStatus(nextOnHand, nextReserved, product.minStockLevel),
        updatedAt: serverTimestamp(),
      });

      batch.set(doc(db, 'stock_movements', makeDocId('mov')), {
        productId: product.id,
        productName: product.name,
        serialNumber: chosenSerials.slice(0, 3).join(', ').slice(0, 80),
        movementType: MovementType.SALE,
        quantityDelta: -qty,
        quantityAfter: nextOnHand,
        fromLocation: product.warehouseLocation,
        toLocation: quotation.customerName,
        reason: `Sold to ${quotation.customerName} (${invoiceNumber}) · Seller: ${sellerName}`.slice(0, 300),
        referenceCode: invoiceNumber,
        performedByUid: actor.uid,
        performedByEmail: sellerEmail,
        createdAt: serverTimestamp(),
      });
    } else {
      const freeAvailable = getAvailableQuantity(product.quantityOnHand, product.quantityReserved);
      if (qty > freeAvailable) throw new Error('INSUFFICIENT_AVAILABLE_STOCK');
      const nextOnHand = product.quantityOnHand - qty;
      batch.update(doc(db, 'products', product.id), {
        quantityOnHand: nextOnHand,
        stockStatus: computeStockStatus(nextOnHand, product.quantityReserved, product.minStockLevel),
        updatedAt: serverTimestamp(),
      });
      batch.set(doc(db, 'stock_movements', makeDocId('mov')), {
        productId: product.id,
        productName: product.name,
        serialNumber: '',
        movementType: MovementType.SALE,
        quantityDelta: -qty,
        quantityAfter: nextOnHand,
        fromLocation: product.warehouseLocation,
        toLocation: quotation.customerName,
        reason: `Sold to ${quotation.customerName} (${invoiceNumber}) · Seller: ${sellerName}`.slice(0, 300),
        referenceCode: invoiceNumber,
        performedByUid: actor.uid,
        performedByEmail: sellerEmail,
        createdAt: serverTimestamp(),
      });
    }

    return {
      ...line,
      serialNumbers: chosenSerials,
    };
  });

  const nextPaymentStatus = computeSalePaymentStatus('Invoice', quotation.totalAmountEtb, 0);
  const nextNotes = quotation.notes
    ? `${quotation.notes} (Converted from ${quotation.documentNumber})`.slice(0, 400)
    : `Converted from ${quotation.documentNumber}`;

  batch.update(doc(db, 'sales', quotation.id), {
    documentNumber: invoiceNumber,
    docType: 'Invoice',
    items: updatedItems,
    paymentStatus: nextPaymentStatus,
    paidAmountEtb: 0,
    notes: nextNotes,
    updatedAt: serverTimestamp(),
  });

  const custSnap = await getDoc(doc(db, 'customers', quotation.customerId));
  if (custSnap.exists()) {
    const custData = custSnap.data();
    batch.update(doc(db, 'customers', quotation.customerId), {
      totalPurchasedEtb: roundEtb(Number(custData.totalPurchasedEtb ?? 0) + quotation.totalAmountEtb),
      outstandingBalanceEtb: roundEtb(Number(custData.outstandingBalanceEtb ?? 0) + quotation.totalAmountEtb),
      updatedAt: serverTimestamp(),
    });
  }

  batch.set(doc(db, 'audit_logs', makeDocId('log')), {
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'CONVERT_QUOTATION_TO_INVOICE',
    entityType: 'sale',
    entityId: quotation.id,
    summary: `Converted ${quotation.documentNumber} to ${invoiceNumber} for ${quotation.customerName}`,
    createdAt: serverTimestamp(),
  });

  try {
    await batch.commit();
  } catch (error) {
    handleFirestoreError(error, OperationType.UPDATE, `sales/${quotation.id}`);
  }
}

export async function recordSalePaymentAtomic(
  actor: UserProfile,
  sale: SaleRecord,
  customer: Customer | undefined,
  amountEtb: number,
  account: FinancialAccount,
  reference?: string,
): Promise<void> {
  if (!getPermissionsForRole(actor.role, actor.isActive).canRecordPayments) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanAmount = roundEtb(amountEtb);
  const remaining = Math.max(0, roundEtb(sale.totalAmountEtb - sale.paidAmountEtb));
  if (!Number.isFinite(cleanAmount) || cleanAmount <= 0 || cleanAmount > remaining + 0.01) {
    throw new Error('INVALID_PAYMENT_AMOUNT');
  }
  const applied = Math.min(cleanAmount, remaining);
  const nextPaid = roundEtb(sale.paidAmountEtb + applied);
  const nextStatus = computeSalePaymentStatus('Invoice', sale.totalAmountEtb, nextPaid);

  try {
    const batch = writeBatch(db);
    batch.update(doc(db, 'sales', sale.id), {
      paidAmountEtb: nextPaid,
      paymentStatus: nextStatus,
      updatedAt: serverTimestamp(),
    });
    if (customer) {
      batch.update(doc(db, 'customers', customer.id), {
        outstandingBalanceEtb: Math.max(0, roundEtb(customer.outstandingBalanceEtb - applied)),
        updatedAt: serverTimestamp(),
      });
    }
    batch.set(doc(db, 'ledger_entries', makeDocId('led')), {
      account,
      entryType: 'Inflow',
      sourceType: 'Sale Payment',
      sourceId: sale.id,
      reference: (reference ?? '').trim().slice(0, 80) || sale.documentNumber,
      description: `Customer payment from ${sale.customerName} (${sale.documentNumber})`.slice(0, 300),
      amountEtb: applied,
      recordedByUid: actor.uid,
      recordedByName: actor.displayName,
      createdAt: serverTimestamp(),
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'RECORD_SALE_PAYMENT',
      entityType: 'sale',
      entityId: sale.id,
      summary: `Recorded ${applied.toFixed(2)} ETB payment on ${sale.documentNumber} (${nextStatus})`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
  } catch (error) {
    handleFirestoreError(error, OperationType.WRITE, `sales/${sale.id}`);
  }
}

export async function createExpenseAtomic(
  actor: UserProfile,
  input: {
    category: ExpenseCategory;
    description: string;
    amountEtb: number;
    paymentMethod: PaymentMethod;
    account: FinancialAccount;
    referenceCode?: string;
    incurredDate: string;
  },
): Promise<string> {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageExpenses) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanDesc = input.description.trim().slice(0, 300);
  const amount = roundEtb(input.amountEtb);
  if (cleanDesc.length < 2 || !Number.isFinite(amount) || amount <= 0) {
    throw new Error('INVALID_EXPENSE_DETAILS');
  }
  const expenseId = makeDocId('exp');
  try {
    const batch = writeBatch(db);
    batch.set(doc(db, 'expenses', expenseId), {
      category: input.category,
      description: cleanDesc,
      amountEtb: amount,
      paymentMethod: input.paymentMethod,
      account: input.account,
      referenceCode: (input.referenceCode ?? '').trim().slice(0, 80),
      incurredDate: input.incurredDate || new Date().toISOString().slice(0, 10),
      recordedByUid: actor.uid,
      recordedByName: actor.displayName,
      recordedByEmail: actor.email,
      createdAt: serverTimestamp(),
    });
    batch.set(doc(db, 'ledger_entries', makeDocId('led')), {
      account: input.account,
      entryType: 'Outflow',
      sourceType: 'Expense',
      sourceId: expenseId,
      reference: (input.referenceCode ?? '').trim().slice(0, 80) || input.category,
      description: `${input.category}: ${cleanDesc}`.slice(0, 300),
      amountEtb: amount,
      recordedByUid: actor.uid,
      recordedByName: actor.displayName,
      createdAt: serverTimestamp(),
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'RECORD_EXPENSE',
      entityType: 'expense',
      entityId: expenseId,
      summary: `Recorded ${input.category} expense of ${amount.toFixed(2)} ETB (${input.account})`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
    return expenseId;
  } catch (error) {
    handleFirestoreError(error, OperationType.CREATE, `expenses/${expenseId}`);
  }
}

export async function updateFinancialSettingsAtomic(
  actor: UserProfile,
  vatRatePercent: number,
): Promise<FinancialSettings> {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageExpenses) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanVat = roundEtb(Math.max(0, Math.min(50, Number(vatRatePercent) || 0)));
  try {
    const batch = writeBatch(db);
    batch.set(doc(db, 'settings', 'financial'), {
      vatRatePercent: cleanVat,
      defaultCurrency: 'ETB',
      updatedByUid: actor.uid,
      updatedAt: serverTimestamp(),
    });
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'UPDATE_FINANCIAL_SETTINGS',
      entityType: 'settings',
      entityId: 'financial',
      summary: `Updated VAT / Tax rate to ${cleanVat}%`,
      createdAt: serverTimestamp(),
    });
    await batch.commit();
    return {
      vatRatePercent: cleanVat,
      defaultCurrency: 'ETB',
      updatedByUid: actor.uid,
      updatedAt: new Date().toISOString(),
    };
  } catch (error) {
    handleFirestoreError(error, OperationType.WRITE, 'settings/financial');
  }
}

// ============================================================================
// Hybrid Offline-to-Cloud Push Sync & Real-Time Cloud Subscriptions
// ============================================================================

export interface ProvisionedSyncEmployee {
  email: string;
  displayName: string;
  role: UserRole;
  status: 'created' | 'already_in_auth' | 'already_in_cloud';
  temporaryPassword?: string;
}

export interface PushWorkspaceToCloudResult {
  profile: UserProfile;
  company: CompanyProfile;
  pushedCounts: {
    products: number;
    serialUnits: number;
    movements: number;
    suppliers: number;
    importOrders: number;
    customers: number;
    sales: number;
    expenses: number;
    ledgerEntries: number;
    employees: number;
  };
  provisionedEmployees: ProvisionedSyncEmployee[];
}

type BatchOp = (batch: ReturnType<typeof writeBatch>) => void;

async function commitBatchOps(ops: BatchOp[]): Promise<void> {
  if (ops.length === 0) return;
  const chunks = chunkArray(ops, 300);
  for (const chunk of chunks) {
    const batch = writeBatch(db);
    for (const apply of chunk) {
      apply(batch);
    }
    await batch.commit();
  }
}

export async function pushLocalWorkspaceToCloudAtomic(params: {
  workspace: LocalWorkspaceData;
  adminEmail: string;
  adminPassword: string;
  adminDisplayName?: string;
  preferredLanguage: Language;
}): Promise<PushWorkspaceToCloudResult> {
  const connected = await testFirestoreConnection();
  if (!connected) {
    throw new Error('auth/network-request-failed');
  }

  const cleanEmail = params.adminEmail.trim().toLowerCase().slice(0, 200);
  const cleanName =
    (params.adminDisplayName ?? '').trim().slice(0, 120) ||
    params.workspace.users[0]?.displayName ||
    'Administrator';

  if (!validateEmailFormat(cleanEmail)) {
    throw new Error('auth/invalid-email');
  }
  if (!params.adminPassword) {
    throw new Error('auth/wrong-password');
  }

  const wsCompany = params.workspace.company;
  const cleanCompanyName = (wsCompany?.companyName ?? '').trim().slice(0, 120);
  if (cleanCompanyName.length < 2) {
    throw new Error('COMPANY_NAME_REQUIRED');
  }

  const alreadyConfigured = await fetchOrgSetupStatus();
  let adminProfile: UserProfile;
  let syncedCompany: CompanyProfile;

  if (!alreadyConfigured) {
    if (!validatePasswordStrength(params.adminPassword).valid) {
      throw new Error('WEAK_PASSWORD');
    }

    let fbUser: User;
    try {
      fbUser = await createInitialAdminUser(cleanEmail, params.adminPassword, cleanName);
    } catch (err) {
      const code =
        typeof err === 'object' && err !== null && 'code' in err
          ? String((err as { code?: unknown }).code)
          : '';
      if (code === 'auth/email-already-in-use') {
        const signed = await signInWithEmail(cleanEmail, params.adminPassword, true);
        fbUser = signed.user;
      } else {
        throw err;
      }
    }

    const bootstrapBatch = writeBatch(db);
    bootstrapBatch.set(doc(db, 'users', fbUser.uid), {
      uid: fbUser.uid,
      email: cleanEmail,
      displayName: cleanName,
      role: UserRole.SUPER_ADMIN,
      department: 'Executive Management',
      isActive: true,
      mustChangePassword: false,
      preferredLanguage: params.preferredLanguage,
      createdAt: serverTimestamp(),
      updatedAt: serverTimestamp(),
    });
    bootstrapBatch.set(doc(db, 'company', 'profile'), {
      companyName: cleanCompanyName,
      businessSubtitle: (wsCompany?.businessSubtitle ?? '').trim().slice(0, 160),
      logoUrl: sanitizeCompanyLogoUrl(wsCompany?.logoUrl ?? ''),
      companyEmail: (wsCompany?.companyEmail ?? '').trim().toLowerCase().slice(0, 200),
      registrationNumber: (wsCompany?.registrationNumber ?? '').trim().slice(0, 60),
      phone: (wsCompany?.phone ?? '').trim().slice(0, 40),
      address: (wsCompany?.address ?? '').trim().slice(0, 160),
      isConfigured: true,
      updatedByUid: fbUser.uid,
      updatedAt: serverTimestamp(),
    });
    bootstrapBatch.set(doc(db, 'meta', 'org_status'), {
      isConfigured: true,
      configuredAt: serverTimestamp(),
      updatedByUid: fbUser.uid,
    });
    bootstrapBatch.set(doc(db, 'settings', 'financial'), {
      vatRatePercent: Number(params.workspace.financialSettings?.vatRatePercent ?? 15),
      defaultCurrency: 'ETB',
      updatedByUid: fbUser.uid,
      updatedAt: serverTimestamp(),
    });
    await bootstrapBatch.commit();

    const nowIso = new Date().toISOString();
    adminProfile = {
      uid: fbUser.uid,
      email: cleanEmail,
      displayName: cleanName,
      role: UserRole.SUPER_ADMIN,
      department: 'Executive Management',
      isActive: true,
      mustChangePassword: false,
      preferredLanguage: params.preferredLanguage,
      createdAt: nowIso,
      updatedAt: nowIso,
    };
    syncedCompany = {
      companyName: cleanCompanyName,
      businessSubtitle: (wsCompany?.businessSubtitle ?? '').trim().slice(0, 160),
      logoUrl: sanitizeCompanyLogoUrl(wsCompany?.logoUrl ?? ''),
      companyEmail: (wsCompany?.companyEmail ?? '').trim().toLowerCase().slice(0, 200),
      registrationNumber: (wsCompany?.registrationNumber ?? '').trim().slice(0, 60),
      phone: (wsCompany?.phone ?? '').trim().slice(0, 40),
      address: (wsCompany?.address ?? '').trim().slice(0, 160),
      isConfigured: true,
      updatedByUid: fbUser.uid,
      updatedAt: nowIso,
    };
  } else {
    const signed = await signInWithEmail(cleanEmail, params.adminPassword, true);
    adminProfile = await ensureUserProfile(signed.user, params.preferredLanguage);
    if (!adminProfile.isActive) {
      throw new Error('ACCOUNT_DEACTIVATED');
    }
    const canAdminSync =
      adminProfile.role === UserRole.SUPER_ADMIN || adminProfile.role === UserRole.GENERAL_MANAGER;
    if (!canAdminSync) {
      throw new Error('UNAUTHORIZED_ROLE');
    }
    syncedCompany = await saveCompanyProfile(adminProfile, {
      companyName: cleanCompanyName,
      businessSubtitle: wsCompany?.businessSubtitle ?? '',
      logoUrl: wsCompany?.logoUrl ?? '',
      companyEmail: wsCompany?.companyEmail ?? '',
      registrationNumber: wsCompany?.registrationNumber ?? '',
      phone: wsCompany?.phone ?? '',
      address: wsCompany?.address ?? '',
    });
    if (params.workspace.financialSettings) {
      await updateFinancialSettingsAtomic(
        adminProfile,
        params.workspace.financialSettings.vatRatePercent,
      ).catch(() => {});
    }
  }

  // Provision local employees so they can sign in from any other device
  const existingUsers = await fetchUsersDirectory(adminProfile).catch(() => [adminProfile]);
  const existingUserByEmail = new Map(
    existingUsers.map((u) => [u.email.trim().toLowerCase(), u]),
  );
  const uidMap: Record<string, string> = {
    'local-admin': adminProfile.uid,
  };
  for (const localU of params.workspace.users) {
    const matchedCloud = existingUserByEmail.get(localU.email.trim().toLowerCase());
    if (matchedCloud) {
      uidMap[localU.uid] = matchedCloud.uid;
    } else if (localU.role === UserRole.SUPER_ADMIN && localU.email.trim().toLowerCase() === cleanEmail) {
      uidMap[localU.uid] = adminProfile.uid;
    }
  }

  const provisionedEmployees: ProvisionedSyncEmployee[] = [];
  const syncableEmployees = getSyncableLocalEmployees(params.workspace, cleanEmail);
  if (adminProfile.role === UserRole.SUPER_ADMIN) {
    for (const emp of syncableEmployees) {
      const empEmail = emp.email.trim().toLowerCase();
      const alreadyCloud = existingUserByEmail.get(empEmail);
      if (alreadyCloud) {
        uidMap[emp.uid] = alreadyCloud.uid;
        provisionedEmployees.push({
          email: empEmail,
          displayName: emp.displayName,
          role: emp.role,
          status: 'already_in_cloud',
        });
        continue;
      }

      const tempPw = generateStrongTempPassword(14);
      try {
        const newUid = await provisionAuthAccountAsAdmin({
          email: empEmail,
          displayName: emp.displayName,
          initialPassword: tempPw,
          sendSetupEmail: false,
        });
        uidMap[emp.uid] = newUid;
        await setDoc(doc(db, 'users', newUid), {
          uid: newUid,
          email: empEmail,
          displayName: emp.displayName.trim().slice(0, 120),
          role: emp.role,
          department: (emp.department || 'Operations').trim().slice(0, 80),
          isActive: Boolean(emp.isActive),
          mustChangePassword: true,
          createdByUid: adminProfile.uid,
          preferredLanguage: emp.preferredLanguage ?? 'en',
          createdAt: serverTimestamp(),
          updatedAt: serverTimestamp(),
        });
        provisionedEmployees.push({
          email: empEmail,
          displayName: emp.displayName,
          role: emp.role,
          status: 'created',
          temporaryPassword: tempPw,
        });
      } catch (err) {
        const code =
          typeof err === 'object' && err !== null && 'code' in err
            ? String((err as { code?: unknown }).code)
            : '';
        if (code === 'auth/email-already-in-use') {
          provisionedEmployees.push({
            email: empEmail,
            displayName: emp.displayName,
            role: emp.role,
            status: 'already_in_auth',
          });
        } else {
          throw err;
        }
      }
    }
  }

  // Fetch existing cloud entity IDs to keep batch operations rule-compliant and idempotent
  const perms = getPermissionsForRole(adminProfile.role, adminProfile.isActive);
  const [
    cloudProducts,
    cloudSerials,
    cloudMovements,
    cloudSuppliers,
    cloudOrders,
    cloudCustomers,
    cloudSales,
    cloudExpenses,
    cloudLedger,
  ] = await Promise.all([
    fetchProducts().catch(() => []),
    fetchSerialUnits().catch(() => []),
    fetchStockMovements().catch(() => []),
    perms.canViewImports ? fetchSuppliers().catch(() => []) : Promise.resolve([]),
    perms.canViewImports ? fetchImportOrders().catch(() => []) : Promise.resolve([]),
    perms.canViewSales ? fetchCustomers().catch(() => []) : Promise.resolve([]),
    perms.canViewSales ? fetchSales().catch(() => []) : Promise.resolve([]),
    perms.canViewFinance ? fetchExpenses().catch(() => []) : Promise.resolve([]),
    perms.canViewFinance ? fetchLedgerEntries().catch(() => []) : Promise.resolve([]),
  ]);

  const existingProductIds = new Set(cloudProducts.map((p) => p.id));
  const existingSerialIds = new Set(cloudSerials.map((u) => u.serialNumber.toUpperCase()));
  const existingMovementIds = new Set(cloudMovements.map((m) => m.id));
  const existingSupplierIds = new Set(cloudSuppliers.map((s) => s.id));
  const existingOrderIds = new Set(cloudOrders.map((o) => o.id));
  const existingCustomerIds = new Set(cloudCustomers.map((c) => c.id));
  const existingSaleIds = new Set(cloudSales.map((s) => s.id));
  const existingExpenseIds = new Set(cloudExpenses.map((e) => e.id));
  const existingLedgerIds = new Set(cloudLedger.map((l) => l.id));

  // Phase 1: Parent collections (products, suppliers, customers)
  const parentOps: BatchOp[] = [];
  let pushedProducts = 0;
  let pushedSuppliers = 0;
  let pushedCustomers = 0;

  for (const p of params.workspace.products) {
    const ref = doc(db, 'products', p.id);
    const eqType = inferEquipmentType({ equipmentType: p.equipmentType, category: p.category });
    if (existingProductIds.has(p.id)) {
      parentOps.push((batch) =>
        batch.update(ref, {
          equipmentType: eqType,
          name: p.name.trim().slice(0, 160),
          brand: p.brand.trim().slice(0, 80),
          modelNumber: p.modelNumber.trim().slice(0, 80),
          category: p.category.trim().slice(0, 80),
          specifications: (p.specifications ?? '').trim().slice(0, 1000),
          powerKva: Number(p.powerKva),
          fuelType: p.fuelType,
          manufacturer: p.manufacturer.trim().slice(0, 120),
          purchaseCostEtb: Number(p.purchaseCostEtb),
          sellingPriceEtb: Number(p.sellingPriceEtb),
          quantityOnHand: Math.trunc(p.quantityOnHand),
          quantityReserved: Math.trunc(p.quantityReserved),
          minStockLevel: Math.trunc(p.minStockLevel),
          warehouseLocation: p.warehouseLocation.trim().slice(0, 120),
          imageUrl: (p.imageUrl ?? '').trim().slice(0, 500),
          isSerialized: Boolean(p.isSerialized),
          stockStatus: p.stockStatus,
          updatedAt: serverTimestamp(),
        }),
      );
    } else {
      parentOps.push((batch) =>
        batch.set(ref, {
          equipmentType: eqType,
          name: p.name.trim().slice(0, 160),
          brand: p.brand.trim().slice(0, 80),
          modelNumber: p.modelNumber.trim().slice(0, 80),
          category: p.category.trim().slice(0, 80),
          specifications: (p.specifications ?? '').trim().slice(0, 1000),
          powerKva: Number(p.powerKva),
          fuelType: p.fuelType,
          manufacturer: p.manufacturer.trim().slice(0, 120),
          purchaseCostEtb: Number(p.purchaseCostEtb),
          sellingPriceEtb: Number(p.sellingPriceEtb),
          quantityOnHand: Math.trunc(p.quantityOnHand),
          quantityReserved: Math.trunc(p.quantityReserved),
          minStockLevel: Math.trunc(p.minStockLevel),
          warehouseLocation: p.warehouseLocation.trim().slice(0, 120),
          imageUrl: (p.imageUrl ?? '').trim().slice(0, 500),
          isSerialized: Boolean(p.isSerialized),
          stockStatus: p.stockStatus,
          createdByUid: adminProfile.uid,
          createdAt: serverTimestamp(),
          updatedAt: serverTimestamp(),
        }),
      );
    }
    pushedProducts += 1;
  }

  if (perms.canManageImports) {
    for (const s of params.workspace.suppliers ?? []) {
      const ref = doc(db, 'suppliers', s.id);
      if (existingSupplierIds.has(s.id)) {
        parentOps.push((batch) =>
          batch.update(ref, {
            name: s.name.trim().slice(0, 160),
            country: s.country.trim().slice(0, 80),
            contactPerson: (s.contactPerson ?? '').trim().slice(0, 120),
            phone: (s.phone ?? '').trim().slice(0, 40),
            email: (s.email ?? '').trim().toLowerCase().slice(0, 200),
            currency: s.currency,
            paymentTerms: (s.paymentTerms ?? '').trim().slice(0, 160),
            totalPayableEtb: Number(s.totalPayableEtb ?? 0),
            updatedAt: serverTimestamp(),
          }),
        );
      } else {
        parentOps.push((batch) =>
          batch.set(ref, {
            name: s.name.trim().slice(0, 160),
            country: s.country.trim().slice(0, 80),
            contactPerson: (s.contactPerson ?? '').trim().slice(0, 120),
            phone: (s.phone ?? '').trim().slice(0, 40),
            email: (s.email ?? '').trim().toLowerCase().slice(0, 200),
            currency: s.currency,
            paymentTerms: (s.paymentTerms ?? '').trim().slice(0, 160),
            totalPayableEtb: Number(s.totalPayableEtb ?? 0),
            createdByUid: adminProfile.uid,
            createdAt: serverTimestamp(),
            updatedAt: serverTimestamp(),
          }),
        );
      }
      pushedSuppliers += 1;
    }
  }

  if (perms.canRegisterSales) {
    for (const c of params.workspace.customers ?? []) {
      const ref = doc(db, 'customers', c.id);
      if (existingCustomerIds.has(c.id)) {
        parentOps.push((batch) =>
          batch.update(ref, {
            name: c.name.trim().slice(0, 160),
            customerType: c.customerType,
            tinNumber: (c.tinNumber ?? '').trim().slice(0, 60),
            phone: (c.phone ?? '').trim().slice(0, 40),
            email: (c.email ?? '').trim().toLowerCase().slice(0, 200),
            address: (c.address ?? '').trim().slice(0, 200),
            totalPurchasedEtb: Number(c.totalPurchasedEtb ?? 0),
            outstandingBalanceEtb: Number(c.outstandingBalanceEtb ?? 0),
            updatedAt: serverTimestamp(),
          }),
        );
      } else {
        parentOps.push((batch) =>
          batch.set(ref, {
            name: c.name.trim().slice(0, 160),
            customerType: c.customerType,
            tinNumber: (c.tinNumber ?? '').trim().slice(0, 60),
            phone: (c.phone ?? '').trim().slice(0, 40),
            email: (c.email ?? '').trim().toLowerCase().slice(0, 200),
            address: (c.address ?? '').trim().slice(0, 200),
            totalPurchasedEtb: Number(c.totalPurchasedEtb ?? 0),
            outstandingBalanceEtb: Number(c.outstandingBalanceEtb ?? 0),
            createdByUid: adminProfile.uid,
            createdByName: c.createdByName || adminProfile.displayName,
            createdAt: serverTimestamp(),
            updatedAt: serverTimestamp(),
          }),
        );
      }
      pushedCustomers += 1;
    }
  }

  await commitBatchOps(parentOps);

  // Phase 2: Dependent entities (serial_units, movements, imports, sales, expenses, ledger)
  const childOps: BatchOp[] = [];
  let pushedSerials = 0;
  let pushedMovements = 0;
  let pushedOrders = 0;
  let pushedSales = 0;
  let pushedExpenses = 0;
  let pushedLedger = 0;

  for (const u of params.workspace.serialUnits) {
    const sn = normalizeSerialNumber(u.serialNumber);
    if (!sn) continue;
    const ref = doc(db, 'serial_units', sn);
    const mutableFields = stripUndefinedFields({
      warehouseLocation: u.warehouseLocation.trim().slice(0, 120),
      status: u.status,
      notes: (u.notes ?? '').trim().slice(0, 400),
      productName: u.productName.trim().slice(0, 160),
      modelNumber: u.modelNumber.trim().slice(0, 80),
      powerKva: Number(u.powerKva),
      purchaseCostEtb: Number(u.purchaseCostEtb),
      soldToCustomerName: u.soldToCustomerName ? u.soldToCustomerName.slice(0, 160) : undefined,
      soldByUid: u.soldByUid
        ? remapLocalActorUid(u.soldByUid, uidMap, adminProfile.uid)
        : undefined,
      soldByName: u.soldByName ? u.soldByName.slice(0, 120) : undefined,
      soldByEmail: u.soldByEmail ? u.soldByEmail.slice(0, 200) : undefined,
      saleInvoiceId: u.saleInvoiceId ? u.saleInvoiceId.slice(0, 128) : undefined,
      soldAt: u.soldAt ? u.soldAt.slice(0, 40) : undefined,
      updatedAt: serverTimestamp(),
    });
    if (existingSerialIds.has(sn)) {
      childOps.push((batch) => batch.update(ref, mutableFields));
    } else {
      const fullSerial = stripUndefinedFields({
        ...mutableFields,
        serialNumber: sn,
        productId: u.productId,
        supplierPurchaseOrderId: u.supplierPurchaseOrderId
          ? u.supplierPurchaseOrderId.slice(0, 128)
          : undefined,
        createdByUid: adminProfile.uid,
        createdAt: serverTimestamp(),
        updatedAt: serverTimestamp(),
      });
      childOps.push((batch) => batch.set(ref, fullSerial));
    }
    pushedSerials += 1;
  }

  for (const m of params.workspace.movements) {
    if (existingMovementIds.has(m.id)) continue;
    childOps.push((batch) =>
      batch.set(doc(db, 'stock_movements', m.id), {
        productId: m.productId,
        productName: m.productName.trim().slice(0, 160),
        serialNumber: (m.serialNumber ?? '').trim().slice(0, 80),
        movementType: m.movementType,
        quantityDelta: Math.trunc(m.quantityDelta),
        quantityAfter: Math.trunc(m.quantityAfter),
        fromLocation: (m.fromLocation ?? '').trim().slice(0, 120),
        toLocation: (m.toLocation ?? '').trim().slice(0, 120),
        reason: (m.reason || 'Offline sync').trim().slice(0, 300),
        referenceCode: (m.referenceCode ?? '').trim().slice(0, 80),
        performedByUid: adminProfile.uid,
        performedByEmail: m.performedByEmail || adminProfile.email,
        createdAt: serverTimestamp(),
      }),
    );
    pushedMovements += 1;
  }

  if (perms.canManageImports) {
    for (const o of params.workspace.importOrders ?? []) {
      const ref = doc(db, 'import_orders', o.id);
      if (existingOrderIds.has(o.id)) {
        childOps.push((batch) =>
          batch.update(ref, {
            status: o.status,
            items: o.items,
            notes: (o.notes ?? '').trim().slice(0, 400),
            updatedAt: serverTimestamp(),
          }),
        );
      } else {
        const orderDoc = stripUndefinedFields({
          poNumber: o.poNumber,
          supplierId: o.supplierId,
          supplierName: o.supplierName,
          status: o.status,
          currency: o.currency,
          exchangeRateToEtb: Number(o.exchangeRateToEtb),
          freightCostEtb: Number(o.freightCostEtb),
          customsDutyEtb: Number(o.customsDutyEtb),
          otherCostsEtb: Number(o.otherCostsEtb),
          items: o.items,
          warehouseLocation: o.warehouseLocation,
          subtotalEtb: Number(o.subtotalEtb),
          totalLandedCostEtb: Number(o.totalLandedCostEtb),
          paidAmountEtb: Number(o.paidAmountEtb),
          notes: (o.notes ?? '').trim().slice(0, 400),
          receivedAt: o.receivedAt ? o.receivedAt.slice(0, 40) : undefined,
          createdByUid: adminProfile.uid,
          createdByName: o.createdByName || adminProfile.displayName,
          createdByEmail: o.createdByEmail || adminProfile.email,
          createdAt: serverTimestamp(),
          updatedAt: serverTimestamp(),
        });
        childOps.push((batch) => batch.set(ref, orderDoc));
      }
      pushedOrders += 1;
    }
  }

  if (perms.canRegisterSales) {
    for (const sale of params.workspace.sales ?? []) {
      const ref = doc(db, 'sales', sale.id);
      if (existingSaleIds.has(sale.id)) {
        childOps.push((batch) =>
          batch.update(ref, {
            paidAmountEtb: Number(sale.paidAmountEtb ?? 0),
            paymentStatus: sale.paymentStatus,
            paymentAccount: sale.paymentAccount,
            updatedAt: serverTimestamp(),
          }),
        );
      } else {
        childOps.push((batch) =>
          batch.set(ref, {
            documentNumber: sale.documentNumber,
            docType: sale.docType,
            customerId: sale.customerId,
            customerName: sale.customerName,
            customerTin: sale.customerTin ?? '',
            items: sale.items,
            subtotalEtb: Number(sale.subtotalEtb),
            taxRatePercent: Number(sale.taxRatePercent),
            taxAmountEtb: Number(sale.taxAmountEtb),
            totalAmountEtb: Number(sale.totalAmountEtb),
            paidAmountEtb: Number(sale.paidAmountEtb),
            paymentStatus: sale.paymentStatus,
            paymentAccount: sale.paymentAccount,
            soldByUid: remapLocalActorUid(sale.soldByUid, uidMap, adminProfile.uid),
            soldByName: sale.soldByName || adminProfile.displayName,
            soldByEmail: sale.soldByEmail || adminProfile.email,
            soldByRole: sale.soldByRole || adminProfile.role,
            registeredByUid: adminProfile.uid,
            registeredByName: sale.registeredByName || adminProfile.displayName,
            notes: (sale.notes ?? '').trim().slice(0, 400),
            createdAt: serverTimestamp(),
            updatedAt: serverTimestamp(),
          }),
        );
      }
      pushedSales += 1;
    }
  }

  if (perms.canManageExpenses) {
    for (const exp of params.workspace.expenses ?? []) {
      if (existingExpenseIds.has(exp.id)) continue;
      childOps.push((batch) =>
        batch.set(doc(db, 'expenses', exp.id), {
          category: exp.category,
          description: exp.description.trim().slice(0, 300),
          amountEtb: Number(exp.amountEtb),
          paymentMethod: exp.paymentMethod,
          account: exp.account,
          referenceCode: (exp.referenceCode ?? '').trim().slice(0, 80),
          incurredDate: exp.incurredDate || new Date().toISOString().slice(0, 10),
          recordedByUid: adminProfile.uid,
          recordedByName: exp.recordedByName || adminProfile.displayName,
          recordedByEmail: exp.recordedByEmail || adminProfile.email,
          createdAt: serverTimestamp(),
        }),
      );
      pushedExpenses += 1;
    }
  }

  if (perms.canManageExpenses || perms.canRecordPayments || perms.canRegisterSales) {
    for (const led of params.workspace.ledgerEntries ?? []) {
      if (existingLedgerIds.has(led.id)) continue;
      childOps.push((batch) =>
        batch.set(doc(db, 'ledger_entries', led.id), {
          account: led.account,
          entryType: led.entryType,
          sourceType: led.sourceType,
          sourceId: led.sourceId,
          reference: (led.reference ?? '').trim().slice(0, 80),
          description: led.description.trim().slice(0, 300),
          amountEtb: Number(led.amountEtb),
          recordedByUid: adminProfile.uid,
          recordedByName: led.recordedByName || adminProfile.displayName,
          createdAt: serverTimestamp(),
        }),
      );
      pushedLedger += 1;
    }
  }

  childOps.push((batch) =>
    batch.set(doc(db, 'audit_logs', makeDocId('log')), {
      actorUid: adminProfile.uid,
      actorEmail: adminProfile.email,
      actorRole: adminProfile.role,
      action: 'OFFLINE_WORKSPACE_SYNCED',
      entityType: 'workspace',
      entityId: 'cloud-sync',
      summary: `Synced offline workspace (${pushedProducts} products, ${pushedSales} sales, ${provisionedEmployees.filter((e) => e.status === 'created').length} new staff) to Cloud`,
      createdAt: serverTimestamp(),
    }),
  );

  await commitBatchOps(childOps);

  return {
    profile: adminProfile,
    company: syncedCompany,
    pushedCounts: {
      products: pushedProducts,
      serialUnits: pushedSerials,
      movements: pushedMovements,
      suppliers: pushedSuppliers,
      importOrders: pushedOrders,
      customers: pushedCustomers,
      sales: pushedSales,
      expenses: pushedExpenses,
      ledgerEntries: pushedLedger,
      employees: provisionedEmployees.filter((e) => e.status === 'created').length,
    },
    provisionedEmployees,
  };
}

export async function flushPendingCloudWrites(): Promise<void> {
  await waitForPendingWrites(db);
}

export interface CloudWorkspaceListeners {
  onCompany: (company: CompanyProfile) => void;
  onProducts: (products: Product[]) => void;
  onSerialUnits: (units: SerialUnit[]) => void;
  onMovements: (movements: StockMovement[]) => void;
  onUsers: (users: UserProfile[]) => void;
  onSuppliers: (suppliers: Supplier[]) => void;
  onImportOrders: (orders: ImportOrder[]) => void;
  onCustomers: (customers: Customer[]) => void;
  onSales: (sales: SaleRecord[]) => void;
  onExpenses: (expenses: ExpenseRecord[]) => void;
  onLedgerEntries: (entries: LedgerEntry[]) => void;
  onFinancialSettings: (settings: FinancialSettings) => void;
  onAuditLogs: (logs: AuditLog[]) => void;
  onPendingWritesChange: (hasPending: boolean) => void;
  onSyncError?: (error: Error) => void;
}

export function subscribeCloudWorkspace(
  currentUser: UserProfile,
  callbacks: CloudWorkspaceListeners,
): () => void {
  if (!currentUser.isActive) {
    return () => {};
  }

  const perms = getPermissionsForRole(currentUser.role, currentUser.isActive);
  const pendingFlags = new Map<string, boolean>();
  const updatePending = (key: string, hasPending: boolean) => {
    pendingFlags.set(key, hasPending);
    callbacks.onPendingWritesChange(Array.from(pendingFlags.values()).some(Boolean));
  };

  const reportError = (err: unknown, path: string) => {
    const errObj = err instanceof Error ? err : new Error(String(err));
    if (errObj.message.includes('the client is offline')) return;
    console.warn(`Live sync listener (${path}):`, errObj.message);
    callbacks.onSyncError?.(errObj);
  };

  const unsubscribers: Array<() => void> = [];

  unsubscribers.push(
    onSnapshot(
      doc(db, 'company', 'profile'),
      (snap) => {
        updatePending('company', snap.metadata.hasPendingWrites);
        if (!snap.exists()) return;
        const data = snap.data();
        callbacks.onCompany({
          companyName: String(data.companyName ?? 'BEU ERP'),
          businessSubtitle: typeof data.businessSubtitle === 'string' ? data.businessSubtitle : '',
          logoUrl: typeof data.logoUrl === 'string' ? sanitizeCompanyLogoUrl(data.logoUrl) : '',
          companyEmail: typeof data.companyEmail === 'string' ? data.companyEmail : '',
          registrationNumber: data.registrationNumber ? String(data.registrationNumber) : '',
          phone: data.phone ? String(data.phone) : '',
          address: data.address ? String(data.address) : '',
          isConfigured: Boolean(data.isConfigured),
          updatedByUid: data.updatedByUid ? String(data.updatedByUid) : undefined,
          updatedAt: tsToIso(data.updatedAt),
        });
      },
      (err) => reportError(err, 'company/profile'),
    ),
  );

  unsubscribers.push(
    onSnapshot(
      doc(db, 'settings', 'financial'),
      (snap) => {
        updatePending('settings', snap.metadata.hasPendingWrites);
        if (!snap.exists()) return;
        const data = snap.data();
        callbacks.onFinancialSettings({
          vatRatePercent: Number(data.vatRatePercent ?? 15),
          defaultCurrency: 'ETB',
          updatedByUid: data.updatedByUid ? String(data.updatedByUid) : undefined,
          updatedAt: tsToIso(data.updatedAt),
        });
      },
      (err) => reportError(err, 'settings/financial'),
    ),
  );

  unsubscribers.push(
    onSnapshot(
      query(collection(db, 'products'), orderBy('name', 'asc'), limit(200)),
      (snap) => {
        updatePending('products', snap.metadata.hasPendingWrites);
        callbacks.onProducts(
          snap.docs.map((d) => {
            const data = d.data();
            const category = String(data.category ?? '');
            return {
              id: d.id,
              name: data.name,
              brand: data.brand,
              modelNumber: data.modelNumber,
              equipmentType: inferEquipmentType({
                equipmentType: data.equipmentType as EquipmentType | undefined,
                category,
              }),
              category,
              specifications: data.specifications ?? '',
              powerKva: Number(data.powerKva),
              fuelType: data.fuelType as FuelType,
              manufacturer: data.manufacturer,
              purchaseCostEtb: Number(data.purchaseCostEtb),
              sellingPriceEtb: Number(data.sellingPriceEtb),
              quantityOnHand: Number(data.quantityOnHand),
              quantityReserved: Number(data.quantityReserved),
              minStockLevel: Number(data.minStockLevel),
              warehouseLocation: data.warehouseLocation,
              imageUrl: data.imageUrl ?? '',
              isSerialized: Boolean(data.isSerialized),
              stockStatus: data.stockStatus as StockStatus,
              createdByUid: data.createdByUid,
              createdAt: tsToIso(data.createdAt),
              updatedAt: tsToIso(data.updatedAt),
            };
          }),
        );
      },
      (err) => reportError(err, 'products'),
    ),
  );

  unsubscribers.push(
    onSnapshot(
      query(collection(db, 'serial_units'), orderBy('updatedAt', 'desc'), limit(400)),
      (snap) => {
        updatePending('serial_units', snap.metadata.hasPendingWrites);
        callbacks.onSerialUnits(
          snap.docs.map((d) => {
            const data = d.data();
            return {
              id: d.id,
              serialNumber: data.serialNumber,
              productId: data.productId,
              productName: data.productName,
              modelNumber: data.modelNumber,
              powerKva: Number(data.powerKva),
              warehouseLocation: data.warehouseLocation,
              status: data.status as SerialStatus,
              purchaseCostEtb: Number(data.purchaseCostEtb),
              notes: data.notes ?? '',
              soldToCustomerName: data.soldToCustomerName ? String(data.soldToCustomerName) : undefined,
              soldByUid: data.soldByUid ? String(data.soldByUid) : undefined,
              soldByName: data.soldByName ? String(data.soldByName) : undefined,
              soldByEmail: data.soldByEmail ? String(data.soldByEmail) : undefined,
              saleInvoiceId: data.saleInvoiceId ? String(data.saleInvoiceId) : undefined,
              soldAt: data.soldAt ? String(data.soldAt) : undefined,
              supplierPurchaseOrderId: data.supplierPurchaseOrderId
                ? String(data.supplierPurchaseOrderId)
                : undefined,
              createdByUid: data.createdByUid,
              createdAt: tsToIso(data.createdAt),
              updatedAt: tsToIso(data.updatedAt),
            };
          }),
        );
      },
      (err) => reportError(err, 'serial_units'),
    ),
  );

  unsubscribers.push(
    onSnapshot(
      query(collection(db, 'stock_movements'), orderBy('createdAt', 'desc'), limit(250)),
      (snap) => {
        updatePending('stock_movements', snap.metadata.hasPendingWrites);
        callbacks.onMovements(
          snap.docs.map((d) => {
            const data = d.data();
            return {
              id: d.id,
              productId: data.productId,
              productName: data.productName,
              serialNumber: data.serialNumber ?? '',
              movementType: data.movementType as MovementType,
              quantityDelta: Number(data.quantityDelta),
              quantityAfter: Number(data.quantityAfter),
              fromLocation: data.fromLocation ?? '',
              toLocation: data.toLocation ?? '',
              reason: data.reason,
              referenceCode: data.referenceCode ?? '',
              performedByUid: data.performedByUid,
              performedByEmail: data.performedByEmail,
              createdAt: tsToIso(data.createdAt),
            };
          }),
        );
      },
      (err) => reportError(err, 'stock_movements'),
    ),
  );

  const canListAllUsers =
    currentUser.role === UserRole.SUPER_ADMIN || currentUser.role === UserRole.GENERAL_MANAGER;
  const usersQuery = canListAllUsers
    ? query(collection(db, 'users'), limit(100))
    : query(collection(db, 'users'), where('uid', '==', currentUser.uid), limit(1));

  unsubscribers.push(
    onSnapshot(
      usersQuery,
      (snap) => {
        updatePending('users', snap.metadata.hasPendingWrites);
        callbacks.onUsers(
          snap.docs.map((d) => {
            const data = d.data();
            return {
              uid: data.uid,
              email: data.email,
              displayName: data.displayName,
              role: data.role as UserRole,
              department: data.department ?? '',
              isActive: Boolean(data.isActive),
              mustChangePassword: Boolean(data.mustChangePassword),
              createdByUid: data.createdByUid,
              preferredLanguage: (data.preferredLanguage as Language) ?? 'en',
              createdAt: tsToIso(data.createdAt),
              updatedAt: tsToIso(data.updatedAt),
            };
          }),
        );
      },
      (err) => reportError(err, 'users'),
    ),
  );

  if (perms.canViewImports) {
    unsubscribers.push(
      onSnapshot(
        query(collection(db, 'suppliers'), orderBy('createdAt', 'desc'), limit(200)),
        (snap) => {
          updatePending('suppliers', snap.metadata.hasPendingWrites);
          callbacks.onSuppliers(
            snap.docs.map((d) => {
              const data = d.data();
              return {
                id: d.id,
                name: String(data.name ?? ''),
                country: String(data.country ?? ''),
                contactPerson: String(data.contactPerson ?? ''),
                phone: String(data.phone ?? ''),
                email: String(data.email ?? ''),
                currency: (data.currency as ImportCurrency) ?? 'USD',
                paymentTerms: String(data.paymentTerms ?? ''),
                totalPayableEtb: Number(data.totalPayableEtb ?? 0),
                createdByUid: String(data.createdByUid ?? ''),
                createdAt: tsToIso(data.createdAt),
                updatedAt: tsToIso(data.updatedAt),
              };
            }),
          );
        },
        (err) => reportError(err, 'suppliers'),
      ),
    );

    unsubscribers.push(
      onSnapshot(
        query(collection(db, 'import_orders'), orderBy('createdAt', 'desc'), limit(200)),
        (snap) => {
          updatePending('import_orders', snap.metadata.hasPendingWrites);
          callbacks.onImportOrders(
            snap.docs.map((d) => {
              const data = d.data();
              return {
                id: d.id,
                poNumber: String(data.poNumber ?? ''),
                supplierId: String(data.supplierId ?? ''),
                supplierName: String(data.supplierName ?? ''),
                status: (data.status as ImportOrderStatus) ?? 'Ordered',
                currency: (data.currency as ImportCurrency) ?? 'USD',
                exchangeRateToEtb: Number(data.exchangeRateToEtb ?? 1),
                freightCostEtb: Number(data.freightCostEtb ?? 0),
                customsDutyEtb: Number(data.customsDutyEtb ?? 0),
                otherCostsEtb: Number(data.otherCostsEtb ?? 0),
                items: Array.isArray(data.items) ? data.items : [],
                warehouseLocation: String(data.warehouseLocation ?? ''),
                subtotalEtb: Number(data.subtotalEtb ?? 0),
                totalLandedCostEtb: Number(data.totalLandedCostEtb ?? 0),
                paidAmountEtb: Number(data.paidAmountEtb ?? 0),
                notes: String(data.notes ?? ''),
                receivedAt: data.receivedAt ? String(data.receivedAt) : undefined,
                createdByUid: String(data.createdByUid ?? ''),
                createdByName: String(data.createdByName ?? ''),
                createdByEmail: String(data.createdByEmail ?? ''),
                createdAt: tsToIso(data.createdAt),
                updatedAt: tsToIso(data.updatedAt),
              };
            }),
          );
        },
        (err) => reportError(err, 'import_orders'),
      ),
    );
  }

  if (perms.canViewSales) {
    unsubscribers.push(
      onSnapshot(
        query(collection(db, 'customers'), orderBy('createdAt', 'desc'), limit(250)),
        (snap) => {
          updatePending('customers', snap.metadata.hasPendingWrites);
          callbacks.onCustomers(
            snap.docs.map((d) => {
              const data = d.data();
              return {
                id: d.id,
                name: String(data.name ?? ''),
                customerType: (data.customerType as CustomerType) ?? 'Corporate',
                tinNumber: String(data.tinNumber ?? ''),
                phone: String(data.phone ?? ''),
                email: String(data.email ?? ''),
                address: String(data.address ?? ''),
                totalPurchasedEtb: Number(data.totalPurchasedEtb ?? 0),
                outstandingBalanceEtb: Number(data.outstandingBalanceEtb ?? 0),
                createdByUid: String(data.createdByUid ?? ''),
                createdByName: String(data.createdByName ?? ''),
                createdAt: tsToIso(data.createdAt),
                updatedAt: tsToIso(data.updatedAt),
              };
            }),
          );
        },
        (err) => reportError(err, 'customers'),
      ),
    );

    unsubscribers.push(
      onSnapshot(
        query(collection(db, 'sales'), orderBy('createdAt', 'desc'), limit(300)),
        (snap) => {
          updatePending('sales', snap.metadata.hasPendingWrites);
          callbacks.onSales(
            snap.docs.map((d) => {
              const data = d.data();
              return {
                id: d.id,
                documentNumber: String(data.documentNumber ?? ''),
                docType: (data.docType as SaleDocType) ?? 'Invoice',
                customerId: String(data.customerId ?? ''),
                customerName: String(data.customerName ?? ''),
                customerTin: String(data.customerTin ?? ''),
                items: Array.isArray(data.items) ? data.items : [],
                subtotalEtb: Number(data.subtotalEtb ?? 0),
                taxRatePercent: Number(data.taxRatePercent ?? 0),
                taxAmountEtb: Number(data.taxAmountEtb ?? 0),
                totalAmountEtb: Number(data.totalAmountEtb ?? 0),
                paidAmountEtb: Number(data.paidAmountEtb ?? 0),
                paymentStatus: data.paymentStatus,
                paymentAccount: (data.paymentAccount as FinancialAccount) ?? 'Bank',
                soldByUid: String(data.soldByUid ?? ''),
                soldByName: String(data.soldByName ?? ''),
                soldByEmail: String(data.soldByEmail ?? ''),
                soldByRole: (data.soldByRole as UserRole) ?? UserRole.SALESPERSON,
                registeredByUid: String(data.registeredByUid ?? ''),
                registeredByName: String(data.registeredByName ?? ''),
                notes: String(data.notes ?? ''),
                createdAt: tsToIso(data.createdAt),
                updatedAt: tsToIso(data.updatedAt),
              };
            }),
          );
        },
        (err) => reportError(err, 'sales'),
      ),
    );
  }

  if (perms.canViewFinance) {
    unsubscribers.push(
      onSnapshot(
        query(collection(db, 'expenses'), orderBy('createdAt', 'desc'), limit(250)),
        (snap) => {
          updatePending('expenses', snap.metadata.hasPendingWrites);
          callbacks.onExpenses(
            snap.docs.map((d) => {
              const data = d.data();
              return {
                id: d.id,
                category: data.category as ExpenseCategory,
                description: String(data.description ?? ''),
                amountEtb: Number(data.amountEtb ?? 0),
                paymentMethod: data.paymentMethod as PaymentMethod,
                account: (data.account as FinancialAccount) ?? 'Cash',
                referenceCode: String(data.referenceCode ?? ''),
                incurredDate: String(data.incurredDate ?? ''),
                recordedByUid: String(data.recordedByUid ?? ''),
                recordedByName: String(data.recordedByName ?? ''),
                recordedByEmail: String(data.recordedByEmail ?? ''),
                createdAt: tsToIso(data.createdAt),
              };
            }),
          );
        },
        (err) => reportError(err, 'expenses'),
      ),
    );

    unsubscribers.push(
      onSnapshot(
        query(collection(db, 'ledger_entries'), orderBy('createdAt', 'desc'), limit(400)),
        (snap) => {
          updatePending('ledger_entries', snap.metadata.hasPendingWrites);
          callbacks.onLedgerEntries(
            snap.docs.map((d) => {
              const data = d.data();
              return {
                id: d.id,
                account: (data.account as FinancialAccount) ?? 'Cash',
                entryType: data.entryType === 'Outflow' ? 'Outflow' : 'Inflow',
                sourceType: data.sourceType,
                sourceId: String(data.sourceId ?? ''),
                reference: String(data.reference ?? ''),
                description: String(data.description ?? ''),
                amountEtb: Number(data.amountEtb ?? 0),
                recordedByUid: String(data.recordedByUid ?? ''),
                recordedByName: String(data.recordedByName ?? ''),
                createdAt: tsToIso(data.createdAt),
              };
            }),
          );
        },
        (err) => reportError(err, 'ledger_entries'),
      ),
    );
  }

  if (perms.canViewAuditLogs) {
    unsubscribers.push(
      onSnapshot(
        query(collection(db, 'audit_logs'), orderBy('createdAt', 'desc'), limit(150)),
        (snap) => {
          updatePending('audit_logs', snap.metadata.hasPendingWrites);
          callbacks.onAuditLogs(
            snap.docs.map((d) => {
              const data = d.data();
              return {
                id: d.id,
                actorUid: data.actorUid,
                actorEmail: data.actorEmail,
                actorRole: data.actorRole as UserRole,
                action: data.action,
                entityType: data.entityType,
                entityId: data.entityId,
                summary: data.summary,
                createdAt: tsToIso(data.createdAt),
              };
            }),
          );
        },
        (err) => reportError(err, 'audit_logs'),
      ),
    );
  }

  return () => {
    for (const unsub of unsubscribers) {
      unsub();
    }
  };
}

