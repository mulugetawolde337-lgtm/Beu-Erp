import { LocalWorkspaceData } from './localStateEngine';
import { UserProfile } from '../types/erp';

export interface WorkspaceSyncSummary {
  companyName: string;
  companyConfigured: boolean;
  productsCount: number;
  serialUnitsCount: number;
  movementsCount: number;
  suppliersCount: number;
  importOrdersCount: number;
  customersCount: number;
  salesCount: number;
  expensesCount: number;
  ledgerEntriesCount: number;
  employeesCount: number;
  totalRecords: number;
}

export function countWorkspaceSyncItems(
  ws: LocalWorkspaceData | null | undefined,
  cloudAdminEmail?: string,
): WorkspaceSyncSummary {
  if (!ws) {
    return {
      companyName: 'BEU ERP',
      companyConfigured: false,
      productsCount: 0,
      serialUnitsCount: 0,
      movementsCount: 0,
      suppliersCount: 0,
      importOrdersCount: 0,
      customersCount: 0,
      salesCount: 0,
      expensesCount: 0,
      ledgerEntriesCount: 0,
      employeesCount: 0,
      totalRecords: 0,
    };
  }

  const normalizedAdminEmail = (cloudAdminEmail ?? '').trim().toLowerCase();
  const employeesToSync = getSyncableLocalEmployees(ws, normalizedAdminEmail);

  const productsCount = ws.products.length;
  const serialUnitsCount = ws.serialUnits.length;
  const movementsCount = ws.movements.length;
  const suppliersCount = ws.suppliers?.length ?? 0;
  const importOrdersCount = ws.importOrders?.length ?? 0;
  const customersCount = ws.customers?.length ?? 0;
  const salesCount = ws.sales?.length ?? 0;
  const expensesCount = ws.expenses?.length ?? 0;
  const ledgerEntriesCount = ws.ledgerEntries?.length ?? 0;
  const employeesCount = employeesToSync.length;

  const totalRecords =
    productsCount +
    serialUnitsCount +
    movementsCount +
    suppliersCount +
    importOrdersCount +
    customersCount +
    salesCount +
    expensesCount +
    ledgerEntriesCount +
    employeesCount;

  return {
    companyName: ws.company?.companyName || 'BEU ERP',
    companyConfigured: Boolean(ws.company?.isConfigured),
    productsCount,
    serialUnitsCount,
    movementsCount,
    suppliersCount,
    importOrdersCount,
    customersCount,
    salesCount,
    expensesCount,
    ledgerEntriesCount,
    employeesCount,
    totalRecords,
  };
}

export function getSyncableLocalEmployees(
  ws: LocalWorkspaceData,
  cloudAdminEmail: string,
): UserProfile[] {
  const normalizedAdminEmail = cloudAdminEmail.trim().toLowerCase();
  return ws.users.filter((u) => {
    const email = u.email.trim().toLowerCase();
    if (!email || email.endsWith('@beu-erp.local')) return false;
    if (normalizedAdminEmail && email === normalizedAdminEmail) return false;
    if (u.uid === 'local-admin' && !normalizedAdminEmail) return false;
    return true;
  });
}

export function remapLocalActorUid(
  uid: string | undefined,
  localToCloudUidMap: Record<string, string>,
  fallbackCloudUid: string,
): string {
  if (!uid) return fallbackCloudUid;
  if (localToCloudUidMap[uid]) return localToCloudUidMap[uid];
  if (uid.startsWith('local-')) return fallbackCloudUid;
  return uid;
}

export function stripUndefinedFields<T extends Record<string, unknown>>(obj: T): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(obj)) {
    if (value !== undefined) {
      out[key] = value;
    }
  }
  return out;
}

export function chunkArray<T>(items: T[], size: number): T[][] {
  if (size <= 0) return [items];
  const chunks: T[][] = [];
  for (let i = 0; i < items.length; i += size) {
    chunks.push(items.slice(i, i + size));
  }
  return chunks;
}

export function markWorkspacePendingPush(ws: LocalWorkspaceData, now = new Date().toISOString()): LocalWorkspaceData {
  return {
    ...ws,
    pendingOfflineSyncCount: (ws.pendingOfflineSyncCount ?? 0) + 1,
    updatedAt: now,
  };
}

export function markWorkspaceSyncedToCloud(
  ws: LocalWorkspaceData,
  now = new Date().toISOString(),
): LocalWorkspaceData {
  return {
    ...ws,
    activeMode: null,
    pendingOfflineSyncCount: 0,
    lastCloudSyncAt: now,
    updatedAt: now,
  };
}
