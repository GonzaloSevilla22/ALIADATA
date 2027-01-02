-- =============================================================================
-- GATE: test_fiscal_rechazo_libera_numero.sql
-- CHANGE: rechazo-arca-libera-numero, Entrega B1 (20261109000001) — CRÍTICO
--
-- rpc_fiscal_document_reject_absent cierra un comprobante marcado y libera su
-- número en UNA escritura, sólo con la ausencia demostrada (design D4). EJECUTA
-- la función; no alcanza con que exista.
--   (0) Estructura: columna, firma, una sola versión, DEFINER, search_path,
--       permisos, COMMENT y lock de la fila.
--   (1) Caso válido: estado, marca y número en NULL, arca_rechazos, last_error
--       e historial con el número pedido y el último autorizado.
--   (2) Negativas P0438: sin marca, congelado, otro número, último autorizado
--       NULL, igual o mayor. El comprobante no cambia.
--   (3) Un comprobante que ya no está pending_cae (o no existe) devuelve false.
--   (4) Detalle con forma inesperada: cierra igual y guarda NULL.
--   (5) El número queda libre para otro comprobante del punto de venta.
--   (6) La venta se edita y rpc_emit_sale_invoice crea un comprobante nuevo.
--   (7) rpc_fiscal_document_reject sigue negándose sobre un marcado.
--   (8) Permisos por rol, con la llamada real.
--
-- Todo dentro de una transacción con ROLLBACK: no deja fixtures. Sin ramas de
-- degradación. Para medir en rojo, correr sin ON_ERROR_STOP: cada bloque tiene
-- su SAVEPOINT. Las marcas de tiempo empatan dentro de la transacción: «lo
-- nuevo» del historial se lee por ids. Corre en CI: KPI_Validation.yml con
-- scripts/ci/run_gate_strict.py.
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

CREATE FUNCTION pg_temp.login() RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', pg_temp.id('user')::text, 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', pg_temp.id('user')::text, true);
END $f$;

CREATE FUNCTION pg_temp.eq(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'GATE RECHAZO %: esperaba [%], obtuve [%]', p_label, COALESCE(p_want, '<null>'), COALESCE(p_got, '<null>');
  END IF;
END $f$;

CREATE FUNCTION pg_temp.try(p_sql text, OUT o_state text, OUT o_msg text)
LANGUAGE plpgsql AS $f$
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS o_state = RETURNED_SQLSTATE, o_msg = MESSAGE_TEXT;
  END;
END $f$;

-- La fila entera: «no cambió» se asierta sobre todas las columnas.
CREATE FUNCTION pg_temp.row_of(p_doc uuid) RETURNS text LANGUAGE sql AS $f$
  SELECT to_jsonb(fd)::text FROM public.fiscal_documents fd WHERE fd.id = p_doc;
$f$;

CREATE FUNCTION pg_temp.history(p_doc uuid) RETURNS uuid[] LANGUAGE sql AS $f$
  SELECT COALESCE(array_agg(h.id), '{}') FROM public.document_status_history h
   WHERE h.document_type = 'fiscal_document' AND h.document_id = p_doc;
$f$;

-- Factura C suelta, pending_cae y sin marca.
CREATE FUNCTION pg_temp.emit_c() RETURNS uuid LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.login();
  RETURN (public.rpc_emit_pending_cae('factura_c', 100)->>'fiscal_document_id')::uuid;
END $f$;

CREATE FUNCTION pg_temp.marked(p_number bigint) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v uuid := pg_temp.emit_c();
BEGIN
  PERFORM public.rpc_fiscal_document_mark_submit_started(v, p_number);
  RETURN v;
END $f$;

CREATE FUNCTION pg_temp.close_sql(p_doc uuid, p_number text, p_last text, p_rejections text DEFAULT 'NULL')
RETURNS text LANGUAGE sql AS $f$
  SELECT format('SELECT public.rpc_fiscal_document_reject_absent(%L::uuid, %s, %s, %L, %s)',
                p_doc, p_number, p_last, 'rechazo de prueba', p_rejections);
$f$;

-- Negativa: P0438 y ni la fila ni el historial cambian.
CREATE FUNCTION pg_temp.refuses(p_label text, p_doc uuid, p_number text, p_last text) RETURNS void
LANGUAGE plpgsql AS $f$
DECLARE r record; v_row text := pg_temp.row_of(p_doc); v_hist uuid[] := pg_temp.history(p_doc);
BEGIN
  SELECT * INTO r FROM pg_temp.try(pg_temp.close_sql(p_doc, p_number, p_last));
  PERFORM pg_temp.eq(p_label || ' sqlstate (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0438');
  PERFORM pg_temp.eq(p_label || ' fila intacta', pg_temp.row_of(p_doc), v_row);
  PERFORM pg_temp.eq(p_label || ' sin historial', cardinality(pg_temp.history(p_doc))::text, cardinality(v_hist)::text);
END $f$;

-- ── Fixtures: un emisor monotributista en homologación, sintético ────────────
DO $$
DECLARE v_user uuid := gen_random_uuid(); v_account uuid; v_branch uuid; v_profile uuid; v_id uuid;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  VALUES (v_user, 'authenticated', 'authenticated', 'gate-rechazo-libera@test.local', now(), now(),
          jsonb_build_object('name', 'Gate Rechazo Libera', 'phone', '', 'locality', '', 'province', ''));
  SELECT account_id INTO v_account FROM public.account_members WHERE user_id = v_user ORDER BY created_at LIMIT 1;
  PERFORM pg_temp.put('user', v_user);
  PERFORM pg_temp.put('account', v_account);
  SELECT id INTO v_branch FROM public.branches WHERE account_id = v_account ORDER BY created_at LIMIT 1;
  PERFORM pg_temp.put('branch', v_branch);

  INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente, delegacion_autorizada)
  VALUES (v_account, '20333333336', 'monotributista', 'homologacion', true) RETURNING id INTO v_profile;
  INSERT INTO public.points_of_sale (account_id, fiscal_profile_id, numero)
  VALUES (v_account, v_profile, 9701) RETURNING id INTO v_id;
  PERFORM pg_temp.put('pv', v_id);

  INSERT INTO public.clients (user_id, account_id, name) VALUES (v_user, v_account, '__gate_rechazo_cliente__')
  RETURNING id INTO v_id;
  PERFORM pg_temp.put('client', v_id);
  INSERT INTO public.products (user_id, account_id, name, sku, cost, price)
  VALUES (v_user, v_account, '__gate_rechazo_producto__', 'RECH-1', 30, 50) RETURNING id INTO v_id;
  PERFORM pg_temp.put('product', v_id);
  PERFORM public.c21_apply_branch_stock_delta(v_account, v_id, v_branch, 500);
  RAISE NOTICE 'PASS (setup): emisor, punto de venta, cliente y producto sintéticos.';
END $$;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b0;
DO $$
DECLARE v_oid oid; v_n int;
BEGIN
  PERFORM pg_temp.eq('(0) columna',
    (SELECT data_type || '/' || is_nullable || '/' || COALESCE(column_default, '-')
       FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'fiscal_documents' AND column_name = 'arca_rechazos'),
    'jsonb/YES/-');
  PERFORM pg_temp.eq('(0) COMMENT de la columna',
    (SELECT (col_description(attrelid, attnum) IS NOT NULL)::text FROM pg_attribute
      WHERE attrelid = 'public.fiscal_documents'::regclass AND attname = 'arca_rechazos'), 'true');

  SELECT count(*), min(oid) INTO v_n, v_oid FROM pg_proc
   WHERE pronamespace = 'public'::regnamespace AND proname = 'rpc_fiscal_document_reject_absent';
  PERFORM pg_temp.eq('(0) una sola definición', v_n::text, '1');
  PERFORM pg_temp.eq('(0) firma', pg_get_function_identity_arguments(v_oid),
    'p_doc_id uuid, p_requested_number bigint, p_last_authorized bigint, p_reason text, p_rejections jsonb');
  PERFORM pg_temp.eq('(0) retorno', pg_get_function_result(v_oid), 'boolean');
  PERFORM pg_temp.eq('(0) DEFINER', (SELECT prosecdef::text FROM pg_proc WHERE oid = v_oid), 'true');
  PERFORM pg_temp.eq('(0) search_path', (SELECT array_to_string(proconfig, ',') FROM pg_proc WHERE oid = v_oid),
    'search_path=public');
  PERFORM pg_temp.eq('(0) permisos anon/authenticated/service_role/PUBLIC',
    format('%s/%s/%s/%s',
      has_function_privilege('anon', v_oid, 'EXECUTE'),
      has_function_privilege('authenticated', v_oid, 'EXECUTE'),
      has_function_privilege('service_role', v_oid, 'EXECUTE'),
      (SELECT count(*) FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
        WHERE p.oid = v_oid AND a.grantee = 0)),
    'f/f/t/0');
  PERFORM pg_temp.eq('(0) COMMENT', (obj_description(v_oid, 'pg_proc') IS NOT NULL)::text, 'true');
  -- Un solo lock: la fila del comprobante (orden sales → sales_orders → fiscal_documents intacto).
  PERFORM pg_temp.eq('(0) FOR UPDATE de la fila',
    (SELECT (lower(prosrc) ~ 'from\s+public\.fiscal_documents[^;]*for update')::text FROM pg_proc WHERE oid = v_oid), 'true');
  PERFORM pg_temp.eq('(0) no toca ventas ni órdenes',
    (SELECT (lower(prosrc) ~ 'public\.(sales|sales_orders)\M')::text FROM pg_proc WHERE oid = v_oid), 'false');
  RAISE NOTICE 'PASS (0): columna, firma, una sola versión, permisos, COMMENT y lock.';
END $$;
ROLLBACK TO SAVEPOINT b0;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b1;
DO $$
DECLARE
  v_doc uuid; d public.fiscal_documents; v_before uuid[]; v_ok boolean; r record;
  v_rej jsonb := jsonb_build_array(
    jsonb_build_object('code', '10015', 'msg', 'mensaje uno'),
    jsonb_build_object('code', '10247', 'msg', 'mensaje dos'));
BEGIN
  v_doc := pg_temp.marked(5);
  PERFORM public.rpc_fiscal_document_retry(v_doc, 3, now() + interval '30 minutes', 'intento previo');
  v_before := pg_temp.history(v_doc);

  v_ok := public.rpc_fiscal_document_reject_absent(v_doc, 5, 4, '[10015] rechazo de prueba', v_rej);
  PERFORM pg_temp.eq('(1) devuelve', v_ok::text, 'true');

  SELECT * INTO d FROM public.fiscal_documents WHERE id = v_doc;
  PERFORM pg_temp.eq('(1) status', d.status, 'rejected');
  PERFORM pg_temp.eq('(1) marca en NULL', d.cae_submit_started_at::text, NULL);
  PERFORM pg_temp.eq('(1) número pedido en NULL', d.arca_requested_number::text, NULL);
  PERFORM pg_temp.eq('(1) next_attempt_at en NULL', d.next_attempt_at::text, NULL);
  PERFORM pg_temp.eq('(1) arca_rechazos', (to_jsonb(d)->'arca_rechazos')::text, v_rej::text);
  PERFORM pg_temp.eq('(1) last_error', d.last_error, '[10015] rechazo de prueba');
  PERFORM pg_temp.eq('(1) attempts no cambia', d.attempts::text, '3');
  PERFORM pg_temp.eq('(1) las observaciones no se tocan', d.arca_observaciones::text, NULL);

  PERFORM pg_temp.eq('(1) una sola transición nueva',
    (SELECT count(*)::text FROM unnest(pg_temp.history(v_doc)) x WHERE x <> ALL (v_before)), '1');
  SELECT * INTO r FROM public.document_status_history h
   WHERE h.document_type = 'fiscal_document' AND h.document_id = v_doc AND h.id <> ALL (v_before);
  PERFORM pg_temp.eq('(1) transición', r.from_status || '>' || r.to_status, 'pending_cae>rejected');
  PERFORM pg_temp.eq('(1) motivo del historial', r.reason,
    '[10015] rechazo de prueba (número pedido 5; último autorizado por ARCA 4; ausencia verificada)');

  -- Primer comprobante de un punto de venta: ARCA informa 0 como último.
  v_doc := pg_temp.marked(1);
  PERFORM pg_temp.eq('(1) último autorizado 0',
    public.rpc_fiscal_document_reject_absent(v_doc, 1, 0, 'sin códigos')::text, 'true');
  SELECT * INTO d FROM public.fiscal_documents WHERE id = v_doc;
  PERFORM pg_temp.eq('(1) sin p_rejections', (to_jsonb(d)->>'arca_rechazos'), NULL);
  PERFORM pg_temp.eq('(1) y queda rejected', d.status, 'rejected');
  RAISE NOTICE 'PASS (1): cierra, libera, guarda el motivo y registra la transición.';
END $$;
ROLLBACK TO SAVEPOINT b1;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b2;
DO $$
DECLARE v_doc uuid; r record; v_row text;
BEGIN
  v_doc := pg_temp.emit_c();
  PERFORM pg_temp.refuses('(2) sin marca', v_doc, '5', '4');

  v_doc := pg_temp.marked(5);
  PERFORM pg_temp.refuses('(2) otro número', v_doc, '6', '4');
  PERFORM pg_temp.refuses('(2) número NULL', v_doc, 'NULL', '4');
  PERFORM pg_temp.refuses('(2) último autorizado NULL', v_doc, '5', 'NULL');
  PERFORM pg_temp.refuses('(2) último autorizado igual', v_doc, '5', '5');
  PERFORM pg_temp.refuses('(2) último autorizado mayor', v_doc, '5', '6');

  PERFORM public.rpc_fiscal_document_freeze_unconfirmed(v_doc, 5, 'envío sin confirmar');
  PERFORM pg_temp.refuses('(2) congelado', v_doc, '5', '4');
  RAISE NOTICE 'PASS (2): sin prueba de ausencia no cierra y no cambia nada.';
END $$;
ROLLBACK TO SAVEPOINT b2;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b3;
DO $$
DECLARE v_doc uuid; v_status text; v_row text; v_hist int;
BEGIN
  FOR v_status IN SELECT unnest(ARRAY['authorized', 'rejected', 'voided']) LOOP
    v_doc := pg_temp.marked(CASE v_status WHEN 'authorized' THEN 11 WHEN 'rejected' THEN 12 ELSE 13 END);
    UPDATE public.fiscal_documents SET status = v_status WHERE id = v_doc;
    v_row := pg_temp.row_of(v_doc);
    v_hist := cardinality(pg_temp.history(v_doc));
    -- Con argumentos que serían inválidos: el terminal se decide primero y nunca levanta.
    PERFORM pg_temp.eq('(3) ' || v_status || ' devuelve',
      public.rpc_fiscal_document_reject_absent(v_doc, 999, NULL, 'no aplica')::text, 'false');
    PERFORM pg_temp.eq('(3) ' || v_status || ' fila intacta', pg_temp.row_of(v_doc), v_row);
    PERFORM pg_temp.eq('(3) ' || v_status || ' sin historial', cardinality(pg_temp.history(v_doc))::text, v_hist::text);
  END LOOP;
  PERFORM pg_temp.eq('(3) inexistente',
    public.rpc_fiscal_document_reject_absent(gen_random_uuid(), 1, 0, 'no existe')::text, 'false');
  RAISE NOTICE 'PASS (3): un comprobante terminal o inexistente devuelve false sin escribir.';
END $$;
ROLLBACK TO SAVEPOINT b3;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b4;
DO $$
DECLARE v_doc uuid; r record; d public.fiscal_documents; v_n bigint := 20;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('objeto',      '{"code":"10015"}'),
    ('texto',       '"10015"'),
    ('número',      '10015'),
    ('null json',   'null'),
    ('lista vacía', '[]')) AS t(label, shape)
  LOOP
    v_n := v_n + 1;
    v_doc := pg_temp.marked(v_n);
    PERFORM pg_temp.eq('(4) ' || r.label || ' cierra',
      public.rpc_fiscal_document_reject_absent(v_doc, v_n, v_n - 1, 'forma inesperada', r.shape::jsonb)::text, 'true');
    SELECT * INTO d FROM public.fiscal_documents WHERE id = v_doc;
    PERFORM pg_temp.eq('(4) ' || r.label || ' status', d.status, 'rejected');
    PERFORM pg_temp.eq('(4) ' || r.label || ' guarda NULL', to_jsonb(d)->>'arca_rechazos', NULL);
  END LOOP;
  RAISE NOTICE 'PASS (4): un detalle con forma inesperada no impide cerrar y se guarda NULL.';
END $$;
ROLLBACK TO SAVEPOINT b4;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b5;
DO $$
DECLARE v_first uuid; v_next uuid; r record;
BEGIN
  v_first := pg_temp.marked(7);
  v_next := pg_temp.emit_c();
  -- Control: mientras el primero retiene el número, el segundo no puede marcar.
  SELECT * INTO r FROM pg_temp.try(format(
    'SELECT public.rpc_fiscal_document_mark_submit_started(%L::uuid, 7)', v_next));
  PERFORM pg_temp.eq('(5) retenido (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, '23505');
  PERFORM pg_temp.eq('(5) por el índice de marcas vivas',
    (position('fiscal_documents_submit_mark_uq' in r.o_msg) > 0)::text, 'true');

  PERFORM public.rpc_fiscal_document_reject_absent(v_first, 7, 6, 'rechazo de prueba');
  PERFORM pg_temp.eq('(5) el segundo toma el número',
    public.rpc_fiscal_document_mark_submit_started(v_next, 7)::text, 'true');
  RAISE NOTICE 'PASS (5): el número queda libre para el siguiente comprobante.';
END $$;
ROLLBACK TO SAVEPOINT b5;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b6;
DO $$
DECLARE v_result jsonb; v_op uuid; v_sale uuid; v_so uuid; v_doc1 uuid; v_doc2 uuid; v_status text; r record;
BEGIN
  PERFORM pg_temp.login();
  v_result := public.rpc_create_sale_operation(
    'rech-' || gen_random_uuid()::text, pg_temp.id('client'), CURRENT_DATE, 'ARS',
    jsonb_build_array(jsonb_build_object('product_id', pg_temp.id('product'), 'amount', 50.00, 'quantity', 2, 'unit_id', NULL)),
    pg_temp.id('branch'), NULL, NULL);
  v_op := (v_result->>'operation_id')::uuid;
  SELECT id INTO v_sale FROM public.sales WHERE operation_id = v_op;
  INSERT INTO public.sales_orders (account_id, branch_id, client_id, status, total, created_by, sale_operation_id)
  VALUES (pg_temp.id('account'), pg_temp.id('branch'), pg_temp.id('client'), 'confirmed', 100, pg_temp.id('user'), v_op)
  RETURNING id INTO v_so;
  v_doc1 := (public.rpc_emit_sale_invoice(v_so, pg_temp.id('pv'))->>'fiscal_document_id')::uuid;
  PERFORM public.rpc_fiscal_document_mark_submit_started(v_doc1, 31);

  -- Control: con el envío marcado la venta es inmutable.
  SELECT * INTO r FROM pg_temp.try(format(
    'SELECT public.rpc_atomic_update_sale_operation(ARRAY[%L::uuid], %L::uuid, CURRENT_DATE, ''ARS'', %L::jsonb)',
    v_sale, pg_temp.id('client'),
    jsonb_build_array(jsonb_build_object('product_id', pg_temp.id('product'), 'amount', 50.00, 'quantity', 5))));
  PERFORM pg_temp.eq('(6) inmutable antes del cierre (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0423');

  PERFORM public.rpc_fiscal_document_reject_absent(v_doc1, 31, 30, '[10015] rechazo de prueba',
    '[{"code":"10015","msg":"mensaje"}]'::jsonb);

  PERFORM public.rpc_atomic_update_sale_operation(
    ARRAY[v_sale], pg_temp.id('client'), CURRENT_DATE, 'ARS',
    jsonb_build_array(jsonb_build_object('product_id', pg_temp.id('product'), 'amount', 50.00, 'quantity', 5)));
  SELECT status INTO v_status FROM public.fiscal_documents WHERE id = v_doc1;
  PERFORM pg_temp.eq('(6) editar no anula el rechazado', v_status, 'rejected');

  v_doc2 := (public.rpc_emit_sale_invoice(v_so, pg_temp.id('pv'))->>'fiscal_document_id')::uuid;
  PERFORM pg_temp.eq('(6) comprobante nuevo', (v_doc2 IS NOT NULL AND v_doc2 <> v_doc1)::text, 'true');
  SELECT status INTO v_status FROM public.fiscal_documents WHERE id = v_doc2;
  PERFORM pg_temp.eq('(6) nace pending_cae', v_status, 'pending_cae');
  PERFORM pg_temp.eq('(6) la orden apunta al nuevo',
    (SELECT fiscal_document_id::text FROM public.sales_orders WHERE id = v_so), v_doc2::text);
  PERFORM pg_temp.eq('(6) con el importe editado',
    (SELECT total::numeric(12,2)::text FROM public.fiscal_documents WHERE id = v_doc2), '250.00');
  RAISE NOTICE 'PASS (6): la venta rechazada se edita y se vuelve a facturar.';
END $$;
ROLLBACK TO SAVEPOINT b6;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b7;
DO $$
DECLARE v_doc uuid; r record; v_row text;
BEGIN
  v_doc := pg_temp.marked(41);
  v_row := pg_temp.row_of(v_doc);
  SELECT * INTO r FROM pg_temp.try(format(
    'SELECT public.rpc_fiscal_document_reject(%L::uuid, ''sin prueba'')', v_doc));
  PERFORM pg_temp.eq('(7) reject sobre un marcado (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0438');
  PERFORM pg_temp.eq('(7) fila intacta', pg_temp.row_of(v_doc), v_row);
  RAISE NOTICE 'PASS (7): el rechazo sin prueba de ausencia sigue negándose sobre un marcado.';
END $$;
ROLLBACK TO SAVEPOINT b7;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b8;
SELECT pg_temp.put('doc8', pg_temp.marked(51)) IS NOT NULL AS preparado;
-- El comprobante lo reclama el rol de la aplicación con sus claims puestos: es
-- el dueño de la cuenta y aun así no puede ejecutar la función.
SELECT set_config('gate.doc8', pg_temp.id('doc8')::text, true) IS NOT NULL AS guardado;
SET LOCAL ROLE authenticated;
DO $$
DECLARE v_state text;
BEGIN
  BEGIN
    PERFORM public.rpc_fiscal_document_reject_absent(current_setting('gate.doc8')::uuid, 51, 50, 'intento');
  EXCEPTION WHEN OTHERS THEN
    v_state := SQLSTATE;
  END;
  IF v_state IS DISTINCT FROM '42501' THEN
    RAISE EXCEPTION 'GATE RECHAZO (8) authenticated: esperaba [42501], obtuve [%]', COALESCE(v_state, '<sin error>');
  END IF;
END $$;
SET LOCAL ROLE anon;
DO $$
DECLARE v_state text;
BEGIN
  BEGIN
    PERFORM public.rpc_fiscal_document_reject_absent(current_setting('gate.doc8')::uuid, 51, 50, 'intento');
  EXCEPTION WHEN OTHERS THEN
    v_state := SQLSTATE;
  END;
  IF v_state IS DISTINCT FROM '42501' THEN
    RAISE EXCEPTION 'GATE RECHAZO (8) anon: esperaba [42501], obtuve [%]', COALESCE(v_state, '<sin error>');
  END IF;
END $$;
SET LOCAL ROLE service_role;
DO $$
DECLARE v_ok boolean;
BEGIN
  v_ok := public.rpc_fiscal_document_reject_absent(current_setting('gate.doc8')::uuid, 51, 50, 'rol del relay');
  IF v_ok IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'GATE RECHAZO (8) service_role: no cerró (%)', COALESCE(v_ok::text, '<null>');
  END IF;
END $$;
RESET ROLE;
DO $$
BEGIN
  PERFORM pg_temp.eq('(8) quedó cerrado por el rol del relay',
    (SELECT status FROM public.fiscal_documents WHERE id = pg_temp.id('doc8')), 'rejected');
  RAISE NOTICE 'PASS (8): authenticated y anon no pueden ejecutar; el rol del relay sí.';
END $$;
ROLLBACK TO SAVEPOINT b8;

ROLLBACK;
