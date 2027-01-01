\set ON_ERROR_STOP 1
BEGIN;
CREATE FUNCTION public._probe_role_guc() RETURNS text LANGUAGE sql SECURITY DEFINER SET search_path TO 'public'
AS $f$ SELECT format('current_user=%s | role GUC=%s | uid=%s', current_user, current_setting('role', true), coalesce((SELECT auth.uid())::text, 'NULL')) $f$;
GRANT EXECUTE ON FUNCTION public._probe_role_guc() TO authenticated, anon, service_role;
DO $p$
DECLARE v text;
BEGIN
  RAISE NOTICE 'postgres, sin claims            -> %', public._probe_role_guc();
  PERFORM set_config('request.jwt.claims', json_build_object('sub', gen_random_uuid()::text, 'role', 'authenticated')::text, true);
  RAISE NOTICE 'postgres, con claims residuales -> %', public._probe_role_guc();
  EXECUTE 'SET LOCAL ROLE authenticated';
  RAISE NOTICE 'authenticated (dentro DEFINER)  -> %', public._probe_role_guc();
  EXECUTE 'RESET ROLE';
  RAISE NOTICE 'tras RESET ROLE, claims siguen  -> %', public._probe_role_guc();
  EXECUTE 'SET LOCAL ROLE service_role';
  RAISE NOTICE 'service_role                    -> %', public._probe_role_guc();
  EXECUTE 'RESET ROLE';
END $p$;
ROLLBACK;
