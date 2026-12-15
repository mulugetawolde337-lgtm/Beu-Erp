import {
  AuditLog,
  CompanyProfile,
  Customer,
  ExpenseRecord,
  FinancialSettings,
  ImportOrder,
  Language,
  LedgerEntry,
  Product,
  SaleRecord,
  SerialUnit,
  StockMovement,
  Supplier,
  UserProfile,
  UserRole,
} from '../types/erp';
import { buildStarterDataset } from '../data/starterCatalog';
import { createDefaultFinancialSettings } from '../utils/phase234Logic';
import {
  createDefaultCompanyProfile,
  createDefaultLocalUsers,
  LocalWorkspaceData,
} from '../utils/localStateEngine';

const DB_NAME = 'beu-erp-local-db';
const DB_VERSION = 1;
const STORE_NAME = 'kv';
const LOCAL_WORKSPACE_KEY = 'workspace_v1';
const FALLBACK_STORAGE_KEY = 'beu_erp_local_workspace_v1';
const LOCAL_MODE_FLAG_KEY = 'beu_erp_local_mode_active';
const LOCAL_SESSION_UID_KEY = 'beu_erp_local_session_uid';
const COMPANY_MIRROR_KEY = 'beu_erp_company_profile_v1';

export function readLocalSessionUid(): string | null {
  try {
    if (typeof sessionStorage !== 'undefined') {
      const sUid = sessionStorage.getItem(LOCAL_SESSION_UID_KEY);
      if (sUid) return sUid;
    }
    if (typeof localStorage !== 'undefined') {
      const lUid = localStorage.getItem(LOCAL_SESSION_UID_KEY);
      if (lUid) return lUid;
    }
  } catch {
    // ignore storage read error
  }
  return null;
}

export function writeLocalSessionUid(uid: string, rememberMe: boolean): void {
  try {
    if (typeof sessionStorage !== 'undefined') {
      sessionStorage.setItem(LOCAL_SESSION_UID_KEY, uid);
    }
    if (typeof localStorage !== 'undefined') {
      if (rememberMe) {
        localStorage.setItem(LOCAL_SESSION_UID_KEY, uid);
      } else {
        localStorage.removeItem(LOCAL_SESSION_UID_KEY);
      }
    }
  } catch {
    // ignore storage write error
  }
}

export function clearLocalSessionUid(): void {
  try {
    if (typeof sessionStorage !== 'undefined') {
      sessionStorage.removeItem(LOCAL_SESSION_UID_KEY);
    }
    if (typeof localStorage !== 'undefined') {
      localStorage.removeItem(LOCAL_SESSION_UID_KEY);
    }
  } catch {
    // ignore storage remove error
  }
}

export function hasLocalModeFlagSync(): boolean {
  try {
    return typeof localStorage !== 'undefined' && localStorage.getItem(LOCAL_MODE_FLAG_KEY) === '1';
  } catch {
    return false;
  }
}

export function loadDeviceCompanyProfileSync(): CompanyProfile {
  try {
    if (typeof localStorage !== 'undefined') {
      const raw = localStorage.getItem(COMPANY_MIRROR_KEY);
      if (raw) {
        const parsed = JSON.parse(raw) as Partial<CompanyProfile>;
        if (parsed && typeof parsed.companyName === 'string' && parsed.companyName.trim()) {
          return {
            companyName: parsed.companyName.trim().slice(0, 120),
            businessSubtitle:
              typeof parsed.businessSubtitle === 'string'
                ? parsed.businessSubtitle.trim().slice(0, 160)
                : '',
            logoUrl: typeof parsed.logoUrl === 'string' ? parsed.logoUrl.trim().slice(0, 500) : '',
            companyEmail:
              typeof parsed.companyEmail === 'string' ? parsed.companyEmail.trim().slice(0, 200) : '',
            registrationNumber:
              typeof parsed.registrationNumber === 'string' ? parsed.registrationNumber : '',
            phone: typeof parsed.phone === 'string' ? parsed.phone : '',
            address: typeof parsed.address === 'string' ? parsed.address : '',
            isConfigured: Boolean(parsed.isConfigured),
            updatedByUid: parsed.updatedByUid,
            updatedAt: typeof parsed.updatedAt === 'string' ? parsed.updatedAt : new Date().toISOString(),
          };
        }
      }
    }
  } catch {
    // ignore storage errors
  }
  return createDefaultCompanyProfile();
}

export function saveDeviceCompanyProfileMirror(company: CompanyProfile): void {
  try {
    if (typeof localStorage !== 'undefined') {
      localStorage.setItem(COMPANY_MIRROR_KEY, JSON.stringify(company));
    }
  } catch {
    // ignore storage errors
  }
}

function writeLocalModeFlagSync(active: boolean): void {
  try {
    if (typeof localStorage !== 'undefined') {
      localStorage.setItem(LOCAL_MODE_FLAG_KEY, active ? '1' : '0');
    }
  } catch {
    // ignore storage errors
  }
}

export interface CloudOfflineSnapshot {
  profile: UserProfile;
  company?: CompanyProfile;
  products: Product[];
  serialUnits: SerialUnit[];
  movements: StockMovement[];
  usersDir: UserProfile[];
  suppliers?: Supplier[];
  importOrders?: ImportOrder[];
  customers?: Customer[];
  sales?: SaleRecord[];
  expenses?: ExpenseRecord[];
  ledgerEntries?: LedgerEntry[];
  financialSettings?: FinancialSettings;
  auditLogs: AuditLog[];
  updatedAt: string;
}

function openLocalIdb(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    if (typeof indexedDB === 'undefined') {
      reject(new Error('INDEXEDDB_UNAVAILABLE'));
      return;
    }
    const req = indexedDB.open(DB_NAME, DB_VERSION);
    req.onupgradeneeded = () => {
      const db = req.result;
      if (!db.objectStoreNames.contains(STORE_NAME)) {
        db.createObjectStore(STORE_NAME);
      }
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error ?? new Error('IDB_OPEN_FAILED'));
  });
}

async function idbGet<T>(key: string): Promise<T | null> {
  try {
    const db = await openLocalIdb();
    return await new Promise<T | null>((resolve, reject) => {
      const tx = db.transaction(STORE_NAME, 'readonly');
      const store = tx.objectStore(STORE_NAME);
      const req = store.get(key);
      req.onsuccess = () => resolve((req.result as T | undefined) ?? null);
      req.onerror = () => reject(req.error);
      tx.oncomplete = () => db.close();
    });
  } catch {
    try {
      if (typeof localStorage !== 'undefined') {
        const raw = localStorage.getItem(`${FALLBACK_STORAGE_KEY}:${key}`);
        return raw ? (JSON.parse(raw) as T) : null;
      }
    } catch {
      // ignore storage unavailability
    }
    return null;
  }
}

async function idbSet<T>(key: string, value: T): Promise<void> {
  try {
    const db = await openLocalIdb();
    await new Promise<void>((resolve, reject) => {
      const tx = db.transaction(STORE_NAME, 'readwrite');
      const store = tx.objectStore(STORE_NAME);
      const req = store.put(value, key);
      req.onsuccess = () => resolve();
      req.onerror = () => reject(req.error);
      tx.oncomplete = () => db.close();
    });
  } catch {
    // Fallback below handles environments where IndexedDB is restricted
  }

  try {
    if (typeof localStorage !== 'undefined') {
      localStorage.setItem(`${FALLBACK_STORAGE_KEY}:${key}`, JSON.stringify(value));
    }
  } catch {
    // Ignore quota errors on fallback mirror
  }
}

export function buildFreshLocalWorkspace(
  preferredLang: Language = 'en',
  withStarterCatalog = true,
  customCompany?: CompanyProfile,
): LocalWorkspaceData {
  const users = createDefaultLocalUsers();
  const admin = users[0];
  const starter = withStarterCatalog
    ? buildStarterDataset(admin.uid, admin.email)
    : { products: [], serialUnits: [], movements: [] };
  const company = customCompany ?? loadDeviceCompanyProfileSync();

  return {
    version: 1,
    activeMode: 'local',
    language: preferredLang,
    currentUserId: admin.uid,
    company,
    products: starter.products,
    serialUnits: starter.serialUnits,
    movements: starter.movements,
    users,
    seededStarterCatalog: withStarterCatalog,
    suppliers: [],
    importOrders: [],
    customers: [],
    sales: [],
    expenses: [],
    ledgerEntries: [],
    financialSettings: createDefaultFinancialSettings(),
    auditLogs: [
      {
        id: 'log-local-init',
        actorUid: admin.uid,
        actorEmail: admin.email,
        actorRole: UserRole.SUPER_ADMIN,
        action: 'LOCAL_DB_INIT',
        entityType: 'workspace',
        entityId: 'local-offline',
        summary: `Initialized offline workspace for ${company.companyName}`,
        createdAt: new Date().toISOString(),
      },
    ],
    updatedAt: new Date().toISOString(),
  };
}

export async function loadLocalWorkspace(): Promise<LocalWorkspaceData | null> {
  return idbGet<LocalWorkspaceData>(LOCAL_WORKSPACE_KEY);
}

export async function saveLocalWorkspace(data: LocalWorkspaceData): Promise<void> {
  writeLocalModeFlagSync(data.activeMode === 'local');
  if (data.company) {
    saveDeviceCompanyProfileMirror(data.company);
  }
  await idbSet(LOCAL_WORKSPACE_KEY, {
    ...data,
    updatedAt: new Date().toISOString(),
  });
}

export async function setLocalModeActiveFlag(active: boolean): Promise<void> {
  writeLocalModeFlagSync(active);
  const existing = await loadLocalWorkspace();
  if (existing) {
    await saveLocalWorkspace({
      ...existing,
      activeMode: active ? 'local' : null,
    });
  } else if (active) {
    await saveLocalWorkspace(buildFreshLocalWorkspace('en', true));
  }
}

export async function loadCloudOfflineSnapshot(uid: string): Promise<CloudOfflineSnapshot | null> {
  if (!uid) return null;
  return idbGet<CloudOfflineSnapshot>(`cloud_cache_${uid}`);
}

export async function saveCloudOfflineSnapshot(
  uid: string,
  snapshot: CloudOfflineSnapshot,
): Promise<void> {
  if (!uid) return;
  await idbSet(`cloud_cache_${uid}`, snapshot);
}
