import assert from 'node:assert/strict';
import test from 'node:test';
import {
  AuditLog,
  EquipmentType,
  ExpenseRecord,
  FinancialSummary,
  FuelType,
  ImportOrder,
  Product,
  SaleRecord,
  SerialUnit,
  StockStatus,
  UserProfile,
  UserRole,
} from '../types/erp';
import { formatAuditEventPlain } from './auditFormatter';
import {
  calculateDeltaPercent,
  canViewOwnerActivityFeed,
  formatCompactEtb,
  formatExactEtb,
  isOwnerDashboardRole,
} from './dashboardFormatters';
import { buildLocalActivityFeed, buildLocalOwnerDashboard } from './localDashboardEngine';

test('Compact and exact ETB formatters work in both English and Amharic', () => {
  assert.equal(formatCompactEtb(1_610_000, 'en'), '1.6M ETB');
  assert.equal(formatCompactEtb(1_610_000, 'am'), '1.6 ሚ. ብር');
  assert.equal(formatCompactEtb(-250_000, 'en'), '-250K ETB');
  assert.equal(formatCompactEtb(8_500, 'en'), '8,500 ETB');

  assert.equal(formatExactEtb(1_610_000, 'en'), '1,610,000 ETB');
  assert.equal(formatExactEtb(1_610_000, 'am'), '1,610,000 ብር');
});

test('Delta percent calculator computes up, down, flat, and zero-base trends', () => {
  assert.deepEqual(calculateDeltaPercent(120, 100), {
    direction: 'up',
    percent: 20,
    formatted: '+20%',
  });
  assert.deepEqual(calculateDeltaPercent(80, 100), {
    direction: 'down',
    percent: -20,
    formatted: '-20%',
  });
  assert.deepEqual(calculateDeltaPercent(50, 50), {
    direction: 'flat',
    percent: 0,
    formatted: '0%',
  });
  assert.deepEqual(calculateDeltaPercent(500, 0), {
    direction: 'up',
    percent: null,
    formatted: '+100%',
  });
});

test('Audit event formatter produces plain sentences in EN and AM with Ethiopia timestamps', () => {
  const now = new Date('2026-04-10T15:00:00+03:00');
  const event = {
    id: 'ev-1',
    actor_uid: 'u-sales',
    actor_name: 'Abebe',
    actor_role: 'salesperson',
    action: 'SALE_FINALIZED',
    entity_type: 'sale',
    entity_id: 's-1',
    summary: 'Finalized invoice',
    metadata: {
      document_number: 'INV-2026-000123',
      total_amount_etb: 1610000,
    },
    created_at: '2026-04-10T14:32:00+03:00',
  };

  assert.equal(
    formatAuditEventPlain(event, 'en', now),
    'Abebe (Salesperson) finalized invoice INV-2026-000123, 1,610,000 ETB, today 14:32',
  );
  assert.match(formatAuditEventPlain(event, 'am', now), /ዛሬ 14:32$/);
  assert.match(formatAuditEventPlain(event, 'am', now), /1,610,000 ብር/);
});

test('Role helpers isolate Accountant from Activity feed while keeping Owner KPI access', () => {
  assert.equal(isOwnerDashboardRole(UserRole.SUPER_ADMIN), true);
  assert.equal(isOwnerDashboardRole(UserRole.GENERAL_MANAGER), true);
  assert.equal(isOwnerDashboardRole(UserRole.ACCOUNTANT), true);
  assert.equal(isOwnerDashboardRole(UserRole.SALESPERSON), false);
  assert.equal(isOwnerDashboardRole(UserRole.WAREHOUSE_EMPLOYEE), false);

  assert.equal(canViewOwnerActivityFeed(UserRole.SUPER_ADMIN), true);
  assert.equal(canViewOwnerActivityFeed(UserRole.GENERAL_MANAGER), true);
  assert.equal(canViewOwnerActivityFeed(UserRole.ACCOUNTANT), false);
  assert.equal(canViewOwnerActivityFeed(UserRole.SALESPERSON), false);
});

test('Local Owner Dashboard computes 6 KPIs, red loss sign, and Accountant audit isolation', () => {
  const now = new Date('2026-04-15T10:00:00Z');
  const products: Product[] = [
    {
      id: 'p1',
      name: '50kVA Diesel Generator',
      brand: 'Perkins',
      modelNumber: 'P50',
      equipmentType: EquipmentType.GENERATOR,
      category: 'Industrial Generators',
      specifications: '50kVA',
      powerKva: 50,
      fuelType: FuelType.DIESEL,
      manufacturer: 'Perkins',
      purchaseCostEtb: 400_000,
      sellingPriceEtb: 500_000,
      minStockLevel: 2,
      warehouseLocation: 'Kaliti Main Hub',
      quantityOnHand: 1,
      quantityReserved: 0,
      stockStatus: StockStatus.LOW_STOCK,
      imageUrl: '',
      isSerialized: true,
      createdByUid: 'u-admin',
      createdAt: '2026-01-01T00:00:00Z',
      updatedAt: '2026-04-01T00:00:00Z',
    },
  ];
  const serialUnits: SerialUnit[] = [];
  const sales: SaleRecord[] = [
    {
      id: 's1',
      documentNumber: 'INV-2026-000010',
      docType: 'Invoice',
      status: 'finalized',
      customerId: 'c1',
      customerName: 'Ethio Build',
      customerTin: '0011223344',
      soldByUid: 'u-sp',
      soldByName: 'Abebe',
      soldByEmail: 'abebe@beu.et',
      soldByRole: UserRole.SALESPERSON,
      registeredByUid: 'u-sp',
      registeredByName: 'Abebe',
      items: [
        {
          productId: 'p1',
          productName: '50kVA Diesel Generator',
          modelNumber: 'P50',
          quantity: 1,
          unitPriceEtb: 500_000,
          unitCostEtb: 400_000,
          lineTotalEtb: 500_000,
          serialNumbers: ['SN-1'],
        },
      ],
      subtotalEtb: 500_000,
      discountPercent: 0,
      taxRatePercent: 15,
      taxAmountEtb: 75_000,
      totalAmountEtb: 575_000,
      paidAmountEtb: 200_000,
      paymentStatus: 'Partial',
      paymentAccount: 'Bank',
      notes: '',
      finalizedAt: '2026-04-10T10:00:00Z',
      createdAt: '2026-04-10T10:00:00Z',
      updatedAt: '2026-04-10T10:00:00Z',
    },
  ];
  const importOrders: ImportOrder[] = [];
  // Expenses exceed gross profit (100k gross - 250k expense = -150k loss)
  const expenses: ExpenseRecord[] = [
    {
      id: 'e1',
      category: 'Warehouse Rent',
      description: 'Showroom Rent',
      amountEtb: 250_000,
      paymentMethod: 'Bank Transfer',
      account: 'Bank',
      referenceCode: 'EXP-1',
      incurredDate: '2026-04-05',
      recordedByUid: 'u-acc',
      recordedByName: 'Selam',
      recordedByEmail: 'selam@beu.et',
      createdAt: '2026-04-05T08:00:00Z',
    },
  ];
  const auditLogs: AuditLog[] = [
    {
      id: 'a1',
      actorUid: 'u-sp',
      actorEmail: 'Abebe',
      actorRole: UserRole.SALESPERSON,
      action: 'SALE_FINALIZED',
      entityType: 'Sale',
      entityId: 's1',
      summary: 'Finalized INV-2026-000010',
      createdAt: '2026-04-10T10:00:00Z',
    },
  ];
  const usersDir: UserProfile[] = [];
  const financialSummary: FinancialSummary = {
    grossSalesRevenueEtb: 500_000,
    netSalesRevenueEtb: 500_000,
    cogsEtb: 400_000,
    grossProfitEtb: 100_000,
    totalExpensesEtb: 250_000,
    netProfitEtb: -150_000,
    cashBalanceEtb: 100_000,
    bankBalanceEtb: 900_000,
    accountsReceivableEtb: 375_000,
    accountsPayableEtb: 120_000,
    taxCollectedEtb: 75_000,
    invoiceCount: 1,
    quotationCount: 0,
    activeImportsCount: 0,
  };

  const gmDash = buildLocalOwnerDashboard({
    role: UserRole.GENERAL_MANAGER,
    period: 'month',
    products,
    serialUnits,
    sales,
    importOrders,
    expenses,
    auditLogs,
    financialSummary,
    now,
  });

  assert.equal(gmDash.scope, 'owner');
  assert.equal(gmDash.kpis?.sales.current_etb, 500_000);
  assert.equal(gmDash.kpis?.gross_profit.current_etb, 100_000);
  assert.equal(gmDash.kpis?.profit.current_etb, -150_000);
  assert.equal(gmDash.kpis?.cash_bank.current_etb, 1_000_000);
  assert.equal(gmDash.kpis?.receivables.current_etb, 375_000);
  assert.equal(gmDash.kpis?.payables.current_etb, 120_000);
  assert.equal(gmDash.recent_activity.length, 1);

  const accDash = buildLocalOwnerDashboard({
    role: UserRole.ACCOUNTANT,
    period: 'month',
    products,
    serialUnits,
    sales,
    importOrders,
    expenses,
    auditLogs,
    financialSummary,
    now,
  });

  assert.equal(accDash.scope, 'owner');
  assert.equal(accDash.kpis?.profit.current_etb, -150_000);
  assert.deepEqual(accDash.recent_activity, []);

  assert.throws(
    () =>
      buildLocalActivityFeed({
        role: UserRole.ACCOUNTANT,
        auditLogs,
        usersDir,
      }),
    /UNAUTHORIZED_ROLE/,
  );

  const gmFeed = buildLocalActivityFeed({
    role: UserRole.GENERAL_MANAGER,
    auditLogs,
    usersDir,
  });
  assert.equal(gmFeed.events.length, 1);
});
