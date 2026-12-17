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
  extractEdgeFunctionError,
  mapEmployeeProvisionError,
  mapSupabaseAuthError,
  normalizePhoneToE164,
  parseSignInIdentifier,
  recordClientLoginAttempt,
  resetClientLoginRateLimiterForTest,
} from './supabaseAuthSecurity';
import { applyLocalCreateEmployee, authenticateLocalUser, LocalWorkspaceData } from './localStateEngine';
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

test('extracts real Edge Function error codes and maps employee provisioning errors accurately', async () => {
  const mfaHttpErr = {
    name: 'FunctionsHttpError',
    message: 'Edge Function returned a non-2xx status code',
    context: new Response(JSON.stringify({ error: 'MFA_REQUIRED' }), { status: 403 }),
  };
  const extractedMfa = await extractEdgeFunctionError(mfaHttpErr);
  assert.equal(extractedMfa.message, 'MFA_REQUIRED');
  assert.equal(mapEmployeeProvisionError(extractedMfa), 'errMfaRequired');

  const notFoundErr = {
    name: 'FunctionsHttpError',
    message: 'Edge Function returned a non-2xx status code',
    context: new Response(JSON.stringify({ message: 'Requested function was not found' }), {
      status: 404,
    }),
  };
  const extracted404 = await extractEdgeFunctionError(notFoundErr);
  assert.equal(extracted404.message, 'EDGE_FUNCTION_NOT_DEPLOYED');
  assert.equal(mapEmployeeProvisionError(extracted404), 'errEdgeFunctionNotDeployed');

  const sessionErr = {
    name: 'FunctionsHttpError',
    message: 'Edge Function returned a non-2xx status code',
    context: new Response(JSON.stringify({ msg: 'Invalid JWT' }), { status: 401 }),
  };
  const extracted401 = await extractEdgeFunctionError(sessionErr);
  assert.equal(extracted401.message, 'SESSION_EXPIRED');
  assert.equal(mapEmployeeProvisionError(extracted401), 'errSessionExpired');

  const fetchErr = {
    name: 'FunctionsFetchError',
    message: 'Failed to send a request to the Edge Function',
  };
  const extractedFetch = await extractEdgeFunctionError(fetchErr);
  assert.equal(extractedFetch.message, 'EDGE_FUNCTION_UNREACHABLE');
  assert.equal(mapEmployeeProvisionError(extractedFetch), 'errEdgeFunctionUnreachable');

  assert.equal(
    mapEmployeeProvisionError(new Error('EMAIL_ALREADY_EXISTS')),
    'errEmailAlreadyInUse',
  );
  assert.equal(
    mapEmployeeProvisionError(new Error('auth/email-already-in-use')),
    'errEmailAlreadyInUse',
  );
  assert.equal(
    mapEmployeeProvisionError(new Error('PHONE_AUTH_DISABLED')),
    'errPhoneAuthDisabled',
  );
  assert.equal(mapEmployeeProvisionError(new Error('INVALID_EMAIL')), 'errInvalidEmail');
  assert.equal(
    mapEmployeeProvisionError(new Error('SERVER_NOT_CONFIGURED')),
    'errEdgeFunctionNotConfigured',
  );
  assert.equal(
    mapEmployeeProvisionError(new Error('ACCOUNT_DEACTIVATED')),
    'errAccountDeactivated',
  );
  assert.equal(
    mapEmployeeProvisionError(new Error('ACCOUNT_NOT_PROVISIONED')),
    'errAccountNotProvisioned',
  );
  assert.equal(
    mapEmployeeProvisionError(new Error('UNAUTHORIZED_ROLE')),
    'errNoPermission',
  );
  assert.equal(
    mapEmployeeProvisionError(new Error('PROFILE_LOOKUP_FAILED')),
    'errEmployeeCreateFailed',
  );
  assert.equal(
    mapEmployeeProvisionError(new Error('unexpected opaque server error')),
    'errEmployeeCreateFailed',
  );
});

test('staff-admin edge function and migration 022 distinguish config/RLS errors from UNAUTHORIZED_ROLE', async () => {
  const { readFileSync } = await import('node:fs');
  const { resolve } = await import('node:path');

  const edgeSrc = readFileSync(
    resolve(process.cwd(), 'supabase/functions/staff-admin/index.ts'),
    'utf8',
  );
  assert.match(edgeSrc, /SERVER_NOT_CONFIGURED/);
  assert.match(edgeSrc, /ACCOUNT_NOT_PROVISIONED/);
  assert.match(edgeSrc, /ACCOUNT_DEACTIVATED/);
  assert.match(edgeSrc, /PROFILE_LOOKUP_FAILED/);
  assert.match(edgeSrc, /callerClient/);
  assert.match(edgeSrc, /isServiceKeyOrPermissionError/);

  const mig022 = readFileSync(
    resolve(process.cwd(), 'supabase/migrations/022_staff_admin_service_role_grants.sql'),
    'utf8',
  );
  assert.match(mig022, /GRANT\s+SELECT,\s*INSERT,\s*UPDATE\s+ON\s+public\.profiles\s+TO\s+service_role/i);
  assert.match(mig022, /GRANT\s+SELECT,\s*INSERT\s+ON\s+public\.audit_log\s+TO\s+service_role/i);
  assert.match(mig022, /CREATE\s+POLICY\s+profiles_service_role_all\s+ON\s+public\.profiles/i);
  assert.match(mig022, /CREATE\s+POLICY\s+audit_log_service_role_all\s+ON\s+public\.audit_log/i);
});

test('Cloud sample company seeder imports all stock via PO receipts with zero unjournaled opening stock', async () => {
  const { readFileSync } = await import('node:fs');
  const { resolve } = await import('node:path');

  const seedSrc = readFileSync(
    resolve(process.cwd(), 'src/services/supabaseSampleData.ts'),
    'utf8',
  );
  assert.match(seedSrc, /quantityOnHand:\s*0/);
  assert.match(seedSrc, /createPurchaseOrderV2Supabase/);
  assert.match(seedSrc, /advanceImportOrderStatusSupabase/);
  assert.match(seedSrc, /receivePurchaseOrderPartialSupabase/);
  assert.match(seedSrc, /recordImportPaymentFxSupabase/);
  assert.match(seedSrc, /finalizeInvoiceSupabase/);
  assert.match(seedSrc, /issueCreditNoteSupabase/);
  assert.match(seedSrc, /confirmDeliveryNoteSupabase/);
  assert.match(seedSrc, /recordServiceSupabase/);
  assert.match(seedSrc, /resolveWarrantyClaimSupabase/);
  assert.match(seedSrc, /createExpenseSupabase/);
  assert.equal(seedSrc.includes('Hawassa Regional Warehouse'), false);
  assert.equal(seedSrc.includes("serviceType: 'scheduled_maintenance'"), false);
  assert.equal(seedSrc.includes("serviceType: 'installation'"), false);
  assert.match(seedSrc, /isIncompleteSampleResume/);
  assert.match(seedSrc, /fetchSupabaseExpenses/);
  assert.match(seedSrc, /existingPoByNotes/);
  assert.match(seedSrc, /existingSaleByNotes/);
  assert.match(seedSrc, /isFullSampleAlreadyLoaded/);
  assert.match(seedSrc, /hasRealNonSampleActivity/);
  assert.match(seedSrc, /hasUnreceivedSamplePo/);
});

test('formatPhase2Error maps RPC error codes accurately without masking unexpected errors as errRequiredFields', async () => {
  const { formatPhase2Error } = await import('../services/supabasePhase2');
  const { TRANSLATIONS } = await import('../i18n/translations');

  assert.equal(
    formatPhase2Error(new Error('INVALID_SERVICE_TYPE'), 'en'),
    TRANSLATIONS.en.errInvalidServiceType,
  );
  assert.equal(
    formatPhase2Error(new Error('MFA_REQUIRED'), 'en'),
    TRANSLATIONS.en.errMfaRequired,
  );
  assert.equal(
    formatPhase2Error(new Error('WARRANTY_NOT_STARTED: Warranty begins on delivery confirmation.'), 'en'),
    TRANSLATIONS.en.errWarrantyPendingDelivery,
  );
  assert.equal(
    formatPhase2Error(new Error('duplicate key value violates unique constraint'), 'en'),
    'duplicate key value violates unique constraint',
  );
  assert.equal(
    formatPhase2Error(new Error('WORK_DESCRIPTION_REQUIRED'), 'en'),
    TRANSLATIONS.en.errRequiredFields,
  );
});

test('local employee creation supports phone-only and email+phone staff without errAuthGeneric', async () => {
  const admin: RoleScopedWorkspaceCache['profile'] = {
    uid: 'admin-1',
    email: 'admin@beu.et',
    displayName: 'Founder Admin',
    role: UserRole.SUPER_ADMIN,
    department: 'Executive Management',
    isActive: true,
    preferredLanguage: 'en',
    createdAt: '2026-01-01T00:00:00.000Z',
    updatedAt: '2026-01-01T00:00:00.000Z',
  };

  const baseWs: LocalWorkspaceData = {
    version: 1,
    activeMode: 'local',
    language: 'en',
    currentUserId: admin.uid,
    products: [],
    serialUnits: [],
    movements: [],
    users: [admin],
    credentials: {},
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
  };

  const created = await applyLocalCreateEmployee(baseWs, admin, {
    displayName: 'Dawit Bekele',
    email: '',
    phone: '0911223344',
    role: UserRole.SALESPERSON,
    department: 'Sales & Commercial',
    setupMode: 'initial_password',
    initialPassword: 'BeuStaff@2026#1',
  });

  const signedIn = await authenticateLocalUser(created.workspace, '0911223344', 'BeuStaff@2026#1');
  assert.equal(signedIn.uid, created.newUid);
  assert.equal(signedIn.email, '+251911223344');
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
