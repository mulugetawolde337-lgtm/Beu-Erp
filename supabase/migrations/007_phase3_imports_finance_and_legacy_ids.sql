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
