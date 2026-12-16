-- ============================================================================
-- BEU ERP - Phase 2 Migration 005: Serial Locking, Reservations & Auto-Expiry
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- Enforces strict row locking (SELECT ... FOR UPDATE) + atomic status transitions.
-- ============================================================================

-- Ensure no direct client updates bypass serial reservation locking
REVOKE INSERT, UPDATE, DELETE ON public.serial_numbers FROM PUBLIC, anon, authenticated;
GRANT SELECT (
  id, serial_no, product_id, warehouse_id, status, reserved_doc_id,
  reserved_expires_at, sold_sale_id, warranty_starts_at, warranty_months,
  supplier_po_id, notes, created_by_uid, created_at, updated_at
) ON public.serial_numbers TO authenticated;

-- ----------------------------------------------------------------------------
-- 1. RPC: reserve_serial(serial_id, document_id, expiry_hours)
--    Uses SELECT ... FOR UPDATE + atomic conditional UPDATE.
--    Returns clear conflict error 'Already reserved by another document'
--    when held by a different active document.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.reserve_serial(
  p_serial_id uuid,
  p_document_id uuid,
  p_expiry_hours integer DEFAULT NULL
)
RETURNS public.serial_numbers_public
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_hours integer;
  v_expires_at timestamptz;
  v_serial public.serial_numbers%ROWTYPE;
  v_updated public.serial_numbers%ROWTYPE;
  v_out public.serial_numbers_public;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Active staff authentication required.';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'warehouse_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Role % cannot reserve serial units.', v_role;
  END IF;

  IF p_document_id IS NULL THEN
    RAISE EXCEPTION 'DOCUMENT_ID_REQUIRED';
  END IF;

  SELECT COALESCE(p_expiry_hours, s.quote_expiry_hours, 48)
  INTO v_hours
  FROM public.settings s
  ORDER BY s.created_at ASC
  LIMIT 1;
  v_hours := GREATEST(1, LEAST(720, COALESCE(v_hours, 48)));
  v_expires_at := now() + make_interval(hours => v_hours);

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  -- Lock the target serial unit row exclusively
  SELECT * INTO v_serial
  FROM public.serial_numbers
  WHERE id = p_serial_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;

  -- Auto-expire stale reservation inline if its quotation hold has lapsed
  IF v_serial.status = 'reserved'
     AND v_serial.reserved_expires_at IS NOT NULL
     AND v_serial.reserved_expires_at <= now() THEN
    UPDATE public.serial_numbers
    SET status = 'in_stock',
        reserved_doc_id = NULL,
        reserved_expires_at = NULL,
        updated_at = now()
    WHERE id = v_serial.id;

    INSERT INTO public.stock_movements (
      product_id, warehouse_id, serial_id, movement_type, quantity_delta,
      reason, reference_code, document_id, performed_by_uid
    )
    VALUES (
      v_serial.product_id, v_serial.warehouse_id, v_serial.id, 'release', -1,
      'Auto-expired stale reservation', COALESCE(v_serial.reserved_doc_id::text, ''),
      v_serial.reserved_doc_id, v_uid
    );

    PERFORM public._write_audit_internal(
      v_uid, v_email, v_role,
      'RESERVATION_AUTO_EXPIRED', 'serial_number', v_serial.id::text,
      format('Auto-expired stale reservation for serial %s', v_serial.serial_no),
      jsonb_build_object('serial_no', v_serial.serial_no, 'expired_doc_id', v_serial.reserved_doc_id)
    );

    v_serial.status := 'in_stock';
    v_serial.reserved_doc_id := NULL;
    v_serial.reserved_expires_at := NULL;
  END IF;

  -- Idempotent extend if already reserved by the SAME document
  IF v_serial.status = 'reserved' AND v_serial.reserved_doc_id = p_document_id THEN
    UPDATE public.serial_numbers
    SET reserved_expires_at = v_expires_at,
        updated_at = now()
    WHERE id = v_serial.id
    RETURNING * INTO v_updated;

    SELECT id, serial_no, product_id, warehouse_id, status, reserved_doc_id,
           reserved_expires_at, sold_sale_id, warranty_starts_at, warranty_months,
           supplier_po_id, notes, created_by_uid, created_at, updated_at
    INTO v_out
    FROM public.serial_numbers_public
    WHERE id = v_updated.id;
    RETURN v_out;
  END IF;

  -- Conflict check when held by a different document
  IF v_serial.status = 'reserved' THEN
    RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
  END IF;

  IF v_serial.status <> 'in_stock' THEN
    RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE: Serial % has status %', v_serial.serial_no, v_serial.status;
  END IF;

  -- Atomic compare-and-swap update
  UPDATE public.serial_numbers
  SET status = 'reserved',
      reserved_doc_id = p_document_id,
      reserved_expires_at = v_expires_at,
      updated_at = now()
  WHERE id = p_serial_id
    AND status = 'in_stock'
  RETURNING * INTO v_updated;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
  END IF;

  INSERT INTO public.stock_movements (
    product_id, warehouse_id, serial_id, movement_type, quantity_delta,
    reason, reference_code, document_id, performed_by_uid
  )
  VALUES (
    v_updated.product_id, v_updated.warehouse_id, v_updated.id, 'reserve', 1,
    format('Reserved until %s', to_char(v_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI"Z"')),
    p_document_id::text, p_document_id, v_uid
  );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SERIAL_RESERVED', 'serial_number', v_updated.id::text,
    format('Reserved serial %s for document %s', v_updated.serial_no, p_document_id),
    jsonb_build_object('serial_no', v_updated.serial_no, 'document_id', p_document_id, 'expires_at', v_expires_at)
  );

  PERFORM public.refresh_stock_summary_mv();

  SELECT id, serial_no, product_id, warehouse_id, status, reserved_doc_id,
         reserved_expires_at, sold_sale_id, warranty_starts_at, warranty_months,
         supplier_po_id, notes, created_by_uid, created_at, updated_at
  INTO v_out
  FROM public.serial_numbers_public
  WHERE id = v_updated.id;
  RETURN v_out;
END;
$$;

REVOKE ALL ON FUNCTION public.reserve_serial(uuid, uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reserve_serial(uuid, uuid, integer) TO authenticated;

-- ----------------------------------------------------------------------------
-- 2. RPC: release_serial(serial_id, document_id, reason)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.release_serial(
  p_serial_id uuid,
  p_document_id uuid DEFAULT NULL,
  p_reason text DEFAULT 'Reservation released'
)
RETURNS public.serial_numbers_public
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_serial public.serial_numbers%ROWTYPE;
  v_updated public.serial_numbers%ROWTYPE;
  v_out public.serial_numbers_public;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Active staff authentication required.';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'warehouse_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_serial
  FROM public.serial_numbers
  WHERE id = p_serial_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;

  IF v_serial.status <> 'reserved' THEN
    RAISE EXCEPTION 'INSUFFICIENT_RESERVED_STOCK: Serial % is not currently reserved', v_serial.serial_no;
  END IF;

  IF p_document_id IS NOT NULL AND v_serial.reserved_doc_id IS DISTINCT FROM p_document_id THEN
    IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
      RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
    END IF;
  END IF;

  UPDATE public.serial_numbers
  SET status = 'in_stock',
      reserved_doc_id = NULL,
      reserved_expires_at = NULL,
      updated_at = now()
  WHERE id = v_serial.id
    AND status = 'reserved'
  RETURNING * INTO v_updated;

  INSERT INTO public.stock_movements (
    product_id, warehouse_id, serial_id, movement_type, quantity_delta,
    reason, reference_code, document_id, performed_by_uid
  )
  VALUES (
    v_updated.product_id, v_updated.warehouse_id, v_updated.id, 'release', -1,
    COALESCE(NULLIF(trim(p_reason), ''), 'Reservation released'),
    COALESCE(v_serial.reserved_doc_id::text, ''),
    COALESCE(p_document_id, v_serial.reserved_doc_id), v_uid
  );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SERIAL_RELEASED', 'serial_number', v_updated.id::text,
    format('Released serial %s: %s', v_updated.serial_no, COALESCE(p_reason, 'Released')),
    jsonb_build_object('serial_no', v_updated.serial_no)
  );

  PERFORM public.refresh_stock_summary_mv();

  SELECT id, serial_no, product_id, warehouse_id, status, reserved_doc_id,
         reserved_expires_at, sold_sale_id, warranty_starts_at, warranty_months,
         supplier_po_id, notes, created_by_uid, created_at, updated_at
  INTO v_out
  FROM public.serial_numbers_public
  WHERE id = v_updated.id;
  RETURN v_out;
END;
$$;

REVOKE ALL ON FUNCTION public.release_serial(uuid, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.release_serial(uuid, uuid, text) TO authenticated;

-- ----------------------------------------------------------------------------
-- 3. RPC: expire_stale_reservations()
--    Frees all stale serial reservations past reserved_expires_at & marks
--    expired draft quotations as cancelled inside one transaction.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.expire_stale_reservations()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_actor_uid uuid;
  v_email text := 'system';
  v_role text := 'system';
  v_rec record;
  v_count integer := 0;
BEGIN
  IF v_uid IS NOT NULL THEN
    IF NOT public.is_active_staff() THEN
      RAISE EXCEPTION 'UNAUTHORIZED';
    END IF;
    v_actor_uid := v_uid;
    SELECT COALESCE(email, v_uid::text), role INTO v_email, v_role FROM public.profiles WHERE id = v_uid;
  ELSE
    SELECT id INTO v_actor_uid FROM public.profiles WHERE role = 'super_admin' AND status = 'active' ORDER BY created_at ASC LIMIT 1;
  END IF;

  FOR v_rec IN
    SELECT *
    FROM public.serial_numbers
    WHERE status = 'reserved'
      AND reserved_expires_at IS NOT NULL
      AND reserved_expires_at <= now()
    FOR UPDATE SKIP LOCKED
  LOOP
    UPDATE public.serial_numbers
    SET status = 'in_stock',
        reserved_doc_id = NULL,
        reserved_expires_at = NULL,
        updated_at = now()
    WHERE id = v_rec.id;

    IF v_actor_uid IS NOT NULL THEN
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, serial_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_rec.product_id, v_rec.warehouse_id, v_rec.id, 'release', -1,
        'Auto-expired stale reservation', COALESCE(v_rec.reserved_doc_id::text, ''),
        v_rec.reserved_doc_id, v_actor_uid
      );
    END IF;

    v_count := v_count + 1;
  END LOOP;

  -- Mark expired draft quotations as cancelled so they cannot linger indefinitely
  UPDATE public.sales
  SET status = 'cancelled',
      updated_at = now()
  WHERE doc_type = 'Quotation'
    AND status = 'draft'
    AND expires_at IS NOT NULL
    AND expires_at <= now();

  IF v_count > 0 THEN
    PERFORM public._write_audit_internal(
      v_actor_uid, COALESCE(v_email, 'system'), COALESCE(v_role, 'system'),
      'STALE_RESERVATIONS_EXPIRED', 'serial_number', '',
      format('Expired %s stale serial reservation(s)', v_count),
      jsonb_build_object('released_count', v_count)
    );
    PERFORM public.refresh_stock_summary_mv();
  END IF;

  RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION public.expire_stale_reservations() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.expire_stale_reservations() TO authenticated;
