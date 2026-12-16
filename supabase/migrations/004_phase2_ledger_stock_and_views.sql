-- ============================================================================
-- BEU ERP - Phase 2 Migration 004: Ledger-Derived Stock, Views & Atomic RPCs
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- Stock quantity is NEVER stored on products; all balances derive from
-- append-only stock_movements via views & materialized views.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Enforce Append-Only Immutability & Sign Invariants on stock_movements
-- ----------------------------------------------------------------------------
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.stock_movements FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.stock_movements TO authenticated;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'chk_stock_movements_type_sign'
      AND conrelid = 'public.stock_movements'::regclass
  ) THEN
    ALTER TABLE public.stock_movements
      ADD CONSTRAINT chk_stock_movements_type_sign CHECK (
        (movement_type IN ('receive', 'transfer_in', 'return', 'reserve') AND quantity_delta > 0)
        OR (movement_type IN ('transfer_out', 'sale', 'release') AND quantity_delta < 0)
        OR (movement_type = 'adjustment' AND quantity_delta <> 0)
      );
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_stock_movement_mutation()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'stock_movements is strictly append-only; UPDATE and DELETE are forbidden.';
END;
$$;

DROP TRIGGER IF EXISTS trg_stock_movements_no_update_delete ON public.stock_movements;
CREATE TRIGGER trg_stock_movements_no_update_delete
  BEFORE UPDATE OR DELETE ON public.stock_movements
  FOR EACH ROW EXECUTE FUNCTION public.prevent_stock_movement_mutation();

-- Prevent any transaction from driving on_hand < 0, reserved < 0, or on_hand < reserved
CREATE OR REPLACE FUNCTION public.enforce_stock_movement_balance()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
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

DROP TRIGGER IF EXISTS trg_stock_movements_balance_guard ON public.stock_movements;
CREATE TRIGGER trg_stock_movements_balance_guard
  AFTER INSERT ON public.stock_movements
  FOR EACH ROW EXECUTE FUNCTION public.enforce_stock_movement_balance();

-- ----------------------------------------------------------------------------
-- 2. Ledger-Derived Stock Views & Materialized Summary View
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW public.stock_balance_by_warehouse
WITH (security_invoker = true) AS
SELECT
  sm.product_id,
  sm.warehouse_id,
  w.code AS warehouse_code,
  w.name AS warehouse_name,
  COALESCE(SUM(CASE
    WHEN sm.movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
    THEN sm.quantity_delta ELSE 0 END), 0)::integer AS on_hand,
  COALESCE(SUM(CASE
    WHEN sm.movement_type IN ('reserve', 'release')
    THEN sm.quantity_delta ELSE 0 END), 0)::integer AS reserved,
  (
    COALESCE(SUM(CASE
      WHEN sm.movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
      THEN sm.quantity_delta ELSE 0 END), 0)
    - COALESCE(SUM(CASE
      WHEN sm.movement_type IN ('reserve', 'release')
      THEN sm.quantity_delta ELSE 0 END), 0)
  )::integer AS available
FROM public.stock_movements sm
JOIN public.warehouses w ON w.id = sm.warehouse_id
GROUP BY sm.product_id, sm.warehouse_id, w.code, w.name;

REVOKE ALL ON public.stock_balance_by_warehouse FROM PUBLIC, anon;
GRANT SELECT ON public.stock_balance_by_warehouse TO authenticated;

CREATE OR REPLACE VIEW public.product_stock_summary
WITH (security_invoker = true) AS
WITH agg AS (
  SELECT
    b.product_id,
    COALESCE(SUM(b.on_hand), 0)::integer AS total_on_hand,
    COALESCE(SUM(b.reserved), 0)::integer AS total_reserved,
    COALESCE(SUM(b.available), 0)::integer AS total_available
  FROM public.stock_balance_by_warehouse b
  GROUP BY b.product_id
),
primary_wh AS (
  SELECT DISTINCT ON (b.product_id)
    b.product_id,
    b.warehouse_id AS primary_warehouse_id,
    b.warehouse_name AS primary_warehouse_name
  FROM public.stock_balance_by_warehouse b
  ORDER BY b.product_id, b.on_hand DESC, b.warehouse_name ASC
)
SELECT
  p.id AS product_id,
  COALESCE(a.total_on_hand, 0)::integer AS quantity_on_hand,
  COALESCE(a.total_reserved, 0)::integer AS quantity_reserved,
  COALESCE(a.total_available, 0)::integer AS quantity_available,
  COALESCE(pw.primary_warehouse_id, p.default_warehouse_id) AS primary_warehouse_id,
  COALESCE(pw.primary_warehouse_name, dw.name, 'Kaliti Main Hub') AS warehouse_location,
  CASE
    WHEN (COALESCE(a.total_on_hand, 0) - COALESCE(a.total_reserved, 0)) <= 0 THEN 'Out of Stock'
    WHEN (COALESCE(a.total_on_hand, 0) - COALESCE(a.total_reserved, 0)) <= p.min_stock_level THEN 'Low Stock'
    ELSE 'In Stock'
  END AS stock_status
FROM public.products p
LEFT JOIN agg a ON a.product_id = p.id
LEFT JOIN primary_wh pw ON pw.product_id = p.id
LEFT JOIN public.warehouses dw ON dw.id = p.default_warehouse_id;

REVOKE ALL ON public.product_stock_summary FROM PUBLIC, anon;
GRANT SELECT ON public.product_stock_summary TO authenticated;

-- Materialized summary snapshot for high-speed reporting & analytics
DO $$
BEGIN
  IF to_regclass('public.product_stock_summary_mv') IS NULL THEN
    EXECUTE $mv$
      CREATE MATERIALIZED VIEW public.product_stock_summary_mv AS
      SELECT
        p.id AS product_id,
        COALESCE(SUM(CASE
          WHEN sm.movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
          THEN sm.quantity_delta ELSE 0 END), 0)::integer AS quantity_on_hand,
        COALESCE(SUM(CASE
          WHEN sm.movement_type IN ('reserve', 'release')
          THEN sm.quantity_delta ELSE 0 END), 0)::integer AS quantity_reserved,
        (
          COALESCE(SUM(CASE
            WHEN sm.movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
            THEN sm.quantity_delta ELSE 0 END), 0)
          - COALESCE(SUM(CASE
            WHEN sm.movement_type IN ('reserve', 'release')
            THEN sm.quantity_delta ELSE 0 END), 0)
        )::integer AS quantity_available,
        MAX(sm.created_at) AS last_movement_at
      FROM public.products p
      LEFT JOIN public.stock_movements sm ON sm.product_id = p.id
      GROUP BY p.id
    $mv$;
  END IF;
END;
$$;

CREATE UNIQUE INDEX IF NOT EXISTS idx_product_stock_summary_mv_pk
  ON public.product_stock_summary_mv(product_id);

REVOKE ALL ON public.product_stock_summary_mv FROM PUBLIC, anon;
GRANT SELECT ON public.product_stock_summary_mv TO authenticated;

CREATE OR REPLACE FUNCTION public.refresh_stock_summary_mv()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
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

-- Role-safe product catalog views INCLUDING ledger-derived stock quantities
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
  s.stock_status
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
  END AS stock_status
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

-- Enriched stock movements view (no cost columns exposed)
CREATE OR REPLACE VIEW public.stock_movements_enriched
WITH (security_barrier = true, security_invoker = true) AS
SELECT
  sm.id,
  sm.product_id,
  p.name AS product_name,
  COALESCE(sn.serial_no, '') AS serial_number,
  sm.warehouse_id,
  w.name AS warehouse_name,
  sm.target_warehouse_id,
  tw.name AS target_warehouse_name,
  sm.movement_type,
  sm.quantity_delta,
  sm.reason,
  sm.reference_code,
  sm.document_id,
  sm.performed_by_uid,
  COALESCE(prof.email, sm.performed_by_uid::text) AS performed_by_email,
  sm.created_at
FROM public.stock_movements sm
JOIN public.products p ON p.id = sm.product_id
JOIN public.warehouses w ON w.id = sm.warehouse_id
LEFT JOIN public.warehouses tw ON tw.id = sm.target_warehouse_id
LEFT JOIN public.serial_numbers sn ON sn.id = sm.serial_id
LEFT JOIN public.profiles prof ON prof.id = sm.performed_by_uid;

REVOKE ALL ON public.stock_movements_enriched FROM PUBLIC, anon;
GRANT SELECT ON public.stock_movements_enriched TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. Helper: Resolve Warehouse UUID from ID, Code, or Name
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._resolve_warehouse_id(p_warehouse_ref text)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_wh_id uuid;
  v_clean text := trim(COALESCE(p_warehouse_ref, ''));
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
      AND (lower(name) = lower(v_clean) OR lower(code) = lower(v_clean))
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

-- ----------------------------------------------------------------------------
-- 4. Atomic Product + Opening Stock Registration RPC
-- ----------------------------------------------------------------------------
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
SET search_path = public, extensions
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
    equipment_type,
    name,
    brand,
    model_number,
    category,
    specifications,
    power_kva,
    fuel_type,
    manufacturer,
    purchase_cost_etb,
    landed_cost_etb,
    selling_price_etb,
    min_stock_level,
    is_serialized,
    default_warehouse_id,
    image_url,
    created_by_uid
  )
  VALUES (
    COALESCE(NULLIF(trim(p_equipment_type), ''), 'Generator'),
    trim(p_name),
    trim(p_brand),
    upper(trim(p_model_number)),
    trim(p_category),
    COALESCE(p_specifications, ''),
    GREATEST(0, COALESCE(p_power_kva, 0)),
    COALESCE(NULLIF(trim(p_fuel_type), ''), 'Diesel'),
    COALESCE(trim(p_manufacturer), ''),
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
        SELECT DISTINCT upper(trim(x))
        FROM unnest(COALESCE(p_serial_numbers, '{}'::text[])) AS x
        WHERE trim(x) <> ''
      ) INTO v_clean_serials;

      IF COALESCE(array_length(v_clean_serials, 1), 0) <> p_opening_qty THEN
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
    format('Registered %s (%s) with opening qty %s', trim(p_name), upper(trim(p_model_number)), p_opening_qty),
    jsonb_build_object('model_number', upper(trim(p_model_number)), 'opening_qty', p_opening_qty)
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN v_product_id;
END;
$$;

REVOKE ALL ON FUNCTION public.register_product_and_opening_stock(
  text, text, text, text, text, text, numeric, text, text, numeric, numeric, integer, boolean, text, text, integer, text[]
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.register_product_and_opening_stock(
  text, text, text, text, text, text, numeric, text, text, numeric, numeric, integer, boolean, text, text, integer, text[]
) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. Atomic Stock Movement Execution RPC (receive, transfer, adjustment, reserve, release)
-- ----------------------------------------------------------------------------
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
SET search_path = public, extensions
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_prod public.products%ROWTYPE;
  v_src_wh uuid;
  v_dst_wh uuid;
  v_clean_reason text := trim(COALESCE(p_reason, ''));
  v_clean_ref text := trim(COALESCE(p_reference_code, ''));
  v_serial_text text;
  v_serial_rec public.serial_numbers%ROWTYPE;
  v_clean_serials text[];
  v_abs_qty integer := ABS(COALESCE(p_quantity, 0));
  v_doc_id uuid := COALESCE(p_document_id, gen_random_uuid());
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

  -- Lock product row to serialize balance operations on this SKU
  SELECT * INTO v_prod FROM public.products WHERE id = p_product_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  v_src_wh := CASE
    WHEN trim(COALESCE(p_warehouse_ref, '')) <> '' THEN public._resolve_warehouse_id(p_warehouse_ref)
    ELSE COALESCE(v_prod.default_warehouse_id, public._resolve_warehouse_id('Kaliti Main Hub'))
  END;

  SELECT ARRAY(
    SELECT DISTINCT upper(trim(x))
    FROM unnest(COALESCE(p_serial_numbers, '{}'::text[])) AS x
    WHERE trim(x) <> ''
  ) INTO v_clean_serials;

  -- Handle RECEIVE
  IF p_movement_type = 'receive' THEN
    IF v_prod.is_serialized THEN
      IF COALESCE(array_length(v_clean_serials, 1), 0) <> v_abs_qty THEN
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

  -- Handle TRANSFER (paired transfer_out + transfer_in)
  ELSIF p_movement_type = 'transfer' THEN
    v_dst_wh := public._resolve_warehouse_id(p_to_warehouse_ref);
    IF v_dst_wh IS NULL THEN
      RAISE EXCEPTION 'DESTINATION_REQUIRED';
    END IF;
    IF v_dst_wh = v_src_wh AND NOT v_prod.is_serialized THEN
      RAISE EXCEPTION 'SAME_WAREHOUSE';
    END IF;

    IF v_prod.is_serialized AND COALESCE(array_length(v_clean_serials, 1), 0) > 0 THEN
      IF array_length(v_clean_serials, 1) <> v_abs_qty THEN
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

  -- Handle ADJUSTMENT (+/-)
  ELSIF p_movement_type = 'adjustment' THEN
    IF p_quantity > 0 AND v_prod.is_serialized AND COALESCE(array_length(v_clean_serials, 1), 0) > 0 THEN
      IF array_length(v_clean_serials, 1) <> v_abs_qty THEN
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
    ELSIF p_quantity < 0 AND v_prod.is_serialized AND COALESCE(array_length(v_clean_serials, 1), 0) > 0 THEN
      IF array_length(v_clean_serials, 1) <> v_abs_qty THEN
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
        -- Resolve warehouse with sufficient available stock if default lacks enough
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

  -- Handle RESERVE
  ELSIF p_movement_type = 'reserve' THEN
    IF v_prod.is_serialized AND COALESCE(array_length(v_clean_serials, 1), 0) > 0 THEN
      IF array_length(v_clean_serials, 1) <> v_abs_qty THEN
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

  -- Handle RELEASE
  ELSIF p_movement_type = 'release' THEN
    IF v_prod.is_serialized AND COALESCE(array_length(v_clean_serials, 1), 0) > 0 THEN
      IF array_length(v_clean_serials, 1) <> v_abs_qty THEN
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
    format('%s (%s) qty %s: %s', p_movement_type, v_prod.model_number, p_quantity, v_clean_reason),
    jsonb_build_object('movement_type', p_movement_type, 'quantity', p_quantity, 'reference', v_clean_ref)
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN jsonb_build_object(
    'ok', true,
    'product_id', v_prod.id,
    'movement_type', p_movement_type,
    'document_id', v_doc_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.execute_stock_movement(
  uuid, text, integer, text, text, text[], text, text, uuid
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.execute_stock_movement(
  uuid, text, integer, text, text, text[], text, text, uuid
) TO authenticated;
