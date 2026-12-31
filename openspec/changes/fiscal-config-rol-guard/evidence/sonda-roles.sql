-- Sonda de SÓLO MEDICIÓN sobre el stack local. Todo corre dentro de una
-- transacción que termina en ROLLBACK: no deja filas ni cambia nada.
-- Pregunta: ¿qué puede escribir cada rol de la cuenta sobre fiscal_profiles y
-- points_of_sale, por el mismo camino SQL que usa PostgREST y el backend
-- (rol authenticated + claims del JWT)? ¿Y quién puede emitir?
\set ON_ERROR_STOP 1
BEGIN;
DO $probe$
DECLARE
  v_owner   uuid := gen_random_uuid();
  v_account uuid;
  v_fp      uuid;
  v_pv      uuid;
  v_mid     uuid;
  v_uid     uuid;
  v_claims  text;
  v_state   text;
  v_rows    integer;
  v_rol     text;
  v_out     text;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  VALUES (v_owner, 'authenticated', 'authenticated', 'probe-fiscal-owner@test.local', now(), now(),
          jsonb_build_object('name', 'Probe Owner', 'phone', '', 'locality', '', 'province', ''));
  SELECT account_id INTO v_account FROM public.account_members WHERE user_id = v_owner ORDER BY created_at LIMIT 1;
  IF v_account IS NULL THEN RAISE EXCEPTION 'SETUP: handle_new_user no creó la cuenta del owner'; END IF;

  INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente, delegacion_autorizada)
  VALUES (v_account, '20990630045', 'monotributista', 'produccion', true) RETURNING id INTO v_fp;
  INSERT INTO public.points_of_sale (fiscal_profile_id, account_id, numero, is_active)
  VALUES (v_fp, v_account, 3, true) RETURNING id INTO v_pv;

  FOREACH v_rol IN ARRAY ARRAY['owner', 'admin', 'seller', 'cashier', 'stock', 'purchases', 'accountant', 'viewer'] LOOP
    IF v_rol = 'owner' THEN
      v_uid := v_owner;
    ELSE
      v_uid := gen_random_uuid();
      INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
      VALUES (v_uid, 'authenticated', 'authenticated', 'probe-fiscal-' || v_rol || '@test.local', now(), now(),
              jsonb_build_object('name', 'Probe ' || v_rol, 'phone', '', 'locality', '', 'province', ''));
      INSERT INTO public.account_members (account_id, user_id, role)
      VALUES (v_account, v_uid, 'member') RETURNING id INTO v_mid;
      INSERT INTO public.account_member_roles (account_id, member_id, role) VALUES (v_account, v_mid, v_rol);
    END IF;

    v_claims := json_build_object('sub', v_uid::text, 'role', 'authenticated',
                                  'app_metadata', json_build_object('account_id', v_account::text))::text;
    v_out := rpad(v_rol, 11);

    -- (1) UPDATE directo del perfil: ambiente, CUIT, condición, delegación.
    PERFORM set_config('request.jwt.claims', v_claims, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    BEGIN
      UPDATE public.fiscal_profiles
         SET ambiente = CASE ambiente WHEN 'produccion' THEN 'homologacion' ELSE 'produccion' END,
             iva_condition = 'monotributista',
             delegacion_autorizada = NOT delegacion_autorizada
       WHERE account_id = v_account;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      v_state := 'filas=' || v_rows;
    EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; END;
    EXECUTE 'RESET ROLE';
    v_out := v_out || ' | perfil UPDATE: ' || rpad(v_state, 8);

    -- (2) El upsert tal como lo emite el backend (INSERT ... ON CONFLICT DO UPDATE).
    PERFORM set_config('request.jwt.claims', v_claims, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    BEGIN
      INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente)
      VALUES (v_account, '20990630045', 'monotributista', 'homologacion')
      ON CONFLICT (account_id) DO UPDATE SET ambiente = EXCLUDED.ambiente, cuit = EXCLUDED.cuit;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      v_state := 'filas=' || v_rows;
    EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; END;
    EXECUTE 'RESET ROLE';
    v_out := v_out || ' | upsert API: ' || rpad(v_state, 8);

    -- (3) Alta de un punto de venta.
    PERFORM set_config('request.jwt.claims', v_claims, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    BEGIN
      INSERT INTO public.points_of_sale (fiscal_profile_id, account_id, numero, is_active)
      VALUES (v_fp, v_account, 100 + (random() * 8000)::int, true);
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      v_state := 'filas=' || v_rows;
    EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; END;
    EXECUTE 'RESET ROLE';
    v_out := v_out || ' | PV INSERT: ' || rpad(v_state, 8);

    -- (4) Desactivar / reactivar el punto de venta existente.
    PERFORM set_config('request.jwt.claims', v_claims, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    BEGIN
      UPDATE public.points_of_sale SET is_active = NOT is_active WHERE id = v_pv;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      v_state := 'filas=' || v_rows;
    EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; END;
    EXECUTE 'RESET ROLE';
    v_out := v_out || ' | PV UPDATE: ' || rpad(v_state, 8);
    UPDATE public.points_of_sale SET is_active = true WHERE id = v_pv;

    -- (5) Borrado directo (hay privilegio DELETE pero ninguna policy).
    PERFORM set_config('request.jwt.claims', v_claims, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    BEGIN
      DELETE FROM public.points_of_sale WHERE id = v_pv;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      v_state := 'filas=' || v_rows;
    EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; END;
    EXECUTE 'RESET ROLE';
    v_out := v_out || ' | PV DELETE: ' || rpad(v_state, 8);

    -- (6) Emisión directa (rpc_emit_pending_cae) y (7) reserva de número suelta.
    PERFORM set_config('request.jwt.claims', v_claims, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    BEGIN
      PERFORM public.rpc_emit_pending_cae(p_comprobante_type => 'factura_c', p_total => 100, p_point_of_sale_id => v_pv);
      v_state := 'emitió';
    EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; END;
    EXECUTE 'RESET ROLE';
    v_out := v_out || ' | emitir: ' || rpad(v_state, 8);

    PERFORM set_config('request.jwt.claims', v_claims, true);
    EXECUTE 'SET LOCAL ROLE authenticated';
    BEGIN
      PERFORM public.rpc_next_document_number(v_pv, 'factura_c');
      v_state := 'reservó';
    EXCEPTION WHEN OTHERS THEN v_state := SQLSTATE; END;
    EXECUTE 'RESET ROLE';
    v_out := v_out || ' | número suelto: ' || v_state;

    RAISE NOTICE '%', v_out;
  END LOOP;
END
$probe$;
ROLLBACK;
