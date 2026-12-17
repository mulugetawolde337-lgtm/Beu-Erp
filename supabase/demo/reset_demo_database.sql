-- ============================================================================
-- BEU ERP - DEV/EVALUATION ONLY: Reset Demo Database
-- File: supabase/demo/reset_demo_database.sql
--
-- WARNING: DEV-ONLY SCRIPT. NEVER RUN ON A PRODUCTION WORKSPACE.
-- Refuses to execute unless public.settings.demo_mode = true.
-- Uses session_replication_role = replica inside a single transaction so
-- append-only triggers on financial, stock, and audit tables are bypassed
-- cleanly and restored to origin before commit.
-- ============================================================================

BEGIN;

-- 1. Mandatory Safety Guard: refuse unless settings.demo_mode = true
DO $$
DECLARE
  v_has_demo_col boolean := false;
  v_demo_mode boolean := false;
BEGIN
  SELECT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'settings'
      AND column_name = 'demo_mode'
  ) INTO v_has_demo_col;

  IF NOT v_has_demo_col THEN
    RAISE EXCEPTION 'RESET_REFUSED: public.settings.demo_mode column is missing. This database is not marked as a demo database.';
  END IF;

  SELECT COALESCE(bool_or(demo_mode), false)
  INTO v_demo_mode
  FROM public.settings;

  IF NOT v_demo_mode THEN
    RAISE EXCEPTION 'RESET_REFUSED: settings.demo_mode is not true. Refusing to truncate a non-demo or production database.';
  END IF;
END;
$$;

-- 2. Clear any demo session business date override
SELECT pg_catalog.set_config('app.demo_business_date', '', false);

-- 3. Disable demo business date helper functions so production calls always use CURRENT_DATE / now()
CREATE OR REPLACE FUNCTION public._demo_business_date()
RETURNS date
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CURRENT_DATE;
$$;

CREATE OR REPLACE FUNCTION public._demo_business_ts()
RETURNS timestamptz
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT now();
$$;

REVOKE ALL ON FUNCTION public._demo_business_date() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._demo_business_ts() FROM PUBLIC, anon, authenticated;

-- 4. Bypass append-only triggers during dev-only demo reset
SET LOCAL session_replication_role = replica;

-- Truncate all transactional, operational, and demo config tables.
-- Note: public.chart_of_accounts is static system reference data (Migration 013) and is preserved.
TRUNCATE TABLE
  public.audit_log,
  public.journal_lines,
  public.journal_entries,
  public.credit_note_lines,
  public.credit_notes,
  public.delivery_note_items,
  public.delivery_notes,
  public.warranty_claims,
  public.warranties,
  public.service_records,
  public.payments,
  public.cash_bank_ledger,
  public.expenses,
  public.stock_movements,
  public.serial_numbers,
  public.sale_lines,
  public.sales,
  public.purchase_order_receipt_lines,
  public.purchase_order_receipts,
  public.purchase_order_cost_lines,
  public.purchase_order_lines,
  public.purchase_orders,
  public.letters_of_credit,
  public.customers,
  public.suppliers,
  public.products,
  public.invoice_sequences,
  public.accounting_periods,
  public.backup_history,
  public.migration_runs,
  public.auth_login_attempts,
  public._internal_rpc_guard,
  public.warehouses,
  public.settings,
  public.companies,
  public.profiles
RESTART IDENTITY CASCADE;

-- Remove demo auth accounts flagged as demo_account (never touches non-demo accounts)
DELETE FROM auth.users
WHERE COALESCE(raw_user_meta_data ->> 'is_demo_account', 'false') = 'true';

-- Restore trigger enforcement before finishing transaction
SET LOCAL session_replication_role = origin;

-- 5. Restore initial default warehouses expected by bootstrap & clean_start
INSERT INTO public.warehouses (code, name, region, is_active)
VALUES
  ('KALITI', 'Kaliti Main Hub', 'Addis Ababa', true),
  ('BOLE', 'Bole Showroom', 'Addis Ababa', true),
  ('ADAMA', 'Adama Depot', 'Oromia', true)
ON CONFLICT (code) DO UPDATE
  SET name = EXCLUDED.name,
      region = EXCLUDED.region,
      is_active = true;

-- 6. Refresh stock summary materialized view
SELECT public.refresh_stock_summary_mv();

-- 7. Post-reset verification
DO $$
DECLARE
  v_rem bigint := 0;
BEGIN
  SELECT
    (SELECT count(*) FROM public.companies)
    + (SELECT count(*) FROM public.settings)
    + (SELECT count(*) FROM public.products)
    + (SELECT count(*) FROM public.suppliers)
    + (SELECT count(*) FROM public.customers)
    + (SELECT count(*) FROM public.purchase_orders)
    + (SELECT count(*) FROM public.sales)
    + (SELECT count(*) FROM public.journal_entries)
    + (SELECT count(*) FROM public.audit_log)
    + (SELECT count(*) FROM public.profiles)
  INTO v_rem;

  IF v_rem <> 0 THEN
    RAISE EXCEPTION 'RESET_VERIFICATION_FAILED: Expected 0 operational rows after reset, found %.', v_rem;
  END IF;

  RAISE NOTICE 'BEU ERP demo database reset complete. All operational tables cleared, chart_of_accounts preserved, default warehouses restored, and demo date override disabled.';
END;
$$;

COMMIT;
