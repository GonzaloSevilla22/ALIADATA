-- =============================================================================
-- GATE: test_kpi_nc_compensaciones.sql
-- CHANGE: kpi-nc-compensaciones
--
-- Editar o borrar una venta a credito escribe una COMPENSACION (`credit_note`) en la cuenta corriente. Los reportes
-- la restaban como si fuera una devolucion, y `sales` ya refleja la edicion o el borrado: la venta se descontaba dos
-- veces. EJECUTA las RPCs reales y asserta:
--   (2.2)  edicion: las cuatro RPCs dan el importe vigente y el helper de NC da 0
--   (2.3)  borrado: idem
--   (2.4)  POS a credito editada y borrada: la compensacion referencia la sales_orders (la referencia NO distingue)
--   (2.5)  una nota de credito REAL sigue restando y atribuyendose a su sucursal
--   (2.6)  «Cobrado» no cambia por corregir una venta a credito; NULL con filtro de sucursal
--   (2.7)  «Cobrado» entre meses: el cargo se imputa al mes del PRIMER cargo de la operacion
--   (2.8)  la marca en el ledger de proveedor y el CHECK
--   (2.9)  saldo, huella neta y aging no cambian
--   (2.10) estructura: regla de NC en un solo lugar, una definicion por funcion, ACLs
--
-- Una transaccion con ROLLBACK; cada escenario arranca del fixture (SAVEPOINT) y el ultimo bloque asserta el cleanup.
-- Todas las filas de una transaccion comparten now(): `pg_temp.pin()` las fija al mediodia UTC del dia local para que
-- la ventana por fecha de la evolucion de ventas no dependa de la hora en que corre el CI.
-- =============================================================================
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE _ev (k text PRIMARY KEY, v uuid);

CREATE FUNCTION pg_temp.id(p_k text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM _ev WHERE k = p_k $$;

CREATE FUNCTION pg_temp.as_user(p_user uuid, p_account uuid) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', p_user::text, 'role', 'authenticated',
     'app_metadata', jsonb_build_object('account_id', p_account::text))::text, true);
END $f$;

CREATE FUNCTION pg_temp.eq(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'GATE KPI-NC FAILED [%]: esperaba <%> y dio <%>', p_label, p_want, p_got;
  END IF;
END $f$;

CREATE FUNCTION pg_temp.n(p numeric) RETURNS text LANGUAGE sql AS $$ SELECT round(p, 2)::text $$;

-- ── Ventanas: mes en curso y mes anterior (fecha argentina) ──────────────────
CREATE FUNCTION pg_temp.cur_start() RETURNS date LANGUAGE sql AS $$ SELECT date_trunc('month', public.reporting_local_today())::date $$;
CREATE FUNCTION pg_temp.prev_start() RETURNS date LANGUAGE sql AS $$ SELECT (pg_temp.cur_start() - interval '1 month')::date $$;
CREATE FUNCTION pg_temp.from_ts() RETURNS timestamptz LANGUAGE sql AS $$ SELECT pg_temp.cur_start()::timestamp AT TIME ZONE 'UTC' $$;
CREATE FUNCTION pg_temp.to_ts() RETURNS timestamptz LANGUAGE sql AS $$ SELECT now() + interval '2 days' $$;
CREATE FUNCTION pg_temp.prev_from_ts() RETURNS timestamptz LANGUAGE sql AS $$ SELECT pg_temp.prev_start()::timestamp AT TIME ZONE 'UTC' $$;
CREATE FUNCTION pg_temp.prev_to_ts() RETURNS timestamptz LANGUAGE sql AS $$ SELECT pg_temp.from_ts() - interval '1 microsecond' $$;

CREATE FUNCTION pg_temp.pin() RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_noon timestamptz := (public.reporting_local_today()::timestamp + interval '12 hours') AT TIME ZONE 'UTC';
BEGIN
  UPDATE public.customer_account_movements SET created_at = v_noon WHERE account_id = pg_temp.id('acc') AND created_at = now();
  UPDATE public.payments_received          SET created_at = v_noon WHERE account_id = pg_temp.id('acc') AND created_at = now();
END $f$;

-- ── Lecturas ─────────────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.kpi(p_branch uuid DEFAULT NULL) RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE r jsonb;
BEGIN
  PERFORM pg_temp.pin();
  SELECT to_jsonb(k) INTO r FROM public.rpc_dashboard_kpi_summary(
    pg_temp.from_ts(), pg_temp.to_ts(), pg_temp.prev_from_ts(), pg_temp.prev_to_ts(), p_branch) k;
  RETURN r;
END $f$;

CREATE FUNCTION pg_temp.collected(p_key text DEFAULT 'collected_revenue', p_branch uuid DEFAULT NULL) RETURNS text
LANGUAGE sql AS $$ SELECT pg_temp.n((pg_temp.kpi(p_branch)->>p_key)::numeric) $$;

CREATE FUNCTION pg_temp.nc(p_branch uuid DEFAULT NULL) RETURNS text LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.pin();
  RETURN pg_temp.n(public.reporting_credit_notes_in_window(pg_temp.id('acc'), pg_temp.from_ts(), pg_temp.to_ts(), p_branch));
END $f$;

-- Los read-models de ingresos del mes en curso, TODOS contra el mismo valor. El comparativo no filtra por sucursal.
CREATE FUNCTION pg_temp.rev(p_label text, p_want numeric, p_branch uuid DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_got text; v_want text := pg_temp.n(p_want); v_kpi jsonb;
BEGIN
  v_kpi := pg_temp.kpi(p_branch);
  SELECT pg_temp.n(total_income) INTO v_got FROM public.get_dashboard_financials(pg_temp.from_ts(), pg_temp.to_ts(), p_branch);
  PERFORM pg_temp.eq(p_label || ' diario', v_got, v_want);
  PERFORM pg_temp.eq(p_label || ' mensual', pg_temp.n((v_kpi->>'invoiced_revenue')::numeric), v_want);
  SELECT pg_temp.n(net_revenue) INTO v_got FROM public.rpc_sales_evolution(
    pg_temp.id('acc'), pg_temp.cur_start(), public.reporting_local_today(), 'day', p_branch, NULL) WHERE period = 'current';
  PERFORM pg_temp.eq(p_label || ' evolucion', v_got, v_want);
  IF p_branch IS NULL THEN
    SELECT pg_temp.n(period_b_revenue) INTO v_got FROM public.rpc_period_comparison(
      pg_temp.prev_start(), pg_temp.cur_start() - 1, pg_temp.cur_start(), public.reporting_local_today() + 1);
    PERFORM pg_temp.eq(p_label || ' comparativo', v_got, v_want);
  END IF;
END $f$;

-- ── Escrituras (RPCs reales) ─────────────────────────────────────────────────
CREATE FUNCTION pg_temp.items(p_amount numeric) RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_array(jsonb_build_object('product_id', pg_temp.id('product'), 'amount', p_amount, 'quantity', 1))
$$;

CREATE FUNCTION pg_temp.sale_ids(p_op uuid) RETURNS uuid[] LANGUAGE sql AS $$
  SELECT array_agg(id ORDER BY id) FROM public.sales WHERE operation_id = p_op
$$;

CREATE FUNCTION pg_temp.mk_sale(p_pm uuid, p_client uuid, p_amount numeric, p_date date DEFAULT NULL,
                                p_session uuid DEFAULT NULL, p_branch uuid DEFAULT NULL) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE r jsonb;
BEGIN
  r := public.rpc_create_sale_operation_v2(gen_random_uuid()::text, p_client, COALESCE(p_date, public.reporting_local_today()), 'ARS',
         pg_temp.items(p_amount), COALESCE(p_branch, pg_temp.id('branch')), NULL, p_pm, p_session, NULL, NULL);
  RETURN (r->>'operation_id')::uuid;
END $f$;

-- Venta del POS a credito en la sucursal A; devuelve {operation_id, sales_order_id}.
CREATE FUNCTION pg_temp.mk_pos(p_amount numeric) RETURNS jsonb LANGUAGE plpgsql AS $f$
BEGIN
  RETURN public.rpc_quick_sale(
    p_idempotency_key   => gen_random_uuid()::text,
    p_client_id         => pg_temp.id('client'),
    p_items             => jsonb_build_array(jsonb_build_object('product_id', pg_temp.id('product'), 'quantity', 1, 'price', p_amount, 'subtotal', p_amount)),
    p_payment_method    => 'credit',
    p_branch_id         => pg_temp.id('branch'),
    p_payment_method_id => pg_temp.id('pm_cr'));
END $f$;

CREATE FUNCTION pg_temp.edit(p_op uuid, p_amount numeric, p_extra text DEFAULT '', p_date date DEFAULT NULL) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  EXECUTE format('SELECT public.rpc_atomic_update_sale_operation(%L::uuid[], %L::uuid, %L::date, ''ARS'', %L::jsonb %s)',
    pg_temp.sale_ids(p_op), pg_temp.id('client'), COALESCE(p_date, public.reporting_local_today()), pg_temp.items(p_amount), p_extra);
END $f$;

CREATE FUNCTION pg_temp.del(p_op uuid) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM public.rpc_delete_sale_operation(NULL, p_op, 'gate kpi-nc');
END $f$;

-- ── Fixture ──────────────────────────────────────────────────────────────────
DO $$
DECLARE
  v_owner uuid := gen_random_uuid(); v_acc uuid; v_branch uuid; v_branch2 uuid; v_cb uuid; v_s uuid; v_ba uuid;
  v_pm_cash uuid; v_pm_tr uuid; v_pm_cr uuid; v_client uuid; v_supplier uuid; v_product uuid;
BEGIN
  INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data) VALUES
    (v_owner, 'authenticated', 'authenticated', 'kpi-nc-owner@test.local', now(), now(), '{"name":"KPI NC"}'::jsonb);
  SELECT account_id INTO v_acc FROM public.account_members WHERE user_id = v_owner;
  v_branch := public.c26_default_branch(v_acc);
  SELECT id INTO v_cb FROM public.cashboxes WHERE branch_id = v_branch ORDER BY created_at LIMIT 1;
  INSERT INTO public.branches (account_id, name, is_active, status, opened_at) VALUES (v_acc, '__kpinc_branch2__', true, 'active', now()) RETURNING id INTO v_branch2;
  PERFORM pg_temp.as_user(v_owner, v_acc);
  INSERT INTO public.cash_sessions (cashbox_id, status, opening_balance, opened_by) VALUES (v_cb, 'open', 0, v_owner) RETURNING id INTO v_s;
  INSERT INTO public.bank_accounts (account_id, name, currency, opening_balance) VALUES (v_acc, '__kpinc_bank__', 'ARS', 0) RETURNING id INTO v_ba;
  SELECT id INTO v_pm_cash FROM public.payment_methods WHERE account_id = v_acc AND kind = 'cash'     AND is_active AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_pm_tr   FROM public.payment_methods WHERE account_id = v_acc AND kind = 'transfer' AND is_active AND deleted_at IS NULL LIMIT 1;
  SELECT id INTO v_pm_cr   FROM public.payment_methods WHERE account_id = v_acc AND kind = 'credit'   AND is_active AND deleted_at IS NULL LIMIT 1;
  INSERT INTO public.clients (user_id, account_id, name, status) VALUES (v_owner, v_acc, '__kpinc_client__', 'active') RETURNING id INTO v_client;
  INSERT INTO public.suppliers (account_id, name) VALUES (v_acc, '__kpinc_supplier__') RETURNING id INTO v_supplier;
  INSERT INTO public.products (user_id, account_id, name, price, cost, sku) VALUES (v_owner, v_acc, '__kpinc_product__', 1000, 400, 'GATE-KPINC-1') RETURNING id INTO v_product;
  INSERT INTO public.branch_stock (account_id, branch_id, product_id, quantity) VALUES (v_acc, v_branch, v_product, 100000)
    ON CONFLICT (branch_id, product_id) DO UPDATE SET quantity = 100000;
  INSERT INTO public.branch_stock (account_id, branch_id, product_id, quantity) VALUES (v_acc, v_branch2, v_product, 100000)
    ON CONFLICT (branch_id, product_id) DO UPDATE SET quantity = 100000;
  INSERT INTO _ev VALUES ('owner', v_owner), ('acc', v_acc), ('branch', v_branch), ('branch2', v_branch2), ('s_open', v_s),
    ('ba', v_ba), ('pm_cash', v_pm_cash), ('pm_tr', v_pm_tr), ('pm_cr', v_pm_cr), ('client', v_client), ('supplier', v_supplier), ('product', v_product);
  IF v_acc IS NULL OR v_cb IS NULL OR v_pm_cash IS NULL OR v_pm_tr IS NULL OR v_pm_cr IS NULL THEN
    RAISE EXCEPTION 'SETUP FAILED: cuenta, caja o formas de pago sembradas faltantes';
  END IF;
END $$;

-- ═════════════════ 2.2 edicion ═════════════════
SAVEPOINT s;
DO $$
DECLARE v_op uuid;
BEGIN
  v_op := pg_temp.mk_sale(pg_temp.id('pm_cr'), pg_temp.id('client'), 1000);
  PERFORM pg_temp.rev('2.2 alta', 1000);
  PERFORM pg_temp.edit(v_op, 1200);
  PERFORM pg_temp.rev('2.2 editada', 1200);
  PERFORM pg_temp.eq('2.2 helper de NC', pg_temp.nc(), '0.00');
  PERFORM pg_temp.eq('2.2 ganancia neta mensual', pg_temp.collected('net_profit'), '1200.00');
  PERFORM pg_temp.eq('2.6 cobrado de una venta editada sin cobros', pg_temp.collected(), '0.00');
  PERFORM pg_temp.edit(v_op, 1500);
  PERFORM pg_temp.rev('2.2 editada dos veces', 1500);
  PERFORM pg_temp.eq('2.6 cobrado editada dos veces', pg_temp.collected(), '0.00');
  -- credito -> efectivo: el percibido es el importe vigente
  PERFORM pg_temp.edit(v_op, 1500, format(', p_payment_method_id => %L, p_payment_method_provided => true, p_cash_session_id => %L, p_cash_provided => true',
                                          pg_temp.id('pm_cash'), pg_temp.id('s_open')));
  PERFORM pg_temp.rev('2.6 a efectivo', 1500);
  PERFORM pg_temp.eq('2.6 cobrado al pasar de credito a efectivo', pg_temp.collected(), '1500.00');
  RAISE NOTICE 'PASS (2.2, 2.6): la edicion no resta una devolucion ni mueve el percibido';
END $$;
ROLLBACK TO SAVEPOINT s;

-- ═════════════════ 2.3 borrado ═════════════════
DO $$
DECLARE v_op uuid;
BEGIN
  PERFORM pg_temp.mk_sale(NULL, NULL, 500);
  v_op := pg_temp.mk_sale(pg_temp.id('pm_cr'), pg_temp.id('client'), 1000);
  PERFORM pg_temp.del(v_op);
  PERFORM pg_temp.rev('2.3 borrada', 500);
  PERFORM pg_temp.eq('2.3 helper de NC', pg_temp.nc(), '0.00');
  PERFORM pg_temp.eq('2.6 cobrado con la venta a credito borrada', pg_temp.collected(), '500.00');
  -- contado 500 + credito 1000 editada a 1200: «Cobrado: $500»
  v_op := pg_temp.mk_sale(pg_temp.id('pm_cr'), pg_temp.id('client'), 1000);
  PERFORM pg_temp.edit(v_op, 1200);
  PERFORM pg_temp.rev('2.6 contado + credito editada', 1700);
  PERFORM pg_temp.eq('2.6 cobrado contado + credito editada', pg_temp.collected(), '500.00');
  RAISE NOTICE 'PASS (2.3): el borrado no resta una devolucion';
END $$;
ROLLBACK TO SAVEPOINT s;

-- ═════════════════ 2.6 cobro parcial y sucursal ═════════════════
DO $$
DECLARE v_op uuid;
BEGIN
  v_op := pg_temp.mk_sale(pg_temp.id('pm_cr'), pg_temp.id('client'), 1000);
  PERFORM public.rpc_register_payment_received(gen_random_uuid()::text, pg_temp.id('client'), 400, NULL, pg_temp.id('pm_tr'), pg_temp.id('ba'), NULL);
  PERFORM pg_temp.eq('2.6 cobro parcial', pg_temp.collected(), '400.00');
  PERFORM pg_temp.edit(v_op, 1200);
  PERFORM pg_temp.eq('2.6 cobro parcial tras editar', pg_temp.collected(), '400.00');
  PERFORM pg_temp.eq('2.6 NULL con filtro de sucursal', pg_temp.collected('collected_revenue', pg_temp.id('branch')), NULL);
  PERFORM pg_temp.eq('2.6 previo NULL con filtro de sucursal', pg_temp.collected('prev_collected_revenue', pg_temp.id('branch')), NULL);
  RAISE NOTICE 'PASS (2.6): cobro parcial y filtro de sucursal';
END $$;
ROLLBACK TO SAVEPOINT s;

-- ═════════════════ 2.4 POS editada y borrada ═════════════════
DO $$
DECLARE v_pos jsonb; v_op uuid; v_order uuid;
BEGIN
  v_pos := pg_temp.mk_pos(1000);
  v_op := (v_pos->>'operation_id')::uuid; v_order := (v_pos->>'sales_order_id')::uuid;
  PERFORM pg_temp.edit(v_op, 1200);
  -- la compensacion referencia la ORDEN, igual que una devolucion real: distinguir por referencia es ambiguo
  PERFORM pg_temp.eq('2.4 la compensacion referencia la sales_orders',
    (SELECT count(*)::text FROM public.customer_account_movements WHERE account_id = pg_temp.id('acc')
       AND movement_type = 'credit_note' AND reference_id = v_order), '1');
  PERFORM pg_temp.rev('2.4 POS editada', 1200);
  PERFORM pg_temp.rev('2.4 POS editada, sucursal A', 1200, pg_temp.id('branch'));
  PERFORM pg_temp.eq('2.4 helper sucursal A', pg_temp.nc(pg_temp.id('branch')), '0.00');
  PERFORM pg_temp.eq('2.4 cobrado POS editada', pg_temp.collected(), '0.00');
  PERFORM pg_temp.del(v_op);
  PERFORM pg_temp.rev('2.4 POS borrada', 0);
  PERFORM pg_temp.rev('2.4 POS borrada, sucursal A', 0, pg_temp.id('branch'));
  PERFORM pg_temp.eq('2.4 cobrado POS borrada', pg_temp.collected(), '0.00');
  RAISE NOTICE 'PASS (2.4): venta del POS a credito editada y borrada';
END $$;
ROLLBACK TO SAVEPOINT s;

-- ═════════════════ 2.5 nota de credito real ═════════════════
DO $$
DECLARE v_pos jsonb;
BEGIN
  v_pos := pg_temp.mk_pos(1000);
  PERFORM pg_temp.mk_sale(NULL, NULL, 300, NULL, NULL, pg_temp.id('branch2'));
  PERFORM public.rpc_issue_credit_note(gen_random_uuid()::text, (v_pos->>'sales_order_id')::uuid, 100);
  PERFORM pg_temp.eq('2.5 la NC real no es compensacion',
    (SELECT string_agg(COALESCE(to_jsonb(m)->>'is_compensation', 'sin columna'), ',') FROM public.customer_account_movements m
      WHERE m.account_id = pg_temp.id('acc') AND m.movement_type = 'credit_note'), 'false');
  PERFORM pg_temp.eq('2.5 helper sin filtro', pg_temp.nc(), '100.00');
  PERFORM pg_temp.eq('2.5 helper sucursal A', pg_temp.nc(pg_temp.id('branch')), '100.00');
  PERFORM pg_temp.eq('2.5 helper sucursal B', pg_temp.nc(pg_temp.id('branch2')), '0.00');
  PERFORM pg_temp.rev('2.5 NC real', 1200);
  PERFORM pg_temp.rev('2.5 NC real, sucursal A', 900, pg_temp.id('branch'));
  PERFORM pg_temp.rev('2.5 NC real, sucursal B', 300, pg_temp.id('branch2'));
  RAISE NOTICE 'PASS (2.5): la nota de credito real sigue restando';
END $$;
ROLLBACK TO SAVEPOINT s;

DO $$
DECLARE v_pos jsonb;
BEGIN
  v_pos := pg_temp.mk_pos(1000);
  PERFORM pg_temp.edit((v_pos->>'operation_id')::uuid, 1200);
  PERFORM public.rpc_issue_credit_note(gen_random_uuid()::text, (v_pos->>'sales_order_id')::uuid, 100);
  PERFORM pg_temp.eq('2.5 POS editada + NC real: resta solo la real', pg_temp.nc(), '100.00');
  PERFORM pg_temp.rev('2.5 POS editada + NC real', 1100);
  PERFORM pg_temp.rev('2.5 POS editada + NC real, sucursal A', 1100, pg_temp.id('branch'));
  RAISE NOTICE 'PASS (2.5b): devolucion real sobre una venta editada';
END $$;
ROLLBACK TO SAVEPOINT s;

-- ═════════════════ 2.7 «Cobrado» entre meses ═════════════════
DO $$
DECLARE v_op uuid; v_date date := pg_temp.prev_start() + 14;
BEGIN
  v_op := pg_temp.mk_sale(pg_temp.id('pm_cr'), pg_temp.id('client'), 1000, v_date);
  UPDATE public.customer_account_movements SET created_at = (v_date::timestamp + interval '12 hours') AT TIME ZONE 'UTC'
   WHERE account_id = pg_temp.id('acc') AND reference_id = v_op;
  PERFORM pg_temp.edit(v_op, 1200, '', v_date);
  PERFORM pg_temp.eq('2.7 formulario: cobrado del mes anterior', pg_temp.collected('prev_collected_revenue'), '0.00');
  PERFORM pg_temp.eq('2.7 formulario: cobrado del mes en curso', pg_temp.collected(), '0.00');
  PERFORM pg_temp.eq('2.7 formulario: devengado del mes anterior', pg_temp.collected('prev_invoiced_revenue'), '1200.00');
  RAISE NOTICE 'PASS (2.7a): edicion entre meses desde el formulario';
END $$;
ROLLBACK TO SAVEPOINT s;

DO $$
DECLARE v_pos jsonb; v_op uuid; v_order uuid; v_date date := pg_temp.prev_start() + 14;
BEGIN
  v_pos := pg_temp.mk_pos(1000);
  v_op := (v_pos->>'operation_id')::uuid; v_order := (v_pos->>'sales_order_id')::uuid;
  UPDATE public.sales SET date = v_date WHERE operation_id = v_op;
  UPDATE public.customer_account_movements SET created_at = (v_date::timestamp + interval '12 hours') AT TIME ZONE 'UTC'
   WHERE account_id = pg_temp.id('acc') AND reference_id = v_order;
  PERFORM pg_temp.edit(v_op, 1200, '', v_date);
  -- el cargo original referencia la orden y el de la edicion la operacion: es UNA sola operacion
  PERFORM pg_temp.eq('2.7 POS: cobrado del mes anterior', pg_temp.collected('prev_collected_revenue'), '0.00');
  PERFORM pg_temp.eq('2.7 POS: cobrado del mes en curso', pg_temp.collected(), '0.00');
  RAISE NOTICE 'PASS (2.7b): edicion entre meses de una venta del POS';
END $$;
ROLLBACK TO SAVEPOINT s;

-- ═════════════════ 2.8 marca en proveedor y CHECK ═════════════════
DO $$
DECLARE v_op uuid; v_ids uuid[]; v_marks text; v_ca uuid; v_state text;
BEGIN
  v_op := (public.rpc_create_purchase_operation(gen_random_uuid()::text, public.reporting_local_today(), 'gate kpi-nc', pg_temp.items(1000),
             pg_temp.id('branch'), NULL, pg_temp.id('pm_cr'), NULL, pg_temp.id('supplier'), NULL, NULL)->>'operation_id')::uuid;
  SELECT array_agg(id ORDER BY id) INTO v_ids FROM public.purchases WHERE operation_id = v_op;
  PERFORM public.rpc_atomic_update_purchase_operation(v_ids, public.reporting_local_today(), 'gate kpi-nc editada', pg_temp.items(1200),
             p_supplier_id => pg_temp.id('supplier'), p_supplier_provided => true);
  PERFORM public.rpc_delete_purchase_operation(NULL, v_op, 'gate kpi-nc');
  SELECT string_agg(COALESCE(to_jsonb(m)->>'is_compensation', 'sin columna'), ',' ORDER BY m.id) INTO v_marks
    FROM public.supplier_account_movements m WHERE m.account_id = pg_temp.id('acc') AND m.movement_type = 'debit_note';
  PERFORM pg_temp.eq('2.8 edicion y borrado de compra marcan la debit_note', v_marks, 'true,true');
  PERFORM pg_temp.eq('2.8 un cargo de proveedor no queda marcado',
    (SELECT count(*)::text FROM public.supplier_account_movements m WHERE m.account_id = pg_temp.id('acc')
       AND m.movement_type = 'purchase' AND m.is_compensation), '0');

  PERFORM pg_temp.mk_sale(pg_temp.id('pm_cr'), pg_temp.id('client'), 1000);
  SELECT customer_account_id INTO v_ca FROM public.customer_account_movements WHERE account_id = pg_temp.id('acc') AND movement_type = 'sale' LIMIT 1;
  v_state := '00000';
  BEGIN
    INSERT INTO public.customer_account_movements (customer_account_id, account_id, amount, balance_after, movement_type, is_compensation, created_by)
    VALUES (v_ca, pg_temp.id('acc'), 1, 1, 'sale', true, pg_temp.id('owner'));
  EXCEPTION WHEN check_violation THEN v_state := '23514';
  END;
  PERFORM pg_temp.eq('2.8 CHECK cliente: un sale no puede ser compensacion', v_state, '23514');
  v_state := '00000';
  BEGIN
    UPDATE public.supplier_account_movements SET is_compensation = true WHERE account_id = pg_temp.id('acc') AND movement_type = 'purchase';
  EXCEPTION WHEN check_violation THEN v_state := '23514';
  END;
  PERFORM pg_temp.eq('2.8 CHECK proveedor: un purchase no puede ser compensacion', v_state, '23514');
  RAISE NOTICE 'PASS (2.8): marca de proveedor y CHECK';
END $$;
ROLLBACK TO SAVEPOINT s;

-- ═════════════════ 2.9 lo que no cambia: saldo, huella y aging ═════════════════
DO $$
DECLARE v_op uuid; v_ca uuid;
BEGIN
  v_op := pg_temp.mk_sale(pg_temp.id('pm_cr'), pg_temp.id('client'), 1000);
  SELECT id INTO v_ca FROM public.customer_accounts WHERE account_id = pg_temp.id('acc') AND client_id = pg_temp.id('client');
  PERFORM pg_temp.edit(v_op, 1200);
  PERFORM pg_temp.eq('2.9 saldo tras editar', (SELECT pg_temp.n(balance) FROM public.customer_accounts WHERE id = v_ca), '1200.00');
  PERFORM pg_temp.eq('2.9 huella tras editar',
    (SELECT pg_temp.n(sum(net)) FROM public.op_money_footprint(pg_temp.id('acc'), 'sale', ARRAY[v_op]) WHERE book = 'account'), '1200.00');
  PERFORM pg_temp.eq('2.9 aging tras editar',
    (SELECT pg_temp.n(sum(open_amount)) FROM public._customer_open_items(pg_temp.id('acc'), v_ca)), '1200.00');
  PERFORM pg_temp.del(v_op);
  PERFORM pg_temp.eq('2.9 saldo tras borrar', (SELECT pg_temp.n(balance) FROM public.customer_accounts WHERE id = v_ca), '0.00');
  PERFORM pg_temp.eq('2.9 huella tras borrar',
    (SELECT COALESCE(sum(net), 0)::int::text FROM public.op_money_footprint(pg_temp.id('acc'), 'sale', ARRAY[v_op]) WHERE book = 'account'), '0');
  PERFORM pg_temp.eq('2.9 aging tras borrar',
    (SELECT COALESCE(sum(open_amount), 0)::int::text FROM public._customer_open_items(pg_temp.id('acc'), v_ca)), '0');
  RAISE NOTICE 'PASS (2.9): saldo, huella neta y aging sin cambios';
END $$;
ROLLBACK TO SAVEPOINT s;

-- ═════════════════ 2.10 estructura ═════════════════
DO $$
DECLARE
  v_bad text; v_n int; v_fn text; v_sig text;
  v_internal text[] := ARRAY[
    'public._pay_reverse_party_charge(uuid,text,uuid,numeric,uuid,uuid)',
    'public.reporting_credit_notes_in_window(uuid,timestamptz,timestamptz,uuid)'];
  v_public text[] := ARRAY[
    'public.rpc_period_comparison(date,date,date,date)',
    'public.rpc_dashboard_kpi_summary(timestamptz,timestamptz,timestamptz,timestamptz,uuid)'];
BEGIN
  -- Quien LEE el tipo 'credit_note' del ledger: solo el helper de reportes, los que lo ESCRIBEN y los libros de saldo.
  SELECT string_agg(p.proname, ', ' ORDER BY p.proname) INTO v_bad
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.proname IN ('get_dashboard_financials', 'rpc_sales_evolution', 'rpc_period_comparison', 'rpc_dashboard_kpi_summary',
                      'rpc_dashboard_channel_margin', 'rpc_product_ranking', 'rpc_sales_breakdown', 'rpc_product_profitability',
                      'reporting_sales_lines_in_window', 'rpc_branch_report', 'rpc_sales_top_clients')
    AND p.prosrc LIKE '%''credit_note''%';
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'GATE KPI-NC FAILED [2.10]: read-models que filtran credit_note fuera del helper: %', v_bad;
  END IF;
  SELECT string_agg(p.proname, ', ' ORDER BY p.proname) INTO v_bad
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.prosrc ~ 'movement_type\s*=\s*''credit_note'''
    -- _customer_open_items es el aging (saldo abierto): ahi la compensacion SI cuenta, igual que en op_money_footprint.
    AND p.proname NOT IN ('reporting_credit_notes_in_window', '_customer_open_items');
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'GATE KPI-NC FAILED [2.10]: funciones que reimplementan la regla de NC: %', v_bad;
  END IF;

  FOREACH v_sig IN ARRAY v_internal || v_public LOOP
    v_fn := split_part(split_part(v_sig, '(', 1), '.', 2);
    SELECT count(*) INTO v_n FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public' AND p.proname = v_fn;
    PERFORM pg_temp.eq('2.10 una sola definicion de ' || v_fn, v_n::text, '1');
    PERFORM pg_temp.eq('2.10 anon sin EXECUTE en ' || v_fn, has_function_privilege('anon', v_sig, 'EXECUTE')::text, 'false');
    PERFORM pg_temp.eq('2.10 service_role con EXECUTE en ' || v_fn, has_function_privilege('service_role', v_sig, 'EXECUTE')::text, 'true');
    PERFORM pg_temp.eq('2.10 authenticated en ' || v_fn, has_function_privilege('authenticated', v_sig, 'EXECUTE')::text,
                       (v_sig = ANY (v_public))::text);
  END LOOP;
  RAISE NOTICE 'PASS (2.10): regla unica, una definicion por funcion y ACLs';
END $$;

-- ── Cleanup asertado ─────────────────────────────────────────────────────────
ROLLBACK;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM auth.users WHERE email = 'kpi-nc-owner@test.local')
     OR EXISTS (SELECT 1 FROM public.branches WHERE name = '__kpinc_branch2__') THEN
    RAISE EXCEPTION 'CLEANUP FAILED: quedaron filas del gate test_kpi_nc_compensaciones';
  END IF;
  RAISE NOTICE 'PASS (cleanup): sin residuo';
END $$;
