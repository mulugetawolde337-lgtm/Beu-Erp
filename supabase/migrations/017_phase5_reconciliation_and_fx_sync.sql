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
