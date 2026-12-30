-- =============================================================================
-- ROLLBACK de 20261098000001_factura_ab_responsable_inscripto (governance CRÍTICO)
--
-- Restaura las cuatro funciones reescritas (pg_get_functiondef vivo de prod al
-- 2026-12-30), sus permisos y COMMENT, la vista v_products_with_stock sin
-- iva_rate, y borra las funciones nuevas. Las columnas, sus CHECK y el índice
-- son aditivos y QUEDAN (no se pierde el desglose de lo ya emitido; las
-- funciones restauradas no los leen). Deja otra vez la puerta directa de
-- rpc_emit_pending_cae como estaba. Re-ejecutable.
-- =============================================================================

BEGIN;

DROP FUNCTION IF EXISTS public.rpc_preview_sale_invoice(uuid);
DROP FUNCTION IF EXISTS public.rpc_emit_sale_invoice(uuid, uuid, jsonb);
DROP FUNCTION IF EXISTS public.rpc_emit_sale_invoice(uuid, uuid);
DROP FUNCTION IF EXISTS public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text);
DROP FUNCTION IF EXISTS public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer);
DROP FUNCTION IF EXISTS public.rpc_fiscal_document_claim_pending(uuid, integer);
DROP FUNCTION IF EXISTS public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date, jsonb);
DROP FUNCTION IF EXISTS public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date);
DROP FUNCTION IF EXISTS public._fiscal_sale_invoice_plan(uuid, uuid);
DROP FUNCTION IF EXISTS public._fiscal_iva_breakdown_error(jsonb, numeric, numeric, numeric, integer);
DROP FUNCTION IF EXISTS public._fiscal_invoice_a_block(uuid);
DROP FUNCTION IF EXISTS public._fiscal_line_iva_rate(uuid, uuid, numeric);

CREATE OR REPLACE FUNCTION public.rpc_emit_pending_cae(p_comprobante_type text, p_total numeric, p_client_id uuid DEFAULT NULL::uuid, p_point_of_sale_id uuid DEFAULT NULL::uuid, p_receptor_doc_tipo integer DEFAULT NULL::integer, p_receptor_doc_nro text DEFAULT NULL::text, p_neto numeric DEFAULT NULL::numeric, p_iva_amount numeric DEFAULT NULL::numeric, p_iva_alicuota_id integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid                    uuid;
  v_account_id             uuid;
  v_profile                RECORD;
  v_pv                     RECORD;
  v_effective_pv_id        uuid;
  v_active_pv_count        integer;
  v_doc_number             bigint;
  v_doc_id                 uuid;
  -- fiscal-emit-cae-consumidor-final (#579): escalares en vez de
  -- `v_client RECORD`. Un escalar declarado sin asignar es NULL al leerlo;
  -- un RECORD sin asignar levanta 55000 al leer cualquiera de sus campos —
  -- y el caso "sin cliente" (consumidor final) nunca lo asigna a propósito.
  v_client_legal_name      text;
  v_client_iva_condition   text;
BEGIN
  v_uid := (SELECT auth.uid());
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT cai INTO v_account_id FROM current_account_ids() AS cai LIMIT 1;
  IF v_account_id IS NULL THEN
    RAISE EXCEPTION 'Usuario sin cuenta activa' USING ERRCODE = 'P0403';
  END IF;

  -- Guard: solo owner/admin puede emitir
  IF NOT public.is_account_writer(v_account_id) THEN
    RAISE EXCEPTION 'unauthorized: only owner or admin can emit fiscal documents'
      USING ERRCODE = 'P0401';
  END IF;

  -- Obtener perfil fiscal de la cuenta
  SELECT id, iva_condition, ambiente INTO v_profile
  FROM   public.fiscal_profiles
  WHERE  account_id = v_account_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'fiscal_profile_not_found: la cuenta no tiene perfil fiscal configurado'
      USING ERRCODE = 'P0404';
  END IF;

  -- v3-snapshot-pattern (D4): FiscalIdentitySnapshot del receptor — derivar
  -- razón social y condición IVA desde clients si hay client_id. NULL si
  -- no hay cliente identificado (consumidor final, comportamiento previo).
  --
  -- fiscal-riesgos-residuales (R4): `AND account_id = v_account_id`. Sin ese
  -- filtro, un client_id ajeno copiaba la identidad fiscal de otra cuenta al
  -- comprobante propio — y desde OQ-3 esa condición IVA viaja a ARCA.
  IF p_client_id IS NOT NULL THEN
    SELECT legal_name, iva_condition INTO v_client_legal_name, v_client_iva_condition
    FROM   public.clients
    WHERE  id = p_client_id
      AND  account_id = v_account_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'client_not_found: el cliente no existe o no pertenece a la cuenta'
        USING ERRCODE = 'P0404';
    END IF;
  END IF;

  -- Resolver PV efectivo (D11). Los tres SELECT toman FOR SHARE: conflictúa
  -- con el FOR NO KEY UPDATE que toma una desactivación/cambio de
  -- predeterminado concurrente (fiscal-riesgos-residuales / TOCTOU hallado en
  -- red-team de punto-venta-seleccion), así que esta RPC espera a que esa
  -- transacción termine y vuelve a evaluar is_active/is_default con datos
  -- ya committeados en vez de emitir sobre un PV que está a punto de
  -- desactivarse.
  IF p_point_of_sale_id IS NOT NULL THEN
    SELECT id, numero INTO v_pv
    FROM   public.points_of_sale
    WHERE  id = p_point_of_sale_id
      AND  account_id = v_account_id
      AND  is_active = TRUE
    FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'point_of_sale_not_found_or_inactive: el punto de venta no existe, no pertenece a la cuenta o está inactivo'
        USING ERRCODE = 'P0404';
    END IF;
    v_effective_pv_id := v_pv.id;

  ELSE
    SELECT count(*) INTO v_active_pv_count
    FROM   public.points_of_sale
    WHERE  account_id = v_account_id AND is_active = TRUE;

    IF v_active_pv_count = 0 THEN
      RAISE EXCEPTION 'no_active_point_of_sale: la cuenta no tiene puntos de venta activos'
        USING ERRCODE = 'P0404';
    ELSIF v_active_pv_count > 1 THEN
      -- punto-venta-seleccion (D3): con varios activos y sin PV explícito, el
      -- predeterminado de la cuenta resuelve la ambigüedad. Sin predeterminado,
      -- P0422 como antes. `is_active` redundante con el CHECK
      -- points_of_sale_default_is_active: defensa en profundidad.
      SELECT id, numero INTO v_pv
      FROM   public.points_of_sale
      WHERE  account_id = v_account_id
        AND  is_active  = TRUE
        AND  is_default = TRUE
      FOR SHARE;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'ambiguous_point_of_sale: la cuenta tiene % puntos de venta activos — especificá point_of_sale_id', v_active_pv_count
          USING ERRCODE = 'P0422';
      END IF;
      v_effective_pv_id := v_pv.id;
    ELSE
      SELECT id, numero INTO v_pv
      FROM   public.points_of_sale
      WHERE  account_id = v_account_id AND is_active = TRUE
      FOR SHARE;
      -- Hallazgo de red-team (TOCTOU): con FOR SHARE, si el ÚNICO activo se
      -- desactivó en la transacción que este SELECT esperó, la fila deja de
      -- matchear el WHERE al re-evaluarse y NOT FOUND es real (no sólo
      -- teórico) — P0404 explícito en vez de dejar v_pv.id en NULL y
      -- reventar más abajo, en rpc_next_document_number, con otro error.
      IF NOT FOUND THEN
        RAISE EXCEPTION 'no_active_point_of_sale: la cuenta no tiene puntos de venta activos'
          USING ERRCODE = 'P0404';
      END IF;
      v_effective_pv_id := v_pv.id;
    END IF;
  END IF;

  -- Reservar número (lock corto, fuera de transacción larga de la venta — C-29)
  v_doc_number := public.rpc_next_document_number(v_effective_pv_id, p_comprobante_type);

  -- Insertar comprobante en pending_cae (SIN tocar AFIP — D5). v3-snapshot-pattern:
  -- persistir receptor_legal_name/receptor_iva_condition (D4), además del
  -- receptor + IVA ya existentes (fiscal-receptor-iva-relay).
  INSERT INTO public.fiscal_documents (
    account_id, fiscal_profile_id, point_of_sale_id,
    comprobante_type, punto_de_venta, number,
    client_id, total, status,
    receptor_doc_tipo, receptor_doc_nro, neto, iva_amount, iva_alicuota_id,
    receptor_legal_name, receptor_iva_condition
  ) VALUES (
    v_account_id, v_profile.id, v_effective_pv_id,
    p_comprobante_type, v_pv.numero, v_doc_number,
    p_client_id, COALESCE(p_total, 0), 'pending_cae',
    p_receptor_doc_tipo, p_receptor_doc_nro, p_neto, p_iva_amount, p_iva_alicuota_id,
    v_client_legal_name, v_client_iva_condition
  )
  RETURNING id INTO v_doc_id;

  -- v3-document-status-history (RN-A2): creación del comprobante → historial
  PERFORM public.record_status_transition(
    v_account_id, 'fiscal_document', v_doc_id, NULL, 'pending_cae', v_uid, NULL);

  RETURN jsonb_build_object(
    'fiscal_document_id', v_doc_id,
    'point_of_sale_id',   v_effective_pv_id,
    'punto_de_venta',     v_pv.numero,
    'comprobante_type',   p_comprobante_type,
    'number',             v_doc_number,
    'status',             'pending_cae'
  );
END;
$function$

;

REVOKE ALL ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer) TO authenticated, service_role;
COMMENT ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer) IS
$c$Emite un comprobante fiscal en pending_cae para una VENTA. RPC de USUARIO: conserva EXECUTE para authenticated. fiscal-riesgos-residuales (R4): el client_id tiene que pertenecer a la cuenta (P0404) — sin ese filtro copiaba la identidad fiscal de un cliente ajeno, que desde OQ-3 viaja a ARCA como CondicionIVAReceptorId. punto-venta-seleccion (D3): sin point_of_sale_id y con varios PV activos usa el predeterminado de la cuenta (is_default); sin predeterminado, P0422 ambiguous_point_of_sale como antes.$c$;

CREATE OR REPLACE FUNCTION public.rpc_emit_sale_invoice(p_sales_order_id uuid, p_point_of_sale_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid               uuid;
  v_account_id        uuid;
  v_order             RECORD;
  v_profile           RECORD;
  v_client            RECORD;
  v_comprobante_type  text;
  v_receptor_doc_tipo integer;
  v_receptor_doc_nro  text;
  v_emit_result       jsonb;
  v_existing_status   text;   -- venta-editable-sin-cae (D5)
  -- venta-editable-vs-promocion-legacy (D6): la orden tiene que reflejar su venta.
  v_ops_rows          integer;
  v_ops_total         numeric(15,2);
  v_ops_client_diff   integer;
BEGIN
  -- ── 0. Autenticación ──────────────────────────────────────────────────────
  v_uid := (SELECT auth.uid());
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT cai INTO v_account_id FROM current_account_ids() AS cai LIMIT 1;
  IF v_account_id IS NULL THEN
    RAISE EXCEPTION 'Usuario sin cuenta activa' USING ERRCODE = 'P0403';
  END IF;

  -- ── 1. Cargar la orden con lock (anti doble-emisión concurrente) ──────────
  SELECT so.id, so.account_id, so.status, so.fiscal_document_id,
         so.total, so.client_id, so.sale_operation_id
  INTO   v_order
  FROM   public.sales_orders so
  WHERE  so.id = p_sales_order_id
    AND  so.account_id = v_account_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'sales_order_not_found: orden de venta no encontrada o no pertenece a la cuenta'
      USING ERRCODE = 'P0404';
  END IF;

  -- Validar estado: solo confirmadas
  IF v_order.status != 'confirmed' THEN
    RAISE EXCEPTION 'order_not_confirmed: la orden debe estar en estado confirmed para facturar (estado actual: %)',
      v_order.status
      USING ERRCODE = 'P0400';
  END IF;

  -- Idempotencia: si ya tiene un comprobante que NO es terminal-inocuo → 409.
  -- venta-editable-sin-cae (D5): ALLOW-LIST deliberada, no deny-list. Sólo
  -- 'rejected' (nunca existió fiscalmente) y 'voided' (anulado por editar o
  -- borrar la venta, antes de salir hacia ARCA) habilitan volver a facturar.
  -- Cualquier otro valor —incluido uno que no exista hoy— BLOQUEA: un
  -- deny-list ("NOT IN (pending_cae, authorized)") convertiría un status
  -- futuro desconocido en una SEGUNDA factura real, que es el peor bug
  -- posible en este dominio (lección de #577/#580: guards cerrados por
  -- defecto). v_existing_status NULL (FK colgada, imposible hoy) bloquea igual.
  -- La orden ya está tomada con FOR UPDATE más arriba, y acá se toma también
  -- el comprobante, así que este chequeo y el UPDATE de más abajo son
  -- atómicos contra otra emisión Y contra la anulación de la edición.
  -- Efecto lateral DECLARADO y deseado: cierra el bug preexistente de que una
  -- orden cuyo único comprobante quedó 'rejected' no se podía volver a
  -- facturar NUNCA (el guard era incondicional al status).
  IF v_order.fiscal_document_id IS NOT NULL THEN
    SELECT fd.status INTO v_existing_status
    FROM   public.fiscal_documents fd
    WHERE  fd.id = v_order.fiscal_document_id
    FOR UPDATE;

    IF v_existing_status IS NULL OR v_existing_status NOT IN ('rejected', 'voided') THEN
      RAISE EXCEPTION 'already_invoiced: la orden ya tiene un comprobante fiscal asociado (fiscal_document_id=%, status=%)',
        v_order.fiscal_document_id, COALESCE(v_existing_status, 'desconocido')
        USING ERRCODE = 'P0409';
    END IF;
  END IF;

  -- ── 1-bis. La orden coincide con su venta (venta-editable-vs-promocion-legacy, D6)
  -- Guard FAIL-CLOSED en el punto donde el daño se vuelve real: un comprobante
  -- por un importe o un receptor que ya no son los de la venta. La orden la
  -- mantienen sincronizada la promoción y la edición (helper único
  -- _sales_order_sync_from_operation); si algún camino, hoy o futuro, la
  -- desincroniza, acá se RECHAZA en vez de facturar. sales se LEE sin lock a
  -- propósito: tomarla después de sales_orders invertiría el orden global de
  -- locks (sales → sales_orders → fiscal_documents) y abriría un deadlock
  -- contra la edición. No hace falta: con la orden tomada, ninguna edición ni
  -- borrado de esta operación puede commitear (los dos pasan por esta fila).
  -- Importes a 2 decimales de los dos lados (hay filas de sales con más).
  IF v_order.sale_operation_id IS NULL THEN
    RAISE EXCEPTION 'sales_order_out_of_sync: la orden % no está vinculada a ninguna venta — no se puede facturar', p_sales_order_id
      USING ERRCODE = 'P0409';
  END IF;

  SELECT count(*),
         round(COALESCE(sum(COALESCE(s.total, s.amount * s.quantity)), 0), 2),
         count(*) FILTER (WHERE s.client_id IS DISTINCT FROM v_order.client_id)
  INTO   v_ops_rows, v_ops_total, v_ops_client_diff
  FROM   public.sales s
  WHERE  s.operation_id = v_order.sale_operation_id
    AND  s.account_id   = v_account_id;

  IF v_ops_rows = 0
     OR v_ops_total IS DISTINCT FROM round(v_order.total, 2)
     OR v_ops_client_diff > 0 THEN
    RAISE EXCEPTION 'sales_order_out_of_sync: la orden % no coincide con su venta (orden %, venta %, líneas %) — volvé a preparar la venta para facturar',
      p_sales_order_id, round(v_order.total, 2), v_ops_total, v_ops_rows
      USING ERRCODE = 'P0409';
  END IF;

  -- ── 2. Leer perfil fiscal del emisor ──────────────────────────────────────
  SELECT id, iva_condition INTO v_profile
  FROM   public.fiscal_profiles
  WHERE  account_id = v_account_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'fiscal_profile_not_found: la cuenta no tiene perfil fiscal configurado'
      USING ERRCODE = 'P0404';
  END IF;

  -- OQ-1: bloquear si el emisor es RI (Factura A/B fuera de alcance MVP — D8)
  IF v_profile.iva_condition = 'responsable_inscripto' THEN
    RAISE EXCEPTION 'ri_not_supported: la facturación A/B para Responsables Inscriptos aún no está disponible. Completá la configuración cuando se habilite la función.'
      USING ERRCODE = 'P0401';
  END IF;

  -- ── 3. Resolver tipo de comprobante (D3) ─────────────────────────────────
  -- MVP: monotributista → factura_c (único caso soportado tras el guard OQ-1)
  v_comprobante_type := 'factura_c';

  -- ── 4. Derivar receptor desde clients (C-22) (D5) ────────────────────────
  -- Sin client_id o sin tax_id → NULL/NULL (el WSFEAdapter lo convierte a 99/0)
  v_receptor_doc_tipo := NULL;
  v_receptor_doc_nro  := NULL;

  IF v_order.client_id IS NOT NULL THEN
    SELECT iva_condition, tax_id INTO v_client
    FROM   public.clients
    WHERE  id = v_order.client_id
      AND  account_id = v_account_id;

    IF FOUND AND v_client.tax_id IS NOT NULL THEN
      -- Responsable Inscripto con CUIT → DocTipo 80
      IF v_client.iva_condition = 'responsable_inscripto' THEN
        v_receptor_doc_tipo := 80;
        v_receptor_doc_nro  := v_client.tax_id;
      -- Monotributista u otro con tax_id → tratar como DNI (DocTipo 96)
      ELSIF v_client.iva_condition IN ('monotributista', 'exento') THEN
        v_receptor_doc_tipo := 96;
        v_receptor_doc_nro  := v_client.tax_id;
      END IF;
      -- consumidor_final con tax_id → seguir como NULL (99/0)
    END IF;
  END IF;

  -- ── 5. Emitir comprobante vía pipeline existente ──────────────────────────
  -- Llama rpc_emit_pending_cae con neto/IVA en NULL (Factura C no discrimina)
  v_emit_result := public.rpc_emit_pending_cae(
    p_comprobante_type  => v_comprobante_type,
    p_total             => v_order.total,
    p_client_id         => v_order.client_id,
    p_point_of_sale_id  => p_point_of_sale_id,
    p_receptor_doc_tipo => v_receptor_doc_tipo,
    p_receptor_doc_nro  => v_receptor_doc_nro,
    p_neto              => NULL,
    p_iva_amount        => NULL,
    p_iva_alicuota_id   => NULL
  );

  -- ── 6. Vincular el comprobante a la orden (mismo commit) ─────────────────
  UPDATE public.sales_orders
  SET    fiscal_document_id = (v_emit_result->>'fiscal_document_id')::uuid
  WHERE  id = p_sales_order_id;

  -- Enriquecer la respuesta con el status de la orden (OQ-3)
  v_emit_result := v_emit_result || jsonb_build_object(
    'sales_order_id', p_sales_order_id,
    'status',         'pending_cae'
  );

  RETURN v_emit_result;
END;
$function$

;

REVOKE ALL ON FUNCTION public.rpc_emit_sale_invoice(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_emit_sale_invoice(uuid, uuid) TO postgres, authenticated, service_role;
COMMENT ON FUNCTION public.rpc_emit_sale_invoice(uuid, uuid) IS
$c$facturar-venta-afip (D1/D2/D3/D5/D6): emite un comprobante AFIP para una SalesOrder confirmada sin comprobante. Atómico: valida (P0404/P0400/P0409) + resuelve tipo (monotributista→factura_c; OQ-1: bloquea RI con P0401) + deriva receptor (CUIT→80, DNI→96, sin id→NULL/NULL) + llama rpc_emit_pending_cae + UPDATE sales_orders.fiscal_document_id en un commit. Apply manual: npx supabase db push (nunca MCP apply_migration).$c$;

CREATE OR REPLACE FUNCTION public.rpc_fiscal_document_claim_pending(p_doc_id uuid, p_max_attempts integer DEFAULT 10)
 RETURNS TABLE(id uuid, account_id uuid, fiscal_profile_id uuid, point_of_sale_id uuid, comprobante_type text, punto_de_venta integer, number bigint, total numeric, status text, cae text, cae_due_date date, attempts integer, next_attempt_at timestamp with time zone, last_error text, receptor_doc_tipo smallint, receptor_doc_nro text, neto numeric, iva_amount numeric, iva_alicuota_id smallint, cuit text, ambiente text, cae_submit_unconfirmed_at timestamp with time zone, arca_requested_number bigint, cae_submit_started_at timestamp with time zone, receptor_iva_condition text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
  UPDATE public.fiscal_documents fd
  SET next_attempt_at = now() + interval '5 minutes'
  FROM public.fiscal_profiles fp
  WHERE fd.id = p_doc_id
    AND fp.id = fd.fiscal_profile_id
    AND fd.status = 'pending_cae'
    AND (fd.next_attempt_at IS NULL OR fd.next_attempt_at <= now())
    AND fd.attempts < p_max_attempts
    -- G4 (#577): un envío no confirmado NUNCA se vuelve a reclamar automáticamente.
    -- R1: cae_submit_started_at NO aparece acá A PROPÓSITO — un documento
    -- MARCADO sí se reclama, para RECONCILIARLO. Si lo excluyéramos, un
    -- documento cuyo proceso murió quedaría inalcanzable para siempre.
    AND fd.cae_submit_unconfirmed_at IS NULL
  RETURNING
    fd.id, fd.account_id, fd.fiscal_profile_id, fd.point_of_sale_id,
    fd.comprobante_type, fd.punto_de_venta, fd.number, fd.total,
    fd.status, fd.cae, fd.cae_due_date, fd.attempts, fd.next_attempt_at,
    fd.last_error,
    fd.receptor_doc_tipo, fd.receptor_doc_nro,
    fd.neto, fd.iva_amount, fd.iva_alicuota_id,
    fp.cuit, fp.ambiente,
    fd.cae_submit_unconfirmed_at, fd.arca_requested_number,
    fd.cae_submit_started_at, fd.receptor_iva_condition;
END;
$function$

;

REVOKE ALL ON FUNCTION public.rpc_fiscal_document_claim_pending(uuid, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_fiscal_document_claim_pending(uuid, integer) TO service_role;
COMMENT ON FUNCTION public.rpc_fiscal_document_claim_pending(uuid, integer) IS
$c$Lease optimista de 5 minutos sobre un comprobante pending_cae. Excluye a los CONGELADOS (#577) y NO excluye a los MARCADOS (fiscal-riesgos-residuales R1): un documento con cae_submit_started_at se reclama para RECONCILIARLO contra ARCA, nunca para pedirle un CAE nuevo. Interna: sólo postgres/service_role.$c$;

CREATE OR REPLACE FUNCTION public.rpc_fiscal_document_authorize(p_doc_id uuid, p_cae text, p_cae_due_date date, p_number bigint DEFAULT NULL::bigint, p_fecha_comprobante date DEFAULT NULL::date)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_matched   boolean;
  v_doc       RECORD;
  v_collision uuid;
  v_reason    text;
  v_new_num   bigint;
BEGIN
  SELECT fd.id, fd.point_of_sale_id, fd.comprobante_type, fd.number
    INTO v_doc
  FROM public.fiscal_documents fd
  WHERE fd.id = p_doc_id AND fd.status = 'pending_cae'
  FOR UPDATE;

  -- Idempotencia: ya authorized/rejected (o inexistente) → no-op, mismo
  -- contrato que el cuerpo anterior (UPDATE que no matcheaba → false).
  IF NOT FOUND THEN
    RETURN false;
  END IF;

  v_new_num := v_doc.number;

  IF p_number IS NOT NULL AND p_number <> v_doc.number THEN
    SELECT fd.id INTO v_collision
    FROM public.fiscal_documents fd
    WHERE fd.point_of_sale_id = v_doc.point_of_sale_id
      AND fd.comprobante_type = v_doc.comprobante_type
      AND fd.number           = p_number
      AND fd.status           = 'authorized'
      AND fd.id              <> p_doc_id
    LIMIT 1;

    IF v_collision IS NULL THEN
      -- ARCA es la fuente de verdad del número: lo adoptamos.
      v_new_num := p_number;
      v_reason  := format('ARCA_NUMBER_MISMATCH: local=%s arca=%s',
                          v_doc.number, p_number);

      -- Resincronizar el contador local SOLO hacia adelante (nunca hacia
      -- atrás: retroceder re-entregaría un número ya usado).
      UPDATE public.document_sequences ds
      SET last_number = p_number
      WHERE ds.point_of_sale_id = v_doc.point_of_sale_id
        AND ds.comprobante_type = v_doc.comprobante_type
        AND ds.last_number      < p_number;
    ELSE
      -- NUNCA sacrificar el CAE real por una colisión de número: se persiste
      -- el CAE y se conserva el número local, con rastro para revisión.
      v_reason := format(
        'ARCA_NUMBER_COLLISION: arca=%s ya usado por el documento %s; '
        'se conserva el numero local %s — requiere revision manual',
        p_number, v_collision, v_doc.number);
    END IF;
  END IF;

  BEGIN
    UPDATE public.fiscal_documents
    SET status       = 'authorized',
        cae          = p_cae,
        cae_due_date = p_cae_due_date,
        number       = v_new_num,
        -- factura-fiscal-imprimible (D5/D6): la fecha que ARCA confirmó y la
        -- foto del emisor se congelan en la MISMA transición real a authorized.
        -- Ni el camino idempotente (NOT FOUND arriba) ni la colisión
        -- irresoluble (EXCEPTION de abajo) las escriben.
        fecha_comprobante = p_fecha_comprobante,
        emisor_snapshot   = (
          SELECT jsonb_build_object(
                   'cuit',                fp.cuit,
                   'razon_social',        fp.razon_social,
                   'nombre_fantasia',     fp.nombre_fantasia,
                   'domicilio_comercial', fp.domicilio_comercial,
                   'iva_condition',       fp.iva_condition,
                   'iibb_condition',      fp.iibb_condition,
                   'iibb_numero',         fp.iibb_numero,
                   'inicio_actividades',  fp.inicio_actividades,
                   'ambiente',            fp.ambiente)
          FROM public.fiscal_profiles fp
          WHERE fp.id = fiscal_documents.fiscal_profile_id)
    WHERE id = p_doc_id AND status = 'pending_cae';

    v_matched := FOUND;
  EXCEPTION WHEN unique_violation THEN
    -- Red de la red (ronda adversarial de la implementación): el índice único
    -- parcial de arriba puede RECHAZAR este UPDATE si el número que queda
    -- (el de ARCA o, en la rama de colisión, el local) ya lo tiene otro
    -- comprobante autorizado del mismo PV y tipo. Sin este bloque, la
    -- excepción abortaría la RPC, el CAE REAL se perdería, el documento
    -- seguiría pending_cae y el próximo tick del cron le pediría OTRO CAE:
    -- una SEGUNDA factura real, que es justo el error que este change viene a
    -- cerrar. Así que el CAE se persiste igual, el estado NO se transiciona
    -- (honestamente no sabemos con qué número quedó el comprobante) y el
    -- documento se CONGELA con el mismo mecanismo de G4 para que el relay no
    -- vuelva a pedir nada. Resolución manual, con el CAE y el número ya
    -- guardados como pistas.
    UPDATE public.fiscal_documents
    SET cae                       = p_cae,
        cae_due_date              = p_cae_due_date,
        arca_requested_number     = COALESCE(p_number, arca_requested_number),
        cae_submit_unconfirmed_at = COALESCE(cae_submit_unconfirmed_at, now()),
        next_attempt_at           = NULL,
        last_error                = format(
          'ARCA_NUMBER_UNRESOLVABLE: el CAE %s se guardó pero el numero %s ya '
          'esta tomado por otro comprobante autorizado del mismo punto de venta '
          'y tipo. El documento queda CONGELADO (no se reintenta) y requiere '
          'resolucion manual.', p_cae, COALESCE(p_number, v_new_num))
    WHERE id = p_doc_id AND status = 'pending_cae';

    RETURN false;
  END;

  IF v_matched THEN
    -- El catálogo declara pending_cae→authorized con requires_reason=false:
    -- v_reason es NULL en el caso normal y lleva el desfasaje cuando lo hay.
    PERFORM public.rpc_record_fiscal_transition(p_doc_id, 'authorized', v_reason);
  END IF;

  RETURN v_matched;
END;
$function$

;

REVOKE ALL ON FUNCTION public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date) TO service_role;
COMMENT ON FUNCTION public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date) IS
$c$Transiciona un comprobante pending_cae → authorized con el CAE de ARCA y, si ARCA autorizó un número distinto al reservado localmente, PERSISTE el de ARCA (fuente de verdad) resincronizando document_sequences hacia adelante y dejando el desfasaje en document_status_history.reason. Ante colisión con otro comprobante ya autorizado conserva el número local y NUNCA pierde el CAE; si ni ese número es libre, guarda el CAE y CONGELA el documento en vez de dejar que la excepción del índice único haga perder el CAE (lo que provocaría una segunda factura real en el próximo tick del relay). p_number con DEFAULT NULL sostiene la ventana de despliegue (backend viejo, 3 args) — no es un overload: hay una sola función. factura-fiscal-imprimible: p_fecha_comprobante (DEFAULT NULL, misma ventana de despliegue) persiste la CbteFch que ARCA confirmó, y la misma transición real congela emisor_snapshot desde fiscal_profiles; ni el camino idempotente ni la colisión irresoluble escriben ninguna de las dos.$c$;

-- Vista sin iva_rate (CREATE OR REPLACE no puede quitar columnas: DROP + CREATE).
DROP VIEW IF EXISTS public.v_products_with_stock;
CREATE VIEW public.v_products_with_stock
WITH (security_invoker = true) AS
 SELECT p.id,
    p.user_id,
    p.name,
    p.price,
    p.cost,
    p.created_at,
    pc.name AS category,
    COALESCE(( SELECT max(bs.min_stock) AS max
           FROM branch_stock bs
          WHERE (bs.product_id = p.id)), (0)::numeric) AS min_stock,
    p.parent_id,
    p.barcode,
    p.is_variant,
    p.company_id,
    p.sku,
    p.account_id,
    p.deleted_at,
    p.stock_control_type,
    COALESCE(( SELECT sum(bs.quantity) AS sum
           FROM branch_stock bs
          WHERE (bs.product_id = p.id)), (0)::numeric) AS stock,
    p.category_id,
    COALESCE(p.base_unit_id, pp.base_unit_id) AS base_unit_id,
    p.scale_plu
   FROM ((products p
     LEFT JOIN product_categories pc ON ((pc.id = p.category_id)))
     LEFT JOIN products pp ON ((pp.id = p.parent_id)));

GRANT ALL ON public.v_products_with_stock TO anon, authenticated, service_role;
COMMENT ON VIEW public.v_products_with_stock IS
$c$C-21: vista de compatibilidad con stock = Σ branch_stock. productos-categorias-sku: + category_id (última columna) — la fuente de verdad de la categoría. ventas-unidades-conversion: min_stock numeric(15,4) (unidad base del producto). balanza-etiquetas-pos: + scale_plu (última columna).$c$;

COMMIT;
