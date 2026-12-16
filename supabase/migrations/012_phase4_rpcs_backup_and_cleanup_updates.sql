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
