-- ===== 007_phase3_imports_finance_and_legacy_ids.sql =====
-- ============================================================================
-- BEU ERP - Phase 3 Migration 007: Imports, Landed Cost, Expenses, Legacy IDs
-- & Backup/Settings Extensions (All SECURITY DEFINER with SET search_path = '')
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Schema Extensions for Phase 3, Pilot Backups & Idempotent Legacy Migration
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_conname text;
BEGIN
  SELECT conname INTO v_conname
  FROM pg_catalog.pg_constraint
  WHERE conrelid = 'public.invoice_sequences'::regclass
    AND contype = 'c'
    AND pg_catalog.pg_get_constraintdef(oid) LIKE '%doc_type%';

  IF v_conname IS NOT NULL THEN
    EXECUTE format('ALTER TABLE public.invoice_sequences DROP CONSTRAINT %I;', v_conname);
  END IF;

  ALTER TABLE public.invoice_sequences
    ADD CONSTRAINT chk_invoice_sequences_doc_type
    CHECK (doc_type IN ('Invoice', 'Quotation', 'CreditNote', 'Journal', 'PurchaseOrder'));
END;
$$;

ALTER TABLE public.settings
  ADD COLUMN IF NOT EXISTS last_backup_at timestamptz,
  ADD COLUMN IF NOT EXISTS last_backup_sha256 text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS backup_public_key_pem text NOT NULL DEFAULT '';

ALTER TABLE public.purchase_order_lines
  ADD COLUMN IF NOT EXISTS received_serials jsonb NOT NULL DEFAULT '[]'::jsonb;

ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS is_test_data boolean NOT NULL DEFAULT false;

-- Add legacy_id columns + unique partial indexes for idempotent re-runnable migration
DO $$
DECLARE
  tbl text;
BEGIN
  FOREACH tbl IN ARRAY ARRAY[
    'warehouses',
    'products',
    'suppliers',
    'purchase_orders',
    'customers',
    'sales',
    'payments',
    'expenses',
    'cash_bank_ledger',
    'serial_numbers',
    'stock_movements'
  ]
  LOOP
    EXECUTE format('ALTER TABLE public.%I ADD COLUMN IF NOT EXISTS legacy_id text;', tbl);
    EXECUTE format(
      'CREATE UNIQUE INDEX IF NOT EXISTS %I ON public.%I(legacy_id) WHERE legacy_id IS NOT NULL;',
      'idx_' || tbl || '_legacy_id_uniq',
      tbl
    );
  END LOOP;
END;
$$;

-- Backup & Migration Execution Metadata Tables (Never stores private keys)
CREATE TABLE IF NOT EXISTS public.backup_history (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  filename text NOT NULL,
  backup_type text NOT NULL CHECK (backup_type IN ('manual_encrypted_json', 'pg_dump_age', 'restore_dry_run', 'restore_committed')),
  encryption_algorithm text NOT NULL DEFAULT 'RSA-OAEP-256+AES-256-GCM',
  payload_sha256 text NOT NULL DEFAULT '',
  record_counts jsonb NOT NULL DEFAULT '{}'::jsonb,
  totals_etb jsonb NOT NULL DEFAULT '{}'::jsonb,
  db_size_bytes bigint NOT NULL DEFAULT 0,
  performed_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.migration_runs (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  source_system text NOT NULL CHECK (source_system IN ('local_indexeddb', 'firebase_firestore', 'csv_import')),
  dry_run boolean NOT NULL DEFAULT true,
  counts_before jsonb NOT NULL DEFAULT '{}'::jsonb,
  counts_after jsonb NOT NULL DEFAULT '{}'::jsonb,
  totals_before jsonb NOT NULL DEFAULT '{}'::jsonb,
  totals_after jsonb NOT NULL DEFAULT '{}'::jsonb,
  error_count integer NOT NULL DEFAULT 0,
  performed_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

DO $$
DECLARE
  tbl text;
BEGIN
  FOREACH tbl IN ARRAY ARRAY['backup_history', 'migration_runs']
  LOOP
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated;', tbl);
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', tbl);
    EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY;', tbl);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated;', tbl);
  END LOOP;
END;
$$;

DROP POLICY IF EXISTS backup_history_select_admin ON public.backup_history;
CREATE POLICY backup_history_select_admin ON public.backup_history
  FOR SELECT TO authenticated
  USING (public.current_role() = 'super_admin');

DROP POLICY IF EXISTS migration_runs_select_admin ON public.migration_runs;
CREATE POLICY migration_runs_select_admin ON public.migration_runs
  FOR SELECT TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager'));

-- ----------------------------------------------------------------------------
-- 2. Role-Scoped Privileged Views for Suppliers, POs, Expenses & Ledgers
--    Strictly excludes salesperson and warehouse_employee from cost/ledger data.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW public.suppliers_privileged
WITH (security_barrier = true) AS
SELECT
  s.id,
  s.name,
  s.country,
  s.contact_person,
  COALESCE(public.decrypt_pii(s.phone_enc), CASE WHEN s.phone_last4 <> '' THEN '****' || s.phone_last4 ELSE '' END) AS phone,
  s.phone_last4,
  s.email,
  s.currency,
  s.payment_terms,
  s.total_payable_etb,
  s.created_by_uid,
  s.created_at,
  s.updated_at
FROM public.suppliers s
WHERE public.is_active_staff()
  AND public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant');

REVOKE ALL ON public.suppliers_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.suppliers_privileged TO authenticated;

CREATE OR REPLACE VIEW public.purchase_orders_privileged
WITH (security_barrier = true) AS
SELECT
  po.id,
  po.po_number,
  po.supplier_id,
  sup.name AS supplier_name,
  po.warehouse_id,
  wh.name AS warehouse_location,
  po.status,
  po.currency,
  po.exchange_rate_to_etb,
  po.freight_cost_etb,
  po.customs_duty_etb,
  po.other_costs_etb,
  po.subtotal_etb,
  po.total_landed_cost_etb,
  po.paid_amount_etb,
  po.notes,
  po.created_by_uid,
  COALESCE(prof.display_name, prof.email, po.created_by_uid::text) AS created_by_name,
  COALESCE(prof.email, '') AS created_by_email,
  po.received_at,
  po.created_at,
  po.updated_at
FROM public.purchase_orders po
JOIN public.suppliers sup ON sup.id = po.supplier_id
JOIN public.warehouses wh ON wh.id = po.warehouse_id
LEFT JOIN public.profiles prof ON prof.id = po.created_by_uid
WHERE public.is_active_staff()
  AND public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant');

REVOKE ALL ON public.purchase_orders_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.purchase_orders_privileged TO authenticated;

CREATE OR REPLACE VIEW public.expenses_privileged
WITH (security_barrier = true) AS
SELECT
  e.id,
  e.category,
  e.description,
  e.amount_etb,
  e.payment_method,
  e.account,
  e.reference_code,
  e.incurred_date,
  e.recorded_by_uid,
  COALESCE(prof.display_name, prof.email, e.recorded_by_uid::text) AS recorded_by_name,
  COALESCE(prof.email, '') AS recorded_by_email,
  e.created_at
FROM public.expenses e
LEFT JOIN public.profiles prof ON prof.id = e.recorded_by_uid
WHERE public.is_active_staff()
  AND public.current_role() IN ('super_admin', 'general_manager', 'accountant');

REVOKE ALL ON public.expenses_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.expenses_privileged TO authenticated;

CREATE OR REPLACE VIEW public.cash_bank_ledger_privileged
WITH (security_barrier = true) AS
SELECT
  l.id,
  l.account,
  l.entry_type,
  l.source_type,
  COALESCE(l.source_id::text, '') AS source_id,
  l.reference,
  l.description,
  l.amount_etb,
  l.recorded_by_uid,
  COALESCE(prof.display_name, prof.email, l.recorded_by_uid::text) AS recorded_by_name,
  l.created_at
FROM public.cash_bank_ledger l
LEFT JOIN public.profiles prof ON prof.id = l.recorded_by_uid
WHERE public.is_active_staff()
  AND public.current_role() IN ('super_admin', 'general_manager', 'accountant');

REVOKE ALL ON public.cash_bank_ledger_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.cash_bank_ledger_privileged TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. Update _next_gapless_doc_number to support PurchaseOrder (PO-YYYY-NNNNNN)
--    with locked search_path = ''
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._next_gapless_doc_number(
  p_company_id uuid,
  p_branch_code text,
  p_doc_type text,
  p_fiscal_year integer DEFAULT EXTRACT(YEAR FROM now())::integer
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_company uuid := COALESCE(p_company_id, '00000000-0000-0000-0000-000000000001'::uuid);
  v_branch text := COALESCE(NULLIF(upper(trim(p_branch_code)), ''), 'HQ');
  v_seq integer;
  v_prefix text;
BEGIN
  INSERT INTO public.invoice_sequences (company_id, branch_code, doc_type, fiscal_year, last_number)
  VALUES (v_company, v_branch, p_doc_type, p_fiscal_year, 1)
  ON CONFLICT (company_id, branch_code, doc_type, fiscal_year)
  DO UPDATE SET
    last_number = public.invoice_sequences.last_number + 1,
    updated_at = now()
  RETURNING last_number INTO v_seq;

  v_prefix := CASE p_doc_type
    WHEN 'Invoice' THEN 'INV'
    WHEN 'Quotation' THEN 'QT'
    WHEN 'CreditNote' THEN 'CN'
    WHEN 'PurchaseOrder' THEN 'PO'
    ELSE 'JE'
  END;

  IF v_branch = 'HQ' THEN
    RETURN format('%s-%s-%s', v_prefix, p_fiscal_year, lpad(v_seq::text, 6, '0'));
  END IF;
  RETURN format('%s-%s-%s-%s', v_prefix, v_branch, p_fiscal_year, lpad(v_seq::text, 6, '0'));
END;
$$;

REVOKE ALL ON FUNCTION public._next_gapless_doc_number(uuid, text, text, integer) FROM PUBLIC, anon, authenticated;

-- ----------------------------------------------------------------------------
-- 4. Phase 3 Imports & Suppliers Server RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_supplier_secure(
  p_name text,
  p_country text DEFAULT '',
  p_contact_person text DEFAULT '',
  p_phone text DEFAULT '',
  p_email text DEFAULT '',
  p_currency text DEFAULT 'USD',
  p_payment_terms text DEFAULT ''
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_clean_phone text := trim(COALESCE(p_phone, ''));
  v_phone_enc bytea := NULL;
  v_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;
  IF length(trim(COALESCE(p_name, ''))) < 2 THEN
    RAISE EXCEPTION 'SUPPLIER_NAME_REQUIRED';
  END IF;

  BEGIN
    IF v_clean_phone <> '' THEN
      v_phone_enc := public.encrypt_pii(v_clean_phone);
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      v_phone_enc := NULL;
  END;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  INSERT INTO public.suppliers (
    name, country, contact_person, phone_enc, phone_last4, email,
    currency, payment_terms, total_payable_etb, created_by_uid
  )
  VALUES (
    trim(p_name),
    trim(COALESCE(p_country, '')),
    trim(COALESCE(p_contact_person, '')),
    v_phone_enc,
    right(regexp_replace(v_clean_phone, '\D', '', 'g'), 4),
    lower(trim(COALESCE(p_email, ''))),
    CASE WHEN p_currency IN ('USD', 'EUR', 'CNY', 'AED', 'ETB') THEN p_currency ELSE 'USD' END,
    trim(COALESCE(p_payment_terms, '')),
    0,
    v_uid
  )
  RETURNING id INTO v_id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SUPPLIER_CREATED', 'supplier', v_id::text,
    format('Registered supplier %s (%s)', trim(p_name), COALESCE(NULLIF(trim(p_country), ''), 'International')),
    jsonb_build_object('currency', p_currency)
  );

  RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION public.create_supplier_secure(text, text, text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_supplier_secure(text, text, text, text, text, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.create_purchase_order_server(
  p_supplier_id uuid,
  p_currency text,
  p_exchange_rate_to_etb numeric,
  p_freight_cost_etb numeric DEFAULT 0,
  p_customs_duty_etb numeric DEFAULT 0,
  p_other_costs_etb numeric DEFAULT 0,
  p_warehouse_ref text DEFAULT 'Kaliti Main Hub',
  p_notes text DEFAULT '',
  p_items jsonb DEFAULT '[]'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_sup public.suppliers%ROWTYPE;
  v_wh_id uuid;
  v_rate numeric(14,6) := GREATEST(0.0001, COALESCE(p_exchange_rate_to_etb, 1));
  v_freight numeric(14,2) := GREATEST(0, ROUND(COALESCE(p_freight_cost_etb, 0), 2));
  v_customs numeric(14,2) := GREATEST(0, ROUND(COALESCE(p_customs_duty_etb, 0), 2));
  v_other numeric(14,2) := GREATEST(0, ROUND(COALESCE(p_other_costs_etb, 0), 2));
  v_overhead numeric(14,2);
  v_subtotal numeric(14,2) := 0;
  v_total_landed numeric(14,2) := 0;
  v_po_id uuid;
  v_po_number text;
  v_item jsonb;
  v_prod public.products%ROWTYPE;
  v_qty integer;
  v_unit_fx numeric(14,4);
  v_line_etb numeric(14,2);
  v_share numeric;
  v_unit_landed numeric(14,2);
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;
  IF jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'ITEMS_REQUIRED';
  END IF;

  SELECT * INTO v_sup FROM public.suppliers WHERE id = p_supplier_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SUPPLIER_NOT_FOUND';
  END IF;

  v_wh_id := public._resolve_warehouse_id(p_warehouse_ref);
  IF v_wh_id IS NULL THEN
    RAISE EXCEPTION 'WAREHOUSE_NOT_FOUND';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  -- Compute merchandise subtotal in ETB
  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
  LOOP
    SELECT * INTO v_prod FROM public.products WHERE id = (v_item ->> 'productId')::uuid;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
    END IF;
    v_qty := GREATEST(1, COALESCE((v_item ->> 'quantity')::integer, 1));
    v_unit_fx := GREATEST(0, ROUND(COALESCE((v_item ->> 'unitForeignCost')::numeric, 0), 4));
    v_subtotal := ROUND(v_subtotal + (v_qty * v_unit_fx * v_rate), 2);
  END LOOP;

  v_overhead := ROUND(v_freight + v_customs + v_other, 2);
  v_total_landed := ROUND(v_subtotal + v_overhead, 2);

  v_po_number := public._next_gapless_doc_number(
    v_settings.company_id,
    'HQ',
    'PurchaseOrder',
    EXTRACT(YEAR FROM now())::integer
  );

  INSERT INTO public.purchase_orders (
    po_number, supplier_id, warehouse_id, status, currency, exchange_rate_to_etb,
    freight_cost_etb, customs_duty_etb, other_costs_etb, subtotal_etb,
    total_landed_cost_etb, paid_amount_etb, notes, created_by_uid
  )
  VALUES (
    v_po_number, v_sup.id, v_wh_id, 'Ordered',
    CASE WHEN p_currency IN ('USD', 'EUR', 'CNY', 'AED', 'ETB') THEN p_currency ELSE v_sup.currency END,
    v_rate, v_freight, v_customs, v_other, v_subtotal,
    v_total_landed, 0, trim(COALESCE(p_notes, '')), v_uid
  )
  RETURNING id INTO v_po_id;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
  LOOP
    v_qty := GREATEST(1, COALESCE((v_item ->> 'quantity')::integer, 1));
    v_unit_fx := GREATEST(0, ROUND(COALESCE((v_item ->> 'unitForeignCost')::numeric, 0), 4));
    v_line_etb := ROUND(v_qty * v_unit_fx * v_rate, 2);
    v_share := CASE WHEN v_subtotal > 0 THEN v_line_etb / v_subtotal ELSE (1.0 / jsonb_array_length(p_items)) END;
    v_unit_landed := ROUND((v_line_etb + (v_overhead * v_share)) / v_qty, 2);

    INSERT INTO public.purchase_order_lines (
      purchase_order_id, product_id, quantity, unit_foreign_cost, unit_landed_cost_etb
    )
    VALUES (
      v_po_id, (v_item ->> 'productId')::uuid, v_qty, v_unit_fx, v_unit_landed
    );
  END LOOP;

  UPDATE public.suppliers
  SET total_payable_etb = ROUND(total_payable_etb + v_total_landed, 2),
      updated_at = now()
  WHERE id = v_sup.id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'PO_CREATED', 'purchase_order', v_po_id::text,
    format('Created import PO %s from %s (Landed ETB %s)', v_po_number, v_sup.name, v_total_landed),
    jsonb_build_object('po_number', v_po_number, 'total_landed_cost_etb', v_total_landed)
  );

  RETURN jsonb_build_object('id', v_po_id, 'po_number', v_po_number, 'total_landed_cost_etb', v_total_landed);
END;
$$;

REVOKE ALL ON FUNCTION public.create_purchase_order_server(uuid, text, numeric, numeric, numeric, numeric, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_order_server(uuid, text, numeric, numeric, numeric, numeric, text, text, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.advance_purchase_order_status(
  p_po_id uuid,
  p_next_status text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_po public.purchase_orders%ROWTYPE;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;
  IF p_next_status NOT IN ('In Transit', 'Customs Clearance') THEN
    RAISE EXCEPTION 'INVALID_PO_STATUS';
  END IF;

  SELECT * INTO v_po FROM public.purchase_orders WHERE id = p_po_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'IMPORT_ORDER_NOT_FOUND';
  END IF;
  IF v_po.status = 'Received' THEN
    RAISE EXCEPTION 'PO_ALREADY_RECEIVED';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  UPDATE public.purchase_orders
  SET status = p_next_status,
      updated_at = now()
  WHERE id = v_po.id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'PO_STATUS_ADVANCED', 'purchase_order', v_po.id::text,
    format('Updated PO %s status: %s -> %s', v_po.po_number, v_po.status, p_next_status),
    jsonb_build_object('po_number', v_po.po_number, 'status', p_next_status)
  );

  RETURN v_po.id;
END;
$$;

REVOKE ALL ON FUNCTION public.advance_purchase_order_status(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.advance_purchase_order_status(uuid, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.receive_purchase_order_server(
  p_po_id uuid,
  p_serials_by_product jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_po public.purchase_orders%ROWTYPE;
  v_line record;
  v_prod public.products%ROWTYPE;
  v_clean_serials text[];
  v_sn text;
  v_sn_id uuid;
  v_existing_qty integer;
  v_new_weighted_cost numeric(14,2);
  v_je_number text;
  v_je_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  IF v_settings.period_lock_before IS NOT NULL AND CURRENT_DATE <= v_settings.period_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED';
  END IF;

  SELECT * INTO v_po FROM public.purchase_orders WHERE id = p_po_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'IMPORT_ORDER_NOT_FOUND';
  END IF;
  IF v_po.status = 'Received' THEN
    RAISE EXCEPTION 'PO_ALREADY_RECEIVED';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  FOR v_line IN
    SELECT * FROM public.purchase_order_lines WHERE purchase_order_id = v_po.id ORDER BY id ASC
  LOOP
    SELECT * INTO v_prod FROM public.products WHERE id = v_line.product_id FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
    END IF;

    SELECT COALESCE(SUM(CASE
      WHEN movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
      THEN quantity_delta ELSE 0 END), 0)::integer
    INTO v_existing_qty
    FROM public.stock_movements
    WHERE product_id = v_prod.id;

    v_new_weighted_cost := CASE
      WHEN (GREATEST(0, v_existing_qty) + v_line.quantity) > 0 THEN
        ROUND(
          ((GREATEST(0, v_existing_qty) * v_prod.purchase_cost_etb) + (v_line.quantity * v_line.unit_landed_cost_etb))
          / (GREATEST(0, v_existing_qty) + v_line.quantity),
          2
        )
      ELSE v_line.unit_landed_cost_etb
    END;

    IF v_prod.is_serialized THEN
      SELECT ARRAY(
        SELECT DISTINCT upper(trim(x))
        FROM jsonb_array_elements_text(COALESCE(p_serials_by_product -> v_prod.id::text, '[]'::jsonb)) AS x
        WHERE trim(x) <> ''
      ) INTO v_clean_serials;

      IF COALESCE(array_length(v_clean_serials, 1), 0) <> v_line.quantity THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;

      FOREACH v_sn IN ARRAY v_clean_serials
      LOOP
        IF length(v_sn) < 3 THEN
          RAISE EXCEPTION 'INVALID_FORMAT';
        END IF;
        INSERT INTO public.serial_numbers (
          serial_no, product_id, warehouse_id, status, purchase_cost_etb,
          supplier_po_id, notes, created_by_uid
        )
        VALUES (
          v_sn, v_prod.id, v_po.warehouse_id, 'in_stock', v_line.unit_landed_cost_etb,
          v_po.id, format('Received on %s', v_po.po_number), v_uid
        )
        RETURNING id INTO v_sn_id;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_po.warehouse_id, v_sn_id, 'receive', 1,
          format('Import PO %s received', v_po.po_number), v_po.po_number, v_po.id, v_uid
        );
      END LOOP;

      UPDATE public.purchase_order_lines
      SET received_serials = to_jsonb(v_clean_serials)
      WHERE id = v_line.id;
    ELSE
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_po.warehouse_id, 'receive', v_line.quantity,
        format('Import PO %s received', v_po.po_number), v_po.po_number, v_po.id, v_uid
      );
    END IF;

    UPDATE public.products
    SET purchase_cost_etb = v_new_weighted_cost,
        landed_cost_etb = v_line.unit_landed_cost_etb,
        updated_at = now()
    WHERE id = v_prod.id;
  END LOOP;

  UPDATE public.purchase_orders
  SET status = 'Received',
      received_at = now(),
      updated_at = now()
  WHERE id = v_po.id;

  -- Post balanced inventory receipt double-entry journal
  IF v_po.total_landed_cost_etb > 0 THEN
    v_je_number := public._next_gapless_doc_number(
      v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM now())::integer
    );
    INSERT INTO public.journal_entries (
      entry_number, source_type, source_id, entry_date, description, posted_by_uid
    )
    VALUES (
      v_je_number, 'purchase_receipt', v_po.id, CURRENT_DATE,
      format('Import shipment %s received into warehouse', v_po.po_number), v_uid
    )
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES
      (v_je_id, '1400', 'Inventory Asset', v_po.total_landed_cost_etb, 0),
      (v_je_id, '2000', 'Accounts Payable', 0, v_po.total_landed_cost_etb);
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'PO_RECEIVED', 'purchase_order', v_po.id::text,
    format('Received import shipment %s into stock (Landed ETB %s)', v_po.po_number, v_po.total_landed_cost_etb),
    jsonb_build_object('po_number', v_po.po_number, 'journal_entry', v_je_number)
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN jsonb_build_object('id', v_po.id, 'po_number', v_po.po_number, 'status', 'Received', 'journal_entry_number', v_je_number);
END;
$$;

REVOKE ALL ON FUNCTION public.receive_purchase_order_server(uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.receive_purchase_order_server(uuid, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.record_import_payment_server(
  p_po_id uuid,
  p_amount_etb numeric,
  p_account text DEFAULT 'Bank',
  p_payment_method text DEFAULT 'Bank Transfer',
  p_reference text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_po public.purchase_orders%ROWTYPE;
  v_amt numeric(14,2);
  v_next_paid numeric(14,2);
  v_account text := CASE WHEN p_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := COALESCE(NULLIF(trim(p_payment_method), ''), 'Bank Transfer');
  v_je_number text;
  v_je_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  IF v_settings.period_lock_before IS NOT NULL AND CURRENT_DATE <= v_settings.period_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED';
  END IF;

  SELECT * INTO v_po FROM public.purchase_orders WHERE id = p_po_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'IMPORT_ORDER_NOT_FOUND';
  END IF;

  v_amt := ROUND(COALESCE(p_amount_etb, 0), 2);
  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT';
  END IF;
  v_amt := LEAST(v_amt, GREATEST(0, ROUND(v_po.total_landed_cost_etb - v_po.paid_amount_etb, 2)));
  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'PO_ALREADY_SETTLED';
  END IF;

  v_next_paid := ROUND(v_po.paid_amount_etb + v_amt, 2);
  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  UPDATE public.purchase_orders
  SET paid_amount_etb = v_next_paid,
      updated_at = now()
  WHERE id = v_po.id;

  UPDATE public.suppliers
  SET total_payable_etb = GREATEST(0, ROUND(total_payable_etb - v_amt, 2)),
      updated_at = now()
  WHERE id = v_po.supplier_id;

  INSERT INTO public.payments (
    direction, purchase_order_id, amount_etb, payment_method, account, reference_code, recorded_by_uid
  )
  VALUES (
    'outbound', v_po.id, v_amt, v_method, v_account,
    COALESCE(NULLIF(trim(p_reference), ''), v_po.po_number), v_uid
  );

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
  )
  VALUES (
    v_account, 'Outflow', 'Import Payment', v_po.id,
    COALESCE(NULLIF(trim(p_reference), ''), v_po.po_number),
    format('Supplier payment for %s', v_po.po_number), v_amt, v_uid
  );

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM now())::integer
  );
  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'purchase_receipt', v_po.id, CURRENT_DATE,
    format('Supplier payment on %s', v_po.po_number), v_uid
  )
  RETURNING id INTO v_je_id;

  INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
  VALUES
    (v_je_id, '2000', 'Accounts Payable', v_amt, 0),
    (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      0, v_amt
    );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'IMPORT_PAYMENT_RECORDED', 'purchase_order', v_po.id::text,
    format('Recorded ETB %s supplier payment for %s (%s)', v_amt, v_po.po_number, v_account),
    jsonb_build_object('po_number', v_po.po_number, 'amount_etb', v_amt)
  );

  RETURN jsonb_build_object('id', v_po.id, 'paid_amount_etb', v_next_paid, 'journal_entry_number', v_je_number);
END;
$$;

REVOKE ALL ON FUNCTION public.record_import_payment_server(uuid, numeric, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_import_payment_server(uuid, numeric, text, text, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. Phase 3 Finance & Settings Server RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_expense_server(
  p_category text,
  p_description text,
  p_amount_etb numeric,
  p_payment_method text DEFAULT 'Bank Transfer',
  p_account text DEFAULT 'Bank',
  p_reference_code text DEFAULT '',
  p_incurred_date date DEFAULT CURRENT_DATE
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_amt numeric(14,2) := ROUND(COALESCE(p_amount_etb, 0), 2);
  v_date date := COALESCE(p_incurred_date, CURRENT_DATE);
  v_account text := CASE WHEN p_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := CASE WHEN p_payment_method IN ('Cash', 'Bank Transfer', 'Mobile Money', 'Cheque') THEN p_payment_method ELSE 'Bank Transfer' END;
  v_exp_id uuid;
  v_je_number text;
  v_je_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;
  IF v_amt <= 0 OR length(trim(COALESCE(p_description, ''))) < 2 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  IF v_settings.period_lock_before IS NOT NULL AND v_date <= v_settings.period_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  INSERT INTO public.expenses (
    category, description, amount_etb, payment_method, account,
    reference_code, incurred_date, recorded_by_uid
  )
  VALUES (
    COALESCE(NULLIF(trim(p_category), ''), 'Other'),
    trim(p_description),
    v_amt,
    v_method,
    v_account,
    trim(COALESCE(p_reference_code, '')),
    v_date,
    v_uid
  )
  RETURNING id INTO v_exp_id;

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
  )
  VALUES (
    v_account, 'Outflow', 'Expense', v_exp_id,
    trim(COALESCE(p_reference_code, '')),
    format('%s: %s', COALESCE(NULLIF(trim(p_category), ''), 'Other'), trim(p_description)),
    v_amt, v_uid
  );

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM v_date)::integer
  );

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'expense', v_exp_id, v_date,
    format('Expense (%s): %s', COALESCE(NULLIF(trim(p_category), ''), 'Other'), trim(p_description)),
    v_uid
  )
  RETURNING id INTO v_je_id;

  INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
  VALUES
    (v_je_id, '6000', 'Operating Expenses', v_amt, 0),
    (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      0, v_amt
    );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'EXPENSE_RECORDED', 'expense', v_exp_id::text,
    format('Recorded expense %s (%s) ETB %s via %s', COALESCE(p_category, 'Other'), trim(p_description), v_amt, v_account),
    jsonb_build_object('category', p_category, 'amount_etb', v_amt, 'journal_entry', v_je_number)
  );

  RETURN jsonb_build_object('id', v_exp_id, 'journal_entry_number', v_je_number);
END;
$$;

REVOKE ALL ON FUNCTION public.create_expense_server(text, text, numeric, text, text, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_expense_server(text, text, numeric, text, text, text, date) TO authenticated;

CREATE OR REPLACE FUNCTION public.update_financial_settings_server(
  p_vat_rate_percent numeric DEFAULT NULL,
  p_period_lock_before date DEFAULT NULL,
  p_clear_period_lock boolean DEFAULT false,
  p_backup_public_key_pem text DEFAULT NULL
)
RETURNS public.settings
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  IF p_backup_public_key_pem IS NOT NULL AND v_role <> 'super_admin' THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only super_admin can configure backup public key.';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SETTINGS_NOT_FOUND';
  END IF;

  UPDATE public.settings
  SET vat_rate_percent = COALESCE(LEAST(100, GREATEST(0, ROUND(p_vat_rate_percent, 2))), vat_rate_percent),
      period_lock_before = CASE
        WHEN COALESCE(p_clear_period_lock, false) THEN NULL
        WHEN p_period_lock_before IS NOT NULL THEN p_period_lock_before
        ELSE period_lock_before
      END,
      backup_public_key_pem = COALESCE(p_backup_public_key_pem, backup_public_key_pem),
      updated_by_uid = v_uid,
      updated_at = now()
  WHERE id = v_settings.id
  RETURNING * INTO v_settings;

  IF p_backup_public_key_pem IS NOT NULL THEN
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'BACKUP_PUBLIC_KEY_UPDATED', 'settings', v_settings.id::text,
      'Updated public encryption key used for manual backups (private key never stored)',
      jsonb_build_object('has_key', length(trim(v_settings.backup_public_key_pem)) > 0)
    );
  END IF;

  RETURN v_settings;
END;
$$;

REVOKE ALL ON FUNCTION public.update_financial_settings_server(numeric, date, boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_financial_settings_server(numeric, date, boolean, text) TO authenticated;
-- ===== 008_phase3_backup_monitor_cleanup_and_migration.sql =====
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
-- ===== 009_phase3_security_definer_search_path_and_idempotency_fixes.sql =====
-- ============================================================================
-- BEU ERP - Phase 3 Migration 009: Security Definer Hardening (SET search_path = '')
-- & Offline Draft Idempotency Key Support
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- ============================================================================

CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
DO $$
BEGIN
  ALTER EXTENSION pgcrypto SET SCHEMA extensions;
EXCEPTION
  WHEN OTHERS THEN NULL;
END;
$$;

-- ----------------------------------------------------------------------------
-- 1. Offline Draft Upload Idempotency Key on public.sales
-- ----------------------------------------------------------------------------
ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS client_idempotency_key text;

CREATE UNIQUE INDEX IF NOT EXISTS idx_sales_user_idempotency_key
  ON public.sales(registered_by_uid, client_idempotency_key)
  WHERE client_idempotency_key IS NOT NULL;

-- ----------------------------------------------------------------------------
-- 2. Re-create ALL Phase 1 & Phase 2 SECURITY DEFINER + Trigger Functions
--    with explicit SET search_path = '' and fully qualified object names
-- ----------------------------------------------------------------------------

-- [001] Field Encryption Helpers
CREATE OR REPLACE FUNCTION public._resolve_field_encryption_key()
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_key text;
BEGIN
  IF pg_catalog.to_regclass('vault.decrypted_secrets') IS NOT NULL THEN
    EXECUTE
      'SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = $1 ORDER BY created_at DESC LIMIT 1'
      INTO v_key
      USING 'erp_field_encryption_key';
  END IF;

  IF v_key IS NULL OR pg_catalog.length(pg_catalog.btrim(v_key)) = 0 THEN
    v_key := pg_catalog.current_setting('app.field_encryption_key', true);
  END IF;

  RETURN NULLIF(pg_catalog.btrim(v_key), '');
END;
$$;

CREATE OR REPLACE FUNCTION public.encrypt_pii(plaintext text)
RETURNS bytea
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_clean text;
  v_key text;
BEGIN
  v_clean := NULLIF(pg_catalog.btrim(COALESCE(plaintext, '')), '');
  IF v_clean IS NULL THEN
    RETURN NULL;
  END IF;

  v_key := public._resolve_field_encryption_key();
  IF v_key IS NULL THEN
    RAISE EXCEPTION 'ERP_FIELD_ENCRYPTION_KEY is not configured in Supabase Vault or server settings.';
  END IF;

  RETURN extensions.pgp_sym_encrypt(v_clean, v_key, 'cipher-algo=aes256');
END;
$$;

CREATE OR REPLACE FUNCTION public.decrypt_pii(ciphertext bytea)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_key text;
BEGIN
  IF ciphertext IS NULL THEN
    RETURN NULL;
  END IF;

  v_key := public._resolve_field_encryption_key();
  IF v_key IS NULL THEN
    RETURN NULL;
  END IF;

  RETURN extensions.pgp_sym_decrypt(ciphertext, v_key);
EXCEPTION
  WHEN OTHERS THEN
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public._resolve_field_encryption_key() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.encrypt_pii(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.decrypt_pii(bytea) FROM PUBLIC, anon;

CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

-- [002] Role & MFA Helpers
CREATE OR REPLACE FUNCTION public.current_role()
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p.role
  FROM public.profiles p
  WHERE p.id = auth.uid()
    AND p.status = 'active'
  LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.is_active_staff()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.id = auth.uid()
      AND p.status = 'active'
  );
$$;

CREATE OR REPLACE FUNCTION public.requires_mfa_role(p_role text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT COALESCE(p_role, '') IN ('super_admin', 'general_manager', 'accountant');
$$;

CREATE OR REPLACE FUNCTION public.is_mfa_aal2()
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT COALESCE(auth.jwt() ->> 'aal', 'aal1') = 'aal2';
$$;

REVOKE ALL ON FUNCTION public.current_role() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_role() TO authenticated;
REVOKE ALL ON FUNCTION public.is_active_staff() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_active_staff() TO authenticated;
REVOKE ALL ON FUNCTION public.requires_mfa_role(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.requires_mfa_role(text) TO authenticated;
REVOKE ALL ON FUNCTION public.is_mfa_aal2() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_mfa_aal2() TO authenticated;

-- [003] Audit Log Hash Chain & Security RPCs
CREATE OR REPLACE FUNCTION public.prevent_audit_log_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'audit_log is strictly append-only; UPDATE and DELETE are forbidden.';
END;
$$;

CREATE OR REPLACE FUNCTION public.compute_audit_row_hash(
  p_prev_hash text,
  p_id uuid,
  p_actor_uid uuid,
  p_actor_email text,
  p_actor_role text,
  p_action text,
  p_entity_type text,
  p_entity_id text,
  p_summary text,
  p_metadata jsonb,
  p_created_at timestamptz
)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.encode(
    extensions.digest(
      pg_catalog.concat_ws(
        '|',
        COALESCE(p_prev_hash, 'GENESIS'),
        p_id::text,
        COALESCE(p_actor_uid::text, 'system'),
        COALESCE(p_actor_email, 'system'),
        COALESCE(p_actor_role, 'system'),
        COALESCE(p_action, ''),
        COALESCE(p_entity_type, ''),
        COALESCE(p_entity_id, ''),
        COALESCE(p_summary, ''),
        COALESCE(p_metadata::text, '{}'),
        pg_catalog.to_char(p_created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
      ),
      'sha256'
    ),
    'hex'
  );
$$;

CREATE OR REPLACE FUNCTION public.trg_build_audit_hash_chain()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_prev_hash text;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(72819401);

  IF NEW.id IS NULL THEN
    NEW.id := pg_catalog.gen_random_uuid();
  END IF;
  IF NEW.created_at IS NULL THEN
    NEW.created_at := now();
  END IF;
  IF NEW.metadata IS NULL THEN
    NEW.metadata := '{}'::jsonb;
  END IF;

  SELECT row_hash
  INTO v_prev_hash
  FROM public.audit_log
  ORDER BY seq DESC
  LIMIT 1;

  NEW.prev_hash := COALESCE(v_prev_hash, 'GENESIS');
  NEW.row_hash := public.compute_audit_row_hash(
    NEW.prev_hash,
    NEW.id,
    NEW.actor_uid,
    NEW.actor_email,
    NEW.actor_role,
    NEW.action,
    NEW.entity_type,
    NEW.entity_id,
    NEW.summary,
    NEW.metadata,
    NEW.created_at
  );

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public._write_audit_internal(
  p_actor_uid uuid,
  p_actor_email text,
  p_actor_role text,
  p_action text,
  p_entity_type text,
  p_entity_id text,
  p_summary text,
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id uuid := pg_catalog.gen_random_uuid();
BEGIN
  INSERT INTO public.audit_log (
    id, prev_hash, row_hash, actor_uid, actor_email, actor_role,
    action, entity_type, entity_id, summary, metadata
  )
  VALUES (
    v_id, '', '', p_actor_uid, COALESCE(p_actor_email, 'system'),
    COALESCE(p_actor_role, 'system'), p_action, p_entity_type,
    COALESCE(p_entity_id, ''), p_summary, COALESCE(p_metadata, '{}'::jsonb)
  );
  RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION public._write_audit_internal(uuid, text, text, text, text, text, text, jsonb) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.log_security_audit_event(
  p_action text,
  p_entity_type text,
  p_entity_id text DEFAULT '',
  p_summary text DEFAULT '',
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_email text;
  v_role text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required for audit logging.';
  END IF;

  IF p_action NOT IN (
    'AUTH_LOGIN_SUCCESS',
    'AUTH_LOGOUT',
    'AUTH_MFA_ENROLLED',
    'AUTH_MFA_VERIFIED',
    'AUTH_PASSWORD_CHANGED',
    'PIN_LOCK_ACTIVATED',
    'PIN_LOCKOUT_WIPE',
    'BACKUP_EXPORTED',
    'BACKUP_RESTORED'
  ) THEN
    RAISE EXCEPTION 'Unsupported client security audit action: %', p_action;
  END IF;

  SELECT COALESCE(p.email, auth.jwt() ->> 'email', v_uid::text), COALESCE(p.role, 'unknown')
  INTO v_email, v_role
  FROM public.profiles p
  WHERE p.id = v_uid;

  RETURN public._write_audit_internal(
    v_uid,
    COALESCE(v_email, auth.jwt() ->> 'email', 'unknown'),
    COALESCE(v_role, 'unknown'),
    p_action,
    COALESCE(NULLIF(pg_catalog.btrim(p_entity_type), ''), 'session'),
    COALESCE(p_entity_id, ''),
    COALESCE(NULLIF(pg_catalog.btrim(p_summary), ''), p_action),
    COALESCE(p_metadata, '{}'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.log_security_audit_event(text, text, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.log_security_audit_event(text, text, text, text, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.verify_audit_chain()
RETURNS TABLE (
  is_valid boolean,
  total_rows bigint,
  broken_seq bigint,
  detail text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_role text;
  v_rec record;
  v_expected_prev text := 'GENESIS';
  v_expected_hash text;
  v_count bigint := 0;
BEGIN
  IF auth.uid() IS NOT NULL THEN
    v_role := public.current_role();
    IF v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'Insufficient privileges to verify audit chain.';
    END IF;
  END IF;

  FOR v_rec IN
    SELECT *
    FROM public.audit_log
    ORDER BY seq ASC
  LOOP
    v_count := v_count + 1;

    IF v_rec.prev_hash IS DISTINCT FROM v_expected_prev THEN
      RETURN QUERY SELECT
        false,
        v_count,
        v_rec.seq,
        pg_catalog.format('Chain break at seq %s: expected prev_hash %s, found %s', v_rec.seq, v_expected_prev, v_rec.prev_hash);
      RETURN;
    END IF;

    v_expected_hash := public.compute_audit_row_hash(
      v_rec.prev_hash,
      v_rec.id,
      v_rec.actor_uid,
      v_rec.actor_email,
      v_rec.actor_role,
      v_rec.action,
      v_rec.entity_type,
      v_rec.entity_id,
      v_rec.summary,
      v_rec.metadata,
      v_rec.created_at
    );

    IF v_rec.row_hash IS DISTINCT FROM v_expected_hash THEN
      RETURN QUERY SELECT
        false,
        v_count,
        v_rec.seq,
        pg_catalog.format('Hash mismatch (tampering detected) at seq %s', v_rec.seq);
      RETURN;
    END IF;

    v_expected_prev := v_rec.row_hash;
  END LOOP;

  RETURN QUERY SELECT true, v_count, NULL::bigint, 'All audit log entries verified intact.'::text;
END;
$$;

REVOKE ALL ON FUNCTION public.verify_audit_chain() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_audit_chain() TO authenticated;

CREATE OR REPLACE FUNCTION public._audit_actor_info()
RETURNS TABLE (actor_uid uuid, actor_email text, actor_role text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT
    auth.uid() AS actor_uid,
    COALESCE((SELECT p.email FROM public.profiles p WHERE p.id = auth.uid()), auth.jwt() ->> 'email', 'system') AS actor_email,
    COALESCE((SELECT p.role FROM public.profiles p WHERE p.id = auth.uid()), 'system') AS actor_role;
$$;

CREATE OR REPLACE FUNCTION public.trg_audit_profile_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor record;
BEGIN
  SELECT * INTO v_actor FROM public._audit_actor_info();

  IF TG_OP = 'INSERT' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'USER_PROFILE_CREATED', 'profile', NEW.id::text,
      pg_catalog.format('Created staff profile %s with role %s', COALESCE(NEW.email, NEW.display_name), NEW.role),
      pg_catalog.jsonb_build_object('role', NEW.role, 'status', NEW.status)
    );
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.role IS DISTINCT FROM OLD.role OR NEW.status IS DISTINCT FROM OLD.status THEN
      PERFORM public._write_audit_internal(
        v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
        'USER_ROLE_STATUS_CHANGED', 'profile', NEW.id::text,
        pg_catalog.format('Updated %s: role %s -> %s, status %s -> %s', COALESCE(NEW.email, NEW.display_name), OLD.role, NEW.role, OLD.status, NEW.status),
        pg_catalog.jsonb_build_object('old_role', OLD.role, 'new_role', NEW.role, 'old_status', OLD.status, 'new_status', NEW.status)
      );
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'USER_PROFILE_DELETED', 'profile', OLD.id::text,
      pg_catalog.format('Deleted staff profile %s', COALESCE(OLD.email, OLD.display_name)),
      pg_catalog.jsonb_build_object('role', OLD.role)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.trg_audit_product_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor record;
BEGIN
  SELECT * INTO v_actor FROM public._audit_actor_info();

  IF TG_OP = 'UPDATE' THEN
    IF NEW.purchase_cost_etb IS DISTINCT FROM OLD.purchase_cost_etb
       OR NEW.landed_cost_etb IS DISTINCT FROM OLD.landed_cost_etb
       OR NEW.selling_price_etb IS DISTINCT FROM OLD.selling_price_etb THEN
      PERFORM public._write_audit_internal(
        v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
        'PRODUCT_PRICE_COST_UPDATED', 'product', NEW.id::text,
        pg_catalog.format('Updated pricing/cost for %s (%s)', NEW.name, NEW.model_number),
        pg_catalog.jsonb_build_object(
          'old_purchase_cost', OLD.purchase_cost_etb,
          'new_purchase_cost', NEW.purchase_cost_etb,
          'old_landed_cost', OLD.landed_cost_etb,
          'new_landed_cost', NEW.landed_cost_etb,
          'old_selling_price', OLD.selling_price_etb,
          'new_selling_price', NEW.selling_price_etb
        )
      );
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'PRODUCT_DELETED', 'product', OLD.id::text,
      pg_catalog.format('Deleted product %s (%s)', OLD.name, OLD.model_number),
      pg_catalog.jsonb_build_object('model_number', OLD.model_number)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.trg_audit_settings_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor record;
BEGIN
  SELECT * INTO v_actor FROM public._audit_actor_info();

  IF TG_OP = 'UPDATE' THEN
    IF NEW.vat_rate_percent IS DISTINCT FROM OLD.vat_rate_percent
       OR NEW.period_lock_before IS DISTINCT FROM OLD.period_lock_before
       OR NEW.max_unapproved_discount_percent IS DISTINCT FROM OLD.max_unapproved_discount_percent THEN
      PERFORM public._write_audit_internal(
        v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
        CASE
          WHEN NEW.period_lock_before IS DISTINCT FROM OLD.period_lock_before THEN 'ACCOUNTING_PERIOD_LOCK_UPDATED'
          ELSE 'FINANCIAL_SETTINGS_UPDATED'
        END,
        'settings', NEW.id::text,
        pg_catalog.format('Updated settings: VAT %s%% -> %s%%, lock %s -> %s',
          OLD.vat_rate_percent, NEW.vat_rate_percent,
          COALESCE(OLD.period_lock_before::text, 'none'), COALESCE(NEW.period_lock_before::text, 'none')
        ),
        pg_catalog.jsonb_build_object(
          'old_vat', OLD.vat_rate_percent,
          'new_vat', NEW.vat_rate_percent,
          'old_lock', OLD.period_lock_before,
          'new_lock', NEW.period_lock_before
        )
      );
    END IF;
    RETURN NEW;
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.trg_audit_sales_security()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor record;
BEGIN
  SELECT * INTO v_actor FROM public._audit_actor_info();

  IF TG_OP = 'UPDATE' THEN
    IF NEW.discount_approved_by IS DISTINCT FROM OLD.discount_approved_by
       AND NEW.discount_approved_by IS NOT NULL THEN
      PERFORM public._write_audit_internal(
        v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
        'DISCOUNT_APPROVED', 'sale', NEW.id::text,
        pg_catalog.format('Approved %s%% discount on sale %s', NEW.discount_percent, COALESCE(NEW.document_number, NEW.draft_token::text)),
        pg_catalog.jsonb_build_object('discount_percent', NEW.discount_percent, 'approved_by', NEW.discount_approved_by)
      );
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'SALE_DELETED', 'sale', OLD.id::text,
      pg_catalog.format('Deleted draft/sale %s', COALESCE(OLD.document_number, OLD.draft_token::text)),
      pg_catalog.jsonb_build_object('status', OLD.status)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.check_and_record_login_attempt(
  p_identifier text,
  p_action text DEFAULT 'check',
  p_succeeded boolean DEFAULT false
)
RETURNS TABLE (
  is_locked boolean,
  retry_after_seconds integer,
  failed_attempts integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_hash text;
  v_fails integer := 0;
  v_latest timestamptz;
  v_window interval := interval '15 minutes';
  v_lock_seconds integer := 300;
  v_elapsed integer;
BEGIN
  v_hash := pg_catalog.encode(
    extensions.digest(pg_catalog.lower(pg_catalog.btrim(COALESCE(p_identifier, ''))), 'sha256'),
    'hex'
  );

  IF p_action = 'record' THEN
    INSERT INTO public.auth_login_attempts (identifier_hash, succeeded)
    VALUES (v_hash, p_succeeded);

    IF p_succeeded THEN
      DELETE FROM public.auth_login_attempts
      WHERE identifier_hash = v_hash AND succeeded = false;
    END IF;
  END IF;

  SELECT count(*)::integer, max(attempted_at)
  INTO v_fails, v_latest
  FROM public.auth_login_attempts
  WHERE identifier_hash = v_hash
    AND succeeded = false
    AND attempted_at > (now() - v_window);

  IF v_fails >= 5 AND v_latest IS NOT NULL THEN
    v_elapsed := EXTRACT(EPOCH FROM (now() - v_latest))::integer;
    IF v_elapsed < v_lock_seconds THEN
      RETURN QUERY SELECT true, (v_lock_seconds - v_elapsed), v_fails;
      RETURN;
    END IF;
  END IF;

  RETURN QUERY SELECT false, 0, v_fails;
END;
$$;

REVOKE ALL ON FUNCTION public.check_and_record_login_attempt(text, text, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.check_and_record_login_attempt(text, text, boolean) TO anon, authenticated;

CREATE OR REPLACE FUNCTION public.is_workspace_configured()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.companies WHERE is_configured = true
  ) AND EXISTS (
    SELECT 1 FROM public.profiles WHERE role = 'super_admin' AND status = 'active'
  );
$$;

REVOKE ALL ON FUNCTION public.is_workspace_configured() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_workspace_configured() TO anon, authenticated;

-- [004] Ledger Stock & Warehouse Functions
CREATE OR REPLACE FUNCTION public.prevent_stock_movement_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'stock_movements is strictly append-only; UPDATE and DELETE are forbidden.';
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_stock_movement_balance()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_on_hand integer;
  v_reserved integer;
BEGIN
  SELECT
    COALESCE(SUM(CASE
      WHEN movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
      THEN quantity_delta ELSE 0 END), 0)::integer,
    COALESCE(SUM(CASE
      WHEN movement_type IN ('reserve', 'release')
      THEN quantity_delta ELSE 0 END), 0)::integer
  INTO v_on_hand, v_reserved
  FROM public.stock_movements
  WHERE product_id = NEW.product_id
    AND warehouse_id = NEW.warehouse_id;

  IF v_on_hand < 0 THEN
    RAISE EXCEPTION 'NEGATIVE_STOCK_BLOCKED: Insufficient physical stock in warehouse for product %', NEW.product_id;
  END IF;

  IF v_reserved < 0 THEN
    RAISE EXCEPTION 'INSUFFICIENT_RESERVED_STOCK: Cannot release more units than currently reserved';
  END IF;

  IF v_on_hand < v_reserved THEN
    RAISE EXCEPTION 'INSUFFICIENT_AVAILABLE_STOCK: Available stock cannot drop below reserved stock (% on hand, % reserved)', v_on_hand, v_reserved;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.refresh_stock_summary_mv()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  REFRESH MATERIALIZED VIEW public.product_stock_summary_mv;
EXCEPTION
  WHEN OTHERS THEN
    NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.refresh_stock_summary_mv() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refresh_stock_summary_mv() TO authenticated;

CREATE OR REPLACE FUNCTION public._resolve_warehouse_id(p_warehouse_ref text)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_wh_id uuid;
  v_clean text := pg_catalog.btrim(COALESCE(p_warehouse_ref, ''));
BEGIN
  IF v_clean <> '' THEN
    BEGIN
      v_wh_id := v_clean::uuid;
      SELECT id INTO v_wh_id FROM public.warehouses WHERE id = v_wh_id AND is_active = true LIMIT 1;
      IF v_wh_id IS NOT NULL THEN
        RETURN v_wh_id;
      END IF;
    EXCEPTION WHEN invalid_text_representation THEN
      v_wh_id := NULL;
    END;

    SELECT id INTO v_wh_id
    FROM public.warehouses
    WHERE is_active = true
      AND (pg_catalog.lower(name) = pg_catalog.lower(v_clean) OR pg_catalog.lower(code) = pg_catalog.lower(v_clean))
    LIMIT 1;
    IF v_wh_id IS NOT NULL THEN
      RETURN v_wh_id;
    END IF;
  END IF;

  SELECT id INTO v_wh_id FROM public.warehouses WHERE is_active = true ORDER BY created_at ASC LIMIT 1;
  RETURN v_wh_id;
END;
$$;

REVOKE ALL ON FUNCTION public._resolve_warehouse_id(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.register_product_and_opening_stock(
  p_equipment_type text,
  p_name text,
  p_brand text,
  p_model_number text,
  p_category text,
  p_specifications text DEFAULT '',
  p_power_kva numeric DEFAULT 0,
  p_fuel_type text DEFAULT 'Diesel',
  p_manufacturer text DEFAULT '',
  p_purchase_cost_etb numeric DEFAULT 0,
  p_selling_price_etb numeric DEFAULT 0,
  p_min_stock_level integer DEFAULT 1,
  p_is_serialized boolean DEFAULT true,
  p_warehouse_ref text DEFAULT 'Kaliti Main Hub',
  p_image_url text DEFAULT '',
  p_opening_qty integer DEFAULT 0,
  p_serial_numbers text[] DEFAULT '{}'::text[]
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_wh_id uuid;
  v_product_id uuid;
  v_serial_text text;
  v_serial_id uuid;
  v_clean_serials text[];
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Active staff authentication required.';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Role % cannot register equipment models.', v_role;
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED: Two-factor authentication required.';
  END IF;

  IF p_opening_qty < 0 THEN
    RAISE EXCEPTION 'INVALID_QUANTITY: Opening quantity cannot be negative.';
  END IF;

  v_wh_id := public._resolve_warehouse_id(p_warehouse_ref);
  IF v_wh_id IS NULL THEN
    RAISE EXCEPTION 'WAREHOUSE_NOT_FOUND';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  INSERT INTO public.products (
    equipment_type, name, brand, model_number, category, specifications,
    power_kva, fuel_type, manufacturer, purchase_cost_etb, landed_cost_etb,
    selling_price_etb, min_stock_level, is_serialized, default_warehouse_id,
    image_url, created_by_uid
  )
  VALUES (
    COALESCE(NULLIF(pg_catalog.btrim(p_equipment_type), ''), 'Generator'),
    pg_catalog.btrim(p_name),
    pg_catalog.btrim(p_brand),
    pg_catalog.upper(pg_catalog.btrim(p_model_number)),
    pg_catalog.btrim(p_category),
    COALESCE(p_specifications, ''),
    GREATEST(0, COALESCE(p_power_kva, 0)),
    COALESCE(NULLIF(pg_catalog.btrim(p_fuel_type), ''), 'Diesel'),
    COALESCE(pg_catalog.btrim(p_manufacturer), ''),
    GREATEST(0, COALESCE(p_purchase_cost_etb, 0)),
    GREATEST(0, COALESCE(p_purchase_cost_etb, 0)),
    GREATEST(0, COALESCE(p_selling_price_etb, 0)),
    GREATEST(0, COALESCE(p_min_stock_level, 0)),
    COALESCE(p_is_serialized, true),
    v_wh_id,
    COALESCE(p_image_url, ''),
    v_uid
  )
  RETURNING id INTO v_product_id;

  IF p_opening_qty > 0 THEN
    IF COALESCE(p_is_serialized, true) THEN
      SELECT ARRAY(
        SELECT DISTINCT pg_catalog.upper(pg_catalog.btrim(x))
        FROM pg_catalog.unnest(COALESCE(p_serial_numbers, '{}'::text[])) AS x
        WHERE pg_catalog.btrim(x) <> ''
      ) INTO v_clean_serials;

      IF COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) <> p_opening_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH: Serial count must match opening quantity %.', p_opening_qty;
      END IF;

      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        INSERT INTO public.serial_numbers (
          serial_no, product_id, warehouse_id, status, purchase_cost_etb, notes, created_by_uid
        )
        VALUES (
          v_serial_text, v_product_id, v_wh_id, 'in_stock',
          GREATEST(0, COALESCE(p_purchase_cost_etb, 0)), 'Opening stock intake', v_uid
        )
        RETURNING id INTO v_serial_id;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, performed_by_uid
        )
        VALUES (
          v_product_id, v_wh_id, v_serial_id, 'receive', 1,
          'Initial equipment registration intake', 'OPENING-STOCK', v_uid
        );
      END LOOP;
    ELSE
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, performed_by_uid
      )
      VALUES (
        v_product_id, v_wh_id, 'receive', p_opening_qty,
        'Initial equipment registration intake', 'OPENING-STOCK', v_uid
      );
    END IF;
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'PRODUCT_REGISTERED', 'product', v_product_id::text,
    pg_catalog.format('Registered %s (%s) with opening qty %s', pg_catalog.btrim(p_name), pg_catalog.upper(pg_catalog.btrim(p_model_number)), p_opening_qty),
    pg_catalog.jsonb_build_object('model_number', pg_catalog.upper(pg_catalog.btrim(p_model_number)), 'opening_qty', p_opening_qty)
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN v_product_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.execute_stock_movement(
  p_product_id uuid,
  p_movement_type text,
  p_quantity integer,
  p_warehouse_ref text DEFAULT NULL,
  p_to_warehouse_ref text DEFAULT NULL,
  p_serial_numbers text[] DEFAULT '{}'::text[],
  p_reason text DEFAULT '',
  p_reference_code text DEFAULT '',
  p_document_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_prod public.products%ROWTYPE;
  v_src_wh uuid;
  v_dst_wh uuid;
  v_clean_reason text := pg_catalog.btrim(COALESCE(p_reason, ''));
  v_clean_ref text := pg_catalog.btrim(COALESCE(p_reference_code, ''));
  v_serial_text text;
  v_serial_rec public.serial_numbers%ROWTYPE;
  v_clean_serials text[];
  v_abs_qty integer := pg_catalog.abs(COALESCE(p_quantity, 0));
  v_doc_id uuid := COALESCE(p_document_id, pg_catalog.gen_random_uuid());
  v_on_hand integer;
  v_reserved integer;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Active staff authentication required.';
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED: Two-factor authentication required.';
  END IF;

  IF v_clean_reason = '' THEN
    RAISE EXCEPTION 'REASON_REQUIRED';
  END IF;

  IF p_quantity IS NULL OR p_quantity = 0 THEN
    RAISE EXCEPTION 'INVALID_QUANTITY';
  END IF;

  IF p_movement_type IN ('receive', 'transfer') THEN
    IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF p_quantity < 0 THEN
      RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;
  ELSIF p_movement_type = 'adjustment' THEN
    IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  ELSIF p_movement_type IN ('reserve', 'release') THEN
    IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'warehouse_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF p_quantity < 0 THEN
      RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;
  ELSE
    RAISE EXCEPTION 'INVALID_MOVEMENT_TYPE: %', p_movement_type;
  END IF;

  SELECT * INTO v_prod FROM public.products WHERE id = p_product_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  v_src_wh := CASE
    WHEN pg_catalog.btrim(COALESCE(p_warehouse_ref, '')) <> '' THEN public._resolve_warehouse_id(p_warehouse_ref)
    ELSE COALESCE(v_prod.default_warehouse_id, public._resolve_warehouse_id('Kaliti Main Hub'))
  END;

  SELECT ARRAY(
    SELECT DISTINCT pg_catalog.upper(pg_catalog.btrim(x))
    FROM pg_catalog.unnest(COALESCE(p_serial_numbers, '{}'::text[])) AS x
    WHERE pg_catalog.btrim(x) <> ''
  ) INTO v_clean_serials;

  IF p_movement_type = 'receive' THEN
    IF v_prod.is_serialized THEN
      IF COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        INSERT INTO public.serial_numbers (
          serial_no, product_id, warehouse_id, status, purchase_cost_etb, notes, created_by_uid
        )
        VALUES (
          v_serial_text, v_prod.id, v_src_wh, 'in_stock',
          COALESCE(NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb),
          v_clean_reason, v_uid
        )
        RETURNING * INTO v_serial_rec;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_src_wh, v_serial_rec.id, 'receive', 1,
          v_clean_reason, v_clean_ref, v_doc_id, v_uid
        );
      END LOOP;
    ELSE
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_src_wh, 'receive', v_abs_qty,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
    END IF;

  ELSIF p_movement_type = 'transfer' THEN
    v_dst_wh := public._resolve_warehouse_id(p_to_warehouse_ref);
    IF v_dst_wh IS NULL THEN
      RAISE EXCEPTION 'DESTINATION_REQUIRED';
    END IF;
    IF v_dst_wh = v_src_wh AND NOT v_prod.is_serialized THEN
      RAISE EXCEPTION 'SAME_WAREHOUSE';
    END IF;

    IF v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_clean_serials, 1) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        SELECT * INTO v_serial_rec
        FROM public.serial_numbers
        WHERE serial_no = v_serial_text AND product_id = v_prod.id
        FOR UPDATE;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND';
        END IF;
        IF v_serial_rec.status <> 'in_stock' THEN
          IF v_serial_rec.status = 'reserved' THEN
            RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
          END IF;
          RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE';
        END IF;
        IF v_serial_rec.warehouse_id = v_dst_wh THEN
          RAISE EXCEPTION 'SAME_WAREHOUSE';
        END IF;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, target_warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_serial_rec.warehouse_id, v_dst_wh, v_serial_rec.id, 'transfer_out', -1,
          v_clean_reason, v_clean_ref, v_doc_id, v_uid
        );

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, target_warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_dst_wh, v_serial_rec.warehouse_id, v_serial_rec.id, 'transfer_in', 1,
          v_clean_reason, v_clean_ref, v_doc_id, v_uid
        );

        UPDATE public.serial_numbers
        SET warehouse_id = v_dst_wh, updated_at = now()
        WHERE id = v_serial_rec.id;
      END LOOP;
    ELSE
      IF v_dst_wh = v_src_wh THEN
        RAISE EXCEPTION 'SAME_WAREHOUSE';
      END IF;
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, target_warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_src_wh, v_dst_wh, 'transfer_out', -v_abs_qty,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, target_warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_dst_wh, v_src_wh, 'transfer_in', v_abs_qty,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
    END IF;

  ELSIF p_movement_type = 'adjustment' THEN
    IF p_quantity > 0 AND v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_clean_serials, 1) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        INSERT INTO public.serial_numbers (
          serial_no, product_id, warehouse_id, status, purchase_cost_etb, notes, created_by_uid
        )
        VALUES (
          v_serial_text, v_prod.id, v_src_wh, 'in_stock',
          COALESCE(NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb),
          v_clean_reason, v_uid
        )
        RETURNING * INTO v_serial_rec;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_src_wh, v_serial_rec.id, 'adjustment', 1,
          v_clean_reason, v_clean_ref, v_doc_id, v_uid
        );
      END LOOP;
    ELSIF p_quantity < 0 AND v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_clean_serials, 1) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        SELECT * INTO v_serial_rec
        FROM public.serial_numbers
        WHERE serial_no = v_serial_text AND product_id = v_prod.id
        FOR UPDATE;

        IF NOT FOUND OR v_serial_rec.status <> 'in_stock' THEN
          RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE';
        END IF;

        UPDATE public.serial_numbers
        SET status = 'damaged', notes = v_clean_reason, updated_at = now()
        WHERE id = v_serial_rec.id;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_serial_rec.warehouse_id, v_serial_rec.id, 'adjustment', -1,
          v_clean_reason, v_clean_ref, v_doc_id, v_uid
        );
      END LOOP;
    ELSE
      IF p_quantity < 0 THEN
        SELECT warehouse_id, on_hand, reserved
        INTO v_src_wh, v_on_hand, v_reserved
        FROM public.stock_balance_by_warehouse
        WHERE product_id = v_prod.id AND available >= v_abs_qty
        ORDER BY (warehouse_id = v_src_wh) DESC, available DESC
        LIMIT 1;
        IF v_src_wh IS NULL THEN
          RAISE EXCEPTION 'NEGATIVE_STOCK_BLOCKED';
        END IF;
      END IF;

      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_src_wh, 'adjustment', p_quantity,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
    END IF;

  ELSIF p_movement_type = 'reserve' THEN
    IF v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_clean_serials, 1) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        SELECT id INTO v_serial_rec FROM public.serial_numbers
        WHERE serial_no = v_serial_text AND product_id = v_prod.id;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND';
        END IF;
        PERFORM public.reserve_serial(v_serial_rec.id, v_doc_id, NULL);
      END LOOP;
    ELSE
      SELECT warehouse_id
      INTO v_src_wh
      FROM public.stock_balance_by_warehouse
      WHERE product_id = v_prod.id AND available >= v_abs_qty
      ORDER BY (warehouse_id = v_src_wh) DESC, available DESC
      LIMIT 1;
      IF v_src_wh IS NULL THEN
        RAISE EXCEPTION 'INSUFFICIENT_AVAILABLE_STOCK';
      END IF;
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_src_wh, 'reserve', v_abs_qty,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
    END IF;

  ELSIF p_movement_type = 'release' THEN
    IF v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_clean_serials, 1) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        SELECT id INTO v_serial_rec FROM public.serial_numbers
        WHERE serial_no = v_serial_text AND product_id = v_prod.id;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND';
        END IF;
        PERFORM public.release_serial(v_serial_rec.id, NULL, v_clean_reason);
      END LOOP;
    ELSE
      SELECT warehouse_id
      INTO v_src_wh
      FROM public.stock_balance_by_warehouse
      WHERE product_id = v_prod.id AND reserved >= v_abs_qty
      ORDER BY (warehouse_id = v_src_wh) DESC, reserved DESC
      LIMIT 1;
      IF v_src_wh IS NULL THEN
        RAISE EXCEPTION 'INSUFFICIENT_RESERVED_STOCK';
      END IF;
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_src_wh, 'release', -v_abs_qty,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
    END IF;
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'STOCK_MOVEMENT_RECORDED', 'product', v_prod.id::text,
    pg_catalog.format('%s (%s) qty %s: %s', p_movement_type, v_prod.model_number, p_quantity, v_clean_reason),
    pg_catalog.jsonb_build_object('movement_type', p_movement_type, 'quantity', p_quantity, 'reference', v_clean_ref)
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN pg_catalog.jsonb_build_object(
    'ok', true,
    'product_id', v_prod.id,
    'movement_type', p_movement_type,
    'document_id', v_doc_id
  );
END;
$$;

-- [005] Serial Reservation RPCs
CREATE OR REPLACE FUNCTION public.reserve_serial(
  p_serial_id uuid,
  p_document_id uuid,
  p_expiry_hours integer DEFAULT NULL
)
RETURNS public.serial_numbers_public
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_hours integer;
  v_expires_at timestamptz;
  v_serial public.serial_numbers%ROWTYPE;
  v_updated public.serial_numbers%ROWTYPE;
  v_out public.serial_numbers_public;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Active staff authentication required.';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'warehouse_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Role % cannot reserve serial units.', v_role;
  END IF;

  IF p_document_id IS NULL THEN
    RAISE EXCEPTION 'DOCUMENT_ID_REQUIRED';
  END IF;

  SELECT COALESCE(p_expiry_hours, s.quote_expiry_hours, 48)
  INTO v_hours
  FROM public.settings s
  ORDER BY s.created_at ASC
  LIMIT 1;
  v_hours := GREATEST(1, LEAST(720, COALESCE(v_hours, 48)));
  v_expires_at := now() + pg_catalog.make_interval(hours => v_hours);

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_serial
  FROM public.serial_numbers
  WHERE id = p_serial_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;

  IF v_serial.status = 'reserved'
     AND v_serial.reserved_expires_at IS NOT NULL
     AND v_serial.reserved_expires_at <= now() THEN
    UPDATE public.serial_numbers
    SET status = 'in_stock',
        reserved_doc_id = NULL,
        reserved_expires_at = NULL,
        updated_at = now()
    WHERE id = v_serial.id;

    INSERT INTO public.stock_movements (
      product_id, warehouse_id, serial_id, movement_type, quantity_delta,
      reason, reference_code, document_id, performed_by_uid
    )
    VALUES (
      v_serial.product_id, v_serial.warehouse_id, v_serial.id, 'release', -1,
      'Auto-expired stale reservation', COALESCE(v_serial.reserved_doc_id::text, ''),
      v_serial.reserved_doc_id, v_uid
    );

    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'RESERVATION_AUTO_EXPIRED', 'serial_number', v_serial.id::text,
      pg_catalog.format('Auto-expired stale reservation for serial %s', v_serial.serial_no),
      pg_catalog.jsonb_build_object('serial_no', v_serial.serial_no, 'expired_doc_id', v_serial.reserved_doc_id)
    );

    v_serial.status := 'in_stock';
    v_serial.reserved_doc_id := NULL;
    v_serial.reserved_expires_at := NULL;
  END IF;

  IF v_serial.status = 'reserved' AND v_serial.reserved_doc_id = p_document_id THEN
    UPDATE public.serial_numbers
    SET reserved_expires_at = v_expires_at,
        updated_at = now()
    WHERE id = v_serial.id
    RETURNING * INTO v_updated;

    SELECT id, serial_no, product_id, warehouse_id, status, reserved_doc_id,
           reserved_expires_at, sold_sale_id, warranty_starts_at, warranty_months,
           supplier_po_id, notes, created_by_uid, created_at, updated_at
    INTO v_out
    FROM public.serial_numbers_public
    WHERE id = v_updated.id;
    RETURN v_out;
  END IF;

  IF v_serial.status = 'reserved' THEN
    RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
  END IF;

  IF v_serial.status <> 'in_stock' THEN
    RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE: Serial % has status %', v_serial.serial_no, v_serial.status;
  END IF;

  UPDATE public.serial_numbers
  SET status = 'reserved',
      reserved_doc_id = p_document_id,
      reserved_expires_at = v_expires_at,
      updated_at = now()
  WHERE id = p_serial_id
    AND status = 'in_stock'
  RETURNING * INTO v_updated;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
  END IF;

  INSERT INTO public.stock_movements (
    product_id, warehouse_id, serial_id, movement_type, quantity_delta,
    reason, reference_code, document_id, performed_by_uid
  )
  VALUES (
    v_updated.product_id, v_updated.warehouse_id, v_updated.id, 'reserve', 1,
    pg_catalog.format('Reserved until %s', pg_catalog.to_char(v_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI"Z"')),
    p_document_id::text, p_document_id, v_uid
  );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SERIAL_RESERVED', 'serial_number', v_updated.id::text,
    pg_catalog.format('Reserved serial %s for document %s', v_updated.serial_no, p_document_id),
    pg_catalog.jsonb_build_object('serial_no', v_updated.serial_no, 'document_id', p_document_id, 'expires_at', v_expires_at)
  );

  PERFORM public.refresh_stock_summary_mv();

  SELECT id, serial_no, product_id, warehouse_id, status, reserved_doc_id,
         reserved_expires_at, sold_sale_id, warranty_starts_at, warranty_months,
         supplier_po_id, notes, created_by_uid, created_at, updated_at
  INTO v_out
  FROM public.serial_numbers_public
  WHERE id = v_updated.id;
  RETURN v_out;
END;
$$;

CREATE OR REPLACE FUNCTION public.release_serial(
  p_serial_id uuid,
  p_document_id uuid DEFAULT NULL,
  p_reason text DEFAULT 'Reservation released'
)
RETURNS public.serial_numbers_public
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_serial public.serial_numbers%ROWTYPE;
  v_updated public.serial_numbers%ROWTYPE;
  v_out public.serial_numbers_public;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Active staff authentication required.';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'warehouse_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_serial
  FROM public.serial_numbers
  WHERE id = p_serial_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;

  IF v_serial.status <> 'reserved' THEN
    RAISE EXCEPTION 'INSUFFICIENT_RESERVED_STOCK: Serial % is not currently reserved', v_serial.serial_no;
  END IF;

  IF p_document_id IS NOT NULL AND v_serial.reserved_doc_id IS DISTINCT FROM p_document_id THEN
    IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
      RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
    END IF;
  END IF;

  UPDATE public.serial_numbers
  SET status = 'in_stock',
      reserved_doc_id = NULL,
      reserved_expires_at = NULL,
      updated_at = now()
  WHERE id = v_serial.id
    AND status = 'reserved'
  RETURNING * INTO v_updated;

  INSERT INTO public.stock_movements (
    product_id, warehouse_id, serial_id, movement_type, quantity_delta,
    reason, reference_code, document_id, performed_by_uid
  )
  VALUES (
    v_updated.product_id, v_updated.warehouse_id, v_updated.id, 'release', -1,
    COALESCE(NULLIF(pg_catalog.btrim(p_reason), ''), 'Reservation released'),
    COALESCE(v_serial.reserved_doc_id::text, ''),
    COALESCE(p_document_id, v_serial.reserved_doc_id), v_uid
  );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SERIAL_RELEASED', 'serial_number', v_updated.id::text,
    pg_catalog.format('Released serial %s: %s', v_updated.serial_no, COALESCE(p_reason, 'Released')),
    pg_catalog.jsonb_build_object('serial_no', v_updated.serial_no)
  );

  PERFORM public.refresh_stock_summary_mv();

  SELECT id, serial_no, product_id, warehouse_id, status, reserved_doc_id,
         reserved_expires_at, sold_sale_id, warranty_starts_at, warranty_months,
         supplier_po_id, notes, created_by_uid, created_at, updated_at
  INTO v_out
  FROM public.serial_numbers_public
  WHERE id = v_updated.id;
  RETURN v_out;
END;
$$;

CREATE OR REPLACE FUNCTION public.expire_stale_reservations()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_actor_uid uuid;
  v_email text := 'system';
  v_role text := 'system';
  v_rec record;
  v_count integer := 0;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() THEN
      RAISE EXCEPTION 'UNAUTHORIZED';
    END IF;
    v_actor_uid := v_uid;
    SELECT COALESCE(email, v_uid::text), role INTO v_email, v_role FROM public.profiles WHERE id = v_uid;
  ELSE
    SELECT id INTO v_actor_uid FROM public.profiles WHERE role = 'super_admin' AND status = 'active' ORDER BY created_at ASC LIMIT 1;
  END IF;

  FOR v_rec IN
    SELECT *
    FROM public.serial_numbers
    WHERE status = 'reserved'
      AND reserved_expires_at IS NOT NULL
      AND reserved_expires_at <= now()
    FOR UPDATE SKIP LOCKED
  LOOP
    UPDATE public.serial_numbers
    SET status = 'in_stock',
        reserved_doc_id = NULL,
        reserved_expires_at = NULL,
        updated_at = now()
    WHERE id = v_rec.id;

    IF v_actor_uid IS NOT NULL THEN
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, serial_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_rec.product_id, v_rec.warehouse_id, v_rec.id, 'release', -1,
        'Auto-expired stale reservation', COALESCE(v_rec.reserved_doc_id::text, ''),
        v_rec.reserved_doc_id, v_actor_uid
      );
    END IF;

    v_count := v_count + 1;
  END LOOP;

  UPDATE public.sales
  SET status = 'cancelled',
      updated_at = now()
  WHERE doc_type = 'Quotation'
    AND status = 'draft'
    AND expires_at IS NOT NULL
    AND expires_at <= now();

  IF v_count > 0 THEN
    PERFORM public._write_audit_internal(
      v_actor_uid, COALESCE(v_email, 'system'), COALESCE(v_role, 'system'),
      'STALE_RESERVATIONS_EXPIRED', 'serial_number', '',
      pg_catalog.format('Expired %s stale serial reservation(s)', v_count),
      pg_catalog.jsonb_build_object('released_count', v_count)
    );
    PERFORM public.refresh_stock_summary_mv();
  END IF;

  RETURN v_count;
END;
$$;

-- [006] Financial Triggers, Customer, Idempotent Draft Upload, Finalize, Payment, Credit Note
CREATE OR REPLACE FUNCTION public.prevent_financial_doc_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION '% is strictly append-only; UPDATE and DELETE are forbidden.', TG_TABLE_NAME;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_sale_immutability()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_trusted_rpc boolean := pg_catalog.current_setting('app.trusted_sale_rpc', true) = 'true';
  v_allow_credit boolean := pg_catalog.current_setting('app.allow_credit_note_transition', true) = 'true';
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status IN ('finalized', 'credited') THEN
      RAISE EXCEPTION 'FINALIZED_INVOICE_IMMUTABLE: Finalized invoices cannot be deleted; issue a credit note instead.';
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NOT v_trusted_rpc AND (NEW.status <> 'draft' OR NEW.document_number IS NOT NULL) THEN
      RAISE EXCEPTION 'SERVER_FINALIZATION_REQUIRED: Invoices can only be finalized via finalize_invoice().';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status IN ('finalized', 'credited') THEN
    IF NOT v_trusted_rpc THEN
      RAISE EXCEPTION 'FINALIZED_INVOICE_IMMUTABLE: Finalized invoices are immutable; corrections require a credit note.';
    END IF;

    IF NEW.document_number IS DISTINCT FROM OLD.document_number
       OR NEW.doc_type IS DISTINCT FROM OLD.doc_type
       OR NEW.customer_id IS DISTINCT FROM OLD.customer_id
       OR NEW.subtotal_etb IS DISTINCT FROM OLD.subtotal_etb
       OR NEW.discount_percent IS DISTINCT FROM OLD.discount_percent
       OR NEW.tax_rate_percent IS DISTINCT FROM OLD.tax_rate_percent
       OR NEW.tax_amount_etb IS DISTINCT FROM OLD.tax_amount_etb
       OR NEW.total_amount_etb IS DISTINCT FROM OLD.total_amount_etb
       OR NEW.sold_by_uid IS DISTINCT FROM OLD.sold_by_uid
       OR NEW.finalized_at IS DISTINCT FROM OLD.finalized_at THEN
      RAISE EXCEPTION 'FINALIZED_INVOICE_IMMUTABLE: Finalized invoice amounts, customer, and number cannot be altered.';
    END IF;

    IF NEW.status IS DISTINCT FROM OLD.status THEN
      IF NOT (OLD.status = 'finalized' AND NEW.status = 'credited' AND v_allow_credit) THEN
        RAISE EXCEPTION 'FINALIZED_INVOICE_IMMUTABLE: Invalid status change from % to %.', OLD.status, NEW.status;
      END IF;
    END IF;
  ELSE
    IF NOT v_trusted_rpc AND (NEW.status <> 'draft' OR NEW.document_number IS NOT NULL) THEN
      RAISE EXCEPTION 'SERVER_FINALIZATION_REQUIRED: Use finalize_invoice() to assign invoice numbers.';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_sale_lines_immutability()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_sale_id uuid := COALESCE(NEW.sale_id, OLD.sale_id);
  v_status text;
  v_trusted_restore boolean := pg_catalog.current_setting('app.trusted_restore_rpc', true) = 'true';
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

CREATE OR REPLACE FUNCTION public.create_customer_secure(
  p_name text,
  p_customer_type text,
  p_tin_number text DEFAULT '',
  p_phone text DEFAULT '',
  p_email text DEFAULT '',
  p_address text DEFAULT '',
  p_credit_limit_etb numeric DEFAULT 0
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_clean_tin text := pg_catalog.regexp_replace(COALESCE(p_tin_number, ''), '\s+', '', 'g');
  v_clean_phone text := pg_catalog.btrim(COALESCE(p_phone, ''));
  v_tin_enc bytea := NULL;
  v_phone_enc bytea := NULL;
  v_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  IF pg_catalog.length(pg_catalog.btrim(COALESCE(p_name, ''))) < 2 THEN
    RAISE EXCEPTION 'CUSTOMER_NAME_REQUIRED';
  END IF;

  BEGIN
    IF v_clean_tin <> '' THEN
      v_tin_enc := public.encrypt_pii(v_clean_tin);
    END IF;
    IF v_clean_phone <> '' THEN
      v_phone_enc := public.encrypt_pii(v_clean_phone);
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      v_tin_enc := NULL;
      v_phone_enc := NULL;
  END;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  INSERT INTO public.customers (
    name, customer_type, tin_enc, tin_last4, phone_enc, phone_last4,
    email, address, credit_limit_etb, created_by_uid
  )
  VALUES (
    pg_catalog.btrim(p_name),
    COALESCE(NULLIF(pg_catalog.btrim(p_customer_type), ''), 'Corporate'),
    v_tin_enc,
    pg_catalog.right(v_clean_tin, 4),
    v_phone_enc,
    pg_catalog.right(pg_catalog.regexp_replace(v_clean_phone, '\D', '', 'g'), 4),
    pg_catalog.lower(pg_catalog.btrim(COALESCE(p_email, ''))),
    pg_catalog.btrim(COALESCE(p_address, '')),
    GREATEST(0, COALESCE(p_credit_limit_etb, 0)),
    v_uid
  )
  RETURNING id INTO v_id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'CUSTOMER_CREATED', 'customer', v_id::text,
    pg_catalog.format('Registered customer %s (%s)', pg_catalog.btrim(p_name), COALESCE(p_customer_type, 'Corporate')),
    pg_catalog.jsonb_build_object('credit_limit_etb', GREATEST(0, COALESCE(p_credit_limit_etb, 0)))
  );

  RETURN v_id;
END;
$$;

-- Drop ambiguous 10-arg save_sale_draft and replace with 11-arg idempotent version
DROP FUNCTION IF EXISTS public.save_sale_draft(
  text, uuid, jsonb, boolean, numeric, uuid, text, text, boolean, uuid
);

CREATE OR REPLACE FUNCTION public.save_sale_draft(
  p_doc_type text,
  p_customer_id uuid,
  p_items jsonb,
  p_apply_tax boolean DEFAULT true,
  p_discount_percent numeric DEFAULT 0,
  p_sold_by_uid uuid DEFAULT NULL,
  p_branch_code text DEFAULT 'HQ',
  p_notes text DEFAULT '',
  p_reserve_serials boolean DEFAULT false,
  p_draft_id uuid DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_seller_uid uuid;
  v_sale_id uuid;
  v_draft_token uuid;
  v_existing public.sales%ROWTYPE;
  v_idem_key text := NULLIF(pg_catalog.btrim(COALESCE(p_idempotency_key, '')), '');
  v_discount numeric(5,2) := LEAST(100, GREATEST(0, ROUND(COALESCE(p_discount_percent, 0), 2)));
  v_tax_rate numeric(5,2);
  v_subtotal numeric(14,2) := 0;
  v_discounted_sub numeric(14,2) := 0;
  v_tax_amount numeric(14,2) := 0;
  v_total numeric(14,2) := 0;
  v_expires_at timestamptz := NULL;
  v_approved_by uuid := NULL;
  v_item jsonb;
  v_prod public.products%ROWTYPE;
  v_qty integer;
  v_unit_price numeric(14,2);
  v_line_total numeric(14,2);
  v_wh_id uuid;
  v_serials text[];
  v_sn text;
  v_sn_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  -- Idempotent replay check for offline draft queue uploads
  IF p_draft_id IS NULL AND v_idem_key IS NOT NULL THEN
    SELECT * INTO v_existing
    FROM public.sales
    WHERE registered_by_uid = v_uid
      AND client_idempotency_key = v_idem_key
    LIMIT 1;

    IF FOUND THEN
      RETURN pg_catalog.jsonb_build_object(
        'id', v_existing.id,
        'draft_token', v_existing.draft_token,
        'status', v_existing.status,
        'subtotal_etb', v_existing.subtotal_etb,
        'discount_percent', v_existing.discount_percent,
        'tax_amount_etb', v_existing.tax_amount_etb,
        'total_amount_etb', v_existing.total_amount_etb,
        'expires_at', v_existing.expires_at,
        'idempotent_replay', true
      );
    END IF;
  END IF;

  IF p_doc_type NOT IN ('Invoice', 'Quotation') THEN
    RAISE EXCEPTION 'INVALID_DOC_TYPE';
  END IF;

  IF pg_catalog.jsonb_typeof(p_items) <> 'array' OR pg_catalog.jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'ITEMS_REQUIRED';
  END IF;

  PERFORM 1 FROM public.customers WHERE id = p_customer_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_NOT_FOUND';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  v_tax_rate := CASE WHEN COALESCE(p_apply_tax, true) THEN COALESCE(v_settings.vat_rate_percent, 15.00) ELSE 0 END;

  v_seller_uid := CASE
    WHEN v_role IN ('super_admin', 'general_manager', 'sales_manager') AND p_sold_by_uid IS NOT NULL
      THEN p_sold_by_uid
    ELSE v_uid
  END;

  IF v_discount > COALESCE(v_settings.max_unapproved_discount_percent, 5.00) THEN
    IF v_role IN ('super_admin', 'general_manager', 'sales_manager') THEN
      v_approved_by := v_uid;
    END IF;
  END IF;

  IF p_doc_type = 'Quotation' THEN
    v_expires_at := now() + pg_catalog.make_interval(hours => GREATEST(1, COALESCE(v_settings.quote_expiry_hours, 48)));
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);

  IF p_draft_id IS NOT NULL THEN
    SELECT id, draft_token INTO v_sale_id, v_draft_token
    FROM public.sales
    WHERE id = p_draft_id AND status = 'draft'
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'DRAFT_NOT_FOUND_OR_FINALIZED';
    END IF;
    DELETE FROM public.sale_lines WHERE sale_id = v_sale_id;
  ELSE
    v_sale_id := pg_catalog.gen_random_uuid();
    v_draft_token := pg_catalog.gen_random_uuid();
    INSERT INTO public.sales (
      id, draft_token, document_number, doc_type, status, customer_id,
      branch_code, sold_by_uid, registered_by_uid, expires_at, notes,
      client_idempotency_key
    )
    VALUES (
      v_sale_id, v_draft_token, NULL, p_doc_type, 'draft', p_customer_id,
      COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(p_branch_code)), ''), 'HQ'),
      v_seller_uid, v_uid, v_expires_at, COALESCE(pg_catalog.btrim(p_notes), ''),
      v_idem_key
    );
  END IF;

  FOR v_item IN SELECT * FROM pg_catalog.jsonb_array_elements(p_items)
  LOOP
    SELECT * INTO v_prod FROM public.products WHERE id = (v_item ->> 'productId')::uuid;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
    END IF;

    v_qty := GREATEST(1, COALESCE((v_item ->> 'quantity')::integer, 1));
    v_unit_price := GREATEST(0, ROUND(COALESCE((v_item ->> 'unitPriceEtb')::numeric, v_prod.selling_price_etb), 2));
    v_line_total := ROUND(v_qty * v_unit_price, 2);
    v_subtotal := ROUND(v_subtotal + v_line_total, 2);

    v_wh_id := CASE
      WHEN NULLIF(pg_catalog.btrim(COALESCE(v_item ->> 'warehouseId', '')), '') IS NOT NULL
        THEN public._resolve_warehouse_id(v_item ->> 'warehouseId')
      ELSE COALESCE(v_prod.default_warehouse_id, public._resolve_warehouse_id('Kaliti Main Hub'))
    END;

    SELECT ARRAY(
      SELECT DISTINCT pg_catalog.upper(pg_catalog.btrim(x))
      FROM pg_catalog.jsonb_array_elements_text(COALESCE(v_item -> 'serialNumbers', '[]'::jsonb)) AS x
      WHERE pg_catalog.btrim(x) <> ''
    ) INTO v_serials;

    INSERT INTO public.sale_lines (
      sale_id, product_id, warehouse_id, quantity, unit_price_etb,
      unit_cost_etb, serial_numbers, line_total_etb
    )
    VALUES (
      v_sale_id, v_prod.id, v_wh_id, v_qty, v_unit_price,
      COALESCE(NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb),
      pg_catalog.to_jsonb(COALESCE(v_serials, '{}'::text[])),
      v_line_total
    );

    IF COALESCE(p_reserve_serials, false) AND v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_serials, 1) <> v_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_sn IN ARRAY v_serials
      LOOP
        SELECT id INTO v_sn_id FROM public.serial_numbers WHERE serial_no = v_sn AND product_id = v_prod.id;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND';
        END IF;
        PERFORM public.reserve_serial(v_sn_id, v_sale_id, NULL);
      END LOOP;
    END IF;
  END LOOP;

  v_discounted_sub := ROUND(v_subtotal * (1 - v_discount / 100.0), 2);
  v_tax_amount := ROUND(v_discounted_sub * (v_tax_rate / 100.0), 2);
  v_total := ROUND(v_discounted_sub + v_tax_amount, 2);

  UPDATE public.sales
  SET doc_type = p_doc_type,
      customer_id = p_customer_id,
      branch_code = COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(p_branch_code)), ''), 'HQ'),
      subtotal_etb = v_subtotal,
      discount_percent = v_discount,
      discount_approved_by = v_approved_by,
      tax_rate_percent = v_tax_rate,
      tax_amount_etb = v_tax_amount,
      total_amount_etb = v_total,
      sold_by_uid = v_seller_uid,
      expires_at = v_expires_at,
      notes = COALESCE(pg_catalog.btrim(p_notes), ''),
      updated_at = now()
  WHERE id = v_sale_id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SALE_DRAFT_SAVED', 'sale', v_sale_id::text,
    pg_catalog.format('Saved %s draft %s (ETB %s)', p_doc_type, v_draft_token, v_total),
    pg_catalog.jsonb_build_object('draft_token', v_draft_token, 'discount_percent', v_discount, 'idempotency_key', v_idem_key)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_sale_id,
    'draft_token', v_draft_token,
    'status', 'draft',
    'subtotal_etb', v_subtotal,
    'discount_percent', v_discount,
    'tax_amount_etb', v_tax_amount,
    'total_amount_etb', v_total,
    'expires_at', v_expires_at,
    'idempotent_replay', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.save_sale_draft(
  text, uuid, jsonb, boolean, numeric, uuid, text, text, boolean, uuid, text
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_sale_draft(
  text, uuid, jsonb, boolean, numeric, uuid, text, text, boolean, uuid, text
) TO authenticated;

CREATE OR REPLACE FUNCTION public.approve_sale_discount(p_sale_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only managers or admins can approve discounts.';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  UPDATE public.sales
  SET discount_approved_by = v_uid,
      updated_at = now()
  WHERE id = p_sale_id AND status = 'draft';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'DRAFT_NOT_FOUND_OR_FINALIZED';
  END IF;

  RETURN p_sale_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.finalize_invoice(
  p_draft_id uuid,
  p_initial_paid_etb numeric DEFAULT 0,
  p_payment_account text DEFAULT 'Bank',
  p_payment_method text DEFAULT 'Bank Transfer',
  p_reference text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_customer public.customers%ROWTYPE;
  v_existing_ar numeric(14,2) := 0;
  v_paid numeric(14,2) := 0;
  v_new_ar numeric(14,2) := 0;
  v_inv_number text;
  v_je_number text;
  v_je_id uuid;
  v_line record;
  v_prod public.products%ROWTYPE;
  v_wh_id uuid;
  v_sn text;
  v_serial public.serial_numbers%ROWTYPE;
  v_serial_count integer;
  v_available integer;
  v_net_revenue numeric(14,2);
  v_total_cogs numeric(14,2) := 0;
  v_unit_cost numeric(14,2);
  v_account text := CASE WHEN p_payment_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := COALESCE(NULLIF(pg_catalog.btrim(p_payment_method), ''), 'Bank Transfer');
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

  IF v_settings.period_lock_before IS NOT NULL AND CURRENT_DATE <= v_settings.period_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: Accounting period through % is locked.', v_settings.period_lock_before;
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_sale
  FROM public.sales
  WHERE id = p_draft_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SALE_NOT_FOUND';
  END IF;

  IF v_sale.status <> 'draft' THEN
    RAISE EXCEPTION 'ALREADY_FINALIZED: Sale % is already %', COALESCE(v_sale.document_number, v_sale.id::text), v_sale.status;
  END IF;

  IF v_role = 'salesperson' AND v_sale.sold_by_uid <> v_uid AND v_sale.registered_by_uid <> v_uid THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Salesperson can only finalize own drafts.';
  END IF;

  IF v_sale.discount_percent > COALESCE(v_settings.max_unapproved_discount_percent, 5.00)
     AND v_sale.discount_approved_by IS NULL THEN
    IF v_role IN ('super_admin', 'general_manager', 'sales_manager') THEN
      v_sale.discount_approved_by := v_uid;
    ELSE
      RAISE EXCEPTION 'DISCOUNT_APPROVAL_REQUIRED: Discount % exceeds limit (%). Manager approval required.',
        v_sale.discount_percent, COALESCE(v_settings.max_unapproved_discount_percent, 5.00);
    END IF;
  END IF;

  PERFORM public.expire_stale_reservations();

  SELECT * INTO v_customer
  FROM public.customers
  WHERE id = v_sale.customer_id
  FOR UPDATE;

  v_paid := LEAST(v_sale.total_amount_etb, GREATEST(0, ROUND(COALESCE(p_initial_paid_etb, 0), 2)));
  v_new_ar := ROUND(v_sale.total_amount_etb - v_paid, 2);

  IF v_customer.credit_limit_etb > 0 AND v_new_ar > 0 THEN
    SELECT COALESCE(SUM(GREATEST(0, total_amount_etb - paid_amount_etb)), 0)::numeric(14,2)
    INTO v_existing_ar
    FROM public.sales
    WHERE customer_id = v_customer.id
      AND doc_type = 'Invoice'
      AND status = 'finalized';

    IF (v_existing_ar + v_new_ar) > v_customer.credit_limit_etb THEN
      RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: Customer balance (ETB %) + invoice due (ETB %) exceeds credit limit (ETB %).',
        v_existing_ar, v_new_ar, v_customer.credit_limit_etb;
    END IF;
  END IF;

  v_inv_number := public._next_gapless_doc_number(
    v_settings.company_id,
    v_sale.branch_code,
    'Invoice',
    EXTRACT(YEAR FROM now())::integer
  );

  FOR v_line IN
    SELECT *
    FROM public.sale_lines
    WHERE sale_id = v_sale.id
    ORDER BY id ASC
  LOOP
    SELECT * INTO v_prod
    FROM public.products
    WHERE id = v_line.product_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
    END IF;

    v_unit_cost := COALESCE(NULLIF(v_line.unit_cost_etb, 0), NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb, 0);
    v_total_cogs := ROUND(v_total_cogs + (v_line.quantity * v_unit_cost), 2);

    IF v_prod.is_serialized THEN
      v_serial_count := COALESCE(pg_catalog.jsonb_array_length(v_line.serial_numbers), 0);
      IF v_serial_count <> v_line.quantity THEN
        RAISE EXCEPTION 'COUNT_MISMATCH: Line for % requires % serial numbers (got %).', v_prod.model_number, v_line.quantity, v_serial_count;
      END IF;

      FOR v_sn IN
        SELECT pg_catalog.upper(pg_catalog.btrim(value))
        FROM pg_catalog.jsonb_array_elements_text(v_line.serial_numbers)
      LOOP
        SELECT * INTO v_serial
        FROM public.serial_numbers
        WHERE serial_no = v_sn AND product_id = v_prod.id
        FOR UPDATE;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND: Serial % not found for %.', v_sn, v_prod.model_number;
        END IF;

        IF v_serial.status = 'reserved' AND v_serial.reserved_doc_id IS DISTINCT FROM v_sale.id THEN
          RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
        END IF;

        IF v_serial.status NOT IN ('in_stock', 'reserved') THEN
          RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE: Serial % has status %.', v_sn, v_serial.status;
        END IF;

        IF v_serial.status = 'reserved' THEN
          INSERT INTO public.stock_movements (
            product_id, warehouse_id, serial_id, movement_type, quantity_delta,
            reason, reference_code, document_id, performed_by_uid
          )
          VALUES (
            v_prod.id, v_serial.warehouse_id, v_serial.id, 'release', -1,
            pg_catalog.format('Converted reservation to invoice %s', v_inv_number),
            v_inv_number, v_sale.id, v_uid
          );
        END IF;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_serial.warehouse_id, v_serial.id, 'sale', -1,
          pg_catalog.format('Sold on invoice %s to %s', v_inv_number, v_customer.name),
          v_inv_number, v_sale.id, v_uid
        );

        UPDATE public.serial_numbers
        SET status = 'sold',
            reserved_doc_id = NULL,
            reserved_expires_at = NULL,
            sold_sale_id = v_sale.id,
            warranty_starts_at = now(),
            updated_at = now()
        WHERE id = v_serial.id;
      END LOOP;
    ELSE
      v_wh_id := COALESCE(v_line.warehouse_id, v_prod.default_warehouse_id);
      SELECT COALESCE(available, 0) INTO v_available
      FROM public.stock_balance_by_warehouse
      WHERE product_id = v_prod.id AND warehouse_id = v_wh_id;

      IF COALESCE(v_available, 0) < v_line.quantity THEN
        SELECT warehouse_id, available
        INTO v_wh_id, v_available
        FROM public.stock_balance_by_warehouse
        WHERE product_id = v_prod.id AND available >= v_line.quantity
        ORDER BY available DESC
        LIMIT 1;
      END IF;

      IF v_wh_id IS NULL OR COALESCE(v_available, 0) < v_line.quantity THEN
        RAISE EXCEPTION 'INSUFFICIENT_AVAILABLE_STOCK: Insufficient available stock for %.', v_prod.model_number;
      END IF;

      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_wh_id, 'sale', -v_line.quantity,
        pg_catalog.format('Sold on invoice %s to %s', v_inv_number, v_customer.name),
        v_inv_number, v_sale.id, v_uid
      );
    END IF;
  END LOOP;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  UPDATE public.sales
  SET doc_type = 'Invoice',
      document_number = v_inv_number,
      status = 'finalized',
      paid_amount_etb = v_paid,
      payment_account = CASE WHEN v_paid > 0 THEN v_account ELSE NULL END,
      discount_approved_by = v_sale.discount_approved_by,
      finalized_at = now(),
      updated_at = now()
  WHERE id = v_sale.id;

  IF v_paid > 0 THEN
    INSERT INTO public.payments (
      direction, sale_id, amount_etb, payment_method, account, reference_code, recorded_by_uid
    )
    VALUES (
      'inbound', v_sale.id, v_paid, v_method, v_account,
      COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_inv_number), v_uid
    );

    INSERT INTO public.cash_bank_ledger (
      account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
    )
    VALUES (
      v_account, 'Inflow', 'Sale Payment', v_sale.id,
      COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_inv_number),
      pg_catalog.format('Invoice %s initial collection (%s)', v_inv_number, v_customer.name),
      v_paid, v_uid
    );
  END IF;

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id,
    v_sale.branch_code,
    'Journal',
    EXTRACT(YEAR FROM now())::integer
  );
  v_net_revenue := ROUND(v_sale.total_amount_etb - v_sale.tax_amount_etb, 2);

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'invoice_finalization', v_sale.id, CURRENT_DATE,
    pg_catalog.format('Invoice %s finalized for %s', v_inv_number, v_customer.name),
    v_uid
  )
  RETURNING id INTO v_je_id;

  IF v_paid > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      v_paid, 0
    );
  END IF;

  IF v_new_ar > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '1200', 'Accounts Receivable', v_new_ar, 0);
  END IF;

  IF v_net_revenue > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '4000', 'Equipment Sales Revenue', 0, v_net_revenue);
  END IF;

  IF v_sale.tax_amount_etb > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '2200', 'VAT Output Payable', 0, v_sale.tax_amount_etb);
  END IF;

  IF v_total_cogs > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES
      (v_je_id, '5000', 'Cost of Goods Sold', v_total_cogs, 0),
      (v_je_id, '1400', 'Inventory Asset', 0, v_total_cogs);
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'INVOICE_FINALIZED', 'sale', v_sale.id::text,
    pg_catalog.format('Finalized invoice %s for %s (Total ETB %s, Paid ETB %s)', v_inv_number, v_customer.name, v_sale.total_amount_etb, v_paid),
    pg_catalog.jsonb_build_object(
      'document_number', v_inv_number,
      'journal_entry', v_je_number,
      'total_amount_etb', v_sale.total_amount_etb,
      'paid_amount_etb', v_paid,
      'cogs_etb', v_total_cogs
    )
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN pg_catalog.jsonb_build_object(
    'id', v_sale.id,
    'document_number', v_inv_number,
    'journal_entry_number', v_je_number,
    'status', 'finalized',
    'total_amount_etb', v_sale.total_amount_etb,
    'paid_amount_etb', v_paid
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_sale_payment_server(
  p_sale_id uuid,
  p_amount_etb numeric,
  p_account text DEFAULT 'Bank',
  p_payment_method text DEFAULT 'Bank Transfer',
  p_reference text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_amt numeric(14,2);
  v_next_paid numeric(14,2);
  v_account text := CASE WHEN p_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := COALESCE(NULLIF(pg_catalog.btrim(p_payment_method), ''), 'Bank Transfer');
  v_je_number text;
  v_je_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'accountant') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  IF v_settings.period_lock_before IS NOT NULL AND CURRENT_DATE <= v_settings.period_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED';
  END IF;

  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id FOR UPDATE;
  IF NOT FOUND OR v_sale.status <> 'finalized' OR v_sale.doc_type <> 'Invoice' THEN
    RAISE EXCEPTION 'INVOICE_NOT_FOUND_OR_NOT_FINALIZED';
  END IF;

  v_amt := ROUND(COALESCE(p_amount_etb, 0), 2);
  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT';
  END IF;

  v_amt := LEAST(v_amt, GREATEST(0, ROUND(v_sale.total_amount_etb - v_sale.paid_amount_etb, 2)));
  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVOICE_ALREADY_PAID';
  END IF;

  v_next_paid := ROUND(v_sale.paid_amount_etb + v_amt, 2);
  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  UPDATE public.sales
  SET paid_amount_etb = v_next_paid,
      payment_account = v_account,
      updated_at = now()
  WHERE id = v_sale.id;

  INSERT INTO public.payments (
    direction, sale_id, amount_etb, payment_method, account, reference_code, recorded_by_uid
  )
  VALUES (
    'inbound', v_sale.id, v_amt, v_method, v_account,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_sale.document_number), v_uid
  );

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
  )
  VALUES (
    v_account, 'Inflow', 'Sale Payment', v_sale.id,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_sale.document_number),
    pg_catalog.format('Customer payment on invoice %s', v_sale.document_number),
    v_amt, v_uid
  );

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, v_sale.branch_code, 'Journal', EXTRACT(YEAR FROM now())::integer
  );

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'sale_payment', v_sale.id, CURRENT_DATE,
    pg_catalog.format('Payment received on invoice %s', v_sale.document_number),
    v_uid
  )
  RETURNING id INTO v_je_id;

  INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
  VALUES
    (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      v_amt, 0
    ),
    (v_je_id, '1200', 'Accounts Receivable', 0, v_amt);

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SALE_PAYMENT_RECORDED', 'sale', v_sale.id::text,
    pg_catalog.format('Recorded ETB %s payment on invoice %s (%s)', v_amt, v_sale.document_number, v_account),
    pg_catalog.jsonb_build_object('document_number', v_sale.document_number, 'amount_etb', v_amt)
  );

  RETURN pg_catalog.jsonb_build_object('id', v_sale.id, 'paid_amount_etb', v_next_paid, 'journal_entry_number', v_je_number);
END;
$$;

CREATE OR REPLACE FUNCTION public.issue_credit_note(
  p_sale_id uuid,
  p_reason text,
  p_refund_account text DEFAULT 'Bank',
  p_restock boolean DEFAULT true
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_cn_id uuid;
  v_cn_number text;
  v_je_number text;
  v_je_id uuid;
  v_clean_reason text := pg_catalog.btrim(COALESCE(p_reason, ''));
  v_account text := CASE WHEN p_refund_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_line record;
  v_prod public.products%ROWTYPE;
  v_sn text;
  v_serial public.serial_numbers%ROWTYPE;
  v_wh_id uuid;
  v_net_rev numeric(14,2);
  v_ar_reversal numeric(14,2);
  v_total_cogs numeric(14,2) := 0;
  v_unit_cost numeric(14,2);
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'accountant') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  IF v_clean_reason = '' THEN
    RAISE EXCEPTION 'REASON_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  IF v_settings.period_lock_before IS NOT NULL AND CURRENT_DATE <= v_settings.period_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED';
  END IF;

  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id FOR UPDATE;
  IF NOT FOUND OR v_sale.doc_type <> 'Invoice' THEN
    RAISE EXCEPTION 'INVOICE_NOT_FOUND';
  END IF;

  IF v_sale.status = 'credited' THEN
    RAISE EXCEPTION 'INVOICE_ALREADY_CREDITED';
  END IF;
  IF v_sale.status <> 'finalized' THEN
    RAISE EXCEPTION 'INVOICE_NOT_FINALIZED';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  v_cn_number := public._next_gapless_doc_number(
    v_settings.company_id, v_sale.branch_code, 'CreditNote', EXTRACT(YEAR FROM now())::integer
  );

  INSERT INTO public.credit_notes (
    credit_note_number, original_sale_id, customer_id, branch_code,
    subtotal_etb, tax_amount_etb, total_amount_etb, refund_amount_etb,
    refund_account, restocked, reason, issued_by_uid
  )
  VALUES (
    v_cn_number, v_sale.id, v_sale.customer_id, v_sale.branch_code,
    ROUND(v_sale.total_amount_etb - v_sale.tax_amount_etb, 2),
    v_sale.tax_amount_etb,
    v_sale.total_amount_etb,
    v_sale.paid_amount_etb,
    CASE WHEN v_sale.paid_amount_etb > 0 THEN v_account ELSE NULL END,
    COALESCE(p_restock, true),
    v_clean_reason,
    v_uid
  )
  RETURNING id INTO v_cn_id;

  FOR v_line IN
    SELECT * FROM public.sale_lines WHERE sale_id = v_sale.id ORDER BY id ASC
  LOOP
    SELECT * INTO v_prod FROM public.products WHERE id = v_line.product_id FOR UPDATE;
    v_unit_cost := COALESCE(NULLIF(v_line.unit_cost_etb, 0), NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb, 0);
    v_total_cogs := ROUND(v_total_cogs + (v_line.quantity * v_unit_cost), 2);
    v_wh_id := COALESCE(v_line.warehouse_id, v_prod.default_warehouse_id, public._resolve_warehouse_id('Kaliti Main Hub'));

    INSERT INTO public.credit_note_lines (
      credit_note_id, product_id, warehouse_id, quantity, unit_price_etb,
      unit_cost_etb, serial_numbers, line_total_etb
    )
    VALUES (
      v_cn_id, v_line.product_id, v_wh_id, v_line.quantity, v_line.unit_price_etb,
      v_unit_cost, v_line.serial_numbers, v_line.line_total_etb
    );

    IF COALESCE(p_restock, true) THEN
      IF v_prod.is_serialized THEN
        FOR v_sn IN SELECT pg_catalog.upper(pg_catalog.btrim(value)) FROM pg_catalog.jsonb_array_elements_text(v_line.serial_numbers)
        LOOP
          SELECT * INTO v_serial
          FROM public.serial_numbers
          WHERE serial_no = v_sn AND product_id = v_prod.id
          FOR UPDATE;

          IF FOUND AND v_serial.status = 'sold' THEN
            UPDATE public.serial_numbers
            SET status = 'returned',
                sold_sale_id = NULL,
                warranty_starts_at = NULL,
                notes = pg_catalog.format('Returned on Credit Note %s: %s', v_cn_number, v_clean_reason),
                updated_at = now()
            WHERE id = v_serial.id;

            INSERT INTO public.stock_movements (
              product_id, warehouse_id, serial_id, movement_type, quantity_delta,
              reason, reference_code, document_id, performed_by_uid
            )
            VALUES (
              v_prod.id, v_serial.warehouse_id, v_serial.id, 'return', 1,
              pg_catalog.format('Credit Note %s for %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
              v_cn_number, v_cn_id, v_uid
            );
          END IF;
        END LOOP;
      ELSE
        INSERT INTO public.stock_movements (
          product_id, warehouse_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_wh_id, 'return', v_line.quantity,
          pg_catalog.format('Credit Note %s for %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
          v_cn_number, v_cn_id, v_uid
        );
      END IF;
    END IF;
  END LOOP;

  IF v_sale.paid_amount_etb > 0 THEN
    INSERT INTO public.payments (
      direction, sale_id, amount_etb, payment_method, account, reference_code, recorded_by_uid
    )
    VALUES (
      'outbound', v_sale.id, v_sale.paid_amount_etb,
      CASE WHEN v_account = 'Cash' THEN 'Cash' ELSE 'Bank Transfer' END,
      v_account, v_cn_number, v_uid
    );

    INSERT INTO public.cash_bank_ledger (
      account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
    )
    VALUES (
      v_account, 'Outflow', 'Sale Payment', v_cn_id, v_cn_number,
      pg_catalog.format('Credit note refund %s for invoice %s', v_cn_number, v_sale.document_number),
      v_sale.paid_amount_etb, v_uid
    );
  END IF;

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, v_sale.branch_code, 'Journal', EXTRACT(YEAR FROM now())::integer
  );
  v_net_rev := ROUND(v_sale.total_amount_etb - v_sale.tax_amount_etb, 2);
  v_ar_reversal := ROUND(v_sale.total_amount_etb - v_sale.paid_amount_etb, 2);

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'credit_note', v_cn_id, CURRENT_DATE,
    pg_catalog.format('Credit Note %s reversing Invoice %s', v_cn_number, v_sale.document_number),
    v_uid
  )
  RETURNING id INTO v_je_id;

  IF v_net_rev > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '4100', 'Sales Returns & Allowances', v_net_rev, 0);
  END IF;

  IF v_sale.tax_amount_etb > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '2200', 'VAT Output Payable', v_sale.tax_amount_etb, 0);
  END IF;

  IF v_sale.paid_amount_etb > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      0, v_sale.paid_amount_etb
    );
  END IF;

  IF v_ar_reversal > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '1200', 'Accounts Receivable', 0, v_ar_reversal);
  END IF;

  IF COALESCE(p_restock, true) AND v_total_cogs > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES
      (v_je_id, '1400', 'Inventory Asset', v_total_cogs, 0),
      (v_je_id, '5000', 'Cost of Goods Sold', 0, v_total_cogs);
  END IF;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  PERFORM pg_catalog.set_config('app.allow_credit_note_transition', 'true', true);
  UPDATE public.sales
  SET status = 'credited',
      updated_at = now()
  WHERE id = v_sale.id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'CREDIT_NOTE_ISSUED', 'credit_note', v_cn_id::text,
    pg_catalog.format('Issued Credit Note %s against Invoice %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
    pg_catalog.jsonb_build_object(
      'credit_note_number', v_cn_number,
      'original_invoice', v_sale.document_number,
      'total_amount_etb', v_sale.total_amount_etb,
      'restocked', COALESCE(p_restock, true)
    )
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN pg_catalog.jsonb_build_object(
    'id', v_cn_id,
    'credit_note_number', v_cn_number,
    'original_sale_id', v_sale.id,
    'journal_entry_number', v_je_number,
    'total_amount_etb', v_sale.total_amount_etb
  );
END;
$$;
-- ===== 010_phase4_restore_guard_and_clean_start.sql =====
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
-- ===== 011_phase4_warranty_service_delivery_schema.sql =====
-- ============================================================================
-- BEU ERP - Phase 4 Migration 011: Warranty Tracking, Service & Spare Parts
-- History, Delivery Notes / Gate Passes & Strict Cost-Isolation Schema
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- All SECURITY DEFINER functions strictly use SET search_path = ''.
-- NOTE: No photo upload columns, no signature images, no Storage buckets.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Extend Existing Tables Idempotently
-- ----------------------------------------------------------------------------
ALTER TABLE public.settings
  ADD COLUMN IF NOT EXISTS warranty_start_mode text NOT NULL DEFAULT 'sale'
    CHECK (warranty_start_mode IN ('sale', 'delivery')),
  ADD COLUMN IF NOT EXISTS warranty_replacement_mode text NOT NULL DEFAULT 'carry_over'
    CHECK (warranty_replacement_mode IN ('carry_over', 'restart'));

ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS default_warranty_months integer NOT NULL DEFAULT 12
    CHECK (default_warranty_months >= 0),
  ADD COLUMN IF NOT EXISTS service_interval_months integer
    CHECK (service_interval_months IS NULL OR service_interval_months > 0),
  ADD COLUMN IF NOT EXISTS service_interval_hours integer
    CHECK (service_interval_hours IS NULL OR service_interval_hours > 0);

ALTER TABLE public.sale_lines
  ADD COLUMN IF NOT EXISTS warranty_months integer
    CHECK (warranty_months IS NULL OR warranty_months >= 0);

ALTER TABLE public.serial_numbers
  ADD COLUMN IF NOT EXISTS last_service_date date,
  ADD COLUMN IF NOT EXISTS next_service_date date,
  ADD COLUMN IF NOT EXISTS running_hours integer NOT NULL DEFAULT 0
    CHECK (running_hours >= 0);

-- Update gapless document sequence types to support DeliveryNote, WarrantyClaim, ServiceRecord
DO $$
DECLARE
  v_conname text;
BEGIN
  SELECT conname INTO v_conname
  FROM pg_catalog.pg_constraint
  WHERE conrelid = 'public.invoice_sequences'::regclass
    AND contype = 'c'
    AND pg_catalog.pg_get_constraintdef(oid) LIKE '%doc_type%';

  IF v_conname IS NOT NULL THEN
    EXECUTE format('ALTER TABLE public.invoice_sequences DROP CONSTRAINT %I;', v_conname);
  END IF;

  ALTER TABLE public.invoice_sequences
    ADD CONSTRAINT chk_invoice_sequences_doc_type
    CHECK (doc_type IN (
      'Invoice',
      'Quotation',
      'CreditNote',
      'Journal',
      'PurchaseOrder',
      'DeliveryNote',
      'WarrantyClaim',
      'ServiceRecord'
    ));
END;
$$;

-- Grant SELECT on new non-cost columns of products & serial_numbers, then append to views
GRANT SELECT (
  default_warranty_months, service_interval_months, service_interval_hours
) ON public.products TO authenticated;

GRANT SELECT (
  last_service_date, next_service_date, running_hours
) ON public.serial_numbers TO authenticated;

CREATE OR REPLACE VIEW public.products_public
WITH (security_barrier = true, security_invoker = true) AS
SELECT
  id,
  equipment_type,
  name,
  brand,
  model_number,
  category,
  specifications,
  power_kva,
  fuel_type,
  manufacturer,
  selling_price_etb,
  min_stock_level,
  is_serialized,
  default_warehouse_id,
  image_url,
  created_by_uid,
  created_at,
  updated_at,
  default_warranty_months,
  service_interval_months,
  service_interval_hours
FROM public.products;

GRANT SELECT ON public.products_public TO authenticated;

CREATE OR REPLACE VIEW public.products_privileged
WITH (security_barrier = true) AS
SELECT
  p.id,
  p.equipment_type,
  p.name,
  p.brand,
  p.model_number,
  p.category,
  p.specifications,
  p.power_kva,
  p.fuel_type,
  p.manufacturer,
  p.purchase_cost_etb,
  p.landed_cost_etb,
  p.selling_price_etb,
  p.min_stock_level,
  p.is_serialized,
  p.default_warehouse_id,
  p.image_url,
  p.created_by_uid,
  p.created_at,
  p.updated_at,
  p.default_warranty_months,
  p.service_interval_months,
  p.service_interval_hours
FROM public.products p
WHERE public.is_active_staff()
  AND public.current_role() IN (
    'super_admin',
    'general_manager',
    'sales_manager',
    'warehouse_manager',
    'accountant'
  );

REVOKE ALL ON public.products_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.products_privileged TO authenticated;

CREATE OR REPLACE VIEW public.products_catalog_public
WITH (security_barrier = true, security_invoker = true) AS
SELECT
  p.id,
  p.equipment_type,
  p.name,
  p.brand,
  p.model_number,
  p.category,
  p.specifications,
  p.power_kva,
  p.fuel_type,
  p.manufacturer,
  p.selling_price_etb,
  p.min_stock_level,
  p.is_serialized,
  p.default_warehouse_id,
  p.image_url,
  p.created_by_uid,
  p.created_at,
  p.updated_at,
  s.quantity_on_hand,
  s.quantity_reserved,
  s.quantity_available,
  s.warehouse_location,
  s.stock_status,
  p.default_warranty_months,
  p.service_interval_months,
  p.service_interval_hours
FROM public.products_public p
JOIN public.product_stock_summary s ON s.product_id = p.id;

REVOKE ALL ON public.products_catalog_public FROM PUBLIC, anon;
GRANT SELECT ON public.products_catalog_public TO authenticated;

CREATE OR REPLACE VIEW public.products_catalog_privileged
WITH (security_barrier = true) AS
SELECT
  p.id,
  p.equipment_type,
  p.name,
  p.brand,
  p.model_number,
  p.category,
  p.specifications,
  p.power_kva,
  p.fuel_type,
  p.manufacturer,
  p.purchase_cost_etb,
  p.landed_cost_etb,
  p.selling_price_etb,
  p.min_stock_level,
  p.is_serialized,
  p.default_warehouse_id,
  p.image_url,
  p.created_by_uid,
  p.created_at,
  p.updated_at,
  COALESCE(a.total_on_hand, 0)::integer AS quantity_on_hand,
  COALESCE(a.total_reserved, 0)::integer AS quantity_reserved,
  (COALESCE(a.total_on_hand, 0) - COALESCE(a.total_reserved, 0))::integer AS quantity_available,
  COALESCE(pw.warehouse_name, dw.name, 'Kaliti Main Hub') AS warehouse_location,
  CASE
    WHEN (COALESCE(a.total_on_hand, 0) - COALESCE(a.total_reserved, 0)) <= 0 THEN 'Out of Stock'
    WHEN (COALESCE(a.total_on_hand, 0) - COALESCE(a.total_reserved, 0)) <= p.min_stock_level THEN 'Low Stock'
    ELSE 'In Stock'
  END AS stock_status,
  p.default_warranty_months,
  p.service_interval_months,
  p.service_interval_hours
FROM public.products p
LEFT JOIN LATERAL (
  SELECT
    COALESCE(SUM(CASE
      WHEN sm.movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
      THEN sm.quantity_delta ELSE 0 END), 0)::integer AS total_on_hand,
    COALESCE(SUM(CASE
      WHEN sm.movement_type IN ('reserve', 'release')
      THEN sm.quantity_delta ELSE 0 END), 0)::integer AS total_reserved
  FROM public.stock_movements sm
  WHERE sm.product_id = p.id
) a ON true
LEFT JOIN LATERAL (
  SELECT w.name AS warehouse_name
  FROM public.stock_movements sm
  JOIN public.warehouses w ON w.id = sm.warehouse_id
  WHERE sm.product_id = p.id
  GROUP BY w.id, w.name
  ORDER BY SUM(CASE
    WHEN sm.movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
    THEN sm.quantity_delta ELSE 0 END) DESC, w.name ASC
  LIMIT 1
) pw ON true
LEFT JOIN public.warehouses dw ON dw.id = p.default_warehouse_id
WHERE public.is_active_staff()
  AND public.current_role() IN (
    'super_admin',
    'general_manager',
    'sales_manager',
    'warehouse_manager',
    'accountant'
  );

REVOKE ALL ON public.products_catalog_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.products_catalog_privileged TO authenticated;

CREATE OR REPLACE VIEW public.serial_numbers_public
WITH (security_barrier = true, security_invoker = true) AS
SELECT
  id,
  serial_no,
  product_id,
  warehouse_id,
  status,
  reserved_doc_id,
  reserved_expires_at,
  sold_sale_id,
  warranty_starts_at,
  warranty_months,
  supplier_po_id,
  notes,
  created_by_uid,
  created_at,
  updated_at,
  last_service_date,
  next_service_date,
  running_hours
FROM public.serial_numbers;

REVOKE ALL ON public.serial_numbers_public FROM PUBLIC, anon;
GRANT SELECT ON public.serial_numbers_public TO authenticated;

-- ----------------------------------------------------------------------------
-- 2. Delivery Notes / Gate Passes (Mandatory Receiver Name, No Photos/Sig Pad)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.delivery_notes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  dn_number text NOT NULL UNIQUE,
  sale_id uuid NOT NULL REFERENCES public.sales(id),
  customer_id uuid NOT NULL REFERENCES public.customers(id),
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id),
  branch_code text NOT NULL DEFAULT 'HQ',
  status text NOT NULL DEFAULT 'prepared'
    CHECK (status IN ('prepared', 'dispatched', 'delivered', 'cancelled')),
  vehicle_plate text NOT NULL DEFAULT '',
  driver_name text NOT NULL DEFAULT '',
  delivery_address text NOT NULL DEFAULT '',
  dispatched_at timestamptz,
  delivered_at timestamptz,
  receiver_name text NOT NULL DEFAULT '',
  receiver_phone_enc bytea,
  receiver_phone_last4 text NOT NULL DEFAULT '',
  delivery_note_remarks text NOT NULL DEFAULT '',
  cancelled_reason text NOT NULL DEFAULT '',
  cancelled_by_uid uuid REFERENCES auth.users(id),
  cancelled_at timestamptz,
  prepared_by_uid uuid NOT NULL REFERENCES auth.users(id),
  confirmed_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_delivery_notes_sale ON public.delivery_notes(sale_id);
CREATE INDEX IF NOT EXISTS idx_delivery_notes_status ON public.delivery_notes(status, created_at DESC);

DROP TRIGGER IF EXISTS trg_delivery_notes_updated_at ON public.delivery_notes;
CREATE TRIGGER trg_delivery_notes_updated_at
  BEFORE UPDATE ON public.delivery_notes
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.delivery_note_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  delivery_note_id uuid NOT NULL REFERENCES public.delivery_notes(id) ON DELETE CASCADE,
  sale_line_id uuid NOT NULL REFERENCES public.sale_lines(id),
  product_id uuid NOT NULL REFERENCES public.products(id),
  serial_id uuid REFERENCES public.serial_numbers(id),
  serial_no text NOT NULL DEFAULT '',
  quantity integer NOT NULL DEFAULT 1 CHECK (quantity > 0),
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_dn_items_dn ON public.delivery_note_items(delivery_note_id);
CREATE INDEX IF NOT EXISTS idx_dn_items_sale_line ON public.delivery_note_items(sale_line_id);

-- Concurrency-safe unique lock: prevents any serial from being on two active
-- delivery notes (prepared, dispatched, or delivered) at the same time.
CREATE UNIQUE INDEX IF NOT EXISTS idx_dn_items_one_active_serial
  ON public.delivery_note_items(serial_id)
  WHERE serial_id IS NOT NULL AND is_active = true;

-- ----------------------------------------------------------------------------
-- 3. Warranties & Warranty Claims (Cost Column Isolated on Claims)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.warranties (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  serial_id uuid NOT NULL UNIQUE REFERENCES public.serial_numbers(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id),
  sale_id uuid NOT NULL REFERENCES public.sales(id),
  customer_id uuid NOT NULL REFERENCES public.customers(id),
  delivery_note_id uuid REFERENCES public.delivery_notes(id),
  start_mode text NOT NULL DEFAULT 'sale' CHECK (start_mode IN ('sale', 'delivery')),
  warranty_months integer NOT NULL DEFAULT 12 CHECK (warranty_months >= 0),
  start_date date,
  expiry_date date,
  status text NOT NULL DEFAULT 'pending_delivery'
    CHECK (status IN ('pending_delivery', 'active', 'expired', 'claimed', 'void')),
  replaced_from_warranty_id uuid REFERENCES public.warranties(id),
  void_reason text NOT NULL DEFAULT '',
  voided_by_uid uuid REFERENCES auth.users(id),
  voided_at timestamptz,
  created_by_uid uuid NOT NULL REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_warranties_status_expiry ON public.warranties(status, expiry_date);
CREATE INDEX IF NOT EXISTS idx_warranties_sale ON public.warranties(sale_id);
CREATE INDEX IF NOT EXISTS idx_warranties_customer ON public.warranties(customer_id);

DROP TRIGGER IF EXISTS trg_warranties_updated_at ON public.warranties;
CREATE TRIGGER trg_warranties_updated_at
  BEFORE UPDATE ON public.warranties
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.warranty_claims (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  claim_number text NOT NULL UNIQUE,
  warranty_id uuid NOT NULL REFERENCES public.warranties(id),
  serial_id uuid NOT NULL REFERENCES public.serial_numbers(id),
  customer_id uuid NOT NULL REFERENCES public.customers(id),
  reported_by_uid uuid NOT NULL REFERENCES auth.users(id),
  reported_at timestamptz NOT NULL DEFAULT now(),
  issue_description text NOT NULL,
  status text NOT NULL DEFAULT 'open'
    CHECK (status IN ('open', 'under_review', 'approved', 'rejected', 'resolved')),
  decision_notes text NOT NULL DEFAULT '',
  decided_by_uid uuid REFERENCES auth.users(id),
  decided_at timestamptz,
  resolution_type text NOT NULL DEFAULT ''
    CHECK (resolution_type IN ('', 'repaired', 'replaced', 'rejected', 'other')),
  resolution_notes text NOT NULL DEFAULT '',
  replacement_serial_id uuid REFERENCES public.serial_numbers(id),
  claim_cost_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (claim_cost_etb >= 0),
  is_test_data boolean NOT NULL DEFAULT false,
  client_idempotency_key text,
  resolved_by_uid uuid REFERENCES auth.users(id),
  resolved_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_warranty_claims_warranty ON public.warranty_claims(warranty_id);
CREATE INDEX IF NOT EXISTS idx_warranty_claims_serial ON public.warranty_claims(serial_id);
CREATE UNIQUE INDEX IF NOT EXISTS idx_warranty_claims_user_idem
  ON public.warranty_claims(reported_by_uid, client_idempotency_key)
  WHERE client_idempotency_key IS NOT NULL;

DROP TRIGGER IF EXISTS trg_warranty_claims_updated_at ON public.warranty_claims;
CREATE TRIGGER trg_warranty_claims_updated_at
  BEFORE UPDATE ON public.warranty_claims
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 4. Service & Spare Parts History (Cost Columns Isolated)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.service_records (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  service_number text NOT NULL UNIQUE,
  serial_id uuid NOT NULL REFERENCES public.serial_numbers(id),
  product_id uuid NOT NULL REFERENCES public.products(id),
  customer_id uuid REFERENCES public.customers(id),
  service_type text NOT NULL
    CHECK (service_type IN ('installation', 'scheduled_maintenance', 'repair', 'inspection')),
  service_date date NOT NULL DEFAULT CURRENT_DATE,
  running_hours integer CHECK (running_hours IS NULL OR running_hours >= 0),
  technician_uid uuid REFERENCES auth.users(id),
  technician_name text NOT NULL DEFAULT '',
  work_description text NOT NULL,
  spare_parts_used jsonb NOT NULL DEFAULT '[]'::jsonb,
  parts_cost_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (parts_cost_etb >= 0),
  labor_cost_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (labor_cost_etb >= 0),
  is_warranty_covered boolean NOT NULL DEFAULT false,
  warranty_claim_id uuid REFERENCES public.warranty_claims(id),
  charge_amount_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (charge_amount_etb >= 0),
  linked_sale_id uuid REFERENCES public.sales(id),
  next_service_date date,
  is_test_data boolean NOT NULL DEFAULT false,
  client_idempotency_key text,
  recorded_by_uid uuid NOT NULL REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_service_records_serial ON public.service_records(serial_id, service_date DESC);
CREATE INDEX IF NOT EXISTS idx_service_records_next_date ON public.service_records(next_service_date);
CREATE UNIQUE INDEX IF NOT EXISTS idx_service_records_user_idem
  ON public.service_records(recorded_by_uid, client_idempotency_key)
  WHERE client_idempotency_key IS NOT NULL;

DROP TRIGGER IF EXISTS trg_service_records_updated_at ON public.service_records;
CREATE TRIGGER trg_service_records_updated_at
  BEFORE UPDATE ON public.service_records
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 5. Confirmed Delivery Note Immutability Guards
--    Delivered notes are immutable; only super_admin cancel_delivery_note_server
--    (with unforgeable _internal_rpc_guard nonce) or verified restore may transition
--    a delivered note to cancelled.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.enforce_delivery_note_immutability()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_trusted_dn_cancel boolean :=
    pg_catalog.current_setting('app.trusted_dn_cancel_rpc', true) = 'true'
    AND public._verify_internal_rpc_guard('dn_cancel', 'app.trusted_dn_cancel_nonce');
  v_trusted_restore boolean :=
    pg_catalog.current_setting('app.trusted_restore_rpc', true) = 'true'
    AND public._verify_internal_rpc_guard('restore', 'app.trusted_restore_nonce');
BEGIN
  IF v_trusted_restore THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    IF OLD.status IN ('delivered', 'cancelled') THEN
      RAISE EXCEPTION 'DELIVERY_NOTE_IMMUTABLE: Confirmed or cancelled delivery notes cannot be deleted.';
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.status IN ('delivered', 'cancelled') THEN
    IF OLD.status = 'delivered' AND NEW.status = 'cancelled' AND v_trusted_dn_cancel THEN
      IF NEW.dn_number IS DISTINCT FROM OLD.dn_number
         OR NEW.sale_id IS DISTINCT FROM OLD.sale_id
         OR NEW.customer_id IS DISTINCT FROM OLD.customer_id
         OR NEW.warehouse_id IS DISTINCT FROM OLD.warehouse_id
         OR NEW.receiver_name IS DISTINCT FROM OLD.receiver_name
         OR NEW.delivered_at IS DISTINCT FROM OLD.delivered_at THEN
        RAISE EXCEPTION 'DELIVERY_NOTE_IMMUTABLE: Core fields cannot be edited when cancelling.';
      END IF;
      RETURN NEW;
    END IF;

    RAISE EXCEPTION 'DELIVERY_NOTE_IMMUTABLE: Delivered or cancelled delivery notes cannot be edited.';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_delivery_notes_immutable ON public.delivery_notes;
CREATE TRIGGER trg_delivery_notes_immutable
  BEFORE UPDATE OR DELETE ON public.delivery_notes
  FOR EACH ROW EXECUTE FUNCTION public.enforce_delivery_note_immutability();

CREATE OR REPLACE FUNCTION public.enforce_delivery_note_item_immutability()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_dn_id uuid := COALESCE(NEW.delivery_note_id, OLD.delivery_note_id);
  v_status text;
  v_trusted_dn_cancel boolean :=
    pg_catalog.current_setting('app.trusted_dn_cancel_rpc', true) = 'true'
    AND public._verify_internal_rpc_guard('dn_cancel', 'app.trusted_dn_cancel_nonce');
  v_trusted_restore boolean :=
    pg_catalog.current_setting('app.trusted_restore_rpc', true) = 'true'
    AND public._verify_internal_rpc_guard('restore', 'app.trusted_restore_nonce');
BEGIN
  IF v_trusted_restore THEN
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  SELECT status INTO v_status FROM public.delivery_notes WHERE id = v_dn_id;

  IF v_status IN ('delivered', 'cancelled') THEN
    IF TG_OP = 'UPDATE' AND v_trusted_dn_cancel AND NEW.is_active = false THEN
      RETURN NEW;
    END IF;
    RAISE EXCEPTION 'DELIVERY_NOTE_IMMUTABLE: Items on a confirmed or cancelled delivery note cannot be modified.';
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_delivery_note_items_immutable ON public.delivery_note_items;
CREATE TRIGGER trg_delivery_note_items_immutable
  BEFORE INSERT OR UPDATE OR DELETE ON public.delivery_note_items
  FOR EACH ROW EXECUTE FUNCTION public.enforce_delivery_note_item_immutability();

-- ----------------------------------------------------------------------------
-- 6. RLS, Default-Deny & Cost-Column Isolation for Phase 4 Tables
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  tbl text;
BEGIN
  FOREACH tbl IN ARRAY ARRAY[
    'warranties',
    'warranty_claims',
    'service_records',
    'delivery_notes',
    'delivery_note_items'
  ]
  LOOP
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated;', tbl);
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', tbl);
    EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY;', tbl);
  END LOOP;
END;
$$;

-- Warranties: zero cost columns
GRANT SELECT ON public.warranties TO authenticated;

-- Delivery notes: EXCLUDE receiver_phone_enc raw bytea from base SELECT
GRANT SELECT (
  id, dn_number, sale_id, customer_id, warehouse_id, branch_code, status,
  vehicle_plate, driver_name, delivery_address, dispatched_at, delivered_at,
  receiver_name, receiver_phone_last4, delivery_note_remarks,
  cancelled_reason, cancelled_by_uid, cancelled_at, prepared_by_uid,
  confirmed_by_uid, created_at, updated_at
) ON public.delivery_notes TO authenticated;

GRANT SELECT ON public.delivery_note_items TO authenticated;

-- Warranty claims: EXCLUDE claim_cost_etb from authenticated base SELECT!
GRANT SELECT (
  id, claim_number, warranty_id, serial_id, customer_id, reported_by_uid,
  reported_at, issue_description, status, decision_notes, decided_by_uid,
  decided_at, resolution_type, resolution_notes, replacement_serial_id,
  is_test_data, client_idempotency_key, resolved_by_uid, resolved_at,
  created_at, updated_at
) ON public.warranty_claims TO authenticated;

-- Service records: EXCLUDE parts_cost_etb & labor_cost_etb from authenticated base SELECT!
GRANT SELECT (
  id, service_number, serial_id, product_id, customer_id, service_type,
  service_date, running_hours, technician_uid, technician_name,
  work_description, spare_parts_used, is_warranty_covered, warranty_claim_id,
  charge_amount_etb, linked_sale_id, next_service_date, is_test_data,
  client_idempotency_key, recorded_by_uid, created_at, updated_at
) ON public.service_records TO authenticated;

-- Policies (all mutations via SECURITY DEFINER RPCs; direct INSERT/UPDATE/DELETE denied)
DROP POLICY IF EXISTS warranties_select_authorized ON public.warranties;
CREATE POLICY warranties_select_authorized ON public.warranties
  FOR SELECT TO authenticated
  USING (
    public.is_active_staff()
    AND (
      public.current_role() IN (
        'super_admin', 'general_manager', 'sales_manager',
        'warehouse_manager', 'warehouse_employee', 'accountant'
      )
      OR (
        public.current_role() = 'salesperson'
        AND EXISTS (
          SELECT 1 FROM public.sales s
          WHERE s.id = warranties.sale_id
            AND (s.sold_by_uid = auth.uid() OR s.registered_by_uid = auth.uid())
        )
      )
    )
  );

DROP POLICY IF EXISTS warranty_claims_select_authorized ON public.warranty_claims;
CREATE POLICY warranty_claims_select_authorized ON public.warranty_claims
  FOR SELECT TO authenticated
  USING (
    public.is_active_staff()
    AND (
      public.current_role() IN (
        'super_admin', 'general_manager', 'sales_manager',
        'warehouse_manager', 'warehouse_employee', 'accountant'
      )
      OR (
        public.current_role() = 'salesperson'
        AND (
          reported_by_uid = auth.uid()
          OR EXISTS (
            SELECT 1 FROM public.warranties w
            JOIN public.sales s ON s.id = w.sale_id
            WHERE w.id = warranty_claims.warranty_id
              AND (s.sold_by_uid = auth.uid() OR s.registered_by_uid = auth.uid())
          )
        )
      )
    )
  );

DROP POLICY IF EXISTS service_records_select_authorized ON public.service_records;
CREATE POLICY service_records_select_authorized ON public.service_records
  FOR SELECT TO authenticated
  USING (
    public.is_active_staff()
    AND (
      public.current_role() IN (
        'super_admin', 'general_manager', 'sales_manager',
        'warehouse_manager', 'warehouse_employee', 'accountant'
      )
      OR (
        public.current_role() = 'salesperson'
        AND (
          recorded_by_uid = auth.uid()
          OR EXISTS (
            SELECT 1 FROM public.serial_numbers sn
            JOIN public.sales s ON s.id = sn.sold_sale_id
            WHERE sn.id = service_records.serial_id
              AND (s.sold_by_uid = auth.uid() OR s.registered_by_uid = auth.uid())
          )
        )
      )
    )
  );

DROP POLICY IF EXISTS delivery_notes_select_authorized ON public.delivery_notes;
CREATE POLICY delivery_notes_select_authorized ON public.delivery_notes
  FOR SELECT TO authenticated
  USING (
    public.is_active_staff()
    AND (
      public.current_role() IN (
        'super_admin', 'general_manager', 'sales_manager',
        'warehouse_manager', 'warehouse_employee', 'accountant'
      )
      OR (
        public.current_role() = 'salesperson'
        AND EXISTS (
          SELECT 1 FROM public.sales s
          WHERE s.id = delivery_notes.sale_id
            AND (s.sold_by_uid = auth.uid() OR s.registered_by_uid = auth.uid())
        )
      )
    )
  );

DROP POLICY IF EXISTS delivery_note_items_select_authorized ON public.delivery_note_items;
CREATE POLICY delivery_note_items_select_authorized ON public.delivery_note_items
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.delivery_notes dn
      WHERE dn.id = delivery_note_items.delivery_note_id
    )
  );

-- Role-Scoped Public vs Privileged Views for Warranty Claims & Service Records
CREATE OR REPLACE VIEW public.warranty_claims_public
WITH (security_barrier = true, security_invoker = true) AS
SELECT
  id,
  claim_number,
  warranty_id,
  serial_id,
  customer_id,
  reported_by_uid,
  reported_at,
  issue_description,
  status,
  decision_notes,
  decided_by_uid,
  decided_at,
  resolution_type,
  resolution_notes,
  replacement_serial_id,
  is_test_data,
  client_idempotency_key,
  resolved_by_uid,
  resolved_at,
  created_at,
  updated_at
FROM public.warranty_claims;

REVOKE ALL ON public.warranty_claims_public FROM PUBLIC, anon;
GRANT SELECT ON public.warranty_claims_public TO authenticated;

CREATE OR REPLACE VIEW public.warranty_claims_privileged
WITH (security_barrier = true) AS
SELECT
  wc.id,
  wc.claim_number,
  wc.warranty_id,
  wc.serial_id,
  wc.customer_id,
  wc.reported_by_uid,
  wc.reported_at,
  wc.issue_description,
  wc.status,
  wc.decision_notes,
  wc.decided_by_uid,
  wc.decided_at,
  wc.resolution_type,
  wc.resolution_notes,
  wc.replacement_serial_id,
  wc.claim_cost_etb,
  wc.is_test_data,
  wc.client_idempotency_key,
  wc.resolved_by_uid,
  wc.resolved_at,
  wc.created_at,
  wc.updated_at
FROM public.warranty_claims wc
WHERE public.is_active_staff()
  AND public.current_role() IN (
    'super_admin',
    'general_manager',
    'sales_manager',
    'warehouse_manager',
    'accountant'
  );

REVOKE ALL ON public.warranty_claims_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.warranty_claims_privileged TO authenticated;

CREATE OR REPLACE VIEW public.service_records_public
WITH (security_barrier = true, security_invoker = true) AS
SELECT
  id,
  service_number,
  serial_id,
  product_id,
  customer_id,
  service_type,
  service_date,
  running_hours,
  technician_uid,
  technician_name,
  work_description,
  spare_parts_used,
  is_warranty_covered,
  warranty_claim_id,
  charge_amount_etb,
  linked_sale_id,
  next_service_date,
  is_test_data,
  client_idempotency_key,
  recorded_by_uid,
  created_at,
  updated_at
FROM public.service_records;

REVOKE ALL ON public.service_records_public FROM PUBLIC, anon;
GRANT SELECT ON public.service_records_public TO authenticated;

CREATE OR REPLACE VIEW public.service_records_privileged
WITH (security_barrier = true) AS
SELECT
  sr.id,
  sr.service_number,
  sr.serial_id,
  sr.product_id,
  sr.customer_id,
  sr.service_type,
  sr.service_date,
  sr.running_hours,
  sr.technician_uid,
  sr.technician_name,
  sr.work_description,
  sr.spare_parts_used,
  sr.parts_cost_etb,
  sr.labor_cost_etb,
  sr.is_warranty_covered,
  sr.warranty_claim_id,
  sr.charge_amount_etb,
  sr.linked_sale_id,
  sr.next_service_date,
  sr.is_test_data,
  sr.client_idempotency_key,
  sr.recorded_by_uid,
  sr.created_at,
  sr.updated_at
FROM public.service_records sr
WHERE public.is_active_staff()
  AND public.current_role() IN (
    'super_admin',
    'general_manager',
    'sales_manager',
    'warehouse_manager',
    'accountant'
  );

REVOKE ALL ON public.service_records_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.service_records_privileged TO authenticated;
-- ===== 012_phase4_rpcs_backup_and_cleanup_updates.sql =====
-- ============================================================================
-- BEU ERP - Phase 4 Migration 012: Server-Authoritative Warranty, Service,
-- Delivery Note RPCs, Serial Lookup Timeline, Expiry Alert Hook & Backup/Cleanup
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- All SECURITY DEFINER functions strictly use SET search_path = ''.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Gapless Counter Allocator Extension (DN, WC, SRV) & Serial RPC Alignment
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._next_gapless_doc_number(
  p_company_id uuid,
  p_branch_code text,
  p_doc_type text,
  p_fiscal_year integer DEFAULT EXTRACT(YEAR FROM now())::integer
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_company uuid := COALESCE(p_company_id, '00000000-0000-0000-0000-000000000001'::uuid);
  v_branch text := COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(p_branch_code)), ''), 'HQ');
  v_seq integer;
  v_prefix text;
BEGIN
  INSERT INTO public.invoice_sequences (company_id, branch_code, doc_type, fiscal_year, last_number)
  VALUES (v_company, v_branch, p_doc_type, p_fiscal_year, 1)
  ON CONFLICT (company_id, branch_code, doc_type, fiscal_year)
  DO UPDATE SET
    last_number = public.invoice_sequences.last_number + 1,
    updated_at = now()
  RETURNING last_number INTO v_seq;

  v_prefix := CASE p_doc_type
    WHEN 'Invoice' THEN 'INV'
    WHEN 'Quotation' THEN 'QT'
    WHEN 'CreditNote' THEN 'CN'
    WHEN 'PurchaseOrder' THEN 'PO'
    WHEN 'DeliveryNote' THEN 'DN'
    WHEN 'WarrantyClaim' THEN 'WC'
    WHEN 'ServiceRecord' THEN 'SRV'
    ELSE 'JE'
  END;

  IF v_branch = 'HQ' THEN
    RETURN pg_catalog.format('%s-%s-%s', v_prefix, p_fiscal_year, pg_catalog.lpad(v_seq::text, 6, '0'));
  END IF;
  RETURN pg_catalog.format('%s-%s-%s-%s', v_prefix, v_branch, p_fiscal_year, pg_catalog.lpad(v_seq::text, 6, '0'));
END;
$$;

REVOKE ALL ON FUNCTION public._next_gapless_doc_number(uuid, text, text, integer) FROM PUBLIC, anon, authenticated;

-- Align reserve_serial & release_serial SELECT * INTO serial_numbers_public
CREATE OR REPLACE FUNCTION public.reserve_serial(
  p_serial_id uuid,
  p_document_id uuid,
  p_expiry_hours integer DEFAULT NULL
)
RETURNS public.serial_numbers_public
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_hours integer;
  v_expires_at timestamptz;
  v_serial public.serial_numbers%ROWTYPE;
  v_updated public.serial_numbers%ROWTYPE;
  v_out public.serial_numbers_public;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Active staff authentication required.';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'warehouse_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Role % cannot reserve serial units.', v_role;
  END IF;

  IF p_document_id IS NULL THEN
    RAISE EXCEPTION 'DOCUMENT_ID_REQUIRED';
  END IF;

  SELECT COALESCE(p_expiry_hours, s.quote_expiry_hours, 48)
  INTO v_hours
  FROM public.settings s
  ORDER BY s.created_at ASC
  LIMIT 1;
  v_hours := GREATEST(1, LEAST(720, COALESCE(v_hours, 48)));
  v_expires_at := now() + pg_catalog.make_interval(hours => v_hours);

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_serial
  FROM public.serial_numbers
  WHERE id = p_serial_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;

  IF v_serial.status = 'reserved'
     AND v_serial.reserved_expires_at IS NOT NULL
     AND v_serial.reserved_expires_at <= now() THEN
    UPDATE public.serial_numbers
    SET status = 'in_stock',
        reserved_doc_id = NULL,
        reserved_expires_at = NULL,
        updated_at = now()
    WHERE id = v_serial.id;

    INSERT INTO public.stock_movements (
      product_id, warehouse_id, serial_id, movement_type, quantity_delta,
      reason, reference_code, document_id, performed_by_uid
    )
    VALUES (
      v_serial.product_id, v_serial.warehouse_id, v_serial.id, 'release', -1,
      'Auto-expired stale reservation', COALESCE(v_serial.reserved_doc_id::text, ''),
      v_serial.reserved_doc_id, v_uid
    );

    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'RESERVATION_AUTO_EXPIRED', 'serial_number', v_serial.id::text,
      pg_catalog.format('Auto-expired stale reservation for serial %s', v_serial.serial_no),
      pg_catalog.jsonb_build_object('serial_no', v_serial.serial_no, 'expired_doc_id', v_serial.reserved_doc_id)
    );

    v_serial.status := 'in_stock';
    v_serial.reserved_doc_id := NULL;
    v_serial.reserved_expires_at := NULL;
  END IF;

  IF v_serial.status = 'reserved' AND v_serial.reserved_doc_id = p_document_id THEN
    UPDATE public.serial_numbers
    SET reserved_expires_at = v_expires_at,
        updated_at = now()
    WHERE id = v_serial.id
    RETURNING * INTO v_updated;

    SELECT * INTO v_out FROM public.serial_numbers_public WHERE id = v_updated.id;
    RETURN v_out;
  END IF;

  IF v_serial.status = 'reserved' THEN
    RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
  END IF;

  IF v_serial.status <> 'in_stock' THEN
    RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE: Serial % has status %', v_serial.serial_no, v_serial.status;
  END IF;

  UPDATE public.serial_numbers
  SET status = 'reserved',
      reserved_doc_id = p_document_id,
      reserved_expires_at = v_expires_at,
      updated_at = now()
  WHERE id = p_serial_id
    AND status = 'in_stock'
  RETURNING * INTO v_updated;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
  END IF;

  INSERT INTO public.stock_movements (
    product_id, warehouse_id, serial_id, movement_type, quantity_delta,
    reason, reference_code, document_id, performed_by_uid
  )
  VALUES (
    v_updated.product_id, v_updated.warehouse_id, v_updated.id, 'reserve', 1,
    pg_catalog.format('Reserved until %s', pg_catalog.to_char(v_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI"Z"')),
    p_document_id::text, p_document_id, v_uid
  );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SERIAL_RESERVED', 'serial_number', v_updated.id::text,
    pg_catalog.format('Reserved serial %s for document %s', v_updated.serial_no, p_document_id),
    pg_catalog.jsonb_build_object('serial_no', v_updated.serial_no, 'document_id', p_document_id, 'expires_at', v_expires_at)
  );

  PERFORM public.refresh_stock_summary_mv();

  SELECT * INTO v_out FROM public.serial_numbers_public WHERE id = v_updated.id;
  RETURN v_out;
END;
$$;

CREATE OR REPLACE FUNCTION public.release_serial(
  p_serial_id uuid,
  p_document_id uuid DEFAULT NULL,
  p_reason text DEFAULT 'Reservation released'
)
RETURNS public.serial_numbers_public
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_serial public.serial_numbers%ROWTYPE;
  v_updated public.serial_numbers%ROWTYPE;
  v_out public.serial_numbers_public;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Active staff authentication required.';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'warehouse_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_serial
  FROM public.serial_numbers
  WHERE id = p_serial_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;

  IF v_serial.status <> 'reserved' THEN
    RAISE EXCEPTION 'INSUFFICIENT_RESERVED_STOCK: Serial % is not currently reserved', v_serial.serial_no;
  END IF;

  IF p_document_id IS NOT NULL AND v_serial.reserved_doc_id IS DISTINCT FROM p_document_id THEN
    IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
      RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
    END IF;
  END IF;

  UPDATE public.serial_numbers
  SET status = 'in_stock',
      reserved_doc_id = NULL,
      reserved_expires_at = NULL,
      updated_at = now()
  WHERE id = v_serial.id
    AND status = 'reserved'
  RETURNING * INTO v_updated;

  INSERT INTO public.stock_movements (
    product_id, warehouse_id, serial_id, movement_type, quantity_delta,
    reason, reference_code, document_id, performed_by_uid
  )
  VALUES (
    v_updated.product_id, v_updated.warehouse_id, v_updated.id, 'release', -1,
    COALESCE(NULLIF(pg_catalog.btrim(p_reason), ''), 'Reservation released'),
    COALESCE(v_serial.reserved_doc_id::text, ''),
    COALESCE(p_document_id, v_serial.reserved_doc_id), v_uid
  );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SERIAL_RELEASED', 'serial_number', v_updated.id::text,
    pg_catalog.format('Released serial %s: %s', v_updated.serial_no, COALESCE(p_reason, 'Released')),
    pg_catalog.jsonb_build_object('serial_no', v_updated.serial_no)
  );

  PERFORM public.refresh_stock_summary_mv();

  SELECT * INTO v_out FROM public.serial_numbers_public WHERE id = v_updated.id;
  RETURN v_out;
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. Extend Product Registration + Settings & Product Warranty Config RPCs
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.register_product_and_opening_stock(
  text, text, text, text, text, text, numeric, text, text, numeric, numeric,
  integer, boolean, text, text, integer, text[]
);

CREATE OR REPLACE FUNCTION public.register_product_and_opening_stock(
  p_equipment_type text,
  p_name text,
  p_brand text,
  p_model_number text,
  p_category text,
  p_specifications text DEFAULT '',
  p_power_kva numeric DEFAULT 0,
  p_fuel_type text DEFAULT 'Diesel',
  p_manufacturer text DEFAULT '',
  p_purchase_cost_etb numeric DEFAULT 0,
  p_selling_price_etb numeric DEFAULT 0,
  p_min_stock_level integer DEFAULT 1,
  p_is_serialized boolean DEFAULT true,
  p_warehouse_ref text DEFAULT 'Kaliti Main Hub',
  p_image_url text DEFAULT '',
  p_opening_qty integer DEFAULT 0,
  p_serial_numbers text[] DEFAULT '{}'::text[],
  p_default_warranty_months integer DEFAULT 12,
  p_service_interval_months integer DEFAULT NULL,
  p_service_interval_hours integer DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_wh_id uuid;
  v_product_id uuid;
  v_serial_text text;
  v_serial_id uuid;
  v_clean_serials text[];
  v_w_months integer := GREATEST(0, COALESCE(p_default_warranty_months, 12));
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Active staff authentication required.';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Role % cannot register equipment models.', v_role;
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED: Two-factor authentication required.';
  END IF;

  IF p_opening_qty < 0 THEN
    RAISE EXCEPTION 'INVALID_QUANTITY: Opening quantity cannot be negative.';
  END IF;

  v_wh_id := public._resolve_warehouse_id(p_warehouse_ref);
  IF v_wh_id IS NULL THEN
    RAISE EXCEPTION 'WAREHOUSE_NOT_FOUND';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  INSERT INTO public.products (
    equipment_type, name, brand, model_number, category, specifications,
    power_kva, fuel_type, manufacturer, purchase_cost_etb, landed_cost_etb,
    selling_price_etb, min_stock_level, is_serialized, default_warehouse_id,
    image_url, default_warranty_months, service_interval_months,
    service_interval_hours, created_by_uid
  )
  VALUES (
    COALESCE(NULLIF(pg_catalog.btrim(p_equipment_type), ''), 'Generator'),
    pg_catalog.btrim(p_name),
    pg_catalog.btrim(p_brand),
    pg_catalog.upper(pg_catalog.btrim(p_model_number)),
    pg_catalog.btrim(p_category),
    COALESCE(p_specifications, ''),
    GREATEST(0, COALESCE(p_power_kva, 0)),
    COALESCE(NULLIF(pg_catalog.btrim(p_fuel_type), ''), 'Diesel'),
    COALESCE(pg_catalog.btrim(p_manufacturer), ''),
    GREATEST(0, COALESCE(p_purchase_cost_etb, 0)),
    GREATEST(0, COALESCE(p_purchase_cost_etb, 0)),
    GREATEST(0, COALESCE(p_selling_price_etb, 0)),
    GREATEST(0, COALESCE(p_min_stock_level, 0)),
    COALESCE(p_is_serialized, true),
    v_wh_id,
    COALESCE(p_image_url, ''),
    v_w_months,
    CASE WHEN p_service_interval_months IS NOT NULL AND p_service_interval_months > 0 THEN p_service_interval_months ELSE NULL END,
    CASE WHEN p_service_interval_hours IS NOT NULL AND p_service_interval_hours > 0 THEN p_service_interval_hours ELSE NULL END,
    v_uid
  )
  RETURNING id INTO v_product_id;

  IF p_opening_qty > 0 THEN
    IF COALESCE(p_is_serialized, true) THEN
      SELECT ARRAY(
        SELECT DISTINCT pg_catalog.upper(pg_catalog.btrim(x))
        FROM pg_catalog.unnest(COALESCE(p_serial_numbers, '{}'::text[])) AS x
        WHERE pg_catalog.btrim(x) <> ''
      ) INTO v_clean_serials;

      IF COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) <> p_opening_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH: Serial count must match opening quantity %.', p_opening_qty;
      END IF;

      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        INSERT INTO public.serial_numbers (
          serial_no, product_id, warehouse_id, status, purchase_cost_etb,
          warranty_months, notes, created_by_uid
        )
        VALUES (
          v_serial_text, v_product_id, v_wh_id, 'in_stock',
          GREATEST(0, COALESCE(p_purchase_cost_etb, 0)), v_w_months, 'Opening stock intake', v_uid
        )
        RETURNING id INTO v_serial_id;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, performed_by_uid
        )
        VALUES (
          v_product_id, v_wh_id, v_serial_id, 'receive', 1,
          'Initial equipment registration intake', 'OPENING-STOCK', v_uid
        );
      END LOOP;
    ELSE
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, performed_by_uid
      )
      VALUES (
        v_product_id, v_wh_id, 'receive', p_opening_qty,
        'Initial equipment registration intake', 'OPENING-STOCK', v_uid
      );
    END IF;
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'PRODUCT_REGISTERED', 'product', v_product_id::text,
    pg_catalog.format('Registered %s (%s) with opening qty %s', pg_catalog.btrim(p_name), pg_catalog.upper(pg_catalog.btrim(p_model_number)), p_opening_qty),
    pg_catalog.jsonb_build_object('model_number', pg_catalog.upper(pg_catalog.btrim(p_model_number)), 'opening_qty', p_opening_qty, 'default_warranty_months', v_w_months)
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN v_product_id;
END;
$$;

REVOKE ALL ON FUNCTION public.register_product_and_opening_stock(
  text, text, text, text, text, text, numeric, text, text, numeric, numeric,
  integer, boolean, text, text, integer, text[], integer, integer, integer
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.register_product_and_opening_stock(
  text, text, text, text, text, text, numeric, text, text, numeric, numeric,
  integer, boolean, text, text, integer, text[], integer, integer, integer
) TO authenticated;

CREATE OR REPLACE FUNCTION public.update_phase4_warranty_settings_server(
  p_warranty_start_mode text DEFAULT NULL,
  p_warranty_replacement_mode text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  IF p_warranty_start_mode IS NOT NULL AND p_warranty_start_mode NOT IN ('sale', 'delivery') THEN
    RAISE EXCEPTION 'INVALID_WARRANTY_START_MODE';
  END IF;
  IF p_warranty_replacement_mode IS NOT NULL AND p_warranty_replacement_mode NOT IN ('carry_over', 'restart') THEN
    RAISE EXCEPTION 'INVALID_WARRANTY_REPLACEMENT_MODE';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  UPDATE public.settings
  SET warranty_start_mode = COALESCE(p_warranty_start_mode, warranty_start_mode),
      warranty_replacement_mode = COALESCE(p_warranty_replacement_mode, warranty_replacement_mode),
      updated_by_uid = v_uid,
      updated_at = now()
  RETURNING * INTO v_settings;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'WARRANTY_SETTINGS_UPDATED', 'settings', v_settings.id::text,
    pg_catalog.format('Warranty mode: start=%s, replacement=%s', v_settings.warranty_start_mode, v_settings.warranty_replacement_mode),
    pg_catalog.jsonb_build_object(
      'warranty_start_mode', v_settings.warranty_start_mode,
      'warranty_replacement_mode', v_settings.warranty_replacement_mode
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'warranty_start_mode', v_settings.warranty_start_mode,
    'warranty_replacement_mode', v_settings.warranty_replacement_mode
  );
END;
$$;

REVOKE ALL ON FUNCTION public.update_phase4_warranty_settings_server(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_phase4_warranty_settings_server(text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.update_product_warranty_service_config(
  p_product_id uuid,
  p_default_warranty_months integer,
  p_service_interval_months integer DEFAULT NULL,
  p_service_interval_hours integer DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  UPDATE public.products
  SET default_warranty_months = GREATEST(0, COALESCE(p_default_warranty_months, 12)),
      service_interval_months = CASE WHEN p_service_interval_months IS NOT NULL AND p_service_interval_months > 0 THEN p_service_interval_months ELSE NULL END,
      service_interval_hours = CASE WHEN p_service_interval_hours IS NOT NULL AND p_service_interval_hours > 0 THEN p_service_interval_hours ELSE NULL END,
      updated_at = now()
  WHERE id = p_product_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
  END IF;

  RETURN p_product_id;
END;
$$;

REVOKE ALL ON FUNCTION public.update_product_warranty_service_config(uuid, integer, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_product_warranty_service_config(uuid, integer, integer, integer) TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. Update save_sale_draft, finalize_invoice & issue_credit_note for Phase 4
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.save_sale_draft(
  p_doc_type text,
  p_customer_id uuid,
  p_items jsonb,
  p_apply_tax boolean DEFAULT true,
  p_discount_percent numeric DEFAULT 0,
  p_sold_by_uid uuid DEFAULT NULL,
  p_branch_code text DEFAULT 'HQ',
  p_notes text DEFAULT '',
  p_reserve_serials boolean DEFAULT false,
  p_draft_id uuid DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_seller_uid uuid;
  v_sale_id uuid;
  v_draft_token uuid;
  v_existing public.sales%ROWTYPE;
  v_idem_key text := NULLIF(pg_catalog.btrim(COALESCE(p_idempotency_key, '')), '');
  v_discount numeric(5,2) := LEAST(100, GREATEST(0, ROUND(COALESCE(p_discount_percent, 0), 2)));
  v_tax_rate numeric(5,2);
  v_subtotal numeric(14,2) := 0;
  v_discounted_sub numeric(14,2) := 0;
  v_tax_amount numeric(14,2) := 0;
  v_total numeric(14,2) := 0;
  v_expires_at timestamptz := NULL;
  v_approved_by uuid := NULL;
  v_item jsonb;
  v_prod public.products%ROWTYPE;
  v_qty integer;
  v_unit_price numeric(14,2);
  v_line_total numeric(14,2);
  v_line_warranty integer;
  v_wh_id uuid;
  v_serials text[];
  v_sn text;
  v_sn_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  IF p_draft_id IS NULL AND v_idem_key IS NOT NULL THEN
    SELECT * INTO v_existing
    FROM public.sales
    WHERE registered_by_uid = v_uid
      AND client_idempotency_key = v_idem_key
    LIMIT 1;

    IF FOUND THEN
      RETURN pg_catalog.jsonb_build_object(
        'id', v_existing.id,
        'draft_token', v_existing.draft_token,
        'status', v_existing.status,
        'subtotal_etb', v_existing.subtotal_etb,
        'discount_percent', v_existing.discount_percent,
        'tax_amount_etb', v_existing.tax_amount_etb,
        'total_amount_etb', v_existing.total_amount_etb,
        'expires_at', v_existing.expires_at,
        'idempotent_replay', true
      );
    END IF;
  END IF;

  IF p_doc_type NOT IN ('Invoice', 'Quotation') THEN
    RAISE EXCEPTION 'INVALID_DOC_TYPE';
  END IF;

  IF pg_catalog.jsonb_typeof(p_items) <> 'array' OR pg_catalog.jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'ITEMS_REQUIRED';
  END IF;

  PERFORM 1 FROM public.customers WHERE id = p_customer_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_NOT_FOUND';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  v_tax_rate := CASE WHEN COALESCE(p_apply_tax, true) THEN COALESCE(v_settings.vat_rate_percent, 15.00) ELSE 0 END;

  v_seller_uid := CASE
    WHEN v_role IN ('super_admin', 'general_manager', 'sales_manager') AND p_sold_by_uid IS NOT NULL
      THEN p_sold_by_uid
    ELSE v_uid
  END;

  IF v_discount > COALESCE(v_settings.max_unapproved_discount_percent, 5.00) THEN
    IF v_role IN ('super_admin', 'general_manager', 'sales_manager') THEN
      v_approved_by := v_uid;
    END IF;
  END IF;

  IF p_doc_type = 'Quotation' THEN
    v_expires_at := now() + pg_catalog.make_interval(hours => GREATEST(1, COALESCE(v_settings.quote_expiry_hours, 48)));
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);

  IF p_draft_id IS NOT NULL THEN
    SELECT id, draft_token INTO v_sale_id, v_draft_token
    FROM public.sales
    WHERE id = p_draft_id AND status = 'draft'
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'DRAFT_NOT_FOUND_OR_FINALIZED';
    END IF;
    DELETE FROM public.sale_lines WHERE sale_id = v_sale_id;
  ELSE
    v_sale_id := pg_catalog.gen_random_uuid();
    v_draft_token := pg_catalog.gen_random_uuid();
    INSERT INTO public.sales (
      id, draft_token, document_number, doc_type, status, customer_id,
      branch_code, sold_by_uid, registered_by_uid, expires_at, notes,
      client_idempotency_key
    )
    VALUES (
      v_sale_id, v_draft_token, NULL, p_doc_type, 'draft', p_customer_id,
      COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(p_branch_code)), ''), 'HQ'),
      v_seller_uid, v_uid, v_expires_at, COALESCE(pg_catalog.btrim(p_notes), ''),
      v_idem_key
    );
  END IF;

  FOR v_item IN SELECT * FROM pg_catalog.jsonb_array_elements(p_items)
  LOOP
    SELECT * INTO v_prod FROM public.products WHERE id = (v_item ->> 'productId')::uuid;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
    END IF;

    v_qty := GREATEST(1, COALESCE((v_item ->> 'quantity')::integer, 1));
    v_unit_price := GREATEST(0, ROUND(COALESCE((v_item ->> 'unitPriceEtb')::numeric, v_prod.selling_price_etb), 2));
    v_line_total := ROUND(v_qty * v_unit_price, 2);
    v_subtotal := ROUND(v_subtotal + v_line_total, 2);
    v_line_warranty := CASE
      WHEN NULLIF(pg_catalog.btrim(COALESCE(v_item ->> 'warrantyMonths', '')), '') IS NOT NULL
        THEN GREATEST(0, (v_item ->> 'warrantyMonths')::integer)
      ELSE v_prod.default_warranty_months
    END;

    v_wh_id := CASE
      WHEN NULLIF(pg_catalog.btrim(COALESCE(v_item ->> 'warehouseId', '')), '') IS NOT NULL
        THEN public._resolve_warehouse_id(v_item ->> 'warehouseId')
      ELSE COALESCE(v_prod.default_warehouse_id, public._resolve_warehouse_id('Kaliti Main Hub'))
    END;

    SELECT ARRAY(
      SELECT DISTINCT pg_catalog.upper(pg_catalog.btrim(x))
      FROM pg_catalog.jsonb_array_elements_text(COALESCE(v_item -> 'serialNumbers', '[]'::jsonb)) AS x
      WHERE pg_catalog.btrim(x) <> ''
    ) INTO v_serials;

    INSERT INTO public.sale_lines (
      sale_id, product_id, warehouse_id, quantity, unit_price_etb,
      unit_cost_etb, serial_numbers, warranty_months, line_total_etb
    )
    VALUES (
      v_sale_id, v_prod.id, v_wh_id, v_qty, v_unit_price,
      COALESCE(NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb),
      pg_catalog.to_jsonb(COALESCE(v_serials, '{}'::text[])),
      v_line_warranty,
      v_line_total
    );

    IF COALESCE(p_reserve_serials, false) AND v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_serials, 1) <> v_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_sn IN ARRAY v_serials
      LOOP
        SELECT id INTO v_sn_id FROM public.serial_numbers WHERE serial_no = v_sn AND product_id = v_prod.id;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND';
        END IF;
        PERFORM public.reserve_serial(v_sn_id, v_sale_id, NULL);
      END LOOP;
    END IF;
  END LOOP;

  v_discounted_sub := ROUND(v_subtotal * (1 - v_discount / 100.0), 2);
  v_tax_amount := ROUND(v_discounted_sub * (v_tax_rate / 100.0), 2);
  v_total := ROUND(v_discounted_sub + v_tax_amount, 2);

  UPDATE public.sales
  SET doc_type = p_doc_type,
      customer_id = p_customer_id,
      branch_code = COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(p_branch_code)), ''), 'HQ'),
      subtotal_etb = v_subtotal,
      discount_percent = v_discount,
      discount_approved_by = v_approved_by,
      tax_rate_percent = v_tax_rate,
      tax_amount_etb = v_tax_amount,
      total_amount_etb = v_total,
      sold_by_uid = v_seller_uid,
      expires_at = v_expires_at,
      notes = COALESCE(pg_catalog.btrim(p_notes), ''),
      updated_at = now()
  WHERE id = v_sale_id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SALE_DRAFT_SAVED', 'sale', v_sale_id::text,
    pg_catalog.format('Saved %s draft %s (ETB %s)', p_doc_type, v_draft_token, v_total),
    pg_catalog.jsonb_build_object('draft_token', v_draft_token, 'discount_percent', v_discount, 'idempotency_key', v_idem_key)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_sale_id,
    'draft_token', v_draft_token,
    'status', 'draft',
    'subtotal_etb', v_subtotal,
    'discount_percent', v_discount,
    'tax_amount_etb', v_tax_amount,
    'total_amount_etb', v_total,
    'expires_at', v_expires_at,
    'idempotent_replay', false
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.finalize_invoice(
  p_draft_id uuid,
  p_initial_paid_etb numeric DEFAULT 0,
  p_payment_account text DEFAULT 'Bank',
  p_payment_method text DEFAULT 'Bank Transfer',
  p_reference text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_customer public.customers%ROWTYPE;
  v_existing_ar numeric(14,2) := 0;
  v_paid numeric(14,2) := 0;
  v_new_ar numeric(14,2) := 0;
  v_inv_number text;
  v_je_number text;
  v_je_id uuid;
  v_line record;
  v_prod public.products%ROWTYPE;
  v_wh_id uuid;
  v_sn text;
  v_serial public.serial_numbers%ROWTYPE;
  v_serial_count integer;
  v_available integer;
  v_net_revenue numeric(14,2);
  v_total_cogs numeric(14,2) := 0;
  v_unit_cost numeric(14,2);
  v_account text := CASE WHEN p_payment_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := COALESCE(NULLIF(pg_catalog.btrim(p_payment_method), ''), 'Bank Transfer');
  v_w_mode text;
  v_w_months integer;
  v_next_svc_date date;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  v_w_mode := COALESCE(v_settings.warranty_start_mode, 'sale');

  IF v_settings.period_lock_before IS NOT NULL AND CURRENT_DATE <= v_settings.period_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: Accounting period through % is locked.', v_settings.period_lock_before;
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_sale
  FROM public.sales
  WHERE id = p_draft_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SALE_NOT_FOUND';
  END IF;

  IF v_sale.status <> 'draft' THEN
    RAISE EXCEPTION 'ALREADY_FINALIZED: Sale % is already %', COALESCE(v_sale.document_number, v_sale.id::text), v_sale.status;
  END IF;

  IF v_role = 'salesperson' AND v_sale.sold_by_uid <> v_uid AND v_sale.registered_by_uid <> v_uid THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Salesperson can only finalize own drafts.';
  END IF;

  IF v_sale.discount_percent > COALESCE(v_settings.max_unapproved_discount_percent, 5.00)
     AND v_sale.discount_approved_by IS NULL THEN
    IF v_role IN ('super_admin', 'general_manager', 'sales_manager') THEN
      v_sale.discount_approved_by := v_uid;
    ELSE
      RAISE EXCEPTION 'DISCOUNT_APPROVAL_REQUIRED: Discount % exceeds limit (%). Manager approval required.',
        v_sale.discount_percent, COALESCE(v_settings.max_unapproved_discount_percent, 5.00);
    END IF;
  END IF;

  PERFORM public.expire_stale_reservations();

  SELECT * INTO v_customer
  FROM public.customers
  WHERE id = v_sale.customer_id
  FOR UPDATE;

  v_paid := LEAST(v_sale.total_amount_etb, GREATEST(0, ROUND(COALESCE(p_initial_paid_etb, 0), 2)));
  v_new_ar := ROUND(v_sale.total_amount_etb - v_paid, 2);

  IF v_customer.credit_limit_etb > 0 AND v_new_ar > 0 THEN
    SELECT COALESCE(SUM(GREATEST(0, total_amount_etb - paid_amount_etb)), 0)::numeric(14,2)
    INTO v_existing_ar
    FROM public.sales
    WHERE customer_id = v_customer.id
      AND doc_type = 'Invoice'
      AND status = 'finalized';

    IF (v_existing_ar + v_new_ar) > v_customer.credit_limit_etb THEN
      RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: Customer balance (ETB %) + invoice due (ETB %) exceeds credit limit (ETB %).',
        v_existing_ar, v_new_ar, v_customer.credit_limit_etb;
    END IF;
  END IF;

  v_inv_number := public._next_gapless_doc_number(
    v_settings.company_id,
    v_sale.branch_code,
    'Invoice',
    EXTRACT(YEAR FROM now())::integer
  );

  FOR v_line IN
    SELECT *
    FROM public.sale_lines
    WHERE sale_id = v_sale.id
    ORDER BY id ASC
  LOOP
    SELECT * INTO v_prod
    FROM public.products
    WHERE id = v_line.product_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
    END IF;

    v_unit_cost := COALESCE(NULLIF(v_line.unit_cost_etb, 0), NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb, 0);
    v_total_cogs := ROUND(v_total_cogs + (v_line.quantity * v_unit_cost), 2);
    v_w_months := GREATEST(0, COALESCE(v_line.warranty_months, v_prod.default_warranty_months, 12));
    v_next_svc_date := CASE
      WHEN v_prod.service_interval_months IS NOT NULL AND v_prod.service_interval_months > 0
        THEN (CURRENT_DATE + pg_catalog.make_interval(months => v_prod.service_interval_months))::date
      ELSE NULL
    END;

    IF v_prod.is_serialized THEN
      v_serial_count := COALESCE(pg_catalog.jsonb_array_length(v_line.serial_numbers), 0);
      IF v_serial_count <> v_line.quantity THEN
        RAISE EXCEPTION 'COUNT_MISMATCH: Line for % requires % serial numbers (got %).', v_prod.model_number, v_line.quantity, v_serial_count;
      END IF;

      FOR v_sn IN
        SELECT pg_catalog.upper(pg_catalog.btrim(value))
        FROM pg_catalog.jsonb_array_elements_text(v_line.serial_numbers)
      LOOP
        SELECT * INTO v_serial
        FROM public.serial_numbers
        WHERE serial_no = v_sn AND product_id = v_prod.id
        FOR UPDATE;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND: Serial % not found for %.', v_sn, v_prod.model_number;
        END IF;

        IF v_serial.status = 'reserved' AND v_serial.reserved_doc_id IS DISTINCT FROM v_sale.id THEN
          RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
        END IF;

        IF v_serial.status NOT IN ('in_stock', 'reserved') THEN
          RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE: Serial % has status %.', v_sn, v_serial.status;
        END IF;

        IF v_serial.status = 'reserved' THEN
          INSERT INTO public.stock_movements (
            product_id, warehouse_id, serial_id, movement_type, quantity_delta,
            reason, reference_code, document_id, performed_by_uid
          )
          VALUES (
            v_prod.id, v_serial.warehouse_id, v_serial.id, 'release', -1,
            pg_catalog.format('Converted reservation to invoice %s', v_inv_number),
            v_inv_number, v_sale.id, v_uid
          );
        END IF;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_serial.warehouse_id, v_serial.id, 'sale', -1,
          pg_catalog.format('Sold on invoice %s to %s', v_inv_number, v_customer.name),
          v_inv_number, v_sale.id, v_uid
        );

        UPDATE public.serial_numbers
        SET status = 'sold',
            reserved_doc_id = NULL,
            reserved_expires_at = NULL,
            sold_sale_id = v_sale.id,
            warranty_months = v_w_months,
            warranty_starts_at = CASE WHEN v_w_mode = 'sale' THEN now() ELSE NULL END,
            next_service_date = COALESCE(next_service_date, v_next_svc_date),
            updated_at = now()
        WHERE id = v_serial.id;

        INSERT INTO public.warranties (
          serial_id, product_id, sale_id, customer_id, delivery_note_id,
          start_mode, warranty_months, start_date, expiry_date, status,
          void_reason, voided_by_uid, voided_at, created_by_uid
        )
        VALUES (
          v_serial.id,
          v_prod.id,
          v_sale.id,
          v_customer.id,
          NULL,
          v_w_mode,
          v_w_months,
          CASE WHEN v_w_mode = 'sale' THEN CURRENT_DATE ELSE NULL END,
          CASE
            WHEN v_w_mode = 'sale' THEN (CURRENT_DATE + pg_catalog.make_interval(months => v_w_months))::date
            ELSE NULL
          END,
          CASE
            WHEN v_w_mode = 'delivery' THEN 'pending_delivery'
            WHEN v_w_months = 0 THEN 'expired'
            ELSE 'active'
          END,
          '',
          NULL,
          NULL,
          v_uid
        )
        ON CONFLICT (serial_id) DO UPDATE
          SET product_id = EXCLUDED.product_id,
              sale_id = EXCLUDED.sale_id,
              customer_id = EXCLUDED.customer_id,
              delivery_note_id = NULL,
              start_mode = EXCLUDED.start_mode,
              warranty_months = EXCLUDED.warranty_months,
              start_date = EXCLUDED.start_date,
              expiry_date = EXCLUDED.expiry_date,
              status = EXCLUDED.status,
              void_reason = '',
              voided_by_uid = NULL,
              voided_at = NULL,
              updated_at = now();
      END LOOP;
    ELSE
      v_wh_id := COALESCE(v_line.warehouse_id, v_prod.default_warehouse_id);
      SELECT COALESCE(available, 0) INTO v_available
      FROM public.stock_balance_by_warehouse
      WHERE product_id = v_prod.id AND warehouse_id = v_wh_id;

      IF COALESCE(v_available, 0) < v_line.quantity THEN
        SELECT warehouse_id, available
        INTO v_wh_id, v_available
        FROM public.stock_balance_by_warehouse
        WHERE product_id = v_prod.id AND available >= v_line.quantity
        ORDER BY available DESC
        LIMIT 1;
      END IF;

      IF v_wh_id IS NULL OR COALESCE(v_available, 0) < v_line.quantity THEN
        RAISE EXCEPTION 'INSUFFICIENT_AVAILABLE_STOCK: Insufficient available stock for %.', v_prod.model_number;
      END IF;

      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_wh_id, 'sale', -v_line.quantity,
        pg_catalog.format('Sold on invoice %s to %s', v_inv_number, v_customer.name),
        v_inv_number, v_sale.id, v_uid
      );
    END IF;
  END LOOP;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  UPDATE public.sales
  SET doc_type = 'Invoice',
      document_number = v_inv_number,
      status = 'finalized',
      paid_amount_etb = v_paid,
      payment_account = CASE WHEN v_paid > 0 THEN v_account ELSE NULL END,
      discount_approved_by = v_sale.discount_approved_by,
      finalized_at = now(),
      updated_at = now()
  WHERE id = v_sale.id;

  IF v_paid > 0 THEN
    INSERT INTO public.payments (
      direction, sale_id, amount_etb, payment_method, account, reference_code, recorded_by_uid
    )
    VALUES (
      'inbound', v_sale.id, v_paid, v_method, v_account,
      COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_inv_number), v_uid
    );

    INSERT INTO public.cash_bank_ledger (
      account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
    )
    VALUES (
      v_account, 'Inflow', 'Sale Payment', v_sale.id,
      COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_inv_number),
      pg_catalog.format('Invoice %s initial collection (%s)', v_inv_number, v_customer.name),
      v_paid, v_uid
    );
  END IF;

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id,
    v_sale.branch_code,
    'Journal',
    EXTRACT(YEAR FROM now())::integer
  );
  v_net_revenue := ROUND(v_sale.total_amount_etb - v_sale.tax_amount_etb, 2);

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'invoice_finalization', v_sale.id, CURRENT_DATE,
    pg_catalog.format('Invoice %s finalized for %s', v_inv_number, v_customer.name),
    v_uid
  )
  RETURNING id INTO v_je_id;

  IF v_paid > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      v_paid, 0
    );
  END IF;

  IF v_new_ar > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '1200', 'Accounts Receivable', v_new_ar, 0);
  END IF;

  IF v_net_revenue > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '4000', 'Equipment Sales Revenue', 0, v_net_revenue);
  END IF;

  IF v_sale.tax_amount_etb > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '2200', 'VAT Output Payable', 0, v_sale.tax_amount_etb);
  END IF;

  IF v_total_cogs > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES
      (v_je_id, '5000', 'Cost of Goods Sold', v_total_cogs, 0),
      (v_je_id, '1400', 'Inventory Asset', 0, v_total_cogs);
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'INVOICE_FINALIZED', 'sale', v_sale.id::text,
    pg_catalog.format('Finalized invoice %s for %s (Total ETB %s, Paid ETB %s)', v_inv_number, v_customer.name, v_sale.total_amount_etb, v_paid),
    pg_catalog.jsonb_build_object(
      'document_number', v_inv_number,
      'journal_entry', v_je_number,
      'total_amount_etb', v_sale.total_amount_etb,
      'paid_amount_etb', v_paid,
      'cogs_etb', v_total_cogs,
      'warranty_start_mode', v_w_mode
    )
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN pg_catalog.jsonb_build_object(
    'id', v_sale.id,
    'document_number', v_inv_number,
    'journal_entry_number', v_je_number,
    'status', 'finalized',
    'total_amount_etb', v_sale.total_amount_etb,
    'paid_amount_etb', v_paid,
    'warranty_start_mode', v_w_mode
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.issue_credit_note(
  p_sale_id uuid,
  p_reason text,
  p_refund_account text DEFAULT 'Bank',
  p_restock boolean DEFAULT true
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_cn_id uuid;
  v_cn_number text;
  v_je_number text;
  v_je_id uuid;
  v_clean_reason text := pg_catalog.btrim(COALESCE(p_reason, ''));
  v_account text := CASE WHEN p_refund_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_line record;
  v_prod public.products%ROWTYPE;
  v_sn text;
  v_serial public.serial_numbers%ROWTYPE;
  v_wh_id uuid;
  v_net_rev numeric(14,2);
  v_ar_reversal numeric(14,2);
  v_total_cogs numeric(14,2) := 0;
  v_unit_cost numeric(14,2);
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'accountant') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  IF v_clean_reason = '' THEN
    RAISE EXCEPTION 'REASON_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  IF v_settings.period_lock_before IS NOT NULL AND CURRENT_DATE <= v_settings.period_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED';
  END IF;

  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id FOR UPDATE;
  IF NOT FOUND OR v_sale.doc_type <> 'Invoice' THEN
    RAISE EXCEPTION 'INVOICE_NOT_FOUND';
  END IF;

  IF v_sale.status = 'credited' THEN
    RAISE EXCEPTION 'INVOICE_ALREADY_CREDITED';
  END IF;
  IF v_sale.status <> 'finalized' THEN
    RAISE EXCEPTION 'INVOICE_NOT_FINALIZED';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  v_cn_number := public._next_gapless_doc_number(
    v_settings.company_id, v_sale.branch_code, 'CreditNote', EXTRACT(YEAR FROM now())::integer
  );

  INSERT INTO public.credit_notes (
    credit_note_number, original_sale_id, customer_id, branch_code,
    subtotal_etb, tax_amount_etb, total_amount_etb, refund_amount_etb,
    refund_account, restocked, reason, issued_by_uid
  )
  VALUES (
    v_cn_number, v_sale.id, v_sale.customer_id, v_sale.branch_code,
    ROUND(v_sale.total_amount_etb - v_sale.tax_amount_etb, 2),
    v_sale.tax_amount_etb,
    v_sale.total_amount_etb,
    v_sale.paid_amount_etb,
    CASE WHEN v_sale.paid_amount_etb > 0 THEN v_account ELSE NULL END,
    COALESCE(p_restock, true),
    v_clean_reason,
    v_uid
  )
  RETURNING id INTO v_cn_id;

  FOR v_line IN
    SELECT * FROM public.sale_lines WHERE sale_id = v_sale.id ORDER BY id ASC
  LOOP
    SELECT * INTO v_prod FROM public.products WHERE id = v_line.product_id FOR UPDATE;
    v_unit_cost := COALESCE(NULLIF(v_line.unit_cost_etb, 0), NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb, 0);
    v_total_cogs := ROUND(v_total_cogs + (v_line.quantity * v_unit_cost), 2);
    v_wh_id := COALESCE(v_line.warehouse_id, v_prod.default_warehouse_id, public._resolve_warehouse_id('Kaliti Main Hub'));

    INSERT INTO public.credit_note_lines (
      credit_note_id, product_id, warehouse_id, quantity, unit_price_etb,
      unit_cost_etb, serial_numbers, line_total_etb
    )
    VALUES (
      v_cn_id, v_line.product_id, v_wh_id, v_line.quantity, v_line.unit_price_etb,
      v_unit_cost, v_line.serial_numbers, v_line.line_total_etb
    );

    IF COALESCE(p_restock, true) THEN
      IF v_prod.is_serialized THEN
        FOR v_sn IN SELECT pg_catalog.upper(pg_catalog.btrim(value)) FROM pg_catalog.jsonb_array_elements_text(v_line.serial_numbers)
        LOOP
          SELECT * INTO v_serial
          FROM public.serial_numbers
          WHERE serial_no = v_sn AND product_id = v_prod.id
          FOR UPDATE;

          IF FOUND AND v_serial.status = 'sold' THEN
            UPDATE public.serial_numbers
            SET status = 'returned',
                sold_sale_id = NULL,
                warranty_starts_at = NULL,
                notes = pg_catalog.format('Returned on Credit Note %s: %s', v_cn_number, v_clean_reason),
                updated_at = now()
            WHERE id = v_serial.id;

            INSERT INTO public.stock_movements (
              product_id, warehouse_id, serial_id, movement_type, quantity_delta,
              reason, reference_code, document_id, performed_by_uid
            )
            VALUES (
              v_prod.id, v_serial.warehouse_id, v_serial.id, 'return', 1,
              pg_catalog.format('Credit Note %s for %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
              v_cn_number, v_cn_id, v_uid
            );
          END IF;
        END LOOP;
      ELSE
        INSERT INTO public.stock_movements (
          product_id, warehouse_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_wh_id, 'return', v_line.quantity,
          pg_catalog.format('Credit Note %s for %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
          v_cn_number, v_cn_id, v_uid
        );
      END IF;
    END IF;
  END LOOP;

  -- Void ALL warranties tied to this credited invoice (even if not restocked)
  UPDATE public.warranties
  SET status = 'void',
      void_reason = pg_catalog.format('Voided by Credit Note %s: %s', v_cn_number, v_clean_reason),
      voided_by_uid = v_uid,
      voided_at = now(),
      updated_at = now()
  WHERE sale_id = v_sale.id
    AND status <> 'void';

  IF v_sale.paid_amount_etb > 0 THEN
    INSERT INTO public.payments (
      direction, sale_id, amount_etb, payment_method, account, reference_code, recorded_by_uid
    )
    VALUES (
      'outbound', v_sale.id, v_sale.paid_amount_etb,
      CASE WHEN v_account = 'Cash' THEN 'Cash' ELSE 'Bank Transfer' END,
      v_account, v_cn_number, v_uid
    );

    INSERT INTO public.cash_bank_ledger (
      account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
    )
    VALUES (
      v_account, 'Outflow', 'Sale Payment', v_cn_id, v_cn_number,
      pg_catalog.format('Credit note refund %s for invoice %s', v_cn_number, v_sale.document_number),
      v_sale.paid_amount_etb, v_uid
    );
  END IF;

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, v_sale.branch_code, 'Journal', EXTRACT(YEAR FROM now())::integer
  );
  v_net_rev := ROUND(v_sale.total_amount_etb - v_sale.tax_amount_etb, 2);
  v_ar_reversal := ROUND(v_sale.total_amount_etb - v_sale.paid_amount_etb, 2);

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'credit_note', v_cn_id, CURRENT_DATE,
    pg_catalog.format('Credit Note %s reversing Invoice %s', v_cn_number, v_sale.document_number),
    v_uid
  )
  RETURNING id INTO v_je_id;

  IF v_net_rev > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '4100', 'Sales Returns & Allowances', v_net_rev, 0);
  END IF;

  IF v_sale.tax_amount_etb > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '2200', 'VAT Output Payable', v_sale.tax_amount_etb, 0);
  END IF;

  IF v_sale.paid_amount_etb > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      0, v_sale.paid_amount_etb
    );
  END IF;

  IF v_ar_reversal > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '1200', 'Accounts Receivable', 0, v_ar_reversal);
  END IF;

  IF COALESCE(p_restock, true) AND v_total_cogs > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES
      (v_je_id, '1400', 'Inventory Asset', v_total_cogs, 0),
      (v_je_id, '5000', 'Cost of Goods Sold', 0, v_total_cogs);
  END IF;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  PERFORM pg_catalog.set_config('app.allow_credit_note_transition', 'true', true);
  UPDATE public.sales
  SET status = 'credited',
      updated_at = now()
  WHERE id = v_sale.id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'CREDIT_NOTE_ISSUED', 'credit_note', v_cn_id::text,
    pg_catalog.format('Issued Credit Note %s against Invoice %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
    pg_catalog.jsonb_build_object(
      'credit_note_number', v_cn_number,
      'original_invoice', v_sale.document_number,
      'total_amount_etb', v_sale.total_amount_etb,
      'restocked', COALESCE(p_restock, true)
    )
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN pg_catalog.jsonb_build_object(
    'id', v_cn_id,
    'credit_note_number', v_cn_number,
    'original_sale_id', v_sale.id,
    'journal_entry_number', v_je_number,
    'total_amount_etb', v_sale.total_amount_etb
  );
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. Delivery Notes / Gate Passes RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_delivery_note_server(
  p_sale_id uuid,
  p_items jsonb,
  p_warehouse_ref text DEFAULT NULL,
  p_vehicle_plate text DEFAULT '',
  p_driver_name text DEFAULT '',
  p_delivery_address text DEFAULT '',
  p_remarks text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_cust public.customers%ROWTYPE;
  v_wh_id uuid;
  v_dn_id uuid := pg_catalog.gen_random_uuid();
  v_dn_number text;
  v_item jsonb;
  v_line public.sale_lines%ROWTYPE;
  v_prod public.products%ROWTYPE;
  v_req_qty integer;
  v_already_qty integer;
  v_sn text;
  v_serial public.serial_numbers%ROWTYPE;
  v_serials text[];
  v_total_units integer := 0;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'warehouse_employee') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Role % cannot issue delivery notes.', v_role;
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  IF pg_catalog.jsonb_typeof(p_items) <> 'array' OR pg_catalog.jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'DELIVERY_ITEMS_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id FOR SHARE;
  IF NOT FOUND OR v_sale.doc_type <> 'Invoice' OR v_sale.status <> 'finalized' THEN
    RAISE EXCEPTION 'INVOICE_NOT_FOUND_OR_NOT_FINALIZED';
  END IF;

  SELECT * INTO v_cust FROM public.customers WHERE id = v_sale.customer_id;

  v_wh_id := CASE
    WHEN NULLIF(pg_catalog.btrim(COALESCE(p_warehouse_ref, '')), '') IS NOT NULL
      THEN public._resolve_warehouse_id(p_warehouse_ref)
    ELSE public._resolve_warehouse_id('Kaliti Main Hub')
  END;

  v_dn_number := public._next_gapless_doc_number(
    v_settings.company_id,
    v_sale.branch_code,
    'DeliveryNote',
    EXTRACT(YEAR FROM now())::integer
  );

  INSERT INTO public.delivery_notes (
    id, dn_number, sale_id, customer_id, warehouse_id, branch_code, status,
    vehicle_plate, driver_name, delivery_address, delivery_note_remarks, prepared_by_uid
  )
  VALUES (
    v_dn_id,
    v_dn_number,
    v_sale.id,
    v_sale.customer_id,
    v_wh_id,
    v_sale.branch_code,
    'prepared',
    pg_catalog.btrim(COALESCE(p_vehicle_plate, '')),
    pg_catalog.btrim(COALESCE(p_driver_name, '')),
    COALESCE(NULLIF(pg_catalog.btrim(p_delivery_address), ''), v_cust.address, ''),
    pg_catalog.btrim(COALESCE(p_remarks, '')),
    v_uid
  );

  FOR v_item IN SELECT * FROM pg_catalog.jsonb_array_elements(p_items)
  LOOP
    SELECT * INTO v_line
    FROM public.sale_lines
    WHERE id = (v_item ->> 'saleLineId')::uuid
      AND sale_id = v_sale.id
    FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'SALE_LINE_NOT_FOUND';
    END IF;

    SELECT * INTO v_prod FROM public.products WHERE id = v_line.product_id;

    SELECT COALESCE(SUM(dni.quantity), 0)::integer
    INTO v_already_qty
    FROM public.delivery_note_items dni
    JOIN public.delivery_notes dn ON dn.id = dni.delivery_note_id
    WHERE dni.sale_line_id = v_line.id
      AND dn.status <> 'cancelled'
      AND dni.is_active = true;

    IF v_prod.is_serialized THEN
      SELECT ARRAY(
        SELECT DISTINCT pg_catalog.upper(pg_catalog.btrim(x))
        FROM pg_catalog.jsonb_array_elements_text(COALESCE(v_item -> 'serialNumbers', '[]'::jsonb)) AS x
        WHERE pg_catalog.btrim(x) <> ''
      ) INTO v_serials;

      v_req_qty := COALESCE(pg_catalog.array_length(v_serials, 1), 0);
      IF v_req_qty <= 0 THEN
        RAISE EXCEPTION 'SERIALS_REQUIRED_FOR_DELIVERY';
      END IF;

      IF (v_already_qty + v_req_qty) > v_line.quantity THEN
        RAISE EXCEPTION 'DELIVERY_QTY_EXCEEDS_INVOICE: Already delivered/scheduled % + % > invoice qty %.', v_already_qty, v_req_qty, v_line.quantity;
      END IF;

      FOREACH v_sn IN ARRAY v_serials
      LOOP
        IF NOT EXISTS (
          SELECT 1 FROM pg_catalog.jsonb_array_elements_text(v_line.serial_numbers) elem
          WHERE pg_catalog.upper(pg_catalog.btrim(elem)) = v_sn
        ) THEN
          RAISE EXCEPTION 'SERIAL_NOT_ON_INVOICE: Serial % is not on this invoice line.', v_sn;
        END IF;

        SELECT * INTO v_serial
        FROM public.serial_numbers
        WHERE serial_no = v_sn AND product_id = v_prod.id
        FOR UPDATE;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND';
        END IF;

        BEGIN
          INSERT INTO public.delivery_note_items (
            delivery_note_id, sale_line_id, product_id, serial_id, serial_no, quantity, is_active
          )
          VALUES (
            v_dn_id, v_line.id, v_prod.id, v_serial.id, v_serial.serial_no, 1, true
          );
        EXCEPTION
          WHEN unique_violation THEN
            RAISE EXCEPTION 'SERIAL_ALREADY_ON_ACTIVE_DELIVERY_NOTE: Serial % is already assigned to another active delivery note.', v_sn;
        END;

        v_total_units := v_total_units + 1;
      END LOOP;
    ELSE
      v_req_qty := GREATEST(1, COALESCE((v_item ->> 'quantity')::integer, 0));
      IF (v_already_qty + v_req_qty) > v_line.quantity THEN
        RAISE EXCEPTION 'DELIVERY_QTY_EXCEEDS_INVOICE: Already delivered/scheduled % + % > invoice qty %.', v_already_qty, v_req_qty, v_line.quantity;
      END IF;

      INSERT INTO public.delivery_note_items (
        delivery_note_id, sale_line_id, product_id, serial_id, serial_no, quantity, is_active
      )
      VALUES (
        v_dn_id, v_line.id, v_prod.id, NULL, '', v_req_qty, true
      );

      v_total_units := v_total_units + v_req_qty;
    END IF;
  END LOOP;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'DELIVERY_NOTE_CREATED', 'delivery_note', v_dn_id::text,
    pg_catalog.format('Prepared Delivery Note %s for Invoice %s (%s units)', v_dn_number, v_sale.document_number, v_total_units),
    pg_catalog.jsonb_build_object('dn_number', v_dn_number, 'invoice_number', v_sale.document_number, 'units', v_total_units)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_dn_id,
    'dn_number', v_dn_number,
    'status', 'prepared',
    'units', v_total_units
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_delivery_note_server(uuid, jsonb, text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_delivery_note_server(uuid, jsonb, text, text, text, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.dispatch_delivery_note_server(
  p_dn_id uuid,
  p_vehicle_plate text DEFAULT NULL,
  p_driver_name text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_dn public.delivery_notes%ROWTYPE;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'warehouse_employee') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  SELECT * INTO v_dn FROM public.delivery_notes WHERE id = p_dn_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_NOTE_NOT_FOUND';
  END IF;
  IF v_dn.status <> 'prepared' THEN
    RAISE EXCEPTION 'INVALID_DELIVERY_STATUS: Only prepared notes can be dispatched.';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  UPDATE public.delivery_notes
  SET status = 'dispatched',
      dispatched_at = now(),
      vehicle_plate = COALESCE(NULLIF(pg_catalog.btrim(p_vehicle_plate), ''), vehicle_plate),
      driver_name = COALESCE(NULLIF(pg_catalog.btrim(p_driver_name), ''), driver_name),
      updated_at = now()
  WHERE id = v_dn.id
  RETURNING * INTO v_dn;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'DELIVERY_NOTE_DISPATCHED', 'delivery_note', v_dn.id::text,
    pg_catalog.format('Dispatched Delivery Note %s (Vehicle %s, Driver %s)', v_dn.dn_number, v_dn.vehicle_plate, v_dn.driver_name),
    pg_catalog.jsonb_build_object('dn_number', v_dn.dn_number, 'dispatched_at', v_dn.dispatched_at)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_dn.id,
    'dn_number', v_dn.dn_number,
    'status', v_dn.status,
    'dispatched_at', v_dn.dispatched_at
  );
END;
$$;

REVOKE ALL ON FUNCTION public.dispatch_delivery_note_server(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.dispatch_delivery_note_server(uuid, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.confirm_delivery_note_server(
  p_dn_id uuid,
  p_receiver_name text,
  p_receiver_phone text DEFAULT '',
  p_remarks text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_dn public.delivery_notes%ROWTYPE;
  v_clean_receiver text := pg_catalog.btrim(COALESCE(p_receiver_name, ''));
  v_clean_phone text := pg_catalog.btrim(COALESCE(p_receiver_phone, ''));
  v_phone_enc bytea := NULL;
  v_item record;
  v_activated_warranties integer := 0;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'warehouse_employee') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  IF pg_catalog.length(v_clean_receiver) < 2 THEN
    RAISE EXCEPTION 'RECEIVER_NAME_REQUIRED: Typed receiver full name is required to confirm delivery.';
  END IF;

  SELECT * INTO v_dn FROM public.delivery_notes WHERE id = p_dn_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_NOTE_NOT_FOUND';
  END IF;
  IF v_dn.status NOT IN ('prepared', 'dispatched') THEN
    RAISE EXCEPTION 'INVALID_DELIVERY_STATUS: Delivery note % is already %.', v_dn.dn_number, v_dn.status;
  END IF;

  BEGIN
    IF v_clean_phone <> '' THEN
      v_phone_enc := public.encrypt_pii(v_clean_phone);
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      v_phone_enc := NULL;
  END;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  UPDATE public.delivery_notes
  SET status = 'delivered',
      dispatched_at = COALESCE(dispatched_at, now()),
      delivered_at = now(),
      receiver_name = v_clean_receiver,
      receiver_phone_enc = v_phone_enc,
      receiver_phone_last4 = pg_catalog.right(pg_catalog.regexp_replace(v_clean_phone, '\D', '', 'g'), 4),
      delivery_note_remarks = CASE
        WHEN pg_catalog.btrim(COALESCE(p_remarks, '')) <> '' THEN pg_catalog.btrim(p_remarks)
        ELSE delivery_note_remarks
      END,
      confirmed_by_uid = v_uid,
      updated_at = now()
  WHERE id = v_dn.id
  RETURNING * INTO v_dn;

  -- Activate warranties configured for start_mode = 'delivery' (and link delivery_note_id)
  FOR v_item IN
    SELECT serial_id FROM public.delivery_note_items
    WHERE delivery_note_id = v_dn.id AND serial_id IS NOT NULL AND is_active = true
  LOOP
    UPDATE public.warranties w
    SET delivery_note_id = v_dn.id,
        start_date = CASE
          WHEN w.start_mode = 'delivery' AND w.start_date IS NULL THEN CURRENT_DATE
          ELSE w.start_date
        END,
        expiry_date = CASE
          WHEN w.start_mode = 'delivery' AND w.start_date IS NULL
            THEN (CURRENT_DATE + pg_catalog.make_interval(months => w.warranty_months))::date
          ELSE w.expiry_date
        END,
        status = CASE
          WHEN w.start_mode = 'delivery' AND w.status = 'pending_delivery' THEN
            CASE WHEN w.warranty_months = 0 THEN 'expired' ELSE 'active' END
          ELSE w.status
        END,
        updated_at = now()
    WHERE w.serial_id = v_item.serial_id
      AND w.status <> 'void';

    IF FOUND THEN
      UPDATE public.serial_numbers sn
      SET warranty_starts_at = COALESCE(sn.warranty_starts_at, now()),
          updated_at = now()
      WHERE sn.id = v_item.serial_id;

      v_activated_warranties := v_activated_warranties + 1;
    END IF;
  END LOOP;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'DELIVERY_CONFIRMED', 'delivery_note', v_dn.id::text,
    pg_catalog.format('Confirmed Delivery Note %s received by %s', v_dn.dn_number, v_clean_receiver),
    pg_catalog.jsonb_build_object(
      'dn_number', v_dn.dn_number,
      'receiver_name', v_clean_receiver,
      'warranties_linked', v_activated_warranties
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_dn.id,
    'dn_number', v_dn.dn_number,
    'status', v_dn.status,
    'delivered_at', v_dn.delivered_at,
    'receiver_name', v_dn.receiver_name,
    'warranties_linked', v_activated_warranties
  );
END;
$$;

REVOKE ALL ON FUNCTION public.confirm_delivery_note_server(uuid, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.confirm_delivery_note_server(uuid, text, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.cancel_delivery_note_server(
  p_dn_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_dn public.delivery_notes%ROWTYPE;
  v_clean_reason text := pg_catalog.btrim(COALESCE(p_reason, ''));
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_clean_reason = '' THEN
    RAISE EXCEPTION 'REASON_REQUIRED';
  END IF;

  SELECT * INTO v_dn FROM public.delivery_notes WHERE id = p_dn_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'DELIVERY_NOTE_NOT_FOUND';
  END IF;

  IF v_dn.status = 'cancelled' THEN
    RAISE EXCEPTION 'ALREADY_CANCELLED';
  END IF;

  IF v_dn.status = 'delivered' THEN
    IF v_role <> 'super_admin' THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only super_admin may cancel a confirmed delivery note.';
    END IF;
    IF NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
  ELSE
    IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  PERFORM pg_catalog.set_config('app.trusted_dn_cancel_rpc', 'true', true);
  PERFORM public._issue_internal_rpc_guard('dn_cancel', 'app.trusted_dn_cancel_nonce');

  UPDATE public.delivery_notes
  SET status = 'cancelled',
      cancelled_reason = v_clean_reason,
      cancelled_by_uid = v_uid,
      cancelled_at = now(),
      updated_at = now()
  WHERE id = v_dn.id
  RETURNING * INTO v_dn;

  UPDATE public.delivery_note_items
  SET is_active = false
  WHERE delivery_note_id = v_dn.id AND is_active = true;

  PERFORM public._clear_internal_rpc_guard('dn_cancel', 'app.trusted_dn_cancel_nonce');

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'DELIVERY_NOTE_CANCELLED', 'delivery_note', v_dn.id::text,
    pg_catalog.format('Cancelled Delivery Note %s: %s', v_dn.dn_number, v_clean_reason),
    pg_catalog.jsonb_build_object('dn_number', v_dn.dn_number, 'reason', v_clean_reason)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_dn.id,
    'dn_number', v_dn.dn_number,
    'status', 'cancelled'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_delivery_note_server(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_delivery_note_server(uuid, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. Warranty Claim & Replacement Linkage RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_warranty_claim_server(
  p_serial_id uuid,
  p_issue_description text,
  p_claim_cost_etb numeric DEFAULT 0,
  p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_serial public.serial_numbers%ROWTYPE;
  v_warranty public.warranties%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_existing public.warranty_claims%ROWTYPE;
  v_idem_key text := NULLIF(pg_catalog.btrim(COALESCE(p_idempotency_key, '')), '');
  v_clean_desc text := pg_catalog.btrim(COALESCE(p_issue_description, ''));
  v_claim_id uuid := pg_catalog.gen_random_uuid();
  v_claim_number text;
  v_cost numeric(14,2) := 0;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'warehouse_manager', 'warehouse_employee') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  -- Idempotency replay check for offline queued claims
  IF v_idem_key IS NOT NULL THEN
    SELECT * INTO v_existing
    FROM public.warranty_claims
    WHERE reported_by_uid = v_uid
      AND client_idempotency_key = v_idem_key
    LIMIT 1;
    IF FOUND THEN
      RETURN pg_catalog.jsonb_build_object(
        'id', v_existing.id,
        'claim_number', v_existing.claim_number,
        'status', v_existing.status,
        'idempotent_replay', true
      );
    END IF;
  END IF;

  IF pg_catalog.length(v_clean_desc) < 3 THEN
    RAISE EXCEPTION 'ISSUE_DESCRIPTION_REQUIRED';
  END IF;

  SELECT * INTO v_serial FROM public.serial_numbers WHERE id = p_serial_id FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;

  SELECT * INTO v_warranty FROM public.warranties WHERE serial_id = v_serial.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'WARRANTY_NOT_FOUND: Serial % does not have a registered warranty.', v_serial.serial_no;
  END IF;

  IF v_role = 'salesperson' THEN
    SELECT * INTO v_sale FROM public.sales WHERE id = v_warranty.sale_id;
    IF NOT FOUND OR (v_sale.sold_by_uid <> v_uid AND v_sale.registered_by_uid <> v_uid) THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Salesperson can only log warranty claims for own sales.';
    END IF;
  END IF;

  IF v_warranty.status = 'void' THEN
    RAISE EXCEPTION 'WARRANTY_VOID: Warranty is void (%).', v_warranty.void_reason;
  END IF;
  IF v_warranty.status = 'pending_delivery' THEN
    RAISE EXCEPTION 'WARRANTY_NOT_STARTED: Warranty begins on delivery confirmation.';
  END IF;
  IF v_warranty.status = 'expired' OR (v_warranty.expiry_date IS NOT NULL AND v_warranty.expiry_date < CURRENT_DATE) THEN
    UPDATE public.warranties SET status = 'expired', updated_at = now() WHERE id = v_warranty.id;
    RAISE EXCEPTION 'WARRANTY_EXPIRED: Warranty expired on %.', v_warranty.expiry_date;
  END IF;

  IF v_role IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant') THEN
    v_cost := GREATEST(0, ROUND(COALESCE(p_claim_cost_etb, 0), 2));
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  v_claim_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'WarrantyClaim', EXTRACT(YEAR FROM now())::integer
  );

  INSERT INTO public.warranty_claims (
    id, claim_number, warranty_id, serial_id, customer_id, reported_by_uid,
    issue_description, status, claim_cost_etb, client_idempotency_key
  )
  VALUES (
    v_claim_id, v_claim_number, v_warranty.id, v_serial.id, v_warranty.customer_id,
    v_uid, v_clean_desc, 'open', v_cost, v_idem_key
  );

  IF v_warranty.status = 'active' THEN
    UPDATE public.warranties SET status = 'claimed', updated_at = now() WHERE id = v_warranty.id;
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'WARRANTY_CLAIM_CREATED', 'warranty_claim', v_claim_id::text,
    pg_catalog.format('Logged Warranty Claim %s for serial %s', v_claim_number, v_serial.serial_no),
    pg_catalog.jsonb_build_object('claim_number', v_claim_number, 'serial_no', v_serial.serial_no)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_claim_id,
    'claim_number', v_claim_number,
    'status', 'open',
    'idempotent_replay', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_warranty_claim_server(uuid, text, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_warranty_claim_server(uuid, text, numeric, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.decide_warranty_claim_server(
  p_claim_id uuid,
  p_decision text,
  p_decision_notes text DEFAULT '',
  p_claim_cost_etb numeric DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_claim public.warranty_claims%ROWTYPE;
  v_warranty public.warranties%ROWTYPE;
  v_open_cnt integer := 0;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only managers or super_admin can approve/reject warranty claims.';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  IF p_decision NOT IN ('under_review', 'approved', 'rejected') THEN
    RAISE EXCEPTION 'INVALID_CLAIM_DECISION';
  END IF;

  SELECT * INTO v_claim FROM public.warranty_claims WHERE id = p_claim_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CLAIM_NOT_FOUND';
  END IF;
  IF v_claim.status = 'resolved' THEN
    RAISE EXCEPTION 'CLAIM_ALREADY_RESOLVED';
  END IF;

  SELECT * INTO v_warranty FROM public.warranties WHERE id = v_claim.warranty_id FOR UPDATE;
  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  UPDATE public.warranty_claims
  SET status = p_decision,
      decision_notes = COALESCE(NULLIF(pg_catalog.btrim(p_decision_notes), ''), decision_notes),
      decided_by_uid = v_uid,
      decided_at = now(),
      claim_cost_etb = COALESCE(GREATEST(0, ROUND(p_claim_cost_etb, 2)), claim_cost_etb),
      updated_at = now()
  WHERE id = v_claim.id
  RETURNING * INTO v_claim;

  IF p_decision = 'rejected' THEN
    SELECT count(*)::integer INTO v_open_cnt
    FROM public.warranty_claims
    WHERE warranty_id = v_warranty.id
      AND id <> v_claim.id
      AND status IN ('open', 'under_review', 'approved');
    IF v_open_cnt = 0 AND v_warranty.status = 'claimed' THEN
      UPDATE public.warranties
      SET status = CASE
            WHEN expiry_date IS NOT NULL AND expiry_date < CURRENT_DATE THEN 'expired'
            ELSE 'active'
          END,
          updated_at = now()
      WHERE id = v_warranty.id;
    END IF;
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'WARRANTY_CLAIM_DECIDED', 'warranty_claim', v_claim.id::text,
    pg_catalog.format('Warranty Claim %s marked %s', v_claim.claim_number, p_decision),
    pg_catalog.jsonb_build_object('claim_number', v_claim.claim_number, 'decision', p_decision)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_claim.id,
    'claim_number', v_claim.claim_number,
    'status', v_claim.status
  );
END;
$$;

REVOKE ALL ON FUNCTION public.decide_warranty_claim_server(uuid, text, text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decide_warranty_claim_server(uuid, text, text, numeric) TO authenticated;

CREATE OR REPLACE FUNCTION public.resolve_warranty_claim_server(
  p_claim_id uuid,
  p_resolution_type text,
  p_resolution_notes text DEFAULT '',
  p_replacement_serial_id uuid DEFAULT NULL,
  p_claim_cost_etb numeric DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_claim public.warranty_claims%ROWTYPE;
  v_warranty public.warranties%ROWTYPE;
  v_old_serial public.serial_numbers%ROWTYPE;
  v_new_serial public.serial_numbers%ROWTYPE;
  v_new_prod public.products%ROWTYPE;
  v_rep_mode text;
  v_rep_months integer;
  v_rep_start date;
  v_rep_expiry date;
  v_rep_status text;
  v_new_warranty_id uuid := NULL;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only managers or super_admin can resolve warranty claims.';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  IF p_resolution_type NOT IN ('repaired', 'replaced', 'other') THEN
    RAISE EXCEPTION 'INVALID_RESOLUTION_TYPE';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  v_rep_mode := COALESCE(v_settings.warranty_replacement_mode, 'carry_over');

  SELECT * INTO v_claim FROM public.warranty_claims WHERE id = p_claim_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CLAIM_NOT_FOUND';
  END IF;
  IF v_claim.status IN ('resolved', 'rejected') THEN
    RAISE EXCEPTION 'CLAIM_CLOSED: Claim is already %.', v_claim.status;
  END IF;

  SELECT * INTO v_warranty FROM public.warranties WHERE id = v_claim.warranty_id FOR UPDATE;
  SELECT * INTO v_old_serial FROM public.serial_numbers WHERE id = v_claim.serial_id FOR UPDATE;
  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  IF p_resolution_type = 'replaced' THEN
    IF p_replacement_serial_id IS NULL OR p_replacement_serial_id = v_old_serial.id THEN
      RAISE EXCEPTION 'REPLACEMENT_SERIAL_REQUIRED';
    END IF;

    SELECT * INTO v_new_serial FROM public.serial_numbers WHERE id = p_replacement_serial_id FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'REPLACEMENT_SERIAL_NOT_FOUND';
    END IF;
    IF v_new_serial.status <> 'in_stock' THEN
      RAISE EXCEPTION 'REPLACEMENT_SERIAL_NOT_IN_STOCK: Replacement serial % has status %.', v_new_serial.serial_no, v_new_serial.status;
    END IF;

    SELECT * INTO v_new_prod FROM public.products WHERE id = v_new_serial.product_id;

    -- Issue replacement serial out of warehouse ledger & link to original customer/sale
    INSERT INTO public.stock_movements (
      product_id, warehouse_id, serial_id, movement_type, quantity_delta,
      reason, reference_code, document_id, performed_by_uid
    )
    VALUES (
      v_new_serial.product_id, v_new_serial.warehouse_id, v_new_serial.id, 'sale', -1,
      pg_catalog.format('Warranty replacement under claim %s (replaced %s)', v_claim.claim_number, v_old_serial.serial_no),
      v_claim.claim_number, v_claim.id, v_uid
    );

    -- Old defective unit marked damaged
    UPDATE public.serial_numbers
    SET status = 'damaged',
        notes = pg_catalog.format('Damaged & replaced by %s under Warranty Claim %s', v_new_serial.serial_no, v_claim.claim_number),
        updated_at = now()
    WHERE id = v_old_serial.id;

    -- Carry over remaining warranty OR restart per settings
    IF v_rep_mode = 'restart' THEN
      v_rep_months := COALESCE(v_new_prod.default_warranty_months, v_warranty.warranty_months, 12);
      v_rep_start := CURRENT_DATE;
      v_rep_expiry := (CURRENT_DATE + pg_catalog.make_interval(months => v_rep_months))::date;
      v_rep_status := CASE WHEN v_rep_months = 0 THEN 'expired' ELSE 'active' END;
    ELSE
      v_rep_months := v_warranty.warranty_months;
      v_rep_start := COALESCE(v_warranty.start_date, CURRENT_DATE);
      v_rep_expiry := COALESCE(v_warranty.expiry_date, (CURRENT_DATE + pg_catalog.make_interval(months => v_rep_months))::date);
      v_rep_status := CASE WHEN v_rep_expiry < CURRENT_DATE THEN 'expired' ELSE 'active' END;
    END IF;

    UPDATE public.serial_numbers
    SET status = 'sold',
        sold_sale_id = v_warranty.sale_id,
        warranty_starts_at = COALESCE(v_rep_start::timestamptz, now()),
        warranty_months = v_rep_months,
        notes = pg_catalog.format('Warranty replacement for %s (Claim %s)', v_old_serial.serial_no, v_claim.claim_number),
        updated_at = now()
    WHERE id = v_new_serial.id;

    v_new_warranty_id := pg_catalog.gen_random_uuid();
    INSERT INTO public.warranties (
      id, serial_id, product_id, sale_id, customer_id, delivery_note_id,
      start_mode, warranty_months, start_date, expiry_date, status,
      replaced_from_warranty_id, created_by_uid
    )
    VALUES (
      v_new_warranty_id, v_new_serial.id, v_new_serial.product_id, v_warranty.sale_id,
      v_warranty.customer_id, v_warranty.delivery_note_id, v_warranty.start_mode,
      v_rep_months, v_rep_start, v_rep_expiry, v_rep_status,
      v_warranty.id, v_uid
    );

    -- Void old unit warranty now that coverage transferred to replacement serial
    UPDATE public.warranties
    SET status = 'void',
        void_reason = pg_catalog.format('Replaced by serial %s under claim %s', v_new_serial.serial_no, v_claim.claim_number),
        voided_by_uid = v_uid,
        voided_at = now(),
        updated_at = now()
    WHERE id = v_warranty.id;

    PERFORM public.refresh_stock_summary_mv();
  ELSE
    -- Repaired/other: restore warranty back to active if valid
    UPDATE public.warranties
    SET status = CASE
          WHEN expiry_date IS NOT NULL AND expiry_date < CURRENT_DATE THEN 'expired'
          ELSE 'active'
        END,
        updated_at = now()
    WHERE id = v_warranty.id;
  END IF;

  UPDATE public.warranty_claims
  SET status = 'resolved',
      resolution_type = p_resolution_type,
      resolution_notes = pg_catalog.btrim(COALESCE(p_resolution_notes, '')),
      replacement_serial_id = p_replacement_serial_id,
      claim_cost_etb = COALESCE(GREATEST(0, ROUND(p_claim_cost_etb, 2)), claim_cost_etb),
      decided_by_uid = COALESCE(decided_by_uid, v_uid),
      decided_at = COALESCE(decided_at, now()),
      resolved_by_uid = v_uid,
      resolved_at = now(),
      updated_at = now()
  WHERE id = v_claim.id
  RETURNING * INTO v_claim;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'WARRANTY_CLAIM_RESOLVED', 'warranty_claim', v_claim.id::text,
    pg_catalog.format('Resolved Warranty Claim %s (%s) on %s', v_claim.claim_number, p_resolution_type, v_old_serial.serial_no),
    pg_catalog.jsonb_build_object(
      'claim_number', v_claim.claim_number,
      'resolution_type', p_resolution_type,
      'replacement_serial_id', p_replacement_serial_id,
      'new_warranty_id', v_new_warranty_id
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_claim.id,
    'claim_number', v_claim.claim_number,
    'status', v_claim.status,
    'resolution_type', v_claim.resolution_type,
    'replacement_warranty_id', v_new_warranty_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.resolve_warranty_claim_server(uuid, text, text, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.resolve_warranty_claim_server(uuid, text, text, uuid, numeric) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. Service & Spare Parts History RPC (Stock Movements + Maintenance + Draft Inv)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.record_service_server(
  p_serial_id uuid,
  p_service_type text,
  p_service_date date DEFAULT CURRENT_DATE,
  p_running_hours integer DEFAULT NULL,
  p_technician_uid uuid DEFAULT NULL,
  p_technician_name text DEFAULT '',
  p_work_description text DEFAULT '',
  p_spare_parts jsonb DEFAULT '[]'::jsonb,
  p_labor_cost_etb numeric DEFAULT 0,
  p_is_warranty_covered boolean DEFAULT false,
  p_warranty_claim_id uuid DEFAULT NULL,
  p_charge_amount_etb numeric DEFAULT 0,
  p_create_invoice_draft boolean DEFAULT false,
  p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_serial public.serial_numbers%ROWTYPE;
  v_prod public.products%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_existing public.service_records%ROWTYPE;
  v_idem_key text := NULLIF(pg_catalog.btrim(COALESCE(p_idempotency_key, '')), '');
  v_clean_work text := pg_catalog.btrim(COALESCE(p_work_description, ''));
  v_srv_id uuid := pg_catalog.gen_random_uuid();
  v_srv_number text;
  v_svc_date date := COALESCE(p_service_date, CURRENT_DATE);
  v_next_svc_date date;
  v_tech_name text := pg_catalog.btrim(COALESCE(p_technician_name, ''));
  v_part jsonb;
  v_part_prod public.products%ROWTYPE;
  v_part_qty integer;
  v_part_wh uuid;
  v_part_avail integer;
  v_unit_cost numeric(14,2);
  v_parts_cost_etb numeric(14,2) := 0;
  v_labor_cost numeric(14,2) := 0;
  v_sanitized_parts jsonb := '[]'::jsonb;
  v_draft_sale_id uuid := NULL;
  v_draft_token uuid := NULL;
  v_vat_rate numeric(5,2);
  v_charge numeric(14,2) := GREATEST(0, ROUND(COALESCE(p_charge_amount_etb, 0), 2));
  v_tax numeric(14,2) := 0;
  v_total numeric(14,2) := 0;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'warehouse_employee', 'salesperson') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  IF v_idem_key IS NOT NULL THEN
    SELECT * INTO v_existing
    FROM public.service_records
    WHERE recorded_by_uid = v_uid
      AND client_idempotency_key = v_idem_key
    LIMIT 1;
    IF FOUND THEN
      RETURN pg_catalog.jsonb_build_object(
        'id', v_existing.id,
        'service_number', v_existing.service_number,
        'next_service_date', v_existing.next_service_date,
        'linked_sale_id', v_existing.linked_sale_id,
        'idempotent_replay', true
      );
    END IF;
  END IF;

  IF p_service_type NOT IN ('installation', 'scheduled_maintenance', 'repair', 'inspection') THEN
    RAISE EXCEPTION 'INVALID_SERVICE_TYPE';
  END IF;

  IF pg_catalog.length(v_clean_work) < 2 THEN
    RAISE EXCEPTION 'WORK_DESCRIPTION_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_serial FROM public.serial_numbers WHERE id = p_serial_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;

  SELECT * INTO v_prod FROM public.products WHERE id = v_serial.product_id;

  IF v_serial.sold_sale_id IS NOT NULL THEN
    SELECT * INTO v_sale FROM public.sales WHERE id = v_serial.sold_sale_id;
  END IF;

  IF v_role = 'salesperson' AND v_sale.id IS NOT NULL AND v_sale.sold_by_uid <> v_uid AND v_sale.registered_by_uid <> v_uid THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Salesperson can only record service on own customer units.';
  END IF;

  IF v_tech_name = '' AND p_technician_uid IS NOT NULL THEN
    SELECT display_name INTO v_tech_name FROM public.profiles WHERE id = p_technician_uid;
  END IF;
  IF v_tech_name = '' THEN
    SELECT display_name INTO v_tech_name FROM public.profiles WHERE id = v_uid;
  END IF;

  v_srv_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'ServiceRecord', EXTRACT(YEAR FROM now())::integer
  );

  -- Deduct non-serialized spare parts inside the same ACID transaction
  IF p_spare_parts IS NOT NULL AND pg_catalog.jsonb_typeof(p_spare_parts) = 'array' THEN
    FOR v_part IN SELECT * FROM pg_catalog.jsonb_array_elements(p_spare_parts)
    LOOP
      SELECT * INTO v_part_prod
      FROM public.products
      WHERE id = (v_part ->> 'productId')::uuid
      FOR UPDATE;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'SPARE_PART_NOT_FOUND';
      END IF;
      IF v_part_prod.is_serialized THEN
        RAISE EXCEPTION 'SPARE_PART_MUST_BE_NON_SERIALIZED';
      END IF;

      v_part_qty := GREATEST(1, COALESCE((v_part ->> 'quantity')::integer, 1));
      v_part_wh := CASE
        WHEN NULLIF(pg_catalog.btrim(COALESCE(v_part ->> 'warehouseId', '')), '') IS NOT NULL
          THEN public._resolve_warehouse_id(v_part ->> 'warehouseId')
        ELSE COALESCE(v_part_prod.default_warehouse_id, v_serial.warehouse_id)
      END;

      SELECT COALESCE(available, 0) INTO v_part_avail
      FROM public.stock_balance_by_warehouse
      WHERE product_id = v_part_prod.id AND warehouse_id = v_part_wh;

      IF COALESCE(v_part_avail, 0) < v_part_qty THEN
        RAISE EXCEPTION 'INSUFFICIENT_AVAILABLE_STOCK: Insufficient spare part % in warehouse (need %, available %).',
          v_part_prod.model_number, v_part_qty, COALESCE(v_part_avail, 0);
      END IF;

      INSERT INTO public.stock_movements (
        product_id, warehouse_id, serial_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_part_prod.id,
        v_part_wh,
        v_serial.id,
        'adjustment',
        -v_part_qty,
        pg_catalog.format('Spare part used on Service %s (%s)', v_srv_number, v_serial.serial_no),
        v_srv_number,
        v_srv_id,
        v_uid
      );

      v_unit_cost := COALESCE(NULLIF(v_part_prod.landed_cost_etb, 0), v_part_prod.purchase_cost_etb, 0);
      v_parts_cost_etb := ROUND(v_parts_cost_etb + (v_part_qty * v_unit_cost), 2);

      -- Never embed supplier/unit cost inside public spare_parts_used JSONB
      v_sanitized_parts := v_sanitized_parts || jsonb_build_array(jsonb_build_object(
        'productId', v_part_prod.id,
        'productName', v_part_prod.name,
        'modelNumber', v_part_prod.model_number,
        'warehouseId', v_part_wh,
        'quantity', v_part_qty
      ));
    END LOOP;
  END IF;

  IF v_role IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant') THEN
    v_labor_cost := GREATEST(0, ROUND(COALESCE(p_labor_cost_etb, 0), 2));
  END IF;

  v_next_svc_date := CASE
    WHEN v_prod.service_interval_months IS NOT NULL AND v_prod.service_interval_months > 0
      THEN (v_svc_date + pg_catalog.make_interval(months => v_prod.service_interval_months))::date
    ELSE NULL
  END;

  -- Optional chargeable draft invoice creation
  IF COALESCE(p_create_invoice_draft, false)
     AND NOT COALESCE(p_is_warranty_covered, false)
     AND v_charge > 0
     AND v_sale.customer_id IS NOT NULL THEN
    PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
    v_draft_sale_id := pg_catalog.gen_random_uuid();
    v_draft_token := pg_catalog.gen_random_uuid();
    v_vat_rate := COALESCE(v_settings.vat_rate_percent, 15.00);
    v_tax := ROUND(v_charge * (v_vat_rate / 100.0), 2);
    v_total := ROUND(v_charge + v_tax, 2);

    INSERT INTO public.sales (
      id, draft_token, document_number, doc_type, status, customer_id, branch_code,
      subtotal_etb, discount_percent, tax_rate_percent, tax_amount_etb, total_amount_etb,
      sold_by_uid, registered_by_uid, notes
    )
    VALUES (
      v_draft_sale_id, v_draft_token, NULL, 'Invoice', 'draft', v_sale.customer_id,
      COALESCE(v_sale.branch_code, 'HQ'), v_charge, 0, v_vat_rate, v_tax, v_total,
      COALESCE(v_sale.sold_by_uid, v_uid), v_uid,
      pg_catalog.format('Chargeable Service %s for SN %s: %s', v_srv_number, v_serial.serial_no, v_clean_work)
    );

    INSERT INTO public.sale_lines (
      sale_id, product_id, warehouse_id, quantity, unit_price_etb,
      unit_cost_etb, serial_numbers, line_total_etb
    )
    VALUES (
      v_draft_sale_id,
      v_prod.id,
      v_serial.warehouse_id,
      1,
      v_charge,
      ROUND(v_parts_cost_etb + v_labor_cost, 2),
      '[]'::jsonb,
      v_charge
    );
  END IF;

  INSERT INTO public.service_records (
    id, service_number, serial_id, product_id, customer_id, service_type,
    service_date, running_hours, technician_uid, technician_name,
    work_description, spare_parts_used, parts_cost_etb, labor_cost_etb,
    is_warranty_covered, warranty_claim_id, charge_amount_etb, linked_sale_id,
    next_service_date, client_idempotency_key, recorded_by_uid
  )
  VALUES (
    v_srv_id, v_srv_number, v_serial.id, v_serial.product_id, v_sale.customer_id,
    p_service_type, v_svc_date, p_running_hours, p_technician_uid, v_tech_name,
    v_clean_work, v_sanitized_parts, v_parts_cost_etb, v_labor_cost,
    COALESCE(p_is_warranty_covered, false), p_warranty_claim_id,
    CASE WHEN COALESCE(p_is_warranty_covered, false) THEN 0 ELSE v_charge END,
    v_draft_sale_id, v_next_svc_date, v_idem_key, v_uid
  );

  UPDATE public.serial_numbers
  SET last_service_date = v_svc_date,
      next_service_date = COALESCE(v_next_svc_date, next_service_date),
      running_hours = GREATEST(running_hours, COALESCE(p_running_hours, running_hours)),
      updated_at = now()
  WHERE id = v_serial.id;

  IF pg_catalog.jsonb_array_length(v_sanitized_parts) > 0 THEN
    PERFORM public.refresh_stock_summary_mv();
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SERVICE_RECORDED', 'service_record', v_srv_id::text,
    pg_catalog.format('Recorded %s (%s) on %s by %s', p_service_type, v_srv_number, v_serial.serial_no, v_tech_name),
    pg_catalog.jsonb_build_object(
      'service_number', v_srv_number,
      'serial_no', v_serial.serial_no,
      'parts_count', pg_catalog.jsonb_array_length(v_sanitized_parts),
      'warranty_covered', COALESCE(p_is_warranty_covered, false),
      'linked_sale_id', v_draft_sale_id
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_srv_id,
    'service_number', v_srv_number,
    'next_service_date', v_next_svc_date,
    'linked_sale_id', v_draft_sale_id,
    'idempotent_replay', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_service_server(
  uuid, text, date, integer, uuid, text, text, jsonb, numeric, boolean, uuid, numeric, boolean, text
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_service_server(
  uuid, text, date, integer, uuid, text, text, jsonb, numeric, boolean, uuid, numeric, boolean, text
) TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. QR/Barcode Serial Lookup & Unified Timeline RPC (Strict Role Cost Filter)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.lookup_serial_by_code_server(p_serial_no text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_clean text := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_serial_no, '')));
  v_serial public.serial_numbers%ROWTYPE;
  v_prod public.products%ROWTYPE;
  v_wh_name text;
  v_sale public.sales%ROWTYPE;
  v_cust_name text;
  v_warranty jsonb;
  v_claims jsonb;
  v_services jsonb;
  v_deliveries jsonb;
  v_movements jsonb;
  v_can_see_costs boolean;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_clean = '' THEN
    RAISE EXCEPTION 'SERIAL_REQUIRED';
  END IF;

  v_can_see_costs := v_role NOT IN ('salesperson', 'warehouse_employee');

  SELECT * INTO v_serial
  FROM public.serial_numbers
  WHERE pg_catalog.upper(serial_no) = v_clean
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;

  IF v_serial.sold_sale_id IS NOT NULL THEN
    SELECT * INTO v_sale FROM public.sales WHERE id = v_serial.sold_sale_id;
    IF v_role = 'salesperson' AND v_sale.sold_by_uid <> v_uid AND v_sale.registered_by_uid <> v_uid THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Salesperson may only view customer history on own sales.';
    END IF;
    SELECT name INTO v_cust_name FROM public.customers WHERE id = v_sale.customer_id;
  END IF;

  SELECT * INTO v_prod FROM public.products WHERE id = v_serial.product_id;
  SELECT name INTO v_wh_name FROM public.warehouses WHERE id = v_serial.warehouse_id;

  SELECT to_jsonb(w) INTO v_warranty
  FROM public.warranties w
  WHERE w.serial_id = v_serial.id;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id', wc.id,
      'claim_number', wc.claim_number,
      'status', wc.status,
      'issue_description', wc.issue_description,
      'decision_notes', wc.decision_notes,
      'resolution_type', wc.resolution_type,
      'resolution_notes', wc.resolution_notes,
      'replacement_serial_id', wc.replacement_serial_id,
      'reported_at', wc.reported_at,
      'resolved_at', wc.resolved_at,
      'claim_cost_etb', CASE WHEN v_can_see_costs THEN wc.claim_cost_etb ELSE NULL END
    ) ORDER BY wc.reported_at DESC
  ), '[]'::jsonb)
  INTO v_claims
  FROM public.warranty_claims wc
  WHERE wc.serial_id = v_serial.id;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id', sr.id,
      'service_number', sr.service_number,
      'service_type', sr.service_type,
      'service_date', sr.service_date,
      'running_hours', sr.running_hours,
      'technician_name', sr.technician_name,
      'work_description', sr.work_description,
      'spare_parts_used', sr.spare_parts_used,
      'is_warranty_covered', sr.is_warranty_covered,
      'charge_amount_etb', sr.charge_amount_etb,
      'next_service_date', sr.next_service_date,
      'parts_cost_etb', CASE WHEN v_can_see_costs THEN sr.parts_cost_etb ELSE NULL END,
      'labor_cost_etb', CASE WHEN v_can_see_costs THEN sr.labor_cost_etb ELSE NULL END
    ) ORDER BY sr.service_date DESC, sr.created_at DESC
  ), '[]'::jsonb)
  INTO v_services
  FROM public.service_records sr
  WHERE sr.serial_id = v_serial.id;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id', dn.id,
      'dn_number', dn.dn_number,
      'status', dn.status,
      'driver_name', dn.driver_name,
      'vehicle_plate', dn.vehicle_plate,
      'delivery_address', dn.delivery_address,
      'dispatched_at', dn.dispatched_at,
      'delivered_at', dn.delivered_at,
      'receiver_name', dn.receiver_name,
      'receiver_phone_last4', dn.receiver_phone_last4,
      'created_at', dn.created_at
    ) ORDER BY dn.created_at DESC
  ), '[]'::jsonb)
  INTO v_deliveries
  FROM public.delivery_note_items dni
  JOIN public.delivery_notes dn ON dn.id = dni.delivery_note_id
  WHERE dni.serial_id = v_serial.id;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'id', sm.id,
      'movement_type', sm.movement_type,
      'quantity_delta', sm.quantity_delta,
      'reason', sm.reason,
      'reference_code', sm.reference_code,
      'created_at', sm.created_at
    ) ORDER BY sm.created_at DESC
  ), '[]'::jsonb)
  INTO v_movements
  FROM public.stock_movements sm
  WHERE sm.serial_id = v_serial.id;

  RETURN pg_catalog.jsonb_build_object(
    'serial', jsonb_build_object(
      'id', v_serial.id,
      'serial_no', v_serial.serial_no,
      'product_id', v_serial.product_id,
      'warehouse_id', v_serial.warehouse_id,
      'warehouse_name', v_wh_name,
      'status', v_serial.status,
      'sold_sale_id', v_serial.sold_sale_id,
      'sale_number', v_sale.document_number,
      'customer_name', v_cust_name,
      'last_service_date', v_serial.last_service_date,
      'next_service_date', v_serial.next_service_date,
      'running_hours', v_serial.running_hours,
      'purchase_cost_etb', CASE WHEN v_can_see_costs THEN v_serial.purchase_cost_etb ELSE NULL END
    ),
    'product', jsonb_build_object(
      'id', v_prod.id,
      'name', v_prod.name,
      'brand', v_prod.brand,
      'model_number', v_prod.model_number,
      'equipment_type', v_prod.equipment_type,
      'power_kva', v_prod.power_kva,
      'selling_price_etb', v_prod.selling_price_etb,
      'default_warranty_months', v_prod.default_warranty_months,
      'service_interval_months', v_prod.service_interval_months,
      'service_interval_hours', v_prod.service_interval_hours
    ),
    'warranty', v_warranty,
    'claims', v_claims,
    'services', v_services,
    'deliveries', v_deliveries,
    'movements', v_movements
  );
END;
$$;

REVOKE ALL ON FUNCTION public.lookup_serial_by_code_server(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.lookup_serial_by_code_server(text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 8. Expiring Warranties (30/60d) & Service-Due Alert Payload (Phase 6 Hook)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_warranty_expiry_alert_payload(
  p_days_ahead integer DEFAULT 60
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_days integer := GREATEST(1, LEAST(365, COALESCE(p_days_ahead, 60)));
  v_expiring jsonb;
  v_service_due jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() THEN
      RAISE EXCEPTION 'UNAUTHORIZED';
    END IF;
  END IF;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'warranty_id', w.id,
      'serial_id', sn.id,
      'serial_no', sn.serial_no,
      'product_name', p.name,
      'model_number', p.model_number,
      'customer_name', c.name,
      'expiry_date', w.expiry_date,
      'days_remaining', (w.expiry_date - CURRENT_DATE),
      'bucket', CASE WHEN (w.expiry_date - CURRENT_DATE) <= 30 THEN '30_days' ELSE '60_days' END,
      'status', w.status
    ) ORDER BY w.expiry_date ASC
  ), '[]'::jsonb)
  INTO v_expiring
  FROM public.warranties w
  JOIN public.serial_numbers sn ON sn.id = w.serial_id
  JOIN public.products p ON p.id = w.product_id
  JOIN public.customers c ON c.id = w.customer_id
  LEFT JOIN public.sales s ON s.id = w.sale_id
  WHERE w.status IN ('active', 'claimed')
    AND w.expiry_date IS NOT NULL
    AND w.expiry_date BETWEEN CURRENT_DATE AND (CURRENT_DATE + v_days)
    AND (
      v_uid IS NULL
      OR v_role <> 'salesperson'
      OR (s.sold_by_uid = v_uid OR s.registered_by_uid = v_uid)
    );

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'serial_id', sn.id,
      'serial_no', sn.serial_no,
      'product_name', p.name,
      'model_number', p.model_number,
      'customer_name', c.name,
      'next_service_date', sn.next_service_date,
      'running_hours', sn.running_hours,
      'days_until_due', (sn.next_service_date - CURRENT_DATE)
    ) ORDER BY sn.next_service_date ASC
  ), '[]'::jsonb)
  INTO v_service_due
  FROM public.serial_numbers sn
  JOIN public.products p ON p.id = sn.product_id
  LEFT JOIN public.sales s ON s.id = sn.sold_sale_id
  LEFT JOIN public.customers c ON c.id = s.customer_id
  WHERE sn.status = 'sold'
    AND sn.next_service_date IS NOT NULL
    AND sn.next_service_date <= (CURRENT_DATE + 30)
    AND (
      v_uid IS NULL
      OR v_role <> 'salesperson'
      OR (s.sold_by_uid = v_uid OR s.registered_by_uid = v_uid)
    );

  RETURN pg_catalog.jsonb_build_object(
    'generated_at', now(),
    'days_ahead', v_days,
    'expiring_warranties', v_expiring,
    'service_due_units', v_service_due
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_warranty_expiry_alert_payload(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_warranty_expiry_alert_payload(integer) TO authenticated;

-- ----------------------------------------------------------------------------
-- 9. Update Backup Export, Restore, Counts Validation & Safe Cleanup for Phase 4
--    (Includes all 5 Phase 4 tables & preserves _internal_rpc_guard nonce)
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
  v_counts := pg_catalog.jsonb_build_object(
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
    'expenses_total_etb', COALESCE((SELECT ROUND(SUM(amount_etb), 2) FROM public.expenses), 0),
    'service_charges_etb', COALESCE((SELECT ROUND(SUM(charge_amount_etb), 2) FROM public.service_records), 0),
    'warranty_claim_cost_etb', COALESCE((SELECT ROUND(SUM(claim_cost_etb), 2) FROM public.warranty_claims), 0),
    'stock_on_hand_units', COALESCE((SELECT SUM(CASE WHEN movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return') THEN quantity_delta ELSE 0 END) FROM public.stock_movements), 0)
  );

  RETURN pg_catalog.jsonb_build_object('counts', v_counts, 'totals_etb', v_totals);
END;
$$;

REVOKE ALL ON FUNCTION public._collect_erp_counts_and_totals() FROM PUBLIC, anon, authenticated;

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
          'default_currency', default_currency, 'quote_expiry_hours', quote_expiry_hours,
          'max_unapproved_discount_percent', max_unapproved_discount_percent,
          'period_lock_before', period_lock_before,
          'warranty_start_mode', warranty_start_mode,
          'warranty_replacement_mode', warranty_replacement_mode,
          'backup_public_key_pem', backup_public_key_pem
        )) FROM public.settings
      ), '[]'::jsonb),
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
      'journal_entries', COALESCE((SELECT jsonb_agg(to_jsonb(je)) FROM public.journal_entries je), '[]'::jsonb),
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
      'Generated full encrypted ERP backup snapshot (Phases 1-4)',
      v_summary -> 'counts'
    );
  END IF;

  RETURN v_payload;
END;
$$;

REVOKE ALL ON FUNCTION public.export_full_erp_backup_payload() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.export_full_erp_backup_payload() TO authenticated;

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
            warranty_start_mode = COALESCE(NULLIF(v_rec ->> 'warranty_start_mode', ''), warranty_start_mode),
            warranty_replacement_mode = COALESCE(NULLIF(v_rec ->> 'warranty_replacement_mode', ''), warranty_replacement_mode),
            backup_public_key_pem = COALESCE(NULLIF(backup_public_key_pem, ''), COALESCE(v_rec ->> 'backup_public_key_pem', '')),
            updated_by_uid = COALESCE(v_actor_uid, updated_by_uid);
      ELSIF v_target_company_id IS NOT NULL THEN
        INSERT INTO public.settings (
          id, company_id, vat_rate_percent, default_currency, quote_expiry_hours,
          max_unapproved_discount_percent, period_lock_before, warranty_start_mode,
          warranty_replacement_mode, backup_public_key_pem, updated_by_uid
        )
        VALUES (
          (v_rec ->> 'id')::uuid,
          v_target_company_id,
          COALESCE((v_rec ->> 'vat_rate_percent')::numeric, 15.00),
          COALESCE(NULLIF(v_rec ->> 'default_currency', ''), 'ETB'),
          COALESCE((v_rec ->> 'quote_expiry_hours')::integer, 48),
          COALESCE((v_rec ->> 'max_unapproved_discount_percent')::numeric, 5.00),
          NULLIF(v_rec ->> 'period_lock_before', '')::date,
          COALESCE(NULLIF(v_rec ->> 'warranty_start_mode', ''), 'sale'),
          COALESCE(NULLIF(v_rec ->> 'warranty_replacement_mode', ''), 'carry_over'),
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
        image_url, default_warranty_months, service_interval_months,
        service_interval_hours, legacy_id, created_by_uid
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
        COALESCE((v_rec ->> 'default_warranty_months')::integer, 12),
        NULLIF(v_rec ->> 'service_interval_months', '')::integer,
        NULLIF(v_rec ->> 'service_interval_hours', '')::integer,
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
        unit_cost_etb, serial_numbers, warranty_months, line_total_etb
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
        NULLIF(v_rec ->> 'warranty_months', '')::integer,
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
        warranty_months, supplier_po_id, notes, last_service_date, next_service_date,
        running_hours, legacy_id, created_by_uid, created_at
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
        NULLIF(v_rec ->> 'last_service_date', '')::date,
        NULLIF(v_rec ->> 'next_service_date', '')::date,
        COALESCE((v_rec ->> 'running_hours')::integer, 0),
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

    -- Phase 4 Tables: Delivery Notes -> Delivery Note Items -> Warranties -> Claims -> Services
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
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'dn_number',
        (v_rec ->> 'sale_id')::uuid,
        (v_rec ->> 'customer_id')::uuid,
        v_resolved_wh_id,
        COALESCE(v_rec ->> 'branch_code', 'HQ'),
        COALESCE(v_rec ->> 'status', 'prepared'),
        COALESCE(v_rec ->> 'vehicle_plate', ''),
        COALESCE(v_rec ->> 'driver_name', ''),
        COALESCE(v_rec ->> 'delivery_address', ''),
        NULLIF(v_rec ->> 'dispatched_at', '')::timestamptz,
        NULLIF(v_rec ->> 'delivered_at', '')::timestamptz,
        COALESCE(v_rec ->> 'receiver_name', ''),
        CASE WHEN NULLIF(v_rec ->> 'receiver_phone_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'receiver_phone_enc_b64', 'base64') ELSE NULL END,
        COALESCE(v_rec ->> 'receiver_phone_last4', ''),
        COALESCE(v_rec ->> 'delivery_note_remarks', ''),
        COALESCE(v_rec ->> 'cancelled_reason', ''),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'cancelled_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'cancelled_at', '')::timestamptz,
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'prepared_by_uid', '')::uuid), v_actor_uid),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'confirmed_by_uid', '')::uuid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('delivery_notes', v_cnt);

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'delivery_note_items', '[]'::jsonb))
    LOOP
      INSERT INTO public.delivery_note_items (
        id, delivery_note_id, sale_line_id, product_id, serial_id,
        serial_no, quantity, is_active, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        (v_rec ->> 'delivery_note_id')::uuid,
        (v_rec ->> 'sale_line_id')::uuid,
        (v_rec ->> 'product_id')::uuid,
        NULLIF(v_rec ->> 'serial_id', '')::uuid,
        COALESCE(v_rec ->> 'serial_no', ''),
        COALESCE((v_rec ->> 'quantity')::integer, 1),
        COALESCE((v_rec ->> 'is_active')::boolean, true),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('delivery_note_items', v_cnt);

    v_cnt := 0;
    FOR v_rec IN
      SELECT value
      FROM jsonb_array_elements(COALESCE(v_tables -> 'warranties', '[]'::jsonb)) AS value
      ORDER BY (value ->> 'replaced_from_warranty_id' IS NOT NULL) ASC, COALESCE(NULLIF(value ->> 'created_at', '')::timestamptz, now()) ASC
    LOOP
      INSERT INTO public.warranties (
        id, serial_id, product_id, sale_id, customer_id, delivery_note_id,
        start_mode, warranty_months, start_date, expiry_date, status,
        replaced_from_warranty_id, void_reason, voided_by_uid, voided_at,
        created_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        (v_rec ->> 'serial_id')::uuid,
        (v_rec ->> 'product_id')::uuid,
        (v_rec ->> 'sale_id')::uuid,
        (v_rec ->> 'customer_id')::uuid,
        NULLIF(v_rec ->> 'delivery_note_id', '')::uuid,
        COALESCE(v_rec ->> 'start_mode', 'sale'),
        COALESCE((v_rec ->> 'warranty_months')::integer, 12),
        NULLIF(v_rec ->> 'start_date', '')::date,
        NULLIF(v_rec ->> 'expiry_date', '')::date,
        COALESCE(v_rec ->> 'status', 'active'),
        NULLIF(v_rec ->> 'replaced_from_warranty_id', '')::uuid,
        COALESCE(v_rec ->> 'void_reason', ''),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'voided_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'voided_at', '')::timestamptz,
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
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
        claim_cost_etb, is_test_data, client_idempotency_key, resolved_by_uid,
        resolved_at, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'claim_number',
        (v_rec ->> 'warranty_id')::uuid,
        (v_rec ->> 'serial_id')::uuid,
        (v_rec ->> 'customer_id')::uuid,
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'reported_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'reported_at', '')::timestamptz, now()),
        v_rec ->> 'issue_description',
        COALESCE(v_rec ->> 'status', 'open'),
        COALESCE(v_rec ->> 'decision_notes', ''),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'decided_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'decided_at', '')::timestamptz,
        COALESCE(v_rec ->> 'resolution_type', ''),
        COALESCE(v_rec ->> 'resolution_notes', ''),
        NULLIF(v_rec ->> 'replacement_serial_id', '')::uuid,
        COALESCE((v_rec ->> 'claim_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'is_test_data')::boolean, false),
        v_rec ->> 'client_idempotency_key',
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'resolved_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'resolved_at', '')::timestamptz,
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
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
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'service_number',
        (v_rec ->> 'serial_id')::uuid,
        (v_rec ->> 'product_id')::uuid,
        NULLIF(v_rec ->> 'customer_id', '')::uuid,
        v_rec ->> 'service_type',
        (v_rec ->> 'service_date')::date,
        NULLIF(v_rec ->> 'running_hours', '')::integer,
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'technician_uid', '')::uuid),
        COALESCE(v_rec ->> 'technician_name', ''),
        v_rec ->> 'work_description',
        COALESCE(v_rec -> 'spare_parts_used', '[]'::jsonb),
        COALESCE((v_rec ->> 'parts_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'labor_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'is_warranty_covered')::boolean, false),
        NULLIF(v_rec ->> 'warranty_claim_id', '')::uuid,
        COALESCE((v_rec ->> 'charge_amount_etb')::numeric, 0),
        NULLIF(v_rec ->> 'linked_sale_id', '')::uuid,
        NULLIF(v_rec ->> 'next_service_date', '')::date,
        COALESCE((v_rec ->> 'is_test_data')::boolean, false),
        v_rec ->> 'client_idempotency_key',
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'recorded_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('service_records', v_cnt);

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
        'Restored encrypted backup snapshot into workspace (Phases 1-4)',
        v_after -> 'counts'
      );
    END IF;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'dry_run', COALESCE(p_dry_run, true),
    'expected_from_backup', pg_catalog.jsonb_build_object(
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

-- Update Safe Cleanup protected_tables list to explicitly protect all Phase 4 tables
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
-- ===== Read-only check: list public tables and return count =====
SELECT tablename AS public_table, COUNT(*) OVER () AS public_table_count FROM pg_catalog.pg_tables WHERE schemaname = 'public' ORDER BY tablename;
