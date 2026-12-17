-- ============================================================================
-- Migration 022: Explicit service_role grants and RLS policies on profiles &
-- audit_log so Edge Functions (staff-admin, bootstrap-company) always read and
-- write staff profiles reliably even under FORCE ROW LEVEL SECURITY.
-- Safe and idempotent; does not modify applied migrations 001-021.
-- ============================================================================

GRANT SELECT, INSERT, UPDATE ON public.profiles TO service_role;
GRANT SELECT, INSERT ON public.audit_log TO service_role;

DROP POLICY IF EXISTS profiles_service_role_all ON public.profiles;
CREATE POLICY profiles_service_role_all ON public.profiles
  FOR ALL TO service_role
  USING (true)
  WITH CHECK (true);

DROP POLICY IF EXISTS audit_log_service_role_all ON public.audit_log;
CREATE POLICY audit_log_service_role_all ON public.audit_log
  FOR ALL TO service_role
  USING (true)
  WITH CHECK (true);
