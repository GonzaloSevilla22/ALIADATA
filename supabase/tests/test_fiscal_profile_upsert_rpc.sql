-- =============================================================================
-- GATE: test_fiscal_profile_upsert_rpc.sql
-- CHANGE: fiscal-config-rol-guard, Entrega C1 (20261107000001) — CRÍTICO
--
-- `rpc_upsert_fiscal_profile(p_patch jsonb)` es la única función por la que se
-- va a escribir el perfil fiscal (design D11). El gate la EJECUTA con cada rol
-- como `authenticated`; no alcanza con que exista.
--   (0) Estructura: una sola definición, SECURITY DEFINER, ACL, helper interno.
--   (1) Dueño y administrador guardan; queda rastro en audit_logs.
--   (2) Los demás roles: P0403; el observador, P0401. Nada cambia.
--   (3) Guardado parcial: lo ausente se conserva (ambiente, CUIT, condición);
--       null borra donde se puede y es P0400 donde no; en blanco es null.
--   (4) Alta: exige CUIT y condición; nace en homologación.
--   (5) Lista cerrada y validación: clave ajena, CUIT inválido, valores fuera
--       de lista, tipos, largos, fecha futura. Todo P0400 sin escribir.
--   (6) Fecha de confirmación de la modalidad: la pone el servidor.
--   (7) Cuenta activa: la función opera sólo sobre ella y no la recibe.
--   (8) Validación de CUIT: casos compartidos con el backend y el frontend.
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
    RAISE EXCEPTION 'GATE FISCAL-UPSERT %: esperaba [%], obtuve [%]', p_label, COALESCE(p_want, '<null>'), COALESCE(p_got, '<null>');
  END IF;
END $f$;

-- Usuario nuevo con su cuenta propia (la crea handle_new_user).
CREATE FUNCTION pg_temp.new_user(p_who text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_user uuid := gen_random_uuid(); v_account uuid;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  VALUES (v_user, 'authenticated', 'authenticated', 'gate-fpu-' || p_who || '@test.local', now(), now(),
          jsonb_build_object('name', 'Gate FPU ' || p_who, 'phone', '', 'locality', '', 'province', ''));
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
          'Gate FPU SRL', 'Calle Falsa 123', 'exento', DATE '2020-01-15') RETURNING id INTO v_profile;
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
DECLARE v_fn oid := to_regprocedure('public.rpc_upsert_fiscal_profile(jsonb)');
        v_aux oid := to_regprocedure('public._fiscal_is_valid_cuit(text)');
BEGIN
  PERFORM pg_temp.eq('(0) la función existe', (v_fn IS NOT NULL)::text, 'true');
  PERFORM pg_temp.eq('(0) una sola definición',
    (SELECT count(*)::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'rpc_upsert_fiscal_profile'), '1');
  PERFORM pg_temp.eq('(0) SECURITY DEFINER con search_path fijo',
    (SELECT prosecdef::text || '/' || (proconfig IS NOT NULL AND EXISTS (SELECT 1 FROM unnest(proconfig) c WHERE c LIKE 'search_path=%'))::text
       FROM pg_proc WHERE oid = v_fn), 'true/true');
  PERFORM pg_temp.eq('(0) devuelve jsonb y recibe sólo el pedido',
    (SELECT prorettype::regtype::text || '/' || pg_get_function_identity_arguments(oid) FROM pg_proc WHERE oid = v_fn), 'jsonb/p_patch jsonb');
  PERFORM pg_temp.eq('(0) EXECUTE: anon/authenticated/service_role',
    format('%s/%s/%s', has_function_privilege('anon', v_fn, 'EXECUTE'), has_function_privilege('authenticated', v_fn, 'EXECUTE'),
                       has_function_privilege('service_role', v_fn, 'EXECUTE')), 'f/t/t');
  PERFORM pg_temp.eq('(0) sin EXECUTE de PUBLIC',
    (SELECT count(*)::text FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
      WHERE p.oid = v_fn AND a.grantee = 0), '0');
  PERFORM pg_temp.eq('(0) el validador de CUIT existe', (v_aux IS NOT NULL)::text, 'true');
  PERFORM pg_temp.eq('(0) el validador de CUIT es interno',
    format('%s/%s', has_function_privilege('anon', v_aux, 'EXECUTE'), has_function_privilege('authenticated', v_aux, 'EXECUTE')), 'f/f');
  PERFORM pg_temp.eq('(0) el validador sin EXECUTE de PUBLIC',
    (SELECT count(*)::text FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
      WHERE p.oid = v_aux AND a.grantee = 0), '0');
  RAISE NOTICE 'PASS (0): una definición SECURITY DEFINER, sin anon ni PUBLIC, y el validador de CUIT es interno.';
END $$;
ROLLBACK TO SAVEPOINT b0;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b1;
DO $$
DECLARE v_before bigint; r record; v_out jsonb;
BEGIN
  v_before := pg_temp.audits();
  PERFORM pg_temp.accepts('(1) el dueño pasa a homologación', 'owner', pg_temp.call('{"ambiente":"homologacion"}'));
  PERFORM pg_temp.eq('(1) ambiente guardado', pg_temp.col('ambiente'), 'homologacion');
  PERFORM pg_temp.accepts('(1) el administrador cambia condición y CUIT', 'admin',
    pg_temp.call('{"iva_condition":"responsable_inscripto","cuit":"30-71234567-1"}'));
  PERFORM pg_temp.eq('(1) condición guardada', pg_temp.col('iva_condition'), 'responsable_inscripto');
  PERFORM pg_temp.eq('(1) CUIT guardado como se envió', pg_temp.col('cuit'), '30-71234567-1');
  PERFORM pg_temp.eq('(1) dos filas de rastro', (pg_temp.audits() - v_before)::text, '2');
  PERFORM pg_temp.eq('(1) el rastro nombra al administrador',
    (SELECT user_id::text FROM public.audit_logs WHERE account_id = pg_temp.id('biz.account')
        AND action = 'fiscal_profile.updated' ORDER BY created_at DESC, id DESC LIMIT 1), pg_temp.id('admin.user')::text);

  -- Lo que devuelve es la fila guardada.
  PERFORM pg_temp.claims('owner');
  SET LOCAL ROLE authenticated;
  v_out := public.rpc_upsert_fiscal_profile('{"nombre_fantasia":"La Esquina"}');
  RESET ROLE;
  PERFORM pg_temp.eq('(1) devuelve la fila: id', v_out->>'id', pg_temp.id('biz.profile')::text);
  PERFORM pg_temp.eq('(1) devuelve la fila: cuenta', v_out->>'account_id', pg_temp.id('biz.account')::text);
  PERFORM pg_temp.eq('(1) devuelve la fila: dato nuevo', v_out->>'nombre_fantasia', 'La Esquina');
  PERFORM pg_temp.eq('(1) devuelve la fila: dato conservado', v_out->>'razon_social', 'Gate FPU SRL');
  RAISE NOTICE 'PASS (1): dueño y administrador guardan por la función, con rastro y la fila guardada como respuesta.';
END $$;
ROLLBACK TO SAVEPOINT b1;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b2;
DO $$
DECLARE v_who text;
BEGIN
  FOREACH v_who IN ARRAY ARRAY['seller', 'cashier', 'stock', 'purchases', 'accountant', 'exadmin'] LOOP
    PERFORM pg_temp.rejects('(2) ' || v_who || ' cambia el ambiente', v_who, pg_temp.call('{"ambiente":"homologacion"}'), 'P0403');
    PERFORM pg_temp.rejects('(2) ' || v_who || ' cambia el CUIT', v_who, pg_temp.call('{"cuit":"20111111112"}'), 'P0403');
    PERFORM pg_temp.rejects('(2) ' || v_who || ' guarda un pedido vacío', v_who, pg_temp.call('{}'), 'P0403');
  END LOOP;
  PERFORM pg_temp.rejects('(2) el observador', 'viewer', pg_temp.call('{"ambiente":"homologacion"}'), 'P0401');
  -- El rol se controla antes que la lista cerrada: quien no configura no averigua qué claves existen.
  PERFORM pg_temp.rejects('(2) vendedor con clave ajena', 'seller', pg_temp.call('{"account_id":"x"}'), 'P0403');
  RAISE NOTICE 'PASS (2): vendedor, cajero, depósito, compras, contable y administrador vencido reciben P0403; el observador, P0401.';
END $$;
ROLLBACK TO SAVEPOINT b2;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b3;
DO $$
DECLARE v_snap text;
BEGIN
  -- Lo ausente se conserva: un guardado del domicilio no toca ambiente, CUIT ni condición.
  PERFORM pg_temp.accepts('(3) sólo el domicilio', 'owner', pg_temp.call('{"domicilio_comercial":"Av. Siempreviva 742"}'));
  PERFORM pg_temp.eq('(3) domicilio', pg_temp.col('domicilio_comercial'), 'Av. Siempreviva 742');
  PERFORM pg_temp.eq('(3) ambiente conservado', pg_temp.col('ambiente'), 'produccion');
  PERFORM pg_temp.eq('(3) CUIT conservado', pg_temp.col('cuit'), '20123456786');
  PERFORM pg_temp.eq('(3) condición conservada', pg_temp.col('iva_condition'), 'monotributista');
  PERFORM pg_temp.eq('(3) delegación conservada', pg_temp.col('delegacion_autorizada'), 'true');
  PERFORM pg_temp.eq('(3) alícuota conservada', pg_temp.col('iva_rate_default'), '21.00');
  PERFORM pg_temp.eq('(3) razón social conservada', pg_temp.col('razon_social'), 'Gate FPU SRL');

  -- Pedido vacío: no cambia nada y no deja rastro.
  v_snap := pg_temp.snap();
  PERFORM pg_temp.accepts('(3) pedido vacío', 'owner', pg_temp.call('{}'));
  PERFORM pg_temp.eq('(3) pedido vacío sin cambios', pg_temp.snap(), v_snap);

  -- null borra donde la columna lo admite; en blanco es null.
  PERFORM pg_temp.accepts('(3) null borra', 'owner',
    pg_temp.call('{"razon_social":null,"iibb_condition":null,"inicio_actividades":null,"domicilio_comercial":"   "}'));
  PERFORM pg_temp.eq('(3) razón social borrada', COALESCE(pg_temp.col('razon_social'), '<null>'), '<null>');
  PERFORM pg_temp.eq('(3) IIBB borrado', COALESCE(pg_temp.col('iibb_condition'), '<null>'), '<null>');
  PERFORM pg_temp.eq('(3) inicio borrado', COALESCE(pg_temp.col('inicio_actividades'), '<null>'), '<null>');
  PERFORM pg_temp.eq('(3) en blanco es null', COALESCE(pg_temp.col('domicilio_comercial'), '<null>'), '<null>');
  PERFORM pg_temp.accepts('(3) recorta el texto', 'owner', pg_temp.call('{"razon_social":"  Recortada SA  "}'));
  PERFORM pg_temp.eq('(3) texto recortado', pg_temp.col('razon_social'), 'Recortada SA');

  -- null donde no se puede: P0400, nada cambia.
  PERFORM pg_temp.rejects('(3) cuit null', 'owner', pg_temp.call('{"cuit":null}'), 'P0400');
  PERFORM pg_temp.rejects('(3) iva_condition null', 'owner', pg_temp.call('{"iva_condition":null}'), 'P0400');
  PERFORM pg_temp.rejects('(3) ambiente null', 'owner', pg_temp.call('{"ambiente":null}'), 'P0400');
  PERFORM pg_temp.rejects('(3) delegación null', 'owner', pg_temp.call('{"delegacion_autorizada":null}'), 'P0400');
  PERFORM pg_temp.rejects('(3) alícuota null', 'owner', pg_temp.call('{"iva_rate_default":null}'), 'P0400');
  -- Un rechazo no deja guardado lo válido del mismo pedido.
  PERFORM pg_temp.rejects('(3) válido + inválido', 'owner', pg_temp.call('{"ambiente":"homologacion","cuit":null}'), 'P0400');
  RAISE NOTICE 'PASS (3): lo ausente se conserva, null borra donde se puede y es P0400 donde no, y un rechazo no guarda nada.';
END $$;
ROLLBACK TO SAVEPOINT b3;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b4;
DO $$
DECLARE r record;
BEGIN
  -- La cuenta activa es la nueva, que no tiene perfil.
  SELECT * INTO r FROM pg_temp.run_as('fresh', pg_temp.call('{"iva_condition":"monotributista"}'), 'fresh');
  PERFORM pg_temp.eq('(4) alta sin CUIT', r.o_state, 'P0400');
  SELECT * INTO r FROM pg_temp.run_as('fresh', pg_temp.call('{"cuit":"20123456786"}'), 'fresh');
  PERFORM pg_temp.eq('(4) alta sin condición', r.o_state, 'P0400');
  SELECT * INTO r FROM pg_temp.run_as('fresh', pg_temp.call('{}'), 'fresh');
  PERFORM pg_temp.eq('(4) alta vacía', r.o_state, 'P0400');
  PERFORM pg_temp.eq('(4) ningún perfil creado',
    (SELECT count(*)::text FROM public.fiscal_profiles WHERE account_id = pg_temp.id('fresh.account')), '0');

  SELECT * INTO r FROM pg_temp.run_as('fresh',
    pg_temp.call('{"cuit":"20000000001","iva_condition":"monotributista","razon_social":"Nueva SA"}'), 'fresh');
  PERFORM pg_temp.eq('(4) alta completa (' || COALESCE(r.o_msg, '-') || ')', r.o_state, NULL);
  PERFORM pg_temp.eq('(4) un perfil',
    (SELECT count(*)::text FROM public.fiscal_profiles WHERE account_id = pg_temp.id('fresh.account')), '1');
  PERFORM pg_temp.eq('(4) nace en homologación', pg_temp.col('ambiente', 'fresh'), 'homologacion');
  PERFORM pg_temp.eq('(4) sin delegación', pg_temp.col('delegacion_autorizada', 'fresh'), 'false');
  PERFORM pg_temp.eq('(4) alícuota 21', pg_temp.col('iva_rate_default', 'fresh'), '21.00');
  PERFORM pg_temp.eq('(4) sin ruta de certificado', COALESCE(pg_temp.col('certificado_afip_path', 'fresh'), '<null>'), '<null>');
  PERFORM pg_temp.eq('(4) sin confirmación de modalidad', COALESCE(pg_temp.col('factura_a_confirmada_at', 'fresh'), '<null>'), '<null>');
  PERFORM pg_temp.eq('(4) rastro del alta',
    (SELECT count(*)::text FROM public.audit_logs WHERE account_id = pg_temp.id('fresh.account') AND action = 'fiscal_profile.created'), '1');

  -- Alta directamente en producción, si el pedido lo dice.
  DELETE FROM public.fiscal_profiles WHERE account_id = pg_temp.id('fresh.account');
  SELECT * INTO r FROM pg_temp.run_as('fresh',
    pg_temp.call('{"cuit":"20000000001","iva_condition":"responsable_inscripto","ambiente":"produccion","iva_rate_default":10.5}'), 'fresh');
  PERFORM pg_temp.eq('(4) alta en producción (' || COALESCE(r.o_msg, '-') || ')', r.o_state, NULL);
  PERFORM pg_temp.eq('(4) ambiente del alta', pg_temp.col('ambiente', 'fresh'), 'produccion');
  PERFORM pg_temp.eq('(4) alícuota del alta', pg_temp.col('iva_rate_default', 'fresh'), '10.50');
  RAISE NOTICE 'PASS (4): el alta exige CUIT y condición, nace en homologación y deja rastro.';
END $$;
ROLLBACK TO SAVEPOINT b4;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b5;
DO $$
DECLARE r record; v_tomorrow text := (((now() AT TIME ZONE 'America/Argentina/Buenos_Aires')::date) + 1)::text;
BEGIN
  -- Claves fuera de la lista cerrada.
  FOR r IN SELECT * FROM (VALUES
    ('{"id":"00000000-0000-0000-0000-000000000001"}'),
    ('{"account_id":"00000000-0000-0000-0000-000000000001"}'),
    ('{"created_at":"2020-01-01T00:00:00Z"}'),
    ('{"certificado_afip_path":"x/y.p12"}'),
    ('{"factura_a_confirmada_at":"2020-01-01T00:00:00Z"}'),
    ('{"ambiente":"homologacion","otra":1}'),
    ('{"Ambiente":"homologacion"}')
  ) AS t(patch) LOOP
    PERFORM pg_temp.rejects('(5) clave ajena ' || r.patch, 'owner', pg_temp.call(r.patch::jsonb), 'P0400');
  END LOOP;

  -- Pedido que no es un objeto.
  PERFORM pg_temp.rejects('(5) arreglo', 'owner', pg_temp.call('[]'), 'P0400');
  PERFORM pg_temp.rejects('(5) texto', 'owner', pg_temp.call('"ambiente"'), 'P0400');
  PERFORM pg_temp.rejects('(5) null de JSON', 'owner', pg_temp.call('null'), 'P0400');
  PERFORM pg_temp.rejects('(5) NULL de SQL', 'owner', 'SELECT public.rpc_upsert_fiscal_profile(NULL)', 'P0400');

  -- Valores.
  FOR r IN SELECT * FROM (VALUES
    ('{"cuit":"20123456780"}'),              -- dígito verificador
    ('{"cuit":"2012345678"}'),               -- diez dígitos
    ('{"cuit":"20-1234567-86"}'),            -- guiones mal puestos
    ('{"cuit":""}'),
    ('{"cuit":20123456786}'),                -- número, no texto
    ('{"iva_condition":"otra"}'),
    ('{"iva_condition":""}'),
    ('{"ambiente":"prod"}'),
    ('{"ambiente":"PRODUCCION"}'),
    ('{"ambiente":true}'),
    ('{"delegacion_autorizada":"true"}'),
    ('{"delegacion_autorizada":1}'),
    ('{"iva_rate_default":19}'),
    ('{"iva_rate_default":"21"}'),
    ('{"factura_a_modalidad":"otra"}'),
    ('{"factura_a_modalidad":3}'),
    ('{"razon_social":7}'),
    ('{"razon_social":{"a":1}}'),
    ('{"inicio_actividades":"15/01/2020"}'),
    ('{"inicio_actividades":"2020-02-30"}'),
    ('{"inicio_actividades":20200115}')
  ) AS t(patch) LOOP
    PERFORM pg_temp.rejects('(5) valor inválido ' || r.patch, 'owner', pg_temp.call(r.patch::jsonb), 'P0400');
  END LOOP;
  PERFORM pg_temp.rejects('(5) inicio futuro', 'owner', pg_temp.call(jsonb_build_object('inicio_actividades', v_tomorrow)), 'P0400');

  -- Largos.
  PERFORM pg_temp.rejects('(5) razón social de 121', 'owner', pg_temp.call(jsonb_build_object('razon_social', repeat('a', 121))), 'P0400');
  PERFORM pg_temp.rejects('(5) fantasía de 121', 'owner', pg_temp.call(jsonb_build_object('nombre_fantasia', repeat('a', 121))), 'P0400');
  PERFORM pg_temp.rejects('(5) domicilio de 201', 'owner', pg_temp.call(jsonb_build_object('domicilio_comercial', repeat('a', 201))), 'P0400');
  PERFORM pg_temp.rejects('(5) IIBB de 31', 'owner', pg_temp.call(jsonb_build_object('iibb_numero', repeat('1', 31))), 'P0400');
  PERFORM pg_temp.accepts('(5) los topes justos', 'owner', pg_temp.call(jsonb_build_object(
    'razon_social', repeat('a', 120), 'nombre_fantasia', repeat('b', 120),
    'domicilio_comercial', repeat('c', 200), 'iibb_numero', repeat('1', 30),
    'inicio_actividades', ((now() AT TIME ZONE 'America/Argentina/Buenos_Aires')::date)::text)));
  RAISE NOTICE 'PASS (5): claves fuera de la lista, pedidos que no son objeto y valores inválidos se rechazan con P0400 sin escribir.';
END $$;
ROLLBACK TO SAVEPOINT b5;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b6;
DO $$
DECLARE v_first timestamptz; v_second timestamptz;
BEGIN
  PERFORM pg_temp.eq('(6) control: sin confirmación', COALESCE(pg_temp.col('factura_a_confirmada_at'), '<null>'), '<null>');
  -- Un guardado sin modalidad no confirma.
  PERFORM pg_temp.accepts('(6) sin modalidad', 'owner', pg_temp.call('{"nombre_fantasia":"X"}'));
  PERFORM pg_temp.eq('(6) sigue sin confirmación', COALESCE(pg_temp.col('factura_a_confirmada_at'), '<null>'), '<null>');

  PERFORM pg_temp.accepts('(6) llega una modalidad', 'owner', pg_temp.call('{"factura_a_modalidad":"sin_leyenda"}'));
  v_first := pg_temp.col('factura_a_confirmada_at')::timestamptz;
  PERFORM pg_temp.eq('(6) modalidad guardada', pg_temp.col('factura_a_modalidad'), 'sin_leyenda');
  PERFORM pg_temp.eq('(6) confirmada con la hora del servidor',
    (v_first IS NOT NULL AND v_first BETWEEN now() AND clock_timestamp())::text, 'true');

  -- La misma modalidad otra vez vuelve a confirmar (levanta el bloqueo por la observación de ARCA).
  PERFORM pg_sleep(0.01);
  PERFORM pg_temp.accepts('(6) la misma modalidad', 'owner', pg_temp.call('{"factura_a_modalidad":"sin_leyenda"}'));
  v_second := pg_temp.col('factura_a_confirmada_at')::timestamptz;
  PERFORM pg_temp.eq('(6) la confirmación avanza', (v_second > v_first)::text, 'true');

  -- Un guardado posterior sin modalidad la conserva, con su fecha.
  PERFORM pg_temp.accepts('(6) otro campo', 'admin', pg_temp.call('{"nombre_fantasia":"Y"}'));
  PERFORM pg_temp.eq('(6) fecha conservada', (pg_temp.col('factura_a_confirmada_at')::timestamptz = v_second)::text, 'true');

  -- null borra la modalidad y no confirma de nuevo.
  PERFORM pg_temp.accepts('(6) modalidad null', 'owner', pg_temp.call('{"factura_a_modalidad":null}'));
  PERFORM pg_temp.eq('(6) modalidad borrada', COALESCE(pg_temp.col('factura_a_modalidad'), '<null>'), '<null>');
  PERFORM pg_temp.eq('(6) la fecha no se mueve', (pg_temp.col('factura_a_confirmada_at')::timestamptz = v_second)::text, 'true');

  -- La fecha no se puede mandar.
  PERFORM pg_temp.rejects('(6) fecha enviada por el usuario', 'owner',
    pg_temp.call('{"factura_a_modalidad":"sin_leyenda","factura_a_confirmada_at":"2001-01-01T00:00:00Z"}'), 'P0400');
  RAISE NOTICE 'PASS (6): la confirmación de la modalidad la fecha el servidor cada vez que llega una, y no se puede enviar.';
END $$;
ROLLBACK TO SAVEPOINT b6;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b7;
DO $$
DECLARE r record; v_biz text; v_dual text;
BEGIN
  v_biz  := (SELECT fp::text FROM public.fiscal_profiles fp WHERE account_id = pg_temp.id('biz.account'));
  v_dual := (SELECT fp::text FROM public.fiscal_profiles fp WHERE account_id = pg_temp.id('dual.account'));

  -- Dueño de su cuenta, vendedor en el negocio, con el negocio activo: P0403 y no toca ninguna.
  SELECT * INTO r FROM pg_temp.run_as('dual', pg_temp.call('{"ambiente":"produccion"}'), 'biz');
  PERFORM pg_temp.eq('(7) vendedor en la cuenta activa', r.o_state, 'P0403');
  PERFORM pg_temp.eq('(7) el negocio no cambia',
    (SELECT fp::text FROM public.fiscal_profiles fp WHERE account_id = pg_temp.id('biz.account')), v_biz);
  PERFORM pg_temp.eq('(7) su cuenta no cambia',
    (SELECT fp::text FROM public.fiscal_profiles fp WHERE account_id = pg_temp.id('dual.account')), v_dual);

  -- Con su cuenta activa guarda la suya y sólo la suya.
  SELECT * INTO r FROM pg_temp.run_as('dual', pg_temp.call('{"ambiente":"produccion"}'), 'dual');
  PERFORM pg_temp.eq('(7) dueño en su cuenta activa (' || COALESCE(r.o_msg, '-') || ')', r.o_state, NULL);
  PERFORM pg_temp.eq('(7) su cuenta cambia', pg_temp.col('ambiente', 'dual'), 'produccion');
  PERFORM pg_temp.eq('(7) el negocio sigue igual',
    (SELECT fp::text FROM public.fiscal_profiles fp WHERE account_id = pg_temp.id('biz.account')), v_biz);

  -- El dueño del negocio con su cuenta activa no alcanza la de otro.
  SELECT * INTO r FROM pg_temp.run_as('owner', pg_temp.call('{"razon_social":"Mía"}'), 'biz');
  PERFORM pg_temp.eq('(7) el dueño guarda lo suyo', r.o_state, NULL);
  PERFORM pg_temp.eq('(7) la cuenta ajena no recibe el cambio', COALESCE(pg_temp.col('razon_social', 'dual'), '<null>'), '<null>');

  -- Declarar una cuenta de la que no se es miembro: sin cuenta activa.
  SELECT * INTO r FROM pg_temp.run_as('owner', pg_temp.call('{"ambiente":"produccion"}'), 'dual');
  PERFORM pg_temp.eq('(7) cuenta declarada sin membresía', r.o_state, 'P0401');

  -- Sin usuario y como anon.
  PERFORM pg_temp.claims(NULL);
  SET LOCAL ROLE authenticated;
  BEGIN
    PERFORM public.rpc_upsert_fiscal_profile('{"ambiente":"homologacion"}');
    RESET ROLE;
    RAISE EXCEPTION 'GATE FISCAL-UPSERT (7): authenticated sin usuario pudo guardar';
  EXCEPTION WHEN SQLSTATE 'P0401' THEN RESET ROLE;
  END;
  SET LOCAL ROLE anon;
  BEGIN
    PERFORM public.rpc_upsert_fiscal_profile('{"ambiente":"homologacion"}');
    RESET ROLE;
    RAISE EXCEPTION 'GATE FISCAL-UPSERT (7): anon pudo ejecutar la función';
  EXCEPTION WHEN insufficient_privilege THEN RESET ROLE;
  END;
  RAISE NOTICE 'PASS (7): la función opera sólo sobre la cuenta activa; sin membresía o sin usuario es P0401 y anon no la ejecuta.';
END $$;
ROLLBACK TO SAVEPOINT b7;

-- ═══════════════════════════════════════════════════════════════════════════
-- Los mismos casos que frontend/__tests__/fixtures/cuit-cases.json (campo `base`);
-- backend/tests/test_cuit_validacion_tres_capas.py comprueba que la lista coincida.
SAVEPOINT b8;
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('20-12345678-6', true),
    ('30-71234567-1', true),
    ('30-00000000-7', true),
    (' 20-12345678-6 ', true),
    ('20123456786', true),
    ('30712345671', true),
    ('20111111112', true),
    ('20000000001', true),
    ('20-12345678-0', false),
    ('20123456780', false),
    ('2012345678', false),
    ('201234567860', false),
    ('20-1234567-86', false),
    ('20 12345678 6', false),
    ('2012345678a', false),
    ('20--123456786', false),
    ('', false),
    ('   ', false)
  ) AS t(value, want) LOOP
    PERFORM pg_temp.eq('(8) CUIT [' || r.value || ']', public._fiscal_is_valid_cuit(r.value)::text, r.want::text);
  END LOOP;
  PERFORM pg_temp.eq('(8) CUIT NULL', public._fiscal_is_valid_cuit(NULL)::text, 'false');
  RAISE NOTICE 'PASS (8): el validador de CUIT de la base acepta y rechaza los casos compartidos con el backend y el frontend.';
END $$;
ROLLBACK TO SAVEPOINT b8;

ROLLBACK;
