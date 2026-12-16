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

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }
  if (req.method !== 'POST') {
    return jsonResponse(405, { error: 'Method not allowed' });
  }

  const supabaseUrl = Deno.env.get('SUPABASE_URL');
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY');
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!supabaseUrl || !anonKey || !serviceRoleKey) {
    return jsonResponse(500, { error: 'Server environment is not configured.' });
  }

  const authHeader = req.headers.get('Authorization') ?? '';
  if (!authHeader.startsWith('Bearer ')) {
    return jsonResponse(401, { error: 'Missing authentication token.' });
  }

  // Verify caller JWT using anon client + caller token
  const callerClient = createClient(supabaseUrl, anonKey, {
    global: { headers: { Authorization: authHeader } },
    auth: { autoRefreshToken: false, persistSession: false },
  });
  const { data: userData, error: authErr } = await callerClient.auth.getUser();
  if (authErr || !userData?.user) {
    return jsonResponse(401, { error: 'Invalid or expired authentication session.' });
  }

  const actor = userData.user;
  const adminClient = createClient(supabaseUrl, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  // Verify active super_admin in database
  const { data: actorProfile, error: profErr } = await adminClient
    .from('profiles')
    .select('id, email, role, status')
    .eq('id', actor.id)
    .single();

  if (profErr || !actorProfile || actorProfile.status !== 'active' || actorProfile.role !== 'super_admin') {
    return jsonResponse(403, { error: 'UNAUTHORIZED_ROLE' });
  }

  // Enforce MFA AAL2 if caller has verified TOTP factors enrolled
  const { data: aalData } = await callerClient.auth.mfa.getAuthenticatorAssuranceLevel();
  if (aalData && aalData.nextLevel === 'aal2' && aalData.currentLevel !== 'aal2') {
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
      const department = String(body?.department ?? 'Operations').trim();
      const preferredLanguage = body?.preferredLanguage === 'en' ? 'en' : 'am';
      const accessRequestId = String(body?.accessRequestId ?? '').trim();
      const decisionNote = String(body?.decisionNote ?? '').trim().slice(0, 400);
      const setupMode = body?.setupMode === 'email_setup' ? 'email_setup' : 'initial_password';
      const rawPassword = typeof body?.initialPassword === 'string' ? body.initialPassword : '';

      if (displayName.length < 2 || !VALID_DB_ROLES.has(role)) {
        return jsonResponse(400, { error: 'Valid display name and role are required.' });
      }
      if (!email && !phone) {
        return jsonResponse(400, { error: 'Either email or phone number is required.' });
      }
      if (email && !/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) {
        return jsonResponse(400, { error: 'INVALID_EMAIL' });
      }

      if (accessRequestId) {
        const { data: reqRow, error: reqErr } = await adminClient
          .from('access_requests')
          .select('id, status')
          .eq('id', accessRequestId)
          .single();
        if (reqErr || !reqRow) {
          return jsonResponse(404, { error: 'ACCESS_REQUEST_NOT_FOUND' });
        }
        if (reqRow.status !== 'pending') {
          return jsonResponse(409, { error: 'ACCESS_REQUEST_ALREADY_DECIDED' });
        }
      }

      const initialPassword =
        setupMode === 'initial_password' ? rawPassword : generateStrongTempPassword(16);
      if (!isStrongPassword(initialPassword)) {
        return jsonResponse(400, { error: 'WEAK_PASSWORD' });
      }

      const { data: created, error: createErr } = await adminClient.auth.admin.createUser({
        email: email || undefined,
        phone: phone || undefined,
        password: initialPassword,
        email_confirm: Boolean(email),
        phone_confirm: Boolean(phone),
        user_metadata: {
          display_name: displayName,
          role,
          department,
        },
      });

      if (createErr || !created?.user) {
        return jsonResponse(400, { error: createErr?.message ?? 'Failed to create staff user.' });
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
        await adminClient.auth.admin.deleteUser(newUid).catch(() => {});
        return jsonResponse(400, { error: insertErr.message });
      }

      await adminClient.from('audit_log').insert({
        prev_hash: '',
        row_hash: '',
        actor_uid: actor.id,
        actor_email: actorProfile.email ?? actor.email ?? actor.id,
        actor_role: 'super_admin',
        action: 'STAFF_ACCOUNT_CREATED',
        entity_type: 'profile',
        entity_id: newUid,
        summary: `Provisioned staff account for ${displayName} (${email || phone}) with role ${role}`,
        metadata: { role, department, must_change_password: true, access_request_id: accessRequestId || null },
      });

      if (accessRequestId) {
        const { error: approveErr } = await adminClient.rpc('approve_access_request_server', {
          p_request_id: accessRequestId,
          p_user_id: newUid,
          p_role: role,
          p_note: decisionNote,
          p_actor_uid: actor.id,
        });
        if (approveErr) {
          return jsonResponse(400, { error: approveErr.message });
        }
      }

      return jsonResponse(201, {
        ok: true,
        userId: newUid,
        temporaryPassword: initialPassword,
        accessRequestId: accessRequestId || null,
      });
    }

    if (action === 'update_role_status') {
      const targetUid = String(body?.targetUid ?? '');
      const role = String(body?.role ?? '');
      const department = String(body?.department ?? 'Operations').trim();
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
        .single();

      if (targetErr || !targetProfile) {
        return jsonResponse(404, { error: 'Target staff profile not found.' });
      }
      if (targetProfile.role === 'super_admin' && !targetProfile.created_by_uid) {
        return jsonResponse(403, { error: 'CANNOT_MODIFY_BOOTSTRAP_ADMIN' });
      }

      const { error: updErr } = await adminClient
        .from('profiles')
        .update({ role, department, status })
        .eq('id', targetUid);

      if (updErr) {
        return jsonResponse(400, { error: updErr.message });
      }

      await adminClient.from('audit_log').insert({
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
      });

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
        return jsonResponse(400, { error: resetErr.message });
      }

      await adminClient
        .from('profiles')
        .update({ must_change_password: true })
        .eq('id', targetUid);

      await adminClient.from('audit_log').insert({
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
      });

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
