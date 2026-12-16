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
