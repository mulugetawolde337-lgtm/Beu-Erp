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
} from './inventoryLogic';
import {
  allocateImportLandedCosts,
  calculateSaleTotals,
  computeSalePaymentStatus,
  createDefaultFinancialSettings,
  roundEtb,
} from './phase234Logic';
import type { TranslationKey } from '../i18n/translations';
import {
  canCreateEmployeeAccount,
  canModifyTargetUser,
  generateStrongTempPassword,
  isValidOptionalCompanyEmail,
  validateEmailFormat,
  validatePasswordStrength,
} from './authSecurity';
import { getPermissionsForRole } from './serverPolicy';
import { normalizePhoneToE164 } from './supabaseAuthSecurity';
import { hashLocalPassword, verifyLocalPassword } from './localAuth';
import { buildStarterDataset } from '../data/starterCatalog';

export interface LocalUserCredential {
  salt: string;
  hash: string;
  updatedAt: string;
}

export interface LocalWorkspaceData {
  version: 1;
  activeMode: 'local' | null;
  language: Language;
  currentUserId: string;
  company?: CompanyProfile;
  products: Product[];
  serialUnits: SerialUnit[];
  movements: StockMovement[];
  users: UserProfile[];
  credentials?: Record<string, LocalUserCredential>;
  seededStarterCatalog?: boolean;
  suppliers?: Supplier[];
  importOrders?: ImportOrder[];
  customers?: Customer[];
  sales?: SaleRecord[];
  expenses?: ExpenseRecord[];
  ledgerEntries?: LedgerEntry[];
  financialSettings?: FinancialSettings;
  auditLogs: AuditLog[];
  pendingOfflineSyncCount?: number;
  lastCloudSyncAt?: string;
  updatedAt: string;
}

export function createDefaultCompanyProfile(customName?: string): CompanyProfile {
  const cleanName = (customName ?? '').trim().slice(0, 120);
  return {
    companyName: cleanName || 'BEU ERP',
    businessSubtitle: '',
    logoUrl: '',
    companyEmail: '',
    registrationNumber: '',
    phone: '',
    address: '',
    isConfigured: cleanName.length > 0,
    updatedAt: '2026-12-01T08:00:00.000Z',
  };
}

export interface LocalProductInput {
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
}

export interface LocalStockOpInput {
  product: Product;
  movementType: MovementType;
  quantity: number;
  toLocation?: string;
  reason: string;
  referenceCode?: string;
  selectedSerials: string[];
  newSerials: string[];
}

function makeId(prefix: string): string {
  return `${prefix}-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`;
}

export function mapInventoryErrorCode(error: unknown): TranslationKey {
  const msg = error instanceof Error ? error.message : String(error ?? '');
  if (msg.includes('INSUFFICIENT_AVAILABLE_STOCK')) return 'errInsufficientStock';
  if (msg.includes('INSUFFICIENT_RESERVED_STOCK')) return 'errInsufficientReserved';
  if (msg.includes('SAME_WAREHOUSE')) return 'errSameWarehouse';
  if (msg.includes('NEGATIVE_STOCK_BLOCKED')) return 'errNegativeStock';
  if (msg.includes('REASON_REQUIRED')) return 'errReasonRequired';
  if (msg.includes('DUPLICATE_IN_INPUT') || msg.includes('ALREADY_EXISTS')) {
    return 'errDuplicateSerials';
  }
  if (msg.includes('COUNT_MISMATCH') || msg.includes('EMPTY_SERIALS')) {
    return 'errSerialCountMismatch';
  }
  if (msg.includes('INVALID_FORMAT')) return 'errInvalidSerialFormat';
  if (msg.includes('permission-denied') || msg.includes('Missing or insufficient permissions')) {
    return 'errPermissionDenied';
  }
  return 'errRequiredFields';
}

export function createDefaultLocalUsers(): UserProfile[] {
  const now = '2026-12-01T08:00:00.000Z';
  return [
    {
      uid: 'local-admin',
      email: 'admin@beu-erp.local',
      displayName: 'BEU Operations Director',
      role: UserRole.SUPER_ADMIN,
      department: 'Executive Management',
      isActive: true,
      mustChangePassword: false,
      preferredLanguage: 'en',
      createdAt: now,
      updatedAt: now,
    },
    {
      uid: 'local-wh',
      email: 'warehouse@beu-erp.local',
      displayName: 'Abebe Tadesse',
      role: UserRole.WAREHOUSE_MANAGER,
      department: 'Kaliti Logistics',
      isActive: true,
      mustChangePassword: false,
      preferredLanguage: 'am',
      createdAt: now,
      updatedAt: now,
    },
  ];
}

export function applyLocalProductRegistration(
  state: Pick<LocalWorkspaceData, 'products' | 'serialUnits' | 'movements' | 'auditLogs'>,
  actor: UserProfile,
  payload: LocalProductInput,
  now = new Date().toISOString(),
): Pick<LocalWorkspaceData, 'products' | 'serialUnits' | 'movements' | 'auditLogs'> {
  const existingSet = new Set(state.serialUnits.map((u) => u.serialNumber.toUpperCase()));

  if (payload.isSerialized && payload.quantityOnHand > 0) {
    const check = validateSerialList(payload.serialNumbers, payload.quantityOnHand, existingSet);
    if (!check.valid) {
      throw new Error(check.errorCode ?? 'SERIAL_VALIDATION_FAILED');
    }
  }

  const productId = makeId('prod');
  const qty = Math.trunc(payload.quantityOnHand);
  const equipmentType = inferEquipmentType({
    equipmentType: payload.equipmentType,
    category: payload.category,
  });
  const newProduct: Product = {
    id: productId,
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
    quantityOnHand: qty,
    quantityReserved: 0,
    minStockLevel: Math.trunc(payload.minStockLevel),
    warehouseLocation: payload.warehouseLocation.trim().slice(0, 120),
    imageUrl: payload.imageUrl.trim().slice(0, 500),
    isSerialized: payload.isSerialized,
    weightKg: payload.weightKg != null ? Math.max(0, Number(payload.weightKg) || 0) : 0,
    stockStatus: computeStockStatus(qty, 0, payload.minStockLevel),
    createdByUid: actor.uid,
    createdAt: now,
    updatedAt: now,
  };

  const addedUnits: SerialUnit[] =
    payload.isSerialized && qty > 0
      ? payload.serialNumbers.map((raw) => {
          const sn = normalizeSerialNumber(raw);
          return {
            id: sn,
            serialNumber: sn,
            productId,
            productName: newProduct.name,
            modelNumber: newProduct.modelNumber,
            powerKva: newProduct.powerKva,
            warehouseLocation: newProduct.warehouseLocation,
            status: SerialStatus.IN_STOCK,
            purchaseCostEtb: newProduct.purchaseCostEtb,
            notes: 'Initial registration',
            createdByUid: actor.uid,
            createdAt: now,
            updatedAt: now,
          };
        })
      : [];

  const addedMovements: StockMovement[] =
    qty > 0
      ? [
          {
            id: makeId('mov'),
            productId,
            productName: newProduct.name,
            serialNumber: addedUnits
              .map((u) => u.serialNumber)
              .slice(0, 2)
              .join(', '),
            movementType: MovementType.RECEIVE,
            quantityDelta: qty,
            quantityAfter: qty,
            fromLocation: 'Initial Registration',
            toLocation: newProduct.warehouseLocation,
            reason: 'Opening inventory registration',
            referenceCode: `INIT-${newProduct.modelNumber.slice(0, 20)}`,
            performedByUid: actor.uid,
            performedByEmail: actor.email,
            createdAt: now,
          },
        ]
      : [];

  const addedLog: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'CREATE_PRODUCT',
    entityType: 'product',
    entityId: productId,
    summary: `Registered ${newProduct.name} (${newProduct.modelNumber}) with qty ${qty}`,
    createdAt: now,
  };

  return {
    products: [newProduct, ...state.products],
    serialUnits: [...addedUnits, ...state.serialUnits],
    movements: [...addedMovements, ...state.movements],
    auditLogs: [addedLog, ...state.auditLogs],
  };
}

export function applyLocalProductUpdate(
  state: Pick<LocalWorkspaceData, 'products' | 'serialUnits' | 'movements' | 'auditLogs'>,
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
    | 'weightKg'
  >,
  now = new Date().toISOString(),
): Pick<LocalWorkspaceData, 'products' | 'serialUnits' | 'movements' | 'auditLogs'> {
  const nextStatus = computeStockStatus(
    product.quantityOnHand,
    product.quantityReserved,
    updates.minStockLevel,
  );
  const nextEquipmentType = inferEquipmentType({
    equipmentType: updates.equipmentType ?? product.equipmentType,
    category: updates.category,
  });
  const products = state.products.map((p) =>
    p.id === product.id
      ? {
          ...p,
          ...updates,
          equipmentType: nextEquipmentType,
          stockStatus: nextStatus,
          updatedAt: now,
        }
      : p,
  );

  const serialUnits = state.serialUnits.map((u) =>
    u.productId === product.id
      ? {
          ...u,
          productName: updates.name,
          modelNumber: updates.modelNumber,
          powerKva: updates.powerKva,
          purchaseCostEtb: updates.purchaseCostEtb,
          updatedAt: now,
        }
      : u,
  );

  const auditLogs: AuditLog[] = [
    {
      id: makeId('log'),
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'UPDATE_PRODUCT',
      entityType: 'product',
      entityId: product.id,
      summary: `Updated details for ${updates.name} (${updates.modelNumber})`,
      createdAt: now,
    },
    ...state.auditLogs,
  ];

  return {
    products,
    serialUnits,
    movements: state.movements,
    auditLogs,
  };
}

export function applyLocalCompanyUpdate(
  auditLogs: AuditLog[],
  actor: UserProfile,
  input: Pick<CompanyProfile, 'companyName'> &
    Partial<
      Pick<
        CompanyProfile,
        | 'businessSubtitle'
        | 'logoUrl'
        | 'companyEmail'
        | 'registrationNumber'
        | 'phone'
        | 'address'
      >
    >,
  now = new Date().toISOString(),
): { company: CompanyProfile; auditLogs: AuditLog[] } {
  const cleanName = input.companyName.trim().slice(0, 120);
  if (cleanName.length < 2) {
    throw new Error('COMPANY_NAME_REQUIRED');
  }

  const company: CompanyProfile = {
    companyName: cleanName,
    businessSubtitle: (input.businessSubtitle ?? '').trim().slice(0, 160),
    logoUrl: (input.logoUrl ?? '').trim().slice(0, 500),
    companyEmail: (input.companyEmail ?? '').trim().slice(0, 200),
    registrationNumber: (input.registrationNumber ?? '').trim().slice(0, 60),
    phone: (input.phone ?? '').trim().slice(0, 40),
    address: (input.address ?? '').trim().slice(0, 160),
    isConfigured: true,
    updatedByUid: actor.uid,
    updatedAt: now,
  };

  const nextLogs: AuditLog[] = [
    {
      id: makeId('log'),
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: 'UPDATE_COMPANY_PROFILE',
      entityType: 'company',
      entityId: 'profile',
      summary: `Registered/updated company profile: ${company.companyName}`,
      createdAt: now,
    },
    ...auditLogs,
  ];

  return { company, auditLogs: nextLogs };
}

export function applyLocalStockOperation(
  state: Pick<LocalWorkspaceData, 'products' | 'serialUnits' | 'movements' | 'auditLogs'>,
  actor: UserProfile,
  payload: LocalStockOpInput,
  now = new Date().toISOString(),
): Pick<LocalWorkspaceData, 'products' | 'serialUnits' | 'movements' | 'auditLogs'> {
  const existingSet = new Set(state.serialUnits.map((u) => u.serialNumber.toUpperCase()));
  const liveProduct = state.products.find((p) => p.id === payload.product.id) ?? payload.product;

  const isAddingSerials =
    liveProduct.isSerialized &&
    (payload.movementType === MovementType.RECEIVE ||
      (payload.movementType === MovementType.ADJUSTMENT && payload.quantity > 0));

  if (isAddingSerials && payload.newSerials.length > 0) {
    const check = validateSerialList(payload.newSerials, Math.abs(payload.quantity), existingSet);
    if (!check.valid) {
      throw new Error(check.errorCode ?? 'SERIAL_VALIDATION_FAILED');
    }
  } else if (liveProduct.isSerialized && payload.movementType === MovementType.RECEIVE) {
    const check = validateSerialList(payload.newSerials, payload.quantity, existingSet);
    if (!check.valid) {
      throw new Error(check.errorCode ?? 'SERIAL_VALIDATION_FAILED');
    }
  }

  const calc = calculateStockOperation(liveProduct, {
    movementType: payload.movementType,
    quantity: payload.quantity,
    toLocation: payload.toLocation,
    reason: payload.reason,
  });
  if (!calc.ok) {
    throw new Error(calc.errorCode ?? 'STOCK_OPERATION_REJECTED');
  }

  const products = state.products.map((p) =>
    p.id === liveProduct.id
      ? {
          ...p,
          quantityOnHand: calc.nextQuantityOnHand,
          quantityReserved: calc.nextQuantityReserved,
          warehouseLocation: calc.nextWarehouseLocation,
          stockStatus: calc.nextStockStatus,
          updatedAt: now,
        }
      : p,
  );

  let serialUnits = state.serialUnits;
  if (liveProduct.isSerialized) {
    if (isAddingSerials && payload.newSerials.length > 0) {
      const added: SerialUnit[] = payload.newSerials.map((s) => {
        const sn = normalizeSerialNumber(s);
        return {
          id: sn,
          serialNumber: sn,
          productId: liveProduct.id,
          productName: liveProduct.name,
          modelNumber: liveProduct.modelNumber,
          powerKva: liveProduct.powerKva,
          warehouseLocation: calc.nextWarehouseLocation,
          status: SerialStatus.IN_STOCK,
          purchaseCostEtb: liveProduct.purchaseCostEtb,
          notes: payload.reason.trim().slice(0, 400),
          createdByUid: actor.uid,
          createdAt: now,
          updatedAt: now,
        };
      });
      serialUnits = [...added, ...state.serialUnits];
    } else if (payload.selectedSerials.length > 0) {
      serialUnits = state.serialUnits.map((u) => {
        if (!payload.selectedSerials.includes(u.serialNumber)) return u;
        if (payload.movementType === MovementType.TRANSFER && payload.toLocation) {
          return {
            ...u,
            warehouseLocation: payload.toLocation.trim().slice(0, 120),
            notes: payload.reason.trim().slice(0, 400),
            updatedAt: now,
          };
        }
        if (payload.movementType === MovementType.RESERVE) {
          return {
            ...u,
            status: SerialStatus.RESERVED,
            notes: payload.reason.trim().slice(0, 400),
            updatedAt: now,
          };
        }
        if (payload.movementType === MovementType.RELEASE) {
          return {
            ...u,
            status: SerialStatus.IN_STOCK,
            notes: payload.reason.trim().slice(0, 400),
            updatedAt: now,
          };
        }
        if (payload.movementType === MovementType.ADJUSTMENT && payload.quantity < 0) {
          return {
            ...u,
            status: SerialStatus.DAMAGED,
            notes: payload.reason.trim().slice(0, 400),
            updatedAt: now,
          };
        }
        return u;
      });
    }
  }

  const serialSummary = isAddingSerials
    ? payload.newSerials.map(normalizeSerialNumber).slice(0, 2).join(', ')
    : payload.selectedSerials.slice(0, 2).join(', ');

  const movements: StockMovement[] = [
    {
      id: makeId('mov'),
      productId: liveProduct.id,
      productName: liveProduct.name,
      serialNumber: serialSummary.slice(0, 80),
      movementType: payload.movementType,
      quantityDelta: calc.quantityDelta,
      quantityAfter: calc.nextQuantityOnHand,
      fromLocation: liveProduct.warehouseLocation,
      toLocation:
        payload.movementType === MovementType.TRANSFER
          ? (payload.toLocation ?? '').trim().slice(0, 120)
          : calc.nextWarehouseLocation,
      reason: payload.reason.trim().slice(0, 300),
      referenceCode: (payload.referenceCode ?? '').trim().slice(0, 80),
      performedByUid: actor.uid,
      performedByEmail: actor.email,
      createdAt: now,
    },
    ...state.movements,
  ];

  const auditLogs: AuditLog[] = [
    {
      id: makeId('log'),
      actorUid: actor.uid,
      actorEmail: actor.email,
      actorRole: actor.role,
      action: `STOCK_${payload.movementType.toUpperCase()}`,
      entityType: 'product',
      entityId: liveProduct.id,
      summary: `${payload.movementType} (${payload.quantity}) on ${liveProduct.modelNumber}: ${payload.reason.trim().slice(0, 120)}`,
      createdAt: now,
    },
    ...state.auditLogs,
  ];

  return { products, serialUnits, movements, auditLogs };
}

export function parseLocalWorkspaceBackup(jsonRaw: string): LocalWorkspaceData | null {
  try {
    const parsed = JSON.parse(jsonRaw) as Partial<LocalWorkspaceData>;
    if (
      !parsed ||
      typeof parsed !== 'object' ||
      !Array.isArray(parsed.products) ||
      !Array.isArray(parsed.serialUnits) ||
      !Array.isArray(parsed.movements) ||
      !Array.isArray(parsed.users)
    ) {
      return null;
    }

    const validProducts = parsed.products.every(
      (p) =>
        p &&
        typeof p.id === 'string' &&
        typeof p.name === 'string' &&
        typeof p.modelNumber === 'string' &&
        typeof p.quantityOnHand === 'number',
    );
    if (!validProducts) return null;

    const company: CompanyProfile =
      parsed.company && typeof parsed.company.companyName === 'string' && parsed.company.companyName.trim()
        ? {
            companyName: parsed.company.companyName.trim().slice(0, 120),
            businessSubtitle:
              typeof parsed.company.businessSubtitle === 'string'
                ? parsed.company.businessSubtitle.trim().slice(0, 160)
                : '',
            logoUrl:
              typeof parsed.company.logoUrl === 'string'
                ? parsed.company.logoUrl.trim().slice(0, 500)
                : '',
            companyEmail:
              typeof parsed.company.companyEmail === 'string'
                ? parsed.company.companyEmail.trim().slice(0, 200)
                : '',
            registrationNumber:
              typeof parsed.company.registrationNumber === 'string'
                ? parsed.company.registrationNumber.trim().slice(0, 60)
                : '',
            phone: typeof parsed.company.phone === 'string' ? parsed.company.phone.trim().slice(0, 40) : '',
            address:
              typeof parsed.company.address === 'string' ? parsed.company.address.trim().slice(0, 160) : '',
            isConfigured: Boolean(parsed.company.isConfigured ?? true),
            updatedByUid:
              typeof parsed.company.updatedByUid === 'string' ? parsed.company.updatedByUid : undefined,
            updatedAt:
              typeof parsed.company.updatedAt === 'string'
                ? parsed.company.updatedAt
                : new Date().toISOString(),
          }
        : createDefaultCompanyProfile();

    return {
      version: 1,
      activeMode: 'local',
      language: parsed.language === 'am' ? 'am' : 'en',
      currentUserId:
        typeof parsed.currentUserId === 'string' && parsed.currentUserId
          ? parsed.currentUserId
          : parsed.users[0]?.uid || 'local-admin',
      company,
      products: parsed.products,
      serialUnits: parsed.serialUnits,
      movements: parsed.movements,
      users: parsed.users,
      credentials:
        parsed.credentials && typeof parsed.credentials === 'object'
          ? parsed.credentials
          : undefined,
      seededStarterCatalog: Boolean(parsed.seededStarterCatalog),
      suppliers: Array.isArray(parsed.suppliers) ? parsed.suppliers : [],
      importOrders: Array.isArray(parsed.importOrders) ? parsed.importOrders : [],
      customers: Array.isArray(parsed.customers) ? parsed.customers : [],
      sales: Array.isArray(parsed.sales) ? parsed.sales : [],
      expenses: Array.isArray(parsed.expenses) ? parsed.expenses : [],
      ledgerEntries: Array.isArray(parsed.ledgerEntries) ? parsed.ledgerEntries : [],
      financialSettings:
        parsed.financialSettings && typeof parsed.financialSettings.vatRatePercent === 'number'
          ? parsed.financialSettings
          : createDefaultFinancialSettings(),
      auditLogs: Array.isArray(parsed.auditLogs) ? parsed.auditLogs : [],
      updatedAt: new Date().toISOString(),
    };
  } catch {
    return null;
  }
}

export interface LocalInitialSetupInput {
  companyName: string;
  companyEmail?: string;
  phone?: string;
  address?: string;
  adminDisplayName: string;
  adminEmail: string;
  adminPassword: string;
  preferredLanguage: Language;
}

export async function applyLocalInitialSetup(
  payload: LocalInitialSetupInput,
  now = new Date().toISOString(),
): Promise<{ workspace: LocalWorkspaceData; profile: UserProfile; company: CompanyProfile }> {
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
  if (cleanAdminName.length < 2) {
    throw new Error('INVALID_ADMIN_NAME');
  }
  const cleanAdminEmail = payload.adminEmail.trim().toLowerCase().slice(0, 200);
  if (!validateEmailFormat(cleanAdminEmail)) {
    throw new Error('auth/invalid-email');
  }
  if (!validatePasswordStrength(payload.adminPassword).valid) {
    throw new Error('WEAK_PASSWORD');
  }

  const adminUid = makeId('local-admin');
  const hashed = await hashLocalPassword(payload.adminPassword);

  const profile: UserProfile = {
    uid: adminUid,
    email: cleanAdminEmail,
    displayName: cleanAdminName,
    role: UserRole.SUPER_ADMIN,
    department: 'Executive Management',
    isActive: true,
    mustChangePassword: false,
    preferredLanguage: payload.preferredLanguage,
    createdAt: now,
    updatedAt: now,
  };

  const company: CompanyProfile = {
    companyName: cleanCompanyName,
    businessSubtitle: '',
    logoUrl: '',
    companyEmail: cleanCompanyEmail,
    registrationNumber: '',
    phone: cleanPhone,
    address: cleanAddress,
    isConfigured: true,
    updatedByUid: adminUid,
    updatedAt: now,
  };

  const workspace: LocalWorkspaceData = {
    version: 1,
    activeMode: 'local',
    language: payload.preferredLanguage,
    currentUserId: adminUid,
    company,
    products: [],
    serialUnits: [],
    movements: [],
    users: [profile],
    credentials: {
      [adminUid]: {
        salt: hashed.salt,
        hash: hashed.hash,
        updatedAt: now,
      },
    },
    seededStarterCatalog: false,
    suppliers: [],
    importOrders: [],
    customers: [],
    sales: [],
    expenses: [],
    ledgerEntries: [],
    financialSettings: createDefaultFinancialSettings(now),
    auditLogs: [
      {
        id: makeId('log'),
        actorUid: adminUid,
        actorEmail: cleanAdminEmail,
        actorRole: UserRole.SUPER_ADMIN,
        action: 'INITIAL_COMPANY_SETUP',
        entityType: 'company',
        entityId: 'profile',
        summary: `Initialized offline workspace for ${cleanCompanyName} and created Super Administrator ${cleanAdminEmail}`,
        createdAt: now,
      },
    ],
    pendingOfflineSyncCount: 1,
    updatedAt: now,
  };

  return { workspace, profile, company };
}

export async function authenticateLocalUser(
  workspace: LocalWorkspaceData,
  email: string,
  password: string,
): Promise<UserProfile> {
  const cleanIdentifier = email.trim().toLowerCase();
  const normalizedPhone = !cleanIdentifier.includes('@') ? normalizePhoneToE164(email) : null;
  const matched = workspace.users.find((u) => {
    const stored = u.email.trim().toLowerCase();
    return stored === cleanIdentifier || (normalizedPhone !== null && stored === normalizedPhone.toLowerCase());
  });
  if (!matched) {
    throw new Error('auth/invalid-credential');
  }

  const cred = workspace.credentials?.[matched.uid];
  if (!cred) {
    throw new Error('auth/invalid-credential');
  }

  const valid = await verifyLocalPassword(password, cred.salt, cred.hash);
  if (!valid) {
    throw new Error('auth/invalid-credential');
  }

  if (!matched.isActive) {
    throw new Error('ACCOUNT_DEACTIVATED');
  }

  return matched;
}

export interface LocalCreateEmployeeInput {
  displayName: string;
  email?: string;
  phone?: string;
  role: UserRole;
  department: string;
  setupMode: 'initial_password' | 'email_setup';
  initialPassword?: string;
}

export async function applyLocalCreateEmployee(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  payload: LocalCreateEmployeeInput,
  now = new Date().toISOString(),
): Promise<{ workspace: LocalWorkspaceData; newUid: string; temporaryPassword: string }> {
  if (!canCreateEmployeeAccount(actor.role, actor.isActive)) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanName = payload.displayName.trim().slice(0, 120);
  const cleanEmail = (payload.email ?? '').trim().toLowerCase().slice(0, 200);
  const normalizedPhone = payload.phone ? normalizePhoneToE164(payload.phone) : null;
  const cleanDept = payload.department.trim().slice(0, 80) || 'Operations';

  if (cleanName.length < 2) {
    throw new Error('INVALID_EMPLOYEE_DETAILS');
  }
  if (!cleanEmail && !normalizedPhone) {
    throw new Error('MISSING_IDENTIFIER');
  }
  if (cleanEmail && !validateEmailFormat(cleanEmail)) {
    throw new Error('INVALID_EMAIL');
  }
  if (payload.phone?.trim() && !normalizedPhone) {
    throw new Error('INVALID_EMPLOYEE_DETAILS');
  }

  const contactIdentifier = cleanEmail || normalizedPhone!;
  if (workspace.users.some((u) => u.email.trim().toLowerCase() === contactIdentifier.toLowerCase())) {
    throw new Error(cleanEmail ? 'auth/email-already-in-use' : 'PHONE_ALREADY_EXISTS');
  }

  const passwordToUse =
    payload.setupMode === 'initial_password'
      ? (payload.initialPassword ?? '')
      : generateStrongTempPassword(14);

  if (!validatePasswordStrength(passwordToUse).valid) {
    throw new Error('WEAK_PASSWORD');
  }

  const newUid = makeId('local-emp');
  const hashed = await hashLocalPassword(passwordToUse);

  const newUser: UserProfile = {
    uid: newUid,
    email: contactIdentifier,
    displayName: cleanName,
    role: payload.role,
    department: cleanDept,
    isActive: true,
    mustChangePassword: true,
    createdByUid: actor.uid,
    preferredLanguage: 'en',
    createdAt: now,
    updatedAt: now,
  };

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'CREATE_EMPLOYEE',
    entityType: 'user',
    entityId: newUid,
    summary: `Created local account for ${cleanName} (${contactIdentifier}) as ${payload.role}`,
    createdAt: now,
  };

  return {
    newUid,
    temporaryPassword: passwordToUse,
    workspace: {
      ...workspace,
      users: [...workspace.users, newUser],
      credentials: {
        ...(workspace.credentials ?? {}),
        [newUid]: {
          salt: hashed.salt,
          hash: hashed.hash,
          updatedAt: now,
        },
      },
      auditLogs: [logEntry, ...workspace.auditLogs],
      updatedAt: now,
    },
  };
}

export interface LocalSelfSignUpInput {
  displayName: string;
  email: string;
  password: string;
  preferredLanguage: Language;
}

export async function applyLocalSelfSignUp(
  workspace: LocalWorkspaceData,
  payload: LocalSelfSignUpInput,
  now = new Date().toISOString(),
): Promise<{ workspace: LocalWorkspaceData; profile: UserProfile }> {
  const cleanName = payload.displayName.trim().slice(0, 120);
  const cleanEmail = payload.email.trim().toLowerCase().slice(0, 200);

  if (cleanName.length < 2) {
    throw new Error('INVALID_SIGNUP_NAME');
  }
  if (!validateEmailFormat(cleanEmail)) {
    throw new Error('auth/invalid-email');
  }
  if (!validatePasswordStrength(payload.password).valid) {
    throw new Error('WEAK_PASSWORD');
  }
  if (workspace.users.some((u) => u.email.trim().toLowerCase() === cleanEmail)) {
    throw new Error('auth/email-already-in-use');
  }

  const newUid = makeId('local-emp');
  const hashed = await hashLocalPassword(payload.password);

  const profile: UserProfile = {
    uid: newUid,
    email: cleanEmail,
    displayName: cleanName,
    role: UserRole.WAREHOUSE_EMPLOYEE,
    department: 'Pending Approval',
    isActive: false,
    mustChangePassword: false,
    preferredLanguage: payload.preferredLanguage,
    createdAt: now,
    updatedAt: now,
  };

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: newUid,
    actorEmail: cleanEmail,
    actorRole: UserRole.WAREHOUSE_EMPLOYEE,
    action: 'SELF_SIGNUP_REQUEST',
    entityType: 'user',
    entityId: newUid,
    summary: `Pending staff registration submitted offline by ${cleanName} (${cleanEmail})`,
    createdAt: now,
  };

  return {
    profile,
    workspace: {
      ...workspace,
      users: [...workspace.users, profile],
      credentials: {
        ...(workspace.credentials ?? {}),
        [newUid]: {
          salt: hashed.salt,
          hash: hashed.hash,
          updatedAt: now,
        },
      },
      auditLogs: [logEntry, ...workspace.auditLogs],
      pendingOfflineSyncCount: (workspace.pendingOfflineSyncCount ?? 0) + 1,
      updatedAt: now,
    },
  };
}

export function applyLocalUpdateEmployee(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  targetUser: UserProfile,
  role: UserRole,
  department: string,
  isActive: boolean,
  now = new Date().toISOString(),
): LocalWorkspaceData {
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

  const cleanDept = department.trim().slice(0, 80);
  const auditAction =
    isActive !== targetUser.isActive
      ? isActive
        ? 'ACTIVATE_USER'
        : 'DEACTIVATE_USER'
      : 'UPDATE_USER_ROLE';

  const users = workspace.users.map((u) =>
    u.uid === targetUser.uid
      ? {
          ...u,
          role,
          department: cleanDept,
          isActive,
          updatedAt: now,
        }
      : u,
  );

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: auditAction,
    entityType: 'user',
    entityId: targetUser.uid,
    summary: `${targetUser.email}: role ${role}, status ${isActive ? 'Active' : 'Deactivated'}`,
    createdAt: now,
  };

  return {
    ...workspace,
    users,
    auditLogs: [logEntry, ...workspace.auditLogs],
    updatedAt: now,
  };
}

export async function applyLocalPasswordChange(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  newPassword: string,
  now = new Date().toISOString(),
): Promise<LocalWorkspaceData> {
  if (!validatePasswordStrength(newPassword).valid) {
    throw new Error('WEAK_PASSWORD');
  }
  const hashed = await hashLocalPassword(newPassword);

  const users = workspace.users.map((u) =>
    u.uid === actor.uid
      ? {
          ...u,
          mustChangePassword: false,
          updatedAt: now,
        }
      : u,
  );

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'PASSWORD_UPDATED',
    entityType: 'user',
    entityId: actor.uid,
    summary: `User ${actor.email} updated account password locally`,
    createdAt: now,
  };

  return {
    ...workspace,
    users,
    credentials: {
      ...(workspace.credentials ?? {}),
      [actor.uid]: {
        salt: hashed.salt,
        hash: hashed.hash,
        updatedAt: now,
      },
    },
    auditLogs: [logEntry, ...workspace.auditLogs],
    updatedAt: now,
  };
}

export async function applyLocalResetEmployeeAccess(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  targetUser: UserProfile,
  providedTempPassword?: string,
  now = new Date().toISOString(),
): Promise<{ workspace: LocalWorkspaceData; temporaryPassword: string }> {
  if (!canCreateEmployeeAccount(actor.role, actor.isActive)) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const tempPassword = providedTempPassword || generateStrongTempPassword(14);
  const hashed = await hashLocalPassword(tempPassword);

  const users = workspace.users.map((u) =>
    u.uid === targetUser.uid
      ? {
          ...u,
          mustChangePassword: true,
          updatedAt: now,
        }
      : u,
  );

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'RESET_EMPLOYEE_ACCESS',
    entityType: 'user',
    entityId: targetUser.uid,
    summary: `Generated temporary offline password for ${targetUser.email}`,
    createdAt: now,
  };

  return {
    temporaryPassword: tempPassword,
    workspace: {
      ...workspace,
      users,
      credentials: {
        ...(workspace.credentials ?? {}),
        [targetUser.uid]: {
          salt: hashed.salt,
          hash: hashed.hash,
          updatedAt: now,
        },
      },
      auditLogs: [logEntry, ...workspace.auditLogs],
      updatedAt: now,
    },
  };
}

export function applyLocalSeedStarterCatalog(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  now = new Date().toISOString(),
): { workspace: LocalWorkspaceData; seeded: boolean } {
  if (workspace.seededStarterCatalog) {
    return { workspace, seeded: false };
  }

  const starter = buildStarterDataset(actor.uid, actor.email);
  const existingProductIds = new Set(workspace.products.map((p) => p.id));
  const existingSerials = new Set(workspace.serialUnits.map((u) => u.serialNumber.toUpperCase()));
  const existingMovements = new Set(workspace.movements.map((m) => m.id));

  const newProducts = starter.products.filter((p) => !existingProductIds.has(p.id));
  const newSerials = starter.serialUnits.filter(
    (u) => !existingSerials.has(u.serialNumber.toUpperCase()),
  );
  const newMovements = starter.movements.filter((m) => !existingMovements.has(m.id));

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'LOAD_STARTER_CATALOG',
    entityType: 'system',
    entityId: 'seed_v1',
    summary: 'Loaded 8 starter generator and water pump models locally',
    createdAt: now,
  };

  return {
    seeded: true,
    workspace: {
      ...workspace,
      seededStarterCatalog: true,
      products: [...workspace.products, ...newProducts],
      serialUnits: [...workspace.serialUnits, ...newSerials],
      movements: [...newMovements, ...workspace.movements],
      auditLogs: [logEntry, ...workspace.auditLogs],
      updatedAt: now,
    },
  };
}

function shiftIsoTimestamp(baseIso: string, offsetDays: number): string {
  const baseMs = Date.parse(baseIso);
  const d = new Date(Number.isFinite(baseMs) ? baseMs : Date.now());
  d.setUTCDate(d.getUTCDate() + offsetDays);
  return d.toISOString();
}

function shiftIsoToPreviousMonthDay(baseIso: string, preferredDay: number): string {
  const baseMs = Date.parse(baseIso);
  const now = new Date(Number.isFinite(baseMs) ? baseMs : Date.now());
  const y = now.getUTCFullYear();
  const m = now.getUTCMonth();
  const todayDay = now.getUTCDate();
  const lastDayPrev = new Date(Date.UTC(y, m, 0)).getUTCDate();
  const day = Math.max(1, Math.min(preferredDay, Math.min(todayDay, lastDayPrev)));
  return new Date(Date.UTC(y, m - 1, day, 10, 0, 0)).toISOString();
}

function shiftIsoToCurrentMonthDay(baseIso: string, offsetDaysFallback: number): string {
  const baseMs = Date.parse(baseIso);
  const now = new Date(Number.isFinite(baseMs) ? baseMs : Date.now());
  const candidate = new Date(now.getTime() + offsetDaysFallback * 86_400_000);
  if (
    candidate.getUTCFullYear() === now.getUTCFullYear() &&
    candidate.getUTCMonth() === now.getUTCMonth()
  ) {
    return candidate.toISOString();
  }
  return new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), 1, 9, 30, 0)).toISOString();
}

/**
 * Seeds a complete active-company dataset in Local/Offline mode so Owner Dashboard KPIs,
 * multi-period profit & loss comparisons, overdue receivables, discount approvals, low-stock
 * alerts, imports, expenses, and "Who did what" activity work out of the box offline.
 */
export function applyLocalSeedSampleCompany(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  now = new Date().toISOString(),
): { workspace: LocalWorkspaceData; seeded: boolean } {
  const hasFinalizedSales = (workspace.sales ?? []).some(
    (s) => s.status === 'finalized' || s.status === 'credited',
  );
  const hasReceivedImportOrders = (workspace.importOrders ?? []).some(
    (po) => po.status !== 'Ordered',
  );
  if (hasFinalizedSales || hasReceivedImportOrders) {
    return { workspace, seeded: false };
  }

  let next = applyLocalSeedStarterCatalog(workspace, actor, now).workspace;

  // Ensure every starter model & base serial exists even if workspace.seededStarterCatalog was previously set
  const starterBaseline = buildStarterDataset(actor.uid, actor.email);
  const existingModels = new Set(next.products.map((p) => p.modelNumber));
  const missingStarterProducts = starterBaseline.products.filter(
    (p) => !existingModels.has(p.modelNumber),
  );
  if (missingStarterProducts.length > 0) {
    const existingSerialSet = new Set(next.serialUnits.map((u) => u.serialNumber.toUpperCase()));
    const missingIds = new Set(missingStarterProducts.map((p) => p.id));
    const missingStarterSerials = starterBaseline.serialUnits.filter(
      (u) => missingIds.has(u.productId) && !existingSerialSet.has(u.serialNumber.toUpperCase()),
    );
    next = {
      ...next,
      products: [...next.products, ...missingStarterProducts],
      serialUnits: [...next.serialUnits, ...missingStarterSerials],
    };
  }

  // Ensure every product has ample serials / starting context cleanly via existing helpers
  const todayTs = now;
  const minus1Ts = shiftIsoToCurrentMonthDay(now, -1);
  const minus2Ts = shiftIsoToCurrentMonthDay(now, -2);
  const minus3Ts = shiftIsoToCurrentMonthDay(now, -3);
  const minus4Ts = shiftIsoToCurrentMonthDay(now, -4);
  const minus10Ts = shiftIsoTimestamp(now, -10);
  const overdueTs = shiftIsoTimestamp(now, -38);
  const prevMonthDay1 = shiftIsoToPreviousMonthDay(now, 1);
  const prevMonthDay2 = shiftIsoToPreviousMonthDay(now, 2);
  const prevMonthDay3 = shiftIsoToPreviousMonthDay(now, 3);

  // Add a virtual salesperson attribution actor in audit/sales if none exists
  const salesUser =
    next.users.find((u) => u.role === UserRole.SALESPERSON && u.isActive) ??
    ({
      uid: 'local-sales-hanna',
      email: 'hanna@beu-erp.local',
      displayName: 'Hanna Tesfaye',
      role: UserRole.SALESPERSON,
      department: 'Commercial Sales',
      isActive: true,
      mustChangePassword: false,
      preferredLanguage: 'am',
      createdAt: minus10Ts,
      updatedAt: minus10Ts,
    } as UserProfile);

  // 1. Suppliers
  next = applyLocalCreateSupplier(
    next,
    actor,
    {
      name: 'Perkins Power Systems UK Ltd',
      country: 'United Kingdom',
      contactPerson: 'Arthur Pendelton',
      phone: '+442079460192',
      email: 'exports@perkinspower-demo.co.uk',
      currency: 'USD',
      paymentTerms: 'LC 90 Days / 30% Margin',
    },
    minus10Ts,
  );
  next = applyLocalCreateSupplier(
    next,
    actor,
    {
      name: 'Pedrollo & Yanmar Fluid Group',
      country: 'Italy',
      contactPerson: 'Marco Bellini',
      phone: '+390456136311',
      email: 'orders@pedrollofluid-demo.it',
      currency: 'EUR',
      paymentTerms: 'CAD / TT 30 Days',
    },
    minus10Ts,
  );
  next = applyLocalCreateSupplier(
    next,
    actor,
    {
      name: 'Grundfos Solar Water Solutions',
      country: 'Germany',
      contactPerson: 'Helena Weber',
      phone: '+4921192960',
      email: 'africa-desk@grundfos-demo.de',
      currency: 'EUR',
      paymentTerms: 'Wire Transfer 30 Days',
    },
    minus10Ts,
  );

  const supPerkins = (next.suppliers ?? []).find((s) => s.name.includes('Perkins'))!;
  const supPedrollo = (next.suppliers ?? []).find((s) => s.name.includes('Pedrollo'))!;
  const supGrundfos = (next.suppliers ?? []).find((s) => s.name.includes('Grundfos'))!;

  const p250 = next.products.find((p) => p.modelNumber === 'BEU-P250S')!;
  const p100 = next.products.find((p) => p.modelNumber === 'BEU-S100SC')!;
  const p30 = next.products.find((p) => p.modelNumber === 'BEU-V30E')!;
  const p15 = next.products.find((p) => p.modelNumber === 'BEU-FP15')!;
  const p60 = next.products.find((p) => p.modelNumber === 'BEU-DG60H')!;
  const pWP30 = next.products.find((p) => p.modelNumber === 'BEU-WP30D')!;
  const pWSP75 = next.products.find((p) => p.modelNumber === 'BEU-WSP75')!;

  // 2. Import Orders (1 Received, 1 Customs Clearance, 1 Ordered)
  next = applyLocalCreateImportOrder(
    next,
    actor,
    {
      supplierId: supPerkins.id,
      currency: 'USD',
      exchangeRateToEtb: 122.5,
      freightCostEtb: 420000,
      customsDutyEtb: 680000,
      otherCostsEtb: 195000,
      warehouseLocation: 'Addis Ababa Main Hub (Kaliti)',
      notes: 'Q4 Core Power & Irrigation Import Shipment',
      items: [
        { productId: p250.id, quantity: 2, unitForeignCost: 35500 },
        { productId: pWP30.id, quantity: 2, unitForeignCost: 4800 },
      ],
    },
    minus10Ts,
  );
  const po1 = (next.importOrders ?? [])[0];
  next = applyLocalReceiveImportOrder(
    next,
    actor,
    po1.id,
    {
      [p250.id]: ['SN-BEU-250-101', 'SN-BEU-250-102'],
      [pWP30.id]: ['SN-BEU-WP30-101', 'SN-BEU-WP30-102'],
    },
    minus10Ts,
  );
  next = applyLocalRecordImportPayment(
    next,
    actor,
    po1.id,
    3800000,
    'Bank',
    'CBE-FX-TT-101',
    minus3Ts,
  );

  next = applyLocalCreateImportOrder(
    next,
    actor,
    {
      supplierId: supPedrollo.id,
      currency: 'EUR',
      exchangeRateToEtb: 131.0,
      freightCostEtb: 210000,
      customsDutyEtb: 340000,
      otherCostsEtb: 95000,
      warehouseLocation: 'Bole Showroom & Staging',
      notes: '30 kVA Enclosed & Portable Replenishment (At Modjo Customs)',
      items: [
        { productId: p30.id, quantity: 2, unitForeignCost: 5900 },
        { productId: p15.id, quantity: 3, unitForeignCost: 2800 },
      ],
    },
    minus4Ts,
  );
  const po2 = (next.importOrders ?? [])[0];
  next = applyLocalAdvanceImportStatus(next, actor, po2.id, 'Customs Clearance', minus2Ts);

  next = applyLocalCreateImportOrder(
    next,
    actor,
    {
      supplierId: supGrundfos.id,
      currency: 'EUR',
      exchangeRateToEtb: 132.5,
      freightCostEtb: 185000,
      customsDutyEtb: 240000,
      otherCostsEtb: 45000,
      warehouseLocation: 'Hawassa Regional Warehouse',
      notes: '60 kVA Hybrid Standby & Solar Borehole Order',
      items: [
        { productId: p60.id, quantity: 3, unitForeignCost: 10900 },
        { productId: pWSP75.id, quantity: 4, unitForeignCost: 3450 },
      ],
    },
    minus1Ts,
  );

  // Add serials for p30, p15, pWSP75 so invoices can lock serials cleanly
  const extraSerials: SerialUnit[] = [
    {
      id: 'SN-BEU-V30-001',
      serialNumber: 'SN-BEU-V30-001',
      productId: p30.id,
      productName: p30.name,
      modelNumber: p30.modelNumber,
      powerKva: p30.powerKva,
      warehouseLocation: p30.warehouseLocation,
      status: SerialStatus.IN_STOCK,
      purchaseCostEtb: p30.purchaseCostEtb,
      notes: 'Bole floor stock',
      createdByUid: actor.uid,
      createdAt: minus10Ts,
      updatedAt: minus10Ts,
    },
    {
      id: 'SN-BEU-V30-002',
      serialNumber: 'SN-BEU-V30-002',
      productId: p30.id,
      productName: p30.name,
      modelNumber: p30.modelNumber,
      powerKva: p30.powerKva,
      warehouseLocation: p30.warehouseLocation,
      status: SerialStatus.IN_STOCK,
      purchaseCostEtb: p30.purchaseCostEtb,
      notes: 'Bole floor stock',
      createdByUid: actor.uid,
      createdAt: minus10Ts,
      updatedAt: minus10Ts,
    },
    {
      id: 'SN-BEU-15-001',
      serialNumber: 'SN-BEU-15-001',
      productId: p15.id,
      productName: p15.name,
      modelNumber: p15.modelNumber,
      powerKva: p15.powerKva,
      warehouseLocation: p15.warehouseLocation,
      status: SerialStatus.IN_STOCK,
      purchaseCostEtb: p15.purchaseCostEtb,
      notes: 'Adama depot unit 1',
      createdByUid: actor.uid,
      createdAt: minus10Ts,
      updatedAt: minus10Ts,
    },
    {
      id: 'SN-BEU-15-002',
      serialNumber: 'SN-BEU-15-002',
      productId: p15.id,
      productName: p15.name,
      modelNumber: p15.modelNumber,
      powerKva: p15.powerKva,
      warehouseLocation: p15.warehouseLocation,
      status: SerialStatus.IN_STOCK,
      purchaseCostEtb: p15.purchaseCostEtb,
      notes: 'Adama depot unit 2',
      createdByUid: actor.uid,
      createdAt: minus10Ts,
      updatedAt: minus10Ts,
    },
    {
      id: 'SN-BEU-WSP75-002',
      serialNumber: 'SN-BEU-WSP75-002',
      productId: pWSP75.id,
      productName: pWSP75.name,
      modelNumber: pWSP75.modelNumber,
      powerKva: pWSP75.powerKva,
      warehouseLocation: pWSP75.warehouseLocation,
      status: SerialStatus.IN_STOCK,
      purchaseCostEtb: pWSP75.purchaseCostEtb,
      notes: 'Includes MPPT inverter',
      createdByUid: actor.uid,
      createdAt: minus10Ts,
      updatedAt: minus10Ts,
    },
  ];
  next = {
    ...next,
    serialUnits: [...next.serialUnits, ...extraSerials],
  };

  // 3. Customers
  const c1Res = applyLocalCreateCustomer(
    next,
    actor,
    {
      name: 'St. Paul Millennium Hospital Expansion',
      customerType: 'Government',
      tinNumber: '0041928374',
      phone: '+251112750125',
      email: 'procurement@stpaul-demo.gov.et',
      address: 'Gulele Sub-City, Addis Ababa',
    },
    minus10Ts,
  );
  next = c1Res.workspace;
  const custHospital = c1Res.customer;

  const c2Res = applyLocalCreateCustomer(
    next,
    actor,
    {
      name: 'Awash Valley Agro-Industrial PLC',
      customerType: 'Corporate',
      tinNumber: '0058391024',
      phone: '+251221114890',
      email: 'engineering@awashagro-demo.et',
      address: 'Adama Industrial Zone, Oromia',
    },
    minus10Ts,
  );
  next = c2Res.workspace;
  const custAwash = c2Res.customer;

  const c3Res = applyLocalCreateCustomer(
    next,
    actor,
    {
      name: 'Addis Grand Hotel & Convention Center',
      customerType: 'Corporate',
      tinNumber: '0031948572',
      phone: '+251115519900',
      email: 'facilities@addisgrand-demo.et',
      address: 'Kazanchis, Kirkos, Addis Ababa',
    },
    minus10Ts,
  );
  next = c3Res.workspace;
  const custHotel = c3Res.customer;

  const c4Res = applyLocalCreateCustomer(
    next,
    actor,
    {
      name: 'Oromia Rural Water Supply Bureau',
      customerType: 'Government',
      tinNumber: '0069201843',
      phone: '+251114402218',
      email: 'supply@oromiawater-demo.gov.et',
      address: 'Bishoftu Road, Finfinne',
    },
    overdueTs,
  );
  next = c4Res.workspace;
  const custOromia = c4Res.customer;

  const c5Res = applyLocalCreateCustomer(
    next,
    actor,
    {
      name: 'Habesha Construction & Logistics SC',
      customerType: 'Corporate',
      tinNumber: '0077412905',
      phone: '+251911648210',
      email: 'tenders@habeshabuild-demo.et',
      address: 'Kaliti Ring Road, Addis Ababa',
    },
    minus4Ts,
  );
  next = c5Res.workspace;
  const custHabesha = c5Res.customer;

  // 4. Sales across Overdue (Previous Month), Current Month/Week, and Today
  // Inv #1: Overdue prior-month invoice (Oromia Water Bureau -> Unpaid >30 days! Triggers Overdue Receivables!)
  const sOverdueRes = applyLocalCreateSale(
    next,
    actor,
    {
      docType: 'Invoice',
      customerId: custOromia.id,
      applyTax: true,
      initialPaidEtb: 0,
      paymentAccount: 'Bank',
      notes: 'Borehole pump supply batch #ORW-08 (Overdue Net 30)',
      items: [
        {
          productId: pWP30.id,
          quantity: 1,
          unitPriceEtb: pWP30.sellingPriceEtb,
          serialNumbers: ['SN-BEU-WP30-101'],
        },
      ],
    },
    overdueTs,
  );
  next = {
    ...sOverdueRes.workspace,
    sales: (sOverdueRes.workspace.sales ?? []).map((s) =>
      s.id === sOverdueRes.sale.id
        ? { ...s, status: 'finalized' as const, finalizedAt: overdueTs }
        : s,
    ),
  };

  // Inv #2: Earlier this week/month — Addis Grand Hotel (1x 100 kVA Canopy, 60% Partial Bank Paid)
  const sHotelRes = applyLocalCreateSale(
    next,
    actor,
    {
      docType: 'Invoice',
      customerId: custHotel.id,
      applyTax: true,
      initialPaidEtb: 1849200,
      paymentAccount: 'Bank',
      notes: 'Annex wing silent standby set (60% deposit, 40% Net 30)',
      items: [
        {
          productId: p100.id,
          quantity: 1,
          unitPriceEtb: p100.sellingPriceEtb,
          serialNumbers: ['SN-BEU-100-001'],
        },
      ],
    },
    minus2Ts,
  );
  next = {
    ...sHotelRes.workspace,
    sales: (sHotelRes.workspace.sales ?? []).map((s) =>
      s.id === sHotelRes.sale.id
        ? {
            ...s,
            status: 'finalized' as const,
            finalizedAt: minus2Ts,
            soldByUid: salesUser.uid,
            soldByName: salesUser.displayName,
            soldByEmail: salesUser.email,
            soldByRole: salesUser.role,
          }
        : s,
    ),
  };

  // Inv #3: Yesterday — Awash Agro (1x Solar Borehole Pump, 100% Bank Paid)
  const sAwashRes = applyLocalCreateSale(
    next,
    actor,
    {
      docType: 'Invoice',
      customerId: custAwash.id,
      applyTax: true,
      initialPaidEtb: 759000,
      paymentAccount: 'Bank',
      notes: 'Drip irrigation solar pump installation',
      items: [
        {
          productId: pWSP75.id,
          quantity: 1,
          unitPriceEtb: pWSP75.sellingPriceEtb,
          serialNumbers: ['SN-BEU-WSP75-001'],
        },
      ],
    },
    minus1Ts,
  );
  next = {
    ...sAwashRes.workspace,
    sales: (sAwashRes.workspace.sales ?? []).map((s) =>
      s.id === sAwashRes.sale.id
        ? { ...s, status: 'finalized' as const, finalizedAt: minus1Ts }
        : s,
    ),
  };

  // Inv #4: Today — St. Paul Hospital (1x 250 kVA Silent Diesel, 100% Bank Paid)
  const sHospRes = applyLocalCreateSale(
    next,
    actor,
    {
      docType: 'Invoice',
      customerId: custHospital.id,
      applyTax: true,
      initialPaidEtb: 6842500,
      paymentAccount: 'Bank',
      notes: 'ICU emergency standby unit & ATS commissioning',
      items: [
        {
          productId: p250.id,
          quantity: 1,
          unitPriceEtb: p250.sellingPriceEtb,
          serialNumbers: ['SN-BEU-250-101'],
        },
      ],
    },
    todayTs,
  );
  next = {
    ...sHospRes.workspace,
    sales: (sHospRes.workspace.sales ?? []).map((s) =>
      s.id === sHospRes.sale.id
        ? {
            ...s,
            status: 'finalized' as const,
            finalizedAt: todayTs,
            soldByUid: salesUser.uid,
            soldByName: salesUser.displayName,
            soldByEmail: salesUser.email,
            soldByRole: salesUser.role,
          }
        : s,
    ),
  };

  // Inv #5: Today — Cash Counter Sale (1x 15 kVA Portable, 100% Cash Paid)
  const sCashRes = applyLocalCreateSale(
    next,
    actor,
    {
      docType: 'Invoice',
      customerId: custHabesha.id,
      applyTax: true,
      initialPaidEtb: 626750,
      paymentAccount: 'Cash',
      notes: 'Site dewatering & welding power unit — Cash counter',
      items: [
        {
          productId: p15.id,
          quantity: 1,
          unitPriceEtb: p15.sellingPriceEtb,
          serialNumbers: ['SN-BEU-15-001'],
        },
      ],
    },
    todayTs,
  );
  next = {
    ...sCashRes.workspace,
    sales: (sCashRes.workspace.sales ?? []).map((s) =>
      s.id === sCashRes.sale.id
        ? { ...s, status: 'finalized' as const, finalizedAt: todayTs }
        : s,
    ),
  };

  // Inv #6 (Credited / Returned Sale — excluded from net sales, visible as returned in Sales view)
  const creditedSaleRecord: SaleRecord = {
    id: makeId('inv-cn'),
    documentNumber: `INV-${new Date(todayTs).getUTCFullYear()}-0998`,
    docType: 'Invoice',
    status: 'credited',
    creditNoteNumber: `CN-${new Date(todayTs).getUTCFullYear()}-0001`,
    customerId: custHabesha.id,
    customerName: custHabesha.name,
    customerTin: custHabesha.tinNumber,
    items: [
      {
        productId: p30.id,
        productName: p30.name,
        modelNumber: p30.modelNumber,
        quantity: 1,
        unitPriceEtb: p30.sellingPriceEtb,
        unitCostEtb: p30.purchaseCostEtb,
        serialNumbers: ['SN-BEU-V30-001'],
        lineTotalEtb: p30.sellingPriceEtb,
      },
    ],
    subtotalEtb: p30.sellingPriceEtb,
    discountPercent: 0,
    taxRatePercent: 15,
    taxAmountEtb: roundEtb(p30.sellingPriceEtb * 0.15),
    totalAmountEtb: roundEtb(p30.sellingPriceEtb * 1.15),
    paidAmountEtb: 0,
    paymentStatus: 'Credited',
    paymentAccount: 'Bank',
    soldByUid: salesUser.uid,
    soldByName: salesUser.displayName,
    soldByEmail: salesUser.email,
    soldByRole: salesUser.role,
    registeredByUid: actor.uid,
    registeredByName: actor.displayName,
    notes: 'Credit Note issued — customer upgraded capacity to 100 kVA canopy',
    finalizedAt: minus1Ts,
    createdAt: minus1Ts,
    updatedAt: todayTs,
  };

  // Draft #7 awaiting Manager Discount Approval (>5% discount) -> Triggers "Discounts waiting for approval"!
  const pendingDiscountDraft: SaleRecord = {
    id: makeId('draft-disc'),
    documentNumber: `DRF-${new Date(todayTs).getUTCFullYear()}-0014`,
    docType: 'Invoice',
    status: 'draft',
    customerId: custAwash.id,
    customerName: custAwash.name,
    customerTin: custAwash.tinNumber,
    items: [
      {
        productId: pWSP75.id,
        productName: pWSP75.name,
        modelNumber: pWSP75.modelNumber,
        quantity: 2,
        unitPriceEtb: pWSP75.sellingPriceEtb,
        unitCostEtb: pWSP75.purchaseCostEtb,
        serialNumbers: [],
        lineTotalEtb: roundEtb(pWSP75.sellingPriceEtb * 2),
      },
    ],
    subtotalEtb: roundEtb(pWSP75.sellingPriceEtb * 2),
    discountPercent: 8.5,
    taxRatePercent: 15,
    taxAmountEtb: roundEtb(pWSP75.sellingPriceEtb * 2 * 0.915 * 0.15),
    totalAmountEtb: roundEtb(pWSP75.sellingPriceEtb * 2 * 0.915 * 1.15),
    paidAmountEtb: 0,
    paymentStatus: 'Draft',
    paymentAccount: 'Bank',
    soldByUid: salesUser.uid,
    soldByName: salesUser.displayName,
    soldByEmail: salesUser.email,
    soldByRole: salesUser.role,
    registeredByUid: salesUser.uid,
    registeredByName: salesUser.displayName,
    notes: 'Agricultural cooperative seasonal order requesting 8.5% volume discount',
    createdAt: todayTs,
    updatedAt: todayTs,
  };

  // Active Quotation
  const qtRes = applyLocalCreateSale(
    next,
    actor,
    {
      docType: 'Quotation',
      customerId: custHabesha.id,
      applyTax: true,
      initialPaidEtb: 0,
      paymentAccount: 'Bank',
      notes: '7-day Proforma Quotation for Kaliti Asphalt Plant',
      items: [
        {
          productId: p250.id,
          quantity: 1,
          unitPriceEtb: p250.sellingPriceEtb,
          serialNumbers: [],
        },
      ],
    },
    todayTs,
  );
  next = {
    ...qtRes.workspace,
    sales: [creditedSaleRecord, pendingDiscountDraft, ...(qtRes.workspace.sales ?? [])],
  };

  // 5. Operating Expenses across Previous Month (showing Loss period!) + Current Week/Today
  const sampleExpenses: LocalExpenseInput[] = [
    // Previous Month heavy costs -> Previous Month shows Net Loss (-430,000 ETB)!
    {
      category: 'Warehouse Rent',
      description: 'Prior Month Kaliti & Bole Showroom Facilities Lease',
      amountEtb: 145000,
      paymentMethod: 'Bank Transfer',
      account: 'Bank',
      referenceCode: 'EXP-PM-RENT',
      incurredDate: prevMonthDay1.slice(0, 10),
    },
    {
      category: 'Staff Salaries',
      description: 'Prior Month Engineering & Operations Staff Payroll',
      amountEtb: 285000,
      paymentMethod: 'Bank Transfer',
      account: 'Bank',
      referenceCode: 'EXP-PM-PAY',
      incurredDate: prevMonthDay2.slice(0, 10),
    },
    {
      category: 'Customs & Clearing',
      description: 'Prior Month Port Storage & Djibouti Customs Demurrage',
      amountEtb: 180000,
      paymentMethod: 'Bank Transfer',
      account: 'Bank',
      referenceCode: 'EXP-PM-CLR',
      incurredDate: prevMonthDay3.slice(0, 10),
    },
    // Current Week / Current Month daily expenses (creates red Loss days on trend chart!)
    {
      category: 'Warehouse Rent',
      description: 'Kaliti Main Warehouse & Service Bay Monthly Lease',
      amountEtb: 145000,
      paymentMethod: 'Bank Transfer',
      account: 'Bank',
      referenceCode: 'EXP-RENT-041',
      incurredDate: minus4Ts.slice(0, 10),
    },
    {
      category: 'Staff Salaries',
      description: 'Field Engineering, Warehouse & Sales Staff Payroll',
      amountEtb: 285000,
      paymentMethod: 'Bank Transfer',
      account: 'Bank',
      referenceCode: 'EXP-PAY-042',
      incurredDate: minus3Ts.slice(0, 10),
    },
    {
      category: 'Fuel & Logistics',
      description: 'Lowbed Crane Haulage & Regional Site Delivery Fuel',
      amountEtb: 68500,
      paymentMethod: 'Bank Transfer',
      account: 'Bank',
      referenceCode: 'EXP-TRN-043',
      incurredDate: minus2Ts.slice(0, 10),
    },
    {
      category: 'Marketing',
      description: 'Addis Construction & Energy Trade Expo Booth',
      amountEtb: 34000,
      paymentMethod: 'Bank Transfer',
      account: 'Bank',
      referenceCode: 'EXP-MKT-044',
      incurredDate: minus1Ts.slice(0, 10),
    },
    {
      category: 'Utilities',
      description: 'Bole Showroom Electricity, Fiber & Load-Bank Diesel',
      amountEtb: 19400,
      paymentMethod: 'Cash',
      account: 'Cash',
      referenceCode: 'EXP-UTL-045',
      incurredDate: todayTs.slice(0, 10),
    },
  ];

  for (const exp of sampleExpenses) {
    next = applyLocalCreateExpense(next, actor, exp, `${exp.incurredDate}T12:00:00.000Z`);
  }

  const summaryLog: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'SALE_FINALIZED',
    entityType: 'system',
    entityId: 'sample_company_v1',
    summary: 'Loaded full active sample company dataset (sales, imports, expenses & P&L)',
    createdAt: todayTs,
  };

  return {
    seeded: true,
    workspace: {
      ...next,
      auditLogs: [summaryLog, ...next.auditLogs],
      updatedAt: todayTs,
    },
  };
}

// ============================================================================
// Phase 2: Suppliers & Imports with Landed Cost Allocation
// ============================================================================

export interface LocalSupplierInput {
  name: string;
  country: string;
  contactPerson: string;
  phone: string;
  email: string;
  currency: ImportCurrency;
  paymentTerms: string;
}

export function applyLocalCreateSupplier(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  input: LocalSupplierInput,
  now = new Date().toISOString(),
): LocalWorkspaceData {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageImports) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanName = input.name.trim().slice(0, 120);
  if (cleanName.length < 2) {
    throw new Error('SUPPLIER_NAME_REQUIRED');
  }
  const supplier: Supplier = {
    id: makeId('sup'),
    name: cleanName,
    country: input.country.trim().slice(0, 80) || 'International',
    contactPerson: input.contactPerson.trim().slice(0, 120),
    phone: input.phone.trim().slice(0, 40),
    email: input.email.trim().toLowerCase().slice(0, 200),
    currency: input.currency,
    paymentTerms: input.paymentTerms.trim().slice(0, 120) || 'LC / Wire Transfer',
    totalPayableEtb: 0,
    createdByUid: actor.uid,
    createdAt: now,
    updatedAt: now,
  };

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'CREATE_SUPPLIER',
    entityType: 'supplier',
    entityId: supplier.id,
    summary: `Registered supplier ${supplier.name} (${supplier.country})`,
    createdAt: now,
  };

  return {
    ...workspace,
    suppliers: [supplier, ...(workspace.suppliers ?? [])],
    auditLogs: [logEntry, ...workspace.auditLogs],
    updatedAt: now,
  };
}

export interface LocalImportOrderInput {
  supplierId: string;
  currency: ImportCurrency;
  exchangeRateToEtb: number;
  freightCostEtb: number;
  customsDutyEtb: number;
  otherCostsEtb: number;
  warehouseLocation: string;
  notes?: string;
  items: Array<{
    productId: string;
    quantity: number;
    unitForeignCost: number;
  }>;
}

export function applyLocalCreateImportOrder(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  input: LocalImportOrderInput,
  now = new Date().toISOString(),
): LocalWorkspaceData {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageImports) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const supplier = (workspace.suppliers ?? []).find((s) => s.id === input.supplierId);
  if (!supplier) {
    throw new Error('SUPPLIER_NOT_FOUND');
  }
  if (!input.items.length) {
    throw new Error('IMPORT_ITEMS_REQUIRED');
  }

  const resolvedItems = input.items.map((row) => {
    const product = workspace.products.find((p) => p.id === row.productId);
    if (!product) {
      throw new Error('PRODUCT_NOT_FOUND');
    }
    if (!Number.isFinite(row.quantity) || row.quantity <= 0) {
      throw new Error('INVALID_QUANTITY');
    }
    return {
      productId: product.id,
      productName: product.name,
      modelNumber: product.modelNumber,
      isSerialized: product.isSerialized,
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

  const existingOrders = workspace.importOrders ?? [];
  const poNumber = `PO-${new Date(now).getUTCFullYear()}-${String(existingOrders.length + 101)}`;
  const order: ImportOrder = {
    id: makeId('po'),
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
    createdAt: now,
    updatedAt: now,
  };

  const suppliers = (workspace.suppliers ?? []).map((s) =>
    s.id === supplier.id
      ? {
          ...s,
          totalPayableEtb: roundEtb(s.totalPayableEtb + order.subtotalEtb),
          updatedAt: now,
        }
      : s,
  );

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'CREATE_IMPORT_PO',
    entityType: 'import_order',
    entityId: order.id,
    summary: `Created ${order.poNumber} for ${supplier.name} (${order.totalLandedCostEtb.toFixed(2)} ETB landed)`,
    createdAt: now,
  };

  return {
    ...workspace,
    suppliers,
    importOrders: [order, ...existingOrders],
    auditLogs: [logEntry, ...workspace.auditLogs],
    updatedAt: now,
  };
}

export function applyLocalAdvanceImportStatus(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  orderId: string,
  nextStatus: Exclude<ImportOrderStatus, 'Received'>,
  now = new Date().toISOString(),
): LocalWorkspaceData {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageImports) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const existingOrders = workspace.importOrders ?? [];
  const target = existingOrders.find((o) => o.id === orderId);
  if (!target || target.status === 'Received') {
    throw new Error('IMPORT_ORDER_LOCKED');
  }

  const importOrders = existingOrders.map((o) =>
    o.id === orderId ? { ...o, status: nextStatus, updatedAt: now } : o,
  );

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'UPDATE_IMPORT_STATUS',
    entityType: 'import_order',
    entityId: orderId,
    summary: `${target.poNumber} status updated to ${nextStatus}`,
    createdAt: now,
  };

  return {
    ...workspace,
    importOrders,
    auditLogs: [logEntry, ...workspace.auditLogs],
    updatedAt: now,
  };
}

export function applyLocalReceiveImportOrder(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  orderId: string,
  serialsByProductId: Record<string, string[]>,
  now = new Date().toISOString(),
): LocalWorkspaceData {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageImports) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const existingOrders = workspace.importOrders ?? [];
  const target = existingOrders.find((o) => o.id === orderId);
  if (!target) {
    throw new Error('IMPORT_ORDER_NOT_FOUND');
  }
  if (target.status === 'Received') {
    throw new Error('IMPORT_ALREADY_RECEIVED');
  }

  const existingSerialSet = new Set(workspace.serialUnits.map((u) => u.serialNumber.toUpperCase()));
  const batchSerialSet = new Set<string>();
  const addedSerials: SerialUnit[] = [];
  const addedMovements: StockMovement[] = [];
  let products = [...workspace.products];

  const updatedItems = target.items.map((item) => {
    const product = products.find((p) => p.id === item.productId);
    if (!product) {
      throw new Error('PRODUCT_NOT_FOUND');
    }

    let normalizedItemSerials: string[] = [];
    if (product.isSerialized) {
      const rawSerials = serialsByProductId[item.productId] ?? [];
      const unionCheckSet = new Set([...existingSerialSet, ...batchSerialSet]);
      const check = validateSerialList(rawSerials, item.quantity, unionCheckSet);
      if (!check.valid) {
        throw new Error(check.errorCode ?? 'SERIAL_VALIDATION_FAILED');
      }
      normalizedItemSerials = check.normalized;
      for (const sn of normalizedItemSerials) {
        batchSerialSet.add(sn);
        addedSerials.push({
          id: sn,
          serialNumber: sn,
          productId: product.id,
          productName: product.name,
          modelNumber: product.modelNumber,
          powerKva: product.powerKva,
          warehouseLocation: target.warehouseLocation,
          status: SerialStatus.IN_STOCK,
          purchaseCostEtb: item.unitLandedCostEtb,
          notes: `Imported via ${target.poNumber} from ${target.supplierName}`,
          supplierPurchaseOrderId: target.id,
          createdByUid: actor.uid,
          createdAt: now,
          updatedAt: now,
        });
      }
    }

    const prevQty = product.quantityOnHand;
    const nextQty = prevQty + item.quantity;
    const weightedCost =
      nextQty > 0
        ? roundEtb(
            (prevQty * product.purchaseCostEtb + item.quantity * item.unitLandedCostEtb) / nextQty,
          )
        : item.unitLandedCostEtb;

    products = products.map((p) =>
      p.id === product.id
        ? {
            ...p,
            quantityOnHand: nextQty,
            purchaseCostEtb: weightedCost,
            stockStatus: computeStockStatus(nextQty, p.quantityReserved, p.minStockLevel),
            updatedAt: now,
          }
        : p,
    );

    addedMovements.push({
      id: makeId('mov'),
      productId: product.id,
      productName: product.name,
      serialNumber: normalizedItemSerials.slice(0, 2).join(', '),
      movementType: MovementType.RECEIVE,
      quantityDelta: item.quantity,
      quantityAfter: nextQty,
      fromLocation: `${target.supplierName} (Port Clearance)`,
      toLocation: target.warehouseLocation,
      reason: `Received Import PO ${target.poNumber}`,
      referenceCode: target.poNumber,
      performedByUid: actor.uid,
      performedByEmail: actor.email,
      createdAt: now,
    });

    return {
      ...item,
      receivedSerials: normalizedItemSerials,
    };
  });

  const importOrders = existingOrders.map((o) =>
    o.id === orderId
      ? {
          ...o,
          status: 'Received' as const,
          items: updatedItems,
          receivedAt: now,
          updatedAt: now,
        }
      : o,
  );

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'RECEIVE_IMPORT_PO',
    entityType: 'import_order',
    entityId: orderId,
    summary: `Received ${target.poNumber} into ${target.warehouseLocation}`,
    createdAt: now,
  };

  return {
    ...workspace,
    products,
    serialUnits: [...addedSerials, ...workspace.serialUnits],
    movements: [...addedMovements, ...workspace.movements],
    importOrders,
    auditLogs: [logEntry, ...workspace.auditLogs],
    updatedAt: now,
  };
}

export function applyLocalRecordImportPayment(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  orderId: string,
  amountEtb: number,
  account: FinancialAccount,
  reference?: string,
  now = new Date().toISOString(),
): LocalWorkspaceData {
  if (!getPermissionsForRole(actor.role, actor.isActive).canRecordPayments) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const existingOrders = workspace.importOrders ?? [];
  const target = existingOrders.find((o) => o.id === orderId);
  if (!target) {
    throw new Error('IMPORT_ORDER_NOT_FOUND');
  }
  const cleanAmount = roundEtb(amountEtb);
  const remaining = Math.max(0, roundEtb(target.subtotalEtb - target.paidAmountEtb));
  if (!Number.isFinite(cleanAmount) || cleanAmount <= 0 || cleanAmount > remaining + 0.01) {
    throw new Error('INVALID_PAYMENT_AMOUNT');
  }
  const applied = Math.min(cleanAmount, remaining);

  const importOrders = existingOrders.map((o) =>
    o.id === orderId
      ? { ...o, paidAmountEtb: roundEtb(o.paidAmountEtb + applied), updatedAt: now }
      : o,
  );

  const suppliers = (workspace.suppliers ?? []).map((s) =>
    s.id === target.supplierId
      ? {
          ...s,
          totalPayableEtb: Math.max(0, roundEtb(s.totalPayableEtb - applied)),
          updatedAt: now,
        }
      : s,
  );

  const ledgerEntry: LedgerEntry = {
    id: makeId('led'),
    account,
    entryType: 'Outflow',
    sourceType: 'Import Payment',
    sourceId: target.id,
    reference: (reference ?? '').trim() || target.poNumber,
    description: `Supplier settlement to ${target.supplierName} (${target.poNumber})`,
    amountEtb: applied,
    recordedByUid: actor.uid,
    recordedByName: actor.displayName,
    createdAt: now,
  };

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'RECORD_IMPORT_PAYMENT',
    entityType: 'import_order',
    entityId: target.id,
    summary: `Paid ${applied.toFixed(2)} ETB for ${target.poNumber} (${account})`,
    createdAt: now,
  };

  return {
    ...workspace,
    importOrders,
    suppliers,
    ledgerEntries: [ledgerEntry, ...(workspace.ledgerEntries ?? [])],
    auditLogs: [logEntry, ...workspace.auditLogs],
    updatedAt: now,
  };
}

// ============================================================================
// Phase 3: Customers, Quotations & Sales Invoices with Full Seller Attribution
// ============================================================================

export interface LocalCustomerInput {
  name: string;
  customerType: CustomerType;
  tinNumber: string;
  phone: string;
  email: string;
  address: string;
}

export function applyLocalCreateCustomer(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  input: LocalCustomerInput,
  now = new Date().toISOString(),
): { workspace: LocalWorkspaceData; customer: Customer } {
  if (!getPermissionsForRole(actor.role, actor.isActive).canRegisterSales) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanName = input.name.trim().slice(0, 120);
  if (cleanName.length < 2) {
    throw new Error('CUSTOMER_NAME_REQUIRED');
  }
  const customer: Customer = {
    id: makeId('cust'),
    name: cleanName,
    customerType: input.customerType,
    tinNumber: input.tinNumber.trim().slice(0, 40),
    phone: input.phone.trim().slice(0, 40),
    email: input.email.trim().toLowerCase().slice(0, 200),
    address: input.address.trim().slice(0, 160),
    totalPurchasedEtb: 0,
    outstandingBalanceEtb: 0,
    createdByUid: actor.uid,
    createdByName: actor.displayName,
    createdAt: now,
    updatedAt: now,
  };

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'CREATE_CUSTOMER',
    entityType: 'customer',
    entityId: customer.id,
    summary: `Registered customer ${customer.name}`,
    createdAt: now,
  };

  return {
    customer,
    workspace: {
      ...workspace,
      customers: [customer, ...(workspace.customers ?? [])],
      auditLogs: [logEntry, ...workspace.auditLogs],
      updatedAt: now,
    },
  };
}

export interface LocalCreateSaleInput {
  docType: SaleDocType;
  customerId: string;
  soldByUid?: string;
  applyTax: boolean;
  initialPaidEtb: number;
  paymentAccount: FinancialAccount;
  notes?: string;
  items: Array<{
    productId: string;
    quantity: number;
    unitPriceEtb: number;
    serialNumbers: string[];
  }>;
}

export function applyLocalCreateSale(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  input: LocalCreateSaleInput,
  now = new Date().toISOString(),
): { workspace: LocalWorkspaceData; sale: SaleRecord } {
  const actorPerms = getPermissionsForRole(actor.role, actor.isActive);
  if (!actorPerms.canRegisterSales) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const customer = (workspace.customers ?? []).find((c) => c.id === input.customerId);
  if (!customer) {
    throw new Error('CUSTOMER_NOT_FOUND');
  }
  if (!input.items.length) {
    throw new Error('SALE_ITEMS_REQUIRED');
  }

  // Seller attribution ("who sold / registered the sale")
  const requestedSeller =
    input.soldByUid && actorPerms.canReassignSeller
      ? workspace.users.find((u) => u.uid === input.soldByUid && u.isActive) ?? actor
      : actor;

  let products = [...workspace.products];
  let serialUnits = [...workspace.serialUnits];
  const addedMovements: StockMovement[] = [];
  const saleId = makeId(input.docType === 'Invoice' ? 'inv' : 'qt');
  const existingSales = workspace.sales ?? [];
  const prefix = input.docType === 'Invoice' ? 'INV' : 'QT';
  const documentNumber = `${prefix}-${new Date(now).getUTCFullYear()}-${String(
    existingSales.length + 1001,
  )}`;

  const resolvedLineInputs = input.items.map((line) => {
    const product = products.find((p) => p.id === line.productId);
    if (!product) {
      throw new Error('PRODUCT_NOT_FOUND');
    }
    const qty = Math.trunc(line.quantity);
    if (!Number.isFinite(qty) || qty <= 0) {
      throw new Error('INVALID_QUANTITY');
    }
    const chosenSerials = line.serialNumbers.map((s) => normalizeSerialNumber(s)).filter(Boolean);

    if (input.docType === 'Invoice') {
      if (product.isSerialized) {
        if (chosenSerials.length !== qty) {
          throw new Error('COUNT_MISMATCH');
        }
        const uniqueChosen = new Set(chosenSerials);
        if (uniqueChosen.size !== chosenSerials.length) {
          throw new Error('DUPLICATE_IN_INPUT');
        }
        let reservedSoldCount = 0;
        let availableSoldCount = 0;
        for (const sn of chosenSerials) {
          const unit = serialUnits.find(
            (u) => u.serialNumber === sn && u.productId === product.id,
          );
          if (!unit) {
            throw new Error('SERIAL_NOT_FOUND');
          }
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

        serialUnits = serialUnits.map((u) =>
          u.productId === product.id && uniqueChosen.has(u.serialNumber)
            ? {
                ...u,
                status: SerialStatus.SOLD,
                notes: `Sold to ${customer.name} (${documentNumber}) by ${requestedSeller.displayName}`,
                soldToCustomerName: customer.name,
                soldByUid: requestedSeller.uid,
                soldByName: requestedSeller.displayName,
                soldByEmail: requestedSeller.email,
                saleInvoiceId: documentNumber,
                soldAt: now,
                updatedAt: now,
              }
            : u,
        );

        const nextOnHand = product.quantityOnHand - qty;
        const nextReserved = Math.max(0, product.quantityReserved - reservedSoldCount);
        products = products.map((p) =>
          p.id === product.id
            ? {
                ...p,
                quantityOnHand: nextOnHand,
                quantityReserved: nextReserved,
                stockStatus: computeStockStatus(nextOnHand, nextReserved, p.minStockLevel),
                updatedAt: now,
              }
            : p,
        );

        addedMovements.push({
          id: makeId('mov'),
          productId: product.id,
          productName: product.name,
          serialNumber: chosenSerials.slice(0, 3).join(', '),
          movementType: MovementType.SALE,
          quantityDelta: -qty,
          quantityAfter: nextOnHand,
          fromLocation: product.warehouseLocation,
          toLocation: customer.name,
          reason: `Sold to ${customer.name} (${documentNumber}) · Seller: ${requestedSeller.displayName}`,
          referenceCode: documentNumber,
          performedByUid: requestedSeller.uid,
          performedByEmail: requestedSeller.email,
          createdAt: now,
        });
      } else {
        const freeAvailable = getAvailableQuantity(product.quantityOnHand, product.quantityReserved);
        if (qty > freeAvailable) {
          throw new Error('INSUFFICIENT_AVAILABLE_STOCK');
        }
        const nextOnHand = product.quantityOnHand - qty;
        products = products.map((p) =>
          p.id === product.id
            ? {
                ...p,
                quantityOnHand: nextOnHand,
                stockStatus: computeStockStatus(nextOnHand, p.quantityReserved, p.minStockLevel),
                updatedAt: now,
              }
            : p,
        );
        addedMovements.push({
          id: makeId('mov'),
          productId: product.id,
          productName: product.name,
          serialNumber: '',
          movementType: MovementType.SALE,
          quantityDelta: -qty,
          quantityAfter: nextOnHand,
          fromLocation: product.warehouseLocation,
          toLocation: customer.name,
          reason: `Sold to ${customer.name} (${documentNumber}) · Seller: ${requestedSeller.displayName}`,
          referenceCode: documentNumber,
          performedByUid: requestedSeller.uid,
          performedByEmail: requestedSeller.email,
          createdAt: now,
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

  const vatRate = workspace.financialSettings?.vatRatePercent ?? 15;
  const totals = calculateSaleTotals({
    items: resolvedLineInputs,
    taxRatePercent: vatRate,
    applyTax: input.applyTax,
  });

  const paidAmountEtb =
    input.docType === 'Invoice'
      ? Math.min(totals.totalAmountEtb, Math.max(0, roundEtb(input.initialPaidEtb)))
      : 0;
  const paymentStatus = computeSalePaymentStatus(
    input.docType,
    totals.totalAmountEtb,
    paidAmountEtb,
  );

  const sale: SaleRecord = {
    id: saleId,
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
    createdAt: now,
    updatedAt: now,
  };

  let customers = workspace.customers ?? [];
  let ledgerEntries = workspace.ledgerEntries ?? [];
  if (input.docType === 'Invoice') {
    const unpaidDelta = Math.max(0, roundEtb(sale.totalAmountEtb - sale.paidAmountEtb));
    customers = customers.map((c) =>
      c.id === customer.id
        ? {
            ...c,
            totalPurchasedEtb: roundEtb(c.totalPurchasedEtb + sale.totalAmountEtb),
            outstandingBalanceEtb: roundEtb(c.outstandingBalanceEtb + unpaidDelta),
            updatedAt: now,
          }
        : c,
    );

    if (sale.paidAmountEtb > 0) {
      ledgerEntries = [
        {
          id: makeId('led'),
          account: input.paymentAccount,
          entryType: 'Inflow',
          sourceType: 'Sale Payment',
          sourceId: sale.id,
          reference: sale.documentNumber,
          description: `Invoice payment from ${customer.name} (Seller: ${requestedSeller.displayName})`,
          amountEtb: sale.paidAmountEtb,
          recordedByUid: actor.uid,
          recordedByName: actor.displayName,
          createdAt: now,
        },
        ...ledgerEntries,
      ];
    }
  }

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: input.docType === 'Invoice' ? 'CREATE_SALE_INVOICE' : 'CREATE_QUOTATION',
    entityType: 'sale',
    entityId: sale.id,
    summary: `${sale.documentNumber} for ${customer.name} (${sale.totalAmountEtb.toFixed(2)} ETB) sold by ${requestedSeller.displayName} (${requestedSeller.email})`,
    createdAt: now,
  };

  return {
    sale,
    workspace: {
      ...workspace,
      products,
      serialUnits,
      movements: [...addedMovements, ...workspace.movements],
      customers,
      sales: [sale, ...existingSales],
      ledgerEntries,
      auditLogs: [logEntry, ...workspace.auditLogs],
      updatedAt: now,
    },
  };
}

export function applyLocalConvertQuotationToInvoice(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  quotationId: string,
  serialsByProductId: Record<string, string[]>,
  now = new Date().toISOString(),
): { workspace: LocalWorkspaceData; invoice: SaleRecord } {
  const existingSales = workspace.sales ?? [];
  const qt = existingSales.find((s) => s.id === quotationId && s.docType === 'Quotation');
  if (!qt) {
    throw new Error('QUOTATION_NOT_FOUND');
  }
  const result = applyLocalCreateSale(
    {
      ...workspace,
      sales: existingSales.filter((s) => s.id !== quotationId),
    },
    actor,
    {
      docType: 'Invoice',
      customerId: qt.customerId,
      soldByUid: qt.soldByUid,
      applyTax: qt.taxRatePercent > 0,
      initialPaidEtb: 0,
      paymentAccount: qt.paymentAccount,
      notes: qt.notes ? `${qt.notes} (Converted from ${qt.documentNumber})` : `Converted from ${qt.documentNumber}`,
      items: qt.items.map((it) => ({
        productId: it.productId,
        quantity: it.quantity,
        unitPriceEtb: it.unitPriceEtb,
        serialNumbers:
          serialsByProductId[it.productId] && serialsByProductId[it.productId].length > 0
            ? serialsByProductId[it.productId]
            : it.serialNumbers,
      })),
    },
    now,
  );
  return { workspace: result.workspace, invoice: result.sale };
}

export function applyLocalRecordSalePayment(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  saleId: string,
  amountEtb: number,
  account: FinancialAccount,
  reference?: string,
  now = new Date().toISOString(),
): LocalWorkspaceData {
  if (!getPermissionsForRole(actor.role, actor.isActive).canRecordPayments) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const existingSales = workspace.sales ?? [];
  const target = existingSales.find((s) => s.id === saleId && s.docType === 'Invoice');
  if (!target) {
    throw new Error('INVOICE_NOT_FOUND');
  }
  const cleanAmount = roundEtb(amountEtb);
  const remaining = Math.max(0, roundEtb(target.totalAmountEtb - target.paidAmountEtb));
  if (!Number.isFinite(cleanAmount) || cleanAmount <= 0 || cleanAmount > remaining + 0.01) {
    throw new Error('INVALID_PAYMENT_AMOUNT');
  }
  const applied = Math.min(cleanAmount, remaining);
  const nextPaid = roundEtb(target.paidAmountEtb + applied);
  const nextStatus = computeSalePaymentStatus('Invoice', target.totalAmountEtb, nextPaid);

  const sales = existingSales.map((s) =>
    s.id === saleId
      ? { ...s, paidAmountEtb: nextPaid, paymentStatus: nextStatus, updatedAt: now }
      : s,
  );

  const customers = (workspace.customers ?? []).map((c) =>
    c.id === target.customerId
      ? {
          ...c,
          outstandingBalanceEtb: Math.max(0, roundEtb(c.outstandingBalanceEtb - applied)),
          updatedAt: now,
        }
      : c,
  );

  const ledgerEntry: LedgerEntry = {
    id: makeId('led'),
    account,
    entryType: 'Inflow',
    sourceType: 'Sale Payment',
    sourceId: target.id,
    reference: (reference ?? '').trim() || target.documentNumber,
    description: `Customer payment from ${target.customerName} (${target.documentNumber})`,
    amountEtb: applied,
    recordedByUid: actor.uid,
    recordedByName: actor.displayName,
    createdAt: now,
  };

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'RECORD_SALE_PAYMENT',
    entityType: 'sale',
    entityId: target.id,
    summary: `Recorded ${applied.toFixed(2)} ETB payment on ${target.documentNumber} (${nextStatus})`,
    createdAt: now,
  };

  return {
    ...workspace,
    sales,
    customers,
    ledgerEntries: [ledgerEntry, ...(workspace.ledgerEntries ?? [])],
    auditLogs: [logEntry, ...workspace.auditLogs],
    updatedAt: now,
  };
}

// ============================================================================
// Phase 4: Operating Expenses, Ledger & Tax Settings
// ============================================================================

export interface LocalExpenseInput {
  category: ExpenseCategory;
  description: string;
  amountEtb: number;
  paymentMethod: PaymentMethod;
  account: FinancialAccount;
  referenceCode?: string;
  incurredDate: string;
}

export function applyLocalCreateExpense(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  input: LocalExpenseInput,
  now = new Date().toISOString(),
): LocalWorkspaceData {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageExpenses) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanDesc = input.description.trim().slice(0, 240);
  const amount = roundEtb(input.amountEtb);
  if (cleanDesc.length < 2 || !Number.isFinite(amount) || amount <= 0) {
    throw new Error('INVALID_EXPENSE_DETAILS');
  }

  const expense: ExpenseRecord = {
    id: makeId('exp'),
    category: input.category,
    description: cleanDesc,
    amountEtb: amount,
    paymentMethod: input.paymentMethod,
    account: input.account,
    referenceCode: (input.referenceCode ?? '').trim().slice(0, 80),
    incurredDate: input.incurredDate || now.slice(0, 10),
    recordedByUid: actor.uid,
    recordedByName: actor.displayName,
    recordedByEmail: actor.email,
    createdAt: now,
  };

  const ledgerEntry: LedgerEntry = {
    id: makeId('led'),
    account: input.account,
    entryType: 'Outflow',
    sourceType: 'Expense',
    sourceId: expense.id,
    reference: expense.referenceCode || expense.category,
    description: `${expense.category}: ${expense.description}`,
    amountEtb: amount,
    recordedByUid: actor.uid,
    recordedByName: actor.displayName,
    createdAt: now,
  };

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'RECORD_EXPENSE',
    entityType: 'expense',
    entityId: expense.id,
    summary: `Recorded ${expense.category} expense of ${amount.toFixed(2)} ETB (${expense.account})`,
    createdAt: now,
  };

  return {
    ...workspace,
    expenses: [expense, ...(workspace.expenses ?? [])],
    ledgerEntries: [ledgerEntry, ...(workspace.ledgerEntries ?? [])],
    auditLogs: [logEntry, ...workspace.auditLogs],
    updatedAt: now,
  };
}

export function applyLocalUpdateFinancialSettings(
  workspace: LocalWorkspaceData,
  actor: UserProfile,
  vatRatePercent: number,
  now = new Date().toISOString(),
): LocalWorkspaceData {
  if (!getPermissionsForRole(actor.role, actor.isActive).canManageExpenses) {
    throw new Error('UNAUTHORIZED_ROLE');
  }
  const cleanVat = roundEtb(Math.max(0, Math.min(50, Number(vatRatePercent) || 0)));
  const financialSettings: FinancialSettings = {
    vatRatePercent: cleanVat,
    defaultCurrency: 'ETB',
    updatedByUid: actor.uid,
    updatedAt: now,
  };

  const logEntry: AuditLog = {
    id: makeId('log'),
    actorUid: actor.uid,
    actorEmail: actor.email,
    actorRole: actor.role,
    action: 'UPDATE_FINANCIAL_SETTINGS',
    entityType: 'settings',
    entityId: 'finance',
    summary: `Updated VAT / Tax rate to ${cleanVat}%`,
    createdAt: now,
  };

  return {
    ...workspace,
    financialSettings,
    auditLogs: [logEntry, ...workspace.auditLogs],
    updatedAt: now,
  };
}


