-- ===== 001_phase1_schema.sql =====
-- ============================================================================
-- BEU ERP - Phase 1 Migration 001: Core Schema & Field-Level Encryption
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ----------------------------------------------------------------------------
-- Field-level PII encryption helpers (reads key from Supabase Vault or GUC)
-- Secret name in Supabase Vault: 'erp_field_encryption_key'
-- Never store plaintext encryption keys in database tables or client env.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._resolve_field_encryption_key()
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_key text;
BEGIN
  -- 1. Prefer Supabase Vault secret if vault schema is installed
  IF to_regclass('vault.decrypted_secrets') IS NOT NULL THEN
    EXECUTE
      'SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = $1 ORDER BY created_at DESC LIMIT 1'
      INTO v_key
      USING 'erp_field_encryption_key';
  END IF;

  -- 2. Fallback to session/server GUC configured by Edge Functions / backend
  IF v_key IS NULL OR length(trim(v_key)) = 0 THEN
    v_key := current_setting('app.field_encryption_key', true);
  END IF;

  RETURN NULLIF(trim(v_key), '');
END;
$$;

CREATE OR REPLACE FUNCTION public.encrypt_pii(plaintext text)
RETURNS bytea
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_clean text;
  v_key text;
BEGIN
  v_clean := NULLIF(trim(COALESCE(plaintext, '')), '');
  IF v_clean IS NULL THEN
    RETURN NULL;
  END IF;

  v_key := public._resolve_field_encryption_key();
  IF v_key IS NULL THEN
    RAISE EXCEPTION 'ERP_FIELD_ENCRYPTION_KEY is not configured in Supabase Vault or server settings.';
  END IF;

  RETURN pgp_sym_encrypt(v_clean, v_key, 'cipher-algo=aes256');
END;
$$;

CREATE OR REPLACE FUNCTION public.decrypt_pii(ciphertext bytea)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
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

  RETURN pgp_sym_decrypt(ciphertext, v_key);
EXCEPTION
  WHEN OTHERS THEN
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public._resolve_field_encryption_key() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.encrypt_pii(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.decrypt_pii(bytea) FROM PUBLIC, anon;

-- ----------------------------------------------------------------------------
-- Generic updated_at trigger
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

-- ----------------------------------------------------------------------------
-- 1. Companies & Settings
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.companies (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_name text NOT NULL,
  business_subtitle text NOT NULL DEFAULT '',
  logo_url text NOT NULL DEFAULT '',
  company_email text NOT NULL DEFAULT '',
  registration_number text NOT NULL DEFAULT '',
  phone_enc bytea,
  phone_last4 text NOT NULL DEFAULT '',
  address text NOT NULL DEFAULT '',
  is_configured boolean NOT NULL DEFAULT false,
  updated_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

DROP TRIGGER IF EXISTS trg_companies_updated_at ON public.companies;
CREATE TRIGGER trg_companies_updated_at
  BEFORE UPDATE ON public.companies
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.settings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid REFERENCES public.companies(id) ON DELETE CASCADE,
  vat_rate_percent numeric(5,2) NOT NULL DEFAULT 15.00 CHECK (vat_rate_percent >= 0 AND vat_rate_percent <= 100),
  default_currency text NOT NULL DEFAULT 'ETB' CHECK (default_currency = 'ETB'),
  quote_expiry_hours integer NOT NULL DEFAULT 48 CHECK (quote_expiry_hours >= 1 AND quote_expiry_hours <= 720),
  max_unapproved_discount_percent numeric(5,2) NOT NULL DEFAULT 5.00 CHECK (max_unapproved_discount_percent >= 0 AND max_unapproved_discount_percent <= 100),
  period_lock_before date,
  updated_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

DROP TRIGGER IF EXISTS trg_settings_updated_at ON public.settings;
CREATE TRIGGER trg_settings_updated_at
  BEFORE UPDATE ON public.settings
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 2. Staff Profiles (linked 1:1 with auth.users)
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.profiles (
  id uuid PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  email text,
  phone_enc bytea,
  phone_last4 text NOT NULL DEFAULT '',
  national_id_enc bytea,
  display_name text NOT NULL,
  role text NOT NULL CHECK (
    role IN (
      'super_admin',
      'general_manager',
      'sales_manager',
      'salesperson',
      'warehouse_manager',
      'warehouse_employee',
      'accountant'
    )
  ),
  department text NOT NULL DEFAULT 'Operations',
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'suspended')),
  must_change_password boolean NOT NULL DEFAULT true,
  preferred_language text NOT NULL DEFAULT 'en' CHECK (preferred_language IN ('en', 'am')),
  created_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_profiles_role_status ON public.profiles(role, status);

DROP TRIGGER IF EXISTS trg_profiles_updated_at ON public.profiles;
CREATE TRIGGER trg_profiles_updated_at
  BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 3. Warehouses
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.warehouses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE,
  name text NOT NULL UNIQUE,
  region text NOT NULL DEFAULT 'Addis Ababa',
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

DROP TRIGGER IF EXISTS trg_warehouses_updated_at ON public.warehouses;
CREATE TRIGGER trg_warehouses_updated_at
  BEFORE UPDATE ON public.warehouses
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 4. Products (Generators, Water Pumps, Accessories)
-- Note: Stock quantity is NOT stored here; Phase 2 derives stock from stock_movements.
-- Cost columns are isolated via column-level grants and role views in Migration 002.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  equipment_type text NOT NULL DEFAULT 'Generator' CHECK (equipment_type IN ('Generator', 'Water Pump', 'Accessory')),
  name text NOT NULL,
  brand text NOT NULL,
  model_number text NOT NULL UNIQUE,
  category text NOT NULL,
  specifications text NOT NULL DEFAULT '',
  power_kva numeric(10,2) NOT NULL DEFAULT 0 CHECK (power_kva >= 0),
  fuel_type text NOT NULL DEFAULT 'Diesel' CHECK (fuel_type IN ('Diesel', 'Petrol', 'Gas', 'Dual Fuel', 'Hybrid', 'Electric', 'Solar')),
  manufacturer text NOT NULL DEFAULT '',
  purchase_cost_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (purchase_cost_etb >= 0),
  landed_cost_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (landed_cost_etb >= 0),
  selling_price_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (selling_price_etb >= 0),
  min_stock_level integer NOT NULL DEFAULT 1 CHECK (min_stock_level >= 0),
  is_serialized boolean NOT NULL DEFAULT true,
  default_warehouse_id uuid REFERENCES public.warehouses(id),
  image_url text NOT NULL DEFAULT '',
  created_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_products_equipment_category ON public.products(equipment_type, category);

DROP TRIGGER IF EXISTS trg_products_updated_at ON public.products;
CREATE TRIGGER trg_products_updated_at
  BEFORE UPDATE ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 5. Suppliers & Customers
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.suppliers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name text NOT NULL,
  country text NOT NULL DEFAULT '',
  contact_person text NOT NULL DEFAULT '',
  phone_enc bytea,
  phone_last4 text NOT NULL DEFAULT '',
  email text NOT NULL DEFAULT '',
  bank_lc_enc bytea,
  currency text NOT NULL DEFAULT 'USD' CHECK (currency IN ('USD', 'EUR', 'CNY', 'AED', 'ETB')),
  payment_terms text NOT NULL DEFAULT '',
  total_payable_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (total_payable_etb >= 0),
  created_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

DROP TRIGGER IF EXISTS trg_suppliers_updated_at ON public.suppliers;
CREATE TRIGGER trg_suppliers_updated_at
  BEFORE UPDATE ON public.suppliers
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.customers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name text NOT NULL,
  customer_type text NOT NULL CHECK (customer_type IN ('Corporate', 'Government', 'Individual')),
  tin_enc bytea,
  tin_last4 text NOT NULL DEFAULT '',
  phone_enc bytea,
  phone_last4 text NOT NULL DEFAULT '',
  email text NOT NULL DEFAULT '',
  address text NOT NULL DEFAULT '',
  credit_limit_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (credit_limit_etb >= 0),
  created_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

DROP TRIGGER IF EXISTS trg_customers_updated_at ON public.customers;
CREATE TRIGGER trg_customers_updated_at
  BEFORE UPDATE ON public.customers
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

-- ----------------------------------------------------------------------------
-- 6. Purchase Orders + Lines
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.purchase_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  po_number text NOT NULL UNIQUE,
  supplier_id uuid NOT NULL REFERENCES public.suppliers(id),
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id),
  status text NOT NULL DEFAULT 'Ordered' CHECK (status IN ('Ordered', 'In Transit', 'Customs Clearance', 'Received')),
  currency text NOT NULL CHECK (currency IN ('USD', 'EUR', 'CNY', 'AED', 'ETB')),
  exchange_rate_to_etb numeric(14,6) NOT NULL CHECK (exchange_rate_to_etb > 0),
  freight_cost_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (freight_cost_etb >= 0),
  customs_duty_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (customs_duty_etb >= 0),
  other_costs_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (other_costs_etb >= 0),
  subtotal_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (subtotal_etb >= 0),
  total_landed_cost_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (total_landed_cost_etb >= 0),
  paid_amount_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (paid_amount_etb >= 0),
  notes text NOT NULL DEFAULT '',
  created_by_uid uuid REFERENCES auth.users(id),
  received_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

DROP TRIGGER IF EXISTS trg_purchase_orders_updated_at ON public.purchase_orders;
CREATE TRIGGER trg_purchase_orders_updated_at
  BEFORE UPDATE ON public.purchase_orders
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.purchase_order_lines (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  purchase_order_id uuid NOT NULL REFERENCES public.purchase_orders(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id),
  quantity integer NOT NULL CHECK (quantity > 0),
  unit_foreign_cost numeric(14,4) NOT NULL CHECK (unit_foreign_cost >= 0),
  unit_landed_cost_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (unit_landed_cost_etb >= 0),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_po_lines_po_id ON public.purchase_order_lines(purchase_order_id);

-- ----------------------------------------------------------------------------
-- 7. Sales (Quotations & Invoices) + Lines
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.sales (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  draft_token uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  document_number text UNIQUE,
  doc_type text NOT NULL CHECK (doc_type IN ('Quotation', 'Invoice')),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'finalized', 'cancelled', 'credited')),
  customer_id uuid NOT NULL REFERENCES public.customers(id),
  subtotal_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (subtotal_etb >= 0),
  discount_percent numeric(5,2) NOT NULL DEFAULT 0 CHECK (discount_percent >= 0 AND discount_percent <= 100),
  discount_approved_by uuid REFERENCES auth.users(id),
  tax_rate_percent numeric(5,2) NOT NULL DEFAULT 15.00 CHECK (tax_rate_percent >= 0 AND tax_rate_percent <= 100),
  tax_amount_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (tax_amount_etb >= 0),
  total_amount_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (total_amount_etb >= 0),
  paid_amount_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (paid_amount_etb >= 0),
  payment_account text CHECK (payment_account IS NULL OR payment_account IN ('Cash', 'Bank')),
  sold_by_uid uuid NOT NULL REFERENCES auth.users(id),
  registered_by_uid uuid NOT NULL REFERENCES auth.users(id),
  expires_at timestamptz,
  finalized_at timestamptz,
  notes text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_sales_sold_by ON public.sales(sold_by_uid);
CREATE INDEX IF NOT EXISTS idx_sales_customer ON public.sales(customer_id);

DROP TRIGGER IF EXISTS trg_sales_updated_at ON public.sales;
CREATE TRIGGER trg_sales_updated_at
  BEFORE UPDATE ON public.sales
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.sale_lines (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sale_id uuid NOT NULL REFERENCES public.sales(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id),
  warehouse_id uuid REFERENCES public.warehouses(id),
  quantity integer NOT NULL CHECK (quantity > 0),
  unit_price_etb numeric(14,2) NOT NULL CHECK (unit_price_etb >= 0),
  unit_cost_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (unit_cost_etb >= 0),
  line_total_etb numeric(14,2) NOT NULL CHECK (line_total_etb >= 0),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_sale_lines_sale_id ON public.sale_lines(sale_id);

-- ----------------------------------------------------------------------------
-- 8. Payments, Expenses & Cash/Bank Ledger
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.payments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  direction text NOT NULL CHECK (direction IN ('inbound', 'outbound')),
  sale_id uuid REFERENCES public.sales(id),
  purchase_order_id uuid REFERENCES public.purchase_orders(id),
  amount_etb numeric(14,2) NOT NULL CHECK (amount_etb > 0),
  payment_method text NOT NULL CHECK (payment_method IN ('Cash', 'Bank Transfer', 'Mobile Money', 'Cheque')),
  account text NOT NULL CHECK (account IN ('Cash', 'Bank')),
  reference_code text NOT NULL DEFAULT '',
  recorded_by_uid uuid NOT NULL REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.expenses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  category text NOT NULL,
  description text NOT NULL,
  amount_etb numeric(14,2) NOT NULL CHECK (amount_etb > 0),
  payment_method text NOT NULL CHECK (payment_method IN ('Cash', 'Bank Transfer', 'Mobile Money', 'Cheque')),
  account text NOT NULL CHECK (account IN ('Cash', 'Bank')),
  reference_code text NOT NULL DEFAULT '',
  incurred_date date NOT NULL,
  recorded_by_uid uuid NOT NULL REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.cash_bank_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account text NOT NULL CHECK (account IN ('Cash', 'Bank')),
  entry_type text NOT NULL CHECK (entry_type IN ('Inflow', 'Outflow')),
  source_type text NOT NULL CHECK (source_type IN ('Sale Payment', 'Import Payment', 'Expense', 'Manual')),
  source_id uuid,
  reference text NOT NULL DEFAULT '',
  description text NOT NULL DEFAULT '',
  amount_etb numeric(14,2) NOT NULL CHECK (amount_etb > 0),
  recorded_by_uid uuid NOT NULL REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

-- ----------------------------------------------------------------------------
-- 9. Serial Numbers & Stock Movements
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.serial_numbers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  serial_no text NOT NULL UNIQUE,
  product_id uuid NOT NULL REFERENCES public.products(id),
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id),
  status text NOT NULL DEFAULT 'in_stock' CHECK (status IN ('in_stock', 'reserved', 'in_transit', 'sold', 'damaged', 'returned')),
  purchase_cost_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (purchase_cost_etb >= 0),
  reserved_doc_id uuid,
  reserved_expires_at timestamptz,
  sold_sale_id uuid REFERENCES public.sales(id),
  warranty_starts_at timestamptz,
  warranty_months integer NOT NULL DEFAULT 12 CHECK (warranty_months >= 0),
  supplier_po_id uuid REFERENCES public.purchase_orders(id),
  notes text NOT NULL DEFAULT '',
  created_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_serial_numbers_product_status ON public.serial_numbers(product_id, status);

DROP TRIGGER IF EXISTS trg_serial_numbers_updated_at ON public.serial_numbers;
CREATE TRIGGER trg_serial_numbers_updated_at
  BEFORE UPDATE ON public.serial_numbers
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.stock_movements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  product_id uuid NOT NULL REFERENCES public.products(id),
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id),
  target_warehouse_id uuid REFERENCES public.warehouses(id),
  serial_id uuid REFERENCES public.serial_numbers(id),
  movement_type text NOT NULL CHECK (
    movement_type IN ('receive', 'transfer_out', 'transfer_in', 'reserve', 'release', 'adjustment', 'sale', 'return')
  ),
  quantity_delta integer NOT NULL CHECK (quantity_delta <> 0),
  reason text NOT NULL DEFAULT '',
  reference_code text NOT NULL DEFAULT '',
  document_id uuid,
  performed_by_uid uuid NOT NULL REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_stock_movements_product_wh ON public.stock_movements(product_id, warehouse_id);

-- ----------------------------------------------------------------------------
-- 10. Tamper-Evident Append-Only Audit Log + Login Attempt Throttle Log
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.audit_log (
  seq bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  prev_hash text NOT NULL,
  row_hash text NOT NULL,
  actor_uid uuid,
  actor_email text NOT NULL DEFAULT 'system',
  actor_role text NOT NULL DEFAULT 'system',
  action text NOT NULL,
  entity_type text NOT NULL,
  entity_id text NOT NULL DEFAULT '',
  summary text NOT NULL,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_audit_log_created_at ON public.audit_log(created_at DESC);

CREATE TABLE IF NOT EXISTS public.auth_login_attempts (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  identifier_hash text NOT NULL,
  succeeded boolean NOT NULL DEFAULT false,
  attempted_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_auth_login_attempts_hash_time
  ON public.auth_login_attempts(identifier_hash, attempted_at DESC);

-- Seed default warehouses idempotently
INSERT INTO public.warehouses (code, name, region)
VALUES
  ('KALITI', 'Kaliti Main Hub', 'Addis Ababa'),
  ('BOLE', 'Bole Showroom', 'Addis Ababa'),
  ('ADAMA', 'Adama Depot', 'Oromia')
ON CONFLICT (code) DO NOTHING;
-- ===== 002_phase1_rls_and_views.sql =====
-- ============================================================================
-- BEU ERP - Phase 1 Migration 002: Role Helpers, RLS & Column/View Isolation
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Role & MFA Helper Functions (SECURITY DEFINER, locked search_path)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.current_role()
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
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
SET search_path = public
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
AS $$
  SELECT COALESCE(p_role, '') IN ('super_admin', 'general_manager', 'accountant');
$$;

CREATE OR REPLACE FUNCTION public.is_mfa_aal2()
RETURNS boolean
LANGUAGE sql
STABLE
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

-- ----------------------------------------------------------------------------
-- 2. Default Deny + Enable & FORCE Row Level Security on EVERY table
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  tbl text;
BEGIN
  FOREACH tbl IN ARRAY ARRAY[
    'companies',
    'settings',
    'profiles',
    'warehouses',
    'products',
    'suppliers',
    'customers',
    'purchase_orders',
    'purchase_order_lines',
    'sales',
    'sale_lines',
    'payments',
    'expenses',
    'cash_bank_ledger',
    'serial_numbers',
    'stock_movements',
    'audit_log',
    'auth_login_attempts'
  ]
  LOOP
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated;', tbl);
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', tbl);
    EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY;', tbl);
  END LOOP;
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. Explicit Grants (Cost & Encrypted PII columns are NOT granted to all roles)
-- ----------------------------------------------------------------------------

-- Companies, settings, warehouses
GRANT SELECT, INSERT, UPDATE ON public.companies TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.settings TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.warehouses TO authenticated;

-- Profiles (do NOT expose national_id_enc / phone_enc raw bytea directly; use view or owner)
GRANT SELECT (
  id, email, phone_last4, display_name, role, department, status,
  must_change_password, preferred_language, created_by_uid, created_at, updated_at
) ON public.profiles TO authenticated;
GRANT UPDATE (preferred_language, must_change_password) ON public.profiles TO authenticated;

-- Products: NON-COST columns only for base table SELECT by authenticated!
-- purchase_cost_etb and landed_cost_etb are explicitly EXCLUDED so salesperson &
-- warehouse_employee devices NEVER receive purchase/landed cost over the wire.
GRANT SELECT (
  id, equipment_type, name, brand, model_number, category, specifications,
  power_kva, fuel_type, manufacturer, selling_price_etb, min_stock_level,
  is_serialized, default_warehouse_id, image_url, created_by_uid, created_at, updated_at
) ON public.products TO authenticated;
GRANT INSERT, UPDATE ON public.products TO authenticated;

-- Serial numbers: NON-COST columns only for base table SELECT by authenticated!
GRANT SELECT (
  id, serial_no, product_id, warehouse_id, status, reserved_doc_id,
  reserved_expires_at, sold_sale_id, warranty_starts_at, warranty_months,
  supplier_po_id, notes, created_by_uid, created_at, updated_at
) ON public.serial_numbers TO authenticated;
GRANT INSERT, UPDATE ON public.serial_numbers TO authenticated;

-- Suppliers & Purchase Orders (RLS additionally blocks salesperson & warehouse_employee)
GRANT SELECT, INSERT, UPDATE ON public.suppliers TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.purchase_orders TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.purchase_order_lines TO authenticated;

-- Customers & Sales
GRANT SELECT (
  id, name, customer_type, tin_last4, phone_last4, email, address,
  credit_limit_etb, created_by_uid, created_at, updated_at
) ON public.customers TO authenticated;
GRANT INSERT, UPDATE ON public.customers TO authenticated;

GRANT SELECT, INSERT, UPDATE ON public.sales TO authenticated;
GRANT SELECT (
  id, sale_id, product_id, warehouse_id, quantity, unit_price_etb, line_total_etb, created_at
) ON public.sale_lines TO authenticated;
GRANT INSERT, UPDATE ON public.sale_lines TO authenticated;

-- Finance tables (RLS blocks salesperson & warehouse_employee)
GRANT SELECT, INSERT ON public.payments TO authenticated;
GRANT SELECT, INSERT ON public.expenses TO authenticated;
GRANT SELECT, INSERT ON public.cash_bank_ledger TO authenticated;

-- Stock movements (append-only: NO UPDATE/DELETE)
GRANT SELECT, INSERT ON public.stock_movements TO authenticated;

-- Audit log (SELECT only for authorized roles; INSERT via SECURITY DEFINER triggers/RPCs)
GRANT SELECT ON public.audit_log TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. Role-Specific Secure Views (Safe separation of costs & PII)
-- ----------------------------------------------------------------------------

-- Public product catalog view (ZERO cost columns)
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
  updated_at
FROM public.products;

GRANT SELECT ON public.products_public TO authenticated;

-- Privileged product view WITH purchase_cost_etb & landed_cost_etb
-- Rows only visible to roles permitted to view costs (NOT salesperson or warehouse_employee).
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
  p.updated_at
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

-- Public serial units view (ZERO purchase cost)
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
  updated_at
FROM public.serial_numbers;

GRANT SELECT ON public.serial_numbers_public TO authenticated;

-- Privileged serial units view WITH purchase_cost_etb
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
  AND public.current_role() IN (
    'super_admin',
    'general_manager',
    'sales_manager',
    'warehouse_manager',
    'accountant'
  );

REVOKE ALL ON public.serial_numbers_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.serial_numbers_privileged TO authenticated;

-- Customer view masking/restricting TIN & Phone encryption unless authorized
CREATE OR REPLACE VIEW public.customers_public
WITH (security_barrier = true) AS
SELECT
  c.id,
  c.name,
  c.customer_type,
  CASE
    WHEN public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'accountant')
      THEN COALESCE(public.decrypt_pii(c.tin_enc), CASE WHEN c.tin_last4 <> '' THEN '****' || c.tin_last4 ELSE '' END)
    ELSE ''
  END AS tin_number,
  CASE
    WHEN public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'accountant')
      THEN COALESCE(public.decrypt_pii(c.phone_enc), CASE WHEN c.phone_last4 <> '' THEN '****' || c.phone_last4 ELSE '' END)
    ELSE ''
  END AS phone,
  c.tin_last4,
  c.phone_last4,
  c.email,
  c.address,
  c.credit_limit_etb,
  c.created_by_uid,
  c.created_at,
  c.updated_at
FROM public.customers c
WHERE public.is_active_staff()
  AND public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'accountant');

REVOKE ALL ON public.customers_public FROM PUBLIC, anon;
GRANT SELECT ON public.customers_public TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. Explicit Per-Role Row Level Security Policies on ALL Tables
-- ----------------------------------------------------------------------------

-- COMPANIES
DROP POLICY IF EXISTS companies_select_active_staff ON public.companies;
CREATE POLICY companies_select_active_staff ON public.companies
  FOR SELECT TO authenticated
  USING (public.is_active_staff());

DROP POLICY IF EXISTS companies_write_admin_gm ON public.companies;
CREATE POLICY companies_write_admin_gm ON public.companies
  FOR ALL TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager'))
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager'));

-- SETTINGS
DROP POLICY IF EXISTS settings_select_active_staff ON public.settings;
CREATE POLICY settings_select_active_staff ON public.settings
  FOR SELECT TO authenticated
  USING (public.is_active_staff());

DROP POLICY IF EXISTS settings_write_finance_admins ON public.settings;
CREATE POLICY settings_write_finance_admins ON public.settings
  FOR ALL TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'accountant'))
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

-- PROFILES
DROP POLICY IF EXISTS profiles_select_self_or_directory ON public.profiles;
CREATE POLICY profiles_select_self_or_directory ON public.profiles
  FOR SELECT TO authenticated
  USING (
    id = auth.uid()
    OR (
      public.is_active_staff()
      AND public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant')
    )
  );

DROP POLICY IF EXISTS profiles_update_self_preferences ON public.profiles;
CREATE POLICY profiles_update_self_preferences ON public.profiles
  FOR UPDATE TO authenticated
  USING (id = auth.uid() AND public.is_active_staff())
  WITH CHECK (id = auth.uid() AND public.is_active_staff());

-- WAREHOUSES
DROP POLICY IF EXISTS warehouses_select_active ON public.warehouses;
CREATE POLICY warehouses_select_active ON public.warehouses
  FOR SELECT TO authenticated
  USING (public.is_active_staff());

DROP POLICY IF EXISTS warehouses_manage_admin_wh ON public.warehouses;
CREATE POLICY warehouses_manage_admin_wh ON public.warehouses
  FOR ALL TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager'))
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager'));

-- PRODUCTS
DROP POLICY IF EXISTS products_select_active ON public.products;
CREATE POLICY products_select_active ON public.products
  FOR SELECT TO authenticated
  USING (public.is_active_staff());

DROP POLICY IF EXISTS products_insert_staff ON public.products;
CREATE POLICY products_insert_staff ON public.products
  FOR INSERT TO authenticated
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee'));

DROP POLICY IF EXISTS products_update_managers ON public.products;
CREATE POLICY products_update_managers ON public.products
  FOR UPDATE TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager'))
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager'));

-- SUPPLIERS (Strictly NO read for salesperson or warehouse_employee)
DROP POLICY IF EXISTS suppliers_select_authorized ON public.suppliers;
CREATE POLICY suppliers_select_authorized ON public.suppliers
  FOR SELECT TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant'));

DROP POLICY IF EXISTS suppliers_write_imports ON public.suppliers;
CREATE POLICY suppliers_write_imports ON public.suppliers
  FOR ALL TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager'))
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager'));

-- PURCHASE ORDERS & LINES (Strictly NO read for salesperson or warehouse_employee)
DROP POLICY IF EXISTS po_select_authorized ON public.purchase_orders;
CREATE POLICY po_select_authorized ON public.purchase_orders
  FOR SELECT TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant'));

DROP POLICY IF EXISTS po_write_imports ON public.purchase_orders;
CREATE POLICY po_write_imports ON public.purchase_orders
  FOR ALL TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager'))
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager'));

DROP POLICY IF EXISTS po_lines_select_authorized ON public.purchase_order_lines;
CREATE POLICY po_lines_select_authorized ON public.purchase_order_lines
  FOR SELECT TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant'));

DROP POLICY IF EXISTS po_lines_write_imports ON public.purchase_order_lines;
CREATE POLICY po_lines_write_imports ON public.purchase_order_lines
  FOR ALL TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager'))
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager'));

-- CUSTOMERS
DROP POLICY IF EXISTS customers_select_commercial ON public.customers;
CREATE POLICY customers_select_commercial ON public.customers
  FOR SELECT TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'accountant'));

DROP POLICY IF EXISTS customers_write_commercial ON public.customers;
CREATE POLICY customers_write_commercial ON public.customers
  FOR ALL TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson'))
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson'));

-- SALES & SALE LINES
DROP POLICY IF EXISTS sales_select_scoped ON public.sales;
CREATE POLICY sales_select_scoped ON public.sales
  FOR SELECT TO authenticated
  USING (
    public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'accountant')
    OR (public.current_role() = 'salesperson' AND (sold_by_uid = auth.uid() OR registered_by_uid = auth.uid()))
    OR (public.current_role() IN ('warehouse_manager', 'warehouse_employee') AND status = 'finalized')
  );

DROP POLICY IF EXISTS sales_write_commercial ON public.sales;
CREATE POLICY sales_write_commercial ON public.sales
  FOR INSERT TO authenticated
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson'));

DROP POLICY IF EXISTS sales_update_commercial ON public.sales;
CREATE POLICY sales_update_commercial ON public.sales
  FOR UPDATE TO authenticated
  USING (
    public.current_role() IN ('super_admin', 'general_manager', 'sales_manager')
    OR (public.current_role() = 'salesperson' AND status = 'draft' AND sold_by_uid = auth.uid())
  )
  WITH CHECK (
    public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson')
  );

DROP POLICY IF EXISTS sale_lines_select_scoped ON public.sale_lines;
CREATE POLICY sale_lines_select_scoped ON public.sale_lines
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.sales s
      WHERE s.id = sale_lines.sale_id
        AND (
          public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'accountant')
          OR (public.current_role() = 'salesperson' AND (s.sold_by_uid = auth.uid() OR s.registered_by_uid = auth.uid()))
          OR (public.current_role() IN ('warehouse_manager', 'warehouse_employee') AND s.status = 'finalized')
        )
    )
  );

DROP POLICY IF EXISTS sale_lines_write_commercial ON public.sale_lines;
CREATE POLICY sale_lines_write_commercial ON public.sale_lines
  FOR ALL TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson'))
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson'));

-- PAYMENTS, EXPENSES, CASH/BANK LEDGER (Strictly NO read for salesperson or warehouse_employee)
DROP POLICY IF EXISTS payments_select_finance ON public.payments;
CREATE POLICY payments_select_finance ON public.payments
  FOR SELECT TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'accountant'));

DROP POLICY IF EXISTS payments_insert_finance ON public.payments;
CREATE POLICY payments_insert_finance ON public.payments
  FOR INSERT TO authenticated
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'accountant'));

DROP POLICY IF EXISTS expenses_select_finance ON public.expenses;
CREATE POLICY expenses_select_finance ON public.expenses
  FOR SELECT TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

DROP POLICY IF EXISTS expenses_insert_finance ON public.expenses;
CREATE POLICY expenses_insert_finance ON public.expenses
  FOR INSERT TO authenticated
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

DROP POLICY IF EXISTS ledger_select_finance ON public.cash_bank_ledger;
CREATE POLICY ledger_select_finance ON public.cash_bank_ledger
  FOR SELECT TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

DROP POLICY IF EXISTS ledger_insert_finance ON public.cash_bank_ledger;
CREATE POLICY ledger_insert_finance ON public.cash_bank_ledger
  FOR INSERT TO authenticated
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

-- SERIAL NUMBERS & STOCK MOVEMENTS
DROP POLICY IF EXISTS serials_select_active ON public.serial_numbers;
CREATE POLICY serials_select_active ON public.serial_numbers
  FOR SELECT TO authenticated
  USING (public.is_active_staff());

DROP POLICY IF EXISTS serials_write_warehouse ON public.serial_numbers;
CREATE POLICY serials_write_warehouse ON public.serial_numbers
  FOR ALL TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee'))
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee'));

DROP POLICY IF EXISTS movements_select_active ON public.stock_movements;
CREATE POLICY movements_select_active ON public.stock_movements
  FOR SELECT TO authenticated
  USING (public.is_active_staff());

DROP POLICY IF EXISTS movements_insert_ops ON public.stock_movements;
CREATE POLICY movements_insert_ops ON public.stock_movements
  FOR INSERT TO authenticated
  WITH CHECK (public.current_role() IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee', 'sales_manager'));

-- AUDIT LOG (Read-only for super_admin, general_manager, accountant; NO direct client insert/update/delete)
DROP POLICY IF EXISTS audit_select_authorized ON public.audit_log;
CREATE POLICY audit_select_authorized ON public.audit_log
  FOR SELECT TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

-- AUTH LOGIN ATTEMPTS: No direct client access (RPC / Edge Function service_role only)
DROP POLICY IF EXISTS login_attempts_deny_all ON public.auth_login_attempts;
CREATE POLICY login_attempts_deny_all ON public.auth_login_attempts
  FOR ALL TO authenticated, anon
  USING (false)
  WITH CHECK (false);
-- ===== 003_phase1_audit_hash_chain.sql =====
-- ============================================================================
-- BEU ERP - Phase 1 Migration 003: Tamper-Evident Audit Hash Chain & Auth Guards
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Enforce Append-Only Immutability on public.audit_log
-- ----------------------------------------------------------------------------
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.audit_log FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.audit_log TO authenticated;

CREATE OR REPLACE FUNCTION public.prevent_audit_log_mutation()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'audit_log is strictly append-only; UPDATE and DELETE are forbidden.';
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_log_no_update_delete ON public.audit_log;
CREATE TRIGGER trg_audit_log_no_update_delete
  BEFORE UPDATE OR DELETE ON public.audit_log
  FOR EACH ROW EXECUTE FUNCTION public.prevent_audit_log_mutation();

-- ----------------------------------------------------------------------------
-- 2. Canonical SHA-256 Hash Chain Builder & Trigger
-- ----------------------------------------------------------------------------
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
SET search_path = public, extensions
AS $$
  SELECT encode(
    digest(
      concat_ws(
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
        to_char(p_created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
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
SET search_path = public, extensions
AS $$
DECLARE
  v_prev_hash text;
BEGIN
  -- Serialize hash chain appends across concurrent transactions
  PERFORM pg_advisory_xact_lock(72819401);

  IF NEW.id IS NULL THEN
    NEW.id := gen_random_uuid();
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

DROP TRIGGER IF EXISTS trg_audit_log_hash_chain ON public.audit_log;
CREATE TRIGGER trg_audit_log_hash_chain
  BEFORE INSERT ON public.audit_log
  FOR EACH ROW EXECUTE FUNCTION public.trg_build_audit_hash_chain();

-- ----------------------------------------------------------------------------
-- 3. Server-Side Audit Writer & Chain Verifier RPCs
-- ----------------------------------------------------------------------------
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
SET search_path = public, extensions
AS $$
DECLARE
  v_id uuid := gen_random_uuid();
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

-- Restricted client-callable RPC for auditable session/security events
-- (only allows specific controlled event categories; actor identity is derived from auth.uid())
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
SET search_path = public, extensions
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
    COALESCE(NULLIF(trim(p_entity_type), ''), 'session'),
    COALESCE(p_entity_id, ''),
    COALESCE(NULLIF(trim(p_summary), ''), p_action),
    COALESCE(p_metadata, '{}'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.log_security_audit_event(text, text, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.log_security_audit_event(text, text, text, text, jsonb) TO authenticated;

-- Audit chain verifier (verifies every row's prev_hash and sha256 digest)
CREATE OR REPLACE FUNCTION public.verify_audit_chain()
RETURNS TABLE (
  is_valid boolean,
  total_rows bigint,
  broken_seq bigint,
  detail text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_role text;
  v_rec record;
  v_expected_prev text := 'GENESIS';
  v_expected_hash text;
  v_count bigint := 0;
BEGIN
  -- Allow postgres/service_role (when auth.uid() IS NULL in SQL Editor/tests)
  -- or authenticated active super_admin / general_manager / accountant.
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
        format('Chain break at seq %s: expected prev_hash %s, found %s', v_rec.seq, v_expected_prev, v_rec.prev_hash);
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
        format('Hash mismatch (tampering detected) at seq %s', v_rec.seq);
      RETURN;
    END IF;

    v_expected_prev := v_rec.row_hash;
  END LOOP;

  RETURN QUERY SELECT true, v_count, NULL::bigint, 'All audit log entries verified intact.'::text;
END;
$$;

REVOKE ALL ON FUNCTION public.verify_audit_chain() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_audit_chain() TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. Automatic Triggers Logging Role Changes, Price/Cost Edits, Period Locks & Deletes
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._audit_actor_info()
RETURNS TABLE (actor_uid uuid, actor_email text, actor_role text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    auth.uid() AS actor_uid,
    COALESCE((SELECT p.email FROM public.profiles p WHERE p.id = auth.uid()), auth.jwt() ->> 'email', 'system') AS actor_email,
    COALESCE((SELECT p.role FROM public.profiles p WHERE p.id = auth.uid()), 'system') AS actor_role;
$$;

-- Profiles: role/status/password requirement changes
CREATE OR REPLACE FUNCTION public.trg_audit_profile_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_actor record;
BEGIN
  SELECT * INTO v_actor FROM public._audit_actor_info();

  IF TG_OP = 'INSERT' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'USER_PROFILE_CREATED', 'profile', NEW.id::text,
      format('Created staff profile %s with role %s', COALESCE(NEW.email, NEW.display_name), NEW.role),
      jsonb_build_object('role', NEW.role, 'status', NEW.status)
    );
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.role IS DISTINCT FROM OLD.role OR NEW.status IS DISTINCT FROM OLD.status THEN
      PERFORM public._write_audit_internal(
        v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
        'USER_ROLE_STATUS_CHANGED', 'profile', NEW.id::text,
        format('Updated %s: role %s -> %s, status %s -> %s', COALESCE(NEW.email, NEW.display_name), OLD.role, NEW.role, OLD.status, NEW.status),
        jsonb_build_object('old_role', OLD.role, 'new_role', NEW.role, 'old_status', OLD.status, 'new_status', NEW.status)
      );
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'USER_PROFILE_DELETED', 'profile', OLD.id::text,
      format('Deleted staff profile %s', COALESCE(OLD.email, OLD.display_name)),
      jsonb_build_object('role', OLD.role)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_profiles ON public.profiles;
CREATE TRIGGER trg_audit_profiles
  AFTER INSERT OR UPDATE OR DELETE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.trg_audit_profile_changes();

-- Products: price/cost edits & deletions
CREATE OR REPLACE FUNCTION public.trg_audit_product_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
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
        format('Updated pricing/cost for %s (%s)', NEW.name, NEW.model_number),
        jsonb_build_object(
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
      format('Deleted product %s (%s)', OLD.name, OLD.model_number),
      jsonb_build_object('model_number', OLD.model_number)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_products ON public.products;
CREATE TRIGGER trg_audit_products
  AFTER UPDATE OR DELETE ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.trg_audit_product_changes();

-- Settings: VAT rate & accounting period locks
CREATE OR REPLACE FUNCTION public.trg_audit_settings_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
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
        format('Updated settings: VAT %s%% -> %s%%, lock %s -> %s',
          OLD.vat_rate_percent, NEW.vat_rate_percent,
          COALESCE(OLD.period_lock_before::text, 'none'), COALESCE(NEW.period_lock_before::text, 'none')
        ),
        jsonb_build_object(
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

DROP TRIGGER IF EXISTS trg_audit_settings ON public.settings;
CREATE TRIGGER trg_audit_settings
  AFTER UPDATE ON public.settings
  FOR EACH ROW EXECUTE FUNCTION public.trg_audit_settings_changes();

-- Sales: discount approvals & deletions
CREATE OR REPLACE FUNCTION public.trg_audit_sales_security()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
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
        format('Approved %s%% discount on sale %s', NEW.discount_percent, COALESCE(NEW.document_number, NEW.draft_token::text)),
        jsonb_build_object('discount_percent', NEW.discount_percent, 'approved_by', NEW.discount_approved_by)
      );
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'SALE_DELETED', 'sale', OLD.id::text,
      format('Deleted draft/sale %s', COALESCE(OLD.document_number, OLD.draft_token::text)),
      jsonb_build_object('status', OLD.status)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_sales_sec ON public.sales;
CREATE TRIGGER trg_audit_sales_sec
  AFTER UPDATE OR DELETE ON public.sales
  FOR EACH ROW EXECUTE FUNCTION public.trg_audit_sales_security();

-- ----------------------------------------------------------------------------
-- 5. Server-Side Login Attempt Rate Limiting RPC (Anon-safe via hashed identifier)
-- ----------------------------------------------------------------------------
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
SET search_path = public, extensions
AS $$
DECLARE
  v_hash text;
  v_fails integer := 0;
  v_latest timestamptz;
  v_window interval := interval '15 minutes';
  v_lock_seconds integer := 300;
  v_elapsed integer;
BEGIN
  v_hash := encode(digest(lower(trim(COALESCE(p_identifier, ''))), 'sha256'), 'hex');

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

-- Helper RPC to check if initial workspace bootstrap has completed (safe minimal boolean)
CREATE OR REPLACE FUNCTION public.is_workspace_configured()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.companies WHERE is_configured = true
  ) AND EXISTS (
    SELECT 1 FROM public.profiles WHERE role = 'super_admin' AND status = 'active'
  );
$$;

REVOKE ALL ON FUNCTION public.is_workspace_configured() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_workspace_configured() TO anon, authenticated;
-- ===== 004_phase2_ledger_stock_and_views.sql =====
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
-- ===== 005_phase2_serial_reservations_and_expiry.sql =====
-- ============================================================================
-- BEU ERP - Phase 2 Migration 005: Serial Locking, Reservations & Auto-Expiry
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- Enforces strict row locking (SELECT ... FOR UPDATE) + atomic status transitions.
-- ============================================================================

-- Ensure no direct client updates bypass serial reservation locking
REVOKE INSERT, UPDATE, DELETE ON public.serial_numbers FROM PUBLIC, anon, authenticated;
GRANT SELECT (
  id, serial_no, product_id, warehouse_id, status, reserved_doc_id,
  reserved_expires_at, sold_sale_id, warranty_starts_at, warranty_months,
  supplier_po_id, notes, created_by_uid, created_at, updated_at
) ON public.serial_numbers TO authenticated;

-- ----------------------------------------------------------------------------
-- 1. RPC: reserve_serial(serial_id, document_id, expiry_hours)
--    Uses SELECT ... FOR UPDATE + atomic conditional UPDATE.
--    Returns clear conflict error 'Already reserved by another document'
--    when held by a different active document.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.reserve_serial(
  p_serial_id uuid,
  p_document_id uuid,
  p_expiry_hours integer DEFAULT NULL
)
RETURNS public.serial_numbers_public
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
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
  v_expires_at := now() + make_interval(hours => v_hours);

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  -- Lock the target serial unit row exclusively
  SELECT * INTO v_serial
  FROM public.serial_numbers
  WHERE id = p_serial_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;

  -- Auto-expire stale reservation inline if its quotation hold has lapsed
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
      format('Auto-expired stale reservation for serial %s', v_serial.serial_no),
      jsonb_build_object('serial_no', v_serial.serial_no, 'expired_doc_id', v_serial.reserved_doc_id)
    );

    v_serial.status := 'in_stock';
    v_serial.reserved_doc_id := NULL;
    v_serial.reserved_expires_at := NULL;
  END IF;

  -- Idempotent extend if already reserved by the SAME document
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

  -- Conflict check when held by a different document
  IF v_serial.status = 'reserved' THEN
    RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
  END IF;

  IF v_serial.status <> 'in_stock' THEN
    RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE: Serial % has status %', v_serial.serial_no, v_serial.status;
  END IF;

  -- Atomic compare-and-swap update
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
    format('Reserved until %s', to_char(v_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI"Z"')),
    p_document_id::text, p_document_id, v_uid
  );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SERIAL_RESERVED', 'serial_number', v_updated.id::text,
    format('Reserved serial %s for document %s', v_updated.serial_no, p_document_id),
    jsonb_build_object('serial_no', v_updated.serial_no, 'document_id', p_document_id, 'expires_at', v_expires_at)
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

REVOKE ALL ON FUNCTION public.reserve_serial(uuid, uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reserve_serial(uuid, uuid, integer) TO authenticated;

-- ----------------------------------------------------------------------------
-- 2. RPC: release_serial(serial_id, document_id, reason)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.release_serial(
  p_serial_id uuid,
  p_document_id uuid DEFAULT NULL,
  p_reason text DEFAULT 'Reservation released'
)
RETURNS public.serial_numbers_public
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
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
    COALESCE(NULLIF(trim(p_reason), ''), 'Reservation released'),
    COALESCE(v_serial.reserved_doc_id::text, ''),
    COALESCE(p_document_id, v_serial.reserved_doc_id), v_uid
  );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SERIAL_RELEASED', 'serial_number', v_updated.id::text,
    format('Released serial %s: %s', v_updated.serial_no, COALESCE(p_reason, 'Released')),
    jsonb_build_object('serial_no', v_updated.serial_no)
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

REVOKE ALL ON FUNCTION public.release_serial(uuid, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.release_serial(uuid, uuid, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. RPC: expire_stale_reservations()
--    Frees all stale serial reservations past reserved_expires_at & marks
--    expired draft quotations as cancelled inside one transaction.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.expire_stale_reservations()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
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

  -- Mark expired draft quotations as cancelled so they cannot linger indefinitely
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
      format('Expired %s stale serial reservation(s)', v_count),
      jsonb_build_object('released_count', v_count)
    );
    PERFORM public.refresh_stock_summary_mv();
  END IF;

  RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION public.expire_stale_reservations() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.expire_stale_reservations() TO authenticated;
-- ===== 006_phase2_invoices_credit_notes_and_journal.sql =====
-- ============================================================================
-- BEU ERP - Phase 2 Migration 006: Gapless Invoices, Finalize RPC,
-- Finalized Immutability, Credit Notes & Double-Entry Accounting Journal
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Schema Extensions for Branches, Serial Snapshots, Sequences,
--    Credit Notes & Double-Entry Journal
-- ----------------------------------------------------------------------------
ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS branch_code text NOT NULL DEFAULT 'HQ';

ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS credit_note_for_sale_id uuid REFERENCES public.sales(id);

ALTER TABLE public.sale_lines
  ADD COLUMN IF NOT EXISTS serial_numbers jsonb NOT NULL DEFAULT '[]'::jsonb;

CREATE TABLE IF NOT EXISTS public.invoice_sequences (
  company_id uuid NOT NULL,
  branch_code text NOT NULL DEFAULT 'HQ',
  doc_type text NOT NULL CHECK (doc_type IN ('Invoice', 'Quotation', 'CreditNote', 'Journal')),
  fiscal_year integer NOT NULL,
  last_number integer NOT NULL DEFAULT 0 CHECK (last_number >= 0),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (company_id, branch_code, doc_type, fiscal_year)
);

CREATE TABLE IF NOT EXISTS public.credit_notes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  credit_note_number text NOT NULL UNIQUE,
  original_sale_id uuid NOT NULL REFERENCES public.sales(id),
  customer_id uuid NOT NULL REFERENCES public.customers(id),
  branch_code text NOT NULL DEFAULT 'HQ',
  subtotal_etb numeric(14,2) NOT NULL CHECK (subtotal_etb >= 0),
  tax_amount_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (tax_amount_etb >= 0),
  total_amount_etb numeric(14,2) NOT NULL CHECK (total_amount_etb >= 0),
  refund_amount_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (refund_amount_etb >= 0),
  refund_account text CHECK (refund_account IS NULL OR refund_account IN ('Cash', 'Bank')),
  restocked boolean NOT NULL DEFAULT true,
  reason text NOT NULL,
  issued_by_uid uuid NOT NULL REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.credit_note_lines (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  credit_note_id uuid NOT NULL REFERENCES public.credit_notes(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id),
  warehouse_id uuid REFERENCES public.warehouses(id),
  quantity integer NOT NULL CHECK (quantity > 0),
  unit_price_etb numeric(14,2) NOT NULL CHECK (unit_price_etb >= 0),
  unit_cost_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (unit_cost_etb >= 0),
  serial_numbers jsonb NOT NULL DEFAULT '[]'::jsonb,
  line_total_etb numeric(14,2) NOT NULL CHECK (line_total_etb >= 0),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.journal_entries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  entry_number text NOT NULL UNIQUE,
  source_type text NOT NULL CHECK (
    source_type IN ('invoice_finalization', 'credit_note', 'sale_payment', 'expense', 'purchase_receipt')
  ),
  source_id uuid NOT NULL,
  entry_date date NOT NULL DEFAULT CURRENT_DATE,
  description text NOT NULL,
  posted_by_uid uuid NOT NULL REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.journal_lines (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  journal_entry_id uuid NOT NULL REFERENCES public.journal_entries(id) ON DELETE CASCADE,
  account_code text NOT NULL,
  account_name text NOT NULL,
  debit_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (debit_etb >= 0),
  credit_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (credit_etb >= 0),
  CHECK ((debit_etb > 0 AND credit_etb = 0) OR (credit_etb > 0 AND debit_etb = 0))
);

CREATE INDEX IF NOT EXISTS idx_credit_notes_sale ON public.credit_notes(original_sale_id);
CREATE INDEX IF NOT EXISTS idx_journal_entries_source ON public.journal_entries(source_type, source_id);
CREATE INDEX IF NOT EXISTS idx_journal_lines_entry ON public.journal_lines(journal_entry_id);

-- ----------------------------------------------------------------------------
-- 2. RLS & Append-Only Locks for New Phase 2 Tables
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  tbl text;
BEGIN
  FOREACH tbl IN ARRAY ARRAY[
    'invoice_sequences',
    'credit_notes',
    'credit_note_lines',
    'journal_entries',
    'journal_lines'
  ]
  LOOP
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated;', tbl);
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', tbl);
    EXECUTE format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY;', tbl);
  END LOOP;
END;
$$;

-- Credit notes visible to commercial & finance roles (no cost column exposed to salesperson)
GRANT SELECT ON public.credit_notes TO authenticated;
GRANT SELECT (
  id, credit_note_id, product_id, warehouse_id, quantity, unit_price_etb,
  serial_numbers, line_total_etb, created_at
) ON public.credit_note_lines TO authenticated;

-- Double-entry accounting journal strictly restricted to finance/admin roles
GRANT SELECT ON public.journal_entries TO authenticated;
GRANT SELECT ON public.journal_lines TO authenticated;

DROP POLICY IF EXISTS invoice_seq_deny_direct ON public.invoice_sequences;
CREATE POLICY invoice_seq_deny_direct ON public.invoice_sequences
  FOR ALL TO authenticated, anon
  USING (false)
  WITH CHECK (false);

DROP POLICY IF EXISTS credit_notes_select_authorized ON public.credit_notes;
CREATE POLICY credit_notes_select_authorized ON public.credit_notes
  FOR SELECT TO authenticated
  USING (
    public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'accountant')
    OR (
      public.current_role() = 'salesperson'
      AND EXISTS (
        SELECT 1 FROM public.sales s
        WHERE s.id = credit_notes.original_sale_id
          AND (s.sold_by_uid = auth.uid() OR s.registered_by_uid = auth.uid())
      )
    )
  );

DROP POLICY IF EXISTS credit_note_lines_select_authorized ON public.credit_note_lines;
CREATE POLICY credit_note_lines_select_authorized ON public.credit_note_lines
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.credit_notes cn
      WHERE cn.id = credit_note_lines.credit_note_id
    )
  );

DROP POLICY IF EXISTS journal_entries_select_finance ON public.journal_entries;
CREATE POLICY journal_entries_select_finance ON public.journal_entries
  FOR SELECT TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

DROP POLICY IF EXISTS journal_lines_select_finance ON public.journal_lines;
CREATE POLICY journal_lines_select_finance ON public.journal_lines
  FOR SELECT TO authenticated
  USING (public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

-- Append-only immutability on credit_notes, credit_note_lines, journal_entries, journal_lines
CREATE OR REPLACE FUNCTION public.prevent_financial_doc_mutation()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION '% is strictly append-only; UPDATE and DELETE are forbidden.', TG_TABLE_NAME;
END;
$$;

DROP TRIGGER IF EXISTS trg_credit_notes_immutable ON public.credit_notes;
CREATE TRIGGER trg_credit_notes_immutable
  BEFORE UPDATE OR DELETE ON public.credit_notes
  FOR EACH ROW EXECUTE FUNCTION public.prevent_financial_doc_mutation();

DROP TRIGGER IF EXISTS trg_credit_note_lines_immutable ON public.credit_note_lines;
CREATE TRIGGER trg_credit_note_lines_immutable
  BEFORE UPDATE OR DELETE ON public.credit_note_lines
  FOR EACH ROW EXECUTE FUNCTION public.prevent_financial_doc_mutation();

DROP TRIGGER IF EXISTS trg_journal_entries_immutable ON public.journal_entries;
CREATE TRIGGER trg_journal_entries_immutable
  BEFORE UPDATE OR DELETE ON public.journal_entries
  FOR EACH ROW EXECUTE FUNCTION public.prevent_financial_doc_mutation();

DROP TRIGGER IF EXISTS trg_journal_lines_immutable ON public.journal_lines;
CREATE TRIGGER trg_journal_lines_immutable
  BEFORE UPDATE OR DELETE ON public.journal_lines
  FOR EACH ROW EXECUTE FUNCTION public.prevent_financial_doc_mutation();

-- ----------------------------------------------------------------------------
-- 3. Finalized Invoice Immutability Guards on sales & sale_lines
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.enforce_sale_immutability()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  v_trusted_rpc boolean := current_setting('app.trusted_sale_rpc', true) = 'true';
  v_allow_credit boolean := current_setting('app.allow_credit_note_transition', true) = 'true';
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

  -- TG_OP = 'UPDATE'
  IF OLD.status IN ('finalized', 'credited') THEN
    IF NOT v_trusted_rpc THEN
      RAISE EXCEPTION 'FINALIZED_INVOICE_IMMUTABLE: Finalized invoices are immutable; corrections require a credit note.';
    END IF;

    -- Even inside trusted RPCs, core commercial terms and invoice numbers are immutable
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

DROP TRIGGER IF EXISTS trg_sales_immutability ON public.sales;
CREATE TRIGGER trg_sales_immutability
  BEFORE INSERT OR UPDATE OR DELETE ON public.sales
  FOR EACH ROW EXECUTE FUNCTION public.enforce_sale_immutability();

CREATE OR REPLACE FUNCTION public.enforce_sale_lines_immutability()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  v_sale_id uuid := COALESCE(NEW.sale_id, OLD.sale_id);
  v_status text;
BEGIN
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

DROP TRIGGER IF EXISTS trg_sale_lines_immutability ON public.sale_lines;
CREATE TRIGGER trg_sale_lines_immutability
  BEFORE INSERT OR UPDATE OR DELETE ON public.sale_lines
  FOR EACH ROW EXECUTE FUNCTION public.enforce_sale_lines_immutability();

-- ----------------------------------------------------------------------------
-- 4. Gapless Number Allocator & Secure Customer Creation RPC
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
SET search_path = public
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
    ELSE 'JE'
  END;

  IF v_branch = 'HQ' THEN
    RETURN format('%s-%s-%s', v_prefix, p_fiscal_year, lpad(v_seq::text, 6, '0'));
  END IF;
  RETURN format('%s-%s-%s-%s', v_prefix, v_branch, p_fiscal_year, lpad(v_seq::text, 6, '0'));
END;
$$;

REVOKE ALL ON FUNCTION public._next_gapless_doc_number(uuid, text, text, integer) FROM PUBLIC, anon, authenticated;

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
SET search_path = public, extensions
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_clean_tin text := regexp_replace(COALESCE(p_tin_number, ''), '\s+', '', 'g');
  v_clean_phone text := trim(COALESCE(p_phone, ''));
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

  IF length(trim(COALESCE(p_name, ''))) < 2 THEN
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
    trim(p_name),
    COALESCE(NULLIF(trim(p_customer_type), ''), 'Corporate'),
    v_tin_enc,
    right(v_clean_tin, 4),
    v_phone_enc,
    right(regexp_replace(v_clean_phone, '\D', '', 'g'), 4),
    lower(trim(COALESCE(p_email, ''))),
    trim(COALESCE(p_address, '')),
    GREATEST(0, COALESCE(p_credit_limit_etb, 0)),
    v_uid
  )
  RETURNING id INTO v_id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'CUSTOMER_CREATED', 'customer', v_id::text,
    format('Registered customer %s (%s)', trim(p_name), COALESCE(p_customer_type, 'Corporate')),
    jsonb_build_object('credit_limit_etb', GREATEST(0, COALESCE(p_credit_limit_etb, 0)))
  );

  RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION public.create_customer_secure(text, text, text, text, text, text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_customer_secure(text, text, text, text, text, text, numeric) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. RPC: save_sale_draft(...) & approve_sale_discount(...)
--    Drafts receive a UUID draft_token (document_number remains NULL until finalize_invoice).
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
  p_draft_id uuid DEFAULT NULL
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
  v_settings public.settings%ROWTYPE;
  v_seller_uid uuid;
  v_sale_id uuid;
  v_draft_token uuid;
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

  IF p_doc_type NOT IN ('Invoice', 'Quotation') THEN
    RAISE EXCEPTION 'INVALID_DOC_TYPE';
  END IF;

  IF jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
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
    v_expires_at := now() + make_interval(hours => GREATEST(1, COALESCE(v_settings.quote_expiry_hours, 48)));
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  PERFORM set_config('app.trusted_sale_rpc', 'true', true);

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
    v_sale_id := gen_random_uuid();
    v_draft_token := gen_random_uuid();
    INSERT INTO public.sales (
      id, draft_token, document_number, doc_type, status, customer_id,
      branch_code, sold_by_uid, registered_by_uid, expires_at, notes
    )
    VALUES (
      v_sale_id, v_draft_token, NULL, p_doc_type, 'draft', p_customer_id,
      COALESCE(NULLIF(upper(trim(p_branch_code)), ''), 'HQ'),
      v_seller_uid, v_uid, v_expires_at, COALESCE(trim(p_notes), '')
    );
  END IF;

  FOR v_item IN SELECT * FROM jsonb_array_elements(p_items)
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
      WHEN NULLIF(trim(COALESCE(v_item ->> 'warehouseId', '')), '') IS NOT NULL
        THEN public._resolve_warehouse_id(v_item ->> 'warehouseId')
      ELSE COALESCE(v_prod.default_warehouse_id, public._resolve_warehouse_id('Kaliti Main Hub'))
    END;

    SELECT ARRAY(
      SELECT DISTINCT upper(trim(x))
      FROM jsonb_array_elements_text(COALESCE(v_item -> 'serialNumbers', '[]'::jsonb)) AS x
      WHERE trim(x) <> ''
    ) INTO v_serials;

    INSERT INTO public.sale_lines (
      sale_id, product_id, warehouse_id, quantity, unit_price_etb,
      unit_cost_etb, serial_numbers, line_total_etb
    )
    VALUES (
      v_sale_id, v_prod.id, v_wh_id, v_qty, v_unit_price,
      COALESCE(NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb),
      to_jsonb(COALESCE(v_serials, '{}'::text[])),
      v_line_total
    );

    -- Optionally reserve serials on draft quotation/order under row lock
    IF COALESCE(p_reserve_serials, false) AND v_prod.is_serialized AND COALESCE(array_length(v_serials, 1), 0) > 0 THEN
      IF array_length(v_serials, 1) <> v_qty THEN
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
      branch_code = COALESCE(NULLIF(upper(trim(p_branch_code)), ''), 'HQ'),
      subtotal_etb = v_subtotal,
      discount_percent = v_discount,
      discount_approved_by = v_approved_by,
      tax_rate_percent = v_tax_rate,
      tax_amount_etb = v_tax_amount,
      total_amount_etb = v_total,
      sold_by_uid = v_seller_uid,
      expires_at = v_expires_at,
      notes = COALESCE(trim(p_notes), ''),
      updated_at = now()
  WHERE id = v_sale_id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SALE_DRAFT_SAVED', 'sale', v_sale_id::text,
    format('Saved %s draft %s (ETB %s)', p_doc_type, v_draft_token, v_total),
    jsonb_build_object('draft_token', v_draft_token, 'discount_percent', v_discount)
  );

  RETURN jsonb_build_object(
    'id', v_sale_id,
    'draft_token', v_draft_token,
    'status', 'draft',
    'subtotal_etb', v_subtotal,
    'discount_percent', v_discount,
    'tax_amount_etb', v_tax_amount,
    'total_amount_etb', v_total,
    'expires_at', v_expires_at
  );
END;
$$;

REVOKE ALL ON FUNCTION public.save_sale_draft(
  text, uuid, jsonb, boolean, numeric, uuid, text, text, boolean, uuid
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_sale_draft(
  text, uuid, jsonb, boolean, numeric, uuid, text, text, boolean, uuid
) TO authenticated;

CREATE OR REPLACE FUNCTION public.approve_sale_discount(p_sale_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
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

  PERFORM set_config('app.trusted_sale_rpc', 'true', true);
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

REVOKE ALL ON FUNCTION public.approve_sale_discount(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_sale_discount(uuid) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. RPC: finalize_invoice(draft_id, ...)
--    Single-transaction finalization:
--    1) Auth/role/MFA + accounting period lock + discount approval check
--    2) Expire stale reservations + lock customer credit limit check
--    3) Lock products + lock & verify serials / ledger stock
--    4) Assign gapless INV-YYYY-NNNNNN invoice number
--    5) Write release + sale movements, mark serials sold, start warranty
--    6) Record initial payment/cash-bank ledger + post balanced journal entries
--    7) Write tamper-evident audit_log + refresh MV
-- ----------------------------------------------------------------------------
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
SET search_path = public, extensions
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
  v_method text := COALESCE(NULLIF(trim(p_payment_method), ''), 'Bank Transfer');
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

  -- Lock draft sale exclusively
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

  -- Check discount approval
  IF v_sale.discount_percent > COALESCE(v_settings.max_unapproved_discount_percent, 5.00)
     AND v_sale.discount_approved_by IS NULL THEN
    IF v_role IN ('super_admin', 'general_manager', 'sales_manager') THEN
      v_sale.discount_approved_by := v_uid;
    ELSE
      RAISE EXCEPTION 'DISCOUNT_APPROVAL_REQUIRED: Discount % exceeds limit (%). Manager approval required.',
        v_sale.discount_percent, COALESCE(v_settings.max_unapproved_discount_percent, 5.00);
    END IF;
  END IF;

  -- Expire stale reservations before verifying stock & serial availability
  PERFORM public.expire_stale_reservations();

  -- Lock customer & enforce credit limit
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

  -- Assign gapless server-side invoice number inside transaction
  v_inv_number := public._next_gapless_doc_number(
    v_settings.company_id,
    v_sale.branch_code,
    'Invoice',
    EXTRACT(YEAR FROM now())::integer
  );

  -- Process every sale line atomically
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
      v_serial_count := COALESCE(jsonb_array_length(v_line.serial_numbers), 0);
      IF v_serial_count <> v_line.quantity THEN
        RAISE EXCEPTION 'COUNT_MISMATCH: Line for % requires % serial numbers (got %).', v_prod.model_number, v_line.quantity, v_serial_count;
      END IF;

      FOR v_sn IN
        SELECT upper(trim(value))
        FROM jsonb_array_elements_text(v_line.serial_numbers)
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

        -- Release prior reservation for this draft first, then write sale deduction
        IF v_serial.status = 'reserved' THEN
          INSERT INTO public.stock_movements (
            product_id, warehouse_id, serial_id, movement_type, quantity_delta,
            reason, reference_code, document_id, performed_by_uid
          )
          VALUES (
            v_prod.id, v_serial.warehouse_id, v_serial.id, 'release', -1,
            format('Converted reservation to invoice %s', v_inv_number),
            v_inv_number, v_sale.id, v_uid
          );
        END IF;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_serial.warehouse_id, v_serial.id, 'sale', -1,
          format('Sold on invoice %s to %s', v_inv_number, v_customer.name),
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
        format('Sold on invoice %s to %s', v_inv_number, v_customer.name),
        v_inv_number, v_sale.id, v_uid
      );
    END IF;
  END LOOP;

  -- Finalize sale document (guarded by trusted RPC flag)
  PERFORM set_config('app.trusted_sale_rpc', 'true', true);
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

  -- Record initial payment & cash/bank inflow
  IF v_paid > 0 THEN
    INSERT INTO public.payments (
      direction, sale_id, amount_etb, payment_method, account, reference_code, recorded_by_uid
    )
    VALUES (
      'inbound', v_sale.id, v_paid, v_method, v_account,
      COALESCE(NULLIF(trim(p_reference), ''), v_inv_number), v_uid
    );

    INSERT INTO public.cash_bank_ledger (
      account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
    )
    VALUES (
      v_account, 'Inflow', 'Sale Payment', v_sale.id,
      COALESCE(NULLIF(trim(p_reference), ''), v_inv_number),
      format('Invoice %s initial collection (%s)', v_inv_number, v_customer.name),
      v_paid, v_uid
    );
  END IF;

  -- Post balanced double-entry accounting journal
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
    format('Invoice %s finalized for %s', v_inv_number, v_customer.name),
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
    format('Finalized invoice %s for %s (Total ETB %s, Paid ETB %s)', v_inv_number, v_customer.name, v_sale.total_amount_etb, v_paid),
    jsonb_build_object(
      'document_number', v_inv_number,
      'journal_entry', v_je_number,
      'total_amount_etb', v_sale.total_amount_etb,
      'paid_amount_etb', v_paid,
      'cogs_etb', v_total_cogs
    )
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN jsonb_build_object(
    'id', v_sale.id,
    'document_number', v_inv_number,
    'journal_entry_number', v_je_number,
    'status', 'finalized',
    'total_amount_etb', v_sale.total_amount_etb,
    'paid_amount_etb', v_paid
  );
END;
$$;

REVOKE ALL ON FUNCTION public.finalize_invoice(uuid, numeric, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finalize_invoice(uuid, numeric, text, text, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. RPC: record_sale_payment_server(...)
-- ----------------------------------------------------------------------------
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
SET search_path = public, extensions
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
  v_method text := COALESCE(NULLIF(trim(p_payment_method), ''), 'Bank Transfer');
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

  PERFORM set_config('app.trusted_sale_rpc', 'true', true);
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
    COALESCE(NULLIF(trim(p_reference), ''), v_sale.document_number), v_uid
  );

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
  )
  VALUES (
    v_account, 'Inflow', 'Sale Payment', v_sale.id,
    COALESCE(NULLIF(trim(p_reference), ''), v_sale.document_number),
    format('Customer payment on invoice %s', v_sale.document_number),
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
    format('Payment received on invoice %s', v_sale.document_number),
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
    format('Recorded ETB %s payment on invoice %s (%s)', v_amt, v_sale.document_number, v_account),
    jsonb_build_object('document_number', v_sale.document_number, 'amount_etb', v_amt)
  );

  RETURN jsonb_build_object('id', v_sale.id, 'paid_amount_etb', v_next_paid, 'journal_entry_number', v_je_number);
END;
$$;

REVOKE ALL ON FUNCTION public.record_sale_payment_server(uuid, numeric, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_sale_payment_server(uuid, numeric, text, text, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 8. RPC: issue_credit_note(sale_id, reason, refund_account, restock)
--    Reverses a finalized immutable invoice cleanly with gapless CN-YYYY-NNNNNN
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.issue_credit_note(
  p_sale_id uuid,
  p_reason text,
  p_refund_account text DEFAULT 'Bank',
  p_restock boolean DEFAULT true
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
  v_settings public.settings%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_cn_id uuid;
  v_cn_number text;
  v_je_number text;
  v_je_id uuid;
  v_clean_reason text := trim(COALESCE(p_reason, ''));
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
        FOR v_sn IN SELECT upper(trim(value)) FROM jsonb_array_elements_text(v_line.serial_numbers)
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
                notes = format('Returned on Credit Note %s: %s', v_cn_number, v_clean_reason),
                updated_at = now()
            WHERE id = v_serial.id;

            INSERT INTO public.stock_movements (
              product_id, warehouse_id, serial_id, movement_type, quantity_delta,
              reason, reference_code, document_id, performed_by_uid
            )
            VALUES (
              v_prod.id, v_serial.warehouse_id, v_serial.id, 'return', 1,
              format('Credit Note %s for %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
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
          format('Credit Note %s for %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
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
      format('Credit note refund %s for invoice %s', v_cn_number, v_sale.document_number),
      v_sale.paid_amount_etb, v_uid
    );
  END IF;

  -- Post reversing double-entry accounting journal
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
    format('Credit Note %s reversing Invoice %s', v_cn_number, v_sale.document_number),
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

  PERFORM set_config('app.trusted_sale_rpc', 'true', true);
  PERFORM set_config('app.allow_credit_note_transition', 'true', true);
  UPDATE public.sales
  SET status = 'credited',
      updated_at = now()
  WHERE id = v_sale.id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'CREDIT_NOTE_ISSUED', 'credit_note', v_cn_id::text,
    format('Issued Credit Note %s against Invoice %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
    jsonb_build_object(
      'credit_note_number', v_cn_number,
      'original_invoice', v_sale.document_number,
      'total_amount_etb', v_sale.total_amount_etb,
      'restocked', COALESCE(p_restock, true)
    )
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN jsonb_build_object(
    'id', v_cn_id,
    'credit_note_number', v_cn_number,
    'original_sale_id', v_sale.id,
    'journal_entry_number', v_je_number,
    'total_amount_etb', v_sale.total_amount_etb
  );
END;
$$;

REVOKE ALL ON FUNCTION public.issue_credit_note(uuid, text, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.issue_credit_note(uuid, text, text, boolean) TO authenticated;
-- ===== Read-only check: list public tables and return count =====
SELECT tablename AS public_table, COUNT(*) OVER () AS public_table_count FROM pg_catalog.pg_tables WHERE schemaname = 'public' ORDER BY tablename;
