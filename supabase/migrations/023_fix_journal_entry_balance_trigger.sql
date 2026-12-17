-- ============================================================================
-- Migration 023: Fix trg_enforce_journal_entry_balance() multi-table field
-- resolution error ("record \"new\" has no field \"journal_entry_id\"") when
-- inserting into public.journal_entries.
--
-- Root cause in 013: DECLARE initialized v_entry_id using a single CASE
-- expression referencing both NEW.id / OLD.id and NEW.journal_entry_id /
-- OLD.journal_entry_id, causing PL/pgSQL to resolve NEW.journal_entry_id on
-- journal_entries rows (which only have id). Also replaces RETURN
-- COALESCE(NEW, OLD) with RETURN NULL (canonical for AFTER row triggers).
--
-- Safe and idempotent; does not modify applied migrations 001-022.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.trg_enforce_journal_entry_balance()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_entry_id uuid;
  v_exists boolean;
  v_debit numeric(14,2);
  v_credit numeric(14,2);
  v_line_count integer;
BEGIN
  IF TG_TABLE_NAME = 'journal_entries' THEN
    IF TG_OP = 'DELETE' THEN
      v_entry_id := OLD.id;
    ELSE
      v_entry_id := NEW.id;
    END IF;
  ELSE
    IF TG_OP = 'DELETE' THEN
      v_entry_id := OLD.journal_entry_id;
    ELSE
      v_entry_id := NEW.journal_entry_id;
    END IF;
  END IF;

  IF v_entry_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT EXISTS (SELECT 1 FROM public.journal_entries WHERE id = v_entry_id) INTO v_exists;
  IF NOT v_exists THEN
    RETURN NULL;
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

  RETURN NULL;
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
