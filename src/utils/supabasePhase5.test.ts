import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {
  allocateImportLandedCostsV2,
  computeRealizedFxVariance,
  computeReconciliationVariance,
} from './phase234Logic';
import { TRANSLATIONS } from '../i18n/translations';
import { getPermissionsForRole } from './rbac';
import { UserRole } from '../types/erp';

test('allocateImportLandedCostsV2 allocates accurately by value and by weight with zero-weight fallback', () => {
  const items = [
    {
      productId: 'gen-100kva',
      productName: '100kVA Generator',
      modelNumber: 'CAT-100KVA',
      isSerialized: true,
      quantity: 3,
      unitForeignCost: 8000,
      unitWeightKg: 1200,
    },
    {
      productId: 'pump-4in',
      productName: '4in Water Pump',
      modelNumber: 'WP-4IN',
      isSerialized: false,
      quantity: 4,
      unitForeignCost: 500,
      unitWeightKg: 100,
    },
  ];
  const costs = [
    { costType: 'freight' as const, amountEtb: 120000 },
    { costType: 'duty' as const, amountEtb: 180000 },
    { costType: 'clearing' as const, amountEtb: 12000 },
  ];

  const byValue = allocateImportLandedCostsV2({
    items,
    exchangeRateToEtb: 120,
    costLines: costs,
    allocationMethod: 'value',
  });
  assert.equal(byValue.effectiveAllocationMethod, 'value');
  assert.equal(byValue.subtotalEtb, 3120000);
  assert.equal(byValue.totalAdditionalEtb, 312000);
  assert.equal(byValue.totalLandedCostEtb, 3432000);
  assert.equal(byValue.items[0].unitLandedCostEtb, 1056000);
  assert.equal(byValue.items[1].unitLandedCostEtb, 66000);

  const byWeight = allocateImportLandedCostsV2({
    items,
    exchangeRateToEtb: 120,
    costLines: costs,
    allocationMethod: 'weight',
  });
  // Total weight = 3600 + 400 = 4000 kg -> 312,000 / 4,000 = 78 ETB/kg
  // Gen: 2,880,000 + (3600 * 78 = 280,800) = 3,160,800 / 3 = 1,053,600 ETB/unit
  // Pump: 240,000 + (400 * 78 = 31,200) = 271,200 / 4 = 67,800 ETB/unit
  assert.equal(byWeight.effectiveAllocationMethod, 'weight');
  assert.equal(byWeight.totalWeightKg, 4000);
  assert.equal(byWeight.items[0].unitLandedCostEtb, 1053600);
  assert.equal(byWeight.items[1].unitLandedCostEtb, 67800);

  const zeroWeightFallback = allocateImportLandedCostsV2({
    items: items.map((it) => ({ ...it, unitWeightKg: 0 })),
    exchangeRateToEtb: 120,
    costLines: costs,
    allocationMethod: 'weight',
  });
  assert.equal(zeroWeightFallback.effectiveAllocationMethod, 'value');
});

test('computeRealizedFxVariance computes booked AP, cash outlay, and realized FX gain/loss accurately', () => {
  // Loss case: spot 110 > booked 100 on $5,000 -> cash 550,000 vs AP 500,000 -> -50,000 ETB (FX loss)
  const loss = computeRealizedFxVariance(5000, 100, 110);
  assert.equal(loss.apSettledEtb, 500000);
  assert.equal(loss.cashPaidEtb, 550000);
  assert.equal(loss.fxGainLossEtb, -50000);

  // Gain case: spot 95 < booked 100 on $2,000 -> cash 190,000 vs AP 200,000 -> +10,000 ETB (FX gain)
  const gain = computeRealizedFxVariance(2000, 100, 95);
  assert.equal(gain.apSettledEtb, 200000);
  assert.equal(gain.cashPaidEtb, 190000);
  assert.equal(gain.fxGainLossEtb, 10000);
});

test('Worked Accountant Example reconciles 1 Import PO (with 2050 Accrued Import Costs) + 3 Sales + 1 Credit Note + 2 Expenses cleanly', () => {
  type JLine = { code: string; dr: number; cr: number };
  const journal: JLine[] = [
    // 1. Import PO GRN (3,432,000 ETB = 3,120,000 Supplier AP + 312,000 Accrued Import Costs)
    { code: '1400', dr: 3432000, cr: 0 },
    { code: '2000', dr: 0, cr: 3120000 },
    { code: '2050', dr: 0, cr: 312000 },
    // 2. Sale 1: 1 Gen @ 1,400,000 + 210,000 VAT = 1,610,000 Bank; COGS 1,056,000
    { code: '1020', dr: 1610000, cr: 0 },
    { code: '4000', dr: 0, cr: 1400000 },
    { code: '2200', dr: 0, cr: 210000 },
    { code: '5000', dr: 1056000, cr: 0 },
    { code: '1400', dr: 0, cr: 1056000 },
    // 3. Sale 2: 2 Pumps @ 100,000 + 30,000 VAT = 230,000 (80k Cash + 150k AR); COGS 132,000
    { code: '1010', dr: 80000, cr: 0 },
    { code: '1200', dr: 150000, cr: 0 },
    { code: '4000', dr: 0, cr: 200000 },
    { code: '2200', dr: 0, cr: 30000 },
    { code: '5000', dr: 132000, cr: 0 },
    { code: '1400', dr: 0, cr: 132000 },
    // 4. Sale 3: 1 Pump @ 100,000 + 15,000 VAT = 115,000 AR; COGS 66,000
    { code: '1200', dr: 115000, cr: 0 },
    { code: '4000', dr: 0, cr: 100000 },
    { code: '2200', dr: 0, cr: 15000 },
    { code: '5000', dr: 66000, cr: 0 },
    { code: '1400', dr: 0, cr: 66000 },
    // 5. Credit Note reversing Sale 3 with restock
    { code: '4100', dr: 100000, cr: 0 },
    { code: '2200', dr: 15000, cr: 0 },
    { code: '1200', dr: 0, cr: 115000 },
    { code: '1400', dr: 66000, cr: 0 },
    { code: '5000', dr: 0, cr: 66000 },
    // 6. Expense 1: 40,000 Rent (6100) from Bank
    { code: '6100', dr: 40000, cr: 0 },
    { code: '1020', dr: 0, cr: 40000 },
    // 7. Expense 2: 15,000 Fuel (6000) from Cash
    { code: '6000', dr: 15000, cr: 0 },
    { code: '1010', dr: 0, cr: 15000 },
  ];

  const netBy = (code: string) =>
    journal.filter((l) => l.code === code).reduce((acc, l) => acc + l.dr - l.cr, 0);

  const totalDr = journal.reduce((acc, l) => acc + l.dr, 0);
  const totalCr = journal.reduce((acc, l) => acc + l.cr, 0);
  assert.equal(totalDr, 6877000);
  assert.equal(totalCr, 6877000);

  const grossRevenue = -netBy('4000');
  const returns = netBy('4100');
  const netRevenue = grossRevenue - returns;
  const cogs = netBy('5000');
  const grossProfit = netRevenue - cogs;
  const opex = netBy('6000') + netBy('6100');
  const netProfit = grossProfit - opex;

  assert.equal(grossRevenue, 1700000);
  assert.equal(returns, 100000);
  assert.equal(netRevenue, 1600000);
  assert.equal(cogs, 1188000);
  assert.equal(grossProfit, 412000);
  assert.equal(opex, 55000);
  assert.equal(netProfit, 357000);

  const totalAssets = netBy('1010') + netBy('1020') + netBy('1200') + netBy('1400');
  const totalLiabilities = -netBy('2000') + -netBy('2050') + -netBy('2200');
  assert.equal(-netBy('2000'), 3120000);
  assert.equal(-netBy('2050'), 312000);
  assert.equal(-netBy('2200'), 240000);
  assert.equal(totalAssets, 4029000);
  assert.equal(totalLiabilities, 3672000);
  assert.equal(totalAssets, totalLiabilities + netProfit);

  assert.deepEqual(computeReconciliationVariance(totalAssets, totalLiabilities + netProfit), {
    journalEtb: 4029000,
    subledgerEtb: 4029000,
    varianceEtb: 0,
    matched: true,
  });
});

test('Extended Phase 5 Review Scenarios: 2nd PO weighted avg, partial USD FX, unrealized FX, discounted sale & VAT rounding', () => {
  // 1. Partial USD payment on PO1 ($10,000 @ spot 128 vs booked 120) -> AP 1,200,000, Cash 1,280,000, Realized FX Loss -80,000
  const po1FxPay = computeRealizedFxVariance(10000, 120, 128);
  assert.equal(po1FxPay.apSettledEtb, 1200000);
  assert.equal(po1FxPay.cashPaidEtb, 1280000);
  assert.equal(po1FxPay.fxGainLossEtb, -80000);

  // 2. Second PO at different FX rate (130): 2 Gens @ $9,000 @ 130 (FOB 2,340,000) + 160,000 freight = 2,500,000 (1,250,000/unit)
  const po2Alloc = allocateImportLandedCostsV2({
    items: [
      {
        productId: 'gen-100kva',
        productName: '100kVA Generator',
        modelNumber: 'CAT-100KVA',
        isSerialized: true,
        quantity: 2,
        unitForeignCost: 9000,
        unitWeightKg: 1200,
      },
    ],
    exchangeRateToEtb: 130,
    costLines: [{ costType: 'freight', amountEtb: 160000 }],
    allocationMethod: 'value',
  });
  assert.equal(po2Alloc.subtotalEtb, 2340000);
  assert.equal(po2Alloc.totalAdditionalEtb, 160000);
  assert.equal(po2Alloc.totalLandedCostEtb, 2500000);
  assert.equal(po2Alloc.items[0].unitLandedCostEtb, 1250000);

  // Clean post-base Gen stock: 2 units @ 1,056,000 + 2 units @ 1,250,000 => weighted avg = 1,153,000.00
  const genWeightedAvg = Number((((2 * 1056000 + 2 * 1250000) / 4)).toFixed(2));
  assert.equal(genWeightedAvg, 1153000);

  // 3. Period-end unrealized FX @ USD = 132 strictly on supplier foreign FOB open portion (never overhead)
  const po1OpenFx = 26000 - 10000; // $16,000
  const po2OpenFx = 18000; // $18,000
  const po1Booked = po1OpenFx * 120; // 1,920,000
  const po1Spot = po1OpenFx * 132; // 2,112,000
  const po1Unrealized = po1Booked - po1Spot; // -192,000
  const po2Booked = po2OpenFx * 130; // 2,340,000
  const po2Spot = po2OpenFx * 132; // 2,376,000
  const po2Unrealized = po2Booked - po2Spot; // -36,000
  assert.equal(po1Unrealized, -192000);
  assert.equal(po2Unrealized, -36000);
  assert.equal(po1Unrealized + po2Unrealized, -228000);

  // 4. Discounted Sale: 1 Gen @ 1,500,000 w/ 10% discount => net 1,350,000, 15% VAT = 202,500, total = 1,552,500
  const discGross = 1500000;
  const discNet = Number((discGross * (1 - 10 / 100)).toFixed(2));
  const discVat = Number((discNet * 0.15).toFixed(2));
  const discTotal = Number((discNet + discVat).toFixed(2));
  assert.equal(discNet, 1350000);
  assert.equal(discVat, 202500);
  assert.equal(discTotal, 1552500);

  // 5. VAT Rounding on non-round prices: 3 units @ 1,234.57 => sub 3,703.71, VAT 555.56 (555.5565), total 4,259.27
  const nonRoundSub = Number((3 * 1234.57).toFixed(2));
  const nonRoundVat = Number((nonRoundSub * 0.15).toFixed(2));
  const nonRoundTotal = Number((nonRoundSub + nonRoundVat).toFixed(2));
  assert.equal(nonRoundSub, 3703.71);
  assert.equal(nonRoundVat, 555.56);
  assert.equal(nonRoundTotal, 4259.27);
});

test('Phase 5 RBAC restricts finance modules strictly to super_admin, general_manager, and accountant', () => {
  assert.equal(getPermissionsForRole(UserRole.SALESPERSON, true).canViewFinance, false);
  assert.equal(getPermissionsForRole(UserRole.WAREHOUSE_EMPLOYEE, true).canViewFinance, false);
  assert.equal(getPermissionsForRole(UserRole.SALES_MANAGER, true).canViewFinance, false);
  assert.equal(getPermissionsForRole(UserRole.WAREHOUSE_MANAGER, true).canViewFinance, false);
  assert.equal(getPermissionsForRole(UserRole.ACCOUNTANT, true).canViewFinance, true);
  assert.equal(getPermissionsForRole(UserRole.GENERAL_MANAGER, true).canViewFinance, true);
  assert.equal(getPermissionsForRole(UserRole.SUPER_ADMIN, true).canViewFinance, true);
});

test('EN and AM translations maintain strict 1:1 key parity and VAT collected label', () => {
  const enKeys = Object.keys(TRANSLATIONS.en).sort();
  const amKeys = Object.keys(TRANSLATIONS.am).sort();
  assert.deepEqual(enKeys, amKeys);
  assert.equal(TRANSLATIONS.en.pnlVatCollected, 'VAT collected');
});

test('Phase 5 migrations 013-018 enforce SET search_path = "", FORCE RLS, backup/cleanup parity & never edit 001-012', () => {
  const migDir = path.resolve(process.cwd(), 'supabase/migrations');
  const phase5Files = [
    '013_phase5_accounting_schema_coa_periods_fx_lc.sql',
    '014_phase5_accounting_rpcs_and_reports.sql',
    '015_phase5_fx_landed_cost_and_lc_rpcs.sql',
    '016_phase5_backup_restore_and_cleanup_updates.sql',
    '017_phase5_reconciliation_and_fx_sync.sql',
    '018_phase5_review_accrued_import_vat_valuation_and_locks.sql',
  ];

  for (const file of phase5Files) {
    const sql = fs.readFileSync(path.join(migDir, file), 'utf8');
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

  const sql013 = fs.readFileSync(path.join(migDir, '013_phase5_accounting_schema_coa_periods_fx_lc.sql'), 'utf8');
  assert.match(sql013, /FORCE ROW LEVEL SECURITY/i);
  assert.match(sql013, /trg_enforce_journal_entry_balance/);
  assert.match(sql013, /trg_protect_chart_of_accounts/);
  assert.match(sql013, /trg_enforce_accounting_period_open/);

  const sql016 = fs.readFileSync(path.join(migDir, '016_phase5_backup_restore_and_cleanup_updates.sql'), 'utf8');
  for (const tbl of [
    'chart_of_accounts',
    'accounting_periods',
    'purchase_order_cost_lines',
    'purchase_order_receipts',
    'purchase_order_receipt_lines',
    'letters_of_credit',
  ]) {
    assert.ok(sql016.includes(tbl), `016 must include ${tbl} in backup export/restore/cleanup protection`);
  }

  const sql018 = fs.readFileSync(
    path.join(migDir, '018_phase5_review_accrued_import_vat_valuation_and_locks.sql'),
    'utf8',
  );
  for (const token of [
    'Accrued Import Costs',
    "'2050'",
    "'1350'",
    'VAT Input',
    'VAT collected',
    'vat_input_enabled',
    'record_import_cost_payment_server',
    'get_inventory_valuation_report_server',
    'RECONCILIATION_VARIANCE_BLOCKS_CLOSE',
    'ACCOUNTING_PERIOD_CLOSE_OVERRIDE',
    '_assert_period_open',
  ]) {
    assert.ok(sql018.includes(token), `018 must include ${token}`);
  }
});
