-- ============================================================================
-- BEU ERP - Phase 4 Verification Matrix (Run in Supabase SQL Editor)
-- Runs inside a rolled-back transaction so test records leave no trace.
-- Verifies:
--   1. Mandatory Audit: ALL SECURITY DEFINER functions in public set search_path = ''
--   2. Mandatory Audit: No Postgres SEQUENCE for Phase 4 docs; locked counter
--      invoice_sequences issues gapless DN-*, WC-*, SRV-* numbers
--   3. Mandatory Audit: Offline draft uploads honor p_idempotency_key on claims
--      and service records
--   4. Unforgeable _internal_rpc_guard prevents spoofing app.trusted_restore_rpc
--      and app.trusted_dn_cancel_rpc; restore overwrite protection works
--   5. Warranty 'sale' vs 'delivery' start modes, line override & credit note void
--   6. Delivery Note partial qty, active serial uniqueness, mandatory receiver
--      name, confirmed DN immutability, super_admin AAL2 cancel & serial release
--   7. Warranty claim lifecycle, replacement serial stock movement & warranty transfer
--   8. Service record spare parts deduction, running hours & draft invoice link
--   9. Strict cost isolation on salesperson & warehouse_employee across views,
--      column privileges, and lookup_serial_by_code_server
--  10. Backup/Restore parity, Safe Cleanup protection, Expiry Alerts & Audit Chain
-- ============================================================================

BEGIN;

DO $$
DECLARE
  v_admin_uid uuid := gen_random_uuid();
  v_salesperson_uid uuid := gen_random_uuid();
  v_wh_emp_uid uuid := gen_random_uuid();
  v_gen_id uuid;
  v_part_id uuid;
  v_cust_id uuid;
  v_draft_1 jsonb;
  v_sale_1_id uuid;
  v_line_1_id uuid;
  v_fin_1 jsonb;
  v_draft_2 jsonb;
  v_sale_2_id uuid;
  v_line_2_gen_id uuid;
  v_line_2_part_id uuid;
  v_fin_2 jsonb;
  v_dn_1 jsonb;
  v_dn_1_id uuid;
  v_dn_2 jsonb;
  v_dn_2_id uuid;
  v_dn_confirm jsonb;
  v_dn_reissue jsonb;
  v_sn1_id uuid;
  v_sn2_id uuid;
  v_sn3_id uuid;
  v_sn4_id uuid;
  v_w_status text;
  v_w_months integer;
  v_w_start date;
  v_w_expiry date;
  v_claim_1 jsonb;
  v_claim_2 jsonb;
  v_claim_id uuid;
  v_resolve_res jsonb;
  v_rep_w_id uuid;
  v_srv_1 jsonb;
  v_srv_2 jsonb;
  v_part_avail integer;
  v_lookup jsonb;
  v_alerts jsonb;
  v_backup jsonb;
  v_restore_dry jsonb;
  v_cleanup_prev jsonb;
  v_missing_sp text;
  v_seq_count integer;
  v_err text;
  v_priv_count integer;
  v_phone_plain text;
  v_next_svc date;
  v_run_hours integer;
  v_sale_line_cnt integer;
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
  -- 2. MANDATORY AUDIT: No Postgres SEQUENCE for Phase 4 docs; locked counters
  -- --------------------------------------------------------------------------
  SELECT count(*) INTO v_seq_count
  FROM pg_sequences
  WHERE schemaname = 'public'
    AND sequencename ~* '(invoice|inv|quote|credit|po_|delivery|claim|service|dn_|wc_|srv_)';
  ASSERT v_seq_count = 0, 'Found unexpected Postgres SEQUENCE for document numbering';

  -- --------------------------------------------------------------------------
  -- Setup synthetic users & staff profiles
  -- --------------------------------------------------------------------------
  PERFORM set_config('app.field_encryption_key', 'test-phase4-field-key-2026', true);

  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
  VALUES
    (v_admin_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph4admin@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_salesperson_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph4sales@beu.et', 'x', now(), '{}', '{}', now(), now()),
    (v_wh_emp_uid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ph4wh@beu.et', 'x', now(), '{}', '{}', now(), now());

  INSERT INTO public.profiles (id, email, display_name, role, department, status, must_change_password)
  VALUES
    (v_admin_uid, 'ph4admin@beu.et', 'Phase 4 Super Admin', 'super_admin', 'Management', 'active', false),
    (v_salesperson_uid, 'ph4sales@beu.et', 'Phase 4 Salesperson', 'salesperson', 'Sales', 'active', false),
    (v_wh_emp_uid, 'ph4wh@beu.et', 'Phase 4 Warehouse Staff', 'warehouse_employee', 'Warehouse', 'active', false);

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph4admin@beu.et', 'aal', 'aal2')::text, true);
  PERFORM set_config('role', 'authenticated', true);

  -- Register serialized generator (with 12m default warranty, 6m service interval) + spare part
  v_gen_id := public.register_product_and_opening_stock(
    'Generator', 'BEU Phase4 150kVA', 'Cummins', 'PH4-C150-' || substr(v_admin_uid::text, 1, 6),
    'Industrial Silent Canopy', '400V', 150, 'Diesel', 'Cummins',
    1200000, 1800000, 1, true, 'Kaliti Main Hub', '', 4,
    ARRAY['SN-PH4-001', 'SN-PH4-002', 'SN-PH4-003', 'SN-PH4-004'],
    12, 6, 250
  );

  v_part_id := public.register_product_and_opening_stock(
    'Accessory', 'Heavy Fuel Filter Kit', 'Fleetguard', 'FF-PH4-' || substr(v_admin_uid::text, 1, 6),
    'Spare Parts', 'OEM Filter', 0, 'Diesel', 'Fleetguard',
    4500, 7500, 2, false, 'Kaliti Main Hub', '', 5,
    ARRAY[]::text[],
    0, NULL, NULL
  );

  SELECT id INTO v_sn1_id FROM public.serial_numbers WHERE serial_no = 'SN-PH4-001';
  SELECT id INTO v_sn2_id FROM public.serial_numbers WHERE serial_no = 'SN-PH4-002';
  SELECT id INTO v_sn3_id FROM public.serial_numbers WHERE serial_no = 'SN-PH4-003';
  SELECT id INTO v_sn4_id FROM public.serial_numbers WHERE serial_no = 'SN-PH4-004';

  v_cust_id := public.create_customer_secure(
    'Awash Construction PLC', 'Corporate', '0077665544', '+251911778899', 'awash@beu.et', 'Bole, Addis Ababa', 50000000
  );

  -- --------------------------------------------------------------------------
  -- 3. Warranty 'sale' mode + custom line override + Credit Note voiding
  -- --------------------------------------------------------------------------
  PERFORM public.update_phase4_warranty_settings_server('sale', 'carry_over');

  v_draft_1 := public.save_sale_draft(
    'Invoice', v_cust_id,
    jsonb_build_array(jsonb_build_object(
      'productId', v_gen_id,
      'quantity', 1,
      'unitPriceEtb', 1800000,
      'serialNumbers', jsonb_build_array('SN-PH4-001'),
      'warrantyMonths', 24
    )),
    true, 0, v_salesperson_uid, 'HQ', 'Sale mode 24m override test', true, NULL, NULL
  );
  v_sale_1_id := (v_draft_1 ->> 'id')::uuid;
  v_fin_1 := public.finalize_invoice(v_sale_1_id, 1800000, 'Bank', 'Bank Transfer', 'PAY-PH4-1');

  SELECT status, warranty_months, start_date, expiry_date
  INTO v_w_status, v_w_months, v_w_start, v_w_expiry
  FROM public.warranties WHERE serial_id = v_sn1_id;

  ASSERT v_w_status = 'active' AND v_w_months = 24
     AND v_w_start = CURRENT_DATE
     AND v_w_expiry = (CURRENT_DATE + interval '24 months')::date,
    'Sale-mode warranty with 24m override did not activate correctly';

  -- Unforgeable restore nonce test: spoofing app.trusted_restore_rpc without nonce MUST FAIL
  PERFORM set_config('app.trusted_restore_rpc', 'true', true);
  BEGIN
    DELETE FROM public.sale_lines WHERE sale_id = v_sale_1_id;
    RAISE EXCEPTION 'Expected FINALIZED_INVOICE_IMMUTABLE even with spoofed session flag';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%FINALIZED_INVOICE_IMMUTABLE%',
      format('Expected FINALIZED_INVOICE_IMMUTABLE, got: %s', v_err);
  END;
  PERFORM set_config('app.trusted_restore_rpc', '', true);

  -- Credit note must void the warranty on that invoice
  PERFORM public.issue_credit_note(v_sale_1_id, 'Cancelled before dispatch', 'Bank', true);
  SELECT status INTO v_w_status FROM public.warranties WHERE serial_id = v_sn1_id;
  ASSERT v_w_status = 'void', format('Credit note must void warranty, got status %s', v_w_status);

  -- --------------------------------------------------------------------------
  -- 4. Delivery Start Mode + Delivery Note Lifecycle + Immutability
  -- --------------------------------------------------------------------------
  PERFORM public.update_phase4_warranty_settings_server('delivery', 'carry_over');

  v_draft_2 := public.save_sale_draft(
    'Invoice', v_cust_id,
    jsonb_build_array(
      jsonb_build_object(
        'productId', v_gen_id,
        'quantity', 1,
        'unitPriceEtb', 1800000,
        'serialNumbers', jsonb_build_array('SN-PH4-002'),
        'warrantyMonths', 18
      ),
      jsonb_build_object(
        'productId', v_part_id,
        'quantity', 2,
        'unitPriceEtb', 7500,
        'warrantyMonths', 0
      )
    ),
    true, 0, v_salesperson_uid, 'HQ', 'Delivery-mode warranty test', true, NULL, NULL
  );
  v_sale_2_id := (v_draft_2 ->> 'id')::uuid;
  v_fin_2 := public.finalize_invoice(v_sale_2_id, 0, 'Bank', 'Bank Transfer', '');

  SELECT id INTO v_line_2_gen_id FROM public.sale_lines WHERE sale_id = v_sale_2_id AND product_id = v_gen_id;
  SELECT id INTO v_line_2_part_id FROM public.sale_lines WHERE sale_id = v_sale_2_id AND product_id = v_part_id;

  SELECT status, start_date INTO v_w_status, v_w_start FROM public.warranties WHERE serial_id = v_sn2_id;
  ASSERT v_w_status = 'pending_delivery' AND v_w_start IS NULL,
    'Delivery-mode warranty must remain pending_delivery until delivery confirmed';

  -- Claim before delivery must be blocked with WARRANTY_NOT_STARTED
  BEGIN
    PERFORM public.create_warranty_claim_server(v_sn2_id, 'Early claim before delivery', 0, NULL);
    RAISE EXCEPTION 'Expected WARRANTY_NOT_STARTED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%WARRANTY_NOT_STARTED%', format('Expected WARRANTY_NOT_STARTED, got: %s', v_err);
  END;

  -- Create partial Delivery Note 1 (generator + 1 of 2 filters)
  v_dn_1 := public.create_delivery_note_server(
    v_sale_2_id,
    jsonb_build_array(
      jsonb_build_object('saleLineId', v_line_2_gen_id, 'serialNumbers', jsonb_build_array('SN-PH4-002')),
      jsonb_build_object('saleLineId', v_line_2_part_id, 'quantity', 1)
    ),
    'Kaliti Main Hub', 'AA-3-44556', 'Dawit Bekele', 'Bole Bulbula Site', 'Gate pass 1'
  );
  v_dn_1_id := (v_dn_1 ->> 'id')::uuid;
  ASSERT (v_dn_1 ->> 'dn_number') LIKE 'DN-%', 'Expected gapless DN-* number';

  -- Duplicate active serial on a second DN must fail with SERIAL_ALREADY_ON_ACTIVE_DELIVERY_NOTE
  BEGIN
    PERFORM public.create_delivery_note_server(
      v_sale_2_id,
      jsonb_build_array(
        jsonb_build_object('saleLineId', v_line_2_gen_id, 'serialNumbers', jsonb_build_array('SN-PH4-002'))
      ),
      'Kaliti Main Hub', '', '', '', ''
    );
    RAISE EXCEPTION 'Expected DELIVERY_QTY_EXCEEDS_INVOICE or SERIAL_ALREADY_ON_ACTIVE_DELIVERY_NOTE';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%DELIVERY_QTY_EXCEEDS_INVOICE%' OR v_err LIKE '%SERIAL_ALREADY_ON_ACTIVE_DELIVERY_NOTE%',
      format('Unexpected error for duplicate DN serial: %s', v_err);
  END;

  -- Partial remaining quantity (1 filter) on DN 2 succeeds; over-delivery fails
  v_dn_2 := public.create_delivery_note_server(
    v_sale_2_id,
    jsonb_build_array(jsonb_build_object('saleLineId', v_line_2_part_id, 'quantity', 1)),
    'Kaliti Main Hub', 'AA-3-44556', 'Dawit Bekele', 'Bole Bulbula Site', 'Gate pass 2'
  );
  v_dn_2_id := (v_dn_2 ->> 'id')::uuid;

  BEGIN
    PERFORM public.create_delivery_note_server(
      v_sale_2_id,
      jsonb_build_array(jsonb_build_object('saleLineId', v_line_2_part_id, 'quantity', 1)),
      'Kaliti Main Hub', '', '', '', ''
    );
    RAISE EXCEPTION 'Expected DELIVERY_QTY_EXCEEDS_INVOICE';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%DELIVERY_QTY_EXCEEDS_INVOICE%', format('Expected DELIVERY_QTY_EXCEEDS_INVOICE, got: %s', v_err);
  END;

  -- Dispatch DN 1
  PERFORM public.dispatch_delivery_note_server(v_dn_1_id, 'AA-3-44556', 'Dawit Bekele');

  -- Confirm without valid receiver name fails
  BEGIN
    PERFORM public.confirm_delivery_note_server(v_dn_1_id, ' ', '+251911000111', '');
    RAISE EXCEPTION 'Expected RECEIVER_NAME_REQUIRED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%RECEIVER_NAME_REQUIRED%', format('Expected RECEIVER_NAME_REQUIRED, got: %s', v_err);
  END;

  -- Confirm DN 1 with mandatory receiver name activates delivery-mode warranty
  v_dn_confirm := public.confirm_delivery_note_server(v_dn_1_id, 'Abebe Tadesse', '+251911998877', 'Handed over intact');
  ASSERT (v_dn_confirm ->> 'status') = 'delivered' AND (v_dn_confirm ->> 'warranties_linked')::integer = 1,
    'Confirming DN should mark delivered and activate warranty';

  SELECT status, start_date, expiry_date
  INTO v_w_status, v_w_start, v_w_expiry
  FROM public.warranties WHERE serial_id = v_sn2_id;
  ASSERT v_w_status = 'active' AND v_w_start = CURRENT_DATE AND v_w_expiry = (CURRENT_DATE + interval '18 months')::date,
    'Delivery confirmation failed to start 18-month warranty';

  -- Confirm receiver phone encrypted cleanly in base table
  RESET role;
  SELECT public.decrypt_pii(receiver_phone_enc) INTO v_phone_plain FROM public.delivery_notes WHERE id = v_dn_1_id;
  ASSERT v_phone_plain = '+251911998877', format('Receiver phone decryption failed: %s', v_phone_plain);
  PERFORM set_config('role', 'authenticated', true);

  -- Confirmed DN immutability: spoofing app.trusted_dn_cancel_rpc without nonce MUST FAIL
  PERFORM set_config('app.trusted_dn_cancel_rpc', 'true', true);
  BEGIN
    PERFORM 1;
    RESET role;
    UPDATE public.delivery_notes SET receiver_name = 'Tampered' WHERE id = v_dn_1_id;
    RAISE EXCEPTION 'Expected DELIVERY_NOTE_IMMUTABLE';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%DELIVERY_NOTE_IMMUTABLE%', format('Expected DELIVERY_NOTE_IMMUTABLE, got: %s', v_err);
  END;
  PERFORM set_config('app.trusted_dn_cancel_rpc', '', true);
  PERFORM set_config('role', 'authenticated', true);

  -- Non-super_admin cannot cancel confirmed DN; super_admin cancel releases active serial lock
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_wh_emp_uid::text, 'email', 'ph4wh@beu.et', 'aal', 'aal1')::text, true);
  BEGIN
    PERFORM public.cancel_delivery_note_server(v_dn_1_id, 'Warehouse staff attempt');
    RAISE EXCEPTION 'Expected UNAUTHORIZED_ROLE';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%', format('Expected UNAUTHORIZED_ROLE, got: %s', v_err);
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph4admin@beu.et', 'aal', 'aal2')::text, true);
  PERFORM public.cancel_delivery_note_server(v_dn_2_id, 'Re-dispatch combined');
  PERFORM public.cancel_delivery_note_server(v_dn_1_id, 'Driver correction reissue');

  v_dn_reissue := public.create_delivery_note_server(
    v_sale_2_id,
    jsonb_build_array(jsonb_build_object('saleLineId', v_line_2_gen_id, 'serialNumbers', jsonb_build_array('SN-PH4-002'))),
    'Kaliti Main Hub', 'AA-3-99000', 'Yonas Tesfaye', 'Bole Bulbula Site', 'Reissued after cancel'
  );
  PERFORM public.confirm_delivery_note_server((v_dn_reissue ->> 'id')::uuid, 'Abebe Tadesse', '+251911998877', 'Confirmed reissue');

  -- --------------------------------------------------------------------------
  -- 5. Warranty Claim Offline Idempotency & Replacement Serial Transfer
  -- --------------------------------------------------------------------------
  v_claim_1 := public.create_warranty_claim_server(v_sn2_id, 'AVR voltage fluctuation fault', 14500, 'offline-claim-key-01');
  v_claim_2 := public.create_warranty_claim_server(v_sn2_id, 'AVR voltage fluctuation fault', 14500, 'offline-claim-key-01');
  v_claim_id := (v_claim_1 ->> 'id')::uuid;

  ASSERT (v_claim_1 ->> 'claim_number') LIKE 'WC-%', 'Expected gapless WC-* claim number';
  ASSERT (v_claim_2 ->> 'id') = v_claim_id::text AND (v_claim_2 ->> 'idempotent_replay')::boolean = true,
    'Claim offline idempotency replay failed';

  -- Salesperson blocked from deciding warranty claims
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_salesperson_uid::text, 'email', 'ph4sales@beu.et', 'aal', 'aal1')::text, true);
  BEGIN
    PERFORM public.decide_warranty_claim_server(v_claim_id, 'approved', 'Salesperson approve attempt', 0);
    RAISE EXCEPTION 'Expected UNAUTHORIZED_ROLE';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%UNAUTHORIZED_ROLE%', format('Expected UNAUTHORIZED_ROLE, got: %s', v_err);
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph4admin@beu.et', 'aal', 'aal2')::text, true);
  PERFORM public.decide_warranty_claim_server(v_claim_id, 'approved', 'Approved for generator unit replacement', 15000);

  v_resolve_res := public.resolve_warranty_claim_server(
    v_claim_id, 'replaced', 'Swapped with in-stock SN-PH4-003 under carry_over policy', v_sn3_id, 18000
  );
  v_rep_w_id := (v_resolve_res ->> 'replacement_warranty_id')::uuid;
  ASSERT v_rep_w_id IS NOT NULL, 'Expected replacement warranty created';

  SELECT status INTO v_w_status FROM public.serial_numbers WHERE id = v_sn2_id;
  ASSERT v_w_status = 'damaged', format('Replaced serial SN-PH4-002 must be marked damaged, got %s', v_w_status);

  SELECT status INTO v_w_status FROM public.serial_numbers WHERE id = v_sn3_id;
  ASSERT v_w_status = 'sold', format('Replacement serial SN-PH4-003 must be marked sold, got %s', v_w_status);

  SELECT status INTO v_w_status FROM public.warranties WHERE id = (SELECT warranty_id FROM public.warranty_claims WHERE id = v_claim_id);
  ASSERT v_w_status = 'void', 'Old unit warranty must be voided on replacement';

  SELECT expiry_date INTO v_w_expiry FROM public.warranties WHERE id = v_rep_w_id;
  ASSERT v_w_expiry = (CURRENT_DATE + interval '18 months')::date,
    'Carry-over replacement warranty must preserve original remaining expiry date';

  -- --------------------------------------------------------------------------
  -- 6. Service & Spare Parts History (Non-Serialized Enforcement + Draft Inv + Idempotency)
  -- --------------------------------------------------------------------------
  -- Reject serialized product used as spare part
  BEGIN
    PERFORM public.record_service_server(
      v_sn3_id, 'scheduled_maintenance', CURRENT_DATE, 120, v_wh_emp_uid, 'Tech Yosef',
      'Invalid serialized spare part test',
      jsonb_build_array(jsonb_build_object('productId', v_gen_id, 'quantity', 1)),
      1500, false, NULL, 0, false, NULL
    );
    RAISE EXCEPTION 'Expected SPARE_PART_MUST_BE_NON_SERIALIZED';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%SPARE_PART_MUST_BE_NON_SERIALIZED%', format('Unexpected spare part error: %s', v_err);
  END;

  v_srv_1 := public.record_service_server(
    v_sn3_id, 'scheduled_maintenance', CURRENT_DATE, 250, v_wh_emp_uid, 'Tech Yosef',
    '250-hour oil and fuel filter preventive maintenance',
    jsonb_build_array(jsonb_build_object('productId', v_part_id, 'quantity', 1)),
    3200, false, NULL, 12000, true, 'offline-service-key-01'
  );
  v_srv_2 := public.record_service_server(
    v_sn3_id, 'scheduled_maintenance', CURRENT_DATE, 250, v_wh_emp_uid, 'Tech Yosef',
    '250-hour oil and fuel filter preventive maintenance',
    jsonb_build_array(jsonb_build_object('productId', v_part_id, 'quantity', 1)),
    3200, false, NULL, 12000, true, 'offline-service-key-01'
  );

  ASSERT (v_srv_1 ->> 'service_number') LIKE 'SRV-%', 'Expected gapless SRV-* number';
  ASSERT (v_srv_2 ->> 'id') = (v_srv_1 ->> 'id') AND (v_srv_2 ->> 'idempotent_replay')::boolean = true,
    'Service offline idempotency replay failed';
  ASSERT (v_srv_1 ->> 'linked_sale_id') IS NOT NULL, 'Chargeable service should create draft invoice';

  SELECT running_hours, next_service_date INTO v_run_hours, v_next_svc
  FROM public.serial_numbers WHERE id = v_sn3_id;
  ASSERT v_run_hours = 250 AND v_next_svc = (CURRENT_DATE + interval '6 months')::date,
    'Service failed to update serial running_hours and next_service_date';

  -- Initial 5 filters - 2 sold on sale_2 - 1 used in service = 2 remaining
  SELECT available INTO v_part_avail
  FROM public.stock_balance_by_warehouse WHERE product_id = v_part_id LIMIT 1;
  ASSERT v_part_avail = 2, format('Expected 2 spare filters remaining, got %s', v_part_avail);

  -- --------------------------------------------------------------------------
  -- 7. Strict Cost Isolation: Salesperson & Warehouse Employee Cannot See Costs
  -- --------------------------------------------------------------------------
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_salesperson_uid::text, 'email', 'ph4sales@beu.et', 'aal', 'aal1')::text, true);

  SELECT count(*) INTO v_priv_count FROM public.warranty_claims_privileged;
  ASSERT v_priv_count = 0, 'Salesperson must see 0 rows in warranty_claims_privileged';
  SELECT count(*) INTO v_priv_count FROM public.service_records_privileged;
  ASSERT v_priv_count = 0, 'Salesperson must see 0 rows in service_records_privileged';

  BEGIN
    EXECUTE 'SELECT claim_cost_etb FROM public.warranty_claims LIMIT 1';
    RAISE EXCEPTION 'Salesperson must be denied column SELECT on claim_cost_etb';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  BEGIN
    EXECUTE 'SELECT parts_cost_etb FROM public.service_records LIMIT 1';
    RAISE EXCEPTION 'Salesperson must be denied column SELECT on parts_cost_etb';
  EXCEPTION WHEN SQLSTATE '42501' THEN
    NULL;
  END;

  v_lookup := public.lookup_serial_by_code_server('SN-PH4-003');
  ASSERT (v_lookup -> 'serial' ->> 'purchase_cost_etb') IS NULL,
    'lookup_serial_by_code_server leaked purchase_cost_etb to salesperson';
  ASSERT (v_lookup -> 'services' -> 0 ->> 'parts_cost_etb') IS NULL
     AND (v_lookup -> 'services' -> 0 ->> 'labor_cost_etb') IS NULL,
    'lookup_serial_by_code_server leaked service cost columns to salesperson';

  -- Repeat for warehouse_employee
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_wh_emp_uid::text, 'email', 'ph4wh@beu.et', 'aal', 'aal1')::text, true);
  SELECT count(*) INTO v_priv_count FROM public.warranty_claims_privileged;
  ASSERT v_priv_count = 0, 'Warehouse employee must see 0 rows in warranty_claims_privileged';
  v_lookup := public.lookup_serial_by_code_server('SN-PH4-002');
  ASSERT (v_lookup -> 'claims' -> 0 ->> 'claim_cost_etb') IS NULL,
    'lookup_serial_by_code_server leaked claim_cost_etb to warehouse_employee';

  -- Switch back to super_admin and verify full timeline + alert payload + backup/cleanup
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_admin_uid::text, 'email', 'ph4admin@beu.et', 'aal', 'aal2')::text, true);
  v_lookup := public.lookup_serial_by_code_server('SN-PH4-003');
  ASSERT ((v_lookup -> 'services' -> 0 ->> 'labor_cost_etb')::numeric = 3200),
    'Super admin lookup should include labor_cost_etb';
  ASSERT jsonb_array_length(v_lookup -> 'movements') >= 2,
    'Serial timeline lookup must include stock_movements';

  -- Force one warranty expiry within 20 days and check alert payload
  RESET role;
  UPDATE public.warranties SET expiry_date = (CURRENT_DATE + 20) WHERE id = v_rep_w_id;
  UPDATE public.serial_numbers SET next_service_date = (CURRENT_DATE + 10) WHERE id = v_sn3_id;
  PERFORM set_config('role', 'authenticated', true);

  v_alerts := public.get_warranty_expiry_alert_payload(60);
  ASSERT jsonb_array_length(v_alerts -> 'expiring_warranties') >= 1,
    'Expected expiring warranty in alert payload';
  ASSERT jsonb_array_length(v_alerts -> 'service_due_units') >= 1,
    'Expected service-due unit in alert payload';

  -- --------------------------------------------------------------------------
  -- 8. Backup Export, Dry-Run Restore, Safe Cleanup Protection & Audit Chain
  -- --------------------------------------------------------------------------
  v_backup := public.export_full_erp_backup_payload();
  ASSERT (v_backup -> 'counts' ->> 'warranties')::integer >= 2
     AND (v_backup -> 'counts' ->> 'warranty_claims')::integer >= 1
     AND (v_backup -> 'counts' ->> 'service_records')::integer >= 1
     AND (v_backup -> 'counts' ->> 'delivery_notes')::integer >= 3,
    'Backup export missing Phase 4 table counts';

  -- Overwrite guard must block non-dry-run restore without p_confirm_overwrite = true
  BEGIN
    PERFORM public.restore_erp_backup_payload(v_backup, false, false);
    RAISE EXCEPTION 'Expected TARGET_WORKSPACE_NOT_EMPTY';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    ASSERT v_err LIKE '%TARGET_WORKSPACE_NOT_EMPTY%', format('Expected TARGET_WORKSPACE_NOT_EMPTY, got: %s', v_err);
  END;

  v_restore_dry := public.restore_erp_backup_payload(v_backup, true, false);
  ASSERT (v_restore_dry -> 'processed' ->> 'delivery_notes')::integer >= 3
     AND (v_restore_dry -> 'processed' ->> 'warranties')::integer >= 2
     AND (v_restore_dry -> 'processed' ->> 'warranty_claims')::integer >= 1
     AND (v_restore_dry -> 'processed' ->> 'service_records')::integer >= 1,
    'Dry-run restore missing Phase 4 processed counts';

  v_cleanup_prev := public.preview_safe_cleanup();
  ASSERT (v_cleanup_prev -> 'protected_tables') ? 'warranties'
     AND (v_cleanup_prev -> 'protected_tables') ? 'warranty_claims'
     AND (v_cleanup_prev -> 'protected_tables') ? 'service_records'
     AND (v_cleanup_prev -> 'protected_tables') ? 'delivery_notes',
    'Safe cleanup must list all Phase 4 tables in protected_tables';

  PERFORM 1 FROM public.verify_audit_chain() WHERE is_valid = true;
  ASSERT FOUND, 'Audit hash chain verification failed after Phase 4 operations';
END;
$$;

ROLLBACK;
