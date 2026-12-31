-- =============================================================================
-- fiscal-config-rol-guard, Entrega A — governance CRÍTICO
-- (el PO aprobó el proposal el 2026-12-31)
--
-- CAUSA: la spec fiscal-profile dice que el perfil fiscal y los puntos de venta
-- los escriben sólo el dueño y el administrador de la cuenta. Las policies de
-- escritura de fiscal_profiles y points_of_sale exigen is_account_writer, que
-- nació como «owner o admin» (20260606010000) y desde v3-rbac-multirole
-- (20261048000001) es verdadera para siete de los ocho roles del catálogo. Por
-- PostgREST, y por el backend (que escribe como authenticated), un vendedor o
-- un cajero podían cambiar el ambiente, el CUIT, la condición de IVA o la
-- atestación de delegación, y dar de alta o de baja puntos de venta. Sólo
-- is_default tenía control de rol (20261063000001).
--
-- QUÉ HACE (design D2, D3, D4, D5, D7 y D8):
--   1. Control de rol en el punto de paso de las dos tablas: BEFORE INSERT OR
--      UPDATE, con el helper canónico _account_assert_capability(cuenta,
--      owner/admin). account_id no se puede cambiar (ni fiscal_profile_id en
--      points_of_sale).
--   2. Reemplaza el control puntual de is_default por el general.
--   3. Privilegios: anon sin ninguno; authenticated sin DELETE, TRUNCATE,
--      REFERENCES ni TRIGGER.
--   4. Rastro: AFTER INSERT OR UPDATE -> audit_logs.
--   5. Retira las tres policies del bucket afip-certs (certificado por cuenta,
--      sin uso desde la delegación).
--
-- A QUIÉN ALCANZA EL CONTROL (D3): a las sesiones con rol de aplicación
-- (authenticated o anon), que es como llegan PostgREST y el backend. Dentro de
-- una función SECURITY DEFINER current_user es el dueño de la función, pero el
-- rol de la sesión (current_setting('role')) sigue siendo authenticated, así
-- que una escritura hecha desde una función invocada por un usuario también
-- pasa por el control. Las sesiones privilegiadas (migraciones, cron,
-- service_role) no.
--
-- SIN DISPARADOR DE DELETE: la aplicación no borra (privilegio) y un disparador
-- de borrado se cruzaría con la cascada de una cuenta que se elimina.
--
-- CONVIVENCIA (design D12): no cambia ninguna firma ni la forma de ningún
-- resultado. Con el backend anterior, quien no configura recibe P0401 o P0403,
-- que el handler global ya responde como 403. Con el backend nuevo antes que
-- esta migración, lo rechaza el backend. Dueño y administrador no notan nada.
--
-- MEDICIONES (producción, 2026-12-31): 4 perfiles fiscales, 6 puntos de venta
-- activos, 43 asignaciones de rol activas y todas de dueño: nadie pierde un
-- permiso que hoy use. 0 objetos en el bucket afip-certs. Detalle en
-- openspec/changes/fiscal-config-rol-guard/evidence/prod-2026-12-31.md.
--
-- IDEMPOTENTE: se puede reaplicar. KPI_Validation la reaplica dos veces después
-- de reaplicar 20261063000001 (que vuelve a crear el control puntual).
-- ROLLBACK: supabase/migrations_bak/rollback_20261100000001_fiscal_config_rol_guard.sql
-- (lo ejecuta y lo comprueba KPI_Validation en cada corrida).
-- =============================================================================

-- ── 0. Preflight ─────────────────────────────────────────────────────────────
DO $preflight$
BEGIN
  IF to_regprocedure('public._account_assert_capability(uuid, text[], text)') IS NULL THEN
    RAISE EXCEPTION 'fiscal-config-rol-guard PREFLIGHT: falta public._account_assert_capability(uuid, text[], text) (20261083000001).';
  END IF;
END $preflight$;

-- ── 1. Control de rol sobre fiscal_profiles ──────────────────────────────────
CREATE OR REPLACE FUNCTION public.fiscal_profiles_guard_owner_admin()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  -- D3: sólo las sesiones con rol de aplicación. session_user cubre un login
  -- directo con ese rol (sin SET ROLE el GUC vale 'none').
  IF COALESCE(current_setting('role', true), 'none') NOT IN ('authenticated', 'anon')
     AND session_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' AND NEW.account_id IS DISTINCT FROM OLD.account_id THEN
    RAISE EXCEPTION 'unauthorized: fiscal_profiles.account_id is immutable'
      USING ERRCODE = 'P0401';
  END IF;

  -- ARRAY['owner', 'admin'] espeja CAN_CONFIGURE de backend/core/rbac.py y de
  -- frontend/lib/rbac-capabilities.ts: un test falla si divergen.
  PERFORM public._account_assert_capability(
    NEW.account_id, ARRAY['owner', 'admin'],
    'tu rol no permite cambiar la configuración fiscal (requiere dueño o administrador)');
  RETURN NEW;
END;
$function$;

COMMENT ON FUNCTION public.fiscal_profiles_guard_owner_admin() IS
  'fiscal-config-rol-guard (D2, D3): toda alta o cambio de fiscal_profiles hecho con un rol de aplicación '
  '(authenticated/anon, también desde una función SECURITY DEFINER invocada por el usuario) exige un rol activo de '
  'dueño o administrador en la cuenta de la fila: P0401 sin rol de escritura, P0403 insufficient_role con rol de '
  'escritura pero sin el de configuración. account_id es inmutable. Las sesiones privilegiadas no pasan por el '
  'control. Sólo lo invoca el disparador: sin EXECUTE para PUBLIC, anon ni authenticated.';

REVOKE ALL ON FUNCTION public.fiscal_profiles_guard_owner_admin() FROM PUBLIC, anon, authenticated;

-- El nombre ordena: Postgres dispara los BEFORE de una tabla por orden alfabético
-- y trg_authz_* queda antes que los demás, así que autoriza antes de que hable
-- cualquier otra validación (la del CUIT repetido entre cuentas, por ejemplo).
DROP TRIGGER IF EXISTS trg_authz_fiscal_profiles_owner_admin ON public.fiscal_profiles;
CREATE TRIGGER trg_authz_fiscal_profiles_owner_admin
  BEFORE INSERT OR UPDATE ON public.fiscal_profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.fiscal_profiles_guard_owner_admin();

-- ── 2. Control de rol sobre points_of_sale (reemplaza al de is_default) ──────
CREATE OR REPLACE FUNCTION public.points_of_sale_guard_owner_admin()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  IF COALESCE(current_setting('role', true), 'none') NOT IN ('authenticated', 'anon')
     AND session_user NOT IN ('authenticated', 'anon') THEN
    RETURN NEW;
  END IF;

  IF TG_OP = 'UPDATE' AND NEW.account_id IS DISTINCT FROM OLD.account_id THEN
    RAISE EXCEPTION 'unauthorized: points_of_sale.account_id is immutable'
      USING ERRCODE = 'P0401';
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.fiscal_profile_id IS DISTINCT FROM OLD.fiscal_profile_id THEN
    RAISE EXCEPTION 'unauthorized: points_of_sale.fiscal_profile_id is immutable'
      USING ERRCODE = 'P0401';
  END IF;

  PERFORM public._account_assert_capability(
    NEW.account_id, ARRAY['owner', 'admin'],
    'tu rol no permite cambiar los puntos de venta (requiere dueño o administrador)');
  RETURN NEW;
END;
$function$;

COMMENT ON FUNCTION public.points_of_sale_guard_owner_admin() IS
  'fiscal-config-rol-guard (D2, D3, D4): toda alta o cambio de points_of_sale hecho con un rol de aplicación exige un '
  'rol activo de dueño o administrador en la cuenta de la fila (P0401 / P0403 insufficient_role). Reemplaza a '
  'points_of_sale_guard_default_owner_admin (20261063000001), que sólo cubría is_default. account_id y '
  'fiscal_profile_id son inmutables. Sólo lo invoca el disparador: sin EXECUTE para PUBLIC, anon ni authenticated.';

REVOKE ALL ON FUNCTION public.points_of_sale_guard_owner_admin() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_authz_points_of_sale_owner_admin ON public.points_of_sale;
CREATE TRIGGER trg_authz_points_of_sale_owner_admin
  BEFORE INSERT OR UPDATE ON public.points_of_sale
  FOR EACH ROW
  EXECUTE FUNCTION public.points_of_sale_guard_owner_admin();

DROP TRIGGER IF EXISTS trg_points_of_sale_guard_default ON public.points_of_sale;
DROP FUNCTION IF EXISTS public.points_of_sale_guard_default_owner_admin();

-- ── 3. Privilegios que sobran ────────────────────────────────────────────────
-- anon tenía SELECT sin ninguna policy que le mostrara una fila. authenticated
-- conserva SELECT, INSERT y UPDATE (el backend escribe con ese rol); DELETE no
-- tenía policy y TRUNCATE no pasa por la RLS.
REVOKE ALL ON TABLE public.fiscal_profiles, public.points_of_sale FROM anon;
REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE public.fiscal_profiles, public.points_of_sale FROM authenticated;

-- ── 4. Rastro de los cambios ─────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.fn_audit_fiscal_config()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_is_profile boolean := (TG_TABLE_NAME = 'fiscal_profiles');
  v_entity     text    := CASE WHEN v_is_profile THEN 'fiscal_profile' ELSE 'point_of_sale' END;
  -- De estas columnas se guarda el valor anterior y el nuevo; de las demás, sólo el nombre.
  v_detailed   text[]  := CASE WHEN v_is_profile
                            THEN ARRAY['ambiente', 'cuit', 'iva_condition', 'delegacion_autorizada',
                                       'factura_a_modalidad', 'iva_rate_default']
                            ELSE ARRAY['numero', 'is_active', 'is_default', 'branch_id'] END;
  v_new        jsonb   := to_jsonb(NEW);
  v_old        jsonb;
  v_key        text;
  v_changes    jsonb   := '{}'::jsonb;
  v_other      text[]  := '{}';
  v_action     text;
  v_metadata   jsonb;
BEGIN
  IF TG_OP = 'INSERT' THEN
    v_action := v_entity || '.created';
    SELECT COALESCE(jsonb_object_agg(k, v_new->k), '{}'::jsonb) INTO v_metadata FROM unnest(v_detailed) AS k;
  ELSE
    v_old := to_jsonb(OLD);
    FOR v_key IN SELECT jsonb_object_keys(v_new) ORDER BY 1 LOOP
      IF (v_new->v_key) IS DISTINCT FROM (v_old->v_key) THEN
        IF v_key = ANY (v_detailed) THEN
          v_changes := v_changes || jsonb_build_object(v_key, jsonb_build_object('before', v_old->v_key, 'after', v_new->v_key));
        ELSE
          v_other := v_other || v_key;
        END IF;
      END IF;
    END LOOP;
    -- El upsert del backend reescribe todas las columnas en cada guardado: sin cambios no hay rastro.
    IF v_changes = '{}'::jsonb AND cardinality(v_other) = 0 THEN
      RETURN NULL;
    END IF;
    v_action := CASE
      WHEN v_is_profile                                                        THEN 'fiscal_profile.updated'
      WHEN v_changes ? 'is_active' AND (v_new->>'is_active')::boolean IS FALSE THEN 'point_of_sale.deactivated'
      WHEN v_changes ? 'is_active'                                             THEN 'point_of_sale.reactivated'
      WHEN v_changes ? 'is_default'                                            THEN 'point_of_sale.default_changed'
      ELSE 'point_of_sale.updated'
    END;
    v_metadata := jsonb_build_object('changes', v_changes, 'other_changed', to_jsonb(v_other));
  END IF;

  IF NOT v_is_profile THEN
    v_metadata := v_metadata || jsonb_build_object('numero', v_new->'numero');
  END IF;

  -- El usuario se resuelve contra auth.users: en producción audit_logs.user_id lo
  -- referencia (ON DELETE SET NULL), y un uid que no existe —claims residuales en
  -- una sesión privilegiada— abortaría el guardado que se está registrando. Queda
  -- NULL, igual que una sesión sin usuario.
  -- clock_timestamp(): dos cambios de una misma transacción quedan ordenados.
  INSERT INTO public.audit_logs (account_id, user_id, action, entity_type, entity_id, metadata, created_at)
  VALUES ((v_new->>'account_id')::uuid,
          (SELECT u.id FROM auth.users u WHERE u.id = (SELECT auth.uid())),
          v_action, v_entity, (v_new->>'id')::uuid, v_metadata, clock_timestamp());
  RETURN NULL;
END;
$function$;

COMMENT ON FUNCTION public.fn_audit_fiscal_config() IS
  'fiscal-config-rol-guard (D8): rastro en audit_logs de cada alta o cambio de fiscal_profiles y points_of_sale, por '
  'cualquier puerta. Acciones: fiscal_profile.created/updated y point_of_sale.created/deactivated/reactivated/'
  'default_changed/updated. metadata.changes trae el valor anterior y el nuevo de ambiente, cuit, iva_condition, '
  'delegacion_autorizada, factura_a_modalidad e iva_rate_default (numero, is_active, is_default y branch_id en un punto '
  'de venta); metadata.other_changed, sólo el nombre de las demás columnas. Sin cambios no escribe. Sólo lo invoca el '
  'disparador: sin EXECUTE para PUBLIC, anon ni authenticated.';

REVOKE ALL ON FUNCTION public.fn_audit_fiscal_config() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_audit_fiscal_profiles ON public.fiscal_profiles;
CREATE TRIGGER trg_audit_fiscal_profiles
  AFTER INSERT OR UPDATE ON public.fiscal_profiles
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_audit_fiscal_config();

DROP TRIGGER IF EXISTS trg_audit_points_of_sale ON public.points_of_sale;
CREATE TRIGGER trg_audit_points_of_sale
  AFTER INSERT OR UPDATE ON public.points_of_sale
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_audit_fiscal_config();

-- ── 5. Bucket afip-certs: sin policies para la aplicación ────────────────────
-- El certificado por cuenta dejó de usarse con la delegación (v22): la firma usa
-- la credencial de la plataforma y nada lee lo subido. afip_certs_select dejaba
-- leer a todo miembro de la cuenta y las otras dos, escribir a todo rol de carga.
-- El bucket queda (vacío) y sólo lo alcanza service_role.
DROP POLICY IF EXISTS afip_certs_select ON storage.objects;
DROP POLICY IF EXISTS afip_certs_insert ON storage.objects;
DROP POLICY IF EXISTS afip_certs_update ON storage.objects;

-- ── 6. Introspección: la migración comprueba su propio resultado ─────────────
-- Si algo no quedó como se espera, aborta y no deja nada aplicado.
DO $introspect$
DECLARE
  v_failures text[] := '{}';
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('fiscal_profiles', 'trg_authz_fiscal_profiles_owner_admin', 'fiscal_profiles_guard_owner_admin'),
    ('points_of_sale',  'trg_authz_points_of_sale_owner_admin',  'points_of_sale_guard_owner_admin'),
    ('fiscal_profiles', 'trg_audit_fiscal_profiles',             'fn_audit_fiscal_config'),
    ('points_of_sale',  'trg_audit_points_of_sale',              'fn_audit_fiscal_config')
  ) AS t(tbl, trg, fn)
  LOOP
    -- tgtype & 8 = DELETE: ninguno de los cuatro lo cubre.
    IF NOT EXISTS (
      SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
      WHERE  t.tgrelid = ('public.' || r.tbl)::regclass AND t.tgname = r.trg AND p.proname = r.fn
        AND  NOT t.tgisinternal AND t.tgenabled = 'O' AND (t.tgtype & 8) = 0
    ) THEN
      v_failures := v_failures || format('falta el disparador %s sobre %s, o cubre DELETE', r.trg, r.tbl);
    END IF;
    IF has_function_privilege('anon', ('public.' || r.fn || '()')::regprocedure, 'EXECUTE')
       OR has_function_privilege('authenticated', ('public.' || r.fn || '()')::regprocedure, 'EXECUTE') THEN
      v_failures := v_failures || format('%s() quedó ejecutable por un rol de aplicación', r.fn);
    END IF;
  END LOOP;

  IF to_regprocedure('public.points_of_sale_guard_default_owner_admin()') IS NOT NULL
     OR EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.points_of_sale'::regclass
                  AND tgname = 'trg_points_of_sale_guard_default') THEN
    v_failures := v_failures || 'sigue vivo el control puntual de is_default (función o disparador)'::text;
  END IF;

  FOR r IN SELECT unnest(ARRAY['public.fiscal_profiles', 'public.points_of_sale']) AS tbl LOOP
    IF has_table_privilege('anon', r.tbl, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER') THEN
      v_failures := v_failures || format('anon conserva algún privilegio sobre %s', r.tbl);
    END IF;
    IF has_table_privilege('authenticated', r.tbl, 'DELETE, TRUNCATE, REFERENCES, TRIGGER') THEN
      v_failures := v_failures || format('authenticated conserva DELETE, TRUNCATE, REFERENCES o TRIGGER sobre %s', r.tbl);
    END IF;
  END LOOP;

  IF EXISTS (SELECT 1 FROM pg_policies
              WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname LIKE 'afip\_certs\_%') THEN
    v_failures := v_failures || 'quedan policies afip_certs_* sobre storage.objects'::text;
  END IF;

  IF array_length(v_failures, 1) > 0 THEN
    RAISE EXCEPTION E'fiscal-config-rol-guard (introspección) FALLÓ:\n  %', array_to_string(v_failures, E'\n  ');
  END IF;
  RAISE NOTICE 'fiscal-config-rol-guard (introspección): OK — control de rol y rastro en las dos tablas, sin el control puntual de is_default, privilegios y bucket.';
END $introspect$;
