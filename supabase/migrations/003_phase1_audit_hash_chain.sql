-- ============================================================================
-- BEU ERP - Phase 1 Migration 003: Tamper-Evident Audit Hash Chain & Auth Guards
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Enforce Append-Only Immutability on public.audit_log
-- ----------------------------------------------------------------------------
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public.audit_log FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.audit_log TO authenticated;

CREATE OR REPLACE FUNCTION public.prevent_audit_log_mutation()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'audit_log is strictly append-only; UPDATE and DELETE are forbidden.';
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_log_no_update_delete ON public.audit_log;
CREATE TRIGGER trg_audit_log_no_update_delete
  BEFORE UPDATE OR DELETE ON public.audit_log
  FOR EACH ROW EXECUTE FUNCTION public.prevent_audit_log_mutation();

-- ----------------------------------------------------------------------------
-- 2. Canonical SHA-256 Hash Chain Builder & Trigger
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.compute_audit_row_hash(
  p_prev_hash text,
  p_id uuid,
  p_actor_uid uuid,
  p_actor_email text,
  p_actor_role text,
  p_action text,
  p_entity_type text,
  p_entity_id text,
  p_summary text,
  p_metadata jsonb,
  p_created_at timestamptz
)
RETURNS text
LANGUAGE sql
IMMUTABLE
SET search_path = public, extensions
AS $$
  SELECT encode(
    digest(
      concat_ws(
        '|',
        COALESCE(p_prev_hash, 'GENESIS'),
        p_id::text,
        COALESCE(p_actor_uid::text, 'system'),
        COALESCE(p_actor_email, 'system'),
        COALESCE(p_actor_role, 'system'),
        COALESCE(p_action, ''),
        COALESCE(p_entity_type, ''),
        COALESCE(p_entity_id, ''),
        COALESCE(p_summary, ''),
        COALESCE(p_metadata::text, '{}'),
        to_char(p_created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
      ),
      'sha256'
    ),
    'hex'
  );
$$;

CREATE OR REPLACE FUNCTION public.trg_build_audit_hash_chain()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_prev_hash text;
BEGIN
  -- Serialize hash chain appends across concurrent transactions
  PERFORM pg_advisory_xact_lock(72819401);

  IF NEW.id IS NULL THEN
    NEW.id := gen_random_uuid();
  END IF;
  IF NEW.created_at IS NULL THEN
    NEW.created_at := now();
  END IF;
  IF NEW.metadata IS NULL THEN
    NEW.metadata := '{}'::jsonb;
  END IF;

  SELECT row_hash
  INTO v_prev_hash
  FROM public.audit_log
  ORDER BY seq DESC
  LIMIT 1;

  NEW.prev_hash := COALESCE(v_prev_hash, 'GENESIS');
  NEW.row_hash := public.compute_audit_row_hash(
    NEW.prev_hash,
    NEW.id,
    NEW.actor_uid,
    NEW.actor_email,
    NEW.actor_role,
    NEW.action,
    NEW.entity_type,
    NEW.entity_id,
    NEW.summary,
    NEW.metadata,
    NEW.created_at
  );

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_log_hash_chain ON public.audit_log;
CREATE TRIGGER trg_audit_log_hash_chain
  BEFORE INSERT ON public.audit_log
  FOR EACH ROW EXECUTE FUNCTION public.trg_build_audit_hash_chain();

-- ----------------------------------------------------------------------------
-- 3. Server-Side Audit Writer & Chain Verifier RPCs
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._write_audit_internal(
  p_actor_uid uuid,
  p_actor_email text,
  p_actor_role text,
  p_action text,
  p_entity_type text,
  p_entity_id text,
  p_summary text,
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_id uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.audit_log (
    id, prev_hash, row_hash, actor_uid, actor_email, actor_role,
    action, entity_type, entity_id, summary, metadata
  )
  VALUES (
    v_id, '', '', p_actor_uid, COALESCE(p_actor_email, 'system'),
    COALESCE(p_actor_role, 'system'), p_action, p_entity_type,
    COALESCE(p_entity_id, ''), p_summary, COALESCE(p_metadata, '{}'::jsonb)
  );
  RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION public._write_audit_internal(uuid, text, text, text, text, text, text, jsonb) FROM PUBLIC, anon, authenticated;

-- Restricted client-callable RPC for auditable session/security events
-- (only allows specific controlled event categories; actor identity is derived from auth.uid())
CREATE OR REPLACE FUNCTION public.log_security_audit_event(
  p_action text,
  p_entity_type text,
  p_entity_id text DEFAULT '',
  p_summary text DEFAULT '',
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_email text;
  v_role text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Authentication required for audit logging.';
  END IF;

  IF p_action NOT IN (
    'AUTH_LOGIN_SUCCESS',
    'AUTH_LOGOUT',
    'AUTH_MFA_ENROLLED',
    'AUTH_MFA_VERIFIED',
    'AUTH_PASSWORD_CHANGED',
    'PIN_LOCK_ACTIVATED',
    'PIN_LOCKOUT_WIPE',
    'BACKUP_EXPORTED',
    'BACKUP_RESTORED'
  ) THEN
    RAISE EXCEPTION 'Unsupported client security audit action: %', p_action;
  END IF;

  SELECT COALESCE(p.email, auth.jwt() ->> 'email', v_uid::text), COALESCE(p.role, 'unknown')
  INTO v_email, v_role
  FROM public.profiles p
  WHERE p.id = v_uid;

  RETURN public._write_audit_internal(
    v_uid,
    COALESCE(v_email, auth.jwt() ->> 'email', 'unknown'),
    COALESCE(v_role, 'unknown'),
    p_action,
    COALESCE(NULLIF(trim(p_entity_type), ''), 'session'),
    COALESCE(p_entity_id, ''),
    COALESCE(NULLIF(trim(p_summary), ''), p_action),
    COALESCE(p_metadata, '{}'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.log_security_audit_event(text, text, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.log_security_audit_event(text, text, text, text, jsonb) TO authenticated;

-- Audit chain verifier (verifies every row's prev_hash and sha256 digest)
CREATE OR REPLACE FUNCTION public.verify_audit_chain()
RETURNS TABLE (
  is_valid boolean,
  total_rows bigint,
  broken_seq bigint,
  detail text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_role text;
  v_rec record;
  v_expected_prev text := 'GENESIS';
  v_expected_hash text;
  v_count bigint := 0;
BEGIN
  -- Allow postgres/service_role (when auth.uid() IS NULL in SQL Editor/tests)
  -- or authenticated active super_admin / general_manager / accountant.
  IF auth.uid() IS NOT NULL THEN
    v_role := public.current_role();
    IF v_role NOT IN ('super_admin', 'general_manager', 'accountant') THEN
      RAISE EXCEPTION 'Insufficient privileges to verify audit chain.';
    END IF;
  END IF;

  FOR v_rec IN
    SELECT *
    FROM public.audit_log
    ORDER BY seq ASC
  LOOP
    v_count := v_count + 1;

    IF v_rec.prev_hash IS DISTINCT FROM v_expected_prev THEN
      RETURN QUERY SELECT
        false,
        v_count,
        v_rec.seq,
        format('Chain break at seq %s: expected prev_hash %s, found %s', v_rec.seq, v_expected_prev, v_rec.prev_hash);
      RETURN;
    END IF;

    v_expected_hash := public.compute_audit_row_hash(
      v_rec.prev_hash,
      v_rec.id,
      v_rec.actor_uid,
      v_rec.actor_email,
      v_rec.actor_role,
      v_rec.action,
      v_rec.entity_type,
      v_rec.entity_id,
      v_rec.summary,
      v_rec.metadata,
      v_rec.created_at
    );

    IF v_rec.row_hash IS DISTINCT FROM v_expected_hash THEN
      RETURN QUERY SELECT
        false,
        v_count,
        v_rec.seq,
        format('Hash mismatch (tampering detected) at seq %s', v_rec.seq);
      RETURN;
    END IF;

    v_expected_prev := v_rec.row_hash;
  END LOOP;

  RETURN QUERY SELECT true, v_count, NULL::bigint, 'All audit log entries verified intact.'::text;
END;
$$;

REVOKE ALL ON FUNCTION public.verify_audit_chain() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_audit_chain() TO authenticated;

-- ----------------------------------------------------------------------------
-- 4. Automatic Triggers Logging Role Changes, Price/Cost Edits, Period Locks & Deletes
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._audit_actor_info()
RETURNS TABLE (actor_uid uuid, actor_email text, actor_role text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    auth.uid() AS actor_uid,
    COALESCE((SELECT p.email FROM public.profiles p WHERE p.id = auth.uid()), auth.jwt() ->> 'email', 'system') AS actor_email,
    COALESCE((SELECT p.role FROM public.profiles p WHERE p.id = auth.uid()), 'system') AS actor_role;
$$;

-- Profiles: role/status/password requirement changes
CREATE OR REPLACE FUNCTION public.trg_audit_profile_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_actor record;
BEGIN
  SELECT * INTO v_actor FROM public._audit_actor_info();

  IF TG_OP = 'INSERT' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'USER_PROFILE_CREATED', 'profile', NEW.id::text,
      format('Created staff profile %s with role %s', COALESCE(NEW.email, NEW.display_name), NEW.role),
      jsonb_build_object('role', NEW.role, 'status', NEW.status)
    );
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.role IS DISTINCT FROM OLD.role OR NEW.status IS DISTINCT FROM OLD.status THEN
      PERFORM public._write_audit_internal(
        v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
        'USER_ROLE_STATUS_CHANGED', 'profile', NEW.id::text,
        format('Updated %s: role %s -> %s, status %s -> %s', COALESCE(NEW.email, NEW.display_name), OLD.role, NEW.role, OLD.status, NEW.status),
        jsonb_build_object('old_role', OLD.role, 'new_role', NEW.role, 'old_status', OLD.status, 'new_status', NEW.status)
      );
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'USER_PROFILE_DELETED', 'profile', OLD.id::text,
      format('Deleted staff profile %s', COALESCE(OLD.email, OLD.display_name)),
      jsonb_build_object('role', OLD.role)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_profiles ON public.profiles;
CREATE TRIGGER trg_audit_profiles
  AFTER INSERT OR UPDATE OR DELETE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.trg_audit_profile_changes();

-- Products: price/cost edits & deletions
CREATE OR REPLACE FUNCTION public.trg_audit_product_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_actor record;
BEGIN
  SELECT * INTO v_actor FROM public._audit_actor_info();

  IF TG_OP = 'UPDATE' THEN
    IF NEW.purchase_cost_etb IS DISTINCT FROM OLD.purchase_cost_etb
       OR NEW.landed_cost_etb IS DISTINCT FROM OLD.landed_cost_etb
       OR NEW.selling_price_etb IS DISTINCT FROM OLD.selling_price_etb THEN
      PERFORM public._write_audit_internal(
        v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
        'PRODUCT_PRICE_COST_UPDATED', 'product', NEW.id::text,
        format('Updated pricing/cost for %s (%s)', NEW.name, NEW.model_number),
        jsonb_build_object(
          'old_purchase_cost', OLD.purchase_cost_etb,
          'new_purchase_cost', NEW.purchase_cost_etb,
          'old_landed_cost', OLD.landed_cost_etb,
          'new_landed_cost', NEW.landed_cost_etb,
          'old_selling_price', OLD.selling_price_etb,
          'new_selling_price', NEW.selling_price_etb
        )
      );
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'PRODUCT_DELETED', 'product', OLD.id::text,
      format('Deleted product %s (%s)', OLD.name, OLD.model_number),
      jsonb_build_object('model_number', OLD.model_number)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_products ON public.products;
CREATE TRIGGER trg_audit_products
  AFTER UPDATE OR DELETE ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.trg_audit_product_changes();

-- Settings: VAT rate & accounting period locks
CREATE OR REPLACE FUNCTION public.trg_audit_settings_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_actor record;
BEGIN
  SELECT * INTO v_actor FROM public._audit_actor_info();

  IF TG_OP = 'UPDATE' THEN
    IF NEW.vat_rate_percent IS DISTINCT FROM OLD.vat_rate_percent
       OR NEW.period_lock_before IS DISTINCT FROM OLD.period_lock_before
       OR NEW.max_unapproved_discount_percent IS DISTINCT FROM OLD.max_unapproved_discount_percent THEN
      PERFORM public._write_audit_internal(
        v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
        CASE
          WHEN NEW.period_lock_before IS DISTINCT FROM OLD.period_lock_before THEN 'ACCOUNTING_PERIOD_LOCK_UPDATED'
          ELSE 'FINANCIAL_SETTINGS_UPDATED'
        END,
        'settings', NEW.id::text,
        format('Updated settings: VAT %s%% -> %s%%, lock %s -> %s',
          OLD.vat_rate_percent, NEW.vat_rate_percent,
          COALESCE(OLD.period_lock_before::text, 'none'), COALESCE(NEW.period_lock_before::text, 'none')
        ),
        jsonb_build_object(
          'old_vat', OLD.vat_rate_percent,
          'new_vat', NEW.vat_rate_percent,
          'old_lock', OLD.period_lock_before,
          'new_lock', NEW.period_lock_before
        )
      );
    END IF;
    RETURN NEW;
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_settings ON public.settings;
CREATE TRIGGER trg_audit_settings
  AFTER UPDATE ON public.settings
  FOR EACH ROW EXECUTE FUNCTION public.trg_audit_settings_changes();

-- Sales: discount approvals & deletions
CREATE OR REPLACE FUNCTION public.trg_audit_sales_security()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_actor record;
BEGIN
  SELECT * INTO v_actor FROM public._audit_actor_info();

  IF TG_OP = 'UPDATE' THEN
    IF NEW.discount_approved_by IS DISTINCT FROM OLD.discount_approved_by
       AND NEW.discount_approved_by IS NOT NULL THEN
      PERFORM public._write_audit_internal(
        v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
        'DISCOUNT_APPROVED', 'sale', NEW.id::text,
        format('Approved %s%% discount on sale %s', NEW.discount_percent, COALESCE(NEW.document_number, NEW.draft_token::text)),
        jsonb_build_object('discount_percent', NEW.discount_percent, 'approved_by', NEW.discount_approved_by)
      );
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'SALE_DELETED', 'sale', OLD.id::text,
      format('Deleted draft/sale %s', COALESCE(OLD.document_number, OLD.draft_token::text)),
      jsonb_build_object('status', OLD.status)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_audit_sales_sec ON public.sales;
CREATE TRIGGER trg_audit_sales_sec
  AFTER UPDATE OR DELETE ON public.sales
  FOR EACH ROW EXECUTE FUNCTION public.trg_audit_sales_security();

-- ----------------------------------------------------------------------------
-- 5. Server-Side Login Attempt Rate Limiting RPC (Anon-safe via hashed identifier)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.check_and_record_login_attempt(
  p_identifier text,
  p_action text DEFAULT 'check',
  p_succeeded boolean DEFAULT false
)
RETURNS TABLE (
  is_locked boolean,
  retry_after_seconds integer,
  failed_attempts integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_hash text;
  v_fails integer := 0;
  v_latest timestamptz;
  v_window interval := interval '15 minutes';
  v_lock_seconds integer := 300;
  v_elapsed integer;
BEGIN
  v_hash := encode(digest(lower(trim(COALESCE(p_identifier, ''))), 'sha256'), 'hex');

  IF p_action = 'record' THEN
    INSERT INTO public.auth_login_attempts (identifier_hash, succeeded)
    VALUES (v_hash, p_succeeded);

    IF p_succeeded THEN
      DELETE FROM public.auth_login_attempts
      WHERE identifier_hash = v_hash AND succeeded = false;
    END IF;
  END IF;

  SELECT count(*)::integer, max(attempted_at)
  INTO v_fails, v_latest
  FROM public.auth_login_attempts
  WHERE identifier_hash = v_hash
    AND succeeded = false
    AND attempted_at > (now() - v_window);

  IF v_fails >= 5 AND v_latest IS NOT NULL THEN
    v_elapsed := EXTRACT(EPOCH FROM (now() - v_latest))::integer;
    IF v_elapsed < v_lock_seconds THEN
      RETURN QUERY SELECT true, (v_lock_seconds - v_elapsed), v_fails;
      RETURN;
    END IF;
  END IF;

  RETURN QUERY SELECT false, 0, v_fails;
END;
$$;

REVOKE ALL ON FUNCTION public.check_and_record_login_attempt(text, text, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.check_and_record_login_attempt(text, text, boolean) TO anon, authenticated;

-- Helper RPC to check if initial workspace bootstrap has completed (safe minimal boolean)
CREATE OR REPLACE FUNCTION public.is_workspace_configured()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.companies WHERE is_configured = true
  ) AND EXISTS (
    SELECT 1 FROM public.profiles WHERE role = 'super_admin' AND status = 'active'
  );
$$;

REVOKE ALL ON FUNCTION public.is_workspace_configured() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_workspace_configured() TO anon, authenticated;
