-- =============================================================================
-- GATE: test_receptor_cuit_freno.sql
-- CHANGE: receptor-cuit-padron-arca, Entrega A (20261104000001) — CRÍTICO
--
-- Un CUIT que ARCA observó como inexistente (10238) en un comprobante con CAE
-- frena las facturas siguientes a ese CUIT, en la misma cuenta y ambiente, hasta
-- que se corrija o lo confirme un dueño o administrador. EJECUTA la emisión y la
-- autorización de verdad (rpc_quick_sale, rpc_emit_sale_invoice,
-- rpc_preview_sale_invoice, rpc_emit_pending_cae, rpc_fiscal_document_authorize,
-- rpc_confirm_receptor_cuit).
--   (0) Estructura: tabla, RLS, privilegios, una definición por función.
--   (1) Freno en Factura A, B y C: vista previa, emisión y llamada directa; sin
--       comprobante ni avance de la numeración. El POS no manda el CUIT a ARCA.
--   (2) Bordes: guiones, otra ficha, otra cuenta, otro ambiente, sin CAE,
--       congelado, DocTipo 96/99, otra observación y CUIT corregido.
--   (3) Salida: confirmación por rol, sin freno P0409, nueva 10238, rastro.
--   (4) Sin observación, la Factura C es idéntica a la de antes.
--   (5) Permisos: nadie de la aplicación escribe la tabla; cada cuenta lee lo suyo.
--
-- Todo dentro de una transacción con ROLLBACK. Sin ramas de degradación. Para
-- medir en rojo, correr sin ON_ERROR_STOP: cada bloque tiene su SAVEPOINT.
-- Corre en CI: KPI_Validation.yml con scripts/ci/run_gate_strict.py.
-- CUIT sintéticos.
-- =============================================================================

BEGIN;

-- ── Helpers (molde: test_fiscal_emision_rol_guard.sql) ───────────────────────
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
    RAISE EXCEPTION 'GATE RECEPTOR-CUIT %: esperaba [%], obtuve [%]', p_label, COALESCE(p_want, '<null>'), COALESCE(p_got, '<null>');
  END IF;
END $f$;

CREATE FUNCTION pg_temp.new_user(p_who text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_user uuid := gen_random_uuid(); v_account uuid;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  VALUES (v_user, 'authenticated', 'authenticated', 'gate-rcf-' || p_who || '@test.local', now(), now(),
          jsonb_build_object('name', 'Gate RCF ' || p_who, 'phone', '', 'locality', '', 'province', ''));
  SELECT account_id INTO v_account FROM public.account_members WHERE user_id = v_user ORDER BY created_at LIMIT 1;
  PERFORM pg_temp.put(p_who || '.user', v_user);
  PERFORM pg_temp.put(p_who || '.account', v_account);
  RETURN v_user;
END $f$;

-- Miembro de la cuenta `p_account` con exactamente un rol.
CREATE FUNCTION pg_temp.member(p_who text, p_account text, p_role text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_member uuid;
BEGIN
  PERFORM pg_temp.new_user(p_who);
  INSERT INTO public.account_members (account_id, user_id, role)
  VALUES (pg_temp.id(p_account || '.account'), pg_temp.id(p_who || '.user'), 'member') RETURNING id INTO v_member;
  DELETE FROM public.account_member_roles WHERE member_id = v_member;
  INSERT INTO public.account_member_roles (account_id, member_id, role)
  VALUES (pg_temp.id(p_account || '.account'), v_member, p_role);
END $f$;

-- Claims del usuario declarando su cuenta activa.
CREATE FUNCTION pg_temp.claims(p_who text, p_account text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.id(p_who || '.user')::text, 'role', 'authenticated',
                      'app_metadata', json_build_object('account_id', pg_temp.id(p_account || '.account')::text))::text, true);
  PERFORM set_config('request.jwt.claim.sub', pg_temp.id(p_who || '.user')::text, true);
END $f$;

CREATE FUNCTION pg_temp.try(p_sql text, OUT o_state text, OUT o_msg text, OUT o_detail text)
LANGUAGE plpgsql AS $f$
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS o_state = RETURNED_SQLSTATE, o_msg = MESSAGE_TEXT, o_detail = PG_EXCEPTION_DETAIL;
  END;
END $f$;

-- Como lo haría PostgREST o el backend: rol de la aplicación con los claims.
CREATE FUNCTION pg_temp.run_as(p_who text, p_account text, p_sql text, p_role text DEFAULT 'authenticated',
                               OUT o_state text, OUT o_msg text, OUT o_rows integer)
LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.claims(p_who, p_account);
  EXECUTE format('SET LOCAL ROLE %I', p_role);
  BEGIN
    EXECUTE p_sql;
    GET DIAGNOSTICS o_rows = ROW_COUNT;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS o_state = RETURNED_SQLSTATE, o_msg = MESSAGE_TEXT;
  END;
  RESET ROLE;
END $f$;

-- Cuenta sintética con perfil fiscal, punto de venta, sucursal y producto.
CREATE FUNCTION pg_temp.account(p_who text, p_cond text, p_cuit text, p_pv int) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_id uuid; v_profile uuid;
BEGIN
  PERFORM pg_temp.new_user(p_who);
  INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente, delegacion_autorizada)
  VALUES (pg_temp.id(p_who || '.account'), p_cuit, p_cond, 'homologacion', true) RETURNING id INTO v_profile;
  IF p_cond = 'responsable_inscripto' THEN
    UPDATE public.fiscal_profiles SET factura_a_modalidad = 'sin_leyenda', factura_a_confirmada_at = now() - interval '1 day'
    WHERE id = v_profile;
  END IF;
  PERFORM pg_temp.put(p_who || '.profile', v_profile);
  INSERT INTO public.points_of_sale (fiscal_profile_id, account_id, numero)
  VALUES (v_profile, pg_temp.id(p_who || '.account'), p_pv) RETURNING id INTO v_id;
  PERFORM pg_temp.put(p_who || '.pv', v_id);
  PERFORM pg_temp.put(p_who || '.branch', public.c26_default_branch(pg_temp.id(p_who || '.account')));
  INSERT INTO public.products (user_id, account_id, name, cost, price)
  VALUES (pg_temp.id(p_who || '.user'), pg_temp.id(p_who || '.account'), '__gate_rcf', 1, 121) RETURNING id INTO v_id;
  PERFORM pg_temp.put(p_who || '.product', v_id);
  PERFORM public.c21_apply_branch_stock_delta(pg_temp.id(p_who || '.account'), v_id, pg_temp.id(p_who || '.branch'), 1000);
END $f$;

CREATE FUNCTION pg_temp.client(p_k text, p_who text, p_tax text, p_cond text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE r uuid;
BEGIN
  INSERT INTO public.clients (user_id, account_id, name, legal_name, tax_id, iva_condition, fiscal_address)
  VALUES (pg_temp.id(p_who || '.user'), pg_temp.id(p_who || '.account'), '__rcf_' || p_k, 'Razón Gate', p_tax, p_cond, 'Calle Gate 1')
  RETURNING id INTO r;
  RETURN pg_temp.put(p_k, r);
END $f$;

CREATE FUNCTION pg_temp.items(p_who text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_array(jsonb_build_object('product_id', pg_temp.id(p_who || '.product'), 'quantity', 1, 'price', 121, 'subtotal', 121));
$f$;

-- Venta confirmada sin comprobante por el camino del POS. Devuelve la orden.
CREATE FUNCTION pg_temp.sale(p_who text, p_client text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.claims(p_who, p_who);
  v := public.rpc_quick_sale('rcf-' || gen_random_uuid(), pg_temp.id(p_client), pg_temp.items(p_who),
         'other', NULL, NULL, NULL, pg_temp.id(p_who || '.branch'));
  RETURN (v->>'sales_order_id')::uuid;
END $f$;

-- Emite por «Facturar» y devuelve el id del comprobante.
CREATE FUNCTION pg_temp.emit(p_who text, p_client text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_order uuid := pg_temp.sale(p_who, p_client); v jsonb;
BEGIN
  PERFORM pg_temp.claims(p_who, p_who);
  v := public.rpc_emit_sale_invoice(v_order);
  RETURN (v->>'fiscal_document_id')::uuid;
END $f$;

-- Lo que hace el relay cuando ARCA autoriza con una observación.
CREATE FUNCTION pg_temp.observe(p_doc uuid, p_code int DEFAULT 10238) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM public.rpc_fiscal_document_authorize(p_doc, '70000000000001', DATE '2026-12-20', NULL, DATE '2026-12-10',
    jsonb_build_array(jsonb_build_object('code', p_code, 'message', 'observación de prueba')));
  IF NOT EXISTS (SELECT 1 FROM public.fiscal_documents WHERE id = p_doc AND cae IS NOT NULL AND arca_observaciones IS NOT NULL) THEN
    RAISE EXCEPTION 'SETUP FAILED: el comprobante no quedó autorizado y observado';
  END IF;
END $f$;

-- Huella de lo que un rechazo no puede tocar.
CREATE FUNCTION pg_temp.marks(p_who text) RETURNS text LANGUAGE sql AS $f$
  SELECT (SELECT count(*) FROM public.fiscal_documents WHERE account_id = pg_temp.id(p_who || '.account'))::text || '/' ||
         (SELECT COALESCE(sum(last_number), 0) FROM public.document_sequences WHERE point_of_sale_id = pg_temp.id(p_who || '.pv'))::text || '/' ||
         (SELECT count(*) FROM public.sales_orders WHERE account_id = pg_temp.id(p_who || '.account'))::text || '/' ||
         (SELECT count(*) FROM public.sales_orders WHERE account_id = pg_temp.id(p_who || '.account') AND fiscal_document_id IS NOT NULL)::text;
$f$;

-- Llamada directa a rpc_emit_pending_cae.
CREATE FUNCTION pg_temp.direct(p_type text, p_client text, p_doc_tipo int, p_doc_nro text) RETURNS text
LANGUAGE sql AS $f$
  SELECT CASE WHEN p_type = 'factura_c' THEN
    format('SELECT public.rpc_emit_pending_cae(p_comprobante_type => %L, p_total => 121, p_client_id => %L, '
           'p_receptor_doc_tipo => %L, p_receptor_doc_nro => %L)',
           p_type, CASE WHEN p_client IS NOT NULL THEN pg_temp.id(p_client) END, p_doc_tipo, p_doc_nro)
  ELSE
    format('SELECT public.rpc_emit_pending_cae(p_comprobante_type => %L, p_total => 121, p_client_id => %L, '
           'p_receptor_doc_tipo => %L, p_receptor_doc_nro => %L, p_neto => 100, p_iva_amount => 21, p_iva_alicuota_id => 5, '
           'p_iva_breakdown => %L::jsonb, p_receptor_address => ''Calle Gate 1'')',
           p_type, CASE WHEN p_client IS NOT NULL THEN pg_temp.id(p_client) END, p_doc_tipo, p_doc_nro,
           jsonb_build_object(
             'alicuotas', jsonb_build_array(jsonb_build_object('id', 5, 'rate', '21', 'base', '100.00', 'amount', '21.00')),
             'lineas', jsonb_build_array(jsonb_build_object('item_id', gen_random_uuid(), 'rate', '21', 'net', '100.00', 'iva', '21.00')))::text)
  END;
$f$;

-- Rechazo por el freno: sqlstate, literal al principio del mensaje y sin rastro.
CREATE FUNCTION pg_temp.braked(p_label text, p_who text, p_sql text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE r record; v_marks text := pg_temp.marks(p_who);
BEGIN
  PERFORM pg_temp.claims(p_who, p_who);
  SELECT * INTO r FROM pg_temp.try(p_sql);
  PERFORM pg_temp.eq(p_label || ' sqlstate (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0422');
  PERFORM pg_temp.eq(p_label || ' literal al principio', split_part(r.o_msg, ':', 1), 'client_cuit_observed');
  PERFORM pg_temp.eq(p_label || ' sin comprobante, número ni orden', pg_temp.marks(p_who), v_marks);
END $f$;

CREATE FUNCTION pg_temp.passes(p_label text, p_who text, p_sql text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE r record;
BEGIN
  PERFORM pg_temp.claims(p_who, p_who);
  SELECT * INTO r FROM pg_temp.try(p_sql);
  PERFORM pg_temp.eq(p_label || ' (' || COALESCE(r.o_msg, '-') || ')', r.o_state, NULL);
END $f$;

-- Códigos de bloqueo de la vista previa de una orden (emisor RI).
CREATE FUNCTION pg_temp.blockers(p_who text, p_order uuid) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.claims(p_who, p_who);
  v := public.rpc_preview_sale_invoice(p_order);
  RETURN COALESCE((SELECT string_agg(b->>'code', ',' ORDER BY b->>'code') FROM jsonb_array_elements(v->'blockers') b), '');
END $f$;

-- «Facturar» de un RI con la orden frenada.
CREATE FUNCTION pg_temp.ri_braked(p_label text, p_who text, p_order uuid) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE r record; v_marks text := pg_temp.marks(p_who);
BEGIN
  PERFORM pg_temp.eq(p_label || ' vista previa', pg_temp.blockers(p_who, p_order), 'client_cuit_observed');
  PERFORM pg_temp.claims(p_who, p_who);
  SELECT * INTO r FROM pg_temp.try(format('SELECT public.rpc_emit_sale_invoice(%L)', p_order));
  PERFORM pg_temp.eq(p_label || ' emisión sqlstate (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0422');
  PERFORM pg_temp.eq(p_label || ' emisión códigos',
    (SELECT string_agg(e->>'code', ',') FROM jsonb_array_elements(r.o_detail::jsonb) e WHERE COALESCE(e->>'message', '') <> ''),
    'client_cuit_observed');
  PERFORM pg_temp.eq(p_label || ' emisión sin rastro', pg_temp.marks(p_who), v_marks);
END $f$;

CREATE FUNCTION pg_temp.confirm_sql(p_client text) RETURNS text LANGUAGE sql AS $f$
  SELECT format('SELECT public.rpc_confirm_receptor_cuit(%L)', pg_temp.id(p_client));
$f$;

-- ── Fixtures ─────────────────────────────────────────────────────────────────
DO $$
DECLARE v_role text;
BEGIN
  PERFORM pg_temp.account('ri', 'responsable_inscripto', '30000000007', 911);
  PERFORM pg_temp.account('ri2', 'responsable_inscripto', '30000000007', 912);
  PERFORM pg_temp.account('m', 'monotributista', '20333333336', 913);
  PERFORM pg_temp.account('m2', 'monotributista', '20333333336', 914);
  FOREACH v_role IN ARRAY ARRAY['admin', 'seller', 'cashier', 'stock', 'purchases', 'accountant', 'viewer'] LOOP
    PERFORM pg_temp.member(v_role, 'm', v_role);
  END LOOP;

  PERFORM pg_temp.client('ri.a', 'ri', '20-12345678-6', 'responsable_inscripto');
  PERFORM pg_temp.client('ri.b', 'ri', '30712345671', 'exento');
  PERFORM pg_temp.client('ri2.a', 'ri2', '20123456786', 'responsable_inscripto');
  -- Dos fichas con el mismo CUIT, con y sin guiones.
  PERFORM pg_temp.client('m.dash', 'm', '20-12345678-6', 'responsable_inscripto');
  PERFORM pg_temp.client('m.plain', 'm', '20123456786', 'responsable_inscripto');
  PERFORM pg_temp.client('m.mono', 'm', '20123456786', 'monotributista');
  PERFORM pg_temp.client('m.other', 'm', '30712345671', 'responsable_inscripto');
  PERFORM pg_temp.client('m.sin', 'm', NULL, 'responsable_inscripto');
  PERFORM pg_temp.client('m2.a', 'm2', '20123456786', 'responsable_inscripto');
  RAISE NOTICE 'PASS (setup): dos emisores RI, dos monotributistas, un miembro por rol y sus clientes.';
END $$;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b0;
DO $$
DECLARE v_block oid := to_regprocedure('public._fiscal_receptor_block(uuid,text,text)');
        v_confirm oid := to_regprocedure('public.rpc_confirm_receptor_cuit(uuid)');
        v_fn text; v_priv text;
BEGIN
  PERFORM pg_temp.eq('(0) tabla', to_regclass('public.fiscal_receptor_checks')::text, 'fiscal_receptor_checks');
  PERFORM pg_temp.eq('(0) RLS activa', (SELECT relrowsecurity::text FROM pg_class WHERE oid = 'public.fiscal_receptor_checks'::regclass), 'true');
  PERFORM pg_temp.eq('(0) sólo una policy, de lectura',
    (SELECT string_agg(polcmd::text, ',') FROM pg_policy WHERE polrelid = 'public.fiscal_receptor_checks'::regclass), 'r');
  FOREACH v_priv IN ARRAY ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER'] LOOP
    PERFORM pg_temp.eq('(0) anon sin ' || v_priv, has_table_privilege('anon', 'public.fiscal_receptor_checks', v_priv)::text, 'false');
    PERFORM pg_temp.eq('(0) authenticated ' || v_priv,
      has_table_privilege('authenticated', 'public.fiscal_receptor_checks', v_priv)::text, (v_priv = 'SELECT')::text);
  END LOOP;

  FOREACH v_fn IN ARRAY ARRAY['_fiscal_receptor_block', 'rpc_confirm_receptor_cuit', '_fiscal_sale_invoice_plan', 'rpc_emit_pending_cae'] LOOP
    PERFORM pg_temp.eq('(0) una sola ' || v_fn,
      (SELECT count(*)::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = v_fn), '1');
  END LOOP;
  PERFORM pg_temp.eq('(0) función interna sin EXECUTE (anon/authenticated)',
    format('%s/%s', has_function_privilege('anon', v_block, 'EXECUTE'), has_function_privilege('authenticated', v_block, 'EXECUTE')), 'f/f');
  PERFORM pg_temp.eq('(0) confirmación (anon/authenticated)',
    format('%s/%s', has_function_privilege('anon', v_confirm, 'EXECUTE'), has_function_privilege('authenticated', v_confirm, 'EXECUTE')), 'f/t');
  PERFORM pg_temp.eq('(0) confirmación SECURITY DEFINER con search_path',
    (SELECT (prosecdef AND array_to_string(proconfig, ',') LIKE '%search_path=%')::text FROM pg_proc WHERE oid = v_confirm), 'true');
  PERFORM pg_temp.eq('(0) la emisión conserva su historia en el COMMENT',
    (SELECT (d ~ 'fiscal-riesgos-residuales' AND d ~ 'factura-a-b-responsable-inscripto' AND d ~ 'fiscal-config-rol-guard'
             AND d ~ 'receptor-cuit-padron-arca')::text
       FROM obj_description(to_regprocedure('public.rpc_emit_pending_cae(text,numeric,uuid,uuid,integer,text,numeric,numeric,integer,jsonb,text)'), 'pg_proc') AS d), 'true');
  RAISE NOTICE 'PASS (0): tabla con RLS de sólo lectura, funciones con sus permisos y una sola definición.';
END $$;
ROLLBACK TO SAVEPOINT b0;

-- ═══════════════════════════════════════════════════════════════════════════
-- (1) Factura A y B.
SAVEPOINT b1;
DO $$
DECLARE v_order uuid;
BEGIN
  -- A: antes de observar nada se emite; después de la 10238, frenada.
  PERFORM pg_temp.observe(pg_temp.emit('ri', 'ri.a'));
  v_order := pg_temp.sale('ri', 'ri.a');
  PERFORM pg_temp.ri_braked('(1) Factura A', 'ri', v_order);
  PERFORM pg_temp.braked('(1) Factura A directa', 'ri', pg_temp.direct('factura_a', 'ri.a', 80, '20123456786'));

  -- B (cliente exento con CUIT).
  v_order := pg_temp.sale('ri', 'ri.b');
  PERFORM pg_temp.eq('(1) B sin observación, sin bloqueo', pg_temp.blockers('ri', v_order), '');
  PERFORM pg_temp.observe(pg_temp.emit('ri', 'ri.b'));
  PERFORM pg_temp.ri_braked('(1) Factura B', 'ri', v_order);
  PERFORM pg_temp.braked('(1) Factura B directa', 'ri', pg_temp.direct('factura_b', 'ri.b', 80, '30712345671'));
  RAISE NOTICE 'PASS (1a): Factura A y B frenadas en la vista previa, en «Facturar» y por la llamada directa.';
END $$;
ROLLBACK TO SAVEPOINT b1;

-- (1) Factura C.
SAVEPOINT b1c;
DO $$
DECLARE v_order uuid;
BEGIN
  PERFORM pg_temp.observe(pg_temp.emit('m', 'm.dash'));
  v_order := pg_temp.sale('m', 'm.dash');
  PERFORM pg_temp.braked('(1) Factura C por «Facturar»', 'm', format('SELECT public.rpc_emit_sale_invoice(%L)', v_order));
  PERFORM pg_temp.braked('(1) Factura C directa', 'm', pg_temp.direct('factura_c', 'm.dash', 80, '20-12345678-6'));
  PERFORM pg_temp.braked('(1) Factura C directa sin cliente', 'm', pg_temp.direct('factura_c', NULL, 80, '20123456786'));

  -- El POS con comprobante no manda el documento del receptor (_c29_confirm_order_core
  -- sólo pasa tipo, total, cliente y punto de venta): a ARCA no viaja ningún CUIT, así
  -- que no hay 10238 posible y el freno no corresponde. Si algún día lo manda, este
  -- bloque falla y hay que decidirlo.
  PERFORM pg_temp.claims('m', 'm');
  PERFORM public.rpc_quick_sale('rcf-qs-' || gen_random_uuid(), pg_temp.id('m.dash'), pg_temp.items('m'),
            'other', NULL, 'factura_c', NULL, pg_temp.id('m.branch'));
  PERFORM pg_temp.eq('(1) el POS con comprobante no manda CUIT a ARCA',
    (SELECT COALESCE(receptor_doc_tipo::text, '-') || '/' || COALESCE(receptor_doc_nro, '-') FROM public.fiscal_documents
     WHERE account_id = pg_temp.id('m.account') ORDER BY number DESC LIMIT 1), '-/-');
  -- La venta sin comprobante no se frena: el freno es sobre la factura.
  IF pg_temp.sale('m', 'm.dash') IS NULL THEN RAISE EXCEPTION 'GATE RECEPTOR-CUIT (1): la venta sin comprobante no pasó'; END IF;
  RAISE NOTICE 'PASS (1b): Factura C frenada en «Facturar» y directa; la venta sin comprobante pasa y el POS no manda CUIT.';
END $$;
ROLLBACK TO SAVEPOINT b1c;

-- ═══════════════════════════════════════════════════════════════════════════
-- (2) Bordes.
SAVEPOINT b2;
DO $$
DECLARE v_doc uuid; v_order uuid;
BEGIN
  -- Observado con guiones: frena también a la otra ficha, sin guiones.
  PERFORM pg_temp.observe(pg_temp.emit('m', 'm.dash'));
  PERFORM pg_temp.braked('(2) otra ficha con el mismo CUIT', 'm', pg_temp.direct('factura_c', 'm.plain', 80, '20123456786'));
  PERFORM pg_temp.passes('(2) otra cuenta', 'm2', pg_temp.direct('factura_c', 'm2.a', 80, '20123456786'));
  PERFORM pg_temp.passes('(2) otro CUIT de la misma cuenta', 'm', pg_temp.direct('factura_c', 'm.other', 80, '30712345671'));
  PERFORM pg_temp.passes('(2) DocTipo 96', 'm', pg_temp.direct('factura_c', 'm.mono', 96, '20123456786'));
  PERFORM pg_temp.passes('(2) DocTipo 99', 'm', pg_temp.direct('factura_c', NULL, 99, '20123456786'));

  UPDATE public.fiscal_profiles SET ambiente = 'produccion' WHERE id = pg_temp.id('m.profile');
  PERFORM pg_temp.passes('(2) otro ambiente', 'm', pg_temp.direct('factura_c', 'm.plain', 80, '20123456786'));
  UPDATE public.fiscal_profiles SET ambiente = 'homologacion' WHERE id = pg_temp.id('m.profile');
  PERFORM pg_temp.braked('(2) de vuelta en el ambiente observado', 'm', pg_temp.direct('factura_c', 'm.plain', 80, '20123456786'));

  -- Corregir el CUIT del cliente levanta el freno.
  v_order := pg_temp.sale('m', 'm.dash');
  UPDATE public.clients SET tax_id = '30712345671' WHERE id = pg_temp.id('m.dash');
  PERFORM pg_temp.passes('(2) CUIT corregido', 'm', format('SELECT public.rpc_emit_sale_invoice(%L)', v_order));
  RAISE NOTICE 'PASS (2a): guiones, otra ficha, otra cuenta, otro ambiente, DocTipo 96/99 y CUIT corregido.';
END $$;
ROLLBACK TO SAVEPOINT b2;

SAVEPOINT b2b;
DO $$
DECLARE v_doc uuid;
BEGIN
  -- Otra observación (10217) no frena.
  PERFORM pg_temp.observe(pg_temp.emit('m', 'm.dash'), 10217);
  PERFORM pg_temp.passes('(2) observación 10217', 'm', pg_temp.direct('factura_c', 'm.plain', 80, '20123456786'));

  -- Sin CAE no cuenta.
  SELECT id INTO v_doc FROM public.fiscal_documents
  WHERE account_id = pg_temp.id('m.account') AND status = 'pending_cae' ORDER BY number DESC LIMIT 1;
  UPDATE public.fiscal_documents
  SET arca_observado_at = clock_timestamp(), arca_observaciones = '[{"code": 10238, "message": "x"}]'::jsonb
  WHERE id = v_doc;
  PERFORM pg_temp.passes('(2) sin CAE', 'm', pg_temp.direct('factura_c', 'm.plain', 80, '20123456786'));

  -- Autorizado por ARCA pero congelado por colisión de número: sigue pending_cae, con CAE.
  UPDATE public.fiscal_documents SET cae = '70000000000002' WHERE id = v_doc;
  PERFORM pg_temp.braked('(2) congelado con CAE', 'm', pg_temp.direct('factura_c', 'm.plain', 80, '20123456786'));
  RAISE NOTICE 'PASS (2b): otra observación y sin CAE no frenan; el congelado con CAE sí.';
END $$;
ROLLBACK TO SAVEPOINT b2b;

-- ═══════════════════════════════════════════════════════════════════════════
-- (3) La salida del freno.
SAVEPOINT b3;
DO $$
DECLARE v_who text; r record; v_marks text;
BEGIN
  -- Por adelantado no se confirma nada.
  SELECT * INTO r FROM pg_temp.run_as('m', 'm', pg_temp.confirm_sql('m.dash'));
  PERFORM pg_temp.eq('(3) sin freno activo', r.o_state, 'P0409');
  PERFORM pg_temp.eq('(3) literal P0409', split_part(r.o_msg, ':', 1), 'receptor_block_not_active');
  SELECT * INTO r FROM pg_temp.run_as('m', 'm', pg_temp.confirm_sql('m.sin'));
  PERFORM pg_temp.eq('(3) cliente sin CUIT', r.o_state, 'P0409');
  PERFORM pg_temp.eq('(3) no quedó ninguna fila', (SELECT count(*)::text FROM public.fiscal_receptor_checks
    WHERE account_id = pg_temp.id('m.account')), '0');

  PERFORM pg_temp.observe(pg_temp.emit('m', 'm.dash'));

  FOREACH v_who IN ARRAY ARRAY['seller', 'cashier', 'stock', 'purchases', 'accountant'] LOOP
    SELECT * INTO r FROM pg_temp.run_as(v_who, 'm', pg_temp.confirm_sql('m.dash'));
    PERFORM pg_temp.eq('(3) ' || v_who || ' no confirma (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0403');
    PERFORM pg_temp.eq('(3) ' || v_who || ' literal', split_part(r.o_msg, ':', 1), 'insufficient_role');
  END LOOP;
  SELECT * INTO r FROM pg_temp.run_as('viewer', 'm', pg_temp.confirm_sql('m.dash'));
  PERFORM pg_temp.eq('(3) el observador no confirma', r.o_state, 'P0401');
  -- Otra cuenta: ni con el id del cliente.
  SELECT * INTO r FROM pg_temp.run_as('m2', 'm2', pg_temp.confirm_sql('m.dash'));
  PERFORM pg_temp.eq('(3) cliente de otra cuenta (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0404');
  PERFORM pg_temp.eq('(3) literal P0404', split_part(r.o_msg, ':', 1), 'client_not_found');
  PERFORM pg_temp.braked('(3) el freno sigue', 'm', pg_temp.direct('factura_c', 'm.plain', 80, '20123456786'));

  FOREACH v_who IN ARRAY ARRAY['owner', 'admin'] LOOP
    IF v_who = 'admin' THEN
      -- La 10238 posterior a una confirmación vuelve a frenar (misma transacción).
      PERFORM pg_temp.observe(pg_temp.emit('m', 'm.dash'));
      PERFORM pg_temp.braked('(3) nueva 10238 después de confirmar', 'm', pg_temp.direct('factura_c', 'm.plain', 80, '20123456786'));
    END IF;
    SELECT * INTO r FROM pg_temp.run_as(CASE v_who WHEN 'owner' THEN 'm' ELSE v_who END, 'm', pg_temp.confirm_sql('m.dash'));
    PERFORM pg_temp.eq('(3) confirma ' || v_who || ' (' || COALESCE(r.o_msg, '-') || ')', r.o_state, NULL);
    PERFORM pg_temp.eq('(3) quién confirmó (' || v_who || ')',
      (SELECT confirmed_by::text FROM public.fiscal_receptor_checks
       WHERE account_id = pg_temp.id('m.account') AND ambiente = 'homologacion' AND cuit = '20123456786'),
      pg_temp.id(CASE v_who WHEN 'owner' THEN 'm.user' ELSE 'admin.user' END)::text);
    PERFORM pg_temp.passes('(3) emite después de confirmar ' || v_who, 'm',
      format('SELECT public.rpc_emit_sale_invoice(%L)', pg_temp.sale('m', 'm.dash')));
  END LOOP;

  PERFORM pg_temp.eq('(3) una sola fila por cuenta, ambiente y CUIT',
    (SELECT count(*)::text FROM public.fiscal_receptor_checks WHERE account_id = pg_temp.id('m.account')), '1');
  PERFORM pg_temp.eq('(3) la hora es la del servidor, posterior a la observación',
    (SELECT (c.confirmed_at > max(fd.arca_observado_at) AND c.confirmed_at <= clock_timestamp())::text
     FROM public.fiscal_receptor_checks c JOIN public.fiscal_documents fd ON fd.account_id = c.account_id
     WHERE c.account_id = pg_temp.id('m.account') GROUP BY c.confirmed_at), 'true');
  PERFORM pg_temp.eq('(3) rastro en audit_logs',
    (SELECT count(*)::text FROM public.audit_logs WHERE account_id = pg_temp.id('m.account')
       AND action = 'fiscal_receptor.cuit_confirmed' AND entity_type = 'client' AND entity_id = pg_temp.id('m.dash')
       AND metadata->>'ambiente' = 'homologacion'), '2');
  PERFORM pg_temp.eq('(3) el rastro no lleva el CUIT',
    (SELECT bool_or(regexp_replace(metadata::text, '[^0-9]', '', 'g') LIKE '%20123456786%')::text FROM public.audit_logs
       WHERE account_id = pg_temp.id('m.account') AND action = 'fiscal_receptor.cuit_confirmed'), 'false');

  UPDATE public.clients SET deleted_at = now() WHERE id = pg_temp.id('m.dash');
  SELECT * INTO r FROM pg_temp.run_as('m', 'm', pg_temp.confirm_sql('m.dash'));
  PERFORM pg_temp.eq('(3) cliente dado de baja', r.o_state, 'P0404');
  RAISE NOTICE 'PASS (3): confirman dueño y administrador; el resto no; sin freno P0409; otra 10238 vuelve a frenar; queda rastro.';
END $$;
ROLLBACK TO SAVEPOINT b3;

-- ═══════════════════════════════════════════════════════════════════════════
-- (4) Sin observación, la Factura C a un CUIT es la de siempre. La referencia se
-- tomó corriendo este bloque contra el cuerpo anterior a 20261104000001.
SAVEPOINT b4;
DO $$
DECLARE v_row jsonb; v_doc uuid;
BEGIN
  v_doc := pg_temp.emit('m', 'm.dash');
  SELECT to_jsonb(fd) - ARRAY['id', 'account_id', 'fiscal_profile_id', 'point_of_sale_id', 'client_id', 'created_at', 'updated_at']
  INTO v_row FROM public.fiscal_documents fd WHERE fd.id = v_doc;
  PERFORM pg_temp.eq('(4) la fila de la Factura C', v_row::text, '{"cae": null, "neto": null, "total": 121.00, "number": 1, "status": "pending_cae", "ambiente": "homologacion", "attempts": 0, "iva_amount": null, "last_error": null, "cae_due_date": null, "iva_breakdown": null, "punto_de_venta": 913, "emisor_snapshot": null, "iva_alicuota_id": null, "next_attempt_at": null, "comprobante_type": "factura_c", "receptor_address": null, "receptor_doc_nro": "20-12345678-6", "arca_observado_at": null, "fecha_comprobante": null, "receptor_doc_tipo": 80, "arca_observaciones": null, "arca_rechazos": null, "receptor_legal_name": "Razón Gate", "arca_requested_number": null, "cae_submit_started_at": null, "receptor_iva_condition": "responsable_inscripto", "subscription_payment_id": null, "cae_submit_unconfirmed_at": null}'::jsonb::text);
  RAISE NOTICE 'PASS (4): Factura C sin observación, idéntica campo por campo.';
END $$;
ROLLBACK TO SAVEPOINT b4;

-- ═══════════════════════════════════════════════════════════════════════════
-- (5) Permisos efectivos.
SAVEPOINT b5;
DO $$
DECLARE r record; v_sql text;
BEGIN
  PERFORM pg_temp.observe(pg_temp.emit('m', 'm.dash'));
  SELECT * INTO r FROM pg_temp.run_as('m', 'm', pg_temp.confirm_sql('m.dash'));
  PERFORM pg_temp.eq('(5) setup: confirmado', r.o_state, NULL);

  FOREACH v_sql IN ARRAY ARRAY[
    format('INSERT INTO public.fiscal_receptor_checks (account_id, ambiente, cuit, confirmed_at) VALUES (%L, ''produccion'', ''20123456786'', now())', pg_temp.id('m.account')),
    'UPDATE public.fiscal_receptor_checks SET confirmed_at = now()',
    'DELETE FROM public.fiscal_receptor_checks',
    format('SELECT public._fiscal_receptor_block(%L, ''homologacion'', ''20123456786'')', pg_temp.id('m.account'))
  ] LOOP
    SELECT * INTO r FROM pg_temp.run_as('m', 'm', v_sql);
    PERFORM pg_temp.eq('(5) el dueño no puede: ' || left(v_sql, 40), r.o_state, '42501');
  END LOOP;

  SELECT * INTO r FROM pg_temp.run_as('m', 'm', 'SELECT * FROM public.fiscal_receptor_checks');
  PERFORM pg_temp.eq('(5) la cuenta lee lo suyo', r.o_rows::text, '1');
  SELECT * INTO r FROM pg_temp.run_as('m2', 'm2', 'SELECT * FROM public.fiscal_receptor_checks');
  PERFORM pg_temp.eq('(5) otra cuenta no ve nada (' || COALESCE(r.o_msg, '-') || ')', r.o_rows::text, '0');
  SELECT * INTO r FROM pg_temp.run_as('m', 'm', 'SELECT * FROM public.fiscal_receptor_checks', 'anon');
  PERFORM pg_temp.eq('(5) anon no lee', r.o_state, '42501');
  SELECT * INTO r FROM pg_temp.run_as('m', 'm', pg_temp.confirm_sql('m.dash'), 'anon');
  PERFORM pg_temp.eq('(5) anon no confirma', r.o_state, '42501');
  RAISE NOTICE 'PASS (5): nadie de la aplicación escribe la tabla; cada cuenta lee lo suyo.';
END $$;
ROLLBACK TO SAVEPOINT b5;

ROLLBACK;
