-- =============================================================================
-- GATE: test_platform_wsaa_tickets_cerrada.sql
-- CHANGE: v31-wsaa-ticket-cache, Entrega A (governance CRÍTICO), vía
--         20261105000001_platform_wsaa_tickets_cerrada.sql
-- =============================================================================
--
-- QUÉ PRUEBA. Que el ticket de acceso de WSAA del representante (con el que se
-- puede facturar por cualquier cuenta representada mientras esté vigente) sólo
-- lo alcanza el dueño de la tabla, y que la tabla tiene la forma que el backend
-- va a usar. Controles de design.md D4:
--   (1) ningún beneficiario distinto del dueño en el ACL de tabla ni de columna;
--   (2) RLS activa, cero policies, fuera de toda publicación;
--   (3) ninguna vista depende de ella y ninguna función ejecutable por un rol de
--       aplicación la nombra;
--   (4) con SET LOCAL ROLE a anon, authenticated y service_role, leer, insertar,
--       actualizar, borrar y truncar fallan por falta de PRIVILEGIO (42501
--       «permission denied for table», no por la RLS);
--   (5) control negativo: se repone cada cosa dentro de una subtransacción y los
--       controles anteriores TIENEN que detectarlo;
--   (6) public.wsaa_access_tickets no existe.
-- Y la forma (tarea 1.2): clave (ambiente, servicio, cuit_representante), sin
-- token ni sign, ticket_cifrado bytea, y CHECK que rechazan ambiente o servicio
-- desconocidos, CUIT con guiones y vencimiento a más de 24 h de la actualización.
--
-- Todo corre dentro de BEGIN … ROLLBACK: no deja residuo. No hay ramas de
-- degradación: si falta una precondición, el gate falla.
--
-- El CUIT de las filas de prueba es sintético.
-- =============================================================================

BEGIN;

-- ── Detectores (temporales): los usan los controles y su control negativo ────
CREATE FUNCTION pg_temp.wsaa_catalog_violations() RETURNS text
LANGUAGE plpgsql AS $fn$
DECLARE
  v_tbl   regclass := to_regclass('public.platform_wsaa_tickets');
  v_owner oid;
  v_bad   text := '';
  r       record;
BEGIN
  IF v_tbl IS NULL THEN
    RETURN 'public.platform_wsaa_tickets no existe; ';
  END IF;
  SELECT relowner INTO v_owner FROM pg_class WHERE oid = v_tbl;

  IF pg_get_userbyid(v_owner) IN ('anon', 'authenticated', 'service_role') THEN
    v_bad := v_bad || format('(1) el dueño de la tabla es el rol de aplicación %s; ', pg_get_userbyid(v_owner));
  END IF;

  -- (1) ACL de tabla y de columna: se enumeran BENEFICIARIOS, así quedan
  -- cubiertos TRUNCATE, REFERENCES, TRIGGER, MAINTAIN y los que vengan.
  FOR r IN
    SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END AS who,
           string_agg(a.privilege_type, ',' ORDER BY a.privilege_type) AS privs
    FROM pg_class c, aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
    WHERE c.oid = v_tbl AND a.grantee <> c.relowner
    GROUP BY 1
    ORDER BY 1
  LOOP
    v_bad := v_bad || format('(1) %s tiene %s sobre la tabla; ', r.who, r.privs);
  END LOOP;

  FOR r IN
    SELECT att.attname,
           CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END AS who,
           a.privilege_type
    FROM pg_attribute att, aclexplode(att.attacl) a
    WHERE att.attrelid = v_tbl AND att.attacl IS NOT NULL AND a.grantee <> v_owner
    ORDER BY 1, 2, 3
  LOOP
    v_bad := v_bad || format('(1) %s tiene %s sobre la columna %s; ', r.who, r.privilege_type, r.attname);
  END LOOP;

  -- (2) RLS, policies, publicaciones.
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = v_tbl) THEN
    v_bad := v_bad || '(2) la tabla no tiene RLS activa; ';
  END IF;
  FOR r IN SELECT polname FROM pg_policy WHERE polrelid = v_tbl LOOP
    v_bad := v_bad || format('(2) tiene la policy %s; ', r.polname);
  END LOOP;
  FOR r IN SELECT pubname FROM pg_publication_tables
           WHERE schemaname = 'public' AND tablename = 'platform_wsaa_tickets' LOOP
    v_bad := v_bad || format('(2) está en la publicación %s; ', r.pubname);
  END LOOP;

  -- (3) vistas y funciones que la alcanzan.
  FOR r IN
    SELECT DISTINCT w.ev_class::regclass::text AS vista
    FROM pg_depend d
    JOIN pg_rewrite w ON d.classid = 'pg_rewrite'::regclass AND w.oid = d.objid
    WHERE d.refclassid = 'pg_class'::regclass AND d.refobjid = v_tbl AND w.ev_class <> v_tbl
  LOOP
    v_bad := v_bad || format('(3) la vista %s depende de la tabla; ', r.vista);
  END LOOP;

  FOR r IN
    SELECT p.oid::regprocedure::text AS fn
    FROM pg_proc p
    WHERE p.pronamespace <> pg_my_temp_schema()
      AND (p.prosrc ILIKE '%platform\_wsaa\_tickets%'
           OR EXISTS (SELECT 1 FROM pg_depend d
                      WHERE d.classid = 'pg_proc'::regclass AND d.objid = p.oid
                        AND d.refclassid = 'pg_class'::regclass AND d.refobjid = v_tbl))
      AND (has_function_privilege('anon', p.oid, 'EXECUTE')
           OR has_function_privilege('authenticated', p.oid, 'EXECUTE')
           OR has_function_privilege('service_role', p.oid, 'EXECUTE'))
  LOOP
    v_bad := v_bad || format('(3) la función %s la nombra y la puede ejecutar un rol de aplicación; ', r.fn);
  END LOOP;

  RETURN v_bad;
END
$fn$;

CREATE FUNCTION pg_temp.wsaa_behaviour_violations() RETURNS text
LANGUAGE plpgsql AS $fn$
DECLARE
  v_role text;
  v_op   text[];
  v_bad  text := '';
BEGIN
  IF to_regclass('public.platform_wsaa_tickets') IS NULL THEN
    RETURN 'public.platform_wsaa_tickets no existe; ';
  END IF;
  FOREACH v_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
    FOREACH v_op SLICE 1 IN ARRAY ARRAY[
      ['SELECT',   'SELECT count(*) FROM public.platform_wsaa_tickets'],
      ['INSERT',   'INSERT INTO public.platform_wsaa_tickets DEFAULT VALUES'],
      ['UPDATE',   'UPDATE public.platform_wsaa_tickets SET ambiente = ambiente'],
      ['DELETE',   'DELETE FROM public.platform_wsaa_tickets'],
      ['TRUNCATE', 'TRUNCATE public.platform_wsaa_tickets']
    ] LOOP
      -- Cada sonda vive en su subtransacción: siempre termina en excepción, así
      -- que ni el efecto de la sentencia ni el SET LOCAL ROLE sobreviven.
      BEGIN
        EXECUTE format('SET LOCAL ROLE %I', v_role);
        EXECUTE v_op[2];
        RAISE EXCEPTION 'la sentencia pasó' USING ERRCODE = 'P9999';
      EXCEPTION
        WHEN insufficient_privilege THEN
          IF SQLERRM NOT LIKE 'permission denied for table%' THEN
            v_bad := v_bad || format('(4) %s %s: 42501 pero no por privilegio de tabla (%s); ', v_role, v_op[1], SQLERRM);
          END IF;
        WHEN SQLSTATE 'P9999' THEN
          v_bad := v_bad || format('(4) %s puede %s; ', v_role, v_op[1]);
        WHEN OTHERS THEN
          v_bad := v_bad || format('(4) %s %s no se rechaza por privilegio (%s); ', v_role, v_op[1], SQLSTATE);
      END;
    END LOOP;
  END LOOP;
  RETURN v_bad;
END
$fn$;


-- ── (1)(2)(3) catálogo ──────────────────────────────────────────────────────
DO $$
DECLARE v_bad text := pg_temp.wsaa_catalog_violations();
BEGIN
  IF v_bad <> '' THEN
    RAISE EXCEPTION 'GATE PLATFORM-WSAA-TICKETS FAILED (1-3): %', v_bad;
  END IF;
  RAISE NOTICE 'PASS (1-3): sólo el dueño en los ACL; RLS sin policies; sin publicaciones, vistas ni funciones.';
END $$;


-- ── (4) comportamiento ──────────────────────────────────────────────────────
DO $$
DECLARE v_bad text := pg_temp.wsaa_behaviour_violations();
BEGIN
  IF v_bad <> '' THEN
    RAISE EXCEPTION 'GATE PLATFORM-WSAA-TICKETS FAILED (4): %', v_bad;
  END IF;
  RAISE NOTICE 'PASS (4): anon, authenticated y service_role no pueden leer, insertar, actualizar, borrar ni truncar.';
END $$;


-- ── (5) control negativo: cada violación sembrada se detecta ────────────────
DO $$
DECLARE
  v_case     text[];
  v_found    text;
  v_missed   text := '';
  v_n        integer := 0;
BEGIN
  -- Precondición: sin la tabla cerrada el control negativo no prueba nada.
  IF pg_temp.wsaa_catalog_violations() <> '' OR pg_temp.wsaa_behaviour_violations() <> '' THEN
    RAISE EXCEPTION 'GATE PLATFORM-WSAA-TICKETS FAILED (5): la base ya tiene violaciones; el control negativo no es concluyente.';
  END IF;

  -- {detector, fragmento que tiene que aparecer, sentencia que siembra}
  FOREACH v_case SLICE 1 IN ARRAY ARRAY[
    ['catalog',   'authenticated tiene SELECT sobre la tabla',
                  'GRANT SELECT ON public.platform_wsaa_tickets TO authenticated'],
    ['catalog',   'service_role tiene TRUNCATE sobre la tabla',
                  'GRANT TRUNCATE ON public.platform_wsaa_tickets TO service_role'],
    ['catalog',   'PUBLIC tiene REFERENCES sobre la tabla',
                  'GRANT REFERENCES ON public.platform_wsaa_tickets TO PUBLIC'],
    ['catalog',   'anon tiene SELECT sobre la columna ambiente',
                  'GRANT SELECT (ambiente) ON public.platform_wsaa_tickets TO anon'],
    ['catalog',   'no tiene RLS activa',
                  'ALTER TABLE public.platform_wsaa_tickets DISABLE ROW LEVEL SECURITY'],
    ['catalog',   'tiene la policy',
                  'CREATE POLICY gate_sembrada ON public.platform_wsaa_tickets USING (true)'],
    ['catalog',   'está en la publicación',
                  'CREATE PUBLICATION gate_sembrada FOR TABLE public.platform_wsaa_tickets'],
    ['catalog',   '(3) la vista',
                  'CREATE VIEW public.gate_sembrada_v AS SELECT ambiente FROM public.platform_wsaa_tickets'],
    ['catalog',   '(3) la función',
                  'CREATE FUNCTION public.gate_sembrada_f() RETURNS bigint LANGUAGE sql SECURITY DEFINER AS ''SELECT count(*) FROM public.platform_wsaa_tickets'''],
    ['behaviour', 'authenticated puede SELECT',
                  'GRANT SELECT ON public.platform_wsaa_tickets TO authenticated'],
    ['behaviour', 'service_role puede TRUNCATE',
                  'GRANT TRUNCATE ON public.platform_wsaa_tickets TO service_role'],
    ['behaviour', 'anon puede DELETE',
                  'GRANT SELECT, DELETE ON public.platform_wsaa_tickets TO anon'],
    ['behaviour', 'service_role puede UPDATE',
                  'GRANT SELECT, UPDATE ON public.platform_wsaa_tickets TO service_role'],
    -- Con el privilegio repuesto, a authenticated lo frena la RLS: también es
    -- 42501, y por eso el control (4) exige además el mensaje de privilegio.
    ['behaviour', 'authenticated INSERT: 42501 pero no por privilegio de tabla',
                  'GRANT INSERT ON public.platform_wsaa_tickets TO authenticated']
  ] LOOP
    v_n := v_n + 1;
    v_found := NULL;
    BEGIN
      EXECUTE v_case[3];
      IF v_case[1] = 'catalog' THEN
        v_found := pg_temp.wsaa_catalog_violations();
      ELSE
        v_found := pg_temp.wsaa_behaviour_violations();
      END IF;
      RAISE EXCEPTION 'deshacer la siembra' USING ERRCODE = 'P9998';
    EXCEPTION WHEN SQLSTATE 'P9998' THEN
      NULL;  -- la siembra queda deshecha; v_found conserva lo detectado
    END;
    IF v_found IS NULL OR strpos(v_found, v_case[2]) = 0 THEN
      v_missed := v_missed || format('[%s → se esperaba «%s», se obtuvo «%s»] ', v_case[3], v_case[2], coalesce(v_found, 'nada'));
    END IF;
  END LOOP;

  IF v_missed <> '' THEN
    RAISE EXCEPTION 'GATE PLATFORM-WSAA-TICKETS FAILED (5): violaciones sembradas que no se detectaron: %', v_missed;
  END IF;
  -- Las siembras no dejaron nada.
  IF pg_temp.wsaa_catalog_violations() <> '' THEN
    RAISE EXCEPTION 'GATE PLATFORM-WSAA-TICKETS FAILED (5): una siembra sobrevivió: %', pg_temp.wsaa_catalog_violations();
  END IF;
  RAISE NOTICE 'PASS (5): las % violaciones sembradas se detectaron y se deshicieron.', v_n;
END $$;


-- ── (6) la tabla del modelo por cuenta no existe ────────────────────────────
DO $$
BEGIN
  IF to_regclass('public.wsaa_access_tickets') IS NOT NULL THEN
    RAISE EXCEPTION 'GATE PLATFORM-WSAA-TICKETS FAILED (6): public.wsaa_access_tickets todavía existe.';
  END IF;
  RAISE NOTICE 'PASS (6): public.wsaa_access_tickets no existe.';
END $$;


-- ── (7) forma: clave, columnas, índices (tarea 1.2) ─────────────────────────
DO $$
DECLARE
  v_tbl  regclass := to_regclass('public.platform_wsaa_tickets');
  v_pk   text;
  v_cols text;
  v_idx  text;
BEGIN
  SELECT string_agg(a.attname, ',' ORDER BY k.ord) INTO v_pk
  FROM pg_index i
  CROSS JOIN LATERAL unnest(i.indkey) WITH ORDINALITY k(attnum, ord)
  JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = k.attnum
  WHERE i.indrelid = v_tbl AND i.indisprimary;

  IF v_pk IS DISTINCT FROM 'ambiente,servicio,cuit_representante' THEN
    RAISE EXCEPTION 'GATE PLATFORM-WSAA-TICKETS FAILED (7): la clave primaria es (%) y no (ambiente,servicio,cuit_representante).', v_pk;
  END IF;

  SELECT string_agg(format('%s:%s:%s', attname, format_type(atttypid, atttypmod), CASE WHEN attnotnull THEN 'nn' ELSE 'null' END), ' ' ORDER BY attname)
    INTO v_cols
  FROM pg_attribute WHERE attrelid = v_tbl AND attnum > 0 AND NOT attisdropped;

  IF v_cols IS DISTINCT FROM
     'ambiente:text:nn cuit_representante:text:nn expires_at:timestamp with time zone:nn servicio:text:nn ticket_cifrado:bytea:nn updated_at:timestamp with time zone:nn'
  THEN
    RAISE EXCEPTION 'GATE PLATFORM-WSAA-TICKETS FAILED (7): columnas inesperadas (token y sign no deben existir): %', v_cols;
  END IF;

  SELECT string_agg(c.relname, ',') INTO v_idx
  FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
  WHERE i.indrelid = v_tbl AND NOT i.indisprimary;
  IF v_idx IS NOT NULL THEN
    RAISE EXCEPTION 'GATE PLATFORM-WSAA-TICKETS FAILED (7): índices de más: %', v_idx;
  END IF;

  RAISE NOTICE 'PASS (7): clave (ambiente, servicio, cuit_representante), sin token ni sign, ticket_cifrado bytea.';
END $$;


-- ── (8) los CHECK rechazan, y una fila válida entra (tarea 1.2) ─────────────
DO $$
DECLARE
  v_case  text[];
  v_con   text;
  v_bad   text := '';
  c_insert CONSTANT text :=
    'INSERT INTO public.platform_wsaa_tickets (ambiente, servicio, cuit_representante, ticket_cifrado, expires_at, updated_at) '
    'VALUES (%L, %L, %L, ''\x00''::bytea, now() + %L::interval, now())';
BEGIN
  -- Control positivo: sin él, un rechazo por cualquier otra causa pasaría.
  -- También fija el borde: exactamente 24 h se admite.
  EXECUTE format(c_insert, 'homologacion', 'wsfe', '99999999999', '24 hours');
  EXECUTE format(c_insert, 'produccion',   'wsfe', '99999999999', '12 hours');

  -- {constraint esperada, ambiente, servicio, cuit, vencimiento - actualización}
  FOREACH v_case SLICE 1 IN ARRAY ARRAY[
    ['platform_wsaa_tickets_ambiente_check', 'preproduccion', 'wsfe',  '99999999999',   '12 hours'],
    ['platform_wsaa_tickets_servicio_check', 'homologacion',  'wsmtxca', '99999999999', '12 hours'],
    ['platform_wsaa_tickets_cuit_check',     'homologacion',  'wsfe',  '99-99999999-9', '12 hours'],
    ['platform_wsaa_tickets_cuit_check',     'homologacion',  'wsfe',  '9999999999',    '12 hours'],
    ['platform_wsaa_tickets_vigencia_check', 'homologacion',  'wsfe',  '88888888888',   '24 hours 1 second']
  ] LOOP
    v_con := NULL;
    BEGIN
      EXECUTE format(c_insert, v_case[2], v_case[3], v_case[4], v_case[5]);
      v_bad := v_bad || format('se admitió (%s, %s, %s, +%s); ', v_case[2], v_case[3], v_case[4], v_case[5]);
    EXCEPTION WHEN check_violation THEN
      GET STACKED DIAGNOSTICS v_con = CONSTRAINT_NAME;
      IF v_con <> v_case[1] THEN
        v_bad := v_bad || format('(%s, %s, %s, +%s) lo frenó %s y no %s; ', v_case[2], v_case[3], v_case[4], v_case[5], v_con, v_case[1]);
      END IF;
    END;
  END LOOP;

  IF v_bad <> '' THEN
    RAISE EXCEPTION 'GATE PLATFORM-WSAA-TICKETS FAILED (8): %', v_bad;
  END IF;
  RAISE NOTICE 'PASS (8): los CHECK rechazan ambiente, servicio, CUIT y vigencia inválidos.';
END $$;

ROLLBACK;
