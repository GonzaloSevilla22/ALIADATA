-- =============================================================================
-- GATE: test_receptor_condiciones_iva.sql
-- CHANGE: receptor-condiciones-iva-restantes, Entrega A (20261106000001) — CRÍTICO
--
-- Suma tres condiciones de IVA del cliente (Monotributista Social, Monotributo
-- Trabajador Independiente Promovido e IVA No Alcanzado). EJECUTA la vista
-- previa y la emisión de verdad (rpc_quick_sale, rpc_preview_sale_invoice,
-- rpc_emit_sale_invoice, rpc_emit_pending_cae).
--   (0) Estructura: función de la letra, permisos, CHECK de clients y suppliers.
--   (1) La letra de cada condición, de NULL y de un valor desconocido.
--   (2) Emisor RI: letra, bloqueos y fila en pending_cae por condición.
--   (2b) Bordes: llamada directa con la letra equivocada y CUIT faltante.
--   (2c) Condición desconocida: frena en el plan y en la emisión, sin numerar.
--   (3) Factura C a una condición nueva: documento por cantidad de dígitos.
--   (4) La Factura C de las cuatro condiciones de hoy y de NULL es idéntica
--       campo por campo a la del cuerpo anterior (la referencia se tomó
--       corriendo este bloque ANTES de 20261106000001).
--
-- Todo dentro de una transacción con ROLLBACK. Sin ramas de degradación. Para
-- medir en rojo, correr sin ON_ERROR_STOP: cada bloque tiene su SAVEPOINT.
-- Corre en CI: KPI_Validation.yml con scripts/ci/run_gate_strict.py.
-- CUIT y DNI sintéticos.
-- =============================================================================

BEGIN;

-- ── Helpers (molde: test_receptor_cuit_freno.sql) ────────────────────────────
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
    RAISE EXCEPTION 'GATE CONDICIONES-IVA %: esperaba [%], obtuve [%]', p_label, COALESCE(p_want, '<null>'), COALESCE(p_got, '<null>');
  END IF;
END $f$;

CREATE FUNCTION pg_temp.new_user(p_who text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_user uuid := gen_random_uuid(); v_account uuid;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  VALUES (v_user, 'authenticated', 'authenticated', 'gate-rci-' || p_who || '@test.local', now(), now(),
          jsonb_build_object('name', 'Gate RCI ' || p_who, 'phone', '', 'locality', '', 'province', ''));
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
  VALUES (pg_temp.id(p_who || '.user'), pg_temp.id(p_who || '.account'), '__gate_rci', 1, 121) RETURNING id INTO v_id;
  PERFORM pg_temp.put(p_who || '.product', v_id);
  PERFORM public.c21_apply_branch_stock_delta(pg_temp.id(p_who || '.account'), v_id, pg_temp.id(p_who || '.branch'), 1000);
END $f$;

CREATE FUNCTION pg_temp.client(p_k text, p_who text, p_tax text, p_cond text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE r uuid;
BEGIN
  INSERT INTO public.clients (user_id, account_id, name, legal_name, tax_id, iva_condition, fiscal_address)
  VALUES (pg_temp.id(p_who || '.user'), pg_temp.id(p_who || '.account'), '__rci_' || p_k, 'Razón Gate', p_tax, p_cond, 'Calle Gate 1')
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
  v := public.rpc_quick_sale('rci-' || gen_random_uuid(), CASE WHEN p_client IS NOT NULL THEN pg_temp.id(p_client) END, pg_temp.items(p_who),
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

-- Huella de lo que un rechazo no puede tocar.
CREATE FUNCTION pg_temp.marks(p_who text) RETURNS text LANGUAGE sql AS $f$
  SELECT (SELECT count(*) FROM public.fiscal_documents WHERE account_id = pg_temp.id(p_who || '.account'))::text || '/' ||
         (SELECT COALESCE(sum(last_number), 0) FROM public.document_sequences WHERE point_of_sale_id = pg_temp.id(p_who || '.pv'))::text || '/' ||
         (SELECT count(*) FROM public.sales_orders WHERE account_id = pg_temp.id(p_who || '.account') AND fiscal_document_id IS NOT NULL)::text;
$f$;

-- Llamada directa a rpc_emit_pending_cae con el desglose de 121 al 21 %.
CREATE FUNCTION pg_temp.direct(p_type text, p_client text, p_doc_tipo int, p_doc_nro text) RETURNS text
LANGUAGE sql AS $f$
  SELECT format('SELECT public.rpc_emit_pending_cae(p_comprobante_type => %L, p_total => 121, p_client_id => %L, '
           'p_receptor_doc_tipo => %L, p_receptor_doc_nro => %L, p_neto => 100, p_iva_amount => 21, p_iva_alicuota_id => 5, '
           'p_iva_breakdown => %L::jsonb, p_receptor_address => ''Calle Gate 1'')',
           p_type, pg_temp.id(p_client), p_doc_tipo, p_doc_nro,
           jsonb_build_object(
             'alicuotas', jsonb_build_array(jsonb_build_object('id', 5, 'rate', '21', 'base', '100.00', 'amount', '21.00')),
             'lineas', jsonb_build_array(jsonb_build_object('item_id', gen_random_uuid(), 'rate', '21', 'net', '100.00', 'iva', '21.00')))::text);
$f$;

-- La llamada se rechaza con el código y el literal dados, sin comprobante ni número.
CREATE FUNCTION pg_temp.rejected(p_label text, p_who text, p_sql text, p_state text, p_literal text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE r record; v_marks text := pg_temp.marks(p_who);
BEGIN
  PERFORM pg_temp.claims(p_who, p_who);
  SELECT * INTO r FROM pg_temp.try(p_sql);
  PERFORM pg_temp.eq(p_label || ' sqlstate (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, p_state);
  PERFORM pg_temp.eq(p_label || ' literal', split_part(r.o_msg, ':', 1), p_literal);
  PERFORM pg_temp.eq(p_label || ' sin comprobante ni número', pg_temp.marks(p_who), v_marks);
END $f$;

CREATE FUNCTION pg_temp.preview(p_who text, p_order uuid) RETURNS jsonb LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.claims(p_who, p_who);
  RETURN public.rpc_preview_sale_invoice(p_order);
END $f$;

CREATE FUNCTION pg_temp.codes(p_preview jsonb) RETURNS text LANGUAGE sql AS $f$
  SELECT COALESCE((SELECT string_agg(b->>'code', ',' ORDER BY b->>'code') FROM jsonb_array_elements(p_preview->'blockers') b), '');
$f$;

-- La fila de un comprobante, sin lo que cambia entre corridas.
CREATE FUNCTION pg_temp.row_of(p_doc uuid) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT to_jsonb(fd) - ARRAY['id', 'account_id', 'fiscal_profile_id', 'point_of_sale_id', 'client_id', 'number', 'created_at', 'updated_at']
  FROM public.fiscal_documents fd WHERE fd.id = p_doc;
$f$;

-- ── Fixtures ─────────────────────────────────────────────────────────────────
DO $$
BEGIN
  PERFORM pg_temp.account('ri', 'responsable_inscripto', '30000000007', 921);
  PERFORM pg_temp.account('m', 'monotributista', '20333333336', 922);
  RAISE NOTICE 'PASS (setup): un emisor Responsable Inscripto y uno monotributista.';
END $$;

-- ═══════════════════════════════════════════════════════════════════════════
SAVEPOINT b0;
DO $$
DECLARE v_fn oid := to_regprocedure('public._fiscal_receptor_letter(text)'); v_name text; r record;
        v_want CONSTANT text := 'consumidor_final,exento,monotributista,monotributista_social,no_alcanzado,responsable_inscripto,trabajador_independiente_promovido';
        v_old  CONSTANT text := 'consumidor_final,exento,monotributista,responsable_inscripto';
BEGIN
  PERFORM pg_temp.eq('(0) existe _fiscal_receptor_letter', (v_fn IS NOT NULL)::text, 'true');
  PERFORM pg_temp.eq('(0) IMMUTABLE', (SELECT provolatile::text FROM pg_proc WHERE oid = v_fn), 'i');
  PERFORM pg_temp.eq('(0) función interna sin EXECUTE (anon/authenticated)',
    format('%s/%s', has_function_privilege('anon', v_fn, 'EXECUTE'), has_function_privilege('authenticated', v_fn, 'EXECUTE')), 'f/f');
  FOREACH v_name IN ARRAY ARRAY['_fiscal_receptor_letter', '_fiscal_sale_invoice_plan', 'rpc_emit_pending_cae', 'rpc_emit_sale_invoice'] LOOP
    PERFORM pg_temp.eq('(0) una sola ' || v_name,
      (SELECT count(*)::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = v_name), '1');
    PERFORM pg_temp.eq('(0) ' || v_name || ' con el change en su COMMENT',
      (SELECT (obj_description(oid, 'pg_proc') ~ 'receptor-condiciones-iva-restantes')::text FROM pg_proc
       WHERE pronamespace = 'public'::regnamespace AND proname = v_name), 'true');
  END LOOP;
  -- El dominio del cliente y el del proveedor son el mismo; el del emisor no cambia.
  FOR r IN SELECT * FROM (VALUES
    ('clients', 'clients_iva_condition_check', v_want, true),
    ('suppliers', 'suppliers_iva_condition_check', v_want, false),
    ('fiscal_profiles', 'fiscal_profiles_iva_condition_check', v_old, true)) AS t(tbl, con, vals, validated)
  LOOP
    PERFORM pg_temp.eq('(0) dominio de ' || r.tbl,
      (SELECT string_agg(m[1], ',' ORDER BY m[1]) FROM pg_constraint c,
              regexp_matches(pg_get_constraintdef(c.oid), '''([a-z_]+)''::text', 'g') AS m
       WHERE c.conname = r.con AND c.conrelid = ('public.' || r.tbl)::regclass), r.vals);
    PERFORM pg_temp.eq('(0) ' || r.tbl || ' conserva su estado de validación',
      (SELECT convalidated::text FROM pg_constraint WHERE conname = r.con AND conrelid = ('public.' || r.tbl)::regclass), r.validated::text);
  END LOOP;
  RAISE NOTICE 'PASS (0): función de la letra interna, una definición por función y dominios de las tres tablas.';
END $$;
ROLLBACK TO SAVEPOINT b0;

SAVEPOINT b0b;
DO $$
DECLARE v_cond text; r record;
BEGIN
  FOREACH v_cond IN ARRAY ARRAY['monotributista_social', 'trabajador_independiente_promovido', 'no_alcanzado'] LOOP
    PERFORM pg_temp.client('ri.dom.' || v_cond, 'ri', '20123456786', v_cond);
    INSERT INTO public.suppliers (account_id, name, iva_condition) VALUES (pg_temp.id('ri.account'), '__rci_prov', v_cond);
  END LOOP;
  FOR r IN SELECT * FROM pg_temp.try(format('INSERT INTO public.clients (user_id, account_id, name, iva_condition) VALUES (%L, %L, ''__rci_x'', ''inscripto_raro'')',
             pg_temp.id('ri.user'), pg_temp.id('ri.account'))) LOOP
    PERFORM pg_temp.eq('(0) clients rechaza un valor inventado', r.o_state, '23514');
  END LOOP;
  FOR r IN SELECT * FROM pg_temp.try(format('INSERT INTO public.suppliers (account_id, name, iva_condition) VALUES (%L, ''__rci_x'', ''inscripto_raro'')',
             pg_temp.id('ri.account'))) LOOP
    PERFORM pg_temp.eq('(0) suppliers rechaza un valor inventado', r.o_state, '23514');
  END LOOP;
  FOR r IN SELECT * FROM pg_temp.try(format('UPDATE public.fiscal_profiles SET iva_condition = ''monotributista_social'' WHERE id = %L', pg_temp.id('m.profile'))) LOOP
    PERFORM pg_temp.eq('(0) el emisor no admite las condiciones del cliente', r.o_state, '23514');
  END LOOP;
  RAISE NOTICE 'PASS (0b): las tres condiciones nuevas se guardan en clientes y proveedores; lo inventado no.';
END $$;
ROLLBACK TO SAVEPOINT b0b;

-- ═══════════════════════════════════════════════════════════════════════════
-- (1) La regla de la letra.
SAVEPOINT b1;
DO $$
DECLARE r record; v_got text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('responsable_inscripto', 'A'), ('monotributista', 'A'), ('monotributista_social', 'A'),
    ('trabajador_independiente_promovido', 'A'), ('exento', 'B'), ('no_alcanzado', 'B'),
    ('consumidor_final', 'B'), (NULL, 'B'), ('', NULL), ('inventada', NULL), ('Monotributista', NULL)) AS t(cond, letter)
  LOOP
    EXECUTE 'SELECT public._fiscal_receptor_letter($1)' INTO v_got USING r.cond;
    PERFORM pg_temp.eq('(1) letra de ' || COALESCE(r.cond, '<null>'), v_got, r.letter);
  END LOOP;
  RAISE NOTICE 'PASS (1): A para RI y las tres variantes de monotributo; B para exento, no alcanzado, consumidor final y sin condición; nada para lo desconocido.';
END $$;
ROLLBACK TO SAVEPOINT b1;

-- ═══════════════════════════════════════════════════════════════════════════
-- (2) Emisor RI: letra, bloqueos y fila en pending_cae por condición.
SAVEPOINT b2;
DO $$
DECLARE r record; v_order uuid; v jsonb; v_doc uuid; v_client text; o record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('responsable_inscripto', 'A'), ('monotributista', 'A'), ('monotributista_social', 'A'),
    ('trabajador_independiente_promovido', 'A'), ('exento', 'B'), ('no_alcanzado', 'B'),
    ('consumidor_final', 'B'), (NULL, 'B')) AS t(cond, letter)
  LOOP
    v_client := 'ri.' || COALESCE(r.cond, 'sin');
    -- Sin condición y con CUIT se frena por client_condition_missing: el NULL va sin documento.
    PERFORM pg_temp.client(v_client, 'ri', CASE WHEN r.cond IS NULL THEN NULL ELSE '20-12345678-6' END, r.cond);
    v_order := pg_temp.sale('ri', v_client);
    v := pg_temp.preview('ri', v_order);
    PERFORM pg_temp.eq('(2) letra ' || v_client, v->>'letter', r.letter);
    PERFORM pg_temp.eq('(2) bloqueos ' || v_client, pg_temp.codes(v), '');
    SELECT * INTO o FROM pg_temp.run_as('ri', 'ri', format('SELECT public.rpc_emit_sale_invoice(%L)', v_order));
    PERFORM pg_temp.eq('(2) emite como usuario de la aplicación ' || v_client || ' (' || COALESCE(o.o_msg, '-') || ')', o.o_state, NULL);
    SELECT fiscal_document_id INTO v_doc FROM public.sales_orders WHERE id = v_order;
    PERFORM pg_temp.eq('(2) fila ' || v_client,
      (SELECT concat_ws('|', comprobante_type, status, COALESCE(receptor_doc_tipo::text, '-'), COALESCE(receptor_doc_nro, '-'),
                        COALESCE(receptor_iva_condition, '-'), neto::text, iva_amount::text)
       FROM public.fiscal_documents WHERE id = v_doc),
      concat_ws('|', 'factura_' || lower(r.letter), 'pending_cae',
                CASE WHEN r.cond IS NULL THEN '99' ELSE '80' END, CASE WHEN r.cond IS NULL THEN '0' ELSE '20123456786' END,
                COALESCE(r.cond, '-'), '100.00', '21.00'));
  END LOOP;

  -- Sin cliente: Factura B a consumidor final, como siempre.
  v_order := pg_temp.sale('ri', NULL);
  v := pg_temp.preview('ri', v_order);
  PERFORM pg_temp.eq('(2) sin cliente', concat_ws('|', v->>'letter', pg_temp.codes(v)), 'B|');
  RAISE NOTICE 'PASS (2): A a RI y las tres variantes de monotributo, B al resto, con CUIT y condición congelados.';
END $$;
ROLLBACK TO SAVEPOINT b2;

-- (2b) Bordes: CUIT faltante y llamada directa con la letra equivocada.
SAVEPOINT b2b;
DO $$
DECLARE v_cond text; v_tax text; v_order uuid; v jsonb; v_client text; v_n int := 0;
BEGIN
  FOREACH v_cond IN ARRAY ARRAY['responsable_inscripto', 'monotributista', 'monotributista_social',
                                'trabajador_independiente_promovido', 'exento', 'no_alcanzado'] LOOP
    FOREACH v_tax IN ARRAY ARRAY['', '12345678'] LOOP
      v_n := v_n + 1;
      v_client := 'ri.nocuit' || v_n;
      PERFORM pg_temp.client(v_client, 'ri', NULLIF(v_tax, ''), v_cond);
      v := pg_temp.preview('ri', pg_temp.sale('ri', v_client));
      PERFORM pg_temp.eq('(2b) CUIT faltante ' || v_cond || ' [' || v_tax || ']', pg_temp.codes(v), 'client_cuit_missing');
    END LOOP;
  END LOOP;
  PERFORM pg_temp.client('ri.cf', 'ri', NULL, 'consumidor_final');
  PERFORM pg_temp.eq('(2b) consumidor final sin documento no exige CUIT',
    pg_temp.codes(pg_temp.preview('ri', pg_temp.sale('ri', 'ri.cf'))), '');

  -- Llamada directa: B a quien le corresponde A, y A a quien le corresponde B.
  FOREACH v_cond IN ARRAY ARRAY['responsable_inscripto', 'monotributista', 'monotributista_social', 'trabajador_independiente_promovido'] LOOP
    PERFORM pg_temp.client('ri.a.' || v_cond, 'ri', '20123456786', v_cond);
    PERFORM pg_temp.rejected('(2b) B directa a ' || v_cond, 'ri',
      pg_temp.direct('factura_b', 'ri.a.' || v_cond, 80, '20123456786'), 'P0422', 'receptor_invalid_for_type');
    PERFORM pg_temp.client('ri.dni.' || v_cond, 'ri', '12345678', v_cond);
    PERFORM pg_temp.rejected('(2b) A directa sin CUIT a ' || v_cond, 'ri',
      pg_temp.direct('factura_a', 'ri.dni.' || v_cond, 96, '12345678'), 'P0422', 'receptor_invalid_for_type');
  END LOOP;
  FOREACH v_cond IN ARRAY ARRAY['exento', 'no_alcanzado', 'consumidor_final'] LOOP
    PERFORM pg_temp.client('ri.b.' || v_cond, 'ri', '20123456786', v_cond);
    PERFORM pg_temp.rejected('(2b) A directa a ' || v_cond, 'ri',
      pg_temp.direct('factura_a', 'ri.b.' || v_cond, 80, '20123456786'), 'P0422', 'receptor_invalid_for_type');
  END LOOP;

  -- Las letras correctas pasan por la llamada directa.
  FOREACH v_cond IN ARRAY ARRAY['monotributista_social', 'trabajador_independiente_promovido'] LOOP
    PERFORM pg_temp.claims('ri', 'ri');
    EXECUTE pg_temp.direct('factura_a', 'ri.a.' || v_cond, 80, '20123456786');
  END LOOP;
  PERFORM pg_temp.claims('ri', 'ri');
  EXECUTE pg_temp.direct('factura_b', 'ri.b.no_alcanzado', 80, '20123456786');
  RAISE NOTICE 'PASS (2b): CUIT faltante bloquea; la llamada directa con la letra equivocada se rechaza sin numerar.';
END $$;
ROLLBACK TO SAVEPOINT b2b;

-- (2c) Una condición que el sistema no conoce frena. Sólo se puede sembrar sin el CHECK.
SAVEPOINT b2c;
DO $$
DECLARE v_order uuid; v_order2 uuid; v jsonb; r record; v_marks text;
BEGIN
  ALTER TABLE public.clients DROP CONSTRAINT clients_iva_condition_check;
  PERFORM pg_temp.client('ri.x', 'ri', '20123456786', 'inventada');
  PERFORM pg_temp.client('ri.x0', 'ri', NULL, 'inventada');
  v_order := pg_temp.sale('ri', 'ri.x');
  v := pg_temp.preview('ri', v_order);
  PERFORM pg_temp.eq('(2c) bloqueo de condición desconocida', pg_temp.codes(v), 'client_condition_unsupported');
  PERFORM pg_temp.eq('(2c) no propone letra ni tipo', COALESCE(v->>'letter', '-') || '|' || COALESCE(v->>'comprobante_type', '-'), '-|-');
  v_order2 := pg_temp.sale('ri', 'ri.x0');
  PERFORM pg_temp.eq('(2c) sin CUIT se informan los dos',
    pg_temp.codes(pg_temp.preview('ri', v_order2)), 'client_condition_unsupported,client_cuit_missing');

  v_marks := pg_temp.marks('ri');
  PERFORM pg_temp.claims('ri', 'ri');
  SELECT * INTO r FROM pg_temp.try(format('SELECT public.rpc_emit_sale_invoice(%L)', v_order));
  PERFORM pg_temp.eq('(2c) «Facturar» se rechaza (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0422');
  PERFORM pg_temp.eq('(2c) con el código del bloqueo',
    (SELECT string_agg(e->>'code', ',') FROM jsonb_array_elements(r.o_detail::jsonb) e), 'client_condition_unsupported');
  PERFORM pg_temp.eq('(2c) sin comprobante ni número', pg_temp.marks('ri'), v_marks);
  PERFORM pg_temp.rejected('(2c) A directa', 'ri', pg_temp.direct('factura_a', 'ri.x', 80, '20123456786'), 'P0422', 'receptor_invalid_for_type');
  PERFORM pg_temp.rejected('(2c) B directa', 'ri', pg_temp.direct('factura_b', 'ri.x', 80, '20123456786'), 'P0422', 'receptor_invalid_for_type');
  RAISE NOTICE 'PASS (2c): una condición desconocida no recibe letra y no emite ni A ni B.';
END $$;
ROLLBACK TO SAVEPOINT b2c;

-- ═══════════════════════════════════════════════════════════════════════════
-- (3) Factura C a una condición nueva: el documento sale de sus dígitos.
SAVEPOINT b3;
DO $$
DECLARE v_cond text; r record; v_doc uuid; v_n int := 0; v_client text;
BEGIN
  FOREACH v_cond IN ARRAY ARRAY['monotributista_social', 'trabajador_independiente_promovido', 'no_alcanzado'] LOOP
    FOR r IN SELECT * FROM (VALUES
      ('20-12345678-6', '80|20123456786'), ('20123456786', '80|20123456786'), ('20.123.456 786', '80|20123456786'),
      ('12345678', '96|12345678'), ('12.345.678', '96|12345678'), ('1234567', '96|1234567'),
      (NULL, '-|-'), ('', '-|-'), ('123', '-|-'), ('AB12345678', '-|-')) AS t(tax, want)
    LOOP
      v_n := v_n + 1;
      v_client := 'm.n' || v_n;
      PERFORM pg_temp.client(v_client, 'm', r.tax, v_cond);
      v_doc := pg_temp.emit('m', v_client);
      PERFORM pg_temp.eq('(3) ' || v_cond || ' [' || COALESCE(r.tax, '<null>') || ']',
        (SELECT concat_ws('|', COALESCE(receptor_doc_tipo::text, '-'), COALESCE(receptor_doc_nro, '-'))
         FROM public.fiscal_documents WHERE id = v_doc), r.want);
      PERFORM pg_temp.eq('(3) Factura C con la condición congelada',
        (SELECT concat_ws('|', comprobante_type, receptor_iva_condition) FROM public.fiscal_documents WHERE id = v_doc),
        'factura_c|' || v_cond);
    END LOOP;
  END LOOP;
  RAISE NOTICE 'PASS (3): 11 dígitos → DocTipo 80, 7 u 8 → 96, el resto sin documento.';
END $$;
ROLLBACK TO SAVEPOINT b3;

-- ═══════════════════════════════════════════════════════════════════════════
-- (4) No regresión: la Factura C de hoy, idéntica campo por campo.
SAVEPOINT b4;
DO $$
DECLARE r record; v_doc uuid; v_n int := 0; v_client text; v_want jsonb;
        v_template CONSTANT jsonb := '{"cae": null, "neto": null, "total": 121.00, "status": "pending_cae", "ambiente": "homologacion", "attempts": 0, "iva_amount": null, "last_error": null, "cae_due_date": null, "iva_breakdown": null, "punto_de_venta": 922, "emisor_snapshot": null, "iva_alicuota_id": null, "next_attempt_at": null, "comprobante_type": "factura_c", "receptor_address": null, "receptor_doc_nro": null, "arca_observado_at": null, "fecha_comprobante": null, "receptor_doc_tipo": null, "arca_observaciones": null, "arca_rechazos": null, "receptor_legal_name": null, "arca_requested_number": null, "cae_submit_started_at": null, "receptor_iva_condition": null, "subscription_payment_id": null, "cae_submit_unconfirmed_at": null}';
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('responsable_inscripto', '20-12345678-6', 80, '20-12345678-6'),
    ('responsable_inscripto', '12345678', 80, '12345678'),
    ('responsable_inscripto', '123', 80, '123'),
    ('responsable_inscripto', '', 80, ''),
    ('responsable_inscripto', NULL, NULL::int, NULL),
    ('monotributista', '20-12345678-6', 96, '20-12345678-6'),
    ('monotributista', '12345678', 96, '12345678'),
    ('monotributista', NULL, NULL, NULL),
    ('exento', '30-71234567-1', 96, '30-71234567-1'),
    ('exento', '12.345.678', 96, '12.345.678'),
    ('exento', NULL, NULL, NULL),
    ('consumidor_final', '20-12345678-6', NULL, NULL),
    ('consumidor_final', '12345678', NULL, NULL),
    ('consumidor_final', NULL, NULL, NULL),
    (NULL, '20-12345678-6', NULL, NULL),
    (NULL, '12345678', NULL, NULL),
    (NULL, NULL, NULL, NULL)) AS t(cond, tax, doc_tipo, doc_nro)
  LOOP
    v_n := v_n + 1;
    v_client := 'm.h' || v_n;
    PERFORM pg_temp.client(v_client, 'm', r.tax, r.cond);
    v_doc := pg_temp.emit('m', v_client);
    v_want := v_template || jsonb_build_object('receptor_doc_tipo', r.doc_tipo, 'receptor_doc_nro', r.doc_nro,
                'receptor_iva_condition', r.cond, 'receptor_legal_name', 'Razón Gate');
    PERFORM pg_temp.eq('(4) ' || COALESCE(r.cond, '<sin condición>') || ' [' || COALESCE(r.tax, '<null>') || ']',
      pg_temp.row_of(v_doc)::text, v_want::text);
    PERFORM pg_temp.eq('(4) conserva el cliente',
      (SELECT client_id::text FROM public.fiscal_documents WHERE id = v_doc), pg_temp.id(v_client)::text);
  END LOOP;

  v_doc := pg_temp.emit('m', NULL);
  PERFORM pg_temp.eq('(4) sin cliente', pg_temp.row_of(v_doc)::text, v_template::text);
  RAISE NOTICE 'PASS (4): la Factura C de las cuatro condiciones de hoy, sin condición y sin cliente es la de siempre.';
END $$;
ROLLBACK TO SAVEPOINT b4;

ROLLBACK;
