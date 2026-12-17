import { useState } from 'react';
import {
  AlertTriangle,
  ArrowDown,
  ArrowRight,
  ArrowUp,
  Building2,
  Database,
  Minus,
} from 'lucide-react';
import {
  ActiveView,
  CompanyProfile,
  DashboardAttentionItem,
  DashboardDrilldownMetric,
  DashboardPeriod,
  DashboardTrendPoint,
  Language,
  OwnerDashboardPayload,
  UserRole,
} from '../types/erp';
import { t, TranslationKey } from '../i18n/translations';
import {
  calculateDeltaPercent,
  canViewOwnerActivityFeed,
  formatCompactEtb,
  formatExactEtb,
  isOwnerDashboardRole,
} from '../utils/dashboardFormatters';
import { formatAuditEventPlain } from '../utils/auditFormatter';
import { formatInteger } from '../utils/inventoryLogic';

interface DashboardViewProps {
  language: Language;
  company: CompanyProfile;
  userRole: UserRole;
  period: DashboardPeriod;
  onChangePeriod: (period: DashboardPeriod) => void;
  dashboard: OwnerDashboardPayload | null;
  loading: boolean;
  onOpenDrilldown: (metric: DashboardDrilldownMetric) => void;
  onNavigate: (view: ActiveView) => void;
  canSeedSampleCompany?: boolean;
  seedingSample?: boolean;
  sampleNotice?: string | null;
  sampleError?: string | null;
  onSeedSampleCompany?: () => void;
}

const PERIOD_OPTIONS: Array<{ id: DashboardPeriod; labelKey: TranslationKey }> = [
  { id: 'today', labelKey: 'periodToday' },
  { id: 'week', labelKey: 'periodWeek' },
  { id: 'month', labelKey: 'periodMonth' },
  { id: 'year', labelKey: 'periodYear' },
];

function getAttentionLabel(item: DashboardAttentionItem, lang: Language): string {
  const count = item.count;
  switch (item.id) {
    case 'reconciliation_variance':
      return `${t(lang, 'attnReconciliation')} (${formatExactEtb(item.amount_etb, lang)})`;
    case 'discount_approval':
      return `${t(lang, 'attnDiscountApproval')} (${count})`;
    case 'overdue_receivables':
      return `${t(lang, 'attnOverdueReceivables')} (${count} · ${formatExactEtb(item.amount_etb, lang)})`;
    case 'low_stock':
      return `${t(lang, 'attnLowStock')} (${count})`;
    case 'expiring_warranties':
      return `${t(lang, 'attnExpiringWarranties')} (${count})`;
    case 'backup_overdue':
      return t(lang, 'attnBackupOverdue');
    case 'database_size':
      return `${t(lang, 'attnDatabaseSize')} (${count} MB)`;
    default:
      return '';
  }
}

function SalesProfitTrendChart({
  points,
  language,
}: {
  points: DashboardTrendPoint[];
  language: Language;
}) {
  const [hoveredIdx, setHoveredIdx] = useState<number | null>(null);

  if (points.length === 0) {
    return (
      <div className="py-10 text-center text-sm text-neutral-500">
        {t(language, 'noTrendData')}
      </div>
    );
  }

  const width = 760;
  const height = 220;
  const padX = 40;
  const padY = 24;
  const chartW = width - padX * 2;
  const chartH = height - padY * 2;

  const allVals = points.flatMap((p) => [p.net_sales_etb, p.net_profit_etb, 0]);
  const minVal = Math.min(...allVals);
  const maxVal = Math.max(...allVals, 1);
  const range = Math.max(1, maxVal - minVal);

  const xFor = (idx: number) =>
    points.length === 1 ? padX + chartW / 2 : padX + (idx / (points.length - 1)) * chartW;
  const yFor = (val: number) => padY + chartH - ((val - minVal) / range) * chartH;

  const zeroY = yFor(0);
  const salesPath = points
    .map((p, idx) => `${idx === 0 ? 'M' : 'L'} ${xFor(idx).toFixed(1)} ${yFor(p.net_sales_etb).toFixed(1)}`)
    .join(' ');
  const profitPath = points
    .map((p, idx) => `${idx === 0 ? 'M' : 'L'} ${xFor(idx).toFixed(1)} ${yFor(p.net_profit_etb).toFixed(1)}`)
    .join(' ');

  const activePoint = hoveredIdx !== null ? points[hoveredIdx] : points[points.length - 1];

  return (
    <div className="space-y-3">
      <div className="flex flex-wrap items-center justify-between gap-2 text-xs">
        <div className="flex items-center gap-4">
          <span className="inline-flex items-center gap-1.5 font-semibold text-[#0A0A0A]">
            <span className="w-3 h-[3px] bg-[#0A0A0A] inline-block" />
            {t(language, 'trendLegendSales')}
          </span>
          <span className="inline-flex items-center gap-1.5 font-semibold text-[#0A0A0A]">
            <span className="w-3 h-[3px] bg-[#FFC800] inline-block" />
            {t(language, 'trendLegendProfit')}
          </span>
        </div>
        {activePoint && (
          <div className="font-mono text-xs text-neutral-700 tabular-nums">
            <span className="font-bold text-[#0A0A0A]">{activePoint.label}</span>
            {' · '}
            {t(language, 'trendLegendSales')}: {formatCompactEtb(activePoint.net_sales_etb, language)}
            {' · '}
            {t(language, 'trendLegendProfit')}:{' '}
            <span className={activePoint.net_profit_etb < 0 ? 'text-red-700 font-bold' : 'font-bold'}>
              {formatCompactEtb(activePoint.net_profit_etb, language)}
            </span>
          </div>
        )}
      </div>

      <div className="w-full overflow-x-auto no-scrollbar">
        <svg
          viewBox={`0 0 ${width} ${height}`}
          className="w-full min-w-[320px] h-52 select-none"
          role="img"
          aria-label={t(language, 'salesProfitTrendTitle')}
        >
          <line
            x1={padX}
            y1={zeroY}
            x2={width - padX}
            y2={zeroY}
            stroke="#E5E5E5"
            strokeWidth="1"
          />

          <path d={salesPath} fill="none" stroke="#0A0A0A" strokeWidth="2.5" strokeLinecap="round" />
          <path d={profitPath} fill="none" stroke="#FFC800" strokeWidth="2.5" strokeLinecap="round" />

          {points.map((pt, idx) => {
            const cx = xFor(idx);
            const sy = yFor(pt.net_sales_etb);
            const py = yFor(pt.net_profit_etb);
            const showLabel =
              points.length <= 10 ||
              idx === 0 ||
              idx === points.length - 1 ||
              idx % Math.ceil(points.length / 6) === 0;
            return (
              <g
                key={pt.bucket_key}
                onMouseEnter={() => setHoveredIdx(idx)}
                onClick={() => setHoveredIdx(idx)}
                className="cursor-pointer"
              >
                <circle cx={cx} cy={sy} r={hoveredIdx === idx ? 5 : 3.5} fill="#0A0A0A" />
                <circle
                  cx={cx}
                  cy={py}
                  r={hoveredIdx === idx ? 5 : 3.5}
                  fill={pt.net_profit_etb < 0 ? '#DC2626' : '#FFC800'}
                  stroke="#0A0A0A"
                  strokeWidth="1"
                />
                {showLabel && (
                  <text
                    x={cx}
                    y={height - 4}
                    textAnchor="middle"
                    className="fill-neutral-500 text-[10px] font-mono"
                  >
                    {pt.label}
                  </text>
                )}
              </g>
            );
          })}
        </svg>
      </div>
    </div>
  );
}

export function DashboardView({
  language,
  company,
  userRole,
  period,
  onChangePeriod,
  dashboard,
  loading,
  onOpenDrilldown,
  onNavigate,
  canSeedSampleCompany = false,
  seedingSample = false,
  sampleNotice = null,
  sampleError = null,
  onSeedSampleCompany,
}: DashboardViewProps) {
  const [revealedCards, setRevealedCards] = useState<Record<string, boolean>>({});
  const isOwner = isOwnerDashboardRole(userRole);
  const canSeeActivity = canViewOwnerActivityFeed(userRole);

  const toggleExactReveal = (id: string) => {
    setRevealedCards((prev) => ({ ...prev, [id]: !prev[id] }));
  };

  if (loading && !dashboard) {
    return (
      <div className="space-y-6">
        <div className="h-12 bg-white border border-neutral-200 rounded-xl animate-pulse" />
        <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-4">
          {[1, 2, 3, 4, 5, 6].map((i) => (
            <div key={i} className="h-36 bg-white border border-neutral-200 rounded-xl animate-pulse" />
          ))}
        </div>
        <div className="h-56 bg-white border border-neutral-200 rounded-xl animate-pulse" />
      </div>
    );
  }

  const periodSelector = (
    <div
      role="group"
      aria-label="Dashboard period"
      className="inline-flex flex-wrap items-center gap-1 rounded-xl border border-neutral-200 bg-white p-1"
    >
      {PERIOD_OPTIONS.map((opt) => {
        const active = opt.id === period;
        return (
          <button
            key={opt.id}
            type="button"
            onClick={() => onChangePeriod(opt.id)}
            aria-pressed={active}
            className={`min-h-[38px] px-3 sm:px-4 py-1.5 rounded-lg text-xs sm:text-sm font-bold transition-colors whitespace-nowrap cursor-pointer ${
              active
                ? 'bg-[#FFC800] text-[#0A0A0A]'
                : 'text-neutral-700 hover:bg-neutral-100'
            }`}
          >
            {t(language, opt.labelKey)}
          </button>
        );
      })}
    </div>
  );

  const headerBlock = (subtitleKey: TranslationKey) => (
    <div className="flex flex-col md:flex-row md:items-center justify-between gap-4">
      <div className="min-w-0">
        <div className="flex items-center gap-2 mb-1">
          {company.isConfigured && company.logoUrl ? (
            <img
              src={company.logoUrl}
              alt={company.companyName}
              referrerPolicy="no-referrer"
              className="w-5 h-5 rounded object-contain border border-neutral-200 bg-white shrink-0"
            />
          ) : (
            <Building2 className="w-4 h-4 text-[#0A0A0A] shrink-0" />
          )}
          <span className="text-xs font-semibold text-neutral-600 truncate">
            {company.isConfigured ? company.companyName : t(language, 'brandName')}
          </span>
        </div>
        <h1 className="font-display text-2xl sm:text-3xl font-extrabold tracking-tight text-[#0A0A0A]">
          {t(language, 'navDashboard')}
        </h1>
        <p className="text-sm text-neutral-600 mt-0.5">{t(language, subtitleKey)}</p>
      </div>

      <div className="flex flex-wrap items-center gap-2.5">{periodSelector}</div>
    </div>
  );

  const attentionItems = (dashboard?.attention_items ?? []).slice(0, 5);
  const attentionBlock =
    attentionItems.length > 0 ? (
      <section
        aria-label={t(language, 'needsAttentionTitle')}
        className="bg-white border border-neutral-200 rounded-xl overflow-hidden"
      >
        <div className="px-5 py-3.5 border-b border-neutral-200 flex items-center gap-2">
          <AlertTriangle className="w-4 h-4 text-amber-600 shrink-0" aria-hidden="true" />
          <h2 className="font-display text-base font-bold text-[#0A0A0A]">
            {t(language, 'needsAttentionTitle')}
          </h2>
        </div>
        <ul className="divide-y divide-neutral-100">
          {attentionItems.map((item) => (
            <li key={item.id}>
              <button
                type="button"
                onClick={() => onNavigate(item.target_view)}
                className="w-full px-5 py-3.5 flex items-center justify-between gap-3 text-left hover:bg-neutral-50 transition-colors cursor-pointer"
              >
                <span
                  className={`text-sm font-semibold ${
                    item.severity === 'critical' ? 'text-red-700' : 'text-[#0A0A0A]'
                  }`}
                >
                  {getAttentionLabel(item, language)}
                </span>
                <ArrowRight className="w-4 h-4 text-neutral-500 shrink-0" aria-hidden="true" />
              </button>
            </li>
          ))}
        </ul>
      </section>
    ) : null;

  // Non-owner scoped dashboards (Sales & Warehouse roles)
  if (!isOwner) {
    const isSales = dashboard?.scope === 'sales';
    const ss = dashboard?.sales_summary;
    const ws = dashboard?.warehouse_summary;

    return (
      <div className="space-y-6">
        {headerBlock(isSales ? 'salesDashboardSubtitle' : 'warehouseDashboardSubtitle')}

        {isSales && ss ? (
          <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-4">
            <div className="bg-white border border-neutral-200 rounded-xl p-5">
              <p className="text-xs font-semibold text-neutral-600">{t(language, 'ownerKpiSales')}</p>
              <p className="mt-2 font-mono text-2xl font-extrabold text-[#0A0A0A] tabular-nums">
                <span className="sm:hidden">{formatCompactEtb(ss.net_sales_etb, language)}</span>
                <span className="hidden sm:inline">{formatExactEtb(ss.net_sales_etb, language)}</span>
              </p>
              <p className="text-xs text-neutral-500 mt-1.5">
                {t(language, 'invoicesCountLabel')}: {formatInteger(ss.invoice_count)}
              </p>
            </div>
            <div className="bg-white border border-neutral-200 rounded-xl p-5">
              <p className="text-xs font-semibold text-neutral-600">{t(language, 'ownerKpiReceivables')}</p>
              <p className="mt-2 font-mono text-2xl font-extrabold text-[#0A0A0A] tabular-nums">
                <span className="sm:hidden">{formatCompactEtb(ss.open_receivables_etb, language)}</span>
                <span className="hidden sm:inline">
                  {formatExactEtb(ss.open_receivables_etb, language)}
                </span>
              </p>
              <p className="text-xs text-red-700 font-semibold mt-1.5">
                {t(language, 'overdueTag')}: {formatInteger(ss.overdue_count)}
              </p>
            </div>
            <div className="bg-white border border-neutral-200 rounded-xl p-5">
              <p className="text-xs font-semibold text-neutral-600">
                {t(language, 'openQuotationsLabel')}
              </p>
              <p className="mt-2 font-mono text-2xl font-extrabold text-[#0A0A0A] tabular-nums">
                {formatInteger(ss.open_quotations_count)}
              </p>
            </div>
            <div className="bg-white border border-neutral-200 rounded-xl p-5">
              <p className="text-xs font-semibold text-neutral-600">
                {t(language, 'kpiAvailableUnits')}
              </p>
              <p className="mt-2 font-mono text-2xl font-extrabold text-[#0A0A0A] tabular-nums">
                {formatInteger(ss.available_units)}
              </p>
            </div>
          </div>
        ) : ws ? (
          <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-4">
            <div className="bg-white border border-neutral-200 rounded-xl p-5">
              <p className="text-xs font-semibold text-neutral-600">{t(language, 'kpiTotalUnits')}</p>
              <p className="mt-2 font-mono text-2xl font-extrabold text-[#0A0A0A] tabular-nums">
                {formatInteger(ws.total_units_on_hand)}
              </p>
              <p className="text-xs text-neutral-500 mt-1.5">
                {t(language, 'kpiAvailableUnits')}: {formatInteger(ws.available_units)}
              </p>
            </div>
            <div className="bg-white border border-neutral-200 rounded-xl p-5">
              <p className="text-xs font-semibold text-neutral-600">
                {t(language, 'kpiReservedUnits')}
              </p>
              <p className="mt-2 font-mono text-2xl font-extrabold text-[#0A0A0A] tabular-nums">
                {formatInteger(ws.reserved_units)}
              </p>
            </div>
            <div className="bg-white border border-neutral-200 rounded-xl p-5">
              <p className="text-xs font-semibold text-neutral-600">{t(language, 'kpiLowStock')}</p>
              <p className="mt-2 font-mono text-2xl font-extrabold text-amber-700 tabular-nums">
                {formatInteger(ws.low_or_out_count)}
              </p>
            </div>
            <div className="bg-white border border-neutral-200 rounded-xl p-5">
              <p className="text-xs font-semibold text-neutral-600">
                {t(language, 'pendingDeliveriesLabel')}
              </p>
              <p className="mt-2 font-mono text-2xl font-extrabold text-[#0A0A0A] tabular-nums">
                {formatInteger(ws.pending_deliveries_count)}
              </p>
            </div>
          </div>
        ) : null}

        {attentionBlock}

        <div className="flex justify-end">
          <button
            type="button"
            onClick={() => onNavigate('stock_overview')}
            className="inline-flex items-center gap-2 min-h-[44px] px-5 py-2.5 rounded-xl bg-[#0A0A0A] text-[#FFC800] text-sm font-bold hover:bg-neutral-800 cursor-pointer"
          >
            <span>{t(language, 'moreStockOverviewBtn')}</span>
            <ArrowRight className="w-4 h-4" />
          </button>
        </div>
      </div>
    );
  }

  // Owner Dashboard (Super Admin, General Manager, Accountant)
  const kpis = dashboard?.kpis;
  const profitVal = kpis?.profit.current_etb ?? 0;
  const isLoss = profitVal < 0;

  const cards: Array<{
    id: DashboardDrilldownMetric;
    title: string;
    subtitle: string;
    current: number;
    previous: number;
    isLossCard?: boolean;
    extraLine?: string;
    extraDanger?: boolean;
  }> = [
    {
      id: 'sales',
      title: t(language, 'ownerKpiSales'),
      subtitle: t(language, 'ownerKpiSubSales'),
      current: kpis?.sales.current_etb ?? 0,
      previous: kpis?.sales.previous_etb ?? 0,
    },
    {
      id: 'profit',
      title: isLoss ? t(language, 'ownerKpiLoss') : t(language, 'ownerKpiProfit'),
      subtitle: isLoss ? t(language, 'ownerKpiSubLoss') : t(language, 'ownerKpiSubProfit'),
      current: profitVal,
      previous: kpis?.profit.previous_etb ?? 0,
      isLossCard: isLoss,
    },
    {
      id: 'gross_profit',
      title: t(language, 'ownerKpiGrossProfit'),
      subtitle: t(language, 'ownerKpiSubGross'),
      current: kpis?.gross_profit.current_etb ?? 0,
      previous: kpis?.gross_profit.previous_etb ?? 0,
    },
    {
      id: 'receivables',
      title: t(language, 'ownerKpiReceivables'),
      subtitle: t(language, 'ownerKpiSubOverdue'),
      current: kpis?.receivables.current_etb ?? 0,
      previous: kpis?.receivables.previous_etb ?? 0,
      extraLine:
        (kpis?.receivables.overdue_etb ?? 0) > 0
          ? `${t(language, 'overdueTag')}: ${formatCompactEtb(kpis?.receivables.overdue_etb ?? 0, language)}`
          : undefined,
      extraDanger: (kpis?.receivables.overdue_etb ?? 0) > 0,
    },
    {
      id: 'cash_bank',
      title: t(language, 'ownerKpiCashBank'),
      subtitle: t(language, 'ownerKpiSubCashBank'),
      current: kpis?.cash_bank.current_etb ?? 0,
      previous: kpis?.cash_bank.previous_etb ?? 0,
    },
    {
      id: 'payables',
      title: t(language, 'ownerKpiPayables'),
      subtitle: t(language, 'ownerKpiSubPayables'),
      current: kpis?.payables.current_etb ?? 0,
      previous: kpis?.payables.previous_etb ?? 0,
    },
  ];

  const recentActivity = canSeeActivity ? (dashboard?.recent_activity ?? []).slice(0, 8) : [];

  const hasOperationalActivity = Boolean(
    kpis &&
      (kpis.sales.current_etb !== 0 ||
        kpis.gross_profit.current_etb !== 0 ||
        kpis.receivables.current_etb !== 0 ||
        kpis.cash_bank.current_etb !== 0 ||
        kpis.payables.current_etb !== 0),
  );

  return (
    <div className="space-y-6">
      {headerBlock('ownerDashboardSubtitle')}

      {sampleNotice && (
        <div
          role="status"
          className="p-3.5 rounded-xl bg-emerald-50 border border-emerald-200 text-xs sm:text-sm text-emerald-900 font-medium"
        >
          {sampleNotice}
        </div>
      )}

      {sampleError && (
        <div
          role="alert"
          className="p-3.5 rounded-xl bg-red-50 border border-red-200 text-xs sm:text-sm text-red-900 font-medium"
        >
          {sampleError}
        </div>
      )}

      {canSeedSampleCompany && onSeedSampleCompany && !hasOperationalActivity && (
        <section className="bg-white border border-neutral-200 rounded-xl p-5 sm:p-6 flex flex-col sm:flex-row sm:items-center justify-between gap-4">
          <div className="space-y-1 max-w-2xl">
            <h2 className="font-display text-base font-bold text-[#0A0A0A]">
              {t(language, 'loadSampleCompanyTitle')}
            </h2>
            <p className="text-xs sm:text-sm text-neutral-600">
              {t(language, 'loadSampleCompanyDesc')}
            </p>
          </div>
          <button
            type="button"
            disabled={seedingSample}
            onClick={onSeedSampleCompany}
            className="inline-flex items-center justify-center gap-2 min-h-[42px] px-4 py-2 rounded-lg bg-[#FFC800] text-[#0A0A0A] text-xs sm:text-sm font-bold hover:bg-[#e6b400] disabled:opacity-60 transition-colors shrink-0 cursor-pointer"
          >
            <Database className="w-4 h-4" />
            <span>
              {seedingSample
                ? t(language, 'loadingSampleCompany')
                : t(language, 'loadSampleCompanyBtn')}
            </span>
          </button>
        </section>
      )}

      {/* 6 Plain-Word KPI Cards */}
      <section aria-label="Key business metrics" className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-4">
        {cards.map((card) => {
          const delta = calculateDeltaPercent(card.current, card.previous);
          const isExactShown = Boolean(revealedCards[card.id]);
          const cardBg = card.isLossCard
            ? 'bg-red-50 border-red-300 text-red-950'
            : 'bg-white border-neutral-200 text-[#0A0A0A]';

          return (
            <div
              key={card.id}
              onClick={() => onOpenDrilldown(card.id)}
              onKeyDown={(e) => {
                if (e.key === 'Enter' || e.key === ' ') {
                  e.preventDefault();
                  onOpenDrilldown(card.id);
                }
              }}
              role="button"
              tabIndex={0}
              className={`rounded-xl border p-5 transition-colors hover:border-[#0A0A0A] cursor-pointer text-left flex flex-col justify-between gap-3 ${cardBg}`}
            >
              <div className="flex items-start justify-between gap-2">
                <div className="min-w-0">
                  <p
                    className={`text-sm font-bold ${
                      card.isLossCard ? 'text-red-800' : 'text-neutral-700'
                    }`}
                  >
                    {card.title}
                  </p>
                  <p
                    className={`text-xs mt-0.5 ${
                      card.isLossCard ? 'text-red-700' : 'text-neutral-500'
                    }`}
                  >
                    {card.subtitle}
                  </p>
                </div>

                <span
                  className={`inline-flex items-center gap-1 text-xs font-bold tabular-nums shrink-0 ${
                    delta.direction === 'up'
                      ? 'text-emerald-700'
                      : delta.direction === 'down'
                        ? 'text-red-700'
                        : 'text-neutral-500'
                  }`}
                >
                  {delta.direction === 'up' && <ArrowUp className="w-3.5 h-3.5" aria-hidden="true" />}
                  {delta.direction === 'down' && <ArrowDown className="w-3.5 h-3.5" aria-hidden="true" />}
                  {delta.direction === 'flat' && <Minus className="w-3.5 h-3.5" aria-hidden="true" />}
                  <span>{delta.formatted}</span>
                </span>
              </div>

              <div>
                {/* Mobile short number with tap-to-reveal exact amount */}
                <button
                  type="button"
                  onClick={(e) => {
                    e.stopPropagation();
                    toggleExactReveal(card.id);
                  }}
                  className="sm:hidden text-left font-mono text-2xl font-extrabold tabular-nums underline decoration-dotted underline-offset-4 cursor-pointer"
                >
                  {isExactShown
                    ? formatExactEtb(card.current, language)
                    : formatCompactEtb(card.current, language)}
                </button>
                <p className="sm:hidden text-[11px] text-neutral-500 mt-1">
                  {isExactShown ? t(language, 'exactAmountLabel') : t(language, 'tapExactHint')}
                </p>

                {/* Desktop & Tablet exact number */}
                <p
                  className={`hidden sm:block font-mono text-2xl font-extrabold tabular-nums ${
                    card.isLossCard ? 'text-red-900' : 'text-[#0A0A0A]'
                  }`}
                >
                  {formatExactEtb(card.current, language)}
                </p>

                {card.extraLine && (
                  <p
                    className={`text-xs font-semibold mt-1.5 tabular-nums ${
                      card.extraDanger ? 'text-red-700' : 'text-neutral-600'
                    }`}
                  >
                    {card.extraLine}
                  </p>
                )}
              </div>
            </div>
          );
        })}
      </section>

      {/* Needs Your Attention (max 5 lines, hidden if empty) */}
      {attentionBlock}

      {/* Sales vs Profit Trend Chart */}
      <section className="bg-white border border-neutral-200 rounded-xl p-5 sm:p-6 space-y-4">
        <div className="flex items-center justify-between gap-3">
          <h2 className="font-display text-base sm:text-lg font-bold text-[#0A0A0A]">
            {t(language, 'salesProfitTrendTitle')}
          </h2>
          <span className="text-xs font-medium text-neutral-500">
            {dashboard?.current_start} → {dashboard?.current_end}
          </span>
        </div>
        <SalesProfitTrendChart points={dashboard?.trend ?? []} language={language} />
      </section>

      {/* Who Did What (Super Admin & General Manager ONLY — never Accountant) */}
      {canSeeActivity && (
        <section className="bg-white border border-neutral-200 rounded-xl overflow-hidden">
          <div className="px-5 py-4 border-b border-neutral-200 flex items-center justify-between gap-3">
            <h2 className="font-display text-base font-bold text-[#0A0A0A]">
              {t(language, 'whoDidWhatTitle')}
            </h2>
            <button
              type="button"
              onClick={() => onNavigate('activity')}
              className="inline-flex items-center gap-1 text-xs font-bold text-[#0A0A0A] hover:underline cursor-pointer"
            >
              <span>{t(language, 'seeAllActivity')}</span>
              <ArrowRight className="w-3.5 h-3.5" />
            </button>
          </div>
          {recentActivity.length === 0 ? (
            <div className="p-6 text-sm text-neutral-500">{t(language, 'noRecentActivity')}</div>
          ) : (
            <ul className="divide-y divide-neutral-100">
              {recentActivity.map((ev) => (
                <li key={ev.id} className="px-5 py-3 text-xs sm:text-sm text-[#0A0A0A] leading-relaxed">
                  {formatAuditEventPlain(ev, language)}
                </li>
              ))}
            </ul>
          )}
        </section>
      )}

      {/* One-tap link to Stock & Operations Overview */}
      <div className="flex justify-end">
        <button
          type="button"
          onClick={() => onNavigate('stock_overview')}
          className="inline-flex items-center gap-2 min-h-[44px] px-5 py-2.5 rounded-xl bg-[#0A0A0A] text-[#FFC800] text-sm font-bold hover:bg-neutral-800 transition-colors cursor-pointer"
        >
          <span>{t(language, 'moreStockOverviewBtn')}</span>
          <ArrowRight className="w-4 h-4" />
        </button>
      </div>
    </div>
  );
}
