import test from 'node:test';
import assert from 'node:assert/strict';
import {
  applyLocalCompanyUpdate,
  applyLocalCreateEmployee,
  applyLocalInitialSetup,
  applyLocalPasswordChange,
  applyLocalProductRegistration,
  applyLocalProductUpdate,
  applyLocalResetEmployeeAccess,
  applyLocalSeedStarterCatalog,
  applyLocalStockOperation,
  applyLocalUpdateEmployee,
  authenticateLocalUser,
  createDefaultCompanyProfile,
  createDefaultLocalUsers,
  mapInventoryErrorCode,
  parseLocalWorkspaceBackup,
} from './localStateEngine';
import {
  hashLocalPassword,
  shouldFallbackToLocalSetup,
  verifyLocalPassword,
} from './localAuth';
import {
  EquipmentType,
  FuelType,
  MovementType,
  SerialStatus,
  StockStatus,
  UserRole,
} from '../types/erp';

const users = createDefaultLocalUsers();
const admin = users[0];

const emptyState = {
  products: [],
  serialUnits: [],
  movements: [],
  auditLogs: [],
};

test('applyLocalProductRegistration creates product, normalized serials, opening movement, and audit log', () => {
  const next = applyLocalProductRegistration(
    emptyState,
    admin,
    {
      name: 'BEU PowerMax 100 kVA',
      brand: 'Cummins',
      modelNumber: 'BEU-C100',
      category: 'Industrial Silent Canopy',
      specifications: '400V 50Hz ATS Ready',
      powerKva: 100,
      fuelType: FuelType.DIESEL,
      manufacturer: 'Cummins Inc',
      purchaseCostEtb: 1850000,
      sellingPriceEtb: 2350000,
      quantityOnHand: 2,
      minStockLevel: 1,
      warehouseLocation: 'Kaliti Hub',
      imageUrl: '',
      isSerialized: true,
      serialNumbers: [' sn-off-001 ', 'sn-off-002'],
    },
    '2026-12-13T10:00:00.000Z',
  );

  assert.equal(next.products.length, 1);
  assert.equal(next.products[0].stockStatus, StockStatus.IN_STOCK);
  assert.equal(next.serialUnits.length, 2);
  assert.equal(next.serialUnits[0].serialNumber, 'SN-OFF-001');
  assert.equal(next.serialUnits[1].serialNumber, 'SN-OFF-002');
  assert.equal(next.movements.length, 1);
  assert.equal(next.movements[0].movementType, MovementType.RECEIVE);
  assert.equal(next.auditLogs.length, 1);
  assert.equal(next.auditLogs[0].action, 'CREATE_PRODUCT');

  // Duplicate serial check
  assert.throws(
    () =>
      applyLocalProductRegistration(next, admin, {
        name: 'Another Model',
        brand: 'Perkins',
        modelNumber: 'BEU-P50',
        category: 'Portable Diesel',
        specifications: '220V',
        powerKva: 50,
        fuelType: FuelType.DIESEL,
        manufacturer: 'Perkins',
        purchaseCostEtb: 900000,
        sellingPriceEtb: 1200000,
        quantityOnHand: 1,
        minStockLevel: 1,
        warehouseLocation: 'Kaliti Hub',
        imageUrl: '',
        isSerialized: true,
        serialNumbers: ['SN-OFF-001'],
      }),
    /ALREADY_EXISTS/,
  );
});

test('applyLocalProductUpdate recalculates stock status and syncs serial unit metadata', () => {
  const registered = applyLocalProductRegistration(emptyState, admin, {
    name: 'BEU PowerMax 100 kVA',
    brand: 'Cummins',
    modelNumber: 'BEU-C100',
    category: 'Industrial Silent Canopy',
    specifications: '400V',
    powerKva: 100,
    fuelType: FuelType.DIESEL,
    manufacturer: 'Cummins Inc',
    purchaseCostEtb: 1850000,
    sellingPriceEtb: 2350000,
    quantityOnHand: 2,
    minStockLevel: 1,
    warehouseLocation: 'Kaliti Hub',
    imageUrl: '',
    isSerialized: true,
    serialNumbers: ['SN-UPD-001', 'SN-UPD-002'],
  });

  const updated = applyLocalProductUpdate(registered, admin, registered.products[0], {
    name: 'BEU PowerMax 110 kVA Prime',
    brand: 'Cummins',
    modelNumber: 'BEU-C110',
    category: 'Industrial Silent Canopy',
    specifications: '400V Updated',
    powerKva: 110,
    fuelType: FuelType.DIESEL,
    manufacturer: 'Cummins Inc',
    purchaseCostEtb: 1950000,
    sellingPriceEtb: 2450000,
    minStockLevel: 2, // 2 available <= minStockLevel 2 -> LOW_STOCK
    imageUrl: '',
  });

  assert.equal(updated.products[0].stockStatus, StockStatus.LOW_STOCK);
  assert.equal(updated.products[0].modelNumber, 'BEU-C110');
  assert.equal(updated.serialUnits[0].productName, 'BEU PowerMax 110 kVA Prime');
  assert.equal(updated.serialUnits[0].powerKva, 110);
  assert.equal(updated.auditLogs[0].action, 'UPDATE_PRODUCT');
});

test('applyLocalStockOperation handles receive, reserve, release, transfer, adjustments, and rejections', () => {
  const s1 = applyLocalProductRegistration(emptyState, admin, {
    name: 'BEU Silent 60 kVA',
    brand: 'Deutz',
    modelNumber: 'BEU-D60',
    category: 'Industrial Silent Canopy',
    specifications: '400V',
    powerKva: 60,
    fuelType: FuelType.DIESEL,
    manufacturer: 'Deutz',
    purchaseCostEtb: 1100000,
    sellingPriceEtb: 1450000,
    quantityOnHand: 1,
    minStockLevel: 1,
    warehouseLocation: 'Kaliti Hub',
    imageUrl: '',
    isSerialized: true,
    serialNumbers: ['SN-OP-001'],
  });

  // 1. Receive 1 more unit with new serial
  const s2 = applyLocalStockOperation(s1, admin, {
    product: s1.products[0],
    movementType: MovementType.RECEIVE,
    quantity: 1,
    reason: 'New port container arrival',
    referenceCode: 'PO-101',
    selectedSerials: [],
    newSerials: ['sn-op-002'],
  });
  assert.equal(s2.products[0].quantityOnHand, 2);
  assert.equal(s2.serialUnits.length, 2);

  // 2. Reserve SN-OP-001
  const s3 = applyLocalStockOperation(s2, admin, {
    product: s2.products[0],
    movementType: MovementType.RESERVE,
    quantity: 1,
    reason: 'Customer quotation #45',
    selectedSerials: ['SN-OP-001'],
    newSerials: [],
  });
  assert.equal(s3.products[0].quantityReserved, 1);
  assert.equal(
    s3.serialUnits.find((u) => u.serialNumber === 'SN-OP-001')?.status,
    SerialStatus.RESERVED,
  );

  // Reject over-reserving (> available 1)
  assert.throws(
    () =>
      applyLocalStockOperation(s3, admin, {
        product: s3.products[0],
        movementType: MovementType.RESERVE,
        quantity: 2,
        reason: 'Too many',
        selectedSerials: ['SN-OP-002'],
        newSerials: [],
      }),
    /INSUFFICIENT_AVAILABLE_STOCK/,
  );

  // 3. Release SN-OP-001
  const s4 = applyLocalStockOperation(s3, admin, {
    product: s3.products[0],
    movementType: MovementType.RELEASE,
    quantity: 1,
    reason: 'Quote expired',
    selectedSerials: ['SN-OP-001'],
    newSerials: [],
  });
  assert.equal(s4.products[0].quantityReserved, 0);
  assert.equal(
    s4.serialUnits.find((u) => u.serialNumber === 'SN-OP-001')?.status,
    SerialStatus.IN_STOCK,
  );

  // Reject transfer to same warehouse
  assert.throws(
    () =>
      applyLocalStockOperation(s4, admin, {
        product: s4.products[0],
        movementType: MovementType.TRANSFER,
        quantity: 1,
        toLocation: 'Kaliti Hub',
        reason: 'Same hub',
        selectedSerials: ['SN-OP-001'],
        newSerials: [],
      }),
    /SAME_WAREHOUSE/,
  );

  // 4. Valid transfer to Bole Showroom
  const s5 = applyLocalStockOperation(s4, admin, {
    product: s4.products[0],
    movementType: MovementType.TRANSFER,
    quantity: 1,
    toLocation: 'Bole Showroom',
    reason: 'Display staging',
    selectedSerials: ['SN-OP-001'],
    newSerials: [],
  });
  assert.equal(s5.products[0].warehouseLocation, 'Bole Showroom');
  assert.equal(
    s5.serialUnits.find((u) => u.serialNumber === 'SN-OP-001')?.warehouseLocation,
    'Bole Showroom',
  );

  // 5. Negative adjustment marks selected serial as DAMAGED
  const s6 = applyLocalStockOperation(s5, admin, {
    product: s5.products[0],
    movementType: MovementType.ADJUSTMENT,
    quantity: -1,
    reason: 'Shipping damage inspection',
    selectedSerials: ['SN-OP-002'],
    newSerials: [],
  });
  assert.equal(s6.products[0].quantityOnHand, 1);
  assert.equal(
    s6.serialUnits.find((u) => u.serialNumber === 'SN-OP-002')?.status,
    SerialStatus.DAMAGED,
  );

  // 6. Positive adjustment adds new serial
  const s7 = applyLocalStockOperation(s6, admin, {
    product: s6.products[0],
    movementType: MovementType.ADJUSTMENT,
    quantity: 1,
    reason: 'Found extra unit during audit',
    selectedSerials: [],
    newSerials: ['SN-OP-003'],
  });
  assert.equal(s7.products[0].quantityOnHand, 2);
  assert.ok(s7.serialUnits.some((u) => u.serialNumber === 'SN-OP-003'));
});

test('mapInventoryErrorCode and parseLocalWorkspaceBackup validate and map cleanly', () => {
  assert.equal(
    mapInventoryErrorCode(new Error('INSUFFICIENT_AVAILABLE_STOCK')),
    'errInsufficientStock',
  );
  assert.equal(mapInventoryErrorCode(new Error('SAME_WAREHOUSE')), 'errSameWarehouse');
  assert.equal(mapInventoryErrorCode(new Error('ALREADY_EXISTS')), 'errDuplicateSerials');
  assert.equal(mapInventoryErrorCode(new Error('permission-denied')), 'errPermissionDenied');

  assert.equal(parseLocalWorkspaceBackup('not-json'), null);
  assert.equal(parseLocalWorkspaceBackup(JSON.stringify({ products: 'bad' })), null);

  const validJson = JSON.stringify({
    version: 1,
    activeMode: 'local',
    language: 'am',
    currentUserId: admin.uid,
    company: {
      companyName: 'Nile Energy & Pumps PLC',
      businessSubtitle: 'Generator & Water Pump Import & Distribution',
      registrationNumber: 'TIN-9911',
      phone: '+251 11 555 1111',
      address: 'Addis Ababa',
      isConfigured: true,
      updatedAt: '2026-12-13T09:00:00.000Z',
    },
    products: [
      {
        id: 'p1',
        name: 'BEU Backup Gen',
        modelNumber: 'BEU-B10',
        quantityOnHand: 3,
      },
    ],
    serialUnits: [],
    movements: [],
    users,
    auditLogs: [],
  });
  const parsed = parseLocalWorkspaceBackup(validJson);
  assert.ok(parsed);
  assert.equal(parsed.language, 'am');
  assert.equal(parsed.products[0].name, 'BEU Backup Gen');
  assert.equal(parsed.activeMode, 'local');
  assert.equal(parsed.company?.companyName, 'Nile Energy & Pumps PLC');
  assert.equal(parsed.company?.isConfigured, true);
});

test('company profile update and water pump product lifecycle persist in local state', () => {
  const defaultCompany = createDefaultCompanyProfile();
  assert.equal(defaultCompany.isConfigured, false);

  assert.throws(
    () =>
      applyLocalCompanyUpdate([], admin, {
        companyName: ' ',
        businessSubtitle: 'Import',
      }),
    /COMPANY_NAME_REQUIRED/,
  );

  const companyResult = applyLocalCompanyUpdate([], admin, {
    companyName: 'Rift Valley Power & Water PLC',
    businessSubtitle: 'Diesel Generators & Solar Water Pumps',
    registrationNumber: 'TIN-12345',
    phone: '+251 11 500 2200',
    address: 'Kaliti, Addis Ababa',
  });
  assert.equal(companyResult.company.companyName, 'Rift Valley Power & Water PLC');
  assert.equal(companyResult.company.isConfigured, true);
  assert.equal(companyResult.auditLogs[0].action, 'UPDATE_COMPANY_PROFILE');

  const regPump = applyLocalProductRegistration(
    { ...emptyState, auditLogs: companyResult.auditLogs },
    admin,
    {
      name: 'BEU HelioSub 7.5 kW Solar Borehole Pump',
      brand: 'Grundfos',
      modelNumber: 'BEU-WSP75',
      equipmentType: EquipmentType.WATER_PUMP,
      category: 'Solar Borehole Submersible Pump',
      specifications: '7.5 kW MPPT DC/AC',
      powerKva: 7.5,
      fuelType: FuelType.SOLAR,
      manufacturer: 'Grundfos',
      purchaseCostEtb: 420000,
      sellingPriceEtb: 560000,
      quantityOnHand: 1,
      minStockLevel: 1,
      warehouseLocation: 'Kaliti Hub',
      imageUrl: '',
      isSerialized: true,
      serialNumbers: ['WP-SOL-001'],
    },
  );
  assert.equal(regPump.products[0].equipmentType, EquipmentType.WATER_PUMP);
  assert.equal(regPump.products[0].fuelType, FuelType.SOLAR);

  const editedPump = applyLocalProductUpdate(regPump, admin, regPump.products[0], {
    name: 'BEU HelioSub 11 kW Electric Pump',
    brand: 'Grundfos',
    modelNumber: 'BEU-WSP110',
    equipmentType: EquipmentType.WATER_PUMP,
    category: 'Electric Submersible Borehole Pump',
    specifications: '11 kW 380V',
    powerKva: 11,
    fuelType: FuelType.ELECTRIC,
    manufacturer: 'Grundfos',
    purchaseCostEtb: 480000,
    sellingPriceEtb: 630000,
    minStockLevel: 1,
    imageUrl: '',
  });
  assert.equal(editedPump.products[0].fuelType, FuelType.ELECTRIC);
  assert.equal(editedPump.serialUnits[0].powerKva, 11);
});

test('local password hashing and Firebase fallback detection work deterministically', async () => {
  const hashed = await hashLocalPassword('StrongPass@2026');
  assert.ok(hashed.salt.length >= 16);
  assert.ok(hashed.hash.startsWith('pbkdf2:') || hashed.hash.startsWith('sha256:'));
  assert.equal(await verifyLocalPassword('StrongPass@2026', hashed.salt, hashed.hash), true);
  assert.equal(await verifyLocalPassword('WrongPass@2026', hashed.salt, hashed.hash), false);

  assert.equal(shouldFallbackToLocalSetup({ code: 'auth/operation-not-allowed' }), true);
  assert.equal(shouldFallbackToLocalSetup(new Error('auth/network-request-failed')), true);
  assert.equal(shouldFallbackToLocalSetup(new Error('Failed to fetch')), true);
  assert.equal(shouldFallbackToLocalSetup({ code: 'auth/wrong-password' }), false);
});

test('offline setup, login, employee management, password updates, and starter catalog run locally without Firebase', async () => {
  const setup = await applyLocalInitialSetup({
    companyName: 'Addis Power Systems PLC',
    companyEmail: 'info@addispower.et',
    phone: '+251 11 550 0000',
    address: 'Bole, Addis Ababa',
    adminDisplayName: 'Abebe Bikila',
    adminEmail: 'admin@addispower.et',
    adminPassword: 'StrongPass@2026',
    preferredLanguage: 'en',
  });

  assert.equal(setup.workspace.activeMode, 'local');
  assert.equal(setup.company.isConfigured, true);
  assert.equal(setup.profile.role, UserRole.SUPER_ADMIN);

  // Valid login succeeds
  const signedInAdmin = await authenticateLocalUser(
    setup.workspace,
    'ADMIN@addispower.et',
    'StrongPass@2026',
  );
  assert.equal(signedInAdmin.uid, setup.profile.uid);

  // Wrong password throws auth/invalid-credential
  await assert.rejects(
    () => authenticateLocalUser(setup.workspace, 'admin@addispower.et', 'WrongPass@2026'),
    /auth\/invalid-credential/,
  );

  // Seed starter catalog (8 models: generators & water pumps) once
  const seeded1 = applyLocalSeedStarterCatalog(setup.workspace, setup.profile);
  assert.equal(seeded1.seeded, true);
  assert.equal(seeded1.workspace.products.length, 8);
  assert.ok(
    seeded1.workspace.products.some((p) => p.equipmentType === EquipmentType.WATER_PUMP),
  );
  const seeded2 = applyLocalSeedStarterCatalog(seeded1.workspace, setup.profile);
  assert.equal(seeded2.seeded, false);

  // Super Admin creates Warehouse Manager offline
  const createdEmp = await applyLocalCreateEmployee(seeded1.workspace, setup.profile, {
    displayName: 'Dawit Bekele',
    email: 'dawit@addispower.et',
    role: UserRole.WAREHOUSE_MANAGER,
    department: 'Kaliti Logistics',
    setupMode: 'initial_password',
    initialPassword: 'TempUser#2026',
  });
  assert.equal(createdEmp.workspace.users.length, 2);

  const empLogin = await authenticateLocalUser(
    createdEmp.workspace,
    'dawit@addispower.et',
    'TempUser#2026',
  );
  assert.equal(empLogin.mustChangePassword, true);

  // Employee updates password locally -> clears mustChangePassword
  const updatedPwWs = await applyLocalPasswordChange(
    createdEmp.workspace,
    empLogin,
    'PersonalNew#2026',
  );
  const empAfterPw = await authenticateLocalUser(
    updatedPwWs,
    'dawit@addispower.et',
    'PersonalNew#2026',
  );
  assert.equal(empAfterPw.mustChangePassword, false);

  // Super Admin resets employee access offline -> temp password works
  const resetRes = await applyLocalResetEmployeeAccess(
    updatedPwWs,
    setup.profile,
    empAfterPw,
    'ResetTemp#2026',
  );
  const empAfterReset = await authenticateLocalUser(
    resetRes.workspace,
    'dawit@addispower.et',
    'ResetTemp#2026',
  );
  assert.equal(empAfterReset.mustChangePassword, true);

  // Super Admin suspends employee -> login rejected with ACCOUNT_DEACTIVATED
  const suspendedWs = applyLocalUpdateEmployee(
    resetRes.workspace,
    setup.profile,
    empAfterReset,
    UserRole.WAREHOUSE_MANAGER,
    'Kaliti Logistics',
    false,
  );
  await assert.rejects(
    () => authenticateLocalUser(suspendedWs, 'dawit@addispower.et', 'ResetTemp#2026'),
    /ACCOUNT_DEACTIVATED/,
  );

  // Cannot downgrade bootstrap Super Admin
  assert.throws(
    () =>
      applyLocalUpdateEmployee(
        suspendedWs,
        empAfterReset,
        setup.profile,
        UserRole.SALESPERSON,
        'Sales',
        true,
      ),
    /UNAUTHORIZED_ROLE|CANNOT_MODIFY_BOOTSTRAP_ADMIN/,
  );
});

