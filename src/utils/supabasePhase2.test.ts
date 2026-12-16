import test from 'node:test';
import assert from 'node:assert/strict';
import {
  clearOfflineDraftQueue,
  enqueueOfflineDraft,
  loadOfflineDrafts,
  OfflineSaleDraft,
  removeOfflineDraft,
} from './offlineDraftQueue';
import {
  assertOnlineForServerConfirmation,
  formatPhase2Error,
  mapPhase2ServerErrorKey,
} from '../services/supabasePhase2';
import { TRANSLATIONS } from '../i18n/translations';

test('encrypts offline sale drafts with AES-GCM and strips server-only authority fields', async () => {
  const store = new Map<string, string>();
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: {
      getItem: (k: string) => store.get(k) ?? null,
      setItem: (k: string, v: string) => store.set(k, v),
      removeItem: (k: string) => store.delete(k),
    },
  });

  const sampleDraft = {
    id: 'draft-uuid-001',
    docType: 'Invoice',
    customerId: 'cust-1',
    customerName: 'Nile Heavy Construction PLC',
    applyTax: true,
    discountPercent: 4,
    initialPaidEtb: 0,
    paymentAccount: 'Bank',
    notes: 'Kaliti branch pickup',
    items: [
      {
        productId: 'prod-1',
        productName: 'Perkins 250 kVA Silent',
        modelNumber: 'P250-S',
        quantity: 1,
        unitPriceEtb: 5_200_000,
        serialNumbers: ['beu-gen-2026-001'],
      },
    ],
    createdAt: '2026-12-15T08:00:00.000Z',
    updatedAt: '2026-12-15T08:00:00.000Z',
    // Simulate injected bogus server fields that must be stripped
    documentNumber: 'INV-FAKE-999',
    unitCostEtb: 3_900_000,
  } as unknown as OfflineSaleDraft;

  await enqueueOfflineDraft('user-1', sampleDraft, '4321');

  const rawCipherPayload = store.get('beu_erp_offline_draft_queue_v1_user-1') ?? '';
  assert.ok(rawCipherPayload.length > 0);
  assert.equal(rawCipherPayload.includes('Nile Heavy Construction PLC'), false);
  assert.equal(rawCipherPayload.includes('BEU-GEN-2026-001'), false);
  assert.equal(rawCipherPayload.includes('INV-FAKE-999'), false);

  // Wrong PIN returns empty array instead of leaking plaintext
  const wrongPinLoad = await loadOfflineDrafts('user-1', '9999');
  assert.equal(wrongPinLoad.length, 0);

  // Correct PIN decrypts normalized draft without fake server invoice number
  const loaded = await loadOfflineDrafts('user-1', '4321');
  assert.equal(loaded.length, 1);
  assert.equal(loaded[0].customerName, 'Nile Heavy Construction PLC');
  assert.deepEqual(loaded[0].items[0].serialNumbers, ['BEU-GEN-2026-001']);
  assert.equal((loaded[0] as unknown as Record<string, unknown>).documentNumber, undefined);

  const afterRemove = await removeOfflineDraft('user-1', 'draft-uuid-001', '4321');
  assert.equal(afterRemove.length, 0);
  clearOfflineDraftQueue('user-1');
  assert.equal(store.size, 0);
});

test('maps Phase 2 PostgreSQL RPC errors accurately in English and Amharic', () => {
  const errSerial = new Error('SERIAL_ALREADY_RESERVED: Already reserved by another document');
  assert.equal(mapPhase2ServerErrorKey(errSerial), 'errSerialAlreadyReservedByOtherDoc');
  assert.equal(formatPhase2Error(errSerial, 'en'), 'Already reserved by another document');
  assert.equal(formatPhase2Error(errSerial, 'am'), TRANSLATIONS.am.errSerialAlreadyReservedByOtherDoc);

  assert.equal(
    mapPhase2ServerErrorKey(new Error('CREDIT_LIMIT_EXCEEDED: limit 1000')),
    'errCreditLimitExceeded',
  );
  assert.equal(
    mapPhase2ServerErrorKey(new Error('DISCOUNT_APPROVAL_REQUIRED')),
    'errDiscountApprovalRequired',
  );
  assert.equal(mapPhase2ServerErrorKey(new Error('PERIOD_LOCKED')), 'errPeriodLocked');
  assert.equal(
    mapPhase2ServerErrorKey(new Error('FINALIZED_INVOICE_IMMUTABLE')),
    'errFinalizedInvoiceImmutable',
  );
  assert.equal(
    mapPhase2ServerErrorKey(new Error('OFFLINE_SERVER_CONFIRMATION_REQUIRED')),
    'errOfflineServerConfirmationRequired',
  );
});

test('blocks server-authoritative confirmation calls while browser is offline', () => {
  const origDescriptor = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
  try {
    Object.defineProperty(globalThis, 'navigator', {
      configurable: true,
      value: { onLine: false },
    });
    assert.throws(
      () => assertOnlineForServerConfirmation(),
      /OFFLINE_SERVER_CONFIRMATION_REQUIRED/,
    );

    Object.defineProperty(globalThis, 'navigator', {
      configurable: true,
      value: { onLine: true },
    });
    assert.doesNotThrow(() => assertOnlineForServerConfirmation());
  } finally {
    if (origDescriptor) {
      Object.defineProperty(globalThis, 'navigator', origDescriptor);
    }
  }
});

test('maintains strict English and Amharic translation key parity', () => {
  const enKeys = Object.keys(TRANSLATIONS.en).sort();
  const amKeys = Object.keys(TRANSLATIONS.am).sort();
  assert.deepEqual(enKeys, amKeys);
});
