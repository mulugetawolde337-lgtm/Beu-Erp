-- ============================================================================
-- BEU ERP - Phase 5 Migration 015: Landed Cost (Value/Weight), Partial PO
-- Receiving (GRN), FX Gain/Loss Settlement & Revaluation, LC / Bank Margin,
-- and Delivery Cancel Warranty Revert Patch
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- All SECURITY DEFINER functions strictly use SET search_path = ''.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Product Weight & Allocation Setting Helpers
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.update_product_weight_server(
  p_product_id uuid,
  p_weight_kg numeric
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text := 'system';
  v_w numeric(12,3) := GREATEST(0, ROUND(COALESCE(p_weight_kg, 0), 3));
  v_prod public.products%ROWTYPE;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    v_role := 'super_admin';
  END IF;

  UPDATE public.products
  SET weight_kg = v_w,
      updated_at = now()
  WHERE id = p_product_id
  RETURNING * INTO v_prod;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
  END IF;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'PRODUCT_WEIGHT_UPDATED', 'product', v_prod.id::text,
      pg_catalog.format('Updated weight for %s (%s) to %s kg', v_prod.name, v_prod.model_number, v_w),
      pg_catalog.jsonb_build_object('weight_kg', v_w)
    );
  END IF;

  RETURN v_prod.id;
END;
$$;

REVOKE ALL ON FUNCTION public.update_product_weight_server(uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_product_weight_server(uuid, numeric) TO authenticated;

CREATE OR REPLACE FUNCTION public.update_landed_cost_allocation_setting_server(
  p_method text
)
RETURNS public.settings
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text := 'system';
  v_method text := CASE WHEN pg_catalog.lower(pg_catalog.btrim(COALESCE(p_method, 'value'))) = 'weight' THEN 'weight' ELSE 'value' END;
  v_settings public.settings%ROWTYPE;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant', 'warehouse_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    v_role := 'super_admin';
  END IF;

  UPDATE public.settings
  SET landed_cost_allocation_method = v_method,
      updated_by_uid = COALESCE(v_uid, updated_by_uid),
      updated_at = now()
  RETURNING * INTO v_settings;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'LANDED_COST_METHOD_UPDATED', 'settings', v_settings.id::text,
      pg_catalog.format('Set default landed cost allocation method to %s', v_method),
      pg_catalog.jsonb_build_object('landed_cost_allocation_method', v_method)
    );
  END IF;

  RETURN v_settings;
END;
$$;

REVOKE ALL ON FUNCTION public.update_landed_cost_allocation_setting_server(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_landed_cost_allocation_setting_server(text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 2. Itemized Purchase Order Creation (V2 + Backward-Compatible V1 Wrapper)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_purchase_order_v2_server(
  p_supplier_id uuid,
  p_currency text,
  p_exchange_rate_to_etb numeric,
  p_warehouse_ref text DEFAULT 'Kaliti Main Hub',
  p_notes text DEFAULT '',
  p_items jsonb DEFAULT '[]'::jsonb,
  p_cost_lines jsonb DEFAULT '[]'::jsonb,
  p_allocation_method text DEFAULT NULL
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
  v_settings public.settings%ROWTYPE;
  v_sup public.suppliers%ROWTYPE;
  v_wh_id uuid;
  v_rate numeric(14,6) := GREATEST(0.0001, COALESCE(p_exchange_rate_to_etb, 1));
  v_method text;
  v_freight numeric(14,2) := 0;
  v_customs numeric(14,2) := 0;
  v_clearing numeric(14,2) := 0;
  v_port numeric(14,2) := 0;
  v_other numeric(14,2) := 0;
  v_overhead numeric(14,2) := 0;
  v_foreign_total numeric(14,4) := 0;
  v_subtotal numeric(14,2) := 0;
  v_total_weight numeric(14,3) := 0;
  v_total_landed numeric(14,2) := 0;
  v_po_id uuid;
  v_po_number text;
  v_item jsonb;
  v_cl jsonb;
  v_prod public.products%ROWTYPE;
  v_qty integer;
  v_unit_fx numeric(14,4);
  v_line_etb numeric(14,2);
  v_line_weight numeric(14,3);
  v_share numeric;
  v_unit_landed numeric(14,2);
  v_cost_type text;
  v_cost_amt numeric(14,2);
  v_cost_fx numeric(14,4);
  v_cost_rate numeric(14,6);
  v_cost_cur text;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    v_actor_uid := v_uid;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    SELECT id INTO v_actor_uid FROM public.profiles WHERE role = 'super_admin' AND status = 'active' ORDER BY created_at ASC LIMIT 1;
    v_role := 'super_admin';
  END IF;

  IF pg_catalog.jsonb_typeof(p_items) <> 'array' OR pg_catalog.jsonb_array_length(p_items) = 0 THEN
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
  v_method := CASE
    WHEN COALESCE(pg_catalog.lower(pg_catalog.btrim(p_allocation_method)), COALESCE(v_settings.landed_cost_allocation_method, 'value')) = 'weight'
      THEN 'weight'
    ELSE 'value'
  END;

  -- Sum merchandise subtotal, foreign total, and total weight
  FOR v_item IN SELECT * FROM pg_catalog.jsonb_array_elements(p_items)
  LOOP
    SELECT * INTO v_prod FROM public.products WHERE id = (v_item ->> 'productId')::uuid;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
    END IF;
    v_qty := GREATEST(1, COALESCE((v_item ->> 'quantity')::integer, 1));
    v_unit_fx := GREATEST(0, ROUND(COALESCE((v_item ->> 'unitForeignCost')::numeric, 0), 4));
    v_foreign_total := ROUND(v_foreign_total + (v_qty * v_unit_fx), 4);
    v_subtotal := ROUND(v_subtotal + (v_qty * v_unit_fx * v_rate), 2);
    v_total_weight := ROUND(v_total_weight + (v_qty * COALESCE(NULLIF((v_item ->> 'unitWeightKg')::numeric, 0), v_prod.weight_kg, 0)), 3);
  END LOOP;

  -- Sum itemized cost lines
  IF pg_catalog.jsonb_typeof(p_cost_lines) = 'array' THEN
    FOR v_cl IN SELECT * FROM pg_catalog.jsonb_array_elements(p_cost_lines)
    LOOP
      v_cost_type := CASE
        WHEN COALESCE(v_cl ->> 'costType', v_cl ->> 'cost_type', 'other') IN ('freight', 'duty', 'clearing', 'port_charges', 'other')
          THEN COALESCE(v_cl ->> 'costType', v_cl ->> 'cost_type', 'other')
        ELSE 'other'
      END;
      v_cost_amt := GREATEST(0, ROUND(COALESCE((v_cl ->> 'amountEtb')::numeric, (v_cl ->> 'amount_etb')::numeric, 0), 2));
      IF v_cost_amt = 0 AND COALESCE((v_cl ->> 'foreignAmount')::numeric, (v_cl ->> 'foreign_amount')::numeric, 0) > 0 THEN
        v_cost_fx := GREATEST(0, COALESCE((v_cl ->> 'foreignAmount')::numeric, (v_cl ->> 'foreign_amount')::numeric, 0));
        v_cost_rate := GREATEST(0.0001, COALESCE((v_cl ->> 'exchangeRate')::numeric, (v_cl ->> 'exchange_rate')::numeric, v_rate));
        v_cost_amt := ROUND(v_cost_fx * v_cost_rate, 2);
      END IF;
      IF v_cost_amt > 0 THEN
        IF v_cost_type = 'freight' THEN v_freight := ROUND(v_freight + v_cost_amt, 2);
        ELSIF v_cost_type = 'duty' THEN v_customs := ROUND(v_customs + v_cost_amt, 2);
        ELSIF v_cost_type = 'clearing' THEN v_clearing := ROUND(v_clearing + v_cost_amt, 2);
        ELSIF v_cost_type = 'port_charges' THEN v_port := ROUND(v_port + v_cost_amt, 2);
        ELSE v_other := ROUND(v_other + v_cost_amt, 2);
        END IF;
      END IF;
    END LOOP;
  END IF;

  v_overhead := ROUND(v_freight + v_customs + v_clearing + v_port + v_other, 2);
  v_total_landed := ROUND(v_subtotal + v_overhead, 2);

  -- Fall back to value allocation if weight method selected but products have zero total weight
  IF v_method = 'weight' AND v_total_weight <= 0 THEN
    v_method := 'value';
  END IF;

  v_po_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'PurchaseOrder', EXTRACT(YEAR FROM now())::integer
  );

  INSERT INTO public.purchase_orders (
    po_number, supplier_id, warehouse_id, status, currency, exchange_rate_to_etb,
    foreign_total, paid_foreign,
    freight_cost_etb, customs_duty_etb, clearing_cost_etb, port_charges_etb, other_costs_etb,
    allocation_method, subtotal_etb, total_landed_cost_etb, paid_amount_etb, notes, created_by_uid
  )
  VALUES (
    v_po_number, v_sup.id, v_wh_id, 'Ordered',
    CASE WHEN p_currency IN ('USD', 'EUR', 'CNY', 'AED', 'ETB') THEN p_currency ELSE v_sup.currency END,
    v_rate, v_foreign_total, 0,
    v_freight, v_customs, v_clearing, v_port, ROUND(v_clearing + v_port + v_other, 2),
    v_method, v_subtotal, v_total_landed, 0, pg_catalog.btrim(COALESCE(p_notes, '')), v_actor_uid
  )
  RETURNING id INTO v_po_id;

  IF pg_catalog.jsonb_typeof(p_cost_lines) = 'array' THEN
    FOR v_cl IN SELECT * FROM pg_catalog.jsonb_array_elements(p_cost_lines)
    LOOP
      v_cost_type := CASE
        WHEN COALESCE(v_cl ->> 'costType', v_cl ->> 'cost_type', 'other') IN ('freight', 'duty', 'clearing', 'port_charges', 'other')
          THEN COALESCE(v_cl ->> 'costType', v_cl ->> 'cost_type', 'other')
        ELSE 'other'
      END;
      v_cost_fx := GREATEST(0, ROUND(COALESCE((v_cl ->> 'foreignAmount')::numeric, (v_cl ->> 'foreign_amount')::numeric, 0), 4));
      v_cost_rate := GREATEST(0.0001, COALESCE((v_cl ->> 'exchangeRate')::numeric, (v_cl ->> 'exchange_rate')::numeric, v_rate));
      v_cost_amt := GREATEST(0, ROUND(COALESCE((v_cl ->> 'amountEtb')::numeric, (v_cl ->> 'amount_etb')::numeric, v_cost_fx * v_cost_rate), 2));
      v_cost_cur := COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(COALESCE(v_cl ->> 'currency', ''))), ''), 'ETB');
      IF v_cost_cur NOT IN ('USD', 'EUR', 'CNY', 'AED', 'ETB') THEN
        v_cost_cur := 'ETB';
      END IF;

      IF v_cost_amt > 0 THEN
        INSERT INTO public.purchase_order_cost_lines (
          purchase_order_id, cost_type, description, amount_etb, currency,
          foreign_amount, exchange_rate, allocation_method, created_by_uid
        )
        VALUES (
          v_po_id, v_cost_type, pg_catalog.btrim(COALESCE(v_cl ->> 'description', v_cost_type)),
          v_cost_amt, v_cost_cur, v_cost_fx, v_cost_rate, v_method, v_actor_uid
        );
      END IF;
    END LOOP;
  END IF;

  FOR v_item IN SELECT * FROM pg_catalog.jsonb_array_elements(p_items)
  LOOP
    SELECT * INTO v_prod FROM public.products WHERE id = (v_item ->> 'productId')::uuid;
    v_qty := GREATEST(1, COALESCE((v_item ->> 'quantity')::integer, 1));
    v_unit_fx := GREATEST(0, ROUND(COALESCE((v_item ->> 'unitForeignCost')::numeric, 0), 4));
    v_line_etb := ROUND(v_qty * v_unit_fx * v_rate, 2);
    v_line_weight := ROUND(v_qty * COALESCE(NULLIF((v_item ->> 'unitWeightKg')::numeric, 0), v_prod.weight_kg, 0), 3);

    IF v_method = 'weight' AND v_total_weight > 0 THEN
      v_share := v_line_weight / v_total_weight;
    ELSE
      v_share := CASE WHEN v_subtotal > 0 THEN v_line_etb / v_subtotal ELSE (1.0 / pg_catalog.jsonb_array_length(p_items)) END;
    END IF;

    v_unit_landed := ROUND((v_line_etb + (v_overhead * v_share)) / v_qty, 2);

    INSERT INTO public.purchase_order_lines (
      purchase_order_id, product_id, quantity, received_quantity, unit_foreign_cost, unit_landed_cost_etb
    )
    VALUES (
      v_po_id, v_prod.id, v_qty, 0, v_unit_fx, v_unit_landed
    );
  END LOOP;

  UPDATE public.suppliers
  SET total_payable_etb = ROUND(total_payable_etb + v_total_landed, 2),
      updated_at = now()
  WHERE id = v_sup.id;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'PO_CREATED', 'purchase_order', v_po_id::text,
      pg_catalog.format('Created import PO %s from %s (%s allocation, Landed ETB %s)', v_po_number, v_sup.name, v_method, v_total_landed),
      pg_catalog.jsonb_build_object(
        'po_number', v_po_number,
        'allocation_method', v_method,
        'foreign_total', v_foreign_total,
        'total_landed_cost_etb', v_total_landed
      )
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_po_id,
    'po_number', v_po_number,
    'allocation_method', v_method,
    'foreign_total', v_foreign_total,
    'subtotal_etb', v_subtotal,
    'overhead_etb', v_overhead,
    'total_landed_cost_etb', v_total_landed
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_purchase_order_v2_server(uuid, text, numeric, text, text, jsonb, jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_order_v2_server(uuid, text, numeric, text, text, jsonb, jsonb, text) TO authenticated;

-- Keep 9-arg create_purchase_order_server backward compatible for existing callers & SQL tests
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
  v_costs jsonb := '[]'::jsonb;
BEGIN
  IF COALESCE(p_freight_cost_etb, 0) > 0 THEN
    v_costs := v_costs || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'costType', 'freight', 'description', 'Freight & Shipping', 'amountEtb', ROUND(p_freight_cost_etb, 2)
    ));
  END IF;
  IF COALESCE(p_customs_duty_etb, 0) > 0 THEN
    v_costs := v_costs || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'costType', 'duty', 'description', 'Customs Duty & Tax', 'amountEtb', ROUND(p_customs_duty_etb, 2)
    ));
  END IF;
  IF COALESCE(p_other_costs_etb, 0) > 0 THEN
    v_costs := v_costs || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'costType', 'other', 'description', 'Clearing & Other Costs', 'amountEtb', ROUND(p_other_costs_etb, 2)
    ));
  END IF;

  RETURN public.create_purchase_order_v2_server(
    p_supplier_id,
    p_currency,
    p_exchange_rate_to_etb,
    p_warehouse_ref,
    p_notes,
    p_items,
    v_costs,
    NULL
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_purchase_order_server(uuid, text, numeric, numeric, numeric, numeric, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_order_server(uuid, text, numeric, numeric, numeric, numeric, text, text, jsonb) TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. Partial & Full PO Receiving RPCs (GRN + Weighted Avg Cost + Journal 1400/2000)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.receive_purchase_order_partial_server(
  p_po_id uuid,
  p_receipt_items jsonb,
  p_received_date date DEFAULT CURRENT_DATE,
  p_notes text DEFAULT ''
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
  v_settings public.settings%ROWTYPE;
  v_po public.purchase_orders%ROWTYPE;
  v_date date := COALESCE(p_received_date, CURRENT_DATE);
  v_rec_item jsonb;
  v_line public.purchase_order_lines%ROWTYPE;
  v_prod public.products%ROWTYPE;
  v_qty_now integer;
  v_remaining integer;
  v_clean_serials text[];
  v_sn text;
  v_sn_id uuid;
  v_existing_qty integer;
  v_new_weighted_cost numeric(14,2);
  v_line_landed numeric(14,2);
  v_receipt_total numeric(14,2) := 0;
  v_grn_number text;
  v_grn_id uuid;
  v_je_number text := NULL;
  v_je_id uuid;
  v_any_open boolean := false;
  v_next_status text;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    v_actor_uid := v_uid;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    SELECT id INTO v_actor_uid FROM public.profiles WHERE role = 'super_admin' AND status = 'active' ORDER BY created_at ASC LIMIT 1;
    v_role := 'super_admin';
  END IF;

  IF pg_catalog.jsonb_typeof(p_receipt_items) <> 'array' OR pg_catalog.jsonb_array_length(p_receipt_items) = 0 THEN
    RAISE EXCEPTION 'ITEMS_REQUIRED';
  END IF;

  PERFORM public._assert_period_open(v_date);
  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

  SELECT * INTO v_po FROM public.purchase_orders WHERE id = p_po_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'IMPORT_ORDER_NOT_FOUND';
  END IF;
  IF v_po.status = 'Received' THEN
    RAISE EXCEPTION 'PO_ALREADY_RECEIVED';
  END IF;

  v_grn_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'PurchaseReceipt', EXTRACT(YEAR FROM v_date)::integer
  );

  INSERT INTO public.purchase_order_receipts (
    receipt_number, purchase_order_id, warehouse_id, received_date, subtotal_landed_etb, notes, received_by_uid
  )
  VALUES (
    v_grn_number, v_po.id, v_po.warehouse_id, v_date, 0, pg_catalog.btrim(COALESCE(p_notes, '')), v_actor_uid
  )
  RETURNING id INTO v_grn_id;

  FOR v_rec_item IN SELECT * FROM pg_catalog.jsonb_array_elements(p_receipt_items)
  LOOP
    SELECT * INTO v_line
    FROM public.purchase_order_lines
    WHERE purchase_order_id = v_po.id
      AND (
        (NULLIF(v_rec_item ->> 'poLineId', '') IS NOT NULL AND id = (v_rec_item ->> 'poLineId')::uuid)
        OR (NULLIF(v_rec_item ->> 'poLineId', '') IS NULL AND product_id = (v_rec_item ->> 'productId')::uuid)
      )
    LIMIT 1
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'PO_LINE_NOT_FOUND';
    END IF;

    v_remaining := v_line.quantity - v_line.received_quantity;
    v_qty_now := GREATEST(0, COALESCE((v_rec_item ->> 'quantity')::integer, v_remaining));
    IF v_qty_now <= 0 THEN
      CONTINUE;
    END IF;
    IF v_qty_now > v_remaining THEN
      RAISE EXCEPTION 'OVER_RECEIPT_BLOCKED: Requested % units but only % remaining on line.', v_qty_now, v_remaining;
    END IF;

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
      WHEN (GREATEST(0, v_existing_qty) + v_qty_now) > 0 THEN
        ROUND(
          ((GREATEST(0, v_existing_qty) * v_prod.purchase_cost_etb) + (v_qty_now * v_line.unit_landed_cost_etb))
          / (GREATEST(0, v_existing_qty) + v_qty_now),
          2
        )
      ELSE v_line.unit_landed_cost_etb
    END;

    v_clean_serials := '{}'::text[];
    IF v_prod.is_serialized THEN
      SELECT ARRAY(
        SELECT DISTINCT pg_catalog.upper(pg_catalog.btrim(x))
        FROM pg_catalog.jsonb_array_elements_text(COALESCE(v_rec_item -> 'serialNumbers', v_rec_item -> 'serial_numbers', '[]'::jsonb)) AS x
        WHERE pg_catalog.btrim(x) <> ''
      ) INTO v_clean_serials;

      IF COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) <> v_qty_now THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;

      FOREACH v_sn IN ARRAY v_clean_serials
      LOOP
        IF pg_catalog.length(v_sn) < 3 THEN
          RAISE EXCEPTION 'INVALID_FORMAT';
        END IF;
        INSERT INTO public.serial_numbers (
          serial_no, product_id, warehouse_id, status, purchase_cost_etb,
          supplier_po_id, notes, created_by_uid
        )
        VALUES (
          v_sn, v_prod.id, v_po.warehouse_id, 'in_stock', v_line.unit_landed_cost_etb,
          v_po.id, pg_catalog.format('Received on %s (%s)', v_po.po_number, v_grn_number), v_actor_uid
        )
        RETURNING id INTO v_sn_id;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_po.warehouse_id, v_sn_id, 'receive', 1,
          pg_catalog.format('Import PO %s received (%s)', v_po.po_number, v_grn_number),
          v_grn_number, v_po.id, v_actor_uid
        );
      END LOOP;

      UPDATE public.purchase_order_lines
      SET received_serials = COALESCE(received_serials, '[]'::jsonb) || pg_catalog.to_jsonb(v_clean_serials),
          received_quantity = received_quantity + v_qty_now
      WHERE id = v_line.id;
    ELSE
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_po.warehouse_id, 'receive', v_qty_now,
        pg_catalog.format('Import PO %s received (%s)', v_po.po_number, v_grn_number),
        v_grn_number, v_po.id, v_actor_uid
      );

      UPDATE public.purchase_order_lines
      SET received_quantity = received_quantity + v_qty_now
      WHERE id = v_line.id;
    END IF;

    v_line_landed := ROUND(v_qty_now * v_line.unit_landed_cost_etb, 2);
    v_receipt_total := ROUND(v_receipt_total + v_line_landed, 2);

    INSERT INTO public.purchase_order_receipt_lines (
      receipt_id, po_line_id, product_id, quantity_received,
      unit_landed_cost_etb, line_landed_cost_etb, serial_numbers
    )
    VALUES (
      v_grn_id, v_line.id, v_prod.id, v_qty_now,
      v_line.unit_landed_cost_etb, v_line_landed, pg_catalog.to_jsonb(v_clean_serials)
    );

    UPDATE public.products
    SET purchase_cost_etb = v_new_weighted_cost,
        landed_cost_etb = v_line.unit_landed_cost_etb,
        updated_at = now()
    WHERE id = v_prod.id;
  END LOOP;

  IF v_receipt_total <= 0 AND NOT EXISTS (SELECT 1 FROM public.purchase_order_receipt_lines WHERE receipt_id = v_grn_id) THEN
    RAISE EXCEPTION 'NO_QUANTITIES_RECEIVED';
  END IF;

  UPDATE public.purchase_order_receipts
  SET subtotal_landed_etb = v_receipt_total
  WHERE id = v_grn_id;

  SELECT EXISTS (
    SELECT 1 FROM public.purchase_order_lines
    WHERE purchase_order_id = v_po.id AND received_quantity < quantity
  ) INTO v_any_open;

  v_next_status := CASE WHEN v_any_open THEN 'Partially Received' ELSE 'Received' END;

  UPDATE public.purchase_orders
  SET status = v_next_status,
      received_at = CASE WHEN v_next_status = 'Received' THEN now() ELSE received_at END,
      updated_at = now()
  WHERE id = v_po.id;

  IF v_receipt_total > 0 THEN
    v_je_number := public._next_gapless_doc_number(
      v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM v_date)::integer
    );
    INSERT INTO public.journal_entries (
      entry_number, source_type, source_id, entry_date, description, posted_by_uid
    )
    VALUES (
      v_je_number, 'purchase_receipt', v_grn_id, v_date,
      pg_catalog.format('Warehouse receipt %s for Import PO %s (%s)', v_grn_number, v_po.po_number, v_next_status),
      v_actor_uid
    )
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES
      (v_je_id, '1400', 'Inventory Asset', v_receipt_total, 0),
      (v_je_id, '2000', 'Accounts Payable', 0, v_receipt_total);
  END IF;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      CASE WHEN v_next_status = 'Received' THEN 'PO_RECEIVED' ELSE 'PO_PARTIAL_RECEIVED' END,
      'purchase_order', v_po.id::text,
      pg_catalog.format('Received %s for PO %s (%s, ETB %s)', v_grn_number, v_po.po_number, v_next_status, v_receipt_total),
      pg_catalog.jsonb_build_object(
        'po_number', v_po.po_number,
        'receipt_number', v_grn_number,
        'status', v_next_status,
        'receipt_landed_etb', v_receipt_total,
        'journal_entry', v_je_number
      )
    );
  END IF;

  PERFORM public.refresh_stock_summary_mv();

  RETURN pg_catalog.jsonb_build_object(
    'id', v_po.id,
    'po_number', v_po.po_number,
    'receipt_id', v_grn_id,
    'receipt_number', v_grn_number,
    'status', v_next_status,
    'receipt_landed_etb', v_receipt_total,
    'journal_entry_number', v_je_number
  );
END;
$$;

REVOKE ALL ON FUNCTION public.receive_purchase_order_partial_server(uuid, jsonb, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.receive_purchase_order_partial_server(uuid, jsonb, date, text) TO authenticated;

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
  v_items jsonb := '[]'::jsonb;
  v_line record;
  v_rem integer;
BEGIN
  FOR v_line IN
    SELECT * FROM public.purchase_order_lines WHERE purchase_order_id = p_po_id ORDER BY id ASC
  LOOP
    v_rem := v_line.quantity - v_line.received_quantity;
    IF v_rem > 0 THEN
      v_items := v_items || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
        'poLineId', v_line.id,
        'productId', v_line.product_id,
        'quantity', v_rem,
        'serialNumbers', COALESCE(p_serials_by_product -> v_line.product_id::text, '[]'::jsonb)
      ));
    END IF;
  END LOOP;

  RETURN public.receive_purchase_order_partial_server(p_po_id, v_items, CURRENT_DATE, 'Full remaining shipment receipt');
END;
$$;

REVOKE ALL ON FUNCTION public.receive_purchase_order_server(uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.receive_purchase_order_server(uuid, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_po_landed_cost_report_server(p_po_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_po public.purchase_orders%ROWTYPE;
  v_sup_name text;
  v_cost_lines jsonb;
  v_lines jsonb;
  v_receipts jsonb;
  v_overhead numeric(14,2);
  v_tot_weight numeric(14,3);
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  SELECT * INTO v_po FROM public.purchase_orders WHERE id = p_po_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'IMPORT_ORDER_NOT_FOUND';
  END IF;
  SELECT name INTO v_sup_name FROM public.suppliers WHERE id = v_po.supplier_id;

  v_overhead := ROUND(v_po.total_landed_cost_etb - v_po.subtotal_etb, 2);

  SELECT COALESCE(ROUND(SUM(pol.quantity * COALESCE(p.weight_kg, 0)), 3), 0)
  INTO v_tot_weight
  FROM public.purchase_order_lines pol
  JOIN public.products p ON p.id = pol.product_id
  WHERE pol.purchase_order_id = v_po.id;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', cl.id,
    'cost_type', cl.cost_type,
    'description', cl.description,
    'amount_etb', cl.amount_etb,
    'currency', cl.currency,
    'foreign_amount', cl.foreign_amount,
    'exchange_rate', cl.exchange_rate
  ) ORDER BY cl.created_at ASC), '[]'::jsonb)
  INTO v_cost_lines
  FROM public.purchase_order_cost_lines cl
  WHERE cl.purchase_order_id = v_po.id;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'po_line_id', pol.id,
    'product_id', pol.product_id,
    'product_name', p.name,
    'model_number', p.model_number,
    'weight_kg', p.weight_kg,
    'line_weight_kg', ROUND(pol.quantity * COALESCE(p.weight_kg, 0), 3),
    'quantity', pol.quantity,
    'received_quantity', pol.received_quantity,
    'unit_foreign_cost', pol.unit_foreign_cost,
    'merchandise_etb', ROUND(pol.quantity * pol.unit_foreign_cost * v_po.exchange_rate_to_etb, 2),
    'allocated_overhead_etb', ROUND((pol.quantity * pol.unit_landed_cost_etb) - (pol.quantity * pol.unit_foreign_cost * v_po.exchange_rate_to_etb), 2),
    'unit_landed_cost_etb', pol.unit_landed_cost_etb,
    'line_landed_total_etb', ROUND(pol.quantity * pol.unit_landed_cost_etb, 2)
  ) ORDER BY pol.id ASC), '[]'::jsonb)
  INTO v_lines
  FROM public.purchase_order_lines pol
  JOIN public.products p ON p.id = pol.product_id
  WHERE pol.purchase_order_id = v_po.id;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', grn.id,
    'receipt_number', grn.receipt_number,
    'received_date', grn.received_date,
    'subtotal_landed_etb', grn.subtotal_landed_etb,
    'notes', grn.notes
  ) ORDER BY grn.received_date ASC, grn.created_at ASC), '[]'::jsonb)
  INTO v_receipts
  FROM public.purchase_order_receipts grn
  WHERE grn.purchase_order_id = v_po.id;

  RETURN pg_catalog.jsonb_build_object(
    'po_id', v_po.id,
    'po_number', v_po.po_number,
    'supplier_name', COALESCE(v_sup_name, ''),
    'status', v_po.status,
    'currency', v_po.currency,
    'exchange_rate_to_etb', v_po.exchange_rate_to_etb,
    'foreign_total', v_po.foreign_total,
    'paid_foreign', v_po.paid_foreign,
    'allocation_method', v_po.allocation_method,
    'total_weight_kg', v_tot_weight,
    'subtotal_etb', v_po.subtotal_etb,
    'overhead_etb', v_overhead,
    'total_landed_cost_etb', v_po.total_landed_cost_etb,
    'paid_amount_etb', v_po.paid_amount_etb,
    'cost_lines', v_cost_lines,
    'lines', v_lines,
    'receipts', v_receipts
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_po_landed_cost_report_server(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_po_landed_cost_report_server(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. FX Gain/Loss Supplier Payment & Unrealized FX Revaluation Report
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.record_import_payment_fx_server(
  p_po_id uuid,
  p_foreign_amount numeric,
  p_spot_exchange_rate numeric,
  p_account text DEFAULT 'Bank',
  p_payment_method text DEFAULT 'Bank Transfer',
  p_reference text DEFAULT '',
  p_payment_date date DEFAULT CURRENT_DATE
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
  v_settings public.settings%ROWTYPE;
  v_po public.purchase_orders%ROWTYPE;
  v_date date := COALESCE(p_payment_date, CURRENT_DATE);
  v_pay_fx numeric(14,4);
  v_rem_fx numeric(14,4);
  v_spot numeric(14,6) := GREATEST(0.0001, COALESCE(p_spot_exchange_rate, 1));
  v_ap_etb numeric(14,2);
  v_cash_etb numeric(14,2);
  v_fx_diff numeric(14,2); -- cash_etb - ap_etb (>0 means FX loss, <0 means FX gain)
  v_account text := CASE WHEN p_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := COALESCE(NULLIF(pg_catalog.btrim(p_payment_method), ''), 'Bank Transfer');
  v_je_number text;
  v_je_id uuid;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    v_actor_uid := v_uid;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    SELECT id INTO v_actor_uid FROM public.profiles WHERE role = 'super_admin' AND status = 'active' ORDER BY created_at ASC LIMIT 1;
    v_role := 'super_admin';
  END IF;

  PERFORM public._assert_period_open(v_date);
  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

  SELECT * INTO v_po FROM public.purchase_orders WHERE id = p_po_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'IMPORT_ORDER_NOT_FOUND';
  END IF;

  v_rem_fx := GREATEST(0, ROUND(v_po.foreign_total - v_po.paid_foreign, 4));
  IF v_rem_fx <= 0 THEN
    RAISE EXCEPTION 'PO_ALREADY_SETTLED';
  END IF;

  v_pay_fx := LEAST(v_rem_fx, ROUND(COALESCE(p_foreign_amount, 0), 4));
  IF v_pay_fx <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT';
  END IF;

  v_ap_etb := ROUND(v_pay_fx * v_po.exchange_rate_to_etb, 2);
  v_cash_etb := ROUND(v_pay_fx * v_spot, 2);
  v_fx_diff := ROUND(v_cash_etb - v_ap_etb, 2);

  UPDATE public.purchase_orders
  SET paid_foreign = ROUND(paid_foreign + v_pay_fx, 4),
      paid_amount_etb = ROUND(paid_amount_etb + v_ap_etb, 2),
      updated_at = now()
  WHERE id = v_po.id;

  UPDATE public.suppliers
  SET total_payable_etb = GREATEST(0, ROUND(total_payable_etb - v_ap_etb, 2)),
      updated_at = now()
  WHERE id = v_po.supplier_id;

  INSERT INTO public.payments (
    direction, purchase_order_id, amount_etb, payment_method, account,
    reference_code, currency, foreign_amount, exchange_rate_to_etb,
    realized_fx_gain_loss_etb, recorded_by_uid, created_at
  )
  VALUES (
    'outbound', v_po.id, v_cash_etb, v_method, v_account,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_po.po_number),
    v_po.currency, v_pay_fx, v_spot, ROUND(-v_fx_diff, 2), v_actor_uid,
    (v_date::timestamptz + time '12:00:00')
  );

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
  )
  VALUES (
    v_account, 'Outflow', 'Import Payment', v_po.id,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_po.po_number),
    pg_catalog.format('FX supplier payment %s %s @ %s for %s', v_po.currency, v_pay_fx, v_spot, v_po.po_number),
    v_cash_etb, v_actor_uid
  );

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM v_date)::integer
  );

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number,
    CASE WHEN v_fx_diff <> 0 THEN 'fx_gain_loss' ELSE 'supplier_payment' END,
    v_po.id,
    v_date,
    pg_catalog.format('Supplier FX payment %s %s @ %s on %s (booked @ %s)', v_po.currency, v_pay_fx, v_spot, v_po.po_number, v_po.exchange_rate_to_etb),
    v_actor_uid
  )
  RETURNING id INTO v_je_id;

  INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
  VALUES
    (v_je_id, '2000', 'Accounts Payable', v_ap_etb, 0),
    (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      0, v_cash_etb
    );

  IF v_fx_diff > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '6300', 'Realized FX Loss', v_fx_diff, 0);
  ELSIF v_fx_diff < 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '4200', 'Realized FX Gain', 0, ABS(v_fx_diff));
  END IF;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'IMPORT_FX_PAYMENT_RECORDED', 'purchase_order', v_po.id::text,
      pg_catalog.format('Paid %s %s on %s @ %s (Cash ETB %s, AP cleared ETB %s, FX variance ETB %s)',
        v_po.currency, v_pay_fx, v_po.po_number, v_spot, v_cash_etb, v_ap_etb, ROUND(-v_fx_diff, 2)),
      pg_catalog.jsonb_build_object(
        'po_number', v_po.po_number,
        'foreign_amount', v_pay_fx,
        'spot_rate', v_spot,
        'booked_rate', v_po.exchange_rate_to_etb,
        'cash_paid_etb', v_cash_etb,
        'ap_settled_etb', v_ap_etb,
        'realized_fx_gain_loss_etb', ROUND(-v_fx_diff, 2),
        'journal_entry', v_je_number
      )
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_po.id,
    'foreign_paid', v_pay_fx,
    'cash_paid_etb', v_cash_etb,
    'ap_settled_etb', v_ap_etb,
    'realized_fx_gain_loss_etb', ROUND(-v_fx_diff, 2),
    'journal_entry_number', v_je_number
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_import_payment_fx_server(uuid, numeric, numeric, text, text, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_import_payment_fx_server(uuid, numeric, numeric, text, text, text, date) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_unrealized_fx_report_server(
  p_spot_rates jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_rows jsonb;
  v_total_booked numeric(14,2) := 0;
  v_total_spot numeric(14,2) := 0;
  v_total_gain_loss numeric(14,2) := 0;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  WITH open_fx AS (
    SELECT
      po.id AS po_id,
      po.po_number,
      sup.name AS supplier_name,
      po.currency,
      ROUND(GREATEST(0, po.foreign_total - po.paid_foreign), 4) AS open_foreign,
      po.exchange_rate_to_etb AS booked_rate,
      COALESCE(NULLIF((p_spot_rates ->> po.currency)::numeric, 0), po.exchange_rate_to_etb) AS spot_rate
    FROM public.purchase_orders po
    JOIN public.suppliers sup ON sup.id = po.supplier_id
    WHERE po.currency <> 'ETB'
      AND (po.foreign_total - po.paid_foreign) > 0.0001
  ),
  calc AS (
    SELECT
      *,
      ROUND(open_foreign * booked_rate, 2) AS booked_etb,
      ROUND(open_foreign * spot_rate, 2) AS spot_etb,
      ROUND((open_foreign * booked_rate) - (open_foreign * spot_rate), 2) AS unrealized_gain_loss_etb
    FROM open_fx
  )
  SELECT
    COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'po_id', po_id,
      'po_number', po_number,
      'supplier_name', supplier_name,
      'currency', currency,
      'open_foreign', open_foreign,
      'booked_rate', booked_rate,
      'spot_rate', spot_rate,
      'booked_etb', booked_etb,
      'spot_etb', spot_etb,
      'unrealized_gain_loss_etb', unrealized_gain_loss_etb
    ) ORDER BY po_number DESC), '[]'::jsonb),
    COALESCE(ROUND(SUM(booked_etb), 2), 0),
    COALESCE(ROUND(SUM(spot_etb), 2), 0),
    COALESCE(ROUND(SUM(unrealized_gain_loss_etb), 2), 0)
  INTO v_rows, v_total_booked, v_total_spot, v_total_gain_loss
  FROM calc;

  RETURN pg_catalog.jsonb_build_object(
    'rows', v_rows,
    'total_booked_etb', v_total_booked,
    'total_revalued_etb', v_total_spot,
    'total_unrealized_gain_loss_etb', v_total_gain_loss
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_unrealized_fx_report_server(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_unrealized_fx_report_server(jsonb) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. Letters of Credit (LC) / Bank Margin RPCs (Strictly Finance Roles Only)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_letters_of_credit_server()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_rows jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', lc.id,
    'lc_number', lc.lc_number,
    'purchase_order_id', lc.purchase_order_id,
    'po_number', COALESCE(po.po_number, ''),
    'supplier_id', lc.supplier_id,
    'supplier_name', sup.name,
    'issuing_bank', lc.issuing_bank,
    'currency', lc.currency,
    'lc_amount_foreign', lc.lc_amount_foreign,
    'exchange_rate_to_etb', lc.exchange_rate_to_etb,
    'lc_amount_etb', ROUND(lc.lc_amount_foreign * lc.exchange_rate_to_etb, 2),
    'margin_percent', lc.margin_percent,
    'margin_amount_etb', lc.margin_amount_etb,
    'margin_posted', lc.margin_posted,
    'status', lc.status,
    'issue_date', lc.issue_date,
    'expiry_date', lc.expiry_date,
    'days_until_expiry', (lc.expiry_date - CURRENT_DATE),
    'notes', lc.notes,
    'updated_at', lc.updated_at
  ) ORDER BY lc.expiry_date ASC, lc.created_at DESC), '[]'::jsonb)
  INTO v_rows
  FROM public.letters_of_credit lc
  JOIN public.suppliers sup ON sup.id = lc.supplier_id
  LEFT JOIN public.purchase_orders po ON po.id = lc.purchase_order_id;

  RETURN v_rows;
END;
$$;

REVOKE ALL ON FUNCTION public.list_letters_of_credit_server() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_letters_of_credit_server() TO authenticated;

CREATE OR REPLACE FUNCTION public.upsert_letter_of_credit_server(
  p_lc_number text,
  p_supplier_id uuid,
  p_issuing_bank text,
  p_currency text,
  p_lc_amount_foreign numeric,
  p_exchange_rate_to_etb numeric,
  p_margin_percent numeric DEFAULT 30,
  p_issue_date date DEFAULT CURRENT_DATE,
  p_expiry_date date DEFAULT (CURRENT_DATE + 90),
  p_status text DEFAULT 'opened',
  p_purchase_order_id uuid DEFAULT NULL,
  p_notes text DEFAULT '',
  p_post_margin_journal boolean DEFAULT false,
  p_id uuid DEFAULT NULL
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
  v_settings public.settings%ROWTYPE;
  v_clean_no text := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_lc_number, '')));
  v_bank text := pg_catalog.btrim(COALESCE(p_issuing_bank, ''));
  v_cur text := CASE WHEN p_currency IN ('USD', 'EUR', 'CNY', 'AED', 'ETB') THEN p_currency ELSE 'USD' END;
  v_amt_fx numeric(14,4) := GREATEST(0.01, ROUND(COALESCE(p_lc_amount_foreign, 0), 4));
  v_rate numeric(14,6) := GREATEST(0.0001, COALESCE(p_exchange_rate_to_etb, 1));
  v_margin_pct numeric(5,2) := LEAST(100, GREATEST(0, ROUND(COALESCE(p_margin_percent, 0), 2)));
  v_margin_etb numeric(14,2) := ROUND(v_amt_fx * v_rate * (v_margin_pct / 100.0), 2);
  v_status text := CASE WHEN COALESCE(p_status, 'opened') IN ('draft', 'opened', 'utilized', 'amended', 'expired', 'closed')
    THEN p_status ELSE 'opened' END;
  v_row public.letters_of_credit%ROWTYPE;
  v_was_posted boolean := false;
  v_je_number text := NULL;
  v_je_id uuid;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    v_actor_uid := v_uid;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    SELECT id INTO v_actor_uid FROM public.profiles WHERE role = 'super_admin' AND status = 'active' ORDER BY created_at ASC LIMIT 1;
    v_role := 'super_admin';
  END IF;

  IF pg_catalog.length(v_clean_no) < 3 OR pg_catalog.length(v_bank) < 2 THEN
    RAISE EXCEPTION 'LC_NUMBER_AND_BANK_REQUIRED';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.suppliers WHERE id = p_supplier_id) THEN
    RAISE EXCEPTION 'SUPPLIER_NOT_FOUND';
  END IF;

  IF p_id IS NOT NULL THEN
    SELECT * INTO v_row FROM public.letters_of_credit WHERE id = p_id FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'LC_NOT_FOUND';
    END IF;
    v_was_posted := v_row.margin_posted;

    UPDATE public.letters_of_credit
    SET lc_number = v_clean_no,
        purchase_order_id = p_purchase_order_id,
        supplier_id = p_supplier_id,
        issuing_bank = v_bank,
        currency = v_cur,
        lc_amount_foreign = v_amt_fx,
        exchange_rate_to_etb = v_rate,
        margin_percent = v_margin_pct,
        margin_amount_etb = CASE WHEN v_was_posted THEN margin_amount_etb ELSE v_margin_etb END,
        status = v_status,
        issue_date = COALESCE(p_issue_date, issue_date),
        expiry_date = COALESCE(p_expiry_date, expiry_date),
        notes = pg_catalog.btrim(COALESCE(p_notes, '')),
        updated_at = now()
    WHERE id = v_row.id
    RETURNING * INTO v_row;
  ELSE
    INSERT INTO public.letters_of_credit (
      lc_number, purchase_order_id, supplier_id, issuing_bank, currency,
      lc_amount_foreign, exchange_rate_to_etb, margin_percent, margin_amount_etb,
      margin_posted, status, issue_date, expiry_date, notes, created_by_uid
    )
    VALUES (
      v_clean_no, p_purchase_order_id, p_supplier_id, v_bank, v_cur,
      v_amt_fx, v_rate, v_margin_pct, v_margin_etb,
      false, v_status, COALESCE(p_issue_date, CURRENT_DATE), COALESCE(p_expiry_date, CURRENT_DATE + 90),
      pg_catalog.btrim(COALESCE(p_notes, '')), v_actor_uid
    )
    RETURNING * INTO v_row;
  END IF;

  -- Post bank margin deposit journal if requested & not yet posted
  IF COALESCE(p_post_margin_journal, false) AND NOT v_row.margin_posted AND v_row.margin_amount_etb > 0 AND v_row.status <> 'closed' THEN
    PERFORM public._assert_period_open(v_row.issue_date);
    SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

    v_je_number := public._next_gapless_doc_number(
      v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM v_row.issue_date)::integer
    );

    INSERT INTO public.journal_entries (
      entry_number, source_type, source_id, entry_date, description, posted_by_uid
    )
    VALUES (
      v_je_number, 'lc_margin', v_row.id, v_row.issue_date,
      pg_catalog.format('LC %s bank margin deposit (%s%% @ %s)', v_row.lc_number, v_row.margin_percent, v_row.issuing_bank),
      v_actor_uid
    )
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES
      (v_je_id, '1500', 'LC Bank Margin Deposit', v_row.margin_amount_etb, 0),
      (v_je_id, '1020', 'Bank Account (ETB)', 0, v_row.margin_amount_etb);

    INSERT INTO public.cash_bank_ledger (
      account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
    )
    VALUES (
      'Bank', 'Outflow', 'LC Margin Deposit', v_row.id, v_row.lc_number,
      pg_catalog.format('LC margin deposit blocked at %s for %s', v_row.issuing_bank, v_row.lc_number),
      v_row.margin_amount_etb, v_actor_uid
    );

    UPDATE public.letters_of_credit SET margin_posted = true WHERE id = v_row.id RETURNING * INTO v_row;
  ELSIF v_row.status = 'closed' AND v_row.margin_posted AND v_row.margin_amount_etb > 0 AND v_was_posted THEN
    -- Release margin deposit back to operating bank account upon LC closure
    PERFORM public._assert_period_open(CURRENT_DATE);
    SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

    v_je_number := public._next_gapless_doc_number(
      v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM now())::integer
    );

    INSERT INTO public.journal_entries (
      entry_number, source_type, source_id, entry_date, description, posted_by_uid
    )
    VALUES (
      v_je_number, 'lc_margin', v_row.id, CURRENT_DATE,
      pg_catalog.format('LC %s bank margin released upon closure', v_row.lc_number),
      v_actor_uid
    )
    RETURNING id INTO v_je_id;

    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES
      (v_je_id, '1020', 'Bank Account (ETB)', v_row.margin_amount_etb, 0),
      (v_je_id, '1500', 'LC Bank Margin Deposit', 0, v_row.margin_amount_etb);

    INSERT INTO public.cash_bank_ledger (
      account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
    )
    VALUES (
      'Bank', 'Inflow', 'LC Margin Deposit', v_row.id, v_row.lc_number,
      pg_catalog.format('LC margin deposit released on closure of %s', v_row.lc_number),
      v_row.margin_amount_etb, v_actor_uid
    );

    UPDATE public.letters_of_credit SET margin_posted = false WHERE id = v_row.id RETURNING * INTO v_row;
  END IF;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'LC_SAVED', 'letter_of_credit', v_row.id::text,
      pg_catalog.format('Saved LC %s (%s %s, status %s, margin ETB %s)', v_row.lc_number, v_row.currency, v_row.lc_amount_foreign, v_row.status, v_row.margin_amount_etb),
      pg_catalog.jsonb_build_object('lc_number', v_row.lc_number, 'status', v_row.status, 'margin_amount_etb', v_row.margin_amount_etb, 'journal_entry', v_je_number)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_row.id,
    'lc_number', v_row.lc_number,
    'status', v_row.status,
    'margin_amount_etb', v_row.margin_amount_etb,
    'margin_posted', v_row.margin_posted,
    'journal_entry_number', v_je_number
  );
END;
$$;

REVOKE ALL ON FUNCTION public.upsert_letter_of_credit_server(text, uuid, text, text, numeric, numeric, numeric, date, date, text, uuid, text, boolean, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.upsert_letter_of_credit_server(text, uuid, text, text, numeric, numeric, numeric, date, date, text, uuid, text, boolean, uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_lc_expiry_alerts_server(p_within_days integer DEFAULT 30)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_days integer := GREATEST(1, LEAST(365, COALESCE(p_within_days, 30)));
  v_rows jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', lc.id,
    'lc_number', lc.lc_number,
    'supplier_name', sup.name,
    'issuing_bank', lc.issuing_bank,
    'currency', lc.currency,
    'lc_amount_foreign', lc.lc_amount_foreign,
    'margin_amount_etb', lc.margin_amount_etb,
    'status', lc.status,
    'expiry_date', lc.expiry_date,
    'days_until_expiry', (lc.expiry_date - CURRENT_DATE)
  ) ORDER BY lc.expiry_date ASC), '[]'::jsonb)
  INTO v_rows
  FROM public.letters_of_credit lc
  JOIN public.suppliers sup ON sup.id = lc.supplier_id
  WHERE lc.status IN ('opened', 'amended', 'utilized')
    AND lc.expiry_date <= (CURRENT_DATE + v_days);

  RETURN v_rows;
END;
$$;

REVOKE ALL ON FUNCTION public.get_lc_expiry_alerts_server(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_lc_expiry_alerts_server(integer) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. Phase 4 Carry-Over Patch: Revert delivery-mode warranties on DN cancel
-- ----------------------------------------------------------------------------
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
  v_reverted integer := 0;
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

  -- Revert delivery-mode warranties linked to this DN (if no claims filed)
  WITH rev AS (
    UPDATE public.warranties w
    SET delivery_note_id = NULL,
        start_date = CASE WHEN w.start_mode = 'delivery' THEN NULL ELSE w.start_date END,
        expiry_date = CASE WHEN w.start_mode = 'delivery' THEN NULL ELSE w.expiry_date END,
        status = CASE WHEN w.start_mode = 'delivery' AND w.status IN ('active', 'expired') THEN 'pending_delivery' ELSE w.status END,
        updated_at = now()
    WHERE w.delivery_note_id = v_dn.id
      AND w.status <> 'void'
      AND NOT EXISTS (SELECT 1 FROM public.warranty_claims wc WHERE wc.warranty_id = w.id)
    RETURNING w.serial_id
  )
  SELECT COUNT(*)::integer INTO v_reverted FROM rev;

  IF v_reverted > 0 THEN
    UPDATE public.serial_numbers sn
    SET warranty_starts_at = NULL,
        updated_at = now()
    WHERE sn.id IN (
      SELECT dni.serial_id FROM public.delivery_note_items dni
      WHERE dni.delivery_note_id = v_dn.id AND dni.serial_id IS NOT NULL
    )
    AND EXISTS (
      SELECT 1 FROM public.warranties w
      WHERE w.serial_id = sn.id AND w.status = 'pending_delivery'
    );
  END IF;

  PERFORM public._clear_internal_rpc_guard('dn_cancel', 'app.trusted_dn_cancel_nonce');

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'DELIVERY_NOTE_CANCELLED', 'delivery_note', v_dn.id::text,
    pg_catalog.format('Cancelled Delivery Note %s (%s warranties reverted): %s', v_dn.dn_number, v_reverted, v_clean_reason),
    pg_catalog.jsonb_build_object('dn_number', v_dn.dn_number, 'reason', v_clean_reason, 'warranties_reverted', v_reverted)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_dn.id,
    'dn_number', v_dn.dn_number,
    'status', 'cancelled',
    'warranties_reverted', v_reverted
  );
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_delivery_note_server(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_delivery_note_server(uuid, text) TO authenticated;
