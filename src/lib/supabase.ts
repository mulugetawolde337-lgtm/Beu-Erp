import { createClient, type SupabaseClient } from '@supabase/supabase-js';

const env = (import.meta as unknown as { env?: Record<string, string | undefined> }).env;
const SUPABASE_URL = (env?.VITE_SUPABASE_URL ?? '').trim();
const SUPABASE_ANON_KEY = (env?.VITE_SUPABASE_ANON_KEY ?? '').trim();

let cachedClient: SupabaseClient | null = null;

export interface SupabaseConfigStatus {
  configured: boolean;
  missingUrl: boolean;
  missingAnonKey: boolean;
}

export function getSupabaseConfigStatus(): SupabaseConfigStatus {
  const validUrl = Boolean(SUPABASE_URL && /^https?:\/\/.+/.test(SUPABASE_URL));
  const validAnonKey = Boolean(SUPABASE_ANON_KEY && SUPABASE_ANON_KEY.length > 20);
  return {
    configured: validUrl && validAnonKey,
    missingUrl: !validUrl,
    missingAnonKey: !validAnonKey,
  };
}

export function isSupabaseConfigured(): boolean {
  return getSupabaseConfigStatus().configured;
}

export function getSupabaseClient(): SupabaseClient {
  if (!isSupabaseConfigured()) {
    throw new Error('SUPABASE_NOT_CONFIGURED');
  }
  if (!cachedClient) {
    cachedClient = createClient(SUPABASE_URL, SUPABASE_ANON_KEY, {
      auth: {
        autoRefreshToken: true,
        persistSession: true,
        detectSessionInUrl: true,
      },
    });
  }
  return cachedClient;
}
