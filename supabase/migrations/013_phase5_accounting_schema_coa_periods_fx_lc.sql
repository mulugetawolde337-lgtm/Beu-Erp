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
