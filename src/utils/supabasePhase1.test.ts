import test from 'node:test';
import assert from 'node:assert/strict';
import {
  EquipmentType,
  FuelType,
  StockStatus,
  UserRole,
} from '../types/erp';
import {
  mapDbRoleToUiRole,
  mapUiRoleToDbRole,
  roleCanViewCosts,
  roleRequiresMfa,
} from './roleMapping';
import {
  checkClientLoginRateLimit,
  mapSupabaseAuthError,
  normalizePhoneToE164,
  parseSignInIdentifier,
  recordClientLoginAttempt,
  resetClientLoginRateLimiterForTest,
} from './supabaseAuthSecurity';
import {
  decryptWithPin,
  encryptWithPin,
  MAX_PIN_ATTEMPTS,
  RoleScopedWorkspaceCache,
  sanitizeCachedWorkspaceForRole,
  savePinEncryptedCache,
  unlockPinEncryptedCache,
  validatePinFormat,
} from './pinCryptoCache';

test('maps all 7 roles cleanly and enforces MFA and cost visibility policies', () => {
  const roles: UserRole[] = [
    UserRole.SUPER_ADMIN,
    UserRole.GENERAL_MANAGER,
    UserRole.SALES_MANAGER,
    UserRole.SALESPERSON,
    UserRole.WAREHOUSE_MANAGER,
    UserRole.WAREHOUSE_EMPLOYEE,
    UserRole.ACCOUNTANT,
  ];

  for (const r of roles) {
    const db = mapUiRoleToDbRole(r);
    assert.equal(mapDbRoleToUiRole(db), r);
  }

  assert.equal(roleRequiresMfa(UserRole.SUPER_ADMIN), true);
  assert.equal(roleRequiresMfa(UserRole.GENERAL_MANAGER), true);
  assert.equal(roleRequiresMfa(UserRole.ACCOUNTANT), true);
  assert.equal(roleRequiresMfa(UserRole.SALESPERSON), false);
  assert.equal(roleRequiresMfa(UserRole.WAREHOUSE_EMPLOYEE), false);

  assert.equal(roleCanViewCosts(UserRole.SALESPERSON), false);
  assert.equal(roleCanViewCosts(UserRole.WAREHOUSE_EMPLOYEE), false);
  assert.equal(roleCanViewCosts(UserRole.SALES_MANAGER), false);
  assert.equal(roleCanViewCosts(UserRole.WAREHOUSE_MANAGER), false);
  assert.equal(roleCanViewCosts(UserRole.ACCOUNTANT), true);
  assert.equal(roleCanViewCosts(UserRole.GENERAL_MANAGER), true);
  assert.equal(roleCanViewCosts(UserRole.SUPER_ADMIN), true);
});

test('normalizes email and Ethiopian/E.164 phone identifiers for sign-in', () => {
  assert.deepEqual(parseSignInIdentifier('  Admin@Beu.Et '), {
    valid: true,
    type: 'email',
    normalized: 'admin@beu.et',
  });

  assert.equal(normalizePhoneToE164('0911-223-344'), '+251911223344');
  assert.equal(normalizePhoneToE164('+251911223344'), '+251911223344');
  assert.deepEqual(parseSignInIdentifier('0911223344'), {
    valid: true,
    type: 'phone',
    normalized: '+251911223344',
  });
  assert.equal(parseSignInIdentifier('12345').valid, false);
});

test('sanitizes Supabase auth errors without leaking internal details', () => {
  assert.equal(
    mapSupabaseAuthError(new Error('Invalid login credentials')),
    'errInvalidCredentials',
  );
  assert.equal(mapSupabaseAuthError(new Error('MFA_REQUIRED')), 'errMfaRequired');
  assert.equal(
    mapSupabaseAuthError(new Error('pg_catalog internal constraint xyz')),
    'errAuthGeneric',
  );
});

test('rate-limits login after 5 consecutive failures and resets on success', () => {
  resetClientLoginRateLimiterForTest();
  const t0 = 1_700_000_000_000;
  for (let i = 0; i < 4; i++) {
    const r = recordClientLoginAttempt('staff@beu.et', false, t0);
    assert.equal(r.locked, false);
  }
  const locked = recordClientLoginAttempt('staff@beu.et', false, t0);
  assert.equal(locked.locked, true);
  assert.ok(locked.retryAfterSec >= 30);

  assert.equal(checkClientLoginRateLimit('staff@beu.et', t0 + 1000).locked, true);

  recordClientLoginAttempt('staff@beu.et', true, t0 + 60_000);
  assert.equal(checkClientLoginRateLimit('staff@beu.et', t0 + 60_000).locked, false);
});

test('scrubs purchase costs, suppliers, and finance ledgers from cache for restricted roles', () => {
  const sampleSnapshot: RoleScopedWorkspaceCache = {
    profile: {
      uid: 'u1',
      email: 'sales@beu.et',
      displayName: 'Abebe',
      role: UserRole.SALESPERSON,
      department: 'Sales',
      isActive: true,
      preferredLanguage: 'en',
      createdAt: '2026-01-01T00:00:00.000Z',
      updatedAt: '2026-01-01T00:00:00.000Z',
    },
    company: {
      companyName: 'BEU Power',
      businessSubtitle: '',
      isConfigured: true,
      updatedAt: '2026-01-01T00:00:00.000Z',
    },
    products: [
      {
        id: 'p1',
        equipmentType: EquipmentType.GENERATOR,
        name: 'BEU 250 kVA',
        brand: 'Perkins',
        modelNumber: 'P250',
        category: 'Silent',
        specifications: '',
        powerKva: 250,
        fuelType: FuelType.DIESEL,
        manufacturer: 'Perkins',
        purchaseCostEtb: 4_500_000,
        sellingPriceEtb: 5_500_000,
        quantityOnHand: 2,
        quantityReserved: 0,
        minStockLevel: 1,
        warehouseLocation: 'Kaliti',
        imageUrl: '',
        isSerialized: true,
        stockStatus: StockStatus.IN_STOCK,
        createdByUid: 'admin',
        createdAt: '2026-01-01T00:00:00.000Z',
        updatedAt: '2026-01-01T00:00:00.000Z',
      },
    ],
    serialUnits: [],
    movements: [],
    usersDir: [],
    suppliers: [
      {
        id: 'sup1',
        name: 'Global Diesel',
        country: 'UK',
        contactPerson: 'John',
        phone: '+441234',
        email: 'sup@example.com',
        currency: 'USD',
        paymentTerms: 'LC',
        totalPayableEtb: 900_000,
        createdByUid: 'admin',
        createdAt: '2026-01-01T00:00:00.000Z',
        updatedAt: '2026-01-01T00:00:00.000Z',
      },
    ],
    importOrders: [],
    customers: [],
    sales: [],
    expenses: [
      {
        id: 'exp1',
        category: 'Warehouse Rent',
        description: 'Rent',
        amountEtb: 120_000,
        paymentMethod: 'Bank Transfer',
        account: 'Bank',
        referenceCode: 'R1',
        incurredDate: '2026-01-01',
        recordedByUid: 'acc',
        recordedByName: 'Acc',
        recordedByEmail: 'acc@beu.et',
        createdAt: '2026-01-01T00:00:00.000Z',
      },
    ],
    ledgerEntries: [],
    financialSettings: {
      vatRatePercent: 15,
      defaultCurrency: 'ETB',
      updatedAt: '2026-01-01T00:00:00.000Z',
    },
    auditLogs: [],
    updatedAt: '2026-01-01T00:00:00.000Z',
  };

  const salesScrubbed = sanitizeCachedWorkspaceForRole(sampleSnapshot, UserRole.SALESPERSON);
  assert.equal(salesScrubbed.products[0].purchaseCostEtb, 0);
  assert.equal(salesScrubbed.suppliers.length, 0);
  assert.equal(salesScrubbed.expenses.length, 0);

  const whScrubbed = sanitizeCachedWorkspaceForRole(sampleSnapshot, UserRole.WAREHOUSE_EMPLOYEE);
  assert.equal(whScrubbed.products[0].purchaseCostEtb, 0);
  assert.equal(whScrubbed.suppliers.length, 0);
  assert.equal(whScrubbed.expenses.length, 0);

  const smScrubbed = sanitizeCachedWorkspaceForRole(sampleSnapshot, UserRole.SALES_MANAGER);
  assert.equal(smScrubbed.products[0].purchaseCostEtb, 0);
  assert.equal(smScrubbed.suppliers.length, 0);
  assert.equal(smScrubbed.expenses.length, 0);

  const wmScrubbed = sanitizeCachedWorkspaceForRole(sampleSnapshot, UserRole.WAREHOUSE_MANAGER);
  assert.equal(wmScrubbed.products[0].purchaseCostEtb, 0);
  assert.equal(wmScrubbed.suppliers.length, 0);
  assert.equal(wmScrubbed.expenses.length, 0);

  const accUntouched = sanitizeCachedWorkspaceForRole(sampleSnapshot, UserRole.ACCOUNTANT);
  assert.equal(accUntouched.products[0].purchaseCostEtb, 4_500_000);
  assert.equal(accUntouched.suppliers.length, 1);
  assert.equal(accUntouched.expenses.length, 1);
});

test('encrypts and decrypts with App PIN using Web Crypto and wipes cache after 5 wrong attempts', async () => {
  assert.equal(validatePinFormat('1234'), true);
  assert.equal(validatePinFormat('12a4'), false);
  assert.equal(validatePinFormat('123'), false);

  const encrypted = await encryptWithPin('2580', { secret: 'Kaliti Hub' });
  const decrypted = await decryptWithPin<{ secret: string }>('2580', encrypted);
  assert.equal(decrypted.secret, 'Kaliti Hub');

  await assert.rejects(() => decryptWithPin('9999', encrypted), /INVALID_PIN/);

  // Mock localStorage in Node to verify 5-attempt wipe behavior
  const store = new Map<string, string>();
  Object.defineProperty(globalThis, 'localStorage', {
    configurable: true,
    value: {
      getItem: (k: string) => store.get(k) ?? null,
      setItem: (k: string, v: string) => store.set(k, v),
      removeItem: (k: string) => store.delete(k),
    },
  });

  await savePinEncryptedCache('uid-test', '4321', {
    profile: {
      uid: 'uid-test',
      email: 'u@beu.et',
      displayName: 'Test User',
      role: UserRole.SALESPERSON,
      department: 'Sales',
      isActive: true,
      preferredLanguage: 'en',
      createdAt: '2026-01-01T00:00:00.000Z',
      updatedAt: '2026-01-01T00:00:00.000Z',
    },
    company: {
      companyName: 'BEU',
      businessSubtitle: '',
      isConfigured: true,
      updatedAt: '2026-01-01T00:00:00.000Z',
    },
    products: [],
    serialUnits: [],
    movements: [],
    usersDir: [],
    suppliers: [],
    importOrders: [],
    customers: [],
    sales: [],
    expenses: [],
    ledgerEntries: [],
    financialSettings: {
      vatRatePercent: 15,
      defaultCurrency: 'ETB',
      updatedAt: '2026-01-01T00:00:00.000Z',
    },
    auditLogs: [],
    updatedAt: '2026-01-01T00:00:00.000Z',
  });

  for (let i = 1; i < MAX_PIN_ATTEMPTS; i++) {
    const attempt = await unlockPinEncryptedCache('uid-test', '0000');
    assert.equal(attempt.ok, false);
    if (!attempt.ok) {
      assert.equal(attempt.wiped, false);
      assert.equal(attempt.remainingAttempts, MAX_PIN_ATTEMPTS - i);
    }
  }

  const finalAttempt = await unlockPinEncryptedCache('uid-test', '0000');
  assert.equal(finalAttempt.ok, false);
  if (!finalAttempt.ok) {
    assert.equal(finalAttempt.wiped, true);
    assert.equal(finalAttempt.remainingAttempts, 0);
  }
  assert.equal(store.size, 0);
});
