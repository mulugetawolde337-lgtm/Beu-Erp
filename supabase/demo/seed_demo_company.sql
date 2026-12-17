-- ============================================================================
-- BEU ERP - DEV/EVALUATION ONLY: Seed Realistic Demo Company (6 Months)
-- File: supabase/demo/seed_demo_company.sql
--
-- WARNING: DEV/EVALUATION ONLY. NEVER RUN ON A PRODUCTION WORKSPACE.
-- Safety:
--   1. Refuses if non-demo data exists OR if settings exists with demo_mode <> true.
--      Only sets settings.demo_mode = true automatically on a completely empty DB.
--   2. Idempotent: running twice does not duplicate data; re-runs skip seeding
--      and execute the full validation & reporting suite.
--   3. Executes ALL operational activity through real server RPCs and triggers
--      (POs, partial GRNs, FX settlements, LCs, sales drafts, discount approvals,
--      finalizations, payments, credit notes, delivery notes, warranty claims,
--      service jobs, expenses, and manual COGS/valuation adjustments).
--   4. Creates 7 demo staff accounts with runtime CSPRNG passwords printed ONCE.
-- ============================================================================

BEGIN;

-- Stated Demo FX Rates (referenced throughout seed & summary)
-- USD/ETB = 125.00 | EUR/ETB = 135.00 | CNY/ETB = 17.40 | AED/ETB = 34.05

-- ----------------------------------------------------------------------------
-- 0. Ensure settings.demo_mode column exists
-- ----------------------------------------------------------------------------
ALTER TABLE public.settings
  ADD COLUMN IF NOT EXISTS demo_mode boolean NOT NULL DEFAULT false;

-- ----------------------------------------------------------------------------
-- 1. Safety & Idempotency Guard
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_has_demo_col boolean := false;
  v_settings_cnt integer := 0;
  v_demo_mode boolean := false;
  v_company_cnt integer := 0;
  v_demo_company_cnt integer := 0;
  v_non_demo_rows bigint := 0;
  v_demo_invoices integer := 0;
  v_profiles_cnt integer := 0;
  v_demo_profiles_cnt integer := 0;
BEGIN
  PERFORM pg_catalog.set_config('app.demo_already_seeded', 'false', true);
  PERFORM pg_catalog.set_config('app.demo_business_date', '', true);

  SELECT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'settings' AND column_name = 'demo_mode'
  ) INTO v_has_demo_col;

  IF NOT v_has_demo_col THEN
    RAISE EXCEPTION 'SEED_REFUSED: settings.demo_mode column missing.';
  END IF;

  SELECT count(*)::integer, COALESCE(bool_or(demo_mode), false)
  INTO v_settings_cnt, v_demo_mode
  FROM public.settings;

  SELECT count(*)::integer,
         count(*) FILTER (WHERE company_name LIKE '%(DEMO)%')::integer
  INTO v_company_cnt, v_demo_company_cnt
  FROM public.companies;

  SELECT count(*)::integer INTO v_profiles_cnt FROM public.profiles;
  SELECT count(*)::integer INTO v_demo_profiles_cnt
  FROM auth.users WHERE COALESCE(raw_user_meta_data ->> 'is_demo_account', 'false') = 'true';

  SELECT
    (SELECT count(*) FROM public.products WHERE COALESCE(legacy_id, '') NOT LIKE 'DEMO-%')
    + (SELECT count(*) FROM public.suppliers WHERE COALESCE(legacy_id, '') NOT LIKE 'DEMO-%')
    + (SELECT count(*) FROM public.customers WHERE COALESCE(legacy_id, '') NOT LIKE 'DEMO-%')
    + (SELECT count(*) FROM public.purchase_orders WHERE COALESCE(legacy_id, '') NOT LIKE 'DEMO-%')
    + (SELECT count(*) FROM public.sales WHERE COALESCE(legacy_id, '') NOT LIKE 'DEMO-%')
    + (SELECT count(*) FROM public.expenses WHERE COALESCE(legacy_id, '') NOT LIKE 'DEMO-%')
    + (SELECT count(*) FROM public.journal_entries WHERE is_test_data = false)
  INTO v_non_demo_rows;

  IF v_non_demo_rows > 0 THEN
    RAISE EXCEPTION 'SEED_REFUSED: Found % non-demo operational rows. Run ONLY on an empty database or reset a demo database first.', v_non_demo_rows;
  END IF;

  IF v_profiles_cnt > 0 AND v_profiles_cnt <> v_demo_profiles_cnt THEN
    RAISE EXCEPTION 'SEED_REFUSED: Found non-demo staff profiles in public.profiles.';
  END IF;

  IF v_company_cnt > 0 AND v_company_cnt <> v_demo_company_cnt THEN
    RAISE EXCEPTION 'SEED_REFUSED: Existing non-demo company found (%).', v_company_cnt;
  END IF;

  IF v_settings_cnt > 0 AND NOT v_demo_mode THEN
    RAISE EXCEPTION 'SEED_REFUSED: settings.demo_mode must be true before seeding (or database must be completely empty).';
  END IF;

  SELECT count(*)::integer
  INTO v_demo_invoices
  FROM public.sales
  WHERE doc_type = 'Invoice'
    AND status IN ('finalized', 'credited')
    AND COALESCE(legacy_id, '') LIKE 'DEMO-%';

  IF v_demo_mode AND v_demo_company_cnt = 1 AND v_demo_invoices >= 70 THEN
    PERFORM pg_catalog.set_config('app.demo_already_seeded', 'true', true);
    RAISE NOTICE 'BEU ERP Demo already seeded (% demo invoices present). Skipping creation and running validation report...', v_demo_invoices;
  END IF;
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. Demo-Only Business Date Helpers & Clean-Start Reset Guard
--    Honored ONLY when public.settings.demo_mode = true AND app.demo_business_date is set.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._demo_business_date()
RETURNS date
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN COALESCE((SELECT bool_or(demo_mode) FROM public.settings), false)
     AND NULLIF(pg_catalog.btrim(pg_catalog.current_setting('app.demo_business_date', true)), '') IS NOT NULL
    THEN (pg_catalog.btrim(pg_catalog.current_setting('app.demo_business_date', true)))::date
    ELSE CURRENT_DATE
  END;
$$;

CREATE OR REPLACE FUNCTION public._demo_business_ts()
RETURNS timestamptz
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN COALESCE((SELECT bool_or(demo_mode) FROM public.settings), false)
     AND NULLIF(pg_catalog.btrim(pg_catalog.current_setting('app.demo_business_date', true)), '') IS NOT NULL
    THEN ((pg_catalog.btrim(pg_catalog.current_setting('app.demo_business_date', true)))::date::timestamp + time '11:30:00')
         AT TIME ZONE 'Africa/Addis_Ababa'
    ELSE now()
  END;
$$;

REVOKE ALL ON FUNCTION public._demo_business_date() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._demo_business_ts() FROM PUBLIC, anon, authenticated;

-- Ensure clean_start_production_workspace disables demo_mode and restores native CURRENT_DATE/now()
CREATE OR REPLACE FUNCTION public.clean_start_production_workspace(
  p_confirm_phrase text,
  p_primary_warehouse_code text DEFAULT 'MAIN',
  p_primary_warehouse_name text DEFAULT 'Main Warehouse',
  p_primary_warehouse_region text DEFAULT 'Addis Ababa'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_deleted integer := 0;
  v_new_wh_id uuid;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role <> 'super_admin' THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
  END IF;

  IF p_confirm_phrase IS DISTINCT FROM 'CLEAN-START-BEU-ERP' THEN
    RAISE EXCEPTION 'CONFIRMATION_PHRASE_REQUIRED';
  END IF;

  IF EXISTS (SELECT 1 FROM public.products)
     OR EXISTS (SELECT 1 FROM public.stock_movements)
     OR EXISTS (SELECT 1 FROM public.purchase_orders)
     OR EXISTS (SELECT 1 FROM public.sales) THEN
    RAISE EXCEPTION 'WORKSPACE_HAS_DATA: Clean-start is only permitted before operational records exist.';
  END IF;

  PERFORM pg_catalog.set_config('app.demo_business_date', '', false);
  UPDATE public.settings SET demo_mode = false, updated_at = now();

  WITH del_wh AS (
    DELETE FROM public.warehouses
    WHERE code IN ('KALITI', 'BOLE', 'ADAMA')
    RETURNING id
  )
  SELECT count(*)::integer INTO v_deleted FROM del_wh;

  INSERT INTO public.warehouses (code, name, region, is_active)
  VALUES (
    pg_catalog.upper(pg_catalog.btrim(COALESCE(NULLIF(p_primary_warehouse_code, ''), 'MAIN'))),
    pg_catalog.btrim(COALESCE(NULLIF(p_primary_warehouse_name, ''), 'Main Warehouse')),
    pg_catalog.btrim(COALESCE(NULLIF(p_primary_warehouse_region, ''), 'Addis Ababa')),
    true
  )
  ON CONFLICT (code) DO UPDATE SET is_active = true
  RETURNING id INTO v_new_wh_id;

  RETURN pg_catalog.jsonb_build_object(
    'removed_seeded_warehouses', v_deleted,
    'primary_warehouse_id', v_new_wh_id,
    'demo_mode', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.clean_start_production_workspace(text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.clean_start_production_workspace(text, text, text, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. Patch Date-Forcing Business RPCs ONLY When Not Already Seeded
--    (Every replacement keeps exact Migration 012/019 signatures & behavior,
--     substituting public._demo_business_date() / public._demo_business_ts()
--     for CURRENT_DATE / now() so production behavior is 100% unchanged when
--     settings.demo_mode = false.)
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_proc_sql text;
  v_fn text;
BEGIN
  IF pg_catalog.current_setting('app.demo_already_seeded', true) = 'true' THEN
    RETURN;
  END IF;

  FOREACH v_fn IN ARRAY ARRAY[
    'public.create_purchase_order_v2_server(uuid, text, numeric, text, text, jsonb, jsonb, text)',
    'public.receive_purchase_order_partial_server(uuid, jsonb, date, text)',
    'public.save_sale_draft(text, uuid, jsonb, boolean, numeric, uuid, text, text, boolean, uuid, text)',
    'public.finalize_invoice(uuid, numeric, text, text, text)',
    'public.issue_credit_note(uuid, text, text, boolean)',
    'public.create_delivery_note_server(uuid, jsonb, text, text, text, text, text)',
    'public.dispatch_delivery_note_server(uuid, text, text)',
    'public.confirm_delivery_note_server(uuid, text, text, text)',
    'public.create_warranty_claim_server(uuid, text, numeric, text)',
    'public.decide_warranty_claim_server(uuid, text, text, numeric)',
    'public.resolve_warranty_claim_server(uuid, text, text, uuid, numeric)',
    'public.record_service_server(uuid, text, date, integer, uuid, text, text, jsonb, numeric, boolean, uuid, numeric, boolean, text)',
    'public.reserve_serial(uuid, uuid, integer)',
    'public.expire_stale_reservations()'
  ]
  LOOP
    SELECT pg_catalog.pg_get_functiondef(v_fn::regprocedure) INTO v_proc_sql;
    IF v_proc_sql IS NULL THEN
      RAISE EXCEPTION 'MISSING_FUNCTION_FOR_DEMO_PATCH: %', v_fn;
    END IF;

    -- Replace default CURRENT_DATE and internal CURRENT_DATE / now() calls carefully using PostgreSQL word boundaries
    v_proc_sql := pg_catalog.regexp_replace(v_proc_sql, '\mCURRENT_DATE\M', 'public._demo_business_date()', 'g');
    v_proc_sql := pg_catalog.regexp_replace(v_proc_sql, '\mnow\(\)', 'public._demo_business_ts()', 'g');
    EXECUTE v_proc_sql;
  END LOOP;
END;
$$;

-- Temporarily use _demo_business_ts() as created_at default for append-only/timestamped ledgers during replay
DO $$
BEGIN
  IF pg_catalog.current_setting('app.demo_already_seeded', true) = 'true' THEN
    RETURN;
  END IF;

  ALTER TABLE public.purchase_orders ALTER COLUMN created_at SET DEFAULT public._demo_business_ts();
  ALTER TABLE public.sales ALTER COLUMN created_at SET DEFAULT public._demo_business_ts();
  ALTER TABLE public.payments ALTER COLUMN created_at SET DEFAULT public._demo_business_ts();
  ALTER TABLE public.cash_bank_ledger ALTER COLUMN created_at SET DEFAULT public._demo_business_ts();
  ALTER TABLE public.stock_movements ALTER COLUMN created_at SET DEFAULT public._demo_business_ts();
  ALTER TABLE public.serial_numbers ALTER COLUMN created_at SET DEFAULT public._demo_business_ts();
  ALTER TABLE public.delivery_notes ALTER COLUMN created_at SET DEFAULT public._demo_business_ts();
  ALTER TABLE public.warranties ALTER COLUMN created_at SET DEFAULT public._demo_business_ts();
  ALTER TABLE public.warranty_claims ALTER COLUMN created_at SET DEFAULT public._demo_business_ts();
  ALTER TABLE public.audit_log ALTER COLUMN created_at SET DEFAULT public._demo_business_ts();
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. Seed Demo Company, Settings, 3 Warehouses, 7 Staff Users & 6 Months of Ops
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_already_seeded boolean := (pg_catalog.current_setting('app.demo_already_seeded', true) = 'true');

  -- Stated FX rates (header constants)
  c_fx_usd CONSTANT numeric(14,6) := 125.00;
  c_fx_eur CONSTANT numeric(14,6) := 135.00;
  c_fx_cny CONSTANT numeric(14,6) := 17.40;
  c_fx_aed CONSTANT numeric(14,6) := 34.05;

  -- Key dates across 6 calendar months (-5 .. 0)
  v_today date := CURRENT_DATE;
  v_m5_start date := (pg_catalog.date_trunc('month', CURRENT_DATE) - interval '5 months')::date;
  v_m4_start date := (pg_catalog.date_trunc('month', CURRENT_DATE) - interval '4 months')::date;
  v_m3_start date := (pg_catalog.date_trunc('month', CURRENT_DATE) - interval '3 months')::date;
  v_m2_start date := (pg_catalog.date_trunc('month', CURRENT_DATE) - interval '2 months')::date;
  v_m1_start date := (pg_catalog.date_trunc('month', CURRENT_DATE) - interval '1 month')::date;
  v_m0_start date := pg_catalog.date_trunc('month', CURRENT_DATE)::date;
  v_d date;

  -- Company & Warehouses
  v_company_id uuid;
  v_wh_kaliti uuid;
  v_wh_bole uuid;
  v_wh_adama uuid;

  -- Staff UIDs & credentials (7 roles)
  v_uid_super uuid := pg_catalog.gen_random_uuid();
  v_uid_gm uuid := pg_catalog.gen_random_uuid();
  v_uid_smgr uuid := pg_catalog.gen_random_uuid();
  v_uid_sales uuid := pg_catalog.gen_random_uuid();
  v_uid_whmgr uuid := pg_catalog.gen_random_uuid();
  v_uid_whemp uuid := pg_catalog.gen_random_uuid();
  v_uid_acct uuid := pg_catalog.gen_random_uuid();

  v_staff_specs jsonb;
  v_s jsonb;
  v_suid uuid;
  v_semail text;
  v_srole text;
  v_sname text;
  v_sdept text;
  v_spwd text;
  v_spwd_hash text;
  v_cred_report text := '';

  -- Entity maps (code/key -> uuid)
  v_prods jsonb := '{}'::jsonb;
  v_sups jsonb := '{}'::jsonb;
  v_custs jsonb := '{}'::jsonb;
  v_pos jsonb := '{}'::jsonb;

  -- Scratch & transactional state
  v_pid uuid;
  v_sup_id uuid;
  v_cust_id uuid;
  v_po_res jsonb;
  v_po_id uuid;
  v_rem integer;
  v_qty integer;
  v_take integer;
  v_line record;
  v_serials text[];
  v_rcpt_items jsonb;
  v_sale_res jsonb;
  v_sale_id uuid;
  v_fin_res jsonb;
  v_dn_res jsonb;
  v_claim1_id uuid;
  v_claim2_id uuid;
  v_claim1_sn_id uuid;
  v_claim2_sn_id uuid;
  v_rep_sn_id uuid;
  v_sn_id uuid;
  v_sn_text text;
  v_inv_before numeric(14,2);
  v_inv_after numeric(14,2);
  v_inv_delta numeric(14,2);
  v_je_res jsonb;
  v_cl_row record;
  v_lc1_id uuid;
  v_lc2_id uuid;
  v_field_key text := 'demo-eval-field-key-' || pg_catalog.encode(extensions.gen_random_bytes(8), 'hex');

  -- Loop & invoice tracking
  v_m integer;
  v_i integer;
  v_m_start date;
  v_m_end date;
  v_span_days integer;
  v_inv_date date;
  v_seller_uid uuid;
  v_seller_email text;
  v_pay_pct numeric;
  v_pay_amt numeric(14,2);
  v_acct text;
  v_meth text;
  v_wh_code text;
  v_items_json jsonb;
  v_prod_rec record;
  v_sale_line record;
  v_dn_items jsonb;
  v_dn_counter integer := 0;
  v_inv_counter integer := 0;
  v_cn1_sale_id uuid;
  v_cn2_sale_id uuid;
  v_svc1_sn_id uuid;
  v_svc2_sn_id uuid;
  v_svc3_sn_id uuid;
  v_w30_sn_id uuid;
  v_w60_sn_id uuid;
  v_dmg_sn text;
  v_dmg_prod_id uuid;
  v_warranty_exp30_date date := GREATEST((pg_catalog.date_trunc('month', CURRENT_DATE) - interval '4 months')::date + 5, (CURRENT_DATE - interval '4 months' - interval '3 days')::date);
  v_warranty_exp60_date date := GREATEST((pg_catalog.date_trunc('month', CURRENT_DATE) - interval '4 months')::date + 7, (CURRENT_DATE - interval '3 months' - interval '15 days')::date);
  v_cat text;
  v_exp_amt numeric(14,2);
  v_exp_vat numeric(14,2);
  v_exp_coa text;
  v_prod_defs jsonb;
  v_pd jsonb;
  v_cust_defs jsonb;
  v_cd jsonb;
  v_po1_items jsonb;
  v_po2_items jsonb;
  v_po3_items jsonb;
  v_po4_items jsonb;
  v_po5_items jsonb;
  v_po6_items jsonb;
  v_po7_items jsonb;
  v_po8_items jsonb;
  v_sn_seq integer := 1000;
  v_sale_plan jsonb;
  v_sp jsonb;
  v_q_idx integer;
  v_q_serials text[];
  v_exp_rows jsonb;
  v_er jsonb;
BEGIN
  IF v_already_seeded THEN
    RETURN;
  END IF;

  -- Configure session field encryption key if Vault does not provide one
  PERFORM pg_catalog.set_config('app.field_encryption_key', v_field_key, true);

  -- 4A. Company & Settings (demo_mode = true, vat_input_enabled = true)
  SELECT id INTO v_company_id FROM public.companies ORDER BY created_at ASC LIMIT 1;
  IF v_company_id IS NULL THEN
    INSERT INTO public.companies (
      company_name, business_subtitle, company_email, registration_number,
      phone_last4, address, is_configured
    )
    VALUES (
      'SunVolt Power & Hydraulics PLC (DEMO)',
      'Power Generation, Water Pumping & Industrial Parts (Evaluation Demo)',
      'info@sunvolt-demo.invalid',
      'DEMO-REG-00000',
      '9900',
      'Bole Sub-City, Woreda 03, Addis Ababa, Ethiopia (DEMO)',
      true
    )
    RETURNING id INTO v_company_id;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.settings) THEN
    INSERT INTO public.settings (
      company_id, vat_rate_percent, default_currency, quote_expiry_hours,
      max_unapproved_discount_percent, warranty_start_mode, warranty_replacement_mode,
      landed_cost_allocation_method, vat_input_enabled, demo_mode
    )
    VALUES (
      v_company_id, 15.00, 'ETB', 48, 5.00, 'sale', 'carry_over', 'value', true, true
    );
  ELSE
    UPDATE public.settings
    SET vat_rate_percent = 15.00,
        vat_input_enabled = true,
        warranty_start_mode = 'sale',
        warranty_replacement_mode = 'carry_over',
        demo_mode = true,
        updated_at = now();
  END IF;

  -- Ensure 3 Demo Warehouses (Kaliti, Bole, Adama)
  INSERT INTO public.warehouses (code, name, region, is_active, legacy_id)
  VALUES
    ('KALITI', 'Kaliti Main Hub', 'Addis Ababa', true, 'DEMO-WH-KALITI'),
    ('BOLE', 'Bole Showroom', 'Addis Ababa', true, 'DEMO-WH-BOLE'),
    ('ADAMA', 'Adama Depot', 'Oromia', true, 'DEMO-WH-ADAMA')
  ON CONFLICT (code) DO UPDATE
    SET name = EXCLUDED.name,
        region = EXCLUDED.region,
        is_active = true,
        legacy_id = COALESCE(public.warehouses.legacy_id, EXCLUDED.legacy_id);

  SELECT id INTO v_wh_kaliti FROM public.warehouses WHERE code = 'KALITI';
  SELECT id INTO v_wh_bole FROM public.warehouses WHERE code = 'BOLE';
  SELECT id INTO v_wh_adama FROM public.warehouses WHERE code = 'ADAMA';

  -- 4B. Create 7 Demo Staff Accounts (1 per role) with runtime CSPRNG passwords
  v_staff_specs := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object('uid', v_uid_super, 'role', 'super_admin',        'email', 'owner.demo@sunvolt-demo.invalid',    'name', 'Dawit Mekonnen (Demo Owner)',      'dept', 'Executive Management'),
    pg_catalog.jsonb_build_object('uid', v_uid_gm,    'role', 'general_manager',    'email', 'gm.demo@sunvolt-demo.invalid',       'name', 'Selamawit Tadesse (Demo GM)',      'dept', 'General Management'),
    pg_catalog.jsonb_build_object('uid', v_uid_smgr,  'role', 'sales_manager',      'email', 'salesmgr.demo@sunvolt-demo.invalid', 'name', 'Berekhet Alemu (Demo Sales Mgr)',  'dept', 'Commercial Sales'),
    pg_catalog.jsonb_build_object('uid', v_uid_sales, 'role', 'salesperson',        'email', 'sales.demo@sunvolt-demo.invalid',    'name', 'Hanna Girma (Demo Sales)',         'dept', 'Commercial Sales'),
    pg_catalog.jsonb_build_object('uid', v_uid_whmgr, 'role', 'warehouse_manager',  'email', 'whmgr.demo@sunvolt-demo.invalid',    'name', 'Yonas Bekele (Demo WH Mgr)',       'dept', 'Warehouse & Logistics'),
    pg_catalog.jsonb_build_object('uid', v_uid_whemp, 'role', 'warehouse_employee', 'email', 'whstaff.demo@sunvolt-demo.invalid',  'name', 'Tigist Haile (Demo WH Staff)',     'dept', 'Warehouse & Logistics'),
    pg_catalog.jsonb_build_object('uid', v_uid_acct,  'role', 'accountant',         'email', 'finance.demo@sunvolt-demo.invalid',  'name', 'Abebe Kebede (Demo Accountant)',   'dept', 'Finance & Accounting')
  );

  FOR v_s IN SELECT * FROM pg_catalog.jsonb_array_elements(v_staff_specs)
  LOOP
    v_suid := (v_s ->> 'uid')::uuid;
    v_semail := v_s ->> 'email';
    v_srole := v_s ->> 'role';
    v_sname := v_s ->> 'name';
    v_sdept := v_s ->> 'dept';

    -- Generate CSPRNG strong password (>= 16 chars with upper, lower, digit, symbol)
    v_spwd := 'Dm!' || pg_catalog.replace(pg_catalog.replace(pg_catalog.encode(extensions.gen_random_bytes(10), 'base64'), '/', 'X'), '+', '9') || '7a';
    v_spwd_hash := extensions.crypt(v_spwd, extensions.gen_salt('bf', 10));

    INSERT INTO auth.users (
      instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
      raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
      confirmation_token, recovery_token, email_change_token_new, email_change
    )
    VALUES (
      '00000000-0000-0000-0000-000000000000'::uuid,
      v_suid,
      'authenticated',
      'authenticated',
      v_semail,
      v_spwd_hash,
      now(),
      '{"provider":"email","providers":["email"]}'::jsonb,
      pg_catalog.jsonb_build_object(
        'display_name', v_sname,
        'role', v_srole,
        'department', v_sdept,
        'is_demo_account', true
      ),
      now(),
      now(),
      '', '', '', ''
    );

    INSERT INTO auth.identities (
      id, user_id, identity_data, provider, provider_id, last_sign_in_at, created_at, updated_at
    )
    VALUES (
      pg_catalog.gen_random_uuid(),
      v_suid,
      pg_catalog.jsonb_build_object('sub', v_suid::text, 'email', v_semail, 'email_verified', true),
      'email',
      v_suid::text,
      now(),
      now(),
      now()
    );

    INSERT INTO public.profiles (
      id, email, phone_last4, display_name, role, department,
      status, must_change_password, preferred_language
    )
    VALUES (
      v_suid, v_semail, '0000', v_sname, v_srole, v_sdept,
      'active', true, 'en'
    );

    v_cred_report := v_cred_report || pg_catalog.format(
      E'  %-20s | %-36s | %s\n', v_srole, v_semail, v_spwd
    );
  END LOOP;

  -- Impersonate super_admin for initial company & catalog setup
  PERFORM pg_catalog.set_config('app.demo_business_date', v_m5_start::text, true);
  PERFORM pg_catalog.set_config(
    'request.jwt.claims',
    pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text,
    true
  );
  SET LOCAL ROLE authenticated;

  -- Opening Capital Journal + Matching Cash/Bank Ledger Inflows
  PERFORM public.post_manual_journal_entry_server(
    v_m5_start,
    'Opening Paid-In Capital & Working Cash Funding (Demo Evaluation)',
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('accountCode', '1020', 'debitEtb', 42000000.00, 'creditEtb', 0),
      pg_catalog.jsonb_build_object('accountCode', '1010', 'debitEtb', 3000000.00,  'creditEtb', 0),
      pg_catalog.jsonb_build_object('accountCode', '3000', 'debitEtb', 0,           'creditEtb', 45000000.00)
    ),
    'opening_balance',
    true
  );

  RESET ROLE;
  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, reference, description, amount_etb, recorded_by_uid, legacy_id
  )
  VALUES
    ('Bank', 'Inflow', 'Manual', 'OPEN-CAP-BANK', 'Opening Paid-In Capital Bank Funding (Demo)', 42000000.00, v_uid_super, 'DEMO-CB-OPEN-BANK'),
    ('Cash', 'Inflow', 'Manual', 'OPEN-CAP-CASH', 'Opening Paid-In Capital Petty/Safe Cash (Demo)', 3000000.00, v_uid_super, 'DEMO-CB-OPEN-CASH');

  PERFORM pg_catalog.set_config(
    'request.jwt.claims',
    pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text,
    true
  );
  SET LOCAL ROLE authenticated;

  -- 4C. Register 30 Fictional Products (0 opening stock; all stock received via PO GRNs)
  -- Fields: [code, type, name, brand, cat, specs, kva, fuel, mfr, cost_etb, sell_etb, min_stock, ser, wh, warranty_m, svc_m, svc_h, weight_kg]
  v_prod_defs := $JSON$[
    {"c":"VMX-DG20S",  "t":"Generator",  "n":"VoltaMax 20 kVA Silent Diesel Genset",       "b":"VoltaMax",       "cat":"Diesel Generators",      "sp":"20 kVA / 16 kW, 400V/230V, 50Hz, Canopy",     "k":20,  "f":"Diesel",    "m":"VoltaMax Industrial",    "cost":690000,   "sell":865000,   "min":2, "ser":true,  "wh":"KALITI", "wm":12, "sm":6, "sh":250, "w":680},
    {"c":"KLT-DG30S",  "t":"Generator",  "n":"KiloTech 30 kVA Commercial Diesel Genset",   "b":"KiloTech",       "cat":"Diesel Generators",      "sp":"30 kVA / 24 kW, 4-Cyl Water-Cooled",          "k":30,  "f":"Diesel",    "m":"KiloTech Power Systems", "cost":895000,   "sell":1120000,  "min":2, "ser":true,  "wh":"KALITI", "wm":12, "sm":6, "sh":250, "w":840},
    {"c":"VMX-DG40S",  "t":"Generator",  "n":"VoltaMax 40 kVA Industrial Diesel Genset",   "b":"VoltaMax",       "cat":"Diesel Generators",      "sp":"40 kVA / 32 kW, Digital AMF Controller",      "k":40,  "f":"Diesel",    "m":"VoltaMax Industrial",    "cost":1140000,  "sell":1420000,  "min":2, "ser":true,  "wh":"KALITI", "wm":12, "sm":6, "sh":250, "w":980},
    {"c":"VMX-DG60S",  "t":"Generator",  "n":"VoltaMax 60 kVA Prime Diesel Genset",        "b":"VoltaMax",       "cat":"Diesel Generators",      "sp":"60 kVA / 48 kW, Turbocharged, 1500 RPM",      "k":60,  "f":"Diesel",    "m":"VoltaMax Industrial",    "cost":1540000,  "sell":1925000,  "min":2, "ser":true,  "wh":"KALITI", "wm":18, "sm":6, "sh":300, "w":1290},
    {"c":"VMX-DG100S", "t":"Generator",  "n":"VoltaMax 100 kVA Heavy Standby Genset",      "b":"VoltaMax",       "cat":"Diesel Generators",      "sp":"100 kVA / 80 kW, Brushless Alternator",       "k":100, "f":"Diesel",    "m":"VoltaMax Industrial",    "cost":2250000,  "sell":2790000,  "min":2, "ser":true,  "wh":"KALITI", "wm":18, "sm":6, "sh":300, "w":1750},
    {"c":"KLT-DG150S", "t":"Generator",  "n":"KiloTech 150 kVA Synchronized Genset",       "b":"KiloTech",       "cat":"Diesel Generators",      "sp":"150 kVA / 120 kW, Auto-Sync Ready",           "k":150, "f":"Diesel",    "m":"KiloTech Power Systems", "cost":3280000,  "sell":4050000,  "min":1, "ser":true,  "wh":"KALITI", "wm":24, "sm":6, "sh":300, "w":2350},
    {"c":"KLT-DG200C", "t":"Generator",  "n":"KiloTech 200 kVA Acoustic Container",        "b":"KiloTech",       "cat":"Heavy Containers",       "sp":"200 kVA / 160 kW, Soundproof Heavy Frame",    "k":200, "f":"Diesel",    "m":"KiloTech Power Systems", "cost":4180000,  "sell":5150000,  "min":1, "ser":true,  "wh":"KALITI", "wm":24, "sm":6, "sh":400, "w":2950},
    {"c":"KLT-DG500C", "t":"Generator",  "n":"KiloTech 500 kVA Prime Power Plant",         "b":"KiloTech",       "cat":"Heavy Containers",       "sp":"500 kVA / 400 kW, Twin-Turbo 20ft Container", "k":500, "f":"Diesel",    "m":"KiloTech Power Systems", "cost":9600000,  "sell":11850000, "min":2, "ser":true,  "wh":"KALITI", "wm":24, "sm":6, "sh":500, "w":5400},
    {"c":"VMX-PG25",   "t":"Generator",  "n":"VoltaMax 2.5 kVA Portable Petrol",           "b":"VoltaMax",       "cat":"Portable Petrol",        "sp":"2.5 kVA / 2.0 kW, Copper Winding, 15L Tank",  "k":2.5, "f":"Petrol",    "m":"VoltaMax Light Power",   "cost":48000,    "sell":62000,    "min":4, "ser":true,  "wh":"BOLE",   "wm":6,  "sm":3, "sh":100, "w":42},
    {"c":"VMX-PG35",   "t":"Generator",  "n":"VoltaMax 3.5 kVA Compact Inverter",          "b":"VoltaMax",       "cat":"Portable Petrol",        "sp":"3.5 kVA / 2.8 kW, Pure Sine Wave Inverter",   "k":3.5, "f":"Petrol",    "m":"VoltaMax Light Power",   "cost":78000,    "sell":99500,    "min":3, "ser":true,  "wh":"BOLE",   "wm":6,  "sm":3, "sh":100, "w":38},
    {"c":"VMX-PG55",   "t":"Generator",  "n":"VoltaMax 5.5 kVA Commercial Petrol",         "b":"VoltaMax",       "cat":"Portable Petrol",        "sp":"5.5 kVA / 4.4 kW, Wheel Kit + AVR",           "k":5.5, "f":"Petrol",    "m":"VoltaMax Light Power",   "cost":102000,   "sell":131000,   "min":3, "ser":true,  "wh":"BOLE",   "wm":6,  "sm":3, "sh":150, "w":78},
    {"c":"VMX-PG70E",  "t":"Generator",  "n":"VoltaMax 7.0 kVA Electric Start Petrol",     "b":"VoltaMax",       "cat":"Portable Petrol",        "sp":"7.0 kVA / 5.6 kW, Electric Key Start + Bat",  "k":7.0, "f":"Petrol",    "m":"VoltaMax Light Power",   "cost":136000,   "sell":174000,   "min":3, "ser":true,  "wh":"BOLE",   "wm":6,  "sm":3, "sh":150, "w":89},
    {"c":"SNV-DF60",   "t":"Generator",  "n":"SunVolt 6.0 kVA Dual-Fuel LPG/Petrol",       "b":"SunVolt",        "cat":"Dual-Fuel Systems",      "sp":"6.0 kVA / 4.8 kW, Auto LPG/Petrol Valve",     "k":6.0, "f":"Dual Fuel", "m":"SunVolt Energy Tech",    "cost":152000,   "sell":195000,   "min":2, "ser":true,  "wh":"BOLE",   "wm":12, "sm":4, "sh":150, "w":86},
    {"c":"SNV-SH15",   "t":"Generator",  "n":"SunVolt 15 kVA Solar-Hybrid Genset",         "b":"SunVolt",        "cat":"Solar-Hybrid Systems",   "sp":"15 kVA / 12 kW, LiFePO4 + Solar MPPT + Dsl",  "k":15,  "f":"Hybrid",    "m":"SunVolt Energy Tech",    "cost":960000,   "sell":1220000,  "min":2, "ser":true,  "wh":"BOLE",   "wm":18, "sm":6, "sh":300, "w":620},
    {"c":"SNV-SH30",   "t":"Generator",  "n":"SunVolt 30 kVA Solar-Hybrid Microgrid",      "b":"SunVolt",        "cat":"Solar-Hybrid Systems",   "sp":"30 kVA / 24 kW, Hybrid Inverter + Standby",   "k":30,  "f":"Hybrid",    "m":"SunVolt Energy Tech",    "cost":1760000,  "sell":2210000,  "min":1, "ser":true,  "wh":"BOLE",   "wm":18, "sm":6, "sh":300, "w":1050},

    {"c":"HYD-CP20",   "t":"Water Pump", "n":"HydroPulse 2-Inch Centrifugal Diesel Pump",  "b":"HydroPulse",     "cat":"Centrifugal Pumps",      "sp":"2-inch, 30 m3/h, 28m Head, Heavy Cast Iron",  "k":4,   "f":"Diesel",    "m":"HydroPulse Flow Systems","cost":68000,    "sell":88000,    "min":3, "ser":true,  "wh":"ADAMA",  "wm":6,  "sm":4, "sh":200, "w":46},
    {"c":"HYD-CP30",   "t":"Water Pump", "n":"HydroPulse 3-Inch High-Head Diesel Pump",    "b":"HydroPulse",     "cat":"Centrifugal Pumps",      "sp":"3-inch, 60 m3/h, 32m Head, Frame Mounted",    "k":6.5, "f":"Diesel",    "m":"HydroPulse Flow Systems","cost":94000,    "sell":121000,   "min":3, "ser":true,  "wh":"ADAMA",  "wm":12, "sm":4, "sh":200, "w":62},
    {"c":"HYD-CP40",   "t":"Water Pump", "n":"HydroPulse 4-Inch Irrigation Diesel Pump",   "b":"HydroPulse",     "cat":"Centrifugal Pumps",      "sp":"4-inch, 110 m3/h, Heavy Duty Irrigation",     "k":10,  "f":"Diesel",    "m":"HydroPulse Flow Systems","cost":138000,   "sell":176000,   "min":3, "ser":true,  "wh":"ADAMA",  "wm":12, "sm":4, "sh":200, "w":88},
    {"c":"HYD-SP40",   "t":"Water Pump", "n":"HydroPulse 4-Inch Submersible Borehole",     "b":"HydroPulse",     "cat":"Submersible Pumps",      "sp":"4-inch SS304, 3 HP, 120m Head, Control Box",  "k":3,   "f":"Electric",  "m":"HydroPulse Flow Systems","cost":82000,    "sell":106000,   "min":3, "ser":true,  "wh":"ADAMA",  "wm":12, "sm":6, "sh":null,"w":29},
    {"c":"HYD-SP60",   "t":"Water Pump", "n":"HydroPulse 6-Inch Deep-Well Submersible",    "b":"HydroPulse",     "cat":"Submersible Pumps",      "sp":"6-inch SS316, 15 HP, 180m Deep Borehole",     "k":15,  "f":"Electric",  "m":"HydroPulse Flow Systems","cost":245000,   "sell":312000,   "min":2, "ser":true,  "wh":"ADAMA",  "wm":18, "sm":12,"sh":null,"w":68},
    {"c":"SNV-SP4S",   "t":"Water Pump", "n":"SunVolt 4-Inch Solar Submersible Pump",      "b":"SunVolt",        "cat":"Solar Water Pumps",      "sp":"4-inch Brushless DC, MPPT 2.2 kW + Sensors",  "k":2.2, "f":"Solar",     "m":"SunVolt Energy Tech",    "cost":118000,   "sell":151000,   "min":2, "ser":true,  "wh":"ADAMA",  "wm":24, "sm":12,"sh":null,"w":34},
    {"c":"HYD-BP25",   "t":"Water Pump", "n":"HydroPulse Multi-Stage Pressure Booster",    "b":"HydroPulse",     "cat":"Booster Pumps",          "sp":"2.5 HP Vertical SS Multi-Stage, Pressure Sw", "k":2.5, "f":"Electric",  "m":"HydroPulse Flow Systems","cost":54000,    "sell":70500,    "min":3, "ser":true,  "wh":"BOLE",   "wm":12, "sm":6, "sh":null,"w":27},
    {"c":"HYD-CP3P",   "t":"Water Pump", "n":"HydroPulse 3-Inch Petrol Trash Pump",        "b":"HydroPulse",     "cat":"Centrifugal Pumps",      "sp":"3-inch Semi-Trash, Solids 20mm, Petrol",      "k":5.5, "f":"Petrol",    "m":"HydroPulse Flow Systems","cost":64000,    "sell":83500,    "min":3, "ser":true,  "wh":"ADAMA",  "wm":6,  "sm":4, "sh":150, "w":44},

    {"c":"ABP-ATS63",  "t":"Accessory",  "n":"AbyssiniaParts 63A Auto Transfer Switch",    "b":"AbyssiniaParts", "cat":"ATS & Switchgear",       "sp":"4-Pole Motorized 63A ATS + Digital Relay",    "k":0,   "f":"Electric",  "m":"AbyssiniaParts Co.",     "cost":36000,    "sell":46500,    "min":4, "ser":false, "wh":"KALITI", "wm":12, "sm":null,"sh":null,"w":14},
    {"c":"ABP-ATS160", "t":"Accessory",  "n":"AbyssiniaParts 160A Auto Transfer Switch",   "b":"AbyssiniaParts", "cat":"ATS & Switchgear",       "sp":"4-Pole 160A Industrial ATS Enclosure",        "k":0,   "f":"Electric",  "m":"AbyssiniaParts Co.",     "cost":68000,    "sell":87500,    "min":3, "ser":false, "wh":"KALITI", "wm":12, "sm":null,"sh":null,"w":26},
    {"c":"ABP-ATS400", "t":"Accessory",  "n":"AbyssiniaParts 400A Heavy ATS Panel",        "b":"AbyssiniaParts", "cat":"ATS & Switchgear",       "sp":"400A Breaker ATS Steel Cabinet IP54",         "k":0,   "f":"Electric",  "m":"AbyssiniaParts Co.",     "cost":142000,   "sell":182000,   "min":3, "ser":false, "wh":"KALITI", "wm":12, "sm":null,"sh":null,"w":48},
    {"c":"ABP-FLTK",   "t":"Accessory",  "n":"AbyssiniaParts Diesel Filter Service Kit",   "b":"AbyssiniaParts", "cat":"Filters & Consumables",  "sp":"Fuel + Oil + Air Filter Bundle (20-100 kVA)", "k":0,   "f":"Diesel",    "m":"AbyssiniaParts Co.",     "cost":6500,     "sell":8500,     "min":10,"ser":false, "wh":"KALITI", "wm":0,  "sm":null,"sh":null,"w":3.5},
    {"c":"ABP-OIL20",  "t":"Accessory",  "n":"AbyssiniaParts 15W-40 Diesel Oil (20L)",     "b":"AbyssiniaParts", "cat":"Filters & Consumables",  "sp":"API CI-4 Heavy Diesel Lubricant 20L Drum",    "k":0,   "f":"Diesel",    "m":"AbyssiniaParts Co.",     "cost":9200,     "sell":12000,    "min":10,"ser":false, "wh":"KALITI", "wm":0,  "sm":null,"sh":null,"w":19},
    {"c":"ABP-CBL50",  "t":"Accessory",  "n":"AbyssiniaParts 4x25mm Armored Cable (50m)",   "b":"AbyssiniaParts", "cat":"Cables & Accessories",   "sp":"Copper XLPE 4x25mm2 Underground Power Roll",  "k":0,   "f":"Electric",  "m":"AbyssiniaParts Co.",     "cost":84000,    "sell":108000,   "min":4, "ser":false, "wh":"BOLE",   "wm":12, "sm":null,"sh":null,"w":64},
    {"c":"ABP-AVR10",  "t":"Accessory",  "n":"AbyssiniaParts Digital Brushless AVR",       "b":"AbyssiniaParts", "cat":"Spare Parts",            "sp":"Universal 20-500 kVA Digital AVR Module",     "k":0,   "f":"Electric",  "m":"AbyssiniaParts Co.",     "cost":18500,    "sell":24500,    "min":4, "ser":false, "wh":"KALITI", "wm":6,  "sm":null,"sh":null,"w":1.8}
  ]$JSON$::jsonb;

  FOR v_pd IN SELECT * FROM pg_catalog.jsonb_array_elements(v_prod_defs)
  LOOP
    v_pid := public.register_product_and_opening_stock(
      v_pd ->> 't',
      v_pd ->> 'n',
      v_pd ->> 'b',
      v_pd ->> 'c',
      v_pd ->> 'cat',
      v_pd ->> 'sp',
      (v_pd ->> 'k')::numeric,
      v_pd ->> 'f',
      v_pd ->> 'm',
      (v_pd ->> 'cost')::numeric,
      (v_pd ->> 'sell')::numeric,
      (v_pd ->> 'min')::integer,
      (v_pd ->> 'ser')::boolean,
      v_pd ->> 'wh',
      '',
      0,
      '{}'::text[],
      (v_pd ->> 'wm')::integer,
      NULLIF(v_pd ->> 'sm', '')::integer,
      NULLIF(v_pd ->> 'sh', '')::integer
    );
    PERFORM public.update_product_weight_server(v_pid, (v_pd ->> 'w')::numeric);

    RESET ROLE;
    UPDATE public.products
    SET legacy_id = 'DEMO-PROD-' || (v_pd ->> 'c')
    WHERE id = v_pid;
    PERFORM pg_catalog.set_config(
      'request.jwt.claims',
      pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text,
      true
    );
    SET LOCAL ROLE authenticated;

    v_prods := v_prods || pg_catalog.jsonb_build_object(v_pd ->> 'c', v_pid::text);
  END LOOP;

  -- 4D. Register 5 Suppliers (China USD, China CNY, UAE AED, Europe EUR, Local ETB)
  v_sup_id := public.create_supplier_secure('Shenzhen Voltaic Exports Ltd (Demo)', 'China', 'Wei Zhang', '+86 755 0000 0101', 'wei.zhang@demo-supplier.invalid', 'USD', '30% TT Deposit, 70% Against BL');
  RESET ROLE; UPDATE public.suppliers SET legacy_id = 'DEMO-SUP-CN-USD' WHERE id = v_sup_id;
  v_sups := v_sups || pg_catalog.jsonb_build_object('CN_USD', v_sup_id::text);

  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;
  v_sup_id := public.create_supplier_secure('Ningbo Prime Machinery Co. (Demo)', 'China', 'Li Mei', '+86 574 0000 0202', 'li.mei@demo-supplier.invalid', 'CNY', 'LC at Sight / Telegraphic');
  RESET ROLE; UPDATE public.suppliers SET legacy_id = 'DEMO-SUP-CN-CNY' WHERE id = v_sup_id;
  v_sups := v_sups || pg_catalog.jsonb_build_object('CN_CNY', v_sup_id::text);

  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;
  v_sup_id := public.create_supplier_secure('Jebel Ali Power & Fluid FZE (Demo)', 'United Arab Emirates', 'Tariq Al-Mansoor', '+971 4 000 0303', 'tariq@demo-supplier.invalid', 'AED', 'Net 45 Days CAD');
  RESET ROLE; UPDATE public.suppliers SET legacy_id = 'DEMO-SUP-UAE-AED' WHERE id = v_sup_id;
  v_sups := v_sups || pg_catalog.jsonb_build_object('UAE_AED', v_sup_id::text);

  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;
  v_sup_id := public.create_supplier_secure('RheinKraft Aggregate GmbH (Demo)', 'Germany', 'Lukas Weber', '+49 40 000 0404', 'weber@demo-supplier.invalid', 'EUR', 'Confirmed Irrevocable LC 90d');
  RESET ROLE; UPDATE public.suppliers SET legacy_id = 'DEMO-SUP-EU-EUR' WHERE id = v_sup_id;
  v_sups := v_sups || pg_catalog.jsonb_build_object('EU_EUR', v_sup_id::text);

  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;
  v_sup_id := public.create_supplier_secure('Addis Electro-Fab Components PLC (Demo)', 'Ethiopia', 'Fikadu Tesfaye', '+251 11 000 0505', 'fikadu@demo-supplier.invalid', 'ETB', 'Net 15 Days Bank Transfer');
  RESET ROLE; UPDATE public.suppliers SET legacy_id = 'DEMO-SUP-ET-ETB' WHERE id = v_sup_id;
  v_sups := v_sups || pg_catalog.jsonb_build_object('ET_ETB', v_sup_id::text);

  -- 4E. Register 20 Fictional Customers (clearly invalid fake TINs 0000000001..0000000020)
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_smgr::text, 'email', 'salesmgr.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  SET LOCAL ROLE authenticated;

  v_cust_defs := $JSON$[
    {"k":"C01", "n":"Rift Valley Agro-Processing PLC (Demo)",     "t":"Corporate",  "tin":"0000000001", "ph":"+251911000001", "em":"procure01@demo-cust.invalid", "ad":"Adama Industrial Park",    "lim":12000000},
    {"k":"C02", "n":"Abyssinia Textile & Garment S.C. (Demo)",    "t":"Corporate",  "tin":"0000000002", "ph":"+251911000002", "em":"procure02@demo-cust.invalid", "ad":"Kaliti South Zone, Addis", "lim":15000000},
    {"k":"C03", "n":"Oromia Regional Water Bureau (Demo)",        "t":"Government", "tin":"0000000003", "ph":"+251115000003", "em":"water03@demo-gov.invalid",    "ad":"Sarbet Gov Complex, Addis","lim":25000000},
    {"k":"C04", "n":"Awash Valley Irrigation Authority (Demo)",   "t":"Government", "tin":"0000000004", "ph":"+251221000004", "em":"irrig04@demo-gov.invalid",    "ad":"Adama Regional Office",    "lim":18000000},
    {"k":"C05", "n":"Highland Hospitality & Hotels PLC (Demo)",   "t":"Corporate",  "tin":"0000000005", "ph":"+251911000005", "em":"eng05@demo-cust.invalid",     "ad":"Bole Atlas, Addis Ababa",  "lim":9000000},
    {"k":"C06", "n":"Ethio-Grain Milling Complex S.C. (Demo)",    "t":"Corporate",  "tin":"0000000006", "ph":"+251911000006", "em":"plant06@demo-cust.invalid",   "ad":"Akaki Sub-City, Addis",    "lim":10000000},
    {"k":"C07", "n":"Hawassa Cold-Chain Logistics PLC (Demo)",    "t":"Corporate",  "tin":"0000000007", "ph":"+251912000007", "em":"ops07@demo-cust.invalid",     "ad":"Hawassa Main Road",        "lim":8500000},
    {"k":"C08", "n":"St. Gabriel Diagnostic Hospital (Demo)",     "t":"Corporate",  "tin":"0000000008", "ph":"+251911000008", "em":"med08@demo-cust.invalid",     "ad":"Yeka Sub-City, Addis",     "lim":14000000},
    {"k":"C09", "n":"Dire Dawa Municipal Water Utility (Demo)",   "t":"Government", "tin":"0000000009", "ph":"+251251000009", "em":"util09@demo-gov.invalid",     "ad":"Dire Dawa Center",         "lim":16000000},
    {"k":"C10", "n":"Blue Nile Quarry & Crushers PLC (Demo)",     "t":"Corporate",  "tin":"0000000010", "ph":"+251913000010", "em":"site10@demo-cust.invalid",    "ad":"Sebeta Quarry Rd",         "lim":11000000},
    {"k":"C11", "n":"Alemayehu Builders & Civil Eng. (Demo)",     "t":"Corporate",  "tin":"0000000011", "ph":"+251911000011", "em":"civil11@demo-cust.invalid",   "ad":"CMC Michael, Addis",       "lim":7500000},
    {"k":"C12", "n":"Ziway Greenhouse Growers Co-op (Demo)",      "t":"Corporate",  "tin":"0000000012", "ph":"+251914000012", "em":"farm12@demo-cust.invalid",    "ad":"Batu / Ziway Highway",     "lim":6000000},
    {"k":"C13", "n":"Bahir Dar Polytechnic Institute (Demo)",     "t":"Government", "tin":"0000000013", "ph":"+251582000013", "em":"admin13@demo-gov.invalid",    "ad":"Bahir Dar Campus",         "lim":9500000},
    {"k":"C14", "n":"Mekelle Concrete Works PLC (Demo)",          "t":"Corporate",  "tin":"0000000014", "ph":"+251914000014", "em":"works14@demo-cust.invalid",   "ad":"Lemi Kura Industrial",     "lim":8000000},
    {"k":"C15", "n":"Zewditu Plaza Real Estate (Demo)",           "t":"Corporate",  "tin":"0000000015", "ph":"+251911000015", "em":"fm15@demo-cust.invalid",      "ad":"Kazanchis District",       "lim":7000000},
    {"k":"C16", "n":"Ato Getachew Bekele Farm (Demo)",            "t":"Individual", "tin":"0000000016", "ph":"+251911000016", "em":"getachew16@demo-cust.invalid","ad":"Modjo Rural Road",         "lim":1500000},
    {"k":"C17", "n":"W/ro Martha Tadesse Villa (Demo)",           "t":"Individual", "tin":"0000000017", "ph":"+251911000017", "em":"martha17@demo-cust.invalid",  "ad":"Old Airport, Addis",       "lim":800000},
    {"k":"C18", "n":"Ato Solomon Desta Dairy (Demo)",             "t":"Individual", "tin":"0000000018", "ph":"+251912000018", "em":"solomon18@demo-cust.invalid", "ad":"Sululta Dairy Belt",       "lim":1800000},
    {"k":"C19", "n":"Ato Kebede Hailu Commercial Block (Demo)",   "t":"Individual", "tin":"0000000019", "ph":"+251911000019", "em":"kebede19@demo-cust.invalid",  "ad":"Megenagna, Addis",         "lim":2500000},
    {"k":"C20", "n":"W/ro Kidist Worku Resort (Demo)",            "t":"Individual", "tin":"0000000020", "ph":"+251913000020", "em":"kidist20@demo-cust.invalid",  "ad":"Bishoftu Crater Rim",      "lim":3200000}
  ]$JSON$::jsonb;

  FOR v_cd IN SELECT * FROM pg_catalog.jsonb_array_elements(v_cust_defs)
  LOOP
    v_cust_id := public.create_customer_secure(
      v_cd ->> 'n',
      v_cd ->> 't',
      v_cd ->> 'tin',
      v_cd ->> 'ph',
      v_cd ->> 'em',
      v_cd ->> 'ad',
      (v_cd ->> 'lim')::numeric
    );
    RESET ROLE;
    UPDATE public.customers SET legacy_id = 'DEMO-CUST-' || (v_cd ->> 'k') WHERE id = v_cust_id;
    PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_smgr::text, 'email', 'salesmgr.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
    SET LOCAL ROLE authenticated;

    v_custs := v_custs || pg_catalog.jsonb_build_object(v_cd ->> 'k', v_cust_id::text);
  END LOOP;

  -- ==========================================================================
  -- 5. Purchase Orders (8 POs across all 5 states + LCs + FX + Partial GRNs)
  -- ==========================================================================
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  SET LOCAL ROLE authenticated;

  -- PO-1 (Month -5, China USD @ 125.00, KALITI, Received via 2 partial GRNs + LC-DEMO-001 + FX settlement)
  v_d := v_m5_start + 1;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_po1_items := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'VMX-DG20S',  'quantity', 12, 'unitForeignCost', 4400),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'VMX-DG40S',  'quantity', 10, 'unitForeignCost', 7300),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'VMX-DG60S',  'quantity', 8,  'unitForeignCost', 9800),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'VMX-DG100S', 'quantity', 6,  'unitForeignCost', 14300),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'KLT-DG150S', 'quantity', 4,  'unitForeignCost', 21000),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'KLT-DG500C', 'quantity', 2,  'unitForeignCost', 62000),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'SNV-SH15',   'quantity', 3,  'unitForeignCost', 6100),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-CP20',   'quantity', 14, 'unitForeignCost', 430),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-CP30',   'quantity', 10, 'unitForeignCost', 600),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-CP40',   'quantity', 6,  'unitForeignCost', 880)
  );
  v_po_res := public.create_purchase_order_v2_server(
    (v_sups ->> 'CN_USD')::uuid, 'USD', c_fx_usd, 'Kaliti Main Hub',
    'Initial main generator & centrifugal pump container import (DEMO PO-1)',
    v_po1_items,
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('costType', 'freight',      'description', 'Djibouti Ocean Freight 2x40ft HC', 'amountEtb', 1850000, 'vatInputEtb', 0),
      pg_catalog.jsonb_build_object('costType', 'duty',         'description', 'ERCA Customs Duty Assessment',     'amountEtb', 4200000, 'vatInputEtb', 630000),
      pg_catalog.jsonb_build_object('costType', 'clearing',     'description', 'Modjo Dry Port Transit & Clearing', 'amountEtb', 480000,  'vatInputEtb', 72000),
      pg_catalog.jsonb_build_object('costType', 'port_charges', 'description', 'Port Handling & Demurrage',        'amountEtb', 210000,  'vatInputEtb', 0)
    ),
    'value'
  );
  v_po_id := (v_po_res ->> 'id')::uuid;
  v_pos := v_pos || pg_catalog.jsonb_build_object('PO1', v_po_id::text);
  RESET ROLE; UPDATE public.purchase_orders SET legacy_id = 'DEMO-PO-001' WHERE id = v_po_id;
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;

  -- LC-DEMO-001 linked to PO-1 (utilized, margin posted)
  v_lc1_id := (public.upsert_letter_of_credit_server(
    'LC-DEMO-001', (v_sups ->> 'CN_USD')::uuid, 'Commercial Bank of Ethiopia (Demo)', 'USD',
    250000, c_fx_usd, 30, v_d, (v_d + 120), 'utilized', v_po_id,
    '30% cash margin blocked for main generator shipment PO-1', true, NULL
  ) ->> 'id')::uuid;

  PERFORM public.advance_purchase_order_status(v_po_id, 'In Transit');
  PERFORM public.advance_purchase_order_status(v_po_id, 'Customs Clearance');

  -- Partial Receipt #1 of PO-1 (50% of each line rounded up, checking remaining open qty!)
  v_d := v_m5_start + 3;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_rcpt_items := '[]'::jsonb;
  FOR v_line IN
    SELECT pol.id AS po_line_id, pol.product_id, (pol.quantity - pol.received_quantity) AS remaining, p.model_number, p.is_serialized
    FROM public.purchase_order_lines pol
    JOIN public.products p ON p.id = pol.product_id
    WHERE pol.purchase_order_id = v_po_id AND pol.received_quantity < pol.quantity
    ORDER BY pol.id ASC
  LOOP
    v_take := GREATEST(1, (v_line.remaining / 2));
    v_take := LEAST(v_line.remaining, v_take);
    v_serials := '{}'::text[];
    IF v_line.is_serialized THEN
      FOR v_i IN 1..v_take LOOP
        v_sn_seq := v_sn_seq + 1;
        v_serials := pg_catalog.array_append(v_serials, pg_catalog.format('DM-%s-%s', pg_catalog.replace(v_line.model_number, '-', ''), v_sn_seq));
      END LOOP;
    END IF;
    v_rcpt_items := v_rcpt_items || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('poLineId', v_line.po_line_id, 'productId', v_line.product_id, 'quantity', v_take, 'serialNumbers', pg_catalog.to_jsonb(v_serials))
    );
  END LOOP;
  PERFORM public.receive_purchase_order_partial_server(v_po_id, v_rcpt_items, v_d, 'GRN Part 1 of PO-1 (Container 1 cleared at Kaliti)');

  -- Partial Receipt #2 of PO-1 (remaining exact quantity from DB!)
  v_d := v_m5_start + 5;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_rcpt_items := '[]'::jsonb;
  FOR v_line IN
    SELECT pol.id AS po_line_id, pol.product_id, (pol.quantity - pol.received_quantity) AS remaining, p.model_number, p.is_serialized
    FROM public.purchase_order_lines pol
    JOIN public.products p ON p.id = pol.product_id
    WHERE pol.purchase_order_id = v_po_id AND pol.received_quantity < pol.quantity
    ORDER BY pol.id ASC
  LOOP
    v_take := v_line.remaining;
    IF v_take <= 0 THEN CONTINUE; END IF;
    v_serials := '{}'::text[];
    IF v_line.is_serialized THEN
      FOR v_i IN 1..v_take LOOP
        v_sn_seq := v_sn_seq + 1;
        v_serials := pg_catalog.array_append(v_serials, pg_catalog.format('DM-%s-%s', pg_catalog.replace(v_line.model_number, '-', ''), v_sn_seq));
      END LOOP;
    END IF;
    v_rcpt_items := v_rcpt_items || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('poLineId', v_line.po_line_id, 'productId', v_line.product_id, 'quantity', v_take, 'serialNumbers', pg_catalog.to_jsonb(v_serials))
    );
  END LOOP;
  PERFORM public.receive_purchase_order_partial_server(v_po_id, v_rcpt_items, v_d, 'GRN Part 2 of PO-1 (Final container cleared)');

  -- Settle PO-1 landed cost lines + partial USD payment with FX Loss (spot 127.80 vs booked 125.00)
  v_d := v_m5_start + 6;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  FOR v_cl_row IN SELECT id FROM public.purchase_order_cost_lines WHERE purchase_order_id = v_po_id ORDER BY created_at ASC
  LOOP
    PERFORM public.record_import_cost_payment_server(v_cl_row.id, NULL, NULL, 'Bank', 'Bank Transfer', 'PO1-CL-SETTLE', v_d);
  END LOOP;
  -- Partial USD supplier payment (160,000 USD @ 127.80 ETB/USD -> FX variance ETB -448,000 loss)
  PERFORM public.record_import_payment_fx_server(v_po_id, 160000, 127.80, 'Bank', 'Bank Transfer', 'TT-USD-PO1-PART1', v_d);

  -- PO-2 (Month -5, China CNY @ 17.40, BOLE/KALITI, Received)
  v_d := v_m5_start + 2;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_po2_items := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'VMX-PG25',   'quantity', 16, 'unitForeignCost', 2180),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'VMX-PG35',   'quantity', 14, 'unitForeignCost', 3540),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'VMX-PG55',   'quantity', 12, 'unitForeignCost', 4620),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'VMX-PG70E',  'quantity', 10, 'unitForeignCost', 6150),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'SNV-DF60',   'quantity', 8,  'unitForeignCost', 6900),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-SP40',   'quantity', 12, 'unitForeignCost', 3700),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-SP60',   'quantity', 8,  'unitForeignCost', 11100),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'SNV-SP4S',   'quantity', 10, 'unitForeignCost', 5350),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-BP25',   'quantity', 12, 'unitForeignCost', 2450),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-CP3P',   'quantity', 10, 'unitForeignCost', 2900),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-ATS63',  'quantity', 24, 'unitForeignCost', 1640),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-ATS160', 'quantity', 16, 'unitForeignCost', 3100),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-FLTK',   'quantity', 85, 'unitForeignCost', 295),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-OIL20',  'quantity', 70, 'unitForeignCost', 415),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-AVR10',  'quantity', 28, 'unitForeignCost', 840),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-CBL50',  'quantity', 14, 'unitForeignCost', 4550)
  );
  v_po_res := public.create_purchase_order_v2_server(
    (v_sups ->> 'CN_CNY')::uuid, 'CNY', c_fx_cny, 'Kaliti Main Hub',
    'Petrol generators, submersible pumps & spare parts batch (DEMO PO-2)',
    v_po2_items,
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('costType', 'freight',  'description', 'Sea Freight Ningbo-Djibouti', 'amountEtb', 620000, 'vatInputEtb', 0),
      pg_catalog.jsonb_build_object('costType', 'duty',     'description', 'Customs Duty & Surtax',       'amountEtb', 1350000,'vatInputEtb', 202500),
      pg_catalog.jsonb_build_object('costType', 'clearing', 'description', 'Clearing & Handling',         'amountEtb', 210000, 'vatInputEtb', 31500)
    ),
    'value'
  );
  v_po_id := (v_po_res ->> 'id')::uuid;
  v_pos := v_pos || pg_catalog.jsonb_build_object('PO2', v_po_id::text);
  RESET ROLE; UPDATE public.purchase_orders SET legacy_id = 'DEMO-PO-002' WHERE id = v_po_id;
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;

  v_d := v_m5_start + 7;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_rcpt_items := '[]'::jsonb;
  FOR v_line IN
    SELECT pol.id AS po_line_id, pol.product_id, (pol.quantity - pol.received_quantity) AS remaining, p.model_number, p.is_serialized
    FROM public.purchase_order_lines pol JOIN public.products p ON p.id = pol.product_id
    WHERE pol.purchase_order_id = v_po_id AND pol.received_quantity < pol.quantity ORDER BY pol.id ASC
  LOOP
    v_serials := '{}'::text[];
    IF v_line.is_serialized THEN
      FOR v_i IN 1..v_line.remaining LOOP
        v_sn_seq := v_sn_seq + 1;
        v_serials := pg_catalog.array_append(v_serials, pg_catalog.format('DM-%s-%s', pg_catalog.replace(v_line.model_number, '-', ''), v_sn_seq));
      END LOOP;
    END IF;
    v_rcpt_items := v_rcpt_items || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('poLineId', v_line.po_line_id, 'productId', v_line.product_id, 'quantity', v_line.remaining, 'serialNumbers', pg_catalog.to_jsonb(v_serials))
    );
  END LOOP;
  PERFORM public.receive_purchase_order_partial_server(v_po_id, v_rcpt_items, v_d, 'Full GRN for PO-2');
  FOR v_cl_row IN SELECT id FROM public.purchase_order_cost_lines WHERE purchase_order_id = v_po_id ORDER BY created_at ASC
  LOOP
    PERFORM public.record_import_cost_payment_server(v_cl_row.id, NULL, NULL, 'Bank', 'Bank Transfer', 'PO2-CL-SETTLE', v_d);
  END LOOP;
  PERFORM public.record_import_payment_fx_server(v_po_id, 420000, 17.25, 'Bank', 'Bank Transfer', 'TT-CNY-PO2', v_d);

  -- PO-3 (Month -4, Europe EUR @ 135.00, weight-based landed cost, Received before Month -4 sales)
  v_d := v_m4_start + 1;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_po3_items := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'KLT-DG30S',  'quantity', 10, 'unitForeignCost', 5300),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'KLT-DG200C', 'quantity', 4,  'unitForeignCost', 24800),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'SNV-SH30',   'quantity', 5,  'unitForeignCost', 10400),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-ATS400', 'quantity', 8,  'unitForeignCost', 850)
  );
  v_po_res := public.create_purchase_order_v2_server(
    (v_sups ->> 'EU_EUR')::uuid, 'EUR', c_fx_eur, 'Kaliti Main Hub',
    'European heavy gensets & 400A ATS (weight-allocated landed cost) (DEMO PO-3)',
    v_po3_items,
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('costType', 'freight',  'description', 'Hamburg-Djibouti RoRo Freight', 'amountEtb', 1420000, 'vatInputEtb', 0),
      pg_catalog.jsonb_build_object('costType', 'duty',     'description', 'Import Duty Assessment',        'amountEtb', 2180000, 'vatInputEtb', 327000),
      pg_catalog.jsonb_build_object('costType', 'clearing', 'description', 'Customs Clearing & Transport',  'amountEtb', 340000,  'vatInputEtb', 51000)
    ),
    'weight'
  );
  v_po_id := (v_po_res ->> 'id')::uuid;
  v_pos := v_pos || pg_catalog.jsonb_build_object('PO3', v_po_id::text);
  RESET ROLE; UPDATE public.purchase_orders SET legacy_id = 'DEMO-PO-003' WHERE id = v_po_id;
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;

  v_d := v_m4_start + 2;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_rcpt_items := '[]'::jsonb;
  FOR v_line IN
    SELECT pol.id AS po_line_id, pol.product_id, (pol.quantity - pol.received_quantity) AS remaining, p.model_number, p.is_serialized
    FROM public.purchase_order_lines pol JOIN public.products p ON p.id = pol.product_id
    WHERE pol.purchase_order_id = v_po_id AND pol.received_quantity < pol.quantity ORDER BY pol.id ASC
  LOOP
    v_serials := '{}'::text[];
    IF v_line.is_serialized THEN
      FOR v_i IN 1..v_line.remaining LOOP
        v_sn_seq := v_sn_seq + 1;
        v_serials := pg_catalog.array_append(v_serials, pg_catalog.format('DM-%s-%s', pg_catalog.replace(v_line.model_number, '-', ''), v_sn_seq));
      END LOOP;
    END IF;
    v_rcpt_items := v_rcpt_items || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('poLineId', v_line.po_line_id, 'productId', v_line.product_id, 'quantity', v_line.remaining, 'serialNumbers', pg_catalog.to_jsonb(v_serials))
    );
  END LOOP;
  PERFORM public.receive_purchase_order_partial_server(v_po_id, v_rcpt_items, v_d, 'Full GRN for PO-3');
  FOR v_cl_row IN SELECT id FROM public.purchase_order_cost_lines WHERE purchase_order_id = v_po_id ORDER BY created_at ASC
  LOOP
    PERFORM public.record_import_cost_payment_server(v_cl_row.id, NULL, NULL, 'Bank', 'Bank Transfer', 'PO3-CL-SETTLE', v_d);
  END LOOP;
  PERFORM public.record_import_payment_fx_server(v_po_id, 150000, c_fx_eur, 'Bank', 'Bank Transfer', 'TT-EUR-PO3', v_d);

  -- PO-4 (Month -3, Local ETB @ 1.00, BOLE, Received)
  v_d := v_m3_start + 4;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_po4_items := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-CBL50',  'quantity', 26, 'unitForeignCost', 80000),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-OIL20',  'quantity', 40, 'unitForeignCost', 8900),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-FLTK',   'quantity', 50, 'unitForeignCost', 6200),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-ATS63',  'quantity', 10, 'unitForeignCost', 34500)
  );
  v_po_res := public.create_purchase_order_v2_server(
    (v_sups ->> 'ET_ETB')::uuid, 'ETB', 1.00, 'Bole Showroom',
    'Local Ethiopian cables, lubricants & switchgear replenishment (DEMO PO-4)',
    v_po4_items,
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('costType', 'other', 'description', 'Local flatbed delivery to Bole & Kaliti', 'amountEtb', 45000, 'vatInputEtb', 6750)
    ),
    'value'
  );
  v_po_id := (v_po_res ->> 'id')::uuid;
  v_pos := v_pos || pg_catalog.jsonb_build_object('PO4', v_po_id::text);
  RESET ROLE; UPDATE public.purchase_orders SET legacy_id = 'DEMO-PO-004' WHERE id = v_po_id;
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;

  v_d := v_m3_start + 5;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_rcpt_items := '[]'::jsonb;
  FOR v_line IN SELECT id AS po_line_id, product_id, (quantity - received_quantity) AS remaining FROM public.purchase_order_lines WHERE purchase_order_id = v_po_id ORDER BY id ASC
  LOOP
    v_rcpt_items := v_rcpt_items || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('poLineId', v_line.po_line_id, 'productId', v_line.product_id, 'quantity', v_line.remaining, 'serialNumbers', '[]'::jsonb)
    );
  END LOOP;
  PERFORM public.receive_purchase_order_partial_server(v_po_id, v_rcpt_items, v_d, 'Local delivery accepted at Bole');
  FOR v_cl_row IN SELECT id FROM public.purchase_order_cost_lines WHERE purchase_order_id = v_po_id ORDER BY created_at ASC
  LOOP
    PERFORM public.record_import_cost_payment_server(v_cl_row.id, NULL, NULL, 'Cash', 'Cash', 'PO4-LOCAL-TRANS', v_d);
  END LOOP;
  PERFORM public.record_import_payment_fx_server(v_po_id, 2500000, 1.00, 'Bank', 'Bank Transfer', 'ETB-PO4-LOCAL', v_d);

  -- PO-5 (Month -1, UAE AED @ 34.05, ADAMA, Partially Received)
  v_d := v_m1_start + 4;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_po5_items := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'VMX-DG20S', 'quantity', 8,  'unitForeignCost', 16800),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-CP30',  'quantity', 10, 'unitForeignCost', 2350),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-SP40',  'quantity', 10, 'unitForeignCost', 2050),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-BP25',  'quantity', 8,  'unitForeignCost', 1350)
  );
  v_po_res := public.create_purchase_order_v2_server(
    (v_sups ->> 'UAE_AED')::uuid, 'AED', c_fx_aed, 'Adama Depot',
    'UAE regional buffer shipment to Adama Depot (partial GRN open) (DEMO PO-5)',
    v_po5_items,
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('costType', 'freight',  'description', 'Jebel Ali - Djibouti Express', 'amountEtb', 285000, 'vatInputEtb', 0),
      pg_catalog.jsonb_build_object('costType', 'duty',     'description', 'Customs Tariff Assessment',    'amountEtb', 640000, 'vatInputEtb', 96000),
      pg_catalog.jsonb_build_object('costType', 'clearing', 'description', 'Adama Corridor Clearing',      'amountEtb', 115000, 'vatInputEtb', 17250)
    ),
    'value'
  );
  v_po_id := (v_po_res ->> 'id')::uuid;
  v_pos := v_pos || pg_catalog.jsonb_build_object('PO5', v_po_id::text);
  RESET ROLE; UPDATE public.purchase_orders SET legacy_id = 'DEMO-PO-005' WHERE id = v_po_id;
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;

  PERFORM public.advance_purchase_order_status(v_po_id, 'Customs Clearance');

  v_d := v_m1_start + 10;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  -- Receive half of PO-5 (leaves PO-5 in 'Partially Received' status!)
  v_rcpt_items := '[]'::jsonb;
  FOR v_line IN
    SELECT pol.id AS po_line_id, pol.product_id, (pol.quantity - pol.received_quantity) AS remaining, p.model_number, p.is_serialized
    FROM public.purchase_order_lines pol JOIN public.products p ON p.id = pol.product_id
    WHERE pol.purchase_order_id = v_po_id AND pol.received_quantity < pol.quantity ORDER BY pol.id ASC
  LOOP
    v_take := GREATEST(1, v_line.remaining / 2);
    v_serials := '{}'::text[];
    IF v_line.is_serialized THEN
      FOR v_i IN 1..v_take LOOP
        v_sn_seq := v_sn_seq + 1;
        v_serials := pg_catalog.array_append(v_serials, pg_catalog.format('DM-%s-%s', pg_catalog.replace(v_line.model_number, '-', ''), v_sn_seq));
      END LOOP;
    END IF;
    v_rcpt_items := v_rcpt_items || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('poLineId', v_line.po_line_id, 'productId', v_line.product_id, 'quantity', v_take, 'serialNumbers', pg_catalog.to_jsonb(v_serials))
    );
  END LOOP;
  PERFORM public.receive_purchase_order_partial_server(v_po_id, v_rcpt_items, v_d, 'Partial GRN Batch 1 received at Adama Depot (Lot 2 awaiting customs release)');
  PERFORM public.record_import_payment_fx_server(v_po_id, 100000, 34.45, 'Bank', 'Bank Transfer', 'TT-AED-PO5', v_d);

  -- PO-6 (Month 0, China USD @ 126.50, Customs Clearance)
  v_d := v_m0_start;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_po6_items := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'VMX-DG40S',  'quantity', 6, 'unitForeignCost', 7450),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'VMX-DG100S', 'quantity', 4, 'unitForeignCost', 14500),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'SNV-SH15',   'quantity', 4, 'unitForeignCost', 6250)
  );
  v_po_res := public.create_purchase_order_v2_server(
    (v_sups ->> 'CN_USD')::uuid, 'USD', 126.50, 'Kaliti Main Hub',
    'Urgent restock of 40/100 kVA & Solar-Hybrid 15 kVA at Modjo customs (DEMO PO-6)',
    v_po6_items,
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('costType', 'freight', 'description', 'Express Sea Freight', 'amountEtb', 680000, 'vatInputEtb', 0),
      pg_catalog.jsonb_build_object('costType', 'duty',    'description', 'Estimated Customs',   'amountEtb', 1450000,'vatInputEtb', 217500)
    ),
    'value'
  );
  v_po_id := (v_po_res ->> 'id')::uuid;
  v_pos := v_pos || pg_catalog.jsonb_build_object('PO6', v_po_id::text);
  RESET ROLE; UPDATE public.purchase_orders SET legacy_id = 'DEMO-PO-006' WHERE id = v_po_id;
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;
  PERFORM public.advance_purchase_order_status(v_po_id, 'Customs Clearance');

  -- PO-7 (Month 0, Europe EUR @ 136.20, In Transit + LC-DEMO-002 opened expiring in 22 days!)
  v_po7_items := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'KLT-DG500C', 'quantity', 2, 'unitForeignCost', 62500),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'ABP-ATS400', 'quantity', 6, 'unitForeignCost', 870)
  );
  v_po_res := public.create_purchase_order_v2_server(
    (v_sups ->> 'EU_EUR')::uuid, 'EUR', 136.20, 'Kaliti Main Hub',
    '500 kVA prime containers & 400A ATS under LC-DEMO-002 (DEMO PO-7)',
    v_po7_items,
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('costType', 'freight', 'description', 'Container Vessel Freight', 'amountEtb', 950000, 'vatInputEtb', 0)
    ),
    'weight'
  );
  v_po_id := (v_po_res ->> 'id')::uuid;
  v_pos := v_pos || pg_catalog.jsonb_build_object('PO7', v_po_id::text);
  RESET ROLE; UPDATE public.purchase_orders SET legacy_id = 'DEMO-PO-007' WHERE id = v_po_id;
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;
  PERFORM public.advance_purchase_order_status(v_po_id, 'In Transit');

  v_lc2_id := (public.upsert_letter_of_credit_server(
    'LC-DEMO-002', (v_sups ->> 'EU_EUR')::uuid, 'Dashen Bank Trade Finance (Demo)', 'EUR',
    130220, 136.20, 25, v_today, (v_today + 22), 'opened', v_po_id,
    'Opened LC expiring within 30 days for 500 kVA heavy units', true, NULL
  ) ->> 'id')::uuid;

  -- PO-8 (Month 0, UAE AED @ 34.30, Ordered)
  v_po8_items := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-CP40', 'quantity', 8,  'unitForeignCost', 3250),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'HYD-SP60', 'quantity', 6,  'unitForeignCost', 5900),
    pg_catalog.jsonb_build_object('productId', v_prods ->> 'SNV-SP4S', 'quantity', 8,  'unitForeignCost', 2850)
  );
  v_po_res := public.create_purchase_order_v2_server(
    (v_sups ->> 'UAE_AED')::uuid, 'AED', 34.30, 'Adama Depot',
    'Irrigation & deep-well pump replenishment order placed (DEMO PO-8)',
    v_po8_items,
    '[]'::jsonb,
    'value'
  );
  v_po_id := (v_po_res ->> 'id')::uuid;
  v_pos := v_pos || pg_catalog.jsonb_build_object('PO8', v_po_id::text);
  RESET ROLE; UPDATE public.purchase_orders SET legacy_id = 'DEMO-PO-008' WHERE id = v_po_id;
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true); SET LOCAL ROLE authenticated;

  -- ==========================================================================
  -- 6. Warehouse Transfers Across KALITI, BOLE, ADAMA + 1 Damaged Serial
  -- ==========================================================================
  v_d := v_m5_start + 8;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_whmgr::text, 'email', 'whmgr.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  SET LOCAL ROLE authenticated;

  -- Move petrol generators & compact solar units from KALITI -> BOLE showroom
  FOR v_sn_text IN
    SELECT serial_no FROM public.serial_numbers
    WHERE product_id = (v_prods ->> 'VMX-PG25')::uuid AND status = 'in_stock' AND warehouse_id = v_wh_kaliti
    ORDER BY serial_no ASC LIMIT 8
  LOOP
    PERFORM public.execute_stock_movement((v_prods ->> 'VMX-PG25')::uuid, 'transfer', 1, 'Kaliti Main Hub', 'Bole Showroom', ARRAY[v_sn_text], 'Showroom display replenishment', 'TRF-DEMO-001');
  END LOOP;

  FOR v_sn_text IN
    SELECT serial_no FROM public.serial_numbers
    WHERE product_id = (v_prods ->> 'VMX-PG35')::uuid AND status = 'in_stock' AND warehouse_id = v_wh_kaliti
    ORDER BY serial_no ASC LIMIT 7
  LOOP
    PERFORM public.execute_stock_movement((v_prods ->> 'VMX-PG35')::uuid, 'transfer', 1, 'Kaliti Main Hub', 'Bole Showroom', ARRAY[v_sn_text], 'Showroom display replenishment', 'TRF-DEMO-002');
  END LOOP;

  FOR v_sn_text IN
    SELECT serial_no FROM public.serial_numbers
    WHERE product_id = (v_prods ->> 'VMX-PG55')::uuid AND status = 'in_stock' AND warehouse_id = v_wh_kaliti
    ORDER BY serial_no ASC LIMIT 6
  LOOP
    PERFORM public.execute_stock_movement((v_prods ->> 'VMX-PG55')::uuid, 'transfer', 1, 'Kaliti Main Hub', 'Bole Showroom', ARRAY[v_sn_text], 'Showroom stock allocation', 'TRF-DEMO-003');
  END LOOP;

  FOR v_sn_text IN
    SELECT serial_no FROM public.serial_numbers
    WHERE product_id = (v_prods ->> 'SNV-DF60')::uuid AND status = 'in_stock' AND warehouse_id = v_wh_kaliti
    ORDER BY serial_no ASC LIMIT 4
  LOOP
    PERFORM public.execute_stock_movement((v_prods ->> 'SNV-DF60')::uuid, 'transfer', 1, 'Kaliti Main Hub', 'Bole Showroom', ARRAY[v_sn_text], 'Bole dual-fuel showcase', 'TRF-DEMO-004');
  END LOOP;

  -- Move water pumps from KALITI -> ADAMA regional irrigation depot
  FOR v_sn_text IN
    SELECT serial_no FROM public.serial_numbers
    WHERE product_id = (v_prods ->> 'HYD-CP20')::uuid AND status = 'in_stock' AND warehouse_id = v_wh_kaliti
    ORDER BY serial_no ASC LIMIT 8
  LOOP
    PERFORM public.execute_stock_movement((v_prods ->> 'HYD-CP20')::uuid, 'transfer', 1, 'Kaliti Main Hub', 'Adama Depot', ARRAY[v_sn_text], 'Adama irrigation depot stock', 'TRF-DEMO-005');
  END LOOP;

  FOR v_sn_text IN
    SELECT serial_no FROM public.serial_numbers
    WHERE product_id = (v_prods ->> 'HYD-CP30')::uuid AND status = 'in_stock' AND warehouse_id = v_wh_kaliti
    ORDER BY serial_no ASC LIMIT 6
  LOOP
    PERFORM public.execute_stock_movement((v_prods ->> 'HYD-CP30')::uuid, 'transfer', 1, 'Kaliti Main Hub', 'Adama Depot', ARRAY[v_sn_text], 'Adama irrigation depot stock', 'TRF-DEMO-006');
  END LOOP;

  FOR v_sn_text IN
    SELECT serial_no FROM public.serial_numbers
    WHERE product_id = (v_prods ->> 'HYD-SP40')::uuid AND status = 'in_stock' AND warehouse_id = v_wh_kaliti
    ORDER BY serial_no ASC LIMIT 6
  LOOP
    PERFORM public.execute_stock_movement((v_prods ->> 'HYD-SP40')::uuid, 'transfer', 1, 'Kaliti Main Hub', 'Adama Depot', ARRAY[v_sn_text], 'Adama borehole hub stock', 'TRF-DEMO-007');
  END LOOP;

  -- Transfer non-serialized filters & oil across Bole & Adama
  PERFORM public.execute_stock_movement((v_prods ->> 'ABP-FLTK')::uuid,  'transfer', 20, 'Kaliti Main Hub', 'Bole Showroom', '{}'::text[], 'Showroom service counter filters', 'TRF-DEMO-008');
  PERFORM public.execute_stock_movement((v_prods ->> 'ABP-FLTK')::uuid,  'transfer', 20, 'Kaliti Main Hub', 'Adama Depot',   '{}'::text[], 'Adama field service filters',     'TRF-DEMO-009');
  PERFORM public.execute_stock_movement((v_prods ->> 'ABP-OIL20')::uuid, 'transfer', 18, 'Kaliti Main Hub', 'Adama Depot',   '{}'::text[], 'Adama workshop lubricant supply', 'TRF-DEMO-010');
  PERFORM public.execute_stock_movement((v_prods ->> 'ABP-ATS63')::uuid, 'transfer', 6,  'Kaliti Main Hub', 'Bole Showroom', '{}'::text[], 'Bole ATS stock',                  'TRF-DEMO-011');

  -- Record 1 damaged serial unit (HYD-CP20) + exact GL 5000 / 1400 valuation adjustment!
  v_d := v_m4_start + 12;
  PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);
  v_dmg_prod_id := (v_prods ->> 'HYD-CP20')::uuid;
  SELECT serial_no INTO v_dmg_sn FROM public.serial_numbers WHERE product_id = v_dmg_prod_id AND status = 'in_stock' ORDER BY serial_no DESC LIMIT 1;

  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  v_inv_before := (public.get_inventory_valuation_report_server(NULL) ->> 'subledger_total_etb')::numeric;
  PERFORM public.execute_stock_movement(v_dmg_prod_id, 'adjustment', -1, 'Kaliti Main Hub', NULL, ARRAY[v_dmg_sn], 'Forklift casing crack during yard inspection', 'ADJ-DMG-001');
  v_inv_after := (public.get_inventory_valuation_report_server(NULL) ->> 'subledger_total_etb')::numeric;
  v_inv_delta := ROUND(v_inv_before - v_inv_after, 2);
  IF v_inv_delta > 0 THEN
    PERFORM public.post_manual_journal_entry_server(
      v_d,
      pg_catalog.format('Inventory write-off for damaged pump unit %s', v_dmg_sn),
      pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('accountCode', '5000', 'debitEtb', v_inv_delta, 'creditEtb', 0),
        pg_catalog.jsonb_build_object('accountCode', '1400', 'debitEtb', 0,           'creditEtb', v_inv_delta)
      ),
      'manual_journal',
      true
    );
  END IF;

  -- ==========================================================================
  -- 7. 72 Finalized Sales Across Last 6 Months + Payments + Credit Notes +
  --    Manager-Approved Discounts + 1 Rejected Discount + Overdue AR
  -- ==========================================================================
  -- Helper logic: for each month m IN (-5, -4, -3, -2, -1, 0), build curated sales.
  -- Special cases embedded directly in schedule:
  --   * Month -5 includes warranty_months=6 sale on v_warranty_exp30_date -> expires ~30d from today
  --   * Month -4 includes warranty_months=6 sale on v_warranty_exp60_date -> expires ~60d from today
  --   * Month -3 includes 2 overdue credit invoices (>30d unpaid) on C01 & C07
  --   * Month -3 includes 1 manager-approved 8% discount (by sales_manager)
  --   * Month -2 intentionally keeps sales light (7 accessory/small-pump sales) so Month -2 shows Net Loss!
  --   * Month -1 includes 1 manager-approved 10% discount + 1 rejected 12% discount draft
  --   * Month -4 & Month -1 include 2 credit notes with p_restock = true (1 serialized -> 'returned', 1 accessory)
  --   * All 3 selling UIDs represented: salesperson (~42), sales_manager (~18), general_manager (~12)

  v_sale_plan := pg_catalog.jsonb_build_array(
    -- MONTH -5 (12 invoices: strong launch month)
    pg_catalog.jsonb_build_object('m',-5,'day',6, 'cust','C02','seller','sm','prod1','VMX-DG60S','q1',1,'prod2','ABP-ATS160','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Factory backup power supply'),
    pg_catalog.jsonb_build_object('m',-5,'day',8, 'cust','C03','seller','gm','prod1','VMX-DG100S','q1',1,'prod2','ABP-CBL50','q2',2,'pay_pct',0.60,'acct','Bank','meth','Cheque','disc',0,'note','Regional borehole pump station'),
    pg_catalog.jsonb_build_object('m',-5,'day',9, 'cust','C16','seller','sp','prod1','VMX-PG25','q1',1,'prod2','ABP-OIL20','q2',1,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Farm petrol genset (30d expiry test)','w_exp30',true),
    pg_catalog.jsonb_build_object('m',-5,'day',11,'cust','C05','seller','sp','prod1','VMX-DG40S','q1',1,'prod2','ABP-ATS63','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',3,'note','Hotel standby unit'),
    pg_catalog.jsonb_build_object('m',-5,'day',13,'cust','C04','seller','sm','prod1','HYD-CP30','q1',2,'prod2','ABP-FLTK','q2',4,'pay_pct',0.50,'acct','Bank','meth','Bank Transfer','disc',0,'note','Awash pump lot'),
    pg_catalog.jsonb_build_object('m',-5,'day',15,'cust','C10','seller','gm','prod1','KLT-DG150S','q1',1,'prod2','ABP-ATS160','q2',1,'pay_pct',0.75,'acct','Bank','meth','Cheque','disc',4,'note','Quarry primary genset'),
    pg_catalog.jsonb_build_object('m',-5,'day',17,'cust','C17','seller','sp','prod1','VMX-PG35','q1',1,'prod2','ABP-OIL20','q2',1,'pay_pct',1.00,'acct','Cash','meth','Mobile Money','disc',0,'note','Villa silent inverter'),
    pg_catalog.jsonb_build_object('m',-5,'day',19,'cust','C12','seller','sp','prod1','HYD-CP20','q1',2,'prod2','ABP-FLTK','q2',3,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Greenhouse pump pair'),
    pg_catalog.jsonb_build_object('m',-5,'day',21,'cust','C08','seller','sm','prod1','VMX-DG60S','q1',1,'prod2','ABP-ATS160','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',2,'note','Hospital diagnostic wing backup'),
    pg_catalog.jsonb_build_object('m',-5,'day',23,'cust','C18','seller','sp','prod1','SNV-DF60','q1',1,'prod2','ABP-AVR10','q2',2,'pay_pct',1.00,'acct','Bank','meth','Mobile Money','disc',0,'note','Dairy cold-room dual fuel'),
    pg_catalog.jsonb_build_object('m',-5,'day',25,'cust','C06','seller','sp','prod1','VMX-DG20S','q1',1,'prod2','ABP-ATS63','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Milling auxiliary generator'),
    pg_catalog.jsonb_build_object('m',-5,'day',27,'cust','C11','seller','sp','prod1','VMX-PG55','q1',2,'prod2','ABP-FLTK','q2',2,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Site crew portable power'),

    -- MONTH -4 (13 invoices; includes warranty 60d expiry, 1 warranty claim source, 1 CN source)
    pg_catalog.jsonb_build_object('m',-4,'day',4, 'cust','C01','seller','gm','prod1','KLT-DG200C','q1',1,'prod2','ABP-ATS400','q2',1,'pay_pct',0.80,'acct','Bank','meth','Bank Transfer','disc',0,'note','Agro processing main power'),
    pg_catalog.jsonb_build_object('m',-4,'day',6, 'cust','C19','seller','sp','prod1','VMX-PG35','q1',1,'prod2','ABP-OIL20','q2',1,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Commercial office inverter (60d expiry test)','w_exp60',true),
    pg_catalog.jsonb_build_object('m',-4,'day',8, 'cust','C09','seller','sm','prod1','HYD-SP60','q1',2,'prod2','ABP-CBL50','q2',2,'pay_pct',0.70,'acct','Bank','meth','Cheque','disc',2,'note','Dire Dawa borehole upgrade'),
    pg_catalog.jsonb_build_object('m',-4,'day',10,'cust','C07','seller','sp','prod1','VMX-DG40S','q1',1,'prod2','ABP-ATS63','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Cold-chain backup (warranty replacement test)','wc1',true),
    pg_catalog.jsonb_build_object('m',-4,'day',12,'cust','C14','seller','sp','prod1','VMX-DG20S','q1',1,'prod2','ABP-FLTK','q2',2,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Batching plant backup (credit note serialized)','cn1',true),
    pg_catalog.jsonb_build_object('m',-4,'day',14,'cust','C13','seller','sm','prod1','KLT-DG30S','q1',1,'prod2','ABP-ATS63','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Campus engineering lab genset'),
    pg_catalog.jsonb_build_object('m',-4,'day',16,'cust','C20','seller','sp','prod1','SNV-SH15','q1',1,'prod2','ABP-AVR10','q2',2,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Lakeside resort solar-hybrid'),
    pg_catalog.jsonb_build_object('m',-4,'day',18,'cust','C15','seller','sp','prod1','HYD-BP25','q1',2,'prod2','ABP-CBL50','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Apartment booster pump set'),
    pg_catalog.jsonb_build_object('m',-4,'day',20,'cust','C03','seller','gm','prod1','SNV-SP4S','q1',3,'prod2','ABP-CBL50','q2',2,'pay_pct',0.80,'acct','Bank','meth','Cheque','disc',3,'note','Rural solar borehole package'),
    pg_catalog.jsonb_build_object('m',-4,'day',22,'cust','C16','seller','sp','prod1','HYD-CP40','q1',1,'prod2','ABP-OIL20','q2',2,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Modjo irrigation intake'),
    pg_catalog.jsonb_build_object('m',-4,'day',24,'cust','C02','seller','sm','prod1','KLT-DG150S','q1',1,'prod2','ABP-ATS400','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Spinning line expansion'),
    pg_catalog.jsonb_build_object('m',-4,'day',26,'cust','C18','seller','sp','prod1','VMX-PG70E','q1',2,'prod2','ABP-OIL20','q2',2,'pay_pct',1.00,'acct','Cash','meth','Mobile Money','disc',0,'note','Milk chiller portable units'),
    pg_catalog.jsonb_build_object('m',-4,'day',27,'cust','C11','seller','sp','prod1','HYD-CP3P','q1',2,'prod2','ABP-FLTK','q2',3,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Trench dewatering trash pumps'),

    -- MONTH -3 (13 invoices; includes 2 overdue invoices on C01 & C07 + 1 approved 8% discount)
    pg_catalog.jsonb_build_object('m',-3,'day',3, 'cust','C01','seller','sm','prod1','VMX-DG100S','q1',1,'prod2','ABP-ATS160','q2',1,'pay_pct',0.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Credit sale - Overdue Invoice #1 (DEMO)','overdue',true),
    pg_catalog.jsonb_build_object('m',-3,'day',5, 'cust','C07','seller','sp','prod1','VMX-DG60S','q1',1,'prod2','ABP-CBL50','q2',2,'pay_pct',0.20,'acct','Bank','meth','Bank Transfer','disc',0,'note','Credit sale - Overdue Invoice #2 (DEMO)','overdue',true),
    pg_catalog.jsonb_build_object('m',-3,'day',7, 'cust','C05','seller','sp','prod1','KLT-DG30S','q1',1,'prod2','ABP-ATS63','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',8,'mgr_app',true,'note','Hotel fleet repeat order (8% manager-approved discount)'),
    pg_catalog.jsonb_build_object('m',-3,'day',9, 'cust','C04','seller','gm','prod1','HYD-SP40','q1',3,'prod2','ABP-CBL50','q2',2,'pay_pct',1.00,'acct','Bank','meth','Cheque','disc',0,'note','Irrigation borehole pumps'),
    pg_catalog.jsonb_build_object('m',-3,'day',11,'cust','C08','seller','sm','prod1','SNV-SH30','q1',1,'prod2','ABP-ATS160','q2',1,'pay_pct',0.80,'acct','Bank','meth','Bank Transfer','disc',3,'note','Hospital microgrid solar-hybrid','wc2',true),
    pg_catalog.jsonb_build_object('m',-3,'day',13,'cust','C10','seller','gm','prod1','VMX-DG40S','q1',1,'prod2','ABP-FLTK','q2',4,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Crusher conveyor genset'),
    pg_catalog.jsonb_build_object('m',-3,'day',15,'cust','C12','seller','sp','prod1','HYD-CP30','q1',2,'prod2','ABP-OIL20','q2',2,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Greenhouse booster pumps'),
    pg_catalog.jsonb_build_object('m',-3,'day',17,'cust','C17','seller','sp','prod1','VMX-PG25','q1',1,'prod2','ABP-AVR10','q2',1,'pay_pct',1.00,'acct','Cash','meth','Mobile Money','disc',0,'note','Residential backup'),
    pg_catalog.jsonb_build_object('m',-3,'day',19,'cust','C19','seller','sp','prod1','VMX-PG55','q1',1,'prod2','ABP-FLTK','q2',2,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Shop backup petrol genset'),
    pg_catalog.jsonb_build_object('m',-3,'day',21,'cust','C06','seller','sm','prod1','VMX-DG20S','q1',1,'prod2','ABP-ATS63','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Warehouse night lighting genset'),
    pg_catalog.jsonb_build_object('m',-3,'day',23,'cust','C20','seller','sp','prod1','SNV-SH15','q1',1,'prod2','ABP-CBL50','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Bishoftu resort second unit'),
    pg_catalog.jsonb_build_object('m',-3,'day',25,'cust','C14','seller','sp','prod1','HYD-CP3P','q1',2,'prod2','ABP-OIL20','q2',2,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Concrete yard dewatering'),
    pg_catalog.jsonb_build_object('m',-3,'day',27,'cust','C15','seller','sp','prod1','ABP-ATS160','q1',1,'prod2','ABP-AVR10','q2',3,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Switchgear spare batch'),

    -- MONTH -2 (7 modest invoices deliberately yielding Net Loss against ~780k monthly OpEx!)
    pg_catalog.jsonb_build_object('m',-2,'day',5, 'cust','C16','seller','sp','prod1','VMX-PG25','q1',1,'prod2','ABP-FLTK','q2',2,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Seasonal slowdown small sale #1'),
    pg_catalog.jsonb_build_object('m',-2,'day',9, 'cust','C17','seller','sp','prod1','VMX-PG35','q1',1,'prod2','ABP-OIL20','q2',1,'pay_pct',1.00,'acct','Cash','meth','Mobile Money','disc',0,'note','Seasonal slowdown small sale #2'),
    pg_catalog.jsonb_build_object('m',-2,'day',12,'cust','C18','seller','sp','prod1','HYD-BP25','q1',1,'prod2','ABP-AVR10','q2',2,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Seasonal slowdown small sale #3'),
    pg_catalog.jsonb_build_object('m',-2,'day',15,'cust','C12','seller','sp','prod1','HYD-CP20','q1',1,'prod2','ABP-FLTK','q2',2,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Seasonal slowdown small sale #4'),
    pg_catalog.jsonb_build_object('m',-2,'day',19,'cust','C11','seller','sm','prod1','VMX-PG70E','q1',1,'prod2','ABP-CBL50','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',2,'note','Seasonal slowdown small sale #5'),
    pg_catalog.jsonb_build_object('m',-2,'day',22,'cust','C19','seller','sp','prod1','ABP-ATS63','q1',2,'prod2','ABP-OIL20','q2',3,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Seasonal slowdown small sale #6'),
    pg_catalog.jsonb_build_object('m',-2,'day',25,'cust','C06','seller','sm','prod1','SNV-DF60','q1',1,'prod2','ABP-AVR10','q2',2,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Seasonal slowdown small sale #7'),

    -- MONTH -1 (15 invoices: rebound month + 10% mgr-approved discount + 2nd credit note non-serialized)
    pg_catalog.jsonb_build_object('m',-1,'day',3, 'cust','C03','seller','gm','prod1','KLT-DG500C','q1',1,'prod2','ABP-ATS400','q2',1,'pay_pct',0.85,'acct','Bank','meth','Bank Transfer','disc',5,'note','Prime 500 kVA water pumping plant'),
    pg_catalog.jsonb_build_object('m',-1,'day',5, 'cust','C02','seller','sm','prod1','KLT-DG200C','q1',1,'prod2','ABP-ATS400','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',10,'mgr_app',true,'note','Strategic 200 kVA plant (10% manager-approved discount)'),
    pg_catalog.jsonb_build_object('m',-1,'day',7, 'cust','C09','seller','gm','prod1','VMX-DG100S','q1',1,'prod2','ABP-CBL50','q2',2,'pay_pct',0.75,'acct','Bank','meth','Cheque','disc',0,'note','Municipal well booster station'),
    pg_catalog.jsonb_build_object('m',-1,'day',9, 'cust','C05','seller','sp','prod1','VMX-DG40S','q1',1,'prod2','ABP-ATS63','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Hotel annex backup'),
    pg_catalog.jsonb_build_object('m',-1,'day',11,'cust','C04','seller','sm','prod1','HYD-SP60','q1',2,'prod2','ABP-CBL50','q2',2,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Awash deep-well pump set'),
    pg_catalog.jsonb_build_object('m',-1,'day',13,'cust','C13','seller','sm','prod1','SNV-SH30','q1',1,'prod2','ABP-ATS160','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',3,'note','Campus solar-hybrid lab'),
    pg_catalog.jsonb_build_object('m',-1,'day',15,'cust','C10','seller','sp','prod1','KLT-DG30S','q1',1,'prod2','ABP-OIL20','q2',3,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Crusher lighting genset'),
    pg_catalog.jsonb_build_object('m',-1,'day',16,'cust','C15','seller','sp','prod1','ABP-ATS160','q1',2,'prod2','ABP-CBL50','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Wrong ATS amperage ordered (Credit Note #2 non-serialized)','cn2',true),
    pg_catalog.jsonb_build_object('m',-1,'day',18,'cust','C20','seller','sp','prod1','SNV-SH15','q1',1,'prod2','ABP-FLTK','q2',2,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Resort final Solar-Hybrid 15kVA (triggers OOS!)'),
    pg_catalog.jsonb_build_object('m',-1,'day',20,'cust','C08','seller','gm','prod1','VMX-DG60S','q1',1,'prod2','ABP-ATS160','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Surgical wing power redundancy'),
    pg_catalog.jsonb_build_object('m',-1,'day',21,'cust','C01','seller','sm','prod1','HYD-CP40','q1',2,'prod2','ABP-FLTK','q2',4,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Agro irrigation 4-inch pump pair'),
    pg_catalog.jsonb_build_object('m',-1,'day',22,'cust','C06','seller','sp','prod1','VMX-DG20S','q1',2,'prod2','ABP-ATS63','q2',2,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',2,'note','Mill phase-2 units'),
    pg_catalog.jsonb_build_object('m',-1,'day',24,'cust','C14','seller','sp','prod1','HYD-SP40','q1',2,'prod2','ABP-AVR10','q2',2,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Plant water supply'),
    pg_catalog.jsonb_build_object('m',-1,'day',25,'cust','C19','seller','sp','prod1','VMX-PG55','q1',2,'prod2','ABP-OIL20','q2',2,'pay_pct',1.00,'acct','Cash','meth','Mobile Money','disc',0,'note','Retail kiosk backup units'),
    pg_catalog.jsonb_build_object('m',-1,'day',27,'cust','C12','seller','sp','prod1','SNV-SP4S','q1',2,'prod2','ABP-FLTK','q2',3,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Solar drip irrigation'),

    -- MONTH 0 (Current month up to v_today: 12 finalized invoices)
    pg_catalog.jsonb_build_object('m',0,'day',1, 'cust','C03','seller','gm','prod1','KLT-DG150S','q1',1,'prod2','ABP-ATS160','q2',1,'pay_pct',0.70,'acct','Bank','meth','Bank Transfer','disc',0,'note','Water authority pump house'),
    pg_catalog.jsonb_build_object('m',0,'day',2, 'cust','C02','seller','sm','prod1','VMX-DG100S','q1',1,'prod2','ABP-ATS160','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',3,'note','Textile weaving hall'),
    pg_catalog.jsonb_build_object('m',0,'day',3, 'cust','C09','seller','gm','prod1','SNV-SH30','q1',1,'prod2','ABP-CBL50','q2',2,'pay_pct',0.80,'acct','Bank','meth','Cheque','disc',0,'note','Municipal solar microgrid'),
    pg_catalog.jsonb_build_object('m',0,'day',4, 'cust','C04','seller','sm','prod1','HYD-CP40','q1',1,'prod2','ABP-FLTK','q2',3,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Awash 4-inch pump (triggers Low Stock!)'),
    pg_catalog.jsonb_build_object('m',0,'day',5, 'cust','C05','seller','sp','prod1','VMX-DG60S','q1',1,'prod2','ABP-ATS160','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Conference center standby'),
    pg_catalog.jsonb_build_object('m',0,'day',6, 'cust','C13','seller','sp','prod1','KLT-DG30S','q1',1,'prod2','ABP-ATS63','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','Institute workshop generator'),
    pg_catalog.jsonb_build_object('m',0,'day',7, 'cust','C10','seller','sp','prod1','VMX-DG40S','q1',1,'prod2','ABP-OIL20','q2',4,'pay_pct',0.60,'acct','Bank','meth','Bank Transfer','disc',0,'note','Quarry crusher unit'),
    pg_catalog.jsonb_build_object('m',0,'day',8, 'cust','C08','seller','sm','prod1','VMX-DG20S','q1',2,'prod2','ABP-ATS63','q2',2,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',2,'note','Clinic satellite generators'),
    pg_catalog.jsonb_build_object('m',0,'day',9, 'cust','C16','seller','sp','prod1','HYD-CP30','q1',2,'prod2','ABP-OIL20','q2',2,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Modjo farm centrifugal pumps'),
    pg_catalog.jsonb_build_object('m',0,'day',10,'cust','C18','seller','sp','prod1','SNV-DF60','q1',1,'prod2','ABP-AVR10','q2',2,'pay_pct',1.00,'acct','Bank','meth','Mobile Money','disc',0,'note','Sululta cold storage dual-fuel'),
    pg_catalog.jsonb_build_object('m',0,'day',11,'cust','C17','seller','sp','prod1','VMX-PG70E','q1',2,'prod2','ABP-FLTK','q2',2,'pay_pct',1.00,'acct','Cash','meth','Cash','disc',0,'note','Estate gatehouse backup'),
    pg_catalog.jsonb_build_object('m',0,'day',12,'cust','C14','seller','sp','prod1','ABP-ATS400','q1',2,'prod2','ABP-CBL50','q2',1,'pay_pct',1.00,'acct','Bank','meth','Bank Transfer','disc',0,'note','400A ATS upgrade (triggers Low Stock!)')
  );

  FOR v_sp IN SELECT * FROM pg_catalog.jsonb_array_elements(v_sale_plan)
  LOOP
    v_m := (v_sp ->> 'm')::integer;
    IF v_m = 0 THEN
      -- Clamp safely inside [v_m0_start, v_today] even if v_today is early in the month
      v_span_days := GREATEST(0, (v_today - v_m0_start));
      v_inv_date := v_m0_start + LEAST(v_span_days, (((v_sp ->> 'day')::integer - 1) % GREATEST(1, v_span_days + 1)));
    ELSIF COALESCE((v_sp ->> 'w_exp30')::boolean, false) THEN
      v_inv_date := v_warranty_exp30_date;
    ELSIF COALESCE((v_sp ->> 'w_exp60')::boolean, false) THEN
      v_inv_date := v_warranty_exp60_date;
    ELSE
      v_m_start := (pg_catalog.date_trunc('month', v_today) + pg_catalog.make_interval(months => v_m))::date;
      v_inv_date := v_m_start + ((v_sp ->> 'day')::integer - 1);
    END IF;

    PERFORM pg_catalog.set_config('app.demo_business_date', v_inv_date::text, true);

    IF (v_sp ->> 'seller') = 'gm' THEN
      v_seller_uid := v_uid_gm; v_seller_email := 'gm.demo@sunvolt-demo.invalid';
    ELSIF (v_sp ->> 'seller') = 'sm' THEN
      v_seller_uid := v_uid_smgr; v_seller_email := 'salesmgr.demo@sunvolt-demo.invalid';
    ELSE
      v_seller_uid := v_uid_sales; v_seller_email := 'sales.demo@sunvolt-demo.invalid';
    END IF;

    v_cust_id := (v_custs ->> (v_sp ->> 'cust'))::uuid;
    v_items_json := '[]'::jsonb;

    -- Build item 1
    SELECT * INTO v_prod_rec FROM public.products WHERE id = (v_prods ->> (v_sp ->> 'prod1'))::uuid;
    v_qty := (v_sp ->> 'q1')::integer;
    IF v_prod_rec.is_serialized THEN
      SELECT ARRAY(
        SELECT serial_no FROM public.serial_numbers
        WHERE product_id = v_prod_rec.id AND status = 'in_stock'
        ORDER BY serial_no ASC LIMIT v_qty
      ) INTO v_serials;
      IF COALESCE(pg_catalog.array_length(v_serials, 1), 0) < v_qty THEN
        RAISE EXCEPTION 'DEMO_SEED_STOCK_SHORTFALL: Need % units of % on %, found %.', v_qty, v_prod_rec.model_number, v_inv_date, COALESCE(pg_catalog.array_length(v_serials, 1), 0);
      END IF;
      v_items_json := v_items_json || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'productId', v_prod_rec.id,
          'quantity', v_qty,
          'unitPriceEtb', v_prod_rec.selling_price_etb,
          'serialNumbers', pg_catalog.to_jsonb(v_serials),
          'warrantyMonths', CASE WHEN COALESCE((v_sp ->> 'w_exp30')::boolean, false) OR COALESCE((v_sp ->> 'w_exp60')::boolean, false) THEN 5 ELSE v_prod_rec.default_warranty_months END
        )
      );
    ELSE
      v_items_json := v_items_json || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('productId', v_prod_rec.id, 'quantity', v_qty, 'unitPriceEtb', v_prod_rec.selling_price_etb, 'serialNumbers', '[]'::jsonb)
      );
    END IF;

    -- Build item 2
    SELECT * INTO v_prod_rec FROM public.products WHERE id = (v_prods ->> (v_sp ->> 'prod2'))::uuid;
    v_qty := (v_sp ->> 'q2')::integer;
    IF v_prod_rec.is_serialized THEN
      SELECT ARRAY(
        SELECT serial_no FROM public.serial_numbers
        WHERE product_id = v_prod_rec.id AND status = 'in_stock'
        ORDER BY serial_no ASC LIMIT v_qty
      ) INTO v_serials;
      v_items_json := v_items_json || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('productId', v_prod_rec.id, 'quantity', v_qty, 'unitPriceEtb', v_prod_rec.selling_price_etb, 'serialNumbers', pg_catalog.to_jsonb(v_serials))
      );
    ELSE
      v_items_json := v_items_json || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('productId', v_prod_rec.id, 'quantity', v_qty, 'unitPriceEtb', v_prod_rec.selling_price_etb, 'serialNumbers', '[]'::jsonb)
      );
    END IF;

    -- Impersonate seller to save draft
    PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_seller_uid::text, 'email', v_seller_email, 'aal', 'aal2')::text, true);
    SET LOCAL ROLE authenticated;

    v_sale_res := public.save_sale_draft(
      'Invoice', v_cust_id, v_items_json, true, (v_sp ->> 'disc')::numeric,
      v_seller_uid, 'HQ', v_sp ->> 'note', false, NULL, NULL
    );
    v_sale_id := (v_sale_res ->> 'id')::uuid;

    -- Tag legacy_id / is_test_data WHILE status = 'draft' (before finalize_invoice locks it!)
    v_inv_counter := v_inv_counter + 1;
    RESET ROLE;
    UPDATE public.sales
    SET legacy_id = pg_catalog.format('DEMO-INV-%s', lpad(v_inv_counter::text, 3, '0')),
        is_test_data = true
    WHERE id = v_sale_id;

    -- Manager discount approval if required
    IF COALESCE((v_sp ->> 'mgr_app')::boolean, false) THEN
      PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_smgr::text, 'email', 'salesmgr.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
      SET LOCAL ROLE authenticated;
      PERFORM public.approve_sale_discount(v_sale_id);
    END IF;

    -- Finalize invoice
    PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_seller_uid::text, 'email', v_seller_email, 'aal', 'aal2')::text, true);
    SET LOCAL ROLE authenticated;
    v_pay_pct := (v_sp ->> 'pay_pct')::numeric;
    v_pay_amt := ROUND((v_sale_res ->> 'total_amount_etb')::numeric * v_pay_pct, 2);
    v_acct := v_sp ->> 'acct';
    v_meth := v_sp ->> 'meth';

    v_fin_res := public.finalize_invoice(v_sale_id, v_pay_amt, v_acct, v_meth, 'INIT-PAY-' || v_inv_counter);

    -- Subsequent AR settlement payment 10 days later on partial-paid historical invoices (unless overdue)
    IF v_pay_pct > 0 AND v_pay_pct < 1.00 AND NOT COALESCE((v_sp ->> 'overdue')::boolean, false) AND v_m < 0 THEN
      PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_acct::text, 'email', 'finance.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
      SET LOCAL ROLE authenticated;
      PERFORM public.record_sale_payment_server(
        v_sale_id,
        ROUND((v_sale_res ->> 'total_amount_etb')::numeric - v_pay_amt, 2),
        'Bank', 'Bank Transfer', 'SETTLE-INV-' || v_inv_counter,
        LEAST(v_today, (v_inv_date + 10))
      );
    END IF;

    -- Capture special invoice handles for CNs, warranty claims, services & DNs
    IF COALESCE((v_sp ->> 'cn1')::boolean, false) THEN v_cn1_sale_id := v_sale_id; END IF;
    IF COALESCE((v_sp ->> 'cn2')::boolean, false) THEN v_cn2_sale_id := v_sale_id; END IF;
    IF COALESCE((v_sp ->> 'wc1')::boolean, false) THEN
      SELECT id INTO v_claim1_sn_id FROM public.serial_numbers WHERE sold_sale_id = v_sale_id LIMIT 1;
    END IF;
    IF COALESCE((v_sp ->> 'wc2')::boolean, false) THEN
      SELECT id INTO v_claim2_sn_id FROM public.serial_numbers WHERE sold_sale_id = v_sale_id LIMIT 1;
    END IF;
    IF COALESCE((v_sp ->> 'w_exp30')::boolean, false) THEN
      SELECT id INTO v_w30_sn_id FROM public.serial_numbers WHERE sold_sale_id = v_sale_id LIMIT 1;
    END IF;
    IF COALESCE((v_sp ->> 'w_exp60')::boolean, false) THEN
      SELECT id INTO v_w60_sn_id FROM public.serial_numbers WHERE sold_sale_id = v_sale_id LIMIT 1;
    END IF;

    -- Issue 12 Delivery Notes across months (-4..-0) incl. partial deliveries
    IF v_dn_counter < 12 AND v_m >= -4 AND NOT COALESCE((v_sp ->> 'cn1')::boolean, false) AND NOT COALESCE((v_sp ->> 'cn2')::boolean, false) THEN
      v_dn_counter := v_dn_counter + 1;
      PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_whmgr::text, 'email', 'whmgr.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
      SET LOCAL ROLE authenticated;

      SELECT * INTO v_sale_line FROM public.sale_lines WHERE sale_id = v_sale_id ORDER BY id ASC LIMIT 1;
      SELECT * INTO v_prod_rec FROM public.products WHERE id = v_sale_line.product_id;

      IF v_prod_rec.is_serialized THEN
        IF v_sale_line.quantity >= 2 AND (v_dn_counter % 3 = 0) THEN
          -- Partial delivery note (deliver 1st serial only)
          v_dn_items := pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('saleLineId', v_sale_line.id, 'serialNumbers', pg_catalog.jsonb_build_array(v_sale_line.serial_numbers ->> 0))
          );
        ELSE
          v_dn_items := pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('saleLineId', v_sale_line.id, 'serialNumbers', v_sale_line.serial_numbers)
          );
        END IF;
      ELSE
        v_dn_items := pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('saleLineId', v_sale_line.id, 'quantity', GREATEST(1, v_sale_line.quantity - (CASE WHEN v_dn_counter = 11 THEN 1 ELSE 0 END)))
        );
      END IF;

      v_dn_res := public.create_delivery_note_server(
        v_sale_id, v_dn_items, 'Kaliti Main Hub',
        pg_catalog.format('ET-3-A%s0%s', v_dn_counter, v_dn_counter),
        CASE WHEN v_dn_counter % 2 = 0 THEN 'Tadesse Bekele' ELSE 'Getu Alemayehu' END,
        '', 'Gate pass generated during demo evaluation'
      );

      IF v_dn_counter <= 10 THEN
        PERFORM public.dispatch_delivery_note_server((v_dn_res ->> 'id')::uuid, NULL, NULL);
      END IF;
      IF v_dn_counter <= 8 THEN
        PERFORM pg_catalog.set_config('app.demo_business_date', LEAST(v_today, v_inv_date + 1)::text, true);
        PERFORM public.confirm_delivery_note_server(
          (v_dn_res ->> 'id')::uuid,
          'Site Engineer Receiver',
          '+251911009900',
          'Delivered and signed off in good order'
        );
      END IF;
    END IF;
  END LOOP;

  -- Issue 2 Credit Notes with Restock (CN-1 serialized -> 'returned', CN-2 non-serialized)
  PERFORM pg_catalog.set_config('app.demo_business_date', (v_m4_start + 18)::text, true);
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_smgr::text, 'email', 'salesmgr.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  SET LOCAL ROLE authenticated;
  PERFORM public.issue_credit_note(v_cn1_sale_id, 'Customer upgraded project capacity from 20 kVA to 40 kVA — full restock', 'Bank', true);

  PERFORM pg_catalog.set_config('app.demo_business_date', (v_m1_start + 19)::text, true);
  PERFORM public.issue_credit_note(v_cn2_sale_id, 'Returned 160A ATS & cable batch for wrong phase rating — restocked', 'Bank', true);

  -- 1 Rejected Discount Draft (by salesperson with 12% discount -> rejected/cancelled + audit log)
  PERFORM pg_catalog.set_config('app.demo_business_date', (v_m1_start + 14)::text, true);
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_sales::text, 'email', 'sales.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  SET LOCAL ROLE authenticated;
  v_sale_res := public.save_sale_draft(
    'Invoice', (v_custs ->> 'C15')::uuid,
    pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object('productId', (v_prods ->> 'VMX-DG40S')::uuid, 'quantity', 1)),
    true, 12.00, v_uid_sales, 'HQ', 'Requested 12% discount below margin policy floor', false, NULL, NULL
  );
  RESET ROLE;
  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  UPDATE public.sales
  SET status = 'cancelled',
      legacy_id = 'DEMO-DISC-REJECTED',
      is_test_data = true,
      notes = 'Rejected by Sales Manager: 12% discount violates minimum 15% gross margin threshold'
  WHERE id = (v_sale_res ->> 'id')::uuid;
  PERFORM public._write_audit_internal(
    v_uid_smgr, 'salesmgr.demo@sunvolt-demo.invalid', 'sales_manager',
    'SALE_DISCOUNT_REJECTED', 'sale', (v_sale_res ->> 'id')::text,
    'Rejected 12% discount request on draft quotation (exceeds margin policy)',
    pg_catalog.jsonb_build_object('discount_percent', 12.00, 'reason', 'Below margin floor')
  );

  -- ==========================================================================
  -- 8. Warranty Claims (2: 1 Resolved Replaced, 1 Under Review) + 3 Service
  --    Records (with Spare Parts + Matching COGS 5100/1400 JEs) & Maint Due
  -- ==========================================================================
  PERFORM pg_catalog.set_config('app.demo_business_date', (v_m2_start + 10)::text, true);
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_smgr::text, 'email', 'salesmgr.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  SET LOCAL ROLE authenticated;

  -- Claim 1: 40 kVA AVR voltage spike failure -> Replaced under warranty
  v_claim1_id := (public.create_warranty_claim_server(v_claim1_sn_id, 'Alternator rotor insulation fault under warranty load test', 12500.00) ->> 'id')::uuid;
  PERFORM public.decide_warranty_claim_server(v_claim1_id, 'approved', 'Confirmed manufacturing coil defect; full unit swap approved', 12500.00);

  SELECT id INTO v_rep_sn_id FROM public.serial_numbers
  WHERE product_id = (v_prods ->> 'VMX-DG40S')::uuid AND status = 'in_stock'
  ORDER BY serial_no ASC LIMIT 1;

  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  v_inv_before := (public.get_inventory_valuation_report_server(NULL) ->> 'subledger_total_etb')::numeric;

  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_smgr::text, 'email', 'salesmgr.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  PERFORM public.resolve_warranty_claim_server(v_claim1_id, 'replaced', 'Swapped defective unit and carried over remaining warranty coverage', v_rep_sn_id, 12500.00);

  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  v_inv_after := (public.get_inventory_valuation_report_server(NULL) ->> 'subledger_total_etb')::numeric;
  v_inv_delta := ROUND(v_inv_before - v_inv_after, 2);
  IF v_inv_delta > 0 THEN
    PERFORM public.post_manual_journal_entry_server(
      (v_m2_start + 10),
      'Warranty replacement inventory issue (40 kVA unit swap, Claim #1)',
      pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('accountCode', '5100', 'debitEtb', v_inv_delta, 'creditEtb', 0),
        pg_catalog.jsonb_build_object('accountCode', '1400', 'debitEtb', 0,           'creditEtb', v_inv_delta)
      ),
      'manual_journal',
      true
    );
  END IF;

  -- Claim 2: Hybrid controller fault -> Under Review (open)
  PERFORM pg_catalog.set_config('app.demo_business_date', v_today::text, true);
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_smgr::text, 'email', 'salesmgr.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  v_claim2_id := (public.create_warranty_claim_server(v_claim2_sn_id, 'MPPT hybrid inverter sync alarm intermittently trips at peak solar', 4500.00) ->> 'id')::uuid;
  PERFORM public.decide_warranty_claim_server(v_claim2_id, 'under_review', 'Field diagnostic log collected; awaiting controller firmware bench check', 4500.00);

  -- 3 Service Records with Spare Parts Consumed (+ balancing 5100/1400 JEs!)
  SELECT id INTO v_svc1_sn_id FROM public.serial_numbers WHERE status = 'sold' AND id <> v_claim1_sn_id ORDER BY created_at ASC LIMIT 1;
  SELECT id INTO v_svc2_sn_id FROM public.serial_numbers WHERE status = 'sold' AND id NOT IN (v_claim1_sn_id, v_svc1_sn_id) ORDER BY created_at ASC OFFSET 3 LIMIT 1;
  SELECT id INTO v_svc3_sn_id FROM public.serial_numbers WHERE status = 'sold' AND id NOT IN (v_claim1_sn_id, v_svc1_sn_id, v_svc2_sn_id) ORDER BY created_at ASC OFFSET 6 LIMIT 1;

  -- Service 1 (Month -2)
  PERFORM pg_catalog.set_config('app.demo_business_date', (v_m2_start + 14)::text, true);
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_super::text, 'email', 'owner.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  v_inv_before := (public.get_inventory_valuation_report_server(NULL) ->> 'subledger_total_etb')::numeric;
  PERFORM public.record_service_server(
    v_svc1_sn_id, 'scheduled_pm', (v_m2_start + 14), 260, v_uid_whemp, 'Tigist Haile (Demo WH Staff)',
    '250-hour scheduled preventive maintenance: oil & diesel filters replaced',
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('productId', (v_prods ->> 'ABP-FLTK')::uuid,  'quantity', 1, 'warehouseId', v_wh_kaliti),
      pg_catalog.jsonb_build_object('productId', (v_prods ->> 'ABP-OIL20')::uuid, 'quantity', 1, 'warehouseId', v_wh_kaliti)
    ),
    2500, false, NULL, 0, false, NULL
  );
  v_inv_after := (public.get_inventory_valuation_report_server(NULL) ->> 'subledger_total_etb')::numeric;
  v_inv_delta := ROUND(v_inv_before - v_inv_after, 2);
  IF v_inv_delta > 0 THEN
    PERFORM public.post_manual_journal_entry_server(
      (v_m2_start + 14), 'Spare parts consumed on Service #1 (250h PM)',
      pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('accountCode', '5100', 'debitEtb', v_inv_delta, 'creditEtb', 0),
        pg_catalog.jsonb_build_object('accountCode', '1400', 'debitEtb', 0,           'creditEtb', v_inv_delta)
      ), 'manual_journal', true
    );
  END IF;

  -- Service 2 (Month -1)
  PERFORM pg_catalog.set_config('app.demo_business_date', (v_m1_start + 16)::text, true);
  v_inv_before := (public.get_inventory_valuation_report_server(NULL) ->> 'subledger_total_etb')::numeric;
  PERFORM public.record_service_server(
    v_svc2_sn_id, 'repair', (v_m1_start + 16), 510, v_uid_whmgr, 'Yonas Bekele (Demo WH Mgr)',
    'Voltage stabilization repair: replaced brushless AVR module & oil service',
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('productId', (v_prods ->> 'ABP-AVR10')::uuid, 'quantity', 1, 'warehouseId', v_wh_kaliti),
      pg_catalog.jsonb_build_object('productId', (v_prods ->> 'ABP-OIL20')::uuid, 'quantity', 1, 'warehouseId', v_wh_kaliti)
    ),
    4200, false, NULL, 0, false, NULL
  );
  v_inv_after := (public.get_inventory_valuation_report_server(NULL) ->> 'subledger_total_etb')::numeric;
  v_inv_delta := ROUND(v_inv_before - v_inv_after, 2);
  IF v_inv_delta > 0 THEN
    PERFORM public.post_manual_journal_entry_server(
      (v_m1_start + 16), 'Spare parts consumed on Service #2 (AVR repair)',
      pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('accountCode', '5100', 'debitEtb', v_inv_delta, 'creditEtb', 0),
        pg_catalog.jsonb_build_object('accountCode', '1400', 'debitEtb', 0,           'creditEtb', v_inv_delta)
      ), 'manual_journal', true
    );
  END IF;

  -- Service 3 (Month 0, warranty repair covered by claim #1)
  PERFORM pg_catalog.set_config('app.demo_business_date', v_today::text, true);
  v_inv_before := (public.get_inventory_valuation_report_server(NULL) ->> 'subledger_total_etb')::numeric;
  PERFORM public.record_service_server(
    v_svc3_sn_id, 'commissioning', v_today, 12, v_uid_whemp, 'Tigist Haile (Demo WH Staff)',
    'On-site load bank commissioning & initial filter inspection',
    pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('productId', (v_prods ->> 'ABP-FLTK')::uuid, 'quantity', 1, 'warehouseId', v_wh_kaliti)
    ),
    1800, true, v_claim1_id, 0, false, NULL
  );
  v_inv_after := (public.get_inventory_valuation_report_server(NULL) ->> 'subledger_total_etb')::numeric;
  v_inv_delta := ROUND(v_inv_before - v_inv_after, 2);
  IF v_inv_delta > 0 THEN
    PERFORM public.post_manual_journal_entry_server(
      v_today, 'Spare parts consumed on Service #3 (Commissioning)',
      pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('accountCode', '5100', 'debitEtb', v_inv_delta, 'creditEtb', 0),
        pg_catalog.jsonb_build_object('accountCode', '1400', 'debitEtb', 0,           'creditEtb', v_inv_delta)
      ), 'manual_journal', true
    );
  END IF;

  -- Flag 3 sold units as Maintenance Due within next 14 days (for Service Queue alert)
  RESET ROLE;
  UPDATE public.serial_numbers
  SET next_service_date = (v_today + 7),
      running_hours = GREATEST(running_hours, 245)
  WHERE id IN (v_w30_sn_id, v_w60_sn_id, v_svc1_sn_id);

  UPDATE public.warranty_claims SET is_test_data = true;
  UPDATE public.service_records SET is_test_data = true;

  -- ==========================================================================
  -- 9. 10 Open Quotations at CURRENT_DATE (with 3 Reserved Serials &
  --    1 Pending Manager Discount Approval > 5%)
  -- ==========================================================================
  PERFORM pg_catalog.set_config('app.demo_business_date', v_today::text, true);
  FOR v_q_idx IN 1..10
  LOOP
    v_cust_id := (v_custs ->> ('C' || lpad(((v_q_idx % 10) + 1)::text, 2, '0')))::uuid;
    IF v_q_idx <= 5 THEN
      v_seller_uid := v_uid_sales; v_seller_email := 'sales.demo@sunvolt-demo.invalid';
    ELSIF v_q_idx <= 8 THEN
      v_seller_uid := v_uid_smgr; v_seller_email := 'salesmgr.demo@sunvolt-demo.invalid';
    ELSE
      v_seller_uid := v_uid_gm; v_seller_email := 'gm.demo@sunvolt-demo.invalid';
    END IF;

    v_wh_code := CASE
      WHEN v_q_idx IN (1, 4, 7) THEN 'VMX-DG20S'
      WHEN v_q_idx IN (2, 5, 8) THEN 'HYD-SP40'
      WHEN v_q_idx IN (3, 6)    THEN 'VMX-PG55'
      WHEN v_q_idx = 9          THEN 'ABP-CBL50'
      ELSE 'ABP-ATS63'
    END;

    SELECT * INTO v_prod_rec FROM public.products WHERE id = (v_prods ->> v_wh_code)::uuid;
    v_q_serials := '{}'::text[];
    IF v_prod_rec.is_serialized AND v_q_idx <= 3 THEN
      SELECT ARRAY(
        SELECT serial_no FROM public.serial_numbers
        WHERE product_id = v_prod_rec.id AND status = 'in_stock'
        ORDER BY serial_no DESC LIMIT 1
      ) INTO v_q_serials;
    END IF;

    PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_seller_uid::text, 'email', v_seller_email, 'aal', 'aal2')::text, true);
    SET LOCAL ROLE authenticated;

    v_sale_res := public.save_sale_draft(
      'Quotation',
      v_cust_id,
      pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'productId', v_prod_rec.id,
          'quantity', 1,
          'unitPriceEtb', v_prod_rec.selling_price_etb,
          'serialNumbers', pg_catalog.to_jsonb(v_q_serials)
        )
      ),
      true,
      CASE WHEN v_q_idx = 1 THEN 7.50 ELSE 0 END, -- Quotation #1 has unapproved 7.5% discount awaiting manager approval!
      v_seller_uid,
      'HQ',
      CASE WHEN v_q_idx <= 3 THEN 'Open quotation with 48h serial reservation' ELSE 'Open commercial quotation' END,
      (v_q_idx <= 3 AND pg_catalog.array_length(v_q_serials, 1) = 1),
      NULL,
      NULL
    );

    RESET ROLE;
    UPDATE public.sales
    SET legacy_id = pg_catalog.format('DEMO-QUO-%s', lpad(v_q_idx::text, 3, '0')),
        is_test_data = true
    WHERE id = (v_sale_res ->> 'id')::uuid;
  END LOOP;

  -- ==========================================================================
  -- 10. Monthly Expenses Across All 8 Categories x 6 Months
  --     (Calibrated so Month -2 is Net Loss and other 5 months are profitable!)
  -- ==========================================================================
  PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_acct::text, 'email', 'finance.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
  SET LOCAL ROLE authenticated;

  v_exp_rows := $JSON$[
    {"cat":"Warehouse Rent",        "desc":"Kaliti, Bole & Adama facility leases",     "amt":185000, "vat":0,     "acct":"Bank", "meth":"Bank Transfer", "coa":"6100"},
    {"cat":"Staff Salaries",        "desc":"Monthly payroll for 7 staff & technicians",  "amt":310000, "vat":0,     "acct":"Bank", "meth":"Bank Transfer", "coa":"6200"},
    {"cat":"Customs & Clearing",    "desc":"Port brokerage & documentation retainers",   "amt":65000,  "vat":9750,  "acct":"Bank", "meth":"Cheque",        "coa":"6000"},
    {"cat":"Fuel & Logistics",      "desc":"Delivery truck diesel & inter-branch haul",  "amt":72000,  "vat":10800, "acct":"Cash", "meth":"Cash",          "coa":"6000"},
    {"cat":"Equipment Maintenance", "desc":"Yard crane & workshop test-bench upkeep",    "amt":48000,  "vat":7200,  "acct":"Cash", "meth":"Cash",          "coa":"6000"},
    {"cat":"Utilities",             "desc":"3-phase electricity, water & fiber internet","amt":34000,  "vat":5100,  "acct":"Bank", "meth":"Mobile Money",  "coa":"6100"},
    {"cat":"Marketing",             "desc":"Trade expo booth & B2B industrial catalogs", "amt":42000,  "vat":6300,  "acct":"Bank", "meth":"Bank Transfer", "coa":"6000"},
    {"cat":"Other",                 "desc":"Security guard services & stationery",       "amt":28000,  "vat":0,     "acct":"Cash", "meth":"Cash",          "coa":"6000"}
  ]$JSON$::jsonb;

  FOR v_m IN -5..0
  LOOP
    IF v_m = 0 THEN
      v_d := v_today;
    ELSE
      v_d := ((pg_catalog.date_trunc('month', v_today) + pg_catalog.make_interval(months => v_m))::date + 20);
    END IF;
    PERFORM pg_catalog.set_config('app.demo_business_date', v_d::text, true);

    v_i := 0;
    FOR v_er IN SELECT * FROM pg_catalog.jsonb_array_elements(v_exp_rows)
    LOOP
      v_i := v_i + 1;
      v_exp_amt := (v_er ->> 'amt')::numeric;
      v_exp_vat := (v_er ->> 'vat')::numeric;
      -- Slightly higher Month -2 marketing/maintenance push to guarantee clean negative profit month
      IF v_m = -2 AND (v_er ->> 'cat') IN ('Marketing', 'Equipment Maintenance') THEN
        v_exp_amt := v_exp_amt * 1.45;
        v_exp_vat := ROUND(v_exp_amt * 0.15, 2);
      END IF;

      v_po_res := public.create_expense_server(
        v_er ->> 'cat',
        pg_catalog.format('%s (%s)', v_er ->> 'desc', pg_catalog.to_char(v_d, 'Mon YYYY')),
        v_exp_amt,
        v_er ->> 'meth',
        v_er ->> 'acct',
        pg_catalog.format('EXP-%s-%s', pg_catalog.to_char(v_d, 'YYYYMM'), v_i),
        v_d,
        v_er ->> 'coa',
        v_exp_vat
      );

      RESET ROLE;
      UPDATE public.expenses
      SET legacy_id = pg_catalog.format('DEMO-EXP-M%s-%s', v_m + 6, v_i)
      WHERE id = (v_po_res ->> 'id')::uuid;
      PERFORM pg_catalog.set_config('request.jwt.claims', pg_catalog.json_build_object('sub', v_uid_acct::text, 'email', 'finance.demo@sunvolt-demo.invalid', 'aal', 'aal2')::text, true);
      SET LOCAL ROLE authenticated;
    END LOOP;
  END LOOP;

  RESET ROLE;

  -- Tag any remaining demo rows missing legacy_id / is_test_data cleanly
  UPDATE public.payments SET legacy_id = 'DEMO-PAY-' || id::text WHERE legacy_id IS NULL;
  UPDATE public.cash_bank_ledger SET legacy_id = 'DEMO-CB-' || id::text WHERE legacy_id IS NULL;
  UPDATE public.serial_numbers SET legacy_id = 'DEMO-SN-' || serial_no WHERE legacy_id IS NULL;
  UPDATE public.stock_movements SET legacy_id = 'DEMO-SM-' || id::text WHERE legacy_id IS NULL;
  UPDATE public.journal_entries SET is_test_data = true WHERE is_test_data = false;

  -- Print one-time generated credentials notice
  RAISE NOTICE E'\n====================================================================\nBEU ERP DEMO STAFF CREDENTIALS (GENERATED ONCE - CHANGE ON SIGN-IN)\n====================================================================\n  Role                 | Email                                | One-Time Password\n  ---------------------+--------------------------------------+----------------------\n%====================================================================', v_cred_report;
END;
$$;

-- ----------------------------------------------------------------------------
-- 5. Restore Native Table Defaults & Clear Demo Session Date
-- ----------------------------------------------------------------------------
DO $$
BEGIN
  IF pg_catalog.current_setting('app.demo_already_seeded', true) <> 'true' THEN
    ALTER TABLE public.purchase_orders ALTER COLUMN created_at SET DEFAULT now();
    ALTER TABLE public.sales ALTER COLUMN created_at SET DEFAULT now();
    ALTER TABLE public.payments ALTER COLUMN created_at SET DEFAULT now();
    ALTER TABLE public.cash_bank_ledger ALTER COLUMN created_at SET DEFAULT now();
    ALTER TABLE public.stock_movements ALTER COLUMN created_at SET DEFAULT now();
    ALTER TABLE public.serial_numbers ALTER COLUMN created_at SET DEFAULT now();
    ALTER TABLE public.delivery_notes ALTER COLUMN created_at SET DEFAULT now();
    ALTER TABLE public.warranties ALTER COLUMN created_at SET DEFAULT now();
    ALTER TABLE public.warranty_claims ALTER COLUMN created_at SET DEFAULT now();
    ALTER TABLE public.audit_log ALTER COLUMN created_at SET DEFAULT now();
    PERFORM public.refresh_stock_summary_mv();
  END IF;
END;
$$;

SELECT pg_catalog.set_config('app.demo_business_date', '', false);

-- ----------------------------------------------------------------------------
-- 6. Strict End-to-End Validation & Printed Report (Fails Loudly on Error)
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_tb jsonb;
  v_bs jsonb;
  v_pl_year jsonb;
  v_pl_month jsonb;
  v_inv_val jsonb;
  v_recon jsonb;
  v_dash_m jsonb;
  v_dash_y jsonb;
  v_audit_ok boolean;
  v_audit_rows bigint;
  v_audit_detail text;

  v_neg_stock integer;
  v_orphan_sold integer;
  v_low_stock integer;
  v_oos integer;
  v_loss_months integer;

  v_cnt_prod integer;
  v_cnt_sup integer;
  v_cnt_cust integer;
  v_cnt_po integer;
  v_cnt_inv integer;
  v_cnt_quo integer;
  v_cnt_cn integer;
  v_cnt_dn integer;
  v_cnt_wc integer;
  v_cnt_svc integer;
  v_cnt_exp integer;
  v_cnt_je integer;
  v_cnt_sn integer;
  v_cnt_lc integer;
  v_cnt_staff integer;
  v_dash_net_m numeric(14,2);
  v_pl_net_m numeric(14,2);
  v_dash_cash numeric(14,2);
  v_gl_cash numeric(14,2);
BEGIN
  RESET ROLE;
  PERFORM pg_catalog.set_config('app.demo_business_date', '', true);

  v_tb := public.get_trial_balance_report_server(CURRENT_DATE, NULL);
  IF NOT COALESCE((v_tb ->> 'is_balanced')::boolean, false) THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Trial balance out of balance! Debit=%, Credit=%, Diff=%',
      v_tb ->> 'total_debit_etb', v_tb ->> 'total_credit_etb', v_tb ->> 'difference_etb';
  END IF;

  v_bs := public.get_balance_sheet_report_server(CURRENT_DATE);
  IF NOT COALESCE((v_bs ->> 'is_balanced')::boolean, false) THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Balance sheet not balanced! Assets=%, L+E=%',
      v_bs ->> 'total_assets_etb', v_bs ->> 'total_liabilities_and_equity_etb';
  END IF;

  v_inv_val := public.get_inventory_valuation_report_server(CURRENT_DATE);
  IF COALESCE((v_inv_val ->> 'has_variance')::boolean, true) THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Inventory valuation variance! GL=%, Subledger=%, Var=%',
      v_inv_val ->> 'gl_inventory_etb', v_inv_val ->> 'subledger_total_etb', v_inv_val ->> 'variance_etb';
  END IF;

  v_recon := public.get_accounting_reconciliation_server();
  IF NOT COALESCE((v_recon ->> 'is_reconciled')::boolean, false) THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Accounting reconciliation reported variance: %', v_recon::text;
  END IF;

  SELECT is_valid, total_rows, detail
  INTO v_audit_ok, v_audit_rows, v_audit_detail
  FROM public.verify_audit_chain()
  LIMIT 1;
  IF NOT COALESCE(v_audit_ok, false) THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Audit hash chain broken: %', v_audit_detail;
  END IF;

  -- Dashboard KPIs vs Journal P&L / GL Cash parity
  v_dash_m := public.get_owner_dashboard_server('month');
  v_dash_y := public.get_owner_dashboard_server('year');
  v_pl_month := public.get_profit_and_loss_report_server(pg_catalog.date_trunc('month', CURRENT_DATE)::date, CURRENT_DATE);
  v_pl_year := public.get_profit_and_loss_report_server(pg_catalog.date_trunc('year', CURRENT_DATE)::date, CURRENT_DATE);

  v_dash_net_m := COALESCE((v_dash_m -> 'kpis' -> 'net_profit' ->> 'value_etb')::numeric, -999999);
  v_pl_net_m := COALESCE((v_pl_month ->> 'net_profit_etb')::numeric, 999999);
  IF ABS(v_dash_net_m - v_pl_net_m) > 0.05 THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Dashboard MTD net profit (%) != P&L report (%)', v_dash_net_m, v_pl_net_m;
  END IF;

  IF ABS(
    COALESCE((v_dash_y -> 'kpis' -> 'net_profit' ->> 'value_etb')::numeric, 0)
    - COALESCE((v_pl_year ->> 'net_profit_etb')::numeric, 0)
  ) > 0.05 THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Dashboard YTD net profit != YTD P&L report';
  END IF;

  v_dash_cash := COALESCE((v_dash_m -> 'kpis' -> 'cash_bank_balance' ->> 'value_etb')::numeric, -1);
  SELECT COALESCE(ROUND(SUM(jl.debit_etb - jl.credit_etb), 2), 0)
  INTO v_gl_cash
  FROM public.journal_lines jl
  WHERE jl.account_code IN ('1010', '1020');
  IF ABS(v_dash_cash - v_gl_cash) > 0.05 THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Dashboard Cash&Bank (%) != GL 1010+1020 (%)', v_dash_cash, v_gl_cash;
  END IF;

  -- Check negative stock & sold serial integrity
  SELECT count(*)::integer INTO v_neg_stock
  FROM public.stock_balance_by_warehouse
  WHERE on_hand < 0 OR available < 0;
  IF v_neg_stock > 0 THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Found % negative warehouse stock balance row(s).', v_neg_stock;
  END IF;

  SELECT count(*)::integer INTO v_orphan_sold
  FROM public.serial_numbers sn
  LEFT JOIN public.sales s ON s.id = sn.sold_sale_id
  WHERE sn.status = 'sold'
    AND (s.id IS NULL OR s.doc_type <> 'Invoice' OR s.status <> 'finalized');
  IF v_orphan_sold > 0 THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Found % sold serial(s) without a finalized invoice.', v_orphan_sold;
  END IF;

  -- Check stock alert counts & negative-profit month
  SELECT
    count(*) FILTER (WHERE COALESCE(pss.quantity_on_hand, 0) > 0 AND COALESCE(pss.quantity_available, 0) <= p.min_stock_level)::integer,
    count(*) FILTER (WHERE COALESCE(pss.quantity_on_hand, 0) <= 0)::integer
  INTO v_low_stock, v_oos
  FROM public.products p
  LEFT JOIN public.product_stock_summary pss ON pss.product_id = p.id;

  IF v_low_stock < 3 OR v_oos < 1 THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Expected >= 3 low-stock (%) and >= 1 out-of-stock (%) products.', v_low_stock, v_oos;
  END IF;

  WITH monthly_pl AS (
    SELECT
      pg_catalog.date_trunc('month', je.entry_date)::date AS m,
      ROUND(SUM(CASE
        WHEN coa.account_type = 'revenue' THEN jl.credit_etb - jl.debit_etb
        WHEN coa.account_type IN ('cogs', 'expense') THEN -(jl.debit_etb - jl.credit_etb)
        ELSE 0
      END), 2) AS net_profit
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    JOIN public.chart_of_accounts coa ON coa.code = jl.account_code
    WHERE coa.account_type IN ('revenue', 'cogs', 'expense')
    GROUP BY pg_catalog.date_trunc('month', je.entry_date)::date
  )
  SELECT count(*)::integer INTO v_loss_months FROM monthly_pl WHERE net_profit < 0;
  IF v_loss_months < 1 THEN
    RAISE EXCEPTION 'VALIDATION_FAILED: Expected at least 1 negative-profit month for red Loss card verification.';
  END IF;

  -- Collect entity counts
  SELECT count(*)::integer INTO v_cnt_prod FROM public.products;
  SELECT count(*)::integer INTO v_cnt_sup FROM public.suppliers;
  SELECT count(*)::integer INTO v_cnt_cust FROM public.customers;
  SELECT count(*)::integer INTO v_cnt_po FROM public.purchase_orders;
  SELECT count(*)::integer INTO v_cnt_inv FROM public.sales WHERE doc_type = 'Invoice' AND status IN ('finalized', 'credited');
  SELECT count(*)::integer INTO v_cnt_quo FROM public.sales WHERE doc_type = 'Quotation' AND status = 'draft';
  SELECT count(*)::integer INTO v_cnt_cn FROM public.credit_notes;
  SELECT count(*)::integer INTO v_cnt_dn FROM public.delivery_notes;
  SELECT count(*)::integer INTO v_cnt_wc FROM public.warranty_claims;
  SELECT count(*)::integer INTO v_cnt_svc FROM public.service_records;
  SELECT count(*)::integer INTO v_cnt_exp FROM public.expenses;
  SELECT count(*)::integer INTO v_cnt_je FROM public.journal_entries;
  SELECT count(*)::integer INTO v_cnt_sn FROM public.serial_numbers;
  SELECT count(*)::integer INTO v_cnt_lc FROM public.letters_of_credit;
  SELECT count(*)::integer INTO v_cnt_staff FROM public.profiles;

  RAISE NOTICE E'\n==================== BEU ERP DEMO VALIDATION REPORT ====================\n  Trial Balance      : BALANCED (Debits = Credits = ETB %)\n  Balance Sheet      : BALANCED (Assets = L+E = ETB %)\n  Inventory vs GL1400: MATCHED  (GL = ETB %, Subledger = ETB %, Var = ETB %)\n  Reconciliation     : % (All 10 subledger vs GL checks matched)\n  Audit Hash Chain   : VALID    (% rows verified intact)\n  Dashboard Parity   : VERIFIED (MTD Net = ETB %, Cash&Bank = ETB %)\n  Stock Integrity    : 0 negative stock | 0 orphaned sold serials\n  Stock Alerts       : % low-stock SKUs | % out-of-stock SKUs\n  Negative Month     : % net-loss month(s) present for Loss KPI testing\n------------------------------------------------------------------------\n  Entity Counts:\n    Staff (7 roles)  : %    | Products         : %\n    Suppliers        : %    | Purchase Orders  : % (LCs: %)\n    Customers        : %   | Final Invoices   : % (Quotations: %)\n    Credit Notes     : %    | Delivery Notes   : %\n    Warranty Claims  : %    | Service Records  : %\n    Expenses         : %   | Serial Units     : %\n    Journal Entries  : %  | Audit Events     : %\n========================================================================',
    v_tb ->> 'total_debit_etb',
    v_bs ->> 'total_assets_etb',
    v_inv_val ->> 'gl_inventory_etb', v_inv_val ->> 'subledger_total_etb', v_inv_val ->> 'variance_etb',
    v_recon ->> 'overall_status',
    v_audit_rows,
    v_dash_net_m, v_dash_cash,
    v_low_stock, v_oos,
    v_loss_months,
    v_cnt_staff, v_cnt_prod,
    v_cnt_sup, v_cnt_po, v_cnt_lc,
    v_cnt_cust, v_cnt_inv, v_cnt_quo,
    v_cnt_cn, v_cnt_dn,
    v_cnt_wc, v_cnt_svc,
    v_cnt_exp, v_cnt_sn,
    v_cnt_je, v_audit_rows;
END;
$$;

COMMIT;
