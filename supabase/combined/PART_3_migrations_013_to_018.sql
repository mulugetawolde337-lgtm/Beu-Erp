-- ===== 013_phase5_accounting_schema_coa_periods_fx_lc.sql =====
-- ============================================================================
-- BEU ERP - Phase 5 Migration 013: Accounting Integrity Schema
-- Chart of Accounts, DB-Level Double-Entry Balance Constraint,
-- Accounting Periods & Period-Lock Triggers, Itemized Landed Cost,
-- Partial PO Receipts, FX Tracking, Product Weight & LC / Bank Margin
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- All SECURITY DEFINER functions strictly use SET search_path = ''.
-- NOTE: Never alters migrations 001-012.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Chart of Accounts (COA) + System Account Protection + Journal FK
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.chart_of_accounts (
  code text PRIMARY KEY,
  name text NOT NULL,
  name_am text NOT NULL DEFAULT '',
  account_type text NOT NULL CHECK (account_type IN ('asset', 'liability', 'equity', 'revenue', 'cogs', 'expense')),
  normal_balance text NOT NULL CHECK (normal_balance IN ('debit', 'credit')),
  is_system boolean NOT NULL DEFAULT false,
  is_active boolean NOT NULL DEFAULT true,
  description text NOT NULL DEFAULT '',
  created_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- Seed core BEU ERP accounts (idempotent)
INSERT INTO public.chart_of_accounts (code, name, name_am, account_type, normal_balance, is_system, is_active, description)
VALUES
  ('1010', 'Cash on Hand (ETB)', 'በእጅ ያለ ጥሬ ገንዘብ (ብር)', 'asset', 'debit', true, true, 'Physical Ethiopian Birr cash box and branch petty cash'),
  ('1020', 'Bank Account (ETB)', 'የባንክ ሂሳብ (ብር)', 'asset', 'debit', true, true, 'Primary Ethiopian Birr operating bank accounts'),
  ('1200', 'Accounts Receivable', 'ተሰብሳቢ ሂሳቦች (AR)', 'asset', 'debit', true, true, 'Customer credit invoice balances owed to BEU'),
  ('1400', 'Inventory Asset', 'የንብረት ክምችት ሀብት', 'asset', 'debit', true, true, 'Landed-cost valuation of generators, pumps, and spare parts'),
  ('1500', 'LC Bank Margin Deposit', 'የኤልሲ ባንክ ማርጅን ተቀማጭ', 'asset', 'debit', true, true, 'Restricted bank margin cash blocked for import Letters of Credit'),
  ('2000', 'Accounts Payable', 'ተከፋይ ሂሳቦች (AP)', 'liability', 'credit', true, true, 'Foreign & local supplier obligations for received shipments'),
  ('2200', 'VAT Output Payable', 'ተከፋይ ቫት (VAT)', 'liability', 'credit', true, true, 'Configurable VAT collected on finalized invoices net of credit notes'),
  ('3000', 'Owner Capital / Opening Equity', 'የባለቤት ካፒታል / መነሻ ፍትሃዊ ድርሻ', 'equity', 'credit', true, true, 'Paid-in capital and opening balance equity'),
  ('3200', 'Retained Earnings', 'የተጠራቀመ ትርፍ', 'equity', 'credit', true, true, 'Accumulated net profit carried forward'),
  ('4000', 'Equipment Sales Revenue', 'የማሽን ሽያጭ ገቢ', 'revenue', 'credit', true, true, 'Net equipment & parts sales revenue excluding VAT'),
  ('4100', 'Sales Returns & Allowances', 'የተመለሱ ሽያጮች እና ቅናሾች', 'revenue', 'debit', true, true, 'Contra-revenue account for issued credit notes'),
  ('4200', 'Realized FX Gain', 'የውጭ ምንዛሬ ትርፍ', 'revenue', 'credit', true, true, 'Favorable ETB exchange variance when settling foreign POs'),
  ('4300', 'Service & Maintenance Revenue', 'የጥገና እና አገልግሎት ገቢ', 'revenue', 'credit', false, true, 'Workshop and field commissioning revenue'),
  ('5000', 'Cost of Goods Sold', 'የተሸጡ እቃዎች ወጪ (COGS)', 'cogs', 'debit', true, true, 'Landed inventory cost recognized upon invoice finalization'),
  ('5100', 'Warranty & Service Cost', 'የዋስትና እና ጥገና ቀጥተኛ ወጪ', 'cogs', 'debit', false, true, 'Parts and labor cost for warranty and service jobs'),
  ('6000', 'Operating Expenses', 'የሥራ ማስኬጃ ወጪዎች', 'expense', 'debit', true, true, 'General administrative, fuel, logistics, and operating expenses'),
  ('6100', 'Rent & Utilities Expense', 'የኪራይ እና የመብራት/ውሃ ወጪ', 'expense', 'debit', false, true, 'Warehouse and showroom rent, electricity, telecom'),
  ('6200', 'Payroll & Staff Expense', 'የደመወዝ እና የሰራተኛ ወጪ', 'expense', 'debit', false, true, 'Staff salaries, allowances, and technician pay'),
  ('6300', 'Realized FX Loss', 'የውጭ ምንዛሬ ኪሳራ', 'expense', 'debit', true, true, 'Unfavorable ETB exchange variance when settling foreign POs')
ON CONFLICT (code) DO UPDATE
  SET name_am = CASE WHEN public.chart_of_accounts.name_am = '' THEN EXCLUDED.name_am ELSE public.chart_of_accounts.name_am END,
      is_system = public.chart_of_accounts.is_system OR EXCLUDED.is_system;

-- Backfill any historical journal_lines codes so adding FK never fails
INSERT INTO public.chart_of_accounts (code, name, name_am, account_type, normal_balance, is_system, is_active)
SELECT DISTINCT
  jl.account_code,
  COALESCE(NULLIF(pg_catalog.btrim(jl.account_name), ''), jl.account_code),
  COALESCE(NULLIF(pg_catalog.btrim(jl.account_name), ''), jl.account_code),
  CASE pg_catalog.left(jl.account_code, 1)
    WHEN '1' THEN 'asset'
    WHEN '2' THEN 'liability'
    WHEN '3' THEN 'equity'
    WHEN '4' THEN 'revenue'
    WHEN '5' THEN 'cogs'
    ELSE 'expense'
  END,
  CASE
    WHEN pg_catalog.left(jl.account_code, 1) IN ('2', '3', '4') THEN 'credit'
    ELSE 'debit'
  END,
  false,
  true
FROM public.journal_lines jl
ON CONFLICT (code) DO NOTHING;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid = 'public.journal_lines'::regclass
      AND conname = 'fk_journal_lines_coa'
  ) THEN
    ALTER TABLE public.journal_lines
      ADD CONSTRAINT fk_journal_lines_coa
      FOREIGN KEY (account_code) REFERENCES public.chart_of_accounts(code)
      ON UPDATE RESTRICT ON DELETE RESTRICT;
  END IF;
END;
$$;

-- Protect system accounts & posted accounts from deletion/corruption
CREATE OR REPLACE FUNCTION public.trg_protect_chart_of_accounts()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.is_system THEN
      RAISE EXCEPTION 'SYSTEM_ACCOUNT_PROTECTED: System account % (%) cannot be deleted.', OLD.code, OLD.name;
    END IF;
    IF EXISTS (SELECT 1 FROM public.journal_lines WHERE account_code = OLD.code LIMIT 1) THEN
      RAISE EXCEPTION 'ACCOUNT_IN_USE: Account % (%) has posted journal lines and cannot be deleted; deactivate instead.', OLD.code, OLD.name;
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF OLD.is_system THEN
      IF NEW.is_active = false THEN
        RAISE EXCEPTION 'SYSTEM_ACCOUNT_PROTECTED: System account % (%) cannot be deactivated.', OLD.code, OLD.name;
      END IF;
      IF NEW.account_type IS DISTINCT FROM OLD.account_type OR NEW.normal_balance IS DISTINCT FROM OLD.normal_balance THEN
        RAISE EXCEPTION 'SYSTEM_ACCOUNT_PROTECTED: Account type/normal balance of system account % cannot be altered.', OLD.code;
      END IF;
    ELSIF EXISTS (SELECT 1 FROM public.journal_lines WHERE account_code = OLD.code LIMIT 1) THEN
      IF NEW.account_type IS DISTINCT FROM OLD.account_type OR NEW.normal_balance IS DISTINCT FROM OLD.normal_balance THEN
        RAISE EXCEPTION 'ACCOUNT_IN_USE: Account % has posted journal lines; account type cannot be changed.', OLD.code;
      END IF;
    END IF;
    NEW.updated_at := now();
    RETURN NEW;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_protect_chart_of_accounts ON public.chart_of_accounts;
CREATE TRIGGER trg_protect_chart_of_accounts
  BEFORE UPDATE OR DELETE ON public.chart_of_accounts
  FOR EACH ROW EXECUTE FUNCTION public.trg_protect_chart_of_accounts();

-- ----------------------------------------------------------------------------
-- 2. Journal Entries Extensions + DB-Level Double-Entry Balance Enforcement
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_conname text;
BEGIN
  SELECT conname INTO v_conname
  FROM pg_catalog.pg_constraint
  WHERE conrelid = 'public.journal_entries'::regclass
    AND contype = 'c'
    AND pg_catalog.pg_get_constraintdef(oid) LIKE '%source_type%';

  IF v_conname IS NOT NULL THEN
    EXECUTE pg_catalog.format('ALTER TABLE public.journal_entries DROP CONSTRAINT %I;', v_conname);
  END IF;

  ALTER TABLE public.journal_entries
    ADD CONSTRAINT chk_journal_entries_source_type
    CHECK (
      source_type IN (
        'invoice_finalization',
        'credit_note',
        'sale_payment',
        'expense',
        'purchase_receipt',
        'supplier_payment',
        'fx_gain_loss',
        'manual_journal',
        'journal_reversal',
        'lc_margin',
        'service_charge',
        'opening_balance'
      )
    );
END;
$$;

ALTER TABLE public.journal_entries
  ADD COLUMN IF NOT EXISTS reversed_entry_id uuid REFERENCES public.journal_entries(id),
  ADD COLUMN IF NOT EXISTS is_test_data boolean NOT NULL DEFAULT false;

CREATE UNIQUE INDEX IF NOT EXISTS idx_journal_entries_reversed_entry_uniq
  ON public.journal_entries(reversed_entry_id)
  WHERE reversed_entry_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_journal_entries_entry_date
  ON public.journal_entries(entry_date DESC, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_journal_lines_account_code
  ON public.journal_lines(account_code);

CREATE OR REPLACE FUNCTION public.trg_enforce_journal_entry_balance()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_entry_id uuid := CASE
    WHEN TG_TABLE_NAME = 'journal_entries' THEN COALESCE(NEW.id, OLD.id)
    ELSE COALESCE(NEW.journal_entry_id, OLD.journal_entry_id)
  END;
  v_exists boolean;
  v_debit numeric(14,2);
  v_credit numeric(14,2);
  v_line_count integer;
BEGIN
  IF v_entry_id IS NULL THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  SELECT EXISTS (SELECT 1 FROM public.journal_entries WHERE id = v_entry_id) INTO v_exists;
  IF NOT v_exists THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  SELECT
    COUNT(*)::integer,
    COALESCE(ROUND(SUM(debit_etb), 2), 0),
    COALESCE(ROUND(SUM(credit_etb), 2), 0)
  INTO v_line_count, v_debit, v_credit
  FROM public.journal_lines
  WHERE journal_entry_id = v_entry_id;

  IF v_line_count < 2 OR v_debit <= 0 OR v_debit IS DISTINCT FROM v_credit THEN
    RAISE EXCEPTION 'UNBALANCED_JOURNAL_ENTRY: Journal entry % must have at least 2 lines and Debit ETB % must equal Credit ETB % (> 0).',
      v_entry_id, v_debit, v_credit;
  END IF;

  RETURN COALESCE(NEW, OLD);
END;
$$;

DROP TRIGGER IF EXISTS trg_enforce_je_balance_on_entry ON public.journal_entries;
CREATE CONSTRAINT TRIGGER trg_enforce_je_balance_on_entry
  AFTER INSERT ON public.journal_entries
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.trg_enforce_journal_entry_balance();

DROP TRIGGER IF EXISTS trg_enforce_je_balance_on_lines ON public.journal_lines;
CREATE CONSTRAINT TRIGGER trg_enforce_je_balance_on_lines
  AFTER INSERT OR UPDATE OR DELETE ON public.journal_lines
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION public.trg_enforce_journal_entry_balance();

-- ----------------------------------------------------------------------------
-- 3. Accounting Periods & DB-Level Period Lock Triggers
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.accounting_periods (
  period_year integer NOT NULL CHECK (period_year BETWEEN 2000 AND 2100),
  period_month integer NOT NULL CHECK (period_month BETWEEN 1 AND 12),
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'closed')),
  closed_by_uid uuid REFERENCES auth.users(id),
  closed_at timestamptz,
  reopened_by_uid uuid REFERENCES auth.users(id),
  reopened_at timestamptz,
  reopen_reason text NOT NULL DEFAULT '',
  notes text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (period_year, period_month)
);

CREATE OR REPLACE FUNCTION public._assert_period_open(p_date date)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_trusted_restore boolean :=
    pg_catalog.current_setting('app.trusted_restore_rpc', true) = 'true'
    AND public._verify_internal_rpc_guard('restore', 'app.trusted_restore_nonce');
  v_date date := COALESCE(p_date, CURRENT_DATE);
  v_lock_before date;
  v_yr integer := EXTRACT(YEAR FROM v_date)::integer;
  v_mo integer := EXTRACT(MONTH FROM v_date)::integer;
  v_status text;
BEGIN
  IF v_trusted_restore THEN
    RETURN;
  END IF;

  SELECT period_lock_before INTO v_lock_before
  FROM public.settings
  ORDER BY created_at ASC
  LIMIT 1;

  IF v_lock_before IS NOT NULL AND v_date <= v_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: Accounting period through % is locked (date %).', v_lock_before, v_date;
  END IF;

  SELECT status INTO v_status
  FROM public.accounting_periods
  WHERE period_year = v_yr AND period_month = v_mo;

  IF v_status = 'closed' THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: Accounting period %-% is closed.', v_yr, pg_catalog.lpad(v_mo::text, 2, '0');
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public._assert_period_open(date) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.trg_enforce_accounting_period_open()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_check_date date;
BEGIN
  IF TG_TABLE_NAME = 'journal_entries' THEN
    v_check_date := NEW.entry_date;
  ELSIF TG_TABLE_NAME = 'expenses' THEN
    v_check_date := NEW.incurred_date;
  ELSIF TG_TABLE_NAME = 'purchase_order_receipts' THEN
    v_check_date := NEW.received_date;
  ELSIF TG_TABLE_NAME = 'payments' OR TG_TABLE_NAME = 'credit_notes' THEN
    v_check_date := (COALESCE(NEW.created_at, now()) AT TIME ZONE 'UTC')::date;
  ELSIF TG_TABLE_NAME = 'sales' THEN
    IF NEW.status NOT IN ('finalized', 'credited') THEN
      RETURN NEW;
    END IF;
    v_check_date := (COALESCE(NEW.finalized_at, now()) AT TIME ZONE 'UTC')::date;
  ELSE
    v_check_date := CURRENT_DATE;
  END IF;

  PERFORM public._assert_period_open(v_check_date);
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_period_lock_journal_entries ON public.journal_entries;
CREATE TRIGGER trg_period_lock_journal_entries
  BEFORE INSERT ON public.journal_entries
  FOR EACH ROW EXECUTE FUNCTION public.trg_enforce_accounting_period_open();

DROP TRIGGER IF EXISTS trg_period_lock_expenses ON public.expenses;
CREATE TRIGGER trg_period_lock_expenses
  BEFORE INSERT OR UPDATE ON public.expenses
  FOR EACH ROW EXECUTE FUNCTION public.trg_enforce_accounting_period_open();

DROP TRIGGER IF EXISTS trg_period_lock_payments ON public.payments;
CREATE TRIGGER trg_period_lock_payments
  BEFORE INSERT ON public.payments
  FOR EACH ROW EXECUTE FUNCTION public.trg_enforce_accounting_period_open();

DROP TRIGGER IF EXISTS trg_period_lock_credit_notes ON public.credit_notes;
CREATE TRIGGER trg_period_lock_credit_notes
  BEFORE INSERT ON public.credit_notes
  FOR EACH ROW EXECUTE FUNCTION public.trg_enforce_accounting_period_open();

DROP TRIGGER IF EXISTS trg_period_lock_sales_finalize ON public.sales;
CREATE TRIGGER trg_period_lock_sales_finalize
  BEFORE INSERT OR UPDATE ON public.sales
  FOR EACH ROW EXECUTE FUNCTION public.trg_enforce_accounting_period_open();

-- ----------------------------------------------------------------------------
-- 4. Product Weight, Allocation Setting, Partial PO Receiving, Landed Cost Lines,
--    FX Payment Columns & Letters of Credit (LC / Bank Margin)
-- ----------------------------------------------------------------------------
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS weight_kg numeric(12,3) NOT NULL DEFAULT 0 CHECK (weight_kg >= 0);

GRANT SELECT (weight_kg) ON public.products TO authenticated;

ALTER TABLE public.settings
  ADD COLUMN IF NOT EXISTS landed_cost_allocation_method text NOT NULL DEFAULT 'value'
    CHECK (landed_cost_allocation_method IN ('value', 'weight'));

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
    EXECUTE pg_catalog.format('ALTER TABLE public.invoice_sequences DROP CONSTRAINT %I;', v_conname);
  END IF;

  ALTER TABLE public.invoice_sequences
    ADD CONSTRAINT chk_invoice_sequences_doc_type
    CHECK (
      doc_type IN (
        'Invoice', 'Quotation', 'CreditNote', 'Journal', 'PurchaseOrder',
        'PurchaseReceipt', 'DeliveryNote', 'WarrantyClaim', 'ServiceRecord'
      )
    );
END;
$$;

DO $$
DECLARE
  v_conname text;
BEGIN
  SELECT conname INTO v_conname
  FROM pg_catalog.pg_constraint
  WHERE conrelid = 'public.purchase_orders'::regclass
    AND contype = 'c'
    AND pg_catalog.pg_get_constraintdef(oid) LIKE '%status%';

  IF v_conname IS NOT NULL THEN
    EXECUTE pg_catalog.format('ALTER TABLE public.purchase_orders DROP CONSTRAINT %I;', v_conname);
  END IF;

  ALTER TABLE public.purchase_orders
    ADD CONSTRAINT chk_purchase_orders_status
    CHECK (status IN ('Ordered', 'In Transit', 'Customs Clearance', 'Partially Received', 'Received'));
END;
$$;

ALTER TABLE public.purchase_orders
  ADD COLUMN IF NOT EXISTS foreign_total numeric(14,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS paid_foreign numeric(14,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS clearing_cost_etb numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS port_charges_etb numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS allocation_method text NOT NULL DEFAULT 'value'
    CHECK (allocation_method IN ('value', 'weight'));

ALTER TABLE public.purchase_order_lines
  ADD COLUMN IF NOT EXISTS received_quantity integer NOT NULL DEFAULT 0 CHECK (received_quantity >= 0);

-- Idempotent backfill for existing POs
UPDATE public.purchase_orders po
SET foreign_total = COALESCE((
  SELECT ROUND(SUM(pol.quantity * pol.unit_foreign_cost), 4)
  FROM public.purchase_order_lines pol
  WHERE pol.purchase_order_id = po.id
), 0)
WHERE po.foreign_total = 0
  AND EXISTS (SELECT 1 FROM public.purchase_order_lines pol WHERE pol.purchase_order_id = po.id);

UPDATE public.purchase_orders
SET paid_foreign = CASE
  WHEN foreign_total > 0 AND exchange_rate_to_etb > 0 AND paid_amount_etb > 0
    THEN LEAST(foreign_total, ROUND(paid_amount_etb / exchange_rate_to_etb, 4))
  ELSE paid_foreign
END
WHERE paid_foreign = 0 AND paid_amount_etb > 0;

UPDATE public.purchase_order_lines pol
SET received_quantity = pol.quantity
FROM public.purchase_orders po
WHERE pol.purchase_order_id = po.id
  AND po.status = 'Received'
  AND pol.received_quantity = 0;

CREATE TABLE IF NOT EXISTS public.purchase_order_cost_lines (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  purchase_order_id uuid NOT NULL REFERENCES public.purchase_orders(id) ON DELETE CASCADE,
  cost_type text NOT NULL CHECK (cost_type IN ('freight', 'duty', 'clearing', 'port_charges', 'other')),
  description text NOT NULL DEFAULT '',
  amount_etb numeric(14,2) NOT NULL CHECK (amount_etb >= 0),
  currency text NOT NULL DEFAULT 'ETB' CHECK (currency IN ('USD', 'EUR', 'CNY', 'AED', 'ETB')),
  foreign_amount numeric(14,4) NOT NULL DEFAULT 0 CHECK (foreign_amount >= 0),
  exchange_rate numeric(14,6) NOT NULL DEFAULT 1 CHECK (exchange_rate > 0),
  allocation_method text NOT NULL DEFAULT 'value' CHECK (allocation_method IN ('value', 'weight')),
  created_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.purchase_order_receipts (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  receipt_number text NOT NULL UNIQUE,
  purchase_order_id uuid NOT NULL REFERENCES public.purchase_orders(id) ON DELETE CASCADE,
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id),
  received_date date NOT NULL DEFAULT CURRENT_DATE,
  subtotal_landed_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (subtotal_landed_etb >= 0),
  notes text NOT NULL DEFAULT '',
  received_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.purchase_order_receipt_lines (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  receipt_id uuid NOT NULL REFERENCES public.purchase_order_receipts(id) ON DELETE CASCADE,
  po_line_id uuid NOT NULL REFERENCES public.purchase_order_lines(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id),
  quantity_received integer NOT NULL CHECK (quantity_received > 0),
  unit_landed_cost_etb numeric(14,2) NOT NULL CHECK (unit_landed_cost_etb >= 0),
  line_landed_cost_etb numeric(14,2) NOT NULL CHECK (line_landed_cost_etb >= 0),
  serial_numbers jsonb NOT NULL DEFAULT '[]'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

DROP TRIGGER IF EXISTS trg_period_lock_po_receipts ON public.purchase_order_receipts;
CREATE TRIGGER trg_period_lock_po_receipts
  BEFORE INSERT ON public.purchase_order_receipts
  FOR EACH ROW EXECUTE FUNCTION public.trg_enforce_accounting_period_open();

ALTER TABLE public.payments
  ADD COLUMN IF NOT EXISTS currency text NOT NULL DEFAULT 'ETB',
  ADD COLUMN IF NOT EXISTS foreign_amount numeric(14,4) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS exchange_rate_to_etb numeric(14,6) NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS realized_fx_gain_loss_etb numeric(14,2) NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS public.letters_of_credit (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  lc_number text NOT NULL UNIQUE,
  purchase_order_id uuid REFERENCES public.purchase_orders(id),
  supplier_id uuid NOT NULL REFERENCES public.suppliers(id),
  issuing_bank text NOT NULL,
  currency text NOT NULL CHECK (currency IN ('USD', 'EUR', 'CNY', 'AED', 'ETB')),
  lc_amount_foreign numeric(14,4) NOT NULL CHECK (lc_amount_foreign > 0),
  exchange_rate_to_etb numeric(14,6) NOT NULL CHECK (exchange_rate_to_etb > 0),
  margin_percent numeric(5,2) NOT NULL DEFAULT 0 CHECK (margin_percent >= 0 AND margin_percent <= 100),
  margin_amount_etb numeric(14,2) NOT NULL DEFAULT 0 CHECK (margin_amount_etb >= 0),
  margin_posted boolean NOT NULL DEFAULT false,
  status text NOT NULL DEFAULT 'opened' CHECK (status IN ('draft', 'opened', 'utilized', 'amended', 'expired', 'closed')),
  issue_date date NOT NULL DEFAULT CURRENT_DATE,
  expiry_date date NOT NULL,
  notes text NOT NULL DEFAULT '',
  created_by_uid uuid REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

DROP TRIGGER IF EXISTS trg_letters_of_credit_updated_at ON public.letters_of_credit;
CREATE TRIGGER trg_letters_of_credit_updated_at
  BEFORE UPDATE ON public.letters_of_credit
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE INDEX IF NOT EXISTS idx_po_cost_lines_po ON public.purchase_order_cost_lines(purchase_order_id);
CREATE INDEX IF NOT EXISTS idx_po_receipts_po ON public.purchase_order_receipts(purchase_order_id);
CREATE INDEX IF NOT EXISTS idx_po_receipt_lines_rec ON public.purchase_order_receipt_lines(receipt_id);
CREATE INDEX IF NOT EXISTS idx_lc_expiry_status ON public.letters_of_credit(status, expiry_date);

-- ----------------------------------------------------------------------------
-- 5. Enable & Force RLS on All Phase 5 Tables (Strict Role Isolation)
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  tbl text;
BEGIN
  FOREACH tbl IN ARRAY ARRAY[
    'chart_of_accounts',
    'accounting_periods',
    'purchase_order_cost_lines',
    'purchase_order_receipts',
    'purchase_order_receipt_lines',
    'letters_of_credit'
  ]
  LOOP
    EXECUTE pg_catalog.format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated;', tbl);
    EXECUTE pg_catalog.format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', tbl);
    EXECUTE pg_catalog.format('ALTER TABLE public.%I FORCE ROW LEVEL SECURITY;', tbl);
    EXECUTE pg_catalog.format('GRANT SELECT ON public.%I TO authenticated;', tbl);
  END LOOP;
END;
$$;

-- Finance-only tables: strictly super_admin, general_manager, accountant
DROP POLICY IF EXISTS chart_of_accounts_select_finance ON public.chart_of_accounts;
CREATE POLICY chart_of_accounts_select_finance ON public.chart_of_accounts
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

DROP POLICY IF EXISTS accounting_periods_select_finance ON public.accounting_periods;
CREATE POLICY accounting_periods_select_finance ON public.accounting_periods
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

DROP POLICY IF EXISTS letters_of_credit_select_finance ON public.letters_of_credit;
CREATE POLICY letters_of_credit_select_finance ON public.letters_of_credit
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'accountant'));

-- Import cost & receipt tables: match purchase_orders_privileged (exclude salesperson & warehouse_employee)
DROP POLICY IF EXISTS po_cost_lines_select_privileged ON public.purchase_order_cost_lines;
CREATE POLICY po_cost_lines_select_privileged ON public.purchase_order_cost_lines
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant'));

DROP POLICY IF EXISTS po_receipts_select_privileged ON public.purchase_order_receipts;
CREATE POLICY po_receipts_select_privileged ON public.purchase_order_receipts
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant'));

DROP POLICY IF EXISTS po_receipt_lines_select_privileged ON public.purchase_order_receipt_lines;
CREATE POLICY po_receipt_lines_select_privileged ON public.purchase_order_receipt_lines
  FOR SELECT TO authenticated
  USING (public.is_active_staff() AND public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant'));

-- Extend purchase_orders_privileged view cleanly (appending new columns at end)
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
  AND public.current_role() IN ('super_admin', 'general_manager', 'sales_manager', 'warehouse_manager', 'accountant');

REVOKE ALL ON public.purchase_orders_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.purchase_orders_privileged TO authenticated;
-- ===== 014_phase5_accounting_rpcs_and_reports.sql =====
-- ============================================================================
-- BEU ERP - Phase 5 Migration 014: Chart of Accounts, Periods, Manual &
-- Reversing Journals, AR/AP Aging & Statements, Journal-Only Reports &
-- Accounting Reconciliation Check
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- All SECURITY DEFINER functions strictly use SET search_path = ''.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Gapless Doc Counter Extension: Add PurchaseReceipt ('GRN')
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
    WHEN 'PurchaseReceipt' THEN 'GRN'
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

-- ----------------------------------------------------------------------------
-- 2. Chart of Accounts RPCs (Strict Finance-Role Enforcement)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_coa_accounts_server()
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
    'code', coa.code,
    'name', coa.name,
    'name_am', coa.name_am,
    'account_type', coa.account_type,
    'normal_balance', coa.normal_balance,
    'is_system', coa.is_system,
    'is_active', coa.is_active,
    'description', coa.description,
    'line_count', COALESCE(stats.line_count, 0),
    'debit_total_etb', COALESCE(stats.debit_total, 0),
    'credit_total_etb', COALESCE(stats.credit_total, 0),
    'net_balance_etb', CASE
      WHEN coa.normal_balance = 'debit' THEN ROUND(COALESCE(stats.debit_total, 0) - COALESCE(stats.credit_total, 0), 2)
      ELSE ROUND(COALESCE(stats.credit_total, 0) - COALESCE(stats.debit_total, 0), 2)
    END,
    'updated_at', coa.updated_at
  ) ORDER BY coa.code ASC), '[]'::jsonb)
  INTO v_rows
  FROM public.chart_of_accounts coa
  LEFT JOIN (
    SELECT
      jl.account_code,
      COUNT(*)::integer AS line_count,
      ROUND(SUM(jl.debit_etb), 2) AS debit_total,
      ROUND(SUM(jl.credit_etb), 2) AS credit_total
    FROM public.journal_lines jl
    GROUP BY jl.account_code
  ) stats ON stats.account_code = coa.code;

  RETURN v_rows;
END;
$$;

REVOKE ALL ON FUNCTION public.list_coa_accounts_server() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_coa_accounts_server() TO authenticated;

CREATE OR REPLACE FUNCTION public.upsert_coa_account_server(
  p_code text,
  p_name text,
  p_name_am text DEFAULT '',
  p_account_type text DEFAULT 'expense',
  p_normal_balance text DEFAULT NULL,
  p_description text DEFAULT '',
  p_is_active boolean DEFAULT true
)
RETURNS public.chart_of_accounts
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text := 'system';
  v_code text := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_code, '')));
  v_name text := pg_catalog.btrim(COALESCE(p_name, ''));
  v_name_am text := pg_catalog.btrim(COALESCE(p_name_am, ''));
  v_type text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_account_type, 'expense')));
  v_normal text;
  v_row public.chart_of_accounts%ROWTYPE;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    v_role := 'super_admin';
  END IF;

  IF v_code !~ '^[0-9A-Z_-]{3,20}$' THEN
    RAISE EXCEPTION 'INVALID_ACCOUNT_CODE: Account code must be 3-20 alphanumeric characters.';
  END IF;
  IF pg_catalog.length(v_name) < 2 THEN
    RAISE EXCEPTION 'ACCOUNT_NAME_REQUIRED';
  END IF;
  IF v_type NOT IN ('asset', 'liability', 'equity', 'revenue', 'cogs', 'expense') THEN
    RAISE EXCEPTION 'INVALID_ACCOUNT_TYPE';
  END IF;

  v_normal := CASE
    WHEN COALESCE(pg_catalog.lower(pg_catalog.btrim(p_normal_balance)), '') IN ('debit', 'credit')
      THEN pg_catalog.lower(pg_catalog.btrim(p_normal_balance))
    WHEN v_type IN ('asset', 'cogs', 'expense') THEN 'debit'
    ELSE 'credit'
  END;

  INSERT INTO public.chart_of_accounts (
    code, name, name_am, account_type, normal_balance,
    is_system, is_active, description, created_by_uid
  )
  VALUES (
    v_code, v_name, COALESCE(NULLIF(v_name_am, ''), v_name), v_type, v_normal,
    false, COALESCE(p_is_active, true), pg_catalog.btrim(COALESCE(p_description, '')), v_uid
  )
  ON CONFLICT (code) DO UPDATE
    SET name = EXCLUDED.name,
        name_am = COALESCE(NULLIF(EXCLUDED.name_am, ''), public.chart_of_accounts.name_am),
        account_type = CASE WHEN public.chart_of_accounts.is_system THEN public.chart_of_accounts.account_type ELSE EXCLUDED.account_type END,
        normal_balance = CASE WHEN public.chart_of_accounts.is_system THEN public.chart_of_accounts.normal_balance ELSE EXCLUDED.normal_balance END,
        is_active = CASE WHEN public.chart_of_accounts.is_system THEN true ELSE COALESCE(p_is_active, public.chart_of_accounts.is_active) END,
        description = EXCLUDED.description,
        updated_at = now()
  RETURNING * INTO v_row;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'COA_ACCOUNT_SAVED', 'chart_of_accounts', v_row.code,
      pg_catalog.format('Saved COA account %s - %s (%s)', v_row.code, v_row.name, v_row.account_type),
      pg_catalog.jsonb_build_object('code', v_row.code, 'account_type', v_row.account_type, 'is_active', v_row.is_active)
    );
  END IF;

  RETURN v_row;
END;
$$;

REVOKE ALL ON FUNCTION public.upsert_coa_account_server(text, text, text, text, text, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.upsert_coa_account_server(text, text, text, text, text, text, boolean) TO authenticated;

CREATE OR REPLACE FUNCTION public.delete_coa_account_server(p_code text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text := 'system';
  v_row public.chart_of_accounts%ROWTYPE;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    v_role := 'super_admin';
  END IF;

  SELECT * INTO v_row FROM public.chart_of_accounts WHERE code = pg_catalog.upper(pg_catalog.btrim(p_code)) FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'ACCOUNT_NOT_FOUND';
  END IF;

  DELETE FROM public.chart_of_accounts WHERE code = v_row.code;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'COA_ACCOUNT_DELETED', 'chart_of_accounts', v_row.code,
      pg_catalog.format('Deleted COA account %s - %s', v_row.code, v_row.name),
      pg_catalog.jsonb_build_object('code', v_row.code)
    );
  END IF;

  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.delete_coa_account_server(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_coa_account_server(text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. Accounting Period Close / Reopen RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_accounting_periods_server()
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

  WITH entry_months AS (
    SELECT DISTINCT
      EXTRACT(YEAR FROM entry_date)::integer AS yr,
      EXTRACT(MONTH FROM entry_date)::integer AS mo
    FROM public.journal_entries
    UNION
    SELECT EXTRACT(YEAR FROM CURRENT_DATE)::integer, EXTRACT(MONTH FROM CURRENT_DATE)::integer
    UNION
    SELECT period_year, period_month FROM public.accounting_periods
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'period_year', em.yr,
    'period_month', em.mo,
    'period_label', pg_catalog.format('%s-%s', em.yr, pg_catalog.lpad(em.mo::text, 2, '0')),
    'status', COALESCE(ap.status, 'open'),
    'closed_at', ap.closed_at,
    'closed_by_name', COALESCE(cprof.display_name, cprof.email, ''),
    'reopened_at', ap.reopened_at,
    'reopened_by_name', COALESCE(rprof.display_name, rprof.email, ''),
    'reopen_reason', COALESCE(ap.reopen_reason, ''),
    'notes', COALESCE(ap.notes, ''),
    'journal_count', COALESCE((
      SELECT COUNT(*)::integer FROM public.journal_entries je
      WHERE EXTRACT(YEAR FROM je.entry_date)::integer = em.yr
        AND EXTRACT(MONTH FROM je.entry_date)::integer = em.mo
    ), 0)
  ) ORDER BY em.yr DESC, em.mo DESC), '[]'::jsonb)
  INTO v_rows
  FROM entry_months em
  LEFT JOIN public.accounting_periods ap
    ON ap.period_year = em.yr AND ap.period_month = em.mo
  LEFT JOIN public.profiles cprof ON cprof.id = ap.closed_by_uid
  LEFT JOIN public.profiles rprof ON rprof.id = ap.reopened_by_uid;

  RETURN v_rows;
END;
$$;

REVOKE ALL ON FUNCTION public.list_accounting_periods_server() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_accounting_periods_server() TO authenticated;

CREATE OR REPLACE FUNCTION public.close_accounting_period_server(
  p_year integer,
  p_month integer,
  p_notes text DEFAULT ''
)
RETURNS public.accounting_periods
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text := 'system';
  v_row public.accounting_periods%ROWTYPE;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    v_role := 'super_admin';
  END IF;

  IF p_year NOT BETWEEN 2000 AND 2100 OR p_month NOT BETWEEN 1 AND 12 THEN
    RAISE EXCEPTION 'INVALID_PERIOD';
  END IF;

  INSERT INTO public.accounting_periods (
    period_year, period_month, status, closed_by_uid, closed_at, notes
  )
  VALUES (
    p_year, p_month, 'closed', v_uid, now(), pg_catalog.btrim(COALESCE(p_notes, ''))
  )
  ON CONFLICT (period_year, period_month) DO UPDATE
    SET status = 'closed',
        closed_by_uid = COALESCE(v_uid, public.accounting_periods.closed_by_uid),
        closed_at = now(),
        notes = CASE
          WHEN pg_catalog.btrim(COALESCE(p_notes, '')) <> '' THEN pg_catalog.btrim(p_notes)
          ELSE public.accounting_periods.notes
        END,
        updated_at = now()
  RETURNING * INTO v_row;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'ACCOUNTING_PERIOD_CLOSED', 'accounting_period',
      pg_catalog.format('%s-%s', p_year, pg_catalog.lpad(p_month::text, 2, '0')),
      pg_catalog.format('Closed accounting period %s-%s', p_year, pg_catalog.lpad(p_month::text, 2, '0')),
      pg_catalog.jsonb_build_object('year', p_year, 'month', p_month, 'notes', v_row.notes)
    );
  END IF;

  RETURN v_row;
END;
$$;

REVOKE ALL ON FUNCTION public.close_accounting_period_server(integer, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.close_accounting_period_server(integer, integer, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.reopen_accounting_period_server(
  p_year integer,
  p_month integer,
  p_reason text
)
RETURNS public.accounting_periods
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text := 'system';
  v_clean_reason text := pg_catalog.btrim(COALESCE(p_reason, ''));
  v_row public.accounting_periods%ROWTYPE;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role <> 'super_admin' THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only super_admin may reopen a closed accounting period.';
    END IF;
    IF NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    v_role := 'super_admin';
  END IF;

  IF pg_catalog.length(v_clean_reason) < 3 THEN
    RAISE EXCEPTION 'REASON_REQUIRED';
  END IF;

  INSERT INTO public.accounting_periods (
    period_year, period_month, status, reopened_by_uid, reopened_at, reopen_reason
  )
  VALUES (
    p_year, p_month, 'open', v_uid, now(), v_clean_reason
  )
  ON CONFLICT (period_year, period_month) DO UPDATE
    SET status = 'open',
        reopened_by_uid = COALESCE(v_uid, public.accounting_periods.reopened_by_uid),
        reopened_at = now(),
        reopen_reason = v_clean_reason,
        updated_at = now()
  RETURNING * INTO v_row;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'ACCOUNTING_PERIOD_REOPENED', 'accounting_period',
      pg_catalog.format('%s-%s', p_year, pg_catalog.lpad(p_month::text, 2, '0')),
      pg_catalog.format('Reopened accounting period %s-%s: %s', p_year, pg_catalog.lpad(p_month::text, 2, '0'), v_clean_reason),
      pg_catalog.jsonb_build_object('year', p_year, 'month', p_month, 'reason', v_clean_reason)
    );
  END IF;

  RETURN v_row;
END;
$$;

REVOKE ALL ON FUNCTION public.reopen_accounting_period_server(integer, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reopen_accounting_period_server(integer, integer, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. Journal Listing, Manual Posting & Reversing Journal RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_journal_entries_server(
  p_start_date date DEFAULT NULL,
  p_end_date date DEFAULT NULL,
  p_source_type text DEFAULT NULL,
  p_account_code text DEFAULT NULL,
  p_limit integer DEFAULT 200
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_lim integer := GREATEST(1, LEAST(500, COALESCE(p_limit, 200)));
  v_rows jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  WITH filtered AS (
    SELECT je.*
    FROM public.journal_entries je
    WHERE (p_start_date IS NULL OR je.entry_date >= p_start_date)
      AND (p_end_date IS NULL OR je.entry_date <= p_end_date)
      AND (NULLIF(pg_catalog.btrim(COALESCE(p_source_type, '')), '') IS NULL OR je.source_type = pg_catalog.btrim(p_source_type))
      AND (
        NULLIF(pg_catalog.btrim(COALESCE(p_account_code, '')), '') IS NULL
        OR EXISTS (
          SELECT 1 FROM public.journal_lines jl
          WHERE jl.journal_entry_id = je.id
            AND jl.account_code = pg_catalog.upper(pg_catalog.btrim(p_account_code))
        )
      )
    ORDER BY je.entry_date DESC, je.created_at DESC
    LIMIT v_lim
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', f.id,
    'entry_number', f.entry_number,
    'source_type', f.source_type,
    'source_id', f.source_id,
    'entry_date', f.entry_date,
    'description', f.description,
    'reversed_entry_id', f.reversed_entry_id,
    'reversed_by_entry_id', rev.id,
    'reversed_by_entry_number', rev.entry_number,
    'posted_by_uid', f.posted_by_uid,
    'posted_by_name', COALESCE(prof.display_name, prof.email, f.posted_by_uid::text),
    'created_at', f.created_at,
    'total_debit_etb', COALESCE((SELECT ROUND(SUM(debit_etb), 2) FROM public.journal_lines jl WHERE jl.journal_entry_id = f.id), 0),
    'total_credit_etb', COALESCE((SELECT ROUND(SUM(credit_etb), 2) FROM public.journal_lines jl WHERE jl.journal_entry_id = f.id), 0),
    'lines', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id', jl.id,
        'account_code', jl.account_code,
        'account_name', jl.account_name,
        'debit_etb', jl.debit_etb,
        'credit_etb', jl.credit_etb
      ) ORDER BY jl.debit_etb DESC, jl.account_code ASC)
      FROM public.journal_lines jl
      WHERE jl.journal_entry_id = f.id
    ), '[]'::jsonb)
  ) ORDER BY f.entry_date DESC, f.created_at DESC), '[]'::jsonb)
  INTO v_rows
  FROM filtered f
  LEFT JOIN public.journal_entries rev ON rev.reversed_entry_id = f.id
  LEFT JOIN public.profiles prof ON prof.id = f.posted_by_uid;

  RETURN v_rows;
END;
$$;

REVOKE ALL ON FUNCTION public.list_journal_entries_server(date, date, text, text, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_journal_entries_server(date, date, text, text, integer) TO authenticated;

CREATE OR REPLACE FUNCTION public.post_manual_journal_entry_server(
  p_entry_date date,
  p_description text,
  p_lines jsonb,
  p_source_type text DEFAULT 'manual_journal',
  p_is_test_data boolean DEFAULT false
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
  v_date date := COALESCE(p_entry_date, CURRENT_DATE);
  v_desc text := pg_catalog.btrim(COALESCE(p_description, ''));
  v_src_type text := CASE WHEN COALESCE(p_source_type, 'manual_journal') IN ('manual_journal', 'opening_balance')
    THEN p_source_type ELSE 'manual_journal' END;
  v_line jsonb;
  v_coa public.chart_of_accounts%ROWTYPE;
  v_debit numeric(14,2);
  v_credit numeric(14,2);
  v_total_debit numeric(14,2) := 0;
  v_total_credit numeric(14,2) := 0;
  v_line_count integer := 0;
  v_je_id uuid := pg_catalog.gen_random_uuid();
  v_je_number text;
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

  IF pg_catalog.length(v_desc) < 3 THEN
    RAISE EXCEPTION 'DESCRIPTION_REQUIRED';
  END IF;
  IF pg_catalog.jsonb_typeof(p_lines) <> 'array' OR pg_catalog.jsonb_array_length(p_lines) < 2 THEN
    RAISE EXCEPTION 'JOURNAL_LINES_REQUIRED: At least 2 balanced journal lines are required.';
  END IF;

  PERFORM public._assert_period_open(v_date);
  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM v_date)::integer
  );

  INSERT INTO public.journal_entries (
    id, entry_number, source_type, source_id, entry_date, description, is_test_data, posted_by_uid
  )
  VALUES (
    v_je_id, v_je_number, v_src_type, v_je_id, v_date, v_desc, COALESCE(p_is_test_data, false), v_actor_uid
  );

  FOR v_line IN SELECT * FROM pg_catalog.jsonb_array_elements(p_lines)
  LOOP
    SELECT * INTO v_coa
    FROM public.chart_of_accounts
    WHERE code = pg_catalog.upper(pg_catalog.btrim(COALESCE(v_line ->> 'accountCode', v_line ->> 'account_code', '')));

    IF NOT FOUND THEN
      RAISE EXCEPTION 'ACCOUNT_NOT_FOUND';
    END IF;
    IF NOT v_coa.is_active THEN
      RAISE EXCEPTION 'ACCOUNT_INACTIVE: Account % (%) is inactive.', v_coa.code, v_coa.name;
    END IF;

    v_debit := ROUND(GREATEST(0, COALESCE((v_line ->> 'debitEtb')::numeric, (v_line ->> 'debit_etb')::numeric, 0)), 2);
    v_credit := ROUND(GREATEST(0, COALESCE((v_line ->> 'creditEtb')::numeric, (v_line ->> 'credit_etb')::numeric, 0)), 2);

    IF (v_debit > 0 AND v_credit > 0) OR (v_debit = 0 AND v_credit = 0) THEN
      RAISE EXCEPTION 'INVALID_JOURNAL_LINE: Each line must have either a positive debit or a positive credit.';
    END IF;

    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, v_coa.code, v_coa.name, v_debit, v_credit);

    v_total_debit := ROUND(v_total_debit + v_debit, 2);
    v_total_credit := ROUND(v_total_credit + v_credit, 2);
    v_line_count := v_line_count + 1;
  END LOOP;

  IF v_line_count < 2 OR v_total_debit <= 0 OR v_total_debit IS DISTINCT FROM v_total_credit THEN
    RAISE EXCEPTION 'UNBALANCED_JOURNAL_ENTRY: Debits (ETB %) must equal Credits (ETB %).', v_total_debit, v_total_credit;
  END IF;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'MANUAL_JOURNAL_POSTED', 'journal_entry', v_je_id::text,
      pg_catalog.format('Posted %s (%s) for ETB %s: %s', v_je_number, v_src_type, v_total_debit, v_desc),
      pg_catalog.jsonb_build_object('entry_number', v_je_number, 'amount_etb', v_total_debit, 'lines', v_line_count)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_je_id,
    'entry_number', v_je_number,
    'entry_date', v_date,
    'total_etb', v_total_debit
  );
END;
$$;

REVOKE ALL ON FUNCTION public.post_manual_journal_entry_server(date, text, jsonb, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_manual_journal_entry_server(date, text, jsonb, text, boolean) TO authenticated;

CREATE OR REPLACE FUNCTION public.reverse_journal_entry_server(
  p_entry_id uuid,
  p_reason text,
  p_reversal_date date DEFAULT CURRENT_DATE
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
  v_orig public.journal_entries%ROWTYPE;
  v_clean_reason text := pg_catalog.btrim(COALESCE(p_reason, ''));
  v_rev_date date := COALESCE(p_reversal_date, CURRENT_DATE);
  v_rev_id uuid := pg_catalog.gen_random_uuid();
  v_rev_number text;
  v_line record;
  v_total numeric(14,2) := 0;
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

  IF pg_catalog.length(v_clean_reason) < 3 THEN
    RAISE EXCEPTION 'REASON_REQUIRED';
  END IF;

  SELECT * INTO v_orig FROM public.journal_entries WHERE id = p_entry_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'JOURNAL_ENTRY_NOT_FOUND';
  END IF;

  IF v_orig.reversed_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'CANNOT_REVERSE_REVERSAL: Reversal entry cannot be reversed directly.';
  END IF;

  IF EXISTS (SELECT 1 FROM public.journal_entries WHERE reversed_entry_id = v_orig.id) THEN
    RAISE EXCEPTION 'JOURNAL_ALREADY_REVERSED: Entry % has already been reversed.', v_orig.entry_number;
  END IF;

  PERFORM public._assert_period_open(v_rev_date);
  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

  v_rev_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM v_rev_date)::integer
  );

  INSERT INTO public.journal_entries (
    id, entry_number, source_type, source_id, entry_date, description,
    reversed_entry_id, is_test_data, posted_by_uid
  )
  VALUES (
    v_rev_id, v_rev_number, 'journal_reversal', v_orig.id, v_rev_date,
    pg_catalog.format('Reversal of %s: %s', v_orig.entry_number, v_clean_reason),
    v_orig.id, v_orig.is_test_data, v_actor_uid
  );

  FOR v_line IN
    SELECT * FROM public.journal_lines WHERE journal_entry_id = v_orig.id ORDER BY id ASC
  LOOP
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_rev_id, v_line.account_code, v_line.account_name, v_line.credit_etb, v_line.debit_etb);

    v_total := ROUND(v_total + v_line.debit_etb, 2);
  END LOOP;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'JOURNAL_ENTRY_REVERSED', 'journal_entry', v_rev_id::text,
      pg_catalog.format('Reversed %s via %s (ETB %s): %s', v_orig.entry_number, v_rev_number, v_total, v_clean_reason),
      pg_catalog.jsonb_build_object('original_entry', v_orig.entry_number, 'reversal_entry', v_rev_number, 'amount_etb', v_total)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_rev_id,
    'entry_number', v_rev_number,
    'reversed_entry_id', v_orig.id,
    'total_etb', v_total
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reverse_journal_entry_server(uuid, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reverse_journal_entry_server(uuid, text, date) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. Credit Limit Update & Expense Account Support
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.update_customer_credit_limit_server(
  p_customer_id uuid,
  p_credit_limit_etb numeric,
  p_reason text DEFAULT ''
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
  v_cust public.customers%ROWTYPE;
  v_old_limit numeric(14,2);
  v_new_limit numeric(14,2) := GREATEST(0, ROUND(COALESCE(p_credit_limit_etb, 0), 2));
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    v_role := 'super_admin';
  END IF;

  SELECT * INTO v_cust FROM public.customers WHERE id = p_customer_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_NOT_FOUND';
  END IF;

  v_old_limit := v_cust.credit_limit_etb;

  UPDATE public.customers
  SET credit_limit_etb = v_new_limit,
      updated_at = now()
  WHERE id = v_cust.id
  RETURNING * INTO v_cust;

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'CUSTOMER_CREDIT_LIMIT_UPDATED', 'customer', v_cust.id::text,
      pg_catalog.format('Updated credit limit for %s: ETB %s -> ETB %s', v_cust.name, v_old_limit, v_new_limit),
      pg_catalog.jsonb_build_object('old_limit', v_old_limit, 'new_limit', v_new_limit, 'reason', pg_catalog.btrim(COALESCE(p_reason, '')))
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object('id', v_cust.id, 'credit_limit_etb', v_cust.credit_limit_etb);
END;
$$;

REVOKE ALL ON FUNCTION public.update_customer_credit_limit_server(uuid, numeric, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_customer_credit_limit_server(uuid, numeric, text) TO authenticated;

DROP FUNCTION IF EXISTS public.create_expense_server(text, text, numeric, text, text, text, date);

CREATE OR REPLACE FUNCTION public.create_expense_server(
  p_category text,
  p_description text,
  p_amount_etb numeric,
  p_payment_method text DEFAULT 'Bank Transfer',
  p_account text DEFAULT 'Bank',
  p_reference_code text DEFAULT '',
  p_incurred_date date DEFAULT CURRENT_DATE,
  p_expense_account_code text DEFAULT '6000'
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
  v_amt numeric(14,2) := ROUND(COALESCE(p_amount_etb, 0), 2);
  v_date date := COALESCE(p_incurred_date, CURRENT_DATE);
  v_account text := CASE WHEN p_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := CASE WHEN p_payment_method IN ('Cash', 'Bank Transfer', 'Mobile Money', 'Cheque') THEN p_payment_method ELSE 'Bank Transfer' END;
  v_coa public.chart_of_accounts%ROWTYPE;
  v_exp_id uuid;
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

  IF v_amt <= 0 OR pg_catalog.length(pg_catalog.btrim(COALESCE(p_description, ''))) < 2 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT';
  END IF;

  PERFORM public._assert_period_open(v_date);
  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

  SELECT * INTO v_coa
  FROM public.chart_of_accounts
  WHERE code = COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(p_expense_account_code)), ''), '6000');

  IF NOT FOUND OR NOT v_coa.is_active OR v_coa.account_type NOT IN ('expense', 'cogs') THEN
    SELECT * INTO v_coa FROM public.chart_of_accounts WHERE code = '6000';
  END IF;

  INSERT INTO public.expenses (
    category, description, amount_etb, payment_method, account,
    reference_code, incurred_date, recorded_by_uid
  )
  VALUES (
    COALESCE(NULLIF(pg_catalog.btrim(p_category), ''), 'Other'),
    pg_catalog.btrim(p_description),
    v_amt,
    v_method,
    v_account,
    pg_catalog.btrim(COALESCE(p_reference_code, '')),
    v_date,
    v_actor_uid
  )
  RETURNING id INTO v_exp_id;

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
  )
  VALUES (
    v_account, 'Outflow', 'Expense', v_exp_id,
    pg_catalog.btrim(COALESCE(p_reference_code, '')),
    pg_catalog.format('%s: %s', COALESCE(NULLIF(pg_catalog.btrim(p_category), ''), 'Other'), pg_catalog.btrim(p_description)),
    v_amt, v_actor_uid
  );

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM v_date)::integer
  );

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'expense', v_exp_id, v_date,
    pg_catalog.format('Expense (%s): %s', COALESCE(NULLIF(pg_catalog.btrim(p_category), ''), 'Other'), pg_catalog.btrim(p_description)),
    v_actor_uid
  )
  RETURNING id INTO v_je_id;

  INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
  VALUES
    (v_je_id, v_coa.code, v_coa.name, v_amt, 0),
    (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      0, v_amt
    );

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'EXPENSE_RECORDED', 'expense', v_exp_id::text,
      pg_catalog.format('Recorded expense %s (%s) ETB %s via %s', COALESCE(p_category, 'Other'), pg_catalog.btrim(p_description), v_amt, v_account),
      pg_catalog.jsonb_build_object('category', p_category, 'amount_etb', v_amt, 'journal_entry', v_je_number, 'account_code', v_coa.code)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object('id', v_exp_id, 'journal_entry_number', v_je_number);
END;
$$;

REVOKE ALL ON FUNCTION public.create_expense_server(text, text, numeric, text, text, text, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_expense_server(text, text, numeric, text, text, text, date, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. Journal-Only Server Financial Reports & Reconciliation Check
--    (Strictly super_admin, general_manager, accountant ONLY)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_trial_balance_report_server(
  p_as_of_date date DEFAULT CURRENT_DATE,
  p_start_date date DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_end date := COALESCE(p_as_of_date, CURRENT_DATE);
  v_rows jsonb;
  v_tot_debit numeric(14,2);
  v_tot_credit numeric(14,2);
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  WITH agg AS (
    SELECT
      coa.code,
      coa.name,
      coa.name_am,
      coa.account_type,
      coa.normal_balance,
      COALESCE(ROUND(SUM(jl.debit_etb), 2), 0) AS debit_total,
      COALESCE(ROUND(SUM(jl.credit_etb), 2), 0) AS credit_total
    FROM public.chart_of_accounts coa
    LEFT JOIN public.journal_lines jl ON jl.account_code = coa.code
    LEFT JOIN public.journal_entries je ON je.id = jl.journal_entry_id
      AND je.entry_date <= v_end
      AND (p_start_date IS NULL OR je.entry_date >= p_start_date)
    WHERE je.id IS NOT NULL
    GROUP BY coa.code, coa.name, coa.name_am, coa.account_type, coa.normal_balance
  )
  SELECT
    COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'account_code', a.code,
      'account_name', a.name,
      'account_name_am', a.name_am,
      'account_type', a.account_type,
      'normal_balance', a.normal_balance,
      'debit_total_etb', a.debit_total,
      'credit_total_etb', a.credit_total,
      'net_debit_etb', CASE WHEN a.debit_total > a.credit_total THEN ROUND(a.debit_total - a.credit_total, 2) ELSE 0 END,
      'net_credit_etb', CASE WHEN a.credit_total > a.debit_total THEN ROUND(a.credit_total - a.debit_total, 2) ELSE 0 END
    ) ORDER BY a.code ASC), '[]'::jsonb),
    COALESCE(ROUND(SUM(a.debit_total), 2), 0),
    COALESCE(ROUND(SUM(a.credit_total), 2), 0)
  INTO v_rows, v_tot_debit, v_tot_credit
  FROM agg a;

  RETURN pg_catalog.jsonb_build_object(
    'as_of_date', v_end,
    'start_date', p_start_date,
    'accounts', v_rows,
    'total_debit_etb', v_tot_debit,
    'total_credit_etb', v_tot_credit,
    'difference_etb', ROUND(v_tot_debit - v_tot_credit, 2),
    'is_balanced', (v_tot_debit = v_tot_credit)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_trial_balance_report_server(date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_trial_balance_report_server(date, date) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_profit_and_loss_report_server(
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
  v_end date := COALESCE(p_end_date, CURRENT_DATE);
  v_gross_sales numeric(14,2) := 0;
  v_sales_returns numeric(14,2) := 0;
  v_fx_gain numeric(14,2) := 0;
  v_other_rev numeric(14,2) := 0;
  v_net_revenue numeric(14,2) := 0;
  v_cogs numeric(14,2) := 0;
  v_gross_profit numeric(14,2) := 0;
  v_fx_loss numeric(14,2) := 0;
  v_opex numeric(14,2) := 0;
  v_net_profit numeric(14,2) := 0;
  v_lines jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  WITH pl_rows AS (
    SELECT
      coa.code,
      coa.name,
      coa.name_am,
      coa.account_type,
      ROUND(COALESCE(SUM(jl.credit_etb - jl.debit_etb), 0), 2) AS credit_net,
      ROUND(COALESCE(SUM(jl.debit_etb - jl.credit_etb), 0), 2) AS debit_net
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    JOIN public.chart_of_accounts coa ON coa.code = jl.account_code
    WHERE coa.account_type IN ('revenue', 'cogs', 'expense')
      AND je.entry_date <= v_end
      AND (p_start_date IS NULL OR je.entry_date >= p_start_date)
    GROUP BY coa.code, coa.name, coa.name_am, coa.account_type
  )
  SELECT
    COALESCE(ROUND(SUM(CASE WHEN code = '4000' THEN credit_net ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN code = '4100' THEN debit_net ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN code = '4200' THEN credit_net ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN account_type = 'revenue' AND code NOT IN ('4000', '4100', '4200') THEN credit_net ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN account_type = 'cogs' THEN debit_net ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN code = '6300' THEN debit_net ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN account_type = 'expense' THEN debit_net ELSE 0 END), 2), 0),
    COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'account_code', code,
      'account_name', name,
      'account_name_am', name_am,
      'account_type', account_type,
      'amount_etb', CASE WHEN account_type = 'revenue' THEN credit_net ELSE debit_net END
    ) ORDER BY code ASC), '[]'::jsonb)
  INTO v_gross_sales, v_sales_returns, v_fx_gain, v_other_rev, v_cogs, v_fx_loss, v_opex, v_lines
  FROM pl_rows;

  v_net_revenue := ROUND(v_gross_sales - v_sales_returns + v_fx_gain + v_other_rev, 2);
  v_gross_profit := ROUND(v_net_revenue - v_cogs, 2);
  v_net_profit := ROUND(v_gross_profit - v_opex, 2);

  RETURN pg_catalog.jsonb_build_object(
    'start_date', p_start_date,
    'end_date', v_end,
    'gross_sales_revenue_etb', v_gross_sales,
    'sales_returns_etb', v_sales_returns,
    'realized_fx_gain_etb', v_fx_gain,
    'other_revenue_etb', v_other_rev,
    'net_revenue_etb', v_net_revenue,
    'cogs_etb', v_cogs,
    'gross_profit_etb', v_gross_profit,
    'realized_fx_loss_etb', v_fx_loss,
    'operating_expenses_etb', v_opex,
    'net_profit_etb', v_net_profit,
    'accounts', v_lines
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_profit_and_loss_report_server(date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_profit_and_loss_report_server(date, date) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_balance_sheet_report_server(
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
  v_end date := COALESCE(p_as_of_date, CURRENT_DATE);
  v_assets jsonb;
  v_liabilities jsonb;
  v_equity jsonb;
  v_tot_assets numeric(14,2) := 0;
  v_tot_liabilities numeric(14,2) := 0;
  v_tot_equity numeric(14,2) := 0;
  v_current_earnings numeric(14,2) := 0;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  WITH bs_rows AS (
    SELECT
      coa.code,
      coa.name,
      coa.name_am,
      coa.account_type,
      ROUND(COALESCE(SUM(jl.debit_etb - jl.credit_etb), 0), 2) AS debit_net,
      ROUND(COALESCE(SUM(jl.credit_etb - jl.debit_etb), 0), 2) AS credit_net
    FROM public.journal_lines jl
    JOIN public.journal_entries je ON je.id = jl.journal_entry_id
    JOIN public.chart_of_accounts coa ON coa.code = jl.account_code
    WHERE je.entry_date <= v_end
    GROUP BY coa.code, coa.name, coa.name_am, coa.account_type
  )
  SELECT
    COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'account_code', code, 'account_name', name, 'account_name_am', name_am, 'balance_etb', debit_net
    ) ORDER BY code ASC) FROM bs_rows WHERE account_type = 'asset' AND debit_net <> 0), '[]'::jsonb),
    COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'account_code', code, 'account_name', name, 'account_name_am', name_am, 'balance_etb', credit_net
    ) ORDER BY code ASC) FROM bs_rows WHERE account_type = 'liability' AND credit_net <> 0), '[]'::jsonb),
    COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'account_code', code, 'account_name', name, 'account_name_am', name_am, 'balance_etb', credit_net
    ) ORDER BY code ASC) FROM bs_rows WHERE account_type = 'equity' AND credit_net <> 0), '[]'::jsonb),
    COALESCE((SELECT ROUND(SUM(debit_net), 2) FROM bs_rows WHERE account_type = 'asset'), 0),
    COALESCE((SELECT ROUND(SUM(credit_net), 2) FROM bs_rows WHERE account_type = 'liability'), 0),
    COALESCE((SELECT ROUND(SUM(credit_net), 2) FROM bs_rows WHERE account_type = 'equity'), 0),
    COALESCE((SELECT ROUND(SUM(CASE WHEN account_type = 'revenue' THEN credit_net ELSE -debit_net END), 2)
      FROM bs_rows WHERE account_type IN ('revenue', 'cogs', 'expense')), 0)
  INTO v_assets, v_liabilities, v_equity, v_tot_assets, v_tot_liabilities, v_tot_equity, v_current_earnings;

  RETURN pg_catalog.jsonb_build_object(
    'as_of_date', v_end,
    'assets', v_assets,
    'liabilities', v_liabilities,
    'equity', v_equity,
    'current_net_earnings_etb', v_current_earnings,
    'total_assets_etb', v_tot_assets,
    'total_liabilities_etb', v_tot_liabilities,
    'total_equity_etb', ROUND(v_tot_equity + v_current_earnings, 2),
    'total_liabilities_and_equity_etb', ROUND(v_tot_liabilities + v_tot_equity + v_current_earnings, 2),
    'is_balanced', (v_tot_assets = ROUND(v_tot_liabilities + v_tot_equity + v_current_earnings, 2))
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_balance_sheet_report_server(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_balance_sheet_report_server(date) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_cash_bank_journal_report_server(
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
  v_end date := COALESCE(p_end_date, CURRENT_DATE);
  v_cash numeric(14,2) := 0;
  v_bank numeric(14,2) := 0;
  v_lc_margin numeric(14,2) := 0;
  v_lines jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  SELECT
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1010' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1020' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '1500' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0)
  INTO v_cash, v_bank, v_lc_margin
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  WHERE jl.account_code IN ('1010', '1020', '1500')
    AND je.entry_date <= v_end
    AND (p_start_date IS NULL OR je.entry_date >= p_start_date);

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'entry_number', je.entry_number,
    'entry_date', je.entry_date,
    'source_type', je.source_type,
    'account_code', jl.account_code,
    'account_name', jl.account_name,
    'description', je.description,
    'inflow_etb', jl.debit_etb,
    'outflow_etb', jl.credit_etb
  ) ORDER BY je.entry_date DESC, je.created_at DESC), '[]'::jsonb)
  INTO v_lines
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  WHERE jl.account_code IN ('1010', '1020', '1500')
    AND je.entry_date <= v_end
    AND (p_start_date IS NULL OR je.entry_date >= p_start_date);

  RETURN pg_catalog.jsonb_build_object(
    'start_date', p_start_date,
    'end_date', v_end,
    'cash_balance_etb', v_cash,
    'bank_balance_etb', v_bank,
    'lc_margin_deposit_etb', v_lc_margin,
    'total_liquid_cash_bank_etb', ROUND(v_cash + v_bank, 2),
    'movements', v_lines
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_cash_bank_journal_report_server(date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_cash_bank_journal_report_server(date, date) TO authenticated;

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
  v_je_cash_bank numeric(14,2) := 0;
  v_sub_cash_bank numeric(14,2) := 0;
  v_je_net_rev numeric(14,2) := 0;
  v_sub_net_rev numeric(14,2) := 0;
  v_je_exp numeric(14,2) := 0;
  v_sub_exp numeric(14,2) := 0;
  v_je_ap numeric(14,2) := 0;
  v_sub_ap numeric(14,2) := 0;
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
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code IN ('1010', '1020') THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code IN ('4000', '4100') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'expense' AND jl.account_code <> '6300' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '2000' THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0)
  INTO v_tb_debit, v_tb_credit, v_je_ar, v_je_vat, v_je_cash_bank, v_je_net_rev, v_je_exp, v_je_ap
  FROM public.journal_lines jl
  JOIN public.chart_of_accounts coa ON coa.code = jl.account_code;

  -- Sub-ledger AR: open balance on finalized invoices
  SELECT COALESCE(ROUND(SUM(GREATEST(0, total_amount_etb - paid_amount_etb)), 2), 0)
  INTO v_sub_ar
  FROM public.sales
  WHERE doc_type = 'Invoice' AND status = 'finalized';

  -- Sub-ledger VAT: finalized/credited invoices VAT minus credit notes VAT
  SELECT
    COALESCE((SELECT ROUND(SUM(tax_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status IN ('finalized', 'credited')), 0)
    - COALESCE((SELECT ROUND(SUM(tax_amount_etb), 2) FROM public.credit_notes), 0)
  INTO v_sub_vat;
  v_sub_vat := ROUND(v_sub_vat, 2);

  -- Sub-ledger Cash & Bank (excluding LC Margin deposits which sit in 1500)
  SELECT COALESCE(ROUND(SUM(
    CASE
      WHEN source_type = 'LC Margin Deposit' THEN 0
      WHEN entry_type = 'Inflow' THEN amount_etb
      ELSE -amount_etb
    END
  ), 2), 0)
  INTO v_sub_cash_bank
  FROM public.cash_bank_ledger;

  -- Sub-ledger Net Sales Revenue: finalized/credited invoice net revenue minus credit note net revenue
  SELECT
    COALESCE((SELECT ROUND(SUM(total_amount_etb - tax_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status IN ('finalized', 'credited')), 0)
    - COALESCE((SELECT ROUND(SUM(subtotal_etb), 2) FROM public.credit_notes), 0)
  INTO v_sub_net_rev;
  v_sub_net_rev := ROUND(v_sub_net_rev, 2);

  -- Sub-ledger Operating Expenses
  SELECT COALESCE(ROUND(SUM(amount_etb), 2), 0) INTO v_sub_exp FROM public.expenses;

  -- Sub-ledger Received PO AP: received value minus booked payments applied to POs
  SELECT
    COALESCE((
      SELECT ROUND(SUM(pol.received_quantity * pol.unit_landed_cost_etb), 2)
      FROM public.purchase_order_lines pol
    ), 0)
    - COALESCE((SELECT ROUND(SUM(paid_amount_etb), 2) FROM public.purchase_orders), 0)
  INTO v_sub_ap;
  v_sub_ap := ROUND(v_sub_ap, 2);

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
      'label', 'VAT Output Payable (2200) vs Net Invoiced VAT',
      'journal_etb', v_je_vat,
      'subledger_etb', v_sub_vat,
      'variance_etb', ROUND(v_je_vat - v_sub_vat, 2),
      'matched', (ABS(v_je_vat - v_sub_vat) <= 0.05)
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
      'label', 'Accounts Payable (2000) vs Received PO Payables Net of Settlements',
      'journal_etb', v_je_ap,
      'subledger_etb', v_sub_ap,
      'variance_etb', ROUND(v_je_ap - v_sub_ap, 2),
      'matched', (ABS(v_je_ap - v_sub_ap) <= 0.05)
    )
  );

  v_all_ok := (v_tb_debit = v_tb_credit)
    AND ABS(v_je_ar - v_sub_ar) <= 0.05
    AND ABS(v_je_vat - v_sub_vat) <= 0.05
    AND ABS(v_je_cash_bank - v_sub_cash_bank) <= 0.05
    AND ABS(v_je_net_rev - v_sub_net_rev) <= 0.05
    AND ABS(v_je_exp - v_sub_exp) <= 0.05
    AND ABS(v_je_ap - v_sub_ap) <= 0.05;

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
-- 7. AR / AP Aging (0-30, 31-60, 61-90, 90+ Days) & Customer / Supplier Statements
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_ar_ap_aging_report_server(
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
  v_ar jsonb;
  v_ap jsonb;
  v_ar_totals jsonb;
  v_ap_totals jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  WITH ar_open AS (
    SELECT
      c.id AS customer_id,
      c.name AS customer_name,
      c.credit_limit_etb,
      GREATEST(0, ROUND(s.total_amount_etb - s.paid_amount_etb, 2)) AS due_etb,
      GREATEST(0, (v_as_of - COALESCE((s.finalized_at AT TIME ZONE 'UTC')::date, (s.created_at AT TIME ZONE 'UTC')::date)))::integer AS age_days
    FROM public.sales s
    JOIN public.customers c ON c.id = s.customer_id
    WHERE s.doc_type = 'Invoice'
      AND s.status = 'finalized'
      AND (s.total_amount_etb - s.paid_amount_etb) > 0.005
  ),
  ar_by_cust AS (
    SELECT
      customer_id,
      customer_name,
      MAX(credit_limit_etb) AS credit_limit_etb,
      ROUND(SUM(due_etb), 2) AS total_due_etb,
      ROUND(SUM(CASE WHEN age_days <= 30 THEN due_etb ELSE 0 END), 2) AS b0_30,
      ROUND(SUM(CASE WHEN age_days BETWEEN 31 AND 60 THEN due_etb ELSE 0 END), 2) AS b31_60,
      ROUND(SUM(CASE WHEN age_days BETWEEN 61 AND 90 THEN due_etb ELSE 0 END), 2) AS b61_90,
      ROUND(SUM(CASE WHEN age_days > 90 THEN due_etb ELSE 0 END), 2) AS b90_plus
    FROM ar_open
    GROUP BY customer_id, customer_name
  )
  SELECT
    COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'party_id', customer_id,
      'party_name', customer_name,
      'credit_limit_etb', credit_limit_etb,
      'total_due_etb', total_due_etb,
      'bucket_0_30_etb', b0_30,
      'bucket_31_60_etb', b31_60,
      'bucket_61_90_etb', b61_90,
      'bucket_90_plus_etb', b90_plus
    ) ORDER BY total_due_etb DESC), '[]'::jsonb),
    pg_catalog.jsonb_build_object(
      'total_due_etb', COALESCE(ROUND(SUM(total_due_etb), 2), 0),
      'bucket_0_30_etb', COALESCE(ROUND(SUM(b0_30), 2), 0),
      'bucket_31_60_etb', COALESCE(ROUND(SUM(b31_60), 2), 0),
      'bucket_61_90_etb', COALESCE(ROUND(SUM(b61_90), 2), 0),
      'bucket_90_plus_etb', COALESCE(ROUND(SUM(b90_plus), 2), 0)
    )
  INTO v_ar, v_ar_totals
  FROM ar_by_cust;

  WITH ap_open AS (
    SELECT
      sup.id AS supplier_id,
      sup.name AS supplier_name,
      GREATEST(0, ROUND(po.total_landed_cost_etb - po.paid_amount_etb, 2)) AS due_etb,
      GREATEST(0, (v_as_of - COALESCE((po.received_at AT TIME ZONE 'UTC')::date, (po.created_at AT TIME ZONE 'UTC')::date)))::integer AS age_days
    FROM public.purchase_orders po
    JOIN public.suppliers sup ON sup.id = po.supplier_id
    WHERE (po.total_landed_cost_etb - po.paid_amount_etb) > 0.005
  ),
  ap_by_sup AS (
    SELECT
      supplier_id,
      supplier_name,
      ROUND(SUM(due_etb), 2) AS total_due_etb,
      ROUND(SUM(CASE WHEN age_days <= 30 THEN due_etb ELSE 0 END), 2) AS b0_30,
      ROUND(SUM(CASE WHEN age_days BETWEEN 31 AND 60 THEN due_etb ELSE 0 END), 2) AS b31_60,
      ROUND(SUM(CASE WHEN age_days BETWEEN 61 AND 90 THEN due_etb ELSE 0 END), 2) AS b61_90,
      ROUND(SUM(CASE WHEN age_days > 90 THEN due_etb ELSE 0 END), 2) AS b90_plus
    FROM ap_open
    GROUP BY supplier_id, supplier_name
  )
  SELECT
    COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'party_id', supplier_id,
      'party_name', supplier_name,
      'total_due_etb', total_due_etb,
      'bucket_0_30_etb', b0_30,
      'bucket_31_60_etb', b31_60,
      'bucket_61_90_etb', b61_90,
      'bucket_90_plus_etb', b90_plus
    ) ORDER BY total_due_etb DESC), '[]'::jsonb),
    pg_catalog.jsonb_build_object(
      'total_due_etb', COALESCE(ROUND(SUM(total_due_etb), 2), 0),
      'bucket_0_30_etb', COALESCE(ROUND(SUM(b0_30), 2), 0),
      'bucket_31_60_etb', COALESCE(ROUND(SUM(b31_60), 2), 0),
      'bucket_61_90_etb', COALESCE(ROUND(SUM(b61_90), 2), 0),
      'bucket_90_plus_etb', COALESCE(ROUND(SUM(b90_plus), 2), 0)
    )
  INTO v_ap, v_ap_totals
  FROM ap_by_sup;

  RETURN pg_catalog.jsonb_build_object(
    'as_of_date', v_as_of,
    'ar_rows', v_ar,
    'ar_totals', v_ar_totals,
    'ap_rows', v_ap,
    'ap_totals', v_ap_totals
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_ar_ap_aging_report_server(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_ar_ap_aging_report_server(date) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_customer_statement_server(
  p_customer_id uuid,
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
  v_cust public.customers%ROWTYPE;
  v_end date := COALESCE(p_end_date, CURRENT_DATE);
  v_lines jsonb;
  v_tot_invoiced numeric(14,2) := 0;
  v_tot_credited numeric(14,2) := 0;
  v_tot_collected numeric(14,2) := 0;
  v_open_balance numeric(14,2) := 0;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant', 'sales_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  SELECT * INTO v_cust FROM public.customers WHERE id = p_customer_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_NOT_FOUND';
  END IF;

  WITH tx AS (
    SELECT
      COALESCE(s.finalized_at, s.created_at) AS tx_at,
      'Invoice' AS tx_type,
      s.document_number AS doc_number,
      pg_catalog.format('Invoice %s (%s)', s.document_number, COALESCE(NULLIF(s.notes, ''), 'Equipment Sale')) AS description,
      s.total_amount_etb AS debit_etb,
      0::numeric(14,2) AS credit_etb
    FROM public.sales s
    WHERE s.customer_id = v_cust.id
      AND s.doc_type = 'Invoice'
      AND s.status IN ('finalized', 'credited')
      AND (COALESCE(s.finalized_at, s.created_at) AT TIME ZONE 'UTC')::date <= v_end
      AND (p_start_date IS NULL OR (COALESCE(s.finalized_at, s.created_at) AT TIME ZONE 'UTC')::date >= p_start_date)

    UNION ALL

    SELECT
      pm.created_at AS tx_at,
      CASE WHEN pm.direction = 'inbound' THEN 'Payment' ELSE 'Refund' END AS tx_type,
      COALESCE(NULLIF(pm.reference_code, ''), s.document_number) AS doc_number,
      pg_catalog.format('%s (%s / %s) for %s', CASE WHEN pm.direction = 'inbound' THEN 'Payment' ELSE 'Refund' END, pm.account, pm.payment_method, s.document_number) AS description,
      CASE WHEN pm.direction = 'outbound' THEN pm.amount_etb ELSE 0::numeric(14,2) END AS debit_etb,
      CASE WHEN pm.direction = 'inbound' THEN pm.amount_etb ELSE 0::numeric(14,2) END AS credit_etb
    FROM public.payments pm
    JOIN public.sales s ON s.id = pm.sale_id
    WHERE s.customer_id = v_cust.id
      AND (pm.created_at AT TIME ZONE 'UTC')::date <= v_end
      AND (p_start_date IS NULL OR (pm.created_at AT TIME ZONE 'UTC')::date >= p_start_date)

    UNION ALL

    SELECT
      cn.created_at AS tx_at,
      'Credit Note' AS tx_type,
      cn.credit_note_number AS doc_number,
      pg_catalog.format('Credit Note %s: %s', cn.credit_note_number, cn.reason) AS description,
      0::numeric(14,2) AS debit_etb,
      cn.total_amount_etb AS credit_etb
    FROM public.credit_notes cn
    WHERE cn.customer_id = v_cust.id
      AND (cn.created_at AT TIME ZONE 'UTC')::date <= v_end
      AND (p_start_date IS NULL OR (cn.created_at AT TIME ZONE 'UTC')::date >= p_start_date)
  ),
  running AS (
    SELECT
      tx_at,
      tx_type,
      doc_number,
      description,
      debit_etb,
      credit_etb,
      ROUND(SUM(debit_etb - credit_etb) OVER (ORDER BY tx_at ASC, tx_type ASC, doc_number ASC), 2) AS running_balance_etb
    FROM tx
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'tx_date', (tx_at AT TIME ZONE 'UTC')::date,
    'tx_type', tx_type,
    'doc_number', doc_number,
    'description', description,
    'debit_etb', debit_etb,
    'credit_etb', credit_etb,
    'running_balance_etb', running_balance_etb
  ) ORDER BY tx_at ASC, tx_type ASC, doc_number ASC), '[]'::jsonb)
  INTO v_lines
  FROM running;

  SELECT
    COALESCE((SELECT ROUND(SUM(total_amount_etb), 2) FROM public.sales WHERE customer_id = v_cust.id AND doc_type = 'Invoice' AND status IN ('finalized', 'credited')), 0),
    COALESCE((SELECT ROUND(SUM(total_amount_etb), 2) FROM public.credit_notes WHERE customer_id = v_cust.id), 0),
    COALESCE((SELECT ROUND(SUM(CASE WHEN pm.direction = 'inbound' THEN pm.amount_etb ELSE -pm.amount_etb END), 2) FROM public.payments pm JOIN public.sales s ON s.id = pm.sale_id WHERE s.customer_id = v_cust.id), 0),
    COALESCE((SELECT ROUND(SUM(GREATEST(0, total_amount_etb - paid_amount_etb)), 2) FROM public.sales WHERE customer_id = v_cust.id AND doc_type = 'Invoice' AND status = 'finalized'), 0)
  INTO v_tot_invoiced, v_tot_credited, v_tot_collected, v_open_balance;

  RETURN pg_catalog.jsonb_build_object(
    'customer_id', v_cust.id,
    'customer_name', v_cust.name,
    'customer_type', v_cust.customer_type,
    'credit_limit_etb', v_cust.credit_limit_etb,
    'total_invoiced_etb', v_tot_invoiced,
    'total_credited_etb', v_tot_credited,
    'total_net_collected_etb', v_tot_collected,
    'open_balance_etb', v_open_balance,
    'available_credit_etb', CASE WHEN v_cust.credit_limit_etb > 0 THEN GREATEST(0, ROUND(v_cust.credit_limit_etb - v_open_balance, 2)) ELSE NULL END,
    'transactions', v_lines
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_customer_statement_server(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_statement_server(uuid, date, date) TO authenticated;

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
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant', 'warehouse_manager') THEN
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
      po.total_landed_cost_etb AS credit_etb,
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
-- ===== 015_phase5_fx_landed_cost_and_lc_rpcs.sql =====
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
-- ===== 016_phase5_backup_restore_and_cleanup_updates.sql =====
-- ============================================================================
-- BEU ERP - Phase 5 Migration 016: Backup Export, Restore, Counts Validation
-- & Safe Cleanup Protection for Phase 5 Accounting Tables & Columns
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- All SECURITY DEFINER functions strictly use SET search_path = ''.
-- ============================================================================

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
    'expenses_total_etb', COALESCE((SELECT ROUND(SUM(amount_etb), 2) FROM public.expenses), 0),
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
      'Generated full encrypted ERP backup snapshot (Phases 1-5)',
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
            landed_cost_allocation_method = COALESCE(NULLIF(v_rec ->> 'landed_cost_allocation_method', ''), landed_cost_allocation_method),
            backup_public_key_pem = COALESCE(NULLIF(backup_public_key_pem, ''), COALESCE(v_rec ->> 'backup_public_key_pem', '')),
            updated_by_uid = COALESCE(v_actor_uid, updated_by_uid);
      ELSIF v_target_company_id IS NOT NULL THEN
        INSERT INTO public.settings (
          id, company_id, vat_rate_percent, default_currency, quote_expiry_hours,
          max_unapproved_discount_percent, period_lock_before, warranty_start_mode,
          warranty_replacement_mode, landed_cost_allocation_method, backup_public_key_pem, updated_by_uid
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
          COALESCE(NULLIF(v_rec ->> 'landed_cost_allocation_method', ''), 'value'),
          COALESCE(v_rec ->> 'backup_public_key_pem', ''),
          v_actor_uid
        )
        ON CONFLICT (id) DO NOTHING;
      END IF;
    END LOOP;

    SELECT company_id INTO v_target_company_id FROM public.settings ORDER BY created_at ASC LIMIT 1;

    -- Chart of Accounts (before journal_lines!)
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'chart_of_accounts', '[]'::jsonb))
    LOOP
      INSERT INTO public.chart_of_accounts (
        code, name, name_am, account_type, normal_balance, is_system, is_active, description, created_by_uid
      )
      VALUES (
        v_rec ->> 'code',
        v_rec ->> 'name',
        COALESCE(v_rec ->> 'name_am', ''),
        v_rec ->> 'account_type',
        v_rec ->> 'normal_balance',
        COALESCE((v_rec ->> 'is_system')::boolean, false),
        COALESCE((v_rec ->> 'is_active')::boolean, true),
        COALESCE(v_rec ->> 'description', ''),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid)
      )
      ON CONFLICT (code) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('chart_of_accounts', v_cnt);

    -- Accounting Periods
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'accounting_periods', '[]'::jsonb))
    LOOP
      INSERT INTO public.accounting_periods (
        period_year, period_month, status, closed_by_uid, closed_at,
        reopened_by_uid, reopened_at, reopen_reason, notes
      )
      VALUES (
        (v_rec ->> 'period_year')::integer,
        (v_rec ->> 'period_month')::integer,
        COALESCE(v_rec ->> 'status', 'open'),
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'closed_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'closed_at', '')::timestamptz,
        (SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'reopened_by_uid', '')::uuid),
        NULLIF(v_rec ->> 'reopened_at', '')::timestamptz,
        COALESCE(v_rec ->> 'reopen_reason', ''),
        COALESCE(v_rec ->> 'notes', '')
      )
      ON CONFLICT (period_year, period_month) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('accounting_periods', v_cnt);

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
        selling_price_etb, min_stock_level, is_serialized, weight_kg, default_warehouse_id,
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
        COALESCE((v_rec ->> 'weight_kg')::numeric, 0),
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

    -- Purchase Orders, Lines, Cost Lines, Receipts & LCs
    v_cnt := 0;
    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'purchase_orders', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default);
      INSERT INTO public.purchase_orders (
        id, po_number, supplier_id, warehouse_id, status, currency, exchange_rate_to_etb,
        foreign_total, paid_foreign,
        freight_cost_etb, customs_duty_etb, clearing_cost_etb, port_charges_etb, other_costs_etb,
        allocation_method, subtotal_etb, total_landed_cost_etb, paid_amount_etb, notes,
        legacy_id, created_by_uid, received_at, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'po_number',
        (v_rec ->> 'supplier_id')::uuid,
        v_resolved_wh_id,
        COALESCE(v_rec ->> 'status', 'Ordered'),
        COALESCE(v_rec ->> 'currency', 'USD'),
        COALESCE((v_rec ->> 'exchange_rate_to_etb')::numeric, 1),
        COALESCE((v_rec ->> 'foreign_total')::numeric, 0),
        COALESCE((v_rec ->> 'paid_foreign')::numeric, 0),
        COALESCE((v_rec ->> 'freight_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'customs_duty_etb')::numeric, 0),
        COALESCE((v_rec ->> 'clearing_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'port_charges_etb')::numeric, 0),
        COALESCE((v_rec ->> 'other_costs_etb')::numeric, 0),
        COALESCE(v_rec ->> 'allocation_method', 'value'),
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
        id, purchase_order_id, product_id, quantity, received_quantity, unit_foreign_cost,
        unit_landed_cost_etb, received_serials
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        (v_rec ->> 'purchase_order_id')::uuid,
        (v_rec ->> 'product_id')::uuid,
        (v_rec ->> 'quantity')::integer,
        COALESCE((v_rec ->> 'received_quantity')::integer, 0),
        COALESCE((v_rec ->> 'unit_foreign_cost')::numeric, 0),
        COALESCE((v_rec ->> 'unit_landed_cost_etb')::numeric, 0),
        COALESCE(v_rec -> 'received_serials', '[]'::jsonb)
      )
      ON CONFLICT (id) DO NOTHING;
    END LOOP;

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'purchase_order_cost_lines', '[]'::jsonb))
    LOOP
      INSERT INTO public.purchase_order_cost_lines (
        id, purchase_order_id, cost_type, description, amount_etb, currency,
        foreign_amount, exchange_rate, allocation_method, created_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        (v_rec ->> 'purchase_order_id')::uuid,
        v_rec ->> 'cost_type',
        COALESCE(v_rec ->> 'description', ''),
        COALESCE((v_rec ->> 'amount_etb')::numeric, 0),
        COALESCE(v_rec ->> 'currency', 'ETB'),
        COALESCE((v_rec ->> 'foreign_amount')::numeric, 0),
        COALESCE((v_rec ->> 'exchange_rate')::numeric, 1),
        COALESCE(v_rec ->> 'allocation_method', 'value'),
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
    END LOOP;

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'purchase_order_receipts', '[]'::jsonb))
    LOOP
      v_old_wh_id := NULLIF(v_rec ->> 'warehouse_id', '');
      v_resolved_wh_id := COALESCE(NULLIF(v_wh_map ->> v_old_wh_id, '')::uuid, v_old_wh_id::uuid, v_wh_default);
      INSERT INTO public.purchase_order_receipts (
        id, receipt_number, purchase_order_id, warehouse_id, received_date,
        subtotal_landed_etb, notes, received_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'receipt_number',
        (v_rec ->> 'purchase_order_id')::uuid,
        v_resolved_wh_id,
        COALESCE(NULLIF(v_rec ->> 'received_date', '')::date, CURRENT_DATE),
        COALESCE((v_rec ->> 'subtotal_landed_etb')::numeric, 0),
        COALESCE(v_rec ->> 'notes', ''),
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'received_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
    END LOOP;

    FOR v_rec IN SELECT * FROM jsonb_array_elements(COALESCE(v_tables -> 'purchase_order_receipt_lines', '[]'::jsonb))
    LOOP
      INSERT INTO public.purchase_order_receipt_lines (
        id, receipt_id, po_line_id, product_id, quantity_received,
        unit_landed_cost_etb, line_landed_cost_etb, serial_numbers, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        (v_rec ->> 'receipt_id')::uuid,
        (v_rec ->> 'po_line_id')::uuid,
        (v_rec ->> 'product_id')::uuid,
        (v_rec ->> 'quantity_received')::integer,
        COALESCE((v_rec ->> 'unit_landed_cost_etb')::numeric, 0),
        COALESCE((v_rec ->> 'line_landed_cost_etb')::numeric, 0),
        COALESCE(v_rec -> 'serial_numbers', '[]'::jsonb),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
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
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'lc_number',
        NULLIF(v_rec ->> 'purchase_order_id', '')::uuid,
        (v_rec ->> 'supplier_id')::uuid,
        v_rec ->> 'issuing_bank',
        v_rec ->> 'currency',
        (v_rec ->> 'lc_amount_foreign')::numeric,
        (v_rec ->> 'exchange_rate_to_etb')::numeric,
        COALESCE((v_rec ->> 'margin_percent')::numeric, 0),
        COALESCE((v_rec ->> 'margin_amount_etb')::numeric, 0),
        COALESCE((v_rec ->> 'margin_posted')::boolean, false),
        COALESCE(v_rec ->> 'status', 'opened'),
        COALESCE(NULLIF(v_rec ->> 'issue_date', '')::date, CURRENT_DATE),
        (v_rec ->> 'expiry_date')::date,
        COALESCE(v_rec ->> 'notes', ''),
        COALESCE((SELECT id FROM auth.users WHERE id = NULLIF(v_rec ->> 'created_by_uid', '')::uuid), v_actor_uid),
        COALESCE(NULLIF(v_rec ->> 'created_at', '')::timestamptz, now())
      )
      ON CONFLICT (id) DO NOTHING;
      v_cnt := v_cnt + 1;
    END LOOP;
    v_restored := v_restored || jsonb_build_object('letters_of_credit', v_cnt);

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
        unit_cost_etb, serial_numbers, line_total_etb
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
        warranty_months, running_hours, next_service_date, supplier_po_id,
        notes, legacy_id, created_by_uid, created_at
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
        COALESCE((v_rec ->> 'running_hours')::integer, 0),
        NULLIF(v_rec ->> 'next_service_date', '')::date,
        NULLIF(v_rec ->> 'supplier_po_id', '')::uuid,
        COALESCE(v_rec ->> 'notes', ''),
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
        account, reference_code, currency, foreign_amount, exchange_rate_to_etb,
        realized_fx_gain_loss_etb, legacy_id, recorded_by_uid, created_at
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
        COALESCE(v_rec ->> 'currency', 'ETB'),
        COALESCE((v_rec ->> 'foreign_amount')::numeric, 0),
        COALESCE((v_rec ->> 'exchange_rate_to_etb')::numeric, 1),
        COALESCE((v_rec ->> 'realized_fx_gain_loss_etb')::numeric, 0),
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

    -- Journal Entries & Lines (originals before reversals)
    v_cnt := 0;
    FOR v_rec IN
      SELECT value
      FROM jsonb_array_elements(COALESCE(v_tables -> 'journal_entries', '[]'::jsonb)) AS value
      ORDER BY (value ->> 'reversed_entry_id' IS NOT NULL) ASC, COALESCE(NULLIF(value ->> 'created_at', '')::timestamptz, now()) ASC
    LOOP
      INSERT INTO public.journal_entries (
        id, entry_number, source_type, source_id, entry_date, description,
        reversed_entry_id, is_test_data, posted_by_uid, created_at
      )
      VALUES (
        (v_rec ->> 'id')::uuid,
        v_rec ->> 'entry_number',
        v_rec ->> 'source_type',
        (v_rec ->> 'source_id')::uuid,
        (v_rec ->> 'entry_date')::date,
        v_rec ->> 'description',
        NULLIF(v_rec ->> 'reversed_entry_id', '')::uuid,
        COALESCE((v_rec ->> 'is_test_data')::boolean, false),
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

    -- Phase 4 Tables: Delivery Notes -> Items -> Warranties -> Claims -> Services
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
        'Restored encrypted backup snapshot into workspace (Phases 1-5)',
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
-- ===== 017_phase5_reconciliation_and_fx_sync.sql =====
-- ============================================================================
-- BEU ERP - Phase 5 Migration 017: Accounting Reconciliation & Legacy Import
-- Payment FX Sync Patch
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- All SECURITY DEFINER functions strictly use SET search_path = ''.
-- NOTE: Never alters migrations 001-012 files.
-- ============================================================================

-- 1. Fix Cash & Bank reconciliation check so LC Margin Deposit flows recorded
--    in both cash_bank_ledger ('LC Margin Deposit') and journal_lines (1020)
--    reconcile cleanly without a false variance.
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
  v_je_cash_bank numeric(14,2) := 0;
  v_sub_cash_bank numeric(14,2) := 0;
  v_je_net_rev numeric(14,2) := 0;
  v_sub_net_rev numeric(14,2) := 0;
  v_je_exp numeric(14,2) := 0;
  v_sub_exp numeric(14,2) := 0;
  v_je_ap numeric(14,2) := 0;
  v_sub_ap numeric(14,2) := 0;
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
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code IN ('1010', '1020') THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code IN ('4000', '4100') THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN coa.account_type = 'expense' AND jl.account_code <> '6300' THEN jl.debit_etb - jl.credit_etb ELSE 0 END), 2), 0),
    COALESCE(ROUND(SUM(CASE WHEN jl.account_code = '2000' THEN jl.credit_etb - jl.debit_etb ELSE 0 END), 2), 0)
  INTO v_tb_debit, v_tb_credit, v_je_ar, v_je_vat, v_je_cash_bank, v_je_net_rev, v_je_exp, v_je_ap
  FROM public.journal_lines jl
  JOIN public.chart_of_accounts coa ON coa.code = jl.account_code;

  -- Sub-ledger AR: open balance on finalized invoices
  SELECT COALESCE(ROUND(SUM(GREATEST(0, total_amount_etb - paid_amount_etb)), 2), 0)
  INTO v_sub_ar
  FROM public.sales
  WHERE doc_type = 'Invoice' AND status = 'finalized';

  -- Sub-ledger VAT: finalized/credited invoices VAT minus credit notes VAT
  SELECT
    COALESCE((SELECT ROUND(SUM(tax_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status IN ('finalized', 'credited')), 0)
    - COALESCE((SELECT ROUND(SUM(tax_amount_etb), 2) FROM public.credit_notes), 0)
  INTO v_sub_vat;
  v_sub_vat := ROUND(v_sub_vat, 2);

  -- Sub-ledger Cash & Bank (matches 1010 + 1020 movements including LC Margin Deposit bank transfers)
  SELECT COALESCE(ROUND(SUM(
    CASE
      WHEN entry_type = 'Inflow' THEN amount_etb
      ELSE -amount_etb
    END
  ), 2), 0)
  INTO v_sub_cash_bank
  FROM public.cash_bank_ledger;

  -- Sub-ledger Net Sales Revenue: finalized/credited invoice net revenue minus credit note net revenue
  SELECT
    COALESCE((SELECT ROUND(SUM(total_amount_etb - tax_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status IN ('finalized', 'credited')), 0)
    - COALESCE((SELECT ROUND(SUM(subtotal_etb), 2) FROM public.credit_notes), 0)
  INTO v_sub_net_rev;
  v_sub_net_rev := ROUND(v_sub_net_rev, 2);

  -- Sub-ledger Operating Expenses
  SELECT COALESCE(ROUND(SUM(amount_etb), 2), 0) INTO v_sub_exp FROM public.expenses;

  -- Sub-ledger Received PO AP: received value minus booked payments applied to POs
  SELECT
    COALESCE((
      SELECT ROUND(SUM(pol.received_quantity * pol.unit_landed_cost_etb), 2)
      FROM public.purchase_order_lines pol
    ), 0)
    - COALESCE((SELECT ROUND(SUM(paid_amount_etb), 2) FROM public.purchase_orders), 0)
  INTO v_sub_ap;
  v_sub_ap := ROUND(v_sub_ap, 2);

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
      'label', 'VAT Output Payable (2200) vs Net Invoiced VAT',
      'journal_etb', v_je_vat,
      'subledger_etb', v_sub_vat,
      'variance_etb', ROUND(v_je_vat - v_sub_vat, 2),
      'matched', (ABS(v_je_vat - v_sub_vat) <= 0.05)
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
      'label', 'Accounts Payable (2000) vs Received PO Payables Net of Settlements',
      'journal_etb', v_je_ap,
      'subledger_etb', v_sub_ap,
      'variance_etb', ROUND(v_je_ap - v_sub_ap, 2),
      'matched', (ABS(v_je_ap - v_sub_ap) <= 0.05)
    )
  );

  v_all_ok := (v_tb_debit = v_tb_credit)
    AND ABS(v_je_ar - v_sub_ar) <= 0.05
    AND ABS(v_je_vat - v_sub_vat) <= 0.05
    AND ABS(v_je_cash_bank - v_sub_cash_bank) <= 0.05
    AND ABS(v_je_net_rev - v_sub_net_rev) <= 0.05
    AND ABS(v_je_exp - v_sub_exp) <= 0.05
    AND ABS(v_je_ap - v_sub_ap) <= 0.05;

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

-- 2. Align legacy 5-arg record_import_payment_server with Phase 5 monthly period
--    lock check, source_type = 'supplier_payment', and paid_foreign tracking.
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
  v_email text := 'system';
  v_actor_uid uuid;
  v_settings public.settings%ROWTYPE;
  v_po public.purchase_orders%ROWTYPE;
  v_amt numeric(14,2);
  v_fx_equiv numeric(14,4);
  v_next_paid numeric(14,2);
  v_account text := CASE WHEN p_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := COALESCE(NULLIF(pg_catalog.btrim(p_payment_method), ''), 'Bank Transfer');
  v_je_number text;
  v_je_id uuid;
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
    v_actor_uid := v_uid;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    SELECT id INTO v_actor_uid FROM public.profiles WHERE role = 'super_admin' AND status = 'active' ORDER BY created_at ASC LIMIT 1;
    v_role := 'super_admin';
  END IF;

  PERFORM public._assert_period_open(CURRENT_DATE);
  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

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
  v_fx_equiv := CASE
    WHEN v_po.exchange_rate_to_etb > 0 AND v_po.foreign_total > 0
      THEN LEAST(GREATEST(0, v_po.foreign_total - v_po.paid_foreign), ROUND(v_amt / v_po.exchange_rate_to_etb, 4))
    ELSE 0
  END;

  UPDATE public.purchase_orders
  SET paid_amount_etb = v_next_paid,
      paid_foreign = ROUND(paid_foreign + v_fx_equiv, 4),
      updated_at = now()
  WHERE id = v_po.id;

  UPDATE public.suppliers
  SET total_payable_etb = GREATEST(0, ROUND(total_payable_etb - v_amt, 2)),
      updated_at = now()
  WHERE id = v_po.supplier_id;

  INSERT INTO public.payments (
    direction, purchase_order_id, amount_etb, payment_method, account, reference_code,
    currency, foreign_amount, exchange_rate_to_etb, realized_fx_gain_loss_etb, recorded_by_uid
  )
  VALUES (
    'outbound', v_po.id, v_amt, v_method, v_account,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_po.po_number),
    v_po.currency, v_fx_equiv, v_po.exchange_rate_to_etb, 0, v_actor_uid
  );

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
  )
  VALUES (
    v_account, 'Outflow', 'Import Payment', v_po.id,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_po.po_number),
    pg_catalog.format('Supplier payment for %s', v_po.po_number), v_amt, v_actor_uid
  );

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM now())::integer
  );
  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'supplier_payment', v_po.id, CURRENT_DATE,
    pg_catalog.format('Supplier payment on %s', v_po.po_number), v_actor_uid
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

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'IMPORT_PAYMENT_RECORDED', 'purchase_order', v_po.id::text,
      pg_catalog.format('Recorded ETB %s supplier payment for %s (%s)', v_amt, v_po.po_number, v_account),
      pg_catalog.jsonb_build_object('po_number', v_po.po_number, 'amount_etb', v_amt)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object('id', v_po.id, 'paid_amount_etb', v_next_paid, 'journal_entry_number', v_je_number);
END;
$$;

REVOKE ALL ON FUNCTION public.record_import_payment_server(uuid, numeric, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_import_payment_server(uuid, numeric, text, text, text) TO authenticated;
-- ===== 018_phase5_review_accrued_import_vat_valuation_and_locks.sql =====
-- ============================================================================
-- BEU ERP - Phase 5 Review Migration 018:
--   1. Accrued Import Costs (2050) vs Foreign Supplier AP (2000) split
--      + Cost line payment RPC (record_import_cost_payment_server)
--   2. Configurable VAT Input (1350, default OFF) + "VAT collected" (2200) label
--   3. Weighted-Average COGS on sales/invoices/credit notes
--   4. Monthly Period Lock enforcement on invoice finalization, credit notes,
--      customer payments, and supplier payments (with p_payment_date support)
--   5. Inventory Valuation Report (get_inventory_valuation_report_server)
--   6. Extended Accounting Reconciliation Check (1350, 1400, 2000, 2050, 2200)
--   7. Period Close Reconciliation Guard (super_admin MFA override audited)
--   8. Full Backup Export & Restore Parity (with 'mode' + 'dry_run')
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- All SECURITY DEFINER functions strictly use SET search_path = ''.
-- NOTE: Never alters migrations 001-017 files.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Chart of Accounts Seeds, Source Types & Schema Columns
-- ----------------------------------------------------------------------------
INSERT INTO public.chart_of_accounts (
  code, name, name_am, account_type, normal_balance, is_system, is_active, description
)
VALUES
  (
    '1350',
    'VAT Input',
    'ግብዓት ቫት (VAT Input)',
    'asset',
    'debit',
    true,
    true,
    'Recoverable input VAT paid on local expenses and customs/clearing invoices (when enabled)'
  ),
  (
    '2050',
    'Accrued Import Costs',
    'ተጠራቅሞ የሚከፈል የማስመጣት ወጪ',
    'liability',
    'credit',
    true,
    true,
    'Accrued freight, customs duty, clearing, port, and logistics charges pending settlement'
  ),
  (
    '2200',
    'VAT collected',
    'የተሰበሰበ ቫት (VAT)',
    'liability',
    'credit',
    true,
    true,
    'Configurable VAT collected on finalized invoices net of credit notes'
  )
ON CONFLICT (code) DO UPDATE
  SET name = EXCLUDED.name,
      name_am = EXCLUDED.name_am,
      description = EXCLUDED.description,
      is_system = true,
      updated_at = now();

DO $$
DECLARE
  v_conname text;
BEGIN
  SELECT conname INTO v_conname
  FROM pg_catalog.pg_constraint
  WHERE conrelid = 'public.journal_entries'::regclass
    AND contype = 'c'
    AND pg_catalog.pg_get_constraintdef(oid) LIKE '%source_type%';

  IF v_conname IS NOT NULL THEN
    EXECUTE pg_catalog.format('ALTER TABLE public.journal_entries DROP CONSTRAINT %I;', v_conname);
  END IF;

  ALTER TABLE public.journal_entries
    ADD CONSTRAINT chk_journal_entries_source_type
    CHECK (
      source_type IN (
        'invoice_finalization',
        'credit_note',
        'sale_payment',
        'expense',
        'purchase_receipt',
        'supplier_payment',
        'import_cost_payment',
        'fx_gain_loss',
        'manual_journal',
        'journal_reversal',
        'lc_margin',
        'service_charge',
        'opening_balance'
      )
    );
END;
$$;

ALTER TABLE public.settings
  ADD COLUMN IF NOT EXISTS vat_input_enabled boolean NOT NULL DEFAULT false;

ALTER TABLE public.expenses
  ADD COLUMN IF NOT EXISTS vat_input_etb numeric(14,2) NOT NULL DEFAULT 0;

ALTER TABLE public.purchase_order_cost_lines
  ADD COLUMN IF NOT EXISTS vat_input_etb numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS paid_amount_etb numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS paid_vat_input_etb numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS paid_at timestamptz,
  ADD COLUMN IF NOT EXISTS payment_account text,
  ADD COLUMN IF NOT EXISTS payment_reference text NOT NULL DEFAULT '';

ALTER TABLE public.purchase_order_receipts
  ADD COLUMN IF NOT EXISTS merchandise_etb numeric(14,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS overhead_etb numeric(14,2) NOT NULL DEFAULT 0;

-- Append e.vat_input_etb at the end to preserve Postgres view column ordering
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
  e.created_at,
  e.vat_input_etb
FROM public.expenses e
LEFT JOIN public.profiles prof ON prof.id = e.recorded_by_uid
WHERE public.is_active_staff()
  AND public.current_role() IN ('super_admin', 'general_manager', 'accountant');

REVOKE ALL ON public.expenses_privileged FROM PUBLIC, anon;
GRANT SELECT ON public.expenses_privileged TO authenticated;

-- ----------------------------------------------------------------------------
-- 2. Landed Costs & Accrued Import Costs (2050) vs Supplier AP (2000)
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
  v_cost_type text;
  v_cost_amt numeric(14,2);
  v_cost_vat numeric(14,2);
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

  -- Supplier AP reflects strictly the foreign-currency merchandise FOB portion (subtotal_etb),
  -- NOT third-party freight/duty/clearing/port overhead.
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
    v_line_merch := LEAST(v_line_landed, ROUND(v_qty_now * v_line.unit_foreign_cost * v_po.exchange_rate_to_etb, 2));
    v_receipt_total := ROUND(v_receipt_total + v_line_landed, 2);
    v_receipt_merch := ROUND(v_receipt_merch + v_line_merch, 2);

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
    -- Final receipt completes the PO: absorb any rounding cent on merchandise FOB so
    -- total CR 2000 across GRNs matches po.subtotal_etb cleanly.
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

CREATE OR REPLACE FUNCTION public.record_import_cost_payment_server(
  p_cost_line_id uuid,
  p_amount_etb numeric DEFAULT NULL,
  p_vat_input_etb numeric DEFAULT NULL,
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
  v_cl public.purchase_order_cost_lines%ROWTYPE;
  v_po public.purchase_orders%ROWTYPE;
  v_date date := COALESCE(p_payment_date, CURRENT_DATE);
  v_rem_cost numeric(14,2);
  v_pay_cost numeric(14,2);
  v_rem_vat numeric(14,2);
  v_pay_vat numeric(14,2);
  v_total_cash numeric(14,2);
  v_account text := CASE WHEN p_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := CASE WHEN p_payment_method IN ('Cash', 'Bank Transfer', 'Mobile Money', 'Cheque') THEN p_payment_method ELSE 'Bank Transfer' END;
  v_ref text;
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

  SELECT * INTO v_cl FROM public.purchase_order_cost_lines WHERE id = p_cost_line_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'COST_LINE_NOT_FOUND';
  END IF;

  SELECT * INTO v_po FROM public.purchase_orders WHERE id = v_cl.purchase_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'IMPORT_ORDER_NOT_FOUND';
  END IF;

  v_rem_cost := GREATEST(0, ROUND(v_cl.amount_etb - v_cl.paid_amount_etb, 2));
  v_rem_vat := GREATEST(0, ROUND(v_cl.vat_input_etb - v_cl.paid_vat_input_etb, 2));

  v_pay_cost := LEAST(v_rem_cost, GREATEST(0, ROUND(COALESCE(p_amount_etb, v_rem_cost), 2)));
  IF p_vat_input_etb IS NOT NULL THEN
    v_pay_vat := GREATEST(0, ROUND(p_vat_input_etb, 2));
    IF v_cl.vat_input_etb > 0 THEN
      v_pay_vat := LEAST(v_pay_vat, v_rem_vat);
    END IF;
  ELSE
    v_pay_vat := v_rem_vat;
  END IF;

  IF v_pay_vat > 0 AND NOT COALESCE(v_settings.vat_input_enabled, false) THEN
    RAISE EXCEPTION 'VAT_INPUT_DISABLED: Enable VAT Input (1350) in Tax Settings before recording recoverable import VAT.';
  END IF;

  v_total_cash := ROUND(v_pay_cost + v_pay_vat, 2);
  IF v_total_cash <= 0 THEN
    RAISE EXCEPTION 'COST_LINE_ALREADY_PAID';
  END IF;

  v_ref := COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_po.po_number || '-' || pg_catalog.upper(v_cl.cost_type));

  UPDATE public.purchase_order_cost_lines
  SET paid_amount_etb = ROUND(paid_amount_etb + v_pay_cost, 2),
      vat_input_etb = GREATEST(vat_input_etb, ROUND(paid_vat_input_etb + v_pay_vat, 2)),
      paid_vat_input_etb = ROUND(paid_vat_input_etb + v_pay_vat, 2),
      paid_at = (v_date::timestamptz + time '12:00:00'),
      payment_account = v_account,
      payment_reference = v_ref
  WHERE id = v_cl.id;

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid, created_at
  )
  VALUES (
    v_account, 'Outflow', 'Import Payment', v_po.id, v_ref,
    pg_catalog.format('Import cost settlement (%s: %s) for %s', v_cl.cost_type, COALESCE(NULLIF(v_cl.description, ''), v_cl.cost_type), v_po.po_number),
    v_total_cash, v_actor_uid, (v_date::timestamptz + time '12:00:00')
  );

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM v_date)::integer
  );

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'import_cost_payment', v_cl.id, v_date,
    pg_catalog.format('Settled accrued import cost (%s) on %s', v_cl.cost_type, v_po.po_number),
    v_actor_uid
  )
  RETURNING id INTO v_je_id;

  IF v_pay_cost > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '2050', 'Accrued Import Costs', v_pay_cost, 0);
  END IF;

  IF v_pay_vat > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '1350', 'VAT Input', v_pay_vat, 0);
  END IF;

  INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
  VALUES (
    v_je_id,
    CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
    CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
    0, v_total_cash
  );

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'IMPORT_COST_PAYMENT_RECORDED', 'purchase_order_cost_line', v_cl.id::text,
      pg_catalog.format('Paid ETB %s (%s) + VAT Input ETB %s for %s (%s)', v_pay_cost, v_cl.cost_type, v_pay_vat, v_po.po_number, v_account),
      pg_catalog.jsonb_build_object(
        'po_number', v_po.po_number,
        'cost_line_id', v_cl.id,
        'cost_type', v_cl.cost_type,
        'amount_etb', v_pay_cost,
        'vat_input_etb', v_pay_vat,
        'cash_outflow_etb', v_total_cash,
        'journal_entry', v_je_number
      )
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'cost_line_id', v_cl.id,
    'purchase_order_id', v_po.id,
    'paid_amount_etb', ROUND(v_cl.paid_amount_etb + v_pay_cost, 2),
    'paid_vat_input_etb', ROUND(v_cl.paid_vat_input_etb + v_pay_vat, 2),
    'cash_outflow_etb', v_total_cash,
    'journal_entry_number', v_je_number
  );
END;
$$;

REVOKE ALL ON FUNCTION public.record_import_cost_payment_server(uuid, numeric, numeric, text, text, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_import_cost_payment_server(uuid, numeric, numeric, text, text, text, date) TO authenticated;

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

-- ----------------------------------------------------------------------------
-- 3. Supplier Payment (Merchandise AP Only + Period Date) & Aging / Statements
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.record_import_payment_server(uuid, numeric, text, text, text);

CREATE OR REPLACE FUNCTION public.record_import_payment_server(
  p_po_id uuid,
  p_amount_etb numeric,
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
  v_amt numeric(14,2);
  v_fx_equiv numeric(14,4);
  v_next_paid numeric(14,2);
  v_account text := CASE WHEN p_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := COALESCE(NULLIF(pg_catalog.btrim(p_payment_method), ''), 'Bank Transfer');
  v_je_number text;
  v_je_id uuid;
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

  v_amt := ROUND(COALESCE(p_amount_etb, 0), 2);
  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT';
  END IF;
  -- Supplier AP reflects merchandise subtotal_etb ONLY (not accrued import overhead)
  v_amt := LEAST(v_amt, GREATEST(0, ROUND(v_po.subtotal_etb - v_po.paid_amount_etb, 2)));
  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'PO_ALREADY_SETTLED';
  END IF;

  v_next_paid := ROUND(v_po.paid_amount_etb + v_amt, 2);
  v_fx_equiv := CASE
    WHEN v_po.exchange_rate_to_etb > 0 AND v_po.foreign_total > 0
      THEN LEAST(GREATEST(0, v_po.foreign_total - v_po.paid_foreign), ROUND(v_amt / v_po.exchange_rate_to_etb, 4))
    ELSE 0
  END;

  UPDATE public.purchase_orders
  SET paid_amount_etb = v_next_paid,
      paid_foreign = ROUND(paid_foreign + v_fx_equiv, 4),
      updated_at = now()
  WHERE id = v_po.id;

  UPDATE public.suppliers
  SET total_payable_etb = GREATEST(0, ROUND(total_payable_etb - v_amt, 2)),
      updated_at = now()
  WHERE id = v_po.supplier_id;

  INSERT INTO public.payments (
    direction, purchase_order_id, amount_etb, payment_method, account, reference_code,
    currency, foreign_amount, exchange_rate_to_etb, realized_fx_gain_loss_etb, recorded_by_uid, created_at
  )
  VALUES (
    'outbound', v_po.id, v_amt, v_method, v_account,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_po.po_number),
    v_po.currency, v_fx_equiv, v_po.exchange_rate_to_etb, 0, v_actor_uid,
    (v_date::timestamptz + time '12:00:00')
  );

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid, created_at
  )
  VALUES (
    v_account, 'Outflow', 'Import Payment', v_po.id,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_po.po_number),
    pg_catalog.format('Supplier payment for %s', v_po.po_number),
    v_amt, v_actor_uid, (v_date::timestamptz + time '12:00:00')
  );

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM v_date)::integer
  );
  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'supplier_payment', v_po.id, v_date,
    pg_catalog.format('Supplier payment on %s', v_po.po_number), v_actor_uid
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

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'IMPORT_PAYMENT_RECORDED', 'purchase_order', v_po.id::text,
      pg_catalog.format('Recorded ETB %s supplier payment for %s (%s)', v_amt, v_po.po_number, v_account),
      pg_catalog.jsonb_build_object('po_number', v_po.po_number, 'amount_etb', v_amt, 'payment_date', v_date)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object('id', v_po.id, 'paid_amount_etb', v_next_paid, 'journal_entry_number', v_je_number);
END;
$$;

REVOKE ALL ON FUNCTION public.record_import_payment_server(uuid, numeric, text, text, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_import_payment_server(uuid, numeric, text, text, text, date) TO authenticated;

CREATE OR REPLACE FUNCTION public.get_ar_ap_aging_report_server(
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
  v_ar jsonb;
  v_ap jsonb;
  v_ar_totals jsonb;
  v_ap_totals jsonb;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  END IF;

  WITH ar_open AS (
    SELECT
      c.id AS customer_id,
      c.name AS customer_name,
      c.credit_limit_etb,
      GREATEST(0, ROUND(s.total_amount_etb - s.paid_amount_etb, 2)) AS due_etb,
      GREATEST(0, (v_as_of - COALESCE((s.finalized_at AT TIME ZONE 'UTC')::date, (s.created_at AT TIME ZONE 'UTC')::date)))::integer AS age_days
    FROM public.sales s
    JOIN public.customers c ON c.id = s.customer_id
    WHERE s.doc_type = 'Invoice'
      AND s.status = 'finalized'
      AND (s.total_amount_etb - s.paid_amount_etb) > 0.005
  ),
  ar_by_cust AS (
    SELECT
      customer_id,
      customer_name,
      MAX(credit_limit_etb) AS credit_limit_etb,
      ROUND(SUM(due_etb), 2) AS total_due_etb,
      ROUND(SUM(CASE WHEN age_days <= 30 THEN due_etb ELSE 0 END), 2) AS b0_30,
      ROUND(SUM(CASE WHEN age_days BETWEEN 31 AND 60 THEN due_etb ELSE 0 END), 2) AS b31_60,
      ROUND(SUM(CASE WHEN age_days BETWEEN 61 AND 90 THEN due_etb ELSE 0 END), 2) AS b61_90,
      ROUND(SUM(CASE WHEN age_days > 90 THEN due_etb ELSE 0 END), 2) AS b90_plus
    FROM ar_open
    GROUP BY customer_id, customer_name
  )
  SELECT
    COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'party_id', customer_id,
      'party_name', customer_name,
      'credit_limit_etb', credit_limit_etb,
      'total_due_etb', total_due_etb,
      'bucket_0_30_etb', b0_30,
      'bucket_31_60_etb', b31_60,
      'bucket_61_90_etb', b61_90,
      'bucket_90_plus_etb', b90_plus
    ) ORDER BY total_due_etb DESC), '[]'::jsonb),
    pg_catalog.jsonb_build_object(
      'total_due_etb', COALESCE(ROUND(SUM(total_due_etb), 2), 0),
      'bucket_0_30_etb', COALESCE(ROUND(SUM(b0_30), 2), 0),
      'bucket_31_60_etb', COALESCE(ROUND(SUM(b31_60), 2), 0),
      'bucket_61_90_etb', COALESCE(ROUND(SUM(b61_90), 2), 0),
      'bucket_90_plus_etb', COALESCE(ROUND(SUM(b90_plus), 2), 0)
    )
  INTO v_ar, v_ar_totals
  FROM ar_by_cust;

  WITH ap_open AS (
    SELECT
      sup.id AS supplier_id,
      sup.name AS supplier_name,
      GREATEST(0, ROUND(po.subtotal_etb - po.paid_amount_etb, 2)) AS due_etb,
      GREATEST(0, (v_as_of - COALESCE((po.received_at AT TIME ZONE 'UTC')::date, (po.created_at AT TIME ZONE 'UTC')::date)))::integer AS age_days
    FROM public.purchase_orders po
    JOIN public.suppliers sup ON sup.id = po.supplier_id
    WHERE (po.subtotal_etb - po.paid_amount_etb) > 0.005
  ),
  ap_by_sup AS (
    SELECT
      supplier_id,
      supplier_name,
      ROUND(SUM(due_etb), 2) AS total_due_etb,
      ROUND(SUM(CASE WHEN age_days <= 30 THEN due_etb ELSE 0 END), 2) AS b0_30,
      ROUND(SUM(CASE WHEN age_days BETWEEN 31 AND 60 THEN due_etb ELSE 0 END), 2) AS b31_60,
      ROUND(SUM(CASE WHEN age_days BETWEEN 61 AND 90 THEN due_etb ELSE 0 END), 2) AS b61_90,
      ROUND(SUM(CASE WHEN age_days > 90 THEN due_etb ELSE 0 END), 2) AS b90_plus
    FROM ap_open
    GROUP BY supplier_id, supplier_name
  )
  SELECT
    COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'party_id', supplier_id,
      'party_name', supplier_name,
      'total_due_etb', total_due_etb,
      'bucket_0_30_etb', b0_30,
      'bucket_31_60_etb', b31_60,
      'bucket_61_90_etb', b61_90,
      'bucket_90_plus_etb', b90_plus
    ) ORDER BY total_due_etb DESC), '[]'::jsonb),
    pg_catalog.jsonb_build_object(
      'total_due_etb', COALESCE(ROUND(SUM(total_due_etb), 2), 0),
      'bucket_0_30_etb', COALESCE(ROUND(SUM(b0_30), 2), 0),
      'bucket_31_60_etb', COALESCE(ROUND(SUM(b31_60), 2), 0),
      'bucket_61_90_etb', COALESCE(ROUND(SUM(b61_90), 2), 0),
      'bucket_90_plus_etb', COALESCE(ROUND(SUM(b90_plus), 2), 0)
    )
  INTO v_ap, v_ap_totals
  FROM ap_by_sup;

  RETURN pg_catalog.jsonb_build_object(
    'as_of_date', v_as_of,
    'ar_rows', v_ar,
    'ar_totals', v_ar_totals,
    'ap_rows', v_ap,
    'ap_totals', v_ap_totals
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_ar_ap_aging_report_server(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_ar_ap_aging_report_server(date) TO authenticated;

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
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant', 'warehouse_manager') THEN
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
-- 4. Weighted-Average COGS, Period Open Check, "VAT collected", Sale Payment Date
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
      -- Use weighted-average inventory cost (purchase_cost_etb) first so Inventory Asset (1400) stays matched to COGS
      COALESCE(NULLIF(v_prod.purchase_cost_etb, 0), v_prod.landed_cost_etb, 0),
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

    -- Weighted-average inventory cost first; also refresh sale_lines.unit_cost_etb if product cost updated after draft creation
    v_unit_cost := COALESCE(NULLIF(v_prod.purchase_cost_etb, 0), NULLIF(v_line.unit_cost_etb, 0), v_prod.landed_cost_etb, 0);
    IF v_line.unit_cost_etb IS DISTINCT FROM v_unit_cost THEN
      UPDATE public.sale_lines SET unit_cost_etb = v_unit_cost WHERE id = v_line.id;
    END IF;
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
    v_unit_cost := COALESCE(NULLIF(v_line.unit_cost_etb, 0), NULLIF(v_prod.purchase_cost_etb, 0), v_prod.landed_cost_etb, 0);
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

REVOKE ALL ON FUNCTION public.issue_credit_note(uuid, text, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.issue_credit_note(uuid, text, text, boolean) TO authenticated;

DROP FUNCTION IF EXISTS public.record_sale_payment_server(uuid, numeric, text, text, text);

CREATE OR REPLACE FUNCTION public.record_sale_payment_server(
  p_sale_id uuid,
  p_amount_etb numeric,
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
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_date date := COALESCE(p_payment_date, CURRENT_DATE);
  v_amt numeric(14,2);
  v_next_paid numeric(14,2);
  v_account text := CASE WHEN p_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := COALESCE(NULLIF(pg_catalog.btrim(p_payment_method), ''), 'Bank Transfer');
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

  PERFORM public._assert_period_open(v_date);
  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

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

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  UPDATE public.sales
  SET paid_amount_etb = v_next_paid,
      payment_account = v_account,
      updated_at = now()
  WHERE id = v_sale.id;

  INSERT INTO public.payments (
    direction, sale_id, amount_etb, payment_method, account, reference_code, recorded_by_uid, created_at
  )
  VALUES (
    'inbound', v_sale.id, v_amt, v_method, v_account,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_sale.document_number),
    v_uid, (v_date::timestamptz + time '12:00:00')
  );

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid, created_at
  )
  VALUES (
    v_account, 'Inflow', 'Sale Payment', v_sale.id,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_sale.document_number),
    pg_catalog.format('Customer payment on invoice %s', v_sale.document_number),
    v_amt, v_uid, (v_date::timestamptz + time '12:00:00')
  );

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, v_sale.branch_code, 'Journal', EXTRACT(YEAR FROM v_date)::integer
  );

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'sale_payment', v_sale.id, v_date,
    pg_catalog.format('Payment received on invoice %s', v_sale.document_number),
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
    pg_catalog.format('Recorded ETB %s payment on invoice %s (%s)', v_amt, v_sale.document_number, v_account),
    pg_catalog.jsonb_build_object('document_number', v_sale.document_number, 'amount_etb', v_amt, 'payment_date', v_date)
  );

  RETURN pg_catalog.jsonb_build_object('id', v_sale.id, 'paid_amount_etb', v_next_paid, 'journal_entry_number', v_je_number);
END;
$$;

REVOKE ALL ON FUNCTION public.record_sale_payment_server(uuid, numeric, text, text, text, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_sale_payment_server(uuid, numeric, text, text, text, date) TO authenticated;

-- ----------------------------------------------------------------------------
-- 5. VAT Input Config (settings.vat_input_enabled) & Expenses VAT Input (1350)
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.update_financial_settings_server(numeric, date, boolean, text);

CREATE OR REPLACE FUNCTION public.update_financial_settings_server(
  p_vat_rate_percent numeric DEFAULT NULL,
  p_period_lock_before date DEFAULT NULL,
  p_clear_period_lock boolean DEFAULT false,
  p_backup_public_key_pem text DEFAULT NULL,
  p_vat_input_enabled boolean DEFAULT NULL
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

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'SETTINGS_NOT_FOUND';
  END IF;
  v_prev_vat_input := v_settings.vat_input_enabled;

  UPDATE public.settings
  SET vat_rate_percent = COALESCE(LEAST(100, GREATEST(0, ROUND(p_vat_rate_percent, 2))), vat_rate_percent),
      vat_input_enabled = COALESCE(p_vat_input_enabled, vat_input_enabled),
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

  RETURN v_settings;
END;
$$;

REVOKE ALL ON FUNCTION public.update_financial_settings_server(numeric, date, boolean, text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_financial_settings_server(numeric, date, boolean, text, boolean) TO authenticated;

DROP FUNCTION IF EXISTS public.create_expense_server(text, text, numeric, text, text, text, date, text);

CREATE OR REPLACE FUNCTION public.create_expense_server(
  p_category text,
  p_description text,
  p_amount_etb numeric,
  p_payment_method text DEFAULT 'Bank Transfer',
  p_account text DEFAULT 'Bank',
  p_reference_code text DEFAULT '',
  p_incurred_date date DEFAULT CURRENT_DATE,
  p_expense_account_code text DEFAULT '6000',
  p_vat_input_etb numeric DEFAULT 0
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
  v_amt numeric(14,2) := ROUND(COALESCE(p_amount_etb, 0), 2);
  v_vat numeric(14,2) := GREATEST(0, ROUND(COALESCE(p_vat_input_etb, 0), 2));
  v_total_cash numeric(14,2);
  v_date date := COALESCE(p_incurred_date, CURRENT_DATE);
  v_account text := CASE WHEN p_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := CASE WHEN p_payment_method IN ('Cash', 'Bank Transfer', 'Mobile Money', 'Cheque') THEN p_payment_method ELSE 'Bank Transfer' END;
  v_coa public.chart_of_accounts%ROWTYPE;
  v_exp_id uuid;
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

  IF v_amt <= 0 OR pg_catalog.length(pg_catalog.btrim(COALESCE(p_description, ''))) < 2 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT';
  END IF;

  PERFORM public._assert_period_open(v_date);
  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

  IF v_vat > 0 AND NOT COALESCE(v_settings.vat_input_enabled, false) THEN
    RAISE EXCEPTION 'VAT_INPUT_DISABLED: Enable VAT Input (1350) in Tax Settings before recording recoverable VAT on expenses.';
  END IF;

  v_total_cash := ROUND(v_amt + v_vat, 2);

  SELECT * INTO v_coa
  FROM public.chart_of_accounts
  WHERE code = COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(p_expense_account_code)), ''), '6000');

  IF NOT FOUND OR NOT v_coa.is_active OR v_coa.account_type NOT IN ('expense', 'cogs') THEN
    SELECT * INTO v_coa FROM public.chart_of_accounts WHERE code = '6000';
  END IF;

  INSERT INTO public.expenses (
    category, description, amount_etb, vat_input_etb, payment_method, account,
    reference_code, incurred_date, recorded_by_uid
  )
  VALUES (
    COALESCE(NULLIF(pg_catalog.btrim(p_category), ''), 'Other'),
    pg_catalog.btrim(p_description),
    v_amt,
    v_vat,
    v_method,
    v_account,
    pg_catalog.btrim(COALESCE(p_reference_code, '')),
    v_date,
    v_actor_uid
  )
  RETURNING id INTO v_exp_id;

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid, created_at
  )
  VALUES (
    v_account, 'Outflow', 'Expense', v_exp_id,
    pg_catalog.btrim(COALESCE(p_reference_code, '')),
    pg_catalog.format('%s: %s', COALESCE(NULLIF(pg_catalog.btrim(p_category), ''), 'Other'), pg_catalog.btrim(p_description)),
    v_total_cash, v_actor_uid, (v_date::timestamptz + time '12:00:00')
  );

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, 'HQ', 'Journal', EXTRACT(YEAR FROM v_date)::integer
  );

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'expense', v_exp_id, v_date,
    pg_catalog.format('Expense (%s): %s', COALESCE(NULLIF(pg_catalog.btrim(p_category), ''), 'Other'), pg_catalog.btrim(p_description)),
    v_actor_uid
  )
  RETURNING id INTO v_je_id;

  INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
  VALUES (v_je_id, v_coa.code, v_coa.name, v_amt, 0);

  IF v_vat > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '1350', 'VAT Input', v_vat, 0);
  END IF;

  INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
  VALUES (
    v_je_id,
    CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
    CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
    0, v_total_cash
  );

  IF v_uid IS NOT NULL THEN
    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'EXPENSE_RECORDED', 'expense', v_exp_id::text,
      pg_catalog.format('Recorded expense %s (%s) ETB %s + VAT Input ETB %s via %s', COALESCE(p_category, 'Other'), pg_catalog.btrim(p_description), v_amt, v_vat, v_account),
      pg_catalog.jsonb_build_object('category', p_category, 'amount_etb', v_amt, 'vat_input_etb', v_vat, 'journal_entry', v_je_number, 'account_code', v_coa.code)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_exp_id,
    'journal_entry_number', v_je_number,
    'vat_input_etb', v_vat,
    'total_cash_outflow_etb', v_total_cash
  );
END;
$$;

REVOKE ALL ON FUNCTION public.create_expense_server(text, text, numeric, text, text, text, date, text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_expense_server(text, text, numeric, text, text, text, date, text, numeric) TO authenticated;

-- ----------------------------------------------------------------------------
-- 6. Inventory Valuation Report, Extended Reconciliation & Period Close Guard
-- ----------------------------------------------------------------------------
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
      p.purchase_cost_etb AS weighted_unit_cost_etb,
      ROUND(wb.qty_on_hand * p.purchase_cost_etb, 2) AS total_value_etb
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

  -- Sub-ledger AR: open balance on finalized invoices
  SELECT COALESCE(ROUND(SUM(GREATEST(0, total_amount_etb - paid_amount_etb)), 2), 0)
  INTO v_sub_ar
  FROM public.sales
  WHERE doc_type = 'Invoice' AND status = 'finalized';

  -- Sub-ledger VAT collected: finalized/credited invoices VAT minus credit notes VAT
  SELECT
    COALESCE((SELECT ROUND(SUM(tax_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status IN ('finalized', 'credited')), 0)
    - COALESCE((SELECT ROUND(SUM(tax_amount_etb), 2) FROM public.credit_notes), 0)
  INTO v_sub_vat;
  v_sub_vat := ROUND(v_sub_vat, 2);

  -- Sub-ledger VAT Input (1350): paid recoverable VAT on expenses & import cost lines
  SELECT
    COALESCE((SELECT ROUND(SUM(vat_input_etb), 2) FROM public.expenses), 0)
    + COALESCE((SELECT ROUND(SUM(paid_vat_input_etb), 2) FROM public.purchase_order_cost_lines), 0)
  INTO v_sub_vat_in;
  v_sub_vat_in := ROUND(v_sub_vat_in, 2);

  -- Sub-ledger Cash & Bank (matches 1010 + 1020 movements)
  SELECT COALESCE(ROUND(SUM(
    CASE
      WHEN entry_type = 'Inflow' THEN amount_etb
      ELSE -amount_etb
    END
  ), 2), 0)
  INTO v_sub_cash_bank
  FROM public.cash_bank_ledger;

  -- Sub-ledger Inventory Valuation: ledger on_hand qty x weighted purchase_cost_etb
  WITH prod_qty AS (
    SELECT
      sm.product_id,
      COALESCE(SUM(CASE
        WHEN sm.movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
        THEN sm.quantity_delta ELSE 0 END), 0)::integer AS qty_on_hand
    FROM public.stock_movements sm
    GROUP BY sm.product_id
  )
  SELECT COALESCE(ROUND(SUM(pq.qty_on_hand * p.purchase_cost_etb), 2), 0)
  INTO v_sub_inv
  FROM prod_qty pq
  JOIN public.products p ON p.id = pq.product_id
  WHERE pq.qty_on_hand <> 0;

  -- Sub-ledger Net Sales Revenue
  SELECT
    COALESCE((SELECT ROUND(SUM(total_amount_etb - tax_amount_etb), 2) FROM public.sales WHERE doc_type = 'Invoice' AND status IN ('finalized', 'credited')), 0)
    - COALESCE((SELECT ROUND(SUM(subtotal_etb), 2) FROM public.credit_notes), 0)
  INTO v_sub_net_rev;
  v_sub_net_rev := ROUND(v_sub_net_rev, 2);

  -- Sub-ledger Operating Expenses (net of recoverable VAT Input)
  SELECT COALESCE(ROUND(SUM(amount_etb), 2), 0) INTO v_sub_exp FROM public.expenses;

  -- Sub-ledger Foreign Supplier AP (2000): received merchandise FOB ETB (or pre-018 fallback) minus supplier settlements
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

  -- Sub-ledger Accrued Import Costs (2050): received PO overhead minus settled cost lines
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

DROP FUNCTION IF EXISTS public.close_accounting_period_server(integer, integer, text);

CREATE OR REPLACE FUNCTION public.close_accounting_period_server(
  p_year integer,
  p_month integer,
  p_notes text DEFAULT '',
  p_override_reconciliation boolean DEFAULT false,
  p_override_reason text DEFAULT ''
)
RETURNS public.accounting_periods
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text := 'system';
  v_recon jsonb;
  v_is_reconciled boolean;
  v_override_reason text := pg_catalog.btrim(COALESCE(p_override_reason, ''));
  v_used_override boolean := false;
  v_row public.accounting_periods%ROWTYPE;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() OR v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
      RAISE EXCEPTION 'MFA_REQUIRED';
    END IF;
    SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;
  ELSE
    v_role := 'super_admin';
  END IF;

  IF p_year NOT BETWEEN 2000 AND 2100 OR p_month NOT BETWEEN 1 AND 12 THEN
    RAISE EXCEPTION 'INVALID_PERIOD';
  END IF;

  v_recon := public.get_accounting_reconciliation_server();
  v_is_reconciled := COALESCE((v_recon ->> 'is_reconciled')::boolean, false);

  IF NOT v_is_reconciled THEN
    IF v_role = 'super_admin'
       AND (v_uid IS NULL OR public.is_mfa_aal2())
       AND COALESCE(p_override_reconciliation, false)
       AND pg_catalog.length(v_override_reason) >= 3 THEN
      v_used_override := true;
    ELSE
      RAISE EXCEPTION 'RECONCILIATION_VARIANCE_BLOCKS_CLOSE: Accounting reconciliation check detected variances. Resolve variances before closing period, or require super_admin MFA override with reason.';
    END IF;
  END IF;

  INSERT INTO public.accounting_periods (
    period_year, period_month, status, closed_by_uid, closed_at, notes
  )
  VALUES (
    p_year, p_month, 'closed', v_uid, now(),
    CASE
      WHEN v_used_override THEN pg_catalog.btrim(COALESCE(p_notes, '') || ' [OVERRIDE: ' || v_override_reason || ']')
      ELSE pg_catalog.btrim(COALESCE(p_notes, ''))
    END
  )
  ON CONFLICT (period_year, period_month) DO UPDATE
    SET status = 'closed',
        closed_by_uid = COALESCE(v_uid, public.accounting_periods.closed_by_uid),
        closed_at = now(),
        notes = CASE
          WHEN v_used_override THEN pg_catalog.btrim(COALESCE(p_notes, public.accounting_periods.notes, '') || ' [OVERRIDE: ' || v_override_reason || ']')
          WHEN pg_catalog.btrim(COALESCE(p_notes, '')) <> '' THEN pg_catalog.btrim(p_notes)
          ELSE public.accounting_periods.notes
        END,
        updated_at = now()
  RETURNING * INTO v_row;

  IF v_uid IS NOT NULL THEN
    IF v_used_override THEN
      PERFORM public._write_audit_internal(
        v_uid, v_email, v_role,
        'ACCOUNTING_PERIOD_CLOSE_OVERRIDE', 'accounting_period',
        pg_catalog.format('%s-%s', p_year, pg_catalog.lpad(p_month::text, 2, '0')),
        pg_catalog.format('super_admin overrode reconciliation variance to close %s-%s: %s', p_year, pg_catalog.lpad(p_month::text, 2, '0'), v_override_reason),
        pg_catalog.jsonb_build_object('year', p_year, 'month', p_month, 'override_reason', v_override_reason, 'reconciliation_snapshot', v_recon)
      );
    END IF;

    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'ACCOUNTING_PERIOD_CLOSED', 'accounting_period',
      pg_catalog.format('%s-%s', p_year, pg_catalog.lpad(p_month::text, 2, '0')),
      pg_catalog.format('Closed accounting period %s-%s', p_year, pg_catalog.lpad(p_month::text, 2, '0')),
      pg_catalog.jsonb_build_object('year', p_year, 'month', p_month, 'notes', v_row.notes, 'override', v_used_override)
    );
  END IF;

  RETURN v_row;
END;
$$;

REVOKE ALL ON FUNCTION public.close_accounting_period_server(integer, integer, text, boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.close_accounting_period_server(integer, integer, text, boolean, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 7. Backup Export, Restore & Totals Validation Parity for 018 Columns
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
      'Generated full encrypted ERP backup snapshot (Phases 1-5 Review)',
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
          id, company_id, vat_rate_percent, vat_input_enabled, default_currency, quote_expiry_hours,
          max_unapproved_discount_percent, period_lock_before, warranty_start_mode,
          warranty_replacement_mode, landed_cost_allocation_method, backup_public_key_pem, updated_by_uid
        )
        VALUES (
          (v_rec ->> 'id')::uuid,
          v_target_company_id,
          COALESCE((v_rec ->> 'vat_rate_percent')::numeric, 15.00),
          COALESCE((v_rec ->> 'vat_input_enabled')::boolean, false),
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
        power_kva, fuel_type, manufacturer, purchase_cost_etb, landed_cost_etb,
        selling_price_etb, min_stock_level, is_serialized, weight_kg, default_warehouse_id,
        image_url, default_warranty_months, service_interval_months,
        service_interval_hours, legacy_id, created_by_uid
      )
      VALUES (
        (v_rec ->> 'id')::uuid, COALESCE(v_rec ->> 'equipment_type', 'Generator'), v_rec ->> 'name', v_rec ->> 'brand',
        v_rec ->> 'model_number', v_rec ->> 'category', COALESCE(v_rec ->> 'specifications', ''),
        COALESCE((v_rec ->> 'power_kva')::numeric, 0), COALESCE(v_rec ->> 'fuel_type', 'Diesel'),
        COALESCE(v_rec ->> 'manufacturer', ''), COALESCE((v_rec ->> 'purchase_cost_etb')::numeric, 0),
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
        id, purchase_order_id, product_id, quantity, received_quantity, unit_foreign_cost, unit_landed_cost_etb, received_serials
      )
      VALUES (
        (v_rec ->> 'id')::uuid, (v_rec ->> 'purchase_order_id')::uuid, (v_rec ->> 'product_id')::uuid,
        (v_rec ->> 'quantity')::integer, COALESCE((v_rec ->> 'received_quantity')::integer, 0),
        COALESCE((v_rec ->> 'unit_foreign_cost')::numeric, 0), COALESCE((v_rec ->> 'unit_landed_cost_etb')::numeric, 0),
        COALESCE(v_rec -> 'received_serials', '[]'::jsonb)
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
        id, sale_id, product_id, warehouse_id, quantity, unit_price_etb, unit_cost_etb, serial_numbers, line_total_etb
      )
      VALUES (
        (v_rec ->> 'id')::uuid, (v_rec ->> 'sale_id')::uuid, (v_rec ->> 'product_id')::uuid, v_resolved_wh_id,
        (v_rec ->> 'quantity')::integer, COALESCE((v_rec ->> 'unit_price_etb')::numeric, 0),
        COALESCE((v_rec ->> 'unit_cost_etb')::numeric, 0), COALESCE(v_rec -> 'serial_numbers', '[]'::jsonb),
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
        'Restored encrypted backup snapshot into workspace (Phases 1-5 Review)',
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
-- ===== Read-only check: list public tables and return count =====
SELECT tablename AS public_table, COUNT(*) OVER () AS public_table_count FROM pg_catalog.pg_tables WHERE schemaname = 'public' ORDER BY tablename;
