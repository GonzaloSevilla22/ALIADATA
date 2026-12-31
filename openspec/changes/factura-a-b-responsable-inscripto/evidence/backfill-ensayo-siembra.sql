-- Ensayo del backfill de 20261099000001 (NO es un gate de CI). Se corre con la
-- base local en 345 migraciones, ANTES de la migración; después `migration up`
-- y `backfill-ensayo-verificacion.sql`. Datos y CUIT sintéticos.
\set ON_ERROR_STOP 1
CREATE SCHEMA ensayo_110;
CREATE TABLE ensayo_110.filas (caso text PRIMARY KEY, id uuid, esperado text);

DO $$
DECLARE
  r record; c record; v_user uuid; v_account uuid; v_profile uuid; v_pv uuid; v_doc uuid; v_n int := 0;
  v_other text;
BEGIN
  FOR r IN SELECT * FROM (VALUES ('produccion', '30000000007'), ('homologacion', '30712345671')) AS t(amb, cuit) LOOP
    v_user := gen_random_uuid();
    v_other := CASE r.amb WHEN 'produccion' THEN 'homologacion' ELSE 'produccion' END;
    INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
    VALUES (v_user, 'authenticated', 'authenticated', 'ensayo110-' || r.amb || '@test.local', now(), now(),
            jsonb_build_object('name', 'Ensayo', 'phone', '', 'locality', '', 'province', ''));
    SELECT account_id INTO v_account FROM public.account_members WHERE user_id = v_user LIMIT 1;
    INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente)
    VALUES (v_account, r.cuit, 'monotributista', r.amb) RETURNING id INTO v_profile;
    INSERT INTO public.points_of_sale (account_id, fiscal_profile_id, numero)
    VALUES (v_account, v_profile, 1) RETURNING id INTO v_pv;

    v_n := 0;
    FOR c IN SELECT * FROM (VALUES
      -- caso, estado, ambiente de la foto (NULL = sin foto), marca, congelado, esperado
      ('autorizado con foto del otro ambiente', 'authorized', v_other,  false, false, v_other),
      ('autorizado sin foto',                   'authorized', NULL,     false, false, NULL),
      ('autorizado con foto inválida',          'authorized', 'otro',   false, false, NULL),
      ('rechazado sin foto',                    'rejected',   NULL,     false, false, NULL),
      ('anulado sin foto',                      'voided',     NULL,     false, false, NULL),
      ('pendiente nuevo',                       'pending_cae', NULL,    false, false, r.amb),
      ('pendiente marcado',                     'pending_cae', NULL,    true,  false, r.amb),
      ('pendiente congelado',                   'pending_cae', NULL,    true,  true,  r.amb)
    ) AS t(caso, estado, foto, marca, congelado, esperado) LOOP
      v_n := v_n + 1;
      INSERT INTO public.fiscal_documents (account_id, fiscal_profile_id, point_of_sale_id, comprobante_type,
                                           punto_de_venta, number, total)
      VALUES (v_account, v_profile, v_pv, 'factura_c', 1, v_n, 100) RETURNING id INTO v_doc;
      -- Forma de los históricos: se escribe el estado final sin pasar por la FSM.
      SET LOCAL session_replication_role = replica;
      UPDATE public.fiscal_documents SET
        status = c.estado,
        cae = CASE WHEN c.estado = 'authorized' THEN '70000000000000' END,
        emisor_snapshot = CASE WHEN c.foto IS NOT NULL THEN jsonb_build_object('ambiente', c.foto) END,
        cae_submit_started_at = CASE WHEN c.marca THEN now() END,
        arca_requested_number = CASE WHEN c.marca THEN v_n + 500 END,
        cae_submit_unconfirmed_at = CASE WHEN c.congelado THEN now() END
      WHERE id = v_doc;
      SET LOCAL session_replication_role = origin;
      INSERT INTO ensayo_110.filas VALUES (r.amb || ': ' || c.caso, v_doc, c.esperado);
    END LOOP;
  END LOOP;
END $$;

-- Huella de todo lo que el backfill NO puede tocar.
CREATE TABLE ensayo_110.antes AS
SELECT fd.id, md5((to_jsonb(fd) - 'ambiente')::text) AS huella FROM public.fiscal_documents fd;
CREATE TABLE ensayo_110.conteos AS
SELECT (SELECT count(*) FROM public.events) AS events,
       (SELECT count(*) FROM public.document_status_history) AS historial,
       (SELECT count(*) FROM public.notifications) AS notificaciones;
SELECT count(*) AS sembradas FROM ensayo_110.filas;
