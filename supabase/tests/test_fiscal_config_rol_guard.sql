-- =============================================================================
-- GATE: test_fiscal_config_rol_guard.sql
-- CHANGE: fiscal-config-rol-guard, Entrega A (20261100000001) — CRÍTICO
--
-- El perfil fiscal y los puntos de venta los escriben sólo el dueño y el
-- administrador de la cuenta, por cualquier puerta (design D2 a D5 y D8).
-- EJECUTA cada caso con cada rol como `authenticated`; no alcanza con que los
-- disparadores existan.
--   (0) Estructura: disparadores, funciones sin EXECUTE, privilegios, bucket.
--   (1) Dueño y administrador escriben el perfil y los puntos de venta.
--   (2) Vendedor, cajero, depósito, compras y contable: P0403, nada cambia.
--   (3) Observador: P0401. Administrador vencido que sigue de vendedor: P0403.
--   (4) Ni el dueño muda una fila de cuenta ni un punto de venta de perfil.
--   (5) A quién alcanza el control: sesión privilegiada con claims residuales,
--       `authenticated` sin usuario, función SECURITY DEFINER.
--   (6) Borrado: cerrado por privilegio para la aplicación, libre para una
--       sesión privilegiada (los disparadores no cubren DELETE).
--   (7) Rastro en audit_logs.
--
-- Desde la Entrega C3 la aplicación no escribe `fiscal_profiles` directo. Los
-- bloques (1) a (7) reabren esa escritura dentro de la transacción del gate para
-- seguir ejerciendo los disparadores como segunda capa; el bloque (0) mide los
-- privilegios reales antes de reabrirla.
--
-- Todo dentro de una transacción con ROLLBACK: no deja fixtures. Sin ramas de
-- degradación. Para medir en rojo, correr sin ON_ERROR_STOP: cada bloque tiene
-- su SAVEPOINT. Corre en CI: KPI_Validation.yml con scripts/ci/run_gate_strict.py.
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
    RAISE EXCEPTION 'GATE FISCAL-CONFIG %: esperaba [%], obtuve [%]', p_label, COALESCE(p_want, '<null>'), COALESCE(p_got, '<null>');
  END IF;
END $f$;

-- Usuario nuevo con su cuenta propia (la crea handle_new_user).
CREATE FUNCTION pg_temp.new_user(p_who text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_user uuid := gen_random_uuid(); v_account uuid;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  VALUES (v_user, 'authenticated', 'authenticated', 'gate-fcrg-' || p_who || '@test.local', now(), now(),
          jsonb_build_object('name', 'Gate FCRG ' || p_who, 'phone', '', 'locality', '', 'province', ''));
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

-- Las escrituras que hace el producto sobre la configuración fiscal, como texto.
-- `p_n` vuelve único el número del punto de venta nuevo.
CREATE FUNCTION pg_temp.ops(p_n integer) RETURNS TABLE (label text, stmt text) LANGUAGE sql AS $f$
  SELECT * FROM (VALUES
    ('cambiar ambiente, condición y delegación',
     format('UPDATE public.fiscal_profiles SET ambiente = CASE ambiente WHEN ''produccion'' THEN ''homologacion'' ELSE ''produccion'' END, '
            'iva_condition = ''exento'', delegacion_autorizada = NOT delegacion_autorizada WHERE id = %L', pg_temp.id('biz.profile'))),
    ('cambiar el CUIT',
     format('UPDATE public.fiscal_profiles SET cuit = ''20990630053'' WHERE id = %L', pg_temp.id('biz.profile'))),
    ('upsert del backend',
     format('INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente) '
            'VALUES (%L, ''20990630061'', ''monotributista'', ''homologacion'') '
            'ON CONFLICT (account_id) DO UPDATE SET cuit = EXCLUDED.cuit, iva_condition = EXCLUDED.iva_condition, '
            'ambiente = EXCLUDED.ambiente', pg_temp.id('biz.account'))),
    ('alta de punto de venta',
     format('INSERT INTO public.points_of_sale (fiscal_profile_id, account_id, numero) VALUES (%L, %L, %s)',
            pg_temp.id('biz.profile'), pg_temp.id('biz.account'), 100 + p_n)),
    ('marcar predeterminado',
     format('UPDATE public.points_of_sale SET is_default = true WHERE id = %L AND is_active', pg_temp.id('biz.pv9999'))),
    ('cambiar el número',
     format('UPDATE public.points_of_sale SET numero = numero + 1000 WHERE id = %L', pg_temp.id('biz.pv3'))),
    ('baja de punto de venta',
     format('UPDATE public.points_of_sale SET is_active = false, is_default = false WHERE id = %L', pg_temp.id('biz.pv9999')))
  ) AS t(label, stmt);
$f$;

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

-- ── Fixtures ─────────────────────────────────────────────────────────────────
DO $$
DECLARE v_profile uuid; v_pv uuid;
BEGIN
  -- La cuenta del negocio y sus ocho miembros, uno por rol del catálogo.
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

  INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente, delegacion_autorizada)
  VALUES (pg_temp.id('biz.account'), '20990630045', 'monotributista', 'produccion', true) RETURNING id INTO v_profile;
  PERFORM pg_temp.put('biz.profile', v_profile);
  INSERT INTO public.points_of_sale (fiscal_profile_id, account_id, numero)
  VALUES (v_profile, pg_temp.id('biz.account'), 3) RETURNING id INTO v_pv;
  PERFORM pg_temp.put('biz.pv3', v_pv);
  INSERT INTO public.points_of_sale (fiscal_profile_id, account_id, numero)
  VALUES (v_profile, pg_temp.id('biz.account'), 9999) RETURNING id INTO v_pv;
  PERFORM pg_temp.put('biz.pv9999', v_pv);

  -- Otra cuenta donde el dueño del negocio también es dueño, con su propio perfil.
  PERFORM pg_temp.new_user('other');
  PERFORM pg_temp.member('owner2', 'other', ARRAY['owner']);
  INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente)
  VALUES (pg_temp.id('other.account'), '20990630088', 'monotributista', 'homologacion') RETURNING id INTO v_profile;
  PERFORM pg_temp.put('other.profile', v_profile);

  -- Controles de las fixtures: cada miembro tiene los roles activos pedidos.
  PERFORM pg_temp.eq('(setup) roles activos del vendedor',
    (SELECT array_to_string(public.account_user_active_roles(pg_temp.id('biz.account'), pg_temp.id('seller.user')), ',')), 'seller');
  PERFORM pg_temp.eq('(setup) roles activos del administrador vencido',
    (SELECT array_to_string(public.account_user_active_roles(pg_temp.id('biz.account'), pg_temp.id('exadmin.user')), ',')), 'seller');
  PERFORM pg_temp.eq('(setup) roles activos del dueño',
    (SELECT array_to_string(public.account_user_active_roles(pg_temp.id('biz.account'), pg_temp.id('owner.user')), ',')), 'owner');
  RAISE NOTICE 'PASS (setup): cuenta con un miembro por cada rol del catálogo, perfil fiscal y dos puntos de venta.';
END $$;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b0;
DO $$
DECLARE r record; v_oid oid;
BEGIN
  -- Los dos disparadores de control: BEFORE INSERT OR UPDATE, por fila, sin DELETE.
  -- tgtype: 1 = ROW, 2 = BEFORE, 4 = INSERT, 8 = DELETE, 16 = UPDATE.
  FOR r IN SELECT * FROM (VALUES
    ('fiscal_profiles', 'trg_authz_fiscal_profiles_owner_admin', 'fiscal_profiles_guard_owner_admin', 23),
    ('points_of_sale',  'trg_authz_points_of_sale_owner_admin',  'points_of_sale_guard_owner_admin',  23),
    ('fiscal_profiles', 'trg_audit_fiscal_profiles',             'fn_audit_fiscal_config',            21),
    ('points_of_sale',  'trg_audit_points_of_sale',              'fn_audit_fiscal_config',            21)
  ) AS t(tbl, trg, fn, tgtype)
  LOOP
    PERFORM pg_temp.eq('(0) disparador ' || r.trg,
      (SELECT p.proname || '/' || t.tgenabled::text || '/' || t.tgtype::text FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
        WHERE t.tgrelid = ('public.' || r.tbl)::regclass AND t.tgname = r.trg),
      r.fn || '/O/' || r.tgtype);
    v_oid := (SELECT oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn);
    PERFORM pg_temp.eq('(0) ' || r.fn || ' SECURITY DEFINER', (SELECT prosecdef::text FROM pg_proc WHERE oid = v_oid), 'true');
    PERFORM pg_temp.eq('(0) ' || r.fn || ' sin EXECUTE de aplicación',
      format('%s/%s', has_function_privilege('anon', v_oid, 'EXECUTE'),
                      has_function_privilege('authenticated', v_oid, 'EXECUTE')), 'f/f');
    PERFORM pg_temp.eq('(0) ' || r.fn || ' sin EXECUTE de PUBLIC',
      (SELECT count(*)::text FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
        WHERE p.oid = v_oid AND a.grantee = 0), '0');
  END LOOP;

  -- El control de rol es el primer BEFORE de cada tabla (Postgres los dispara por
  -- orden alfabético): autoriza antes de que hable cualquier otra validación.
  FOR r IN SELECT unnest(ARRAY['fiscal_profiles', 'points_of_sale']) AS tbl LOOP
    PERFORM pg_temp.eq('(0) primer BEFORE de ' || r.tbl,
      (SELECT t.tgname::text FROM pg_trigger t
        WHERE t.tgrelid = ('public.' || r.tbl)::regclass AND NOT t.tgisinternal AND (t.tgtype & 2) = 2
        ORDER BY t.tgname LIMIT 1),
      'trg_authz_' || r.tbl || '_owner_admin');
  END LOOP;

  -- El control puntual de is_default quedó reemplazado por el general.
  PERFORM pg_temp.eq('(0) disparador viejo de is_default',
    (SELECT count(*)::text FROM pg_trigger WHERE tgrelid = 'public.points_of_sale'::regclass AND tgname = 'trg_points_of_sale_guard_default'), '0');
  PERFORM pg_temp.eq('(0) función vieja de is_default',
    COALESCE(to_regprocedure('public.points_of_sale_guard_default_owner_admin()')::text, 'no existe'), 'no existe');

  -- Privilegios: anon nada; authenticated no borra ni vacía. Desde la Entrega C3 el perfil
  -- fiscal sólo se lee (se escribe por rpc_upsert_fiscal_profile); los puntos de venta siguen
  -- con INSERT y UPDATE.
  FOR r IN SELECT * FROM (VALUES ('public.fiscal_profiles', 'tff/ffff'), ('public.points_of_sale', 'ttt/ffff')) AS t(tbl, want) LOOP
    PERFORM pg_temp.eq('(0) anon sobre ' || r.tbl,
      (SELECT string_agg(has_table_privilege('anon', r.tbl, p)::text, '' ORDER BY p)
         FROM unnest(ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER']) AS p),
      'falsefalsefalsefalsefalsefalsefalse');
    PERFORM pg_temp.eq('(0) authenticated sobre ' || r.tbl,
      format('%s%s%s/%s%s%s%s',
        has_table_privilege('authenticated', r.tbl, 'SELECT'), has_table_privilege('authenticated', r.tbl, 'INSERT'),
        has_table_privilege('authenticated', r.tbl, 'UPDATE'), has_table_privilege('authenticated', r.tbl, 'DELETE'),
        has_table_privilege('authenticated', r.tbl, 'TRUNCATE'), has_table_privilege('authenticated', r.tbl, 'REFERENCES'),
        has_table_privilege('authenticated', r.tbl, 'TRIGGER')),
      r.want);
  END LOOP;

  -- El bucket del certificado por cuenta queda sin policies para la aplicación.
  PERFORM pg_temp.eq('(0) policies afip_certs_* en storage.objects',
    (SELECT count(*)::text FROM pg_policies WHERE schemaname = 'storage' AND tablename = 'objects' AND policyname LIKE 'afip\_certs\_%'), '0');

  -- El helper canónico sigue siendo interno.
  v_oid := 'public._account_assert_capability(uuid, text[], text)'::regprocedure;
  PERFORM pg_temp.eq('(0) _account_assert_capability interna',
    format('%s/%s', has_function_privilege('anon', v_oid, 'EXECUTE'), has_function_privilege('authenticated', v_oid, 'EXECUTE')), 'f/f');
  RAISE NOTICE 'PASS (0): disparadores de control y de rastro, funciones internas, privilegios y bucket.';
END $$;
ROLLBACK TO SAVEPOINT b0;

-- fiscal-config-rol-guard, Entrega C3 (20261108000001): la aplicación ya no escribe
-- `fiscal_profiles` directo (sin INSERT ni UPDATE, sin policies de escritura). Para
-- seguir ejerciendo los disparadores como segunda capa —qué pasaría si esa puerta se
-- reabriera— se reabre SÓLO dentro de esta transacción, que se revierte.
GRANT INSERT, UPDATE ON public.fiscal_profiles TO authenticated;
CREATE POLICY gate_reopen_writer_insert ON public.fiscal_profiles
  FOR INSERT TO authenticated WITH CHECK (public.is_account_writer(account_id));
CREATE POLICY gate_reopen_writer_update ON public.fiscal_profiles
  FOR UPDATE TO authenticated
  USING (account_id IN (SELECT public.current_account_ids()))
  WITH CHECK (public.is_account_writer(account_id));

-- ═══════════════════════════════════════════════════════════════════════════
-- (1) Dueño y administrador: todas las escrituras del producto pasan.
SAVEPOINT b1;
DO $$
DECLARE r record; v_who text; v_n integer := 0;
BEGIN
  FOREACH v_who IN ARRAY ARRAY['owner', 'admin'] LOOP
    v_n := v_n + 1;
    FOR r IN SELECT * FROM pg_temp.ops(v_n) LOOP
      PERFORM pg_temp.accepts('(1) ' || v_who || ': ' || r.label, v_who, r.stmt);
    END LOOP;
    -- Dejar el punto de venta 9999 activo otra vez para el siguiente rol.
    PERFORM pg_temp.accepts('(1) ' || v_who || ': reactivar', v_who,
      format('UPDATE public.points_of_sale SET is_active = true WHERE id = %L', pg_temp.id('biz.pv9999')));
  END LOOP;
  PERFORM pg_temp.eq('(1) el perfil quedó escrito por el administrador',
    (SELECT cuit || '/' || iva_condition || '/' || ambiente FROM public.fiscal_profiles WHERE id = pg_temp.id('biz.profile')),
    '20990630061/monotributista/homologacion');
  PERFORM pg_temp.eq('(1) puntos de venta de la cuenta',
    (SELECT count(*)::text FROM public.points_of_sale WHERE account_id = pg_temp.id('biz.account')), '4');
  RAISE NOTICE 'PASS (1): el dueño y el administrador cambian el perfil, dan de alta y de baja puntos de venta y marcan el predeterminado.';
END $$;
ROLLBACK TO SAVEPOINT b1;

-- ═══════════════════════════════════════════════════════════════════════════
-- (2) Los cinco roles de carga que no configuran: P0403 y nada cambia.
SAVEPOINT b2;
DO $$
DECLARE r record; v_who text; v_n integer := 10; v_res record;
BEGIN
  FOREACH v_who IN ARRAY ARRAY['seller', 'cashier', 'stock', 'purchases', 'accountant'] LOOP
    v_n := v_n + 1;
    -- Control: es un rol de escritura (la RLS lo dejaría pasar). El rechazo es del control de rol.
    PERFORM pg_temp.claims(v_who);
    PERFORM pg_temp.eq('(2) control: ' || v_who || ' es escritor', public.is_account_writer(pg_temp.id('biz.account'))::text, 'true');
    FOR r IN SELECT * FROM pg_temp.ops(v_n) LOOP
      PERFORM pg_temp.rejects('(2) ' || v_who || ': ' || r.label, v_who, r.stmt, 'P0403');
    END LOOP;
  END LOOP;
  -- El mensaje nombra el motivo estable.
  SELECT * INTO v_res FROM pg_temp.run_as('seller',
    format('UPDATE public.fiscal_profiles SET ambiente = ''homologacion'' WHERE id = %L', pg_temp.id('biz.profile')));
  IF position('insufficient_role' in COALESCE(v_res.o_msg, '')) = 0 THEN
    RAISE EXCEPTION 'GATE FISCAL-CONFIG (2): el rechazo no nombra insufficient_role: %', v_res.o_msg;
  END IF;
  RAISE NOTICE 'PASS (2): vendedor, cajero, depósito, compras y contable reciben P0403 en cada escritura y nada cambia.';
END $$;
ROLLBACK TO SAVEPOINT b2;

-- ═══════════════════════════════════════════════════════════════════════════
-- (3) Observador y administrador vencido.
SAVEPOINT b3;
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM pg_temp.ops(21) LOOP
    PERFORM pg_temp.rejects('(3) observador: ' || r.label, 'viewer', r.stmt, 'P0401');
  END LOOP;
  FOR r IN SELECT * FROM pg_temp.ops(22) LOOP
    PERFORM pg_temp.rejects('(3) administrador vencido: ' || r.label, 'exadmin', r.stmt, 'P0403');
  END LOOP;
  RAISE NOTICE 'PASS (3): el observador recibe P0401 y un rol de administrador vencido no autoriza (P0403).';
END $$;
ROLLBACK TO SAVEPOINT b3;

-- ═══════════════════════════════════════════════════════════════════════════
-- (4) Ni el dueño muda un perfil o un punto de venta de cuenta, ni un punto de venta de perfil.
SAVEPOINT b4;
DO $$
DECLARE v_res record; v_snap text := pg_temp.snap();
BEGIN
  -- owner2 es dueño de las dos cuentas: el rechazo no es por rol.
  INSERT INTO public.account_members (account_id, user_id, role)
  VALUES (pg_temp.id('biz.account'), pg_temp.id('owner2.user'), 'member');
  DELETE FROM public.account_member_roles
   WHERE member_id = (SELECT id FROM public.account_members WHERE account_id = pg_temp.id('biz.account') AND user_id = pg_temp.id('owner2.user'));
  INSERT INTO public.account_member_roles (account_id, member_id, role)
  SELECT pg_temp.id('biz.account'), id, 'owner' FROM public.account_members
   WHERE account_id = pg_temp.id('biz.account') AND user_id = pg_temp.id('owner2.user');

  SELECT * INTO v_res FROM pg_temp.run_as('owner2',
    format('UPDATE public.points_of_sale SET account_id = %L WHERE id = %L', pg_temp.id('other.account'), pg_temp.id('biz.pv3')));
  PERFORM pg_temp.eq('(4) mudar un punto de venta de cuenta (' || COALESCE(v_res.o_msg, 'no falló') || ')', v_res.o_state, 'P0401');
  SELECT * INTO v_res FROM pg_temp.run_as('owner2',
    format('UPDATE public.points_of_sale SET fiscal_profile_id = %L WHERE id = %L', pg_temp.id('other.profile'), pg_temp.id('biz.pv3')));
  PERFORM pg_temp.eq('(4) mudar un punto de venta de perfil (' || COALESCE(v_res.o_msg, 'no falló') || ')', v_res.o_state, 'P0401');
  -- El perfil: la cuenta destino ya tiene el suyo (UNIQUE), así que se prueba contra una cuenta sin perfil.
  DELETE FROM public.fiscal_profiles WHERE id = pg_temp.id('other.profile');
  SELECT * INTO v_res FROM pg_temp.run_as('owner2',
    format('UPDATE public.fiscal_profiles SET account_id = %L WHERE id = %L', pg_temp.id('other.account'), pg_temp.id('biz.profile')));
  PERFORM pg_temp.eq('(4) mudar el perfil de cuenta (' || COALESCE(v_res.o_msg, 'no falló') || ')', v_res.o_state, 'P0401');
  PERFORM pg_temp.eq('(4) la configuración del negocio no cambió', pg_temp.snap(), v_snap);
  RAISE NOTICE 'PASS (4): account_id y fiscal_profile_id no se pueden cambiar, tampoco para el dueño de las dos cuentas.';
END $$;
ROLLBACK TO SAVEPOINT b4;

-- ═══════════════════════════════════════════════════════════════════════════
-- (5) A quién alcanza el control.
SAVEPOINT b5;
CREATE FUNCTION public._gate_fcrg_definer_touch(p_profile uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path TO 'public' AS $f$
  UPDATE public.fiscal_profiles SET iibb_condition = 'gate definer' WHERE id = p_profile;
$f$;
GRANT EXECUTE ON FUNCTION public._gate_fcrg_definer_touch(uuid) TO authenticated;
DO $$
DECLARE v_res record; v_rows integer; v_snap text;
BEGIN
  -- a) Sesión privilegiada con los claims de un vendedor todavía puestos: escribe.
  PERFORM pg_temp.claims('seller');
  PERFORM pg_temp.eq('(5a) control: quedan los claims del vendedor', (SELECT auth.uid())::text, pg_temp.id('seller.user')::text);
  PERFORM pg_temp.eq('(5a) control: sin rol de aplicación', COALESCE(current_setting('role', true), 'none'), 'none');
  UPDATE public.fiscal_profiles SET iibb_condition = 'gate privilegiada' WHERE id = pg_temp.id('biz.profile');
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  PERFORM pg_temp.eq('(5a) la sesión privilegiada escribe', v_rows::text, '1');
  INSERT INTO public.points_of_sale (fiscal_profile_id, account_id, numero)
  VALUES (pg_temp.id('biz.profile'), pg_temp.id('biz.account'), 31);

  -- b) `authenticated` sin usuario: la fila ajena no se ve (0 filas) y un alta se rechaza.
  v_snap := pg_temp.snap();
  SELECT * INTO v_res FROM pg_temp.run_as(NULL,
    format('UPDATE public.fiscal_profiles SET ambiente = ''homologacion'' WHERE id = %L', pg_temp.id('biz.profile')));
  PERFORM pg_temp.eq('(5b) UPDATE sin usuario: sin error (' || COALESCE(v_res.o_msg, '-') || ')', v_res.o_state, NULL);
  PERFORM pg_temp.eq('(5b) UPDATE sin usuario: 0 filas', v_res.o_rows::text, '0');
  SELECT * INTO v_res FROM pg_temp.run_as(NULL,
    format('INSERT INTO public.points_of_sale (fiscal_profile_id, account_id, numero) VALUES (%L, %L, 32)',
           pg_temp.id('biz.profile'), pg_temp.id('biz.account')));
  PERFORM pg_temp.eq('(5b) INSERT sin usuario (' || COALESCE(v_res.o_msg, 'no falló') || ')', v_res.o_state, 'P0401');
  PERFORM pg_temp.eq('(5b) sin cambios', pg_temp.snap(), v_snap);

  -- c) Una función SECURITY DEFINER invocada por un vendedor: el control sigue activo
  --    (current_user es el dueño de la función, pero el rol de la sesión es authenticated).
  PERFORM pg_temp.rejects('(5c) función DEFINER invocada por un vendedor', 'seller',
    format('SELECT public._gate_fcrg_definer_touch(%L)', pg_temp.id('biz.profile')), 'P0403');
  PERFORM pg_temp.accepts('(5c) la misma función invocada por el dueño', 'owner',
    format('SELECT public._gate_fcrg_definer_touch(%L)', pg_temp.id('biz.profile')));
  PERFORM pg_temp.eq('(5c) el dueño sí escribió por la función',
    (SELECT iibb_condition FROM public.fiscal_profiles WHERE id = pg_temp.id('biz.profile')), 'gate definer');
  RAISE NOTICE 'PASS (5): la sesión privilegiada escribe aunque queden claims; authenticated sin usuario no; una función DEFINER no esquiva el control.';
END $$;
ROLLBACK TO SAVEPOINT b5;

-- ═══════════════════════════════════════════════════════════════════════════
-- (6) Borrado.
SAVEPOINT b6;
DO $$
DECLARE v_res record; v_rows integer;
BEGIN
  -- La aplicación no borra: ni el dueño.
  SELECT * INTO v_res FROM pg_temp.run_as('owner',
    format('DELETE FROM public.points_of_sale WHERE id = %L', pg_temp.id('biz.pv3')));
  PERFORM pg_temp.eq('(6) DELETE de un punto de venta por el dueño (' || COALESCE(v_res.o_msg, 'no falló') || ')', v_res.o_state, '42501');
  SELECT * INTO v_res FROM pg_temp.run_as('owner',
    format('DELETE FROM public.fiscal_profiles WHERE id = %L', pg_temp.id('biz.profile')));
  PERFORM pg_temp.eq('(6) DELETE del perfil por el dueño (' || COALESCE(v_res.o_msg, 'no falló') || ')', v_res.o_state, '42501');
  PERFORM pg_temp.eq('(6) siguen las dos filas de puntos de venta',
    (SELECT count(*)::text FROM public.points_of_sale WHERE account_id = pg_temp.id('biz.account')), '2');

  -- Una sesión privilegiada sí borra, y el perfil arrastra sus puntos de venta: el control
  -- de rol no se cruza con el borrado en cascada de una cuenta que se elimina.
  PERFORM pg_temp.claims('seller');
  DELETE FROM public.fiscal_profiles WHERE id = pg_temp.id('biz.profile');
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  PERFORM pg_temp.eq('(6) la sesión privilegiada borra el perfil', v_rows::text, '1');
  PERFORM pg_temp.eq('(6) los puntos de venta se fueron en cascada',
    (SELECT count(*)::text FROM public.points_of_sale WHERE account_id = pg_temp.id('biz.account')), '0');
  RAISE NOTICE 'PASS (6): la aplicación no borra (42501) y el borrado privilegiado en cascada no queda bloqueado.';
END $$;
ROLLBACK TO SAVEPOINT b6;

-- ═══════════════════════════════════════════════════════════════════════════
-- (7) Rastro.
SAVEPOINT b7;
DO $$
DECLARE v_before bigint; v_row public.audit_logs; v_res record; v_ghost uuid;
BEGIN
  -- El alta de las fixtures (sesión privilegiada, sin usuario) ya dejó rastro.
  PERFORM pg_temp.eq('(7) alta del perfil',
    (SELECT count(*)::text FROM public.audit_logs WHERE account_id = pg_temp.id('biz.account')
        AND action = 'fiscal_profile.created' AND entity_type = 'fiscal_profile' AND entity_id = pg_temp.id('biz.profile')
        AND user_id IS NULL AND metadata->>'ambiente' = 'produccion' AND metadata->>'cuit' = '20990630045'), '1');
  PERFORM pg_temp.eq('(7) alta de los dos puntos de venta',
    (SELECT count(*)::text FROM public.audit_logs WHERE account_id = pg_temp.id('biz.account')
        AND action = 'point_of_sale.created' AND entity_type = 'point_of_sale'), '2');

  -- Cambio de ambiente por el dueño: valor anterior, valor nuevo y quién.
  v_before := pg_temp.audits();
  PERFORM pg_temp.accepts('(7) el dueño pasa a homologación', 'owner',
    format('UPDATE public.fiscal_profiles SET ambiente = ''homologacion'', razon_social = ''Gate SA'' WHERE id = %L', pg_temp.id('biz.profile')));
  PERFORM pg_temp.eq('(7) una fila por el cambio', (pg_temp.audits() - v_before)::text, '1');
  SELECT * INTO v_row FROM public.audit_logs
   WHERE account_id = pg_temp.id('biz.account') AND action = 'fiscal_profile.updated' ORDER BY created_at DESC, id DESC LIMIT 1;
  PERFORM pg_temp.eq('(7) quién', v_row.user_id::text, pg_temp.id('owner.user')::text);
  PERFORM pg_temp.eq('(7) ambiente antes y después',
    (v_row.metadata->'changes'->'ambiente'->>'before') || '→' || (v_row.metadata->'changes'->'ambiente'->>'after'), 'produccion→homologacion');
  PERFORM pg_temp.eq('(7) las demás columnas sólo por nombre', (v_row.metadata->'other_changed')::text, '["razon_social"]');
  PERFORM pg_temp.eq('(7) sin el valor de la razón social', (v_row.metadata::text LIKE '%Gate SA%')::text, 'false');

  -- Guardar lo mismo no deja rastro.
  v_before := pg_temp.audits();
  PERFORM pg_temp.accepts('(7) guardado idéntico', 'owner',
    format('UPDATE public.fiscal_profiles SET ambiente = ''homologacion'', razon_social = ''Gate SA'' WHERE id = %L', pg_temp.id('biz.profile')));
  PERFORM pg_temp.eq('(7) guardado idéntico sin fila', (pg_temp.audits() - v_before)::text, '0');

  -- Baja de un punto de venta por el administrador.
  PERFORM pg_temp.accepts('(7) el administrador da de baja el 9999', 'admin',
    format('UPDATE public.points_of_sale SET is_active = false, is_default = false WHERE id = %L', pg_temp.id('biz.pv9999')));
  SELECT * INTO v_row FROM public.audit_logs
   WHERE account_id = pg_temp.id('biz.account') AND entity_id = pg_temp.id('biz.pv9999') ORDER BY created_at DESC, id DESC LIMIT 1;
  PERFORM pg_temp.eq('(7) acción de la baja', v_row.action, 'point_of_sale.deactivated');
  PERFORM pg_temp.eq('(7) número y quién', (v_row.metadata->>'numero') || '/' || v_row.user_id::text, '9999/' || pg_temp.id('admin.user')::text);

  -- Predeterminado.
  PERFORM pg_temp.accepts('(7) el dueño marca el 3 como predeterminado', 'owner',
    format('UPDATE public.points_of_sale SET is_default = true WHERE id = %L', pg_temp.id('biz.pv3')));
  PERFORM pg_temp.eq('(7) acción del predeterminado',
    (SELECT action FROM public.audit_logs WHERE account_id = pg_temp.id('biz.account') AND entity_id = pg_temp.id('biz.pv3')
      ORDER BY created_at DESC, id DESC LIMIT 1), 'point_of_sale.default_changed');

  -- Reactivación.
  PERFORM pg_temp.accepts('(7) el dueño reactiva el 9999', 'owner',
    format('UPDATE public.points_of_sale SET is_active = true WHERE id = %L', pg_temp.id('biz.pv9999')));
  PERFORM pg_temp.eq('(7) acción de la reactivación',
    (SELECT action FROM public.audit_logs WHERE account_id = pg_temp.id('biz.account') AND entity_id = pg_temp.id('biz.pv9999')
      ORDER BY created_at DESC, id DESC LIMIT 1), 'point_of_sale.reactivated');

  -- Un intento rechazado no deja rastro (lo comprueba `rejects`).
  PERFORM pg_temp.rejects('(7) intento del cajero', 'cashier',
    format('UPDATE public.fiscal_profiles SET ambiente = ''produccion'' WHERE id = %L', pg_temp.id('biz.profile')), 'P0403');

  -- Sesión privilegiada con los claims de un usuario que no existe: el cambio se guarda y
  -- el rastro queda sin usuario. Con la clave foránea de producción, guardar ese uid en
  -- audit_logs abortaría la escritura que se está registrando.
  PERFORM pg_temp.eq('(7) control: audit_logs.user_id referencia auth.users',
    (SELECT count(*)::text FROM pg_constraint c
      WHERE c.conrelid = 'public.audit_logs'::regclass AND c.contype = 'f' AND c.confrelid = 'auth.users'::regclass), '1');
  v_ghost := gen_random_uuid();
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_ghost::text, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', v_ghost::text, true);
  PERFORM pg_temp.eq('(7) control: el uid de la sesión no existe', (SELECT auth.uid())::text, v_ghost::text);
  v_before := pg_temp.audits();
  UPDATE public.fiscal_profiles SET ambiente = 'produccion' WHERE id = pg_temp.id('biz.profile');
  PERFORM pg_temp.eq('(7) usuario inexistente: una fila de rastro', (pg_temp.audits() - v_before)::text, '1');
  PERFORM pg_temp.eq('(7) usuario inexistente: el rastro queda sin usuario',
    (SELECT COALESCE(user_id::text, 'sin usuario') FROM public.audit_logs
      WHERE account_id = pg_temp.id('biz.account') AND action = 'fiscal_profile.updated'
      ORDER BY created_at DESC, id DESC LIMIT 1), 'sin usuario');
  RAISE NOTICE 'PASS (7): alta, cambio con valor anterior y nuevo, baja, predeterminado y reactivación quedan en audit_logs; lo idéntico y lo rechazado, no; un uid inexistente queda sin usuario.';
END $$;
ROLLBACK TO SAVEPOINT b7;

ROLLBACK;
