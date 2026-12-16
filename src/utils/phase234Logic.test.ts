import test from 'node:test';
import assert from 'node:assert/strict';
import {
  allocateImportLandedCosts,
  calculateSaleTotals,
  computeFinancialSummary,
  computeSalePaymentStatus,
  summarizeSalesBySeller,
} from './phase234Logic';
import {
  applyLocalAdvanceImportStatus,
  applyLocalConvertQuotationToInvoice,
  applyLocalCreateCustomer,
  applyLocalCreateExpense,
  applyLocalCreateImportOrder,
  applyLocalCreateSale,
  applyLocalCreateSupplier,
  applyLocalInitialSetup,
  applyLocalReceiveImportOrder,
  applyLocalRecordImportPayment,
  applyLocalRecordSalePayment,
  applyLocalSeedStarterCatalog,
  applyLocalUpdateFinancialSettings,
  parseLocalWorkspaceBackup,
} from './localStateEngine';
import { getPermissionsForRole } from './serverPolicy';
import {
  MovementType,
  SerialStatus,
  UserProfile,
  UserRole,
} from '../types/erp';

function makeActor(overrides: Partial<UserProfile>): UserProfile {
  return {
    uid: 'user-1',
    email: 'staff@beu-erp.local',
    displayName: 'Staff User',
    role: UserRole.SUPER_ADMIN,
    department: 'Operations',
    isActive: true,
    preferredLanguage: 'en',
    createdAt: '2026-12-10T08:00:00.000Z',
    updatedAt: '2026-12-10T08:00:00.000Z',
    ...overrides,
  };
}

test('allocateImportLandedCosts distributes freight, customs, and other costs proportionally', () => {
  const result = allocateImportLandedCosts({
    items: [
      {
        productId: 'p1',
        productName: 'Gen 100kVA',
        modelNumber: 'G100',
        isSerialized: true,
        quantity: 2,
        unitForeignCost: 10000,
      },
      {
        productId: 'p2',
        productName: 'Pump 30kW',
        modelNumber: 'P30',
        isSerialized: true,
        quantity: 2,
        unitForeignCost: 5000,
      },
    ],
    exchangeRateToEtb: 120,
    freightCostEtb: 180000,
    customsDutyEtb: 120000,
    otherCostsEtb: 60000,
  });

  // Subtotal = (2*10000*120) + (2*5000*120) = 2,400,000 + 1,200,000 = 3,600,000
  // Extra = 360,000 (10% of FOB)
  assert.equal(result.subtotalEtb, 3600000);
  assert.equal(result.totalAdditionalEtb, 360000);
  assert.equal(result.totalLandedCostEtb, 3960000);
  // G100: (2,400,000 + 240,000) / 2 = 1,320,000 per unit
  assert.equal(result.items[0].unitLandedCostEtb, 1320000);
  // P30: (1,200,000 + 120,000) / 2 = 660,000 per unit
  assert.equal(result.items[1].unitLandedCostEtb, 660000);

  // Ugly non-divisible overhead (1000 across 3 equal 1000 FOB lines => 333.33 + 333.33 + 333.34 = 1000.00)
  const ugly = allocateImportLandedCosts({
    items: [
      { productId: 'a', productName: 'A', modelNumber: 'A1', isSerialized: false, quantity: 1, unitForeignCost: 10 },
      { productId: 'b', productName: 'B', modelNumber: 'B1', isSerialized: false, quantity: 1, unitForeignCost: 10 },
      { productId: 'c', productName: 'C', modelNumber: 'C1', isSerialized: false, quantity: 1, unitForeignCost: 10 },
    ],
    exchangeRateToEtb: 100,
    freightCostEtb: 1000,
    customsDutyEtb: 0,
    otherCostsEtb: 0,
  });
  const sumLineTotal = Number(ugly.items.reduce((s, it) => s + (it.lineLandedTotalEtb ?? 0), 0).toFixed(2));
  const sumOverhead = Number(ugly.items.reduce((s, it) => s + (it.allocatedOverheadEtb ?? 0), 0).toFixed(2));
  assert.equal(sumOverhead, 1000);
  assert.equal(sumLineTotal, ugly.totalLandedCostEtb);
  assert.equal(ugly.items[2].allocatedOverheadEtb, 333.34);
});

test('Phase 2-4 full lifecycle: import receipt, serial-locked sale with seller attribution, payments, expenses, P&L, and backup restore', async () => {
  const setup = await applyLocalInitialSetup({
    companyName: 'Abyssinia Power & Pumps PLC',
    companyEmail: 'sales@abyssinia.et',
    phone: '+251 11 600 0000',
    address: 'Bole, Addis Ababa',
    adminDisplayName: 'Kaleb Mekonnen',
    adminEmail: 'kaleb@abyssinia.et',
    adminPassword: 'StrongPass@2026',
    preferredLanguage: 'en',
  });

  const admin = setup.profile;
  const salesRep = makeActor({
    uid: 'sales-hanna',
    email: 'hanna@abyssinia.et',
    displayName: 'Hanna Tesfaye',
    role: UserRole.SALESPERSON,
    department: 'Sales',
  });
  const accountant = makeActor({
    uid: 'acc-yonas',
    email: 'yonas@abyssinia.et',
    displayName: 'Yonas Kebede',
    role: UserRole.ACCOUNTANT,
    department: 'Finance',
  });

  let ws = applyLocalSeedStarterCatalog(
    {
      ...setup.workspace,
      users: [...setup.workspace.users, salesRep, accountant],
    },
    admin,
  ).workspace;

  // Phase 2: Register supplier and create import PO
  ws = applyLocalCreateSupplier(ws, admin, {
    name: 'Perkins Power Global',
    country: 'United Kingdom',
    contactPerson: 'Arthur Grant',
    phone: '+44 20 7946 0000',
    email: 'exports@perkins-global.example',
    currency: 'USD',
    paymentTerms: 'LC 60 Days',
  });
  const supplier = (ws.suppliers ?? [])[0];
  assert.ok(supplier);

  const pumpProduct = ws.products.find((p) => p.id === 'prod-wp-solar-75');
  assert.ok(pumpProduct);
  const initialPumpQty = pumpProduct.quantityOnHand;

  ws = applyLocalCreateImportOrder(ws, admin, {
    supplierId: supplier.id,
    currency: 'USD',
    exchangeRateToEtb: 120,
    freightCostEtb: 30000,
    customsDutyEtb: 20000,
    otherCostsEtb: 10000,
    warehouseLocation: 'Adama Logistics Depot',
    notes: 'Q1 solar pump batch',
    items: [
      {
        productId: pumpProduct.id,
        quantity: 2,
        unitForeignCost: 4000,
      },
    ],
  });
  const po = (ws.importOrders ?? [])[0];
  assert.equal(po.status, 'Ordered');
  // 2 * 4000 * 120 = 960,000 merchandise FOB (+ 60,000 overhead = 1,020,000 landed -> 510,000 landed per unit)
  assert.equal(po.totalLandedCostEtb, 1020000);
  assert.equal((ws.suppliers ?? [])[0].totalPayableEtb, 960000);

  ws = applyLocalAdvanceImportStatus(ws, admin, po.id, 'Customs Clearance');
  assert.equal((ws.importOrders ?? [])[0].status, 'Customs Clearance');

  // Receive shipment into warehouse with 2 new serials
  ws = applyLocalReceiveImportOrder(ws, admin, po.id, {
    [pumpProduct.id]: ['SN-IMP-WSP-01', 'SN-IMP-WSP-02'],
  });
  assert.equal((ws.importOrders ?? [])[0].status, 'Received');
  const updatedPump = ws.products.find((p) => p.id === pumpProduct.id)!;
  assert.equal(updatedPump.quantityOnHand, initialPumpQty + 2);
  assert.ok(ws.serialUnits.some((u) => u.serialNumber === 'SN-IMP-WSP-01'));

  // Accountant pays 400,000 ETB toward import PO
  ws = applyLocalRecordImportPayment(ws, accountant, po.id, 400000, 'Bank', 'TT-001');
  assert.equal((ws.importOrders ?? [])[0].paidAmountEtb, 400000);
  assert.equal((ws.suppliers ?? [])[0].totalPayableEtb, 560000);

  // Phase 3: Create customer & Quotation, then convert to Invoice sold by Hanna Tesfaye
  const custRes = applyLocalCreateCustomer(ws, salesRep, {
    name: 'Awash Agro-Processing PLC',
    customerType: 'Corporate',
    tinNumber: '0049182736',
    phone: '+251 91 122 3344',
    email: 'procurement@awashagro.et',
    address: 'Adama Industrial Zone',
  });
  ws = custRes.workspace;
  const customer = custRes.customer;

  // Salesperson creates a quotation first (stock must NOT be deducted yet)
  const quoteRes = applyLocalCreateSale(ws, salesRep, {
    docType: 'Quotation',
    customerId: customer.id,
    applyTax: true,
    initialPaidEtb: 0,
    paymentAccount: 'Bank',
    items: [
      {
        productId: pumpProduct.id,
        quantity: 1,
        unitPriceEtb: 700000,
        serialNumbers: [],
      },
    ],
  });
  ws = quoteRes.workspace;
  assert.equal(quoteRes.sale.paymentStatus, 'Quotation');
  assert.equal(quoteRes.sale.soldByUid, salesRep.uid);
  assert.equal(quoteRes.sale.soldByName, 'Hanna Tesfaye');
  assert.equal(ws.products.find((p) => p.id === pumpProduct.id)!.quantityOnHand, initialPumpQty + 2);

  // Convert quotation to serial-locked Invoice -> deducts stock & locks serial SN-IMP-WSP-01
  const invRes = applyLocalConvertQuotationToInvoice(ws, salesRep, quoteRes.sale.id, {
    [pumpProduct.id]: ['SN-IMP-WSP-01'],
  });
  ws = invRes.workspace;
  const invoice = invRes.invoice;
  assert.equal(invoice.docType, 'Invoice');
  assert.equal(invoice.subtotalEtb, 700000);
  assert.equal(invoice.taxAmountEtb, 105000); // 15% VAT
  assert.equal(invoice.totalAmountEtb, 805000);
  assert.equal(invoice.paymentStatus, 'Unpaid');
  assert.equal(invoice.soldByUid, salesRep.uid);
  assert.equal(invoice.soldByName, 'Hanna Tesfaye');
  assert.equal(invoice.soldByEmail, 'hanna@abyssinia.et');

  // Verify SerialUnit reflects Sold status, buyer, and Sold By salesperson
  const soldSerial = ws.serialUnits.find((u) => u.serialNumber === 'SN-IMP-WSP-01')!;
  assert.equal(soldSerial.status, SerialStatus.SOLD);
  assert.equal(soldSerial.soldToCustomerName, 'Awash Agro-Processing PLC');
  assert.equal(soldSerial.soldByName, 'Hanna Tesfaye');
  assert.equal(soldSerial.soldByEmail, 'hanna@abyssinia.et');
  assert.equal(soldSerial.saleInvoiceId, invoice.documentNumber);

  // Verify MovementType.SALE created and attributed to seller
  const saleMovement = ws.movements[0];
  assert.equal(saleMovement.movementType, MovementType.SALE);
  assert.equal(saleMovement.performedByUid, salesRep.uid);
  assert.equal(saleMovement.quantityDelta, -1);

  // Reject double-selling the same serial number
  assert.throws(
    () =>
      applyLocalCreateSale(ws, salesRep, {
        docType: 'Invoice',
        customerId: customer.id,
        applyTax: true,
        initialPaidEtb: 0,
        paymentAccount: 'Cash',
        items: [
          {
            productId: pumpProduct.id,
            quantity: 1,
            unitPriceEtb: 700000,
            serialNumbers: ['SN-IMP-WSP-01'],
          },
        ],
      }),
    /SERIAL_NOT_AVAILABLE/,
  );

  // Accountant records partial payment of 500,000 ETB -> status becomes Partial
  ws = applyLocalRecordSalePayment(ws, accountant, invoice.id, 500000, 'Bank', 'DEP-882');
  const updatedInv = (ws.sales ?? []).find((s) => s.id === invoice.id)!;
  assert.equal(updatedInv.paymentStatus, 'Partial');
  assert.equal(updatedInv.paidAmountEtb, 500000);
  assert.equal((ws.customers ?? [])[0].outstandingBalanceEtb, 305000);

  // Salesperson cannot record payments or expenses
  assert.throws(
    () => applyLocalRecordSalePayment(ws, salesRep, invoice.id, 1000, 'Cash'),
    /UNAUTHORIZED_ROLE/,
  );
  assert.throws(
    () =>
      applyLocalCreateExpense(ws, salesRep, {
        category: 'Fuel & Logistics',
        description: 'Delivery truck diesel',
        amountEtb: 12000,
        paymentMethod: 'Cash',
        account: 'Cash',
        incurredDate: '2026-12-15',
      }),
    /UNAUTHORIZED_ROLE/,
  );

  // Phase 4: Accountant records operating expense & adjusts VAT rate
  ws = applyLocalCreateExpense(ws, accountant, {
    category: 'Warehouse Rent',
    description: 'Kaliti Hub monthly lease',
    amountEtb: 85000,
    paymentMethod: 'Bank Transfer',
    account: 'Bank',
    referenceCode: 'RENT-DEC',
    incurredDate: '2026-12-15',
  });
  ws = applyLocalUpdateFinancialSettings(ws, accountant, 15);

  const summary = computeFinancialSummary({
    sales: ws.sales ?? [],
    importOrders: ws.importOrders ?? [],
    expenses: ws.expenses ?? [],
    ledgerEntries: ws.ledgerEntries ?? [],
    customers: ws.customers ?? [],
    suppliers: ws.suppliers ?? [],
  });

  // Net revenue (excl VAT) = 700,000; COGS = 510,000; Gross profit = 190,000; Expenses = 85,000; Net Profit = 105,000
  assert.equal(summary.grossSalesRevenueEtb, 805000);
  assert.equal(summary.taxCollectedEtb, 105000);
  assert.equal(summary.netSalesRevenueEtb, 700000);
  assert.equal(summary.cogsEtb, 510000);
  assert.equal(summary.grossProfitEtb, 190000);
  assert.equal(summary.totalExpensesEtb, 85000);
  assert.equal(summary.netProfitEtb, 105000);
  assert.equal(summary.accountsReceivableEtb, 305000);
  assert.equal(summary.accountsPayableEtb, 560000);
  // Bank ledger: +500,000 (sale payment) - 400,000 (import payment) - 85,000 (expense) = 15,000
  assert.equal(summary.bankBalanceEtb, 15000);

  // Seller leaderboard attribution check
  const leaderboard = summarizeSalesBySeller(ws.sales ?? []);
  assert.equal(leaderboard.length, 1);
  assert.equal(leaderboard[0].soldByName, 'Hanna Tesfaye');
  assert.equal(leaderboard[0].unitsSold, 1);
  assert.equal(leaderboard[0].totalSalesEtb, 805000);

  // Backup roundtrip preserves all Phase 2-4 records
  const restored = parseLocalWorkspaceBackup(JSON.stringify(ws));
  assert.ok(restored);
  assert.equal(restored.suppliers?.length, 1);
  assert.equal(restored.importOrders?.length, 1);
  assert.equal(restored.customers?.length, 1);
  assert.equal(restored.sales?.length, 1);
  assert.equal(restored.sales?.[0].soldByName, 'Hanna Tesfaye');
  assert.equal(restored.expenses?.length, 1);
  assert.equal(restored.ledgerEntries?.length, 3);
  assert.equal(restored.financialSettings?.vatRatePercent, 15);
});

test('Phase 2-4 RBAC permissions matrix enforces role boundaries', () => {
  const sp = getPermissionsForRole(UserRole.SALESPERSON, true);
  assert.equal(sp.canRegisterSales, true);
  assert.equal(sp.canReassignSeller, false);
  assert.equal(sp.canManageImports, false);
  assert.equal(sp.canManageExpenses, false);

  const sm = getPermissionsForRole(UserRole.SALES_MANAGER, true);
  assert.equal(sm.canRegisterSales, true);
  assert.equal(sm.canReassignSeller, true);
  assert.equal(sm.canRecordPayments, true);

  const acc = getPermissionsForRole(UserRole.ACCOUNTANT, true);
  assert.equal(acc.canViewFinance, true);
  assert.equal(acc.canManageExpenses, true);
  assert.equal(acc.canRecordPayments, true);
  assert.equal(acc.canRegisterSales, false);

  const whEmp = getPermissionsForRole(UserRole.WAREHOUSE_EMPLOYEE, true);
  assert.equal(whEmp.canViewImports, true);
  assert.equal(whEmp.canManageImports, false);
  assert.equal(whEmp.canRegisterSales, false);

  const totals = calculateSaleTotals({
    items: [
      {
        productId: 'p1',
        productName: 'Gen',
        modelNumber: 'G1',
        quantity: 2,
        unitPriceEtb: 1000,
        unitCostEtb: 700,
        serialNumbers: [],
      },
    ],
    taxRatePercent: 15,
    applyTax: false,
  });
  assert.equal(totals.totalAmountEtb, 2000);
  assert.equal(computeSalePaymentStatus('Invoice', 2000, 2000), 'Paid');
  assert.equal(computeSalePaymentStatus('Invoice', 2000, 500), 'Partial');
  assert.equal(computeSalePaymentStatus('Invoice', 2000, 0), 'Unpaid');
});
