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
