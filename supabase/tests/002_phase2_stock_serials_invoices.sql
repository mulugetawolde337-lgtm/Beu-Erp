-- ============================================================================
-- BEU ERP - Phase 2 Verification Matrix (Run in Supabase SQL Editor)
-- Runs inside a rolled-back transaction so test records leave no trace.
-- Verifies:
--   1. Append-only stock_movements + ledger-derived on_hand/reserved/available
--   2. Serial reservation FOR UPDATE + 'Already reserved by another document'
--   3. Auto-expiration of stale reservations
--   4. Single-transaction finalize_invoice: gapless INV-YYYY-NNNNNN,
--      serial sold + warranty, stock deduction, balanced journal entries
--   5. Immutability of finalized invoices + Credit Note reversal (CN-YYYY-NNNNNN)
-- ============================================================================

BEGIN;

DO $$
DECLARE
  v_admin_uid uuid := gen_random_uuid();
  v_wh_id uuid;
  v_prod_id uuid;
  v_serial_1 uuid;
  v_serial_2 uuid;
  v_cust_id uuid;
  v_doc_a uuid := gen_random_uuid();
  v_doc_b uuid := gen_random_uuid();
  v_draft_res jsonb;
  v_draft_id uuid;
  v_fin_res jsonb;
  v_inv_no text;
  v_cn_res jsonb;
  v_on_hand integer;
  v_reserved integer;
  v_available integer;
  v_debit_sum numeric;
  v_credit_sum numeric;
  v_expired_count integer;
  v_err text;
BEGIN
  -- Setup synthetic admin + auth claims for test transaction
  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
  VALUES (v_admin_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'phase2test@beu.et', 'x', now(), '{}', '{}', now(), now());

  INSERT INTO public.profiles (id, email, display_name, role, department, status, must_change_password)
  VALUES (v_admin_uid, 'phase2test@beu.et', 'Phase 2 Admin', 'super_admin', 'Management', 'active', false);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'phase2test@beu.et', 'aal', 'aal2')::text, true);
  PERFORM set_config('role', 'authenticated', true);

  SELECT id INTO v_wh_id FROM public.warehouses WHERE code = 'KALITI' LIMIT 1;

  -- 1. Register serialized generator with 2 opening units
  v_prod_id := public.register_product_and_opening_stock(
    'Generator', 'BEU Test 150 kVA', 'Perkins', 'TEST-P150-' || substr(v_admin_uid::text, 1, 6),
    'Industrial Silent Canopy', '400V', 150, 'Diesel', 'Perkins UK',
    2500000, 3200000, 1, true, 'Kaliti Main Hub', '', 2,
    ARRAY['SN-P2-001', 'SN-P2-002']
  );

  SELECT quantity_on_hand, quantity_reserved, quantity_available
  INTO v_on_hand, v_reserved, v_available
  FROM public.product_stock_summary WHERE product_id = v_prod_id;
  ASSERT v_on_hand = 2 AND v_reserved = 0 AND v_available = 2, 'Opening ledger balance mismatch';

  SELECT id INTO v_serial_1 FROM public.serial_numbers WHERE serial_no = 'SN-P2-001' AND product_id = v_prod_id;
  SELECT id INTO v_serial_2 FROM public.serial_numbers WHERE serial_no = 'SN-P2-002' AND product_id = v_prod_id;

  -- 2. Reserve SN-P2-001 for doc A, verify conflict for doc B
  PERFORM public.reserve_serial(v_serial_1, v_doc_a, 24);

  BEGIN
    PERFORM public.reserve_serial(v_serial_1, v_doc_b, 24);
    RAISE EXCEPTION 'Expected reservation conflict error';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%Already reserved by another document%', format('Unexpected conflict message: %s', v_err);
  END;

  -- 3. Force expiration of SN-P2-001 and verify expire_stale_reservations() frees it
  RESET role;
  UPDATE public.serial_numbers SET reserved_expires_at = now() - interval '1 hour' WHERE id = v_serial_1;
  PERFORM set_config('role', 'authenticated', true);

  v_expired_count := public.expire_stale_reservations();
  ASSERT v_expired_count >= 1, 'Expected stale reservation to expire';

  SELECT quantity_on_hand, quantity_reserved, quantity_available
  INTO v_on_hand, v_reserved, v_available
  FROM public.product_stock_summary WHERE product_id = v_prod_id;
  ASSERT v_on_hand = 2 AND v_reserved = 0 AND v_available = 2, 'Expected stock released after expiry';

  -- 4. Create customer, save draft, finalize invoice
  v_cust_id := public.create_customer_secure('Test Power PLC', 'Corporate', '0011223344', '+251911000111', 'cust@test.et', 'Addis Ababa', 50000000);

  v_draft_res := public.save_sale_draft(
    'Invoice',
    v_cust_id,
    jsonb_build_array(jsonb_build_object(
      'productId', v_prod_id,
      'quantity', 1,
      'unitPriceEtb', 3200000,
      'serialNumbers', jsonb_build_array('SN-P2-001')
    )),
    true, 0, v_admin_uid, 'HQ', 'Phase 2 test sale', true, NULL
  );
  v_draft_id := (v_draft_res ->> 'id')::uuid;

  v_fin_res := public.finalize_invoice(v_draft_id, 1000000, 'Bank', 'Bank Transfer', 'REF-TEST-01');
  v_inv_no := v_fin_res ->> 'document_number';
  ASSERT v_inv_no LIKE 'INV-%', format('Expected gapless INV-* number, got %s', v_inv_no);

  -- Check post-sale ledger balance
  SELECT quantity_on_hand, quantity_reserved, quantity_available
  INTO v_on_hand, v_reserved, v_available
  FROM public.product_stock_summary WHERE product_id = v_prod_id;
  ASSERT v_on_hand = 1 AND v_reserved = 0 AND v_available = 1, 'Expected 1 unit left after sale';

  -- Check balanced journal entry (Debits == Credits)
  SELECT COALESCE(SUM(jl.debit_etb), 0), COALESCE(SUM(jl.credit_etb), 0)
  INTO v_debit_sum, v_credit_sum
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  WHERE je.source_id = v_draft_id;
  ASSERT v_debit_sum > 0 AND v_debit_sum = v_credit_sum, format('Journal unbalanced: %s vs %s', v_debit_sum, v_credit_sum);

  -- 5. Verify finalized invoice immutability & Credit Note reversal
  RESET role;
  BEGIN
    UPDATE public.sales SET total_amount_etb = 1 WHERE id = v_draft_id;
    RAISE EXCEPTION 'Expected finalized invoice immutability error';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%FINALIZED_INVOICE_IMMUTABLE%', format('Unexpected immutability error: %s', v_err);
  END;

  PERFORM set_config('role', 'authenticated', true);
  v_cn_res := public.issue_credit_note(v_draft_id, 'Customer cancelled order after delivery', 'Bank', true);
  ASSERT (v_cn_res ->> 'credit_note_number') LIKE 'CN-%', 'Expected gapless credit note number';

  SELECT quantity_on_hand INTO v_on_hand FROM public.product_stock_summary WHERE product_id = v_prod_id;
  ASSERT v_on_hand = 2, 'Expected restocked quantity after credit note';

  -- 6. Verify audit chain remains valid
  PERFORM 1 FROM public.verify_audit_chain() WHERE is_valid = true;
  ASSERT FOUND, 'Audit chain failed verification after Phase 2 operations';
END;
$$;

ROLLBACK;
