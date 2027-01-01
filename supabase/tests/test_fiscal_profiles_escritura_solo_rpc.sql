-- =============================================================================
-- GATE: test_fiscal_profiles_escritura_solo_rpc.sql
-- CHANGE: fiscal-config-rol-guard, Entrega C3 (20261108000001) — CRÍTICO
--
-- `fiscal_profiles` ya no se escribe directo: la aplicación no tiene INSERT ni
-- UPDATE sobre la tabla, la tabla no tiene policies de escritura y el perfil se
-- guarda sólo por `rpc_upsert_fiscal_profile`. El gate EJECUTA cada intento.
--   (0) Estructura: privilegios de tabla y de columna, policies, lectura.
--   (1) INSERT, UPDATE, upsert y DELETE directos: falta de privilegio para
--       todos los roles, también el dueño. Nada cambia.
--   (2) La función sigue guardando para dueño y administrador (alta y cambio)
--       y rechazando a los demás.
--   (3) La lectura sigue: cada miembro ve el perfil de su cuenta y no el ajeno.
--   (4) Una sesión privilegiada sigue escribiendo (migraciones, soporte).
--
-- Todo dentro de una transacción con ROLLBACK. Sin ramas de degradación. Para
-- medir en rojo, correr sin ON_ERROR_STOP. Corre en CI por run_gate_strict.py.
-- =============================================================================

BEGIN;

-- ── Helpers (molde: test_fiscal_documento_ambiente.sql) ──────────────────────
CREATE TEMP TABLE fx (k text PRIMARY KEY, v uuid) ON COMMIT DROP;

CREATE FUNCTION pg_temp.id(p_k text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE r uuid;
BEGIN
  SELECT v INTO r FROM pg_temp.fx WHERE k = p_k;
  IF r IS NULL THEN RAISE EXCEPTION 'SETUP FAILED: falta el fixture %', p_k; END IF;
  RETURN r;
END $f$;

CREATE FUNCTION pg_temp.put(p_k text, p_v uuid) RETURNS uuid LANGUAGE plpgsql AS $f$
BEGIN
  IF p_v IS NULL THEN RAISE EXCEPTION 'SETUP FAILED: fixture % nulo', p_k; END IF;
  INSERT INTO pg_temp.fx (k, v) VALUES (p_k, p_v) ON CONFLICT (k) DO UPDATE SET v = EXCLUDED.v;
  RETURN p_v;
END $f$;

CREATE FUNCTION pg_temp.eq(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'GATE FISCAL-SOLO-RPC %: esperaba [%], obtuve [%]', p_label, COALESCE(p_want, '<null>'), COALESCE(p_got, '<null>');
  END IF;
END $f$;

-- Usuario nuevo con su cuenta propia (la crea handle_new_user).
CREATE FUNCTION pg_temp.new_user(p_who text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_user uuid := gen_random_uuid(); v_account uuid;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  VALUES (v_user, 'authenticated', 'authenticated', 'gate-fsr-' || p_who || '@test.local', now(), now(),
          jsonb_build_object('name', 'Gate FSR ' || p_who, 'phone', '', 'locality', '', 'province', ''));
  SELECT account_id INTO v_account FROM public.account_members WHERE user_id = v_user ORDER BY created_at LIMIT 1;
  PERFORM pg_temp.put(p_who || '.user', v_user);
  PERFORM pg_temp.put(p_who || '.account', v_account);
  RETURN v_user;
END $f$;

-- Miembro de la cuenta `p_account` con exactamente los roles dados. `p_expired`
-- se asigna vencido (el pivot es la fuente de verdad, no account_members.role).
CREATE FUNCTION pg_temp.member(p_who text, p_account text, p_roles text[], p_expired text[] DEFAULT '{}')
RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_member uuid; v_role text;
BEGIN
  PERFORM pg_temp.new_user(p_who);
  INSERT INTO public.account_members (account_id, user_id, role)
  VALUES (pg_temp.id(p_account || '.account'), pg_temp.id(p_who || '.user'), 'member') RETURNING id INTO v_member;
  DELETE FROM public.account_member_roles WHERE member_id = v_member;
  FOREACH v_role IN ARRAY p_roles LOOP
    INSERT INTO public.account_member_roles (account_id, member_id, role)
    VALUES (pg_temp.id(p_account || '.account'), v_member, v_role);
  END LOOP;
  FOREACH v_role IN ARRAY p_expired LOOP
    INSERT INTO public.account_member_roles (account_id, member_id, role, assigned_at, expires_at)
    VALUES (pg_temp.id(p_account || '.account'), v_member, v_role, now() - interval '2 days', now() - interval '1 day');
  END LOOP;
END $f$;

-- Claims del usuario declarando la cuenta `p_account` (lo que emite el hook cuando
-- esa es su cuenta activa). NULL = sin usuario.
CREATE FUNCTION pg_temp.claims(p_who text, p_account text DEFAULT 'biz') RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF p_who IS NULL THEN
    PERFORM set_config('request.jwt.claims', '', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);
    RETURN;
  END IF;
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.id(p_who || '.user')::text, 'role', 'authenticated',
                      'app_metadata', json_build_object('account_id', pg_temp.id(p_account || '.account')::text))::text, true);
  PERFORM set_config('request.jwt.claim.sub', pg_temp.id(p_who || '.user')::text, true);
END $f$;

-- Ejecuta `p_sql` como lo haría PostgREST o el backend: rol `authenticated` con
-- los claims del usuario. Devuelve el SQLSTATE (NULL si no falló) y las filas.
CREATE FUNCTION pg_temp.run_as(p_who text, p_sql text, p_account text DEFAULT 'biz',
                               OUT o_state text, OUT o_msg text, OUT o_rows integer)
LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.claims(p_who, p_account);
  SET LOCAL ROLE authenticated;
  BEGIN
    EXECUTE p_sql;
    GET DIAGNOSTICS o_rows = ROW_COUNT;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS o_state = RETURNED_SQLSTATE, o_msg = MESSAGE_TEXT;
  END;
  RESET ROLE;
END $f$;

-- Huella de la configuración fiscal de la cuenta del negocio.
CREATE FUNCTION pg_temp.snap() RETURNS text LANGUAGE sql AS $f$
  SELECT md5(
    COALESCE((SELECT string_agg(fp::text, '|' ORDER BY fp.id) FROM public.fiscal_profiles fp
               WHERE fp.account_id = pg_temp.id('biz.account')), '-') || '#' ||
    COALESCE((SELECT string_agg(pv::text, '|' ORDER BY pv.id) FROM public.points_of_sale pv
               WHERE pv.account_id = pg_temp.id('biz.account')), '-'));
$f$;

CREATE FUNCTION pg_temp.audits() RETURNS bigint LANGUAGE sql AS $f$
  SELECT count(*) FROM public.audit_logs
   WHERE account_id = pg_temp.id('biz.account') AND entity_type IN ('fiscal_profile', 'point_of_sale');
$f$;

-- La operación pasa y afecta `p_rows` filas.
CREATE FUNCTION pg_temp.accepts(p_label text, p_who text, p_sql text, p_rows integer DEFAULT 1) RETURNS void
LANGUAGE plpgsql AS $f$
DECLARE r record;
BEGIN
  SELECT * INTO r FROM pg_temp.run_as(p_who, p_sql);
  PERFORM pg_temp.eq(p_label || ' sin error (' || COALESCE(r.o_msg, '-') || ')', r.o_state, NULL);
  PERFORM pg_temp.eq(p_label || ' filas', r.o_rows::text, p_rows::text);
END $f$;

-- La operación se rechaza con `p_state` y no cambia ni la configuración ni el rastro.
CREATE FUNCTION pg_temp.rejects(p_label text, p_who text, p_sql text, p_state text) RETURNS void
LANGUAGE plpgsql AS $f$
DECLARE r record; v_snap text := pg_temp.snap(); v_audits bigint := pg_temp.audits();
BEGIN
  SELECT * INTO r FROM pg_temp.run_as(p_who, p_sql);
  PERFORM pg_temp.eq(p_label || ' sqlstate (' || COALESCE(r.o_msg, 'no falló, filas=' || COALESCE(r.o_rows::text, '?')) || ')',
                     r.o_state, p_state);
  PERFORM pg_temp.eq(p_label || ' sin cambios', pg_temp.snap(), v_snap);
  PERFORM pg_temp.eq(p_label || ' sin rastro', pg_temp.audits()::text, v_audits::text);
END $f$;

-- ── La clave foránea que tiene producción y la historia de migraciones no crea ──
-- En producción audit_logs.user_id referencia auth.users (ON DELETE SET NULL); en un
-- stack levantado desde las migraciones, no. Se agrega acá, dentro de la transacción
-- del gate, para que el rastro se ejerza con la misma restricción. NOT VALID: no revisa
-- las filas viejas (un stack de pruebas guarda rastro de usuarios que ya se borraron).
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint c
     WHERE c.conrelid = 'public.audit_logs'::regclass AND c.contype = 'f' AND c.confrelid = 'auth.users'::regclass
  ) THEN
    ALTER TABLE public.audit_logs ADD CONSTRAINT gate_fcrg_audit_logs_user_id_fkey
      FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE SET NULL NOT VALID;
  END IF;
END $$;

-- Llama a la función como `p_who` con la cuenta `p_account` activa.
CREATE FUNCTION pg_temp.call(p_patch jsonb) RETURNS text LANGUAGE sql AS $f$
  SELECT format('SELECT public.rpc_upsert_fiscal_profile(%L::jsonb)', p_patch::text);
$f$;

CREATE FUNCTION pg_temp.col(p_col text, p_account text DEFAULT 'biz') RETURNS text LANGUAGE plpgsql AS $f$
DECLARE r text;
BEGIN
  EXECUTE format('SELECT %I::text FROM public.fiscal_profiles WHERE account_id = $1', p_col)
    INTO r USING pg_temp.id(p_account || '.account');
  RETURN r;
END $f$;

-- ── Fixtures ─────────────────────────────────────────────────────────────────
DO $$
DECLARE v_profile uuid; v_member uuid;
BEGIN
  PERFORM pg_temp.new_user('biz');
  PERFORM pg_temp.put('owner.user', pg_temp.id('biz.user'));
  PERFORM pg_temp.member('admin',      'biz', ARRAY['admin']);
  PERFORM pg_temp.member('seller',     'biz', ARRAY['seller']);
  PERFORM pg_temp.member('cashier',    'biz', ARRAY['cashier']);
  PERFORM pg_temp.member('stock',      'biz', ARRAY['stock']);
  PERFORM pg_temp.member('purchases',  'biz', ARRAY['purchases']);
  PERFORM pg_temp.member('accountant', 'biz', ARRAY['accountant']);
  PERFORM pg_temp.member('viewer',     'biz', ARRAY['viewer']);
  PERFORM pg_temp.member('exadmin',    'biz', ARRAY['seller'], ARRAY['admin']);

  INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente, delegacion_autorizada,
                                      razon_social, domicilio_comercial, iibb_condition, inicio_actividades)
  VALUES (pg_temp.id('biz.account'), '20123456786', 'monotributista', 'produccion', true,
          'Gate FSR SRL', 'Calle Falsa 123', 'exento', DATE '2020-01-15') RETURNING id INTO v_profile;
  PERFORM pg_temp.put('biz.profile', v_profile);

  -- Cuenta sin perfil fiscal, para el alta.
  PERFORM pg_temp.new_user('fresh');

  -- `dual` es dueño de su cuenta (con perfil) y vendedor en la del negocio.
  PERFORM pg_temp.new_user('dual');
  INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente)
  VALUES (pg_temp.id('dual.account'), '20111111112', 'monotributista', 'homologacion');
  INSERT INTO public.account_members (account_id, user_id, role)
  VALUES (pg_temp.id('biz.account'), pg_temp.id('dual.user'), 'member') RETURNING id INTO v_member;
  DELETE FROM public.account_member_roles WHERE member_id = v_member;
  INSERT INTO public.account_member_roles (account_id, member_id, role)
  VALUES (pg_temp.id('biz.account'), v_member, 'seller');

  PERFORM pg_temp.eq('(setup) roles activos del dueño',
    (SELECT array_to_string(public.account_user_active_roles(pg_temp.id('biz.account'), pg_temp.id('owner.user')), ',')), 'owner');
  PERFORM pg_temp.eq('(setup) roles de dual en el negocio',
    (SELECT array_to_string(public.account_user_active_roles(pg_temp.id('biz.account'), pg_temp.id('dual.user')), ',')), 'seller');
  PERFORM pg_temp.eq('(setup) roles de dual en su cuenta',
    (SELECT array_to_string(public.account_user_active_roles(pg_temp.id('dual.account'), pg_temp.id('dual.user')), ',')), 'owner');
  PERFORM pg_temp.eq('(setup) la cuenta nueva no tiene perfil',
    (SELECT count(*)::text FROM public.fiscal_profiles WHERE account_id = pg_temp.id('fresh.account')), '0');
  RAISE NOTICE 'PASS (setup): cuenta con un miembro por rol y perfil en producción, cuenta sin perfil y usuario con dos cuentas.';
END $$;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b0;
DO $$
BEGIN
  PERFORM pg_temp.eq('(0) authenticated: SELECT/INSERT/UPDATE/DELETE/TRUNCATE',
    format('%s/%s/%s/%s/%s',
      has_table_privilege('authenticated', 'public.fiscal_profiles', 'SELECT'),
      has_table_privilege('authenticated', 'public.fiscal_profiles', 'INSERT'),
      has_table_privilege('authenticated', 'public.fiscal_profiles', 'UPDATE'),
      has_table_privilege('authenticated', 'public.fiscal_profiles', 'DELETE'),
      has_table_privilege('authenticated', 'public.fiscal_profiles', 'TRUNCATE')), 't/f/f/f/f');
  PERFORM pg_temp.eq('(0) anon sin nada',
    (SELECT string_agg(has_table_privilege('anon', 'public.fiscal_profiles', p)::text, '' ORDER BY p)
       FROM unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) AS p), 'falsefalsefalsefalsefalse');
  -- Un privilegio por columna reabriría la escritura sin que se vea en el de tabla.
  PERFORM pg_temp.eq('(0) sin privilegios de escritura por columna',
    format('%s/%s/%s/%s',
      has_any_column_privilege('authenticated', 'public.fiscal_profiles', 'INSERT'),
      has_any_column_privilege('authenticated', 'public.fiscal_profiles', 'UPDATE'),
      has_any_column_privilege('anon', 'public.fiscal_profiles', 'INSERT'),
      has_any_column_privilege('anon', 'public.fiscal_profiles', 'UPDATE')), 'f/f/f/f');
  PERFORM pg_temp.eq('(0) PUBLIC sin privilegios sobre la tabla',
    (SELECT count(*)::text FROM pg_class c, aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) a
      WHERE c.oid = 'public.fiscal_profiles'::regclass AND a.grantee = 0), '0');
  PERFORM pg_temp.eq('(0) policies de la tabla',
    (SELECT string_agg(polname::text || ':' || polcmd::text, ',' ORDER BY polname) FROM pg_policy
      WHERE polrelid = 'public.fiscal_profiles'::regclass), 'fiscal_profiles_member_select:r');
  PERFORM pg_temp.eq('(0) RLS activa', (SELECT relrowsecurity::text FROM pg_class WHERE oid = 'public.fiscal_profiles'::regclass), 'true');
  -- Los puntos de venta no cambian en esta entrega.
  PERFORM pg_temp.eq('(0) points_of_sale conserva INSERT y UPDATE',
    format('%s/%s', has_table_privilege('authenticated', 'public.points_of_sale', 'INSERT'),
                    has_table_privilege('authenticated', 'public.points_of_sale', 'UPDATE')), 't/t');
  -- La segunda capa de la Entrega A sigue puesta.
  PERFORM pg_temp.eq('(0) disparador de rol',
    (SELECT count(*)::text FROM pg_trigger WHERE tgrelid = 'public.fiscal_profiles'::regclass
        AND tgname = 'trg_authz_fiscal_profiles_owner_admin' AND tgenabled = 'O'), '1');
  RAISE NOTICE 'PASS (0): la aplicación sólo lee fiscal_profiles; sin policies de escritura ni privilegios por columna.';
END $$;
ROLLBACK TO SAVEPOINT b0;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b1;
DO $$
DECLARE v_who text; r record;
BEGIN
  FOREACH v_who IN ARRAY ARRAY['owner', 'admin', 'seller', 'cashier', 'stock', 'purchases', 'accountant', 'viewer'] LOOP
    PERFORM pg_temp.rejects('(1) UPDATE directo de ' || v_who, v_who,
      format('UPDATE public.fiscal_profiles SET ambiente = ''homologacion'' WHERE id = %L', pg_temp.id('biz.profile')), '42501');
    PERFORM pg_temp.rejects('(1) UPDATE de un dato menor de ' || v_who, v_who,
      format('UPDATE public.fiscal_profiles SET nombre_fantasia = ''x'' WHERE id = %L', pg_temp.id('biz.profile')), '42501');
    PERFORM pg_temp.rejects('(1) upsert directo de ' || v_who, v_who,
      format('INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition) VALUES (%L, ''20123456786'', ''monotributista'') '
             'ON CONFLICT (account_id) DO UPDATE SET ambiente = ''homologacion''', pg_temp.id('biz.account')), '42501');
    PERFORM pg_temp.rejects('(1) DELETE directo de ' || v_who, v_who,
      format('DELETE FROM public.fiscal_profiles WHERE id = %L', pg_temp.id('biz.profile')), '42501');
  END LOOP;
  -- Alta directa en una cuenta sin perfil, por su dueño.
  SELECT * INTO r FROM pg_temp.run_as('fresh',
    format('INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition) VALUES (%L, ''20000000001'', ''monotributista'')',
           pg_temp.id('fresh.account')), 'fresh');
  PERFORM pg_temp.eq('(1) alta directa del dueño', r.o_state, '42501');
  PERFORM pg_temp.eq('(1) ningún perfil creado',
    (SELECT count(*)::text FROM public.fiscal_profiles WHERE account_id = pg_temp.id('fresh.account')), '0');
  RAISE NOTICE 'PASS (1): INSERT, UPDATE, upsert y DELETE directos fallan por privilegio para los ocho roles, también el dueño.';
END $$;
ROLLBACK TO SAVEPOINT b1;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b2;
DO $$
DECLARE v_who text; r record; v_before bigint := pg_temp.audits();
BEGIN
  PERFORM pg_temp.accepts('(2) el dueño cambia por la función', 'owner', pg_temp.call('{"ambiente":"homologacion","nombre_fantasia":"Por la función"}'));
  PERFORM pg_temp.eq('(2) ambiente', pg_temp.col('ambiente'), 'homologacion');
  PERFORM pg_temp.eq('(2) lo no enviado se conserva', pg_temp.col('cuit') || '/' || pg_temp.col('iva_condition'), '20123456786/monotributista');
  PERFORM pg_temp.accepts('(2) el administrador cambia por la función', 'admin', pg_temp.call('{"ambiente":"produccion"}'));
  PERFORM pg_temp.eq('(2) ambiente de vuelta', pg_temp.col('ambiente'), 'produccion');
  PERFORM pg_temp.eq('(2) dos filas de rastro', (pg_temp.audits() - v_before)::text, '2');

  SELECT * INTO r FROM pg_temp.run_as('fresh', pg_temp.call('{"cuit":"20000000001","iva_condition":"monotributista"}'), 'fresh');
  PERFORM pg_temp.eq('(2) alta por la función (' || COALESCE(r.o_msg, '-') || ')', r.o_state, NULL);
  PERFORM pg_temp.eq('(2) perfil creado',
    (SELECT count(*)::text FROM public.fiscal_profiles WHERE account_id = pg_temp.id('fresh.account')), '1');

  FOREACH v_who IN ARRAY ARRAY['seller', 'cashier', 'stock', 'purchases', 'accountant'] LOOP
    PERFORM pg_temp.rejects('(2) ' || v_who || ' por la función', v_who, pg_temp.call('{"ambiente":"homologacion"}'), 'P0403');
  END LOOP;
  PERFORM pg_temp.rejects('(2) observador por la función', 'viewer', pg_temp.call('{"ambiente":"homologacion"}'), 'P0401');
  RAISE NOTICE 'PASS (2): la función guarda para dueño y administrador (alta y cambio, con rastro) y rechaza a los demás.';
END $$;
ROLLBACK TO SAVEPOINT b2;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b3;
DO $$
DECLARE v_who text; v_n integer;
BEGIN
  FOREACH v_who IN ARRAY ARRAY['owner', 'admin', 'seller', 'cashier', 'stock', 'purchases', 'accountant', 'viewer'] LOOP
    PERFORM pg_temp.claims(v_who);
    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO v_n FROM public.fiscal_profiles;
    RESET ROLE;
    PERFORM pg_temp.eq('(3) ' || v_who || ' lee sólo el perfil de su cuenta activa', v_n::text, '1');
  END LOOP;
  PERFORM pg_temp.claims('fresh', 'fresh');
  SET LOCAL ROLE authenticated;
  SELECT count(*) INTO v_n FROM public.fiscal_profiles;
  RESET ROLE;
  PERFORM pg_temp.eq('(3) otra cuenta no ve perfiles ajenos', v_n::text, '0');
  RAISE NOTICE 'PASS (3): la lectura no cambió: cada miembro ve el perfil de su cuenta y ninguno ajeno.';
END $$;
ROLLBACK TO SAVEPOINT b3;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b4;
DO $$
DECLARE v_profile uuid := pg_temp.id('biz.profile');
BEGIN
  PERFORM pg_temp.claims(NULL);
  UPDATE public.fiscal_profiles SET iibb_condition = 'gate privilegiada' WHERE id = v_profile;
  PERFORM pg_temp.eq('(4) sesión privilegiada', pg_temp.col('iibb_condition'), 'gate privilegiada');
  SET LOCAL ROLE service_role;
  UPDATE public.fiscal_profiles SET iibb_condition = 'gate servicio' WHERE id = v_profile;
  RESET ROLE;
  PERFORM pg_temp.eq('(4) service_role', pg_temp.col('iibb_condition'), 'gate servicio');
  RAISE NOTICE 'PASS (4): una sesión privilegiada y service_role siguen escribiendo la tabla.';
END $$;
ROLLBACK TO SAVEPOINT b4;

ROLLBACK;
