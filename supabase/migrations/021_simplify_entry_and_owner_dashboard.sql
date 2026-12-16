-- ============================================================================
-- Migration 021: Simplify Entry Flow (Drop Access Requests) & Rebuild
-- Owner Dashboard / Drill-Down / Activity Feed RPCs
--
-- NON-DESTRUCTIVE POLICY:
--   Migrations 001..020 remain untouched.
--   Core accounting posting, inventory ledger, and RLS guarantees are preserved.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- PART A: Remove Request Access completely from schema, backup, restore, cleanup
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.submit_access_request_server(text, text, text, text, text);
DROP FUNCTION IF EXISTS public.list_access_requests_server();
DROP FUNCTION IF EXISTS public.reject_access_request_server(uuid, text);
DROP FUNCTION IF EXISTS public.approve_access_request_server(uuid, uuid, text, text, uuid);

DROP TABLE IF EXISTS public.access_request_rate_limits CASCADE;
DROP TABLE IF EXISTS public.access_requests CASCADE;

-- Redefine counts/totals helper without access_requests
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
  v_counts := pg_catalog.jsonb_build_object(
    'warehouses', (SELECT count(*) FROM public.warehouses),
    'products', (SELECT count(*) FROM public.products),
    'suppliers', (SELECT count(*) FROM public.suppliers),
    'purchase_orders', (SELECT count(*) FROM public.purchase_orders),
    'purchase_order_cost_lines', (SELECT count(*) FROM public.purchase_order_cost_lines),
    'purchase_order_receipts', (SELECT count(*) FROM public.purchase_order_receipts),
    'letters_of_credit', (SELECT count(*) FROM public.letters_of_credit),
    'customers', (SELECT count(*) FROM public.customers),
    'sales', (SELECT count(*) FROM public.sales),
    'finalized_invoices', (SELECT count(*) FROM public.sales WHERE doc_type = 'Invoice' AND status = 'finalized'),
    'payments', (SELECT count(*) FROM public.payments),
    'expenses', (SELECT count(*) FROM public.expenses),
    'serial_numbers', (SELECT count(*) FROM public.serial_numbers),
    'stock_movements', (SELECT count(*) FROM public.stock_movements),
    'credit_notes', (SELECT count(*) FROM public.credit_notes),
    'chart_of_accounts', (SELECT count(*) FROM public.chart_of_accounts),
    'accounting_periods', (SELECT count(*) FROM public.accounting_periods),
    'journal_entries', (SELECT count(*) FROM public.journal_entries),
    'warranties', (SELECT count(*) FROM public.warranties),
    'warranty_claims', (SELECT count(*) FROM public.warranty_claims),
    'service_records', (SELECT count(*) FROM public.service_records),
    'delivery_notes', (SELECT count(*) FROM public.delivery_notes),
    'delivery_note_items', (SELECT count(*) FROM public.delivery_note_items),
    'audit_log', (SELECT count(*) FROM public.audit_log)
  );

  v_totals := pg_catalog.jsonb_build_object(
    'invoiced_total_etb', COALESCE((SELECT ROUND(SUM(total_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status = 'finalized'), 0),
    'invoiced_paid_etb', COALESCE((SELECT ROUND(SUM(paid_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status = 'finalized'), 0),
    'imports_landed_etb', COALESCE((SELECT ROUND(SUM(total_landed_cost_etb), 2) FROM public.purchase_orders), 0),
    'accrued_import_costs_paid_etb', COALESCE((SELECT ROUND(SUM(paid_amount_etb), 2) FROM public.purchase_order_cost_lines), 0),
    'expenses_total_etb', COALESCE((SELECT ROUND(SUM(amount_etb), 2) FROM public.expenses), 0),
    'expenses_vat_input_etb', COALESCE((SELECT ROUND(SUM(vat_input_etb), 2) FROM public.expenses), 0),
    'journal_debit_total_etb', COALESCE((SELECT ROUND(SUM(debit_etb), 2) FROM public.journal_lines), 0),
    'journal_credit_total_etb', COALESCE((SELECT ROUND(SUM(credit_etb), 2) FROM public.journal_lines), 0),
    'lc_margin_total_etb', COALESCE((SELECT ROUND(SUM(margin_amount_etb), 2) FROM public.letters_of_credit WHERE status <> 'closed'), 0),
    'service_charges_etb', COALESCE((SELECT ROUND(SUM(charge_amount_etb), 2) FROM public.service_records), 0),
    'warranty_claim_cost_etb', COALESCE((SELECT ROUND(SUM(claim_cost_etb), 2) FROM public.warranty_claims), 0),
    'stock_on_hand_units', COALESCE((SELECT SUM(CASE WHEN movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return') THEN quantity_delta ELSE 0 END) FROM public.stock_movements), 0)
  );

  RETURN pg_catalog.jsonb_build_object('counts', v_counts, 'totals_etb', v_totals);
END;
$$;

REVOKE ALL ON FUNCTION public._collect_erp_counts_and_totals() FROM PUBLIC, anon, authenticated;

-- Redefine full encrypted backup export without access_requests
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

  v_payload := pg_catalog.jsonb_build_object(
    'format', 'BEU_ERP_BACKUP_V1',
    'exported_at', now(),
    'exported_by', v_email,
    'counts', v_summary -> 'counts',
    'totals_etb', v_summary -> 'totals_etb',
    'tables', pg_catalog.jsonb_build_object(
      'companies', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', id, 'company_name', company_name, 'business_subtitle', business_subtitle,
          'logo_url', logo_url, 'company_email', company_email, 'registration_number', registration_number,
          'phone_enc_b64', pg_catalog.encode(phone_enc, 'base64'), 'phone_last4', phone_last4,
          'address', address, 'is_configured', is_configured, 'created_at', created_at, 'updated_at', updated_at
        )) FROM public.companies
      ), '[]'::jsonb),
      'settings', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', id, 'company_id', company_id, 'vat_rate_percent', vat_rate_percent,
          'vat_input_enabled', vat_input_enabled,
          'disable_legacy_offline_modes', disable_legacy_offline_modes,
          'default_currency', default_currency, 'quote_expiry_hours', quote_expiry_hours,
          'max_unapproved_discount_percent', max_unapproved_discount_percent,
          'period_lock_before', period_lock_before,
          'warranty_start_mode', warranty_start_mode,
          'warranty_replacement_mode', warranty_replacement_mode,
          'landed_cost_allocation_method', landed_cost_allocation_method,
          'backup_public_key_pem', backup_public_key_pem
        )) FROM public.settings
      ), '[]'::jsonb),
      'chart_of_accounts', COALESCE((SELECT jsonb_agg(to_jsonb(coa)) FROM public.chart_of_accounts coa), '[]'::jsonb),
      'accounting_periods', COALESCE((SELECT jsonb_agg(to_jsonb(ap)) FROM public.accounting_periods ap), '[]'::jsonb),
      'warehouses', COALESCE((SELECT jsonb_agg(to_jsonb(w)) FROM public.warehouses w), '[]'::jsonb),
      'products', COALESCE((SELECT jsonb_agg(to_jsonb(p)) FROM public.products p), '[]'::jsonb),
      'suppliers', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', id, 'legacy_id', legacy_id, 'name', name, 'country', country,
          'contact_person', contact_person, 'phone_enc_b64', pg_catalog.encode(phone_enc, 'base64'),
          'phone_last4', phone_last4, 'email', email, 'bank_lc_enc_b64', pg_catalog.encode(bank_lc_enc, 'base64'),
          'currency', currency, 'payment_terms', payment_terms, 'total_payable_etb', total_payable_etb,
          'created_by_uid', created_by_uid, 'created_at', created_at, 'updated_at', updated_at
        )) FROM public.suppliers
      ), '[]'::jsonb),
      'purchase_orders', COALESCE((SELECT jsonb_agg(to_jsonb(po)) FROM public.purchase_orders po), '[]'::jsonb),
      'purchase_order_lines', COALESCE((SELECT jsonb_agg(to_jsonb(pol)) FROM public.purchase_order_lines pol), '[]'::jsonb),
      'purchase_order_cost_lines', COALESCE((SELECT jsonb_agg(to_jsonb(pocl)) FROM public.purchase_order_cost_lines pocl), '[]'::jsonb),
      'purchase_order_receipts', COALESCE((SELECT jsonb_agg(to_jsonb(por)) FROM public.purchase_order_receipts por), '[]'::jsonb),
      'purchase_order_receipt_lines', COALESCE((SELECT jsonb_agg(to_jsonb(porl)) FROM public.purchase_order_receipt_lines porl), '[]'::jsonb),
      'letters_of_credit', COALESCE((SELECT jsonb_agg(to_jsonb(lc)) FROM public.letters_of_credit lc), '[]'::jsonb),
      'customers', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', id, 'legacy_id', legacy_id, 'name', name, 'customer_type', customer_type,
          'tin_enc_b64', pg_catalog.encode(tin_enc, 'base64'), 'tin_last4', tin_last4,
          'phone_enc_b64', pg_catalog.encode(phone_enc, 'base64'), 'phone_last4', phone_last4,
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
      'journal_entries', COALESCE((
        SELECT jsonb_agg(to_jsonb(je) ORDER BY (je.reversed_entry_id IS NOT NULL) ASC, je.created_at ASC)
        FROM public.journal_entries je
      ), '[]'::jsonb),
      'journal_lines', COALESCE((SELECT jsonb_agg(to_jsonb(jl)) FROM public.journal_lines jl), '[]'::jsonb),
      'delivery_notes', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', dn.id, 'dn_number', dn.dn_number, 'sale_id', dn.sale_id,
          'customer_id', dn.customer_id, 'warehouse_id', dn.warehouse_id,
          'branch_code', dn.branch_code, 'status', dn.status,
          'vehicle_plate', dn.vehicle_plate, 'driver_name', dn.driver_name,
          'delivery_address', dn.delivery_address, 'dispatched_at', dn.dispatched_at,
          'delivered_at', dn.delivered_at, 'receiver_name', dn.receiver_name,
          'receiver_phone_enc_b64', pg_catalog.encode(dn.receiver_phone_enc, 'base64'),
          'receiver_phone_last4', dn.receiver_phone_last4,
          'delivery_note_remarks', dn.delivery_note_remarks,
          'cancelled_reason', dn.cancelled_reason, 'cancelled_by_uid', dn.cancelled_by_uid,
          'cancelled_at', dn.cancelled_at, 'prepared_by_uid', dn.prepared_by_uid,
          'confirmed_by_uid', dn.confirmed_by_uid, 'created_at', dn.created_at, 'updated_at', dn.updated_at
        )) FROM public.delivery_notes dn
      ), '[]'::jsonb),
      'delivery_note_items', COALESCE((SELECT jsonb_agg(to_jsonb(dni)) FROM public.delivery_note_items dni), '[]'::jsonb),
      'warranties', COALESCE((SELECT jsonb_agg(to_jsonb(wr)) FROM public.warranties wr), '[]'::jsonb),
      'warranty_claims', COALESCE((SELECT jsonb_agg(to_jsonb(wc)) FROM public.warranty_claims wc), '[]'::jsonb),
      'service_records', COALESCE((SELECT jsonb_agg(to_jsonb(sr)) FROM public.service_records sr), '[]'::jsonb),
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
      'Generated full encrypted ERP backup snapshot (Migration 021)',
      v_summary -> 'counts'
    );
  END IF;

  RETURN v_payload;
END;
$$;

REVOKE ALL ON FUNCTION public.export_full_erp_backup_payload() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.export_full_erp_backup_payload() TO authenticated;

-- Redefine restore without access_requests (safely ignores legacy access_requests key if restoring older snapshot)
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
    OR EXISTS (SELECT 1 FROM public.warranties)
    OR EXISTS (SELECT 1 FROM public.delivery_notes)
    OR EXISTS (SELECT 1 FROM public.journal_entries)
    OR EXISTS (SELECT 1 FROM public.letters_of_credit)
  ) INTO v_has_existing_data;

  IF NOT COALESCE(p_dry_run, true) AND v_has_existing_data AND NOT COALESCE(p_confirm_overwrite, false) THEN
    RAISE EXCEPTION 'TARGET_WORKSPACE_NOT_EMPTY: Target database already contains company or ERP records. Set p_confirm_overwrite = true to merge/restore into a non-empty database.';
  END IF;

  v_before := public._collect_erp_counts_and_totals();

  BEGIN
    PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
    PERFORM pg_catalog.set_config('app.trusted_restore_rpc', 'true', true);
    PERFORM public._issue_internal_rpc_guard('restore', 'app.trusted_restore_nonce');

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

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'settings', '[]'::jsonb)) LIMIT 1
    LOOP
      IF EXISTS (SELECT 1 FROM public.settings) THEN
        UPDATE public.settings
        SET vat_rate_percent = COALESCE((v_rec ->> 'vat_rate_percent')::numeric, vat_rate_percent),
            vat_input_enabled = COALESCE((v_rec ->> 'vat_input_enabled')::boolean, vat_input_enabled),
            disable_legacy_offline_modes = COALESCE((v_rec ->> 'disable_legacy_offline_modes')::boolean, disable_legacy_offline_modes),
            default_currency = COALESCE(NULLIF(v_rec ->> 'default_currency', ''), default_currency),
            quote_expiry_hours = COALESCE((v_rec ->> 'quote_expiry_hours')::integer, quote_expiry_hours),
            max_unapproved_discount_percent = COALESCE((v_rec ->> 'max_unapproved_discount_percent')::numeric, max_unapproved_discount_percent),
            period_lock_before = NULLIF(v_rec ->> 'period_lock_before', '')::date,
            warranty_start_mode = COALESCE(NULLIF(v_rec ->> 'warranty_start_mode', ''), warranty_start_mode),
            warranty_replacement_mode = COALESCE(NULLIF(v_rec ->> 'warranty_replacement_mode', ''), warranty_replacement_mode),
            landed_cost_allocation_method = COALESCE(NULLIF(v_rec ->> 'landed_cost_allocation_method', ''), landed_cost_allocation_method),
            backup_public_key_pem = COALESCE(NULLIF(backup_public_key_pem, ''), COALESCE(v_rec ->> 'backup_public_key_pem', '')),
            updated_by_uid = COALESCE(v_actor_uid, updated_by_uid);
      ELSIF v_target_company_id IS NOT NULL THEN
        INSERT INTO public.settings (
          id, company_id, vat_rate_percent, vat_input_enabled, disable_legacy_offline_modes,
          default_currency, quote_expiry_hours, max_unapproved_discount_percent, period_lock_before,
          warranty_start_mode, warranty_replacement_mode, landed_cost_allocation_method,
          backup_public_key_pem, updated_by_uid
        )
        VALUES (
          (v_rec ->> 'id')::uuid,
          v_target_company_id,
          COALESCE((v_rec ->> 'vat_rate_percent')::numeric, 15.00),
          COALESCE((v_rec ->> 'vat_input_enabled')::boolean, false),
          COALESCE((v_rec ->> 'disable_legacy_offline_modes')::boolean, false),
          COALESCE(NULLIF(v_rec ->> 'default_currency', ''), 'ETB'),
          COALESCE((v_rec ->> 'quote_expiry_hours')::integer, 48),
          COALESCE((v_rec ->> 'max_unapproved_discount_percent')::numeric, 5.00),
          NULLIF(v_rec ->> 'period_lock_before', '')::date,
          COALESCE(NULLIF(v_rec ->> 'warranty_start_mode', ''), 'sale'),
          COALESCE(NULLIF(v_rec ->> 'warranty_replacement_mode', ''), 'carry_over'),
          COALESCE(NULLIF(v_rec ->> 'landed_cost_allocation_method', ''), 'value'),
          COALESCE(v_rec ->> 'backup_public_key_pem', ''),
          v_actor_uid
        )
        ON CONFLICT (id) DO NOTHING;
      END IF;
    END LOOP;

    SELECT company_id INTO v_target_company_id FROM public.settings ORDER BY created_at ASC LIMIT 1;

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'chart_of_accounts', '[]'::jsonb))
    LOOP
      INSERT INTO public.chart_of_accounts (
        code, name, name_am, account_type, normal_balance, is_system, is_active, description, created_by_uid
      )
      VALUES (
        v_rec ->> 'code', v_rec ->> 'name', COALESCE(v_rec ->> 'name_am', ''),
        v_rec ->> 'account_type', v_rec ->> 'normal_balance',
        COALESCE((v_rec ->> 'is_system')::boolean, false),
        COALESCE((v_rec ->> 'is_active')::boolean, true),
        COALESCE(v_rec ->> 'description', ''),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid)
      )
      ON CONFLICT (code) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('chart_of_accounts', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'accounting_periods', '[]'::jsonb))
    LOOP
      INSERT INTO public.accounting_periods (
        period_year, period_month, status, closed_by_uid, closed_at,
        reopened_by_uid, reopened_at, reopen_reason, notes
      )
      VALUES (
        (v_rec ->> 'period_year')::integer, (v_rec ->> 'period_month')::integer,
        COALESCE(v_rec ->> 'status', 'open'),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'closed_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'closed_at', '')::timestamptz,
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'reopened_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'reopened_at', '')::timestamptz,
        COALESCE(v_rec ->> 'reopen_reason', ''), COALESCE(v_rec ->> 'notes', '')
      )
      ON CONFLICT (period_year, period_month) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('accounting_periods', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'warehouses', '[]'::jsonb))
    LOOP
      SELECT id INTO v_existing_wh_id FROM public.warehouses
      WHERE id = (v_rec ->> 'id')::uuid OR upper(code) = upper(COALESCE(v_rec ->> 'code', '')) LIMIT 1;
      IF v_existing_wh_id IS NOT NULL THEN
        v_wh_map := v_wh_map || jsonb_build_object(v_rec ->> 'id', v_existing_wh_id::text);
      ELSE
        INSERT INTO public.warehouses (id, code, name, region, is_active, legacy_id)
        VALUES ((v_rec ->> 'id')::uuid, v_rec ->> 'code', v_rec ->> 'name', COALESCE(v_rec ->> 'region', 'Addis Ababa'), COALESCE((v_rec ->> 'is_active')::boolean, true), v_rec ->> 'legacy_id')
        ON CONFLICT DO NOTHING;
        v_wh_map := v_wh_map || jsonb_build_object(v_rec ->> 'id', v_rec ->> 'id');
      END IF;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('warehouses', v_cnt);

    SELECT id INTO v_wh_default FROM public.warehouses ORDER BY created_at ASC LIMIT 1;

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'products', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'default_warehouse_id', '');
      v_resolved_wh_id := COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default);
      INSERT INTO public.products (
        id, equipment_type, name, brand, model_number, category, specifications,
        power_kva, fuel_type, manufacturer, purchase_cost_etb, purchase_cost_exact_etb, landed_cost_etb,
        selling_price_etb, min_stock_level, is_serialized, weight_kg, default_warehouse_id,
        image_url, default_warranty_months, service_interval_months,
        service_interval_hours, legacy_id, created_by_uid
      )
      VALUES (
        (v_rec ->> 'id')::uuid, COALESCE(v_rec ->> 'equipment_type', 'Generator'), v_rec ->> 'name', v_rec ->> 'brand',
        v_rec ->> 'model_number', v_rec ->> 'category', COALESCE(v_rec ->> 'specifications', ''),
        COALESCE((v_rec ->> 'power_kva')::numeric, 0), COALESCE(v_rec ->> 'fuel_type', 'Diesel'),
        COALESCE(v_rec ->> 'manufacturer', ''), COALESCE((v_rec ->> 'purchase_cost_etb')::numeric, 0),
        NULLIF(v_rec ->> 'purchase_cost_exact_etb', '')::numeric,
        COALESCE((v_rec ->> 'landed_cost_etb')::numeric, 0), COALESCE((v_rec ->> 'selling_price_etb')::numeric, 0),
        COALESCE((v_rec ->> 'min_stock_level')::integer, 1), COALESCE((v_rec ->> 'is_serialized')::boolean, true),
        COALESCE((v_rec ->> 'weight_kg')::numeric, 0), v_resolved_wh_id, COALESCE(v_rec ->> 'image_url', ''),
        COALESCE((v_rec ->> 'default_warranty_months')::integer, 12), NULLIF(v_rec ->> 'service_interval_months', '')::integer,
        NULLIF(v_rec ->> 'service_interval_hours', '')::integer, v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid)
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('products', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'suppliers', '[]'::jsonb))
    LOOP
      INSERT INTO public.suppliers (
        id, name, country, contact_person, phone_enc, phone_last4, email,
        bank_lc_enc, currency, payment_terms, total_payable_etb, legacy_id, created_by_uid
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'name', COALESCE(v_rec ->> 'country', ''), COALESCE(v_rec ->> 'contact_person', ''),
        CASE WHEN NULLIF(v_rec ->> 'phone_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'phone_enc_b64', 'base64') ELSE NULL END,
        COALESCE(v_rec ->> 'phone_last4', ''), COALESCE(v_rec ->> 'email', ''),
        CASE WHEN NULLIF(v_rec ->> 'bank_lc_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'bank_lc_enc_b64', 'base64') ELSE NULL END,
        COALESCE(v_rec ->> 'currency', 'USD'), COALESCE(v_rec ->> 'payment_terms', ''),
        COALESCE((v_rec ->> 'total_payable_etb')::numeric, 0), v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid)
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('suppliers', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'customers', '[]'::jsonb))
    LOOP
      INSERT INTO public.customers (
        id, name, customer_type, tin_enc, tin_last4, phone_enc, phone_last4,
        email, address, credit_limit_etb, legacy_id, created_by_uid
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'name', COALESCE(v_rec ->> 'customer_type', 'Corporate'),
        CASE WHEN NULLIF(v_rec ->> 'tin_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'tin_enc_b64', 'base64') ELSE NULL END,
        COALESCE(v_rec ->> 'tin_last4', ''),
        CASE WHEN NULLIF(v_rec ->> 'phone_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'phone_enc_b64', 'base64') ELSE NULL END,
        COALESCE(v_rec ->> 'phone_last4', ''), COALESCE(v_rec ->> 'email', ''), COALESCE(v_rec ->> 'address', ''),
        COALESCE((v_rec ->> 'credit_limit_etb')::numeric, 0), v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid)
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('customers', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'purchase_orders', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default);
      INSERT INTO public.purchase_orders (
        id, po_number, supplier_id, warehouse_id, status, currency, exchange_rate_to_etb,
        foreign_total, paid_foreign, freight_cost_etb, customs_duty_etb, clearing_cost_etb,
        port_charges_etb, other_costs_etb, allocation_method, subtotal_etb, total_landed_cost_etb,
        paid_amount_etb, notes, legacy_id, created_by_uid, received_at, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'po_number', (v_rec ->> 'supplier_id')::uuid, v_resolved_wh_id,
        COALESCE(v_rec ->> 'status', 'Ordered'), COALESCE(v_rec ->> 'currency', 'USD'),
        COALESCE((v_rec ->> 'exchange_rate_to_etb')::numeric, 1), COALESCE((v_rec ->> 'foreign_total')::numeric, 0),
        COALESCE((v_rec ->> 'paid_foreign')::numeric, 0), COALESCE((v_rec ->> 'freight_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'customs_duty_etb')::numeric, 0), COALESCE((v_rec ->> 'clearing_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'port_charges_etb')::numeric, 0), COALESCE((v_rec ->> 'other_costs_etb')::numeric, 0),
        COALESCE(v_rec ->> 'allocation_method', 'value'), COALESCE((v_rec ->> 'subtotal_etb')::numeric, 0),
        COALESCE((v_rec ->> 'total_landed_cost_etb')::numeric, 0), COALESCE((v_rec ->> 'paid_amount_etb')::numeric, 0),
        COALESCE(v_rec ->> 'notes', ''), v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid),
        NULLIF(v_rec ->> 'received_at', '')::timestamptz, COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('purchase_orders', v_cnt);

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'purchase_order_lines', '[]'::jsonb))
    LOOP
      INSERT INTO public.purchase_order_lines (
        id, purchase_order_id, product_id, quantity, received_quantity, unit_foreign_cost,
        unit_landed_cost_etb, allocated_overhead_etb, line_landed_total_etb, received_landed_etb, received_serials
      )
      VALUES (
        (v_rec ->> 'id')::uuid, (v_rec ->> 'purchase_order_id')::uuid, (v_rec ->> 'product_id')::uuid,
        (v_rec ->> 'quantity')::integer, COALESCE((v_rec ->> 'received_quantity')::integer, 0),
        COALESCE((v_rec ->> 'unit_foreign_cost')::numeric, 0), COALESCE((v_rec ->> 'unit_landed_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'allocated_overhead_etb')::numeric, 0), COALESCE((v_rec ->> 'line_landed_total_etb')::numeric, 0),
        COALESCE((v_rec ->> 'received_landed_etb')::numeric, 0), COALESCE(v_rec -> 'received_serials', '[]'::jsonb)
      ) ON CONFLICT (id) DO NOTHING;
    END LOOP;

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'purchase_order_cost_lines', '[]'::jsonb))
    LOOP
      INSERT INTO public.purchase_order_cost_lines (
        id, purchase_order_id, cost_type, description, amount_etb, vat_input_etb,
        paid_amount_etb, paid_vat_input_etb, paid_at, payment_account, payment_reference,
        currency, foreign_amount, exchange_rate, allocation_method, created_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, (v_rec ->> 'purchase_order_id')::uuid, v_rec ->> 'cost_type',
        COALESCE(v_rec ->> 'description', ''), COALESCE((v_rec ->> 'amount_etb')::numeric, 0),
        COALESCE((v_rec ->> 'vat_input_etb')::numeric, 0),
        COALESCE((v_rec ->> 'paid_amount_etb')::numeric, 0),
        COALESCE((v_rec ->> 'paid_vat_input_etb')::numeric, 0),
        NULLIF(v_rec ->> 'paid_at', '')::timestamptz,
        NULLIF(v_rec ->> 'payment_account', ''),
        COALESCE(v_rec ->> 'payment_reference', ''),
        COALESCE(v_rec ->> 'currency', 'ETB'), COALESCE((v_rec ->> 'foreign_amount')::numeric, 0),
        COALESCE((v_rec ->> 'exchange_rate')::numeric, 1), COALESCE(v_rec ->> 'allocation_method', 'value'),
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
    END LOOP;

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'purchase_order_receipts', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default);
      INSERT INTO public.purchase_order_receipts (
        id, receipt_number, purchase_order_id, warehouse_id, received_date,
        subtotal_landed_etb, merchandise_etb, overhead_etb, notes, received_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'receipt_number', (v_rec ->> 'purchase_order_id')::uuid, v_resolved_wh_id,
        COALESCE(NULLIF(v_rec ->> 'received_date', '')::date, CURRENT_DATE),
        COALESCE((v_rec ->> 'subtotal_landed_etb')::numeric, 0),
        COALESCE((v_rec ->> 'merchandise_etb')::numeric, 0),
        COALESCE((v_rec ->> 'overhead_etb')::numeric, 0),
        COALESCE(v_rec ->> 'notes', ''),
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'received_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
    END LOOP;

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'purchase_order_receipt_lines', '[]'::jsonb))
    LOOP
      INSERT INTO public.purchase_order_receipt_lines (
        id, receipt_id, po_line_id, product_id, quantity_received,
        unit_landed_cost_etb, line_landed_cost_etb, serial_numbers, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, (v_rec ->> 'receipt_id')::uuid, (v_rec ->> 'po_line_id')::uuid, (v_rec ->> 'product_id')::uuid,
        (v_rec ->> 'quantity_received')::integer, COALESCE((v_rec ->> 'unit_landed_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'line_landed_cost_etb')::numeric, 0), COALESCE(v_rec -> 'serial_numbers', '[]'::jsonb),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
    END LOOP;

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'letters_of_credit', '[]'::jsonb))
    LOOP
      INSERT INTO public.letters_of_credit (
        id, lc_number, purchase_order_id, supplier_id, issuing_bank, currency,
        lc_amount_foreign, exchange_rate_to_etb, margin_percent, margin_amount_etb,
        margin_posted, status, issue_date, expiry_date, notes, created_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'lc_number', NULLIF(v_rec ->> 'purchase_order_id', '')::uuid,
        (v_rec ->> 'supplier_id')::uuid, v_rec ->> 'issuing_bank', v_rec ->> 'currency',
        (v_rec ->> 'lc_amount_foreign')::numeric, (v_rec ->> 'exchange_rate_to_etb')::numeric,
        COALESCE((v_rec ->> 'margin_percent')::numeric, 0), COALESCE((v_rec ->> 'margin_amount_etb')::numeric, 0),
        COALESCE((v_rec ->> 'margin_posted')::boolean, false), COALESCE(v_rec ->> 'status', 'opened'),
        COALESCE(NULLIF(v_rec ->> 'issue_date', '')::date, CURRENT_DATE), (v_rec ->> 'expiry_date')::date,
        COALESCE(v_rec ->> 'notes', ''),
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('letters_of_credit', v_cnt);

    v_cnt := 0;
    FOR v_rec IN
      SELECT value FROM jsonb_array_elements(COALESCE(v_tables -> 'sales', '[]'::jsonb)) AS value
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
        (v_rec ->> 'id')::uuid, COALESCE((v_rec ->> 'draft_token')::uuid, pg_catalog.gen_random_uuid()),
        v_rec ->> 'document_number', v_rec ->> 'doc_type', COALESCE(v_rec ->> 'status', 'draft'),
        (v_rec ->> 'customer_id')::uuid, COALESCE(v_rec ->> 'branch_code', 'HQ'),
        NULLIF(v_rec ->> 'credit_note_for_sale_id', '')::uuid,
        COALESCE((v_rec ->> 'subtotal_etb')::numeric, 0), COALESCE((v_rec ->> 'discount_percent')::numeric, 0),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'discount_approved_by', '')::uuid),
        COALESCE((v_rec ->> 'tax_rate_percent')::numeric, 15), COALESCE((v_rec ->> 'tax_amount_etb')::numeric, 0),
        COALESCE((v_rec ->> 'total_amount_etb')::numeric, 0), COALESCE((v_rec ->> 'paid_amount_etb')::numeric, 0),
        v_rec ->> 'payment_account',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'sold_by_uid', '')::uuid), v_actor_uid),
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'registered_by_uid', '')::uuid), v_actor_uid),
        NULLIF(v_rec ->> 'expires_at', '')::timestamptz, NULLIF(v_rec ->> 'finalized_at', '')::timestamptz,
        COALESCE(v_rec ->> 'notes', ''), COALESCE((v_rec ->> 'is_test_data')::boolean, false),
        v_rec ->> 'client_idempotency_key', v_rec ->> 'legacy_id',
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('sales', v_cnt);

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'sale_lines', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := CASE WHEN v_old_wh_id IS NULL THEN NULL ELSE COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default) END;
      INSERT INTO public.sale_lines (
        id, sale_id, product_id, warehouse_id, quantity, unit_price_etb, unit_cost_etb, unit_cost_exact_etb, serial_numbers, line_total_etb
      )
      VALUES (
        (v_rec ->> 'id')::uuid, (v_rec ->> 'sale_id')::uuid, (v_rec ->> 'product_id')::uuid, v_resolved_wh_id,
        (v_rec ->> 'quantity')::integer, COALESCE((v_rec ->> 'unit_price_etb')::numeric, 0),
        COALESCE((v_rec ->> 'unit_cost_etb')::numeric, 0),
        NULLIF(v_rec ->> 'unit_cost_exact_etb', '')::numeric,
        COALESCE(v_rec -> 'serial_numbers', '[]'::jsonb),
        COALESCE((v_rec ->> 'line_total_etb')::numeric, 0)
      ) ON CONFLICT (id) DO NOTHING;
    END LOOP;

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'serial_numbers', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default);
      INSERT INTO public.serial_numbers (
        id, serial_no, product_id, warehouse_id, status, purchase_cost_etb,
        reserved_doc_id, reserved_expires_at, sold_sale_id, warranty_starts_at,
        warranty_months, running_hours, next_service_date, supplier_po_id,
        notes, legacy_id, created_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'serial_no', (v_rec ->> 'product_id')::uuid, v_resolved_wh_id,
        COALESCE(v_rec ->> 'status', 'in_stock'), COALESCE((v_rec ->> 'purchase_cost_etb')::numeric, 0),
        NULLIF(v_rec ->> 'reserved_doc_id', '')::uuid, NULLIF(v_rec ->> 'reserved_expires_at', '')::timestamptz,
        NULLIF(v_rec ->> 'sold_sale_id', '')::uuid, NULLIF(v_rec ->> 'warranty_starts_at', '')::timestamptz,
        COALESCE((v_rec ->> 'warranty_months')::integer, 12), COALESCE((v_rec ->> 'running_hours')::integer, 0),
        NULLIF(v_rec ->> 'next_service_date', '')::date, NULLIF(v_rec ->> 'supplier_po_id', '')::uuid,
        COALESCE(v_rec ->> 'notes', ''), v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('serial_numbers', v_cnt);

    v_cnt := 0;
    FOR v_rec IN
      SELECT value FROM jsonb_array_elements(COALESCE(v_tables -> 'stock_movements', '[]'::jsonb)) AS value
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
        (v_rec ->> 'id')::uuid, (v_rec ->> 'product_id')::uuid, v_resolved_wh_id,
        CASE WHEN NULLIF(v_rec ->> 'target_warehouse_id', '') IS NULL THEN NULL ELSE COALESCE(NULLIF(v_wh_map ->> (v_rec ->> 'target_warehouse_id'), '')::uuid, (v_rec ->> 'target_warehouse_id')::uuid) END,
        NULLIF(v_rec ->> 'serial_id', '')::uuid, v_rec ->> 'movement_type', (v_rec ->> 'quantity_delta')::integer,
        COALESCE(v_rec ->> 'reason', ''), COALESCE(v_rec ->> 'reference_code', ''), NULLIF(v_rec ->> 'document_id', '')::uuid,
        v_rec ->> 'legacy_id', COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'performed_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('stock_movements', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'credit_notes', '[]'::jsonb))
    LOOP
      INSERT INTO public.credit_notes (
        id, credit_note_number, original_sale_id, customer_id, branch_code,
        subtotal_etb, tax_amount_etb, total_amount_etb, refund_amount_etb,
        refund_account, restocked, reason, issued_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'credit_note_number', (v_rec ->> 'original_sale_id')::uuid,
        (v_rec ->> 'customer_id')::uuid, COALESCE(v_rec ->> 'branch_code', 'HQ'),
        COALESCE((v_rec ->> 'subtotal_etb')::numeric, 0), COALESCE((v_rec ->> 'tax_amount_etb')::numeric, 0),
        COALESCE((v_rec ->> 'total_amount_etb')::numeric, 0), COALESCE((v_rec ->> 'refund_amount_etb')::numeric, 0),
        v_rec ->> 'refund_account', COALESCE((v_rec ->> 'restocked')::boolean, true), COALESCE(v_rec ->> 'reason', ''),
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'issued_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('credit_notes', v_cnt);

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'credit_note_lines', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := CASE WHEN v_old_wh_id IS NULL THEN NULL ELSE COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default) END;
      INSERT INTO public.credit_note_lines (
        id, credit_note_id, product_id, warehouse_id, quantity, unit_price_etb,
        unit_cost_etb, serial_numbers, line_total_etb, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, (v_rec ->> 'credit_note_id')::uuid, (v_rec ->> 'product_id')::uuid, v_resolved_wh_id,
        (v_rec ->> 'quantity')::integer, COALESCE((v_rec ->> 'unit_price_etb')::numeric, 0),
        COALESCE((v_rec ->> 'unit_cost_etb')::numeric, 0), COALESCE(v_rec -> 'serial_numbers', '[]'::jsonb),
        COALESCE((v_rec ->> 'line_total_etb')::numeric, 0), COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
    END LOOP;

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'payments', '[]'::jsonb))
    LOOP
      INSERT INTO public.payments (
        id, direction, sale_id, purchase_order_id, amount_etb, payment_method,
        account, reference_code, currency, foreign_amount, exchange_rate_to_etb,
        realized_fx_gain_loss_etb, legacy_id, recorded_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'direction', NULLIF(v_rec ->> 'sale_id', '')::uuid,
        NULLIF(v_rec ->> 'purchase_order_id', '')::uuid, (v_rec ->> 'amount_etb')::numeric,
        v_rec ->> 'payment_method', v_rec ->> 'account', COALESCE(v_rec ->> 'reference_code', ''),
        COALESCE(v_rec ->> 'currency', 'ETB'), COALESCE((v_rec ->> 'foreign_amount')::numeric, 0),
        COALESCE((v_rec ->> 'exchange_rate_to_etb')::numeric, 1), COALESCE((v_rec ->> 'realized_fx_gain_loss_etb')::numeric, 0),
        v_rec ->> 'legacy_id', COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'recorded_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('payments', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'expenses', '[]'::jsonb))
    LOOP
      INSERT INTO public.expenses (
        id, category, description, amount_etb, vat_input_etb, payment_method, account,
        reference_code, incurred_date, legacy_id, recorded_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'category', v_rec ->> 'description', (v_rec ->> 'amount_etb')::numeric,
        COALESCE((v_rec ->> 'vat_input_etb')::numeric, 0), v_rec ->> 'payment_method', v_rec ->> 'account',
        COALESCE(v_rec ->> 'reference_code', ''), (v_rec ->> 'incurred_date')::date, v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'recorded_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('expenses', v_cnt);

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'cash_bank_ledger', '[]'::jsonb))
    LOOP
      INSERT INTO public.cash_bank_ledger (
        id, account, entry_type, source_type, source_id, reference, description, amount_etb, legacy_id, recorded_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'account', v_rec ->> 'entry_type', v_rec ->> 'source_type',
        NULLIF(v_rec ->> 'source_id', '')::uuid, COALESCE(v_rec ->> 'reference', ''), COALESCE(v_rec ->> 'description', ''),
        (v_rec ->> 'amount_etb')::numeric, v_rec ->> 'legacy_id',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'recorded_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
    END LOOP;

    v_cnt := 0;
    FOR v_rec IN
      SELECT value FROM jsonb_array_elements(COALESCE(v_tables -> 'journal_entries', '[]'::jsonb)) AS value
      ORDER BY (value ->> 'reversed_entry_id' IS NOT NULL) ASC, COALESCE(NULLIF(value ->> 'created_at', '')::timestamptz, now()) ASC
    LOOP
      INSERT INTO public.journal_entries (
        id, entry_number, source_type, source_id, entry_date, description, reversed_entry_id, is_test_data, posted_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'entry_number', v_rec ->> 'source_type', (v_rec ->> 'source_id')::uuid,
        (v_rec ->> 'entry_date')::date, v_rec ->> 'description', NULLIF(v_rec ->> 'reversed_entry_id', '')::uuid,
        COALESCE((v_rec ->> 'is_test_data')::boolean, false),
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'posted_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('journal_entries', v_cnt);

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'journal_lines', '[]'::jsonb))
    LOOP
      INSERT INTO public.journal_lines (id, journal_entry_id, account_code, account_name, debit_etb, credit_etb)
      VALUES (
        (v_rec ->> 'id')::uuid, (v_rec ->> 'journal_entry_id')::uuid, v_rec ->> 'account_code', v_rec ->> 'account_name',
        COALESCE((v_rec ->> 'debit_etb')::numeric, 0), COALESCE((v_rec ->> 'credit_etb')::numeric, 0)
      ) ON CONFLICT (id) DO NOTHING;
    END LOOP;

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'delivery_notes', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default);
      INSERT INTO public.delivery_notes (
        id, dn_number, sale_id, customer_id, warehouse_id, branch_code, status,
        vehicle_plate, driver_name, delivery_address, dispatched_at, delivered_at,
        receiver_name, receiver_phone_enc, receiver_phone_last4, delivery_note_remarks,
        cancelled_reason, cancelled_by_uid, cancelled_at, prepared_by_uid, confirmed_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'dn_number', (v_rec ->> 'sale_id')::uuid, (v_rec ->> 'customer_id')::uuid,
        v_resolved_wh_id, COALESCE(v_rec ->> 'branch_code', 'HQ'), COALESCE(v_rec ->> 'status', 'prepared'),
        COALESCE(v_rec ->> 'vehicle_plate', ''), COALESCE(v_rec ->> 'driver_name', ''), COALESCE(v_rec ->> 'delivery_address', ''),
        NULLIF(v_rec ->> 'dispatched_at', '')::timestamptz, NULLIF(v_rec ->> 'delivered_at', '')::timestamptz,
        COALESCE(v_rec ->> 'receiver_name', ''),
        CASE WHEN NULLIF(v_rec ->> 'receiver_phone_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'receiver_phone_enc_b64', 'base64') ELSE NULL END,
        COALESCE(v_rec ->> 'receiver_phone_last4', ''), COALESCE(v_rec ->> 'delivery_note_remarks', ''),
        COALESCE(v_rec ->> 'cancelled_reason', ''), (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'cancelled_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'cancelled_at', '')::timestamptz,
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'prepared_by_uid', '')::uuid), v_actor_uid),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'confirmed_by_uid', '')::uuid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('delivery_notes', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'delivery_note_items', '[]'::jsonb))
    LOOP
      INSERT INTO public.delivery_note_items (id, delivery_note_id, sale_line_id, product_id, serial_id, serial_no, quantity, is_active, created_at)
      VALUES (
        (v_rec ->> 'id')::uuid, (v_rec ->> 'delivery_note_id')::uuid, (v_rec ->> 'sale_line_id')::uuid,
        (v_rec ->> 'product_id')::uuid, NULLIF(v_rec ->> 'serial_id', '')::uuid, COALESCE(v_rec ->> 'serial_no', ''),
        COALESCE((v_rec ->> 'quantity')::integer, 1), COALESCE((v_rec ->> 'is_active')::boolean, true),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('delivery_note_items', v_cnt);

    v_cnt := 0;
    FOR v_rec IN
      SELECT value FROM jsonb_array_elements(COALESCE(v_tables -> 'warranties', '[]'::jsonb)) AS value
      ORDER BY (value ->> 'replaced_from_warranty_id' IS NOT NULL) ASC, COALESCE(NULLIF(value ->> 'created_at', '')::timestamptz, now()) ASC
    LOOP
      INSERT INTO public.warranties (
        id, serial_id, product_id, sale_id, customer_id, delivery_note_id,
        start_mode, warranty_months, start_date, expiry_date, status,
        replaced_from_warranty_id, void_reason, voided_by_uid, voided_at, created_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, (v_rec ->> 'serial_id')::uuid, (v_rec ->> 'product_id')::uuid, (v_rec ->> 'sale_id')::uuid,
        (v_rec ->> 'customer_id')::uuid, NULLIF(v_rec ->> 'delivery_note_id', '')::uuid,
        COALESCE(v_rec ->> 'start_mode', 'sale'), COALESCE((v_rec ->> 'warranty_months')::integer, 12),
        NULLIF(v_rec ->> 'start_date', '')::date, NULLIF(v_rec ->> 'expiry_date', '')::date,
        COALESCE(v_rec ->> 'status', 'active'), NULLIF(v_rec ->> 'replaced_from_warranty_id', '')::uuid,
        COALESCE(v_rec ->> 'void_reason', ''), (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'voided_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'voided_at', '')::timestamptz,
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('warranties', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'warranty_claims', '[]'::jsonb))
    LOOP
      INSERT INTO public.warranty_claims (
        id, claim_number, warranty_id, serial_id, customer_id, reported_by_uid,
        reported_at, issue_description, status, decision_notes, decided_by_uid,
        decided_at, resolution_type, resolution_notes, replacement_serial_id,
        claim_cost_etb, is_test_data, client_idempotency_key, resolved_by_uid, resolved_at, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'claim_number', (v_rec ->> 'warranty_id')::uuid, (v_rec ->> 'serial_id')::uuid,
        (v_rec ->> 'customer_id')::uuid, COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'reported_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'reported_at', '')::timestamptz, now()), v_rec ->> 'issue_description',
        COALESCE(v_rec ->> 'status', 'open'), COALESCE(v_rec ->> 'decision_notes', ''),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'decided_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'decided_at', '')::timestamptz, COALESCE(v_rec ->> 'resolution_type', ''),
        COALESCE(v_rec ->> 'resolution_notes', ''), NULLIF(v_rec ->> 'replacement_serial_id', '')::uuid,
        COALESCE((v_rec ->> 'claim_cost_etb')::numeric, 0), COALESCE((v_rec ->> 'is_test_data')::boolean, false),
        v_rec ->> 'client_idempotency_key', (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'resolved_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'resolved_at', '')::timestamptz, COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('warranty_claims', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'service_records', '[]'::jsonb))
    LOOP
      INSERT INTO public.service_records (
        id, service_number, serial_id, product_id, customer_id, service_type,
        service_date, running_hours, technician_uid, technician_name,
        work_description, spare_parts_used, parts_cost_etb, labor_cost_etb,
        is_warranty_covered, warranty_claim_id, charge_amount_etb, linked_sale_id,
        next_service_date, is_test_data, client_idempotency_key, recorded_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, v_rec ->> 'service_number', (v_rec ->> 'serial_id')::uuid, (v_rec ->> 'product_id')::uuid,
        NULLIF(v_rec ->> 'customer_id', '')::uuid, v_rec ->> 'service_type', (v_rec ->> 'service_date')::date,
        NULLIF(v_rec ->> 'running_hours', '')::integer, (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'technician_uid', '')::uuid),
        COALESCE(v_rec ->> 'technician_name', ''), v_rec ->> 'work_description',
        COALESCE(v_rec -> 'spare_parts_used', '[]'::jsonb), COALESCE((v_rec ->> 'parts_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'labor_cost_etb')::numeric, 0), COALESCE((v_rec ->> 'is_warranty_covered')::boolean, false),
        NULLIF(v_rec ->> 'warranty_claim_id', '')::uuid, COALESCE((v_rec ->> 'charge_amount_etb')::numeric, 0),
        NULLIF(v_rec ->> 'linked_sale_id', '')::uuid, NULLIF(v_rec ->> 'next_service_date', '')::date,
        COALESCE((v_rec ->> 'is_test_data')::boolean, false), v_rec ->> 'client_idempotency_key',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'recorded_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('service_records', v_cnt);

    IF v_target_company_id IS NOT NULL THEN
      FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'invoice_sequences', '[]'::jsonb))
      LOOP
        INSERT INTO public.invoice_sequences (company_id, branch_code, doc_type, fiscal_year, last_number, updated_at)
        VALUES (v_target_company_id, COALESCE(v_rec ->> 'branch_code', 'HQ'), v_rec ->> 'doc_type', (v_rec ->> 'fiscal_year')::integer, COALESCE((v_rec ->> 'last_number')::integer, 0), now())
        ON CONFLICT (company_id, branch_code, doc_type, fiscal_year) DO UPDATE
          SET last_number = GREATEST(public.invoice_sequences.last_number, EXCLUDED.last_number), updated_at = now();
      END LOOP;
    END IF;

    v_cnt := 0;
    FOR v_rec IN
      SELECT value FROM jsonb_array_elements(COALESCE(v_tables -> 'audit_log', '[]'::jsonb)) AS value
      ORDER BY COALESCE(NULLIF(value ->> 'seq', '')::bigint, 0) ASC, COALESCE(NULLIF(value ->> 'created_at', '')::timestamptz, now()) ASC
    LOOP
      INSERT INTO public.audit_log (
        id, prev_hash, row_hash, actor_uid, actor_email, actor_role, action, entity_type, entity_id, summary, metadata, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid, '', '', NULLIF(v_rec ->> 'actor_uid', '')::uuid,
        COALESCE(v_rec ->> 'actor_email', 'system'), COALESCE(v_rec ->> 'actor_role', 'system'),
        v_rec ->> 'action', v_rec ->> 'entity_type', COALESCE(v_rec ->> 'entity_id', ''),
        v_rec ->> 'summary', COALESCE(v_rec -> 'metadata', '{}'::jsonb),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      ) ON CONFLICT (id) DO NOTHING;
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
      'restored-from-encrypted-backup', 'restore_committed',
      v_after -> 'counts', v_after -> 'totals_etb',
      pg_catalog.pg_database_size(pg_catalog.current_database()), v_actor_uid
    );

    IF v_actor_uid IS NOT NULL THEN
      PERFORM public._write_audit_internal(
        v_actor_uid, v_email, v_role,
        'BACKUP_RESTORED', 'backup', '',
        'Restored encrypted backup snapshot into workspace (Migration 021)',
        v_after -> 'counts'
      );
    END IF;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'mode', CASE WHEN COALESCE(p_dry_run, true) THEN 'dry_run' ELSE 'committed' END,
    'dry_run', COALESCE(p_dry_run, true),
    'expected_from_backup', pg_catalog.jsonb_build_object('counts', p_payload -> 'counts', 'totals_etb', p_payload -> 'totals_etb'),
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

-- Redefine cleanup preview & execute without access_requests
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

  IF pg_catalog.to_regclass('storage.objects') IS NOT NULL THEN
    BEGIN
      EXECUTE 'SELECT count(*)::integer FROM storage.objects WHERE name LIKE ''temp/%'' AND created_at < now() - interval ''7 days'''
      INTO v_temp_files;
    EXCEPTION WHEN OTHERS THEN
      v_temp_files := 0;
    END;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'has_fresh_backup', v_fresh,
    'last_backup_at', v_settings.last_backup_at,
    'stale_unnumbered_drafts', v_stale_drafts,
    'cancelled_unnumbered_quotes', v_expired_quotes,
    'test_drafts', v_test_drafts,
    'old_login_attempts', v_old_login_attempts,
    'temp_storage_files', v_temp_files,
    'protected_tables', pg_catalog.jsonb_build_array(
      'stock_movements',
      'sales (finalized & credited)',
      'payments',
      'credit_notes',
      'journal_entries',
      'journal_lines',
      'chart_of_accounts',
      'accounting_periods',
      'purchase_order_cost_lines',
      'purchase_order_receipts',
      'purchase_order_receipt_lines',
      'letters_of_credit',
      'serial_numbers',
      'warranties',
      'warranty_claims',
      'service_records',
      'delivery_notes',
      'delivery_note_items',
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

  IF pg_catalog.to_regclass('storage.objects') IS NOT NULL THEN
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
      pg_catalog.format(
        'Cleaned %s draft/cancelled quotes, %s expired login attempts, %s temp files',
        v_deleted_sales, v_deleted_attempts, v_deleted_files
      ),
      pg_catalog.jsonb_build_object(
        'deleted_drafts_or_cancelled', v_deleted_sales,
        'deleted_login_attempts', v_deleted_attempts,
        'deleted_temp_files', v_deleted_files
      )
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'deleted_drafts_or_cancelled', v_deleted_sales,
    'deleted_login_attempts', v_deleted_attempts,
    'deleted_temp_files', v_deleted_files
  );
END;
$$;

REVOKE ALL ON FUNCTION public.execute_safe_cleanup(boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.execute_safe_cleanup(boolean) TO authenticated;

-- ----------------------------------------------------------------------------
-- PART B: Owner Dashboard Single-Call RPC, Drill-Down RPC & Activity Feed RPC
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._resolve_dashboard_period_bounds(
  p_period text,
  OUT cur_start date,
  OUT cur_end date,
  OUT prev_start date,
  OUT prev_end date,
  OUT normalized_period text
)
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_today date := (now() AT TIME ZONE 'Africa/Addis_Ababa')::date;
  v_span integer;
BEGIN
  normalized_period := CASE
    WHEN p_period IN ('today', 'week', 'month', 'year') THEN p_period
    ELSE 'month'
  END;

  IF normalized_period = 'today' THEN
    cur_start := v_today;
    cur_end := v_today;
    prev_start := v_today - 1;
    prev_end := v_today - 1;
  ELSIF normalized_period = 'week' THEN
    cur_start := pg_catalog.date_trunc('week', v_today)::date;
    cur_end := v_today;
    v_span := GREATEST(0, cur_end - cur_start);
    prev_start := cur_start - 7;
    prev_end := prev_start + v_span;
  ELSIF normalized_period = 'month' THEN
    cur_start := pg_catalog.date_trunc('month', v_today)::date;
    cur_end := v_today;
    v_span := GREATEST(0, cur_end - cur_start);
    prev_start := (cur_start - interval '1 month')::date;
    prev_end := LEAST(
      (pg_catalog.date_trunc('month', prev_start) + interval '1 month - 1 day')::date,
      prev_start + v_span
    );
  ELSE
    cur_start := pg_catalog.date_trunc('year', v_today)::date;
    cur_end := v_today;
    v_span := GREATEST(0, cur_end - cur_start);
    prev_start := (cur_start - interval '1 year')::date;
    prev_end := LEAST(
      (pg_catalog.date_trunc('year', prev_start) + interval '1 year - 1 day')::date,
      prev_start + v_span
    );
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public._resolve_dashboard_period_bounds(text) FROM PUBLIC, anon, authenticated;

-- Single-call Dashboard RPC: role-isolated server figures from journal_entries & subledgers
CREATE OR REPLACE FUNCTION public.get_owner_dashboard_server(
  p_period text DEFAULT 'month'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_today date := (now() AT TIME ZONE 'Africa/Addis_Ababa')::date;
  v_cur_start date;
  v_cur_end date;
  v_prev_start date;
  v_prev_end date;
  v_period text;
  v_settings public.settings%ROWTYPE;

  -- Owner KPIs
  v_cur_sales numeric(14,2) := 0;
  v_cur_other_rev numeric(14,2) := 0;
  v_cur_cogs numeric(14,2) := 0;
  v_cur_opex numeric(14,2) := 0;
  v_cur_gross_profit numeric(14,2) := 0;
  v_cur_net_profit numeric(14,2) := 0;

  v_prev_sales numeric(14,2) := 0;
  v_prev_other_rev numeric(14,2) := 0;
  v_prev_cogs numeric(14,2) := 0;
  v_prev_opex numeric(14,2) := 0;
  v_prev_gross_profit numeric(14,2) := 0;
  v_prev_net_profit numeric(14,2) := 0;

  v_ar_cur numeric(14,2) := 0;
  v_ar_prev numeric(14,2) := 0;
  v_overdue_ar numeric(14,2) := 0;
  v_overdue_count integer := 0;

  v_cash_cur numeric(14,2) := 0;
  v_bank_cur numeric(14,2) := 0;
  v_cash_bank_cur numeric(14,2) := 0;
  v_cash_bank_prev numeric(14,2) := 0;

  v_ap_merch_cur numeric(14,2) := 0;
  v_ap_accrued_cur numeric(14,2) := 0;
  v_ap_cur numeric(14,2) := 0;
  v_ap_prev numeric(14,2) := 0;

  -- Attention metrics
  v_discount_pending_count integer := 0;
  v_low_stock_count integer := 0;
  v_expiring_warranties_count integer := 0;
  v_recon_json jsonb;
  v_recon_ok boolean := true;
  v_recon_variance_count integer := 0;
  v_db_bytes bigint := 0;
  v_backup_overdue boolean := false;
  v_attention_all jsonb := '[]'::jsonb;
  v_attention jsonb := '[]'::jsonb;

  -- Trend & Activity
  v_trend jsonb := '[]'::jsonb;
  v_recent_activity jsonb := '[]'::jsonb;

  -- Role-scoped fallback summaries
  v_sales_summary jsonb := NULL;
  v_warehouse_summary jsonb := NULL;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  ELSE
    v_role := 'super_admin';
  END IF;

  SELECT cur_start, cur_end, prev_start, prev_end, normalized_period
  INTO v_cur_start, v_cur_end, v_prev_start, v_prev_end, v_period
  FROM public._resolve_dashboard_period_bounds(p_period);

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

  IF v_role IN ('super_admin', 'general_manager', 'accountant') THEN
    -- 1. Current period journal P&L
    SELECT
      COALESCE(ROUND(SUM(CASE WHEN coa.code IN ('4000', '4100') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'revenue' AND coa.code NOT IN ('4000', '4100') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'cogs' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'expense' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0)
    INTO v_cur_sales, v_cur_other_rev, v_cur_cogs, v_cur_opex
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    JOIN public.chart_of_accounts coa ON coa.code = jl.account_code
    WHERE coa.account_type IN ('revenue', 'cogs', 'expense')
      AND je.entry_date BETWEEN v_cur_start AND v_cur_end;

    v_cur_gross_profit := ROUND(v_cur_sales - v_cur_cogs, 2);
    v_cur_net_profit := ROUND(v_cur_gross_profit + v_cur_other_rev - v_cur_opex, 2);

    -- 2. Previous period journal P&L
    SELECT
      COALESCE(ROUND(SUM(CASE WHEN coa.code IN ('4000', '4100') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'revenue' AND coa.code NOT IN ('4000', '4100') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'cogs' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'expense' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0)
    INTO v_prev_sales, v_prev_other_rev, v_prev_cogs, v_prev_opex
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    JOIN public.chart_of_accounts coa ON coa.code = jl.account_code
    WHERE coa.account_type IN ('revenue', 'cogs', 'expense')
      AND je.entry_date BETWEEN v_prev_start AND v_prev_end;

    v_prev_gross_profit := ROUND(v_prev_sales - v_prev_cogs, 2);
    v_prev_net_profit := ROUND(v_prev_gross_profit + v_prev_other_rev - v_prev_opex, 2);

    -- 3. Balance sheet accounts as of cur_end vs prev_end (1200 AR, 1010/1020 Cash & Bank, 2000/2050 AP)
    SELECT
      COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1200' AND je.entry_date <= v_cur_end THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1200' AND je.entry_date <= v_prev_end THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1010' AND je.entry_date <= v_cur_end THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1020' AND je.entry_date <= v_cur_end THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN jl.account_code IN ('1010', '1020') AND je.entry_date <= v_prev_end THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '2000' AND je.entry_date <= v_cur_end THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '2050' AND je.entry_date <= v_cur_end THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
      COALESCE(ROUND(SUM(CASE WHEN jl.account_code IN ('2000', '2050') AND je.entry_date <= v_prev_end THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0)
    INTO v_ar_cur, v_ar_prev, v_cash_cur, v_bank_cur, v_cash_bank_prev, v_ap_merch_cur, v_ap_accrued_cur, v_ap_prev
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    WHERE jl.account_code IN ('1010', '1020', '1200', '2000', '2050')
      AND je.entry_date <= GREATEST(v_cur_end, v_prev_end);

    v_cash_bank_cur := ROUND(v_cash_cur + v_bank_cur, 2);
    v_ap_cur := ROUND(v_ap_merch_cur + v_ap_accrued_cur, 2);

    SELECT
      COALESCE(ROUND(SUM(GREATEST(0, s.total_amount_etb - s.paid_amount_etb)), 2), 0),
      count(*)::integer
    INTO v_overdue_ar, v_overdue_count
    FROM public.sales s
    WHERE s.doc_type = 'Invoice'
      AND s.status = 'finalized'
      AND (s.total_amount_etb - s.paid_amount_etb) > 0.005
      AND (v_today - COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date)) > 30;

    -- 4. Needs your attention checks (collect up to 5)
    SELECT count(*)::integer INTO v_discount_pending_count
    FROM public.sales
    WHERE status = 'draft'
      AND discount_percent > COALESCE(v_settings.max_unapproved_discount_percent, 5.00)
      AND discount_approved_by IS NULL;

    SELECT count(*)::integer INTO v_low_stock_count
    FROM public.products p
    LEFT JOIN public.product_stock_summary pss ON pss.product_id = p.id
    WHERE COALESCE(pss.quantity_available, 0) <= p.min_stock_level
       OR COALESCE(pss.quantity_on_hand, 0) <= 0;

    SELECT count(*)::integer INTO v_expiring_warranties_count
    FROM public.warranties
    WHERE status = 'active'
      AND expiry_date IS NOT NULL
      AND expiry_date BETWEEN v_today AND (v_today + 30);

    v_backup_overdue := (v_settings.last_backup_at IS NULL OR v_settings.last_backup_at < now() - interval '24 hours');
    v_db_bytes := pg_catalog.pg_database_size(pg_catalog.current_database());

    BEGIN
      v_recon_json := public.get_accounting_reconciliation_server();
      v_recon_ok := COALESCE((v_recon_json ->> 'is_reconciled')::boolean, true);
      SELECT count(*)::integer INTO v_recon_variance_count
      FROM jsonb_array_elements(COALESCE(v_recon_json -> 'checks', '[]'::jsonb)) chk
      WHERE COALESCE((chk ->> 'matched')::boolean, true) = false;
    EXCEPTION WHEN OTHERS THEN
      v_recon_ok := true;
      v_recon_variance_count := 0;
    END;

    IF NOT v_recon_ok THEN
      v_attention_all := v_attention_all || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'id', 'reconciliation_variance',
          'severity', 'critical',
          'count', GREATEST(1, v_recon_variance_count),
          'amount_etb', NULL,
          'target_view', 'phase4_finance'
        )
      );
    END IF;

    IF v_discount_pending_count > 0 THEN
      v_attention_all := v_attention_all || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'id', 'discount_approval',
          'severity', 'warning',
          'count', v_discount_pending_count,
          'amount_etb', NULL,
          'target_view', 'phase3_sales'
        )
      );
    END IF;

    IF v_overdue_count > 0 THEN
      v_attention_all := v_attention_all || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'id', 'overdue_receivables',
          'severity', 'warning',
          'count', v_overdue_count,
          'amount_etb', v_overdue_ar,
          'target_view', 'phase3_sales'
        )
      );
    END IF;

    IF v_low_stock_count > 0 THEN
      v_attention_all := v_attention_all || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'id', 'low_stock',
          'severity', 'warning',
          'count', v_low_stock_count,
          'amount_etb', NULL,
          'target_view', 'stock_overview'
        )
      );
    END IF;

    IF v_expiring_warranties_count > 0 THEN
      v_attention_all := v_attention_all || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'id', 'expiring_warranties',
          'severity', 'info',
          'count', v_expiring_warranties_count,
          'amount_etb', NULL,
          'target_view', 'warranty_service'
        )
      );
    END IF;

    IF v_backup_overdue AND v_role = 'super_admin' THEN
      v_attention_all := v_attention_all || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'id', 'backup_overdue',
          'severity', 'warning',
          'count', 1,
          'amount_etb', NULL,
          'target_view', 'admin_backup'
        )
      );
    END IF;

    IF v_db_bytes >= 419430400 AND v_role = 'super_admin' THEN
      v_attention_all := v_attention_all || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'id', 'database_size',
          'severity', 'critical',
          'count', ROUND((v_db_bytes::numeric / 1048576.0), 0),
          'amount_etb', NULL,
          'target_view', 'admin_backup'
        )
      );
    END IF;

    SELECT COALESCE(pg_catalog.jsonb_agg(item), '[]'::jsonb)
    INTO v_attention
    FROM (
      SELECT item FROM jsonb_array_elements(v_attention_all) AS item LIMIT 5
    ) capped;

    -- 5. Sales vs Profit trend series for the selected period
    IF v_period = 'today' THEN
      WITH buckets AS (
        SELECT b AS idx, lpad((b * 4)::text, 2, '0') || ':00' AS label
        FROM generate_series(0, 5) AS b
      ),
      agg AS (
        SELECT
          LEAST(5, GREATEST(0, FLOOR(EXTRACT(HOUR FROM (je.created_at AT TIME ZONE 'Africa/Addis_Ababa')) / 4)::integer)) AS idx,
          COALESCE(ROUND(SUM(CASE WHEN coa.code IN ('4000', '4100') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0) AS net_sales,
          COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'revenue' THEN jl.credit_etb - jl.debit_etb ELSE -(jl.debit_etb - jl.credit_etb) END), 2), 0) AS net_profit
        FROM public.journal_lines jl
        JOIN public.journal_entries je ON je.id = jl.journal_entry_id
        JOIN public.chart_of_accounts coa ON coa.code = jl.account_code
        WHERE coa.account_type IN ('revenue', 'cogs', 'expense')
          AND je.entry_date = v_today
        GROUP BY 1
      )
      SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'bucket_key', b.label,
        'label', b.label,
        'net_sales_etb', COALESCE(a.net_sales, 0),
        'net_profit_etb', COALESCE(a.net_profit, 0)
      ) ORDER BY b.idx ASC), '[]'::jsonb)
      INTO v_trend
      FROM buckets b
      LEFT JOIN agg a ON a.idx = b.idx;
    ELSIF v_period = 'year' THEN
      WITH buckets AS (
        SELECT m AS month_num,
               to_char(pg_catalog.make_date(EXTRACT(YEAR FROM v_today)::integer, m, 1), 'YYYY-MM') AS label
        FROM generate_series(1, 12) AS m
      ),
      agg AS (
        SELECT
          EXTRACT(MONTH FROM je.entry_date)::integer AS month_num,
          COALESCE(ROUND(SUM(CASE WHEN coa.code IN ('4000', '4100') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0) AS net_sales,
          COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'revenue' THEN jl.credit_etb - jl.debit_etb ELSE -(jl.debit_etb - jl.credit_etb) END), 2), 0) AS net_profit
        FROM public.journal_lines jl
        JOIN public.journal_entries je ON je.id = jl.journal_entry_id
        JOIN public.chart_of_accounts coa ON coa.code = jl.account_code
        WHERE coa.account_type IN ('revenue', 'cogs', 'expense')
          AND je.entry_date BETWEEN v_cur_start AND (pg_catalog.date_trunc('year', v_today) + interval '1 year - 1 day')::date
        GROUP BY 1
      )
      SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'bucket_key', b.label,
        'label', b.label,
        'net_sales_etb', COALESCE(a.net_sales, 0),
        'net_profit_etb', COALESCE(a.net_profit, 0)
      ) ORDER BY b.month_num ASC), '[]'::jsonb)
      INTO v_trend
      FROM buckets b
      LEFT JOIN agg a ON a.month_num = b.month_num;
    ELSE
      WITH span_end AS (
        SELECT CASE
          WHEN v_period = 'week' THEN (v_cur_start + 6)
          ELSE (pg_catalog.date_trunc('month', v_today) + interval '1 month - 1 day')::date
        END AS d_end
      ),
      buckets AS (
        SELECT d::date AS d_day, to_char(d::date, 'YYYY-MM-DD') AS label
        FROM span_end, generate_series(v_cur_start, span_end.d_end, interval '1 day') AS d
      ),
      agg AS (
        SELECT
          je.entry_date AS d_day,
          COALESCE(ROUND(SUM(CASE WHEN coa.code IN ('4000', '4100') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0) AS net_sales,
          COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'revenue' THEN jl.credit_etb - jl.debit_etb ELSE -(jl.debit_etb - jl.credit_etb) END), 2), 0) AS net_profit
        FROM public.journal_lines jl
        JOIN public.journal_entries je ON je.id = jl.journal_entry_id
        JOIN public.chart_of_accounts coa ON coa.code = jl.account_code
        WHERE coa.account_type IN ('revenue', 'cogs', 'expense')
          AND je.entry_date BETWEEN v_cur_start AND (SELECT d_end FROM span_end)
        GROUP BY 1
      )
      SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'bucket_key', b.label,
        'label', b.label,
        'net_sales_etb', COALESCE(a.net_sales, 0),
        'net_profit_etb', COALESCE(a.net_profit, 0)
      ) ORDER BY b.d_day ASC), '[]'::jsonb)
      INTO v_trend
      FROM buckets b
      LEFT JOIN agg a ON a.d_day = b.d_day;
    END IF;

    -- 6. Who did what (STRICTLY super_admin & general_manager ONLY; accountant receives [])
    IF v_role IN ('super_admin', 'general_manager') THEN
      SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id', al.id,
        'actor_uid', al.actor_uid,
        'actor_name', COALESCE(NULLIF(p.display_name, ''), NULLIF(p.email, ''), NULLIF(al.actor_email, ''), 'System'),
        'actor_role', COALESCE(al.actor_role, 'system'),
        'action', al.action,
        'entity_type', al.entity_type,
        'entity_id', al.entity_id,
        'summary', al.summary,
        'metadata', COALESCE(al.metadata, '{}'::jsonb),
        'created_at', al.created_at
      ) ORDER BY al.seq DESC), '[]'::jsonb)
      INTO v_recent_activity
      FROM (
        SELECT * FROM public.audit_log ORDER BY seq DESC LIMIT 8
      ) al
      LEFT JOIN public.profiles p ON p.id = al.actor_uid;
    ELSE
      v_recent_activity := '[]'::jsonb;
    END IF;

    RETURN pg_catalog.jsonb_build_object(
      'scope', 'owner',
      'role', v_role,
      'period', v_period,
      'current_start', v_cur_start,
      'current_end', v_cur_end,
      'previous_start', v_prev_start,
      'previous_end', v_prev_end,
      'kpis', pg_catalog.jsonb_build_object(
        'sales', pg_catalog.jsonb_build_object('current_etb', v_cur_sales, 'previous_etb', v_prev_sales),
        'profit', pg_catalog.jsonb_build_object('current_etb', v_cur_net_profit, 'previous_etb', v_prev_net_profit),
        'gross_profit', pg_catalog.jsonb_build_object('current_etb', v_cur_gross_profit, 'previous_etb', v_prev_gross_profit),
        'receivables', pg_catalog.jsonb_build_object(
          'current_etb', v_ar_cur,
          'previous_etb', v_ar_prev,
          'overdue_etb', v_overdue_ar,
          'overdue_count', v_overdue_count
        ),
        'cash_bank', pg_catalog.jsonb_build_object(
          'current_etb', v_cash_bank_cur,
          'previous_etb', v_cash_bank_prev,
          'cash_etb', v_cash_cur,
          'bank_etb', v_bank_cur
        ),
        'payables', pg_catalog.jsonb_build_object(
          'current_etb', v_ap_cur,
          'previous_etb', v_ap_prev,
          'merchandise_etb', v_ap_merch_cur,
          'accrued_costs_etb', v_ap_accrued_cur
        )
      ),
      'attention_items', v_attention,
      'trend', v_trend,
      'recent_activity', v_recent_activity,
      'sales_summary', NULL,
      'warehouse_summary', NULL
    );
  END IF;

  IF v_role IN ('sales_manager', 'salesperson') THEN
    -- Role-scoped sales summary (zero costs, zero profit, zero AP, zero audit feed)
    SELECT pg_catalog.jsonb_build_object(
      'net_sales_etb', COALESCE((
        SELECT ROUND(SUM(s.total_amount_etb - s.tax_amount_etb), 2)
        FROM public.sales s
        WHERE s.doc_type = 'Invoice'
          AND s.status IN ('finalized', 'credited')
          AND COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date) BETWEEN v_cur_start AND v_cur_end
          AND (v_role = 'sales_manager' OR s.sold_by_uid = v_uid OR s.registered_by_uid = v_uid)
      ), 0),
      'open_receivables_etb', COALESCE((
        SELECT ROUND(SUM(GREATEST(0, s.total_amount_etb - s.paid_amount_etb)), 2)
        FROM public.sales s
        WHERE s.doc_type = 'Invoice'
          AND s.status = 'finalized'
          AND (v_role = 'sales_manager' OR s.sold_by_uid = v_uid OR s.registered_by_uid = v_uid)
      ), 0),
      'overdue_count', COALESCE((
        SELECT count(*)::integer
        FROM public.sales s
        WHERE s.doc_type = 'Invoice'
          AND s.status = 'finalized'
          AND (s.total_amount_etb - s.paid_amount_etb) > 0.005
          AND (v_today - COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date)) > 30
          AND (v_role = 'sales_manager' OR s.sold_by_uid = v_uid OR s.registered_by_uid = v_uid)
      ), 0),
      'invoice_count', COALESCE((
        SELECT count(*)::integer
        FROM public.sales s
        WHERE s.doc_type = 'Invoice'
          AND s.status IN ('finalized', 'credited')
          AND COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date) BETWEEN v_cur_start AND v_cur_end
          AND (v_role = 'sales_manager' OR s.sold_by_uid = v_uid OR s.registered_by_uid = v_uid)
      ), 0),
      'open_quotations_count', COALESCE((
        SELECT count(*)::integer
        FROM public.sales s
        WHERE s.doc_type = 'Quotation'
          AND s.status = 'draft'
          AND (v_role = 'sales_manager' OR s.sold_by_uid = v_uid OR s.registered_by_uid = v_uid)
      ), 0),
      'available_units', COALESCE((
        SELECT SUM(COALESCE(pss.quantity_available, 0))::integer FROM public.product_stock_summary pss
      ), 0)
    )
    INTO v_sales_summary;

    RETURN pg_catalog.jsonb_build_object(
      'scope', 'sales',
      'role', v_role,
      'period', v_period,
      'current_start', v_cur_start,
      'current_end', v_cur_end,
      'previous_start', v_prev_start,
      'previous_end', v_prev_end,
      'kpis', NULL,
      'attention_items', '[]'::jsonb,
      'trend', '[]'::jsonb,
      'recent_activity', '[]'::jsonb,
      'sales_summary', v_sales_summary,
      'warehouse_summary', NULL
    );
  END IF;

  -- Warehouse roles: strictly non-financial operational counts (zero ETB costs/profits)
  SELECT pg_catalog.jsonb_build_object(
    'active_skus', COALESCE((SELECT count(*)::integer FROM public.products), 0),
    'total_units_on_hand', COALESCE((SELECT SUM(COALESCE(pss.quantity_on_hand, 0))::integer FROM public.product_stock_summary pss), 0),
    'available_units', COALESCE((SELECT SUM(COALESCE(pss.quantity_available, 0))::integer FROM public.product_stock_summary pss), 0),
    'reserved_units', COALESCE((SELECT SUM(COALESCE(pss.quantity_reserved, 0))::integer FROM public.product_stock_summary pss), 0),
    'low_or_out_count', COALESCE((
      SELECT count(*)::integer
      FROM public.products p
      LEFT JOIN public.product_stock_summary pss ON pss.product_id = p.id
      WHERE COALESCE(pss.quantity_available, 0) <= p.min_stock_level OR COALESCE(pss.quantity_on_hand, 0) <= 0
    ), 0),
    'pending_deliveries_count', COALESCE((SELECT count(*)::integer FROM public.delivery_notes WHERE status IN ('prepared', 'dispatched')), 0),
    'open_pos_count', COALESCE((SELECT count(*)::integer FROM public.purchase_orders WHERE status IN ('Ordered', 'In Transit', 'Customs Clearance', 'Partially Received')), 0)
  )
  INTO v_warehouse_summary;

  RETURN pg_catalog.jsonb_build_object(
    'scope', 'warehouse',
    'role', v_role,
    'period', v_period,
    'current_start', v_cur_start,
    'current_end', v_cur_end,
    'previous_start', v_prev_start,
    'previous_end', v_prev_end,
    'kpis', NULL,
    'attention_items', '[]'::jsonb,
    'trend', '[]'::jsonb,
    'recent_activity', '[]'::jsonb,
    'sales_summary', NULL,
    'warehouse_summary', v_warehouse_summary
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_owner_dashboard_server(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_owner_dashboard_server(text) TO authenticated;

-- ----------------------------------------------------------------------------
-- Drill-down RPC for clicking any of the 6 Owner KPI cards
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_dashboard_drilldown_server(
  p_metric text,
  p_period text DEFAULT 'month',
  p_start_date date DEFAULT NULL,
  p_end_date date DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_today date := (now() AT TIME ZONE 'Africa/Addis_Ababa')::date;
  v_start date;
  v_end date;
  v_prev_start date;
  v_prev_end date;
  v_period text;
  v_metric text := CASE
    WHEN p_metric IN ('sales', 'profit', 'gross_profit', 'receivables', 'cash_bank', 'payables') THEN p_metric
    ELSE 'sales'
  END;
  v_summary jsonb := '{}'::jsonb;
  v_by_customer jsonb := '[]'::jsonb;
  v_by_product jsonb := '[]'::jsonb;
  v_by_salesperson jsonb := '[]'::jsonb;
  v_documents jsonb := '[]'::jsonb;
  v_accounts jsonb := '[]'::jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  SELECT cur_start, cur_end, prev_start, prev_end, normalized_period
  INTO v_start, v_end, v_prev_start, v_prev_end, v_period
  FROM public._resolve_dashboard_period_bounds(p_period);

  IF p_start_date IS NOT NULL THEN
    v_start := p_start_date;
  END IF;
  IF p_end_date IS NOT NULL THEN
    v_end := GREATEST(v_start, p_end_date);
  END IF;

  IF v_metric = 'sales' THEN
    SELECT pg_catalog.jsonb_build_object(
      'net_sales_etb', COALESCE(ROUND(SUM(CASE WHEN coa.code IN ('4000', '4100') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
      'gross_sales_etb', COALESCE(ROUND(SUM(CASE WHEN coa.code = '4000' THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
      'returns_etb', COALESCE(ROUND(SUM(CASE WHEN coa.code = '4100' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0)
    )
    INTO v_summary
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    JOIN public.chart_of_accounts coa ON coa.code = jl.account_code
    WHERE coa.code IN ('4000', '4100')
      AND je.entry_date BETWEEN v_start AND v_end;

    -- By Customer (Invoices minus Credit Notes in period, ex VAT)
    WITH cust_inv AS (
      SELECT s.customer_id, count(*)::integer AS inv_count, SUM(s.total_amount_etb - s.tax_amount_etb) AS gross_etb
      FROM public.sales s
      WHERE s.doc_type = 'Invoice'
        AND s.status IN ('finalized', 'credited')
        AND COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date) BETWEEN v_start AND v_end
      GROUP BY s.customer_id
    ),
    cust_cn AS (
      SELECT cn.customer_id, SUM(cn.subtotal_etb) AS ret_etb
      FROM public.credit_notes cn
      WHERE (cn.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date BETWEEN v_start AND v_end
      GROUP BY cn.customer_id
    ),
    cust_combined AS (
      SELECT
        c.id AS customer_id,
        c.name AS customer_name,
        COALESCE(ci.inv_count, 0) AS invoice_count,
        ROUND(COALESCE(ci.gross_etb, 0) - COALESCE(cc.ret_etb, 0), 2) AS net_sales_etb
      FROM public.customers c
      LEFT JOIN cust_inv ci ON ci.customer_id = c.id
      LEFT JOIN cust_cn cc ON cc.customer_id = c.id
      WHERE COALESCE(ci.inv_count, 0) > 0 OR COALESCE(cc.ret_etb, 0) > 0
    )
    SELECT COALESCE(pg_catalog.jsonb_agg(to_jsonb(cc) ORDER BY cc.net_sales_etb DESC), '[]'::jsonb)
    INTO v_by_customer
    FROM cust_combined cc;

    -- By Product (invoiced quantities minus returned quantities in period)
    WITH prod_inv AS (
      SELECT sl.product_id, SUM(sl.quantity)::integer AS qty_sold, SUM(sl.line_total_etb) AS gross_etb
      FROM public.sale_lines sl
      JOIN public.sales s ON s.id = sl.sale_id
      WHERE s.doc_type = 'Invoice'
        AND s.status IN ('finalized', 'credited')
        AND COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date) BETWEEN v_start AND v_end
      GROUP BY sl.product_id
    ),
    prod_cn AS (
      SELECT cnl.product_id, SUM(cnl.quantity)::integer AS qty_ret, SUM(cnl.line_total_etb) AS ret_etb
      FROM public.credit_note_lines cnl
      JOIN public.credit_notes cn ON cn.id = cnl.credit_note_id
      WHERE (cn.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date BETWEEN v_start AND v_end
      GROUP BY cnl.product_id
    ),
    prod_combined AS (
      SELECT
        p.id AS product_id,
        p.name AS product_name,
        p.model_number,
        (COALESCE(pi.qty_sold, 0) - COALESCE(pc.qty_ret, 0))::integer AS quantity_sold,
        ROUND(COALESCE(pi.gross_etb, 0) - COALESCE(pc.ret_etb, 0), 2) AS net_sales_etb
      FROM public.products p
      LEFT JOIN prod_inv pi ON pi.product_id = p.id
      LEFT JOIN prod_cn pc ON pc.product_id = p.id
      WHERE COALESCE(pi.qty_sold, 0) > 0 OR COALESCE(pc.qty_ret, 0) > 0
    )
    SELECT COALESCE(pg_catalog.jsonb_agg(to_jsonb(pc) ORDER BY pc.net_sales_etb DESC), '[]'::jsonb)
    INTO v_by_product
    FROM prod_combined pc;

    -- By Salesperson
    WITH sp_inv AS (
      SELECT s.sold_by_uid, count(*)::integer AS inv_count, SUM(s.total_amount_etb - s.tax_amount_etb) AS gross_etb
      FROM public.sales s
      WHERE s.doc_type = 'Invoice'
        AND s.status IN ('finalized', 'credited')
        AND COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date) BETWEEN v_start AND v_end
      GROUP BY s.sold_by_uid
    ),
    sp_cn AS (
      SELECT orig.sold_by_uid, SUM(cn.subtotal_etb) AS ret_etb
      FROM public.credit_notes cn
      JOIN public.sales orig ON orig.id = cn.original_sale_id
      WHERE (cn.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date BETWEEN v_start AND v_end
      GROUP BY orig.sold_by_uid
    ),
    sp_combined AS (
      SELECT
        COALESCE(si.sold_by_uid, sc.sold_by_uid) AS salesperson_uid,
        COALESCE(NULLIF(prof.display_name, ''), NULLIF(prof.email, ''), 'Staff') AS salesperson_name,
        COALESCE(si.inv_count, 0) AS invoice_count,
        ROUND(COALESCE(si.gross_etb, 0) - COALESCE(sc.ret_etb, 0), 2) AS net_sales_etb
      FROM sp_inv si
      FULL OUTER JOIN sp_cn sc ON sc.sold_by_uid = si.sold_by_uid
      LEFT JOIN public.profiles prof ON prof.id = COALESCE(si.sold_by_uid, sc.sold_by_uid)
    )
    SELECT COALESCE(pg_catalog.jsonb_agg(to_jsonb(sp) ORDER BY sp.net_sales_etb DESC), '[]'::jsonb)
    INTO v_by_salesperson
    FROM sp_combined sp;

    -- Invoices & Credit Notes list
    WITH docs AS (
      SELECT
        s.id,
        COALESCE(s.document_number, s.id::text) AS doc_number,
        s.doc_type,
        COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date) AS doc_date,
        c.name AS party_name,
        COALESCE(NULLIF(prof.display_name, ''), prof.email, 'Staff') AS actor_name,
        ROUND(s.total_amount_etb - s.tax_amount_etb, 2) AS net_amount_etb,
        s.total_amount_etb,
        s.paid_amount_etb,
        s.status
      FROM public.sales s
      JOIN public.customers c ON c.id = s.customer_id
      LEFT JOIN public.profiles prof ON prof.id = s.sold_by_uid
      WHERE s.doc_type = 'Invoice'
        AND s.status IN ('finalized', 'credited')
        AND COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date) BETWEEN v_start AND v_end
      UNION ALL
      SELECT
        cn.id,
        cn.credit_note_number AS doc_number,
        'Credit Note'::text AS doc_type,
        (cn.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date AS doc_date,
        c.name AS party_name,
        COALESCE(NULLIF(prof.display_name, ''), prof.email, 'Staff') AS actor_name,
        -ROUND(cn.subtotal_etb, 2) AS net_amount_etb,
        -cn.total_amount_etb AS total_amount_etb,
        0::numeric(14,2) AS paid_amount_etb,
        'credited'::text AS status
      FROM public.credit_notes cn
      JOIN public.customers c ON c.id = cn.customer_id
      LEFT JOIN public.profiles prof ON prof.id = cn.issued_by_uid
      WHERE (cn.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date BETWEEN v_start AND v_end
    )
    SELECT COALESCE(pg_catalog.jsonb_agg(to_jsonb(d) ORDER BY d.doc_date DESC, d.doc_number DESC), '[]'::jsonb)
    INTO v_documents
    FROM (SELECT * FROM docs LIMIT 200) d;

  ELSIF v_metric IN ('profit', 'gross_profit') THEN
    WITH pl AS (
      SELECT
        coa.code AS account_code,
        coa.name AS account_name,
        coa.name_am AS account_name_am,
        coa.account_type,
        CASE
          WHEN coa.account_type = 'revenue' THEN COALESCE(ROUND(SUM(jl.credit_etb - jl.debit_etb), 2), 0)
          ELSE COALESCE(ROUND(SUM(jl.debit_etb - jl.credit_etb), 2), 0)
        END AS amount_etb
      FROM public.journal_lines jl
      JOIN public.journal_entries je ON je.id = jl.journal_entry_id
      JOIN public.chart_of_accounts coa ON coa.code = jl.account_code
      WHERE coa.account_type IN ('revenue', 'cogs', 'expense')
        AND je.entry_date BETWEEN v_start AND v_end
      GROUP BY coa.code, coa.name, coa.name_am, coa.account_type
      HAVING SUM(ABS(jl.debit_etb - jl.credit_etb)) > 0 OR SUM(jl.debit_etb + jl.credit_etb) > 0
    )
    SELECT
      COALESCE(pg_catalog.jsonb_agg(to_jsonb(pl) ORDER BY pl.account_code ASC), '[]'::jsonb),
      pg_catalog.jsonb_build_object(
        'net_sales_etb', COALESCE((SELECT ROUND(SUM(amount_etb), 2) FROM pl WHERE account_code IN ('4000', '4100')), 0),
        'cogs_etb', COALESCE((SELECT ROUND(SUM(amount_etb), 2) FROM pl WHERE account_type = 'cogs'), 0),
        'gross_profit_etb', COALESCE((SELECT ROUND(SUM(amount_etb), 2) FROM pl WHERE account_code IN ('4000', '4100')), 0)
                            - COALESCE((SELECT ROUND(SUM(amount_etb), 2) FROM pl WHERE account_type = 'cogs'), 0),
        'operating_expenses_etb', COALESCE((SELECT ROUND(SUM(amount_etb), 2) FROM pl WHERE account_type = 'expense'), 0),
        'net_profit_etb', COALESCE((SELECT ROUND(SUM(CASE WHEN account_type = 'revenue' THEN amount_etb ELSE -amount_etb END), 2) FROM pl), 0)
      )
    INTO v_accounts, v_summary
    FROM pl;

  ELSIF v_metric = 'receivables' THEN
    SELECT pg_catalog.jsonb_build_object(
      'gl_ar_etb', COALESCE((
        SELECT ROUND(SUM(jl.debit_etb - jl.credit_etb), 2)
        FROM public.journal_lines jl
        JOIN public.journal_entries je ON je.id = jl.journal_entry_id
        WHERE jl.account_code = '1200' AND je.entry_date <= v_end
      ), 0),
      'overdue_etb', COALESCE((
        SELECT ROUND(SUM(GREATEST(0, s.total_amount_etb - s.paid_amount_etb)), 2)
        FROM public.sales s
        WHERE s.doc_type = 'Invoice' AND s.status = 'finalized'
          AND (s.total_amount_etb - s.paid_amount_etb) > 0.005
          AND (v_today - COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date)) > 30
      ), 0)
    ) INTO v_summary;

    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'id', s.id,
      'doc_number', COALESCE(s.document_number, s.id::text),
      'doc_type', s.doc_type,
      'doc_date', COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date),
      'party_name', c.name,
      'total_amount_etb', s.total_amount_etb,
      'paid_amount_etb', s.paid_amount_etb,
      'balance_due_etb', ROUND(s.total_amount_etb - s.paid_amount_etb, 2),
      'days_open', (v_today - COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date)),
      'is_overdue', ((v_today - COALESCE((s.finalized_at AT TIME ZONE 'Africa/Addis_Ababa')::date, (s.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date)) > 30)
    ) ORDER BY (s.total_amount_etb - s.paid_amount_etb) DESC), '[]'::jsonb)
    INTO v_documents
    FROM public.sales s
    JOIN public.customers c ON c.id = s.customer_id
    WHERE s.doc_type = 'Invoice'
      AND s.status = 'finalized'
      AND (s.total_amount_etb - s.paid_amount_etb) > 0.005;

  ELSIF v_metric = 'cash_bank' THEN
    SELECT pg_catalog.jsonb_build_object(
      'cash_etb', COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1010' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
      'bank_etb', COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1020' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
      'lc_margin_etb', COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1050' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
      'total_liquid_etb', COALESCE(ROUND(SUM(CASE WHEN jl.account_code IN ('1010', '1020') THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0)
    )
    INTO v_summary
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    WHERE jl.account_code IN ('1010', '1020', '1050')
      AND je.entry_date <= v_end;

    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'id', je.id,
      'doc_number', je.entry_number,
      'doc_type', jl.account_code,
      'doc_date', je.entry_date,
      'party_name', jl.account_name,
      'description', je.description,
      'inflow_etb', jl.debit_etb,
      'outflow_etb', jl.credit_etb
    ) ORDER BY je.entry_date DESC, je.created_at DESC), '[]'::jsonb)
    INTO v_documents
    FROM (
      SELECT jl2.*, je2.entry_number, je2.entry_date, je2.description, je2.created_at
      FROM public.journal_lines jl2
      JOIN public.journal_entries je2 ON je2.id = jl2.journal_entry_id
      WHERE jl2.account_code IN ('1010', '1020')
        AND je2.entry_date BETWEEN v_start AND v_end
      ORDER BY je2.entry_date DESC, je2.created_at DESC
      LIMIT 150
    ) jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id;

  ELSE -- payables
    SELECT pg_catalog.jsonb_build_object(
      'merchandise_ap_etb', COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '2000' THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
      'accrued_costs_etb', COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '2050' THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
      'total_payables_etb', COALESCE(ROUND(SUM(CASE WHEN jl.account_code IN ('2000', '2050') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0)
    )
    INTO v_summary
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    WHERE jl.account_code IN ('2000', '2050')
      AND je.entry_date <= v_end;

    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'id', po.id,
      'doc_number', po.po_number,
      'doc_type', po.status,
      'doc_date', (po.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date,
      'party_name', sup.name,
      'total_amount_etb', po.subtotal_etb,
      'paid_amount_etb', po.paid_amount_etb,
      'balance_due_etb', GREATEST(0, ROUND(po.subtotal_etb - po.paid_amount_etb, 2))
    ) ORDER BY (po.subtotal_etb - po.paid_amount_etb) DESC), '[]'::jsonb)
    INTO v_documents
    FROM public.purchase_orders po
    JOIN public.suppliers sup ON sup.id = po.supplier_id
    WHERE (po.subtotal_etb - po.paid_amount_etb) > 0.005;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'metric', v_metric,
    'period', v_period,
    'start_date', v_start,
    'end_date', v_end,
    'summary', v_summary,
    'by_customer', v_by_customer,
    'by_product', v_by_product,
    'by_salesperson', v_by_salesperson,
    'accounts', v_accounts,
    'documents', v_documents
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_dashboard_drilldown_server(text, text, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_dashboard_drilldown_server(text, text, date, date) TO authenticated;

-- ----------------------------------------------------------------------------
-- Activity Feed RPC (super_admin & general_manager ONLY)
-- Includes hash-chain verification summary and plain event payloads.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_activity_feed_server(
  p_actor_uid uuid DEFAULT NULL,
  p_category text DEFAULT NULL,
  p_start_date date DEFAULT NULL,
  p_end_date date DEFAULT NULL,
  p_limit integer DEFAULT 100
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_limit integer := LEAST(250, GREATEST(1, COALESCE(p_limit, 100)));
  v_cat text := NULLIF(lower(trim(COALESCE(p_category, ''))), '');
  v_chain_valid boolean := true;
  v_chain_rows bigint := 0;
  v_chain_detail text := '';
  v_actors jsonb := '[]'::jsonb;
  v_events jsonb := '[]'::jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Activity feed is restricted to Super Administrator and General Manager.';
    END IF;
  END IF;

  SELECT is_valid, total_rows, detail
  INTO v_chain_valid, v_chain_rows, v_chain_detail
  FROM public.verify_audit_chain();

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'uid', p.id,
    'display_name', COALESCE(NULLIF(p.display_name, ''), p.email, p.id::text),
    'role', p.role
  ) ORDER BY COALESCE(NULLIF(p.display_name, ''), p.email) ASC), '[]'::jsonb)
  INTO v_actors
  FROM public.profiles p;

  WITH categorized AS (
    SELECT
      al.id,
      al.seq,
      al.actor_uid,
      COALESCE(NULLIF(p.display_name, ''), NULLIF(p.email, ''), NULLIF(al.actor_email, ''), 'System') AS actor_name,
      COALESCE(al.actor_role, 'system') AS actor_role,
      al.action,
      al.entity_type,
      al.entity_id,
      al.summary,
      COALESCE(al.metadata, '{}'::jsonb) AS metadata,
      al.created_at,
      CASE
        WHEN al.entity_type IN ('sale', 'credit_note', 'customer', 'warranty', 'warranty_claim', 'delivery_note', 'service_record')
             OR al.action LIKE 'SALE_%'
             OR al.action LIKE 'CREDIT_NOTE%'
             OR al.action LIKE 'DISCOUNT_%'
             OR al.action LIKE 'WARRANTY_%'
             OR al.action LIKE 'DN_%'
             OR al.action LIKE 'SERVICE_%'
             OR al.action LIKE 'CUSTOMER_%' THEN 'sales'
        WHEN al.entity_type IN ('product', 'stock_movement', 'serial_number', 'purchase_order', 'warehouse')
             OR al.action LIKE 'STOCK_%'
             OR al.action LIKE 'PRODUCT_%'
             OR al.action LIKE 'SERIAL_%'
             OR al.action LIKE 'PO_%' THEN 'stock'
        WHEN al.entity_type IN ('expense', 'payment', 'journal_entry', 'chart_of_accounts', 'accounting_period', 'letter_of_credit')
             OR al.action LIKE 'EXPENSE_%'
             OR al.action LIKE 'JOURNAL_%'
             OR al.action LIKE 'PERIOD_%'
             OR al.action LIKE 'COA_%'
             OR al.action LIKE 'LC_%'
             OR al.action LIKE '%PAYMENT%' THEN 'money'
        WHEN al.entity_type IN ('profile', 'session', 'mfa_totp')
             OR al.action LIKE 'STAFF_%'
             OR al.action LIKE 'AUTH_%'
             OR al.action LIKE 'PIN_%' THEN 'users'
        ELSE 'settings'
      END AS category
    FROM public.audit_log al
    LEFT JOIN public.profiles p ON p.id = al.actor_uid
    WHERE (p_actor_uid IS NULL OR al.actor_uid = p_actor_uid)
      AND (p_start_date IS NULL OR (al.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date >= p_start_date)
      AND (p_end_date IS NULL OR (al.created_at AT TIME ZONE 'Africa/Addis_Ababa')::date <= p_end_date)
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', c.id,
    'actor_uid', c.actor_uid,
    'actor_name', c.actor_name,
    'actor_role', c.actor_role,
    'action', c.action,
    'category', c.category,
    'entity_type', c.entity_type,
    'entity_id', c.entity_id,
    'summary', c.summary,
    'metadata', c.metadata,
    'created_at', c.created_at
  ) ORDER BY c.seq DESC), '[]'::jsonb)
  INTO v_events
  FROM (
    SELECT *
    FROM categorized
    WHERE v_cat IS NULL OR category = v_cat
    ORDER BY seq DESC
    LIMIT v_limit
  ) c;

  RETURN pg_catalog.jsonb_build_object(
    'chain_valid', COALESCE(v_chain_valid, true),
    'chain_total_rows', COALESCE(v_chain_rows, 0),
    'chain_detail', COALESCE(v_chain_detail, ''),
    'actors', v_actors,
    'events', v_events
  );
END;
$$;

REVOKE ALL ON FUNCTION public.list_activity_feed_server(uuid, text, date, date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_activity_feed_server(uuid, text, date, date, integer) TO authenticated;
