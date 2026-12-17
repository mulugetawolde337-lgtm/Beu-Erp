// Supabase Edge Function: staff-admin
// Server-only staff provisioning, role/status updates, and password resets.
// Strictly verifies caller JWT + active super_admin role (and MFA AAL2 when enrolled).
// Uses SUPABASE_SERVICE_ROLE_KEY strictly on server; never exposed to client.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const VALID_DB_ROLES = new Set([
  'super_admin',
  'general_manager',
  'sales_manager',
  'salesperson',
  'warehouse_manager',
  'warehouse_employee',
  'accountant',
]);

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

function generateStrongTempPassword(length = 14): string {
  const upper = 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  const lower = 'abcdefghijkmnopqrstuvwxyz';
  const digits = '23456789';
  const symbols = '!@#$%^&*-_';
  const all = upper + lower + digits + symbols;
  const pick = (chars: string) => {
    const buf = new Uint32Array(1);
    crypto.getRandomValues(buf);
    return chars[buf[0] % chars.length];
  };
  const out = [pick(upper), pick(lower), pick(digits), pick(symbols)];
  while (out.length < length) out.push(pick(all));
  for (let i = out.length - 1; i > 0; i--) {
    const buf = new Uint32Array(1);
    crypto.getRandomValues(buf);
    const j = buf[0] % (i + 1);
    [out[i], out[j]] = [out[j], out[i]];
  }
  return out.join('');
}

function decodeJwtPayload(jwt: string): Record<string, unknown> | null {
  try {
    const parts = jwt.split('.');
    if (parts.length < 2) return null;
    const base64 = parts[1].replace(/-/g, '+').replace(/_/g, '/');
    const padded = base64 + '='.repeat((4 - (base64.length % 4)) % 4);
    const json = atob(padded);
    const parsed = JSON.parse(json);
    return parsed && typeof parsed === 'object' ? (parsed as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

function isPhoneProviderError(err: { message?: string; code?: string } | null | undefined): boolean {
  const msg = `${err?.code ?? ''} ${err?.message ?? ''}`.toLowerCase();
  return (
    msg.includes('phone_provider') ||
    msg.includes('phone provider') ||
    msg.includes('sms') ||
    msg.includes('phone signups') ||
    msg.includes('unsupported phone') ||
    (msg.includes('phone') && (msg.includes('disabled') || msg.includes('not allowed') || msg.includes('invalid')))
  );
}

function mapCreateAuthUserError(
  err: { message?: string; code?: string } | null | undefined,
  hasEmail: boolean,
): { status: number; code: string } {
  const code = String(err?.code ?? '').toLowerCase();
  const msg = String(err?.message ?? '').toLowerCase();

  if (
    code === 'not_admin' ||
    msg.includes('user not allowed') ||
    msg.includes('invalid api key') ||
    msg.includes('service_role')
  ) {
    return { status: 500, code: 'SERVER_NOT_CONFIGURED' };
  }
  if (code === 'email_exists' || msg.includes('already been registered') || msg.includes('user already registered')) {
    return { status: 409, code: 'EMAIL_ALREADY_EXISTS' };
  }
  if (code === 'phone_exists' || (msg.includes('phone') && msg.includes('already'))) {
    return { status: 409, code: 'PHONE_ALREADY_EXISTS' };
  }
  if (!hasEmail && isPhoneProviderError(err)) {
    return { status: 400, code: 'PHONE_AUTH_DISABLED' };
  }
  if (msg.includes('invalid email') || code === 'invalid_email' || msg.includes('unable to validate email')) {
    return { status: 400, code: 'INVALID_EMAIL' };
  }
  if (msg.includes('password') && (msg.includes('weak') || msg.includes('should be') || msg.includes('length'))) {
    return { status: 400, code: 'WEAK_PASSWORD' };
  }
  return { status: 400, code: err?.message || 'EMPLOYEE_CREATE_FAILED' };
}

function isServiceKeyOrPermissionError(err: { message?: string; code?: string } | null | undefined): boolean {
  const code = String(err?.code ?? '').toLowerCase();
  const msg = String(err?.message ?? '').toLowerCase();
  return (
    code === '42501' ||
    code === 'pgrst301' ||
    msg.includes('permission denied') ||
    msg.includes('invalid api key') ||
    msg.includes('invalid jwt') ||
    msg.includes('jwt') ||
    msg.includes('not_admin') ||
    msg.includes('unauthorized')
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
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY') ?? '';
  if (!supabaseUrl || !serviceRoleKey) {
    return jsonResponse(500, { error: 'SERVER_NOT_CONFIGURED' });
  }

  const serviceRolePayload = decodeJwtPayload(serviceRoleKey);
  if (
    serviceRoleKey.startsWith('sb_publishable_') ||
    (typeof serviceRolePayload?.role === 'string' && serviceRolePayload.role === 'anon')
  ) {
    console.error('staff-admin: SUPABASE_SERVICE_ROLE_KEY is configured with a non-privileged anon/publishable key.');
    return jsonResponse(500, { error: 'SERVER_NOT_CONFIGURED' });
  }

  const authHeader = req.headers.get('Authorization') ?? '';
  const bearerMatch = authHeader.match(/^Bearer\s+(.+)$/i);
  const jwt = bearerMatch?.[1]?.trim() ?? '';
  if (!jwt) {
    return jsonResponse(401, { error: 'SESSION_EXPIRED' });
  }

  const adminClient = createClient(supabaseUrl, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  // Verify caller JWT directly via admin auth API (reliable regardless of persistSession: false)
  const { data: userData, error: authErr } = await adminClient.auth.getUser(jwt);
  if (authErr || !userData?.user) {
    return jsonResponse(401, { error: 'SESSION_EXPIRED' });
  }

  const actor = userData.user;

  // Verify active super_admin in database
  let { data: actorProfile, error: profErr } = await adminClient
    .from('profiles')
    .select('id, email, role, status')
    .eq('id', actor.id)
    .maybeSingle();

  // If service_role lookup was blocked by strict RLS (returning null without error) or failed,
  // verify using caller's own verified JWT via PostgREST RLS (id = auth.uid()) to distinguish
  // RLS/key misconfiguration from genuine missing/non-admin profiles.
  if ((profErr || !actorProfile) && anonKey) {
    const callerClient = createClient(supabaseUrl, anonKey, {
      auth: { autoRefreshToken: false, persistSession: false },
      global: { headers: { Authorization: `Bearer ${jwt}` } },
    });
    const callerRes = await callerClient
      .from('profiles')
      .select('id, email, role, status')
      .eq('id', actor.id)
      .maybeSingle();

    if (!callerRes.error && callerRes.data && !profErr) {
      actorProfile = callerRes.data;
    } else if (profErr) {
      console.error('staff-admin profile lookup error:', profErr.code, profErr.message);
      if (isServiceKeyOrPermissionError(profErr)) {
        return jsonResponse(500, { error: 'SERVER_NOT_CONFIGURED' });
      }
      return jsonResponse(500, { error: 'PROFILE_LOOKUP_FAILED' });
    }
  } else if (profErr) {
    console.error('staff-admin profile lookup error:', profErr.code, profErr.message);
    if (isServiceKeyOrPermissionError(profErr)) {
      return jsonResponse(500, { error: 'SERVER_NOT_CONFIGURED' });
    }
    return jsonResponse(500, { error: 'PROFILE_LOOKUP_FAILED' });
  }

  if (!actorProfile) {
    return jsonResponse(403, { error: 'ACCOUNT_NOT_PROVISIONED' });
  }

  const actorStatus = String(actorProfile.status ?? '').trim().toLowerCase();
  const actorRole = String(actorProfile.role ?? '').trim().toLowerCase();

  if (actorStatus !== 'active') {
    return jsonResponse(403, { error: 'ACCOUNT_DEACTIVATED' });
  }
  if (actorRole !== 'super_admin') {
    return jsonResponse(403, { error: 'UNAUTHORIZED_ROLE' });
  }

  // Enforce MFA AAL2 if caller has verified TOTP/MFA factors enrolled
  let verifiedFactors = Array.isArray(actor.factors)
    ? actor.factors.filter((f) => f.status === 'verified')
    : [];
  if (verifiedFactors.length === 0) {
    const { data: factorList } = await adminClient.auth.admin.mfa
      .listFactors({ userId: actor.id })
      .catch(() => ({ data: null }));
    if (factorList?.factors) {
      verifiedFactors = factorList.factors.filter((f) => f.status === 'verified');
    }
  }
  const jwtPayload = decodeJwtPayload(jwt);
  const currentAal = typeof jwtPayload?.aal === 'string' ? jwtPayload.aal : null;
  if (verifiedFactors.length > 0 && currentAal !== 'aal2') {
    return jsonResponse(403, { error: 'MFA_REQUIRED' });
  }

  try {
    const body = await req.json();
    const action = String(body?.action ?? '');

    if (action === 'create_staff') {
      const displayName = String(body?.displayName ?? '').trim();
      const email = String(body?.email ?? '').trim().toLowerCase();
      const phone = String(body?.phone ?? '').trim();
      const role = String(body?.role ?? '');
      const department = String(body?.department ?? 'Operations').trim() || 'Operations';
      const preferredLanguage = body?.preferredLanguage === 'en' ? 'en' : 'am';
      const setupMode = body?.setupMode === 'email_setup' ? 'email_setup' : 'initial_password';
      const rawPassword = typeof body?.initialPassword === 'string' ? body.initialPassword : '';

      if (displayName.length < 2 || !VALID_DB_ROLES.has(role)) {
        return jsonResponse(400, { error: 'INVALID_EMPLOYEE_DETAILS' });
      }
      if (!email && !phone) {
        return jsonResponse(400, { error: 'MISSING_IDENTIFIER' });
      }
      if (email && !/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) {
        return jsonResponse(400, { error: 'INVALID_EMAIL' });
      }

      const initialPassword =
        setupMode === 'initial_password' ? rawPassword : generateStrongTempPassword(16);
      if (!isStrongPassword(initialPassword)) {
        return jsonResponse(400, { error: 'WEAK_PASSWORD' });
      }

      const metadataPayload = {
        display_name: displayName,
        role,
        department,
        ...(phone ? { phone_number: phone } : {}),
      };

      let { data: created, error: createErr } = await adminClient.auth.admin.createUser({
        email: email || undefined,
        phone: phone || undefined,
        password: initialPassword,
        email_confirm: Boolean(email),
        phone_confirm: Boolean(phone),
        user_metadata: metadataPayload,
      });

      // If both email and optional phone were provided and Supabase Phone Auth is disabled/unavailable,
      // fall back cleanly to creating the auth user by email while keeping phone_last4 on profile.
      if ((createErr || !created?.user) && email && phone && isPhoneProviderError(createErr)) {
        const retryRes = await adminClient.auth.admin.createUser({
          email,
          password: initialPassword,
          email_confirm: true,
          user_metadata: metadataPayload,
        });
        created = retryRes.data;
        createErr = retryRes.error;
      }

      if (createErr || !created?.user) {
        const mapped = mapCreateAuthUserError(createErr, Boolean(email));
        return jsonResponse(mapped.status, { error: mapped.code });
      }

      const newUid = created.user.id;
      const phoneDigits = phone.replace(/\D/g, '');
      const { error: insertErr } = await adminClient.from('profiles').insert({
        id: newUid,
        email: email || null,
        phone_last4: phoneDigits.slice(-4),
        display_name: displayName,
        role,
        department,
        status: 'active',
        must_change_password: true,
        preferred_language: preferredLanguage,
        created_by_uid: actor.id,
      });

      if (insertErr) {
        console.error('staff-admin profile insert error:', insertErr.code, insertErr.message);
        await adminClient.auth.admin.deleteUser(newUid).catch(() => {});
        if (isServiceKeyOrPermissionError(insertErr)) {
          return jsonResponse(500, { error: 'SERVER_NOT_CONFIGURED' });
        }
        const isDuplicate =
          insertErr.code === '23505' || insertErr.message.toLowerCase().includes('duplicate');
        return jsonResponse(isDuplicate ? 409 : 400, {
          error: isDuplicate ? 'EMAIL_ALREADY_EXISTS' : 'EMPLOYEE_CREATE_FAILED',
        });
      }

      await adminClient
        .from('audit_log')
        .insert({
          prev_hash: '',
          row_hash: '',
          actor_uid: actor.id,
          actor_email: actorProfile.email ?? actor.email ?? actor.id,
          actor_role: 'super_admin',
          action: 'STAFF_ACCOUNT_CREATED',
          entity_type: 'profile',
          entity_id: newUid,
          summary: `Provisioned staff account for ${displayName} (${email || phone}) with role ${role}`,
          metadata: { role, department, must_change_password: true },
        })
        .then(() => undefined, () => undefined);

      return jsonResponse(201, {
        ok: true,
        userId: newUid,
        temporaryPassword: initialPassword,
      });
    }

    if (action === 'update_role_status') {
      const targetUid = String(body?.targetUid ?? '');
      const role = String(body?.role ?? '');
      const department = String(body?.department ?? 'Operations').trim() || 'Operations';
      const status = body?.isActive === false ? 'suspended' : 'active';

      if (!targetUid || !VALID_DB_ROLES.has(role)) {
        return jsonResponse(400, { error: 'Invalid target user or role.' });
      }
      if (targetUid === actor.id) {
        return jsonResponse(403, { error: 'CANNOT_MODIFY_SELF' });
      }

      const { data: targetProfile, error: targetErr } = await adminClient
        .from('profiles')
        .select('id, email, role, created_by_uid')
        .eq('id', targetUid)
        .maybeSingle();

      if (targetErr) {
        console.error('staff-admin target lookup error:', targetErr.code, targetErr.message);
        if (isServiceKeyOrPermissionError(targetErr)) {
          return jsonResponse(500, { error: 'SERVER_NOT_CONFIGURED' });
        }
        return jsonResponse(500, { error: 'PROFILE_LOOKUP_FAILED' });
      }
      if (!targetProfile) {
        return jsonResponse(404, { error: 'TARGET_PROFILE_NOT_FOUND' });
      }
      if (targetProfile.role === 'super_admin' && !targetProfile.created_by_uid) {
        return jsonResponse(403, { error: 'CANNOT_MODIFY_BOOTSTRAP_ADMIN' });
      }

      const { error: updErr } = await adminClient
        .from('profiles')
        .update({ role, department, status })
        .eq('id', targetUid);

      if (updErr) {
        console.error('staff-admin role/status update error:', updErr.code, updErr.message);
        if (isServiceKeyOrPermissionError(updErr)) {
          return jsonResponse(500, { error: 'SERVER_NOT_CONFIGURED' });
        }
        return jsonResponse(400, { error: 'EMPLOYEE_UPDATE_FAILED' });
      }

      await adminClient
        .from('audit_log')
        .insert({
          prev_hash: '',
          row_hash: '',
          actor_uid: actor.id,
          actor_email: actorProfile.email ?? actor.email ?? actor.id,
          actor_role: 'super_admin',
          action: 'STAFF_ROLE_STATUS_UPDATED',
          entity_type: 'profile',
          entity_id: targetUid,
          summary: `Updated ${targetProfile.email ?? targetUid} to role=${role}, status=${status}`,
          metadata: { role, department, status },
        })
        .then(() => undefined, () => undefined);

      return jsonResponse(200, { ok: true });
    }

    if (action === 'reset_password') {
      const targetUid = String(body?.targetUid ?? '');
      if (!targetUid || targetUid === actor.id) {
        return jsonResponse(400, { error: 'Valid target user ID is required.' });
      }

      const tempPassword = generateStrongTempPassword(14);
      const { error: resetErr } = await adminClient.auth.admin.updateUserById(targetUid, {
        password: tempPassword,
      });
      if (resetErr) {
        console.error('staff-admin password reset error:', resetErr.code, resetErr.message);
        if (isServiceKeyOrPermissionError(resetErr)) {
          return jsonResponse(500, { error: 'SERVER_NOT_CONFIGURED' });
        }
        return jsonResponse(400, { error: 'PASSWORD_RESET_FAILED' });
      }

      await adminClient
        .from('profiles')
        .update({ must_change_password: true })
        .eq('id', targetUid);

      await adminClient
        .from('audit_log')
        .insert({
          prev_hash: '',
          row_hash: '',
          actor_uid: actor.id,
          actor_email: actorProfile.email ?? actor.email ?? actor.id,
          actor_role: 'super_admin',
          action: 'STAFF_PASSWORD_RESET',
          entity_type: 'profile',
          entity_id: targetUid,
          summary: `Reset password and required password change on next login for user ${targetUid}`,
          metadata: { must_change_password: true },
        })
        .then(() => undefined, () => undefined);

      return jsonResponse(200, {
        ok: true,
        temporaryPassword: tempPassword,
      });
    }

    return jsonResponse(400, { error: 'Unsupported action.' });
  } catch (err) {
    return jsonResponse(500, {
      error: err instanceof Error ? err.message : 'Staff administration request failed.',
    });
  }
});
