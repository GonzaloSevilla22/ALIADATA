-- =============================================================================
-- GATE: test_fiscal_documento_ambiente.sql
-- CHANGE: factura-a-b-responsable-inscripto, entrega 11.0 (20261099000001) — CRÍTICO
--
-- Cada comprobante guarda el ambiente (homologación o producción) en el que se
-- emitió y el relay envía y reconcilia en ESE ambiente (design D19). EJECUTA las
-- funciones; no alcanza con que existan.
--   (0) Estructura: columna, CHECK, disparadores, una sola versión, permisos.
--   (1) Sello al emitir (venta, suscripción, INSERT directo).
--   (2) El hueco de la Factura C, en los dos sentidos, con y sin marca de envío.
--   (3) La autorización congela el ambiente del comprobante, no el del perfil.
--   (4) Factura B de un Responsable Inscripto: conserva homologación; la
--       siguiente nace en el ambiente nuevo (producción abierta, 20261103000001).
--   (5) Inmutabilidad.
--   (6) CHECK: ni un pendiente sin ambiente ni un valor inválido.
--   (7) D20: domicilio y documento del receptor por la llamada directa.
--   (8) D21: la confirmación de la modalidad la fecha el servidor.
--   (9) D22: la factura de un pago de suscripción exige administrador de plataforma.
--
-- Todo dentro de una transacción con ROLLBACK: no deja fixtures. Sin ramas de
-- degradación. Para medir en rojo, correr sin ON_ERROR_STOP: cada bloque tiene
-- su SAVEPOINT. Corre en CI: KPI_Validation.yml con scripts/ci/run_gate_strict.py.
-- =============================================================================

BEGIN;

-- ── Helpers (molde: test_factura_ab_responsable_inscripto.sql) ───────────────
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

CREATE FUNCTION pg_temp.user_account(p_who text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_user uuid := gen_random_uuid(); v_account uuid;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  VALUES (v_user, 'authenticated', 'authenticated', 'gate-amb-' || p_who || '@test.local', now(), now(),
          jsonb_build_object('name', 'Gate AMB ' || p_who, 'phone', '', 'locality', '', 'province', ''));
  SELECT account_id INTO v_account FROM public.account_members WHERE user_id = v_user ORDER BY created_at LIMIT 1;
  PERFORM pg_temp.put(p_who || '.user', v_user);
  PERFORM pg_temp.put(p_who || '.account', v_account);
END $f$;

CREATE FUNCTION pg_temp.account(p_who text, p_cond text, p_amb text, p_cuit text) RETURNS void
LANGUAGE plpgsql AS $f$
DECLARE v_branch uuid; v_profile uuid; v_pv uuid;
BEGIN
  PERFORM pg_temp.user_account(p_who);
  SELECT id INTO v_branch FROM public.branches WHERE account_id = pg_temp.id(p_who || '.account') ORDER BY created_at LIMIT 1;
  INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente, factura_a_modalidad)
  VALUES (pg_temp.id(p_who || '.account'), p_cuit, p_cond, p_amb, 'sin_leyenda') RETURNING id INTO v_profile;
  INSERT INTO public.points_of_sale (account_id, fiscal_profile_id, numero)
  VALUES (pg_temp.id(p_who || '.account'), v_profile, 1) RETURNING id INTO v_pv;
  PERFORM pg_temp.put(p_who || '.branch', v_branch);
  PERFORM pg_temp.put(p_who || '.profile', v_profile);
  PERFORM pg_temp.put(p_who || '.pv', v_pv);
END $f$;

-- El perfil cambia de ambiente DESPUÉS de emitir: el corazón del hueco.
CREATE FUNCTION pg_temp.switch(p_who text, p_amb text) RETURNS void LANGUAGE sql AS $f$
  UPDATE public.fiscal_profiles SET ambiente = p_amb WHERE id = pg_temp.id(p_who || '.profile');
$f$;

CREATE FUNCTION pg_temp.client(p_k text, p_who text, p_tax text, p_cond text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE r uuid;
BEGIN
  INSERT INTO public.clients (user_id, account_id, name, legal_name, tax_id, iva_condition)
  VALUES (pg_temp.id(p_who || '.user'), pg_temp.id(p_who || '.account'), 'Cliente ' || p_k, 'Cliente ' || p_k || ' SA',
          p_tax, p_cond)
  RETURNING id INTO r;
  RETURN pg_temp.put(p_k, r);
END $f$;

CREATE FUNCTION pg_temp.eq(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'GATE AMBIENTE %: esperaba [%], obtuve [%]', p_label, COALESCE(p_want, '<null>'), COALESCE(p_got, '<null>');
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

CREATE FUNCTION pg_temp.docs(p_who text) RETURNS text LANGUAGE sql AS $f$
  SELECT format('%s/%s',
    (SELECT count(*) FROM public.fiscal_documents WHERE account_id = pg_temp.id(p_who || '.account')),
    (SELECT COALESCE(sum(last_number), 0) FROM public.document_sequences
      WHERE point_of_sale_id = pg_temp.id(p_who || '.pv')));
$f$;

-- Rechazo con sqlstate y token, sin comprobante ni número reservado.
CREATE FUNCTION pg_temp.rejects(p_label text, p_who text, p_sql text, p_state text, p_token text) RETURNS void
LANGUAGE plpgsql AS $f$
DECLARE r record; v_before text;
BEGIN
  PERFORM pg_temp.login(p_who);
  v_before := pg_temp.docs(p_who);
  SELECT * INTO r FROM pg_temp.try(p_sql);
  PERFORM pg_temp.eq(p_label || ' sqlstate (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, p_state);
  IF position(p_token in r.o_msg) = 0 THEN
    RAISE EXCEPTION 'GATE AMBIENTE %: el mensaje no nombra %: %', p_label, p_token, r.o_msg;
  END IF;
  PERFORM pg_temp.eq(p_label || ' sin rastro', pg_temp.docs(p_who), v_before);
END $f$;

-- Factura C por la RPC de usuario; devuelve el id.
CREATE FUNCTION pg_temp.emit_c(p_who text) RETURNS uuid LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.login(p_who);
  RETURN (public.rpc_emit_pending_cae('factura_c', 100)->>'fiscal_document_id')::uuid;
END $f$;

-- Llamada directa de un RI: 121,00 = 100 + 21 al 21 %.
CREATE FUNCTION pg_temp.direct(p_type text, p_client text, p_doc_tipo int, p_doc_nro text, p_address text)
RETURNS text LANGUAGE sql AS $f$
  SELECT format('SELECT public.rpc_emit_pending_cae(p_comprobante_type => %L, p_total => 121, p_client_id => %L, '
                'p_receptor_doc_tipo => %L, p_receptor_doc_nro => %L, p_neto => 100, p_iva_amount => 21, '
                'p_iva_alicuota_id => 5, p_iva_breakdown => %L, p_receptor_address => %L)',
    p_type, CASE WHEN p_client IS NOT NULL THEN pg_temp.id(p_client) END, p_doc_tipo, p_doc_nro,
    jsonb_build_object(
      'alicuotas', jsonb_build_array(jsonb_build_object('id', 5, 'rate', '21', 'base', '100.00', 'amount', '21.00')),
      'lineas', jsonb_build_array(jsonb_build_object('item_id', gen_random_uuid(), 'rate', '21', 'net', '100.00', 'iva', '21.00'))),
    p_address);
$f$;

CREATE FUNCTION pg_temp.run(p_who text, p_sql text) RETURNS public.fiscal_documents LANGUAGE plpgsql AS $f$
DECLARE v jsonb; r public.fiscal_documents;
BEGIN
  PERFORM pg_temp.login(p_who);
  EXECUTE p_sql INTO v;
  SELECT * INTO r FROM public.fiscal_documents WHERE id = (v->>'fiscal_document_id')::uuid;
  IF r.id IS NULL THEN RAISE EXCEPTION 'emisión sin comprobante: %', v; END IF;
  RETURN r;
END $f$;

CREATE FUNCTION pg_temp.amb(p_doc uuid) RETURNS text LANGUAGE sql AS $f$
  SELECT to_jsonb(fd)->>'ambiente' FROM public.fiscal_documents fd WHERE fd.id = p_doc;
$f$;

-- ── Fixtures ─────────────────────────────────────────────────────────────────
DO $$
BEGIN
  PERFORM pg_temp.account('mh', 'monotributista',        'homologacion', '20333333336');
  PERFORM pg_temp.account('mp', 'monotributista',        'produccion',   '20111111112');
  PERFORM pg_temp.account('h',  'responsable_inscripto', 'homologacion', '30000000007');
  PERFORM pg_temp.account('p',  'responsable_inscripto', 'produccion',   '30712345671');
  PERFORM pg_temp.client('h.ri',     'h', '30-44444444-7', 'responsable_inscripto');
  PERFORM pg_temp.client('h.mono',   'h', '20555555552',   'monotributista');
  PERFORM pg_temp.client('h.dni',    'h', '30.123.456',    'consumidor_final');
  PERFORM pg_temp.client('h.sin',    'h', NULL,            'consumidor_final');
  PERFORM pg_temp.client('mp.ri',    'mp', '30444444447',  'responsable_inscripto');
  RAISE NOTICE 'PASS (setup): cuentas monotributistas y RI en los dos ambientes.';
END $$;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b0;
DO $$
DECLARE r record; v_n int; v_oid oid;
BEGIN
  PERFORM pg_temp.eq('(0) columna',
    (SELECT data_type || '/' || is_nullable || '/' || COALESCE(column_default, '-')
       FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'fiscal_documents' AND column_name = 'ambiente'),
    'text/YES/-');
  FOR r IN SELECT unnest(ARRAY['fiscal_documents_ambiente_check', 'fiscal_documents_pending_ambiente_check']) AS con LOOP
    PERFORM pg_temp.eq('(0) CHECK ' || r.con,
      (SELECT convalidated::text FROM pg_constraint
        WHERE conrelid = 'public.fiscal_documents'::regclass AND conname = r.con AND contype = 'c'), 'true');
  END LOOP;
  FOR r IN SELECT * FROM (VALUES
    ('fiscal_documents', 'trg_fiscal_document_ambiente_sello',      'fn_fiscal_document_ambiente'),
    ('fiscal_documents', 'trg_fiscal_document_ambiente_inmutable',  'fn_fiscal_document_ambiente'),
    ('fiscal_profiles',  'trg_fiscal_profile_factura_a_confirmada', 'fn_fiscal_profile_factura_a_confirmada')
  ) AS t(tbl, trg, fn)
  LOOP
    PERFORM pg_temp.eq('(0) disparador ' || r.trg,
      (SELECT p.proname || '/' || t.tgenabled::text FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
        WHERE t.tgrelid = ('public.' || r.tbl)::regclass AND t.tgname = r.trg), r.fn || '/O');
    v_oid := (SELECT oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn);
    PERFORM pg_temp.eq('(0) ' || r.fn || ' sin EXECUTE de aplicación',
      format('%s/%s', has_function_privilege('anon', v_oid, 'EXECUTE'),
                      has_function_privilege('authenticated', v_oid, 'EXECUTE')), 'f/f');
    PERFORM pg_temp.eq('(0) ' || r.fn || ' sin EXECUTE de PUBLIC',
      (SELECT count(*)::text FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
        WHERE p.oid = v_oid AND a.grantee = 0), '0');
  END LOOP;

  FOR r IN SELECT * FROM (VALUES
    ('rpc_fiscal_document_claim_pending', false),
    ('rpc_fiscal_document_authorize',     false),
    ('rpc_emit_pending_cae',              true),
    ('rpc_emit_subscription_payment_cae', true)
  ) AS t(fn, auth)
  LOOP
    SELECT count(*), min(oid) INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    PERFORM pg_temp.eq('(0) una sola ' || r.fn, v_n::text, '1');
    PERFORM pg_temp.eq('(0) permisos ' || r.fn,
      format('%s/%s/%s/%s',
        has_function_privilege('anon', v_oid, 'EXECUTE'),
        has_function_privilege('authenticated', v_oid, 'EXECUTE'),
        has_function_privilege('service_role', v_oid, 'EXECUTE'),
        (SELECT count(*) FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
          WHERE p.oid = v_oid AND a.grantee = 0)),
      format('f/%s/t/0', left(r.auth::text, 1)));
    PERFORM pg_temp.eq('(0) DEFINER ' || r.fn, (SELECT prosecdef::text FROM pg_proc WHERE oid = v_oid), 'true');
    PERFORM pg_temp.eq('(0) COMMENT ' || r.fn, (obj_description(v_oid, 'pg_proc') IS NOT NULL)::text, 'true');
  END LOOP;

  FOR r IN SELECT role, priv FROM unnest(ARRAY['anon', 'authenticated']) role, unnest(ARRAY['INSERT', 'UPDATE', 'DELETE']) priv LOOP
    PERFORM pg_temp.eq(format('(0) %s sin %s en fiscal_documents', r.role, r.priv),
      has_table_privilege(r.role, 'public.fiscal_documents', r.priv)::text, 'false');
    IF r.priv <> 'DELETE' THEN
      PERFORM pg_temp.eq(format('(0) %s sin %s de columna', r.role, r.priv),
        has_any_column_privilege(r.role, 'public.fiscal_documents', r.priv)::text, 'false');
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS (0): columna, CHECK, disparadores, una sola versión de cada función y permisos.';
END $$;
ROLLBACK TO SAVEPOINT b0;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b1;
DO $$
DECLARE d public.fiscal_documents; v_receipt uuid; v_res jsonb; r record;
BEGIN
  -- Venta: el sello es el ambiente del perfil en el momento de emitir.
  PERFORM pg_temp.eq('(1) emitida en produccion', pg_temp.amb(pg_temp.emit_c('mp')), 'produccion');
  PERFORM pg_temp.eq('(1) emitida en homologacion', pg_temp.amb(pg_temp.emit_c('mh')), 'homologacion');

  -- Suscripción: perfil del admin de plataforma, en los dos ambientes.
  -- El rol de plataforma sólo se cambia desde el panel (disparador): se salta acá.
  SET LOCAL session_replication_role = replica;
  UPDATE public.profiles SET role = 'user' WHERE role = 'admin';
  UPDATE public.profiles SET role = 'admin' WHERE id = pg_temp.id('mh.user');
  SET LOCAL session_replication_role = origin;
  PERFORM pg_temp.login('mh');
  FOR r IN SELECT unnest(ARRAY['homologacion', 'produccion']) AS amb LOOP
    PERFORM pg_temp.switch('mh', r.amb);
    INSERT INTO public.billing_events (user_id, event_type, to_plan, amount)
    VALUES (pg_temp.id('mp.user'), 'subscription_payment_approved', 'inicial', 1000) RETURNING id INTO v_receipt;
    v_res := public.rpc_emit_subscription_payment_cae(v_receipt::text, pg_temp.id('mh.pv'));
    PERFORM pg_temp.eq('(1) suscripción en ' || r.amb, pg_temp.amb((v_res->>'fiscal_document_id')::uuid), r.amb);
  END LOOP;

  -- Punto de paso obligado: un INSERT que no nombra la columna.
  INSERT INTO public.fiscal_documents (account_id, fiscal_profile_id, point_of_sale_id, comprobante_type, punto_de_venta, number)
  VALUES (pg_temp.id('mp.account'), pg_temp.id('mp.profile'), pg_temp.id('mp.pv'), 'factura_c', 1, 9001)
  RETURNING * INTO d;
  PERFORM pg_temp.eq('(1) INSERT sin columna', to_jsonb(d)->>'ambiente', 'produccion');
  -- Un valor explícito no se pisa.
  EXECUTE format(
    'INSERT INTO public.fiscal_documents (account_id, fiscal_profile_id, point_of_sale_id, comprobante_type, punto_de_venta, number, ambiente) '
    'VALUES (%L, %L, %L, ''factura_c'', 1, 9002, ''homologacion'') RETURNING *',
    pg_temp.id('mp.account'), pg_temp.id('mp.profile'), pg_temp.id('mp.pv')) INTO d;
  PERFORM pg_temp.eq('(1) INSERT explícito', to_jsonb(d)->>'ambiente', 'homologacion');
  RAISE NOTICE 'PASS (1): venta, suscripción e INSERT directo sellan el ambiente.';
END $$;
ROLLBACK TO SAVEPOINT b1;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b2;
DO $$
DECLARE r record; v_doc uuid; v_marked uuid; c record;
BEGIN
  FOR r IN SELECT * FROM (VALUES ('mh', 'homologacion', 'produccion'), ('mp', 'produccion', 'homologacion')) AS t(who, born, later)
  LOOP
    v_doc := pg_temp.emit_c(r.who);
    v_marked := pg_temp.emit_c(r.who);
    PERFORM public.rpc_fiscal_document_mark_submit_started(v_marked, 7);
    PERFORM pg_temp.switch(r.who, r.later);

    SELECT * INTO c FROM public.rpc_fiscal_document_claim_pending(v_doc, 10);
    PERFORM pg_temp.eq('(2) sin marca: emitida en ' || r.born, c.ambiente, r.born);
    SELECT * INTO c FROM public.rpc_fiscal_document_claim_pending(v_marked, 10);
    PERFORM pg_temp.eq('(2) marcada: se reconcilia en ' || r.born, c.ambiente, r.born);
    PERFORM pg_temp.eq('(2) la marcada llega marcada', (c.cae_submit_started_at IS NOT NULL)::text, 'true');
    -- Una emisión nueva ya sale en el ambiente nuevo.
    PERFORM pg_temp.eq('(2) la siguiente nace en ' || r.later, pg_temp.amb(pg_temp.emit_c(r.who)), r.later);
  END LOOP;
  RAISE NOTICE 'PASS (2): la Factura C se envía y reconcilia en el ambiente en el que se emitió.';
END $$;
ROLLBACK TO SAVEPOINT b2;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b3;
DO $$
DECLARE r record; v_doc uuid; v_row public.fiscal_documents; v_n int := 0;
BEGIN
  FOR r IN SELECT * FROM (VALUES ('mh', 'homologacion', 'produccion'), ('mp', 'produccion', 'homologacion')) AS t(who, born, later)
  LOOP
    v_n := v_n + 1;
    v_doc := pg_temp.emit_c(r.who);
    PERFORM 1 FROM public.rpc_fiscal_document_claim_pending(v_doc, 10);
    PERFORM pg_temp.switch(r.who, r.later);
    PERFORM pg_temp.eq('(3) autoriza', public.rpc_fiscal_document_authorize(
      v_doc, '7000000000000' || v_n, DATE '2026-10-05', NULL, DATE '2026-09-25')::text, 'true');
    SELECT * INTO v_row FROM public.fiscal_documents WHERE id = v_doc;
    PERFORM pg_temp.eq('(3) foto del emisor con el ambiente del comprobante', v_row.emisor_snapshot->>'ambiente', r.born);
    PERFORM pg_temp.eq('(3) el resto de la foto es del perfil',
      v_row.emisor_snapshot->>'cuit', (SELECT cuit FROM public.fiscal_profiles WHERE id = v_row.fiscal_profile_id));
    PERFORM pg_temp.eq('(3) la columna no cambia', to_jsonb(v_row)->>'ambiente', r.born);
  END LOOP;
  RAISE NOTICE 'PASS (3): la autorización congela el ambiente del comprobante aunque el perfil haya cambiado.';
END $$;
ROLLBACK TO SAVEPOINT b3;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b4;
DO $$
DECLARE d public.fiscal_documents; c record;
BEGIN
  d := pg_temp.run('h', pg_temp.direct('factura_b', NULL, NULL, NULL, NULL));
  PERFORM pg_temp.eq('(4) B nace en homologacion', to_jsonb(d)->>'ambiente', 'homologacion');
  PERFORM pg_temp.switch('h', 'produccion');
  SELECT * INTO c FROM public.rpc_fiscal_document_claim_pending(d.id, 10);
  PERFORM pg_temp.eq('(4) B se reclama en homologacion', c.ambiente, 'homologacion');
  d := pg_temp.run('h', pg_temp.direct('factura_b', NULL, NULL, NULL, NULL));
  PERFORM pg_temp.eq('(4) la siguiente B nace en produccion', to_jsonb(d)->>'ambiente', 'produccion');
  d := pg_temp.run('p', pg_temp.direct('factura_b', NULL, NULL, NULL, NULL));
  PERFORM pg_temp.eq('(4) B del RI de producción', to_jsonb(d)->>'ambiente', 'produccion');
  SELECT * INTO c FROM public.rpc_fiscal_document_claim_pending(d.id, 10);
  PERFORM pg_temp.eq('(4) y se envía en produccion', c.ambiente, 'produccion');
  RAISE NOTICE 'PASS (4): la B de un RI conserva homologación y en producción emite en producción.';
END $$;
ROLLBACK TO SAVEPOINT b4;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b5;
DO $$
DECLARE r record; v_doc uuid; v_hist uuid;
BEGIN
  v_doc := pg_temp.emit_c('mp');
  SELECT * INTO r FROM pg_temp.try(format('UPDATE public.fiscal_documents SET ambiente = ''homologacion'' WHERE id = %L', v_doc));
  PERFORM pg_temp.eq('(5) cambiar el ambiente (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0423');
  SELECT * INTO r FROM pg_temp.try(format('UPDATE public.fiscal_documents SET ambiente = NULL WHERE id = %L', v_doc));
  PERFORM pg_temp.eq('(5) borrar el ambiente', r.o_state, 'P0423');
  EXECUTE format('UPDATE public.fiscal_documents SET ambiente = ''produccion'' WHERE id = %L', v_doc);
  PERFORM pg_temp.eq('(5) mismo valor se permite', pg_temp.amb(v_doc), 'produccion');

  -- Un terminal histórico sin ambiente admite saneamiento, una sola vez.
  v_hist := pg_temp.emit_c('mp');
  UPDATE public.fiscal_documents SET status = 'voided' WHERE id = v_hist;
  SET LOCAL session_replication_role = replica;
  EXECUTE format('UPDATE public.fiscal_documents SET ambiente = NULL WHERE id = %L', v_hist);
  SET LOCAL session_replication_role = origin;
  EXECUTE format('UPDATE public.fiscal_documents SET ambiente = ''homologacion'' WHERE id = %L', v_hist);
  PERFORM pg_temp.eq('(5) de NULL a un valor', pg_temp.amb(v_hist), 'homologacion');
  SELECT * INTO r FROM pg_temp.try(format('UPDATE public.fiscal_documents SET ambiente = ''produccion'' WHERE id = %L', v_hist));
  PERFORM pg_temp.eq('(5) y ya no cambia', r.o_state, 'P0423');
  RAISE NOTICE 'PASS (5): el ambiente escrito no cambia; de NULL a un valor se permite.';
END $$;
ROLLBACK TO SAVEPOINT b5;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b6;
DO $$
DECLARE r record; v_sql text;
BEGIN
  v_sql := format(
    'INSERT INTO public.fiscal_documents (account_id, fiscal_profile_id, point_of_sale_id, comprobante_type, punto_de_venta, number, ambiente) '
    'VALUES (%L, %L, %L, ''factura_c'', 1, 9100, ', pg_temp.id('mp.account'), pg_temp.id('mp.profile'), pg_temp.id('mp.pv'));
  SELECT * INTO r FROM pg_temp.try(v_sql || '''otro'')');
  PERFORM pg_temp.eq('(6) valor inválido (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, '23514');

  -- Salteando el disparador del sello, el CHECK sigue impidiendo un pendiente sin ambiente.
  SET LOCAL session_replication_role = replica;
  SELECT * INTO r FROM pg_temp.try(v_sql || 'NULL)');
  PERFORM pg_temp.eq('(6) pendiente sin ambiente (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, '23514');
  IF position('fiscal_documents_pending_ambiente_check' in r.o_msg) = 0 THEN
    RAISE EXCEPTION 'GATE AMBIENTE (6): no lo frenó el CHECK de pendientes: %', r.o_msg;
  END IF;
  SET LOCAL session_replication_role = origin;
  RAISE NOTICE 'PASS (6): no puede existir un pendiente sin ambiente ni un valor inválido.';
END $$;
ROLLBACK TO SAVEPOINT b6;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b7;
DO $$
DECLARE d public.fiscal_documents;
BEGIN
  -- Factura A sin domicilio.
  PERFORM pg_temp.rejects('(7) A con domicilio NULL', 'h',
    pg_temp.direct('factura_a', 'h.ri', 80, '30444444447', NULL), 'P0422', 'receptor_address_required:');
  PERFORM pg_temp.rejects('(7) A con domicilio en blanco', 'h',
    pg_temp.direct('factura_a', 'h.ri', 80, '30444444447', '   '), 'P0422', 'receptor_address_required:');
  -- Documento distinto al del cliente, en A y en B.
  PERFORM pg_temp.rejects('(7) A con CUIT ajeno al cliente', 'h',
    pg_temp.direct('factura_a', 'h.ri', 80, '20555555552', 'Calle 1'), 'P0422', 'receptor_document_mismatch:');
  PERFORM pg_temp.rejects('(7) B con DNI distinto', 'h',
    pg_temp.direct('factura_b', 'h.dni', 96, '30999999', NULL), 'P0422', 'receptor_document_mismatch:');
  PERFORM pg_temp.rejects('(7) B a un cliente sin documento', 'h',
    pg_temp.direct('factura_b', 'h.sin', 96, '30123456', NULL), 'P0422', 'receptor_document_mismatch:');
  PERFORM pg_temp.rejects('(7) B identificada sin número', 'h',
    pg_temp.direct('factura_b', 'h.dni', 96, NULL, NULL), 'P0422', 'receptor_document_mismatch:');

  -- Controles positivos: la misma llamada con datos correctos entra. El
  -- documento del cliente se normaliza igual que en el plan.
  d := pg_temp.run('h', pg_temp.direct('factura_a', 'h.ri', 80, '30444444447', 'Calle 1'));
  PERFORM pg_temp.eq('(7) A correcta', d.comprobante_type || '/' || d.receptor_doc_nro, 'factura_a/30444444447');
  d := pg_temp.run('h', pg_temp.direct('factura_a', 'h.mono', 80, '20555555552', 'Calle 1'));
  PERFORM pg_temp.eq('(7) A a monotributista', d.comprobante_type, 'factura_a');
  d := pg_temp.run('h', pg_temp.direct('factura_b', 'h.dni', 96, '30123456', NULL));
  PERFORM pg_temp.eq('(7) B con el DNI del cliente', d.receptor_doc_nro, '30123456');
  d := pg_temp.run('h', pg_temp.direct('factura_b', NULL, 96, '30999999', NULL));
  PERFORM pg_temp.eq('(7) B sin cliente con DNI tipeado', d.receptor_doc_nro, '30999999');
  d := pg_temp.run('h', pg_temp.direct('factura_b', 'h.dni', 99, '0', NULL));
  PERFORM pg_temp.eq('(7) B sin identificar', d.receptor_doc_tipo::text, '99');

  -- La Factura C de un monotributista no cambia: cliente y documento tipeado distinto.
  PERFORM pg_temp.login('mp');
  d := pg_temp.run('mp', format('SELECT public.rpc_emit_pending_cae(''factura_c'', 100, %L, NULL, 96, ''12345678'')',
                                pg_temp.id('mp.ri')));
  PERFORM pg_temp.eq('(7) Factura C con documento distinto al del cliente',
    format('%s/%s/%s/%s', d.comprobante_type, d.receptor_doc_tipo, d.receptor_doc_nro, d.receptor_address),
    'factura_c/96/12345678/');
  RAISE NOTICE 'PASS (7): la llamada directa exige domicilio en la A y el documento del cliente; la C no cambia.';
END $$;
ROLLBACK TO SAVEPOINT b7;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b8;
DO $$
BEGIN
  PERFORM pg_temp.user_account('nuevo');
  PERFORM pg_temp.login('nuevo');
END $$;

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

-- INSERT como el dueño de la cuenta por el camino de PostgREST.
SET LOCAL ROLE authenticated;
INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, factura_a_modalidad, factura_a_confirmada_at)
SELECT cai, '20123456786', 'responsable_inscripto', 'sin_leyenda', '2100-01-01' FROM current_account_ids() AS cai;
RESET ROLE;

DO $$
DECLARE v_at timestamptz; v_before timestamptz; v_n int;
BEGIN
  SELECT factura_a_confirmada_at INTO v_at FROM public.fiscal_profiles WHERE account_id = pg_temp.id('nuevo.account');
  IF v_at IS NULL OR v_at > clock_timestamp() THEN
    RAISE EXCEPTION 'GATE AMBIENTE (8) INSERT: quedó una fecha del cliente: %', COALESCE(v_at::text, '<null>');
  END IF;

  -- UPDATE con fecha futura como authenticated.
  PERFORM pg_temp.login('mh');
  v_before := clock_timestamp();
  SET LOCAL ROLE authenticated;
  UPDATE public.fiscal_profiles SET factura_a_confirmada_at = '2100-01-01' WHERE account_id IN (SELECT current_account_ids());
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RESET ROLE;
  PERFORM pg_temp.eq('(8) el dueño actualiza su perfil', v_n::text, '1');
  SELECT factura_a_confirmada_at INTO v_at FROM public.fiscal_profiles WHERE id = pg_temp.id('mh.profile');
  IF v_at IS NULL OR v_at > clock_timestamp() OR v_at < v_before THEN
    RAISE EXCEPTION 'GATE AMBIENTE (8) UPDATE futuro: se esperaba la hora del servidor, quedó %', COALESCE(v_at::text, '<null>');
  END IF;

  -- Otras columnas, y el mismo valor, no mueven la fecha.
  SET LOCAL ROLE authenticated;
  UPDATE public.fiscal_profiles SET nombre_fantasia = 'Gate', factura_a_confirmada_at = factura_a_confirmada_at
   WHERE account_id IN (SELECT current_account_ids());
  UPDATE public.fiscal_profiles SET razon_social = 'Gate SA' WHERE account_id IN (SELECT current_account_ids());
  RESET ROLE;
  PERFORM pg_temp.eq('(8) la fecha no se mueve',
    (SELECT factura_a_confirmada_at::text FROM public.fiscal_profiles WHERE id = pg_temp.id('mh.profile')), v_at::text);

  -- NULL se acepta (es más estricto).
  SET LOCAL ROLE authenticated;
  UPDATE public.fiscal_profiles SET factura_a_confirmada_at = NULL WHERE account_id IN (SELECT current_account_ids());
  RESET ROLE;
  PERFORM pg_temp.eq('(8) NULL se acepta',
    (SELECT factura_a_confirmada_at::text FROM public.fiscal_profiles WHERE id = pg_temp.id('mh.profile')), NULL);
  RAISE NOTICE 'PASS (8): la fecha de confirmación la pone el servidor.';
END $$;
ROLLBACK TO SAVEPOINT b8;

-- ═════════════════════════════════════════════════════════════════════════════
SAVEPOINT b9;
DO $$
DECLARE
  r record; v_res jsonb; v_receipt uuid; v_call text; v_member uuid; v_oid oid; v_pv uuid;
  v_token CONSTANT text := 'only a platform admin';
BEGIN
  SET LOCAL session_replication_role = replica;
  UPDATE public.profiles SET role = 'user' WHERE role = 'admin';
  UPDATE public.profiles SET role = 'admin' WHERE id = pg_temp.id('mh.user');
  SET LOCAL session_replication_role = origin;

  -- Recibo propio y válido de un usuario que no es administrador de plataforma.
  INSERT INTO public.billing_events (user_id, event_type, to_plan, amount)
  VALUES (pg_temp.id('mp.user'), 'subscription_payment_approved', 'inicial', 1000) RETURNING id INTO v_receipt;
  v_call := format('SELECT public.rpc_emit_subscription_payment_cae(%L, %L)', v_receipt, pg_temp.id('mh.pv'));

  -- a) Usuario sin relación con la cuenta emisora, como authenticated.
  PERFORM pg_temp.login('mp');
  SET LOCAL ROLE authenticated;
  SELECT * INTO r FROM pg_temp.try(v_call);
  RESET ROLE;
  PERFORM pg_temp.eq('(9) ajeno (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0401');
  IF position(v_token in r.o_msg) = 0 THEN
    RAISE EXCEPTION 'GATE AMBIENTE (9) ajeno: no lo frenó el control de plataforma: %', r.o_msg;
  END IF;
  -- Rechaza antes de leer nada: un recibo inexistente no se distingue.
  PERFORM pg_temp.rejects('(9) antes de leer el recibo', 'mp',
    format('SELECT public.rpc_emit_subscription_payment_cae(%L)', gen_random_uuid()), 'P0401', v_token);

  -- b) Sin usuario (servicio o psql sin claims).
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  SELECT * INTO r FROM pg_temp.try(v_call);
  PERFORM pg_temp.eq('(9) sin auth.uid() (' || COALESCE(r.o_msg, 'sin error') || ')', r.o_state, 'P0401');
  IF position(v_token in r.o_msg) = 0 THEN
    RAISE EXCEPTION 'GATE AMBIENTE (9) sin auth.uid(): %', r.o_msg;
  END IF;

  -- c) Administrador de la cuenta emisora que NO es administrador de plataforma.
  INSERT INTO public.account_members (account_id, user_id, role)
  VALUES (pg_temp.id('mh.account'), pg_temp.id('mp.user'), 'member') RETURNING id INTO v_member;
  DELETE FROM public.account_member_roles WHERE member_id = v_member;
  INSERT INTO public.account_member_roles (account_id, member_id, role)
  VALUES (pg_temp.id('mh.account'), v_member, 'admin');
  PERFORM pg_temp.login('mp');
  PERFORM pg_temp.eq('(9) control: es escritor de la cuenta emisora',
    public.is_account_writer(pg_temp.id('mh.account'))::text, 'true');
  SELECT count(*) || '/' || (SELECT COALESCE(sum(last_number), 0) FROM public.document_sequences
                              WHERE point_of_sale_id = pg_temp.id('mh.pv'))
    INTO v_call FROM public.fiscal_documents WHERE account_id = pg_temp.id('mh.account');
  SELECT * INTO r FROM pg_temp.try(format('SELECT public.rpc_emit_subscription_payment_cae(%L, %L)', v_receipt, pg_temp.id('mh.pv')));
  PERFORM pg_temp.eq('(9) escritor no admin de plataforma (' || COALESCE(r.o_msg, 'emitió') || ')', r.o_state, 'P0401');
  PERFORM pg_temp.eq('(9) sin comprobante ni número',
    (SELECT count(*) || '/' || (SELECT COALESCE(sum(last_number), 0) FROM public.document_sequences
                                 WHERE point_of_sale_id = pg_temp.id('mh.pv'))
       FROM public.fiscal_documents WHERE account_id = pg_temp.id('mh.account')), v_call);

  -- d) Control positivo: el administrador de plataforma emite, con el ambiente sellado.
  PERFORM pg_temp.login('mh');
  v_pv := pg_temp.id('mh.pv');
  SET LOCAL ROLE authenticated;
  v_res := public.rpc_emit_subscription_payment_cae(v_receipt::text, v_pv);
  RESET ROLE;
  PERFORM pg_temp.eq('(9) el admin emite', v_res->>'status', 'pending_cae');
  PERFORM pg_temp.eq('(9) con el ambiente sellado', pg_temp.amb((v_res->>'fiscal_document_id')::uuid), 'homologacion');

  v_oid := 'public.rpc_emit_subscription_payment_cae(text, uuid, integer, text)'::regprocedure;
  PERFORM pg_temp.eq('(9) anon sigue sin EXECUTE', has_function_privilege('anon', v_oid, 'EXECUTE')::text, 'false');
  RAISE NOTICE 'PASS (9): la factura de una suscripción sólo la emite un administrador de plataforma.';
END $$;
ROLLBACK TO SAVEPOINT b9;

ROLLBACK;
