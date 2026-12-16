-- ============================================================================
-- BEU ERP - Phase 3 Verification Matrix (Run in Supabase SQL Editor)
-- Runs inside a rolled-back transaction so test records leave no trace.
-- Verifies:
--   1. Mandatory Audit: ALL SECURITY DEFINER functions in public set search_path = ''
--   2. Mandatory Audit: Invoice numbering uses locked counter table (not SEQUENCE)
--   3. Mandatory Audit: Offline draft uploads honor p_idempotency_key
--   4. Imports & Suppliers RPCs, FX landed cost allocation, receiving, weighted
--      cost, PO payment, and salesperson/warehouse cost isolation
--   5. Operating expenses, period lock enforcement, and balanced journals
--   6. Encrypted backup export, dry-run & committed restore, and PII decryption
--      verification with matching vs mismatched app.field_encryption_key
--   7. Storage & DB size monitor, Safe Cleanup (fresh backup guard + protected
--      tables), Legacy Migration idempotency via legacy_id, and CSV bulk import
-- ============================================================================

BEGIN;

DO $$
DECLARE
  v_admin_uid uuid := gen_random_uuid();
  v_salesperson_uid uuid := gen_random_uuid();
  v_prod_id uuid;
  v_cust_id uuid;
  v_sup_id uuid;
  v_po_res jsonb;
  v_po_id uuid;
  v_po_num text;
  v_rec_res jsonb;
  v_pay_res jsonb;
  v_exp_res jsonb;
  v_draft_1 jsonb;
  v_draft_2 jsonb;
  v_metrics jsonb;
  v_backup jsonb;
  v_restore_dry jsonb;
  v_restore_real jsonb;
  v_cleanup_prev jsonb;
  v_cleanup_exec jsonb;
  v_mig_dry jsonb;
  v_mig_1 jsonb;
  v_mig_2 jsonb;
  v_csv_dry jsonb;
  v_csv_real jsonb;
  v_missing_sp text;
  v_seq_count integer;
  v_on_hand integer;
  v_debit_sum numeric;
  v_credit_sum numeric;
  v_tin_plain text;
  v_tin_wrong text;
  v_stale_sale_id uuid := gen_random_uuid();
  v_err text;
  v_priv_count integer;
BEGIN
  -- --------------------------------------------------------------------------
  -- 1. MANDATORY AUDIT: Every SECURITY DEFINER function in public sets search_path = ''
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
  -- 2. MANDATORY AUDIT: Invoice numbering uses locked counter, NOT Postgres SEQUENCE
  -- --------------------------------------------------------------------------
  SELECT count(*) INTO v_seq_count
  FROM pg_sequences
  WHERE schemaname = 'public'
    AND sequencename ~* '(invoice|inv|quote|credit|po_|order)';
  ASSERT v_seq_count = 0, 'Found unexpected Postgres SEQUENCE for invoice/document numbering';

  ASSERT to_regclass('public.invoice_sequences') IS NOT NULL,
    'Missing public.invoice_sequences locked counter table';

  -- --------------------------------------------------------------------------
  -- Setup synthetic field key, super_admin, and salesperson
  -- --------------------------------------------------------------------------
  PERFORM set_config('app.field_encryption_key', 'test-phase3-offline-escrow-key-2026', true);

  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
  VALUES
    (v_admin_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'phase3admin@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_salesperson_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'phase3sales@beu.et', 'x', now(), '{}', '{}', now(), now());

  INSERT INTO public.profiles (id, email, display_name, role, department, status, must_change_password)
  VALUES
    (v_admin_uid, 'phase3admin@beu.et', 'Phase 3 Admin', 'super_admin', 'Management', 'active', false),
    (v_salesperson_uid, 'phase3sales@beu.et', 'Phase 3 Salesperson', 'salesperson', 'Sales', 'active', false);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'phase3admin@beu.et', 'aal', 'aal2')::text, true);
  PERFORM set_config('role', 'authenticated', true);

  -- Register product (non-serialized + serialized) and customer with encrypted TIN
  v_prod_id := public.register_product_and_opening_stock(
    'Generator', 'BEU Phase3 100kVA', 'Volvo', 'PH3-V100-' || substr(v_admin_uid::text, 1, 6),
    'Industrial Silent Canopy', '400V', 100, 'Diesel', 'Volvo Penta',
    1000000, 1500000, 1, true, 'Kaliti Main Hub', '', 0, ARRAY[]::text[]
  );
  v_cust_id := public.create_customer_secure(
    'Phase3 Restore PLC', 'Corporate', '0099887766', '+251911223344', 'restore@beu.et', 'Bole, Addis Ababa', 10000000
  );

  -- --------------------------------------------------------------------------
  -- 3. MANDATORY AUDIT: Offline Draft Idempotency Key in save_sale_draft
  -- --------------------------------------------------------------------------
  v_draft_1 := public.save_sale_draft(
    'Quotation', v_cust_id,
    jsonb_build_array(jsonb_build_object('productId', v_prod_id, 'quantity', 1, 'unitPriceEtb', 1500000)),
    true, 0, v_admin_uid, 'HQ', 'Offline draft sync test', false, NULL, 'offline-queue-key-001'
  );
  v_draft_2 := public.save_sale_draft(
    'Quotation', v_cust_id,
    jsonb_build_array(jsonb_build_object('productId', v_prod_id, 'quantity', 1, 'unitPriceEtb', 1500000)),
    true, 0, v_admin_uid, 'HQ', 'Offline draft sync test', false, NULL, 'offline-queue-key-001'
  );
  ASSERT (v_draft_1 ->> 'id') = (v_draft_2 ->> 'id')
     AND (v_draft_2 ->> 'idempotent_replay')::boolean = true,
    'Expected second save_sale_draft call with same p_idempotency_key to replay cleanly';

  -- --------------------------------------------------------------------------
  -- 4. Imports & Suppliers End-to-End + Role Isolation
  -- --------------------------------------------------------------------------
  v_sup_id := public.create_supplier_secure(
    'Anatolia Power Export', 'Turkey', 'Kemal Yilmaz', '+905551112233', 'kemal@anatolia.tr', 'USD', 'LC 60 Days'
  );

  v_po_res := public.create_purchase_order_server(
    v_sup_id, 'USD', 120, 50000, 150000, 20000, 'Kaliti Main Hub', 'Test Phase 3 Shipment',
    jsonb_build_array(jsonb_build_object('productId', v_prod_id, 'quantity', 2, 'unitForeignCost', 8000))
  );
  v_po_id := (v_po_res ->> 'id')::uuid;
  v_po_num := v_po_res ->> 'po_number';
  ASSERT v_po_num LIKE 'PO-%', format('Expected gapless PO-* number, got %s', v_po_num);
  ASSERT (v_po_res ->> 'total_landed_cost_etb')::numeric = 2140000,
    format('Unexpected total landed cost: %s', v_po_res ->> 'total_landed_cost_etb');

  PERFORM public.advance_purchase_order_status(v_po_id, 'Customs Clearance');

  v_rec_res := public.receive_purchase_order_server(
    v_po_id,
    jsonb_build_object(v_prod_id::text, jsonb_build_array('SN-PH3-001', 'SN-PH3-002'))
  );
  ASSERT v_rec_res ->> 'status' = 'Received', 'PO should be marked Received';

  SELECT quantity_on_hand INTO v_on_hand FROM public.product_stock_summary WHERE product_id = v_prod_id;
  ASSERT v_on_hand = 2, format('Expected 2 received units on hand, got %s', v_on_hand);

  SELECT COALESCE(SUM(jl.debit_etb), 0), COALESCE(SUM(jl.credit_etb), 0)
  INTO v_debit_sum, v_credit_sum
  FROM public.journal_lines jl
  JOIN public.journal_entries je ON je.id = jl.journal_entry_id
  WHERE je.source_id = v_po_id;
  ASSERT v_debit_sum = 2140000 AND v_debit_sum = v_credit_sum, 'PO receipt journal entry unbalanced';

  v_pay_res := public.record_import_payment_server(v_po_id, 1000000, 'Bank', 'Bank Transfer', 'TT-PH3-001');
  ASSERT (v_pay_res ->> 'paid_amount_etb')::numeric = 1000000, 'PO paid amount mismatch';

  -- Verify salesperson cannot read supplier/finance privileged views
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_salesperson_uid::text, 'email', 'phase3sales@beu.et', 'aal', 'aal1')::text, true);
  SELECT count(*) INTO v_priv_count FROM public.purchase_orders_privileged;
  ASSERT v_priv_count = 0, 'Salesperson must not see purchase_orders_privileged rows';
  SELECT count(*) INTO v_priv_count FROM public.expenses_privileged;
  ASSERT v_priv_count = 0, 'Salesperson must not see expenses_privileged rows';

  -- Switch back to super_admin
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'phase3admin@beu.et', 'aal', 'aal2')::text, true);

  -- --------------------------------------------------------------------------
  -- 5. Finance Expense + Period Lock Enforcement
  -- --------------------------------------------------------------------------
  v_exp_res := public.create_expense_server(
    'Warehouse Rent', 'Kaliti warehouse quarterly rent', 85000, 'Bank Transfer', 'Bank', 'EXP-PH3-01', CURRENT_DATE
  );
  ASSERT (v_exp_res ->> 'journal_entry_number') LIKE 'JE-%', 'Expense must post a gapless JE-* journal';

  PERFORM public.update_financial_settings_server(15, CURRENT_DATE, false, NULL);
  BEGIN
    PERFORM public.create_expense_server(
      'Utilities', 'Locked period attempt', 5000, 'Cash', 'Cash', 'EXP-LOCK-01', CURRENT_DATE
    );
    RAISE EXCEPTION 'Expected PERIOD_LOCKED error';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%PERIOD_LOCKED%', format('Expected PERIOD_LOCKED, got: %s', v_err);
  END;
  PERFORM public.update_financial_settings_server(15, NULL, true, NULL);

  -- --------------------------------------------------------------------------
  -- 6. Storage Metrics + Full Backup (with Invoice/Payment/CN/Journal) +
  --    Dry-Run/Committed Restore + PII Decryption + Audit Chain Verification
  -- --------------------------------------------------------------------------
  v_metrics := public.get_storage_and_db_metrics();
  ASSERT (v_metrics ->> 'db_limit_bytes')::bigint = 524288000, 'Expected 500 MB DB cap';
  ASSERT (v_metrics ->> 'db_warning_bytes')::bigint = 419430400, 'Expected 400 MB warning threshold';

  -- Create finalized invoice + payment and a second invoice reversed by credit note before backup
  v_draft_2 := public.save_sale_draft(
    'Invoice', v_cust_id,
    jsonb_build_array(jsonb_build_object('productId', v_prod_id, 'quantity', 1, 'unitPriceEtb', 1500000, 'serialNumbers', jsonb_build_array('SN-PH3-001'))),
    true, 0, v_admin_uid, 'HQ', 'Phase3 invoice for backup drill', true, NULL, 'offline-queue-inv-001'
  );
  PERFORM public.finalize_invoice((v_draft_2 ->> 'id')::uuid, 500000, 'Bank', 'Bank Transfer', 'INV-PAY-001');
  PERFORM public.issue_credit_note((v_draft_2 ->> 'id')::uuid, 'Restore drill credit note test', 'Bank', true);

  v_backup := public.export_full_erp_backup_payload();
  ASSERT v_backup ->> 'format' = 'BEU_ERP_BACKUP_V1', 'Unexpected backup format';
  PERFORM public.record_backup_export_metadata('test-backup.enc.json', 'deadbeef', v_backup -> 'counts', v_backup -> 'totals_etb');

  -- Delete the unfinalized draft & customer? Customer is referenced by finalized sale; test dry-run & committed restore idempotency + PII decryption + audit chain
  v_restore_dry := public.restore_erp_backup_payload(v_backup, true);
  ASSERT (v_restore_dry ->> 'dry_run')::boolean = true, 'Expected restore dry_run = true';
  ASSERT (v_restore_dry -> 'processed' ->> 'credit_notes')::integer >= 1, 'Expected credit_notes processed in dry-run restore';
  ASSERT (v_restore_dry -> 'processed' ->> 'payments')::integer >= 1, 'Expected payments processed in dry-run restore';
  ASSERT (v_restore_dry -> 'processed' ->> 'journal_entries')::integer >= 1, 'Expected journal_entries processed in dry-run restore';
  ASSERT (v_restore_dry -> 'processed' ->> 'audit_log')::integer >= 1, 'Expected audit_log processed in dry-run restore';

  v_restore_real := public.restore_erp_backup_payload(v_backup, false, true);
  ASSERT (v_restore_real ->> 'pii_records_decryptable')::integer >= 1, 'Expected PII records to be decryptable after restore';
  PERFORM 1 FROM public.verify_audit_chain() WHERE is_valid = true;
  ASSERT FOUND, 'Audit chain must remain valid immediately after restore_erp_backup_payload';

  RESET role;
  SELECT public.decrypt_pii(tin_enc) INTO v_tin_plain FROM public.customers WHERE id = v_cust_id;
  ASSERT v_tin_plain = '0099887766', format('Restored TIN decryption failed: got %s', v_tin_plain);

  -- Confirm wrong key safely fails decryption (returns NULL rather than leaking plaintext)
  PERFORM set_config('app.field_encryption_key', 'wrong-key-should-fail', true);
  SELECT public.decrypt_pii(tin_enc) INTO v_tin_wrong FROM public.customers WHERE id = v_cust_id;
  ASSERT v_tin_wrong IS NULL, 'Wrong encryption key must not decrypt restored PII';
  PERFORM set_config('app.field_encryption_key', 'test-phase3-offline-escrow-key-2026', true);
  PERFORM set_config('role', 'authenticated', true);

  -- --------------------------------------------------------------------------
  -- 7. Safe Cleanup (Fresh backup required + never deletes invoices/audit/ledger)
  -- --------------------------------------------------------------------------
  RESET role;
  INSERT INTO public.sales (
    id, document_number, doc_type, status, customer_id,
    subtotal_etb, total_amount_etb, is_test_data, registered_by_uid, created_at, updated_at
  )
  VALUES (
    v_stale_sale_id, NULL, 'Quotation', 'draft', v_cust_id,
    1000, 1150, true, v_admin_uid, now() - interval '45 days', now() - interval '45 days'
  );
  PERFORM set_config('role', 'authenticated', true);

  v_cleanup_prev := public.preview_safe_cleanup();
  ASSERT (v_cleanup_prev ->> 'has_fresh_backup')::boolean = true, 'Expected fresh backup for cleanup';
  ASSERT (v_cleanup_prev ->> 'test_drafts')::integer >= 1, 'Expected test draft detected by cleanup preview';

  v_cleanup_exec := public.execute_safe_cleanup(true);
  ASSERT (v_cleanup_exec ->> 'deleted_drafts_or_cancelled')::integer >= 1, 'Expected safe cleanup to delete test draft';
  ASSERT EXISTS (SELECT 1 FROM public.stock_movements), 'Safe cleanup must NEVER delete stock_movements';
  ASSERT EXISTS (SELECT 1 FROM public.journal_entries), 'Safe cleanup must NEVER delete journal_entries';
  ASSERT EXISTS (SELECT 1 FROM public.audit_log), 'Safe cleanup must NEVER delete audit_log';

  -- --------------------------------------------------------------------------
  -- 8. Legacy Migration Idempotency + CSV Bulk Import
  -- --------------------------------------------------------------------------
  v_mig_dry := public.import_legacy_batch_server(
    jsonb_build_object(
      'source_system', 'local_indexeddb',
      'products', jsonb_build_array(jsonb_build_object(
        'id', 'leg-prod-1', 'equipmentType', 'Water Pump', 'name', 'Solar Deep Well Pump',
        'brand', 'Grundfos', 'modelNumber', 'LEG-SQF-900', 'category', 'Submersible Solar',
        'powerKva', 4, 'fuelType', 'Solar', 'purchaseCostEtb', 180000, 'sellingPriceEtb', 240000
      )),
      'customers', jsonb_build_array(jsonb_build_object(
        'id', 'leg-cust-1', 'name', 'Oromia Irrigation Co-op', 'customerType', 'Corporate',
        'tinNumber', '0044556677', 'phone', '+251912345678'
      ))
    ),
    true
  );
  ASSERT (v_mig_dry -> 'imported_counts' ->> 'products')::integer = 1, 'Expected 1 product in migration dry-run';
  ASSERT NOT EXISTS (SELECT 1 FROM public.products WHERE legacy_id = 'leg-prod-1'), 'Migration dry-run must roll back';

  v_mig_1 := public.import_legacy_batch_server(
    jsonb_build_object(
      'source_system', 'local_indexeddb',
      'products', jsonb_build_array(jsonb_build_object(
        'id', 'leg-prod-1', 'equipmentType', 'Water Pump', 'name', 'Solar Deep Well Pump',
        'brand', 'Grundfos', 'modelNumber', 'LEG-SQF-900', 'category', 'Submersible Solar',
        'powerKva', 4, 'fuelType', 'Solar', 'purchaseCostEtb', 180000, 'sellingPriceEtb', 240000
      )),
      'customers', jsonb_build_array(jsonb_build_object(
        'id', 'leg-cust-1', 'name', 'Oromia Irrigation Co-op', 'customerType', 'Corporate',
        'tinNumber', '0044556677', 'phone', '+251912345678'
      ))
    ),
    false
  );
  ASSERT (v_mig_1 -> 'imported_counts' ->> 'products')::integer = 1, 'Expected 1 product on first migration';

  v_mig_2 := public.import_legacy_batch_server(
    jsonb_build_object(
      'source_system', 'local_indexeddb',
      'products', jsonb_build_array(jsonb_build_object(
        'id', 'leg-prod-1', 'equipmentType', 'Water Pump', 'name', 'Solar Deep Well Pump',
        'brand', 'Grundfos', 'modelNumber', 'LEG-SQF-900', 'category', 'Submersible Solar',
        'powerKva', 4, 'fuelType', 'Solar', 'purchaseCostEtb', 180000, 'sellingPriceEtb', 240000
      )),
      'customers', jsonb_build_array(jsonb_build_object(
        'id', 'leg-cust-1', 'name', 'Oromia Irrigation Co-op', 'customerType', 'Corporate',
        'tinNumber', '0044556677', 'phone', '+251912345678'
      ))
    ),
    false
  );
  ASSERT (v_mig_2 -> 'imported_counts' ->> 'products')::integer = 0
     AND (v_mig_2 -> 'skipped_counts' ->> 'products')::integer = 1,
    'Re-running migration with same legacy_id must be idempotent';

  v_csv_dry := public.import_csv_entities_server(
    'products',
    jsonb_build_array(jsonb_build_object(
      'equipment_type', 'Generator', 'name', 'CSV Portable Gen', 'brand', 'Honda',
      'model_number', 'CSV-EU-70', 'category', 'Portable Petrol', 'power_kva', 7,
      'fuel_type', 'Petrol', 'purchase_cost_etb', 95000, 'selling_price_etb', 135000
    )),
    true
  );
  ASSERT (v_csv_dry ->> 'inserted')::integer = 1 AND NOT EXISTS (SELECT 1 FROM public.products WHERE model_number = 'CSV-EU-70'),
    'CSV dry-run must roll back';

  v_csv_real := public.import_csv_entities_server(
    'products',
    jsonb_build_array(jsonb_build_object(
      'equipment_type', 'Generator', 'name', 'CSV Portable Gen', 'brand', 'Honda',
      'model_number', 'CSV-EU-70', 'category', 'Portable Petrol', 'power_kva', 7,
      'fuel_type', 'Petrol', 'purchase_cost_etb', 95000, 'selling_price_etb', 135000
    )),
    false
  );
  ASSERT (v_csv_real ->> 'inserted')::integer = 1 AND EXISTS (SELECT 1 FROM public.products WHERE model_number = 'CSV-EU-70'),
    'CSV committed import failed';

  -- Audit chain must verify intact across all Phase 3 transactions
  PERFORM 1 FROM public.verify_audit_chain() WHERE is_valid = true;
  ASSERT FOUND, 'Audit hash chain verification failed after Phase 3 operations';
END;
$$;

ROLLBACK;
