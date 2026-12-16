-- ============================================================================
-- BEU ERP - Phase 4 Migration 010: Unforgeable Internal RPC Guard for Restore,
-- Non-Empty Overwrite Protection & Production Clean-Start Helper
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- All SECURITY DEFINER functions strictly use SET search_path = ''.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Unforgeable Transaction Nonce Table (Inaccessible to PUBLIC/anon/authenticated)
--    Prevents any session or role from spoofing app.trusted_restore_rpc or
--    app.trusted_dn_cancel_rpc via SET / set_config().
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public._internal_rpc_guard (
  guard_key text PRIMARY KEY,
  nonce text NOT NULL,
  tx_id text NOT NULL,
  expires_at timestamptz NOT NULL
);

REVOKE ALL ON TABLE public._internal_rpc_guard FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public._issue_internal_rpc_guard(
  p_guard_key text,
  p_setting_name text
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_nonce text := pg_catalog.gen_random_uuid()::text || '-' || pg_catalog.txid_current()::text;
BEGIN
  INSERT INTO public._internal_rpc_guard (guard_key, nonce, tx_id, expires_at)
  VALUES (
    p_guard_key,
    v_nonce,
    pg_catalog.txid_current()::text,
    now() + interval '5 minutes'
  )
  ON CONFLICT (guard_key) DO UPDATE
    SET nonce = EXCLUDED.nonce,
        tx_id = EXCLUDED.tx_id,
        expires_at = EXCLUDED.expires_at;

  PERFORM pg_catalog.set_config(p_setting_name, v_nonce, true);
  RETURN v_nonce;
END;
$$;

REVOKE ALL ON FUNCTION public._issue_internal_rpc_guard(text, text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public._clear_internal_rpc_guard(p_guard_key text, p_setting_name text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  DELETE FROM public._internal_rpc_guard WHERE guard_key = p_guard_key;
  PERFORM pg_catalog.set_config(p_setting_name, '', true);
END;
$$;

REVOKE ALL ON FUNCTION public._clear_internal_rpc_guard(text, text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public._verify_internal_rpc_guard(
  p_guard_key text,
  p_setting_name text
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public._internal_rpc_guard g
    WHERE g.guard_key = p_guard_key
      AND g.nonce = NULLIF(pg_catalog.current_setting(p_setting_name, true), '')
      AND g.tx_id = pg_catalog.txid_current()::text
      AND g.expires_at > now()
  );
$$;

REVOKE ALL ON FUNCTION public._verify_internal_rpc_guard(text, text) FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 2. Harden enforce_sale_lines_immutability() to Verify Unforgeable Nonce
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.enforce_sale_lines_immutability()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale_id uuid := COALESCE(NEW.sale_id, OLD.sale_id);
  v_status text;
  v_trusted_restore boolean :=
    pg_catalog.current_setting('app.trusted_restore_rpc', true) = 'true'
    AND public._verify_internal_rpc_guard('restore', 'app.trusted_restore_nonce');
BEGIN
  IF TG_OP = 'INSERT' AND v_trusted_restore THEN
    RETURN NEW;
  END IF;

  SELECT status INTO v_status FROM public.sales WHERE id = v_sale_id;
  IF v_status IN ('finalized', 'credited') THEN
    RAISE EXCEPTION 'FINALIZED_INVOICE_IMMUTABLE: Cannot modify line items of a finalized or credited invoice.';
  END IF;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. Harden restore_erp_backup_payload() with Overwrite Guard & Server Nonce
--    Note: Base 008 2-arg signature is replaced cleanly by 3-arg signature with
--    p_confirm_overwrite boolean DEFAULT false.
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.restore_erp_backup_payload(jsonb, boolean);

CREATE OR REPLACE FUNCTION public.restore_erp_backup_payload(
  p_payload jsonb,
  p_dry_run boolean DEFAULT true,
  p_confirm_overwrite boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text := 'system';
  v_actor_uid uuid;
  v_before jsonb;
  v_after jsonb;
  v_tables jsonb := COALESCE(p_payload -> 'tables', '{}'::jsonb);
  v_errors jsonb := '[]'::jsonb;
  v_rec jsonb;
  v_restored jsonb := '{}'::jsonb;
  v_cnt integer;
  v_pii_decryptable integer := 0;
  v_wh_default uuid;
  v_wh_map jsonb := '{}'::jsonb;
  v_existing_wh_id uuid;
  v_target_company_id uuid;
  v_old_wh_id text;
  v_resolved_wh_id uuid;
  v_has_existing_data boolean := false;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role <> 'super_admin' THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only super_admin may restore backups.';
    END IF;
    IF NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    v_actor_uid := v_uid;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    SELECT id INTO v_actor_uid FROM public.profiles WHERE role = 'super_admin' AND status = 'active' ORDER BY created_at ASC LIMIT 1;
    v_role := 'super_admin';
  END IF;

  IF p_payload ->> 'format' IS DISTINCT FROM 'BEU_ERP_BACKUP_V1' THEN
    RAISE EXCEPTION 'INVALID_BACKUP_FORMAT';
  END IF;

  SELECT (
    EXISTS (SELECT 1 FROM public.companies WHERE is_configured = true)
    OR EXISTS (SELECT 1 FROM public.products)
    OR EXISTS (SELECT 1 FROM public.sales)
    OR EXISTS (SELECT 1 FROM public.purchase_orders)
    OR EXISTS (SELECT 1 FROM public.stock_movements)
  ) INTO v_has_existing_data;

  IF NOT COALESCE(p_dry_run, true) AND v_has_existing_data AND NOT COALESCE(p_confirm_overwrite, false) THEN
    RAISE EXCEPTION 'TARGET_WORKSPACE_NOT_EMPTY: Target database already contains company or ERP records. Set p_confirm_overwrite = true to merge/restore into a non-empty database.';
  END IF;

  v_before := public._collect_erp_counts_and_totals();

  BEGIN
    PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
    PERFORM pg_catalog.set_config('app.trusted_restore_rpc', 'true', true);
    PERFORM public._issue_internal_rpc_guard('restore', 'app.trusted_restore_nonce');

    -- Companies
    SELECT id INTO v_target_company_id FROM public.companies ORDER BY created_at ASC LIMIT 1;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'companies', '[]'::jsonb)) LIMIT 1
    LOOP
      IF v_target_company_id IS NOT NULL THEN
        UPDATE public.companies
        SET company_name = COALESCE(NULLIF(v_rec ->> 'company_name', ''), company_name),
            business_subtitle = COALESCE(v_rec ->> 'business_subtitle', business_subtitle),
            logo_url = COALESCE(v_rec ->> 'logo_url', logo_url),
            company_email = COALESCE(v_rec ->> 'company_email', company_email),
            registration_number = COALESCE(v_rec ->> 'registration_number', registration_number),
            phone_enc = COALESCE(CASE WHEN NULLIF(v_rec ->> 'phone_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'phone_enc_b64', 'base64') ELSE NULL END, phone_enc),
            phone_last4 = COALESCE(NULLIF(v_rec ->> 'phone_last4', ''), phone_last4),
            address = COALESCE(v_rec ->> 'address', address),
            is_configured = COALESCE((v_rec ->> 'is_configured')::boolean, is_configured)
        WHERE id = v_target_company_id;
      ELSE
        INSERT INTO public.companies (
          id, company_name, business_subtitle, logo_url, company_email, registration_number,
          phone_enc, phone_last4, address, is_configured
        )
        VALUES (
          (v_rec ->> 'id')::uuid,
          COALESCE(v_rec ->> 'company_name', 'BEU Engineering'),
          COALESCE(v_rec ->> 'business_subtitle', ''),
          COALESCE(v_rec ->> 'logo_url', ''),
          COALESCE(v_rec ->> 'company_email', ''),
          COALESCE(v_rec ->> 'registration_number', ''),
          CASE WHEN NULLIF(v_rec ->> 'phone_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'phone_enc_b64', 'base64') ELSE NULL END,
          COALESCE(v_rec ->> 'phone_last4', ''),
          COALESCE(v_rec ->> 'address', ''),
          COALESCE((v_rec ->> 'is_configured')::boolean, true)
        )
        ON CONFLICT (id) DO NOTHING;
        v_target_company_id := (v_rec ->> 'id')::uuid;
      END IF;
    END LOOP;

    -- Settings
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'settings', '[]'::jsonb)) LIMIT 1
    LOOP
      IF EXISTS (SELECT 1 FROM public.settings) THEN
        UPDATE public.settings
        SET vat_rate_percent = COALESCE((v_rec ->> 'vat_rate_percent')::numeric, vat_rate_percent),
            default_currency = COALESCE(NULLIF(v_rec ->> 'default_currency', ''), default_currency),
            quote_expiry_hours = COALESCE((v_rec ->> 'quote_expiry_hours')::integer, quote_expiry_hours),
            max_unapproved_discount_percent = COALESCE((v_rec ->> 'max_unapproved_discount_percent')::numeric, max_unapproved_discount_percent),
            period_lock_before = NULLIF(v_rec ->> 'period_lock_before', '')::date,
            backup_public_key_pem = COALESCE(NULLIF(backup_public_key_pem, ''), COALESCE(v_rec ->> 'backup_public_key_pem', '')),
            updated_by_uid = COALESCE(v_actor_uid, updated_by_uid);
      ELSIF v_target_company_id IS NOT NULL THEN
        INSERT INTO public.settings (
          id, company_id, vat_rate_percent, default_currency, quote_expiry_hours,
          max_unapproved_discount_percent, period_lock_before, backup_public_key_pem, updated_by_uid
        )
        VALUES (
          (v_rec ->> 'id')::uuid,
          v_target_company_id,
          COALESCE((v_rec ->> 'vat_rate_percent')::numeric, 15.00),
          COALESCE(NULLIF(v_rec ->> 'default_currency', ''), 'ETB'),
          COALESCE((v_rec ->> 'quote_expiry_hours')::integer, 48),
          COALESCE((v_rec ->> 'max_unapproved_discount_percent')::numeric, 5.00),
          NULLIF(v_rec ->> 'period_lock_before', '')::date,
          COALESCE(v_rec ->> 'backup_public_key_pem', ''),
          v_actor_uid
        )
        ON CONFLICT (id) DO NOTHING;
      END IF;
    END LOOP;

    SELECT company_id INTO v_target_company_id FROM public.settings ORDER BY created_at ASC LIMIT 1;

    -- Warehouses
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'warehouses', '[]'::jsonb))
    LOOP
      SELECT id INTO v_existing_wh_id
      FROM public.warehouses
      WHERE id = (v_rec ->> 'id')::uuid
         OR upper(code) = upper(COALESCE(v_rec ->> 'code', ''))
      LIMIT 1;

      IF v_existing_wh_id IS NOT NULL THEN
        v_wh_map := v_wh_map || jsonb_build_object(v_rec ->> 'id', v_existing_wh_id::text);
      ELSE
        INSERT INTO public.warehouses (id, code, name, region, is_active, legacy_id)
        VALUES (
          (v_rec ->> 'id')::uuid,
          v_rec ->> 'code',
          v_rec ->> 'name',
          COALESCE(v_rec ->> 'region', 'Addis Ababa'),
          COALESCE((v_rec ->> 'is_active')::boolean, true),
          v_rec ->> 'legacy_id'
        )
        ON CONFLICT DO NOTHING;
        v_wh_map := v_wh_map || jsonb_build_object(v_rec ->> 'id', v_rec ->> 'id');
      END IF;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('warehouses', v_cnt);

    SELECT id INTO v_wh_default FROM public.warehouses ORDER BY created_at ASC LIMIT 1;

    -- Products
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'products', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'default_warehouse_id', '');
      v_resolved_wh_id := COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default);
      INSERT INTO public.products (
        id, equipment_type, name, brand, model_number, category, specifications,
        power_kva, fuel_type, manufacturer, purchase_cost_etb, landed_cost_etb,
        selling_price_etb, min_stock_level, is_serialized, default_warehouse_id,
        image_url, legacy_id, created_by_uid
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        COALESCE(v_rec ->> 'equipment_type', 'Generator'),
        v_rec ->> 'name',
        v_rec ->> 'brand',
        v_rec ->> 'model_number',
        v_rec ->> 'category',
        COALESCE(v_rec ->> 'specifications', ''),
        COALESCE((v_rec ->> 'power_kva')::numeric, 0),
        COALESCE(v_rec ->> 'fuel_type', 'Diesel'),
        COALESCE(v_rec ->> 'manufacturer', ''),
        COALESCE((v_rec ->> 'purchase_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'landed_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'selling_price_etb')::numeric, 0),
        COALESCE((v_rec ->> 'min_stock_level')::integer, 1),
        COALESCE((v_rec ->> 'is_serialized')::boolean, true),
        v_resolved_wh_id,
        COALESCE(v_rec ->> 'image_url', ''),
        v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid)
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('products', v_cnt);

    -- Suppliers
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'suppliers', '[]'::jsonb))
    LOOP
      INSERT INTO public.suppliers (
        id, name, country, contact_person, phone_enc, phone_last4, email,
        bank_lc_enc, currency, payment_terms, total_payable_etb, legacy_id, created_by_uid
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'name',
        COALESCE(v_rec ->> 'country', ''),
        COALESCE(v_rec ->> 'contact_person', ''),
        CASE WHEN NULLIF(v_rec ->> 'phone_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'phone_enc_b64', 'base64') ELSE NULL END,
        COALESCE(v_rec ->> 'phone_last4', ''),
        COALESCE(v_rec ->> 'email', ''),
        CASE WHEN NULLIF(v_rec ->> 'bank_lc_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'bank_lc_enc_b64', 'base64') ELSE NULL END,
        COALESCE(v_rec ->> 'currency', 'USD'),
        COALESCE(v_rec ->> 'payment_terms', ''),
        COALESCE((v_rec ->> 'total_payable_etb')::numeric, 0),
        v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid)
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('suppliers', v_cnt);

    -- Customers
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'customers', '[]'::jsonb))
    LOOP
      INSERT INTO public.customers (
        id, name, customer_type, tin_enc, tin_last4, phone_enc, phone_last4,
        email, address, credit_limit_etb, legacy_id, created_by_uid
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'name',
        COALESCE(v_rec ->> 'customer_type', 'Corporate'),
        CASE WHEN NULLIF(v_rec ->> 'tin_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'tin_enc_b64', 'base64') ELSE NULL END,
        COALESCE(v_rec ->> 'tin_last4', ''),
        CASE WHEN NULLIF(v_rec ->> 'phone_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'phone_enc_b64', 'base64') ELSE NULL END,
        COALESCE(v_rec ->> 'phone_last4', ''),
        COALESCE(v_rec ->> 'email', ''),
        COALESCE(v_rec ->> 'address', ''),
        COALESCE((v_rec ->> 'credit_limit_etb')::numeric, 0),
        v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid)
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('customers', v_cnt);

    -- Purchase Orders & Lines
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'purchase_orders', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default);
      INSERT INTO public.purchase_orders (
        id, po_number, supplier_id, warehouse_id, status, currency, exchange_rate_to_etb,
        freight_cost_etb, customs_duty_etb, other_costs_etb, subtotal_etb,
        total_landed_cost_etb, paid_amount_etb, notes, legacy_id, created_by_uid, received_at, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'po_number',
        (v_rec ->> 'supplier_id')::uuid,
        v_resolved_wh_id,
        COALESCE(v_rec ->> 'status', 'Ordered'),
        COALESCE(v_rec ->> 'currency', 'USD'),
        COALESCE((v_rec ->> 'exchange_rate_to_etb')::numeric, 1),
        COALESCE((v_rec ->> 'freight_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'customs_duty_etb')::numeric, 0),
        COALESCE((v_rec ->> 'other_costs_etb')::numeric, 0),
        COALESCE((v_rec ->> 'subtotal_etb')::numeric, 0),
        COALESCE((v_rec ->> 'total_landed_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'paid_amount_etb')::numeric, 0),
        COALESCE(v_rec ->> 'notes', ''),
        v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid),
        NULLIF(v_rec ->> 'received_at', '')::timestamptz,
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('purchase_orders', v_cnt);

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'purchase_order_lines', '[]'::jsonb))
    LOOP
      INSERT INTO public.purchase_order_lines (
        id, purchase_order_id, product_id, quantity, unit_foreign_cost,
        unit_landed_cost_etb, received_serials
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        (v_rec ->> 'purchase_order_id')::uuid,
        (v_rec ->> 'product_id')::uuid,
        (v_rec ->> 'quantity')::integer,
        COALESCE((v_rec ->> 'unit_foreign_cost')::numeric, 0),
        COALESCE((v_rec ->> 'unit_landed_cost_etb')::numeric, 0),
        COALESCE(v_rec -> 'received_serials', '[]'::jsonb)
      )
      ON CONFLICT (id) DO NOTHING;
    END LOOP;

    -- Sales & Sale Lines
    v_cnt := 0;
    FOR v_rec IN
      SELECT value
      FROM jsonb_array_elements(COALESCE(v_tables -> 'sales', '[]'::jsonb)) AS value
      ORDER BY (value ->> 'credit_note_for_sale_id' IS NOT NULL) ASC, COALESCE(NULLIF(value ->> 'created_at', '')::timestamptz, now()) ASC
    LOOP
      INSERT INTO public.sales (
        id, draft_token, document_number, doc_type, status, customer_id, branch_code,
        credit_note_for_sale_id, subtotal_etb, discount_percent, discount_approved_by,
        tax_rate_percent, tax_amount_etb, total_amount_etb, paid_amount_etb, payment_account,
        sold_by_uid, registered_by_uid, expires_at, finalized_at, notes, is_test_data,
        client_idempotency_key, legacy_id, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        COALESCE((v_rec ->> 'draft_token')::uuid, pg_catalog.gen_random_uuid()),
        v_rec ->> 'document_number',
        v_rec ->> 'doc_type',
        COALESCE(v_rec ->> 'status', 'draft'),
        (v_rec ->> 'customer_id')::uuid,
        COALESCE(v_rec ->> 'branch_code', 'HQ'),
        NULLIF(v_rec ->> 'credit_note_for_sale_id', '')::uuid,
        COALESCE((v_rec ->> 'subtotal_etb')::numeric, 0),
        COALESCE((v_rec ->> 'discount_percent')::numeric, 0),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'discount_approved_by', '')::uuid),
        COALESCE((v_rec ->> 'tax_rate_percent')::numeric, 15),
        COALESCE((v_rec ->> 'tax_amount_etb')::numeric, 0),
        COALESCE((v_rec ->> 'total_amount_etb')::numeric, 0),
        COALESCE((v_rec ->> 'paid_amount_etb')::numeric, 0),
        v_rec ->> 'payment_account',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'sold_by_uid', '')::uuid), v_actor_uid),
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'registered_by_uid', '')::uuid), v_actor_uid),
        NULLIF(v_rec ->> 'expires_at', '')::timestamptz,
        NULLIF(v_rec ->> 'finalized_at', '')::timestamptz,
        COALESCE(v_rec ->> 'notes', ''),
        COALESCE((v_rec ->> 'is_test_data')::boolean, false),
        v_rec ->> 'client_idempotency_key',
        v_rec ->> 'legacy_id',
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('sales', v_cnt);

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'sale_lines', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := CASE
        WHEN v_old_wh_id IS NULL THEN NULL
        ELSE COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default)
      END;
      INSERT INTO public.sale_lines (
        id, sale_id, product_id, warehouse_id, quantity, unit_price_etb,
        unit_cost_etb, serial_numbers, line_total_etb
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        (v_rec ->> 'sale_id')::uuid,
        (v_rec ->> 'product_id')::uuid,
        v_resolved_wh_id,
        (v_rec ->> 'quantity')::integer,
        COALESCE((v_rec ->> 'unit_price_etb')::numeric, 0),
        COALESCE((v_rec ->> 'unit_cost_etb')::numeric, 0),
        COALESCE(v_rec -> 'serial_numbers', '[]'::jsonb),
        COALESCE((v_rec ->> 'line_total_etb')::numeric, 0)
      )
      ON CONFLICT (id) DO NOTHING;
    END LOOP;

    -- Serial Numbers
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'serial_numbers', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default);
      INSERT INTO public.serial_numbers (
        id, serial_no, product_id, warehouse_id, status, purchase_cost_etb,
        reserved_doc_id, reserved_expires_at, sold_sale_id, warranty_starts_at,
        warranty_months, supplier_po_id, notes, legacy_id, created_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'serial_no',
        (v_rec ->> 'product_id')::uuid,
        v_resolved_wh_id,
        COALESCE(v_rec ->> 'status', 'in_stock'),
        COALESCE((v_rec ->> 'purchase_cost_etb')::numeric, 0),
        NULLIF(v_rec ->> 'reserved_doc_id', '')::uuid,
        NULLIF(v_rec ->> 'reserved_expires_at', '')::timestamptz,
        NULLIF(v_rec ->> 'sold_sale_id', '')::uuid,
        NULLIF(v_rec ->> 'warranty_starts_at', '')::timestamptz,
        COALESCE((v_rec ->> 'warranty_months')::integer, 12),
        NULLIF(v_rec ->> 'supplier_po_id', '')::uuid,
        COALESCE(v_rec ->> 'notes', ''),
        v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('serial_numbers', v_cnt);

    -- Stock Movements
    v_cnt := 0;
    FOR v_rec IN
      SELECT value
      FROM jsonb_array_elements(COALESCE(v_tables -> 'stock_movements', '[]'::jsonb)) AS value
      ORDER BY COALESCE(NULLIF(value ->> 'created_at', '')::timestamptz, now()) ASC,
               (CASE WHEN COALESCE((value ->> 'quantity_delta')::integer, 0) > 0 THEN 0 ELSE 1 END) ASC
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default);
      INSERT INTO public.stock_movements (
        id, product_id, warehouse_id, target_warehouse_id, serial_id,
        movement_type, quantity_delta, reason, reference_code, document_id,
        legacy_id, performed_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        (v_rec ->> 'product_id')::uuid,
        v_resolved_wh_id,
        CASE
          WHEN NULLIF(v_rec ->> 'target_warehouse_id', '') IS NULL THEN NULL
          ELSE COALESCE(NULLIF(v_wh_map ->> (v_rec ->> 'target_warehouse_id'), '')::uuid, (v_rec ->> 'target_warehouse_id')::uuid)
        END,
        NULLIF(v_rec ->> 'serial_id', '')::uuid,
        v_rec ->> 'movement_type',
        (v_rec ->> 'quantity_delta')::integer,
        COALESCE(v_rec ->> 'reason', ''),
        COALESCE(v_rec ->> 'reference_code', ''),
        NULLIF(v_rec ->> 'document_id', '')::uuid,
        v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'performed_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('stock_movements', v_cnt);

    -- Credit Notes & Lines
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'credit_notes', '[]'::jsonb))
    LOOP
      INSERT INTO public.credit_notes (
        id, credit_note_number, original_sale_id, customer_id, branch_code,
        subtotal_etb, tax_amount_etb, total_amount_etb, refund_amount_etb,
        refund_account, restocked, reason, issued_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'credit_note_number',
        (v_rec ->> 'original_sale_id')::uuid,
        (v_rec ->> 'customer_id')::uuid,
        COALESCE(v_rec ->> 'branch_code', 'HQ'),
        COALESCE((v_rec ->> 'subtotal_etb')::numeric, 0),
        COALESCE((v_rec ->> 'tax_amount_etb')::numeric, 0),
        COALESCE((v_rec ->> 'total_amount_etb')::numeric, 0),
        COALESCE((v_rec ->> 'refund_amount_etb')::numeric, 0),
        v_rec ->> 'refund_account',
        COALESCE((v_rec ->> 'restocked')::boolean, true),
        COALESCE(v_rec ->> 'reason', ''),
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'issued_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('credit_notes', v_cnt);

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'credit_note_lines', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := CASE
        WHEN v_old_wh_id IS NULL THEN NULL
        ELSE COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default)
      END;
      INSERT INTO public.credit_note_lines (
        id, credit_note_id, product_id, warehouse_id, quantity, unit_price_etb,
        unit_cost_etb, serial_numbers, line_total_etb, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        (v_rec ->> 'credit_note_id')::uuid,
        (v_rec ->> 'product_id')::uuid,
        v_resolved_wh_id,
        (v_rec ->> 'quantity')::integer,
        COALESCE((v_rec ->> 'unit_price_etb')::numeric, 0),
        COALESCE((v_rec ->> 'unit_cost_etb')::numeric, 0),
        COALESCE(v_rec -> 'serial_numbers', '[]'::jsonb),
        COALESCE((v_rec ->> 'line_total_etb')::numeric, 0),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
    END LOOP;

    -- Payments, Expenses, Cash/Bank Ledger
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'payments', '[]'::jsonb))
    LOOP
      INSERT INTO public.payments (
        id, direction, sale_id, purchase_order_id, amount_etb, payment_method,
        account, reference_code, legacy_id, recorded_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'direction',
        NULLIF(v_rec ->> 'sale_id', '')::uuid,
        NULLIF(v_rec ->> 'purchase_order_id', '')::uuid,
        (v_rec ->> 'amount_etb')::numeric,
        v_rec ->> 'payment_method',
        v_rec ->> 'account',
        COALESCE(v_rec ->> 'reference_code', ''),
        v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'recorded_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('payments', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'expenses', '[]'::jsonb))
    LOOP
      INSERT INTO public.expenses (
        id, category, description, amount_etb, payment_method, account,
        reference_code, incurred_date, legacy_id, recorded_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'category',
        v_rec ->> 'description',
        (v_rec ->> 'amount_etb')::numeric,
        v_rec ->> 'payment_method',
        v_rec ->> 'account',
        COALESCE(v_rec ->> 'reference_code', ''),
        (v_rec ->> 'incurred_date')::date,
        v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'recorded_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('expenses', v_cnt);

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'cash_bank_ledger', '[]'::jsonb))
    LOOP
      INSERT INTO public.cash_bank_ledger (
        id, account, entry_type, source_type, source_id, reference,
        description, amount_etb, legacy_id, recorded_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'account',
        v_rec ->> 'entry_type',
        v_rec ->> 'source_type',
        NULLIF(v_rec ->> 'source_id', '')::uuid,
        COALESCE(v_rec ->> 'reference', ''),
        COALESCE(v_rec ->> 'description', ''),
        (v_rec ->> 'amount_etb')::numeric,
        v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'recorded_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
    END LOOP;

    -- Journal Entries & Lines
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'journal_entries', '[]'::jsonb))
    LOOP
      INSERT INTO public.journal_entries (
        id, entry_number, source_type, source_id, entry_date, description, posted_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'entry_number',
        v_rec ->> 'source_type',
        (v_rec ->> 'source_id')::uuid,
        (v_rec ->> 'entry_date')::date,
        v_rec ->> 'description',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'posted_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('journal_entries', v_cnt);

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'journal_lines', '[]'::jsonb))
    LOOP
      INSERT INTO public.journal_lines (
        id, journal_entry_id, account_code, account_name, debit_etb, credit_etb
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        (v_rec ->> 'journal_entry_id')::uuid,
        v_rec ->> 'account_code',
        v_rec ->> 'account_name',
        COALESCE((v_rec ->> 'debit_etb')::numeric, 0),
        COALESCE((v_rec ->> 'credit_etb')::numeric, 0)
      )
      ON CONFLICT (id) DO NOTHING;
    END LOOP;

    -- Gapless Sequence Counters
    IF v_target_company_id IS NOT NULL THEN
      FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'invoice_sequences', '[]'::jsonb))
      LOOP
        INSERT INTO public.invoice_sequences (
          company_id, branch_code, doc_type, fiscal_year, last_number, updated_at
        )
        VALUES (
          v_target_company_id,
          COALESCE(v_rec ->> 'branch_code', 'HQ'),
          v_rec ->> 'doc_type',
          (v_rec ->> 'fiscal_year')::integer,
          COALESCE((v_rec ->> 'last_number')::integer, 0),
          now()
        )
        ON CONFLICT (company_id, branch_code, doc_type, fiscal_year) DO UPDATE
          SET last_number = GREATEST(public.invoice_sequences.last_number, EXCLUDED.last_number),
              updated_at = now();
      END LOOP;
    END IF;

    -- Historical Audit Log Entries
    v_cnt := 0;
    FOR v_rec IN
      SELECT value
      FROM jsonb_array_elements(COALESCE(v_tables -> 'audit_log', '[]'::jsonb)) AS value
      ORDER BY COALESCE(NULLIF(value ->> 'seq', '')::bigint, 0) ASC,
               COALESCE(NULLIF(value ->> 'created_at', '')::timestamptz, now()) ASC
    LOOP
      INSERT INTO public.audit_log (
        id, prev_hash, row_hash, actor_uid, actor_email, actor_role,
        action, entity_type, entity_id, summary, metadata, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        '',
        '',
        NULLIF(v_rec ->> 'actor_uid', '')::uuid,
        COALESCE(v_rec ->> 'actor_email', 'system'),
        COALESCE(v_rec ->> 'actor_role', 'system'),
        v_rec ->> 'action',
        v_rec ->> 'entity_type',
        COALESCE(v_rec ->> 'entity_id', ''),
        v_rec ->> 'summary',
        COALESCE(v_rec -> 'metadata', '{}'::jsonb),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('audit_log', v_cnt);

    SELECT count(*)::integer INTO v_pii_decryptable
    FROM public.customers
    WHERE tin_enc IS NOT NULL AND public.decrypt_pii(tin_enc) IS NOT NULL;

    v_after := public._collect_erp_counts_and_totals();

    PERFORM public._clear_internal_rpc_guard('restore', 'app.trusted_restore_nonce');

    IF COALESCE(p_dry_run, true) THEN
      RAISE EXCEPTION USING ERRCODE = 'P9999', MESSAGE = 'DRY_RUN_ROLLBACK';
    END IF;
  EXCEPTION
    WHEN SQLSTATE 'P9999' THEN
      NULL;
  END;

  PERFORM public._clear_internal_rpc_guard('restore', 'app.trusted_restore_nonce');

  IF NOT COALESCE(p_dry_run, true) THEN
    PERFORM public.refresh_stock_summary_mv();

    INSERT INTO public.backup_history (
      filename, backup_type, record_counts, totals_etb, db_size_bytes, performed_by_uid
    )
    VALUES (
      'restored-from-encrypted-backup',
      'restore_committed',
      v_after -> 'counts',
      v_after -> 'totals_etb',
      pg_catalog.pg_database_size(pg_catalog.current_database()),
      v_actor_uid
    );

    IF v_actor_uid IS NOT NULL THEN
      PERFORM public._write_audit_internal(
        v_actor_uid, v_email, v_role,
        'BACKUP_RESTORED', 'backup', '',
        'Restored encrypted backup snapshot into workspace',
        v_after -> 'counts'
      );
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'dry_run', COALESCE(p_dry_run, true),
    'expected_from_backup', jsonb_build_object(
      'counts', p_payload -> 'counts',
      'totals_etb', p_payload -> 'totals_etb'
    ),
    'counts_before', v_before -> 'counts',
    'totals_before', v_before -> 'totals_etb',
    'counts_after', v_after -> 'counts',
    'totals_after', v_after -> 'totals_etb',
    'processed', v_restored,
    'pii_records_decryptable', v_pii_decryptable,
    'errors', v_errors
  );
END;
$$;

REVOKE ALL ON FUNCTION public.restore_erp_backup_payload(jsonb, boolean, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.restore_erp_backup_payload(jsonb, boolean, boolean) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. Production Clean-Start Helper (Removes Default Demo Warehouses Before Go-Live)
-- ----------------------------------------------------------------------------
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
    'primary_warehouse_id', v_new_wh_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.clean_start_production_workspace(text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.clean_start_production_workspace(text, text, text, text) TO authenticated;
