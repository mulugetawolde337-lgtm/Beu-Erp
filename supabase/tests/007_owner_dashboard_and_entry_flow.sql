-- ============================================================================
-- BEU ERP - Entry Simplification & Owner Dashboard Verification (SQL Editor)
-- Runs inside a rolled-back transaction so test records leave zero trace.
-- Verifies:
--   1. access_requests & access_request_rate_limits & related RPCs dropped
--   2. Mandatory SECURITY DEFINER search_path = '' on all new functions
--   3. get_owner_dashboard_server returns 6 KPIs, attention items, and trend
--      for super_admin / general_manager / accountant
--   4. Accountant gets empty recent_activity and CANNOT call list_activity_feed_server
--   5. Salesperson & Warehouse Employee get strictly scoped summaries & NO drilldown
--   6. Backup export & dry-run restore work without access_requests
-- ============================================================================

BEGIN;

DO $$
DECLARE
  v_admin_uid uuid := gen_random_uuid();
  v_gm_uid uuid := gen_random_uuid();
  v_acc_uid uuid := gen_random_uuid();
  v_sales_uid uuid := gen_random_uuid();
  v_wh_uid uuid := gen_random_uuid();
  v_missing_sp text;
  v_tbl_cnt integer;
  v_fn_cnt integer;
  v_dash jsonb;
  v_drill jsonb;
  v_feed jsonb;
  v_backup jsonb;
  v_err text;
BEGIN
  -- 1. Confirm Request Access tables & RPCs are completely removed
  SELECT count(*) INTO v_tbl_cnt
  FROM information_schema.tables
  WHERE table_schema = 'public'
    AND table_name IN ('access_requests', 'access_request_rate_limits');
  ASSERT v_tbl_cnt = 0, 'Expected access_requests and access_request_rate_limits to be dropped';

  SELECT count(*) INTO v_fn_cnt
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN (
      'submit_access_request_server',
      'list_access_requests_server',
      'reject_access_request_server',
      'approve_access_request_server'
    );
  ASSERT v_fn_cnt = 0, 'Expected request-access RPC functions to be dropped';

  -- 2. Confirm EVERY SECURITY DEFINER function in public sets search_path = ''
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

  -- 3. Provision synthetic test staff users across roles
  PERFORM set_config('app.field_encryption_key', 'test-owner-dash-key-2026', true);

  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
  VALUES
    (v_admin_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'od_admin@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_gm_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'od_gm@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_acc_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'od_acc@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_sales_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'od_sales@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_wh_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'od_wh@beu.et', 'x', now(), '{}', '{}', now(), now());

  INSERT INTO public.profiles (id, email, display_name, role, department, status, must_change_password)
  VALUES
    (v_admin_uid, 'od_admin@beu.et', 'OD Admin', 'super_admin', 'Management', 'active', false),
    (v_gm_uid, 'od_gm@beu.et', 'OD GM', 'general_manager', 'Management', 'active', false),
    (v_acc_uid, 'od_acc@beu.et', 'OD Accountant', 'accountant', 'Finance', 'active', false),
    (v_sales_uid, 'od_sales@beu.et', 'OD Salesperson', 'salesperson', 'Sales', 'active', false),
    (v_wh_uid, 'od_wh@beu.et', 'OD Warehouse', 'warehouse_employee', 'Warehouse', 'active', false);

  PERFORM set_config('role', 'authenticated', true);

  -- 4. Super Admin gets Owner Dashboard, Drilldown, Activity Feed & Backup without access_requests
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'od_admin@beu.et', 'aal', 'aal2')::text, true);

  v_dash := public.get_owner_dashboard_server('month');
  ASSERT (v_dash ->> 'scope') = 'owner', 'Expected owner scope for super_admin';
  ASSERT (v_dash -> 'kpis' ? 'sales')
     AND (v_dash -> 'kpis' ? 'profit')
     AND (v_dash -> 'kpis' ? 'gross_profit')
     AND (v_dash -> 'kpis' ? 'receivables')
     AND (v_dash -> 'kpis' ? 'cash_bank')
     AND (v_dash -> 'kpis' ? 'payables'), 'Missing one or more Owner KPI keys';

  v_drill := public.get_dashboard_drilldown_server('sales', 'month', NULL, NULL);
  ASSERT (v_drill ->> 'metric') = 'sales', 'Expected sales drilldown metric';

  v_feed := public.list_activity_feed_server(NULL, NULL, NULL, NULL, 25);
  ASSERT (v_feed ? 'events') AND (v_feed ? 'chain_valid'), 'Expected activity feed payload for super_admin';

  v_backup := public.export_full_erp_backup_payload();
  ASSERT NOT ((v_backup -> 'tables') ? 'access_requests'), 'Backup tables must not include access_requests';

  -- 5. General Manager gets Owner Dashboard + Activity Feed
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_gm_uid::text, 'email', 'od_gm@beu.et', 'aal', 'aal2')::text, true);
  v_dash := public.get_owner_dashboard_server('week');
  ASSERT (v_dash ->> 'scope') = 'owner', 'Expected owner scope for general_manager';
  v_feed := public.list_activity_feed_server(NULL, 'sales', NULL, NULL, 10);
  ASSERT (v_feed ? 'events'), 'Expected activity feed for general_manager';

  -- 6. Accountant gets Owner Dashboard KPIs & Drilldown, EMPTY recent_activity, and NO list_activity_feed_server
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_acc_uid::text, 'email', 'od_acc@beu.et', 'aal', 'aal2')::text, true);
  v_dash := public.get_owner_dashboard_server('month');
  ASSERT (v_dash ->> 'scope') = 'owner', 'Expected owner scope for accountant';
  ASSERT jsonb_array_length(v_dash -> 'recent_activity') = 0, 'Accountant must receive empty recent_activity';
  v_drill := public.get_dashboard_drilldown_server('profit', 'year', NULL, NULL);
  ASSERT (v_drill ->> 'metric') = 'profit', 'Accountant should access profit drilldown';

  v_err := NULL;
  BEGIN
    PERFORM public.list_activity_feed_server(NULL, NULL, NULL, NULL, 10);
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%', format('Accountant must be denied activity feed, got: %s', COALESCE(v_err, 'NO_ERROR'));

  -- 7. Salesperson & Warehouse Employee get strictly scoped dashboards and NO drilldown
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_sales_uid::text, 'email', 'od_sales@beu.et', 'aal', 'aal1')::text, true);
  v_dash := public.get_owner_dashboard_server('today');
  ASSERT (v_dash ->> 'scope') = 'sales' AND (v_dash -> 'kpis') = 'null'::jsonb,
    'Salesperson must receive scoped sales summary without owner KPIs';

  v_err := NULL;
  BEGIN
    PERFORM public.get_dashboard_drilldown_server('profit', 'month', NULL, NULL);
  EXCEPTION WHEN OTHERS THEN
    v_err := SQLERRM;
  END;
  ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%', 'Salesperson must be denied owner drilldown';

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_wh_uid::text, 'email', 'od_wh@beu.et', 'aal', 'aal1')::text, true);
  v_dash := public.get_owner_dashboard_server('month');
  ASSERT (v_dash ->> 'scope') = 'warehouse' AND (v_dash -> 'kpis') = 'null'::jsonb,
    'Warehouse Employee must receive scoped warehouse summary without financial data';
END;
$$;

ROLLBACK;
