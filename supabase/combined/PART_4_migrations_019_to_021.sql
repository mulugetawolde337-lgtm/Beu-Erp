-- ===== 019_pre_phase6_valuation_rounding_isolation_and_mode_lock.sql =====
-- ============================================================================
-- BEU ERP - Pre-Phase 6 Corrections Migration 019:
--   1. Exact 6dp weighted-avg & unit-cost tracking (purchase_cost_exact_etb,
--      unit_cost_exact_etb) + PO line remainder allocation columns
--      (allocated_overhead_etb, line_landed_total_etb, received_landed_etb)
--   2. Strict cost, margin & valuation role isolation:
--      - Restricts all privileged cost views, RLS policies, and cost/statement
--        RPCs strictly to ('super_admin', 'general_manager', 'accountant')
--      - Excludes salesperson, sales_manager, warehouse_manager, warehouse_employee
--      - Adds zero-cost operational views (suppliers_public, purchase_orders_public,
--        purchase_order_lines_public) + sale_lines_privileged
--   3. Settings flag disable_legacy_offline_modes + get_workspace_boot_status()
--      so super_admin can disable Local Offline and Firestore modes once live
--   4. Deterministic remainder rule in create_purchase_order_v2_server &
--      receive_purchase_order_partial_server (exact cent parity across PO lines,
--      partial GRNs, serialized units, and GL 1400 / 2000 / 2050)
--   5. Credit-note restock uses original sale line cost and recalculates
--      product weighted-average cost so GL 1400 === Inventory Valuation Report
--   6. Backup export & restore parity for all 019 columns
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- All SECURITY DEFINER functions strictly use SET search_path = ''.
-- NOTE: Never alters migrations 001-018.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Schema Extensions & Safe Backfills
-- ----------------------------------------------------------------------------
ALTER TABLE public.settings
  ADD COLUMN IF NOT EXISTS disable_legacy_offline_modes boolean NOT NULL DEFAULT false;

ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS purchase_cost_exact_etb numeric(18,6) DEFAULT NULL;

UPDATE public.products
SET purchase_cost_exact_etb = purchase_cost_etb
WHERE purchase_cost_exact_etb IS NULL
  AND purchase_cost_etb > 0;

-- Ensure weight_kg is selectable on public.products (non-cost attribute);
-- cost columns (purchase_cost_etb, purchase_cost_exact_etb, landed_cost_etb) remain ungranted.
GRANT SELECT (weight_kg) ON public.products TO authenticated;

ALTER TABLE public.purchase_order_lines
  ADD COLUMN IF NOT EXISTS allocated_overhead_etb numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS line_landed_total_etb numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS received_landed_etb numeric(14,2) NOT NULL DEFAULT 0;

UPDATE public.purchase_order_lines pol
SET line_landed_total_etb = ROUND(pol.quantity * pol.unit_landed_cost_etb, 2),
    allocated_overhead_etb = GREATEST(
      0,
      ROUND((pol.quantity * pol.unit_landed_cost_etb) - (pol.quantity * pol.unit_foreign_cost * po.exchange_rate_to_etb), 2)
    ),
    received_landed_etb = CASE
      WHEN pol.received_quantity >= pol.quantity THEN ROUND(pol.quantity * pol.unit_landed_cost_etb, 2)
      ELSE ROUND(pol.received_quantity * pol.unit_landed_cost_etb, 2)
    END
FROM public.purchase_orders po
WHERE po.id = pol.purchase_order_id
  AND pol.line_landed_total_etb = 0
  AND pol.quantity > 0
  AND pol.unit_landed_cost_etb > 0;

ALTER TABLE public.sale_lines
  ADD COLUMN IF NOT EXISTS unit_cost_exact_etb numeric(18,6) DEFAULT NULL;

UPDATE public.sale_lines
SET unit_cost_exact_etb = unit_cost_etb
WHERE unit_cost_exact_etb IS NULL
  AND unit_cost_etb > 0;

-- ----------------------------------------------------------------------------
-- 2. Strict Cost, Margin & Inventory Valuation Role Isolation
--    Permitted cost/valuation roles: super_admin, general_manager, accountant.
--    Excluded: salesperson, sales_manager, warehouse_manager, warehouse_employee.
-- ----------------------------------------------------------------------------

-- Tighten ALL 7 *_privileged views strictly to ('super_admin', 'general_manager', 'accountant')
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
  AND public.current_role() IN ('super_admin', 'general_manager', 'accountant');

REVOKE ALL ON public.products_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.products_privileged TO authenticated;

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
  AND public.current_role() IN ('super_admin', 'general_manager', 'accountant');

REVOKE ALL ON public.products_catalog_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.products_catalog_privileged TO authenticated;

CREATE OR REPLACE VIEW public.serial_numbers_privileged
WITH (security_barrier = true) AS
SELECT
  s.id,
  s.serial_no,
  s.product_id,
  s.warehouse_id,
  s.status,
  s.purchase_cost_etb,
  s.reserved_doc_id,
  s.reserved_expires_at,
  s.sold_sale_id,
  s.warranty_starts_at,
  s.warranty_months,
  s.supplier_po_id,
  s.notes,
  s.created_by_uid,
  s.created_at,
  s.updated_at
FROM public.serial_numbers s
WHERE public.is_active_staff()
  AND public.current_role() IN ('super_admin', 'general_manager', 'accountant');

REVOKE ALL ON public.serial_numbers_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.serial_numbers_privileged TO authenticated;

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
  AND public.current_role() IN ('super_admin', 'general_manager', 'accountant');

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
  po.updated_at,
  po.foreign_total,
  po.paid_foreign,
  po.clearing_cost_etb,
  po.port_charges_etb,
  po.allocation_method
FROM public.purchase_orders po
JOIN public.suppliers sup ON sup.id = po.supplier_id
JOIN public.warehouses wh ON wh.id = po.warehouse_id
LEFT JOIN public.profiles prof ON prof.id = po.created_by_uid
WHERE public.is_active_staff()
  AND public.current_role() IN ('super_admin', 'general_manager', 'accountant');

REVOKE ALL ON public.purchase_orders_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.purchase_orders_privileged TO authenticated;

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
  AND public.current_role() IN ('super_admin', 'general_manager', 'accountant');

REVOKE ALL ON public.warranty_claims_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.warranty_claims_privileged TO authenticated;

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
  AND public.current_role() IN ('super_admin', 'general_manager', 'accountant');

REVOKE ALL ON public.service_records_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.service_records_privileged TO authenticated;

-- Sale lines privileged view (exposes unit_cost_etb strictly to super_admin/general_manager/accountant)
CREATE OR REPLACE VIEW public.sale_lines_privileged
WITH (security_barrier = true) AS
SELECT
  sl.id,
  sl.sale_id,
  sl.product_id,
  sl.warehouse_id,
  sl.quantity,
  sl.unit_price_etb,
  sl.unit_cost_etb,
  sl.serial_numbers,
  sl.warranty_months,
  sl.line_total_etb,
  sl.created_at
FROM public.sale_lines sl
WHERE public.is_active_staff()
  AND public.current_role() IN ('super_admin', 'general_manager', 'accountant');

REVOKE ALL ON public.sale_lines_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.sale_lines_privileged TO authenticated;

-- Zero-cost operational views for Warehouse receiving (excludes ALL cost/payable/FX/overhead fields)
CREATE OR REPLACE VIEW public.suppliers_public
WITH (security_barrier = true) AS
SELECT
  s.id,
  s.name,
  s.country,
  s.contact_person,
  ''::text AS phone,
  s.phone_last4,
  s.email,
  s.currency,
  s.payment_terms,
  s.created_by_uid,
  s.created_at,
  s.updated_at
FROM public.suppliers s
WHERE public.is_active_staff()
  AND public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee', 'accountant');

REVOKE ALL ON public.suppliers_public FROM PUBLIC, anon;
GRANT SELECT ON public.suppliers_public TO authenticated;

CREATE OR REPLACE VIEW public.purchase_orders_public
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
  AND public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee', 'accountant');

REVOKE ALL ON public.purchase_orders_public FROM PUBLIC, anon;
GRANT SELECT ON public.purchase_orders_public TO authenticated;

CREATE OR REPLACE VIEW public.purchase_order_lines_public
WITH (security_barrier = true) AS
SELECT
  pol.id,
  pol.purchase_order_id,
  pol.product_id,
  pol.quantity,
  pol.received_quantity,
  pol.received_serials,
  pol.created_at
FROM public.purchase_order_lines pol
WHERE public.is_active_staff()
  AND public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee', 'accountant');

REVOKE ALL ON public.purchase_order_lines_public FROM PUBLIC, anon;
GRANT SELECT ON public.purchase_order_lines_public TO authenticated;

-- Tighten RLS policies on base supplier / import cost / payment tables
-- (warehouse_manager must NOT have direct SELECT or FOR ALL on cost tables)
DROP POLICY IF EXISTS suppliers_select_authorized ON public.suppliers;
CREATE POLICY suppliers_select_authorized ON public.suppliers
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

DROP POLICY IF EXISTS suppliers_write_imports ON public.suppliers;
CREATE POLICY suppliers_write_imports ON public.suppliers
  FOR ALL TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager'))
  WITH CHECK (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager'));

DROP POLICY IF EXISTS po_select_authorized ON public.purchase_orders;
CREATE POLICY po_select_authorized ON public.purchase_orders
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

DROP POLICY IF EXISTS po_write_imports ON public.purchase_orders;
CREATE POLICY po_write_imports ON public.purchase_orders
  FOR ALL TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager'))
  WITH CHECK (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager'));

DROP POLICY IF EXISTS po_lines_select_authorized ON public.purchase_order_lines;
CREATE POLICY po_lines_select_authorized ON public.purchase_order_lines
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

DROP POLICY IF EXISTS po_lines_write_imports ON public.purchase_order_lines;
CREATE POLICY po_lines_write_imports ON public.purchase_order_lines
  FOR ALL TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager'))
  WITH CHECK (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager'));

DROP POLICY IF EXISTS po_cost_lines_select_privileged ON public.purchase_order_cost_lines;
CREATE POLICY po_cost_lines_select_privileged ON public.purchase_order_cost_lines
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

DROP POLICY IF EXISTS po_receipts_select_privileged ON public.purchase_order_receipts;
CREATE POLICY po_receipts_select_privileged ON public.purchase_order_receipts
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

DROP POLICY IF EXISTS po_receipt_lines_select_privileged ON public.purchase_order_receipt_lines;
CREATE POLICY po_receipt_lines_select_privileged ON public.purchase_order_receipt_lines
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

-- sales_manager may read inbound/outbound customer invoice payments ONLY (never supplier PO payments)
DROP POLICY IF EXISTS payments_select_finance ON public.payments;
CREATE POLICY payments_select_finance ON public.payments
  FOR SELECT TO authenticated
  USING (
    public.is_active_staff()
    AND (
      public.current_role() IN ('super_admin', 'general_manager', 'accountant')
      OR (
        public.current_role() = 'sales_manager'
        AND sale_id IS NOT NULL
        AND purchase_order_id IS NULL
      )
    )
  );

-- Tighten cost visibility inside record_service_server & lookup_serial_by_code_server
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
  v_tech_name text := pg_catalog.btrim(COALESCE(p_technician_name, ''));
  v_svc_date date := COALESCE(p_service_date, CURRENT_DATE);
  v_srv_id uuid := pg_catalog.gen_random_uuid();
  v_srv_number text;
  v_part jsonb;
  v_part_prod public.products%ROWTYPE;
  v_part_wh uuid;
  v_part_qty integer;
  v_part_avail integer;
  v_unit_cost numeric(14,2);
  v_parts_cost_etb numeric(14,2) := 0;
  v_labor_cost numeric(14,2) := 0;
  v_charge numeric(14,2) := GREATEST(0, ROUND(COALESCE(p_charge_amount_etb, 0), 2));
  v_sanitized_parts jsonb := '[]'::jsonb;
  v_next_svc_date date := NULL;
  v_draft_sale_id uuid := NULL;
  v_draft_token uuid;
  v_vat_rate numeric(5,2);
  v_tax numeric(14,2);
  v_total numeric(14,2);
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'warehouse_employee') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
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

  IF p_service_type NOT IN ('scheduled_pm', 'repair', 'inspection', 'warranty_repair', 'commissioning') THEN
    RAISE EXCEPTION 'INVALID_SERVICE_TYPE';
  END IF;
  IF pg_catalog.length(v_clean_work) < 3 THEN
    RAISE EXCEPTION 'WORK_DESCRIPTION_REQUIRED';
  END IF;

  SELECT * INTO v_serial FROM public.serial_numbers WHERE id = p_serial_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;
  SELECT * INTO v_prod FROM public.products WHERE id = v_serial.product_id;

  IF v_serial.sold_sale_id IS NOT NULL THEN
    SELECT * INTO v_sale FROM public.sales WHERE id = v_serial.sold_sale_id;
  END IF;

  IF v_tech_name = '' AND p_technician_uid IS NOT NULL THEN
    SELECT COALESCE(display_name, email, 'Technician') INTO v_tech_name
    FROM public.profiles WHERE id = p_technician_uid;
  END IF;
  IF v_tech_name = '' THEN
    SELECT COALESCE(display_name, email, 'Technician') INTO v_tech_name
    FROM public.profiles WHERE id = v_uid;
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

  v_srv_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'ServiceRecord', EXTRACT(YEAR FROM v_svc_date)::integer
  );

  IF pg_catalog.jsonb_typeof(p_spare_parts) = 'array' AND pg_catalog.jsonb_array_length(p_spare_parts) > 0 THEN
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

      v_unit_cost := COALESCE(NULLIF(v_part_prod.purchase_cost_etb, 0), v_part_prod.landed_cost_etb, 0);
      v_parts_cost_etb := ROUND(v_parts_cost_etb + (v_part_qty * v_unit_cost), 2);

      v_sanitized_parts := v_sanitized_parts || jsonb_build_array(jsonb_build_object(
        'productId', v_part_prod.id,
        'productName', v_part_prod.name,
        'modelNumber', v_part_prod.model_number,
        'warehouseId', v_part_wh,
        'quantity', v_part_qty
      ));
    END LOOP;
  END IF;

  -- Strictly only cost-privileged roles can attach internal labor cost
  IF v_role IN ('super_admin', 'general_manager', 'accountant') THEN
    v_labor_cost := GREATEST(0, ROUND(COALESCE(p_labor_cost_etb, 0), 2));
  END IF;

  v_next_svc_date := CASE
    WHEN v_prod.service_interval_months IS NOT NULL AND v_prod.service_interval_months > 0
      THEN (v_svc_date + pg_catalog.make_interval(months => v_prod.service_interval_months))::date
    ELSE NULL
  END;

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
      unit_cost_etb, unit_cost_exact_etb, serial_numbers, line_total_etb
    )
    VALUES (
      v_draft_sale_id,
      v_prod.id,
      v_serial.warehouse_id,
      1,
      v_charge,
      ROUND(v_parts_cost_etb + v_labor_cost, 2),
      ROUND(v_parts_cost_etb + v_labor_cost, 6),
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

  -- Strictly cost-privileged roles only
  v_can_see_costs := v_role IN ('super_admin', 'general_manager', 'accountant');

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

CREATE OR REPLACE FUNCTION public.get_supplier_statement_server(
  p_supplier_id uuid,
  p_start_date date DEFAULT NULL,
  p_end_date date DEFAULT CURRENT_DATE
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_sup public.suppliers%ROWTYPE;
  v_end date := COALESCE(p_end_date, CURRENT_DATE);
  v_lines jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  SELECT * INTO v_sup FROM public.suppliers WHERE id = p_supplier_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SUPPLIER_NOT_FOUND';
  END IF;

  WITH tx AS (
    SELECT
      po.created_at AS tx_at,
      'Purchase Order' AS tx_type,
      po.po_number AS doc_number,
      pg_catalog.format('Import PO %s (%s %s @ %s)', po.po_number, po.currency, ROUND(po.foreign_total, 2), po.exchange_rate_to_etb) AS description,
      po.subtotal_etb AS credit_etb,
      0::numeric(14,2) AS debit_etb,
      po.foreign_total AS foreign_delta
    FROM public.purchase_orders po
    WHERE po.supplier_id = v_sup.id
      AND (po.created_at AT TIME ZONE 'UTC')::date <= v_end
      AND (p_start_date IS NULL OR (po.created_at AT TIME ZONE 'UTC')::date >= p_start_date)

    UNION ALL

    SELECT
      pm.created_at AS tx_at,
      'Supplier Payment' AS tx_type,
      COALESCE(NULLIF(pm.reference_code, ''), po.po_number) AS doc_number,
      pg_catalog.format('Payment on %s (%s, FX var ETB %s)', po.po_number, pm.payment_method, pm.realized_fx_gain_loss_etb) AS description,
      0::numeric(14,2) AS credit_etb,
      ROUND(CASE WHEN pm.foreign_amount > 0 THEN pm.foreign_amount * po.exchange_rate_to_etb ELSE pm.amount_etb END, 2) AS debit_etb,
      -COALESCE(pm.foreign_amount, 0) AS foreign_delta
    FROM public.payments pm
    JOIN public.purchase_orders po ON po.id = pm.purchase_order_id
    WHERE po.supplier_id = v_sup.id
      AND (pm.created_at AT TIME ZONE 'UTC')::date <= v_end
      AND (p_start_date IS NULL OR (pm.created_at AT TIME ZONE 'UTC')::date >= p_start_date)
  ),
  running AS (
    SELECT
      tx_at,
      tx_type,
      doc_number,
      description,
      credit_etb,
      debit_etb,
      foreign_delta,
      ROUND(SUM(credit_etb - debit_etb) OVER (ORDER BY tx_at ASC, tx_type ASC, doc_number ASC), 2) AS running_payable_etb
    FROM tx
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'tx_date', (tx_at AT TIME ZONE 'UTC')::date,
    'tx_type', tx_type,
    'doc_number', doc_number,
    'description', description,
    'credit_etb', credit_etb,
    'debit_etb', debit_etb,
    'foreign_delta', foreign_delta,
    'running_payable_etb', running_payable_etb
  ) ORDER BY tx_at ASC, tx_type ASC, doc_number ASC), '[]'::jsonb)
  INTO v_lines
  FROM running;

  RETURN pg_catalog.jsonb_build_object(
    'supplier_id', v_sup.id,
    'supplier_name', v_sup.name,
    'currency', v_sup.currency,
    'total_payable_etb', v_sup.total_payable_etb,
    'transactions', v_lines
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_supplier_statement_server(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_supplier_statement_server(uuid, date, date) TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. Legacy Offline / Firestore Lock & Workspace Boot Status RPC
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_workspace_boot_status()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'is_configured', (
      EXISTS (SELECT 1 FROM public.companies WHERE is_configured = true)
      AND EXISTS (SELECT 1 FROM public.profiles WHERE role = 'super_admin' AND status = 'active')
    ),
    'disable_legacy_offline_modes', COALESCE(
      (SELECT disable_legacy_offline_modes FROM public.settings ORDER BY created_at ASC LIMIT 1),
      false
    )
  );
$$;

REVOKE ALL ON FUNCTION public.get_workspace_boot_status() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_workspace_boot_status() TO anon, authenticated;

DROP FUNCTION IF EXISTS public.update_financial_settings_server(numeric, date, boolean, text, boolean);

CREATE OR REPLACE FUNCTION public.update_financial_settings_server(
  p_vat_rate_percent numeric DEFAULT NULL,
  p_period_lock_before date DEFAULT NULL,
  p_clear_period_lock boolean DEFAULT false,
  p_backup_public_key_pem text DEFAULT NULL,
  p_vat_input_enabled boolean DEFAULT NULL,
  p_disable_legacy_offline_modes boolean DEFAULT NULL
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
  v_settings public.settings%ROWTYPE;
  v_prev_vat_input boolean;
  v_prev_legacy_lock boolean;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() THEN
      RAISE EXCEPTION 'UNAUTHORIZED';
    END IF;
    IF v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    v_role := 'super_admin';
  END IF;

  IF p_backup_public_key_pem IS NOT NULL AND v_role <> 'super_admin' THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only super_admin can configure backup public key.';
  END IF;

  IF p_disable_legacy_offline_modes IS NOT NULL AND v_role <> 'super_admin' THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only super_admin can lock legacy offline and Firestore modes.';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SETTINGS_NOT_FOUND';
  END IF;
  v_prev_vat_input := v_settings.vat_input_enabled;
  v_prev_legacy_lock := COALESCE(v_settings.disable_legacy_offline_modes, false);

  UPDATE public.settings
  SET vat_rate_percent = COALESCE(LEAST(100, GREATEST(0, ROUND(p_vat_rate_percent, 2))), vat_rate_percent),
      vat_input_enabled = COALESCE(p_vat_input_enabled, vat_input_enabled),
      disable_legacy_offline_modes = COALESCE(p_disable_legacy_offline_modes, disable_legacy_offline_modes),
      period_lock_before = CASE
        WHEN COALESCE(p_clear_period_lock, false) THEN NULL
        WHEN p_period_lock_before IS NOT NULL THEN p_period_lock_before
        ELSE period_lock_before
      END,
      backup_public_key_pem = COALESCE(p_backup_public_key_pem, backup_public_key_pem),
      updated_by_uid = COALESCE(v_uid, updated_by_uid),
      updated_at = now()
  WHERE id = v_settings.id
  RETURNING * INTO v_settings;

  IF v_uid IS NOT NULL AND p_backup_public_key_pem IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'BACKUP_PUBLIC_KEY_UPDATED', 'settings', v_settings.id::text,
      'Updated public encryption key used for manual backups (private key never stored)',
      pg_catalog.jsonb_build_object('has_key', pg_catalog.length(pg_catalog.btrim(v_settings.backup_public_key_pem)) > 0)
    );
  END IF;

  IF v_uid IS NOT NULL AND p_vat_input_enabled IS NOT NULL AND p_vat_input_enabled IS DISTINCT FROM v_prev_vat_input THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'VAT_INPUT_SETTING_UPDATED', 'settings', v_settings.id::text,
      pg_catalog.format('Set VAT Input (1350) recovery tracking to %s', CASE WHEN v_settings.vat_input_enabled THEN 'ENABLED' ELSE 'DISABLED' END),
      pg_catalog.jsonb_build_object('vat_input_enabled', v_settings.vat_input_enabled)
    );
  END IF;

  IF v_uid IS NOT NULL AND p_disable_legacy_offline_modes IS NOT NULL AND p_disable_legacy_offline_modes IS DISTINCT FROM v_prev_legacy_lock THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'LEGACY_MODES_LOCK_UPDATED', 'settings', v_settings.id::text,
      pg_catalog.format('Set Local Offline & Firestore mode lock to %s', CASE WHEN v_settings.disable_legacy_offline_modes THEN 'DISABLED (Supabase Only)' ELSE 'ALLOWED' END),
      pg_catalog.jsonb_build_object('disable_legacy_offline_modes', v_settings.disable_legacy_offline_modes)
    );
  END IF;

  RETURN v_settings;
END;
$$;

REVOKE ALL ON FUNCTION public.update_financial_settings_server(numeric, date, boolean, text, boolean, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_financial_settings_server(numeric, date, boolean, text, boolean, boolean) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. Landed-Cost Allocation Remainder Rule & Exact Partial Receipt Rounding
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
  v_vat_input_total numeric(14,2) := 0;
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
  v_line_overhead numeric(14,2);
  v_line_landed_total numeric(14,2);
  v_alloc_sum numeric(14,2) := 0;
  v_idx integer := 0;
  v_item_count integer := 0;
  v_last_eligible_idx integer := 0;
  v_cost_type text;
  v_cost_amt numeric(14,2);
  v_cost_vat numeric(14,2);
  v_cost_fx numeric(14,4);
  v_cost_rate numeric(14,6);
  v_cost_cur text;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager') THEN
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

  v_item_count := pg_catalog.jsonb_array_length(p_items);

  -- Pass 1: Accumulate foreign total, merchandise FOB subtotal, total weight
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
      v_cost_vat := GREATEST(0, ROUND(COALESCE((v_cl ->> 'vatInputEtb')::numeric, (v_cl ->> 'vat_input_etb')::numeric, 0), 2));
      IF v_cost_vat > 0 AND NOT COALESCE(v_settings.vat_input_enabled, false) THEN
        RAISE EXCEPTION 'VAT_INPUT_DISABLED: Enable VAT Input (1350) in Tax Settings before recording recoverable import VAT.';
      END IF;
      v_vat_input_total := ROUND(v_vat_input_total + v_cost_vat, 2);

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

  IF v_method = 'weight' AND v_total_weight <= 0 THEN
    v_method := 'value';
  END IF;

  -- Identify last eligible line so rounding cent remainder lands deterministically on it
  v_idx := 0;
  v_last_eligible_idx := v_item_count;
  FOR v_item IN SELECT * FROM pg_catalog.jsonb_array_elements(p_items)
  LOOP
    v_idx := v_idx + 1;
    SELECT * INTO v_prod FROM public.products WHERE id = (v_item ->> 'productId')::uuid;
    v_qty := GREATEST(1, COALESCE((v_item ->> 'quantity')::integer, 1));
    v_unit_fx := GREATEST(0, ROUND(COALESCE((v_item ->> 'unitForeignCost')::numeric, 0), 4));
    v_line_etb := ROUND(v_qty * v_unit_fx * v_rate, 2);
    v_line_weight := ROUND(v_qty * COALESCE(NULLIF((v_item ->> 'unitWeightKg')::numeric, 0), v_prod.weight_kg, 0), 3);

    IF v_method = 'weight' AND v_total_weight > 0 THEN
      IF v_line_weight > 0 THEN v_last_eligible_idx := v_idx; END IF;
    ELSIF v_subtotal > 0 THEN
      IF v_line_etb > 0 THEN v_last_eligible_idx := v_idx; END IF;
    ELSE
      v_last_eligible_idx := v_idx;
    END IF;
  END LOOP;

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
    v_freight, v_customs, v_clearing, v_port, v_other,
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
      v_cost_vat := GREATEST(0, ROUND(COALESCE((v_cl ->> 'vatInputEtb')::numeric, (v_cl ->> 'vat_input_etb')::numeric, 0), 2));
      v_cost_cur := COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(COALESCE(v_cl ->> 'currency', ''))), ''), 'ETB');
      IF v_cost_cur NOT IN ('USD', 'EUR', 'CNY', 'AED', 'ETB') THEN
        v_cost_cur := 'ETB';
      END IF;

      IF v_cost_amt > 0 THEN
        INSERT INTO public.purchase_order_cost_lines (
          purchase_order_id, cost_type, description, amount_etb, vat_input_etb, currency,
          foreign_amount, exchange_rate, allocation_method, created_by_uid
        )
        VALUES (
          v_po_id, v_cost_type, pg_catalog.btrim(COALESCE(v_cl ->> 'description', v_cost_type)),
          v_cost_amt, v_cost_vat, v_cost_cur, v_cost_fx, v_cost_rate, v_method, v_actor_uid
        );
      END IF;
    END LOOP;
  END IF;

  -- Pass 2: Allocate overhead with exact remainder rule so SUM(line_landed_total_etb) === v_total_landed
  v_idx := 0;
  v_alloc_sum := 0;
  FOR v_item IN SELECT * FROM pg_catalog.jsonb_array_elements(p_items)
  LOOP
    v_idx := v_idx + 1;
    SELECT * INTO v_prod FROM public.products WHERE id = (v_item ->> 'productId')::uuid;
    v_qty := GREATEST(1, COALESCE((v_item ->> 'quantity')::integer, 1));
    v_unit_fx := GREATEST(0, ROUND(COALESCE((v_item ->> 'unitForeignCost')::numeric, 0), 4));
    v_line_etb := ROUND(v_qty * v_unit_fx * v_rate, 2);
    v_line_weight := ROUND(v_qty * COALESCE(NULLIF((v_item ->> 'unitWeightKg')::numeric, 0), v_prod.weight_kg, 0), 3);

    IF v_idx = v_last_eligible_idx THEN
      v_line_overhead := ROUND(v_overhead - v_alloc_sum, 2);
    ELSIF v_method = 'weight' AND v_total_weight > 0 THEN
      IF v_line_weight > 0 THEN
        v_share := v_line_weight / v_total_weight;
        v_line_overhead := ROUND(v_overhead * v_share, 2);
      ELSE
        v_line_overhead := 0;
      END IF;
    ELSIF v_subtotal > 0 THEN
      IF v_line_etb > 0 THEN
        v_share := v_line_etb / v_subtotal;
        v_line_overhead := ROUND(v_overhead * v_share, 2);
      ELSE
        v_line_overhead := 0;
      END IF;
    ELSE
      v_line_overhead := ROUND(v_overhead / v_item_count, 2);
    END IF;

    v_alloc_sum := ROUND(v_alloc_sum + v_line_overhead, 2);
    v_line_landed_total := ROUND(v_line_etb + v_line_overhead, 2);
    v_unit_landed := ROUND(v_line_landed_total / v_qty, 2);

    INSERT INTO public.purchase_order_lines (
      purchase_order_id, product_id, quantity, received_quantity, unit_foreign_cost,
      unit_landed_cost_etb, allocated_overhead_etb, line_landed_total_etb, received_landed_etb
    )
    VALUES (
      v_po_id, v_prod.id, v_qty, 0, v_unit_fx,
      v_unit_landed, v_line_overhead, v_line_landed_total, 0
    );
  END LOOP;

  UPDATE public.suppliers
  SET total_payable_etb = ROUND(total_payable_etb + v_subtotal, 2),
      updated_at = now()
  WHERE id = v_sup.id;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'PO_CREATED', 'purchase_order', v_po_id::text,
      pg_catalog.format('Created import PO %s from %s (%s allocation, Merch AP ETB %s, Landed ETB %s)', v_po_number, v_sup.name, v_method, v_subtotal, v_total_landed),
      pg_catalog.jsonb_build_object(
        'po_number', v_po_number,
        'allocation_method', v_method,
        'foreign_total', v_foreign_total,
        'subtotal_etb', v_subtotal,
        'overhead_etb', v_overhead,
        'vat_input_etb', v_vat_input_total,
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
    'vat_input_etb', v_vat_input_total,
    'total_landed_cost_etb', v_total_landed
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_purchase_order_v2_server(uuid, text, numeric, text, text, jsonb, jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_order_v2_server(uuid, text, numeric, text, text, jsonb, jsonb, text) TO authenticated;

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
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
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
    'vat_input_etb', cl.vat_input_etb,
    'paid_amount_etb', cl.paid_amount_etb,
    'paid_vat_input_etb', cl.paid_vat_input_etb,
    'paid_at', cl.paid_at,
    'payment_account', cl.payment_account,
    'payment_reference', cl.payment_reference,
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
    'allocated_overhead_etb', CASE
      WHEN pol.line_landed_total_etb > 0 THEN pol.allocated_overhead_etb
      ELSE ROUND((pol.quantity * pol.unit_landed_cost_etb) - (pol.quantity * pol.unit_foreign_cost * v_po.exchange_rate_to_etb), 2)
    END,
    'unit_landed_cost_etb', pol.unit_landed_cost_etb,
    'line_landed_total_etb', CASE
      WHEN pol.line_landed_total_etb > 0 THEN pol.line_landed_total_etb
      ELSE ROUND(pol.quantity * pol.unit_landed_cost_etb, 2)
    END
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
    'merchandise_etb', grn.merchandise_etb,
    'overhead_etb', grn.overhead_etb,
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
  v_sn_idx integer;
  v_sn_base numeric(14,2);
  v_sn_cost numeric(14,2);
  v_existing_qty integer;
  v_prior_exact numeric(18,6);
  v_new_exact numeric(18,6);
  v_new_weighted_cost numeric(14,2);
  v_line_target_total numeric(14,2);
  v_line_landed numeric(14,2);
  v_line_unit_display numeric(14,2);
  v_line_merch numeric(14,2);
  v_receipt_total numeric(14,2) := 0;
  v_receipt_merch numeric(14,2) := 0;
  v_receipt_overhead numeric(14,2) := 0;
  v_prior_merch numeric(14,2) := 0;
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
    receipt_number, purchase_order_id, warehouse_id, received_date,
    subtotal_landed_etb, merchandise_etb, overhead_etb, notes, received_by_uid
  )
  VALUES (
    v_grn_number, v_po.id, v_po.warehouse_id, v_date,
    0, 0, 0, pg_catalog.btrim(COALESCE(p_notes, '')), v_actor_uid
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

    -- Line landed amount with deterministic remainder on completing GRN so partial receipts sum to line_landed_total_etb exactly
    v_line_target_total := CASE
      WHEN COALESCE(v_line.line_landed_total_etb, 0) > 0 THEN v_line.line_landed_total_etb
      ELSE ROUND(v_line.quantity * v_line.unit_landed_cost_etb, 2)
    END;

    IF (v_line.received_quantity + v_qty_now) = v_line.quantity THEN
      v_line_landed := GREATEST(0, ROUND(v_line_target_total - COALESCE(v_line.received_landed_etb, 0), 2));
    ELSE
      v_line_landed := ROUND(v_line_target_total * v_qty_now / v_line.quantity, 2);
    END IF;

    v_line_unit_display := ROUND(v_line_landed / v_qty_now, 2);
    v_prior_exact := COALESCE(v_prod.purchase_cost_exact_etb, v_prod.purchase_cost_etb, 0);

    IF (GREATEST(0, v_existing_qty) + v_qty_now) > 0 THEN
      v_new_exact := ((GREATEST(0, v_existing_qty) * v_prior_exact) + v_line_landed)
        / (GREATEST(0, v_existing_qty) + v_qty_now);
    ELSE
      v_new_exact := v_line_landed / v_qty_now;
    END IF;
    v_new_weighted_cost := ROUND(v_new_exact, 2);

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

      -- Remainder rule on serialized units so SUM(serial.purchase_cost_etb) === v_line_landed
      v_sn_base := ROUND(v_line_landed / v_qty_now, 2);
      v_sn_idx := 0;

      FOREACH v_sn IN ARRAY v_clean_serials
      LOOP
        IF pg_catalog.length(v_sn) < 3 THEN
          RAISE EXCEPTION 'INVALID_FORMAT';
        END IF;
        v_sn_idx := v_sn_idx + 1;
        v_sn_cost := CASE
          WHEN v_sn_idx = v_qty_now THEN GREATEST(0, ROUND(v_line_landed - ((v_qty_now - 1) * v_sn_base), 2))
          ELSE v_sn_base
        END;

        INSERT INTO public.serial_numbers (
          serial_no, product_id, warehouse_id, status, purchase_cost_etb,
          supplier_po_id, notes, created_by_uid
        )
        VALUES (
          v_sn, v_prod.id, v_po.warehouse_id, 'in_stock', v_sn_cost,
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
          received_quantity = received_quantity + v_qty_now,
          received_landed_etb = ROUND(COALESCE(received_landed_etb, 0) + v_line_landed, 2)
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
      SET received_quantity = received_quantity + v_qty_now,
          received_landed_etb = ROUND(COALESCE(received_landed_etb, 0) + v_line_landed, 2)
      WHERE id = v_line.id;
    END IF;

    v_line_merch := LEAST(v_line_landed, ROUND(v_qty_now * v_line.unit_foreign_cost * v_po.exchange_rate_to_etb, 2));
    v_receipt_total := ROUND(v_receipt_total + v_line_landed, 2);
    v_receipt_merch := ROUND(v_receipt_merch + v_line_merch, 2);

    INSERT INTO public.purchase_order_receipt_lines (
      receipt_id, po_line_id, product_id, quantity_received,
      unit_landed_cost_etb, line_landed_cost_etb, serial_numbers
    )
    VALUES (
      v_grn_id, v_line.id, v_prod.id, v_qty_now,
      v_line_unit_display, v_line_landed, pg_catalog.to_jsonb(v_clean_serials)
    );

    UPDATE public.products
    SET purchase_cost_exact_etb = v_new_exact,
        purchase_cost_etb = v_new_weighted_cost,
        landed_cost_etb = v_line_unit_display,
        updated_at = now()
    WHERE id = v_prod.id;
  END LOOP;

  IF v_receipt_total <= 0 AND NOT EXISTS (SELECT 1 FROM public.purchase_order_receipt_lines WHERE receipt_id = v_grn_id) THEN
    RAISE EXCEPTION 'NO_QUANTITIES_RECEIVED';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.purchase_order_lines
    WHERE purchase_order_id = v_po.id AND received_quantity < quantity
  ) INTO v_any_open;

  v_next_status := CASE WHEN v_any_open THEN 'Partially Received' ELSE 'Received' END;

  SELECT COALESCE(ROUND(SUM(merchandise_etb), 2), 0)
  INTO v_prior_merch
  FROM public.purchase_order_receipts
  WHERE purchase_order_id = v_po.id AND id <> v_grn_id;

  IF NOT v_any_open THEN
    v_receipt_merch := LEAST(v_receipt_total, GREATEST(0, ROUND(v_po.subtotal_etb - v_prior_merch, 2)));
  ELSE
    v_receipt_merch := LEAST(v_receipt_total, GREATEST(0, LEAST(v_receipt_merch, ROUND(v_po.subtotal_etb - v_prior_merch, 2))));
  END IF;
  v_receipt_overhead := GREATEST(0, ROUND(v_receipt_total - v_receipt_merch, 2));

  UPDATE public.purchase_order_receipts
  SET subtotal_landed_etb = v_receipt_total,
      merchandise_etb = v_receipt_merch,
      overhead_etb = v_receipt_overhead
  WHERE id = v_grn_id;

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
    VALUES (v_je_id, '1400', 'Inventory Asset', v_receipt_total, 0);

    IF v_receipt_merch > 0 THEN
      INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
      VALUES (v_je_id, '2000', 'Accounts Payable', 0, v_receipt_merch);
    END IF;

    IF v_receipt_overhead > 0 THEN
      INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
      VALUES (v_je_id, '2050', 'Accrued Import Costs', 0, v_receipt_overhead);
    END IF;
  END IF;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      CASE WHEN v_next_status = 'Received' THEN 'PO_RECEIVED' ELSE 'PO_PARTIAL_RECEIVED' END,
      'purchase_order', v_po.id::text,
      pg_catalog.format('Received %s for PO %s (%s, Merch AP ETB %s, Accrued Import ETB %s)', v_grn_number, v_po.po_number, v_next_status, v_receipt_merch, v_receipt_overhead),
      pg_catalog.jsonb_build_object(
        'po_number', v_po.po_number,
        'receipt_number', v_grn_number,
        'status', v_next_status,
        'receipt_landed_etb', v_receipt_total,
        'merchandise_etb', v_receipt_merch,
        'overhead_etb', v_receipt_overhead,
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
    'merchandise_etb', v_receipt_merch,
    'overhead_etb', v_receipt_overhead,
    'journal_entry_number', v_je_number
  );
END;
$$;

REVOKE ALL ON FUNCTION public.receive_purchase_order_partial_server(uuid, jsonb, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.receive_purchase_order_partial_server(uuid, jsonb, date, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. Exact COGS, Credit-Note Restock Cost & Valuation Report Parity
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
  v_exact_cost numeric(18,6);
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

    v_exact_cost := COALESCE(NULLIF(v_prod.purchase_cost_exact_etb, 0), NULLIF(v_prod.purchase_cost_etb, 0), v_prod.landed_cost_etb, 0);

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
      unit_cost_etb, unit_cost_exact_etb, serial_numbers, warranty_months, line_total_etb
    )
    VALUES (
      v_sale_id, v_prod.id, v_wh_id, v_qty, v_unit_price,
      ROUND(v_exact_cost, 2), v_exact_cost,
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

REVOKE ALL ON FUNCTION public.save_sale_draft(text, uuid, jsonb, boolean, numeric, uuid, text, text, boolean, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_sale_draft(text, uuid, jsonb, boolean, numeric, uuid, text, text, boolean, uuid, text) TO authenticated;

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
  v_exact_cost numeric(18,6);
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

  PERFORM public._assert_period_open(CURRENT_DATE);
  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  v_w_mode := COALESCE(v_settings.warranty_start_mode, 'sale');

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

    v_exact_cost := COALESCE(
      NULLIF(v_prod.purchase_cost_exact_etb, 0),
      NULLIF(v_prod.purchase_cost_etb, 0),
      NULLIF(v_line.unit_cost_exact_etb, 0),
      NULLIF(v_line.unit_cost_etb, 0),
      v_prod.landed_cost_etb,
      0
    );
    v_unit_cost := ROUND(v_exact_cost, 2);

    IF v_line.unit_cost_exact_etb IS DISTINCT FROM v_exact_cost OR v_line.unit_cost_etb IS DISTINCT FROM v_unit_cost THEN
      UPDATE public.sale_lines
      SET unit_cost_exact_etb = v_exact_cost,
          unit_cost_etb = v_unit_cost
      WHERE id = v_line.id;
    END IF;

    v_total_cogs := ROUND(v_total_cogs + ROUND(v_line.quantity * v_exact_cost, 2), 2);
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
    VALUES (v_je_id, '2200', 'VAT collected', 0, v_sale.tax_amount_etb);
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

REVOKE ALL ON FUNCTION public.finalize_invoice(uuid, numeric, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finalize_invoice(uuid, numeric, text, text, text) TO authenticated;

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
  v_exact_cost numeric(18,6);
  v_unit_cost numeric(14,2);
  v_existing_qty integer;
  v_restocked_qty integer;
  v_prior_exact numeric(18,6);
  v_new_exact numeric(18,6);
  v_line_cogs numeric(14,2);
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

  PERFORM public._assert_period_open(CURRENT_DATE);
  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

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

    -- Restock MUST use the exact original sale-line cost (which credited 1400 / debited 5000)
    v_exact_cost := COALESCE(
      NULLIF(v_line.unit_cost_exact_etb, 0),
      NULLIF(v_line.unit_cost_etb, 0),
      NULLIF(v_prod.purchase_cost_exact_etb, 0),
      NULLIF(v_prod.purchase_cost_etb, 0),
      v_prod.landed_cost_etb,
      0
    );
    v_unit_cost := ROUND(v_exact_cost, 2);
    v_wh_id := COALESCE(v_line.warehouse_id, v_prod.default_warehouse_id, public._resolve_warehouse_id('Kaliti Main Hub'));

    INSERT INTO public.credit_note_lines (
      credit_note_id, product_id, warehouse_id, quantity, unit_price_etb,
      unit_cost_etb, serial_numbers, line_total_etb
    )
    VALUES (
      v_cn_id, v_line.product_id, v_wh_id, v_line.quantity, v_line.unit_price_etb,
      v_unit_cost, v_line.serial_numbers, v_line.line_total_etb
    );

    v_restocked_qty := 0;
    IF COALESCE(p_restock, true) THEN
      SELECT COALESCE(SUM(CASE
        WHEN movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
        THEN quantity_delta ELSE 0 END), 0)::integer
      INTO v_existing_qty
      FROM public.stock_movements
      WHERE product_id = v_prod.id;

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
            v_restocked_qty := v_restocked_qty + 1;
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
        v_restocked_qty := v_line.quantity;
      END IF;

      -- Recompute product weighted-average cost on restock so Inventory Valuation matches GL 1400
      IF v_restocked_qty > 0 THEN
        v_line_cogs := ROUND(v_restocked_qty * v_exact_cost, 2);
        v_total_cogs := ROUND(v_total_cogs + v_line_cogs, 2);
        v_prior_exact := COALESCE(v_prod.purchase_cost_exact_etb, v_prod.purchase_cost_etb, 0);

        IF (GREATEST(0, v_existing_qty) + v_restocked_qty) > 0 THEN
          v_new_exact := ((GREATEST(0, v_existing_qty) * v_prior_exact) + (v_restocked_qty * v_exact_cost))
            / (GREATEST(0, v_existing_qty) + v_restocked_qty);
        ELSE
          v_new_exact := v_exact_cost;
        END IF;

        UPDATE public.products
        SET purchase_cost_exact_etb = v_new_exact,
            purchase_cost_etb = ROUND(v_new_exact, 2),
            updated_at = now()
        WHERE id = v_prod.id;
      END IF;
    END IF;
  END LOOP;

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
    VALUES (v_je_id, '2200', 'VAT collected', v_sale.tax_amount_etb, 0);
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
      'restocked', COALESCE(p_restock, true),
      'restocked_cogs_etb', v_total_cogs
    )
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN pg_catalog.jsonb_build_object(
    'id', v_cn_id,
    'credit_note_number', v_cn_number,
    'original_sale_id', v_sale.id,
    'journal_entry_number', v_je_number,
    'total_amount_etb', v_sale.total_amount_etb,
    'restocked_cogs_etb', v_total_cogs
  );
END;
$$;

REVOKE ALL ON FUNCTION public.issue_credit_note(uuid, text, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.issue_credit_note(uuid, text, text, boolean) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_inventory_valuation_report_server(
  p_as_of_date date DEFAULT CURRENT_DATE
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_as_of date := COALESCE(p_as_of_date, CURRENT_DATE);
  v_gl_inventory numeric(14,2) := 0;
  v_subledger_total numeric(14,2) := 0;
  v_total_units integer := 0;
  v_variance numeric(14,2) := 0;
  v_rows jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  SELECT COALESCE(ROUND(SUM(jl.debit_etb - jl.credit_etb), 2), 0)
  INTO v_gl_inventory
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  WHERE jl.account_code = '1400'
    AND je.entry_date <= v_as_of;

  WITH wh_bal AS (
    SELECT
      sm.product_id,
      sm.warehouse_id,
      COALESCE(SUM(CASE
        WHEN sm.movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
        THEN sm.quantity_delta ELSE 0 END), 0)::integer AS qty_on_hand
    FROM public.stock_movements sm
    WHERE (p_as_of_date IS NULL OR sm.created_at::date <= v_as_of)
    GROUP BY sm.product_id, sm.warehouse_id
  ),
  valued AS (
    SELECT
      wb.product_id,
      p.name AS product_name,
      p.model_number,
      wb.warehouse_id,
      w.code AS warehouse_code,
      w.name AS warehouse_name,
      wb.qty_on_hand,
      ROUND(COALESCE(p.purchase_cost_exact_etb, p.purchase_cost_etb), 2) AS weighted_unit_cost_etb,
      ROUND(wb.qty_on_hand * COALESCE(p.purchase_cost_exact_etb, p.purchase_cost_etb), 2) AS total_value_etb
    FROM wh_bal wb
    JOIN public.products p ON p.id = wb.product_id
    JOIN public.warehouses w ON w.id = wb.warehouse_id
    WHERE wb.qty_on_hand <> 0
  )
  SELECT
    COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'product_id', product_id,
      'product_name', product_name,
      'model_number', model_number,
      'warehouse_id', warehouse_id,
      'warehouse_code', warehouse_code,
      'warehouse_name', warehouse_name,
      'quantity_on_hand', qty_on_hand,
      'weighted_unit_cost_etb', weighted_unit_cost_etb,
      'total_value_etb', total_value_etb
    ) ORDER BY product_name ASC, warehouse_code ASC), '[]'::jsonb),
    COALESCE(SUM(qty_on_hand), 0)::integer,
    COALESCE(ROUND(SUM(total_value_etb), 2), 0)
  INTO v_rows, v_total_units, v_subledger_total
  FROM valued;

  v_variance := ROUND(v_gl_inventory - v_subledger_total, 2);

  RETURN pg_catalog.jsonb_build_object(
    'as_of_date', v_as_of,
    'gl_inventory_etb', v_gl_inventory,
    'subledger_total_etb', v_subledger_total,
    'variance_etb', v_variance,
    'has_variance', (ABS(v_variance) > 0.05),
    'total_units', v_total_units,
    'rows', v_rows
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_inventory_valuation_report_server(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_inventory_valuation_report_server(date) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_accounting_reconciliation_server()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_tb_debit numeric(14,2) := 0;
  v_tb_credit numeric(14,2) := 0;
  v_je_ar numeric(14,2) := 0;
  v_sub_ar numeric(14,2) := 0;
  v_je_vat numeric(14,2) := 0;
  v_sub_vat numeric(14,2) := 0;
  v_je_vat_in numeric(14,2) := 0;
  v_sub_vat_in numeric(14,2) := 0;
  v_je_cash_bank numeric(14,2) := 0;
  v_sub_cash_bank numeric(14,2) := 0;
  v_je_inv numeric(14,2) := 0;
  v_sub_inv numeric(14,2) := 0;
  v_je_net_rev numeric(14,2) := 0;
  v_sub_net_rev numeric(14,2) := 0;
  v_je_exp numeric(14,2) := 0;
  v_sub_exp numeric(14,2) := 0;
  v_je_ap numeric(14,2) := 0;
  v_sub_ap numeric(14,2) := 0;
  v_je_accrued_imp numeric(14,2) := 0;
  v_sub_accrued_imp numeric(14,2) := 0;
  v_checks jsonb;
  v_all_ok boolean;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  SELECT
    COALESCE(ROUND(SUM(jl.debit_etb), 2), 0),
    COALESCE(ROUND(SUM(jl.credit_etb), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1200' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '2200' THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1350' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code IN ('1010', '1020') THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1400' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code IN ('4000', '4100') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'expense' AND jl.account_code <> '6300' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '2000' THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '2050' THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0)
  INTO v_tb_debit, v_tb_credit, v_je_ar, v_je_vat, v_je_vat_in, v_je_cash_bank, v_je_inv, v_je_net_rev, v_je_exp, v_je_ap, v_je_accrued_imp
  FROM public.journal_lines jl
  JOIN public.chart_of_accounts coa ON coa.code = jl.account_code;

  SELECT COALESCE(ROUND(SUM(GREATEST(0, total_amount_etb - paid_amount_etb)), 2), 0)
  INTO v_sub_ar
  FROM public.sales
  WHERE doc_type = 'Invoice' AND status = 'finalized';

  SELECT
    COALESCE((SELECT ROUND(SUM(tax_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status IN ('finalized', 'credited')), 0)
    - COALESCE((SELECT ROUND(SUM(tax_amount_etb), 2) FROM public.credit_notes), 0)
  INTO v_sub_vat;
  v_sub_vat := ROUND(v_sub_vat, 2);

  SELECT
    COALESCE((SELECT ROUND(SUM(vat_input_etb), 2) FROM public.expenses), 0)
    + COALESCE((SELECT ROUND(SUM(paid_vat_input_etb), 2) FROM public.purchase_order_cost_lines), 0)
  INTO v_sub_vat_in;
  v_sub_vat_in := ROUND(v_sub_vat_in, 2);

  SELECT COALESCE(ROUND(SUM(
    CASE
      WHEN entry_type = 'Inflow' THEN amount_etb
      ELSE -amount_etb
    END
  ), 2), 0)
  INTO v_sub_cash_bank
  FROM public.cash_bank_ledger;

  WITH prod_qty AS (
    SELECT
      sm.product_id,
      COALESCE(SUM(CASE
        WHEN sm.movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
        THEN sm.quantity_delta ELSE 0 END), 0)::integer AS qty_on_hand
    FROM public.stock_movements sm
    GROUP BY sm.product_id
  )
  SELECT COALESCE(ROUND(SUM(ROUND(pq.qty_on_hand * COALESCE(p.purchase_cost_exact_etb, p.purchase_cost_etb), 2)), 2), 0)
  INTO v_sub_inv
  FROM prod_qty pq
  JOIN public.products p ON p.id = pq.product_id
  WHERE pq.qty_on_hand <> 0;

  SELECT
    COALESCE((SELECT ROUND(SUM(total_amount_etb - tax_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status IN ('finalized', 'credited')), 0)
    - COALESCE((SELECT ROUND(SUM(subtotal_etb), 2) FROM public.credit_notes), 0)
  INTO v_sub_net_rev;
  v_sub_net_rev := ROUND(v_sub_net_rev, 2);

  SELECT COALESCE(ROUND(SUM(amount_etb), 2), 0) INTO v_sub_exp FROM public.expenses;

  SELECT
    (
      COALESCE((
        SELECT ROUND(SUM(
          CASE WHEN por.merchandise_etb = 0 AND por.overhead_etb = 0 THEN por.subtotal_landed_etb ELSE por.merchandise_etb END
        ), 2)
        FROM public.purchase_order_receipts por
      ), 0)
      + COALESCE((
        SELECT ROUND(SUM(pol.received_quantity * pol.unit_landed_cost_etb), 2)
        FROM public.purchase_order_lines pol
        JOIN public.purchase_orders po ON po.id = pol.purchase_order_id
        WHERE NOT EXISTS (
          SELECT 1 FROM public.purchase_order_receipts por WHERE por.purchase_order_id = po.id
        )
      ), 0)
    )
    - COALESCE((SELECT ROUND(SUM(paid_amount_etb), 2) FROM public.purchase_orders), 0)
  INTO v_sub_ap;
  v_sub_ap := ROUND(v_sub_ap, 2);

  SELECT
    COALESCE((SELECT ROUND(SUM(overhead_etb), 2) FROM public.purchase_order_receipts), 0)
    - COALESCE((SELECT ROUND(SUM(paid_amount_etb), 2) FROM public.purchase_order_cost_lines), 0)
  INTO v_sub_accrued_imp;
  v_sub_accrued_imp := ROUND(v_sub_accrued_imp, 2);

  v_checks := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object(
      'key', 'trial_balance',
      'label', 'Journal Trial Balance (Debits = Credits)',
      'journal_etb', v_tb_debit,
      'subledger_etb', v_tb_credit,
      'variance_etb', ROUND(v_tb_debit - v_tb_credit, 2),
      'matched', (v_tb_debit = v_tb_credit)
    ),
    pg_catalog.jsonb_build_object(
      'key', 'accounts_receivable',
      'label', 'Accounts Receivable (1200) vs Open Invoices',
      'journal_etb', v_je_ar,
      'subledger_etb', v_sub_ar,
      'variance_etb', ROUND(v_je_ar - v_sub_ar, 2),
      'matched', (ABS(v_je_ar - v_sub_ar) <= 0.05)
    ),
    pg_catalog.jsonb_build_object(
      'key', 'vat_output',
      'label', 'VAT collected (2200) vs Net Invoiced VAT',
      'journal_etb', v_je_vat,
      'subledger_etb', v_sub_vat,
      'variance_etb', ROUND(v_je_vat - v_sub_vat, 2),
      'matched', (ABS(v_je_vat - v_sub_vat) <= 0.05)
    ),
    pg_catalog.jsonb_build_object(
      'key', 'vat_input',
      'label', 'VAT Input (1350) vs Recoverable VAT Paid',
      'journal_etb', v_je_vat_in,
      'subledger_etb', v_sub_vat_in,
      'variance_etb', ROUND(v_je_vat_in - v_sub_vat_in, 2),
      'matched', (ABS(v_je_vat_in - v_sub_vat_in) <= 0.05)
    ),
    pg_catalog.jsonb_build_object(
      'key', 'cash_bank',
      'label', 'Cash & Bank (1010+1020) vs Cash/Bank Ledger',
      'journal_etb', v_je_cash_bank,
      'subledger_etb', v_sub_cash_bank,
      'variance_etb', ROUND(v_je_cash_bank - v_sub_cash_bank, 2),
      'matched', (ABS(v_je_cash_bank - v_sub_cash_bank) <= 0.05)
    ),
    pg_catalog.jsonb_build_object(
      'key', 'inventory_valuation',
      'label', 'Inventory Asset (1400) vs Stock Ledger Weighted Valuation',
      'journal_etb', v_je_inv,
      'subledger_etb', v_sub_inv,
      'variance_etb', ROUND(v_je_inv - v_sub_inv, 2),
      'matched', (ABS(v_je_inv - v_sub_inv) <= 0.05)
    ),
    pg_catalog.jsonb_build_object(
      'key', 'net_sales_revenue',
      'label', 'Net Equipment Revenue (4000-4100) vs Invoices Net of Credit Notes',
      'journal_etb', v_je_net_rev,
      'subledger_etb', v_sub_net_rev,
      'variance_etb', ROUND(v_je_net_rev - v_sub_net_rev, 2),
      'matched', (ABS(v_je_net_rev - v_sub_net_rev) <= 0.05)
    ),
    pg_catalog.jsonb_build_object(
      'key', 'operating_expenses',
      'label', 'Operating Expense Accounts (6000-6299) vs Expenses Sub-ledger',
      'journal_etb', v_je_exp,
      'subledger_etb', v_sub_exp,
      'variance_etb', ROUND(v_je_exp - v_sub_exp, 2),
      'matched', (ABS(v_je_exp - v_sub_exp) <= 0.05)
    ),
    pg_catalog.jsonb_build_object(
      'key', 'accounts_payable',
      'label', 'Accounts Payable (2000) vs Received Supplier FOB Payables Net of Settlements',
      'journal_etb', v_je_ap,
      'subledger_etb', v_sub_ap,
      'variance_etb', ROUND(v_je_ap - v_sub_ap, 2),
      'matched', (ABS(v_je_ap - v_sub_ap) <= 0.05)
    ),
    pg_catalog.jsonb_build_object(
      'key', 'accrued_import_costs',
      'label', 'Accrued Import Costs (2050) vs Unpaid PO Freight/Duty/Clearing',
      'journal_etb', v_je_accrued_imp,
      'subledger_etb', v_sub_accrued_imp,
      'variance_etb', ROUND(v_je_accrued_imp - v_sub_accrued_imp, 2),
      'matched', (ABS(v_je_accrued_imp - v_sub_accrued_imp) <= 0.05)
    )
  );

  v_all_ok := (v_tb_debit = v_tb_credit)
    AND ABS(v_je_ar - v_sub_ar) <= 0.05
    AND ABS(v_je_vat - v_sub_vat) <= 0.05
    AND ABS(v_je_vat_in - v_sub_vat_in) <= 0.05
    AND ABS(v_je_cash_bank - v_sub_cash_bank) <= 0.05
    AND ABS(v_je_inv - v_sub_inv) <= 0.05
    AND ABS(v_je_net_rev - v_sub_net_rev) <= 0.05
    AND ABS(v_je_exp - v_sub_exp) <= 0.05
    AND ABS(v_je_ap - v_sub_ap) <= 0.05
    AND ABS(v_je_accrued_imp - v_sub_accrued_imp) <= 0.05;

  RETURN pg_catalog.jsonb_build_object(
    'checked_at', now(),
    'overall_status', CASE WHEN v_all_ok THEN 'matched' ELSE 'variance_detected' END,
    'is_reconciled', v_all_ok,
    'checks', v_checks
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_accounting_reconciliation_server() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_accounting_reconciliation_server() TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. Backup Export & Restore Parity for 019 Columns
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
      'Generated full encrypted ERP backup snapshot (Migration 019)',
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
        'Restored encrypted backup snapshot into workspace (Migration 019)',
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
-- ===== 020_access_requests_and_security.sql =====
-- ============================================================================
-- BEU ERP - Phase 6 Migration 020: Moderated Access Requests & Public Entry Security
-- Builds strictly on migrations 001-019 without modifying applied migrations.
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Access Requests & Server Rate-Limit Tables (Zero Client Direct Access)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.access_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  full_name text NOT NULL CHECK (char_length(pg_catalog.btrim(full_name)) >= 2 AND char_length(full_name) <= 120),
  phone_enc bytea,
  phone_last4 text NOT NULL DEFAULT '',
  phone_hash text NOT NULL DEFAULT '',
  email text NOT NULL DEFAULT '',
  requested_department text NOT NULL DEFAULT '',
  message text NOT NULL DEFAULT '',
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected')),
  created_at timestamptz NOT NULL DEFAULT now(),
  decided_by uuid REFERENCES auth.users(id),
  decided_at timestamptz,
  decision_note text NOT NULL DEFAULT '',
  provisioned_user_id uuid REFERENCES auth.users(id)
);

CREATE INDEX IF NOT EXISTS idx_access_requests_status_created
  ON public.access_requests (status, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_access_requests_phone_hash
  ON public.access_requests (phone_hash)
  WHERE phone_hash <> '';
CREATE INDEX IF NOT EXISTS idx_access_requests_email_lower
  ON public.access_requests (lower(email))
  WHERE email <> '';

REVOKE ALL ON public.access_requests FROM PUBLIC, anon, authenticated;
ALTER TABLE public.access_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.access_requests FORCE ROW LEVEL SECURITY;

CREATE TABLE IF NOT EXISTS public.access_request_rate_limits (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  limit_key text NOT NULL,
  limit_type text NOT NULL CHECK (limit_type IN ('ip', 'email', 'phone')),
  attempted_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_access_request_rl_key_time
  ON public.access_request_rate_limits (limit_key, attempted_at DESC);

REVOKE ALL ON public.access_request_rate_limits FROM PUBLIC, anon, authenticated;
ALTER TABLE public.access_request_rate_limits ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.access_request_rate_limits FORCE ROW LEVEL SECURITY;

-- ----------------------------------------------------------------------------
-- 2. Service-Role-Only Submission RPC (Rate-Limit + PII Encryption + Generic Result)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.submit_access_request_server(
  p_full_name text,
  p_phone text DEFAULT '',
  p_email text DEFAULT '',
  p_requested_department text DEFAULT '',
  p_message text DEFAULT '',
  p_ip_hash text DEFAULT '',
  p_phone_hash text DEFAULT '',
  p_email_hash text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_full_name text := pg_catalog.btrim(COALESCE(p_full_name, ''));
  v_clean_phone text := pg_catalog.btrim(COALESCE(p_phone, ''));
  v_clean_email text := lower(pg_catalog.btrim(COALESCE(p_email, '')));
  v_dept text := pg_catalog.btrim(COALESCE(p_requested_department, ''));
  v_msg text := pg_catalog.btrim(COALESCE(p_message, ''));
  v_ip_hash text := pg_catalog.btrim(COALESCE(p_ip_hash, ''));
  v_phone_hash text := pg_catalog.btrim(COALESCE(p_phone_hash, ''));
  v_email_hash text := pg_catalog.btrim(COALESCE(p_email_hash, ''));
  v_phone_digits text;
  v_phone_last4 text := '';
  v_phone_enc bytea := NULL;
  v_ip_count integer := 0;
  v_phone_count integer := 0;
  v_email_count integer := 0;
  v_exists_staff_or_pending boolean := false;
  v_new_id uuid;
BEGIN
  IF char_length(v_full_name) < 2 OR char_length(v_full_name) > 120 THEN
    RAISE EXCEPTION 'INVALID_FULL_NAME';
  END IF;

  IF v_clean_phone = '' AND v_clean_email = '' THEN
    RAISE EXCEPTION 'CONTACT_REQUIRED';
  END IF;

  IF char_length(v_msg) > 500 THEN
    v_msg := pg_catalog.left(v_msg, 500);
  END IF;

  IF v_ip_hash <> '' THEN
    SELECT count(*)::integer INTO v_ip_count
    FROM public.access_request_rate_limits
    WHERE limit_type = 'ip'
      AND limit_key = v_ip_hash
      AND attempted_at >= now() - interval '1 hour';

    IF v_ip_count >= 5 THEN
      RETURN pg_catalog.jsonb_build_object('ok', false, 'rate_limited', true);
    END IF;
  END IF;

  IF v_phone_hash <> '' THEN
    SELECT count(*)::integer INTO v_phone_count
    FROM public.access_request_rate_limits
    WHERE limit_type = 'phone'
      AND limit_key = v_phone_hash
      AND attempted_at >= now() - interval '24 hours';

    IF v_phone_count >= 3 THEN
      RETURN pg_catalog.jsonb_build_object('ok', false, 'rate_limited', true);
    END IF;
  END IF;

  IF v_email_hash <> '' THEN
    SELECT count(*)::integer INTO v_email_count
    FROM public.access_request_rate_limits
    WHERE limit_type = 'email'
      AND limit_key = v_email_hash
      AND attempted_at >= now() - interval '24 hours';

    IF v_email_count >= 3 THEN
      RETURN pg_catalog.jsonb_build_object('ok', false, 'rate_limited', true);
    END IF;
  END IF;

  IF v_ip_hash <> '' THEN
    INSERT INTO public.access_request_rate_limits (limit_key, limit_type)
    VALUES (v_ip_hash, 'ip');
  END IF;
  IF v_phone_hash <> '' THEN
    INSERT INTO public.access_request_rate_limits (limit_key, limit_type)
    VALUES (v_phone_hash, 'phone');
  END IF;
  IF v_email_hash <> '' THEN
    INSERT INTO public.access_request_rate_limits (limit_key, limit_type)
    VALUES (v_email_hash, 'email');
  END IF;

  IF v_clean_phone <> '' THEN
    v_phone_digits := pg_catalog.regexp_replace(v_clean_phone, '[^0-9]', '', 'g');
    v_phone_last4 := pg_catalog.right(v_phone_digits, 4);
    v_phone_enc := public.encrypt_pii(v_clean_phone);
  END IF;

  -- Check existing active/suspended account or pending request without revealing existence
  SELECT (
    EXISTS (
      SELECT 1
      FROM public.profiles p
      WHERE (v_clean_email <> '' AND lower(COALESCE(p.email, '')) = v_clean_email)
         OR (
           v_clean_phone <> ''
           AND p.phone_last4 = v_phone_last4
           AND p.phone_enc IS NOT NULL
           AND public.decrypt_pii(p.phone_enc) = v_clean_phone
         )
    )
    OR EXISTS (
      SELECT 1
      FROM public.access_requests ar
      WHERE ar.status = 'pending'
        AND (
          (v_clean_email <> '' AND lower(ar.email) = v_clean_email)
          OR (v_phone_hash <> '' AND ar.phone_hash = v_phone_hash)
        )
    )
  ) INTO v_exists_staff_or_pending;

  IF v_exists_staff_or_pending THEN
    -- Return generic success without creating duplicate spam or leaking account state
    RETURN pg_catalog.jsonb_build_object('ok', true, 'rate_limited', false);
  END IF;

  INSERT INTO public.access_requests (
    full_name,
    phone_enc,
    phone_last4,
    phone_hash,
    email,
    requested_department,
    message,
    status
  )
  VALUES (
    v_full_name,
    v_phone_enc,
    v_phone_last4,
    v_phone_hash,
    v_clean_email,
    v_dept,
    v_msg,
    'pending'
  )
  RETURNING id INTO v_new_id;

  RETURN pg_catalog.jsonb_build_object(
    'ok', true,
    'rate_limited', false,
    'request_id', v_new_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.submit_access_request_server(text, text, text, text, text, text, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_access_request_server(text, text, text, text, text, text, text, text)
  TO service_role;

-- ----------------------------------------------------------------------------
-- 3. Super-Admin + MFA Access Request Moderation RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_access_requests_server()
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
    IF NOT public.is_active_staff() OR v_role <> 'super_admin' THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only super_admin may review access requests.';
    END IF;
    IF NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
  END IF;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', ar.id,
        'full_name', ar.full_name,
        'phone', COALESCE(
          public.decrypt_pii(ar.phone_enc),
          CASE WHEN ar.phone_last4 <> '' THEN '****' || ar.phone_last4 ELSE '' END
        ),
        'phone_last4', ar.phone_last4,
        'email', ar.email,
        'requested_department', ar.requested_department,
        'message', ar.message,
        'status', ar.status,
        'created_at', ar.created_at,
        'decided_by', ar.decided_by,
        'decided_by_name', COALESCE(dp.display_name, dp.email, ''),
        'decided_at', ar.decided_at,
        'decision_note', ar.decision_note,
        'provisioned_user_id', ar.provisioned_user_id
      )
      ORDER BY (ar.status = 'pending') DESC, ar.created_at DESC
    ),
    '[]'::jsonb
  ) INTO v_rows
  FROM public.access_requests ar
  LEFT JOIN public.profiles dp ON dp.id = ar.decided_by;

  RETURN v_rows;
END;
$$;

REVOKE ALL ON FUNCTION public.list_access_requests_server() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_access_requests_server() TO authenticated;

CREATE OR REPLACE FUNCTION public.reject_access_request_server(
  p_request_id uuid,
  p_note text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_actor_email text := 'system';
  v_req public.access_requests%ROWTYPE;
  v_clean_note text := pg_catalog.btrim(COALESCE(p_note, ''));
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role <> 'super_admin' THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only super_admin may reject access requests.';
    END IF;
    IF NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_actor_email FROM public.profiles WHERE id = v_uid;
  ELSE
    SELECT id, COALESCE(email, id::text) INTO v_uid, v_actor_email
    FROM public.profiles
    WHERE role = 'super_admin' AND status = 'active'
    ORDER BY created_at ASC
    LIMIT 1;
    v_role := 'super_admin';
  END IF;

  SELECT * INTO v_req
  FROM public.access_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ACCESS_REQUEST_NOT_FOUND';
  END IF;

  IF v_req.status <> 'pending' THEN
    RAISE EXCEPTION 'ACCESS_REQUEST_ALREADY_DECIDED';
  END IF;

  UPDATE public.access_requests
  SET status = 'rejected',
      decided_by = v_uid,
      decided_at = now(),
      decision_note = v_clean_note
  WHERE id = p_request_id;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid,
      v_actor_email,
      v_role,
      'ACCESS_REQUEST_REJECTED',
      'access_request',
      p_request_id::text,
      format('Rejected access request for %s', v_req.full_name),
      pg_catalog.jsonb_build_object(
        'request_id', p_request_id,
        'requested_department', v_req.requested_department,
        'decision_note', v_clean_note
      )
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', p_request_id,
    'status', 'rejected',
    'decided_at', now(),
    'decision_note', v_clean_note
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reject_access_request_server(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reject_access_request_server(uuid, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.approve_access_request_server(
  p_request_id uuid,
  p_user_id uuid,
  p_role text,
  p_note text DEFAULT '',
  p_actor_uid uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := COALESCE(auth.uid(), p_actor_uid);
  v_role text := public.current_role();
  v_actor_email text := 'system';
  v_req public.access_requests%ROWTYPE;
  v_clean_note text := pg_catalog.btrim(COALESCE(p_note, ''));
BEGIN
  IF auth.uid() IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role <> 'super_admin' THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only super_admin may approve access requests.';
    END IF;
    IF NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_actor_email FROM public.profiles WHERE id = v_uid;
  ELSE
    IF v_uid IS NOT NULL THEN
      SELECT COALESCE(email, v_uid::text), COALESCE(role, 'super_admin')
      INTO v_actor_email, v_role
      FROM public.profiles
      WHERE id = v_uid;
    END IF;
    v_role := COALESCE(v_role, 'super_admin');
  END IF;

  SELECT * INTO v_req
  FROM public.access_requests
  WHERE id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'ACCESS_REQUEST_NOT_FOUND';
  END IF;

  IF v_req.status <> 'pending' THEN
    RAISE EXCEPTION 'ACCESS_REQUEST_ALREADY_DECIDED';
  END IF;

  IF p_user_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_user_id) THEN
    RAISE EXCEPTION 'PROVISIONED_USER_NOT_FOUND';
  END IF;

  -- Guarantee first-login password rotation and sync encrypted phone if provided on request
  UPDATE public.profiles
  SET must_change_password = true,
      phone_enc = COALESCE(phone_enc, v_req.phone_enc),
      phone_last4 = CASE WHEN phone_last4 <> '' THEN phone_last4 ELSE v_req.phone_last4 END
  WHERE id = p_user_id;

  UPDATE public.access_requests
  SET status = 'approved',
      decided_by = v_uid,
      decided_at = now(),
      decision_note = v_clean_note,
      provisioned_user_id = p_user_id
  WHERE id = p_request_id;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid,
      v_actor_email,
      v_role,
      'ACCESS_REQUEST_APPROVED',
      'access_request',
      p_request_id::text,
      format('Approved access request for %s as %s', v_req.full_name, p_role),
      pg_catalog.jsonb_build_object(
        'request_id', p_request_id,
        'provisioned_user_id', p_user_id,
        'assigned_role', p_role,
        'must_change_password', true,
        'decision_note', v_clean_note
      )
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', p_request_id,
    'status', 'approved',
    'provisioned_user_id', p_user_id,
    'decided_at', now(),
    'decision_note', v_clean_note
  );
END;
$$;

REVOKE ALL ON FUNCTION public.approve_access_request_server(uuid, uuid, text, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_access_request_server(uuid, uuid, text, text, uuid) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 4. Update Backup Export, Restore Validation & Safe Cleanup for access_requests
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
    'access_requests', (SELECT count(*) FROM public.access_requests),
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
      'access_requests', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
          'id', ar.id,
          'full_name', ar.full_name,
          'phone_enc_b64', pg_catalog.encode(ar.phone_enc, 'base64'),
          'phone_last4', ar.phone_last4,
          'phone_hash', ar.phone_hash,
          'email', ar.email,
          'requested_department', ar.requested_department,
          'message', ar.message,
          'status', ar.status,
          'created_at', ar.created_at,
          'decided_by', ar.decided_by,
          'decided_at', ar.decided_at,
          'decision_note', ar.decision_note,
          'provisioned_user_id', ar.provisioned_user_id
        )) FROM public.access_requests ar
      ), '[]'::jsonb),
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
      'Generated full encrypted ERP backup snapshot (Migration 020)',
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

    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'access_requests', '[]'::jsonb))
    LOOP
      INSERT INTO public.access_requests (
        id, full_name, phone_enc, phone_last4, phone_hash, email,
        requested_department, message, status, created_at,
        decided_by, decided_at, decision_note, provisioned_user_id
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'full_name',
        CASE WHEN NULLIF(v_rec ->> 'phone_enc_b64', '') IS NOT NULL THEN decode(v_rec ->> 'phone_enc_b64', 'base64') ELSE NULL END,
        COALESCE(v_rec ->> 'phone_last4', ''),
        COALESCE(v_rec ->> 'phone_hash', ''),
        COALESCE(v_rec ->> 'email', ''),
        COALESCE(v_rec ->> 'requested_department', ''),
        COALESCE(v_rec ->> 'message', ''),
        COALESCE(v_rec ->> 'status', 'pending'),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now()),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'decided_by', '')::uuid),
        NULLIF(v_rec ->> 'decided_at', '')::timestamptz,
        COALESCE(v_rec ->> 'decision_note', ''),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'provisioned_user_id', '')::uuid)
      ) ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('access_requests', v_cnt);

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
        'Restored encrypted backup snapshot into workspace (Migration 020)',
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
  v_old_rejected_requests integer := 0;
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

  SELECT count(*)::integer INTO v_old_rejected_requests
  FROM public.access_requests
  WHERE status = 'rejected'
    AND COALESCE(decided_at, created_at) < now() - interval '90 days';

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
    'expired_rejected_access_requests', v_old_rejected_requests,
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
      'access_requests (approved & pending)',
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
  v_deleted_rejected_requests integer := 0;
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

  DELETE FROM public.access_request_rate_limits
  WHERE attempted_at < now() - interval '7 days';

  -- Strictly scoped deletion: ONLY rejected access requests > 90 days old; approved & pending stay protected
  WITH del_req AS (
    DELETE FROM public.access_requests
    WHERE status = 'rejected'
      AND COALESCE(decided_at, created_at) < now() - interval '90 days'
    RETURNING id
  )
  SELECT count(*)::integer INTO v_deleted_rejected_requests FROM del_req;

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
      format(
        'Cleaned %s draft/cancelled quotes, %s expired login attempts, %s old rejected access requests, %s temp files',
        v_deleted_sales, v_deleted_attempts, v_deleted_rejected_requests, v_deleted_files
      ),
      pg_catalog.jsonb_build_object(
        'deleted_drafts_or_cancelled', v_deleted_sales,
        'deleted_login_attempts', v_deleted_attempts,
        'deleted_rejected_access_requests', v_deleted_rejected_requests,
        'deleted_temp_files', v_deleted_files
      )
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'deleted_drafts_or_cancelled', v_deleted_sales,
    'deleted_login_attempts', v_deleted_attempts,
    'deleted_rejected_access_requests', v_deleted_rejected_requests,
    'deleted_temp_files', v_deleted_files
  );
END;
$$;

REVOKE ALL ON FUNCTION public.execute_safe_cleanup(boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.execute_safe_cleanup(boolean) TO authenticated;
-- ===== 021_simplify_entry_and_owner_dashboard.sql =====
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
-- ===== Read-only check: list public tables and return count =====
SELECT tablename AS public_table, COUNT(*) OVER () AS public_table_count FROM pg_catalog.pg_tables WHERE schemaname = 'public' ORDER BY tablename;
