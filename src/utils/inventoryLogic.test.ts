import test from 'node:test';
import assert from 'node:assert/strict';
import {
  calculateStockOperation,
  computeDashboardMetrics,
  computeStockStatus,
  getAvailableQuantity,
  getPowerUnitLabel,
  inferEquipmentType,
  normalizeSerialNumber,
  productsToCsv,
  validateSerialList,
} from './inventoryLogic';
import { getPermissionsForRole } from './rbac';
import {
  EquipmentType,
  FuelType,
  MovementType,
  Product,
  SerialStatus,
  StockStatus,
  UserRole,
} from '../types/erp';
import { translateEnumLabel, TRANSLATIONS } from '../i18n/translations';

const sampleProduct: Product = {
  id: 'p1',
  name: 'BEU PowerLine 250 kVA',
  brand: 'Perkins',
  modelNumber: 'BEU-P250S',
  category: 'Industrial Silent Canopy',
  specifications: '400V 3-phase',
  powerKva: 250,
  fuelType: FuelType.DIESEL,
  manufacturer: 'Perkins UK',
  purchaseCostEtb: 4000000,
  sellingPriceEtb: 5000000,
  quantityOnHand: 5,
  quantityReserved: 2,
  minStockLevel: 2,
  warehouseLocation: 'Kaliti Hub',
  imageUrl: '',
  isSerialized: true,
  stockStatus: StockStatus.IN_STOCK,
  createdByUid: 'u1',
  createdAt: '2026-12-01T00:00:00.000Z',
  updatedAt: '2026-12-01T00:00:00.000Z',
};

test('available quantity and stock status compute accurately', () => {
  assert.equal(getAvailableQuantity(5, 2), 3);
  assert.equal(computeStockStatus(5, 2, 2), StockStatus.IN_STOCK);
  assert.equal(computeStockStatus(4, 2, 2), StockStatus.LOW_STOCK);
  assert.equal(computeStockStatus(2, 2, 2), StockStatus.OUT_OF_STOCK);
  assert.equal(computeStockStatus(0, 0, 2), StockStatus.OUT_OF_STOCK);
});

test('prevents reserving or transferring unavailable stock', () => {
  const reserveTooMany = calculateStockOperation(sampleProduct, {
    movementType: MovementType.RESERVE,
    quantity: 4, // available is 3
    reason: 'Sales hold',
  });
  assert.equal(reserveTooMany.ok, false);
  assert.equal(reserveTooMany.errorCode, 'INSUFFICIENT_AVAILABLE_STOCK');

  const reserveValid = calculateStockOperation(sampleProduct, {
    movementType: MovementType.RESERVE,
    quantity: 2,
    reason: 'Customer quotation',
  });
  assert.equal(reserveValid.ok, true);
  assert.equal(reserveValid.nextQuantityReserved, 4);
  assert.equal(reserveValid.nextStockStatus, StockStatus.LOW_STOCK);
});

test('blocks negative adjustment below reserved quantity', () => {
  const blocked = calculateStockOperation(sampleProduct, {
    movementType: MovementType.ADJUSTMENT,
    quantity: -4, // 5 - 4 = 1 < 2 reserved
    reason: 'Audit correction',
  });
  assert.equal(blocked.ok, false);
  assert.equal(blocked.errorCode, 'NEGATIVE_STOCK_BLOCKED');

  const allowed = calculateStockOperation(sampleProduct, {
    movementType: MovementType.ADJUSTMENT,
    quantity: -1, // 5 - 1 = 4 >= 2 reserved
    reason: 'Audit correction',
  });
  assert.equal(allowed.ok, true);
  assert.equal(allowed.nextQuantityOnHand, 4);
});

test('enforces warehouse transfer destination and difference', () => {
  const sameWh = calculateStockOperation(sampleProduct, {
    movementType: MovementType.TRANSFER,
    quantity: 1,
    toLocation: 'Kaliti Hub',
    reason: 'Relocation',
  });
  assert.equal(sameWh.ok, false);
  assert.equal(sameWh.errorCode, 'SAME_WAREHOUSE');

  const validTransfer = calculateStockOperation(sampleProduct, {
    movementType: MovementType.TRANSFER,
    quantity: 2,
    toLocation: 'Bole Showroom',
    reason: 'Showroom staging',
  });
  assert.equal(validTransfer.ok, true);
  assert.equal(validTransfer.nextWarehouseLocation, 'Bole Showroom');
});

test('serial number normalization and duplicate validation', () => {
  assert.equal(normalizeSerialNumber(' sn-beu-001 '), 'SN-BEU-001');

  const existing = new Set(['SN-BEU-001']);
  const dupResult = validateSerialList(['SN-BEU-001', 'SN-BEU-002'], 2, existing);
  assert.equal(dupResult.valid, false);
  assert.equal(dupResult.errorCode, 'ALREADY_EXISTS');

  const mismatch = validateSerialList(['SN-BEU-002'], 2, existing);
  assert.equal(mismatch.valid, false);
  assert.equal(mismatch.errorCode, 'COUNT_MISMATCH');

  const valid = validateSerialList(['sn-beu-002', 'sn-beu-003'], 2, existing);
  assert.equal(valid.valid, true);
  assert.deepEqual(valid.normalized, ['SN-BEU-002', 'SN-BEU-003']);
});

test('dashboard metrics compute totals directly from products and serial units, and zero valuation unless authorized', () => {
  const testProducts = [
    sampleProduct,
    {
      ...sampleProduct,
      id: 'p2',
      quantityOnHand: 0,
      quantityReserved: 0,
      warehouseLocation: 'Adama Depot',
      category: 'Portable Diesel',
    },
  ];
  const testSerials = [
    {
      id: 'SN-1',
      serialNumber: 'SN-1',
      productId: 'p1',
      productName: sampleProduct.name,
      modelNumber: sampleProduct.modelNumber,
      powerKva: 250,
      warehouseLocation: 'Kaliti Hub',
      status: SerialStatus.IN_STOCK,
      purchaseCostEtb: 4000000,
      notes: '',
      createdByUid: 'u1',
      createdAt: '2026-12-01T00:00:00.000Z',
      updatedAt: '2026-12-01T00:00:00.000Z',
    },
  ];

  const hiddenValuation = computeDashboardMetrics(testProducts, testSerials);
  assert.equal(hiddenValuation.totalGeneratorsOnHand, 5);
  assert.equal(hiddenValuation.totalReservedGenerators, 2);
  assert.equal(hiddenValuation.totalAvailableGenerators, 3);
  assert.equal(hiddenValuation.totalInventoryValueEtb, 0);
  assert.equal(hiddenValuation.warehouseBreakdown.every((w) => w.valueEtb === 0), true);
  assert.equal(hiddenValuation.outOfStockCount, 1);
  assert.equal(hiddenValuation.serializedUnitCount, 1);

  const metrics = computeDashboardMetrics(testProducts, testSerials, true);
  assert.equal(metrics.totalInventoryValueEtb, 20000000);
  assert.equal(metrics.warehouseBreakdown.some((w) => w.valueEtb === 20000000), true);
});

test('RBAC matrix enforces strict role boundaries', () => {
  const admin = getPermissionsForRole(UserRole.SUPER_ADMIN);
  assert.equal(admin.canManageUsers, true);
  assert.equal(admin.canAdjustStock, true);

  const salesperson = getPermissionsForRole(UserRole.SALESPERSON);
  assert.equal(salesperson.canRegisterProduct, false);
  assert.equal(salesperson.canViewPurchaseCosts, false);
  assert.equal(salesperson.canReserveStock, true);

  const suspended = getPermissionsForRole(UserRole.SUPER_ADMIN, false);
  assert.equal(suspended.canManageUsers, false);
});

test('CSV export neutralizes spreadsheet formula injection', () => {
  const csv = productsToCsv([{ ...sampleProduct, name: '=CMD|calc' }], false);
  assert.ok(csv.includes('"\'=CMD|calc"'));
});

test('equipment type inference and power unit formatting support generators and water pumps', () => {
  assert.equal(inferEquipmentType(sampleProduct), EquipmentType.GENERATOR);
  assert.equal(getPowerUnitLabel(sampleProduct), 'kVA');

  const legacyPump: Product = {
    ...sampleProduct,
    id: 'wp1',
    name: 'BEU AquaFlow 30 kW',
    category: 'Diesel Irrigation Pump',
    powerKva: 30,
    equipmentType: undefined,
  };
  assert.equal(inferEquipmentType(legacyPump), EquipmentType.WATER_PUMP);
  assert.equal(getPowerUnitLabel(legacyPump), 'kW');

  const explicitSolarPump: Product = {
    ...legacyPump,
    equipmentType: EquipmentType.WATER_PUMP,
    category: 'Solar Borehole Submersible Pump',
    fuelType: FuelType.SOLAR,
    powerKva: 7.5,
  };
  const csv = productsToCsv([sampleProduct, explicitSolarPump], false, 'Abyssinia Power & Water PLC');
  assert.ok(csv.includes('"Company"'));
  assert.ok(csv.includes('"Abyssinia Power & Water PLC"'));
  assert.ok(csv.includes('"Water Pump"'));
  assert.ok(csv.includes('"7.5 kW"'));
  assert.ok(csv.includes('"250 kVA"'));
});

test('English and Amharic translation dictionaries have exact key parity and enum labels', () => {
  const enKeys = Object.keys(TRANSLATIONS.en).sort();
  const amKeys = Object.keys(TRANSLATIONS.am).sort();
  assert.deepEqual(enKeys, amKeys);

  assert.equal(translateEnumLabel('en', 'Water Pump'), 'Water Pump');
  assert.equal(translateEnumLabel('am', 'Water Pump'), 'የውሃ ፓምፕ');
  assert.equal(translateEnumLabel('am', 'Generator'), 'ጀነሬተር');
  assert.equal(translateEnumLabel('am', 'Solar'), 'ሶላር');
  assert.equal(translateEnumLabel('am', 'Electric'), 'ኤሌክትሪክ');
});
