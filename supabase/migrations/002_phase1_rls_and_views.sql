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
