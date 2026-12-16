-- ============================================================================
-- BEU ERP - Phase 3 Migration 009: Security Definer Hardening (SET search_path = '')
-- & Offline Draft Idempotency Key Support
-- Idempotent: Safe to re-run in the Supabase SQL Editor.
-- ============================================================================

CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
DO $$
BEGIN
  ALTER EXTENSION pgcrypto SET SCHEMA extensions;
EXCEPTION
  WHEN OTHERS THEN NULL;
END;
$$;

-- ----------------------------------------------------------------------------
-- 1. Offline Draft Upload Idempotency Key on public.sales
-- ----------------------------------------------------------------------------
ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS client_idempotency_key text;

CREATE UNIQUE INDEX IF NOT EXISTS idx_sales_user_idempotency_key
  ON public.sales(registered_by_uid, client_idempotency_key)
  WHERE client_idempotency_key IS NOT NULL;

-- ----------------------------------------------------------------------------
-- 2. Re-create ALL Phase 1 & Phase 2 SECURITY DEFINER + Trigger Functions
--    with explicit SET search_path = '' and fully qualified object names
-- ----------------------------------------------------------------------------

-- [001] Field Encryption Helpers
CREATE OR REPLACE FUNCTION public._resolve_field_encryption_key()
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_key text;
BEGIN
  IF pg_catalog.to_regclass('vault.decrypted_secrets') IS NOT NULL THEN
    EXECUTE
      'SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = $1 ORDER BY created_at DESC LIMIT 1'
      INTO v_key
      USING 'erp_field_encryption_key';
  END IF;

  IF v_key IS NULL OR pg_catalog.length(pg_catalog.btrim(v_key)) = 0 THEN
    v_key := pg_catalog.current_setting('app.field_encryption_key', true);
  END IF;

  RETURN NULLIF(pg_catalog.btrim(v_key), '');
END;
$$;

CREATE OR REPLACE FUNCTION public.encrypt_pii(plaintext text)
RETURNS bytea
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_clean text;
  v_key text;
BEGIN
  v_clean := NULLIF(pg_catalog.btrim(COALESCE(plaintext, '')), '');
  IF v_clean IS NULL THEN
    RETURN NULL;
  END IF;

  v_key := public._resolve_field_encryption_key();
  IF v_key IS NULL THEN
    RAISE EXCEPTION 'ERP_FIELD_ENCRYPTION_KEY is not configured in Supabase Vault or server settings.';
  END IF;

  RETURN extensions.pgp_sym_encrypt(v_clean, v_key, 'cipher-algo=aes256');
END;
$$;

CREATE OR REPLACE FUNCTION public.decrypt_pii(ciphertext bytea)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_key text;
BEGIN
  IF ciphertext IS NULL THEN
    RETURN NULL;
  END IF;

  v_key := public._resolve_field_encryption_key();
  IF v_key IS NULL THEN
    RETURN NULL;
  END IF;

  RETURN extensions.pgp_sym_decrypt(ciphertext, v_key);
EXCEPTION
  WHEN OTHERS THEN
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public._resolve_field_encryption_key() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.encrypt_pii(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.decrypt_pii(bytea) FROM PUBLIC, anon;

CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

-- [002] Role & MFA Helpers
CREATE OR REPLACE FUNCTION public.current_role()
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p.role
  FROM public.profiles p
  WHERE p.id = auth.uid()
    AND p.status = 'active'
  LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.is_active_staff()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.id = auth.uid()
      AND p.status = 'active'
  );
$$;

CREATE OR REPLACE FUNCTION public.requires_mfa_role(p_role text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT COALESCE(p_role, '') IN ('super_admin', 'general_manager', 'accountant');
$$;

CREATE OR REPLACE FUNCTION public.is_mfa_aal2()
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT COALESCE(auth.jwt() ->> 'aal', 'aal1') = 'aal2';
$$;

REVOKE ALL ON FUNCTION public.current_role() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.current_role() TO authenticated;
REVOKE ALL ON FUNCTION public.is_active_staff() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_active_staff() TO authenticated;
REVOKE ALL ON FUNCTION public.requires_mfa_role(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.requires_mfa_role(text) TO authenticated;
REVOKE ALL ON FUNCTION public.is_mfa_aal2() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_mfa_aal2() TO authenticated;

-- [003] Audit Log Hash Chain & Security RPCs
CREATE OR REPLACE FUNCTION public.prevent_audit_log_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'audit_log is strictly append-only; UPDATE and DELETE are forbidden.';
END;
$$;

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
SET search_path = ''
AS $$
  SELECT pg_catalog.encode(
    extensions.digest(
      pg_catalog.concat_ws(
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
        pg_catalog.to_char(p_created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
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
SET search_path = ''
AS $$
DECLARE
  v_prev_hash text;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(72819401);

  IF NEW.id IS NULL THEN
    NEW.id := pg_catalog.gen_random_uuid();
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
SET search_path = ''
AS $$
DECLARE
  v_id uuid := pg_catalog.gen_random_uuid();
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
SET search_path = ''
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
    COALESCE(NULLIF(pg_catalog.btrim(p_entity_type), ''), 'session'),
    COALESCE(p_entity_id, ''),
    COALESCE(NULLIF(pg_catalog.btrim(p_summary), ''), p_action),
    COALESCE(p_metadata, '{}'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.log_security_audit_event(text, text, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.log_security_audit_event(text, text, text, text, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.verify_audit_chain()
RETURNS TABLE (
  is_valid boolean,
  total_rows bigint,
  broken_seq bigint,
  detail text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_role text;
  v_rec record;
  v_expected_prev text := 'GENESIS';
  v_expected_hash text;
  v_count bigint := 0;
BEGIN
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
        pg_catalog.format('Chain break at seq %s: expected prev_hash %s, found %s', v_rec.seq, v_expected_prev, v_rec.prev_hash);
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
        pg_catalog.format('Hash mismatch (tampering detected) at seq %s', v_rec.seq);
      RETURN;
    END IF;

    v_expected_prev := v_rec.row_hash;
  END LOOP;

  RETURN QUERY SELECT true, v_count, NULL::bigint, 'All audit log entries verified intact.'::text;
END;
$$;

REVOKE ALL ON FUNCTION public.verify_audit_chain() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.verify_audit_chain() TO authenticated;

CREATE OR REPLACE FUNCTION public._audit_actor_info()
RETURNS TABLE (actor_uid uuid, actor_email text, actor_role text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT
    auth.uid() AS actor_uid,
    COALESCE((SELECT p.email FROM public.profiles p WHERE p.id = auth.uid()), auth.jwt() ->> 'email', 'system') AS actor_email,
    COALESCE((SELECT p.role FROM public.profiles p WHERE p.id = auth.uid()), 'system') AS actor_role;
$$;

CREATE OR REPLACE FUNCTION public.trg_audit_profile_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor record;
BEGIN
  SELECT * INTO v_actor FROM public._audit_actor_info();

  IF TG_OP = 'INSERT' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'USER_PROFILE_CREATED', 'profile', NEW.id::text,
      pg_catalog.format('Created staff profile %s with role %s', COALESCE(NEW.email, NEW.display_name), NEW.role),
      pg_catalog.jsonb_build_object('role', NEW.role, 'status', NEW.status)
    );
    RETURN NEW;
  ELSIF TG_OP = 'UPDATE' THEN
    IF NEW.role IS DISTINCT FROM OLD.role OR NEW.status IS DISTINCT FROM OLD.status THEN
      PERFORM public._write_audit_internal(
        v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
        'USER_ROLE_STATUS_CHANGED', 'profile', NEW.id::text,
        pg_catalog.format('Updated %s: role %s -> %s, status %s -> %s', COALESCE(NEW.email, NEW.display_name), OLD.role, NEW.role, OLD.status, NEW.status),
        pg_catalog.jsonb_build_object('old_role', OLD.role, 'new_role', NEW.role, 'old_status', OLD.status, 'new_status', NEW.status)
      );
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'USER_PROFILE_DELETED', 'profile', OLD.id::text,
      pg_catalog.format('Deleted staff profile %s', COALESCE(OLD.email, OLD.display_name)),
      pg_catalog.jsonb_build_object('role', OLD.role)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.trg_audit_product_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
        pg_catalog.format('Updated pricing/cost for %s (%s)', NEW.name, NEW.model_number),
        pg_catalog.jsonb_build_object(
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
      pg_catalog.format('Deleted product %s (%s)', OLD.name, OLD.model_number),
      pg_catalog.jsonb_build_object('model_number', OLD.model_number)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.trg_audit_settings_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
        pg_catalog.format('Updated settings: VAT %s%% -> %s%%, lock %s -> %s',
          OLD.vat_rate_percent, NEW.vat_rate_percent,
          COALESCE(OLD.period_lock_before::text, 'none'), COALESCE(NEW.period_lock_before::text, 'none')
        ),
        pg_catalog.jsonb_build_object(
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

CREATE OR REPLACE FUNCTION public.trg_audit_sales_security()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
        pg_catalog.format('Approved %s%% discount on sale %s', NEW.discount_percent, COALESCE(NEW.document_number, NEW.draft_token::text)),
        pg_catalog.jsonb_build_object('discount_percent', NEW.discount_percent, 'approved_by', NEW.discount_approved_by)
      );
    END IF;
    RETURN NEW;
  ELSIF TG_OP = 'DELETE' THEN
    PERFORM public._write_audit_internal(
      v_actor.actor_uid, v_actor.actor_email, v_actor.actor_role,
      'SALE_DELETED', 'sale', OLD.id::text,
      pg_catalog.format('Deleted draft/sale %s', COALESCE(OLD.document_number, OLD.draft_token::text)),
      pg_catalog.jsonb_build_object('status', OLD.status)
    );
    RETURN OLD;
  END IF;
  RETURN NULL;
END;
$$;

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
SET search_path = ''
AS $$
DECLARE
  v_hash text;
  v_fails integer := 0;
  v_latest timestamptz;
  v_window interval := interval '15 minutes';
  v_lock_seconds integer := 300;
  v_elapsed integer;
BEGIN
  v_hash := pg_catalog.encode(
    extensions.digest(pg_catalog.lower(pg_catalog.btrim(COALESCE(p_identifier, ''))), 'sha256'),
    'hex'
  );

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

CREATE OR REPLACE FUNCTION public.is_workspace_configured()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.companies WHERE is_configured = true
  ) AND EXISTS (
    SELECT 1 FROM public.profiles WHERE role = 'super_admin' AND status = 'active'
  );
$$;

REVOKE ALL ON FUNCTION public.is_workspace_configured() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.is_workspace_configured() TO anon, authenticated;

-- [004] Ledger Stock & Warehouse Functions
CREATE OR REPLACE FUNCTION public.prevent_stock_movement_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'stock_movements is strictly append-only; UPDATE and DELETE are forbidden.';
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_stock_movement_balance()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_on_hand integer;
  v_reserved integer;
BEGIN
  SELECT
    COALESCE(SUM(CASE
      WHEN movement_type IN ('receive', 'transfer_in', 'transfer_out', 'adjustment', 'sale', 'return')
      THEN quantity_delta ELSE 0 END), 0)::integer,
    COALESCE(SUM(CASE
      WHEN movement_type IN ('reserve', 'release')
      THEN quantity_delta ELSE 0 END), 0)::integer
  INTO v_on_hand, v_reserved
  FROM public.stock_movements
  WHERE product_id = NEW.product_id
    AND warehouse_id = NEW.warehouse_id;

  IF v_on_hand < 0 THEN
    RAISE EXCEPTION 'NEGATIVE_STOCK_BLOCKED: Insufficient physical stock in warehouse for product %', NEW.product_id;
  END IF;

  IF v_reserved < 0 THEN
    RAISE EXCEPTION 'INSUFFICIENT_RESERVED_STOCK: Cannot release more units than currently reserved';
  END IF;

  IF v_on_hand < v_reserved THEN
    RAISE EXCEPTION 'INSUFFICIENT_AVAILABLE_STOCK: Available stock cannot drop below reserved stock (% on hand, % reserved)', v_on_hand, v_reserved;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.refresh_stock_summary_mv()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  REFRESH MATERIALIZED VIEW public.product_stock_summary_mv;
EXCEPTION
  WHEN OTHERS THEN
    NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.refresh_stock_summary_mv() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refresh_stock_summary_mv() TO authenticated;

CREATE OR REPLACE FUNCTION public._resolve_warehouse_id(p_warehouse_ref text)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_wh_id uuid;
  v_clean text := pg_catalog.btrim(COALESCE(p_warehouse_ref, ''));
BEGIN
  IF v_clean <> '' THEN
    BEGIN
      v_wh_id := v_clean::uuid;
      SELECT id INTO v_wh_id FROM public.warehouses WHERE id = v_wh_id AND is_active = true LIMIT 1;
      IF v_wh_id IS NOT NULL THEN
        RETURN v_wh_id;
      END IF;
    EXCEPTION WHEN invalid_text_representation THEN
      v_wh_id := NULL;
    END;

    SELECT id INTO v_wh_id
    FROM public.warehouses
    WHERE is_active = true
      AND (pg_catalog.lower(name) = pg_catalog.lower(v_clean) OR pg_catalog.lower(code) = pg_catalog.lower(v_clean))
    LIMIT 1;
    IF v_wh_id IS NOT NULL THEN
      RETURN v_wh_id;
    END IF;
  END IF;

  SELECT id INTO v_wh_id FROM public.warehouses WHERE is_active = true ORDER BY created_at ASC LIMIT 1;
  RETURN v_wh_id;
END;
$$;

REVOKE ALL ON FUNCTION public._resolve_warehouse_id(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.register_product_and_opening_stock(
  p_equipment_type text,
  p_name text,
  p_brand text,
  p_model_number text,
  p_category text,
  p_specifications text DEFAULT '',
  p_power_kva numeric DEFAULT 0,
  p_fuel_type text DEFAULT 'Diesel',
  p_manufacturer text DEFAULT '',
  p_purchase_cost_etb numeric DEFAULT 0,
  p_selling_price_etb numeric DEFAULT 0,
  p_min_stock_level integer DEFAULT 1,
  p_is_serialized boolean DEFAULT true,
  p_warehouse_ref text DEFAULT 'Kaliti Main Hub',
  p_image_url text DEFAULT '',
  p_opening_qty integer DEFAULT 0,
  p_serial_numbers text[] DEFAULT '{}'::text[]
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_wh_id uuid;
  v_product_id uuid;
  v_serial_text text;
  v_serial_id uuid;
  v_clean_serials text[];
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Active staff authentication required.';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Role % cannot register equipment models.', v_role;
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED: Two-factor authentication required.';
  END IF;

  IF p_opening_qty < 0 THEN
    RAISE EXCEPTION 'INVALID_QUANTITY: Opening quantity cannot be negative.';
  END IF;

  v_wh_id := public._resolve_warehouse_id(p_warehouse_ref);
  IF v_wh_id IS NULL THEN
    RAISE EXCEPTION 'WAREHOUSE_NOT_FOUND';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  INSERT INTO public.products (
    equipment_type, name, brand, model_number, category, specifications,
    power_kva, fuel_type, manufacturer, purchase_cost_etb, landed_cost_etb,
    selling_price_etb, min_stock_level, is_serialized, default_warehouse_id,
    image_url, created_by_uid
  )
  VALUES (
    COALESCE(NULLIF(pg_catalog.btrim(p_equipment_type), ''), 'Generator'),
    pg_catalog.btrim(p_name),
    pg_catalog.btrim(p_brand),
    pg_catalog.upper(pg_catalog.btrim(p_model_number)),
    pg_catalog.btrim(p_category),
    COALESCE(p_specifications, ''),
    GREATEST(0, COALESCE(p_power_kva, 0)),
    COALESCE(NULLIF(pg_catalog.btrim(p_fuel_type), ''), 'Diesel'),
    COALESCE(pg_catalog.btrim(p_manufacturer), ''),
    GREATEST(0, COALESCE(p_purchase_cost_etb, 0)),
    GREATEST(0, COALESCE(p_purchase_cost_etb, 0)),
    GREATEST(0, COALESCE(p_selling_price_etb, 0)),
    GREATEST(0, COALESCE(p_min_stock_level, 0)),
    COALESCE(p_is_serialized, true),
    v_wh_id,
    COALESCE(p_image_url, ''),
    v_uid
  )
  RETURNING id INTO v_product_id;

  IF p_opening_qty > 0 THEN
    IF COALESCE(p_is_serialized, true) THEN
      SELECT ARRAY(
        SELECT DISTINCT pg_catalog.upper(pg_catalog.btrim(x))
        FROM pg_catalog.unnest(COALESCE(p_serial_numbers, '{}'::text[])) AS x
        WHERE pg_catalog.btrim(x) <> ''
      ) INTO v_clean_serials;

      IF COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) <> p_opening_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH: Serial count must match opening quantity %.', p_opening_qty;
      END IF;

      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        INSERT INTO public.serial_numbers (
          serial_no, product_id, warehouse_id, status, purchase_cost_etb, notes, created_by_uid
        )
        VALUES (
          v_serial_text, v_product_id, v_wh_id, 'in_stock',
          GREATEST(0, COALESCE(p_purchase_cost_etb, 0)), 'Opening stock intake', v_uid
        )
        RETURNING id INTO v_serial_id;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, performed_by_uid
        )
        VALUES (
          v_product_id, v_wh_id, v_serial_id, 'receive', 1,
          'Initial equipment registration intake', 'OPENING-STOCK', v_uid
        );
      END LOOP;
    ELSE
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, performed_by_uid
      )
      VALUES (
        v_product_id, v_wh_id, 'receive', p_opening_qty,
        'Initial equipment registration intake', 'OPENING-STOCK', v_uid
      );
    END IF;
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'PRODUCT_REGISTERED', 'product', v_product_id::text,
    pg_catalog.format('Registered %s (%s) with opening qty %s', pg_catalog.btrim(p_name), pg_catalog.upper(pg_catalog.btrim(p_model_number)), p_opening_qty),
    pg_catalog.jsonb_build_object('model_number', pg_catalog.upper(pg_catalog.btrim(p_model_number)), 'opening_qty', p_opening_qty)
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN v_product_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.execute_stock_movement(
  p_product_id uuid,
  p_movement_type text,
  p_quantity integer,
  p_warehouse_ref text DEFAULT NULL,
  p_to_warehouse_ref text DEFAULT NULL,
  p_serial_numbers text[] DEFAULT '{}'::text[],
  p_reason text DEFAULT '',
  p_reference_code text DEFAULT '',
  p_document_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_prod public.products%ROWTYPE;
  v_src_wh uuid;
  v_dst_wh uuid;
  v_clean_reason text := pg_catalog.btrim(COALESCE(p_reason, ''));
  v_clean_ref text := pg_catalog.btrim(COALESCE(p_reference_code, ''));
  v_serial_text text;
  v_serial_rec public.serial_numbers%ROWTYPE;
  v_clean_serials text[];
  v_abs_qty integer := pg_catalog.abs(COALESCE(p_quantity, 0));
  v_doc_id uuid := COALESCE(p_document_id, pg_catalog.gen_random_uuid());
  v_on_hand integer;
  v_reserved integer;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED: Active staff authentication required.';
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED: Two-factor authentication required.';
  END IF;

  IF v_clean_reason = '' THEN
    RAISE EXCEPTION 'REASON_REQUIRED';
  END IF;

  IF p_quantity IS NULL OR p_quantity = 0 THEN
    RAISE EXCEPTION 'INVALID_QUANTITY';
  END IF;

  IF p_movement_type IN ('receive', 'transfer') THEN
    IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager', 'warehouse_employee') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF p_quantity < 0 THEN
      RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;
  ELSIF p_movement_type = 'adjustment' THEN
    IF v_role NOT IN ('super_admin', 'general_manager', 'warehouse_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
  ELSIF p_movement_type IN ('reserve', 'release') THEN
    IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson', 'warehouse_manager') THEN
      RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
    END IF;
    IF p_quantity < 0 THEN
      RAISE EXCEPTION 'INVALID_QUANTITY';
    END IF;
  ELSE
    RAISE EXCEPTION 'INVALID_MOVEMENT_TYPE: %', p_movement_type;
  END IF;

  SELECT * INTO v_prod FROM public.products WHERE id = p_product_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  v_src_wh := CASE
    WHEN pg_catalog.btrim(COALESCE(p_warehouse_ref, '')) <> '' THEN public._resolve_warehouse_id(p_warehouse_ref)
    ELSE COALESCE(v_prod.default_warehouse_id, public._resolve_warehouse_id('Kaliti Main Hub'))
  END;

  SELECT ARRAY(
    SELECT DISTINCT pg_catalog.upper(pg_catalog.btrim(x))
    FROM pg_catalog.unnest(COALESCE(p_serial_numbers, '{}'::text[])) AS x
    WHERE pg_catalog.btrim(x) <> ''
  ) INTO v_clean_serials;

  IF p_movement_type = 'receive' THEN
    IF v_prod.is_serialized THEN
      IF COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        INSERT INTO public.serial_numbers (
          serial_no, product_id, warehouse_id, status, purchase_cost_etb, notes, created_by_uid
        )
        VALUES (
          v_serial_text, v_prod.id, v_src_wh, 'in_stock',
          COALESCE(NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb),
          v_clean_reason, v_uid
        )
        RETURNING * INTO v_serial_rec;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_src_wh, v_serial_rec.id, 'receive', 1,
          v_clean_reason, v_clean_ref, v_doc_id, v_uid
        );
      END LOOP;
    ELSE
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_src_wh, 'receive', v_abs_qty,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
    END IF;

  ELSIF p_movement_type = 'transfer' THEN
    v_dst_wh := public._resolve_warehouse_id(p_to_warehouse_ref);
    IF v_dst_wh IS NULL THEN
      RAISE EXCEPTION 'DESTINATION_REQUIRED';
    END IF;
    IF v_dst_wh = v_src_wh AND NOT v_prod.is_serialized THEN
      RAISE EXCEPTION 'SAME_WAREHOUSE';
    END IF;

    IF v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_clean_serials, 1) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        SELECT * INTO v_serial_rec
        FROM public.serial_numbers
        WHERE serial_no = v_serial_text AND product_id = v_prod.id
        FOR UPDATE;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND';
        END IF;
        IF v_serial_rec.status <> 'in_stock' THEN
          IF v_serial_rec.status = 'reserved' THEN
            RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
          END IF;
          RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE';
        END IF;
        IF v_serial_rec.warehouse_id = v_dst_wh THEN
          RAISE EXCEPTION 'SAME_WAREHOUSE';
        END IF;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, target_warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_serial_rec.warehouse_id, v_dst_wh, v_serial_rec.id, 'transfer_out', -1,
          v_clean_reason, v_clean_ref, v_doc_id, v_uid
        );

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, target_warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_dst_wh, v_serial_rec.warehouse_id, v_serial_rec.id, 'transfer_in', 1,
          v_clean_reason, v_clean_ref, v_doc_id, v_uid
        );

        UPDATE public.serial_numbers
        SET warehouse_id = v_dst_wh, updated_at = now()
        WHERE id = v_serial_rec.id;
      END LOOP;
    ELSE
      IF v_dst_wh = v_src_wh THEN
        RAISE EXCEPTION 'SAME_WAREHOUSE';
      END IF;
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, target_warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_src_wh, v_dst_wh, 'transfer_out', -v_abs_qty,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, target_warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_dst_wh, v_src_wh, 'transfer_in', v_abs_qty,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
    END IF;

  ELSIF p_movement_type = 'adjustment' THEN
    IF p_quantity > 0 AND v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_clean_serials, 1) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        INSERT INTO public.serial_numbers (
          serial_no, product_id, warehouse_id, status, purchase_cost_etb, notes, created_by_uid
        )
        VALUES (
          v_serial_text, v_prod.id, v_src_wh, 'in_stock',
          COALESCE(NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb),
          v_clean_reason, v_uid
        )
        RETURNING * INTO v_serial_rec;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_src_wh, v_serial_rec.id, 'adjustment', 1,
          v_clean_reason, v_clean_ref, v_doc_id, v_uid
        );
      END LOOP;
    ELSIF p_quantity < 0 AND v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_clean_serials, 1) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        SELECT * INTO v_serial_rec
        FROM public.serial_numbers
        WHERE serial_no = v_serial_text AND product_id = v_prod.id
        FOR UPDATE;

        IF NOT FOUND OR v_serial_rec.status <> 'in_stock' THEN
          RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE';
        END IF;

        UPDATE public.serial_numbers
        SET status = 'damaged', notes = v_clean_reason, updated_at = now()
        WHERE id = v_serial_rec.id;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_serial_rec.warehouse_id, v_serial_rec.id, 'adjustment', -1,
          v_clean_reason, v_clean_ref, v_doc_id, v_uid
        );
      END LOOP;
    ELSE
      IF p_quantity < 0 THEN
        SELECT warehouse_id, on_hand, reserved
        INTO v_src_wh, v_on_hand, v_reserved
        FROM public.stock_balance_by_warehouse
        WHERE product_id = v_prod.id AND available >= v_abs_qty
        ORDER BY (warehouse_id = v_src_wh) DESC, available DESC
        LIMIT 1;
        IF v_src_wh IS NULL THEN
          RAISE EXCEPTION 'NEGATIVE_STOCK_BLOCKED';
        END IF;
      END IF;

      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_src_wh, 'adjustment', p_quantity,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
    END IF;

  ELSIF p_movement_type = 'reserve' THEN
    IF v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_clean_serials, 1) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        SELECT id INTO v_serial_rec FROM public.serial_numbers
        WHERE serial_no = v_serial_text AND product_id = v_prod.id;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND';
        END IF;
        PERFORM public.reserve_serial(v_serial_rec.id, v_doc_id, NULL);
      END LOOP;
    ELSE
      SELECT warehouse_id
      INTO v_src_wh
      FROM public.stock_balance_by_warehouse
      WHERE product_id = v_prod.id AND available >= v_abs_qty
      ORDER BY (warehouse_id = v_src_wh) DESC, available DESC
      LIMIT 1;
      IF v_src_wh IS NULL THEN
        RAISE EXCEPTION 'INSUFFICIENT_AVAILABLE_STOCK';
      END IF;
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_src_wh, 'reserve', v_abs_qty,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
    END IF;

  ELSIF p_movement_type = 'release' THEN
    IF v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_clean_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_clean_serials, 1) <> v_abs_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_serial_text IN ARRAY v_clean_serials
      LOOP
        SELECT id INTO v_serial_rec FROM public.serial_numbers
        WHERE serial_no = v_serial_text AND product_id = v_prod.id;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND';
        END IF;
        PERFORM public.release_serial(v_serial_rec.id, NULL, v_clean_reason);
      END LOOP;
    ELSE
      SELECT warehouse_id
      INTO v_src_wh
      FROM public.stock_balance_by_warehouse
      WHERE product_id = v_prod.id AND reserved >= v_abs_qty
      ORDER BY (warehouse_id = v_src_wh) DESC, reserved DESC
      LIMIT 1;
      IF v_src_wh IS NULL THEN
        RAISE EXCEPTION 'INSUFFICIENT_RESERVED_STOCK';
      END IF;
      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_src_wh, 'release', -v_abs_qty,
        v_clean_reason, v_clean_ref, v_doc_id, v_uid
      );
    END IF;
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'STOCK_MOVEMENT_RECORDED', 'product', v_prod.id::text,
    pg_catalog.format('%s (%s) qty %s: %s', p_movement_type, v_prod.model_number, p_quantity, v_clean_reason),
    pg_catalog.jsonb_build_object('movement_type', p_movement_type, 'quantity', p_quantity, 'reference', v_clean_ref)
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN pg_catalog.jsonb_build_object(
    'ok', true,
    'product_id', v_prod.id,
    'movement_type', p_movement_type,
    'document_id', v_doc_id
  );
END;
$$;

-- [005] Serial Reservation RPCs
CREATE OR REPLACE FUNCTION public.reserve_serial(
  p_serial_id uuid,
  p_document_id uuid,
  p_expiry_hours integer DEFAULT NULL
)
RETURNS public.serial_numbers_public
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
  v_expires_at := now() + pg_catalog.make_interval(hours => v_hours);

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_serial
  FROM public.serial_numbers
  WHERE id = p_serial_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SERIAL_NOT_FOUND';
  END IF;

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
      pg_catalog.format('Auto-expired stale reservation for serial %s', v_serial.serial_no),
      pg_catalog.jsonb_build_object('serial_no', v_serial.serial_no, 'expired_doc_id', v_serial.reserved_doc_id)
    );

    v_serial.status := 'in_stock';
    v_serial.reserved_doc_id := NULL;
    v_serial.reserved_expires_at := NULL;
  END IF;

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

  IF v_serial.status = 'reserved' THEN
    RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
  END IF;

  IF v_serial.status <> 'in_stock' THEN
    RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE: Serial % has status %', v_serial.serial_no, v_serial.status;
  END IF;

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
    pg_catalog.format('Reserved until %s', pg_catalog.to_char(v_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI"Z"')),
    p_document_id::text, p_document_id, v_uid
  );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SERIAL_RESERVED', 'serial_number', v_updated.id::text,
    pg_catalog.format('Reserved serial %s for document %s', v_updated.serial_no, p_document_id),
    pg_catalog.jsonb_build_object('serial_no', v_updated.serial_no, 'document_id', p_document_id, 'expires_at', v_expires_at)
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

CREATE OR REPLACE FUNCTION public.release_serial(
  p_serial_id uuid,
  p_document_id uuid DEFAULT NULL,
  p_reason text DEFAULT 'Reservation released'
)
RETURNS public.serial_numbers_public
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
    COALESCE(NULLIF(pg_catalog.btrim(p_reason), ''), 'Reservation released'),
    COALESCE(v_serial.reserved_doc_id::text, ''),
    COALESCE(p_document_id, v_serial.reserved_doc_id), v_uid
  );

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SERIAL_RELEASED', 'serial_number', v_updated.id::text,
    pg_catalog.format('Released serial %s: %s', v_updated.serial_no, COALESCE(p_reason, 'Released')),
    pg_catalog.jsonb_build_object('serial_no', v_updated.serial_no)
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

CREATE OR REPLACE FUNCTION public.expire_stale_reservations()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
      pg_catalog.format('Expired %s stale serial reservation(s)', v_count),
      pg_catalog.jsonb_build_object('released_count', v_count)
    );
    PERFORM public.refresh_stock_summary_mv();
  END IF;

  RETURN v_count;
END;
$$;

-- [006] Financial Triggers, Customer, Idempotent Draft Upload, Finalize, Payment, Credit Note
CREATE OR REPLACE FUNCTION public.prevent_financial_doc_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION '% is strictly append-only; UPDATE and DELETE are forbidden.', TG_TABLE_NAME;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_sale_immutability()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_trusted_rpc boolean := pg_catalog.current_setting('app.trusted_sale_rpc', true) = 'true';
  v_allow_credit boolean := pg_catalog.current_setting('app.allow_credit_note_transition', true) = 'true';
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status IN ('finalized', 'credited') THEN
      RAISE EXCEPTION 'FINALIZED_INVOICE_IMMUTABLE: Finalized invoices cannot be deleted; issue a credit note instead.';
    END IF;
    RETURN OLD;
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NOT v_trusted_rpc AND (NEW.status <> 'draft' OR NEW.document_number IS NOT NULL) THEN
      RAISE EXCEPTION 'SERVER_FINALIZATION_REQUIRED: Invoices can only be finalized via finalize_invoice().';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status IN ('finalized', 'credited') THEN
    IF NOT v_trusted_rpc THEN
      RAISE EXCEPTION 'FINALIZED_INVOICE_IMMUTABLE: Finalized invoices are immutable; corrections require a credit note.';
    END IF;

    IF NEW.document_number IS DISTINCT FROM OLD.document_number
       OR NEW.doc_type IS DISTINCT FROM OLD.doc_type
       OR NEW.customer_id IS DISTINCT FROM OLD.customer_id
       OR NEW.subtotal_etb IS DISTINCT FROM OLD.subtotal_etb
       OR NEW.discount_percent IS DISTINCT FROM OLD.discount_percent
       OR NEW.tax_rate_percent IS DISTINCT FROM OLD.tax_rate_percent
       OR NEW.tax_amount_etb IS DISTINCT FROM OLD.tax_amount_etb
       OR NEW.total_amount_etb IS DISTINCT FROM OLD.total_amount_etb
       OR NEW.sold_by_uid IS DISTINCT FROM OLD.sold_by_uid
       OR NEW.finalized_at IS DISTINCT FROM OLD.finalized_at THEN
      RAISE EXCEPTION 'FINALIZED_INVOICE_IMMUTABLE: Finalized invoice amounts, customer, and number cannot be altered.';
    END IF;

    IF NEW.status IS DISTINCT FROM OLD.status THEN
      IF NOT (OLD.status = 'finalized' AND NEW.status = 'credited' AND v_allow_credit) THEN
        RAISE EXCEPTION 'FINALIZED_INVOICE_IMMUTABLE: Invalid status change from % to %.', OLD.status, NEW.status;
      END IF;
    END IF;
  ELSE
    IF NOT v_trusted_rpc AND (NEW.status <> 'draft' OR NEW.document_number IS NOT NULL) THEN
      RAISE EXCEPTION 'SERVER_FINALIZATION_REQUIRED: Use finalize_invoice() to assign invoice numbers.';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_sale_lines_immutability()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_sale_id uuid := COALESCE(NEW.sale_id, OLD.sale_id);
  v_status text;
  v_trusted_restore boolean := pg_catalog.current_setting('app.trusted_restore_rpc', true) = 'true';
BEGIN
  IF TG_OP = 'INSERT' AND v_trusted_restore THEN
    RETURN NEW;
  END IF;

  SELECT status INTO v_status FROM public.sales WHERE id = v_sale_id;
  IF v_status IN ('finalized', 'credited') THEN
    RAISE EXCEPTION 'FINALIZED_INVOICE_IMMUTABLE: Cannot modify line items of a finalized or credited invoice.';
  END IF;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_customer_secure(
  p_name text,
  p_customer_type text,
  p_tin_number text DEFAULT '',
  p_phone text DEFAULT '',
  p_email text DEFAULT '',
  p_address text DEFAULT '',
  p_credit_limit_etb numeric DEFAULT 0
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_clean_tin text := pg_catalog.regexp_replace(COALESCE(p_tin_number, ''), '\s+', '', 'g');
  v_clean_phone text := pg_catalog.btrim(COALESCE(p_phone, ''));
  v_tin_enc bytea := NULL;
  v_phone_enc bytea := NULL;
  v_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  IF pg_catalog.length(pg_catalog.btrim(COALESCE(p_name, ''))) < 2 THEN
    RAISE EXCEPTION 'CUSTOMER_NAME_REQUIRED';
  END IF;

  BEGIN
    IF v_clean_tin <> '' THEN
      v_tin_enc := public.encrypt_pii(v_clean_tin);
    END IF;
    IF v_clean_phone <> '' THEN
      v_phone_enc := public.encrypt_pii(v_clean_phone);
    END IF;
  EXCEPTION
    WHEN OTHERS THEN
      v_tin_enc := NULL;
      v_phone_enc := NULL;
  END;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  INSERT INTO public.customers (
    name, customer_type, tin_enc, tin_last4, phone_enc, phone_last4,
    email, address, credit_limit_etb, created_by_uid
  )
  VALUES (
    pg_catalog.btrim(p_name),
    COALESCE(NULLIF(pg_catalog.btrim(p_customer_type), ''), 'Corporate'),
    v_tin_enc,
    pg_catalog.right(v_clean_tin, 4),
    v_phone_enc,
    pg_catalog.right(pg_catalog.regexp_replace(v_clean_phone, '\D', '', 'g'), 4),
    pg_catalog.lower(pg_catalog.btrim(COALESCE(p_email, ''))),
    pg_catalog.btrim(COALESCE(p_address, '')),
    GREATEST(0, COALESCE(p_credit_limit_etb, 0)),
    v_uid
  )
  RETURNING id INTO v_id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'CUSTOMER_CREATED', 'customer', v_id::text,
    pg_catalog.format('Registered customer %s (%s)', pg_catalog.btrim(p_name), COALESCE(p_customer_type, 'Corporate')),
    pg_catalog.jsonb_build_object('credit_limit_etb', GREATEST(0, COALESCE(p_credit_limit_etb, 0)))
  );

  RETURN v_id;
END;
$$;

-- Drop ambiguous 10-arg save_sale_draft and replace with 11-arg idempotent version
DROP FUNCTION IF EXISTS public.save_sale_draft(
  text, uuid, jsonb, boolean, numeric, uuid, text, text, boolean, uuid
);

CREATE OR REPLACE FUNCTION public.save_sale_draft(
  p_doc_type text,
  p_customer_id uuid,
  p_items jsonb,
  p_apply_tax boolean DEFAULT true,
  p_discount_percent numeric DEFAULT 0,
  p_sold_by_uid uuid DEFAULT NULL,
  p_branch_code text DEFAULT 'HQ',
  p_notes text DEFAULT '',
  p_reserve_serials boolean DEFAULT false,
  p_draft_id uuid DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_seller_uid uuid;
  v_sale_id uuid;
  v_draft_token uuid;
  v_existing public.sales%ROWTYPE;
  v_idem_key text := NULLIF(pg_catalog.btrim(COALESCE(p_idempotency_key, '')), '');
  v_discount numeric(5,2) := LEAST(100, GREATEST(0, ROUND(COALESCE(p_discount_percent, 0), 2)));
  v_tax_rate numeric(5,2);
  v_subtotal numeric(14,2) := 0;
  v_discounted_sub numeric(14,2) := 0;
  v_tax_amount numeric(14,2) := 0;
  v_total numeric(14,2) := 0;
  v_expires_at timestamptz := NULL;
  v_approved_by uuid := NULL;
  v_item jsonb;
  v_prod public.products%ROWTYPE;
  v_qty integer;
  v_unit_price numeric(14,2);
  v_line_total numeric(14,2);
  v_wh_id uuid;
  v_serials text[];
  v_sn text;
  v_sn_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  -- Idempotent replay check for offline draft queue uploads
  IF p_draft_id IS NULL AND v_idem_key IS NOT NULL THEN
    SELECT * INTO v_existing
    FROM public.sales
    WHERE registered_by_uid = v_uid
      AND client_idempotency_key = v_idem_key
    LIMIT 1;

    IF FOUND THEN
      RETURN pg_catalog.jsonb_build_object(
        'id', v_existing.id,
        'draft_token', v_existing.draft_token,
        'status', v_existing.status,
        'subtotal_etb', v_existing.subtotal_etb,
        'discount_percent', v_existing.discount_percent,
        'tax_amount_etb', v_existing.tax_amount_etb,
        'total_amount_etb', v_existing.total_amount_etb,
        'expires_at', v_existing.expires_at,
        'idempotent_replay', true
      );
    END IF;
  END IF;

  IF p_doc_type NOT IN ('Invoice', 'Quotation') THEN
    RAISE EXCEPTION 'INVALID_DOC_TYPE';
  END IF;

  IF pg_catalog.jsonb_typeof(p_items) <> 'array' OR pg_catalog.jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'ITEMS_REQUIRED';
  END IF;

  PERFORM 1 FROM public.customers WHERE id = p_customer_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'CUSTOMER_NOT_FOUND';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  v_tax_rate := CASE WHEN COALESCE(p_apply_tax, true) THEN COALESCE(v_settings.vat_rate_percent, 15.00) ELSE 0 END;

  v_seller_uid := CASE
    WHEN v_role IN ('super_admin', 'general_manager', 'sales_manager') AND p_sold_by_uid IS NOT NULL
      THEN p_sold_by_uid
    ELSE v_uid
  END;

  IF v_discount > COALESCE(v_settings.max_unapproved_discount_percent, 5.00) THEN
    IF v_role IN ('super_admin', 'general_manager', 'sales_manager') THEN
      v_approved_by := v_uid;
    END IF;
  END IF;

  IF p_doc_type = 'Quotation' THEN
    v_expires_at := now() + pg_catalog.make_interval(hours => GREATEST(1, COALESCE(v_settings.quote_expiry_hours, 48)));
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);

  IF p_draft_id IS NOT NULL THEN
    SELECT id, draft_token INTO v_sale_id, v_draft_token
    FROM public.sales
    WHERE id = p_draft_id AND status = 'draft'
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'DRAFT_NOT_FOUND_OR_FINALIZED';
    END IF;
    DELETE FROM public.sale_lines WHERE sale_id = v_sale_id;
  ELSE
    v_sale_id := pg_catalog.gen_random_uuid();
    v_draft_token := pg_catalog.gen_random_uuid();
    INSERT INTO public.sales (
      id, draft_token, document_number, doc_type, status, customer_id,
      branch_code, sold_by_uid, registered_by_uid, expires_at, notes,
      client_idempotency_key
    )
    VALUES (
      v_sale_id, v_draft_token, NULL, p_doc_type, 'draft', p_customer_id,
      COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(p_branch_code)), ''), 'HQ'),
      v_seller_uid, v_uid, v_expires_at, COALESCE(pg_catalog.btrim(p_notes), ''),
      v_idem_key
    );
  END IF;

  FOR v_item IN SELECT * FROM pg_catalog.jsonb_array_elements(p_items)
  LOOP
    SELECT * INTO v_prod FROM public.products WHERE id = (v_item ->> 'productId')::uuid;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
    END IF;

    v_qty := GREATEST(1, COALESCE((v_item ->> 'quantity')::integer, 1));
    v_unit_price := GREATEST(0, ROUND(COALESCE((v_item ->> 'unitPriceEtb')::numeric, v_prod.selling_price_etb), 2));
    v_line_total := ROUND(v_qty * v_unit_price, 2);
    v_subtotal := ROUND(v_subtotal + v_line_total, 2);

    v_wh_id := CASE
      WHEN NULLIF(pg_catalog.btrim(COALESCE(v_item ->> 'warehouseId', '')), '') IS NOT NULL
        THEN public._resolve_warehouse_id(v_item ->> 'warehouseId')
      ELSE COALESCE(v_prod.default_warehouse_id, public._resolve_warehouse_id('Kaliti Main Hub'))
    END;

    SELECT ARRAY(
      SELECT DISTINCT pg_catalog.upper(pg_catalog.btrim(x))
      FROM pg_catalog.jsonb_array_elements_text(COALESCE(v_item -> 'serialNumbers', '[]'::jsonb)) AS x
      WHERE pg_catalog.btrim(x) <> ''
    ) INTO v_serials;

    INSERT INTO public.sale_lines (
      sale_id, product_id, warehouse_id, quantity, unit_price_etb,
      unit_cost_etb, serial_numbers, line_total_etb
    )
    VALUES (
      v_sale_id, v_prod.id, v_wh_id, v_qty, v_unit_price,
      COALESCE(NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb),
      pg_catalog.to_jsonb(COALESCE(v_serials, '{}'::text[])),
      v_line_total
    );

    IF COALESCE(p_reserve_serials, false) AND v_prod.is_serialized AND COALESCE(pg_catalog.array_length(v_serials, 1), 0) > 0 THEN
      IF pg_catalog.array_length(v_serials, 1) <> v_qty THEN
        RAISE EXCEPTION 'COUNT_MISMATCH';
      END IF;
      FOREACH v_sn IN ARRAY v_serials
      LOOP
        SELECT id INTO v_sn_id FROM public.serial_numbers WHERE serial_no = v_sn AND product_id = v_prod.id;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND';
        END IF;
        PERFORM public.reserve_serial(v_sn_id, v_sale_id, NULL);
      END LOOP;
    END IF;
  END LOOP;

  v_discounted_sub := ROUND(v_subtotal * (1 - v_discount / 100.0), 2);
  v_tax_amount := ROUND(v_discounted_sub * (v_tax_rate / 100.0), 2);
  v_total := ROUND(v_discounted_sub + v_tax_amount, 2);

  UPDATE public.sales
  SET doc_type = p_doc_type,
      customer_id = p_customer_id,
      branch_code = COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(p_branch_code)), ''), 'HQ'),
      subtotal_etb = v_subtotal,
      discount_percent = v_discount,
      discount_approved_by = v_approved_by,
      tax_rate_percent = v_tax_rate,
      tax_amount_etb = v_tax_amount,
      total_amount_etb = v_total,
      sold_by_uid = v_seller_uid,
      expires_at = v_expires_at,
      notes = COALESCE(pg_catalog.btrim(p_notes), ''),
      updated_at = now()
  WHERE id = v_sale_id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SALE_DRAFT_SAVED', 'sale', v_sale_id::text,
    pg_catalog.format('Saved %s draft %s (ETB %s)', p_doc_type, v_draft_token, v_total),
    pg_catalog.jsonb_build_object('draft_token', v_draft_token, 'discount_percent', v_discount, 'idempotency_key', v_idem_key)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_sale_id,
    'draft_token', v_draft_token,
    'status', 'draft',
    'subtotal_etb', v_subtotal,
    'discount_percent', v_discount,
    'tax_amount_etb', v_tax_amount,
    'total_amount_etb', v_total,
    'expires_at', v_expires_at,
    'idempotent_replay', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.save_sale_draft(
  text, uuid, jsonb, boolean, numeric, uuid, text, text, boolean, uuid, text
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_sale_draft(
  text, uuid, jsonb, boolean, numeric, uuid, text, text, boolean, uuid, text
) TO authenticated;

CREATE OR REPLACE FUNCTION public.approve_sale_discount(p_sale_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Only managers or admins can approve discounts.';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  UPDATE public.sales
  SET discount_approved_by = v_uid,
      updated_at = now()
  WHERE id = p_sale_id AND status = 'draft';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'DRAFT_NOT_FOUND_OR_FINALIZED';
  END IF;

  RETURN p_sale_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.finalize_invoice(
  p_draft_id uuid,
  p_initial_paid_etb numeric DEFAULT 0,
  p_payment_account text DEFAULT 'Bank',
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
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_customer public.customers%ROWTYPE;
  v_existing_ar numeric(14,2) := 0;
  v_paid numeric(14,2) := 0;
  v_new_ar numeric(14,2) := 0;
  v_inv_number text;
  v_je_number text;
  v_je_id uuid;
  v_line record;
  v_prod public.products%ROWTYPE;
  v_wh_id uuid;
  v_sn text;
  v_serial public.serial_numbers%ROWTYPE;
  v_serial_count integer;
  v_available integer;
  v_net_revenue numeric(14,2);
  v_total_cogs numeric(14,2) := 0;
  v_unit_cost numeric(14,2);
  v_account text := CASE WHEN p_payment_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := COALESCE(NULLIF(pg_catalog.btrim(p_payment_method), ''), 'Bank Transfer');
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'salesperson') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;

  IF v_settings.period_lock_before IS NOT NULL AND CURRENT_DATE <= v_settings.period_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED: Accounting period through % is locked.', v_settings.period_lock_before;
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  SELECT * INTO v_sale
  FROM public.sales
  WHERE id = p_draft_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'SALE_NOT_FOUND';
  END IF;

  IF v_sale.status <> 'draft' THEN
    RAISE EXCEPTION 'ALREADY_FINALIZED: Sale % is already %', COALESCE(v_sale.document_number, v_sale.id::text), v_sale.status;
  END IF;

  IF v_role = 'salesperson' AND v_sale.sold_by_uid <> v_uid AND v_sale.registered_by_uid <> v_uid THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE: Salesperson can only finalize own drafts.';
  END IF;

  IF v_sale.discount_percent > COALESCE(v_settings.max_unapproved_discount_percent, 5.00)
     AND v_sale.discount_approved_by IS NULL THEN
    IF v_role IN ('super_admin', 'general_manager', 'sales_manager') THEN
      v_sale.discount_approved_by := v_uid;
    ELSE
      RAISE EXCEPTION 'DISCOUNT_APPROVAL_REQUIRED: Discount % exceeds limit (%). Manager approval required.',
        v_sale.discount_percent, COALESCE(v_settings.max_unapproved_discount_percent, 5.00);
    END IF;
  END IF;

  PERFORM public.expire_stale_reservations();

  SELECT * INTO v_customer
  FROM public.customers
  WHERE id = v_sale.customer_id
  FOR UPDATE;

  v_paid := LEAST(v_sale.total_amount_etb, GREATEST(0, ROUND(COALESCE(p_initial_paid_etb, 0), 2)));
  v_new_ar := ROUND(v_sale.total_amount_etb - v_paid, 2);

  IF v_customer.credit_limit_etb > 0 AND v_new_ar > 0 THEN
    SELECT COALESCE(SUM(GREATEST(0, total_amount_etb - paid_amount_etb)), 0)::numeric(14,2)
    INTO v_existing_ar
    FROM public.sales
    WHERE customer_id = v_customer.id
      AND doc_type = 'Invoice'
      AND status = 'finalized';

    IF (v_existing_ar + v_new_ar) > v_customer.credit_limit_etb THEN
      RAISE EXCEPTION 'CREDIT_LIMIT_EXCEEDED: Customer balance (ETB %) + invoice due (ETB %) exceeds credit limit (ETB %).',
        v_existing_ar, v_new_ar, v_customer.credit_limit_etb;
    END IF;
  END IF;

  v_inv_number := public._next_gapless_doc_number(
    v_settings.company_id,
    v_sale.branch_code,
    'Invoice',
    EXTRACT(YEAR FROM now())::integer
  );

  FOR v_line IN
    SELECT *
    FROM public.sale_lines
    WHERE sale_id = v_sale.id
    ORDER BY id ASC
  LOOP
    SELECT * INTO v_prod
    FROM public.products
    WHERE id = v_line.product_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'PRODUCT_NOT_FOUND';
    END IF;

    v_unit_cost := COALESCE(NULLIF(v_line.unit_cost_etb, 0), NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb, 0);
    v_total_cogs := ROUND(v_total_cogs + (v_line.quantity * v_unit_cost), 2);

    IF v_prod.is_serialized THEN
      v_serial_count := COALESCE(pg_catalog.jsonb_array_length(v_line.serial_numbers), 0);
      IF v_serial_count <> v_line.quantity THEN
        RAISE EXCEPTION 'COUNT_MISMATCH: Line for % requires % serial numbers (got %).', v_prod.model_number, v_line.quantity, v_serial_count;
      END IF;

      FOR v_sn IN
        SELECT pg_catalog.upper(pg_catalog.btrim(value))
        FROM pg_catalog.jsonb_array_elements_text(v_line.serial_numbers)
      LOOP
        SELECT * INTO v_serial
        FROM public.serial_numbers
        WHERE serial_no = v_sn AND product_id = v_prod.id
        FOR UPDATE;

        IF NOT FOUND THEN
          RAISE EXCEPTION 'SERIAL_NOT_FOUND: Serial % not found for %.', v_sn, v_prod.model_number;
        END IF;

        IF v_serial.status = 'reserved' AND v_serial.reserved_doc_id IS DISTINCT FROM v_sale.id THEN
          RAISE EXCEPTION 'SERIAL_ALREADY_RESERVED: Already reserved by another document';
        END IF;

        IF v_serial.status NOT IN ('in_stock', 'reserved') THEN
          RAISE EXCEPTION 'SERIAL_NOT_AVAILABLE: Serial % has status %.', v_sn, v_serial.status;
        END IF;

        IF v_serial.status = 'reserved' THEN
          INSERT INTO public.stock_movements (
            product_id, warehouse_id, serial_id, movement_type, quantity_delta,
            reason, reference_code, document_id, performed_by_uid
          )
          VALUES (
            v_prod.id, v_serial.warehouse_id, v_serial.id, 'release', -1,
            pg_catalog.format('Converted reservation to invoice %s', v_inv_number),
            v_inv_number, v_sale.id, v_uid
          );
        END IF;

        INSERT INTO public.stock_movements (
          product_id, warehouse_id, serial_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_serial.warehouse_id, v_serial.id, 'sale', -1,
          pg_catalog.format('Sold on invoice %s to %s', v_inv_number, v_customer.name),
          v_inv_number, v_sale.id, v_uid
        );

        UPDATE public.serial_numbers
        SET status = 'sold',
            reserved_doc_id = NULL,
            reserved_expires_at = NULL,
            sold_sale_id = v_sale.id,
            warranty_starts_at = now(),
            updated_at = now()
        WHERE id = v_serial.id;
      END LOOP;
    ELSE
      v_wh_id := COALESCE(v_line.warehouse_id, v_prod.default_warehouse_id);
      SELECT COALESCE(available, 0) INTO v_available
      FROM public.stock_balance_by_warehouse
      WHERE product_id = v_prod.id AND warehouse_id = v_wh_id;

      IF COALESCE(v_available, 0) < v_line.quantity THEN
        SELECT warehouse_id, available
        INTO v_wh_id, v_available
        FROM public.stock_balance_by_warehouse
        WHERE product_id = v_prod.id AND available >= v_line.quantity
        ORDER BY available DESC
        LIMIT 1;
      END IF;

      IF v_wh_id IS NULL OR COALESCE(v_available, 0) < v_line.quantity THEN
        RAISE EXCEPTION 'INSUFFICIENT_AVAILABLE_STOCK: Insufficient available stock for %.', v_prod.model_number;
      END IF;

      INSERT INTO public.stock_movements (
        product_id, warehouse_id, movement_type, quantity_delta,
        reason, reference_code, document_id, performed_by_uid
      )
      VALUES (
        v_prod.id, v_wh_id, 'sale', -v_line.quantity,
        pg_catalog.format('Sold on invoice %s to %s', v_inv_number, v_customer.name),
        v_inv_number, v_sale.id, v_uid
      );
    END IF;
  END LOOP;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  UPDATE public.sales
  SET doc_type = 'Invoice',
      document_number = v_inv_number,
      status = 'finalized',
      paid_amount_etb = v_paid,
      payment_account = CASE WHEN v_paid > 0 THEN v_account ELSE NULL END,
      discount_approved_by = v_sale.discount_approved_by,
      finalized_at = now(),
      updated_at = now()
  WHERE id = v_sale.id;

  IF v_paid > 0 THEN
    INSERT INTO public.payments (
      direction, sale_id, amount_etb, payment_method, account, reference_code, recorded_by_uid
    )
    VALUES (
      'inbound', v_sale.id, v_paid, v_method, v_account,
      COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_inv_number), v_uid
    );

    INSERT INTO public.cash_bank_ledger (
      account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
    )
    VALUES (
      v_account, 'Inflow', 'Sale Payment', v_sale.id,
      COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_inv_number),
      pg_catalog.format('Invoice %s initial collection (%s)', v_inv_number, v_customer.name),
      v_paid, v_uid
    );
  END IF;

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id,
    v_sale.branch_code,
    'Journal',
    EXTRACT(YEAR FROM now())::integer
  );
  v_net_revenue := ROUND(v_sale.total_amount_etb - v_sale.tax_amount_etb, 2);

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'invoice_finalization', v_sale.id, CURRENT_DATE,
    pg_catalog.format('Invoice %s finalized for %s', v_inv_number, v_customer.name),
    v_uid
  )
  RETURNING id INTO v_je_id;

  IF v_paid > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      v_paid, 0
    );
  END IF;

  IF v_new_ar > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '1200', 'Accounts Receivable', v_new_ar, 0);
  END IF;

  IF v_net_revenue > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '4000', 'Equipment Sales Revenue', 0, v_net_revenue);
  END IF;

  IF v_sale.tax_amount_etb > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '2200', 'VAT Output Payable', 0, v_sale.tax_amount_etb);
  END IF;

  IF v_total_cogs > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES
      (v_je_id, '5000', 'Cost of Goods Sold', v_total_cogs, 0),
      (v_je_id, '1400', 'Inventory Asset', 0, v_total_cogs);
  END IF;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'INVOICE_FINALIZED', 'sale', v_sale.id::text,
    pg_catalog.format('Finalized invoice %s for %s (Total ETB %s, Paid ETB %s)', v_inv_number, v_customer.name, v_sale.total_amount_etb, v_paid),
    pg_catalog.jsonb_build_object(
      'document_number', v_inv_number,
      'journal_entry', v_je_number,
      'total_amount_etb', v_sale.total_amount_etb,
      'paid_amount_etb', v_paid,
      'cogs_etb', v_total_cogs
    )
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN pg_catalog.jsonb_build_object(
    'id', v_sale.id,
    'document_number', v_inv_number,
    'journal_entry_number', v_je_number,
    'status', 'finalized',
    'total_amount_etb', v_sale.total_amount_etb,
    'paid_amount_etb', v_paid
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.record_sale_payment_server(
  p_sale_id uuid,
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
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_amt numeric(14,2);
  v_next_paid numeric(14,2);
  v_account text := CASE WHEN p_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_method text := COALESCE(NULLIF(pg_catalog.btrim(p_payment_method), ''), 'Bank Transfer');
  v_je_number text;
  v_je_id uuid;
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;
  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'accountant') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;
  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  IF v_settings.period_lock_before IS NOT NULL AND CURRENT_DATE <= v_settings.period_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED';
  END IF;

  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id FOR UPDATE;
  IF NOT FOUND OR v_sale.status <> 'finalized' OR v_sale.doc_type <> 'Invoice' THEN
    RAISE EXCEPTION 'INVOICE_NOT_FOUND_OR_NOT_FINALIZED';
  END IF;

  v_amt := ROUND(COALESCE(p_amount_etb, 0), 2);
  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVALID_AMOUNT';
  END IF;

  v_amt := LEAST(v_amt, GREATEST(0, ROUND(v_sale.total_amount_etb - v_sale.paid_amount_etb, 2)));
  IF v_amt <= 0 THEN
    RAISE EXCEPTION 'INVOICE_ALREADY_PAID';
  END IF;

  v_next_paid := ROUND(v_sale.paid_amount_etb + v_amt, 2);
  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  UPDATE public.sales
  SET paid_amount_etb = v_next_paid,
      payment_account = v_account,
      updated_at = now()
  WHERE id = v_sale.id;

  INSERT INTO public.payments (
    direction, sale_id, amount_etb, payment_method, account, reference_code, recorded_by_uid
  )
  VALUES (
    'inbound', v_sale.id, v_amt, v_method, v_account,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_sale.document_number), v_uid
  );

  INSERT INTO public.cash_bank_ledger (
    account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
  )
  VALUES (
    v_account, 'Inflow', 'Sale Payment', v_sale.id,
    COALESCE(NULLIF(pg_catalog.btrim(p_reference), ''), v_sale.document_number),
    pg_catalog.format('Customer payment on invoice %s', v_sale.document_number),
    v_amt, v_uid
  );

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, v_sale.branch_code, 'Journal', EXTRACT(YEAR FROM now())::integer
  );

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'sale_payment', v_sale.id, CURRENT_DATE,
    pg_catalog.format('Payment received on invoice %s', v_sale.document_number),
    v_uid
  )
  RETURNING id INTO v_je_id;

  INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
  VALUES
    (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      v_amt, 0
    ),
    (v_je_id, '1200', 'Accounts Receivable', 0, v_amt);

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'SALE_PAYMENT_RECORDED', 'sale', v_sale.id::text,
    pg_catalog.format('Recorded ETB %s payment on invoice %s (%s)', v_amt, v_sale.document_number, v_account),
    pg_catalog.jsonb_build_object('document_number', v_sale.document_number, 'amount_etb', v_amt)
  );

  RETURN pg_catalog.jsonb_build_object('id', v_sale.id, 'paid_amount_etb', v_next_paid, 'journal_entry_number', v_je_number);
END;
$$;

CREATE OR REPLACE FUNCTION public.issue_credit_note(
  p_sale_id uuid,
  p_reason text,
  p_refund_account text DEFAULT 'Bank',
  p_restock boolean DEFAULT true
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_role text := public.current_role();
  v_email text;
  v_settings public.settings%ROWTYPE;
  v_sale public.sales%ROWTYPE;
  v_cn_id uuid;
  v_cn_number text;
  v_je_number text;
  v_je_id uuid;
  v_clean_reason text := pg_catalog.btrim(COALESCE(p_reason, ''));
  v_account text := CASE WHEN p_refund_account = 'Cash' THEN 'Cash' ELSE 'Bank' END;
  v_line record;
  v_prod public.products%ROWTYPE;
  v_sn text;
  v_serial public.serial_numbers%ROWTYPE;
  v_wh_id uuid;
  v_net_rev numeric(14,2);
  v_ar_reversal numeric(14,2);
  v_total_cogs numeric(14,2) := 0;
  v_unit_cost numeric(14,2);
BEGIN
  IF v_uid IS NULL OR NOT public.is_active_staff() THEN
    RAISE EXCEPTION 'UNAUTHORIZED';
  END IF;

  IF v_role NOT IN ('super_admin', 'general_manager', 'sales_manager', 'accountant') THEN
    RAISE EXCEPTION 'UNAUTHORIZED_ROLE';
  END IF;

  IF public.requires_mfa_role(v_role) AND NOT public.is_mfa_aal2() THEN
    RAISE EXCEPTION 'MFA_REQUIRED';
  END IF;

  IF v_clean_reason = '' THEN
    RAISE EXCEPTION 'REASON_REQUIRED';
  END IF;

  SELECT * INTO v_settings FROM public.settings ORDER BY created_at ASC LIMIT 1;
  IF v_settings.period_lock_before IS NOT NULL AND CURRENT_DATE <= v_settings.period_lock_before THEN
    RAISE EXCEPTION 'PERIOD_LOCKED';
  END IF;

  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id FOR UPDATE;
  IF NOT FOUND OR v_sale.doc_type <> 'Invoice' THEN
    RAISE EXCEPTION 'INVOICE_NOT_FOUND';
  END IF;

  IF v_sale.status = 'credited' THEN
    RAISE EXCEPTION 'INVOICE_ALREADY_CREDITED';
  END IF;
  IF v_sale.status <> 'finalized' THEN
    RAISE EXCEPTION 'INVOICE_NOT_FINALIZED';
  END IF;

  SELECT COALESCE(email, v_uid::text) INTO v_email FROM public.profiles WHERE id = v_uid;

  v_cn_number := public._next_gapless_doc_number(
    v_settings.company_id, v_sale.branch_code, 'CreditNote', EXTRACT(YEAR FROM now())::integer
  );

  INSERT INTO public.credit_notes (
    credit_note_number, original_sale_id, customer_id, branch_code,
    subtotal_etb, tax_amount_etb, total_amount_etb, refund_amount_etb,
    refund_account, restocked, reason, issued_by_uid
  )
  VALUES (
    v_cn_number, v_sale.id, v_sale.customer_id, v_sale.branch_code,
    ROUND(v_sale.total_amount_etb - v_sale.tax_amount_etb, 2),
    v_sale.tax_amount_etb,
    v_sale.total_amount_etb,
    v_sale.paid_amount_etb,
    CASE WHEN v_sale.paid_amount_etb > 0 THEN v_account ELSE NULL END,
    COALESCE(p_restock, true),
    v_clean_reason,
    v_uid
  )
  RETURNING id INTO v_cn_id;

  FOR v_line IN
    SELECT * FROM public.sale_lines WHERE sale_id = v_sale.id ORDER BY id ASC
  LOOP
    SELECT * INTO v_prod FROM public.products WHERE id = v_line.product_id FOR UPDATE;
    v_unit_cost := COALESCE(NULLIF(v_line.unit_cost_etb, 0), NULLIF(v_prod.landed_cost_etb, 0), v_prod.purchase_cost_etb, 0);
    v_total_cogs := ROUND(v_total_cogs + (v_line.quantity * v_unit_cost), 2);
    v_wh_id := COALESCE(v_line.warehouse_id, v_prod.default_warehouse_id, public._resolve_warehouse_id('Kaliti Main Hub'));

    INSERT INTO public.credit_note_lines (
      credit_note_id, product_id, warehouse_id, quantity, unit_price_etb,
      unit_cost_etb, serial_numbers, line_total_etb
    )
    VALUES (
      v_cn_id, v_line.product_id, v_wh_id, v_line.quantity, v_line.unit_price_etb,
      v_unit_cost, v_line.serial_numbers, v_line.line_total_etb
    );

    IF COALESCE(p_restock, true) THEN
      IF v_prod.is_serialized THEN
        FOR v_sn IN SELECT pg_catalog.upper(pg_catalog.btrim(value)) FROM pg_catalog.jsonb_array_elements_text(v_line.serial_numbers)
        LOOP
          SELECT * INTO v_serial
          FROM public.serial_numbers
          WHERE serial_no = v_sn AND product_id = v_prod.id
          FOR UPDATE;

          IF FOUND AND v_serial.status = 'sold' THEN
            UPDATE public.serial_numbers
            SET status = 'returned',
                sold_sale_id = NULL,
                warranty_starts_at = NULL,
                notes = pg_catalog.format('Returned on Credit Note %s: %s', v_cn_number, v_clean_reason),
                updated_at = now()
            WHERE id = v_serial.id;

            INSERT INTO public.stock_movements (
              product_id, warehouse_id, serial_id, movement_type, quantity_delta,
              reason, reference_code, document_id, performed_by_uid
            )
            VALUES (
              v_prod.id, v_serial.warehouse_id, v_serial.id, 'return', 1,
              pg_catalog.format('Credit Note %s for %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
              v_cn_number, v_cn_id, v_uid
            );
          END IF;
        END LOOP;
      ELSE
        INSERT INTO public.stock_movements (
          product_id, warehouse_id, movement_type, quantity_delta,
          reason, reference_code, document_id, performed_by_uid
        )
        VALUES (
          v_prod.id, v_wh_id, 'return', v_line.quantity,
          pg_catalog.format('Credit Note %s for %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
          v_cn_number, v_cn_id, v_uid
        );
      END IF;
    END IF;
  END LOOP;

  IF v_sale.paid_amount_etb > 0 THEN
    INSERT INTO public.payments (
      direction, sale_id, amount_etb, payment_method, account, reference_code, recorded_by_uid
    )
    VALUES (
      'outbound', v_sale.id, v_sale.paid_amount_etb,
      CASE WHEN v_account = 'Cash' THEN 'Cash' ELSE 'Bank Transfer' END,
      v_account, v_cn_number, v_uid
    );

    INSERT INTO public.cash_bank_ledger (
      account, entry_type, source_type, source_id, reference, description, amount_etb, recorded_by_uid
    )
    VALUES (
      v_account, 'Outflow', 'Sale Payment', v_cn_id, v_cn_number,
      pg_catalog.format('Credit note refund %s for invoice %s', v_cn_number, v_sale.document_number),
      v_sale.paid_amount_etb, v_uid
    );
  END IF;

  v_je_number := public._next_gapless_doc_number(
    v_settings.company_id, v_sale.branch_code, 'Journal', EXTRACT(YEAR FROM now())::integer
  );
  v_net_rev := ROUND(v_sale.total_amount_etb - v_sale.tax_amount_etb, 2);
  v_ar_reversal := ROUND(v_sale.total_amount_etb - v_sale.paid_amount_etb, 2);

  INSERT INTO public.journal_entries (
    entry_number, source_type, source_id, entry_date, description, posted_by_uid
  )
  VALUES (
    v_je_number, 'credit_note', v_cn_id, CURRENT_DATE,
    pg_catalog.format('Credit Note %s reversing Invoice %s', v_cn_number, v_sale.document_number),
    v_uid
  )
  RETURNING id INTO v_je_id;

  IF v_net_rev > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '4100', 'Sales Returns & Allowances', v_net_rev, 0);
  END IF;

  IF v_sale.tax_amount_etb > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '2200', 'VAT Output Payable', v_sale.tax_amount_etb, 0);
  END IF;

  IF v_sale.paid_amount_etb > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (
      v_je_id,
      CASE WHEN v_account = 'Cash' THEN '1010' ELSE '1020' END,
      CASE WHEN v_account = 'Cash' THEN 'Cash on Hand (ETB)' ELSE 'Bank Account (ETB)' END,
      0, v_sale.paid_amount_etb
    );
  END IF;

  IF v_ar_reversal > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES (v_je_id, '1200', 'Accounts Receivable', 0, v_ar_reversal);
  END IF;

  IF COALESCE(p_restock, true) AND v_total_cogs > 0 THEN
    INSERT INTO public.journal_lines (journal_entry_id, account_code, account_name, debit_etb, credit_etb)
    VALUES
      (v_je_id, '1400', 'Inventory Asset', v_total_cogs, 0),
      (v_je_id, '5000', 'Cost of Goods Sold', 0, v_total_cogs);
  END IF;

  PERFORM pg_catalog.set_config('app.trusted_sale_rpc', 'true', true);
  PERFORM pg_catalog.set_config('app.allow_credit_note_transition', 'true', true);
  UPDATE public.sales
  SET status = 'credited',
      updated_at = now()
  WHERE id = v_sale.id;

  PERFORM public._write_audit_internal(
    v_uid, v_email, v_role,
    'CREDIT_NOTE_ISSUED', 'credit_note', v_cn_id::text,
    pg_catalog.format('Issued Credit Note %s against Invoice %s: %s', v_cn_number, v_sale.document_number, v_clean_reason),
    pg_catalog.jsonb_build_object(
      'credit_note_number', v_cn_number,
      'original_invoice', v_sale.document_number,
      'total_amount_etb', v_sale.total_amount_etb,
      'restocked', COALESCE(p_restock, true)
    )
  );

  PERFORM public.refresh_stock_summary_mv();

  RETURN pg_catalog.jsonb_build_object(
    'id', v_cn_id,
    'credit_note_number', v_cn_number,
    'original_sale_id', v_sale.id,
    'journal_entry_number', v_je_number,
    'total_amount_etb', v_sale.total_amount_etb
  );
END;
$$;
