import {
  AuditLog,
  CompanyProfile,
  Customer,
  ExpenseRecord,
  FinancialSettings,
  ImportOrder,
  LedgerEntry,
  Product,
  SaleRecord,
  SerialUnit,
  StockMovement,
  Supplier,
  UserProfile,
  UserRole,
} from '../types/erp';
import { roleCanViewCosts } from './roleMapping';

export const MAX_PIN_ATTEMPTS = 5;
const PBKDF2_ITERATIONS = 100_000;
const PIN_CACHE_PREFIX = 'beu_erp_pin_cache_v1_';
const PIN_META_PREFIX = 'beu_erp_pin_meta_v1_';

export interface EncryptedPinCacheRecord {
  version: 1;
  saltB64: string;
  ivB64: string;
  cipherB64: string;
  updatedAt: string;
}

export interface PinLockMeta {
  enabled: boolean;
  failedAttempts: number;
  updatedAt: string;
}

export interface RoleScopedWorkspaceCache {
  profile: UserProfile;
  company: CompanyProfile;
  products: Product[];
  serialUnits: SerialUnit[];
  movements: StockMovement[];
  usersDir: UserProfile[];
  suppliers: Supplier[];
  importOrders: ImportOrder[];
  customers: Customer[];
  sales: SaleRecord[];
  expenses: ExpenseRecord[];
  ledgerEntries: LedgerEntry[];
  financialSettings: FinancialSettings;
  auditLogs: AuditLog[];
  updatedAt: string;
}

export function validatePinFormat(pin: string): boolean {
  return /^[0-9]{4,8}$/.test(pin.trim());
}

/**
 * Strips purchase costs, landed costs, supplier payables, and finance ledgers
 * before writing anything to local device cache for restricted roles.
 */
export function sanitizeCachedWorkspaceForRole(
  snapshot: RoleScopedWorkspaceCache,
  role: UserRole,
): RoleScopedWorkspaceCache {
  if (roleCanViewCosts(role)) {
    return snapshot;
  }

  return {
    ...snapshot,
    products: snapshot.products.map((p) => ({
      ...p,
      purchaseCostEtb: 0,
    })),
    serialUnits: snapshot.serialUnits.map((s) => ({
      ...s,
      purchaseCostEtb: 0,
    })),
    suppliers: [],
    importOrders: [],
    expenses: [],
    ledgerEntries: [],
    auditLogs: [],
    sales:
      role === UserRole.SALES_MANAGER || role === UserRole.SALESPERSON
        ? snapshot.sales.map((sale) => ({
            ...sale,
            items: sale.items.map((item) => ({
              ...item,
              unitCostEtb: 0,
            })),
          }))
        : [],
  };
}

function toBase64(bytes: Uint8Array): string {
  if (typeof Buffer !== 'undefined') {
    return Buffer.from(bytes).toString('base64');
  }
  let binary = '';
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary);
}

function fromBase64(b64: string): Uint8Array {
  if (typeof Buffer !== 'undefined') {
    return new Uint8Array(Buffer.from(b64, 'base64'));
  }
  const binary = atob(b64);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

async function deriveAesKeyFromPin(pin: string, salt: Uint8Array): Promise<CryptoKey> {
  const encoder = new TextEncoder();
  const keyMaterial = await crypto.subtle.importKey(
    'raw',
    encoder.encode(pin.trim()),
    { name: 'PBKDF2' },
    false,
    ['deriveKey'],
  );

  return crypto.subtle.deriveKey(
    {
      name: 'PBKDF2',
      salt: salt as unknown as BufferSource,
      iterations: PBKDF2_ITERATIONS,
      hash: 'SHA-256',
    },
    keyMaterial,
    { name: 'AES-GCM', length: 256 },
    false,
    ['encrypt', 'decrypt'],
  );
}

export async function encryptWithPin<T>(pin: string, payload: T): Promise<EncryptedPinCacheRecord> {
  if (!validatePinFormat(pin)) {
    throw new Error('INVALID_PIN_FORMAT');
  }
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const key = await deriveAesKeyFromPin(pin, salt);
  const encoded = new TextEncoder().encode(JSON.stringify(payload));
  const cipherBuffer = await crypto.subtle.encrypt(
    { name: 'AES-GCM', iv: iv as unknown as BufferSource },
    key,
    encoded as unknown as BufferSource,
  );

  return {
    version: 1,
    saltB64: toBase64(salt),
    ivB64: toBase64(iv),
    cipherB64: toBase64(new Uint8Array(cipherBuffer)),
    updatedAt: new Date().toISOString(),
  };
}

export async function decryptWithPin<T>(
  pin: string,
  record: EncryptedPinCacheRecord,
): Promise<T> {
  if (!validatePinFormat(pin)) {
    throw new Error('INVALID_PIN');
  }
  const salt = fromBase64(record.saltB64);
  const iv = fromBase64(record.ivB64);
  const cipher = fromBase64(record.cipherB64);
  const key = await deriveAesKeyFromPin(pin, salt);
  try {
    const plainBuffer = await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: iv as unknown as BufferSource },
      key,
      cipher as unknown as BufferSource,
    );
    const json = new TextDecoder().decode(plainBuffer);
    return JSON.parse(json) as T;
  } catch {
    throw new Error('INVALID_PIN');
  }
}

export function readPinMetaForUser(uid: string): PinLockMeta {
  try {
    if (typeof localStorage === 'undefined') {
      return { enabled: false, failedAttempts: 0, updatedAt: '' };
    }
    const raw = localStorage.getItem(`${PIN_META_PREFIX}${uid}`);
    if (!raw) return { enabled: false, failedAttempts: 0, updatedAt: '' };
    const parsed = JSON.parse(raw) as Partial<PinLockMeta>;
    return {
      enabled: Boolean(parsed.enabled),
      failedAttempts: typeof parsed.failedAttempts === 'number' ? parsed.failedAttempts : 0,
      updatedAt: typeof parsed.updatedAt === 'string' ? parsed.updatedAt : '',
    };
  } catch {
    return { enabled: false, failedAttempts: 0, updatedAt: '' };
  }
}

export function writePinMetaForUser(uid: string, meta: PinLockMeta): void {
  try {
    if (typeof localStorage === 'undefined') return;
    localStorage.setItem(`${PIN_META_PREFIX}${uid}`, JSON.stringify(meta));
  } catch {
    // ignore storage quota failures
  }
}

export async function savePinEncryptedCache(
  uid: string,
  pin: string,
  snapshot: RoleScopedWorkspaceCache,
): Promise<void> {
  const scrubbed = sanitizeCachedWorkspaceForRole(snapshot, snapshot.profile.role);
  const encrypted = await encryptWithPin(pin, scrubbed);
  if (typeof localStorage !== 'undefined') {
    localStorage.setItem(`${PIN_CACHE_PREFIX}${uid}`, JSON.stringify(encrypted));
  }
  writePinMetaForUser(uid, {
    enabled: true,
    failedAttempts: 0,
    updatedAt: new Date().toISOString(),
  });
}

export async function unlockPinEncryptedCache(
  uid: string,
  pin: string,
): Promise<
  | { ok: true; data: RoleScopedWorkspaceCache }
  | { ok: false; wiped: boolean; remainingAttempts: number }
> {
  const meta = readPinMetaForUser(uid);
  const raw =
    typeof localStorage !== 'undefined' ? localStorage.getItem(`${PIN_CACHE_PREFIX}${uid}`) : null;
  if (!raw) {
    return { ok: false, wiped: false, remainingAttempts: Math.max(0, MAX_PIN_ATTEMPTS - meta.failedAttempts) };
  }

  try {
    const parsed = JSON.parse(raw) as EncryptedPinCacheRecord;
    const data = await decryptWithPin<RoleScopedWorkspaceCache>(pin, parsed);
    writePinMetaForUser(uid, {
      enabled: true,
      failedAttempts: 0,
      updatedAt: new Date().toISOString(),
    });
    return { ok: true, data };
  } catch {
    const nextAttempts = meta.failedAttempts + 1;
    if (nextAttempts >= MAX_PIN_ATTEMPTS) {
      clearPinCacheForUser(uid);
      return { ok: false, wiped: true, remainingAttempts: 0 };
    }
    writePinMetaForUser(uid, {
      enabled: meta.enabled,
      failedAttempts: nextAttempts,
      updatedAt: new Date().toISOString(),
    });
    return { ok: false, wiped: false, remainingAttempts: MAX_PIN_ATTEMPTS - nextAttempts };
  }
}

export function clearPinCacheForUser(uid: string): void {
  try {
    if (typeof localStorage === 'undefined') return;
    localStorage.removeItem(`${PIN_CACHE_PREFIX}${uid}`);
    localStorage.removeItem(`${PIN_META_PREFIX}${uid}`);
  } catch {
    // ignore storage errors
  }
}
