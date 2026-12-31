-- =============================================================================
-- GATE: test_fiscal_emision_rol_guard.sql
-- CHANGE: fiscal-config-rol-guard, Entrega B (20261101000001) — CRÍTICO
--
-- Emitir un comprobante fiscal de venta es de dueño, administrador, vendedor y
-- cajero (CAN_INVOICE), por cualquier camino (design D9 y D10). EJECUTA las
-- funciones con cada rol como `authenticated`.
--   (0) Estructura: el control está en rpc_emit_pending_cae; ACLs; la reserva de
--       número es interna; la emisión de suscripción no cambió.
--   (1) Dueño, administrador, vendedor y cajero emiten y reservan número.
--   (2) Depósito, compras y contable: P0403 sin reservar. Observador: P0401.
--   (3) Lo mismo por rpc_emit_sale_invoice sobre una orden confirmada.
--   (4) El POS con comprobante se rechaza completo para quien no emite.
--   (5) rpc_next_document_number no es ejecutable por la aplicación.
--
-- Todo dentro de una transacción con ROLLBACK. Sin ramas de degradación. Corre
-- en CI: KPI_Validation.yml con scripts/ci/run_gate_strict.py.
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
    RAISE EXCEPTION 'GATE FISCAL-EMISION %: esperaba [%], obtuve [%]', p_label, COALESCE(p_want, '<null>'), COALESCE(p_got, '<null>');
  END IF;
END $f$;

-- Usuario nuevo con su cuenta propia (la crea handle_new_user).
CREATE FUNCTION pg_temp.new_user(p_who text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_user uuid := gen_random_uuid(); v_account uuid;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  VALUES (v_user, 'authenticated', 'authenticated', 'gate-fcrg-b-' || p_who || '@test.local', now(), now(),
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

-- Comprobantes y números reservados de la cuenta: lo que un rechazo no puede tocar.
CREATE FUNCTION pg_temp.marks() RETURNS text LANGUAGE sql AS $f$
  SELECT (SELECT count(*) FROM public.fiscal_documents WHERE account_id = pg_temp.id('biz.account'))::text || '/' ||
         (SELECT COALESCE(sum(last_number), 0) FROM public.document_sequences WHERE point_of_sale_id = pg_temp.id('biz.pv'))::text || '/' ||
         (SELECT count(*) FROM public.sales_orders WHERE account_id = pg_temp.id('biz.account'))::text;
$f$;

CREATE FUNCTION pg_temp.emits(p_label text, p_who text, p_sql text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE r record; v_docs bigint; v_seq bigint;
BEGIN
  v_docs := split_part(pg_temp.marks(), '/', 1)::bigint; v_seq := split_part(pg_temp.marks(), '/', 2)::bigint;
  SELECT * INTO r FROM pg_temp.run_as(p_who, p_sql);
  PERFORM pg_temp.eq(p_label || ' sin error (' || COALESCE(r.o_msg, '-') || ')', r.o_state, NULL);
  PERFORM pg_temp.eq(p_label || ' un comprobante más', (split_part(pg_temp.marks(), '/', 1)::bigint - v_docs)::text, '1');
  PERFORM pg_temp.eq(p_label || ' un número más', (split_part(pg_temp.marks(), '/', 2)::bigint - v_seq)::text, '1');
END $f$;

CREATE FUNCTION pg_temp.refuses(p_label text, p_who text, p_sql text, p_state text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE r record; v_marks text := pg_temp.marks();
BEGIN
  SELECT * INTO r FROM pg_temp.run_as(p_who, p_sql);
  PERFORM pg_temp.eq(p_label || ' sqlstate (' || COALESCE(r.o_msg, 'no falló') || ')', r.o_state, p_state);
  PERFORM pg_temp.eq(p_label || ' sin comprobante, número ni orden', pg_temp.marks(), v_marks);
END $f$;

-- Orden confirmada sin comprobante, hecha por el dueño por el camino del POS.
CREATE FUNCTION pg_temp.new_order() RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_raw jsonb;
BEGIN
  PERFORM pg_temp.claims('owner');
  v_raw := public.rpc_quick_sale('gate-fcrg-b-' || gen_random_uuid()::text, NULL, pg_temp.items(), 'other', NULL, NULL, NULL, pg_temp.id('biz.branch'));
  RETURN (v_raw->>'sales_order_id')::uuid;
END $f$;

CREATE FUNCTION pg_temp.items() RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_array(jsonb_build_object('product_id', pg_temp.id('biz.product'), 'quantity', 1, 'price', 10, 'subtotal', 10));
$f$;

-- ── Fixtures ─────────────────────────────────────────────────────────────────
DO $$
DECLARE v_profile uuid; v_id uuid;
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

  INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente, delegacion_autorizada)
  VALUES (pg_temp.id('biz.account'), '20990630045', 'monotributista', 'homologacion', true) RETURNING id INTO v_profile;
  INSERT INTO public.points_of_sale (fiscal_profile_id, account_id, numero)
  VALUES (v_profile, pg_temp.id('biz.account'), 3) RETURNING id INTO v_id;
  PERFORM pg_temp.put('biz.pv', v_id);

  PERFORM pg_temp.put('biz.branch', public.c26_default_branch(pg_temp.id('biz.account')));
  INSERT INTO public.products (user_id, account_id, name, cost, price)
  VALUES (pg_temp.id('biz.user'), pg_temp.id('biz.account'), '__gate_fcrg_b', 1, 10) RETURNING id INTO v_id;
  PERFORM pg_temp.put('biz.product', v_id);
  PERFORM public.c21_apply_branch_stock_delta(pg_temp.id('biz.account'), v_id, pg_temp.id('biz.branch'), 1000);
  RAISE NOTICE 'PASS (setup): cuenta con un miembro por rol, perfil fiscal, un punto de venta y un producto con stock.';
END $$;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b0;
DO $$
DECLARE v_emit oid := 'public.rpc_emit_pending_cae(text,numeric,uuid,uuid,integer,text,numeric,numeric,integer,jsonb,text)'::regprocedure;
        v_next oid := 'public.rpc_next_document_number(uuid,text)'::regprocedure; v_src text;
BEGIN
  SELECT replace(prosrc, E'\r', '') INTO v_src FROM pg_proc WHERE oid = v_emit;
  PERFORM pg_temp.eq('(0) el control usa el helper canónico',
    (v_src ~ '_account_assert_capability\(\s*v_account_id,\s*ARRAY\[''owner'', ''admin'', ''seller'', ''cashier''\]')::text, 'true');
  PERFORM pg_temp.eq('(0) sin is_account_writer en la emisión', (position('is_account_writer' in v_src) > 0)::text, 'false');
  PERFORM pg_temp.eq('(0) una sola rpc_emit_pending_cae',
    (SELECT count(*)::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'rpc_emit_pending_cae'), '1');
  PERFORM pg_temp.eq('(0) ACL de rpc_emit_pending_cae (anon/authenticated)',
    format('%s/%s', has_function_privilege('anon', v_emit, 'EXECUTE'), has_function_privilege('authenticated', v_emit, 'EXECUTE')), 'f/t');
  PERFORM pg_temp.eq('(0) rpc_next_document_number interna (anon/authenticated/service_role)',
    format('%s/%s/%s', has_function_privilege('anon', v_next, 'EXECUTE'), has_function_privilege('authenticated', v_next, 'EXECUTE'),
           has_function_privilege('service_role', v_next, 'EXECUTE')), 'f/f/t');
  PERFORM pg_temp.eq('(0) rpc_next_document_number sin EXECUTE de PUBLIC',
    (SELECT count(*)::text FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a WHERE p.oid = v_next AND a.grantee = 0), '0');
  -- La emisión de suscripción de la plataforma no se toca (cuerpo de 20261099000001).
  PERFORM pg_temp.eq('(0) rpc_emit_subscription_payment_cae intacta',
    (SELECT md5(replace(prosrc, E'\r', '')) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'rpc_emit_subscription_payment_cae'),
    'be61cf34d64cb2f6f61b18af633aa97e');
  PERFORM pg_temp.eq('(0) el COMMENT conserva la historia y nombra la capacidad',
    (SELECT (d ~ 'fiscal-riesgos-residuales' AND d ~ 'punto-venta-seleccion' AND d ~ 'factura-a-b-responsable-inscripto' AND d ~ 'fiscal-config-rol-guard')::text
       FROM obj_description(v_emit) AS d), 'true');
  RAISE NOTICE 'PASS (0): el control vive en rpc_emit_pending_cae, la reserva de número es interna y la emisión de suscripción no cambió.';
END $$;
ROLLBACK TO SAVEPOINT b0;

-- ═══════════════════════════════════════════════════════════════════════════
-- (1) y (2) La emisión directa, por rol.
SAVEPOINT b1;
DO $$
DECLARE v_who text; v_res record;
BEGIN
  FOREACH v_who IN ARRAY ARRAY['owner', 'admin', 'seller', 'cashier'] LOOP
    PERFORM pg_temp.emits('(1) ' || v_who || ' emite', v_who, 'SELECT public.rpc_emit_pending_cae(''factura_c'', 100)');
  END LOOP;
  RAISE NOTICE 'PASS (1): dueño, administrador, vendedor y cajero emiten y reservan número.';

  FOREACH v_who IN ARRAY ARRAY['stock', 'purchases', 'accountant'] LOOP
    PERFORM pg_temp.claims(v_who);
    PERFORM pg_temp.eq('(2) control: ' || v_who || ' es escritor', public.is_account_writer(pg_temp.id('biz.account'))::text, 'true');
    PERFORM pg_temp.refuses('(2) ' || v_who || ' no emite', v_who, 'SELECT public.rpc_emit_pending_cae(''factura_c'', 100)', 'P0403');
  END LOOP;
  SELECT * INTO v_res FROM pg_temp.run_as('accountant', 'SELECT public.rpc_emit_pending_cae(''factura_c'', 100)');
  IF position('insufficient_role' in COALESCE(v_res.o_msg, '')) = 0 THEN
    RAISE EXCEPTION 'GATE FISCAL-EMISION (2): el rechazo no nombra insufficient_role: %', v_res.o_msg;
  END IF;
  PERFORM pg_temp.refuses('(2) el observador no emite', 'viewer', 'SELECT public.rpc_emit_pending_cae(''factura_c'', 100)', 'P0401');
  RAISE NOTICE 'PASS (2): depósito, compras y contable reciben P0403 sin reservar número; el observador, P0401.';
END $$;
ROLLBACK TO SAVEPOINT b1;

-- ═══════════════════════════════════════════════════════════════════════════
-- (3) Facturar una orden confirmada.
SAVEPOINT b3;
DO $$
DECLARE v_order uuid := pg_temp.new_order(); v_who text;
BEGIN
  FOREACH v_who IN ARRAY ARRAY['stock', 'purchases', 'accountant'] LOOP
    PERFORM pg_temp.refuses('(3) ' || v_who || ' no factura la orden', v_who, format('SELECT public.rpc_emit_sale_invoice(%L)', v_order), 'P0403');
  END LOOP;
  PERFORM pg_temp.refuses('(3) el observador no factura la orden', 'viewer', format('SELECT public.rpc_emit_sale_invoice(%L)', v_order), 'P0401');
  PERFORM pg_temp.emits('(3) el cajero factura la orden', 'cashier', format('SELECT public.rpc_emit_sale_invoice(%L)', v_order));
  PERFORM pg_temp.eq('(3) la orden quedó con su comprobante',
    (SELECT (fiscal_document_id IS NOT NULL)::text FROM public.sales_orders WHERE id = v_order), 'true');
  RAISE NOTICE 'PASS (3): por rpc_emit_sale_invoice rige la misma regla: el cajero factura, depósito, compras, contable y observador no.';
END $$;
ROLLBACK TO SAVEPOINT b3;

-- ═══════════════════════════════════════════════════════════════════════════
-- (4) El POS con comprobante.
SAVEPOINT b4;
DO $$
DECLARE v_sql text := format('SELECT public.rpc_quick_sale(%%L, NULL, %L::jsonb, ''other'', NULL, ''factura_c'', NULL, %L)', pg_temp.items(), pg_temp.id('biz.branch'));
        v_stock numeric;
BEGIN
  SELECT quantity INTO v_stock FROM public.branch_stock WHERE product_id = pg_temp.id('biz.product') AND branch_id = pg_temp.id('biz.branch');
  PERFORM pg_temp.refuses('(4) compras confirma en el POS pidiendo comprobante', 'purchases', format(v_sql, 'gate-fcrg-b-pos-1'), 'P0403');
  PERFORM pg_temp.eq('(4) el stock no se movió',
    (SELECT quantity::text FROM public.branch_stock WHERE product_id = pg_temp.id('biz.product') AND branch_id = pg_temp.id('biz.branch')), v_stock::text);
  PERFORM pg_temp.emits('(4) el vendedor confirma en el POS pidiendo comprobante', 'seller', format(v_sql, 'gate-fcrg-b-pos-2'));
  RAISE NOTICE 'PASS (4): el POS con comprobante se rechaza completo para quien no emite y funciona para el vendedor.';
END $$;
ROLLBACK TO SAVEPOINT b4;

-- ═══════════════════════════════════════════════════════════════════════════
-- (5) La reserva de número suelta.
SAVEPOINT b5;
DO $$
DECLARE v_who text;
BEGIN
  FOREACH v_who IN ARRAY ARRAY['owner', 'seller', 'accountant'] LOOP
    PERFORM pg_temp.refuses('(5) ' || v_who || ' no reserva un número suelto', v_who,
      format('SELECT public.rpc_next_document_number(%L, ''factura_c'')', pg_temp.id('biz.pv')), '42501');
  END LOOP;
  PERFORM pg_temp.emits('(5) la emisión sigue reservando su número', 'owner', 'SELECT public.rpc_emit_pending_cae(''factura_c'', 100)');
  RAISE NOTICE 'PASS (5): rpc_next_document_number no es ejecutable por la aplicación y la emisión sigue reservando.';
END $$;
ROLLBACK TO SAVEPOINT b5;

ROLLBACK;
