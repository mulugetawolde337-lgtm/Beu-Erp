import test from 'node:test';
import assert from 'node:assert/strict';
import {
  chunkArray,
  countWorkspaceSyncItems,
  getSyncableLocalEmployees,
  markWorkspacePendingPush,
  markWorkspaceSyncedToCloud,
  remapLocalActorUid,
  stripUndefinedFields,
} from './syncEngine';
import { buildFreshLocalWorkspace } from '../services/localErpDb';
import { UserRole } from '../types/erp';

test('counts offline workspace records and excludes default .local demo accounts from cloud employee push', () => {
  const ws = buildFreshLocalWorkspace('en', true, {
    companyName: 'Nile Power PLC',
    businessSubtitle: '',
    logoUrl: '',
    companyEmail: 'info@nilepower.et',
    registrationNumber: '',
    phone: '',
    address: '',
    isConfigured: true,
    updatedAt: '2026-12-01T08:00:00.000Z',
  });

  ws.users.push({
    uid: 'local-emp-1',
    email: 'sales@nilepower.et',
    displayName: 'Hanna Bekele',
    role: UserRole.SALESPERSON,
    department: 'Sales & Commercial',
    isActive: true,
    mustChangePassword: true,
    createdByUid: 'local-admin',
    preferredLanguage: 'en',
    createdAt: '2026-12-01T08:00:00.000Z',
    updatedAt: '2026-12-01T08:00:00.000Z',
  });

  const summary = countWorkspaceSyncItems(ws, 'admin@nilepower.et');
  assert.equal(summary.companyName, 'Nile Power PLC');
  assert.equal(summary.companyConfigured, true);
  assert.equal(summary.productsCount, ws.products.length);
  assert.equal(summary.employeesCount, 1);
  assert.equal(summary.totalRecords > ws.products.length, true);

  const employees = getSyncableLocalEmployees(ws, 'admin@nilepower.et');
  assert.equal(employees.length, 1);
  assert.equal(employees[0].email, 'sales@nilepower.et');
});

test('remaps local creator UIDs to authenticated cloud UIDs and strips undefined Firestore fields', () => {
  const uidMap = { 'local-emp-1': 'firebase-uid-1' };
  assert.equal(remapLocalActorUid('local-admin', uidMap, 'cloud-admin'), 'cloud-admin');
  assert.equal(remapLocalActorUid('local-emp-1', uidMap, 'cloud-admin'), 'firebase-uid-1');
  assert.equal(remapLocalActorUid(undefined, uidMap, 'cloud-admin'), 'cloud-admin');
  assert.equal(remapLocalActorUid('existing-cloud-uid', uidMap, 'cloud-admin'), 'existing-cloud-uid');

  const cleaned = stripUndefinedFields({
    a: 'ok',
    b: undefined,
    c: 0,
    d: false,
  });
  assert.deepEqual(cleaned, { a: 'ok', c: 0, d: false });
});

test('chunks batch operations cleanly and updates pending/synced flags', () => {
  const batches = chunkArray([1, 2, 3, 4, 5], 2);
  assert.deepEqual(batches, [[1, 2], [3, 4], [5]]);

  const ws = buildFreshLocalWorkspace('en', false);
  const pending = markWorkspacePendingPush(ws, '2026-12-02T10:00:00.000Z');
  assert.equal(pending.pendingOfflineSyncCount, 1);

  const synced = markWorkspaceSyncedToCloud(pending, '2026-12-02T11:00:00.000Z');
  assert.equal(synced.activeMode, null);
  assert.equal(synced.pendingOfflineSyncCount, 0);
  assert.equal(synced.lastCloudSyncAt, '2026-12-02T11:00:00.000Z');
});
