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
