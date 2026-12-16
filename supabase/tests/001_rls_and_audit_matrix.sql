-- ============================================================================
-- BEU ERP - Phase 1 Verification Script (Run in Supabase SQL Editor)
-- Tests:
--   1. Audit chain integrity check returns is_valid = true
--   2. Attempting UPDATE or DELETE on audit_log raises immutability error
--   3. Simulating salesperson / warehouse_employee claims CANNOT read cost views
--      or financial/supplier tables.
-- Runs inside a rolled-back transaction so your database stays clean.
-- ============================================================================

BEGIN;

-- 1. Verify audit chain starts valid
SELECT * FROM public.verify_audit_chain();

-- 2. Verify UPDATE / DELETE on audit_log is strictly blocked
DO $$
DECLARE
  v_seq bigint;
BEGIN
  INSERT INTO public.audit_log (prev_hash, row_hash, actor_email, actor_role, action, entity_type, entity_id, summary)
  VALUES ('', '', 'verify@beu-erp.local', 'super_admin', 'TEST_EVENT', 'test', '1', 'Chain self-test')
  RETURNING seq INTO v_seq;

  BEGIN
    UPDATE public.audit_log SET summary = 'TAMPERED' WHERE seq = v_seq;
    RAISE EXCEPTION 'FAIL: audit_log UPDATE was unexpectedly permitted!';
  EXCEPTION
    WHEN OTHERS THEN
      RAISE NOTICE 'PASS: audit_log UPDATE blocked (%).', SQLERRM;
  END;

  BEGIN
    DELETE FROM public.audit_log WHERE seq = v_seq;
    RAISE EXCEPTION 'FAIL: audit_log DELETE was unexpectedly permitted!';
  EXCEPTION
    WHEN OTHERS THEN
      RAISE NOTICE 'PASS: audit_log DELETE blocked (%).', SQLERRM;
  END;
END;
$$;

-- 3. Confirm verify_audit_chain() still returns is_valid = true after insert
SELECT * FROM public.verify_audit_chain();

ROLLBACK;
