-- =============================================================================
-- test_presupuesto_a_remito.sql — Gate de comportamiento de `presupuesto-a-remito`
-- (migración 20261096000001_presupuesto_a_remito.sql).
--
-- Regla del proyecto: toda RPC nueva necesita un gate que la EJECUTE de verdad.
-- Este archivo ejecuta, contra Postgres real y con usuarios reales (owner, admin,
-- seller, stock y cashier de la cuenta A, más un owner de la cuenta B), la RPC
-- nueva rpc_convert_quote_to_delivery_note, la
-- reapertura del presupuesto al anular el remito y los guards nuevos de
-- rpc_update_quote y rpc_delete_quote.
--
-- Matriz (tasks.md 2.1–2.7):
--   (a) camino feliz: remito issued numerado y enlazado, stock descontado una
--       vez, presupuesto delivered, historial de ambos, sin caja, banco, cuenta
--       corriente, orden ni evento;
--   (b) precio con descuento, unidad distinta de la base, nombre/SKU/IVA del
--       presupuesto y costo del día; dos líneas del mismo producto juntas;
--   (c) cada rechazo, sin efectos ni número consumido;
--   (d) repetición con la misma clave, clave de otro presupuesto, clave de un
--       remito cargado a mano, repetición después de anular;
--   (e) en delivered: update -> quote_locked_delivered, rechazar y convertir en
--       venta -> quote_invalid_state, el barrido no lo vence;
--   (f) anular devuelve a sent o draft según sent_at; segundo remito posible;
--       delete -> quote_not_deletable; anular un remito a mano no toca nada;
--   (g) cadena completa con un solo descuento; el remito editado manda en la
--       venta; borrar la venta deja el presupuesto delivered; índice único y
--       CHECK de sentido rechazan la escritura directa; ACLs.
--
-- Patrón del proyecto: fallas acumuladas en text[], un solo RAISE al final;
-- anchors sintéticos vía handle_new_user; sesión simulada con set_config LOCAL
-- (NUNCA contra prod); limpieza de TODA fila de las cuentas del gate y residuo
-- cero ASERTADO.
--
-- Corre en CI: KPI_Validation.yml ("Run presupuesto a remito gate").
-- =============================================================================

SET check_function_bodies = off;

CREATE OR REPLACE FUNCTION pg_temp.pr_as(p_uid uuid) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  IF p_uid IS NULL THEN
    PERFORM set_config('request.jwt.claims', '', true);
    PERFORM set_config('request.jwt.claim.sub', '', true);
  ELSE
    PERFORM set_config('request.jwt.claims',
      json_build_object('sub', p_uid::text, 'role', 'authenticated')::text, true);
    PERFORM set_config('request.jwt.claim.sub', p_uid::text, true);
  END IF;
END;
$f$;

CREATE OR REPLACE FUNCTION pg_temp.pr_line(p_product uuid, p_qty numeric, p_price numeric, p_subtotal numeric,
                                           p_unit uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('product_id', p_product, 'unit_id', p_unit, 'quantity', p_qty,
                            'price', p_price, 'subtotal', p_subtotal, 'description', NULL);
$f$;

CREATE OR REPLACE FUNCTION pg_temp.pr_service(p_description text)
RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('product_id', NULL, 'unit_id', NULL, 'quantity', 1,
                            'price', 100, 'subtotal', 100, 'description', p_description);
$f$;

CREATE OR REPLACE FUNCTION pg_temp.pr_quote(p_client uuid, p_items jsonb, p_send boolean DEFAULT true,
                                            p_branch uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  v_id := (public.rpc_create_quote(p_client, p_branch, NULL, 'Condiciones comerciales del presupuesto', p_items)->>'id')::uuid;
  IF p_send THEN
    PERFORM public.rpc_transition_quote(v_id, 'sent', NULL);
  END IF;
  RETURN v_id;
END;
$f$;

-- 'OK|<json>' o 'ERR|<sqlstate>|<mensaje>': el bloque EXCEPTION revierte la
-- subtransacción, que es lo que ve el backend.
CREATE OR REPLACE FUNCTION pg_temp.pr_convert(p_key text, p_quote uuid, p_rev integer, p_branch uuid,
                                              p_address text DEFAULT NULL, p_notes text DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $f$
DECLARE v jsonb; v_state text; v_msg text;
BEGIN
  v := public.rpc_convert_quote_to_delivery_note(p_key, p_quote, p_rev, p_branch, p_address, p_notes);
  RETURN 'OK|' || v::text;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
  RETURN 'ERR|' || v_state || '|' || v_msg;
END;
$f$;

CREATE OR REPLACE FUNCTION pg_temp.pr_err(p_sql text) RETURNS text
LANGUAGE plpgsql AS $f$
DECLARE v_state text; v_msg text;
BEGIN
  EXECUTE p_sql;
  RETURN 'OK';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
  RETURN v_state || ' ' || v_msg;
END;
$f$;

-- Huella de todos los efectos posibles de una conversión.
CREATE OR REPLACE FUNCTION pg_temp.pr_effects(p_account uuid)
RETURNS text LANGUAGE sql AS $f$
  SELECT concat_ws(' ',
    'delivery_notes=' || (SELECT count(*) FROM public.delivery_notes WHERE account_id = p_account),
    'delivery_note_items=' || (SELECT count(*) FROM public.delivery_note_items WHERE account_id = p_account),
    'stock_movements=' || (SELECT count(*) FROM public.stock_movements WHERE account_id = p_account),
    'branch_stock=' || (SELECT COALESCE(sum(quantity), 0) FROM public.branch_stock WHERE account_id = p_account),
    'history=' || (SELECT count(*) FROM public.document_status_history WHERE account_id = p_account),
    'seq=' || COALESCE((SELECT last_number::text FROM public.internal_document_sequences
                        WHERE account_id = p_account AND document_type = 'delivery_note_sale'), '-'),
    'idem=' || (SELECT count(*) FROM public.operation_idempotency o
                 JOIN public.account_members m ON m.user_id = o.user_id
                 WHERE m.account_id = p_account),
    'quotes=' || (SELECT COALESCE(string_agg(status || ':' || revision, ',' ORDER BY id), '') FROM public.quotes WHERE account_id = p_account),
    'sales_orders=' || (SELECT count(*) FROM public.sales_orders WHERE account_id = p_account),
    'sales=' || (SELECT count(*) FROM public.sales WHERE account_id = p_account),
    'cam=' || (SELECT count(*) FROM public.customer_account_movements WHERE account_id = p_account),
    'bank=' || (SELECT count(*) FROM public.bank_movements bm JOIN public.bank_accounts ba ON ba.id = bm.bank_account_id
                 WHERE ba.account_id = p_account),
    'cash=' || (SELECT count(*) FROM public.cash_movements cm
                 JOIN public.cash_sessions cs ON cs.id = cm.session_id
                 JOIN public.cashboxes cb ON cb.id = cs.cashbox_id
                 JOIN public.branches b ON b.id = cb.branch_id WHERE b.account_id = p_account),
    'events=' || (SELECT count(*) FROM public.events WHERE account_id = p_account));
$f$;

CREATE OR REPLACE FUNCTION pg_temp.pr_stock(p_product uuid, p_branch uuid) RETURNS numeric LANGUAGE sql AS $f$
  SELECT COALESCE((SELECT quantity FROM public.branch_stock WHERE product_id = p_product AND branch_id = p_branch), 0);
$f$;

DO $gate$
DECLARE
  v_failures text[] := ARRAY[]::text[];
  v_tag      text := 'gate-pr-' || substr(gen_random_uuid()::text, 1, 8) || '-';

  v_owner_a uuid := gen_random_uuid();
  v_owner_b uuid := gen_random_uuid();
  v_admin   uuid := gen_random_uuid();
  v_seller  uuid := gen_random_uuid();
  v_stocker uuid := gen_random_uuid();
  v_cashier uuid := gen_random_uuid();
  v_users   uuid[];
  v_accounts uuid[];
  v_account_a uuid; v_account_b uuid; v_member uuid;
  v_x uuid; v_y uuid; v_inactive uuid; v_closed uuid; v_branch_b uuid;
  v_c1 uuid; v_c_gone uuid; v_client_b uuid;
  v_u uuid; v_dozen uuid;
  v_p1 uuid; v_p2 uuid; v_pdoz uuid; v_pdead uuid; v_pparent uuid; v_product_b uuid;
  v_pm_cash uuid; v_pm_credit uuid;

  v_q uuid; v_q2 uuid; v_q3 uuid; v_q_serv uuid; v_q_gone uuid; v_q_dead uuid;
  v_q_parent uuid; v_q_exp uuid; v_q_b uuid; v_q_draft uuid; v_q_stock uuid;
  v_q_multi uuid; v_q_chain uuid; v_q_edit uuid;
  v_dn uuid; v_dn2 uuid; v_dn_manual uuid;
  v_r text; v_r2 text; v_j jsonb; v_before text; v_after text; v_txt text;
  v_s numeric; v_n bigint; v_rec record; v_table text; v_order uuid; v_op uuid;
BEGIN
  -- ═════════════════════════════════════════════ Setup ═══
  v_users := ARRAY[v_owner_a, v_owner_b, v_admin, v_seller, v_stocker, v_cashier];

  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
  SELECT u.id, 'authenticated', 'authenticated', 'pres-a-remito-' || u.tag || '-' || v_tag || '@test.local', now(), now(),
         jsonb_build_object('name', 'Gate PaR ' || u.tag, 'phone', '', 'locality', '', 'province', '')
  FROM (VALUES (v_owner_a, 'owner-a'), (v_owner_b, 'owner-b'), (v_admin, 'admin'), (v_seller, 'seller'),
               (v_stocker, 'stock'), (v_cashier, 'cashier')) AS u(id, tag);

  SELECT account_id INTO v_account_a FROM public.account_members WHERE user_id = v_owner_a ORDER BY created_at LIMIT 1;
  SELECT account_id INTO v_account_b FROM public.account_members WHERE user_id = v_owner_b ORDER BY created_at LIMIT 1;
  IF v_account_a IS NULL OR v_account_b IS NULL THEN
    RAISE EXCEPTION 'SETUP FAILED: handle_new_user no creó las cuentas';
  END IF;
  SELECT array_agg(DISTINCT account_id) INTO v_accounts FROM public.account_members WHERE user_id = ANY (v_users);

  SET session_replication_role = replica;
  DELETE FROM public.account_member_roles
   WHERE member_id IN (SELECT id FROM public.account_members WHERE user_id IN (v_admin, v_seller, v_stocker, v_cashier));
  DELETE FROM public.account_members WHERE user_id IN (v_admin, v_seller, v_stocker, v_cashier);
  SET session_replication_role = DEFAULT;

  FOR v_rec IN SELECT * FROM (VALUES (v_admin, 'admin'), (v_seller, 'seller'), (v_stocker, 'stock'), (v_cashier, 'cashier')) t(uid, role) LOOP
    INSERT INTO public.account_members (account_id, user_id, role) VALUES (v_account_a, v_rec.uid, 'member') RETURNING id INTO v_member;
    INSERT INTO public.account_member_roles (account_id, member_id, role) VALUES (v_account_a, v_member, v_rec.role);
  END LOOP;

  SELECT id INTO v_x FROM public.branches WHERE account_id = v_account_a ORDER BY created_at LIMIT 1;
  SELECT id INTO v_branch_b FROM public.branches WHERE account_id = v_account_b ORDER BY created_at LIMIT 1;
  INSERT INTO public.branches (account_id, name, is_active, status, opened_at, created_at)
  VALUES (v_account_a, 'Gate PaR Y', TRUE, 'active', now(), now() + interval '1 minute') RETURNING id INTO v_y;
  INSERT INTO public.branches (account_id, name, is_active, status, opened_at, created_at)
  VALUES (v_account_a, 'Gate PaR inactiva', FALSE, 'active', now(), now() + interval '2 minutes') RETURNING id INTO v_inactive;
  INSERT INTO public.branches (account_id, name, is_active, status, opened_at, created_at)
  VALUES (v_account_a, 'Gate PaR cerrada', TRUE, 'closed', now(), now() + interval '3 minutes') RETURNING id INTO v_closed;

  SELECT id INTO v_pm_cash FROM public.payment_methods
   WHERE account_id = v_account_a AND kind = 'cash' AND is_active AND deleted_at IS NULL ORDER BY sort_order LIMIT 1;
  SELECT id INTO v_pm_credit FROM public.payment_methods
   WHERE account_id = v_account_a AND kind = 'credit' AND is_active AND deleted_at IS NULL ORDER BY sort_order LIMIT 1;

  INSERT INTO public.clients (user_id, account_id, name, phone) VALUES (v_owner_a, v_account_a, 'Cliente Gate PaR', '2615550404') RETURNING id INTO v_c1;
  INSERT INTO public.clients (user_id, account_id, name) VALUES (v_owner_a, v_account_a, 'Cliente PaR Se Va') RETURNING id INTO v_c_gone;
  INSERT INTO public.clients (user_id, account_id, name) VALUES (v_owner_b, v_account_b, 'Cliente PaR B') RETURNING id INTO v_client_b;

  INSERT INTO public.units_of_measure (account_id, name, symbol, type, factor, is_system)
  VALUES (v_account_a, 'Unidad PaR', 'u', 'unit', 1, false) RETURNING id INTO v_u;
  INSERT INTO public.units_of_measure (account_id, name, symbol, type, factor, is_system)
  VALUES (v_account_a, 'Docena PaR', 'doc', 'unit', 12, false) RETURNING id INTO v_dozen;

  INSERT INTO public.products (user_id, account_id, name, sku, cost, price, base_unit_id)
  VALUES (v_owner_a, v_account_a, 'Gate PaR P1', 'PAR-P1', 100, 1000, v_u) RETURNING id INTO v_p1;
  INSERT INTO public.products (user_id, account_id, name, sku, cost, price, base_unit_id)
  VALUES (v_owner_a, v_account_a, 'Gate PaR P2', 'PAR-P2', 50, 500, v_u) RETURNING id INTO v_p2;
  INSERT INTO public.products (user_id, account_id, name, sku, cost, price, base_unit_id)
  VALUES (v_owner_a, v_account_a, 'Gate PaR Docenas', 'PAR-DOC', 10, 100, v_u) RETURNING id INTO v_pdoz;
  INSERT INTO public.products (user_id, account_id, name, sku, cost, price, base_unit_id)
  VALUES (v_owner_a, v_account_a, 'Gate PaR Baja', 'PAR-DEAD', 20, 200, v_u) RETURNING id INTO v_pdead;
  INSERT INTO public.products (user_id, account_id, name, sku, cost, price, base_unit_id)
  VALUES (v_owner_a, v_account_a, 'Gate PaR Padre', 'PAR-PADRE', 20, 200, v_u) RETURNING id INTO v_pparent;
  INSERT INTO public.products (user_id, account_id, name, sku, cost, price)
  VALUES (v_owner_b, v_account_b, 'Gate PaR B', 'PAR-B', 10, 100) RETURNING id INTO v_product_b;

  PERFORM public.c21_apply_branch_stock_delta(v_account_a, v_p1,      v_x, 100);
  PERFORM public.c21_apply_branch_stock_delta(v_account_a, v_p2,      v_x, 50);
  PERFORM public.c21_apply_branch_stock_delta(v_account_a, v_pdoz,    v_x, 30);
  PERFORM public.c21_apply_branch_stock_delta(v_account_a, v_pdead,   v_x, 10);
  PERFORM public.c21_apply_branch_stock_delta(v_account_a, v_pparent, v_x, 10);
  PERFORM public.c21_apply_branch_stock_delta(v_account_a, v_p1,      v_y, 5);
  PERFORM public.c21_apply_branch_stock_delta(v_account_b, v_product_b, v_branch_b, 10);

  PERFORM pg_temp.pr_as(v_owner_b);
  v_q_b := pg_temp.pr_quote(v_client_b, jsonb_build_array(pg_temp.pr_line(v_product_b, 1, 100, 100)));
  PERFORM pg_temp.pr_as(v_seller);

  -- ═════════════════════════════════════════════ (a) camino feliz ═══
  v_q := pg_temp.pr_quote(v_c1, jsonb_build_array(pg_temp.pr_line(v_p1, 3, 1000, 3000)), true, v_x);
  v_s := pg_temp.pr_stock(v_p1, v_x);
  SELECT count(*) INTO v_n FROM public.events WHERE account_id = v_account_a;
  v_before := pg_temp.pr_effects(v_account_a);
  v_r := pg_temp.pr_convert(v_tag || 'ok', v_q, 1, v_x, 'Calle Falsa 123', 'Entrega de mañana');
  IF v_r NOT LIKE 'OK|%' THEN
    v_failures := v_failures || ('FAIL (a): la conversión feliz falló: ' || v_r);
  ELSE
    v_j := substr(v_r, 4)::jsonb;
    v_dn := (v_j->>'id')::uuid;
    IF v_j->>'status' <> 'issued' OR (v_j->>'replayed')::boolean OR v_j->>'number' IS NULL THEN
      v_failures := v_failures || ('FAIL (a): respuesta inesperada ' || (v_j->>'status') || ' replayed=' || (v_j->>'replayed') || ' number=' || COALESCE(v_j->>'number','NULL'));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.delivery_notes WHERE id = v_dn AND source_quote_id = v_q
                     AND direction = 'sale' AND client_id = v_c1 AND branch_id = v_x
                     AND delivery_address = 'Calle Falsa 123' AND notes = 'Entrega de mañana'
                     AND total = 3000 AND created_by = v_seller) THEN
      v_failures := v_failures || 'FAIL (a): el remito no quedó enlazado con los datos del presupuesto'::text;
    END IF;
    IF pg_temp.pr_stock(v_p1, v_x) <> v_s - 3 THEN
      v_failures := v_failures || format('FAIL (a): stock %s -> %s (se esperaba -3 una sola vez)', v_s, pg_temp.pr_stock(v_p1, v_x));
    END IF;
    IF (SELECT status FROM public.quotes WHERE id = v_q) <> 'delivered'
       OR (SELECT revision FROM public.quotes WHERE id = v_q) <> 1 THEN
      v_failures := v_failures || 'FAIL (a): el presupuesto no quedó delivered con la misma versión'::text;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.document_status_history WHERE document_type = 'quote' AND document_id = v_q
                     AND from_status = 'sent' AND to_status = 'delivered' AND performed_by = v_seller)
       OR NOT EXISTS (SELECT 1 FROM public.document_status_history WHERE document_type = 'delivery_note_sale'
                     AND document_id = v_dn AND from_status IS NULL AND to_status = 'issued') THEN
      v_failures := v_failures || 'FAIL (a): falta historial del presupuesto o del remito'::text;
    END IF;
    v_after := pg_temp.pr_effects(v_account_a);
    IF split_part(v_after, ' sales_orders=', 2) <> split_part(v_before, ' sales_orders=', 2) THEN
      v_failures := v_failures || ('FAIL (a): la conversión tocó orden/venta/caja/banco/cuenta corriente/eventos: ' || v_before || ' vs ' || v_after);
    END IF;
  END IF;

  -- ═════════════════════════════════════════════ (b) precios, unidades, snapshots ═══
  v_q_multi := pg_temp.pr_quote(v_c1, jsonb_build_array(
    pg_temp.pr_line(v_p1, 2, 900, 1800),                  -- descuento ya incluido
    pg_temp.pr_line(v_pdoz, 2, 1100, 2200, v_dozen),      -- unidad distinta de la base
    pg_temp.pr_line(v_p1, 1, 850, 850)), false, v_x);     -- mismo producto en 2 líneas
  -- El catálogo cambia DESPUÉS de cotizar: nombre/SKU del presupuesto, costo del día.
  PERFORM pg_temp.pr_as(v_owner_a);
  UPDATE public.products SET name = 'Gate PaR P1 renombrado', sku = 'PAR-P1-X', price = 5000, cost = 130 WHERE id = v_p1;
  PERFORM pg_temp.pr_as(v_seller);
  v_s := pg_temp.pr_stock(v_p1, v_x);
  v_r := pg_temp.pr_convert(v_tag || 'multi', v_q_multi, 1, v_x);
  IF v_r NOT LIKE 'OK|%' THEN
    v_failures := v_failures || ('FAIL (b): conversión multilínea falló: ' || v_r);
  ELSE
    v_dn2 := (substr(v_r, 4)::jsonb->>'id')::uuid;
    IF (SELECT count(*) FROM public.delivery_note_items WHERE delivery_note_id = v_dn2) <> 3
       OR (SELECT total FROM public.delivery_notes WHERE id = v_dn2) <> 4850
       OR (SELECT notes FROM public.delivery_notes WHERE id = v_dn2) IS NOT NULL THEN
      v_failures := v_failures || 'FAIL (b): líneas, total o notas inesperadas (las notas del presupuesto no se copian)'::text;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.delivery_note_items WHERE delivery_note_id = v_dn2 AND line_no = 1
                     AND price = 900 AND subtotal = 1800 AND name_snapshot = 'Gate PaR P1' AND sku_snapshot = 'PAR-P1'
                     AND unit_cost_snapshot = 130) THEN
      v_failures := v_failures || 'FAIL (b): la línea 1 no conservó precio/nombre/SKU del presupuesto con costo del día'::text;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.delivery_note_items WHERE delivery_note_id = v_dn2 AND line_no = 2
                     AND unit_id = v_dozen AND quantity = 2 AND quantity_base = 24 AND price = 1100) THEN
      v_failures := v_failures || 'FAIL (b): la unidad docena no quedó normalizada (2 doc = 24 u)'::text;
    END IF;
    IF pg_temp.pr_stock(v_p1, v_x) <> v_s - 3 THEN
      v_failures := v_failures || format('FAIL (b): las dos líneas de P1 deben descontar 3 juntas (%s -> %s)', v_s, pg_temp.pr_stock(v_p1, v_x));
    END IF;
    IF pg_temp.pr_stock(v_pdoz, v_x) <> 6 THEN
      v_failures := v_failures || format('FAIL (b): stock docenas 30 - 24 = 6, quedó %s', pg_temp.pr_stock(v_pdoz, v_x));
    END IF;
  END IF;

  -- Dos líneas del mismo producto que sólo juntas exceden el stock.
  v_q_stock := pg_temp.pr_quote(v_c1, jsonb_build_array(
    pg_temp.pr_line(v_p1, 3, 100, 300), pg_temp.pr_line(v_p1, 3, 100, 300)), true, v_y);
  v_before := pg_temp.pr_effects(v_account_a);
  v_r := pg_temp.pr_convert(v_tag || 'sumstock', v_q_stock, 1, v_y);  -- Y tiene 5
  IF v_r NOT LIKE 'ERR|P0409|stock_insuficiente%' OR pg_temp.pr_effects(v_account_a) <> v_before THEN
    v_failures := v_failures || ('FAIL (b): dos líneas que juntas exceden el stock: ' || v_r);
  END IF;

  -- ═════════════════════════════════════════════ (c) rechazos sin efectos ═══
  PERFORM pg_temp.pr_as(v_owner_a);
  v_q_serv := pg_temp.pr_quote(v_c1, jsonb_build_array(pg_temp.pr_line(v_p2, 1, 10, 10), pg_temp.pr_service('Instalación')));
  v_q_gone := pg_temp.pr_quote(v_c_gone, jsonb_build_array(pg_temp.pr_line(v_p2, 1, 10, 10)));
  v_q_dead := pg_temp.pr_quote(v_c1, jsonb_build_array(pg_temp.pr_line(v_pdead, 1, 10, 10)));
  v_q_parent := pg_temp.pr_quote(v_c1, jsonb_build_array(pg_temp.pr_line(v_pparent, 1, 10, 10)));
  v_q_exp := pg_temp.pr_quote(v_c1, jsonb_build_array(pg_temp.pr_line(v_p2, 1, 10, 10)));
  v_q_draft := pg_temp.pr_quote(v_c1, jsonb_build_array(pg_temp.pr_line(v_p2, 1, 10, 10)), false);
  v_q3 := pg_temp.pr_quote(v_c1, jsonb_build_array(pg_temp.pr_line(v_p2, 1, 10, 10)));
  PERFORM public.rpc_transition_quote(v_q3, 'rejected', 'Gate PaR: rechazado');
  PERFORM public.c21_apply_branch_stock_delta(v_account_a, v_pdead, v_x, -10);  -- RN-B4: la baja exige stock 0
  UPDATE public.products SET deleted_at = now() WHERE id = v_pdead;
  INSERT INTO public.products (user_id, account_id, name, sku, cost, price, parent_id, is_variant)
  VALUES (v_owner_a, v_account_a, 'Gate PaR Variante', 'PAR-VAR', 1, 2, v_pparent, true);
  UPDATE public.clients SET deleted_at = now() WHERE id = v_c_gone;
  UPDATE public.quotes SET valid_until = public.reporting_local_today() - 1 WHERE id = v_q_exp;

  v_before := pg_temp.pr_effects(v_account_a);
  FOR v_rec IN
    SELECT * FROM (VALUES
      ('otra cuenta',       v_owner_a, v_q_b,      1, v_x,        'P0404|quote_not_found'),
      ('inexistente',       v_owner_a, gen_random_uuid(), 1, v_x,  'P0404|quote_not_found'),
      ('rol cashier',       v_cashier, v_q_draft,  1, v_x,        'P0403|insufficient_role'),
      ('rol stock',         v_stocker, v_q_draft,  1, v_x,        'P0403|insufficient_role'),
      ('rechazado',         v_owner_a, v_q3,       1, v_x,        'P0409|quote_invalid_state'),
      ('ya con remito',     v_owner_a, v_q,        1, v_x,        'P0409|quote_invalid_state'),
      ('vencido',           v_owner_a, v_q_exp,    1, v_x,        'P0409|quote_expired'),
      ('versión vieja',     v_owner_a, v_q_draft,  7, v_x,        'P0409|quote_changed'),
      ('línea de servicio', v_owner_a, v_q_serv,   1, v_x,        'P0400|quote_has_service_lines'),
      ('cliente de baja',   v_owner_a, v_q_gone,   1, v_x,        'P0404|quote_client_unavailable'),
      ('producto de baja',  v_owner_a, v_q_dead,   1, v_x,        'P0404|quote_product_unavailable'),
      ('producto padre',    v_owner_a, v_q_parent, 1, v_x,        'P0400|product_is_parent'),
      ('sin sucursal',      v_owner_a, v_q_draft,  1, NULL::uuid, 'P0400|delivery_note_branch_required'),
      ('sucursal ajena',    v_owner_a, v_q_draft,  1, v_branch_b, 'P0404|branch_not_found'),
      ('sucursal inactiva', v_owner_a, v_q_draft,  1, v_inactive, 'P0404|branch_not_found'),
      ('sucursal cerrada',  v_owner_a, v_q_draft,  1, v_closed,   'P0422|branch_closed'),
      ('sin stock',         v_owner_a, v_q_stock,  1, v_y,        'P0409|stock_insuficiente'),
      ('sin versión',       v_owner_a, v_q_draft,  NULL::integer, v_x, 'P0400|quote_revision_required')
    ) t(label, uid, quote, rev, branch, expected)
  LOOP
    PERFORM pg_temp.pr_as(v_rec.uid);
    v_r := pg_temp.pr_convert(v_tag || 'rej-' || v_rec.label, v_rec.quote, v_rec.rev, v_rec.branch);
    IF v_r NOT LIKE ('ERR|' || v_rec.expected || '%') THEN
      v_failures := v_failures || format('FAIL (c) %s: esperaba %s, obtuvo %s', v_rec.label, v_rec.expected, v_r);
    END IF;
  END LOOP;
  PERFORM pg_temp.pr_as(v_owner_a);
  v_r := pg_temp.pr_convert(NULL, v_q_draft, 1, v_x);
  IF v_r NOT LIKE 'ERR|P0400|%' THEN
    v_failures := v_failures || ('FAIL (c) sin clave: ' || v_r);
  END IF;
  PERFORM pg_temp.pr_as(NULL);
  v_r := pg_temp.pr_convert(v_tag || 'anon', v_q_draft, 1, v_x);
  IF v_r NOT LIKE 'ERR|42501|%' THEN
    v_failures := v_failures || ('FAIL (c) sin sesión: ' || v_r);
  END IF;
  PERFORM pg_temp.pr_as(v_owner_a);
  v_after := pg_temp.pr_effects(v_account_a);
  IF v_after <> v_before THEN
    v_failures := v_failures || ('FAIL (c): un rechazo dejó efectos: ' || v_before || ' -> ' || v_after);
  END IF;

  -- admin y dueño también convierten (vendedor ya cubierto en (a)).
  PERFORM pg_temp.pr_as(v_admin);
  v_q2 := pg_temp.pr_quote(v_c1, jsonb_build_array(pg_temp.pr_line(v_p2, 1, 500, 500)), false, v_x);
  v_r := pg_temp.pr_convert(v_tag || 'admin', v_q2, 1, v_x);
  IF v_r NOT LIKE 'OK|%' THEN
    v_failures := v_failures || ('FAIL (c) admin debe poder convertir: ' || v_r);
  ELSIF NOT EXISTS (SELECT 1 FROM public.document_status_history WHERE document_type = 'quote' AND document_id = v_q2
                      AND from_status = 'draft' AND to_status = 'delivered') THEN
    v_failures := v_failures || 'FAIL (c) falta el historial draft -> delivered'::text;
  END IF;

  -- ═════════════════════════════════════════════ (d) idempotencia ═══
  PERFORM pg_temp.pr_as(v_seller);
  v_before := pg_temp.pr_effects(v_account_a);
  v_r := pg_temp.pr_convert(v_tag || 'ok', v_q, 1, v_x, 'Otro domicilio');
  IF v_r NOT LIKE 'OK|%' OR (substr(v_r, 4)::jsonb->>'id')::uuid IS DISTINCT FROM v_dn
     OR NOT (substr(v_r, 4)::jsonb->>'replayed')::boolean OR pg_temp.pr_effects(v_account_a) <> v_before THEN
    v_failures := v_failures || ('FAIL (d): la repetición no devolvió el mismo remito sin efectos: ' || v_r);
  END IF;
  -- Clave usada en otro presupuesto (el usuario es el mismo).
  v_q3 := pg_temp.pr_quote(v_c1, jsonb_build_array(pg_temp.pr_line(v_p2, 1, 500, 500)), true, v_x);
  v_before := pg_temp.pr_effects(v_account_a);
  v_r := pg_temp.pr_convert(v_tag || 'ok', v_q3, 1, v_x);
  IF v_r NOT LIKE 'ERR|P0409|idempotency_key_conflict%' OR pg_temp.pr_effects(v_account_a) <> v_before THEN
    v_failures := v_failures || ('FAIL (d): clave de otro presupuesto: ' || v_r);
  END IF;
  -- Clave usada en un remito cargado a mano.
  v_j := public.rpc_create_sale_delivery_note(v_tag || 'manual', v_c1, v_x, NULL, NULL,
           jsonb_build_array(jsonb_build_object('product_id', v_p2, 'quantity', 1, 'price', 500, 'subtotal', 500)));
  v_dn_manual := (v_j->>'id')::uuid;
  v_before := pg_temp.pr_effects(v_account_a);
  v_r := pg_temp.pr_convert(v_tag || 'manual', v_q3, 1, v_x);
  IF v_r NOT LIKE 'ERR|P0409|idempotency_key_conflict%' OR pg_temp.pr_effects(v_account_a) <> v_before THEN
    v_failures := v_failures || ('FAIL (d): clave de un remito a mano: ' || v_r);
  END IF;
  IF (SELECT source_quote_id FROM public.delivery_notes WHERE id = v_dn_manual) IS NOT NULL THEN
    v_failures := v_failures || 'FAIL (d): el remito a mano quedó con presupuesto'::text;
  END IF;

  -- ═════════════════════════════════════════════ (e) delivered está cerrado ═══
  PERFORM pg_temp.pr_as(v_owner_a);
  v_before := pg_temp.pr_effects(v_account_a);
  v_txt := pg_temp.pr_err(format('SELECT public.rpc_update_quote(%L::uuid, 1, %L::uuid, %L::uuid, %L::date, NULL, %L::jsonb)',
             v_q, v_c1, v_x, public.reporting_local_today() + 10,
             jsonb_build_array(pg_temp.pr_line(v_p1, 1, 1, 1))));
  IF v_txt NOT LIKE 'P0423 quote_locked_delivered%' THEN
    v_failures := v_failures || ('FAIL (e): editar un delivered: ' || v_txt);
  END IF;
  v_txt := pg_temp.pr_err(format('SELECT public.rpc_transition_quote(%L::uuid, ''rejected'', ''x'')', v_q));
  IF v_txt NOT LIKE 'P0409 quote_invalid_state%' THEN
    v_failures := v_failures || ('FAIL (e): rechazar un delivered: ' || v_txt);
  END IF;
  v_txt := pg_temp.pr_err(format('SELECT public.rpc_convert_quote_to_sale(%L, %L::uuid, 1, %L::uuid)',
             v_tag || 'sale-of-delivered', v_q, v_pm_credit));
  IF v_txt NOT LIKE 'P0409 quote_invalid_state%' THEN
    v_failures := v_failures || ('FAIL (e): convertir en venta un delivered: ' || v_txt);
  END IF;
  IF pg_temp.pr_effects(v_account_a) <> v_before THEN
    v_failures := v_failures || 'FAIL (e): un intento sobre delivered dejó efectos'::text;
  END IF;
  -- El barrido de vencimientos no lo toca.
  UPDATE public.quotes SET valid_until = public.reporting_local_today() - 30 WHERE id = v_q;
  PERFORM public._expire_overdue_quotes();
  IF (SELECT status FROM public.quotes WHERE id = v_q) <> 'delivered' THEN
    v_failures := v_failures || 'FAIL (e): el barrido venció un presupuesto con remito'::text;
  END IF;
  IF (public._quote_payload(v_q)->>'is_expired')::boolean THEN
    v_failures := v_failures || 'FAIL (e): un presupuesto con remito figura como vencido'::text;
  END IF;
  UPDATE public.quotes SET valid_until = public.reporting_local_today() + 10 WHERE id = v_q;

  -- ═════════════════════════════════════════════ (f) anular reabre ═══
  -- (f1) sent_at no nulo -> sent; con el motivo y el actor; stock repuesto.
  v_s := pg_temp.pr_stock(v_p1, v_x);
  PERFORM pg_temp.pr_as(v_admin);
  v_txt := pg_temp.pr_err(format('SELECT public.rpc_cancel_delivery_note(%L::uuid, 1, ''Gate PaR: se equivocó'')', v_dn));
  IF v_txt <> 'OK' THEN
    v_failures := v_failures || ('FAIL (f1): anular falló: ' || v_txt);
  ELSE
    IF (SELECT status FROM public.quotes WHERE id = v_q) <> 'sent'
       OR (SELECT revision FROM public.quotes WHERE id = v_q) <> 1 THEN
      v_failures := v_failures || 'FAIL (f1): un presupuesto enviado debe volver a sent sin cambiar la versión'::text;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.document_status_history WHERE document_type = 'quote' AND document_id = v_q
                     AND from_status = 'delivered' AND to_status = 'sent' AND performed_by = v_admin
                     AND reason = 'Gate PaR: se equivocó') THEN
      v_failures := v_failures || 'FAIL (f1): falta el historial de reapertura con actor y motivo'::text;
    END IF;
    IF pg_temp.pr_stock(v_p1, v_x) <> v_s + 3 THEN
      v_failures := v_failures || 'FAIL (f1): anular no repuso el stock'::text;
    END IF;
    -- Segundo remito posible y el anulado conserva el enlace.
    PERFORM pg_temp.pr_as(v_seller);
    v_r := pg_temp.pr_convert(v_tag || 'second', v_q, 1, v_x);
    IF v_r NOT LIKE 'OK|%' THEN
      v_failures := v_failures || ('FAIL (f1): el segundo remito fue rechazado: ' || v_r);
    ELSE
      v_dn2 := (substr(v_r, 4)::jsonb->>'id')::uuid;
      IF (SELECT count(*) FROM public.delivery_notes WHERE source_quote_id = v_q) <> 2 THEN
        v_failures := v_failures || 'FAIL (f1): se esperaban 2 remitos con el mismo origen (uno anulado)'::text;
      END IF;
      -- (d) repetición después de anular: la clave vieja devuelve el anulado.
      v_r2 := pg_temp.pr_convert(v_tag || 'ok', v_q, 1, v_x);
      IF v_r2 NOT LIKE 'OK|%' OR (substr(v_r2, 4)::jsonb->>'id')::uuid IS DISTINCT FROM v_dn
         OR substr(v_r2, 4)::jsonb->>'status' <> 'canceled' THEN
        v_failures := v_failures || ('FAIL (d): la repetición tras anular no devolvió el remito anulado: ' || v_r2);
      END IF;
    END IF;
  END IF;

  -- (f2) sent_at nulo -> draft, y ya no se puede eliminar.
  PERFORM pg_temp.pr_as(v_owner_a);
  PERFORM public.rpc_cancel_delivery_note((SELECT id FROM public.delivery_notes WHERE source_quote_id = v_q2 AND status = 'issued'),
                                          1, 'Gate PaR: borrador');
  IF (SELECT status FROM public.quotes WHERE id = v_q2) <> 'draft' OR (SELECT sent_at FROM public.quotes WHERE id = v_q2) IS NOT NULL THEN
    v_failures := v_failures || 'FAIL (f2): un presupuesto nunca enviado debe volver a draft'::text;
  END IF;
  v_txt := pg_temp.pr_err(format('SELECT public.rpc_delete_quote(%L::uuid)', v_q2));
  IF v_txt NOT LIKE 'P0409 quote_not_deletable%' THEN
    v_failures := v_failures || ('FAIL (f2): borrar un draft con remito anulado: ' || v_txt);
  END IF;
  v_txt := pg_temp.pr_err(format('SELECT public.rpc_delete_quote(%L::uuid)', v_q_draft));
  IF v_txt <> 'OK' THEN
    v_failures := v_failures || ('FAIL (f2): un draft sin remitos se sigue borrando: ' || v_txt);
  END IF;

  -- (f3) anular un remito cargado a mano no toca presupuestos.
  SELECT string_agg(id::text || status, ',' ORDER BY id) INTO v_before FROM public.quotes WHERE account_id = v_account_a;
  PERFORM public.rpc_cancel_delivery_note(v_dn_manual, 1, 'Gate PaR: manual');
  SELECT string_agg(id::text || status, ',' ORDER BY id) INTO v_after FROM public.quotes WHERE account_id = v_account_a;
  IF v_before <> v_after THEN
    v_failures := v_failures || 'FAIL (f3): anular un remito sin presupuesto cambió presupuestos'::text;
  END IF;

  -- ═════════════════════════════════════════════ (g) cadena completa ═══
  v_q_chain := pg_temp.pr_quote(v_c1, jsonb_build_array(pg_temp.pr_line(v_p2, 4, 450, 1800)), true, v_x);
  v_s := pg_temp.pr_stock(v_p2, v_x);
  v_r := pg_temp.pr_convert(v_tag || 'chain', v_q_chain, 1, v_x);
  IF v_r NOT LIKE 'OK|%' THEN
    v_failures := v_failures || ('FAIL (g): conversión de la cadena: ' || v_r);
  ELSE
    v_dn := (substr(v_r, 4)::jsonb->>'id')::uuid;
    -- El remito se edita (entrega 3 de 4): manda el remito.
    v_txt := pg_temp.pr_err(format('SELECT public.rpc_update_delivery_note(%L::uuid, 1, %L::uuid, %L::uuid, NULL, NULL, %L::jsonb)',
               v_dn, v_c1, v_x, jsonb_build_array(jsonb_build_object('product_id', v_p2, 'quantity', 3, 'price', 450, 'subtotal', 1350))));
    IF v_txt <> 'OK' THEN
      v_failures := v_failures || ('FAIL (g): no se pudo editar el remito: ' || v_txt);
    END IF;
    IF (SELECT status FROM public.quotes WHERE id = v_q_chain) <> 'delivered'
       OR (SELECT count(*) FROM public.quote_items WHERE quote_id = v_q_chain AND quantity = 4) <> 1 THEN
      v_failures := v_failures || 'FAIL (g): el presupuesto debe quedar como constancia de lo cotizado'::text;
    END IF;
    v_j := public.rpc_convert_delivery_note_to_sale(v_tag || 'chain-sale', v_dn, 2, v_pm_credit, NULL, NULL, NULL);
    v_order := (v_j->>'sales_order_id')::uuid;
    v_op := (v_j->>'operation_id')::uuid;
    IF pg_temp.pr_stock(v_p2, v_x) <> v_s - 3 THEN
      v_failures := v_failures || format('FAIL (g): la cadena debe descontar 3 una sola vez (%s -> %s)', v_s, pg_temp.pr_stock(v_p2, v_x));
    END IF;
    IF (SELECT total FROM public.sales_orders WHERE id = v_order) <> 1350 THEN
      v_failures := v_failures || 'FAIL (g): la venta debe tomar el remito editado, no el presupuesto'::text;
    END IF;
    IF (SELECT status FROM public.quotes WHERE id = v_q_chain) <> 'delivered' THEN
      v_failures := v_failures || 'FAIL (g): el presupuesto cambió al convertir el remito'::text;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.sales_orders so JOIN public.delivery_notes dn ON dn.id = so.source_delivery_note_id
                    WHERE so.id = v_order AND dn.source_quote_id = v_q_chain) THEN
      v_failures := v_failures || 'FAIL (g): no se llega a la venta desde el presupuesto por el remito'::text;
    END IF;
    -- Borrar la venta deja el presupuesto delivered y el remito vigente.
    v_txt := pg_temp.pr_err(format('SELECT public.rpc_delete_sale_operation(NULL, %L::uuid, NULL)', v_op));
    IF v_txt <> 'OK' THEN
      v_failures := v_failures || ('FAIL (g): borrar la venta: ' || v_txt);
    ELSIF (SELECT status FROM public.quotes WHERE id = v_q_chain) <> 'delivered'
       OR (SELECT status FROM public.delivery_notes WHERE id = v_dn) <> 'issued' THEN
      v_failures := v_failures || 'FAIL (g): borrar la venta debe dejar el presupuesto delivered y el remito issued'::text;
    END IF;
  END IF;

  -- Índice único parcial y CHECK de sentido contra escritura directa.
  v_txt := pg_temp.pr_err(format(
    'INSERT INTO public.delivery_notes (id, account_id, direction, branch_id, client_id, status, issued_on, total, created_by, source_quote_id) '
    'VALUES (gen_random_uuid(), %L, ''sale'', %L, %L, ''issued'', current_date, 0, %L, %L)', v_account_a, v_x, v_c1, v_owner_a, v_q_chain));
  IF v_txt NOT LIKE '23505 %' THEN
    v_failures := v_failures || ('FAIL (g): un segundo remito vigente del mismo presupuesto debe violar el índice único: ' || v_txt);
  END IF;
  INSERT INTO public.suppliers (account_id, name) VALUES (v_account_a, 'Proveedor Gate PaR');
  v_txt := pg_temp.pr_err(format(
    'INSERT INTO public.delivery_notes (id, account_id, direction, branch_id, supplier_id, status, issued_on, total, created_by, source_quote_id) '
    'VALUES (gen_random_uuid(), %L, ''purchase'', %L, (SELECT id FROM public.suppliers WHERE account_id = %L LIMIT 1), ''canceled'', current_date, 0, %L, %L)',
    v_account_a, v_x, v_account_a, v_owner_a, v_q_chain));
  IF v_txt NOT LIKE '23514 %' THEN
    v_failures := v_failures || ('FAIL (g): un remito de compra con presupuesto de origen debe violar el CHECK: ' || v_txt);
  END IF;

  -- ACLs de la RPC nueva y del núcleo.
  IF to_regprocedure('public.rpc_convert_quote_to_delivery_note(text,uuid,integer,uuid,text,text)') IS NULL THEN
    v_failures := v_failures || 'FAIL (g): no existe la RPC con la firma de D6'::text;
  ELSE
    IF has_function_privilege('anon', 'public.rpc_convert_quote_to_delivery_note(text,uuid,integer,uuid,text,text)', 'EXECUTE')
       OR NOT has_function_privilege('authenticated', 'public.rpc_convert_quote_to_delivery_note(text,uuid,integer,uuid,text,text)', 'EXECUTE') THEN
      v_failures := v_failures || 'FAIL (g): ACL de la RPC (anon sin EXECUTE, authenticated con)'::text;
    END IF;
  END IF;
  IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
       WHERE n.nspname = 'public' AND p.proname = '_delivery_note_issue_sale_core') <> 1 THEN
    v_failures := v_failures || 'FAIL (g): falta el núcleo compartido (una sola definición)'::text;
  ELSIF EXISTS (SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                 CROSS JOIN (VALUES ('anon'), ('authenticated')) r(role)
                 WHERE n.nspname = 'public' AND p.proname = '_delivery_note_issue_sale_core'
                   AND has_function_privilege(r.role, p.oid, 'EXECUTE')) THEN
    v_failures := v_failures || 'FAIL (g): el núcleo es ejecutable por anon/authenticated'::text;
  END IF;

  PERFORM pg_temp.pr_as(NULL);

  -- ═════════════════════════════════════════════ cleanup + residuo cero ═══
  SELECT array_agg(DISTINCT account_id) INTO v_accounts
  FROM public.account_members WHERE user_id = ANY (v_users);
  v_accounts := ARRAY(SELECT unnest(COALESCE(v_accounts, ARRAY[]::uuid[])) UNION SELECT v_account_a UNION SELECT v_account_b);

  SET session_replication_role = replica;
  DELETE FROM public.cash_movements WHERE session_id IN (
    SELECT cs.id FROM public.cash_sessions cs JOIN public.cashboxes cb ON cb.id = cs.cashbox_id
    JOIN public.branches b ON b.id = cb.branch_id WHERE b.account_id = ANY (v_accounts));
  DELETE FROM public.cash_sessions WHERE cashbox_id IN (
    SELECT cb.id FROM public.cashboxes cb JOIN public.branches b ON b.id = cb.branch_id WHERE b.account_id = ANY (v_accounts));
  DELETE FROM public.cashboxes WHERE branch_id IN (SELECT id FROM public.branches WHERE account_id = ANY (v_accounts));
  DELETE FROM public.operation_idempotency WHERE user_id = ANY (v_users);
  FOR v_table IN
    SELECT c.table_name FROM information_schema.columns c
    JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name AND t.table_type = 'BASE TABLE'
    WHERE c.table_schema = 'public' AND c.column_name = 'account_id' AND c.table_name <> 'accounts'
  LOOP
    EXECUTE format('DELETE FROM public.%I WHERE account_id = ANY ($1)', v_table) USING v_accounts;
  END LOOP;
  DELETE FROM public.accounts WHERE id = ANY (v_accounts);
  DELETE FROM public.profiles WHERE id = ANY (v_users);
  DELETE FROM auth.users WHERE id = ANY (v_users);
  SET session_replication_role = DEFAULT;

  IF EXISTS (SELECT 1 FROM public.quotes WHERE account_id = ANY (v_accounts))
     OR EXISTS (SELECT 1 FROM public.delivery_notes WHERE account_id = ANY (v_accounts))
     OR EXISTS (SELECT 1 FROM public.accounts WHERE id = ANY (v_accounts))
     OR EXISTS (SELECT 1 FROM auth.users WHERE id = ANY (v_users)) THEN
    v_failures := v_failures || 'FAIL cleanup: quedó residuo de las cuentas del gate'::text;
  END IF;

  IF COALESCE(array_length(v_failures, 1), 0) > 0 THEN
    RAISE EXCEPTION E'GATE PRESUPUESTO-A-REMITO FAILED (%):\n  %', array_length(v_failures, 1), array_to_string(v_failures, E'\n  ');
  END IF;
  RAISE NOTICE 'GATE PRESUPUESTO-A-REMITO PASSED: conversión, snapshots, rechazos, idempotencia, delivered cerrado, reapertura y cadena completa (residuo cero).';
END
$gate$;
