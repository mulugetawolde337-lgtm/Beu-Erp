// Supabase Edge Function: bootstrap-company
// One-time atomic bootstrap of Company, Settings, and founding Super Administrator.
// Uses SUPABASE_SERVICE_ROLE_KEY strictly on the server; closes permanently once configured.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

function jsonResponse(status: number, body: Record<string, unknown>) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });
}

function isStrongPassword(pw: string): boolean {
  return (
    pw.length >= 10 &&
    /[A-Z]/.test(pw) &&
    /[a-z]/.test(pw) &&
    /[0-9]/.test(pw) &&
    /[^A-Za-z0-9]/.test(pw)
  );
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }
  if (req.method !== 'POST') {
    return jsonResponse(405, { error: 'Method not allowed' });
  }

  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!supabaseUrl || !serviceRoleKey) {
    return jsonResponse(500, { error: 'Server environment is not configured.' });
  }

  const adminClient = createClient(supabaseUrl, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  try {
    const payload = await req.json();
    const companyName = String(payload?.companyName ?? '').trim();
    const companyEmail = String(payload?.companyEmail ?? '').trim().toLowerCase();
    const phone = String(payload?.phone ?? '').trim();
    const address = String(payload?.address ?? '').trim();
    const adminDisplayName = String(payload?.adminDisplayName ?? '').trim();
    const adminEmail = String(payload?.adminEmail ?? '').trim().toLowerCase();
    const adminPassword = String(payload?.adminPassword ?? '');
    const preferredLanguage = payload?.preferredLanguage === 'am' ? 'am' : 'en';

    if (companyName.length < 2 || adminDisplayName.length < 2) {
      return jsonResponse(400, { error: 'Valid company name and administrator name are required.' });
    }
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(adminEmail)) {
      return jsonResponse(400, { error: 'Valid administrator email is required.' });
    }
    if (!isStrongPassword(adminPassword)) {
      return jsonResponse(400, { error: 'WEAK_PASSWORD' });
    }

    // Enforce single-use bootstrap on the server
    const { data: existingAdmin } = await adminClient
      .from('profiles')
      .select('id')
      .eq('role', 'super_admin')
      .eq('status', 'active')
      .limit(1);

    if (existingAdmin && existingAdmin.length > 0) {
      return jsonResponse(409, { error: 'SETUP_ALREADY_COMPLETED' });
    }

    const { data: createdUser, error: userErr } = await adminClient.auth.admin.createUser({
      email: adminEmail,
      password: adminPassword,
      email_confirm: true,
      user_metadata: {
        display_name: adminDisplayName,
        role: 'super_admin',
      },
    });

    if (userErr || !createdUser?.user) {
      return jsonResponse(400, { error: userErr?.message ?? 'Unable to create administrator user.' });
    }

    const uid = createdUser.user.id;

    // Roll back auth user if database inserts fail
    try {
      const { data: companyRow, error: companyErr } = await adminClient
        .from('companies')
        .insert({
          company_name: companyName,
          business_subtitle: 'Power Generation & Water Pump Distribution',
          company_email: companyEmail,
          phone_last4: phone.replace(/\D/g, '').slice(-4),
          address,
          is_configured: true,
          updated_by_uid: uid,
        })
        .select('id')
        .single();

      if (companyErr || !companyRow) {
        throw new Error(companyErr?.message ?? 'Company insert failed');
      }

      const { error: settingsErr } = await adminClient.from('settings').insert({
        company_id: companyRow.id,
        vat_rate_percent: 15.0,
        default_currency: 'ETB',
        quote_expiry_hours: 48,
        updated_by_uid: uid,
      });
      if (settingsErr) throw new Error(settingsErr.message);

      const { error: profileErr } = await adminClient.from('profiles').insert({
        id: uid,
        email: adminEmail,
        display_name: adminDisplayName,
        role: 'super_admin',
        department: 'Executive Management',
        status: 'active',
        must_change_password: false,
        preferred_language: preferredLanguage,
      });
      if (profileErr) throw new Error(profileErr.message);

      await adminClient.from('audit_log').insert({
        prev_hash: '',
        row_hash: '',
        actor_uid: uid,
        actor_email: adminEmail,
        actor_role: 'super_admin',
        action: 'ORG_BOOTSTRAP_COMPLETED',
        entity_type: 'company',
        entity_id: companyRow.id,
        summary: `Initialized BEU ERP workspace for ${companyName} with Super Administrator ${adminEmail}`,
        metadata: { company_name: companyName },
      });

      return jsonResponse(201, {
        ok: true,
        companyId: companyRow.id,
        userId: uid,
      });
    } catch (innerErr) {
      await adminClient.auth.admin.deleteUser(uid).catch(() => {});
      throw innerErr;
    }
  } catch (err) {
    return jsonResponse(500, {
      error: err instanceof Error ? err.message : 'Workspace bootstrap failed.',
    });
  }
});
