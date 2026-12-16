// Supabase Edge Function: request-access
// Public moderated access request intake endpoint.
// Uses SUPABASE_SERVICE_ROLE_KEY and TURNSTILE_SECRET_KEY strictly on the server.
// Always returns a generic success message whether or not an account/request already exists.

import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

const GENERIC_SUCCESS_MESSAGE = 'We received your request. The administrator will contact you.';

function jsonResponse(status: number, body: Record<string, unknown>) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });
}

function normalizePhone(raw: string): string | null {
  const cleaned = raw.replace(/[\s\-().]/g, '').trim();
  if (!cleaned) return null;
  if (/^\+[1-9][0-9]{7,14}$/.test(cleaned)) return cleaned;
  if (/^0[79][0-9]{8}$/.test(cleaned)) return `+251${cleaned.slice(1)}`;
  if (/^251[79][0-9]{8}$/.test(cleaned)) return `+${cleaned}`;
  return null;
}

function isValidEmail(raw: string): boolean {
  const trimmed = raw.trim();
  if (trimmed.length < 5 || trimmed.length > 200) return false;
  return /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(trimmed);
}

async function sha256Hex(input: string): Promise<string> {
  if (!input) return '';
  const data = new TextEncoder().encode(input);
  const digest = await crypto.subtle.digest('SHA-256', data);
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
}

function extractClientIp(req: Request): string {
  const cfIp = req.headers.get('cf-connecting-ip')?.trim();
  if (cfIp) return cfIp;
  const xff = req.headers.get('x-forwarded-for')?.split(',')[0]?.trim();
  if (xff) return xff;
  const realIp = req.headers.get('x-real-ip')?.trim();
  return realIp || 'unknown';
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
  const turnstileSecret = (Deno.env.get('TURNSTILE_SECRET_KEY') ?? '').trim();
  const allowDevBypass = Deno.env.get('ALLOW_UNVERIFIED_CAPTCHA_DEV') === 'true';

  if (!supabaseUrl || !serviceRoleKey) {
    return jsonResponse(500, { error: 'SERVER_NOT_CONFIGURED' });
  }

  try {
    const body = await req.json();

    // Silent honeypot rejection with identical generic response
    const honeypot = String(body?.website ?? body?.companyUrl ?? '').trim();
    if (honeypot.length > 0) {
      return jsonResponse(200, {
        ok: true,
        message: GENERIC_SUCCESS_MESSAGE,
      });
    }

    const fullName = String(body?.fullName ?? '').trim();
    const rawPhone = String(body?.phone ?? '').trim();
    const rawEmail = String(body?.email ?? '').trim().toLowerCase();
    const requestedDepartment = String(body?.requestedDepartment ?? '').trim().slice(0, 120);
    const message = String(body?.message ?? '').trim().slice(0, 500);
    const turnstileToken = String(body?.turnstileToken ?? '').trim();

    if (fullName.length < 2 || fullName.length > 120) {
      return jsonResponse(400, { error: 'INVALID_FULL_NAME' });
    }

    const normalizedPhone = rawPhone ? normalizePhone(rawPhone) : null;
    if (rawPhone && !normalizedPhone) {
      return jsonResponse(400, { error: 'INVALID_PHONE' });
    }
    if (rawEmail && !isValidEmail(rawEmail)) {
      return jsonResponse(400, { error: 'INVALID_EMAIL' });
    }
    if (!normalizedPhone && !rawEmail) {
      return jsonResponse(400, { error: 'CONTACT_REQUIRED' });
    }
    if (!requestedDepartment) {
      return jsonResponse(400, { error: 'DEPARTMENT_REQUIRED' });
    }

    const clientIp = extractClientIp(req);

    // Server-side Cloudflare Turnstile verification (secret stays strictly on server)
    if (!turnstileSecret) {
      if (!allowDevBypass) {
        return jsonResponse(503, { error: 'CAPTCHA_NOT_CONFIGURED' });
      }
    } else {
      if (!turnstileToken) {
        return jsonResponse(400, { error: 'CAPTCHA_REQUIRED' });
      }
      const form = new URLSearchParams();
      form.set('secret', turnstileSecret);
      form.set('response', turnstileToken);
      if (clientIp !== 'unknown') {
        form.set('remoteip', clientIp);
      }

      const verifyRes = await fetch('https://challenges.cloudflare.com/turnstile/v0/siteverify', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: form.toString(),
      });
      const verifyJson = (await verifyRes.json().catch(() => ({}))) as { success?: boolean };
      if (!verifyRes.ok || !verifyJson.success) {
        return jsonResponse(400, { error: 'CAPTCHA_VERIFICATION_FAILED' });
      }
    }

    const [ipHash, phoneHash, emailHash] = await Promise.all([
      sha256Hex(clientIp !== 'unknown' ? `ip:${clientIp}` : ''),
      sha256Hex(normalizedPhone ? `phone:${normalizedPhone}` : ''),
      sha256Hex(rawEmail ? `email:${rawEmail}` : ''),
    ]);

    const adminClient = createClient(supabaseUrl, serviceRoleKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });

    const { data, error } = await adminClient.rpc('submit_access_request_server', {
      p_full_name: fullName,
      p_phone: normalizedPhone ?? '',
      p_email: rawEmail,
      p_requested_department: requestedDepartment,
      p_message: message,
      p_ip_hash: ipHash,
      p_phone_hash: phoneHash,
      p_email_hash: emailHash,
    });

    if (error) {
      return jsonResponse(400, { error: 'REQUEST_SUBMISSION_FAILED' });
    }

    const result = (data ?? {}) as { ok?: boolean; rate_limited?: boolean };
    if (result.rate_limited) {
      return jsonResponse(429, { error: 'RATE_LIMIT_EXCEEDED' });
    }

    return jsonResponse(200, {
      ok: true,
      message: GENERIC_SUCCESS_MESSAGE,
    });
  } catch {
    return jsonResponse(400, { error: 'INVALID_REQUEST' });
  }
});
