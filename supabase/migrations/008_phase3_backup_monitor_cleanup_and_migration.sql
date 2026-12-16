-- ============================================================================
-- BEU ERP - Phase 3 Migration 008: Free-Plan Backup/Restore, DB & Storage
-- Monitor (400 MB alert), Safe Cleanup, Legacy Migration & CSV Import RPCs
-- All SECURITY DEFINER functions strictly use SET search_path = ''.
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Storage & Database Size Monitor (500 MB DB cap, 400 MB warning, 1 GB storage)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_storage_and_db_metrics()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_db_bytes bigint := 0;
  v_storage_bytes bigint := 0;
  v_settings public.settings%ROWTYPE;
  v_days_since numeric;
  v_tables jsonb := '[]'::jsonb;
  v_db_limit_bytes constant bigint := 524288000;   -- 500 MB
  v_db_warn_bytes constant bigint := 419430400;    -- 400 MB
  v_storage_limit_bytes constant bigint := 1073741824; -- 1 GB
  v_storage_warn_bytes constant bigint := 838860800;   -- 800 MB
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
  END IF;

  v_db_bytes := pg_catalog.pg_database_size(pg_catalog.current_database());

  IF to_regclass('storage.objects') IS NOT NULL THEN
    BEGIN
      EXECUTE 'SELECT COALESCE(SUM((metadata ->> ''size'')::bigint), 0)::bigint FROM storage.objects'
      INTO v_storage_bytes;
    EXCEPTION WHEN OTHERS THEN
      v_storage_bytes := 0;
    END;
  END IF;

  SELECT COALESCE(jsonb_agg(t_row ORDER BY bytes DESC), '[]'::jsonb)
  INTO v_tables
  FROM (
    SELECT jsonb_build_object(
      'table', c.relname,
      'bytes', pg_catalog.pg_total_relation_size(c.oid),
      'approx_rows', GREATEST(0, c.reltuples::bigint)
    ) AS t_row,
    pg_catalog.pg_total_relation_size(c.oid) AS bytes
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relkind = 'r'
    ORDER BY pg_catalog.pg_total_relation_size(c.oid) DESC
    LIMIT 15
  ) sub;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

  IF v_settings.last_backup_at IS NOT NULL THEN
    v_days_since := ROUND((EXTRACT(EPOCH FROM (now() - v_settings.last_backup_at)) / 86400.0)::numeric, 2);
  ELSE
    v_days_since := NULL;
  END IF;

  RETURN jsonb_build_object(
    'db_size_bytes', v_db_bytes,
    'db_limit_bytes', v_db_limit_bytes,
    'db_warning_bytes', v_db_warn_bytes,
    'is_db_warning', v_db_bytes >= v_db_warn_bytes,
    'storage_size_bytes', v_storage_bytes,
    'storage_limit_bytes', v_storage_limit_bytes,
    'storage_warning_bytes', v_storage_warn_bytes,
    'is_storage_warning', v_storage_bytes >= v_storage_warn_bytes,
    'last_backup_at', v_settings.last_backup_at,
    'days_since_backup', v_days_since,
    'is_backup_overdue', (v_settings.last_backup_at IS NULL OR v_settings.last_backup_at < now() - interval '1 day'),
    'table_sizes', v_tables
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_storage_and_db_metrics() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_storage_and_db_metrics() TO authenticated;

-- ----------------------------------------------------------------------------
-- 2. Internal Snapshot Counts & ETB Totals Helper (Validation Reports)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._collect_erp_counts_and_totals()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_counts jsonb;
  v_totals jsonb;
BEGIN
  v_counts := jsonb_build_object(
    'warehouses', (SELECT count(*) FROM public.warehouses),
    'products', (SELECT count(*) FROM public.products),
    'suppliers', (SELECT count(*) FROM public.suppliers),
    'purchase_orders', (SELECT count(*) FROM public.purchase_orders),
    'customers', (SELECT count(*) FROM public.customers),
    'sales', (SELECT count(*) FROM public.sales),
    'finalized_invoices', (SELECT count(*) FROM public.sales WHERE doc_type = 'Invoice' AND status = 'finalized'),
    'payments', (SELECT count(*) FROM public.payments),
    'expenses', (SELECT count(*) FROM public.expenses),
    'serial_numbers', (SELECT count(*) FROM public.serial_numbers),
    'stock_movements', (SELECT count(*) FROM public.stock_movements),
    'credit_notes', (SELECT count(*) FROM public.credit_notes),
    'journal_entries', (SELECT count(*) FROM public.journal_entries),
    'audit_log', (SELECT count(*) FROM public.audit_log)
  );

  v_totals := jsonb_build_object(
    'invoiced_total_etb', COALESCE((SELECT ROUND(SUM(total_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status = 'finalized'), 0),
    'invoiced_paid_etb', COALESCE((SELECT ROUND(SUM(paid_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status = 'finalized'), 0),
    'imports_landed_etb', COALESCE((SELECT ROUND(SUM(total_landed_cost_etb), 2) FROM public.purchase_orders), 0),
    'expenses_total_etb', COALESCE((SELECT ROUND(SUM(amount_etb), 2) FROM public.expenses), 0),
    'stock_on_hand_units', COALESCE((SELECT SUM(CASE WHEN movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return') THEN quantity_delta ELSE 0 END) FROM public.stock_movements), 0)
  );

  RETURN jsonb_build_object('counts', v_counts, 'totals_etb', v_totals);
END;
$$;

REVOKE ALL ON FUNCTION public._collect_erp_counts_and_totals() FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 3. Super-Admin Encrypted Backup Export Payload + Metadata Logger
--    Exports relational rows + base64 encrypted PII bytea (NEVER plaintext keys).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.export_full_erp_backup_payload()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text := 'system';
  v_summary jsonb;
  v_payload jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role <> 'super_admin' THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only super_admin may export full encrypted backups.';
    END IF;
    IF NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    v_role := 'super_admin';
  END IF;

  v_summary := public._collect_erp_counts_and_totals();

  v_payload := jsonb_build_object(
    'format', 'BEU_ERP_BACKUP_V1',
    'exported_at', now(),
    'exported_by', v_email,
    'counts', v_summary -> 'counts',
    'totals_etb', v_summary -> 'totals_etb',
    'tables', jsonb_build_object(
      'companies', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', id, 'company_name', company_name, 'business_subtitle', business_subtitle,
          'logo_url', logo_url, 'company_email', company_email, 'registration_number', registration_number,
          'phone_enc_b64', encode(phone_enc, 'base64'), 'phone_last4', phone_last4,
          'address', address, 'is_configured', is_configured, 'created_at', created_at, 'updated_at', updated_at
        )) FROM public.companies
      ), '[]'::jsonb),
      'settings', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', id, 'company_id', company_id, 'vat_rate_percent', vat_rate_percent,
          'default_currency', default_currency, 'quote_expiry_hours', quote_expiry_hours,
          'max_unapproved_discount_percent', max_unapproved_discount_percent,
          'period_lock_before', period_lock_before, 'backup_public_key_pem', backup_public_key_pem
        )) FROM public.settings
      ), '[]'::jsonb),
      'warehouses', COALESCE((SELECT jsonb_agg(to_jsonb(w)) FROM public.warehouses w), '[]'::jsonb),
      'products', COALESCE((SELECT jsonb_agg(to_jsonb(p)) FROM public.products p), '[]'::jsonb),
      'suppliers', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', id, 'legacy_id', legacy_id, 'name', name, 'country', country,
          'contact_person', contact_person, 'phone_enc_b64', encode(phone_enc, 'base64'),
          'phone_last4', phone_last4, 'email', email, 'bank_lc_enc_b64', encode(bank_lc_enc, 'base64'),
          'currency', currency, 'payment_terms', payment_terms, 'total_payable_etb', total_payable_etb,
          'created_by_uid', created_by_uid, 'created_at', created_at, 'updated_at', updated_at
        )) FROM public.suppliers
      ), '[]'::jsonb),
      'purchase_orders', COALESCE((SELECT jsonb_agg(to_jsonb(po)) FROM public.purchase_orders po), '[]'::jsonb),
      'purchase_order_lines', COALESCE((SELECT jsonb_agg(to_jsonb(pol)) FROM public.purchase_order_lines pol), '[]'::jsonb),
      'customers', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', id, 'legacy_id', legacy_id, 'name', name, 'customer_type', customer_type,
          'tin_enc_b64', encode(tin_enc, 'base64'), 'tin_last4', tin_last4,
          'phone_enc_b64', encode(phone_enc, 'base64'), 'phone_last4', phone_last4,
          'email', email, 'address', address, 'credit_limit_etb', credit_limit_etb,
          'created_by_uid', created_by_uid, 'created_at', created_at, 'updated_at', updated_at
        )) FROM public.customers
      ), '[]'::jsonb),
      'sales', COALESCE((SELECT jsonb_agg(to_jsonb(s)) FROM public.sales s), '[]'::jsonb),
      'sale_lines', COALESCE((SELECT jsonb_agg(to_jsonb(sl)) FROM public.sale_lines sl), '[]'::jsonb),
      'payments', COALESCE((SELECT jsonb_agg(to_jsonb(pm)) FROM public.payments pm), '[]'::jsonb),
      'expenses', COALESCE((SELECT jsonb_agg(to_jsonb(ex)) FROM public.expenses ex), '[]'::jsonb),
      'cash_bank_ledger', COALESCE((SELECT jsonb_agg(to_jsonb(cb)) FROM public.cash_bank_ledger cb), '[]'::jsonb),
      'serial_numbers', COALESCE((SELECT jsonb_agg(to_jsonb(sn)) FROM public.serial_numbers sn), '[]'::jsonb),
      'stock_movements', COALESCE((
        SELECT jsonb_agg(to_jsonb(sm) ORDER BY sm.created_at ASC, (CASE WHEN sm.quantity_delta > 0 THEN 0 ELSE 1 END) ASC, sm.id ASC)
        FROM public.stock_movements sm
      ), '[]'::jsonb),
      'credit_notes', COALESCE((SELECT jsonb_agg(to_jsonb(cn)) FROM public.credit_notes cn), '[]'::jsonb),
      'credit_note_lines', COALESCE((SELECT jsonb_agg(to_jsonb(cnl)) FROM public.credit_note_lines cnl), '[]'::jsonb),
      'journal_entries', COALESCE((SELECT jsonb_agg(to_jsonb(je)) FROM public.journal_entries je), '[]'::jsonb),
      'journal_lines', COALESCE((SELECT jsonb_agg(to_jsonb(jl)) FROM public.journal_lines jl), '[]'::jsonb),
      'invoice_sequences', COALESCE((SELECT jsonb_agg(to_jsonb(iq)) FROM public.invoice_sequences iq), '[]'::jsonb),
      'audit_log', COALESCE((SELECT jsonb_agg(to_jsonb(al) ORDER BY al.seq ASC) FROM public.audit_log al), '[]'::jsonb)
    )
  );

  UPDATE public.settings
  SET last_backup_at = now(),
      updated_by_uid = COALESCE(v_uid, updated_by_uid),
      updated_at = now();

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'BACKUP_EXPORTED', 'backup', '',
      'Generated full encrypted ERP backup snapshot',
      v_summary -> 'counts'
    );
  END IF;

  RETURN v_payload;
END;
$$;

REVOKE ALL ON FUNCTION public.export_full_erp_backup_payload() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.export_full_erp_backup_payload() TO authenticated;

CREATE OR REPLACE FUNCTION public.record_backup_export_metadata(
  p_filename text,
  p_payload_sha256 text,
  p_counts jsonb DEFAULT '{}'::jsonb,
  p_totals_etb jsonb DEFAULT '{}'::jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() OR v_role <> 'super_admin' THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  UPDATE public.settings
  SET last_backup_at = now(),
      last_backup_sha256 = COALESCE(trim(p_payload_sha256), ''),
      updated_by_uid = v_uid,
      updated_at = now();

  INSERT INTO public.backup_history (
    filename, backup_type, payload_sha256, record_counts, totals_etb,
    db_size_bytes, performed_by_uid
  )
  VALUES (
    COALESCE(NULLIF(trim(p_filename), ''), 'beu-erp-backup.enc.json'),
    'manual_encrypted_json',
    COALESCE(trim(p_payload_sha256), ''),
    COALESCE(p_counts, '{}'::jsonb),
    COALESCE(p_totals_etb, '{}'::jsonb),
    pg_catalog.pg_database_size(pg_catalog.current_database()),
    v_uid
  )
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION public.record_backup_export_metadata(text, text, jsonb, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_backup_export_metadata(text, text, jsonb, jsonb) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. Restore Screen RPC (Dry-Run with True Savepoint Rollback + Validation Report)
--    Designed to restore decrypted backup JSON into a clean/test project.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.restore_erp_backup_payload(
  p_payload jsonb,
  p_dry_run boolean DEFAULT true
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
  v_resolved_uid uuid;
  v_old_wh_id text;
  v_resolved_wh_id uuid;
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

  v_before := public._collect_erp_counts_and_totals();

  -- Nested savepoint block so p_dry_run = true rolls back all restored rows after measuring counts/totals
  BEGIN
    PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
    PERFORM pg_catalog.set_config('app.trusted_restore_rpc', 'true', true);

    -- Company metadata (update single workspace row if present, else insert)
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

    -- Settings (preserve target backup_public_key_pem if target already configured one)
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

    -- Warehouses (handle pre-seeded KALITI/BOLE/ADAMA on clean Project B via UUID mapping)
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
      v_resolved_wh_id := COALESCE(
        NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid,
        v_old_wh_id::uuid,
        v_wh_default
      );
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

    -- Suppliers (preserves encrypted bytea PII)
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

    -- Customers (preserves encrypted TIN & phone bytea so restored DB decrypts with ERP_FIELD_ENCRYPTION_KEY)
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

    -- Sales & Sale Lines (originals first so credit_note_for_sale_id FKs resolve cleanly)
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

    -- Stock Movements (chronological + inflows before outflows at identical timestamps)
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

    -- Gapless Invoice/PO/CN/Journal Sequence Counters (keep high-water mark)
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

    -- Historical Audit Log Entries (trigger trg_build_audit_hash_chain re-links each row cleanly onto target chain)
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

    IF COALESCE(p_dry_run, true) THEN
      RAISE EXCEPTION USING ERRCODE = 'P9999', MESSAGE = 'DRY_RUN_ROLLBACK';
    END IF;
  EXCEPTION
    WHEN SQLSTATE 'P9999' THEN
      NULL;
  END;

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

REVOKE ALL ON FUNCTION public.restore_erp_backup_payload(jsonb, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.restore_erp_backup_payload(jsonb, boolean) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. Safe Cleanup Tool (Requires Fresh Backup <= 60 min)
--    Deletes ONLY: unnumbered cancelled/stale drafts, test drafts, expired login
--    attempts (>7d), and temp storage objects. NEVER deletes ledgers, invoices,
--    payments, journals, serials, warranties, or audit_log.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._assert_fresh_backup()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_last timestamptz;
BEGIN
  SELECT last_backup_at INTO v_last FROM public.settings ORDER BY created_at ASC LIMIT 1;
  IF v_last IS NULL OR v_last < now() - interval '60 minutes' THEN
    RAISE EXCEPTION 'FRESH_BACKUP_REQUIRED: Export a fresh encrypted backup before running cleanup or migration.';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public._assert_fresh_backup() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.preview_safe_cleanup()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_settings public.settings%ROWTYPE;
  v_stale_drafts integer := 0;
  v_expired_quotes integer := 0;
  v_test_drafts integer := 0;
  v_old_login_attempts integer := 0;
  v_temp_files integer := 0;
  v_fresh boolean := false;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role <> 'super_admin' THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  v_fresh := v_settings.last_backup_at IS NOT NULL AND v_settings.last_backup_at >= now() - interval '60 minutes';

  SELECT count(*)::integer INTO v_stale_drafts
  FROM public.sales
  WHERE status = 'draft'
    AND document_number IS NULL
    AND is_test_data = false
    AND updated_at < now() - interval '30 days';

  SELECT count(*)::integer INTO v_expired_quotes
  FROM public.sales
  WHERE status = 'cancelled'
    AND document_number IS NULL;

  SELECT count(*)::integer INTO v_test_drafts
  FROM public.sales
  WHERE status IN ('draft', 'cancelled')
    AND document_number IS NULL
    AND is_test_data = true;

  SELECT count(*)::integer INTO v_old_login_attempts
  FROM public.auth_login_attempts
  WHERE attempted_at < now() - interval '7 days';

  IF to_regclass('storage.objects') IS NOT NULL THEN
    BEGIN
      EXECUTE 'SELECT count(*)::integer FROM storage.objects WHERE name LIKE ''temp/%'' AND created_at < now() - interval ''7 days'''
      INTO v_temp_files;
    EXCEPTION WHEN OTHERS THEN
      v_temp_files := 0;
    END;
  END IF;

  RETURN jsonb_build_object(
    'has_fresh_backup', v_fresh,
    'last_backup_at', v_settings.last_backup_at,
    'stale_unnumbered_drafts', v_stale_drafts,
    'cancelled_unnumbered_quotes', v_expired_quotes,
    'test_drafts', v_test_drafts,
    'old_login_attempts', v_old_login_attempts,
    'temp_storage_files', v_temp_files,
    'protected_tables', jsonb_build_array(
      'stock_movements',
      'sales (finalized & credited)',
      'payments',
      'credit_notes',
      'journal_entries',
      'journal_lines',
      'serial_numbers & warranties',
      'audit_log'
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.preview_safe_cleanup() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.preview_safe_cleanup() TO authenticated;

CREATE OR REPLACE FUNCTION public.execute_safe_cleanup(p_confirm boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text := 'system';
  v_deleted_sales integer := 0;
  v_deleted_attempts integer := 0;
  v_deleted_files integer := 0;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role <> 'super_admin' THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    v_role := 'super_admin';
  END IF;

  IF NOT COALESCE(p_confirm, false) THEN
    RAISE EXCEPTION 'CONFIRMATION_REQUIRED';
  END IF;

  PERFORM public._assert_fresh_backup();

  -- Strictly scoped deletion: ONLY unnumbered drafts/cancelled/test drafts
  WITH target_sales AS (
    SELECT id
    FROM public.sales
    WHERE document_number IS NULL
      AND (
        status = 'cancelled'
        OR (status = 'draft' AND is_test_data = true)
        OR (status = 'draft' AND updated_at < now() - interval '30 days')
      )
  ),
  del_lines AS (
    DELETE FROM public.sale_lines
    WHERE sale_id IN (SELECT id FROM target_sales)
  ),
  del_sales AS (
    DELETE FROM public.sales
    WHERE id IN (SELECT id FROM target_sales)
    RETURNING id
  )
  SELECT count(*)::integer INTO v_deleted_sales FROM del_sales;

  WITH del_att AS (
    DELETE FROM public.auth_login_attempts
    WHERE attempted_at < now() - interval '7 days'
    RETURNING id
  )
  SELECT count(*)::integer INTO v_deleted_attempts FROM del_att;

  IF to_regclass('storage.objects') IS NOT NULL THEN
    BEGIN
      EXECUTE 'WITH d AS (DELETE FROM storage.objects WHERE name LIKE ''temp/%'' AND created_at < now() - interval ''7 days'' RETURNING id) SELECT count(*)::integer FROM d'
      INTO v_deleted_files;
    EXCEPTION WHEN OTHERS THEN
      v_deleted_files := 0;
    END;
  END IF;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'SAFE_CLEANUP_EXECUTED', 'maintenance', '',
      format('Cleaned %s draft/cancelled quotes, %s expired login attempts, %s temp files', v_deleted_sales, v_deleted_attempts, v_deleted_files),
      jsonb_build_object(
        'deleted_drafts_or_cancelled', v_deleted_sales,
        'deleted_login_attempts', v_deleted_attempts,
        'deleted_temp_files', v_deleted_files
      )
    );
  END IF;

  RETURN jsonb_build_object(
    'deleted_drafts_or_cancelled', v_deleted_sales,
    'deleted_login_attempts', v_deleted_attempts,
    'deleted_temp_files', v_deleted_files
  );
END;
$$;

REVOKE ALL ON FUNCTION public.execute_safe_cleanup(boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.execute_safe_cleanup(boolean) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. Local / Firebase Legacy Migration Tool (Idempotent via legacy_id + Dry Run)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.import_legacy_batch_server(
  p_payload jsonb,
  p_dry_run boolean DEFAULT true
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
  v_errors jsonb := '[]'::jsonb;
  v_imported jsonb := '{}'::jsonb;
  v_skipped jsonb := '{}'::jsonb;
  v_rec jsonb;
  v_wh_id uuid;
  v_prod_id uuid;
  v_sup_id uuid;
  v_cust_id uuid;
  v_po_id uuid;
  v_sale_id uuid;
  v_cnt integer;
  v_skip integer;
  v_source text := CASE WHEN (p_payload ->> 'source_system') IN ('local_indexeddb', 'firebase_firestore')
    THEN p_payload ->> 'source_system' ELSE 'local_indexeddb' END;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role <> 'super_admin' THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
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

  PERFORM public._assert_fresh_backup();
  v_before := public._collect_erp_counts_and_totals();

  BEGIN
    PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);

    -- 1. Products (idempotent on legacy_id OR upper(model_number))
    v_cnt := 0; v_skip := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(p_payload -> 'products', '[]'::jsonb))
    LOOP
      BEGIN
        IF NULLIF(trim(COALESCE(v_rec ->> 'modelNumber', '')), '') IS NULL OR NULLIF(trim(COALESCE(v_rec ->> 'name', '')), '') IS NULL THEN
          RAISE EXCEPTION 'Product name and modelNumber are required';
        END IF;

        IF EXISTS (
          SELECT 1 FROM public.products
          WHERE legacy_id = (v_rec ->> 'id')
             OR upper(model_number) = upper(trim(v_rec ->> 'modelNumber'))
        ) THEN
          v_skip := v_skip + 1;
        ELSE
          v_wh_id := public._resolve_warehouse_id(COALESCE(v_rec ->> 'warehouseLocation', 'Kaliti Main Hub'));
          INSERT INTO public.products (
            legacy_id, equipment_type, name, brand, model_number, category,
            specifications, power_kva, fuel_type, manufacturer, purchase_cost_etb,
            landed_cost_etb, selling_price_etb, min_stock_level, is_serialized,
            default_warehouse_id, image_url, created_by_uid
          )
          VALUES (
            NULLIF(trim(v_rec ->> 'id'), ''),
            CASE WHEN (v_rec ->> 'equipmentType') IN ('Generator', 'Water Pump', 'Accessory') THEN v_rec ->> 'equipmentType' ELSE 'Generator' END,
            trim(v_rec ->> 'name'),
            COALESCE(NULLIF(trim(v_rec ->> 'brand'), ''), 'Generic'),
            upper(trim(v_rec ->> 'modelNumber')),
            COALESCE(NULLIF(trim(v_rec ->> 'category'), ''), 'Industrial'),
            COALESCE(v_rec ->> 'specifications', ''),
            GREATEST(0, COALESCE((v_rec ->> 'powerKva')::numeric, 0)),
            CASE WHEN (v_rec ->> 'fuelType') IN ('Diesel', 'Petrol', 'Gas', 'Dual Fuel', 'Hybrid', 'Electric', 'Solar') THEN v_rec ->> 'fuelType' ELSE 'Diesel' END,
            COALESCE(v_rec ->> 'manufacturer', ''),
            GREATEST(0, COALESCE((v_rec ->> 'purchaseCostEtb')::numeric, 0)),
            GREATEST(0, COALESCE((v_rec ->> 'purchaseCostEtb')::numeric, 0)),
            GREATEST(0, COALESCE((v_rec ->> 'sellingPriceEtb')::numeric, 0)),
            GREATEST(0, COALESCE((v_rec ->> 'minStockLevel')::integer, 1)),
            COALESCE((v_rec ->> 'isSerialized')::boolean, true),
            v_wh_id,
            COALESCE(v_rec ->> 'imageUrl', ''),
            v_actor_uid
          );
          v_cnt := v_cnt + 1;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_errors := v_errors || jsonb_build_array(jsonb_build_object(
          'entity', 'product',
          'legacyId', COALESCE(v_rec ->> 'id', ''),
          'identifier', COALESCE(v_rec ->> 'modelNumber', v_rec ->> 'name', ''),
          'error', SQLERRM
        ));
      END;
    END LOOP;
    v_imported := v_imported || jsonb_build_object('products', v_cnt);
    v_skipped := v_skipped || jsonb_build_object('products', v_skip);

    -- 2. Suppliers
    v_cnt := 0; v_skip := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(p_payload -> 'suppliers', '[]'::jsonb))
    LOOP
      BEGIN
        IF NULLIF(trim(COALESCE(v_rec ->> 'name', '')), '') IS NULL THEN
          RAISE EXCEPTION 'Supplier name is required';
        END IF;
        IF EXISTS (SELECT 1 FROM public.suppliers WHERE legacy_id = (v_rec ->> 'id')) THEN
          v_skip := v_skip + 1;
        ELSE
          INSERT INTO public.suppliers (
            legacy_id, name, country, contact_person, phone_enc, phone_last4,
            email, currency, payment_terms, total_payable_etb, created_by_uid
          )
          VALUES (
            NULLIF(trim(v_rec ->> 'id'), ''),
            trim(v_rec ->> 'name'),
            COALESCE(v_rec ->> 'country', ''),
            COALESCE(v_rec ->> 'contactPerson', ''),
            CASE WHEN NULLIF(trim(COALESCE(v_rec ->> 'phone', '')), '') IS NOT NULL
              THEN (SELECT public.encrypt_pii(trim(v_rec ->> 'phone'))) ELSE NULL END,
            right(regexp_replace(COALESCE(v_rec ->> 'phone', ''), '\D', '', 'g'), 4),
            lower(trim(COALESCE(v_rec ->> 'email', ''))),
            CASE WHEN (v_rec ->> 'currency') IN ('USD', 'EUR', 'CNY', 'AED', 'ETB') THEN v_rec ->> 'currency' ELSE 'USD' END,
            COALESCE(v_rec ->> 'paymentTerms', ''),
            GREATEST(0, COALESCE((v_rec ->> 'totalPayableEtb')::numeric, 0)),
            v_actor_uid
          );
          v_cnt := v_cnt + 1;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_errors := v_errors || jsonb_build_array(jsonb_build_object(
          'entity', 'supplier',
          'legacyId', COALESCE(v_rec ->> 'id', ''),
          'identifier', COALESCE(v_rec ->> 'name', ''),
          'error', SQLERRM
        ));
      END;
    END LOOP;
    v_imported := v_imported || jsonb_build_object('suppliers', v_cnt);
    v_skipped := v_skipped || jsonb_build_object('suppliers', v_skip);

    -- 3. Customers
    v_cnt := 0; v_skip := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(p_payload -> 'customers', '[]'::jsonb))
    LOOP
      BEGIN
        IF NULLIF(trim(COALESCE(v_rec ->> 'name', '')), '') IS NULL THEN
          RAISE EXCEPTION 'Customer name is required';
        END IF;
        IF EXISTS (SELECT 1 FROM public.customers WHERE legacy_id = (v_rec ->> 'id')) THEN
          v_skip := v_skip + 1;
        ELSE
          INSERT INTO public.customers (
            legacy_id, name, customer_type, tin_enc, tin_last4,
            phone_enc, phone_last4, email, address, credit_limit_etb, created_by_uid
          )
          VALUES (
            NULLIF(trim(v_rec ->> 'id'), ''),
            trim(v_rec ->> 'name'),
            CASE WHEN (v_rec ->> 'customerType') IN ('Corporate', 'Government', 'Individual') THEN v_rec ->> 'customerType' ELSE 'Corporate' END,
            CASE WHEN NULLIF(trim(COALESCE(v_rec ->> 'tinNumber', '')), '') IS NOT NULL
              THEN (SELECT public.encrypt_pii(trim(v_rec ->> 'tinNumber'))) ELSE NULL END,
            right(regexp_replace(COALESCE(v_rec ->> 'tinNumber', ''), '\s+', '', 'g'), 4),
            CASE WHEN NULLIF(trim(COALESCE(v_rec ->> 'phone', '')), '') IS NOT NULL
              THEN (SELECT public.encrypt_pii(trim(v_rec ->> 'phone'))) ELSE NULL END,
            right(regexp_replace(COALESCE(v_rec ->> 'phone', ''), '\D', '', 'g'), 4),
            lower(trim(COALESCE(v_rec ->> 'email', ''))),
            COALESCE(v_rec ->> 'address', ''),
            GREATEST(0, COALESCE((v_rec ->> 'creditLimitEtb')::numeric, 0)),
            v_actor_uid
          );
          v_cnt := v_cnt + 1;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_errors := v_errors || jsonb_build_array(jsonb_build_object(
          'entity', 'customer',
          'legacyId', COALESCE(v_rec ->> 'id', ''),
          'identifier', COALESCE(v_rec ->> 'name', ''),
          'error', SQLERRM
        ));
      END;
    END LOOP;
    v_imported := v_imported || jsonb_build_object('customers', v_cnt);
    v_skipped := v_skipped || jsonb_build_object('customers', v_skip);

    -- 4. Serial Units
    v_cnt := 0; v_skip := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(p_payload -> 'serialUnits', '[]'::jsonb))
    LOOP
      BEGIN
        IF NULLIF(trim(COALESCE(v_rec ->> 'serialNumber', '')), '') IS NULL THEN
          RAISE EXCEPTION 'serialNumber is required';
        END IF;
        SELECT id INTO v_prod_id FROM public.products
        WHERE legacy_id = (v_rec ->> 'productId') OR upper(model_number) = upper(trim(COALESCE(v_rec ->> 'modelNumber', '')))
        LIMIT 1;
        IF v_prod_id IS NULL THEN
          RAISE EXCEPTION 'Referenced product not found for serial %', v_rec ->> 'serialNumber';
        END IF;

        IF EXISTS (
          SELECT 1 FROM public.serial_numbers
          WHERE legacy_id = (v_rec ->> 'id') OR upper(serial_no) = upper(trim(v_rec ->> 'serialNumber'))
        ) THEN
          v_skip := v_skip + 1;
        ELSE
          v_wh_id := public._resolve_warehouse_id(COALESCE(v_rec ->> 'warehouseLocation', 'Kaliti Main Hub'));
          INSERT INTO public.serial_numbers (
            legacy_id, serial_no, product_id, warehouse_id, status,
            purchase_cost_etb, notes, created_by_uid
          )
          VALUES (
            NULLIF(trim(v_rec ->> 'id'), ''),
            upper(trim(v_rec ->> 'serialNumber')),
            v_prod_id,
            v_wh_id,
            CASE lower(COALESCE(v_rec ->> 'status', 'in_stock'))
              WHEN 'in stock' THEN 'in_stock'
              WHEN 'reserved' THEN 'reserved'
              WHEN 'in transit' THEN 'in_transit'
              WHEN 'sold' THEN 'sold'
              WHEN 'damaged' THEN 'damaged'
              WHEN 'returned' THEN 'returned'
              ELSE 'in_stock'
            END,
            GREATEST(0, COALESCE((v_rec ->> 'purchaseCostEtb')::numeric, 0)),
            COALESCE(v_rec ->> 'notes', ''),
            v_actor_uid
          );
          v_cnt := v_cnt + 1;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_errors := v_errors || jsonb_build_array(jsonb_build_object(
          'entity', 'serial_number',
          'legacyId', COALESCE(v_rec ->> 'id', ''),
          'identifier', COALESCE(v_rec ->> 'serialNumber', ''),
          'error', SQLERRM
        ));
      END;
    END LOOP;
    v_imported := v_imported || jsonb_build_object('serial_numbers', v_cnt);
    v_skipped := v_skipped || jsonb_build_object('serial_numbers', v_skip);

    -- 5. Historical Stock Movements (skip 'sale' if no stock exists yet unless valid balance; handle gracefully)
    v_cnt := 0; v_skip := 0;
    FOR v_rec IN
      SELECT value FROM jsonb_array_elements(COALESCE(p_payload -> 'movements', '[]'::jsonb)) AS value
      ORDER BY COALESCE(NULLIF(value ->> 'createdAt', '')::timestamptz, now()) ASC
    LOOP
      BEGIN
        SELECT id INTO v_prod_id FROM public.products WHERE legacy_id = (v_rec ->> 'productId') LIMIT 1;
        IF v_prod_id IS NULL THEN
          RAISE EXCEPTION 'Product % not found for movement', COALESCE(v_rec ->> 'productId', '');
        END IF;

        IF EXISTS (SELECT 1 FROM public.stock_movements WHERE legacy_id = (v_rec ->> 'id')) THEN
          v_skip := v_skip + 1;
        ELSE
          v_wh_id := public._resolve_warehouse_id(COALESCE(v_rec ->> 'fromLocation', 'Kaliti Main Hub'));
          INSERT INTO public.stock_movements (
            legacy_id, product_id, warehouse_id, movement_type, quantity_delta,
            reason, reference_code, performed_by_uid, created_at
          )
          VALUES (
            NULLIF(trim(v_rec ->> 'id'), ''),
            v_prod_id,
            v_wh_id,
            CASE WHEN (v_rec ->> 'movementType') IN ('receive', 'transfer_in', 'transfer_out', 'reserve', 'release', 'adjustment', 'sale', 'return')
              THEN v_rec ->> 'movementType' ELSE 'receive' END,
            COALESCE((v_rec ->> 'quantityDelta')::integer, 1),
            COALESCE(NULLIF(trim(v_rec ->> 'reason'), ''), 'Legacy migration intake'),
            COALESCE(v_rec ->> 'referenceCode', 'LEGACY'),
            v_actor_uid,
            COALESCE(NULLIF(v_rec ->> 'createdAt', '')::timestamptz, now())
          );
          v_cnt := v_cnt + 1;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_errors := v_errors || jsonb_build_array(jsonb_build_object(
          'entity', 'stock_movement',
          'legacyId', COALESCE(v_rec ->> 'id', ''),
          'identifier', COALESCE(v_rec ->> 'referenceCode', v_rec ->> 'productName', ''),
          'error', SQLERRM
        ));
      END;
    END LOOP;
    v_imported := v_imported || jsonb_build_object('stock_movements', v_cnt);
    v_skipped := v_skipped || jsonb_build_object('stock_movements', v_skip);

    -- 6. Historical Sales (Invoices/Quotations)
    v_cnt := 0; v_skip := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(p_payload -> 'sales', '[]'::jsonb))
    LOOP
      BEGIN
        SELECT id INTO v_cust_id FROM public.customers WHERE legacy_id = (v_rec ->> 'customerId') LIMIT 1;
        IF v_cust_id IS NULL THEN
          RAISE EXCEPTION 'Customer % not found for sale %', COALESCE(v_rec ->> 'customerId', ''), COALESCE(v_rec ->> 'documentNumber', '');
        END IF;
        IF EXISTS (
          SELECT 1 FROM public.sales
          WHERE legacy_id = (v_rec ->> 'id')
             OR (NULLIF(v_rec ->> 'documentNumber', '') IS NOT NULL AND document_number = (v_rec ->> 'documentNumber'))
        ) THEN
          v_skip := v_skip + 1;
        ELSE
          v_sale_id := pg_catalog.gen_random_uuid();
          INSERT INTO public.sales (
            id, legacy_id, document_number, doc_type, status, customer_id,
            subtotal_etb, discount_percent, tax_rate_percent, tax_amount_etb,
            total_amount_etb, paid_amount_etb, payment_account, sold_by_uid,
            registered_by_uid, finalized_at, notes, created_at
          )
          VALUES (
            v_sale_id,
            NULLIF(trim(v_rec ->> 'id'), ''),
            NULLIF(trim(COALESCE(v_rec ->> 'documentNumber', '')), ''),
            CASE WHEN (v_rec ->> 'docType') = 'Quotation' THEN 'Quotation' ELSE 'Invoice' END,
            CASE WHEN (v_rec ->> 'docType') = 'Invoice' THEN 'finalized' ELSE 'draft' END,
            v_cust_id,
            GREATEST(0, COALESCE((v_rec ->> 'subtotalEtb')::numeric, 0)),
            GREATEST(0, LEAST(100, COALESCE((v_rec ->> 'discountPercent')::numeric, 0))),
            GREATEST(0, COALESCE((v_rec ->> 'taxRatePercent')::numeric, 15)),
            GREATEST(0, COALESCE((v_rec ->> 'taxAmountEtb')::numeric, 0)),
            GREATEST(0, COALESCE((v_rec ->> 'totalAmountEtb')::numeric, 0)),
            GREATEST(0, COALESCE((v_rec ->> 'paidAmountEtb')::numeric, 0)),
            CASE WHEN (v_rec ->> 'paymentAccount') = 'Cash' THEN 'Cash' ELSE 'Bank' END,
            v_actor_uid,
            v_actor_uid,
            CASE WHEN (v_rec ->> 'docType') = 'Invoice' THEN COALESCE(NULLIF(v_rec ->> 'createdAt', '')::timestamptz, now()) ELSE NULL END,
            COALESCE(v_rec ->> 'notes', ''),
            COALESCE(NULLIF(v_rec ->> 'createdAt', '')::timestamptz, now())
          );
          -- Also migrate line items if present
          FOR v_po_id IN SELECT (NULLIF(v_rec ->> 'id', ''))::uuid WHERE false LOOP NULL; END LOOP;
          IF jsonb_typeof(v_rec -> 'items') = 'array' THEN
            INSERT INTO public.sale_lines (
              sale_id, product_id, quantity, unit_price_etb, unit_cost_etb, serial_numbers, line_total_etb
            )
            SELECT
              v_sale_id,
              p.id,
              GREATEST(1, COALESCE((it ->> 'quantity')::integer, 1)),
              GREATEST(0, COALESCE((it ->> 'unitPriceEtb')::numeric, 0)),
              GREATEST(0, COALESCE((it ->> 'unitCostEtb')::numeric, 0)),
              COALESCE(it -> 'serialNumbers', '[]'::jsonb),
              GREATEST(0, COALESCE((it ->> 'lineTotalEtb')::numeric, 0))
            FROM jsonb_array_elements(v_rec -> 'items') AS it
            JOIN public.products p
              ON p.legacy_id = (it ->> 'productId')
              OR upper(p.model_number) = upper(trim(COALESCE(it ->> 'modelNumber', '')));
          END IF;
          v_cnt := v_cnt + 1;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_errors := v_errors || jsonb_build_array(jsonb_build_object(
          'entity', 'sale',
          'legacyId', COALESCE(v_rec ->> 'id', ''),
          'identifier', COALESCE(v_rec ->> 'documentNumber', ''),
          'error', SQLERRM
        ));
      END;
    END LOOP;
    v_imported := v_imported || jsonb_build_object('sales', v_cnt);
    v_skipped := v_skipped || jsonb_build_object('sales', v_skip);

    -- 7. Expenses
    v_cnt := 0; v_skip := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(p_payload -> 'expenses', '[]'::jsonb))
    LOOP
      BEGIN
        IF EXISTS (SELECT 1 FROM public.expenses WHERE legacy_id = (v_rec ->> 'id')) THEN
          v_skip := v_skip + 1;
        ELSE
          INSERT INTO public.expenses (
            legacy_id, category, description, amount_etb, payment_method,
            account, reference_code, incurred_date, recorded_by_uid
          )
          VALUES (
            NULLIF(trim(v_rec ->> 'id'), ''),
            COALESCE(NULLIF(trim(v_rec ->> 'category'), ''), 'Other'),
            COALESCE(NULLIF(trim(v_rec ->> 'description'), ''), 'Legacy expense'),
            GREATEST(0.01, COALESCE((v_rec ->> 'amountEtb')::numeric, 0)),
            CASE WHEN (v_rec ->> 'paymentMethod') IN ('Cash', 'Bank Transfer', 'Mobile Money', 'Cheque') THEN v_rec ->> 'paymentMethod' ELSE 'Bank Transfer' END,
            CASE WHEN (v_rec ->> 'account') = 'Cash' THEN 'Cash' ELSE 'Bank' END,
            COALESCE(v_rec ->> 'referenceCode', ''),
            COALESCE(NULLIF(v_rec ->> 'incurredDate', '')::date, CURRENT_DATE),
            v_actor_uid
          );
          v_cnt := v_cnt + 1;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_errors := v_errors || jsonb_build_array(jsonb_build_object(
          'entity', 'expense',
          'legacyId', COALESCE(v_rec ->> 'id', ''),
          'identifier', COALESCE(v_rec ->> 'description', ''),
          'error', SQLERRM
        ));
      END;
    END LOOP;
    v_imported := v_imported || jsonb_build_object('expenses', v_cnt);
    v_skipped := v_skipped || jsonb_build_object('expenses', v_skip);

    v_after := public._collect_erp_counts_and_totals();

    IF COALESCE(p_dry_run, true) THEN
      RAISE EXCEPTION USING ERRCODE = 'P9999', MESSAGE = 'DRY_RUN_ROLLBACK';
    END IF;
  EXCEPTION
    WHEN SQLSTATE 'P9999' THEN
      NULL;
  END;

  IF NOT COALESCE(p_dry_run, true) THEN
    PERFORM public.refresh_stock_summary_mv();

    INSERT INTO public.migration_runs (
      source_system, dry_run, counts_before, counts_after,
      totals_before, totals_after, error_count, performed_by_uid
    )
    VALUES (
      v_source, false, v_before -> 'counts', v_after -> 'counts',
      v_before -> 'totals_etb', v_after -> 'totals_etb',
      jsonb_array_length(v_errors), v_actor_uid
    );

    IF v_uid IS NOT NULL THEN
      PERFORM public._write_audit_internal(
        v_uid, v_email, v_role,
        'LEGACY_MIGRATION_IMPORTED', 'migration', v_source,
        format('Imported legacy data from %s (errors: %s)', v_source, jsonb_array_length(v_errors)),
        jsonb_build_object('imported', v_imported, 'skipped', v_skipped)
      );
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'dry_run', COALESCE(p_dry_run, true),
    'counts_before', v_before -> 'counts',
    'totals_before', v_before -> 'totals_etb',
    'counts_after', v_after -> 'counts',
    'totals_after', v_after -> 'totals_etb',
    'imported_counts', v_imported,
    'skipped_counts', v_skipped,
    'errors', v_errors
  );
END;
$$;

REVOKE ALL ON FUNCTION public.import_legacy_batch_server(jsonb, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.import_legacy_batch_server(jsonb, boolean) TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. CSV / Excel Bulk Import RPC (Templates: products, suppliers, customers, serial_numbers)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.import_csv_entities_server(
  p_entity_type text,
  p_rows jsonb,
  p_dry_run boolean DEFAULT true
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
  v_errors jsonb := '[]'::jsonb;
  v_inserted integer := 0;
  v_skipped integer := 0;
  v_idx integer := 0;
  v_row jsonb;
  v_wh_id uuid;
  v_prod_id uuid;
  v_serial_id uuid;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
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

  IF p_entity_type NOT IN ('products', 'suppliers', 'customers', 'serial_numbers') THEN
    RAISE EXCEPTION 'INVALID_ENTITY_TYPE';
  END IF;

  v_before := public._collect_erp_counts_and_totals();

  BEGIN
    FOR v_row IN SELECT * FROM jsonb_array_elements(COALESCE(p_rows, '[]'::jsonb))
    LOOP
      v_idx := v_idx + 1;
      BEGIN
        IF p_entity_type = 'products' THEN
          IF NULLIF(trim(COALESCE(v_row ->> 'name', '')), '') IS NULL
             OR NULLIF(trim(COALESCE(v_row ->> 'model_number', '')), '') IS NULL THEN
            RAISE EXCEPTION 'name and model_number are required';
          END IF;
          IF EXISTS (SELECT 1 FROM public.products WHERE upper(model_number) = upper(trim(v_row ->> 'model_number'))) THEN
            v_skipped := v_skipped + 1;
          ELSE
            v_wh_id := public._resolve_warehouse_id(COALESCE(v_row ->> 'warehouse', 'Kaliti Main Hub'));
            INSERT INTO public.products (
              equipment_type, name, brand, model_number, category, specifications,
              power_kva, fuel_type, manufacturer, purchase_cost_etb, landed_cost_etb,
              selling_price_etb, min_stock_level, is_serialized, default_warehouse_id, created_by_uid
            )
            VALUES (
              COALESCE(NULLIF(trim(v_row ->> 'equipment_type'), ''), 'Generator'),
              trim(v_row ->> 'name'),
              COALESCE(NULLIF(trim(v_row ->> 'brand'), ''), 'Generic'),
              upper(trim(v_row ->> 'model_number')),
              COALESCE(NULLIF(trim(v_row ->> 'category'), ''), 'Industrial'),
              COALESCE(v_row ->> 'specifications', ''),
              GREATEST(0, COALESCE((v_row ->> 'power_kva')::numeric, 0)),
              COALESCE(NULLIF(trim(v_row ->> 'fuel_type'), ''), 'Diesel'),
              COALESCE(v_row ->> 'manufacturer', ''),
              GREATEST(0, COALESCE((v_row ->> 'purchase_cost_etb')::numeric, 0)),
              GREATEST(0, COALESCE((v_row ->> 'purchase_cost_etb')::numeric, 0)),
              GREATEST(0, COALESCE((v_row ->> 'selling_price_etb')::numeric, 0)),
              GREATEST(0, COALESCE((v_row ->> 'min_stock_level')::integer, 1)),
              lower(COALESCE(v_row ->> 'is_serialized', 'true')) IN ('true', '1', 'yes'),
              v_wh_id,
              v_actor_uid
            );
            v_inserted := v_inserted + 1;
          END IF;

        ELSIF p_entity_type = 'suppliers' THEN
          IF NULLIF(trim(COALESCE(v_row ->> 'name', '')), '') IS NULL THEN
            RAISE EXCEPTION 'Supplier name is required';
          END IF;
          IF EXISTS (SELECT 1 FROM public.suppliers WHERE lower(name) = lower(trim(v_row ->> 'name'))) THEN
            v_skipped := v_skipped + 1;
          ELSE
            INSERT INTO public.suppliers (
              name, country, contact_person, phone_enc, phone_last4, email,
              currency, payment_terms, total_payable_etb, created_by_uid
            )
            VALUES (
              trim(v_row ->> 'name'),
              COALESCE(v_row ->> 'country', ''),
              COALESCE(v_row ->> 'contact_person', ''),
              CASE WHEN NULLIF(trim(COALESCE(v_row ->> 'phone', '')), '') IS NOT NULL
                THEN (SELECT public.encrypt_pii(trim(v_row ->> 'phone'))) ELSE NULL END,
              right(regexp_replace(COALESCE(v_row ->> 'phone', ''), '\D', '', 'g'), 4),
              lower(trim(COALESCE(v_row ->> 'email', ''))),
              CASE WHEN upper(COALESCE(v_row ->> 'currency', 'USD')) IN ('USD', 'EUR', 'CNY', 'AED', 'ETB')
                THEN upper(v_row ->> 'currency') ELSE 'USD' END,
              COALESCE(v_row ->> 'payment_terms', ''),
              0,
              v_actor_uid
            );
            v_inserted := v_inserted + 1;
          END IF;

        ELSIF p_entity_type = 'customers' THEN
          IF NULLIF(trim(COALESCE(v_row ->> 'name', '')), '') IS NULL THEN
            RAISE EXCEPTION 'Customer name is required';
          END IF;
          INSERT INTO public.customers (
            name, customer_type, tin_enc, tin_last4, phone_enc, phone_last4,
            email, address, credit_limit_etb, created_by_uid
          )
          VALUES (
            trim(v_row ->> 'name'),
            CASE WHEN (v_row ->> 'customer_type') IN ('Corporate', 'Government', 'Individual')
              THEN v_row ->> 'customer_type' ELSE 'Corporate' END,
            CASE WHEN NULLIF(trim(COALESCE(v_row ->> 'tin_number', '')), '') IS NOT NULL
              THEN (SELECT public.encrypt_pii(trim(v_row ->> 'tin_number'))) ELSE NULL END,
            right(regexp_replace(COALESCE(v_row ->> 'tin_number', ''), '\s+', '', 'g'), 4),
            CASE WHEN NULLIF(trim(COALESCE(v_row ->> 'phone', '')), '') IS NOT NULL
              THEN (SELECT public.encrypt_pii(trim(v_row ->> 'phone'))) ELSE NULL END,
            right(regexp_replace(COALESCE(v_row ->> 'phone', ''), '\D', '', 'g'), 4),
            lower(trim(COALESCE(v_row ->> 'email', ''))),
            COALESCE(v_row ->> 'address', ''),
            GREATEST(0, COALESCE((v_row ->> 'credit_limit_etb')::numeric, 0)),
            v_actor_uid
          );
          v_inserted := v_inserted + 1;

        ELSIF p_entity_type = 'serial_numbers' THEN
          IF NULLIF(trim(COALESCE(v_row ->> 'serial_no', '')), '') IS NULL
             OR NULLIF(trim(COALESCE(v_row ->> 'model_number', '')), '') IS NULL THEN
            RAISE EXCEPTION 'serial_no and model_number are required';
          END IF;
          SELECT id INTO v_prod_id FROM public.products
          WHERE upper(model_number) = upper(trim(v_row ->> 'model_number')) LIMIT 1;
          IF v_prod_id IS NULL THEN
            RAISE EXCEPTION 'Model % does not exist', v_row ->> 'model_number';
          END IF;
          IF EXISTS (SELECT 1 FROM public.serial_numbers WHERE upper(serial_no) = upper(trim(v_row ->> 'serial_no'))) THEN
            v_skipped := v_skipped + 1;
          ELSE
            v_wh_id := public._resolve_warehouse_id(COALESCE(v_row ->> 'warehouse', 'Kaliti Main Hub'));
            INSERT INTO public.serial_numbers (
              serial_no, product_id, warehouse_id, status, purchase_cost_etb, notes, created_by_uid
            )
            VALUES (
              upper(trim(v_row ->> 'serial_no')),
              v_prod_id,
              v_wh_id,
              'in_stock',
              GREATEST(0, COALESCE((v_row ->> 'purchase_cost_etb')::numeric, 0)),
              COALESCE(v_row ->> 'notes', 'CSV bulk intake'),
              v_actor_uid
            )
            RETURNING id INTO v_serial_id;
            INSERT INTO public.stock_movements (
              product_id, warehouse_id, serial_id, movement_type, quantity_delta,
              reason, reference_code, performed_by_uid
            )
            VALUES (
              v_prod_id, v_wh_id, v_serial_id, 'receive', 1,
              'CSV bulk serial intake', upper(trim(v_row ->> 'serial_no')), v_actor_uid
            );
            v_inserted := v_inserted + 1;
          END IF;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_errors := v_errors || jsonb_build_array(jsonb_build_object(
          'row', v_idx,
          'entity', p_entity_type,
          'identifier', COALESCE(v_row ->> 'model_number', v_row ->> 'serial_no', v_row ->> 'name', ''),
          'error', SQLERRM
        ));
      END;
    END LOOP;

    v_after := public._collect_erp_counts_and_totals();

    IF COALESCE(p_dry_run, true) THEN
      RAISE EXCEPTION USING ERRCODE = 'P9999', MESSAGE = 'DRY_RUN_ROLLBACK';
    END IF;
  EXCEPTION
    WHEN SQLSTATE 'P9999' THEN
      NULL;
  END;

  IF NOT COALESCE(p_dry_run, true) THEN
    PERFORM public.refresh_stock_summary_mv();

    INSERT INTO public.migration_runs (
      source_system, dry_run, counts_before, counts_after,
      totals_before, totals_after, error_count, performed_by_uid
    )
    VALUES (
      'csv_import', false, v_before -> 'counts', v_after -> 'counts',
      v_before -> 'totals_etb', v_after -> 'totals_etb',
      jsonb_array_length(v_errors), v_actor_uid
    );

    IF v_uid IS NOT NULL THEN
      PERFORM public._write_audit_internal(
        v_uid, v_email, v_role,
        'CSV_IMPORT_EXECUTED', p_entity_type, '',
        format('CSV bulk import (%s): %s inserted, %s skipped, %s errors', p_entity_type, v_inserted, v_skipped, jsonb_array_length(v_errors)),
        jsonb_build_object('inserted', v_inserted, 'skipped', v_skipped)
      );
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'dry_run', COALESCE(p_dry_run, true),
    'entity_type', p_entity_type,
    'inserted', v_inserted,
    'skipped', v_skipped,
    'counts_before', v_before -> 'counts',
    'counts_after', v_after -> 'counts',
    'errors', v_errors
  );
END;
$$;

REVOKE ALL ON FUNCTION public.import_csv_entities_server(text, jsonb, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.import_csv_entities_server(text, jsonb, boolean) TO authenticated;
