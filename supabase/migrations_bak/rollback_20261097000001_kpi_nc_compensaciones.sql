-- =============================================================================
-- ROLLBACK de 20261097000001_kpi_nc_compensaciones.sql
-- Restaura los cuatro cuerpos previos (design D6). Las columnas is_compensation y sus CHECK QUEDAN: no las lee
-- nadie con estos cuerpos y conservan la clasificación. No va en supabase/migrations/.
-- =============================================================================

CREATE OR REPLACE FUNCTION public._pay_reverse_party_charge(
  p_account_id       uuid,
  p_party_kind       text,
  p_party_account_id uuid,
  p_amount           numeric,   -- importe ABSOLUTO del cargo original a revertir (positivo)
  p_reference_id     uuid,
  p_operation_id     uuid
) RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_movement_id uuid;
BEGIN
  IF p_party_kind = 'customer' THEN

    BEGIN
      v_movement_id := public.c30_register_customer_account_movement(
        p_party_account_id, -p_amount, 'credit_note', p_reference_id
      );
    EXCEPTION
      WHEN SQLSTATE 'P0409' THEN
        RAISE EXCEPTION 'reversal_would_go_negative: el cliente ya canceló esta venta — registrá primero la devolución del pago antes de borrar la operación.'
          USING ERRCODE = 'P0425';
    END;

    INSERT INTO public.events
      (account_id, event_type, aggregate_type, aggregate_id, payload, occurred_at)
    VALUES (
      p_account_id,
      'CustomerAccountChargeReversed',
      'CustomerAccount',
      p_party_account_id,
      jsonb_build_object(
        'account_id',          p_account_id,
        'customer_account_id', p_party_account_id,
        'reference_id',        p_reference_id,
        'operation_id',        p_operation_id,
        'amount',              -p_amount,
        'occurred_at',         now()
      ),
      now()
    );

  ELSIF p_party_kind = 'supplier' THEN

    BEGIN
      v_movement_id := public.c30_register_supplier_account_movement(
        p_party_account_id, -p_amount, 'debit_note', p_reference_id
      );
    EXCEPTION
      WHEN SQLSTATE 'P0409' THEN
        RAISE EXCEPTION 'reversal_would_go_negative: el proveedor ya cobró esta compra — registrá primero la devolución del pago antes de borrar la operación.'
          USING ERRCODE = 'P0425';
    END;

    INSERT INTO public.events
      (account_id, event_type, aggregate_type, aggregate_id, payload, occurred_at)
    VALUES (
      p_account_id,
      'SupplierAccountChargeReversed',
      'SupplierAccount',
      p_party_account_id,
      jsonb_build_object(
        'account_id',          p_account_id,
        'supplier_account_id', p_party_account_id,
        'reference_id',        p_reference_id,
        'operation_id',        p_operation_id,
        'amount',              -p_amount,
        'occurred_at',         now()
      ),
      now()
    );

  ELSE
    RAISE EXCEPTION 'invalid_party_kind: % (esperado customer|supplier)', p_party_kind
      USING ERRCODE = 'P0400';
  END IF;

  RETURN v_movement_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.reporting_credit_notes_in_window(
  p_account_id uuid,
  p_from       timestamptz,
  p_to         timestamptz,
  p_branch_id  uuid DEFAULT NULL
)
RETURNS numeric
LANGUAGE sql
STABLE
AS $$
  -- kpi-branch-consistency (D1, grupo 6 — OQ-1 firmada 2026-08-12, rama
  -- HÍBRIDA): la NC se atribuye a la sucursal de su documento origen vía
  -- customer_account_movements.reference_id → sales_orders.id
  -- (sales_orders.branch_id es NOT NULL, DEC-19 — el join siempre resuelve
  -- para las NC que sí referencian una sales_order). Fail-CLOSED sobre
  -- referencias que no resuelven o no matchean: bajo filtro de sucursal, esa
  -- NC no resta en la sucursal filtrada; sí resta en la vista sin filtro
  -- (p_branch_id IS NULL — el LEFT JOIN no se descarta, solo el predicado de
  -- sucursal deja de aplicar).
  --
  -- El ledger de cta cte (C-30) guarda el DELTA firmado sobre el balance:
  -- una NC acredita al cliente, por lo que su `amount` vive NEGATIVO —
  -- ABS() para restar un monto positivo del revenue. Imputación por
  -- created_at (fecha de emisión de la NC, no de la venta original).
  SELECT COALESCE(SUM(ABS(cam.amount)), 0)
  FROM public.customer_account_movements cam
  LEFT JOIN public.sales_orders so ON so.id = cam.reference_id
  WHERE cam.account_id = p_account_id
    AND cam.movement_type = 'credit_note'
    AND cam.created_at BETWEEN p_from AND p_to
    AND (p_branch_id IS NULL OR so.branch_id = p_branch_id);
$$;

CREATE OR REPLACE FUNCTION public.rpc_period_comparison(p_a_start date, p_a_end date, p_b_start date, p_b_end date)
RETURNS TABLE(period_a_revenue numeric, period_a_expenses numeric, period_a_purchases numeric, period_a_operations bigint, period_b_revenue numeric, period_b_expenses numeric, period_b_purchases numeric, period_b_operations bigint, revenue_delta_pct numeric, expenses_delta_pct numeric, purchases_delta_pct numeric, operations_delta_pct numeric)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_accounts UUID[];
BEGIN
  v_accounts := ARRAY(SELECT current_account_ids());

  IF array_length(v_accounts, 1) IS NULL THEN
    RAISE EXCEPTION 'No active account found for this user'
      USING ERRCODE = 'P0403';
  END IF;

  RETURN QUERY
  WITH
    -- Período A
    sales_a AS (
      SELECT
        -- RN-D — revenue de línea consistente: COALESCE(total, amount).
        COALESCE(SUM(COALESCE(s.total, s.amount)), 0) AS rev,
        -- RN-D5: borde superior inclusivo hasta fin de día local (no
        -- medianoche UTC) — evita excluir filas con hora real el último día.
        COUNT(DISTINCT COALESCE(s.operation_id, s.id))::BIGINT AS ops
      FROM sales s
      WHERE s.account_id = ANY(v_accounts)
        AND s.date >= p_a_start::timestamptz
        AND s.date <  (p_a_end + 1)::timestamptz
    ),
    -- RN-D1: notas de crédito del período A restan del revenue. El ledger de
    -- cta cte (C-30) guarda el DELTA firmado sobre el balance: una NC
    -- acredita al cliente, por lo que su `amount` vive NEGATIVO — ABS() para
    -- restar un monto positivo del revenue.
    nc_a AS (
      SELECT COALESCE(SUM(ABS(cam.amount)), 0) AS nc
      FROM public.customer_account_movements cam
      WHERE cam.account_id = ANY(v_accounts)
        AND cam.movement_type = 'credit_note'
        AND cam.created_at >= p_a_start::timestamptz
        AND cam.created_at <  (p_a_end + 1)::timestamptz
    ),
    expenses_a AS (
      SELECT
        COALESCE(SUM(e.amount), 0) AS exp,
        COUNT(*)::BIGINT            AS ops
      FROM expenses e
      WHERE e.account_id = ANY(v_accounts)
        AND e.date >= p_a_start::timestamptz
        AND e.date <  (p_a_end + 1)::timestamptz
    ),
    purchases_a AS (
      SELECT
        COALESCE(SUM(COALESCE(p.total, p.amount)), 0) AS pur,
        COUNT(DISTINCT COALESCE(p.operation_id, p.id))::BIGINT AS ops
      FROM purchases p
      WHERE p.account_id = ANY(v_accounts)
        AND p.date >= p_a_start::timestamptz
        AND p.date <  (p_a_end + 1)::timestamptz
    ),

    -- Período B
    sales_b AS (
      SELECT
        COALESCE(SUM(COALESCE(s.total, s.amount)), 0) AS rev,
        COUNT(DISTINCT COALESCE(s.operation_id, s.id))::BIGINT AS ops
      FROM sales s
      WHERE s.account_id = ANY(v_accounts)
        AND s.date >= p_b_start::timestamptz
        AND s.date <  (p_b_end + 1)::timestamptz
    ),
    nc_b AS (
      SELECT COALESCE(SUM(ABS(cam.amount)), 0) AS nc
      FROM public.customer_account_movements cam
      WHERE cam.account_id = ANY(v_accounts)
        AND cam.movement_type = 'credit_note'
        AND cam.created_at >= p_b_start::timestamptz
        AND cam.created_at <  (p_b_end + 1)::timestamptz
    ),
    expenses_b AS (
      SELECT
        COALESCE(SUM(e.amount), 0) AS exp,
        COUNT(*)::BIGINT            AS ops
      FROM expenses e
      WHERE e.account_id = ANY(v_accounts)
        AND e.date >= p_b_start::timestamptz
        AND e.date <  (p_b_end + 1)::timestamptz
    ),
    purchases_b AS (
      SELECT
        COALESCE(SUM(COALESCE(p.total, p.amount)), 0) AS pur,
        COUNT(DISTINCT COALESCE(p.operation_id, p.id))::BIGINT AS ops
      FROM purchases p
      WHERE p.account_id = ANY(v_accounts)
        AND p.date >= p_b_start::timestamptz
        AND p.date <  (p_b_end + 1)::timestamptz
    )

  SELECT
    -- Totales período A (revenue neto de NC — RN-D1)
    (sa.rev - na.nc)                                                AS period_a_revenue,
    ea.exp                                                          AS period_a_expenses,
    pa.pur                                                          AS period_a_purchases,
    (sa.ops + ea.ops + pa.ops)                                      AS period_a_operations,
    -- Totales período B
    (sb.rev - nb.nc)                                                AS period_b_revenue,
    eb.exp                                                          AS period_b_expenses,
    pb.pur                                                          AS period_b_purchases,
    (sb.ops + eb.ops + pb.ops)                                      AS period_b_operations,
    -- Deltas porcentuales (NULL si período A = 0)
    ROUND(((sb.rev - nb.nc) - (sa.rev - na.nc)) / NULLIF((sa.rev - na.nc), 0) * 100, 2) AS revenue_delta_pct,
    ROUND((eb.exp - ea.exp) / NULLIF(ea.exp, 0) * 100, 2)          AS expenses_delta_pct,
    ROUND((pb.pur - pa.pur) / NULLIF(pa.pur, 0) * 100, 2)          AS purchases_delta_pct,
    ROUND(
      ((sb.ops + eb.ops + pb.ops)::NUMERIC - (sa.ops + ea.ops + pa.ops)::NUMERIC)
      / NULLIF((sa.ops + ea.ops + pa.ops)::NUMERIC, 0) * 100,
      2
    )                                                               AS operations_delta_pct
  FROM
    sales_a sa
    CROSS JOIN nc_a na
    CROSS JOIN expenses_a ea
    CROSS JOIN purchases_a pa
    CROSS JOIN sales_b sb
    CROSS JOIN nc_b nb
    CROSS JOIN expenses_b eb
    CROSS JOIN purchases_b pb;
END;
$function$;

CREATE OR REPLACE FUNCTION public.rpc_dashboard_kpi_summary(p_from timestamp with time zone, p_to timestamp with time zone, p_prev_from timestamp with time zone, p_prev_to timestamp with time zone, p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(net_profit numeric, prev_net_profit numeric, avg_ticket numeric, prev_avg_ticket numeric, cost_per_sale numeric, prev_cost_per_sale numeric, stagnant_stock_value numeric, stagnant_stock_count integer, stagnant_stock_without_cost_count integer, prev_stagnant_stock_value numeric, prev_stagnant_stock_count integer, sales_count integer, prev_sales_count integer, invoiced_revenue numeric, prev_invoiced_revenue numeric, collected_revenue numeric, prev_collected_revenue numeric)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT cai INTO v_account_id
  FROM   current_account_ids() AS cai
  LIMIT  1;

  IF v_account_id IS NULL THEN
    RAISE EXCEPTION 'Usuario sin cuenta activa' USING ERRCODE = 'P0403';
  END IF;

  IF p_from > p_to OR p_prev_from > p_prev_to THEN
    RAISE EXCEPTION 'Invalid date range' USING ERRCODE = 'P0400';
  END IF;

  RETURN QUERY
  WITH sales_agg AS (
    SELECT
      COALESCE(SUM(COALESCE(s.total, s.amount)) FILTER (WHERE s.date BETWEEN p_from      AND p_to),      0) AS revenue,
      COALESCE(SUM(COALESCE(s.total, s.amount)) FILTER (WHERE s.date BETWEEN p_prev_from AND p_prev_to), 0) AS prev_revenue,
      COUNT(DISTINCT COALESCE(s.operation_id, s.id)) FILTER (WHERE s.date BETWEEN p_from      AND p_to)     AS ops,
      COUNT(DISTINCT COALESCE(s.operation_id, s.id)) FILTER (WHERE s.date BETWEEN p_prev_from AND p_prev_to) AS prev_ops,
      -- v3-snapshot-pattern (D6): COGS = snapshot congelado (via sale_items),
      -- fallback a pr.cost actual solo si la línea no tiene snapshot.
      -- productos-costo-nullable: pr.cost puede ser NULL — el COALESCE final
      -- a 0 es el KPI de rentabilidad agregada de la cuenta (no un ranking
      -- por producto), donde un costo ausente sigue sin poder inventarse
      -- pero tampoco puede dejar el KPI entero en NULL.
      -- ventas-unidades-conversion (segunda revisión): el costo es por unidad
      -- BASE, así que la cantidad también — vía el envoltorio de lectura.
      COALESCE(SUM(COALESCE(si.unit_cost_snapshot, pr.cost, 0) * public._uom_quantity_for_reporting(s.product_id, s.unit_id, s.quantity)) FILTER (WHERE s.date BETWEEN p_from      AND p_to),      0) AS cogs,
      COALESCE(SUM(COALESCE(si.unit_cost_snapshot, pr.cost, 0) * public._uom_quantity_for_reporting(s.product_id, s.unit_id, s.quantity)) FILTER (WHERE s.date BETWEEN p_prev_from AND p_prev_to), 0) AS prev_cogs
    FROM public.sales s
    LEFT JOIN public.products pr ON pr.id = s.product_id
    LEFT JOIN public.sale_items si
          ON  si.sale_id = s.id
          AND si.product_id = s.product_id
    WHERE s.account_id = v_account_id
      AND s.date BETWEEN LEAST(p_prev_from, p_from) AND GREATEST(p_prev_to, p_to)
      AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
  ),
  -- kpi-branch-consistency (D1, grupo 6): la regla de NC —incluida la
  -- atribución de sucursal— vive en el helper único (D5) consumido también
  -- por get_dashboard_financials. p_branch_id ahora SÍ filtra (helper
  -- reescrito en esta migración).
  nc_agg AS (
    SELECT
      public.reporting_credit_notes_in_window(v_account_id, p_from,      p_to,      p_branch_id) AS nc,
      public.reporting_credit_notes_in_window(v_account_id, p_prev_from, p_prev_to, p_branch_id) AS prev_nc
  ),
  -- v3-reporting-invariants (RN-D3) / kpi-branch-consistency (D2, grupo 6):
  -- cargos a cuenta corriente del período. SIGUEN sin filtrar por sucursal
  -- (nivel cuenta) — no son la causa de collected_revenue = NULL bajo
  -- filtro, pero tampoco se filtran: ver el CASE del SELECT final.
  charges_agg AS (
    SELECT
      COALESCE(SUM(cam.amount) FILTER (WHERE cam.amount > 0 AND cam.created_at BETWEEN p_from      AND p_to),      0) AS charges,
      COALESCE(SUM(cam.amount) FILTER (WHERE cam.amount > 0 AND cam.created_at BETWEEN p_prev_from AND p_prev_to), 0) AS prev_charges
    FROM public.customer_account_movements cam
    WHERE cam.account_id = v_account_id
      AND cam.movement_type = 'sale'
      AND cam.created_at BETWEEN LEAST(p_prev_from, p_from) AND GREATEST(p_prev_to, p_to)
  ),
  -- v3-reporting-invariants (RN-D3) / kpi-branch-consistency (D2, grupo 6):
  -- cobros del período. payments_received no tiene sucursal atribuible
  -- (reference_sale_id opcional y en la práctica NULL) — no filtrable.
  payments_agg AS (
    SELECT
      COALESCE(SUM(pr_.amount) FILTER (WHERE pr_.created_at BETWEEN p_from      AND p_to),      0) AS payments,
      COALESCE(SUM(pr_.amount) FILTER (WHERE pr_.created_at BETWEEN p_prev_from AND p_prev_to), 0) AS prev_payments
    FROM public.payments_received pr_
    WHERE pr_.account_id = v_account_id
      AND pr_.created_at BETWEEN LEAST(p_prev_from, p_from) AND GREATEST(p_prev_to, p_to)
  ),
  expenses_agg AS (
    SELECT
      COALESCE(SUM(e.amount) FILTER (WHERE e.date BETWEEN p_from      AND p_to),      0) AS expenses,
      COALESCE(SUM(e.amount) FILTER (WHERE e.date BETWEEN p_prev_from AND p_prev_to), 0) AS prev_expenses
    FROM public.expenses e
    WHERE e.account_id = v_account_id
      AND e.date BETWEEN LEAST(p_prev_from, p_from) AND GREATEST(p_prev_to, p_to)
      AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
  ),
  purchases_agg AS (
    SELECT
      COALESCE(SUM(COALESCE(pu.total, pu.amount)) FILTER (WHERE pu.date BETWEEN p_from      AND p_to),      0) AS purchases,
      COALESCE(SUM(COALESCE(pu.total, pu.amount)) FILTER (WHERE pu.date BETWEEN p_prev_from AND p_prev_to), 0) AS prev_purchases
    FROM public.purchases pu
    WHERE pu.account_id = v_account_id
      AND pu.date BETWEEN LEAST(p_prev_from, p_from) AND GREATEST(p_prev_to, p_to)
      AND (p_branch_id IS NULL OR pu.branch_id = p_branch_id)
  ),
  -- kpi-branch-consistency (D3, grupo 5): stock sin rotación por sucursal
  -- sobre branch_stock. productos-costo-nullable (OQ-2=a, D13): la
  -- aritmética NO cambia — un producto sin costo sigue aportando 0 al total
  -- (idéntico a un cost=0 de hoy) — lo que se agrega es CUÁNTOS de los
  -- productos sin rotación no tienen costo, para que el total sea auditable.
  stagnant_curr AS (
    SELECT
      COALESCE(SUM(bs.quantity * COALESCE(p.cost, 0)), 0)                    AS value,
      COUNT(DISTINCT bs.product_id)::integer                                 AS cnt,
      COUNT(DISTINCT bs.product_id) FILTER (WHERE p.cost IS NULL)::integer   AS without_cost_cnt
    FROM public.branch_stock bs
    JOIN public.products p ON p.id = bs.product_id
    WHERE bs.account_id = v_account_id
      AND bs.quantity > 0
      AND (p_branch_id IS NULL OR bs.branch_id = p_branch_id)
      AND p.deleted_at IS NULL
      AND COALESCE(p.stock_control_type, 'tracked') NOT IN ('untracked', 'variant_only')
      AND NOT EXISTS (
        SELECT 1 FROM public.sales sx
        WHERE sx.account_id = v_account_id
          AND sx.product_id = bs.product_id
          AND sx.date BETWEEN p_from AND p_to
          -- kpi-branch-consistency (D4): fail-open sobre ventas legacy sin
          -- sucursal. 75% de las filas de `sales` en producción tienen
          -- branch_id NULL (medido 2026-08-11) — una venta legacy es
          -- evidencia REAL de rotación y no se puede duplicar (EXISTS, no
          -- SUM); fail-closed marcaría como "sin rotación" a casi todo el
          -- catálogo apenas se selecciona una sucursal.
          AND (p_branch_id IS NULL OR sx.branch_id = p_branch_id OR sx.branch_id IS NULL)
      )
  ),
  stagnant_prev AS (
    SELECT
      COALESCE(SUM(bs.quantity * COALESCE(p.cost, 0)), 0) AS value,
      COUNT(DISTINCT bs.product_id)::integer               AS cnt
    FROM public.branch_stock bs
    JOIN public.products p ON p.id = bs.product_id
    WHERE bs.account_id = v_account_id
      AND bs.quantity > 0
      AND (p_branch_id IS NULL OR bs.branch_id = p_branch_id)
      AND p.deleted_at IS NULL
      AND COALESCE(p.stock_control_type, 'tracked') NOT IN ('untracked', 'variant_only')
      AND NOT EXISTS (
        SELECT 1 FROM public.sales sx
        WHERE sx.account_id = v_account_id
          AND sx.product_id = bs.product_id
          AND sx.date BETWEEN p_prev_from AND p_prev_to
          AND (p_branch_id IS NULL OR sx.branch_id = p_branch_id OR sx.branch_id IS NULL)
      )
  )
  SELECT
    (sa.revenue - na.nc)      - (ea.expenses      + pa.purchases)       AS net_profit,
    (sa.prev_revenue - na.prev_nc) - (ea.prev_expenses + pa.prev_purchases)  AS prev_net_profit,
    ROUND(sa.revenue      / NULLIF(sa.ops, 0), 2)             AS avg_ticket,
    ROUND(sa.prev_revenue / NULLIF(sa.prev_ops, 0), 2)        AS prev_avg_ticket,
    ROUND(sa.cogs         / NULLIF(sa.ops, 0), 2)             AS cost_per_sale,
    ROUND(sa.prev_cogs    / NULLIF(sa.prev_ops, 0), 2)        AS prev_cost_per_sale,
    sc.value                                                  AS stagnant_stock_value,
    sc.cnt                                                    AS stagnant_stock_count,
    sc.without_cost_cnt                                       AS stagnant_stock_without_cost_count,
    sp.value                                                  AS prev_stagnant_stock_value,
    sp.cnt                                                    AS prev_stagnant_stock_count,
    sa.ops::integer                                           AS sales_count,
    sa.prev_ops::integer                                      AS prev_sales_count,
    -- v3-reporting-invariants (RN-D3): devengado neto de NC, filtrado por
    -- sucursal (el helper ya atribuye — D1, grupo 6).
    (sa.revenue - na.nc)                                      AS invoiced_revenue,
    (sa.prev_revenue - na.prev_nc)                            AS prev_invoiced_revenue,
    -- kpi-branch-consistency (D2, grupo 6): collected_revenue no es
    -- computable por sucursal — payments_received no tiene branch_id
    -- atribuible (reference_sale_id opcional y en la práctica NULL), y
    -- percibido = devengado - cargos + cobros es una identidad cuyos tres
    -- términos deben vivir en el mismo universo. Bajo filtro de sucursal se
    -- declara NULL (requirement de filtro uniforme, reporting-invariants)
    -- en vez de mezclar un devengado filtrado con cargos/cobros de toda la
    -- cuenta. Sin filtro, comportamiento sin cambios.
    CASE WHEN p_branch_id IS NOT NULL THEN NULL
         ELSE (sa.revenue - na.nc) - ca.charges + pay.payments
    END                                                        AS collected_revenue,
    CASE WHEN p_branch_id IS NOT NULL THEN NULL
         ELSE (sa.prev_revenue - na.prev_nc) - ca.prev_charges + pay.prev_payments
    END                                                        AS prev_collected_revenue
  FROM sales_agg sa
  CROSS JOIN nc_agg        na
  CROSS JOIN charges_agg   ca
  CROSS JOIN payments_agg  pay
  CROSS JOIN expenses_agg  ea
  CROSS JOIN purchases_agg pa
  CROSS JOIN stagnant_curr sc
  CROSS JOIN stagnant_prev sp;
END;
$function$;

REVOKE ALL     ON FUNCTION public._pay_reverse_party_charge(uuid, text, uuid, numeric, uuid, uuid) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public._pay_reverse_party_charge(uuid, text, uuid, numeric, uuid, uuid) FROM anon, authenticated;
GRANT  EXECUTE ON FUNCTION public._pay_reverse_party_charge(uuid, text, uuid, numeric, uuid, uuid) TO service_role;

REVOKE ALL     ON FUNCTION public.reporting_credit_notes_in_window(uuid, timestamptz, timestamptz, uuid) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.reporting_credit_notes_in_window(uuid, timestamptz, timestamptz, uuid) FROM anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.reporting_credit_notes_in_window(uuid, timestamptz, timestamptz, uuid) TO service_role;

REVOKE ALL     ON FUNCTION public.rpc_period_comparison(date, date, date, date) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.rpc_period_comparison(date, date, date, date) FROM anon;
GRANT  EXECUTE ON FUNCTION public.rpc_period_comparison(date, date, date, date) TO authenticated, service_role;

REVOKE ALL     ON FUNCTION public.rpc_dashboard_kpi_summary(timestamptz, timestamptz, timestamptz, timestamptz, uuid) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.rpc_dashboard_kpi_summary(timestamptz, timestamptz, timestamptz, timestamptz, uuid) FROM anon;
GRANT  EXECUTE ON FUNCTION public.rpc_dashboard_kpi_summary(timestamptz, timestamptz, timestamptz, timestamptz, uuid) TO authenticated, service_role;

COMMENT ON FUNCTION public._pay_reverse_party_charge(uuid, text, uuid, numeric, uuid, uuid) IS
  'delete-guard-ledgers (party-account-charge): reversión del cargo de un '
  'tercero (cliente o proveedor) por el borrado de la operación que lo '
  'originó. Traduce el P0409 interno de c30_register_*_account_movement a '
  'P0425. Solo callable desde RPCs SECURITY DEFINER de este módulo.';

COMMENT ON FUNCTION public.reporting_credit_notes_in_window(uuid, timestamptz, timestamptz, uuid) IS
  'kpi-branch-consistency (D1, grupo 6, OQ-1 híbrida firmada 2026-08-12): '
  'fuente única de la regla de notas de crédito (movement_type=credit_note, '
  'imputación por created_at, ABS(amount)) consumida por '
  'get_dashboard_financials y rpc_dashboard_kpi_summary. Atribuye la NC a la '
  'sucursal de su documento origen (reference_id -> sales_orders.branch_id, '
  'NOT NULL). Fail-closed: NC sin sales_order resuelta no resta bajo filtro '
  'de sucursal, sí resta sin filtro. Interna: solo la llaman funciones '
  'SECURITY DEFINER (REVOKE de anon/authenticated abajo).';

COMMENT ON FUNCTION public.rpc_period_comparison(date, date, date, date) IS NULL;

COMMENT ON FUNCTION public.rpc_dashboard_kpi_summary(timestamptz, timestamptz, timestamptz, timestamptz, uuid) IS NULL;
