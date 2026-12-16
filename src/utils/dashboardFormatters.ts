import { DashboardPeriod, Language, UserRole } from '../types/erp';

export interface DeltaIndicator {
  direction: 'up' | 'down' | 'flat';
  percent: number | null;
  formatted: string;
}

export function isOwnerDashboardRole(role?: UserRole | string): boolean {
  return (
    role === UserRole.SUPER_ADMIN ||
    role === UserRole.GENERAL_MANAGER ||
    role === UserRole.ACCOUNTANT ||
    role === 'super_admin' ||
    role === 'general_manager' ||
    role === 'accountant'
  );
}

export function canViewOwnerActivityFeed(role?: UserRole | string): boolean {
  return (
    role === UserRole.SUPER_ADMIN ||
    role === UserRole.GENERAL_MANAGER ||
    role === 'super_admin' ||
    role === 'general_manager'
  );
}

export function formatExactEtb(amount: number, lang: Language): string {
  const safe = Number.isFinite(amount) ? amount : 0;
  const hasCents = Math.abs(safe % 1) >= 0.005;
  const formatted = new Intl.NumberFormat('en-US', {
    minimumFractionDigits: hasCents ? 2 : 0,
    maximumFractionDigits: hasCents ? 2 : 0,
  }).format(hasCents ? Number(safe.toFixed(2)) : Math.round(safe));
  return `${formatted} ${lang === 'am' ? 'ብር' : 'ETB'}`;
}

export function formatCompactEtb(amount: number, lang: Language): string {
  const safe = Number.isFinite(amount) ? amount : 0;
  const abs = Math.abs(safe);
  const sign = safe < 0 ? '-' : '';
  const unit = lang === 'am' ? 'ብር' : 'ETB';

  const formatScaled = (val: number, suffixEn: string, suffixAm: string): string => {
    const rounded = val >= 100 ? Math.round(val).toString() : Number(val.toFixed(1)).toString();
    const suffix = lang === 'am' ? ` ${suffixAm}` : suffixEn;
    return `${sign}${rounded}${suffix} ${unit}`;
  };

  if (abs >= 1_000_000_000) {
    return formatScaled(abs / 1_000_000_000, 'B', 'ቢ.');
  }
  if (abs >= 1_000_000) {
    return formatScaled(abs / 1_000_000, 'M', 'ሚ.');
  }
  if (abs >= 10_000) {
    return formatScaled(abs / 1_000, 'K', 'ሺ.');
  }
  return formatExactEtb(safe, lang);
}

export function calculateDeltaPercent(current: number, previous: number): DeltaIndicator {
  const c = Number.isFinite(current) ? current : 0;
  const p = Number.isFinite(previous) ? previous : 0;
  const diff = c - p;

  if (Math.abs(diff) < 0.005) {
    return { direction: 'flat', percent: 0, formatted: '0%' };
  }

  if (Math.abs(p) < 0.005) {
    return {
      direction: diff > 0 ? 'up' : 'down',
      percent: null,
      formatted: diff > 0 ? '+100%' : '-100%',
    };
  }

  const pct = (diff / Math.abs(p)) * 100;
  const rounded = Math.abs(pct) >= 10 ? Math.round(pct) : Number(pct.toFixed(1));
  const prefix = rounded > 0 ? '+' : '';
  return {
    direction: diff > 0 ? 'up' : 'down',
    percent: rounded,
    formatted: `${prefix}${rounded}%`,
  };
}

export function getPeriodLabel(period: DashboardPeriod, lang: Language): string {
  const map: Record<DashboardPeriod, { en: string; am: string }> = {
    today: { en: 'Today', am: 'ዛሬ' },
    week: { en: 'This week', am: 'ይህ ሳምንት' },
    month: { en: 'This month', am: 'ይህ ወር' },
    year: { en: 'This year', am: 'ይህ ዓመት' },
  };
  return map[period][lang];
}
