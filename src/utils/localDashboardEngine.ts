import {
  ActivityCategory,
  ActivityFeedPayload,
  AuditLog,
  DashboardAttentionItem,
  DashboardDrilldownMetric,
  DashboardDrilldownPayload,
  DashboardPeriod,
  ExpenseRecord,
  FinancialSummary,
  ImportOrder,
  OwnerActivityEvent,
  OwnerDashboardPayload,
  Product,
  SaleRecord,
  SerialUnit,
  UserProfile,
  UserRole,
  WarrantyExpiryAlertPayload,
} from '../types/erp';
import { classifyAuditCategory } from './auditFormatter';
import { canViewOwnerActivityFeed, isOwnerDashboardRole } from './dashboardFormatters';

function getPeriodBounds(period: DashboardPeriod, now: Date = new Date()) {
  const toIsoDate = (d: Date) => d.toISOString().slice(0, 10);
  const end = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate()));
  let start: Date;
  let prevStart: Date;
  let prevEnd: Date;

  if (period === 'today') {
    start = new Date(end);
    prevStart = new Date(end.getTime() - 86_400_000);
    prevEnd = new Date(prevStart);
  } else if (period === 'week') {
    const day = (end.getUTCDay() + 6) % 7; // Monday = 0
    start = new Date(end.getTime() - day * 86_400_000);
    prevStart = new Date(start.getTime() - 7 * 86_400_000);
    prevEnd = new Date(end.getTime() - 7 * 86_400_000);
  } else if (period === 'year') {
    start = new Date(Date.UTC(end.getUTCFullYear(), 0, 1));
    prevStart = new Date(Date.UTC(end.getUTCFullYear() - 1, 0, 1));
    prevEnd = new Date(Date.UTC(end.getUTCFullYear() - 1, end.getUTCMonth(), end.getUTCDate()));
  } else {
    start = new Date(Date.UTC(end.getUTCFullYear(), end.getUTCMonth(), 1));
    prevStart = new Date(Date.UTC(end.getUTCFullYear(), end.getUTCMonth() - 1, 1));
    const lastDayPrevMonth = new Date(Date.UTC(end.getUTCFullYear(), end.getUTCMonth(), 0)).getUTCDate();
    prevEnd = new Date(
      Date.UTC(end.getUTCFullYear(), end.getUTCMonth() - 1, Math.min(end.getUTCDate(), lastDayPrevMonth)),
    );
  }

  return {
    currentStart: toIsoDate(start),
    currentEnd: toIsoDate(end),
    previousStart: toIsoDate(prevStart),
    previousEnd: toIsoDate(prevEnd),
  };
}

function inRange(dateStr: string | undefined, start: string, end: string): boolean {
  if (!dateStr) return false;
  const d = dateStr.slice(0, 10);
  return d >= start && d <= end;
}

export function buildLocalOwnerDashboard(params: {
  role: UserRole;
  userId?: string;
  products: Product[];
  serialUnits: SerialUnit[];
  sales: SaleRecord[];
  importOrders: ImportOrder[];
  expenses: ExpenseRecord[];
  auditLogs: AuditLog[];
  financialSummary: FinancialSummary;
  warrantyAlerts?: WarrantyExpiryAlertPayload | null;
  lastBackupAt?: string;
  period: DashboardPeriod;
  now?: Date;
}): OwnerDashboardPayload {
  const now = params.now ?? new Date();
  const bounds = getPeriodBounds(params.period, now);
  const scopedSales =
    params.role === UserRole.SALESPERSON && params.userId
      ? params.sales.filter(
          (s) => s.soldByUid === params.userId || s.registeredByUid === params.userId,
        )
      : params.sales;

  const lowOrOutCount = params.products.filter((p) => {
    const avail = Math.max(0, p.quantityOnHand - p.quantityReserved);
    return avail <= p.minStockLevel;
  }).length;

  const totalUnitsOnHand = params.products.reduce((s, p) => s + p.quantityOnHand, 0);
  const reservedUnits = params.products.reduce((s, p) => s + p.quantityReserved, 0);
  const availableUnits = Math.max(0, totalUnitsOnHand - reservedUnits);

  const finalizedInvoices = scopedSales.filter(
    (s) =>
      s.docType === 'Invoice' &&
      s.status !== 'draft' &&
      s.status !== 'cancelled' &&
      s.status !== 'credited',
  );
  const currentInvoices = finalizedInvoices.filter((s) =>
    inRange(s.finalizedAt || s.createdAt, bounds.currentStart, bounds.currentEnd),
  );
  const prevInvoices = finalizedInvoices.filter((s) =>
    inRange(s.finalizedAt || s.createdAt, bounds.previousStart, bounds.previousEnd),
  );

  const calcNetSales = (list: SaleRecord[]) =>
    list.reduce((sum, inv) => sum + (inv.totalAmountEtb - inv.taxAmountEtb), 0);

  const calcCogs = (list: SaleRecord[]) =>
    list.reduce(
      (sum, inv) =>
        sum +
        inv.items.reduce((ls, line) => {
          const prod = params.products.find((p) => p.id === line.productId);
          return ls + (prod?.purchaseCostEtb ?? 0) * line.quantity;
        }, 0),
      0,
    );

  const curSales = calcNetSales(currentInvoices);
  const prevSales = calcNetSales(prevInvoices);
  const curCogs = calcCogs(currentInvoices);
  const prevCogs = calcCogs(prevInvoices);
  const curExpenses = params.expenses
    .filter((e) => inRange(e.incurredDate, bounds.currentStart, bounds.currentEnd))
    .reduce((sum, e) => sum + e.amountEtb, 0);
  const prevExpenses = params.expenses
    .filter((e) => inRange(e.incurredDate, bounds.previousStart, bounds.previousEnd))
    .reduce((sum, e) => sum + e.amountEtb, 0);

  const curGross = curSales - curCogs;
  const prevGross = prevSales - prevCogs;
  const curProfit = curGross - curExpenses;
  const prevProfit = prevGross - prevExpenses;

  const overdueInvoices = finalizedInvoices.filter((s) => {
    const due = Math.max(0, s.totalAmountEtb - s.paidAmountEtb);
    if (due <= 0.005) return false;
    const baseTime = Date.parse(s.finalizedAt || s.createdAt);
    return Number.isFinite(baseTime) && (now.getTime() - baseTime) / 86_400_000 > 30;
  });
  const overdueEtb = overdueInvoices.reduce(
    (sum, s) => sum + Math.max(0, s.totalAmountEtb - s.paidAmountEtb),
    0,
  );

  const attention: DashboardAttentionItem[] = [];
  const discountPending = scopedSales.filter(
    (s) => s.status === 'draft' && (s.discountPercent ?? 0) > 5 && !s.discountApprovedBy,
  ).length;
  if (discountPending > 0) {
    attention.push({
      id: 'discount_approval',
      severity: 'warning',
      count: discountPending,
      amount_etb: 0,
      target_view: 'phase3_sales',
    });
  }
  if (overdueInvoices.length > 0) {
    attention.push({
      id: 'overdue_receivables',
      severity: 'warning',
      count: overdueInvoices.length,
      amount_etb: overdueEtb,
      target_view: 'phase3_sales',
    });
  }
  if (lowOrOutCount > 0) {
    attention.push({
      id: 'low_stock',
      severity: 'warning',
      count: lowOrOutCount,
      amount_etb: 0,
      target_view: 'inventory',
    });
  }
  const expWarranties = params.warrantyAlerts?.expiringWarranties.length ?? 0;
  if (expWarranties > 0) {
    attention.push({
      id: 'expiring_warranties',
      severity: 'info',
      count: expWarranties,
      amount_etb: 0,
      target_view: 'warranty_service',
    });
  }
  if (!params.lastBackupAt || now.getTime() - Date.parse(params.lastBackupAt) > 86_400_000) {
    if (params.role === UserRole.SUPER_ADMIN) {
      attention.push({
        id: 'backup_overdue',
        severity: 'warning',
        count: 1,
        amount_etb: 0,
        target_view: 'admin_backup',
      });
    }
  }

  if (!isOwnerDashboardRole(params.role)) {
    const isSales =
      params.role === UserRole.SALES_MANAGER || params.role === UserRole.SALESPERSON;
    if (isSales) {
      return {
        scope: 'sales',
        role: params.role,
        period: params.period,
        current_start: bounds.currentStart,
        current_end: bounds.currentEnd,
        previous_start: bounds.previousStart,
        previous_end: bounds.previousEnd,
        attention_items: attention.filter(
          (a) => a.id === 'discount_approval' || a.id === 'overdue_receivables' || a.id === 'low_stock',
        ),
        trend: [],
        recent_activity: [],
        sales_summary: {
          net_sales_etb: curSales,
          open_receivables_etb: finalizedInvoices.reduce(
            (sum, s) => sum + Math.max(0, s.totalAmountEtb - s.paidAmountEtb),
            0,
          ),
          overdue_count: overdueInvoices.length,
          invoice_count: currentInvoices.length,
          open_quotations_count: scopedSales.filter((s) => s.docType === 'Quotation').length,
          available_units: availableUnits,
        },
      };
    }
    return {
      scope: 'warehouse',
      role: params.role,
      period: params.period,
      current_start: bounds.currentStart,
      current_end: bounds.currentEnd,
      previous_start: bounds.previousStart,
      previous_end: bounds.previousEnd,
      attention_items: attention.filter(
        (a) => a.id === 'low_stock' || a.id === 'expiring_warranties',
      ),
      trend: [],
      recent_activity: [],
      warehouse_summary: {
        active_skus: params.products.length,
        total_units_on_hand: totalUnitsOnHand,
        available_units: availableUnits,
        reserved_units: reservedUnits,
        low_or_out_count: lowOrOutCount,
        pending_deliveries_count: 0,
        open_pos_count: params.importOrders.filter((o) => o.status !== 'Received').length,
      },
    };
  }

  const trendMap = new Map<string, { label: string; sales: number; profit: number }>();
  for (const inv of currentInvoices) {
    const dayKey = (inv.finalizedAt || inv.createdAt).slice(0, 10);
    const bucketKey = params.period === 'year' ? dayKey.slice(0, 7) : dayKey;
    const label = params.period === 'year' ? dayKey.slice(5, 7) : dayKey.slice(5, 10);
    const cur = trendMap.get(bucketKey) ?? { label, sales: 0, profit: 0 };
    const net = inv.totalAmountEtb - inv.taxAmountEtb;
    const cogs = calcCogs([inv]);
    cur.sales += net;
    cur.profit += net - cogs;
    trendMap.set(bucketKey, cur);
  }
  for (const exp of params.expenses) {
    if (!inRange(exp.incurredDate, bounds.currentStart, bounds.currentEnd)) continue;
    const dayKey = exp.incurredDate.slice(0, 10);
    const bucketKey = params.period === 'year' ? dayKey.slice(0, 7) : dayKey;
    const label = params.period === 'year' ? dayKey.slice(5, 7) : dayKey.slice(5, 10);
    const cur = trendMap.get(bucketKey) ?? { label, sales: 0, profit: 0 };
    cur.profit -= exp.amountEtb;
    trendMap.set(bucketKey, cur);
  }

  const trend = Array.from(trendMap.entries())
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([bucket_key, val]) => ({
      bucket_key,
      label: val.label,
      net_sales_etb: Number(val.sales.toFixed(2)),
      net_profit_etb: Number(val.profit.toFixed(2)),
    }));

  const recentActivity: OwnerActivityEvent[] = canViewOwnerActivityFeed(params.role)
    ? params.auditLogs.slice(0, 8).map((log) => ({
        id: log.id,
        actor_uid: log.actorUid,
        actor_name: log.actorEmail,
        actor_role: log.actorRole,
        action: log.action,
        category: classifyAuditCategory(log.action, log.entityType),
        entity_type: log.entityType,
        entity_id: log.entityId,
        summary: log.summary,
        metadata: {},
        created_at: log.createdAt,
      }))
    : [];

  const openReceivables = finalizedInvoices.reduce(
    (sum, s) => sum + Math.max(0, s.totalAmountEtb - s.paidAmountEtb),
    0,
  );

  return {
    scope: 'owner',
    role: params.role,
    period: params.period,
    current_start: bounds.currentStart,
    current_end: bounds.currentEnd,
    previous_start: bounds.previousStart,
    previous_end: bounds.previousEnd,
    kpis: {
      sales: { current_etb: curSales, previous_etb: prevSales },
      profit: { current_etb: curProfit, previous_etb: prevProfit },
      gross_profit: { current_etb: curGross, previous_etb: prevGross },
      receivables: {
        current_etb: openReceivables,
        previous_etb: openReceivables,
        overdue_etb: overdueEtb,
        overdue_count: overdueInvoices.length,
      },
      cash_bank: {
        current_etb: params.financialSummary.cashBalanceEtb + params.financialSummary.bankBalanceEtb,
        previous_etb: params.financialSummary.cashBalanceEtb + params.financialSummary.bankBalanceEtb,
        cash_etb: params.financialSummary.cashBalanceEtb,
        bank_etb: params.financialSummary.bankBalanceEtb,
      },
      payables: {
        current_etb: params.financialSummary.accountsPayableEtb,
        previous_etb: params.financialSummary.accountsPayableEtb,
        merchandise_etb: params.financialSummary.accountsPayableEtb,
        accrued_costs_etb: 0,
      },
    },
    attention_items: attention.slice(0, 5),
    trend,
    recent_activity: recentActivity,
  };
}

export function buildLocalDashboardDrilldown(params: {
  metric: DashboardDrilldownMetric;
  period: DashboardPeriod;
  startDate?: string | null;
  endDate?: string | null;
  sales: SaleRecord[];
  products: Product[];
  importOrders: ImportOrder[];
  expenses: ExpenseRecord[];
  financialSummary: FinancialSummary;
}): DashboardDrilldownPayload {
  const bounds = getPeriodBounds(params.period);
  const start = params.startDate || bounds.currentStart;
  const end = params.endDate || bounds.currentEnd;

  const invoices = params.sales.filter(
    (s) =>
      s.docType === 'Invoice' &&
      s.status !== 'draft' &&
      s.status !== 'cancelled' &&
      s.status !== 'credited' &&
      inRange(s.finalizedAt || s.createdAt, start, end),
  );

  if (params.metric === 'sales') {
    const custMap = new Map<string, { name: string; count: number; net: number }>();
    const prodMap = new Map<string, { name: string; model: string; qty: number; net: number }>();
    const spMap = new Map<string, { name: string; count: number; net: number }>();

    for (const inv of invoices) {
      const net = inv.totalAmountEtb - inv.taxAmountEtb;
      const c = custMap.get(inv.customerId) ?? { name: inv.customerName, count: 0, net: 0 };
      c.count += 1;
      c.net += net;
      custMap.set(inv.customerId, c);

      const spKey = inv.soldByUid || inv.soldByEmail;
      const sp = spMap.get(spKey) ?? { name: inv.soldByName || inv.soldByEmail, count: 0, net: 0 };
      sp.count += 1;
      sp.net += net;
      spMap.set(spKey, sp);

      for (const line of inv.items) {
        const p = prodMap.get(line.productId) ?? {
          name: line.productName,
          model: line.modelNumber,
          qty: 0,
          net: 0,
        };
        p.qty += line.quantity;
        p.net += line.lineTotalEtb;
        prodMap.set(line.productId, p);
      }
    }

    return {
      metric: 'sales',
      period: params.period,
      start_date: start,
      end_date: end,
      summary: {
        net_sales_etb: invoices.reduce((s, i) => s + (i.totalAmountEtb - i.taxAmountEtb), 0),
      },
      by_customer: Array.from(custMap.entries()).map(([customer_id, v]) => ({
        customer_id,
        customer_name: v.name,
        invoice_count: v.count,
        net_sales_etb: v.net,
      })),
      by_product: Array.from(prodMap.entries()).map(([product_id, v]) => ({
        product_id,
        product_name: v.name,
        model_number: v.model,
        quantity_sold: v.qty,
        net_sales_etb: v.net,
      })),
      by_salesperson: Array.from(spMap.entries()).map(([salesperson_uid, v]) => ({
        salesperson_uid,
        salesperson_name: v.name,
        invoice_count: v.count,
        net_sales_etb: v.net,
      })),
      accounts: [],
      documents: invoices.map((i) => ({
        id: i.id,
        doc_number: i.documentNumber,
        doc_type: i.docType,
        doc_date: (i.finalizedAt || i.createdAt).slice(0, 10),
        party_name: i.customerName,
        actor_name: i.soldByName || i.soldByEmail,
        net_amount_etb: i.totalAmountEtb - i.taxAmountEtb,
        total_amount_etb: i.totalAmountEtb,
        paid_amount_etb: i.paidAmountEtb,
        status: i.status,
      })),
    };
  }

  if (params.metric === 'receivables') {
    const open = params.sales.filter(
      (s) =>
        s.docType === 'Invoice' &&
        s.status !== 'draft' &&
        s.status !== 'cancelled' &&
        s.status !== 'credited' &&
        s.totalAmountEtb - s.paidAmountEtb > 0.005,
    );
    const nowMs = Date.now();
    return {
      metric: 'receivables',
      period: params.period,
      start_date: start,
      end_date: end,
      summary: {
        gl_ar_etb: open.reduce((sum, s) => sum + (s.totalAmountEtb - s.paidAmountEtb), 0),
        overdue_etb: open
          .filter((s) => (nowMs - Date.parse(s.finalizedAt || s.createdAt)) / 86_400_000 > 30)
          .reduce((sum, s) => sum + (s.totalAmountEtb - s.paidAmountEtb), 0),
      },
      by_customer: [],
      by_product: [],
      by_salesperson: [],
      accounts: [],
      documents: open.map((s) => {
        const days = Math.max(
          0,
          Math.floor((nowMs - Date.parse(s.finalizedAt || s.createdAt)) / 86_400_000),
        );
        return {
          id: s.id,
          doc_number: s.documentNumber,
          doc_type: s.docType,
          doc_date: (s.finalizedAt || s.createdAt).slice(0, 10),
          party_name: s.customerName,
          total_amount_etb: s.totalAmountEtb,
          paid_amount_etb: s.paidAmountEtb,
          balance_due_etb: s.totalAmountEtb - s.paidAmountEtb,
          days_open: days,
          is_overdue: days > 30,
        };
      }),
    };
  }

  if (params.metric === 'cash_bank') {
    return {
      metric: 'cash_bank',
      period: params.period,
      start_date: start,
      end_date: end,
      summary: {
        cash_etb: params.financialSummary.cashBalanceEtb,
        bank_etb: params.financialSummary.bankBalanceEtb,
        lc_margin_etb: 0,
        total_liquid_etb: params.financialSummary.cashBalanceEtb + params.financialSummary.bankBalanceEtb,
      },
      by_customer: [],
      by_product: [],
      by_salesperson: [],
      accounts: [],
      documents: [],
    };
  }

  if (params.metric === 'payables') {
    const openPos = params.importOrders.filter((o) => o.subtotalEtb - o.paidAmountEtb > 0.005);
    return {
      metric: 'payables',
      period: params.period,
      start_date: start,
      end_date: end,
      summary: {
        merchandise_ap_etb: params.financialSummary.accountsPayableEtb,
        accrued_costs_etb: 0,
        total_payables_etb: params.financialSummary.accountsPayableEtb,
      },
      by_customer: [],
      by_product: [],
      by_salesperson: [],
      accounts: [],
      documents: openPos.map((po) => ({
        id: po.id,
        doc_number: po.poNumber,
        doc_type: po.status,
        doc_date: po.createdAt.slice(0, 10),
        party_name: po.supplierName,
        total_amount_etb: po.subtotalEtb,
        paid_amount_etb: po.paidAmountEtb,
        balance_due_etb: Math.max(0, po.subtotalEtb - po.paidAmountEtb),
      })),
    };
  }

  // profit or gross_profit
  const netSales = invoices.reduce((s, i) => s + (i.totalAmountEtb - i.taxAmountEtb), 0);
  const cogs = invoices.reduce(
    (s, i) =>
      s +
      i.items.reduce((ls, line) => {
        const prod = params.products.find((p) => p.id === line.productId);
        return ls + (prod?.purchaseCostEtb ?? 0) * line.quantity;
      }, 0),
    0,
  );
  const opExp = params.expenses
    .filter((e) => inRange(e.incurredDate, start, end))
    .reduce((s, e) => s + e.amountEtb, 0);

  return {
    metric: params.metric,
    period: params.period,
    start_date: start,
    end_date: end,
    summary: {
      net_sales_etb: netSales,
      cogs_etb: cogs,
      gross_profit_etb: netSales - cogs,
      operating_expenses_etb: opExp,
      net_profit_etb: netSales - cogs - opExp,
    },
    by_customer: [],
    by_product: [],
    by_salesperson: [],
    accounts: [
      { account_code: '4000', account_name: 'Sales Revenue', account_type: 'revenue', amount_etb: netSales },
      { account_code: '5000', account_name: 'Cost of Goods Sold', account_type: 'cogs', amount_etb: cogs },
      { account_code: '6000', account_name: 'Operating Expenses', account_type: 'expense', amount_etb: opExp },
    ],
    documents: [],
  };
}

export function buildLocalActivityFeed(params: {
  role: UserRole;
  auditLogs: AuditLog[];
  usersDir: UserProfile[];
  actorUid?: string | null;
  category?: ActivityCategory | 'all' | null;
  startDate?: string | null;
  endDate?: string | null;
}): ActivityFeedPayload {
  if (!canViewOwnerActivityFeed(params.role)) {
    throw new Error('UNAUTHORIZED_ROLE');
  }

  const events: OwnerActivityEvent[] = params.auditLogs
    .map((log) => ({
      id: log.id,
      actor_uid: log.actorUid,
      actor_name: log.actorEmail,
      actor_role: log.actorRole,
      action: log.action,
      category: classifyAuditCategory(log.action, log.entityType),
      entity_type: log.entityType,
      entity_id: log.entityId,
      summary: log.summary,
      metadata: {},
      created_at: log.createdAt,
    }))
    .filter((ev) => {
      if (params.actorUid && ev.actor_uid !== params.actorUid) return false;
      if (params.category && params.category !== 'all' && ev.category !== params.category) return false;
      const day = ev.created_at.slice(0, 10);
      if (params.startDate && day < params.startDate) return false;
      if (params.endDate && day > params.endDate) return false;
      return true;
    });

  return {
    chain_valid: true,
    chain_total_rows: params.auditLogs.length,
    chain_detail: '',
    actors: params.usersDir.map((u) => ({
      uid: u.uid,
      display_name: u.displayName || u.email,
      role: u.role,
    })),
    events,
  };
}
