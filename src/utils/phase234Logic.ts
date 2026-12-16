import {
  Customer,
  ExpenseRecord,
  FinancialSettings,
  FinancialSummary,
  ImportOrder,
  ImportOrderItem,
  LedgerEntry,
  SaleDocType,
  SaleLineItem,
  SalePaymentStatus,
  SaleRecord,
  Supplier,
} from '../types/erp';

export function roundEtb(value: number): number {
  return Math.round((Number(value) || 0) * 100) / 100;
}

export function createDefaultFinancialSettings(
  now = '2026-12-01T08:00:00.000Z',
): FinancialSettings {
  return {
    vatRatePercent: 15,
    vatInputEnabled: false,
    defaultCurrency: 'ETB',
    updatedAt: now,
  };
}

export interface LandedCostAllocationResult {
  items: ImportOrderItem[];
  subtotalEtb: number;
  totalAdditionalEtb: number;
  totalLandedCostEtb: number;
}

export function allocateImportLandedCosts(params: {
  items: Array<
    Pick<
      ImportOrderItem,
      'productId' | 'productName' | 'modelNumber' | 'isSerialized' | 'quantity' | 'unitForeignCost'
    >
  >;
  exchangeRateToEtb: number;
  freightCostEtb: number;
  customsDutyEtb: number;
  otherCostsEtb: number;
}): LandedCostAllocationResult {
  const rate = Math.max(0.0001, Number(params.exchangeRateToEtb) || 1);
  const freight = Math.max(0, Number(params.freightCostEtb) || 0);
  const customs = Math.max(0, Number(params.customsDutyEtb) || 0);
  const other = Math.max(0, Number(params.otherCostsEtb) || 0);
  const totalAdditionalEtb = roundEtb(freight + customs + other);

  const lineFobEtb = params.items.map((item) => {
    const qty = Math.max(1, Math.trunc(item.quantity));
    const unitForeign = Math.max(0, Number(item.unitForeignCost) || 0);
    return roundEtb(qty * unitForeign * rate);
  });

  const subtotalEtb = roundEtb(lineFobEtb.reduce((acc, v) => acc + v, 0));
  const totalUnits = params.items.reduce((acc, it) => acc + Math.max(1, Math.trunc(it.quantity)), 0);

  let lastEligibleIdx = params.items.length - 1;
  params.items.forEach((item, idx) => {
    const qty = Math.max(1, Math.trunc(item.quantity));
    if (subtotalEtb > 0) {
      if (lineFobEtb[idx] > 0) lastEligibleIdx = idx;
    } else if (qty > 0) {
      lastEligibleIdx = idx;
    }
  });

  let allocSum = 0;
  const allocatedItems: ImportOrderItem[] = params.items.map((item, idx) => {
    const qty = Math.max(1, Math.trunc(item.quantity));
    const fobLine = lineFobEtb[idx];
    let allocatedOverheadEtb: number;
    if (idx === lastEligibleIdx) {
      allocatedOverheadEtb = roundEtb(totalAdditionalEtb - allocSum);
    } else if (subtotalEtb > 0) {
      allocatedOverheadEtb = fobLine > 0 ? roundEtb(totalAdditionalEtb * (fobLine / subtotalEtb)) : 0;
    } else {
      allocatedOverheadEtb = totalUnits > 0 ? roundEtb(totalAdditionalEtb * (qty / totalUnits)) : 0;
    }
    allocSum = roundEtb(allocSum + allocatedOverheadEtb);
    const lineLandedTotalEtb = roundEtb(fobLine + allocatedOverheadEtb);
    const unitLandedCostEtb = roundEtb(lineLandedTotalEtb / qty);
    return {
      productId: item.productId,
      productName: item.productName,
      modelNumber: item.modelNumber,
      isSerialized: item.isSerialized,
      quantity: qty,
      unitForeignCost: roundEtb(item.unitForeignCost),
      unitLandedCostEtb,
      allocatedOverheadEtb,
      lineLandedTotalEtb,
    };
  });

  const totalLandedCostEtb = roundEtb(subtotalEtb + totalAdditionalEtb);
  return {
    items: allocatedItems,
    subtotalEtb,
    totalAdditionalEtb,
    totalLandedCostEtb,
  };
}

export interface LandedCostV2Result extends LandedCostAllocationResult {
  effectiveAllocationMethod: 'value' | 'weight';
  totalWeightKg: number;
  breakdownEtb: {
    freight: number;
    duty: number;
    clearing: number;
    portCharges: number;
    other: number;
  };
}

export function allocateImportLandedCostsV2(params: {
  items: Array<
    Pick<
      ImportOrderItem,
      'productId' | 'productName' | 'modelNumber' | 'isSerialized' | 'quantity' | 'unitForeignCost'
    > & { unitWeightKg?: number }
  >;
  exchangeRateToEtb: number;
  allocationMethod: 'value' | 'weight';
  costLines: Array<{
    costType: 'freight' | 'duty' | 'clearing' | 'port_charges' | 'other';
    amountEtb?: number;
    foreignAmount?: number;
    exchangeRate?: number;
  }>;
}): LandedCostV2Result {
  const rate = Math.max(0.0001, Number(params.exchangeRateToEtb) || 1);
  const breakdownEtb = {
    freight: 0,
    duty: 0,
    clearing: 0,
    portCharges: 0,
    other: 0,
  };

  for (const cl of params.costLines) {
    let amt = Math.max(0, Number(cl.amountEtb) || 0);
    if (amt === 0 && (Number(cl.foreignAmount) || 0) > 0) {
      const fx = Math.max(0, Number(cl.foreignAmount) || 0);
      const r = Math.max(0.0001, Number(cl.exchangeRate) || rate);
      amt = roundEtb(fx * r);
    }
    if (amt <= 0) continue;
    if (cl.costType === 'freight') breakdownEtb.freight = roundEtb(breakdownEtb.freight + amt);
    else if (cl.costType === 'duty') breakdownEtb.duty = roundEtb(breakdownEtb.duty + amt);
    else if (cl.costType === 'clearing') breakdownEtb.clearing = roundEtb(breakdownEtb.clearing + amt);
    else if (cl.costType === 'port_charges')
      breakdownEtb.portCharges = roundEtb(breakdownEtb.portCharges + amt);
    else breakdownEtb.other = roundEtb(breakdownEtb.other + amt);
  }

  const totalAdditionalEtb = roundEtb(
    breakdownEtb.freight +
      breakdownEtb.duty +
      breakdownEtb.clearing +
      breakdownEtb.portCharges +
      breakdownEtb.other,
  );

  const lineFobEtb = params.items.map((item) => {
    const qty = Math.max(1, Math.trunc(item.quantity));
    const unitForeign = Math.max(0, Number(item.unitForeignCost) || 0);
    return roundEtb(qty * unitForeign * rate);
  });
  const lineWeights = params.items.map((item) => {
    const qty = Math.max(1, Math.trunc(item.quantity));
    const w = Math.max(0, Number(item.unitWeightKg) || 0);
    return Math.round(qty * w * 1000) / 1000;
  });

  const subtotalEtb = roundEtb(lineFobEtb.reduce((acc, v) => acc + v, 0));
  const totalWeightKg = Math.round(lineWeights.reduce((acc, v) => acc + v, 0) * 1000) / 1000;
  const totalUnits = params.items.reduce((acc, it) => acc + Math.max(1, Math.trunc(it.quantity)), 0);

  const effectiveAllocationMethod: 'value' | 'weight' =
    params.allocationMethod === 'weight' && totalWeightKg > 0 ? 'weight' : 'value';

  let lastEligibleIdx = params.items.length - 1;
  params.items.forEach((_item, idx) => {
    if (effectiveAllocationMethod === 'weight' && totalWeightKg > 0) {
      if (lineWeights[idx] > 0) lastEligibleIdx = idx;
    } else if (subtotalEtb > 0) {
      if (lineFobEtb[idx] > 0) lastEligibleIdx = idx;
    } else {
      lastEligibleIdx = idx;
    }
  });

  let allocSum = 0;
  const allocatedItems: ImportOrderItem[] = params.items.map((item, idx) => {
    const qty = Math.max(1, Math.trunc(item.quantity));
    const fobLine = lineFobEtb[idx];
    const lineWeight = lineWeights[idx];
    let allocatedOverheadEtb: number;
    if (idx === lastEligibleIdx) {
      allocatedOverheadEtb = roundEtb(totalAdditionalEtb - allocSum);
    } else if (effectiveAllocationMethod === 'weight' && totalWeightKg > 0) {
      allocatedOverheadEtb =
        lineWeight > 0 ? roundEtb(totalAdditionalEtb * (lineWeight / totalWeightKg)) : 0;
    } else if (subtotalEtb > 0) {
      allocatedOverheadEtb =
        fobLine > 0 ? roundEtb(totalAdditionalEtb * (fobLine / subtotalEtb)) : 0;
    } else {
      allocatedOverheadEtb =
        totalUnits > 0 ? roundEtb(totalAdditionalEtb * (qty / totalUnits)) : 0;
    }
    allocSum = roundEtb(allocSum + allocatedOverheadEtb);
    const lineLandedTotalEtb = roundEtb(fobLine + allocatedOverheadEtb);
    const unitLandedCostEtb = roundEtb(lineLandedTotalEtb / qty);
    return {
      productId: item.productId,
      productName: item.productName,
      modelNumber: item.modelNumber,
      isSerialized: item.isSerialized,
      quantity: qty,
      unitForeignCost: roundEtb(item.unitForeignCost),
      unitLandedCostEtb,
      allocatedOverheadEtb,
      lineLandedTotalEtb,
    };
  });

  return {
    items: allocatedItems,
    subtotalEtb,
    totalAdditionalEtb,
    totalLandedCostEtb: roundEtb(subtotalEtb + totalAdditionalEtb),
    effectiveAllocationMethod,
    totalWeightKg,
    breakdownEtb,
  };
}

export function computeRealizedFxVariance(
  foreignAmount: number,
  bookedRateToEtb: number,
  spotRateToEtb: number,
): {
  apSettledEtb: number;
  cashPaidEtb: number;
  fxGainLossEtb: number;
} {
  const fx = Math.max(0, Number(foreignAmount) || 0);
  const booked = Math.max(0.0001, Number(bookedRateToEtb) || 1);
  const spot = Math.max(0.0001, Number(spotRateToEtb) || 1);
  const apSettledEtb = roundEtb(fx * booked);
  const cashPaidEtb = roundEtb(fx * spot);
  // Positive = gain (spot < booked, paid fewer ETB than booked); negative = loss (spot > booked)
  const fxGainLossEtb = roundEtb(apSettledEtb - cashPaidEtb);
  return { apSettledEtb, cashPaidEtb, fxGainLossEtb };
}

export function computeReconciliationVariance(
  journalEtb: number,
  subledgerEtb: number,
): {
  journalEtb: number;
  subledgerEtb: number;
  varianceEtb: number;
  matched: boolean;
} {
  const j = roundEtb(journalEtb);
  const s = roundEtb(subledgerEtb);
  const varianceEtb = roundEtb(j - s);
  return {
    journalEtb: j,
    subledgerEtb: s,
    varianceEtb,
    matched: Math.abs(varianceEtb) <= 0.05,
  };
}

export function computeSalePaymentStatus(
  docType: SaleDocType,
  totalAmountEtb: number,
  paidAmountEtb: number,
): SalePaymentStatus {
  if (docType === 'Quotation') return 'Quotation';
  const total = roundEtb(totalAmountEtb);
  const paid = roundEtb(paidAmountEtb);
  if (paid >= total && total > 0) return 'Paid';
  if (paid > 0) return 'Partial';
  return 'Unpaid';
}

export function calculateSaleTotals(params: {
  items: Array<
    Pick<
      SaleLineItem,
      'productId' | 'productName' | 'modelNumber' | 'quantity' | 'unitPriceEtb' | 'unitCostEtb' | 'serialNumbers'
    >
  >;
  taxRatePercent: number;
  applyTax: boolean;
}): {
  items: SaleLineItem[];
  subtotalEtb: number;
  taxRatePercent: number;
  taxAmountEtb: number;
  totalAmountEtb: number;
} {
  const effectiveRate = params.applyTax ? Math.max(0, Number(params.taxRatePercent) || 0) : 0;
  const items: SaleLineItem[] = params.items.map((item) => {
    const qty = Math.max(1, Math.trunc(item.quantity));
    const unitPriceEtb = Math.max(0, Number(item.unitPriceEtb) || 0);
    const lineTotalEtb = roundEtb(qty * unitPriceEtb);
    return {
      productId: item.productId,
      productName: item.productName,
      modelNumber: item.modelNumber,
      quantity: qty,
      unitPriceEtb: roundEtb(unitPriceEtb),
      unitCostEtb: roundEtb(Math.max(0, Number(item.unitCostEtb) || 0)),
      serialNumbers: item.serialNumbers,
      lineTotalEtb,
    };
  });
  const subtotalEtb = roundEtb(items.reduce((acc, it) => acc + it.lineTotalEtb, 0));
  const taxAmountEtb = roundEtb(subtotalEtb * (effectiveRate / 100));
  const totalAmountEtb = roundEtb(subtotalEtb + taxAmountEtb);
  return {
    items,
    subtotalEtb,
    taxRatePercent: effectiveRate,
    taxAmountEtb,
    totalAmountEtb,
  };
}

export interface SellerPerformanceRow {
  soldByUid: string;
  soldByName: string;
  soldByEmail: string;
  soldByRole: string;
  invoiceCount: number;
  quotationCount: number;
  unitsSold: number;
  totalSalesEtb: number;
  collectedEtb: number;
  outstandingEtb: number;
}

export function summarizeSalesBySeller(sales: SaleRecord[]): SellerPerformanceRow[] {
  const map = new Map<string, SellerPerformanceRow>();
  for (const sale of sales) {
    const key = sale.soldByUid || sale.soldByEmail || sale.soldByName;
    const existing = map.get(key) ?? {
      soldByUid: sale.soldByUid,
      soldByName: sale.soldByName,
      soldByEmail: sale.soldByEmail,
      soldByRole: sale.soldByRole,
      invoiceCount: 0,
      quotationCount: 0,
      unitsSold: 0,
      totalSalesEtb: 0,
      collectedEtb: 0,
      outstandingEtb: 0,
    };
    const units = sale.items.reduce((sum, it) => sum + it.quantity, 0);
    if (sale.docType === 'Invoice') {
      existing.invoiceCount += 1;
      existing.unitsSold += units;
      existing.totalSalesEtb = roundEtb(existing.totalSalesEtb + sale.totalAmountEtb);
      existing.collectedEtb = roundEtb(existing.collectedEtb + sale.paidAmountEtb);
      existing.outstandingEtb = roundEtb(
        existing.outstandingEtb + Math.max(0, sale.totalAmountEtb - sale.paidAmountEtb),
      );
    } else {
      existing.quotationCount += 1;
    }
    map.set(key, existing);
  }
  return Array.from(map.values()).sort((a, b) => b.totalSalesEtb - a.totalSalesEtb);
}

export function computeFinancialSummary(params: {
  sales: SaleRecord[];
  importOrders: ImportOrder[];
  expenses: ExpenseRecord[];
  ledgerEntries: LedgerEntry[];
  customers?: Customer[];
  suppliers?: Supplier[];
}): FinancialSummary {
  const invoices = params.sales.filter(
    (s) => s.docType === 'Invoice' && (s.status === undefined || s.status === 'finalized'),
  );
  const quotations = params.sales.filter((s) => s.docType === 'Quotation');

  let grossSalesRevenueEtb = 0;
  let taxCollectedEtb = 0;
  let netSalesRevenueEtb = 0;
  let cogsEtb = 0;

  for (const inv of invoices) {
    grossSalesRevenueEtb += inv.totalAmountEtb;
    taxCollectedEtb += inv.taxAmountEtb;
    netSalesRevenueEtb += inv.subtotalEtb;
    for (const item of inv.items) {
      cogsEtb += item.quantity * item.unitCostEtb;
    }
  }

  grossSalesRevenueEtb = roundEtb(grossSalesRevenueEtb);
  taxCollectedEtb = roundEtb(taxCollectedEtb);
  netSalesRevenueEtb = roundEtb(netSalesRevenueEtb);
  cogsEtb = roundEtb(cogsEtb);
  const grossProfitEtb = roundEtb(netSalesRevenueEtb - cogsEtb);

  const totalExpensesEtb = roundEtb(
    params.expenses.reduce((sum, exp) => sum + (Number(exp.amountEtb) || 0), 0),
  );
  const netProfitEtb = roundEtb(grossProfitEtb - totalExpensesEtb);

  const accountsReceivableEtb = roundEtb(
    invoices.reduce(
      (sum, inv) => sum + Math.max(0, (inv.totalAmountEtb || 0) - (inv.paidAmountEtb || 0)),
      0,
    ),
  );

  const accountsPayableEtb = roundEtb(
    params.importOrders.reduce(
      (sum, po) => sum + Math.max(0, (po.subtotalEtb || 0) - (po.paidAmountEtb || 0)),
      0,
    ),
  );

  let cashBalanceEtb = 0;
  let bankBalanceEtb = 0;
  for (const entry of params.ledgerEntries) {
    const signed = entry.entryType === 'Inflow' ? entry.amountEtb : -entry.amountEtb;
    if (entry.account === 'Cash') {
      cashBalanceEtb += signed;
    } else {
      bankBalanceEtb += signed;
    }
  }

  const activeImportsCount = params.importOrders.filter((po) => po.status !== 'Received').length;

  return {
    grossSalesRevenueEtb,
    taxCollectedEtb,
    netSalesRevenueEtb,
    cogsEtb,
    grossProfitEtb,
    totalExpensesEtb,
    netProfitEtb,
    accountsReceivableEtb,
    accountsPayableEtb,
    cashBalanceEtb: roundEtb(cashBalanceEtb),
    bankBalanceEtb: roundEtb(bankBalanceEtb),
    invoiceCount: invoices.length,
    quotationCount: quotations.length,
    activeImportsCount,
  };
}

function escapeCsvCell(value: unknown): string {
  const raw = String(value ?? '');
  const safe = /^[=+\-@\t\r]/.test(raw) ? `'${raw}` : raw;
  return `"${safe.replace(/"/g, '""')}"`;
}

export function salesToCsv(sales: SaleRecord[], companyName?: string): string {
  const headers = [
    ...(companyName ? ['Company'] : []),
    'Document #',
    'Type',
    'Date',
    'Customer',
    'Customer TIN',
    'Equipment Summary',
    'Serial Numbers',
    'Subtotal (ETB)',
    'Tax (ETB)',
    'Total (ETB)',
    'Paid (ETB)',
    'Balance Due (ETB)',
    'Payment Status',
    'Sold By',
    'Seller Email',
    'Seller Role',
  ];

  const rows = sales.map((s) => {
    const equipSummary = s.items.map((it) => `${it.quantity}x ${it.modelNumber}`).join('; ');
    const serials = s.items.flatMap((it) => it.serialNumbers).join('; ');
    const due = Math.max(0, roundEtb(s.totalAmountEtb - s.paidAmountEtb));
    return [
      ...(companyName ? [companyName] : []),
      s.documentNumber,
      s.docType,
      s.createdAt,
      s.customerName,
      s.customerTin || '-',
      equipSummary,
      serials || '-',
      s.subtotalEtb.toFixed(2),
      s.taxAmountEtb.toFixed(2),
      s.totalAmountEtb.toFixed(2),
      s.paidAmountEtb.toFixed(2),
      due.toFixed(2),
      s.paymentStatus,
      s.soldByName,
      s.soldByEmail,
      s.soldByRole,
    ];
  });

  return [headers.map(escapeCsvCell).join(','), ...rows.map((r) => r.map(escapeCsvCell).join(','))].join('\n');
}

export function financialSummaryToCsv(
  summary: FinancialSummary,
  expenses: ExpenseRecord[],
  companyName?: string,
): string {
  const lines: Array<Array<string | number>> = [
    ['Company', companyName || 'BEU ERP'],
    ['Generated At', new Date().toISOString()],
    ['Metric', 'Amount (ETB)'],
    ['Gross Sales Revenue (Incl. Tax)', summary.grossSalesRevenueEtb.toFixed(2)],
    ['VAT / Tax Collected', summary.taxCollectedEtb.toFixed(2)],
    ['Net Sales Revenue (Excl. Tax)', summary.netSalesRevenueEtb.toFixed(2)],
    ['Cost of Goods Sold (COGS)', summary.cogsEtb.toFixed(2)],
    ['Gross Profit', summary.grossProfitEtb.toFixed(2)],
    ['Total Operating Expenses', summary.totalExpensesEtb.toFixed(2)],
    ['Net Profit / Loss', summary.netProfitEtb.toFixed(2)],
    ['Accounts Receivable (Customer Balances)', summary.accountsReceivableEtb.toFixed(2)],
    ['Accounts Payable (Supplier Balances)', summary.accountsPayableEtb.toFixed(2)],
    ['Cash Ledger Balance', summary.cashBalanceEtb.toFixed(2)],
    ['Bank Ledger Balance', summary.bankBalanceEtb.toFixed(2)],
    [''],
    ['Expense Date', 'Category', 'Description', 'Method', 'Account', 'Recorded By', 'Amount (ETB)'],
    ...expenses.map((e) => [
      e.incurredDate,
      e.category,
      e.description,
      e.paymentMethod,
      e.account,
      e.recordedByName,
      e.amountEtb.toFixed(2),
    ]),
  ];
  return lines.map((row) => row.map(escapeCsvCell).join(',')).join('\n');
}
