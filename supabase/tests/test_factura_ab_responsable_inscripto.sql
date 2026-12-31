-- =============================================================================
-- GATE: test_factura_ab_responsable_inscripto.sql
-- CHANGE: factura-a-b-responsable-inscripto, PR A1 (20261098000001) — CRÍTICO
--
-- EJECUTA la emisión de verdad: no alcanza con que las funciones existan.
--   (0)  Estructura: una sola versión de cada función, permisos, COMMENT,
--        columnas, vista y sin escritura directa en los libros fiscales.
--   (1)  Convivencia con el backend YA desplegado: cada función con la aridad
--        vieja (A1 se despliega antes que A2).
--   (2)  Letra y receptor por condición (A y B).
--   (3)  Los dos caminos: POS (rpc_quick_sale) y venta manual promovida.
--   (4)  Importes: design D5, herencia de variante, servicio y reparto entre líneas.
--   (5)  Cada bloqueo: sin comprobante y sin avance de la numeración.
--   (6)  Guard de rpc_emit_pending_cae llamado directo.
--   (7)  Producción abierta (20261103000001): el Responsable Inscripto en
--        produccion ve la vista previa y emite B y A, con los mismos bloqueos.
--   (8)  Vista previa: igual a lo emitido, sin escrituras, por cuenta.
--   (9)  Re-emisión tras rejected y voided.
--   (10) Factura C idéntica a la referencia tomada ANTES de la migración.
--   (11) Observaciones de ARCA y bloqueo por 10234.
--
-- Todo dentro de una transacción con ROLLBACK: no deja fixtures. Sin ramas de
-- degradación (una precondición que falta aborta). Para medir en rojo, correr
-- sin ON_ERROR_STOP: cada bloque tiene su SAVEPOINT.
-- Corre en CI: KPI_Validation.yml con scripts/ci/run_gate_strict.py.
-- =============================================================================

BEGIN;

-- ── Helpers ──────────────────────────────────────────────────────────────────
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

CREATE FUNCTION pg_temp.login(p_who text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.id(p_who || '.user')::text, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', pg_temp.id(p_who || '.user')::text, true);
END $f$;

-- Cuenta sintética (handle_new_user crea cuenta y sucursal) + perfil fiscal + PV.
CREATE FUNCTION pg_temp.account(p_who text, p_cond text, p_amb text, p_cuit text) RETURNS void
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid := gen_random_uuid(); v_account uuid; v_branch uuid; v_profile uuid; v_pv uuid;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  VALUES (v_user, 'authenticated', 'authenticated', 'gate-fab-' || p_who || '@test.local', now(), now(),
          jsonb_build_object('name', 'Gate FAB ' || p_who, 'phone', '', 'locality', '', 'province', ''));
  SELECT account_id INTO v_account FROM public.account_members WHERE user_id = v_user ORDER BY created_at LIMIT 1;
  SELECT id INTO v_branch FROM public.branches WHERE account_id = v_account ORDER BY created_at LIMIT 1;
  INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente)
  VALUES (v_account, p_cuit, p_cond, p_amb) RETURNING id INTO v_profile;
  INSERT INTO public.points_of_sale (account_id, fiscal_profile_id, numero)
  VALUES (v_account, v_profile, 1) RETURNING id INTO v_pv;
  PERFORM pg_temp.put(p_who || '.user', v_user);
  PERFORM pg_temp.put(p_who || '.account', v_account);
  PERFORM pg_temp.put(p_who || '.branch', v_branch);
  PERFORM pg_temp.put(p_who || '.profile', v_profile);
  PERFORM pg_temp.put(p_who || '.pv', v_pv);
END $f$;

CREATE FUNCTION pg_temp.client(p_k text, p_who text, p_name text, p_tax text, p_cond text,
                               p_legal text DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE r uuid;
BEGIN
  INSERT INTO public.clients (user_id, account_id, name, tax_id, iva_condition, legal_name)
  VALUES (pg_temp.id(p_who || '.user'), pg_temp.id(p_who || '.account'), p_name, p_tax, p_cond, p_legal)
  RETURNING id INTO r;
  RETURN pg_temp.put(p_k, r);
END $f$;

CREATE FUNCTION pg_temp.product(p_k text, p_who text, p_parent text DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE r uuid;
BEGIN
  INSERT INTO public.products (user_id, account_id, name, cost, price, parent_id, is_variant)
  VALUES (pg_temp.id(p_who || '.user'), pg_temp.id(p_who || '.account'), '__fab_' || p_k, 1, 10,
          CASE WHEN p_parent IS NOT NULL THEN pg_temp.id(p_parent) END, p_parent IS NOT NULL)
  RETURNING id INTO r;
  PERFORM public.c21_apply_branch_stock_delta(pg_temp.id(p_who || '.account'), r, pg_temp.id(p_who || '.branch'), 1000);
  RETURN pg_temp.put(p_k, r);
END $f$;

-- Línea de una venta; p_product NULL = línea de servicio.
CREATE FUNCTION pg_temp.line(p_product text, p_price numeric, p_qty numeric DEFAULT 1) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object(
    'product_id', CASE WHEN p_product IS NOT NULL THEN pg_temp.id(p_product) END,
    'quantity', p_qty, 'price', p_price, 'subtotal', round(p_price * p_qty, 2));
$f$;

-- Venta confirmada por el camino real del POS. Devuelve la orden.
CREATE FUNCTION pg_temp.sale(p_who text, p_client text, VARIADIC p_lines jsonb[]) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.login(p_who);
  v := public.rpc_quick_sale('fab-' || gen_random_uuid(),
         CASE WHEN p_client IS NOT NULL THEN pg_temp.id(p_client) END,
         to_jsonb(p_lines), 'other', NULL, NULL, NULL, pg_temp.id(p_who || '.branch'));
  IF v->>'sales_order_id' IS NULL THEN RAISE EXCEPTION 'SETUP FAILED: quick_sale sin orden: %', v; END IF;
  RETURN (v->>'sales_order_id')::uuid;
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

-- Huella de lo que una emisión rechazada NO puede tocar.
CREATE FUNCTION pg_temp.marks(p_who text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object(
    'docs', (SELECT count(*) FROM public.fiscal_documents WHERE account_id = pg_temp.id(p_who || '.account')),
    'seq',  (SELECT COALESCE(jsonb_object_agg(comprobante_type, last_number), '{}'::jsonb)
             FROM public.document_sequences WHERE point_of_sale_id = pg_temp.id(p_who || '.pv')),
    'linked', (SELECT count(*) FROM public.sales_orders
               WHERE account_id = pg_temp.id(p_who || '.account') AND fiscal_document_id IS NOT NULL));
$f$;

CREATE FUNCTION pg_temp.emit(p_order uuid) RETURNS public.fiscal_documents LANGUAGE plpgsql AS $f$
DECLARE v jsonb; r public.fiscal_documents;
BEGIN
  v := public.rpc_emit_sale_invoice(p_order);
  SELECT * INTO r FROM public.fiscal_documents WHERE id = (v->>'fiscal_document_id')::uuid;
  IF r.id IS NULL THEN RAISE EXCEPTION 'emisión sin comprobante: %', v; END IF;
  RETURN r;
END $f$;

CREATE FUNCTION pg_temp.eq(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'GATE FACTURA-AB %: esperaba [%], obtuve [%]', p_label, COALESCE(p_want, '<null>'), COALESCE(p_got, '<null>');
  END IF;
END $f$;

-- Emite y exige que TODO quede rechazado con esos códigos de bloqueo, sin rastro.
CREATE FUNCTION pg_temp.blocked(p_label text, p_who text, p_order uuid, p_codes text[]) RETURNS void
LANGUAGE plpgsql AS $f$
DECLARE r record; v_before jsonb; v_codes text[];
BEGIN
  PERFORM pg_temp.login(p_who);
  v_before := pg_temp.marks(p_who);
  SELECT * INTO r FROM pg_temp.try(format('SELECT public.rpc_emit_sale_invoice(%L)', p_order));
  PERFORM pg_temp.eq(p_label || ' sqlstate (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0422');
  IF r.o_msg NOT LIKE 'invoice_data_incomplete%' THEN
    RAISE EXCEPTION 'GATE FACTURA-AB %: mensaje sin invoice_data_incomplete: %', p_label, r.o_msg;
  END IF;
  SELECT array_agg(e->>'code' ORDER BY e->>'code') INTO v_codes
  FROM jsonb_array_elements(r.o_detail::jsonb) e WHERE COALESCE(e->>'message', '') <> '';
  PERFORM pg_temp.eq(p_label || ' códigos', array_to_string(v_codes, ','),
                     array_to_string(ARRAY(SELECT unnest(p_codes) ORDER BY 1), ','));
  PERFORM pg_temp.eq(p_label || ' sin rastro', pg_temp.marks(p_who)::text, v_before::text);
END $f$;

-- Llama a la RPC y exige un rechazo con ese sqlstate y ese token, sin rastro.
CREATE FUNCTION pg_temp.rejects(p_label text, p_who text, p_sql text, p_state text, p_token text) RETURNS void
LANGUAGE plpgsql AS $f$
DECLARE r record; v_before jsonb;
BEGIN
  PERFORM pg_temp.login(p_who);
  v_before := pg_temp.marks(p_who);
  SELECT * INTO r FROM pg_temp.try(p_sql);
  PERFORM pg_temp.eq(p_label || ' sqlstate (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, p_state);
  IF position(p_token in r.o_msg) = 0 THEN
    RAISE EXCEPTION 'GATE FACTURA-AB %: el mensaje no nombra %: %', p_label, p_token, r.o_msg;
  END IF;
  PERFORM pg_temp.eq(p_label || ' sin rastro', pg_temp.marks(p_who)::text, v_before::text);
END $f$;

-- Desglose de 121,00 al 21 % (100 + 21), para las llamadas directas.
CREATE FUNCTION pg_temp.bd(p_id int DEFAULT 5, p_base text DEFAULT '100.00', p_amount text DEFAULT '21.00')
RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object(
    'alicuotas', jsonb_build_array(jsonb_build_object('id', p_id, 'rate', '21', 'base', p_base, 'amount', p_amount)),
    'lineas', jsonb_build_array(jsonb_build_object('item_id', gen_random_uuid(), 'rate', '21', 'net', p_base, 'iva', p_amount)));
$f$;

-- (11) Factura A autorizada y observada con 10234, nacida en p_amb. Nace
-- pending_cae (única forma admitida) y después se autoriza. Con p_amb NULL se le
-- borra el ambiente sin disparadores: así quedan los comprobantes viejos.
CREATE FUNCTION pg_temp.observed_a(p_who text, p_amb text, p_number int) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO public.fiscal_documents (account_id, fiscal_profile_id, point_of_sale_id, comprobante_type,
    punto_de_venta, number, total, status, ambiente)
  VALUES (pg_temp.id(p_who || '.account'), pg_temp.id(p_who || '.profile'), pg_temp.id(p_who || '.pv'), 'factura_a',
    1, p_number, 121, 'pending_cae', COALESCE(p_amb, 'homologacion'))
  RETURNING id INTO v_id;
  UPDATE public.fiscal_documents
  SET status = 'authorized', cae = '70000000009999', arca_observado_at = clock_timestamp(),
      arca_observaciones = '[{"code": 10234, "message": "pendiente"}]'::jsonb
  WHERE id = v_id;
  IF p_amb IS NULL THEN
    SET LOCAL session_replication_role = replica;
    UPDATE public.fiscal_documents SET ambiente = NULL WHERE id = v_id;
    SET LOCAL session_replication_role = origin;
  END IF;
END $f$;

CREATE FUNCTION pg_temp.direct(p_type text, p_client text, p_doc_tipo int, p_doc_nro text,
                               p_bd jsonb, p_total numeric DEFAULT 121, p_neto numeric DEFAULT 100,
                               p_iva numeric DEFAULT 21, p_alic int DEFAULT 5) RETURNS text
LANGUAGE sql AS $f$
  SELECT format('SELECT public.rpc_emit_pending_cae(p_comprobante_type => %L, p_total => %L, p_client_id => %L, '
                'p_receptor_doc_tipo => %L, p_receptor_doc_nro => %L, p_neto => %L, p_iva_amount => %L, '
                'p_iva_alicuota_id => %L, p_iva_breakdown => %L, p_receptor_address => %L)',
                p_type, p_total, CASE WHEN p_client IS NOT NULL THEN pg_temp.id(p_client) END,
                p_doc_tipo, p_doc_nro, p_neto, p_iva, p_alic, p_bd, 'Calle Gate 1');
$f$;

-- ── Fixtures ─────────────────────────────────────────────────────────────────
DO $$
BEGIN
  PERFORM pg_temp.account('h', 'responsable_inscripto', 'homologacion', '30000000007');
  PERFORM pg_temp.account('p', 'responsable_inscripto', 'produccion',   '30712345671');
  PERFORM pg_temp.account('m', 'monotributista',        'homologacion', '20333333336');

  PERFORM pg_temp.client('h.ri',   'h', 'RI Gate',   '30-44444444-7', 'responsable_inscripto', 'RI Gate SA');
  PERFORM pg_temp.client('h.mono', 'h', 'Mono Gate', '20555555552',   'monotributista');
  PERFORM pg_temp.client('h.cf',   'h', 'CF Gate',   NULL,            'consumidor_final');
  PERFORM pg_temp.client('h.dni',  'h', 'DNI Gate',  '30.123.456',    'consumidor_final');
  PERFORM pg_temp.client('h.exe',  'h', 'Exe Gate',  '30666666665',   'exento');
  PERFORM pg_temp.client('h.nada', 'h', 'Sin datos', NULL,            NULL);

  PERFORM pg_temp.client('m.cf',   'm', 'CF Mono',   '30123456',      'consumidor_final');
  PERFORM pg_temp.client('m.mono', 'm', 'Mono Mono', '20555555552',   'monotributista');
  PERFORM pg_temp.client('m.ri',   'm', 'RI Mono',   '30444444447',   'responsable_inscripto', 'RI Mono SA');
  PERFORM pg_temp.client('p.cf',   'p', 'CF Prod',   NULL,            'consumidor_final');

  PERFORM pg_temp.product('h.p21', 'h');
  PERFORM pg_temp.product('h.p105', 'h');
  PERFORM pg_temp.product('h.padre', 'h');
  PERFORM pg_temp.product('h.variante', 'h', 'h.padre');
  PERFORM pg_temp.product('h.def', 'h');
  PERFORM pg_temp.product('m.p', 'm');
  PERFORM pg_temp.product('p.p', 'p');
  RAISE NOTICE 'PASS (setup): 3 cuentas sintéticas con perfil, punto de venta, clientes y productos.';
END $$;

-- Lo que sólo existe después de la migración (alícuotas, domicilio, modalidad)
-- va aparte: en rojo, el setup de arriba sirve igual para los bloques que sólo
-- usan la superficie vieja.
DO $$
BEGIN
  IF to_regprocedure('public._fiscal_sale_invoice_plan(uuid, uuid)') IS NULL THEN
    RAISE NOTICE 'setup: la base todavía no tiene la migración; los bloques que la necesitan van a fallar.';
    RETURN;
  END IF;
  UPDATE public.products SET iva_rate = 21   WHERE id = pg_temp.id('h.p21');
  UPDATE public.products SET iva_rate = 10.5 WHERE id = pg_temp.id('h.p105');
  UPDATE public.products SET iva_rate = 10.5 WHERE id = pg_temp.id('h.padre');
  UPDATE public.clients SET fiscal_address = 'Calle Gate 123, Mendoza'
  WHERE id IN (pg_temp.id('h.ri'), pg_temp.id('h.mono'));
  UPDATE public.fiscal_profiles SET factura_a_modalidad = 'sin_leyenda', factura_a_confirmada_at = now()
  WHERE id = pg_temp.id('h.profile');
END $$;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b0;
DO $$
DECLARE r record; v_count int; v_oid oid;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('rpc_emit_sale_invoice',            'public.rpc_emit_sale_invoice(uuid, uuid, jsonb)', false, true,  true),
    ('rpc_emit_pending_cae',             'public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text)', false, true, true),
    ('rpc_preview_sale_invoice',         'public.rpc_preview_sale_invoice(uuid)', false, true, true),
    ('rpc_fiscal_document_claim_pending','public.rpc_fiscal_document_claim_pending(uuid, integer)', false, false, true),
    ('rpc_fiscal_document_authorize',    'public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date, jsonb)', false, false, true),
    ('_fiscal_sale_invoice_plan',        'public._fiscal_sale_invoice_plan(uuid, uuid)', false, false, NULL),
    ('_fiscal_line_iva_rate',            'public._fiscal_line_iva_rate(uuid, uuid, numeric)', false, false, NULL),
    ('_fiscal_iva_breakdown_error',      'public._fiscal_iva_breakdown_error(jsonb, numeric, numeric, numeric, integer)', false, false, NULL),
    ('_fiscal_invoice_a_block',          'public._fiscal_invoice_a_block(uuid)', false, false, NULL)
  ) AS t(name, sig, anon_x, auth_x, svc_x)
  LOOP
    SELECT count(*) INTO v_count FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.name;
    PERFORM pg_temp.eq('(0) versiones de ' || r.name, v_count::text, '1');
    v_oid := to_regprocedure(r.sig);
    PERFORM pg_temp.eq('(0) firma de ' || r.name, (v_oid IS NOT NULL)::text, 'true');
    PERFORM pg_temp.eq('(0) anon sobre ' || r.name, has_function_privilege('anon', v_oid, 'EXECUTE')::text, r.anon_x::text);
    PERFORM pg_temp.eq('(0) authenticated sobre ' || r.name, has_function_privilege('authenticated', v_oid, 'EXECUTE')::text, r.auth_x::text);
    IF r.svc_x IS NOT NULL THEN
      PERFORM pg_temp.eq('(0) service_role sobre ' || r.name, has_function_privilege('service_role', v_oid, 'EXECUTE')::text, r.svc_x::text);
    END IF;
    PERFORM pg_temp.eq('(0) COMMENT de ' || r.name, (COALESCE(obj_description(v_oid, 'pg_proc'), '') <> '')::text, 'true');
  END LOOP;

  FOR r IN SELECT t, role, priv FROM unnest(ARRAY['fiscal_documents', 'document_sequences']) t,
                  unnest(ARRAY['anon', 'authenticated']) role, unnest(ARRAY['INSERT', 'UPDATE', 'DELETE']) priv
  LOOP
    PERFORM pg_temp.eq(format('(0) %s %s sobre %s', r.role, r.priv, r.t),
                       has_table_privilege(r.role, 'public.' || r.t, r.priv)::text, 'false');
  END LOOP;

  PERFORM pg_temp.eq('(0) última columna de la vista',
    (SELECT column_name::text FROM information_schema.columns WHERE table_schema = 'public'
       AND table_name = 'v_products_with_stock' ORDER BY ordinal_position DESC LIMIT 1), 'iva_rate');
  PERFORM pg_temp.eq('(0) security_invoker de la vista',
    (SELECT array_to_string(reloptions, ',') FROM pg_class WHERE oid = 'public.v_products_with_stock'::regclass),
    'security_invoker=true');

  -- Los CHECK muerden.
  PERFORM pg_temp.eq('(0) CHECK alícuota de producto',
    (pg_temp.try(format('UPDATE public.products SET iva_rate = 15 WHERE id = %L', pg_temp.id('h.p21')))).o_state, '23514');
  PERFORM pg_temp.eq('(0) CHECK alícuota por defecto',
    (pg_temp.try(format('UPDATE public.fiscal_profiles SET iva_rate_default = 0 WHERE id = %L', pg_temp.id('h.profile')))).o_state, '23514');
  PERFORM pg_temp.eq('(0) CHECK modalidad A',
    (pg_temp.try(format('UPDATE public.fiscal_profiles SET factura_a_modalidad = %L WHERE id = %L', 'm', pg_temp.id('h.profile')))).o_state, '23514');
  PERFORM pg_temp.eq('(0) CHECK domicilio 201',
    (pg_temp.try(format('UPDATE public.clients SET fiscal_address = %L WHERE id = %L', repeat('x', 201), pg_temp.id('h.ri')))).o_state, '23514');
  PERFORM pg_temp.eq('(0) alícuota por defecto nace en 21',
    (SELECT iva_rate_default::text FROM public.fiscal_profiles WHERE id = pg_temp.id('m.profile')), '21.00');
  RAISE NOTICE 'PASS (0): una versión por función, permisos, COMMENT, libros sin escritura directa, vista y CHECK.';
END $$;
ROLLBACK TO SAVEPOINT b0;

-- ═════════════════════════════════════════════════════════════════════════════
-- (1) El backend YA desplegado sigue funcionando (aridad vieja).
SAVEPOINT b1;
DO $$
DECLARE v_o uuid; v_res jsonb; v_doc uuid; v_row jsonb; r record;
BEGIN
  -- rpc_emit_sale_invoice con 2 argumentos posicionales (sales_order_repository).
  v_o := pg_temp.sale('m', NULL, pg_temp.line('m.p', 100));
  v_res := public.rpc_emit_sale_invoice(v_o, pg_temp.id('m.pv'));
  PERFORM pg_temp.eq('(1) emit con 2 args', v_res->>'status', 'pending_cae');
  PERFORM pg_temp.eq('(1) claves de emit', (SELECT string_agg(k, ',' ORDER BY k) FROM jsonb_object_keys(v_res) k),
    'comprobante_type,fiscal_document_id,number,point_of_sale_id,punto_de_venta,sales_order_id,status');

  -- rpc_emit_pending_cae con los 9 nombres que manda fiscal_profile_service.
  v_res := public.rpc_emit_pending_cae(
    p_comprobante_type => 'factura_c', p_total => 50, p_client_id => NULL, p_point_of_sale_id => NULL,
    p_receptor_doc_tipo => NULL, p_receptor_doc_nro => NULL, p_neto => NULL, p_iva_amount => NULL,
    p_iva_alicuota_id => NULL);
  v_doc := (v_res->>'fiscal_document_id')::uuid;
  PERFORM pg_temp.eq('(1) pending_cae con 9 args', v_res->>'comprobante_type', 'factura_c');

  -- _c29_confirm_order_core llama con 4 posicionales (POS con comprobante).
  v_res := public.rpc_quick_sale('fab-c29-' || gen_random_uuid(), NULL,
    jsonb_build_array(pg_temp.line('m.p', 70)), 'other', NULL, 'factura_c', NULL, pg_temp.id('m.branch'));
  PERFORM pg_temp.eq('(1) POS con comprobante C',
    (SELECT fd.comprobante_type FROM public.sales_orders so JOIN public.fiscal_documents fd ON fd.id = so.fiscal_document_id
      WHERE so.id = (v_res->>'sales_order_id')::uuid), 'factura_c');

  -- claim_pending: el repositorio hace SELECT * y lee por nombre.
  SELECT to_jsonb(c) INTO v_row FROM public.rpc_fiscal_document_claim_pending(v_doc, 10) c;
  FOR r IN SELECT unnest(ARRAY['id','account_id','fiscal_profile_id','point_of_sale_id','comprobante_type',
    'punto_de_venta','number','total','status','cae','cae_due_date','attempts','next_attempt_at','last_error',
    'receptor_doc_tipo','receptor_doc_nro','neto','iva_amount','iva_alicuota_id','cuit','ambiente',
    'cae_submit_unconfirmed_at','arca_requested_number','cae_submit_started_at','receptor_iva_condition']) AS col
  LOOP
    PERFORM pg_temp.eq('(1) claim_pending devuelve ' || r.col, (v_row ? r.col)::text, 'true');
  END LOOP;

  -- authorize con 5 posicionales (fiscal_document_repository).
  PERFORM pg_temp.eq('(1) authorize con 5 args',
    public.rpc_fiscal_document_authorize(v_doc, '71111111111111', DATE '2026-10-05', NULL, DATE '2026-09-25')::text, 'true');
  SELECT to_jsonb(fd) INTO v_row FROM public.fiscal_documents fd WHERE fd.id = v_doc;
  PERFORM pg_temp.eq('(1) authorize persiste el CAE', v_row->>'cae', '71111111111111');
  PERFORM pg_temp.eq('(1) authorize persiste la fecha', v_row->>'fecha_comprobante', '2026-09-25');
  PERFORM pg_temp.eq('(1) sin observaciones', v_row->>'arca_observaciones', NULL);

  -- Un RI en producción emite con la llamada vieja de 2 argumentos (apertura).
  v_o := pg_temp.sale('p', NULL, pg_temp.line('p.p', 100));
  PERFORM pg_temp.login('p');
  v_res := public.rpc_emit_sale_invoice(v_o, NULL);
  PERFORM pg_temp.eq('(1) RI producción con 2 args', v_res->>'comprobante_type', 'factura_b');
  PERFORM pg_temp.eq('(1) nace en producción',
    (SELECT ambiente FROM public.fiscal_documents WHERE id = (v_res->>'fiscal_document_id')::uuid), 'produccion');
  RAISE NOTICE 'PASS (1): emit (2), pending_cae (9 y 4), claim_pending y authorize (5) siguen sirviendo al backend desplegado.';
END $$;
ROLLBACK TO SAVEPOINT b1;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b2;
DO $$
DECLARE r record; v_o uuid; d public.fiscal_documents;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('A a RI',              'h.ri',   'factura_a', 80, '30444444447', 'responsable_inscripto', 'RI Gate SA', 'Calle Gate 123, Mendoza'),
    ('A a monotributista',  'h.mono', 'factura_a', 80, '20555555552', 'monotributista',        'Mono Gate',  'Calle Gate 123, Mendoza'),
    ('B consumidor final',  'h.cf',   'factura_b', 99, '0',           'consumidor_final',      NULL,         NULL),
    ('B con DNI',           'h.dni',  'factura_b', 96, '30123456',    'consumidor_final',      'DNI Gate',   NULL),
    ('B exento con CUIT',   'h.exe',  'factura_b', 80, '30666666665', 'exento',                'Exe Gate',   NULL),
    ('B cliente sin datos', 'h.nada', 'factura_b', 99, '0',           NULL,                    NULL,         NULL),
    ('B sin cliente',       NULL,     'factura_b', 99, '0',           NULL,                    NULL,         NULL)
  ) AS t(label, client, tipo, doc_tipo, doc_nro, cond, legal, address)
  LOOP
    v_o := pg_temp.sale('h', r.client, pg_temp.line('h.p21', 1210));
    d := pg_temp.emit(v_o);
    PERFORM pg_temp.eq('(2) ' || r.label || ' tipo', d.comprobante_type, r.tipo);
    PERFORM pg_temp.eq('(2) ' || r.label || ' estado', d.status, 'pending_cae');
    PERFORM pg_temp.eq('(2) ' || r.label || ' DocTipo', d.receptor_doc_tipo::text, r.doc_tipo::text);
    PERFORM pg_temp.eq('(2) ' || r.label || ' DocNro', d.receptor_doc_nro, r.doc_nro);
    PERFORM pg_temp.eq('(2) ' || r.label || ' condición', d.receptor_iva_condition, r.cond);
    PERFORM pg_temp.eq('(2) ' || r.label || ' razón social', d.receptor_legal_name, r.legal);
    PERFORM pg_temp.eq('(2) ' || r.label || ' domicilio', d.receptor_address, r.address);
    PERFORM pg_temp.eq('(2) ' || r.label || ' importes', format('%s/%s/%s/%s', d.total, d.neto, d.iva_amount, d.iva_alicuota_id),
                       '1210.00/1000.00/210.00/5');
    PERFORM pg_temp.eq('(2) ' || r.label || ' desglose',
      (d.iva_breakdown->'alicuotas')::text, '[{"id": 5, "base": "1000.00", "rate": "21", "amount": "210.00"}]');
    PERFORM pg_temp.eq('(2) ' || r.label || ' orden vinculada',
      (SELECT fiscal_document_id::text FROM public.sales_orders WHERE id = v_o), d.id::text);
  END LOOP;
  RAISE NOTICE 'PASS (2): A y B por condición del receptor, con su documento, condición, domicilio e importes.';
END $$;
ROLLBACK TO SAVEPOINT b2;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b3;
DO $$
DECLARE v_res jsonb; v_o uuid; d public.fiscal_documents;
BEGIN
  -- Venta cargada a mano y promovida al facturar.
  PERFORM pg_temp.login('h');
  v_res := public.rpc_create_sale_operation('fab-man-' || gen_random_uuid(), pg_temp.id('h.ri'), CURRENT_DATE, 'ARS',
    jsonb_build_array(
      jsonb_build_object('product_id', pg_temp.id('h.p21'), 'amount', 605.00, 'quantity', 2, 'unit_id', NULL),
      jsonb_build_object('product_id', NULL, 'amount', 110.50, 'quantity', 1, 'unit_id', NULL)),
    pg_temp.id('h.branch'), NULL, NULL);
  v_res := public.rpc_promote_legacy_sale_to_order((v_res->>'operation_id')::uuid);
  d := pg_temp.emit((v_res->>'sales_order_id')::uuid);
  PERFORM pg_temp.eq('(3) manual promovida: tipo', d.comprobante_type, 'factura_a');
  PERFORM pg_temp.eq('(3) manual promovida: total', d.total::text, '1320.50');
  PERFORM pg_temp.eq('(3) manual promovida: neto + IVA', (d.neto + d.iva_amount)::text, '1320.50');

  -- Orden del POS con comprobante pedido en la misma llamada: el desglose no
  -- viaja por ahí, así que un RI se rechaza y la venta entera se revierte.
  PERFORM pg_temp.rejects('(3) POS con factura_b directa', 'h',
    format('SELECT public.rpc_quick_sale(%L, NULL, %L::jsonb, ''other'', NULL, ''factura_b'', NULL, %L)',
      'fab-c29-' || gen_random_uuid(), jsonb_build_array(pg_temp.line('h.p21', 121)), pg_temp.id('h.branch')),
    'P0422', 'iva_breakdown');
  RAISE NOTICE 'PASS (3): POS y venta manual promovida llegan a la misma emisión; el POS con tipo directo no saltea el desglose.';
END $$;
ROLLBACK TO SAVEPOINT b3;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b4;
DO $$
DECLARE v_o uuid; d public.fiscal_documents; v_sum record;
BEGIN
  -- D5: una alícuota.
  d := pg_temp.emit(pg_temp.sale('h', NULL, pg_temp.line('h.p21', 100)));
  PERFORM pg_temp.eq('(4) 100 al 21', format('%s/%s/%s', d.neto, d.iva_amount, d.total), '82.64/17.36/100.00');

  -- D5: dos alícuotas.
  d := pg_temp.emit(pg_temp.sale('h', NULL, pg_temp.line('h.p21', 999.99), pg_temp.line('h.p105', 333.33)));
  PERFORM pg_temp.eq('(4) dos alícuotas', format('%s/%s/%s', d.neto, d.iva_amount, d.total), '1128.10/205.22/1333.32');
  PERFORM pg_temp.eq('(4) sin alícuota única', d.iva_alicuota_id::text, NULL);
  PERFORM pg_temp.eq('(4) alícuotas', (d.iva_breakdown->'alicuotas')::text,
    '[{"id": 5, "base": "826.44", "rate": "21", "amount": "173.55"}, {"id": 4, "base": "301.66", "rate": "10.5", "amount": "31.67"}]');

  -- Variante que hereda del padre, línea de servicio y alícuota de la cuenta.
  UPDATE public.fiscal_profiles SET iva_rate_default = 27 WHERE id = pg_temp.id('h.profile');
  v_o := pg_temp.sale('h', NULL, pg_temp.line('h.variante', 110.50), pg_temp.line(NULL, 127), pg_temp.line('h.def', 254));
  d := pg_temp.emit(v_o);
  PERFORM pg_temp.eq('(4) herencia y defecto', (d.iva_breakdown->'alicuotas')::text,
    '[{"id": 6, "base": "300.00", "rate": "27", "amount": "81.00"}, {"id": 4, "base": "100.00", "rate": "10.5", "amount": "10.50"}]');
  SELECT sum((l->>'net')::numeric) AS net, sum((l->>'iva')::numeric) AS iva, count(*) AS n INTO v_sum
  FROM jsonb_array_elements(d.iva_breakdown->'lineas') l;
  PERFORM pg_temp.eq('(4) líneas suman', format('%s/%s/%s', v_sum.net, v_sum.iva, v_sum.n), '400.00/91.50/3');
  PERFORM pg_temp.eq('(4) item_id de las líneas',
    (SELECT count(*)::text FROM jsonb_array_elements(d.iva_breakdown->'lineas') l
      JOIN public.sales_order_items i ON i.id = (l->>'item_id')::uuid AND i.sales_order_id = v_o), '3');

  -- Residuo de redondeo: tres líneas de 10 al 21 (1,74 c/u = 5,22; el grupo da 5,21).
  UPDATE public.fiscal_profiles SET iva_rate_default = 21 WHERE id = pg_temp.id('h.profile');
  d := pg_temp.emit(pg_temp.sale('h', NULL, pg_temp.line('h.p21', 10), pg_temp.line('h.p21', 10), pg_temp.line('h.p21', 10)));
  PERFORM pg_temp.eq('(4) residuo: totales', format('%s/%s', d.neto, d.iva_amount), '24.79/5.21');
  PERFORM pg_temp.eq('(4) residuo: líneas en el orden del detalle',
    (SELECT string_agg(l->>'iva', ',' ORDER BY (l->>'item_id')::uuid) FROM jsonb_array_elements(d.iva_breakdown->'lineas') l),
    '1.74,1.74,1.73');

  -- Resto mayor: 12 líneas de 0,05 al 21 % (cada una 0,0087; el grupo da 0,10).
  -- Diez suman un centavo y dos no: ninguna negativa ni por encima de su subtotal.
  v_o := pg_temp.sale('h', NULL, VARIADIC array_fill(pg_temp.line('h.p21', 0.05), ARRAY[12]));
  d := pg_temp.emit(v_o);
  PERFORM pg_temp.eq('(4) líneas chicas: totales', format('%s/%s', d.neto, d.iva_amount), '0.50/0.10');
  PERFORM pg_temp.eq('(4) líneas chicas: reparto en el orden del detalle',
    (SELECT string_agg(l->>'iva', ',' ORDER BY (l->>'item_id')::uuid) FROM jsonb_array_elements(d.iva_breakdown->'lineas') l),
    rtrim(repeat('0.01,', 10) || repeat('0.00,', 2), ','));
  PERFORM pg_temp.eq('(4) líneas chicas: 0 <= IVA <= subtotal y neto + IVA = subtotal',
    (SELECT count(*)::text FROM jsonb_array_elements(d.iva_breakdown->'lineas') l
      JOIN public.sales_order_items i ON i.id = (l->>'item_id')::uuid
      WHERE (l->>'iva')::numeric BETWEEN 0 AND i.subtotal AND (l->>'net')::numeric >= 0
        AND (l->>'net')::numeric + (l->>'iva')::numeric = i.subtotal), '12');
  PERFORM pg_temp.eq('(4) líneas chicas: suman el grupo',
    (SELECT format('%s/%s', sum((l->>'net')::numeric), sum((l->>'iva')::numeric))
       FROM jsonb_array_elements(d.iva_breakdown->'lineas') l), '0.50/0.10');
  RAISE NOTICE 'PASS (4): casos de D5, herencia, servicio, alícuota de la cuenta y reparto del residuo por resto mayor.';
END $$;
ROLLBACK TO SAVEPOINT b4;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b5;
DO $$
DECLARE v_o uuid; v_ri uuid; d public.fiscal_documents;
BEGIN
  v_ri := pg_temp.id('h.ri');
  v_o := pg_temp.sale('h', 'h.ri', pg_temp.line('h.p21', 121));

  UPDATE public.clients SET iva_condition = NULL WHERE id = v_ri;
  PERFORM pg_temp.blocked('(5) CUIT sin condición', 'h', v_o, ARRAY['client_condition_missing']);
  UPDATE public.clients SET iva_condition = 'responsable_inscripto', tax_id = NULL WHERE id = v_ri;
  PERFORM pg_temp.blocked('(5) RI sin CUIT', 'h', v_o, ARRAY['client_cuit_missing']);
  UPDATE public.clients SET tax_id = '30123456' WHERE id = v_ri;
  PERFORM pg_temp.blocked('(5) RI con DNI', 'h', v_o, ARRAY['client_cuit_missing']);
  UPDATE public.clients SET tax_id = '123456' WHERE id = v_ri;
  PERFORM pg_temp.blocked('(5) documento corto', 'h', v_o, ARRAY['client_document_invalid']);
  UPDATE public.clients SET tax_id = 'ABC30444444447' WHERE id = v_ri;
  PERFORM pg_temp.blocked('(5) documento con letras', 'h', v_o, ARRAY['client_document_invalid']);
  UPDATE public.clients SET tax_id = '30-00000000-7' WHERE id = v_ri;
  PERFORM pg_temp.blocked('(5) CUIT del emisor', 'h', v_o, ARRAY['client_is_issuer']);
  UPDATE public.clients SET tax_id = '30444444447', fiscal_address = '  ' WHERE id = v_ri;
  PERFORM pg_temp.blocked('(5) A sin domicilio', 'h', v_o, ARRAY['client_address_missing']);
  UPDATE public.clients SET name = ' ', legal_name = NULL WHERE id = v_ri;
  PERFORM pg_temp.blocked('(5) varios juntos', 'h', v_o, ARRAY['client_address_missing', 'client_legal_name_missing']);
  UPDATE public.clients SET name = 'RI Gate', fiscal_address = 'Calle Gate 123, Mendoza' WHERE id = v_ri;

  UPDATE public.fiscal_profiles SET factura_a_modalidad = NULL WHERE id = pg_temp.id('h.profile');
  PERFORM pg_temp.blocked('(5) modalidad sin declarar', 'h', v_o, ARRAY['invoice_a_mode_missing']);
  UPDATE public.fiscal_profiles SET factura_a_modalidad = 'sujeta_a_retencion' WHERE id = pg_temp.id('h.profile');
  PERFORM pg_temp.blocked('(5) modalidad no soportada', 'h', v_o, ARRAY['invoice_a_mode_unsupported']);
  -- La B no depende de la modalidad.
  d := pg_temp.emit(pg_temp.sale('h', 'h.cf', pg_temp.line('h.p21', 121)));
  PERFORM pg_temp.eq('(5) B con modalidad no soportada', d.comprobante_type, 'factura_b');
  UPDATE public.fiscal_profiles SET factura_a_modalidad = 'sin_leyenda' WHERE id = pg_temp.id('h.profile');

  -- Importes (se fuerzan sobre la orden y sus líneas).
  UPDATE public.sales_order_items SET subtotal = 120.99 WHERE sales_order_id = v_o;
  PERFORM pg_temp.blocked('(5) líneas no suman', 'h', v_o, ARRAY['lines_total_mismatch']);

  v_o := pg_temp.sale('h', NULL, pg_temp.line('h.p21', 0.02));
  PERFORM pg_temp.blocked('(5) IVA redondea a cero', 'h', v_o, ARRAY['iva_rounds_to_zero']);

  -- La base ya impide subtotales negativos (CHECK); se retira dentro de esta
  -- transacción para ejercitar el control del plan como defensa.
  ALTER TABLE public.sales_order_items DROP CONSTRAINT sales_order_items_subtotal_check;
  v_o := pg_temp.sale('h', NULL, pg_temp.line('h.p21', 110), pg_temp.line('h.p105', 10));
  UPDATE public.sales_order_items SET subtotal = -10 WHERE sales_order_id = v_o AND product_id = pg_temp.id('h.p105');
  UPDATE public.sales_order_items SET subtotal = 130 WHERE sales_order_id = v_o AND product_id = pg_temp.id('h.p21');
  PERFORM pg_temp.blocked('(5) grupo negativo', 'h', v_o, ARRAY['iva_group_negative']);

  v_o := pg_temp.sale('h', NULL, pg_temp.line('h.p21', 10));
  UPDATE public.sales_order_items SET subtotal = 0 WHERE sales_order_id = v_o;
  UPDATE public.sales_orders SET total = 0 WHERE id = v_o;
  UPDATE public.sales SET total = 0, amount = 0
  WHERE operation_id = (SELECT sale_operation_id FROM public.sales_orders WHERE id = v_o);
  PERFORM pg_temp.blocked('(5) total cero', 'h', v_o, ARRAY['total_not_positive']);
  RAISE NOTICE 'PASS (5): cada bloqueo rechaza sin comprobante, sin vincular y sin avanzar la numeración.';
END $$;
ROLLBACK TO SAVEPOINT b5;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b6;
DO $$
DECLARE r record; v_res jsonb; v_row public.fiscal_documents;
BEGIN
  PERFORM pg_temp.rejects('(6) RI con C', 'h', pg_temp.direct('factura_c', NULL, NULL, NULL, NULL),
    'P0422', 'invalid_comprobante_for_issuer');
  PERFORM pg_temp.rejects('(6) mono con A', 'm', pg_temp.direct('factura_a', 'm.ri', 80, '30444444447', pg_temp.bd()),
    'P0422', 'invalid_comprobante_for_issuer');
  PERFORM pg_temp.rejects('(6) mono con B', 'm', pg_temp.direct('factura_b', NULL, NULL, NULL, pg_temp.bd()),
    'P0422', 'invalid_comprobante_for_issuer');
  PERFORM pg_temp.rejects('(6) tipo desconocido (mono)', 'm', pg_temp.direct('nota_credito_c', NULL, NULL, NULL, NULL),
    'P0422', 'invalid_comprobante_type');
  PERFORM pg_temp.rejects('(6) tipo desconocido (RI)', 'h', pg_temp.direct('factura_x', NULL, NULL, NULL, pg_temp.bd()),
    'P0422', 'invalid_comprobante_type');

  FOR r IN SELECT * FROM (VALUES
    ('B sin desglose',            pg_temp.direct('factura_b', NULL, NULL, NULL, NULL)),
    ('desglose no es objeto',     pg_temp.direct('factura_b', NULL, NULL, NULL, '[]'::jsonb)),
    ('sin alícuotas',             pg_temp.direct('factura_b', NULL, NULL, NULL, '{"alicuotas": [], "lineas": []}'::jsonb)),
    ('importe no numérico',       pg_temp.direct('factura_b', NULL, NULL, NULL, pg_temp.bd(5, 'x', '21.00'))),
    ('id desconocido',            pg_temp.direct('factura_b', NULL, NULL, NULL, pg_temp.bd(3), 121, 100, 21, 3)),
    ('alícuota repetida',         pg_temp.direct('factura_b', NULL, NULL, NULL,
        jsonb_set(pg_temp.bd(5, '50.00', '10.50'), '{alicuotas}', (pg_temp.bd(5, '50.00', '10.50')->'alicuotas') || (pg_temp.bd(5, '50.00', '10.50')->'alicuotas')), 121, 100, 21, NULL)),
    ('importe incoherente',       pg_temp.direct('factura_b', NULL, NULL, NULL, pg_temp.bd(5, '101.00', '20.00'), 121, 101, 20)),
    ('base cero',                 pg_temp.direct('factura_b', NULL, NULL, NULL, pg_temp.bd(5, '0.00', '0.00'), 0, 0, 0)),
    ('no suma el total',          pg_temp.direct('factura_b', NULL, NULL, NULL, pg_temp.bd(), 121.01)),
    ('no suma el neto',           pg_temp.direct('factura_b', NULL, NULL, NULL, pg_temp.bd(), 120, 99, 21)),
    ('líneas no suman',           pg_temp.direct('factura_b', NULL, NULL, NULL,
        jsonb_set(pg_temp.bd(), '{lineas,0,net}', '"99.99"'))),
    ('línea con neto negativo',   pg_temp.direct('factura_b', NULL, NULL, NULL, jsonb_set(pg_temp.bd(), '{lineas}',
        '[{"rate": "21", "net": "101.00", "iva": "21.00"}, {"rate": "21", "net": "-1.00", "iva": "0.00"}]'::jsonb))),
    ('línea con IVA negativo',    pg_temp.direct('factura_b', NULL, NULL, NULL, jsonb_set(pg_temp.bd(), '{lineas}',
        '[{"rate": "21", "net": "100.00", "iva": "21.01"}, {"rate": "21", "net": "0.00", "iva": "-0.01"}]'::jsonb))),
    ('sin líneas',                pg_temp.direct('factura_b', NULL, NULL, NULL, pg_temp.bd() - 'lineas')),
    ('alic_id que no es el suyo', pg_temp.direct('factura_b', NULL, NULL, NULL, pg_temp.bd(), 121, 100, 21, 4))
  ) AS t(label, sql)
  LOOP
    PERFORM pg_temp.rejects('(6) ' || r.label, 'h', r.sql, 'P0422', 'iva_breakdown_invalid');
  END LOOP;

  PERFORM pg_temp.rejects('(6) A con DocTipo 96', 'h', pg_temp.direct('factura_a', 'h.ri', 96, '30444444447', pg_temp.bd()),
    'P0422', 'receptor_invalid_for_type');
  PERFORM pg_temp.rejects('(6) A con CUIT corto', 'h', pg_temp.direct('factura_a', 'h.ri', 80, '3044444', pg_temp.bd()),
    'P0422', 'receptor_invalid_for_type');
  PERFORM pg_temp.rejects('(6) A sin cliente', 'h', pg_temp.direct('factura_a', NULL, 80, '30444444447', pg_temp.bd()),
    'P0422', 'receptor_invalid_for_type');
  PERFORM pg_temp.rejects('(6) A a consumidor final', 'h', pg_temp.direct('factura_a', 'h.cf', 80, '30444444447', pg_temp.bd()),
    'P0422', 'receptor_invalid_for_type');
  PERFORM pg_temp.rejects('(6) B a RI', 'h', pg_temp.direct('factura_b', 'h.ri', 80, '30444444447', pg_temp.bd()),
    'P0422', 'receptor_invalid_for_type');
  PERFORM pg_temp.rejects('(6) B a monotributista', 'h', pg_temp.direct('factura_b', 'h.mono', 99, '0', pg_temp.bd()),
    'P0422', 'receptor_invalid_for_type');
  UPDATE public.fiscal_profiles SET factura_a_modalidad = NULL WHERE id = pg_temp.id('h.profile');
  PERFORM pg_temp.rejects('(6) A directa sin modalidad', 'h',
    pg_temp.direct('factura_a', 'h.ri', 80, '30444444447', pg_temp.bd()), 'P0422', 'invoice_a_mode_missing');
  UPDATE public.fiscal_profiles SET factura_a_modalidad = 'sin_leyenda' WHERE id = pg_temp.id('h.profile');

  -- Controles positivos: la misma llamada, bien armada, entra.
  PERFORM pg_temp.login('h');
  EXECUTE pg_temp.direct('factura_a', 'h.ri', 80, '30444444447', pg_temp.bd()) INTO v_res;
  SELECT * INTO v_row FROM public.fiscal_documents WHERE id = (v_res->>'fiscal_document_id')::uuid;
  PERFORM pg_temp.eq('(6) A directa válida', format('%s/%s/%s', v_row.comprobante_type, v_row.neto, v_row.receptor_address),
                     'factura_a/100.00/Calle Gate 1');
  EXECUTE pg_temp.direct('factura_b', NULL, NULL, NULL, pg_temp.bd()) INTO v_res;
  PERFORM pg_temp.eq('(6) B directa válida', v_res->>'comprobante_type', 'factura_b');

  -- Monotributista: un desglose que le pasen NO se persiste (C sin cambios).
  PERFORM pg_temp.login('m');
  EXECUTE pg_temp.direct('factura_c', NULL, NULL, NULL, pg_temp.bd(), 121, NULL, NULL, NULL) INTO v_res;
  SELECT * INTO v_row FROM public.fiscal_documents WHERE id = (v_res->>'fiscal_document_id')::uuid;
  PERFORM pg_temp.eq('(6) C no guarda desglose ni domicilio',
    format('%s|%s|%s|%s', v_row.iva_breakdown, v_row.receptor_address, v_row.neto, v_row.iva_amount), '|||');
  RAISE NOTICE 'PASS (6): el guard de rpc_emit_pending_cae valida tipo, emisor, receptor, modalidad y desglose por sí mismo.';
END $$;
ROLLBACK TO SAVEPOINT b6;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b7;
DO $$
DECLARE v_o uuid; v_oa uuid; v_plan jsonb; v_res jsonb; d public.fiscal_documents; r record;
BEGIN
  -- La cuenta 'p' es un Responsable Inscripto en produccion SIN modalidad de
  -- Factura A confirmada: así está la cuenta real el día de la apertura.
  PERFORM pg_temp.client('p.ri', 'p', 'RI Prod', '30-44444444-7', 'responsable_inscripto', 'RI Prod SA');
  UPDATE public.clients SET fiscal_address = 'Calle Gate 123, Mendoza' WHERE id = pg_temp.id('p.ri');

  -- Factura B: vista previa y emisión.
  v_o := pg_temp.sale('p', 'p.cf', pg_temp.line('p.p', 121));
  PERFORM pg_temp.login('p');
  v_plan := public.rpc_preview_sale_invoice(v_o);
  PERFORM pg_temp.eq('(7) vista previa B', format('%s|%s', v_plan->>'letter', v_plan->'blockers'), 'B|[]');
  d := pg_temp.emit(v_o);
  PERFORM pg_temp.eq('(7) B emitida en producción',
    format('%s/%s/%s/%s/%s', d.comprobante_type, d.status, d.ambiente, d.neto, d.iva_amount),
    'factura_b/pending_cae/produccion/100.00/21.00');

  -- Factura A sin modalidad confirmada: sigue bloqueada por los tres caminos.
  v_oa := pg_temp.sale('p', 'p.ri', pg_temp.line('p.p', 121));
  PERFORM pg_temp.login('p');
  v_plan := public.rpc_preview_sale_invoice(v_oa);
  PERFORM pg_temp.eq('(7) vista previa A sin modalidad', v_plan->>'letter', 'A');
  PERFORM pg_temp.eq('(7) bloqueo de la A',
    (SELECT string_agg(e->>'code', ',') FROM jsonb_array_elements(v_plan->'blockers') e), 'invoice_a_mode_missing');
  PERFORM pg_temp.blocked('(7) A sin modalidad', 'p', v_oa, ARRAY['invoice_a_mode_missing']);
  PERFORM pg_temp.rejects('(7) A directa sin modalidad', 'p',
    pg_temp.direct('factura_a', 'p.ri', 80, '30444444447', pg_temp.bd()), 'P0422', 'invoice_a_mode_missing');

  -- Con la modalidad confirmada, la A sale en produccion.
  UPDATE public.fiscal_profiles SET factura_a_modalidad = 'sin_leyenda' WHERE id = pg_temp.id('p.profile');
  PERFORM pg_temp.login('p');
  d := pg_temp.emit(v_oa);
  PERFORM pg_temp.eq('(7) A emitida en producción',
    format('%s/%s/%s/%s', d.comprobante_type, d.status, d.ambiente, d.receptor_address),
    'factura_a/pending_cae/produccion/Calle Gate 123, Mendoza');

  -- El resto de los bloqueos, igual que en homologacion.
  PERFORM pg_temp.rejects('(7) RI con C', 'p', pg_temp.direct('factura_c', NULL, NULL, NULL, NULL),
    'P0422', 'invalid_comprobante_for_issuer');
  PERFORM pg_temp.rejects('(7) B sin desglose', 'p', pg_temp.direct('factura_b', NULL, NULL, NULL, NULL),
    'P0422', 'iva_breakdown_invalid');
  PERFORM pg_temp.rejects('(7) B a un RI', 'p', pg_temp.direct('factura_b', 'p.ri', 80, '30444444447', pg_temp.bd()),
    'P0422', 'receptor_invalid_for_type');
  FOR r IN SELECT unnest(ARRAY['factura_a', 'factura_b']) AS tipo LOOP
    PERFORM pg_temp.rejects('(7) POS ' || r.tipo || ' sin desglose', 'p',
      format('SELECT public.rpc_quick_sale(%L, NULL, %L::jsonb, ''other'', NULL, %L, NULL, %L)',
        'fab-p-' || gen_random_uuid(), jsonb_build_array(pg_temp.line('p.p', 121)), r.tipo, pg_temp.id('p.branch')),
      'P0422', CASE r.tipo WHEN 'factura_a' THEN 'receptor_invalid_for_type' ELSE 'iva_breakdown_invalid' END);
  END LOOP;

  -- Llamada directa bien armada: entra y nace en produccion.
  PERFORM pg_temp.login('p');
  EXECUTE pg_temp.direct('factura_b', NULL, NULL, NULL, pg_temp.bd()) INTO v_res;
  PERFORM pg_temp.eq('(7) B directa en producción',
    (SELECT ambiente FROM public.fiscal_documents WHERE id = (v_res->>'fiscal_document_id')::uuid), 'produccion');
  RAISE NOTICE 'PASS (7): un RI en producción ve la vista previa y emite B y A, con los mismos bloqueos.';
END $$;
ROLLBACK TO SAVEPOINT b7;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b8;
DO $$
DECLARE v_o uuid; v_before jsonb; v_plan jsonb; v_again jsonb; d public.fiscal_documents;
BEGIN
  v_o := pg_temp.sale('h', 'h.ri', pg_temp.line('h.p21', 999.99), pg_temp.line('h.def', 333.33));
  UPDATE public.products SET iva_rate = 10.5 WHERE id = pg_temp.id('h.def');
  PERFORM pg_temp.login('h');
  v_before := pg_temp.marks('h');
  v_plan  := public.rpc_preview_sale_invoice(v_o);
  v_again := public.rpc_preview_sale_invoice(v_o);
  PERFORM pg_temp.eq('(8) la vista previa no escribe', pg_temp.marks('h')::text, v_before::text);
  PERFORM pg_temp.eq('(8) la vista previa es estable', v_again::text, v_plan::text);
  PERFORM pg_temp.eq('(8) letra', v_plan->>'letter', 'A');
  PERFORM pg_temp.eq('(8) sin bloqueos', (v_plan->'blockers')::text, '[]');

  -- Otra cuenta: 404 sin datos.
  PERFORM pg_temp.rejects('(8) orden ajena', 'm', format('SELECT public.rpc_preview_sale_invoice(%L)', v_o),
    'P0404', 'sales_order_not_found');
  PERFORM pg_temp.rejects('(8) emit ajeno', 'm', format('SELECT public.rpc_emit_sale_invoice(%L)', v_o),
    'P0404', 'sales_order_not_found');
  -- Sólo para Responsables Inscriptos.
  PERFORM pg_temp.rejects('(8) vista previa de un monotributista', 'm',
    format('SELECT public.rpc_preview_sale_invoice(%L)', pg_temp.sale('m', NULL, pg_temp.line('m.p', 10))),
    'P0422', 'invoice_preview_not_applicable');

  -- Lo confirmado es lo que se emite.
  PERFORM pg_temp.rejects('(8) otra letra confirmada', 'h',
    format('SELECT public.rpc_emit_sale_invoice(%L, NULL, %L)', v_o,
      jsonb_build_object('comprobante_type', 'factura_b', 'iva_amount', v_plan->>'iva_amount')),
    'P0409', 'invoice_plan_changed');
  PERFORM pg_temp.rejects('(8) otro IVA confirmado', 'h',
    format('SELECT public.rpc_emit_sale_invoice(%L, NULL, %L)', v_o,
      jsonb_build_object('comprobante_type', 'factura_a', 'iva_amount', '0.01')),
    'P0409', 'invoice_plan_changed');
  PERFORM pg_temp.rejects('(8) confirmación incompleta', 'h',
    format('SELECT public.rpc_emit_sale_invoice(%L, NULL, %L)', v_o, '{"comprobante_type": "factura_a"}'),
    'P0409', 'invoice_plan_changed');

  v_again := public.rpc_emit_sale_invoice(v_o, NULL,
    jsonb_build_object('comprobante_type', v_plan->>'comprobante_type', 'iva_amount', v_plan->>'iva_amount'));
  SELECT * INTO d FROM public.fiscal_documents WHERE id = (v_again->>'fiscal_document_id')::uuid;
  PERFORM pg_temp.eq('(8) tipo emitido', d.comprobante_type, v_plan->>'comprobante_type');
  PERFORM pg_temp.eq('(8) total emitido', d.total::text, v_plan->>'total');
  PERFORM pg_temp.eq('(8) neto emitido', d.neto::text, v_plan->>'neto');
  PERFORM pg_temp.eq('(8) IVA emitido', d.iva_amount::text, v_plan->>'iva_amount');
  PERFORM pg_temp.eq('(8) desglose emitido', d.iva_breakdown::text, (v_plan->'iva_breakdown')::text);
  PERFORM pg_temp.eq('(8) receptor emitido',
    format('%s|%s|%s|%s|%s', d.receptor_doc_tipo, d.receptor_doc_nro, d.receptor_iva_condition, d.receptor_legal_name, d.receptor_address),
    format('%s|%s|%s|%s|%s', v_plan#>>'{receptor,doc_tipo}', v_plan#>>'{receptor,doc_nro}', v_plan#>>'{receptor,iva_condition}',
           v_plan#>>'{receptor,legal_name}', v_plan#>>'{receptor,address}'));
  PERFORM pg_temp.rejects('(8) ya facturada', 'h', format('SELECT public.rpc_preview_sale_invoice(%L)', v_o),
    'P0409', 'already_invoiced');

  -- Avisos.
  -- La orden se arma antes: una función STABLE no ve lo que escribe su propio argumento.
  v_o := pg_temp.sale('h', NULL, pg_temp.line('h.padre', 10), pg_temp.line(NULL, 10));
  v_plan := public.rpc_preview_sale_invoice(v_o);
  PERFORM pg_temp.eq('(8) avisos de venta sin cliente',
    (SELECT string_agg(w->>'code', ',' ORDER BY w->>'code') FROM jsonb_array_elements(v_plan->'warnings') w),
    'consumer_final_without_data,default_iva_rate_used');
  v_o := pg_temp.sale('h', 'h.mono', pg_temp.line('h.p21', 121));
  v_plan := public.rpc_preview_sale_invoice(v_o);
  PERFORM pg_temp.eq('(8) aviso de razón social',
    (SELECT string_agg(w->>'code', ',') FROM jsonb_array_elements(v_plan->'warnings') w), 'legal_name_missing_uses_name');
  RAISE NOTICE 'PASS (8): vista previa igual a lo emitido, sin escrituras, por cuenta, y lo confirmado se comprueba.';
END $$;
ROLLBACK TO SAVEPOINT b8;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b9;
DO $$
DECLARE v_o uuid; d1 public.fiscal_documents; d2 public.fiscal_documents; d3 public.fiscal_documents; v_old text;
BEGIN
  v_o := pg_temp.sale('h', NULL, pg_temp.line('h.p21', 121));
  d1 := pg_temp.emit(v_o);
  v_old := d1.iva_breakdown::text;
  PERFORM public.rpc_fiscal_document_reject(d1.id, 'gate');
  UPDATE public.products SET iva_rate = 10.5 WHERE id = pg_temp.id('h.p21');
  PERFORM pg_temp.login('h');
  d2 := pg_temp.emit(v_o);
  PERFORM pg_temp.eq('(9) tras rejected recalcula', d2.iva_amount::text, '11.50');
  UPDATE public.fiscal_documents SET status = 'voided' WHERE id = d2.id;
  UPDATE public.products SET iva_rate = 27 WHERE id = pg_temp.id('h.p21');
  d3 := pg_temp.emit(v_o);
  PERFORM pg_temp.eq('(9) tras voided recalcula', d3.iva_amount::text, '25.72');
  PERFORM pg_temp.eq('(9) el rechazado conserva su desglose',
    (SELECT iva_breakdown::text FROM public.fiscal_documents WHERE id = d1.id), v_old);
  PERFORM pg_temp.eq('(9) el anulado conserva su desglose',
    (SELECT iva_amount::text FROM public.fiscal_documents WHERE id = d2.id), '11.50');
  RAISE NOTICE 'PASS (9): la re-emisión recalcula y los comprobantes viejos no cambian.';
END $$;
ROLLBACK TO SAVEPOINT b9;

-- ═════════════════════════════════════════════════════════════════════════════
-- (10) Factura C: referencia tomada ejecutando el código ANTERIOR a la
-- migración (este bloque pasa igual antes y después). Desde 20261099000001
-- (11.0a) la fila suma `ambiente`; el resto de la referencia no cambió.
SAVEPOINT b10;
DO $$
DECLARE r record; v_o uuid; d public.fiscal_documents; v_got jsonb; v_items text; v_sales text; v_n int := 0;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('sin cliente', NULL,
     '{"total": 150.00, "status": "pending_cae", "attempts": 0, "punto_de_venta": 1, "comprobante_type": "factura_c", "ambiente": "homologacion"}'),
    ('consumidor final con DNI', 'm.cf',
     '{"total": 150.00, "status": "pending_cae", "attempts": 0, "punto_de_venta": 1, "comprobante_type": "factura_c", "ambiente": "homologacion",
       "receptor_iva_condition": "consumidor_final"}'),
    ('monotributista con CUIT', 'm.mono',
     '{"total": 150.00, "status": "pending_cae", "attempts": 0, "punto_de_venta": 1, "comprobante_type": "factura_c", "ambiente": "homologacion",
       "receptor_doc_tipo": 96, "receptor_doc_nro": "20555555552", "receptor_iva_condition": "monotributista"}'),
    ('RI con CUIT', 'm.ri',
     '{"total": 150.00, "status": "pending_cae", "attempts": 0, "punto_de_venta": 1, "comprobante_type": "factura_c", "ambiente": "homologacion",
       "receptor_doc_tipo": 80, "receptor_doc_nro": "30444444447", "receptor_iva_condition": "responsable_inscripto",
       "receptor_legal_name": "RI Mono SA"}')
  ) AS t(label, client, want)
  LOOP
    v_n := v_n + 1;
    v_o := pg_temp.sale('m', r.client, pg_temp.line('m.p', 75, 2));
    SELECT jsonb_agg(to_jsonb(i) ORDER BY i.id)::text INTO v_items FROM public.sales_order_items i WHERE sales_order_id = v_o;
    SELECT jsonb_agg(to_jsonb(s) ORDER BY s.id)::text INTO v_sales FROM public.sales s
     WHERE operation_id = (SELECT sale_operation_id FROM public.sales_orders WHERE id = v_o);
    d := pg_temp.emit(v_o);
    v_got := jsonb_strip_nulls(to_jsonb(d))
             - ARRAY['id', 'account_id', 'fiscal_profile_id', 'point_of_sale_id', 'client_id', 'created_at', 'number'];
    PERFORM pg_temp.eq('(10) fila C ' || r.label, v_got::text, (r.want::jsonb)::text);
    PERFORM pg_temp.eq('(10) numeración correlativa', d.number::text, v_n::text);
    PERFORM pg_temp.eq('(10) emitir no toca las líneas de la orden',
      (SELECT jsonb_agg(to_jsonb(i) ORDER BY i.id)::text FROM public.sales_order_items i WHERE sales_order_id = v_o), v_items);
    PERFORM pg_temp.eq('(10) emitir no toca la venta',
      (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.id)::text FROM public.sales s
        WHERE operation_id = (SELECT sale_operation_id FROM public.sales_orders WHERE id = v_o)), v_sales);
  END LOOP;
  RAISE NOTICE 'PASS (10): la Factura C del monotributista es la misma fila de siempre y no toca líneas.';
END $$;
ROLLBACK TO SAVEPOINT b10;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b11;
DO $$
DECLARE
  v_o uuid; v_a uuid; v_row public.fiscal_documents; d public.fiscal_documents;
  v_obs jsonb := '[{"code": 10234, "message": "habilitacion pendiente"}, {"code": 10063, "message": "x"}]';
BEGIN
  v_o := pg_temp.sale('h', 'h.ri', pg_temp.line('h.p21', 121));
  d := pg_temp.emit(v_o); v_a := d.id;

  -- Observación que NO bloquea, sin lista y lista ilegible: el CAE se guarda.
  d := pg_temp.emit(pg_temp.sale('h', 'h.ri', pg_temp.line('h.p21', 121)));
  PERFORM public.rpc_fiscal_document_authorize(d.id, '70000000000001', DATE '2026-10-05', NULL, DATE '2026-09-25');
  SELECT * INTO v_row FROM public.fiscal_documents WHERE id = d.id;
  PERFORM pg_temp.eq('(11) sin lista queda NULL', format('%s|%s|%s', v_row.status, v_row.arca_observaciones, v_row.arca_observado_at), 'authorized||');
  d := pg_temp.emit(pg_temp.sale('h', 'h.ri', pg_temp.line('h.p21', 121)));
  PERFORM public.rpc_fiscal_document_authorize(d.id, '70000000000002', DATE '2026-10-05', NULL, DATE '2026-09-25', '{"raro": 1}');
  SELECT * INTO v_row FROM public.fiscal_documents WHERE id = d.id;
  PERFORM pg_temp.eq('(11) lista ilegible no cuesta el CAE', format('%s|%s|%s', v_row.status, v_row.cae, v_row.arca_observaciones), 'authorized|70000000000002|');

  PERFORM public.rpc_fiscal_document_authorize(v_a, '70000000000003', DATE '2026-10-05', NULL, DATE '2026-09-25', v_obs);
  SELECT * INTO v_row FROM public.fiscal_documents WHERE id = v_a;
  PERFORM pg_temp.eq('(11) lista con el CAE', format('%s|%s|%s', v_row.status, v_row.cae, v_row.arca_observaciones = v_obs), 'authorized|70000000000003|t');
  PERFORM pg_temp.eq('(11) fecha de observación', (v_row.arca_observado_at IS NOT NULL)::text, 'true');

  -- 10234: bloquea la A siguiente por las dos funciones; la B no.
  PERFORM pg_temp.login('h');
  v_o := pg_temp.sale('h', 'h.ri', pg_temp.line('h.p21', 121));
  PERFORM pg_temp.blocked('(11) A bloqueada', 'h', v_o, ARRAY['invoice_a_habilitation_pending']);
  PERFORM pg_temp.rejects('(11) A directa bloqueada', 'h',
    pg_temp.direct('factura_a', 'h.ri', 80, '30444444447', pg_temp.bd()), 'P0422', 'invoice_a_habilitation_pending');
  d := pg_temp.emit(pg_temp.sale('h', 'h.cf', pg_temp.line('h.p21', 121)));
  PERFORM pg_temp.eq('(11) la B no se bloquea', d.comprobante_type, 'factura_b');

  -- Confirmar la modalidad desbloquea; una 10234 posterior vuelve a bloquear.
  UPDATE public.fiscal_profiles SET factura_a_confirmada_at = clock_timestamp() WHERE id = pg_temp.id('h.profile');
  d := pg_temp.emit(v_o);
  PERFORM pg_temp.eq('(11) confirmar desbloquea', d.comprobante_type, 'factura_a');
  PERFORM public.rpc_fiscal_document_authorize(d.id, '70000000000004', DATE '2026-10-05', NULL, DATE '2026-09-25', v_obs);
  PERFORM pg_temp.login('h');
  v_o := pg_temp.sale('h', 'h.ri', pg_temp.line('h.p21', 121));
  PERFORM pg_temp.blocked('(11) una 10234 posterior vuelve a bloquear', 'h', v_o, ARRAY['invoice_a_habilitation_pending']);

  -- Otro ambiente y otra cuenta no bloquean. (11.0c) El ambiente es la columna
  -- del comprobante, inmutable: el comprobante observado NACE con el otro. Se
  -- siembra después de una confirmación nueva, que descarta las 10234 de arriba.
  UPDATE public.fiscal_profiles SET factura_a_confirmada_at = clock_timestamp() WHERE id = pg_temp.id('h.profile');
  PERFORM pg_temp.observed_a('h', 'produccion', 900001);
  d := pg_temp.emit(v_o);
  PERFORM pg_temp.eq('(11) una 10234 de otro ambiente no bloquea', d.comprobante_type, 'factura_a');
  -- Un comprobante sin ambiente registrado no cuenta para ninguno, diga lo que
  -- diga el perfil (la siembra sin disparadores es la única forma de tener uno).
  PERFORM pg_temp.observed_a('h', NULL, 900002);
  PERFORM pg_temp.eq('(11) una 10234 sin ambiente no bloquea',
    public._fiscal_invoice_a_block(pg_temp.id('h.profile')), NULL);
  -- Control: la misma siembra en el ambiente del perfil sí bloquea.
  PERFORM pg_temp.observed_a('h', 'homologacion', 900003);
  PERFORM pg_temp.eq('(11) la misma 10234 del ambiente del perfil bloquea',
    public._fiscal_invoice_a_block(pg_temp.id('h.profile')), 'invoice_a_habilitation_pending');
  PERFORM pg_temp.account('h2', 'responsable_inscripto', 'homologacion', '30777777774');
  UPDATE public.fiscal_profiles SET factura_a_modalidad = 'sin_leyenda' WHERE id = pg_temp.id('h2.profile');
  PERFORM pg_temp.client('h2.ri', 'h2', 'RI Dos', '30444444447', 'responsable_inscripto', 'RI Dos SA');
  UPDATE public.clients SET fiscal_address = 'Calle 2' WHERE id = pg_temp.id('h2.ri');
  PERFORM pg_temp.product('h2.p', 'h2');
  d := pg_temp.emit(pg_temp.sale('h2', 'h2.ri', pg_temp.line('h2.p', 121)));
  PERFORM pg_temp.eq('(11) una 10234 de otra cuenta no bloquea', d.comprobante_type, 'factura_a');

  -- Rama de colisión de número irresoluble: guarda CAE, observaciones y congela.
  PERFORM pg_temp.login('h2');
  v_a := d.id;
  PERFORM public.rpc_fiscal_document_authorize(v_a, '70000000000005', DATE '2026-10-05', NULL, DATE '2026-09-25');
  d := pg_temp.emit(pg_temp.sale('h2', 'h2.ri', pg_temp.line('h2.p', 121)));
  UPDATE public.fiscal_documents SET number = (SELECT number FROM public.fiscal_documents WHERE id = v_a) WHERE id = d.id;
  PERFORM pg_temp.eq('(11) colisión devuelve false',
    public.rpc_fiscal_document_authorize(d.id, '70000000000006', DATE '2026-10-05', NULL, DATE '2026-09-25', v_obs)::text, 'false');
  SELECT * INTO v_row FROM public.fiscal_documents WHERE id = d.id;
  PERFORM pg_temp.eq('(11) colisión conserva CAE y observaciones',
    format('%s|%s|%s', v_row.status, v_row.cae, v_row.arca_observaciones = v_obs), 'pending_cae|70000000000006|t');
  PERFORM pg_temp.blocked('(11) la 10234 del congelado también bloquea', 'h2',
    pg_temp.sale('h2', 'h2.ri', pg_temp.line('h2.p', 121)), ARRAY['invoice_a_habilitation_pending']);
  RAISE NOTICE 'PASS (11): observaciones con el CAE y bloqueo de nuevas A por 10234.';
END $$;
ROLLBACK TO SAVEPOINT b11;

ROLLBACK;
