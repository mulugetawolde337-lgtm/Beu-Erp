import { FinancialAccount, SaleDocType } from '../types/erp';

const OFFLINE_DRAFT_STORAGE_PREFIX = 'beu_erp_offline_draft_queue_v1_';
const OFFLINE_DRAFT_KEY_PREFIX = 'beu_erp_offline_draft_device_key_v1_';
const PBKDF2_ITERATIONS = 60_000;

export interface OfflineDraftItem {
  productId: string;
  productName: string;
  modelNumber: string;
  quantity: number;
  unitPriceEtb: number;
  serialNumbers: string[];
}

export interface OfflineSaleDraft {
  id: string;
  docType: SaleDocType;
  customerId: string;
  customerName: string;
  soldByUid?: string;
  applyTax: boolean;
  discountPercent: number;
  initialPaidEtb: number;
  paymentAccount: FinancialAccount;
  notes: string;
  items: OfflineDraftItem[];
  createdAt: string;
  updatedAt: string;
}

interface EncryptedDraftEnvelope {
  version: 1;
  saltB64: string;
  ivB64: string;
  cipherB64: string;
  updatedAt: string;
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

function getOrCreateDeviceDraftSecret(uid: string): string {
  if (typeof localStorage === 'undefined') {
    return `mem-draft-secret-${uid}`;
  }
  const key = `${OFFLINE_DRAFT_KEY_PREFIX}${uid}`;
  let secret = localStorage.getItem(key);
  if (!secret) {
    const raw = crypto.getRandomValues(new Uint8Array(32));
    secret = toBase64(raw);
    localStorage.setItem(key, secret);
  }
  return secret;
}

async function deriveDraftAesKey(
  uid: string,
  salt: Uint8Array,
  pinPassphrase?: string,
): Promise<CryptoKey> {
  const secretMaterial = `${uid}:${getOrCreateDeviceDraftSecret(uid)}:${pinPassphrase ?? ''}`;
  const keyMaterial = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secretMaterial),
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

/**
 * Strips any server-owned or restricted fields from drafts before encrypting.
 * Offline drafts NEVER carry invoice numbers, unit costs, or stock/serial authority.
 */
function sanitizeDraftForQueue(draft: OfflineSaleDraft): OfflineSaleDraft {
  return {
    id: draft.id,
    docType: draft.docType === 'Quotation' ? 'Quotation' : 'Invoice',
    customerId: draft.customerId,
    customerName: draft.customerName,
    soldByUid: draft.soldByUid,
    applyTax: Boolean(draft.applyTax),
    discountPercent: Math.min(100, Math.max(0, Number(draft.discountPercent) || 0)),
    initialPaidEtb: Math.max(0, Number(draft.initialPaidEtb) || 0),
    paymentAccount: draft.paymentAccount === 'Cash' ? 'Cash' : 'Bank',
    notes: String(draft.notes ?? ''),
    items: (draft.items ?? []).map((it) => ({
      productId: it.productId,
      productName: it.productName,
      modelNumber: it.modelNumber,
      quantity: Math.max(1, Math.trunc(Number(it.quantity) || 1)),
      unitPriceEtb: Math.max(0, Number(it.unitPriceEtb) || 0),
      serialNumbers: (it.serialNumbers ?? []).map((s) => s.trim().toUpperCase()).filter(Boolean),
    })),
    createdAt: draft.createdAt || new Date().toISOString(),
    updatedAt: new Date().toISOString(),
  };
}

export async function saveOfflineDrafts(
  uid: string,
  drafts: OfflineSaleDraft[],
  pinPassphrase?: string,
): Promise<void> {
  if (typeof localStorage === 'undefined') return;
  const sanitized = drafts.map(sanitizeDraftForQueue);
  if (sanitized.length === 0) {
    localStorage.removeItem(`${OFFLINE_DRAFT_STORAGE_PREFIX}${uid}`);
    return;
  }

  const salt = crypto.getRandomValues(new Uint8Array(16));
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const key = await deriveDraftAesKey(uid, salt, pinPassphrase);
  const plainBytes = new TextEncoder().encode(JSON.stringify(sanitized));
  const cipherBuffer = await crypto.subtle.encrypt(
    { name: 'AES-GCM', iv: iv as unknown as BufferSource },
    key,
    plainBytes as unknown as BufferSource,
  );

  const envelope: EncryptedDraftEnvelope = {
    version: 1,
    saltB64: toBase64(salt),
    ivB64: toBase64(iv),
    cipherB64: toBase64(new Uint8Array(cipherBuffer)),
    updatedAt: new Date().toISOString(),
  };

  localStorage.setItem(`${OFFLINE_DRAFT_STORAGE_PREFIX}${uid}`, JSON.stringify(envelope));
}

export async function loadOfflineDrafts(
  uid: string,
  pinPassphrase?: string,
): Promise<OfflineSaleDraft[]> {
  if (typeof localStorage === 'undefined') return [];
  const raw = localStorage.getItem(`${OFFLINE_DRAFT_STORAGE_PREFIX}${uid}`);
  if (!raw) return [];

  try {
    const envelope = JSON.parse(raw) as EncryptedDraftEnvelope;
    if (!envelope?.cipherB64 || !envelope?.ivB64 || !envelope?.saltB64) return [];
    const salt = fromBase64(envelope.saltB64);
    const iv = fromBase64(envelope.ivB64);
    const cipher = fromBase64(envelope.cipherB64);
    const key = await deriveDraftAesKey(uid, salt, pinPassphrase);
    const plainBuffer = await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: iv as unknown as BufferSource },
      key,
      cipher as unknown as BufferSource,
    );
    const decoded = JSON.parse(new TextDecoder().decode(plainBuffer));
    return Array.isArray(decoded) ? (decoded as OfflineSaleDraft[]) : [];
  } catch {
    return [];
  }
}

export async function enqueueOfflineDraft(
  uid: string,
  draft: OfflineSaleDraft,
  pinPassphrase?: string,
): Promise<OfflineSaleDraft[]> {
  const existing = await loadOfflineDrafts(uid, pinPassphrase);
  const next = [sanitizeDraftForQueue(draft), ...existing.filter((d) => d.id !== draft.id)];
  await saveOfflineDrafts(uid, next, pinPassphrase);
  return next;
}

export async function removeOfflineDraft(
  uid: string,
  draftId: string,
  pinPassphrase?: string,
): Promise<OfflineSaleDraft[]> {
  const existing = await loadOfflineDrafts(uid, pinPassphrase);
  const next = existing.filter((d) => d.id !== draftId);
  await saveOfflineDrafts(uid, next, pinPassphrase);
  return next;
}

export function clearOfflineDraftQueue(uid: string): void {
  if (typeof localStorage === 'undefined') return;
  localStorage.removeItem(`${OFFLINE_DRAFT_STORAGE_PREFIX}${uid}`);
  localStorage.removeItem(`${OFFLINE_DRAFT_KEY_PREFIX}${uid}`);
  localStorage.removeItem(`${OFFLINE_CLAIM_STORAGE_PREFIX}${uid}`);
  localStorage.removeItem(`${OFFLINE_SERVICE_STORAGE_PREFIX}${uid}`);
}

// ----------------------------------------------------------------------------
// Phase 4 Encrypted Offline Draft Queues (Warranty Claims & Service Notes)
// Note: Delivery confirmation and spare parts stock deduction require online
// server execution. Warranty claims and service notes (without stock deduction)
// can be queued offline with client idempotency keys and synced once online.
// ----------------------------------------------------------------------------
const OFFLINE_CLAIM_STORAGE_PREFIX = 'beu_erp_offline_claim_queue_v1_';
const OFFLINE_SERVICE_STORAGE_PREFIX = 'beu_erp_offline_service_queue_v1_';

export interface OfflineWarrantyClaimDraft {
  id: string;
  idempotencyKey: string;
  serialId: string;
  serialNumber: string;
  issueDescription: string;
  createdAt: string;
  updatedAt: string;
}

export interface OfflineServiceDraft {
  id: string;
  idempotencyKey: string;
  serialId: string;
  serialNumber: string;
  serviceType: 'installation' | 'scheduled_maintenance' | 'repair' | 'inspection';
  serviceDate: string;
  runningHours?: number;
  technicianName: string;
  workDescription: string;
  isWarrantyCovered: boolean;
  chargeAmountEtb: number;
  createInvoiceDraft: boolean;
  createdAt: string;
  updatedAt: string;
}

function sanitizeClaimDraft(draft: OfflineWarrantyClaimDraft): OfflineWarrantyClaimDraft {
  return {
    id: draft.id,
    idempotencyKey: draft.idempotencyKey || draft.id,
    serialId: draft.serialId,
    serialNumber: String(draft.serialNumber ?? '').trim().toUpperCase(),
    issueDescription: String(draft.issueDescription ?? '').trim(),
    createdAt: draft.createdAt || new Date().toISOString(),
    updatedAt: new Date().toISOString(),
  };
}

function sanitizeServiceDraft(draft: OfflineServiceDraft): OfflineServiceDraft {
  const validType =
    draft.serviceType === 'installation' ||
    draft.serviceType === 'scheduled_maintenance' ||
    draft.serviceType === 'repair' ||
    draft.serviceType === 'inspection'
      ? draft.serviceType
      : 'inspection';

  return {
    id: draft.id,
    idempotencyKey: draft.idempotencyKey || draft.id,
    serialId: draft.serialId,
    serialNumber: String(draft.serialNumber ?? '').trim().toUpperCase(),
    serviceType: validType,
    serviceDate: String(draft.serviceDate ?? new Date().toISOString().slice(0, 10)).slice(0, 10),
    runningHours:
      draft.runningHours != null && Number.isFinite(Number(draft.runningHours))
        ? Math.max(0, Math.trunc(Number(draft.runningHours)))
        : undefined,
    technicianName: String(draft.technicianName ?? '').trim(),
    workDescription: String(draft.workDescription ?? '').trim(),
    isWarrantyCovered: Boolean(draft.isWarrantyCovered),
    chargeAmountEtb: Math.max(0, Number(draft.chargeAmountEtb) || 0),
    createInvoiceDraft: Boolean(draft.createInvoiceDraft) && !Boolean(draft.isWarrantyCovered),
    createdAt: draft.createdAt || new Date().toISOString(),
    updatedAt: new Date().toISOString(),
  };
}

async function saveEncryptedList<T>(
  storageKey: string,
  uid: string,
  items: T[],
  pinPassphrase?: string,
): Promise<void> {
  if (typeof localStorage === 'undefined') return;
  if (items.length === 0) {
    localStorage.removeItem(storageKey);
    return;
  }
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const key = await deriveDraftAesKey(uid, salt, pinPassphrase);
  const plainBytes = new TextEncoder().encode(JSON.stringify(items));
  const cipherBuffer = await crypto.subtle.encrypt(
    { name: 'AES-GCM', iv: iv as unknown as BufferSource },
    key,
    plainBytes as unknown as BufferSource,
  );

  const envelope: EncryptedDraftEnvelope = {
    version: 1,
    saltB64: toBase64(salt),
    ivB64: toBase64(iv),
    cipherB64: toBase64(new Uint8Array(cipherBuffer)),
    updatedAt: new Date().toISOString(),
  };
  localStorage.setItem(storageKey, JSON.stringify(envelope));
}

async function loadEncryptedList<T>(
  storageKey: string,
  uid: string,
  pinPassphrase?: string,
): Promise<T[]> {
  if (typeof localStorage === 'undefined') return [];
  const raw = localStorage.getItem(storageKey);
  if (!raw) return [];
  try {
    const envelope = JSON.parse(raw) as EncryptedDraftEnvelope;
    if (!envelope?.cipherB64 || !envelope?.ivB64 || !envelope?.saltB64) return [];
    const salt = fromBase64(envelope.saltB64);
    const iv = fromBase64(envelope.ivB64);
    const cipher = fromBase64(envelope.cipherB64);
    const key = await deriveDraftAesKey(uid, salt, pinPassphrase);
    const plainBuffer = await crypto.subtle.decrypt(
      { name: 'AES-GCM', iv: iv as unknown as BufferSource },
      key,
      cipher as unknown as BufferSource,
    );
    const decoded = JSON.parse(new TextDecoder().decode(plainBuffer));
    return Array.isArray(decoded) ? (decoded as T[]) : [];
  } catch {
    return [];
  }
}

export async function loadOfflineWarrantyClaimDrafts(
  uid: string,
  pinPassphrase?: string,
): Promise<OfflineWarrantyClaimDraft[]> {
  return loadEncryptedList<OfflineWarrantyClaimDraft>(
    `${OFFLINE_CLAIM_STORAGE_PREFIX}${uid}`,
    uid,
    pinPassphrase,
  );
}

export async function enqueueOfflineWarrantyClaimDraft(
  uid: string,
  draft: OfflineWarrantyClaimDraft,
  pinPassphrase?: string,
): Promise<OfflineWarrantyClaimDraft[]> {
  const existing = await loadOfflineWarrantyClaimDrafts(uid, pinPassphrase);
  const next = [sanitizeClaimDraft(draft), ...existing.filter((d) => d.id !== draft.id)];
  await saveEncryptedList(`${OFFLINE_CLAIM_STORAGE_PREFIX}${uid}`, uid, next, pinPassphrase);
  return next;
}

export async function removeOfflineWarrantyClaimDraft(
  uid: string,
  draftId: string,
  pinPassphrase?: string,
): Promise<OfflineWarrantyClaimDraft[]> {
  const existing = await loadOfflineWarrantyClaimDrafts(uid, pinPassphrase);
  const next = existing.filter((d) => d.id !== draftId);
  await saveEncryptedList(`${OFFLINE_CLAIM_STORAGE_PREFIX}${uid}`, uid, next, pinPassphrase);
  return next;
}

export async function loadOfflineServiceDrafts(
  uid: string,
  pinPassphrase?: string,
): Promise<OfflineServiceDraft[]> {
  return loadEncryptedList<OfflineServiceDraft>(
    `${OFFLINE_SERVICE_STORAGE_PREFIX}${uid}`,
    uid,
    pinPassphrase,
  );
}

export async function enqueueOfflineServiceDraft(
  uid: string,
  draft: OfflineServiceDraft,
  pinPassphrase?: string,
): Promise<OfflineServiceDraft[]> {
  const existing = await loadOfflineServiceDrafts(uid, pinPassphrase);
  const next = [sanitizeServiceDraft(draft), ...existing.filter((d) => d.id !== draft.id)];
  await saveEncryptedList(`${OFFLINE_SERVICE_STORAGE_PREFIX}${uid}`, uid, next, pinPassphrase);
  return next;
}

export async function removeOfflineServiceDraft(
  uid: string,
  draftId: string,
  pinPassphrase?: string,
): Promise<OfflineServiceDraft[]> {
  const existing = await loadOfflineServiceDrafts(uid, pinPassphrase);
  const next = existing.filter((d) => d.id !== draftId);
  await saveEncryptedList(`${OFFLINE_SERVICE_STORAGE_PREFIX}${uid}`, uid, next, pinPassphrase);
  return next;
}

