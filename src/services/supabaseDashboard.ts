import { getSupabaseClient } from '../lib/supabase';
import {
  ActivityCategory,
  ActivityFeedPayload,
  DashboardDrilldownMetric,
  DashboardDrilldownPayload,
  DashboardPeriod,
  OwnerDashboardPayload,
} from '../types/erp';

const DASHBOARD_CACHE_TTL_MS = 20_000;

interface CacheEntry {
  expiresAt: number;
  payload: OwnerDashboardPayload;
}

const ownerDashboardCache = new Map<string, CacheEntry>();

export function invalidateDashboardCache(): void {
  ownerDashboardCache.clear();
}

export async function fetchOwnerDashboardSupabase(params: {
  userId: string;
  role: string;
  period: DashboardPeriod;
  forceRefresh?: boolean;
}): Promise<OwnerDashboardPayload> {
  const cacheKey = `${params.userId}:${params.role}:${params.period}`;
  const now = Date.now();

  if (!params.forceRefresh) {
    const cached = ownerDashboardCache.get(cacheKey);
    if (cached && cached.expiresAt > now) {
      return cached.payload;
    }
  }

  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_owner_dashboard_server', {
    p_period: params.period,
  });

  if (error) {
    throw new Error(error.message);
  }

  const payload = data as OwnerDashboardPayload;
  ownerDashboardCache.set(cacheKey, {
    expiresAt: now + DASHBOARD_CACHE_TTL_MS,
    payload,
  });

  return payload;
}

export async function fetchDashboardDrilldownSupabase(params: {
  metric: DashboardDrilldownMetric;
  period: DashboardPeriod;
  startDate?: string | null;
  endDate?: string | null;
}): Promise<DashboardDrilldownPayload> {
  const supabase = getSupabaseClient();
  const { data, error } = await supabase.rpc('get_dashboard_drilldown_server', {
    p_metric: params.metric,
    p_period: params.period,
    p_start_date: params.startDate || null,
    p_end_date: params.endDate || null,
  });

  if (error) {
    throw new Error(error.message);
  }

  return data as DashboardDrilldownPayload;
}

export async function fetchActivityFeedSupabase(params: {
  actorUid?: string | null;
  category?: ActivityCategory | 'all' | null;
  startDate?: string | null;
  endDate?: string | null;
  limit?: number;
}): Promise<ActivityFeedPayload> {
  const supabase = getSupabaseClient();
  const normalizedCategory =
    params.category && params.category !== 'all' ? params.category : null;

  const { data, error } = await supabase.rpc('list_activity_feed_server', {
    p_actor_uid: params.actorUid || null,
    p_category: normalizedCategory,
    p_start_date: params.startDate || null,
    p_end_date: params.endDate || null,
    p_limit: params.limit ?? 120,
  });

  if (error) {
    throw new Error(error.message);
  }

  return data as ActivityFeedPayload;
}
