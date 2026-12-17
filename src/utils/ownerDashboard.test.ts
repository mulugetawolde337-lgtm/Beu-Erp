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
import { applyLocalInitialSetup, applyLocalSeedSampleCompany } from './localStateEngine';
import { computeFinancialSummary } from './phase234Logic';
import { canAccessView, canViewUsersDirectory, getPermissionsForRole } from './rbac';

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

test('canAccessView and canViewUsersDirectory enforce per-role workspace isolation', () => {
  const spPerms = getPermissionsForRole(UserRole.SALESPERSON, true);
  assert.equal(canAccessView('dashboard', UserRole.SALESPERSON, spPerms), true);
  assert.equal(canAccessView('phase3_sales', UserRole.SALESPERSON, spPerms), true);
  assert.equal(canAccessView('warranty_service', UserRole.SALESPERSON, spPerms), true);
  assert.equal(canAccessView('users', UserRole.SALESPERSON, spPerms), false);
  assert.equal(canAccessView('reports', UserRole.SALESPERSON, spPerms), false);
  assert.equal(canAccessView('movements', UserRole.SALESPERSON, spPerms), false);
  assert.equal(canAccessView('phase2_imports', UserRole.SALESPERSON, spPerms), false);
  assert.equal(canAccessView('phase4_finance', UserRole.SALESPERSON, spPerms), false);
  assert.equal(canAccessView('activity', UserRole.SALESPERSON, spPerms), false);
  assert.equal(canAccessView('dashboard_drilldown', UserRole.SALESPERSON, spPerms), false);
  assert.equal(canAccessView('admin_backup', UserRole.SALESPERSON, spPerms), false);
  assert.equal(canViewUsersDirectory(UserRole.SALESPERSON), false);

  const smPerms = getPermissionsForRole(UserRole.SALES_MANAGER, true);
  assert.equal(canAccessView('phase3_sales', UserRole.SALES_MANAGER, smPerms), true);
  assert.equal(canAccessView('reports', UserRole.SALES_MANAGER, smPerms), true);
  assert.equal(canAccessView('movements', UserRole.SALES_MANAGER, smPerms), false);
  assert.equal(canAccessView('users', UserRole.SALES_MANAGER, smPerms), false);
  assert.equal(canAccessView('phase2_imports', UserRole.SALES_MANAGER, smPerms), false);
  assert.equal(canAccessView('phase4_finance', UserRole.SALES_MANAGER, smPerms), false);

  const whEmpPerms = getPermissionsForRole(UserRole.WAREHOUSE_EMPLOYEE, true);
  assert.equal(canAccessView('movements', UserRole.WAREHOUSE_EMPLOYEE, whEmpPerms), true);
  assert.equal(canAccessView('inventory', UserRole.WAREHOUSE_EMPLOYEE, whEmpPerms), true);
  assert.equal(canAccessView('phase3_sales', UserRole.WAREHOUSE_EMPLOYEE, whEmpPerms), false);
  assert.equal(canAccessView('phase2_imports', UserRole.WAREHOUSE_EMPLOYEE, whEmpPerms), false);
  assert.equal(canAccessView('reports', UserRole.WAREHOUSE_EMPLOYEE, whEmpPerms), false);
  assert.equal(canAccessView('users', UserRole.WAREHOUSE_EMPLOYEE, whEmpPerms), false);
  assert.equal(canViewUsersDirectory(UserRole.WAREHOUSE_EMPLOYEE), false);

  const whMgrPerms = getPermissionsForRole(UserRole.WAREHOUSE_MANAGER, true);
  assert.equal(canAccessView('phase2_imports', UserRole.WAREHOUSE_MANAGER, whMgrPerms), true);
  assert.equal(canAccessView('reports', UserRole.WAREHOUSE_MANAGER, whMgrPerms), true);
  assert.equal(canAccessView('phase3_sales', UserRole.WAREHOUSE_MANAGER, whMgrPerms), false);
  assert.equal(canAccessView('users', UserRole.WAREHOUSE_MANAGER, whMgrPerms), false);

  const accPerms = getPermissionsForRole(UserRole.ACCOUNTANT, true);
  assert.equal(canAccessView('phase4_finance', UserRole.ACCOUNTANT, accPerms), true);
  assert.equal(canAccessView('dashboard_drilldown', UserRole.ACCOUNTANT, accPerms), true);
  assert.equal(canAccessView('users', UserRole.ACCOUNTANT, accPerms), false);
  assert.equal(canAccessView('activity', UserRole.ACCOUNTANT, accPerms), false);
  assert.equal(canAccessView('admin_backup', UserRole.ACCOUNTANT, accPerms), false);

  const adminPerms = getPermissionsForRole(UserRole.SUPER_ADMIN, true);
  assert.equal(canAccessView('users', UserRole.SUPER_ADMIN, adminPerms, false), true);
  assert.equal(canAccessView('admin_backup', UserRole.SUPER_ADMIN, adminPerms, false), true);
  assert.equal(canAccessView('admin_backup', UserRole.SUPER_ADMIN, adminPerms, true), false);
});

test('Local dashboard scopes Salesperson metrics strictly to own sales', () => {
  const now = new Date('2026-04-15T10:00:00Z');
  const baseSale: SaleRecord = {
    id: 's-own',
    documentNumber: 'INV-2026-000011',
    docType: 'Invoice',
    status: 'finalized',
    customerId: 'c1',
    customerName: 'Own Customer',
    customerTin: '',
    soldByUid: 'u-sp-1',
    soldByName: 'Abebe',
    soldByEmail: 'abebe@beu.et',
    soldByRole: UserRole.SALESPERSON,
    registeredByUid: 'u-sp-1',
    registeredByName: 'Abebe',
    items: [],
    subtotalEtb: 100_000,
    discountPercent: 0,
    taxRatePercent: 15,
    taxAmountEtb: 15_000,
    totalAmountEtb: 115_000,
    paidAmountEtb: 15_000,
    paymentStatus: 'Partial',
    paymentAccount: 'Bank',
    notes: '',
    finalizedAt: '2026-04-12T10:00:00Z',
    createdAt: '2026-04-12T10:00:00Z',
    updatedAt: '2026-04-12T10:00:00Z',
  };
  const otherSale: SaleRecord = {
    ...baseSale,
    id: 's-other',
    documentNumber: 'INV-2026-000012',
    soldByUid: 'u-sp-2',
    soldByName: 'Kebede',
    soldByEmail: 'kebede@beu.et',
    registeredByUid: 'u-sp-2',
    registeredByName: 'Kebede',
    subtotalEtb: 400_000,
    taxAmountEtb: 60_000,
    totalAmountEtb: 460_000,
    paidAmountEtb: 0,
  };
  const summary: FinancialSummary = {
    grossSalesRevenueEtb: 500_000,
    netSalesRevenueEtb: 500_000,
    cogsEtb: 0,
    grossProfitEtb: 0,
    totalExpensesEtb: 0,
    netProfitEtb: 0,
    cashBalanceEtb: 0,
    bankBalanceEtb: 0,
    accountsReceivableEtb: 560_000,
    accountsPayableEtb: 0,
    taxCollectedEtb: 75_000,
    invoiceCount: 2,
    quotationCount: 0,
    activeImportsCount: 0,
  };

  const spDash = buildLocalOwnerDashboard({
    role: UserRole.SALESPERSON,
    userId: 'u-sp-1',
    period: 'month',
    products: [],
    serialUnits: [],
    sales: [baseSale, otherSale],
    importOrders: [],
    expenses: [],
    auditLogs: [],
    financialSummary: summary,
    now,
  });

  assert.equal(spDash.scope, 'sales');
  assert.equal(spDash.sales_summary?.net_sales_etb, 100_000);
  assert.equal(spDash.sales_summary?.open_receivables_etb, 100_000);
  assert.equal(spDash.sales_summary?.invoice_count, 1);
});

test('applyLocalSeedSampleCompany builds active company KPIs with prior-month loss, credit notes, overdue AR, and alerts', async () => {
  const fixedNow = '2026-04-18T11:00:00.000Z';
  const setup = await applyLocalInitialSetup({
    companyName: 'BEU Demo Power PLC',
    companyEmail: 'demo@beu.et',
    phone: '+251 11 550 0000',
    address: 'Addis Ababa',
    adminDisplayName: 'Mulugeta Wolde',
    adminEmail: 'owner@beu.et',
    adminPassword: 'StrongPass@2026',
    preferredLanguage: 'en',
  });

  const seeded1 = applyLocalSeedSampleCompany(setup.workspace, setup.profile, fixedNow);
  assert.equal(seeded1.seeded, true);
  assert.equal(seeded1.workspace.products.length, 8);
  assert.equal(seeded1.workspace.importOrders?.length, 3);
  assert.ok((seeded1.workspace.expenses?.length ?? 0) >= 8);
  assert.ok(seeded1.workspace.sales?.some((s) => s.status === 'credited'));
  assert.ok(
    seeded1.workspace.sales?.some(
      (s) => s.status === 'draft' && (s.discountPercent ?? 0) > 5 && !s.discountApprovedBy,
    ),
  );

  // Idempotent on second call
  const seeded2 = applyLocalSeedSampleCompany(seeded1.workspace, setup.profile, fixedNow);
  assert.equal(seeded2.seeded, false);

  const ws = seeded1.workspace;
  const summary = computeFinancialSummary({
    sales: ws.sales ?? [],
    importOrders: ws.importOrders ?? [],
    expenses: ws.expenses ?? [],
    ledgerEntries: ws.ledgerEntries ?? [],
    customers: ws.customers ?? [],
    suppliers: ws.suppliers ?? [],
  });
  const dash = buildLocalOwnerDashboard({
    role: UserRole.SUPER_ADMIN,
    period: 'month',
    products: ws.products,
    serialUnits: ws.serialUnits,
    sales: ws.sales ?? [],
    importOrders: ws.importOrders ?? [],
    expenses: ws.expenses ?? [],
    auditLogs: ws.auditLogs,
    financialSummary: summary,
    now: new Date(fixedNow),
  });

  assert.equal(dash.scope, 'owner');
  assert.ok((dash.kpis?.sales.current_etb ?? 0) > 0);
  assert.ok((dash.kpis?.gross_profit.current_etb ?? 0) > 0);
  assert.ok((dash.kpis?.profit.current_etb ?? 0) > 0);
  assert.ok((dash.kpis?.profit.previous_etb ?? 0) < 0);
  assert.ok((dash.kpis?.receivables.current_etb ?? 0) > 0);
  assert.ok((dash.kpis?.receivables.overdue_etb ?? 0) > 0);
  assert.ok((dash.kpis?.payables.current_etb ?? 0) > 0);
  assert.ok(dash.trend.some((pt) => pt.net_profit_etb < 0));
  assert.ok(dash.trend.some((pt) => pt.net_profit_etb > 0));
  assert.ok(dash.attention_items.some((it) => it.id === 'discount_approval'));
  assert.ok(dash.attention_items.some((it) => it.id === 'overdue_receivables'));
  assert.ok(dash.attention_items.some((it) => it.id === 'low_stock'));
  assert.ok(dash.recent_activity.length > 0);
});

test('applyLocalSeedSampleCompany handles existing custom products and pre-flagged starter catalog safely', async () => {
  const setup = await applyLocalInitialSetup({
    companyName: 'BEU Test Corp',
    companyEmail: 'ops@beu.et',
    phone: '+251 11 550 0000',
    address: 'Addis Ababa',
    adminDisplayName: 'Admin',
    adminEmail: 'admin@beu.et',
    adminPassword: 'StrongPass@2026',
    preferredLanguage: 'en',
  });

  const wsWithCustom = {
    ...setup.workspace,
    seededStarterCatalog: true,
    products: [
      {
        id: 'custom-1',
        name: 'Custom Generator 45 kVA',
        brand: 'Perkins',
        modelNumber: 'CUST-45',
        equipmentType: EquipmentType.GENERATOR,
        category: 'Industrial Silent Canopy',
        specifications: '45 kVA',
        powerKva: 45,
        fuelType: FuelType.DIESEL,
        manufacturer: 'Perkins',
        purchaseCostEtb: 900_000,
        sellingPriceEtb: 1_250_000,
        quantityOnHand: 0,
        quantityReserved: 0,
        minStockLevel: 1,
        warehouseLocation: 'Kaliti Main Hub',
        stockStatus: StockStatus.OUT_OF_STOCK,
        imageUrl: '',
        isSerialized: true,
        createdByUid: setup.profile.uid,
        createdAt: '2026-04-01T00:00:00.000Z',
        updatedAt: '2026-04-01T00:00:00.000Z',
      },
    ],
  };

  const res = applyLocalSeedSampleCompany(wsWithCustom, setup.profile, '2026-04-18T11:00:00.000Z');
  assert.equal(res.seeded, true);
  assert.ok(res.workspace.products.some((p) => p.modelNumber === 'CUST-45'));
  assert.ok(res.workspace.products.some((p) => p.modelNumber === 'BEU-P250S'));
  assert.ok((res.workspace.expenses?.length ?? 0) >= 8);
});
