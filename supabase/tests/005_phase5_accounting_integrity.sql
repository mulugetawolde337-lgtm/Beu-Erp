-- ============================================================================
-- BEU ERP - Phase 5 Verification Matrix (Run in Supabase SQL Editor)
-- Runs inside a rolled-back transaction so test records leave no trace.
-- Verifies:
--   1. Mandatory Audit: ALL SECURITY DEFINER functions in public set search_path = ''
--   2. Mandatory Audit: No Postgres SEQUENCE for doc numbering; locked invoice_sequences
--   3. Worked Accountant Scenario (1 Import PO w/ costs, 3 Sales, 1 Credit Note, 2 Expenses)
--      + Exact Journal Trial Balance, P&L, Balance Sheet & Reconciliation verification
--   4. DB-level Double-Entry constraint, append-only immutability, manual JE & reversal
--   5. COA system-account protection, in-use delete block, deactivate block
--   6. Monthly Period Locking (blocks all dated transactions) & super_admin MFA reopen
--   7. Credit limit enforcement, AR/AP aging buckets (0-30..90+), Customer & Supplier statements
--   8. FX realized gain/loss settlement & unrealized FX revaluation report
--   9. Weight vs Value landed cost allocation, partial GRN, weighted-avg cost & PO report
--  10. LC / Bank margin posting, release on close, expiry alerts & zero cash variance
--  11. Strict role isolation (salesperson & warehouse_employee denied all finance/ledgers)
--  12. Backup export, dry-run restore, Safe Cleanup protection & audit hash chain
--  13. Phase 5 Review Scenarios:
--      - Accrued Import Costs (2050) vs Supplier AP (2000) split & cost-line settlement
--      - 2nd PO at different FX rate (weighted-avg cost) & Inventory Valuation report
--      - Partial USD payment with rate change (realized FX) & period-end unrealized FX
--      - Discounted sale, VAT rounding on non-round prices, configurable VAT Input (1350)
--      - Payments dated in closed period rejected (PERIOD_LOCKED)
--      - Period close blocked on reconciliation variance unless super_admin MFA override
-- ============================================================================

BEGIN;

DO $$
DECLARE
  v_admin_uid uuid := gen_random_uuid();
  v_acc_uid uuid := gen_random_uuid();
  v_salesperson_uid uuid := gen_random_uuid();
  v_sales_mgr_uid uuid := gen_random_uuid();
  v_wh_mgr_uid uuid := gen_random_uuid();
  v_wh_emp_uid uuid := gen_random_uuid();
  v_missing_sp text;
  v_seq_count integer;
  v_err text;
  v_cnt integer;

  -- Baseline snapshots (supports both empty DB and existing pilot DB)
  v_base_pnl jsonb;
  v_base_bs jsonb;
  v_after_pnl jsonb;
  v_after_bs jsonb;
  v_tb jsonb;
  v_recon jsonb;

  -- Worked Accountant Entities
  v_sup_id uuid;
  v_cust_a uuid;
  v_cust_b uuid;
  v_gen_id uuid;
  v_gen_wt_id uuid;
  v_pump_id uuid;
  v_po1 jsonb;
  v_po1_id uuid;
  v_grn1 jsonb;
  v_s1_draft jsonb;
  v_s1_id uuid;
  v_s2_draft jsonb;
  v_s2_id uuid;
  v_s3_draft jsonb;
  v_s3_id uuid;
  v_cn1 jsonb;
  v_exp1 jsonb;
  v_exp2 jsonb;
  v_w_status text;
  v_sn_status text;

  -- Double-entry, COA & Period Lock test variables
  v_je_manual jsonb;
  v_je_rev jsonb;
  v_yr integer := EXTRACT(YEAR FROM CURRENT_DATE)::integer;
  v_mo integer := EXTRACT(MONTH FROM CURRENT_DATE)::integer;

  -- FX, Partial GRN (Weight) & LC test variables
  v_po_fx jsonb;
  v_po_fx_id uuid;
  v_grn_p1 jsonb;
  v_grn_p2 jsonb;
  v_po_rpt jsonb;
  v_fx_pay1 jsonb;
  v_fx_pay2 jsonb;
  v_unrealized jsonb;
  v_lc1 jsonb;
  v_lc_alerts jsonb;
  v_aging jsonb;
  v_cust_stmt jsonb;
  v_sup_stmt jsonb;
  v_backup jsonb;
  v_restore_dry jsonb;
  v_cleanup_prev jsonb;
  v_weighted_cost numeric(14,2);
  v_pump_weighted numeric(14,2);
  v_s4_draft jsonb;

  -- Phase 5 Review test variables
  v_coa_vat_name text;
  v_sup_ap_after_po1 numeric(14,2);
  v_inv_val jsonb;
  v_po1_freight_id uuid;
  v_po1_clearing_id uuid;
  v_cost_pay jsonb;
  v_po1_fx_pay jsonb;
  v_po2 jsonb;
  v_po2_id uuid;
  v_po2_freight_id uuid;
  v_po2_grn jsonb;
  v_gen_weighted numeric(14,2);
  v_cn_s1 jsonb;
  v_s_disc_draft jsonb;
  v_s_disc_id uuid;
  v_s_round_draft jsonb;
  v_s_round_id uuid;
  v_exp_vat jsonb;
  v_vat_in_enabled boolean;
  v_prev_date date := (date_trunc('month', CURRENT_DATE) - interval '5 days')::date;
  v_prev_yr integer := EXTRACT(YEAR FROM (date_trunc('month', CURRENT_DATE) - interval '5 days'))::integer;
  v_prev_mo integer := EXTRACT(MONTH FROM (date_trunc('month', CURRENT_DATE) - interval '5 days'))::integer;
  v_je_var jsonb;

  -- Pre-Phase 6 remainder rounding, role isolation & legacy mode lock variables
  v_rnd_p1_id uuid;
  v_rnd_p2_id uuid;
  v_rnd_p3_id uuid;
  v_po_rnd_val jsonb;
  v_po_rnd_val_id uuid;
  v_po_rnd_wt jsonb;
  v_po_rnd_wt_id uuid;
  v_sum_alloc numeric(14,2);
  v_sum_landed numeric(14,2);
  v_sum_rec_landed numeric(14,2);
  v_sum_rec_merch numeric(14,2);
  v_sum_rec_over numeric(14,2);
  v_sum_serial_cost numeric(14,2);
  v_lookup jsonb;
  v_boot jsonb;
  v_role_rec record;
BEGIN
  -- --------------------------------------------------------------------------
  -- 1. MANDATORY AUDIT: Every SECURITY DEFINER function sets search_path = ''
  -- --------------------------------------------------------------------------
  SELECT string_agg(p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')', ', ')
  INTO v_missing_sp
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.prosecdef = true
    AND NOT (COALESCE(p.proconfig, '{}'::text[]) @> ARRAY['search_path=""']
             OR COALESCE(p.proconfig, '{}'::text[]) @> ARRAY['search_path=']);

  ASSERT v_missing_sp IS NULL,
    format('SECURITY DEFINER functions missing SET search_path = '''': %s', v_missing_sp);

  -- --------------------------------------------------------------------------
  -- 2. MANDATORY AUDIT: No Postgres SEQUENCE for doc numbering
  -- --------------------------------------------------------------------------
  SELECT count(*) INTO v_seq_count
  FROM pg_sequences
  WHERE schemaname = 'public'
    AND sequencename ~* '(invoice|inv|quote|credit|po_|delivery|claim|service|dn_|wc_|srv_|grn_|journal)';
  ASSERT v_seq_count = 0, 'Found unexpected Postgres SEQUENCE for document numbering';

  -- --------------------------------------------------------------------------
  -- Setup synthetic staff users & encryption key
  -- --------------------------------------------------------------------------
  PERFORM set_config('app.field_encryption_key', 'test-phase5-field-key-2026', true);

  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
  VALUES
    (v_admin_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph5admin@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_acc_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph5acc@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_salesperson_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph5sales@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_sales_mgr_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph5sm@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_wh_mgr_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph5wm@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_wh_emp_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph5wh@beu.et', 'x', now(), '{}', '{}', now(), now());

  INSERT INTO public.profiles (id, email, display_name, role, department, status, must_change_password)
  VALUES
    (v_admin_uid, 'ph5admin@beu.et', 'Phase 5 Super Admin', 'super_admin', 'Management', 'active', false),
    (v_acc_uid, 'ph5acc@beu.et', 'Phase 5 Accountant', 'accountant', 'Finance', 'active', false),
    (v_salesperson_uid, 'ph5sales@beu.et', 'Phase 5 Salesperson', 'salesperson', 'Sales', 'active', false),
    (v_sales_mgr_uid, 'ph5sm@beu.et', 'Phase 5 Sales Manager', 'sales_manager', 'Sales', 'active', false),
    (v_wh_mgr_uid, 'ph5wm@beu.et', 'Phase 5 Warehouse Manager', 'warehouse_manager', 'Warehouse', 'active', false),
    (v_wh_emp_uid, 'ph5wh@beu.et', 'Phase 5 Warehouse Staff', 'warehouse_employee', 'Warehouse', 'active', false);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph5admin@beu.et', 'aal', 'aal2')::text, true);
  PERFORM set_config('role', 'authenticated', true);

  -- Ensure default VAT rate is 15% and warranty start mode is 'sale'
  PERFORM public.update_financial_settings_server(15, NULL, true);
  PERFORM public.update_phase4_warranty_settings_server('sale', 'carry_over');
  PERFORM public.update_landed_cost_allocation_setting_server('value');

  v_base_pnl := public.get_profit_and_loss_report_server(NULL, CURRENT_DATE);
  v_base_bs := public.get_balance_sheet_report_server(CURRENT_DATE);

  -- --------------------------------------------------------------------------
  -- 3. WORKED ACCOUNTANT VERIFICATION SCENARIO
  --    1 Import PO w/ costs + Full Receipt
  --    3 Sales Invoices + 1 Credit Note + 2 Expenses
  -- --------------------------------------------------------------------------
  v_gen_id := public.register_product_and_opening_stock(
    'Generator', 'BEU Phase5 100kVA Gen', 'Caterpillar', 'PH5-G100-' || substr(v_admin_uid::text, 1, 6),
    'Industrial Generators', '100kVA Silent', 100, 'Diesel', 'Caterpillar',
    0, 1400000, 1, true, 'Kaliti Main Hub', '', 0,
    ARRAY[]::text[], 12, 6, 250
  );
  PERFORM public.update_product_weight_server(v_gen_id, 1200);

  v_gen_wt_id := public.register_product_and_opening_stock(
    'Generator', 'BEU Phase5 Weight-Test 100kVA Gen', 'Perkins', 'PH5-GWT-' || substr(v_admin_uid::text, 1, 6),
    'Industrial Generators', '100kVA Weight Ref', 100, 'Diesel', 'Perkins',
    0, 1400000, 1, true, 'Kaliti Main Hub', '', 0,
    ARRAY[]::text[], 12, 6, 250
  );
  PERFORM public.update_product_weight_server(v_gen_wt_id, 1200);

  v_pump_id := public.register_product_and_opening_stock(
    'Water Pump', 'BEU Phase5 4in Dewatering Pump', 'Honda', 'PH5-WP4-' || substr(v_admin_uid::text, 1, 6),
    'Water Pumps', '4-inch Diesel Pump', 0, 'Diesel', 'Honda',
    0, 100000, 1, false, 'Kaliti Main Hub', '', 0,
    ARRAY[]::text[], 12, 6, 100
  );
  PERFORM public.update_product_weight_server(v_pump_id, 100);

  v_sup_id := public.create_supplier_secure(
    'Gulf Heavy Power FZCO', 'UAE', 'Tariq Ali', '+971501112233', 'gulf@beu.et', 'USD', 'Net 60'
  );
  v_cust_a := public.create_customer_secure(
    'Ethio Build Corp', 'Corporate', '0088991122', '+251911223344', 'ethio@beu.et', 'Bole, Addis Ababa', 5000000
  );
  v_cust_b := public.create_customer_secure(
    'Blue Nile Water Co', 'Corporate', '0088993344', '+251911556677', 'bluenile@beu.et', 'Megenagna, Addis Ababa', 250000
  );

  -- 1 Import PO: 3 Gens @ $8,000 + 4 Pumps @ $500 = $26,000 @ 120 = 3,120,000 ETB + 312,000 ETB overhead = 3,432,000 ETB
  v_po1 := public.create_purchase_order_v2_server(
    v_sup_id, 'USD', 120, 'Kaliti Main Hub', 'Worked Accountant Import PO',
    jsonb_build_array(
      jsonb_build_object('productId', v_gen_id, 'quantity', 3, 'unitForeignCost', 8000),
      jsonb_build_object('productId', v_pump_id, 'quantity', 4, 'unitForeignCost', 500)
    ),
    jsonb_build_array(
      jsonb_build_object('costType', 'freight', 'description', 'Ocean & Djibouti Freight', 'amountEtb', 120000),
      jsonb_build_object('costType', 'duty', 'description', 'Customs Duty', 'amountEtb', 180000),
      jsonb_build_object('costType', 'clearing', 'description', 'Clearing & Port', 'amountEtb', 12000)
    ),
    'value'
  );
  v_po1_id := (v_po1 ->> 'id')::uuid;
  ASSERT ROUND((v_po1 ->> 'total_landed_cost_etb')::numeric, 2) = 3432000.00,
    format('Expected PO1 landed cost 3,432,000.00, got %s', v_po1 ->> 'total_landed_cost_etb');

  v_grn1 := public.receive_purchase_order_partial_server(
    v_po1_id,
    jsonb_build_array(
      jsonb_build_object('productId', v_gen_id, 'quantity', 3, 'serialNumbers', jsonb_build_array('PH5-GEN-01', 'PH5-GEN-02', 'PH5-GEN-03')),
      jsonb_build_object('productId', v_pump_id, 'quantity', 4)
    ),
    CURRENT_DATE, 'Full GRN for Worked Example'
  );
  ASSERT (v_grn1 ->> 'receipt_number') LIKE 'GRN-%' AND (v_grn1 ->> 'status') = 'Received',
    format('Expected GRN-* and status Received, got %s', v_grn1::text);
  ASSERT ROUND((v_grn1 ->> 'receipt_landed_etb')::numeric, 2) = 3432000.00
     AND ROUND((v_grn1 ->> 'merchandise_etb')::numeric, 2) = 3120000.00
     AND ROUND((v_grn1 ->> 'overhead_etb')::numeric, 2) = 312000.00,
    format('GRN landed/merchandise/overhead split mismatch: %s', v_grn1::text);

  -- Supplier AP must equal foreign merchandise FOB (3,120,000), NOT total landed (3,432,000)
  SELECT total_payable_etb INTO v_sup_ap_after_po1 FROM public.suppliers WHERE id = v_sup_id;
  ASSERT ROUND(v_sup_ap_after_po1, 2) = 3120000.00,
    format('Expected supplier total_payable_etb 3,120,000.00, got %s', v_sup_ap_after_po1);

  -- Verify 2200 is labeled 'VAT collected' in Chart of Accounts
  SELECT name INTO v_coa_vat_name FROM public.chart_of_accounts WHERE code = '2200';
  ASSERT v_coa_vat_name = 'VAT collected',
    format('Expected account 2200 name "VAT collected", got %s', v_coa_vat_name);

  -- Sale 1: 1 Generator @ 1,400,000 + 15% VAT = 1,610,000 paid in full via Bank
  v_s1_draft := public.save_sale_draft(
    'Invoice', v_cust_a,
    jsonb_build_array(jsonb_build_object(
      'productId', v_gen_id, 'quantity', 1, 'unitPriceEtb', 1400000,
      'serialNumbers', jsonb_build_array('PH5-GEN-01')
    )),
    true, 0, v_salesperson_uid, 'HQ', 'Worked Sale 1', false, NULL, NULL
  );
  v_s1_id := (v_s1_draft ->> 'id')::uuid;
  PERFORM public.finalize_invoice(v_s1_id, 1610000, 'Bank', 'Bank Transfer', 'INV-PAY-1');

  -- Sale 2: 2 Pumps @ 100,000 + 15% VAT = 230,000 (80,000 Cash + 150,000 AR)
  v_s2_draft := public.save_sale_draft(
    'Invoice', v_cust_b,
    jsonb_build_array(jsonb_build_object(
      'productId', v_pump_id, 'quantity', 2, 'unitPriceEtb', 100000
    )),
    true, 0, v_salesperson_uid, 'HQ', 'Worked Sale 2', false, NULL, NULL
  );
  v_s2_id := (v_s2_draft ->> 'id')::uuid;
  PERFORM public.finalize_invoice(v_s2_id, 80000, 'Cash', 'Cash', 'INV-PAY-2');

  -- Sale 3: 1 Pump @ 100,000 + 15% VAT = 115,000 on credit (0 paid), then Credit Note issued
  v_s3_draft := public.save_sale_draft(
    'Invoice', v_cust_b,
    jsonb_build_array(jsonb_build_object(
      'productId', v_pump_id, 'quantity', 1, 'unitPriceEtb', 100000
    )),
    true, 0, v_salesperson_uid, 'HQ', 'Worked Sale 3 (to reverse)', false, NULL, NULL
  );
  v_s3_id := (v_s3_draft ->> 'id')::uuid;
  PERFORM public.finalize_invoice(v_s3_id, 0, 'Bank', 'Bank Transfer', '');

  -- Credit Note 1 against Sale 3 (restock = true)
  v_cn1 := public.issue_credit_note(v_s3_id, 'Customer cancelled 3rd pump order', 'Bank', true);

  -- Expense 1: 40,000 Rent (6100) from Bank
  v_exp1 := public.create_expense_server(
    'Rent & Utilities', 'Showroom & Kaliti Warehouse Rent', 40000, 'Bank Transfer', 'Bank', 'EXP-RENT-1', CURRENT_DATE, '6100'
  );
  -- Expense 2: 15,000 Fuel (6000) from Cash
  v_exp2 := public.create_expense_server(
    'Fuel & Transport', 'Forklift & delivery diesel', 15000, 'Cash', 'Cash', 'EXP-FUEL-1', CURRENT_DATE, '6000'
  );

  -- Assert exact Worked Accountant deltas against Trial Balance, P&L, Balance Sheet & Reconciliation
  v_after_pnl := public.get_profit_and_loss_report_server(NULL, CURRENT_DATE);
  v_after_bs := public.get_balance_sheet_report_server(CURRENT_DATE);
  v_tb := public.get_trial_balance_report_server(CURRENT_DATE, NULL);
  v_recon := public.get_accounting_reconciliation_server();

  ASSERT (v_tb ->> 'is_balanced')::boolean = true AND (v_tb ->> 'difference_etb')::numeric = 0,
    format('Trial balance is not balanced: %s', v_tb::text);
  ASSERT (v_after_bs ->> 'is_balanced')::boolean = true,
    format('Balance sheet does not balance: %s', v_after_bs::text);
  ASSERT (v_recon ->> 'is_reconciled')::boolean = true,
    format('Accounting reconciliation detected variance: %s', v_recon::text);

  v_inv_val := public.get_inventory_valuation_report_server(CURRENT_DATE);
  ASSERT (v_inv_val ->> 'has_variance')::boolean = false
     AND ABS((v_inv_val ->> 'variance_etb')::numeric) <= 0.05,
    format('Inventory valuation variance detected: %s', v_inv_val::text);

  ASSERT ROUND((v_after_pnl ->> 'gross_sales_revenue_etb')::numeric - (v_base_pnl ->> 'gross_sales_revenue_etb')::numeric, 2) = 1700000.00,
    'Worked scenario gross revenue delta must equal 1,700,000.00';
  ASSERT ROUND((v_after_pnl ->> 'sales_returns_etb')::numeric - (v_base_pnl ->> 'sales_returns_etb')::numeric, 2) = 100000.00,
    'Worked scenario sales returns delta must equal 100,000.00';
  ASSERT ROUND((v_after_pnl ->> 'net_revenue_etb')::numeric - (v_base_pnl ->> 'net_revenue_etb')::numeric, 2) = 1600000.00,
    'Worked scenario net revenue delta must equal 1,600,000.00';
  ASSERT ROUND((v_after_pnl ->> 'cogs_etb')::numeric - (v_base_pnl ->> 'cogs_etb')::numeric, 2) = 1188000.00,
    'Worked scenario COGS delta must equal 1,188,000.00';
  ASSERT ROUND((v_after_pnl ->> 'gross_profit_etb')::numeric - (v_base_pnl ->> 'gross_profit_etb')::numeric, 2) = 412000.00,
    'Worked scenario gross profit delta must equal 412,000.00';
  ASSERT ROUND((v_after_pnl ->> 'operating_expenses_etb')::numeric - (v_base_pnl ->> 'operating_expenses_etb')::numeric, 2) = 55000.00,
    'Worked scenario operating expenses delta must equal 55,000.00';
  ASSERT ROUND((v_after_pnl ->> 'net_profit_etb')::numeric - (v_base_pnl ->> 'net_profit_etb')::numeric, 2) = 357000.00,
    'Worked scenario net profit delta must equal 357,000.00';
  ASSERT ROUND((v_after_bs ->> 'total_assets_etb')::numeric - (v_base_bs ->> 'total_assets_etb')::numeric, 2) = 4029000.00,
    'Worked scenario total assets delta must equal 4,029,000.00';
  ASSERT ROUND((v_after_bs ->> 'total_liabilities_etb')::numeric - (v_base_bs ->> 'total_liabilities_etb')::numeric, 2) = 3672000.00,
    'Worked scenario total liabilities delta must equal 3,672,000.00';

  -- --------------------------------------------------------------------------
  -- 4. CREDIT LIMIT CHECK & CREDIT NOTE RESTOCK / RETURNED SERIAL / VOID WARRANTY
  -- --------------------------------------------------------------------------
  -- Blue Nile has 150,000 AR and 250,000 limit => 100,000 available; 115,000 credit invoice must fail!
  v_s4_draft := public.save_sale_draft(
    'Invoice', v_cust_b,
    jsonb_build_array(jsonb_build_object('productId', v_pump_id, 'quantity', 1, 'unitPriceEtb', 100000)),
    true, 0, v_salesperson_uid, 'HQ', 'Credit limit exceedance test', false, NULL, NULL
  );
  BEGIN
    PERFORM public.finalize_invoice((v_s4_draft ->> 'id')::uuid, 0, 'Bank', 'Bank Transfer', '');
    RAISE EXCEPTION 'Expected CREDIT_LIMIT_EXCEEDED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%CREDIT_LIMIT_EXCEEDED%', format('Expected CREDIT_LIMIT_EXCEEDED, got: %s', v_err);
  END;

  -- Serialized credit-note restock check (v_s1_id) runs in Section 8c2 AFTER PO2 changes
  -- v_gen_id's weighted-average cost so we verify exact original COGS restock & GL 1400 parity.

  -- --------------------------------------------------------------------------
  -- 5. DOUBLE-ENTRY ENFORCEMENT, MANUAL JOURNAL, REVERSAL & COA PROTECTION
  -- --------------------------------------------------------------------------
  BEGIN
    PERFORM public.post_manual_journal_entry_server(
      CURRENT_DATE, 'Unbalanced test entry',
      jsonb_build_array(
        jsonb_build_object('accountCode', '1020', 'debitEtb', 5000, 'creditEtb', 0),
        jsonb_build_object('accountCode', '3000', 'debitEtb', 0, 'creditEtb', 4900)
      ),
      'manual_journal', true
    );
    RAISE EXCEPTION 'Expected UNBALANCED_JOURNAL_ENTRY';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%UNBALANCED_JOURNAL_ENTRY%', format('Expected UNBALANCED_JOURNAL_ENTRY, got: %s', v_err);
  END;

  -- Direct unbalanced DB insert check (even bypassing RPC)
  BEGIN
    DECLARE v_bad_je uuid := gen_random_uuid();
    BEGIN
      INSERT INTO public.journal_entries (id, entry_number, source_type, source_id, entry_date, description, posted_by_uid)
      VALUES (v_bad_je, 'JE-BAD-TEST-01', 'manual_journal', v_bad_je, CURRENT_DATE, 'Direct bad insert', v_admin_uid);
      INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
      VALUES (v_bad_je, '1010', 'Cash on Hand (ETB)', 1000, 0), (v_bad_je, '3000', 'Owner Capital / Opening Equity', 0, 900);
      -- Enforce constraint trigger check
      SET CONSTRAINTS trg_enforce_je_balance_on_entry, trg_enforce_je_balance_on_lines IMMEDIATE;
      RAISE EXCEPTION 'Expected UNBALANCED_JOURNAL_ENTRY on direct insert';
    END;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%UNBALANCED_JOURNAL_ENTRY%', format('Expected UNBALANCED_JOURNAL_ENTRY on direct insert, got: %s', v_err);
  END;
  SET CONSTRAINTS ALL DEFERRED;

  v_je_manual := public.post_manual_journal_entry_server(
    CURRENT_DATE, 'Owner capital injection',
    jsonb_build_array(
      jsonb_build_object('accountCode', '1020', 'debitEtb', 500000, 'creditEtb', 0),
      jsonb_build_object('accountCode', '3000', 'debitEtb', 0, 'creditEtb', 500000)
    ),
    'opening_balance', true
  );
  -- Cannot update journal entry (append-only)
  BEGIN
    UPDATE public.journal_entries SET description = 'Tampered' WHERE id = (v_je_manual ->> 'id')::uuid;
    RAISE EXCEPTION 'Expected append-only failure on journal_entries UPDATE';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%append-only%', format('Expected append-only trigger, got: %s', v_err);
  END;

  -- Reverse manual journal & verify double-reversal + reversing-a-reversal are blocked
  v_je_rev := public.reverse_journal_entry_server((v_je_manual ->> 'id')::uuid, 'Correction test', CURRENT_DATE);
  BEGIN
    PERFORM public.reverse_journal_entry_server((v_je_manual ->> 'id')::uuid, 'Second reverse attempt', CURRENT_DATE);
    RAISE EXCEPTION 'Expected JOURNAL_ALREADY_REVERSED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%JOURNAL_ALREADY_REVERSED%', format('Expected JOURNAL_ALREADY_REVERSED, got: %s', v_err);
  END;
  BEGIN
    PERFORM public.reverse_journal_entry_server((v_je_rev ->> 'id')::uuid, 'Reverse the reversal', CURRENT_DATE);
    RAISE EXCEPTION 'Expected CANNOT_REVERSE_REVERSAL';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%CANNOT_REVERSE_REVERSAL%', format('Expected CANNOT_REVERSE_REVERSAL, got: %s', v_err);
  END;

  -- COA protections: system delete/deactivate blocked, posted account delete blocked, custom delete works
  BEGIN
    PERFORM public.delete_coa_account_server('1010');
    RAISE EXCEPTION 'Expected SYSTEM_ACCOUNT_PROTECTED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%SYSTEM_ACCOUNT_PROTECTED%', format('Expected SYSTEM_ACCOUNT_PROTECTED, got: %s', v_err);
  END;

  BEGIN
    PERFORM public.delete_coa_account_server('6100');
    RAISE EXCEPTION 'Expected ACCOUNT_IN_USE';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%ACCOUNT_IN_USE%', format('Expected ACCOUNT_IN_USE, got: %s', v_err);
  END;

  PERFORM public.upsert_coa_account_server('6999', 'Temp Misc Account', 'ጊዜያዊ ሂሳብ', 'expense', 'debit', 'Test custom account', true);
  PERFORM public.upsert_coa_account_server('6999', 'Temp Misc Account', 'ጊዜያዊ ሂሳብ', 'expense', 'debit', 'Deactivated test', false);
  BEGIN
    PERFORM public.post_manual_journal_entry_server(
      CURRENT_DATE, 'Posting to inactive account',
      jsonb_build_array(
        jsonb_build_object('accountCode', '6999', 'debitEtb', 100, 'creditEtb', 0),
        jsonb_build_object('accountCode', '1010', 'debitEtb', 0, 'creditEtb', 100)
      ),
      'manual_journal', true
    );
    RAISE EXCEPTION 'Expected ACCOUNT_INACTIVE';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%ACCOUNT_INACTIVE%', format('Expected ACCOUNT_INACTIVE, got: %s', v_err);
  END;
  PERFORM public.delete_coa_account_server('6999');

  -- --------------------------------------------------------------------------
  -- 6. PERIOD LOCKING (CLOSE BLOCKS WRITES, ACCOUNTANT CANNOT REOPEN, SUPER_ADMIN MFA REOPENS)
  -- --------------------------------------------------------------------------
  PERFORM public.close_accounting_period_server(v_yr, v_mo, 'Month-end close test');

  BEGIN
    PERFORM public.post_manual_journal_entry_server(
      CURRENT_DATE, 'Blocked period post',
      jsonb_build_array(
        jsonb_build_object('accountCode', '1010', 'debitEtb', 100, 'creditEtb', 0),
        jsonb_build_object('accountCode', '3000', 'debitEtb', 0, 'creditEtb', 100)
      ),
      'manual_journal', true
    );
    RAISE EXCEPTION 'Expected PERIOD_LOCKED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%PERIOD_LOCKED%', format('Expected PERIOD_LOCKED, got: %s', v_err);
  END;

  BEGIN
    PERFORM public.create_expense_server('Rent', 'Closed period expense', 500, 'Cash', 'Cash', 'EXP-LOCK', CURRENT_DATE, '6000');
    RAISE EXCEPTION 'Expected PERIOD_LOCKED on expense';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%PERIOD_LOCKED%', format('Expected PERIOD_LOCKED on expense, got: %s', v_err);
  END;

  -- Accountant must NOT be able to reopen a closed period
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_acc_uid::text, 'email', 'ph5acc@beu.et', 'aal', 'aal2')::text, true);
  BEGIN
    PERFORM public.reopen_accounting_period_server(v_yr, v_mo, 'Accountant attempt');
    RAISE EXCEPTION 'Expected UNAUTHORIZED_ROLE for accountant reopen';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%', format('Expected UNAUTHORIZED_ROLE, got: %s', v_err);
  END;

  -- Super Admin without MFA (aal1) must NOT reopen
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph5admin@beu.et', 'aal', 'aal1')::text, true);
  BEGIN
    PERFORM public.reopen_accounting_period_server(v_yr, v_mo, 'No MFA attempt');
    RAISE EXCEPTION 'Expected MFA_REQUIRED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%MFA_REQUIRED%', format('Expected MFA_REQUIRED, got: %s', v_err);
  END;

  -- Super Admin with AAL2 reopens cleanly + audit logged
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph5admin@beu.et', 'aal', 'aal2')::text, true);
  PERFORM public.reopen_accounting_period_server(v_yr, v_mo, 'Approved post-close FX adjustment');
  SELECT count(*) INTO v_cnt FROM public.audit_log WHERE action = 'ACCOUNTING_PERIOD_REOPENED';
  ASSERT v_cnt >= 1, 'Reopening closed period did not record audit log';

  -- --------------------------------------------------------------------------
  -- 7. WEIGHT-BASED LANDED COST, PARTIAL GRN, WEIGHTED AVG COST, FX & LC
  -- --------------------------------------------------------------------------
  -- 10 Pumps @ $400 (100kg each = 1000kg) + 1 Weight-Ref Gen @ $6000 (1200kg) @ 100 ETB/USD
  -- Merchandise: Pumps = 400,000 ETB (1000kg), Gen = 600,000 ETB (1200kg). Total Weight = 2200kg.
  -- Overhead = 220,000 ETB => 100 ETB/kg => Pumps get 100,000 ETB (10,000/unit -> 50,000 ETB/pump), Gen gets 120,000 ETB (720,000 ETB/gen)!
  v_po_fx := public.create_purchase_order_v2_server(
    v_sup_id, 'USD', 100, 'Kaliti Main Hub', 'Weight-allocated Partial PO',
    jsonb_build_array(
      jsonb_build_object('productId', v_pump_id, 'quantity', 10, 'unitForeignCost', 400),
      jsonb_build_object('productId', v_gen_wt_id, 'quantity', 1, 'unitForeignCost', 6000)
    ),
    jsonb_build_array(
      jsonb_build_object('costType', 'freight', 'description', 'Air/Sea Freight', 'amountEtb', 120000),
      jsonb_build_object('costType', 'port_charges', 'description', 'Port Fees', 'amountEtb', 100000)
    ),
    'weight'
  );
  v_po_fx_id := (v_po_fx ->> 'id')::uuid;
  v_po_rpt := public.get_po_landed_cost_report_server(v_po_fx_id);
  ASSERT (v_po_rpt ->> 'allocation_method') = 'weight'
     AND ROUND((v_po_rpt -> 'lines' -> 0 ->> 'unit_landed_cost_etb')::numeric, 2) = 50000.00
     AND ROUND((v_po_rpt -> 'lines' -> 1 ->> 'unit_landed_cost_etb')::numeric, 2) = 720000.00,
    format('Weight-based landed cost allocation mismatch: %s', v_po_rpt::text);

  -- Partial GRN 1: receive 4 pumps first (existing stock of pumps before this GRN: 2 units @ 66,000)
  -- New weighted avg cost = ((2 * 66,000) + (4 * 50,000)) / 6 = 332,000 / 6 = 55,333.33 ETB
  v_grn_p1 := public.receive_purchase_order_partial_server(
    v_po_fx_id,
    jsonb_build_array(jsonb_build_object('productId', v_pump_id, 'quantity', 4)),
    CURRENT_DATE, 'Partial batch 1'
  );
  ASSERT (v_grn_p1 ->> 'status') = 'Partially Received', 'Expected Partially Received after first GRN';
  SELECT purchase_cost_etb INTO v_pump_weighted FROM public.products WHERE id = v_pump_id;
  ASSERT v_pump_weighted = 55333.33,
    format('Expected weighted average pump cost 55333.33, got %s', v_pump_weighted);

  -- Over-receipt attempt (> 6 remaining pumps) must fail
  BEGIN
    PERFORM public.receive_purchase_order_partial_server(
      v_po_fx_id,
      jsonb_build_array(jsonb_build_object('productId', v_pump_id, 'quantity', 7)),
      CURRENT_DATE, 'Over-receipt test'
    );
    RAISE EXCEPTION 'Expected OVER_RECEIPT_BLOCKED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%OVER_RECEIPT_BLOCKED%', format('Expected OVER_RECEIPT_BLOCKED, got: %s', v_err);
  END;

  -- Remaining GRN 2 -> completes PO
  v_grn_p2 := public.receive_purchase_order_partial_server(
    v_po_fx_id,
    jsonb_build_array(
      jsonb_build_object('productId', v_pump_id, 'quantity', 6),
      jsonb_build_object('productId', v_gen_wt_id, 'quantity', 1, 'serialNumbers', jsonb_build_array('PH5-GENWT-01'))
    ),
    CURRENT_DATE, 'Final partial receipt'
  );
  ASSERT (v_grn_p2 ->> 'status') = 'Received', 'Expected PO status Received after second GRN';

  -- FX settlement: pay $5,000 @ spot 110 (booked 100) => cash 550k, AP 500k => realized FX loss 50k (gain/loss = -50,000)
  v_fx_pay1 := public.record_import_payment_fx_server(v_po_fx_id, 5000, 110, 'Bank', 'Bank Transfer', 'FX-LOSS-1', CURRENT_DATE);
  ASSERT ROUND((v_fx_pay1 ->> 'realized_fx_gain_loss_etb')::numeric, 2) = -50000.00,
    format('Expected realized FX loss -50000.00, got %s', v_fx_pay1::text);

  -- FX gain settlement: pay $2,000 @ spot 95 (booked 100) => cash 190k, AP 200k => realized FX gain +10,000
  v_fx_pay2 := public.record_import_payment_fx_server(v_po_fx_id, 2000, 95, 'Bank', 'Bank Transfer', 'FX-GAIN-1', CURRENT_DATE);
  ASSERT ROUND((v_fx_pay2 ->> 'realized_fx_gain_loss_etb')::numeric, 2) = 10000.00,
    format('Expected realized FX gain +10000.00, got %s', v_fx_pay2::text);

  -- Unrealized FX report on remaining open USD payables @ spot 125
  v_unrealized := public.get_unrealized_fx_report_server(jsonb_build_object('USD', 125));
  ASSERT jsonb_array_length(v_unrealized -> 'rows') >= 2, 'Expected open USD POs in unrealized FX report';

  -- LC / Bank margin posting + expiry alert + closure release + zero cash/bank variance
  v_lc1 := public.upsert_letter_of_credit_server(
    'LC-DBE-' || substr(v_admin_uid::text, 1, 6), v_sup_id, 'Commercial Bank of Ethiopia',
    'USD', 10000, 100, 30, CURRENT_DATE, (CURRENT_DATE + 15), 'opened', v_po_fx_id, 'Test LC Margin', true, NULL
  );
  ASSERT ROUND((v_lc1 ->> 'margin_amount_etb')::numeric, 2) = 300000.00 AND (v_lc1 ->> 'margin_posted')::boolean = true,
    'LC margin deposit 300,000 ETB was not posted';

  v_lc_alerts := public.get_lc_expiry_alerts_server(30);
  ASSERT jsonb_array_length(v_lc_alerts) >= 1, 'Expected LC expiry alert within 30 days';

  -- Reconciliation check MUST still pass cleanly with FX + LC margin + partial GRNs
  v_recon := public.get_accounting_reconciliation_server();
  ASSERT (v_recon ->> 'is_reconciled')::boolean = true,
    format('Reconciliation failed after FX & LC margin transactions: %s', v_recon::text);

  -- Aging & Statements
  v_aging := public.get_ar_ap_aging_report_server(CURRENT_DATE);
  ASSERT (v_aging -> 'ar_totals' ->> 'total_due_etb')::numeric >= 150000, 'Expected >= 150,000 in AR aging';
  v_cust_stmt := public.get_customer_statement_server(v_cust_b, NULL, CURRENT_DATE);
  ASSERT (v_cust_stmt ->> 'open_balance_etb')::numeric = 150000, 'Expected Blue Nile statement balance 150,000';
  v_sup_stmt := public.get_supplier_statement_server(v_sup_id, NULL, CURRENT_DATE);
  ASSERT jsonb_array_length(v_sup_stmt -> 'transactions') >= 4, 'Expected POs & FX payments in supplier statement';

  -- --------------------------------------------------------------------------
  -- 8. PHASE 5 REVIEW EXTENDED SCENARIOS
  -- --------------------------------------------------------------------------
  -- 8a. Settle PO1 freight cost line (120,000) via Accrued Import Costs (2050)
  SELECT id INTO v_po1_freight_id
  FROM public.purchase_order_cost_lines
  WHERE purchase_order_id = v_po1_id AND cost_type = 'freight'
  LIMIT 1;
  SELECT id INTO v_po1_clearing_id
  FROM public.purchase_order_cost_lines
  WHERE purchase_order_id = v_po1_id AND cost_type = 'clearing'
  LIMIT 1;

  v_cost_pay := public.record_import_cost_payment_server(
    v_po1_freight_id, 120000, 0, 'Bank', 'Bank Transfer', 'FRT-PAID-1', CURRENT_DATE
  );
  ASSERT ROUND((v_cost_pay ->> 'cash_outflow_etb')::numeric, 2) = 120000.00,
    format('Expected cost line cash outflow 120,000.00, got %s', v_cost_pay::text);

  -- 8b. Partial USD payment on PO1 ($10,000 @ spot 128 vs booked 120) -> Realized FX Loss -80,000
  v_po1_fx_pay := public.record_import_payment_fx_server(
    v_po1_id, 10000, 128, 'Bank', 'Bank Transfer', 'PO1-FX-10K', CURRENT_DATE
  );
  ASSERT ROUND((v_po1_fx_pay ->> 'ap_settled_etb')::numeric, 2) = 1200000.00
     AND ROUND((v_po1_fx_pay ->> 'cash_paid_etb')::numeric, 2) = 1280000.00
     AND ROUND((v_po1_fx_pay ->> 'realized_fx_gain_loss_etb')::numeric, 2) = -80000.00,
    format('PO1 partial USD FX mismatch: %s', v_po1_fx_pay::text);

  -- 8c1. Unified Weighted-Average Extended Scenario:
  --      Base example leaves 2 units of v_gen_id @ 1,056,000.00 (total 2,112,000.00).
  --      PO2 @ FX 130 adds 2 units @ $9,000 + 164,000 overhead = 2,504,000.00 (1,252,000.00/unit).
  --      Expected weighted average = (2,112,000 + 2,504,000) / 4 = 1,154,000.00 ETB.
  SELECT purchase_cost_etb INTO v_gen_weighted FROM public.products WHERE id = v_gen_id;
  ASSERT v_gen_weighted = 1056000.00,
    format('Expected pre-PO2 Gen weighted cost 1,056,000.00, got %s', v_gen_weighted);

  v_po2 := public.create_purchase_order_v2_server(
    v_sup_id, 'USD', 130, 'Kaliti Main Hub', '2nd PO Weighted Avg & FX Test',
    jsonb_build_array(jsonb_build_object('productId', v_gen_id, 'quantity', 2, 'unitForeignCost', 9000)),
    jsonb_build_array(
      jsonb_build_object('costType', 'freight', 'description', 'PO2 Freight', 'amountEtb', 100000),
      jsonb_build_object('costType', 'duty', 'description', 'PO2 Customs Duty', 'amountEtb', 64000)
    ),
    'value'
  );
  v_po2_id := (v_po2 ->> 'id')::uuid;
  SELECT id INTO v_po2_freight_id
  FROM public.purchase_order_cost_lines
  WHERE purchase_order_id = v_po2_id AND cost_type = 'freight'
  LIMIT 1;

  v_po2_grn := public.receive_purchase_order_partial_server(
    v_po2_id,
    jsonb_build_array(jsonb_build_object('productId', v_gen_id, 'quantity', 2, 'serialNumbers', jsonb_build_array('PH5-GEN-05', 'PH5-GEN-06'))),
    CURRENT_DATE, 'PO2 Full Receipt'
  );
  ASSERT ROUND((v_po2_grn ->> 'merchandise_etb')::numeric, 2) = 2340000.00
     AND ROUND((v_po2_grn ->> 'overhead_etb')::numeric, 2) = 164000.00,
    format('PO2 GRN split mismatch: %s', v_po2_grn::text);

  SELECT purchase_cost_etb INTO v_gen_weighted FROM public.products WHERE id = v_gen_id;
  ASSERT v_gen_weighted = 1154000.00,
    format('Expected unified Gen weighted avg cost 1,154,000.00, got %s', v_gen_weighted);

  -- 8c2. Credit-Note Restock AFTER Average Cost Changed (1,056,000 -> 1,154,000):
  --      Restock on v_s1_id (PH5-GEN-01) MUST post original sale-line cost (1,056,000.00)
  --      to DR 1400 / CR 5000, recompute product weighted avg to (4*1,154,000 + 1,056,000)/5 = 1,134,400.00,
  --      mark serial 'returned', void warranty, and keep Inventory Valuation Report === GL 1400.
  v_cn_s1 := public.issue_credit_note(v_s1_id, 'Serial return after weighted-avg change', 'Bank', true);
  ASSERT ROUND((v_cn_s1 ->> 'restocked_cogs_etb')::numeric, 2) = 1056000.00,
    format('Expected credit note restock to use original sale cost 1,056,000.00, got %s', v_cn_s1 ->> 'restocked_cogs_etb');

  SELECT status INTO v_sn_status FROM public.serial_numbers WHERE serial_no = 'PH5-GEN-01';
  ASSERT v_sn_status = 'returned', format('Expected PH5-GEN-01 status returned, got %s', v_sn_status);
  SELECT status INTO v_w_status FROM public.warranties WHERE sale_id = v_s1_id LIMIT 1;
  ASSERT v_w_status = 'void', format('Expected void warranty on credited invoice, got %s', v_w_status);

  SELECT purchase_cost_etb INTO v_gen_weighted FROM public.products WHERE id = v_gen_id;
  ASSERT v_gen_weighted = 1134400.00,
    format('Expected post-restock Gen weighted avg cost 1,134,400.00, got %s', v_gen_weighted);

  v_inv_val := public.get_inventory_valuation_report_server(CURRENT_DATE);
  ASSERT (v_inv_val ->> 'has_variance')::boolean = false
     AND ABS((v_inv_val ->> 'variance_etb')::numeric) = 0.00,
    format('Inventory valuation report disagreed with GL 1400 after credit-note restock: %s', v_inv_val::text);

  -- 8d. Unrealized FX at period end (spot USD = 132) strictly on foreign supplier FOB open portion
  v_unrealized := public.get_unrealized_fx_report_server(jsonb_build_object('USD', 132));
  ASSERT EXISTS (
    SELECT 1 FROM jsonb_array_elements(v_unrealized -> 'rows') r
    WHERE (r ->> 'po_id')::uuid = v_po1_id
      AND ROUND((r ->> 'open_foreign')::numeric, 2) = 16000.00
      AND ROUND((r ->> 'booked_etb')::numeric, 2) = 1920000.00
      AND ROUND((r ->> 'spot_etb')::numeric, 2) = 2112000.00
      AND ROUND((r ->> 'unrealized_gain_loss_etb')::numeric, 2) = -192000.00
  ), format('PO1 unrealized FX row mismatch: %s', v_unrealized::text);
  ASSERT EXISTS (
    SELECT 1 FROM jsonb_array_elements(v_unrealized -> 'rows') r
    WHERE (r ->> 'po_id')::uuid = v_po2_id
      AND ROUND((r ->> 'open_foreign')::numeric, 2) = 18000.00
      AND ROUND((r ->> 'booked_etb')::numeric, 2) = 2340000.00
      AND ROUND((r ->> 'spot_etb')::numeric, 2) = 2376000.00
      AND ROUND((r ->> 'unrealized_gain_loss_etb')::numeric, 2) = -36000.00
  ), format('PO2 unrealized FX row mismatch: %s', v_unrealized::text);

  -- 8e. Discounted Sale: 1 Gen @ 1,500,000 w/ 10% discount => net 1,350,000 + 15% VAT 202,500 = 1,552,500
  v_s_disc_draft := public.save_sale_draft(
    'Invoice', v_cust_a,
    jsonb_build_array(jsonb_build_object(
      'productId', v_gen_id, 'quantity', 1, 'unitPriceEtb', 1500000,
      'serialNumbers', jsonb_build_array('PH5-GEN-05')
    )),
    true, 10, v_salesperson_uid, 'HQ', '10% Discounted Sale', false, NULL, NULL
  );
  v_s_disc_id := (v_s_disc_draft ->> 'id')::uuid;
  ASSERT ROUND((v_s_disc_draft ->> 'tax_amount_etb')::numeric, 2) = 202500.00
     AND ROUND((v_s_disc_draft ->> 'total_amount_etb')::numeric, 2) = 1552500.00,
    format('Discounted sale totals mismatch: %s', v_s_disc_draft::text);
  PERFORM public.finalize_invoice(v_s_disc_id, 552500, 'Bank', 'Bank Transfer', 'INV-DISC-1');

  -- 8f. VAT Rounding on non-round prices: 3 Pumps @ 1,234.57 => sub 3,703.71, VAT 555.56, total 4,259.27
  v_s_round_draft := public.save_sale_draft(
    'Invoice', v_cust_a,
    jsonb_build_array(jsonb_build_object('productId', v_pump_id, 'quantity', 3, 'unitPriceEtb', 1234.57)),
    true, 0, v_salesperson_uid, 'HQ', 'VAT rounding test', false, NULL, NULL
  );
  v_s_round_id := (v_s_round_draft ->> 'id')::uuid;
  ASSERT ROUND((v_s_round_draft ->> 'subtotal_etb')::numeric, 2) = 3703.71
     AND ROUND((v_s_round_draft ->> 'tax_amount_etb')::numeric, 2) = 555.56
     AND ROUND((v_s_round_draft ->> 'total_amount_etb')::numeric, 2) = 4259.27,
    format('Non-round VAT rounding mismatch: %s', v_s_round_draft::text);
  PERFORM public.finalize_invoice(v_s_round_id, 4259.27, 'Cash', 'Cash', 'INV-RND-1');

  -- 8g. Configurable VAT Input (1350): default OFF blocks VAT Input; enabled posts 1350 + stays reconciled
  SELECT vat_input_enabled INTO v_vat_in_enabled FROM public.settings ORDER BY created_at ASC LIMIT 1;
  ASSERT v_vat_in_enabled = false, 'settings.vat_input_enabled must default to false';

  BEGIN
    PERFORM public.create_expense_server(
      'Utilities', 'VAT input blocked when disabled', 10000, 'Bank Transfer', 'Bank', 'EXP-VAT-OFF', CURRENT_DATE, '6100', 1500
    );
    RAISE EXCEPTION 'Expected VAT_INPUT_DISABLED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%VAT_INPUT_DISABLED%', format('Expected VAT_INPUT_DISABLED, got: %s', v_err);
  END;

  PERFORM public.update_financial_settings_server(NULL, NULL, false, NULL, true);
  v_exp_vat := public.create_expense_server(
    'Utilities', 'Electricity w/ recoverable VAT', 10000, 'Bank Transfer', 'Bank', 'EXP-VAT-ON', CURRENT_DATE, '6100', 1500
  );
  PERFORM public.record_import_cost_payment_server(
    v_po1_clearing_id, 12000, 1800, 'Bank', 'Bank Transfer', 'CLR-VAT-1', CURRENT_DATE
  );

  v_recon := public.get_accounting_reconciliation_server();
  ASSERT (v_recon ->> 'is_reconciled')::boolean = true,
    format('Reconciliation failed after extended PO2/FX/Discount/VAT Input scenarios: %s', v_recon::text);

  v_inv_val := public.get_inventory_valuation_report_server(CURRENT_DATE);
  ASSERT (v_inv_val ->> 'has_variance')::boolean = false,
    format('Inventory valuation report flagged unexpected variance: %s', v_inv_val::text);

  -- 8h. Payment dated in a closed period MUST be rejected (sale, supplier FX, import cost line)
  PERFORM public.close_accounting_period_server(v_prev_yr, v_prev_mo, 'Lock prior month for payment test');

  BEGIN
    PERFORM public.record_sale_payment_server(v_s_disc_id, 100000, 'Bank', 'Bank Transfer', 'LOCKED-SALE-PAY', v_prev_date);
    RAISE EXCEPTION 'Expected PERIOD_LOCKED on closed-period sale payment';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%PERIOD_LOCKED%', format('Expected PERIOD_LOCKED on sale payment, got: %s', v_err);
  END;

  BEGIN
    PERFORM public.record_import_payment_fx_server(v_po1_id, 1000, 130, 'Bank', 'Bank Transfer', 'LOCKED-FX-PAY', v_prev_date);
    RAISE EXCEPTION 'Expected PERIOD_LOCKED on closed-period supplier FX payment';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%PERIOD_LOCKED%', format('Expected PERIOD_LOCKED on FX payment, got: %s', v_err);
  END;

  BEGIN
    PERFORM public.record_import_cost_payment_server(v_po2_freight_id, 50000, 0, 'Bank', 'Bank Transfer', 'LOCKED-COST-PAY', v_prev_date);
    RAISE EXCEPTION 'Expected PERIOD_LOCKED on closed-period import cost payment';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%PERIOD_LOCKED%', format('Expected PERIOD_LOCKED on cost line payment, got: %s', v_err);
  END;

  -- 8i. Block period close when Reconciliation Check has variances; allow super_admin MFA override (audited)
  v_je_var := public.post_manual_journal_entry_server(
    CURRENT_DATE, 'Simulated inventory GL discrepancy',
    jsonb_build_array(
      jsonb_build_object('accountCode', '1400', 'debitEtb', 1000, 'creditEtb', 0),
      jsonb_build_object('accountCode', '3000', 'debitEtb', 0, 'creditEtb', 1000)
    ),
    'manual_journal', true
  );
  v_inv_val := public.get_inventory_valuation_report_server(CURRENT_DATE);
  ASSERT (v_inv_val ->> 'has_variance')::boolean = true,
    format('Inventory valuation report must flag GL discrepancy: %s', v_inv_val::text);

  BEGIN
    PERFORM public.close_accounting_period_server(v_yr, v_mo, 'Should block on variance', false, '');
    RAISE EXCEPTION 'Expected RECONCILIATION_VARIANCE_BLOCKS_CLOSE';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%RECONCILIATION_VARIANCE_BLOCKS_CLOSE%',
      format('Expected RECONCILIATION_VARIANCE_BLOCKS_CLOSE, got: %s', v_err);
  END;

  -- Accountant cannot override variance
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_acc_uid::text, 'email', 'ph5acc@beu.et', 'aal', 'aal2')::text, true);
  BEGIN
    PERFORM public.close_accounting_period_server(v_yr, v_mo, 'Accountant override attempt', true, 'Accountant tried override');
    RAISE EXCEPTION 'Expected RECONCILIATION_VARIANCE_BLOCKS_CLOSE for accountant override';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%RECONCILIATION_VARIANCE_BLOCKS_CLOSE%',
      format('Expected RECONCILIATION_VARIANCE_BLOCKS_CLOSE for accountant, got: %s', v_err);
  END;

  -- Super Admin without MFA (aal1) must be blocked
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph5admin@beu.et', 'aal', 'aal1')::text, true);
  BEGIN
    PERFORM public.close_accounting_period_server(v_yr, v_mo, 'No MFA override', true, 'Missing MFA');
    RAISE EXCEPTION 'Expected MFA_REQUIRED on override without AAL2';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%MFA_REQUIRED%', format('Expected MFA_REQUIRED, got: %s', v_err);
  END;

  -- Super Admin WITH MFA (aal2) + override + reason succeeds and writes audit log
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph5admin@beu.et', 'aal', 'aal2')::text, true);
  PERFORM public.close_accounting_period_server(v_yr, v_mo, 'Variance override close', true, 'Approved temporary GL adjustment #42');
  SELECT count(*) INTO v_cnt FROM public.audit_log WHERE action = 'ACCOUNTING_PERIOD_CLOSE_OVERRIDE';
  ASSERT v_cnt >= 1, 'Period close override did not write ACCOUNTING_PERIOD_CLOSE_OVERRIDE audit entry';

  -- Reopen period & reverse test variance JE so Section 10 reconciliation & backup stay clean
  PERFORM public.reopen_accounting_period_server(v_yr, v_mo, 'Reverse test GL discrepancy after override test');
  PERFORM public.reverse_journal_entry_server((v_je_var ->> 'id')::uuid, 'Clear test discrepancy', CURRENT_DATE);
  v_recon := public.get_accounting_reconciliation_server();
  ASSERT (v_recon ->> 'is_reconciled')::boolean = true,
    format('Expected clean reconciliation after reversing discrepancy JE: %s', v_recon::text);

  -- 8j. Landed-Cost Remainder Rounding (Non-divisible by Value & Weight + Partial GRNs)
  v_rnd_p1_id := public.register_product_and_opening_stock(
    'Generator', 'Remainder Test Serialized Unit', 'BEU', 'RND-S1-' || substr(v_admin_uid::text, 1, 6),
    'Industrial Generators', 'Remainder test A', 50, 'Diesel', 'BEU',
    0, 5000, 1, true, 'Kaliti Main Hub', '', 0,
    ARRAY[]::text[], 12, 6, 250
  );
  PERFORM public.update_product_weight_server(v_rnd_p1_id, 7);

  v_rnd_p2_id := public.register_product_and_opening_stock(
    'Water Pump', 'Remainder Test Pump B', 'BEU', 'RND-P2-' || substr(v_admin_uid::text, 1, 6),
    'Water Pumps', 'Remainder test B', 0, 'Diesel', 'BEU',
    0, 5000, 1, false, 'Kaliti Main Hub', '', 0,
    ARRAY[]::text[], 12, 6, 100
  );
  PERFORM public.update_product_weight_server(v_rnd_p2_id, 11);

  v_rnd_p3_id := public.register_product_and_opening_stock(
    'Water Pump', 'Remainder Test Pump C', 'BEU', 'RND-P3-' || substr(v_admin_uid::text, 1, 6),
    'Water Pumps', 'Remainder test C', 0, 'Diesel', 'BEU',
    0, 5000, 1, false, 'Kaliti Main Hub', '', 0,
    ARRAY[]::text[], 12, 6, 100
  );
  PERFORM public.update_product_weight_server(v_rnd_p3_id, 13);

  -- 8j-1: Value allocation with non-divisible overhead (100.00 across 3 equal 1,000.00 FOB lines => 33.33 + 33.33 + 33.34 = 100.00)
  v_po_rnd_val := public.create_purchase_order_v2_server(
    v_sup_id, 'USD', 100, 'Kaliti Main Hub', 'Ugly Value Remainder PO',
    jsonb_build_array(
      jsonb_build_object('productId', v_rnd_p1_id, 'quantity', 3, 'unitForeignCost', 3.3333),
      jsonb_build_object('productId', v_rnd_p2_id, 'quantity', 2, 'unitForeignCost', 5),
      jsonb_build_object('productId', v_rnd_p3_id, 'quantity', 2, 'unitForeignCost', 5)
    ),
    jsonb_build_array(
      jsonb_build_object('costType', 'freight', 'description', 'Non-divisible Value Overhead', 'amountEtb', 100.00)
    ),
    'value'
  );
  v_po_rnd_val_id := (v_po_rnd_val ->> 'id')::uuid;

  SELECT COALESCE(SUM(allocated_overhead_etb), 0), COALESCE(SUM(line_landed_total_etb), 0)
  INTO v_sum_alloc, v_sum_landed
  FROM public.purchase_order_lines
  WHERE purchase_order_id = v_po_rnd_val_id;

  ASSERT v_sum_alloc = 100.00
     AND v_sum_landed = ROUND((v_po_rnd_val ->> 'total_landed_cost_etb')::numeric, 2),
    format('Value remainder rule failed: allocated=%s, lines=%s, total=%s', v_sum_alloc, v_sum_landed, v_po_rnd_val ->> 'total_landed_cost_etb');

  -- Receive in 2 partial GRNs and assert receipt totals + serial unit costs equal exact PO landed cost
  PERFORM public.receive_purchase_order_partial_server(
    v_po_rnd_val_id,
    jsonb_build_array(
      jsonb_build_object('productId', v_rnd_p1_id, 'quantity', 1, 'serialNumbers', jsonb_build_array('RND-VAL-S1')),
      jsonb_build_object('productId', v_rnd_p2_id, 'quantity', 1)
    ),
    CURRENT_DATE, 'Ugly Value Partial GRN 1'
  );
  PERFORM public.receive_purchase_order_partial_server(
    v_po_rnd_val_id,
    jsonb_build_array(
      jsonb_build_object('productId', v_rnd_p1_id, 'quantity', 2, 'serialNumbers', jsonb_build_array('RND-VAL-S2', 'RND-VAL-S3')),
      jsonb_build_object('productId', v_rnd_p2_id, 'quantity', 1),
      jsonb_build_object('productId', v_rnd_p3_id, 'quantity', 2)
    ),
    CURRENT_DATE, 'Ugly Value Partial GRN 2'
  );

  SELECT COALESCE(SUM(subtotal_landed_etb), 0), COALESCE(SUM(merchandise_etb), 0), COALESCE(SUM(overhead_etb), 0)
  INTO v_sum_rec_landed, v_sum_rec_merch, v_sum_rec_over
  FROM public.purchase_order_receipts
  WHERE purchase_order_id = v_po_rnd_val_id;

  ASSERT v_sum_rec_landed = ROUND((v_po_rnd_val ->> 'total_landed_cost_etb')::numeric, 2)
     AND v_sum_rec_merch = ROUND((v_po_rnd_val ->> 'subtotal_etb')::numeric, 2)
     AND v_sum_rec_over = 100.00,
    format('Value partial GRNs failed exact total match: landed=%s, merch=%s, overhead=%s, po=%s',
      v_sum_rec_landed, v_sum_rec_merch, v_sum_rec_over, v_po_rnd_val::text);

  SELECT COALESCE(SUM(purchase_cost_etb), 0) INTO v_sum_serial_cost
  FROM public.serial_numbers
  WHERE supplier_po_id = v_po_rnd_val_id;
  SELECT line_landed_total_etb INTO v_sum_landed
  FROM public.purchase_order_lines
  WHERE purchase_order_id = v_po_rnd_val_id AND product_id = v_rnd_p1_id;
  ASSERT v_sum_serial_cost = v_sum_landed,
    format('Serialized unit remainder mismatch: serial sum=%s vs line landed=%s', v_sum_serial_cost, v_sum_landed);

  -- 8j-2: Weight allocation with prime weights (21kg + 22kg + 26kg = 69kg), 1,000.00 overhead & 2 partial GRNs
  v_po_rnd_wt := public.create_purchase_order_v2_server(
    v_sup_id, 'USD', 100, 'Kaliti Main Hub', 'Ugly Weight Remainder PO',
    jsonb_build_array(
      jsonb_build_object('productId', v_rnd_p1_id, 'quantity', 3, 'unitForeignCost', 10),
      jsonb_build_object('productId', v_rnd_p2_id, 'quantity', 2, 'unitForeignCost', 15),
      jsonb_build_object('productId', v_rnd_p3_id, 'quantity', 2, 'unitForeignCost', 20)
    ),
    jsonb_build_array(
      jsonb_build_object('costType', 'clearing', 'description', 'Non-divisible Weight Overhead', 'amountEtb', 1000.00)
    ),
    'weight'
  );
  v_po_rnd_wt_id := (v_po_rnd_wt ->> 'id')::uuid;

  SELECT COALESCE(SUM(allocated_overhead_etb), 0), COALESCE(SUM(line_landed_total_etb), 0)
  INTO v_sum_alloc, v_sum_landed
  FROM public.purchase_order_lines
  WHERE purchase_order_id = v_po_rnd_wt_id;

  ASSERT v_sum_alloc = 1000.00 AND v_sum_landed = 11000.00,
    format('Weight remainder rule failed: allocated=%s, lines=%s', v_sum_alloc, v_sum_landed);

  PERFORM public.receive_purchase_order_partial_server(
    v_po_rnd_wt_id,
    jsonb_build_array(
      jsonb_build_object('productId', v_rnd_p1_id, 'quantity', 1, 'serialNumbers', jsonb_build_array('RND-WT-S1')),
      jsonb_build_object('productId', v_rnd_p2_id, 'quantity', 1),
      jsonb_build_object('productId', v_rnd_p3_id, 'quantity', 1)
    ),
    CURRENT_DATE, 'Ugly Weight Partial GRN 1'
  );
  PERFORM public.receive_purchase_order_partial_server(
    v_po_rnd_wt_id,
    jsonb_build_array(
      jsonb_build_object('productId', v_rnd_p1_id, 'quantity', 2, 'serialNumbers', jsonb_build_array('RND-WT-S2', 'RND-WT-S3')),
      jsonb_build_object('productId', v_rnd_p2_id, 'quantity', 1),
      jsonb_build_object('productId', v_rnd_p3_id, 'quantity', 1)
    ),
    CURRENT_DATE, 'Ugly Weight Partial GRN 2'
  );

  SELECT COALESCE(SUM(subtotal_landed_etb), 0), COALESCE(SUM(merchandise_etb), 0), COALESCE(SUM(overhead_etb), 0)
  INTO v_sum_rec_landed, v_sum_rec_merch, v_sum_rec_over
  FROM public.purchase_order_receipts
  WHERE purchase_order_id = v_po_rnd_wt_id;

  ASSERT v_sum_rec_landed = 11000.00 AND v_sum_rec_merch = 10000.00 AND v_sum_rec_over = 1000.00,
    format('Weight partial GRNs failed exact total match: landed=%s, merch=%s, overhead=%s', v_sum_rec_landed, v_sum_rec_merch, v_sum_rec_over);

  v_recon := public.get_accounting_reconciliation_server();
  ASSERT (v_recon ->> 'is_reconciled')::boolean = true,
    format('Reconciliation failed after ugly remainder partial GRNs: %s', v_recon::text);
  v_inv_val := public.get_inventory_valuation_report_server(CURRENT_DATE);
  ASSERT (v_inv_val ->> 'has_variance')::boolean = false,
    format('Inventory valuation variance detected after ugly remainder partial GRNs: %s', v_inv_val::text);

  -- --------------------------------------------------------------------------
  -- 9. STRICT COST, MARGIN & VALUATION ISOLATION ACROSS ALL 4 NON-FINANCE ROLES
  --    (salesperson, sales_manager, warehouse_manager, warehouse_employee)
  -- --------------------------------------------------------------------------
  FOR v_role_rec IN
    SELECT * FROM (VALUES
      (v_salesperson_uid, 'ph5sales@beu.et', 'salesperson'),
      (v_sales_mgr_uid, 'ph5sm@beu.et', 'sales_manager'),
      (v_wh_mgr_uid, 'ph5wm@beu.et', 'warehouse_manager'),
      (v_wh_emp_uid, 'ph5wh@beu.et', 'warehouse_employee')
    ) AS r(uid, email, role_name)
  LOOP
    PERFORM set_config('request.jwt.claims', json_build_object('sub', v_role_rec.uid::text, 'email', v_role_rec.email, 'aal', 'aal1')::text, true);

    SELECT count(*) INTO v_cnt FROM public.products_privileged;
    ASSERT v_cnt = 0, format('%s must see 0 rows in products_privileged', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.products_catalog_privileged;
    ASSERT v_cnt = 0, format('%s must see 0 rows in products_catalog_privileged', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.serial_numbers_privileged;
    ASSERT v_cnt = 0, format('%s must see 0 rows in serial_numbers_privileged', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.suppliers_privileged;
    ASSERT v_cnt = 0, format('%s must see 0 rows in suppliers_privileged', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.purchase_orders_privileged;
    ASSERT v_cnt = 0, format('%s must see 0 rows in purchase_orders_privileged', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.sale_lines_privileged;
    ASSERT v_cnt = 0, format('%s must see 0 rows in sale_lines_privileged', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.expenses_privileged;
    ASSERT v_cnt = 0, format('%s must see 0 rows in expenses_privileged', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.chart_of_accounts;
    ASSERT v_cnt = 0, format('%s must see 0 rows in chart_of_accounts', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.accounting_periods;
    ASSERT v_cnt = 0, format('%s must see 0 rows in accounting_periods', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.letters_of_credit;
    ASSERT v_cnt = 0, format('%s must see 0 rows in letters_of_credit', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.purchase_orders;
    ASSERT v_cnt = 0, format('%s must see 0 rows in purchase_orders', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.purchase_order_lines;
    ASSERT v_cnt = 0, format('%s must see 0 rows in purchase_order_lines', v_role_rec.role_name);
    SELECT count(*) INTO v_cnt FROM public.purchase_order_cost_lines;
    ASSERT v_cnt = 0, format('%s must see 0 rows in purchase_order_cost_lines', v_role_rec.role_name);

    -- Direct SELECT on purchase_cost_etb column in public.products must fail with 42501
    BEGIN
      EXECUTE 'SELECT purchase_cost_etb FROM public.products LIMIT 1';
      RAISE EXCEPTION '% must be denied purchase_cost_etb column grant', v_role_rec.role_name;
    EXCEPTION WHEN insufficient_privilege THEN
      NULL;
    END;

    -- QR/serial lookup must scrub purchase_cost_etb, claim_cost_etb, parts_cost_etb, labor_cost_etb
    v_lookup := public.lookup_serial_by_code_server('PH5-GEN-02');
    ASSERT (v_lookup -> 'serial' ->> 'purchase_cost_etb') IS NULL,
      format('%s saw purchase_cost_etb in lookup_serial_by_code_server', v_role_rec.role_name);

    BEGIN
      PERFORM public.list_journal_entries_server(NULL, NULL, NULL, NULL, 10);
      RAISE EXCEPTION '% must be denied list_journal_entries_server', v_role_rec.role_name;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
      ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%';
    END;

    BEGIN
      PERFORM public.get_profit_and_loss_report_server(NULL, CURRENT_DATE);
      RAISE EXCEPTION '% must be denied P&L report', v_role_rec.role_name;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
      ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%';
    END;

    BEGIN
      PERFORM public.get_trial_balance_report_server(CURRENT_DATE, NULL);
      RAISE EXCEPTION '% must be denied trial balance', v_role_rec.role_name;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
      ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%';
    END;

    BEGIN
      PERFORM public.get_accounting_reconciliation_server();
      RAISE EXCEPTION '% must be denied accounting reconciliation', v_role_rec.role_name;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
      ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%';
    END;

    BEGIN
      PERFORM public.get_inventory_valuation_report_server(CURRENT_DATE);
      RAISE EXCEPTION '% must be denied inventory valuation report', v_role_rec.role_name;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
      ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%';
    END;

    BEGIN
      PERFORM public.list_letters_of_credit_server();
      RAISE EXCEPTION '% must be denied LCs', v_role_rec.role_name;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
      ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%';
    END;

    BEGIN
      PERFORM public.get_supplier_statement_server(v_sup_id, NULL, CURRENT_DATE);
      RAISE EXCEPTION '% must be denied supplier statement', v_role_rec.role_name;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
      ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%';
    END;

    BEGIN
      PERFORM public.get_po_landed_cost_report_server(v_po1_id);
      RAISE EXCEPTION '% must be denied PO landed cost report', v_role_rec.role_name;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
      ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%';
    END;

    BEGIN
      PERFORM public.record_import_cost_payment_server(v_po2_freight_id, 1000, 0, 'Bank', 'Bank Transfer', 'ROLE-TEST', CURRENT_DATE);
      RAISE EXCEPTION '% must be denied import cost payment', v_role_rec.role_name;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
      ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%';
    END;
  END LOOP;

  -- Verify sales_manager cannot see supplier PO payments and salesperson/sales_manager see 0 rows in operational PO public views
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_sales_mgr_uid::text, 'email', 'ph5sm@beu.et', 'aal', 'aal1')::text, true);
  SELECT count(*) INTO v_cnt FROM public.payments WHERE purchase_order_id IS NOT NULL;
  ASSERT v_cnt = 0, 'sales_manager must see 0 supplier PO payments';
  SELECT count(*) INTO v_cnt FROM public.purchase_orders_public;
  ASSERT v_cnt = 0, 'sales_manager must see 0 rows in purchase_orders_public';

  -- Verify warehouse_manager sees zero-cost operational purchase_orders_public for receiving
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_wh_mgr_uid::text, 'email', 'ph5wm@beu.et', 'aal', 'aal1')::text, true);
  SELECT count(*) INTO v_cnt FROM public.purchase_orders_public;
  ASSERT v_cnt >= 1, 'warehouse_manager must see operational rows in purchase_orders_public';

  -- --------------------------------------------------------------------------
  -- 9b. DISABLE LEGACY OFFLINE / FIRESTORE MODES POLICY
  -- --------------------------------------------------------------------------
  v_boot := public.get_workspace_boot_status();
  ASSERT (v_boot ->> 'disable_legacy_offline_modes')::boolean = false,
    format('Expected default disable_legacy_offline_modes = false, got %s', v_boot::text);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_acc_uid::text, 'email', 'ph5acc@beu.et', 'aal', 'aal2')::text, true);
  BEGIN
    PERFORM public.update_financial_settings_server(NULL, NULL, false, NULL, NULL, true);
    RAISE EXCEPTION 'Accountant must be denied locking legacy offline modes';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%';
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph5admin@beu.et', 'aal', 'aal2')::text, true);
  PERFORM public.update_financial_settings_server(NULL, NULL, false, NULL, NULL, true);
  v_boot := public.get_workspace_boot_status();
  ASSERT (v_boot ->> 'disable_legacy_offline_modes')::boolean = true,
    format('Expected disable_legacy_offline_modes = true after super_admin update, got %s', v_boot::text);
  SELECT count(*) INTO v_cnt FROM public.audit_log WHERE action = 'LEGACY_MODES_LOCK_UPDATED';
  ASSERT v_cnt >= 1, 'Expected LEGACY_MODES_LOCK_UPDATED audit log entry';

  -- --------------------------------------------------------------------------
  -- 10. BACKUP EXPORT, DRY-RUN RESTORE, SAFE CLEANUP PROTECTION & AUDIT CHAIN
  -- --------------------------------------------------------------------------
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph5admin@beu.et', 'aal', 'aal2')::text, true);

  v_backup := public.export_full_erp_backup_payload();
  ASSERT (v_backup -> 'counts' ->> 'chart_of_accounts')::integer >= 19
     AND (v_backup -> 'counts' ->> 'purchase_order_cost_lines')::integer >= 5
     AND (v_backup -> 'counts' ->> 'purchase_order_receipts')::integer >= 3
     AND (v_backup -> 'counts' ->> 'letters_of_credit')::integer >= 1,
    'Backup export missing Phase 5 counts';
  ASSERT (v_backup -> 'totals_etb' ->> 'journal_debit_total_etb')::numeric
       = (v_backup -> 'totals_etb' ->> 'journal_credit_total_etb')::numeric,
    'Backup export journal debit and credit totals disagree';

  v_restore_dry := public.restore_erp_backup_payload(v_backup, true, false);
  ASSERT (v_restore_dry ->> 'mode') = 'dry_run'
     AND (v_restore_dry -> 'processed' ->> 'chart_of_accounts')::integer >= 19
     AND (v_restore_dry -> 'processed' ->> 'purchase_order_cost_lines')::integer >= 5
     AND (v_restore_dry -> 'processed' ->> 'purchase_order_receipts')::integer >= 3
     AND (v_restore_dry -> 'processed' ->> 'letters_of_credit')::integer >= 1,
    'Dry-run restore missing Phase 5 processed table counts';

  v_cleanup_prev := public.preview_safe_cleanup();
  ASSERT (v_cleanup_prev -> 'protected_tables') ? 'chart_of_accounts'
     AND (v_cleanup_prev -> 'protected_tables') ? 'accounting_periods'
     AND (v_cleanup_prev -> 'protected_tables') ? 'purchase_order_cost_lines'
     AND (v_cleanup_prev -> 'protected_tables') ? 'purchase_order_receipts'
     AND (v_cleanup_prev -> 'protected_tables') ? 'letters_of_credit'
     AND (v_cleanup_prev -> 'protected_tables') ? 'journal_entries',
    'Safe cleanup must protect all Phase 5 accounting tables';

  PERFORM 1 FROM public.verify_audit_chain() WHERE is_valid = true;
  ASSERT FOUND, 'Audit hash chain verification failed after Phase 5 operations';
END;
$$;

ROLLBACK;
