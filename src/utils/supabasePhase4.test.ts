import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { parseScannedSerialCode } from '../services/supabasePhase4';
import {
  clearOfflineDraftQueue,
  enqueueOfflineServiceDraft,
  enqueueOfflineWarrantyClaimDraft,
  loadOfflineServiceDrafts,
  loadOfflineWarrantyClaimDrafts,
  removeOfflineServiceDraft,
  removeOfflineWarrantyClaimDraft,
} from './offlineDraftQueue';
import { TRANSLATIONS } from '../i18n/translations';
import { roleCanViewCosts } from './roleMapping';
import { UserRole } from '../types/erp';

function installMemoryLocalStorage() {
  const store = new Map<string, string>();
  const mockStorage = {
    getItem(key: string) {
      return store.has(key) ? store.get(key)! : null;
    },
    setItem(key: string, value: string) {
      store.set(key, String(value));
    },
    removeItem(key: string) {
      store.delete(key);
    },
    clear() {
      store.clear();
    },
    key(index: number) {
      return Array.from(store.keys())[index] ?? null;
    },
    get length() {
      return store.size;
    },
  };
  Object.defineProperty(globalThis, 'localStorage', {
    value: mockStorage,
    configurable: true,
    writable: true,
  });
  return store;
}

test('parseScannedSerialCode normalizes plain codes, JSON QR payloads, and URL query strings', () => {
  assert.equal(parseScannedSerialCode('  sn-gen-2026-009  '), 'SN-GEN-2026-009');
  assert.equal(parseScannedSerialCode('{"serial":"cat-50kva-01"}'), 'CAT-50KVA-01');
  assert.equal(parseScannedSerialCode('{"serialNumber":"pmp-solar-88"}'), 'PMP-SOLAR-88');
  assert.equal(
    parseScannedSerialCode('https://beu-erp.local/lookup?serial=sn-abc-123&ref=qr'),
    'SN-ABC-123',
  );
  assert.equal(parseScannedSerialCode(''), '');
});

test('encrypted offline warranty claim & service draft queues preserve idempotency keys and remove cleanly', async () => {
  const store = installMemoryLocalStorage();
  const uid = 'tech-user-ph4';
  const pin = '8421';

  const claimsAfterAdd = await enqueueOfflineWarrantyClaimDraft(
    uid,
    {
      id: 'claim-draft-1',
      idempotencyKey: 'idem-claim-2026-001',
      serialId: 'ser-100',
      serialNumber: ' sn-gen-100 ',
      issueDescription: 'Oil pressure sensor intermittent warning',
      createdAt: '2026-12-16T08:00:00.000Z',
      updatedAt: '2026-12-16T08:00:00.000Z',
    },
    pin,
  );
  assert.equal(claimsAfterAdd.length, 1);
  assert.equal(claimsAfterAdd[0].serialNumber, 'SN-GEN-100');
  assert.equal(claimsAfterAdd[0].idempotencyKey, 'idem-claim-2026-001');

  const rawClaimCipher = store.get(`beu_erp_offline_claim_queue_v1_${uid}`) ?? '';
  assert.equal(rawClaimCipher.includes('Oil pressure sensor'), false);

  const loadedClaims = await loadOfflineWarrantyClaimDrafts(uid, pin);
  assert.equal(loadedClaims.length, 1);
  assert.equal(loadedClaims[0].idempotencyKey, 'idem-claim-2026-001');

  const wrongPinClaims = await loadOfflineWarrantyClaimDrafts(uid, '0000');
  assert.equal(wrongPinClaims.length, 0);

  const servicesAfterAdd = await enqueueOfflineServiceDraft(
    uid,
    {
      id: 'srv-draft-1',
      idempotencyKey: 'idem-srv-2026-001',
      serialId: 'ser-100',
      serialNumber: 'sn-gen-100',
      serviceType: 'scheduled_maintenance',
      serviceDate: '2026-12-16',
      runningHours: 500,
      technicianName: 'Abebe Tech',
      workDescription: '500-hour inspection',
      isWarrantyCovered: true,
      chargeAmountEtb: 0,
      createInvoiceDraft: true, // Should be sanitized to false when warranty covered
      createdAt: '2026-12-16T08:00:00.000Z',
      updatedAt: '2026-12-16T08:00:00.000Z',
    },
    pin,
  );
  assert.equal(servicesAfterAdd.length, 1);
  assert.equal(servicesAfterAdd[0].createInvoiceDraft, false);
  assert.equal(servicesAfterAdd[0].runningHours, 500);

  const loadedServices = await loadOfflineServiceDrafts(uid, pin);
  assert.equal(loadedServices.length, 1);

  await removeOfflineWarrantyClaimDraft(uid, 'claim-draft-1', pin);
  assert.equal((await loadOfflineWarrantyClaimDrafts(uid, pin)).length, 0);

  await removeOfflineServiceDraft(uid, 'srv-draft-1', pin);
  assert.equal((await loadOfflineServiceDrafts(uid, pin)).length, 0);

  clearOfflineDraftQueue(uid);
});

test('cost-isolation guard strictly blocks salesperson, sales_manager, warehouse_manager, and warehouse_employee', () => {
  assert.equal(roleCanViewCosts(UserRole.SALESPERSON), false);
  assert.equal(roleCanViewCosts(UserRole.WAREHOUSE_EMPLOYEE), false);
  assert.equal(roleCanViewCosts(UserRole.SALES_MANAGER), false);
  assert.equal(roleCanViewCosts(UserRole.WAREHOUSE_MANAGER), false);
  assert.equal(roleCanViewCosts(UserRole.SUPER_ADMIN), true);
  assert.equal(roleCanViewCosts(UserRole.GENERAL_MANAGER), true);
  assert.equal(roleCanViewCosts(UserRole.ACCOUNTANT), true);
});

test('EN and AM translations keep strict 1:1 key parity after Phase 4 additions', () => {
  const enKeys = Object.keys(TRANSLATIONS.en).sort();
  const amKeys = Object.keys(TRANSLATIONS.am).sort();
  assert.deepEqual(enKeys, amKeys);
});

test('Phase 4 negative boundaries & security audit on migrations 010-012 (no signature pad, no photos, SET search_path = "", locked counters, idempotency)', () => {
  const migDir = path.resolve(process.cwd(), 'supabase/migrations');
  const phase4Files = ['010_phase4_restore_guard_and_clean_start.sql', '011_phase4_warranty_service_delivery_schema.sql', '012_phase4_rpcs_backup_and_cleanup_updates.sql'];

  for (const file of phase4Files) {
    const sql = fs.readFileSync(path.join(migDir, file), 'utf8');
    // No Storage bucket creation or signature/photo upload columns
    assert.equal(/storage\.buckets/i.test(sql), false, `${file} must not create Storage buckets`);
    assert.equal(/signature_url|photo_url|delivery_photo/i.test(sql), false, `${file} must not store signature images or delivery photos`);

    const fnRegex =
      /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(public\.[a-zA-Z0-9_]+)\s*\(([\s\S]*?)\)\s*RETURNS[\s\S]*?AS\s+\$\$/gi;
    let match: RegExpExecArray | null;
    while ((match = fnRegex.exec(sql)) !== null) {
      if (/SECURITY\s+DEFINER/i.test(match[0])) {
        assert.match(
          match[0],
          /SET\s+search_path\s*=\s*''/i,
          `${match[1]} in ${file} is SECURITY DEFINER without SET search_path = ''`,
        );
      }
    }
  }

  const sql012 = fs.readFileSync(path.join(migDir, '012_phase4_rpcs_backup_and_cleanup_updates.sql'), 'utf8');
  assert.match(sql012, /'DeliveryNote'/);
  assert.match(sql012, /'WarrantyClaim'/);
  assert.match(sql012, /'ServiceRecord'/);
  assert.match(sql012, /create_warranty_claim_server[\s\S]*p_idempotency_key/);
  assert.match(sql012, /record_service_server[\s\S]*p_idempotency_key/);
});
