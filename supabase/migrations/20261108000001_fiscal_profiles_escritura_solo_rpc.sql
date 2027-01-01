-- =============================================================================
-- CHANGE: fiscal-config-rol-guard, Entrega C3 (design D11 y D12) — CRÍTICO
--
-- Retira la escritura directa de `fiscal_profiles` para la aplicación. Desde
-- acá el perfil fiscal se escribe únicamente por `rpc_upsert_fiscal_profile`
-- (C1), que el backend usa desde C2.
--
--   - REVOKE INSERT, UPDATE ON public.fiscal_profiles FROM authenticated
--   - DROP POLICY fiscal_profiles_writer_insert / fiscal_profiles_writer_update
--
-- La lectura no cambia (SELECT y `fiscal_profiles_member_select`). Los
-- disparadores de rol y de rastro de la Entrega A quedan como segunda capa.
-- Los puntos de venta no cambian (design D11).
--
-- ORDEN DE DESPLIEGUE: requiere el backend de C2 desplegado. Con un backend
-- anterior, guardar el perfil fiscal fallaría por falta de privilegio.
--
-- Reaplicable: REVOKE y DROP POLICY IF EXISTS se repiten sin efecto.
-- =============================================================================

-- ── Preflight: la función que reemplaza a la escritura directa tiene que estar ─
DO $$
DECLARE v_fn oid := to_regprocedure('public.rpc_upsert_fiscal_profile(jsonb)');
BEGIN
  IF v_fn IS NULL THEN
    RAISE EXCEPTION 'fiscal-profiles-solo-rpc (preflight): falta rpc_upsert_fiscal_profile(jsonb); esta migración va después de 20261107000001';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_fn)
     OR NOT has_function_privilege('authenticated', v_fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'fiscal-profiles-solo-rpc (preflight): rpc_upsert_fiscal_profile no es SECURITY DEFINER o la aplicación no la puede ejecutar';
  END IF;
  -- El dueño de la función tiene que poder escribir la tabla sin depender de RLS.
  IF NOT (SELECT r.rolsuper OR r.rolbypassrls OR c.relowner = p.proowner
            FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner, pg_class c
           WHERE p.oid = v_fn AND c.oid = 'public.fiscal_profiles'::regclass) THEN
    RAISE EXCEPTION 'fiscal-profiles-solo-rpc (preflight): el dueño de rpc_upsert_fiscal_profile no podría escribir fiscal_profiles sin las policies';
  END IF;
END $$;

REVOKE INSERT, UPDATE ON public.fiscal_profiles FROM authenticated;

DROP POLICY IF EXISTS fiscal_profiles_writer_insert ON public.fiscal_profiles;
DROP POLICY IF EXISTS fiscal_profiles_writer_update ON public.fiscal_profiles;

COMMENT ON TABLE public.fiscal_profiles IS
  'Perfil fiscal de la cuenta (1:1). La aplicación lo lee por RLS y lo escribe únicamente por '
  'rpc_upsert_fiscal_profile (fiscal-config-rol-guard, D11): authenticated no tiene INSERT, UPDATE ni '
  'DELETE sobre la tabla y la tabla no tiene policies de escritura.';

-- ── Introspección ────────────────────────────────────────────────────────────
DO $$
DECLARE v_priv text; v_pols text;
BEGIN
  SELECT string_agg(r || ':' || p, ',' ORDER BY r, p) INTO v_priv
    FROM unnest(ARRAY['anon', 'authenticated']) AS r,
         unnest(ARRAY['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) AS p
   WHERE has_table_privilege(r, 'public.fiscal_profiles', p);
  IF v_priv IS NOT NULL THEN
    RAISE EXCEPTION 'fiscal-profiles-solo-rpc: quedan privilegios de escritura para la aplicación: %', v_priv;
  END IF;
  IF has_any_column_privilege('authenticated', 'public.fiscal_profiles', 'INSERT')
     OR has_any_column_privilege('authenticated', 'public.fiscal_profiles', 'UPDATE')
     OR has_any_column_privilege('anon', 'public.fiscal_profiles', 'INSERT')
     OR has_any_column_privilege('anon', 'public.fiscal_profiles', 'UPDATE') THEN
    RAISE EXCEPTION 'fiscal-profiles-solo-rpc: queda un privilegio de escritura por columna para la aplicación';
  END IF;
  IF NOT has_table_privilege('authenticated', 'public.fiscal_profiles', 'SELECT') THEN
    RAISE EXCEPTION 'fiscal-profiles-solo-rpc: la aplicación perdió la lectura';
  END IF;
  SELECT string_agg(polname::text || ':' || polcmd::text, ',' ORDER BY polname) INTO v_pols
    FROM pg_policy WHERE polrelid = 'public.fiscal_profiles'::regclass;
  IF v_pols IS DISTINCT FROM 'fiscal_profiles_member_select:r' THEN
    RAISE EXCEPTION 'fiscal-profiles-solo-rpc: policies inesperadas en fiscal_profiles: %', COALESCE(v_pols, '<ninguna>');
  END IF;
  RAISE NOTICE 'fiscal-profiles-solo-rpc (introspección): OK';
END $$;
