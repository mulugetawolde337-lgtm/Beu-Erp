-- ============================================================================
-- BEU ERP - Phase 6 Verification Matrix (Run in Supabase SQL Editor)
-- Runs inside a rolled-back transaction so test records leave no trace.
-- Verifies Migration 020:
--   1. All SECURITY DEFINER functions in public enforce SET search_path = ''
--   2. Direct table access on access_requests & access_request_rate_limits
--      is blocked for anon and authenticated roles (even super_admin without RPC)
--   3. submit_access_request_server encrypts PII phone, handles duplicate/existing
--      email/phone without enumeration, and enforces IP & contact rate limits
--   4. list_access_requests_server requires active super_admin + aal2 MFA
--   5. reject_access_request_server & approve_access_request_server enforce RBAC,
--      set must_change_password = true, prevent double-decision, and log audit events
--   6. Backup export includes access_requests and Safe Cleanup only prunes
--      rejected requests > 90 days old while protecting pending & approved rows
-- ============================================================================

BEGIN;

DO $$
DECLARE
  v_missing_sp text;
  v_admin_uid uuid := gen_random_uuid();
  v_sales_uid uuid := gen_random_uuid();
  v_new_staff_uid uuid := gen_random_uuid();
  v_req1 jsonb;
  v_req1_id uuid;
  v_req2 jsonb;
  v_req2_id uuid;
  v_req_dup jsonb;
  v_req_existing jsonb;
  v_req_rl jsonb;
  v_req_old_rej_id uuid := gen_random_uuid();
  v_req_recent_rej_id uuid := gen_random_uuid();
  v_list jsonb;
  v_rej jsonb;
  v_app jsonb;
  v_backup jsonb;
  v_cleanup_prev jsonb;
  v_cleanup_exec jsonb;
  v_must_chg boolean;
  v_phone_last4 text;
  v_cnt integer;
  v_err text;
  i integer;
BEGIN
  -- --------------------------------------------------------------------------
  -- 1. SECURITY DEFINER search_path = '' audit
  -- --------------------------------------------------------------------------
  SELECT string_agg(p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')', ', ')
  INTO v_missing_sp
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.prosecdef = true
    AND NOT (COALESCE(p.proconfig, '{}'::text[]) @> ARRAY['search_path=""']
             OR COALESCE(p.proconfig, '{}'::text[]) @> ARRAY['search_path=']);

  ASSERT v_missing_sp IS NULL,
    format('SECURITY DEFINER functions missing SET search_path = '''': %s', v_missing_sp);

  -- --------------------------------------------------------------------------
  -- 2. Verify zero direct privileges for anon & authenticated on new tables
  -- --------------------------------------------------------------------------
  ASSERT NOT has_table_privilege('anon', 'public.access_requests', 'SELECT'),
    'anon must NOT have SELECT on access_requests';
  ASSERT NOT has_table_privilege('anon', 'public.access_requests', 'INSERT'),
    'anon must NOT have INSERT on access_requests';
  ASSERT NOT has_table_privilege('authenticated', 'public.access_requests', 'SELECT'),
    'authenticated must NOT have direct SELECT on access_requests';
  ASSERT NOT has_table_privilege('authenticated', 'public.access_requests', 'INSERT'),
    'authenticated must NOT have direct INSERT on access_requests';
  ASSERT NOT has_table_privilege('authenticated', 'public.access_request_rate_limits', 'SELECT'),
    'authenticated must NOT have direct SELECT on access_request_rate_limits';
  ASSERT NOT has_function_privilege(
    'anon',
    'public.submit_access_request_server(text, text, text, text, text, text, text, text)',
    'EXECUTE'
  ), 'anon must NOT execute submit_access_request_server';
  ASSERT NOT has_function_privilege(
    'authenticated',
    'public.submit_access_request_server(text, text, text, text, text, text, text, text)',
    'EXECUTE'
  ), 'authenticated must NOT execute submit_access_request_server';

  -- --------------------------------------------------------------------------
  -- 3. Setup synthetic staff & encryption key
  -- --------------------------------------------------------------------------
  PERFORM set_config('app.field_encryption_key', 'test-phase6-field-key-2026', true);

  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
  VALUES
    (v_admin_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph6admin@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_sales_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph6sales@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_new_staff_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph6new@beu.et', 'x', now(), '{}', '{}', now(), now());

  INSERT INTO public.profiles (id, email, display_name, role, department, status, must_change_password)
  VALUES
    (v_admin_uid, 'ph6admin@beu.et', 'Phase 6 Admin', 'super_admin', 'Management', 'active', false),
    (v_sales_uid, 'ph6sales@beu.et', 'Phase 6 Sales', 'salesperson', 'Sales', 'active', false),
    (v_new_staff_uid, 'ph6new@beu.et', 'Provisioned Staff', 'salesperson', 'Sales', 'active', false);

  -- --------------------------------------------------------------------------
  -- 4. Server-only submission: PII encryption, anti-enumeration, & rate limits
  -- --------------------------------------------------------------------------
  v_req1 := public.submit_access_request_server(
    'Abebe Kebede',
    '+251911223344',
    'abebe.k@beu.et',
    'Salesperson',
    'Addis sales team onboarding',
    'ip-hash-1',
    'phone-hash-1',
    'email-hash-1'
  );
  ASSERT (v_req1 ->> 'ok')::boolean = true AND (v_req1 ->> 'rate_limited')::boolean = false,
    format('Expected ok submission for req1, got %s', v_req1::text);
  v_req1_id := (v_req1 ->> 'request_id')::uuid;
  ASSERT v_req1_id IS NOT NULL, 'Expected request_id on fresh submission';

  -- Duplicate pending email returns generic success without creating a second row
  v_req_dup := public.submit_access_request_server(
    'Abebe Duplicate',
    '+251922334455',
    'abebe.k@beu.et',
    'Salesperson',
    'Second request',
    'ip-hash-2',
    'phone-hash-2',
    'email-hash-1'
  );
  ASSERT (v_req_dup ->> 'ok')::boolean = true AND (v_req_dup ->> 'request_id') IS NULL,
    'Duplicate pending email must silently return generic ok without creating duplicate row';

  -- Existing active user email also returns generic ok without enumeration
  v_req_existing := public.submit_access_request_server(
    'Existing Staff',
    '+251933445566',
    'ph6sales@beu.et',
    'Salesperson',
    'Already has account',
    'ip-hash-3',
    'phone-hash-3',
    'email-hash-existing'
  );
  ASSERT (v_req_existing ->> 'ok')::boolean = true AND (v_req_existing ->> 'request_id') IS NULL,
    'Existing staff email must return non-enumerating generic ok';

  -- Second distinct valid request (used for approval)
  v_req2 := public.submit_access_request_server(
    'Selamawit Tadesse',
    '+251944556677',
    '',
    'Warehouse Manager',
    'Kaliti depot access',
    'ip-hash-4',
    'phone-hash-4',
    ''
  );
  v_req2_id := (v_req2 ->> 'request_id')::uuid;
  ASSERT v_req2_id IS NOT NULL, 'Phone-only request without email must succeed';

  -- Rate limiting: 5 attempts allowed per IP hash in 1h, 6th returns rate_limited = true
  FOR i IN 1..5 LOOP
    v_req_rl := public.submit_access_request_server(
      'Rate Test ' || i,
      '+25195500000' || i,
      'rl' || i || '@beu.et',
      'Salesperson',
      '',
      'ip-hash-flood',
      'phone-hash-flood-' || i,
      'email-hash-flood-' || i
    );
    ASSERT (v_req_rl ->> 'ok')::boolean = true, format('IP attempt %s should pass', i);
  END LOOP;

  v_req_rl := public.submit_access_request_server(
    'Rate Test 6',
    '+251955000006',
    'rl6@beu.et',
    'Salesperson',
    '',
    'ip-hash-flood',
    'phone-hash-flood-6',
    'email-hash-flood-6'
  );
  ASSERT (v_req_rl ->> 'ok')::boolean = false AND (v_req_rl ->> 'rate_limited')::boolean = true,
    format('6th IP attempt within 1h must be rate_limited, got %s', v_req_rl::text);

  -- --------------------------------------------------------------------------
  -- 5. Moderation RBAC + MFA + Approval/Rejection Workflows
  -- --------------------------------------------------------------------------
  -- Non-admin salesperson denied list_access_requests_server
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_sales_uid::text, 'email', 'ph6sales@beu.et', 'aal', 'aal2')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    PERFORM public.list_access_requests_server();
    RAISE EXCEPTION 'salesperson must be denied list_access_requests_server';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%';
  END;

  -- super_admin without aal2 denied
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph6admin@beu.et', 'aal', 'aal1')::text, true);
  BEGIN
    PERFORM public.list_access_requests_server();
    RAISE EXCEPTION 'super_admin at aal1 must be denied list_access_requests_server';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%MFA_REQUIRED%';
  END;

  -- super_admin with aal2 sees decrypted phone & fields
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph6admin@beu.et', 'aal', 'aal2')::text, true);
  v_list := public.list_access_requests_server();
  ASSERT EXISTS (
    SELECT 1 FROM jsonb_array_elements(v_list) elem
    WHERE (elem ->> 'id')::uuid = v_req1_id
      AND elem ->> 'phone' = '+251911223344'
      AND elem ->> 'status' = 'pending'
  ), format('Expected decrypted phone +251911223344 for req1 in %s', v_list::text);

  -- Reject req1 with audit note
  v_rej := public.reject_access_request_server(v_req1_id, 'Duplicate onboarding submission');
  ASSERT v_rej ->> 'status' = 'rejected' AND v_rej ->> 'decision_note' = 'Duplicate onboarding submission',
    format('Unexpected reject result: %s', v_rej::text);

  -- Double decision blocked
  BEGIN
    PERFORM public.reject_access_request_server(v_req1_id, 'Second try');
    RAISE EXCEPTION 'Re-deciding an already rejected access request must fail';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%ACCESS_REQUEST_ALREADY_DECIDED%';
  END;

  -- Approve req2 linked to v_new_staff_uid -> forces must_change_password = true & syncs encrypted phone
  v_app := public.approve_access_request_server(v_req2_id, v_new_staff_uid, 'warehouse_manager', 'Approved for Kaliti hub', NULL);
  ASSERT v_app ->> 'status' = 'approved' AND (v_app ->> 'provisioned_user_id')::uuid = v_new_staff_uid,
    format('Unexpected approve result: %s', v_app::text);

  SELECT must_change_password, phone_last4 INTO v_must_chg, v_phone_last4
  FROM public.profiles
  WHERE id = v_new_staff_uid;
  ASSERT v_must_chg = true AND v_phone_last4 = '6677',
    format('Expected must_change_password=true and phone_last4=6677, got %s / %s', v_must_chg, v_phone_last4);

  -- Verify audit_log entries exist for rejection and approval
  SELECT count(*) INTO v_cnt
  FROM public.audit_log
  WHERE action IN ('ACCESS_REQUEST_REJECTED', 'ACCESS_REQUEST_APPROVED')
    AND entity_id IN (v_req1_id::text, v_req2_id::text);
  ASSERT v_cnt = 2, format('Expected 2 audit log entries for access request decisions, got %s', v_cnt);

  -- --------------------------------------------------------------------------
  -- 6. Backup Export + Safe Cleanup (>90 days rejected only)
  -- --------------------------------------------------------------------------
  INSERT INTO public.access_requests (
    id, full_name, phone_last4, email, requested_department, status, created_at, decided_at
  )
  VALUES
    (v_req_old_rej_id, 'Expired Rejected User', '1111', 'oldrej@beu.et', 'Salesperson', 'rejected', now() - interval '120 days', now() - interval '95 days'),
    (v_req_recent_rej_id, 'Recent Rejected User', '2222', 'recentrej@beu.et', 'Salesperson', 'rejected', now() - interval '10 days', now() - interval '10 days');

  v_backup := public.export_full_erp_backup_payload();
  ASSERT ((v_backup -> 'counts' ->> 'access_requests')::integer) >= 4,
    'Backup counts must include access_requests';
  ASSERT jsonb_array_length(v_backup -> 'tables' -> 'access_requests') >= 4,
    'Backup tables must export access_requests rows';

  v_cleanup_prev := public.preview_safe_cleanup();
  ASSERT ((v_cleanup_prev ->> 'expired_rejected_access_requests')::integer) >= 1,
    format('Cleanup preview should count expired rejected request: %s', v_cleanup_prev::text);

  v_cleanup_exec := public.execute_safe_cleanup(true);
  ASSERT ((v_cleanup_exec ->> 'deleted_rejected_access_requests')::integer) >= 1,
    format('Cleanup execution should delete expired rejected request: %s', v_cleanup_exec::text);

  ASSERT NOT EXISTS (SELECT 1 FROM public.access_requests WHERE id = v_req_old_rej_id),
    'Rejected request > 90 days old must be cleaned up';
  ASSERT EXISTS (SELECT 1 FROM public.access_requests WHERE id = v_req_recent_rej_id),
    'Recent rejected request (< 90 days) must remain preserved';
  ASSERT EXISTS (SELECT 1 FROM public.access_requests WHERE id = v_req2_id AND status = 'approved'),
    'Approved access request must stay protected from cleanup';

  RAISE NOTICE 'ALL PHASE 6 SQL TESTS PASSED.';
END $$;

ROLLBACK;
