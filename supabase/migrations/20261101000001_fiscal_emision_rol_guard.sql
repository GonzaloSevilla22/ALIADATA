-- =============================================================================
-- fiscal-config-rol-guard, Entrega B — governance CRÍTICO
-- (el PO aprobó el proposal el 2026-12-31)
--
-- CAUSA: rpc_emit_pending_cae comentaba «solo owner/admin puede emitir» y
-- validaba con is_account_writer, que desde v3-rbac-multirole es verdadera para
-- siete de los ocho roles. Depósito, compras y contable, que no registran una
-- venta por el formulario, podían convertirla en un comprobante fiscal. Y
-- rpc_next_document_number era ejecutable por la aplicación: cualquier rol de
-- carga podía adelantar la numeración local de un punto de venta sin emitir.
--
-- QUÉ HACE (design D9 y D10):
--   1. rpc_emit_pending_cae: el control de rol pasa a _account_assert_capability
--      con dueño, administrador, vendedor y cajero (CAN_INVOICE). Es el ÚNICO
--      cambio del cuerpo, que parte del pg_get_functiondef vivo de producción
--      (md5 de prosrc sin CR a289c8f94530784c365f2b09e3ee5eff; copia en
--      openspec/changes/fiscal-config-rol-guard/evidence/rpc_emit_pending_cae-partida.sql).
--      Todos los caminos de emisión de una venta pasan por acá: «Facturar»
--      (rpc_emit_sale_invoice), el POS con comprobante (_c29_confirm_order_core),
--      la emisión sin venta y la llamada directa.
--   2. rpc_next_document_number: sin EXECUTE para la aplicación. Las funciones
--      de emisión la siguen llamando con sus propios privilegios.
--
-- NO TOCA rpc_emit_sale_invoice, _c29_confirm_order_core ni la emisión de
-- suscripción de la plataforma (rpc_emit_subscription_payment_cae).
--
-- CONVIVENCIA: la firma y el resultado no cambian. Con el backend anterior, un
-- rol que no emite recibe P0403, que el handler global ya responde como 403.
-- Con el backend nuevo antes que esta migración, lo rechaza el backend.
--
-- MEDICIONES (producción, 2026-12-31): 43 asignaciones de rol activas, todas de
-- dueño: nadie pierde un permiso que hoy use.
--
-- IDEMPOTENTE. KPI_Validation la reaplica dos veces AL FINAL de la cadena,
-- después de 20261099000001 (que vuelve a dejar el cuerpo anterior).
-- ROLLBACK: supabase/migrations_bak/rollback_20261101000001_fiscal_emision_rol_guard.sql
-- =============================================================================

-- ── 0. Preflight ─────────────────────────────────────────────────────────────
DO $preflight$
DECLARE v_md5 text;
BEGIN
  IF to_regprocedure('public._account_assert_capability(uuid, text[], text)') IS NULL THEN
    RAISE EXCEPTION 'fiscal-emision-rol-guard PREFLIGHT: falta public._account_assert_capability(uuid, text[], text).';
  END IF;
  SELECT md5(replace(prosrc, chr(13), '')) INTO v_md5 FROM pg_proc
   WHERE oid = to_regprocedure('public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text)');
  IF v_md5 IS NULL OR v_md5 NOT IN ('a289c8f94530784c365f2b09e3ee5eff', '34dc10e07ee59ee6c3225876df28d7d9') THEN
    RAISE EXCEPTION 'fiscal-emision-rol-guard PREFLIGHT: el cuerpo vivo de rpc_emit_pending_cae cambió (md5 %, se esperaba % o %). Partir del cuerpo nuevo antes de aplicar.',
      COALESCE(v_md5, '<no existe>'), 'a289c8f94530784c365f2b09e3ee5eff', '34dc10e07ee59ee6c3225876df28d7d9';
  END IF;
END $preflight$;

-- ── 1. rpc_emit_pending_cae: quién emite ─────────────────────────────────────
CREATE OR REPLACE FUNCTION public.rpc_emit_pending_cae(p_comprobante_type text, p_total numeric, p_client_id uuid DEFAULT NULL::uuid, p_point_of_sale_id uuid DEFAULT NULL::uuid, p_receptor_doc_tipo integer DEFAULT NULL::integer, p_receptor_doc_nro text DEFAULT NULL::text, p_neto numeric DEFAULT NULL::numeric, p_iva_amount numeric DEFAULT NULL::numeric, p_iva_alicuota_id integer DEFAULT NULL::integer, p_iva_breakdown jsonb DEFAULT NULL::jsonb, p_receptor_address text DEFAULT NULL::text)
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
  -- factura-a-b-responsable-inscripto
  v_client_name            text;
  v_client_tax_id          text;
  v_is_ri                  boolean;
  v_error                  text;
BEGIN
  v_uid := (SELECT auth.uid());
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT cai INTO v_account_id FROM current_account_ids() AS cai LIMIT 1;
  IF v_account_id IS NULL THEN
    RAISE EXCEPTION 'Usuario sin cuenta activa' USING ERRCODE = 'P0403';
  END IF;

  -- fiscal-config-rol-guard (D9): emitir un comprobante de venta es de dueño,
  -- administrador, vendedor y cajero (CAN_INVOICE). P0401 sin rol de escritura,
  -- P0403 insufficient_role con un rol de carga que no emite. El ARRAY espeja
  -- CAN_INVOICE de backend/core/rbac.py y frontend/lib/rbac-capabilities.ts.
  PERFORM public._account_assert_capability(
    v_account_id, ARRAY['owner', 'admin', 'seller', 'cashier'],
    'tu rol no permite emitir comprobantes fiscales (requiere dueño, administrador, vendedor o cajero)');

  -- Obtener perfil fiscal de la cuenta
  SELECT id, iva_condition, ambiente INTO v_profile
  FROM   public.fiscal_profiles
  WHERE  account_id = v_account_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'fiscal_profile_not_found: la cuenta no tiene perfil fiscal configurado'
      USING ERRCODE = 'P0404';
  END IF;

  -- factura-a-b-responsable-inscripto (D7, D14): este es el punto por el que
  -- pasan todos los caminos, así que valida por sí mismo y ANTES de reservar
  -- número. Producción cerrada para el RI hasta la migración de apertura.
  v_is_ri := v_profile.iva_condition = 'responsable_inscripto';

  IF v_is_ri AND v_profile.ambiente IS DISTINCT FROM 'homologacion' THEN
    RAISE EXCEPTION 'ri_production_not_enabled: la Factura A y B estará disponible pronto.'
      USING ERRCODE = 'P0401';
  END IF;

  IF p_comprobante_type IS NULL OR p_comprobante_type NOT IN ('factura_a', 'factura_b', 'factura_c') THEN
    RAISE EXCEPTION 'invalid_comprobante_type: tipo de comprobante no soportado (%)', p_comprobante_type
      USING ERRCODE = 'P0422';
  END IF;

  IF v_is_ri IS DISTINCT FROM (p_comprobante_type IN ('factura_a', 'factura_b')) THEN
    RAISE EXCEPTION 'invalid_comprobante_for_issuer: un emisor % no emite %', v_profile.iva_condition, p_comprobante_type
      USING ERRCODE = 'P0422';
  END IF;

  -- v3-snapshot-pattern (D4): FiscalIdentitySnapshot del receptor — derivar
  -- razón social y condición IVA desde clients si hay client_id. NULL si
  -- no hay cliente identificado (consumidor final, comportamiento previo).
  --
  -- fiscal-riesgos-residuales (R4): `AND account_id = v_account_id`. Sin ese
  -- filtro, un client_id ajeno copiaba la identidad fiscal de otra cuenta al
  -- comprobante propio — y desde OQ-3 esa condición IVA viaja a ARCA.
  IF p_client_id IS NOT NULL THEN
    SELECT legal_name, iva_condition, name, tax_id
    INTO   v_client_legal_name, v_client_iva_condition, v_client_name, v_client_tax_id
    FROM   public.clients
    WHERE  id = p_client_id
      AND  account_id = v_account_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'client_not_found: el cliente no existe o no pertenece a la cuenta'
        USING ERRCODE = 'P0404';
    END IF;
  END IF;

  IF v_is_ri THEN
    IF p_comprobante_type = 'factura_a' THEN
      IF p_receptor_doc_tipo IS DISTINCT FROM 80
         OR COALESCE(p_receptor_doc_nro, '') !~ '^[0-9]{11}$'
         OR COALESCE(v_client_iva_condition, '') NOT IN ('responsable_inscripto', 'monotributista') THEN
        RAISE EXCEPTION 'receptor_invalid_for_type: la Factura A exige CUIT y un cliente Responsable Inscripto o monotributista'
          USING ERRCODE = 'P0422';
      END IF;
      v_error := public._fiscal_invoice_a_block(v_profile.id);
      IF v_error IS NOT NULL THEN
        RAISE EXCEPTION '%: no se puede emitir Factura A con la configuración fiscal actual', v_error
          USING ERRCODE = 'P0422';
      END IF;
    ELSIF v_client_iva_condition IN ('responsable_inscripto', 'monotributista')
          OR p_receptor_doc_tipo NOT IN (80, 96, 99) THEN
      RAISE EXCEPTION 'receptor_invalid_for_type: a un Responsable Inscripto o monotributista le corresponde Factura A'
        USING ERRCODE = 'P0422';
    END IF;

    -- factura-a-b-responsable-inscripto 11.0b (D20): lo que el plan ya exige,
    -- también por la llamada directa. Misma normalización que el plan.
    IF p_comprobante_type = 'factura_a' AND NULLIF(btrim(p_receptor_address), '') IS NULL THEN
      RAISE EXCEPTION 'receptor_address_required: la Factura A exige el domicilio fiscal del cliente'
        USING ERRCODE = 'P0422';
    END IF;
    IF p_client_id IS NOT NULL AND p_receptor_doc_tipo IN (80, 96)
       AND p_receptor_doc_nro IS DISTINCT FROM regexp_replace(COALESCE(v_client_tax_id, ''), '[[:space:].-]', '', 'g') THEN
      RAISE EXCEPTION 'receptor_document_mismatch: el documento del receptor no es el del cliente'
        USING ERRCODE = 'P0422';
    END IF;

    v_error := public._fiscal_iva_breakdown_error(p_iva_breakdown, p_total, p_neto, p_iva_amount, p_iva_alicuota_id);
    IF v_error IS NOT NULL THEN
      RAISE EXCEPTION 'iva_breakdown_invalid: %', v_error USING ERRCODE = 'P0422';
    END IF;

    -- La razón social del comprobante de un RI: la del cliente o, si falta, su
    -- nombre; sólo cuando el receptor está identificado o va Factura A.
    v_client_legal_name := CASE
      WHEN p_comprobante_type = 'factura_a' OR p_receptor_doc_tipo IN (80, 96)
      THEN COALESCE(NULLIF(btrim(v_client_legal_name), ''), NULLIF(btrim(v_client_name), ''))
    END;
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
    receptor_legal_name, receptor_iva_condition,
    iva_breakdown, receptor_address,
    ambiente
  ) VALUES (
    v_account_id, v_profile.id, v_effective_pv_id,
    p_comprobante_type, v_pv.numero, v_doc_number,
    p_client_id, COALESCE(p_total, 0), 'pending_cae',
    p_receptor_doc_tipo, p_receptor_doc_nro, p_neto, p_iva_amount, p_iva_alicuota_id,
    v_client_legal_name, v_client_iva_condition,
    -- En una Factura C quedan NULL, venga lo que venga.
    CASE WHEN v_is_ri THEN p_iva_breakdown END,
    CASE WHEN v_is_ri THEN NULLIF(btrim(p_receptor_address), '') END,
    -- 11.0a (D19): la misma lectura del perfil que decidió D14.
    v_profile.ambiente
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
$function$;

COMMENT ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text) IS
  'Emite un comprobante fiscal en pending_cae para una VENTA. RPC de USUARIO: conserva EXECUTE para authenticated. fiscal-riesgos-residuales (R4): el client_id tiene que pertenecer a la cuenta (P0404) — sin ese filtro copiaba la identidad fiscal de un cliente ajeno, que desde OQ-3 viaja a ARCA como CondicionIVAReceptorId. punto-venta-seleccion (D3): sin point_of_sale_id y con varios PV activos usa el predeterminado de la cuenta (is_default); sin predeterminado, P0422 ambiguous_point_of_sale como antes. factura-a-b-responsable-inscripto (D7/D14): valida tipo, emisor, receptor y desglose antes de reservar número (P0422); el Responsable Inscripto sólo emite con ambiente homologacion (P0401 ri_production_not_enabled). fiscal-config-rol-guard (D9): sólo emiten dueño, administrador, vendedor y cajero (CAN_INVOICE): P0401 sin rol de escritura, P0403 insufficient_role con un rol de carga que no emite.';

REVOKE ALL ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text) TO authenticated, service_role;

-- ── 2. rpc_next_document_number: interna ─────────────────────────────────────
REVOKE ALL ON FUNCTION public.rpc_next_document_number(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_next_document_number(uuid, text) TO service_role;

-- ── 3. Introspección ─────────────────────────────────────────────────────────
DO $introspect$
DECLARE
  v_failures text[] := '{}';
  v_emit oid := to_regprocedure('public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text)');
  v_next oid := to_regprocedure('public.rpc_next_document_number(uuid, text)');
BEGIN
  IF (SELECT md5(replace(prosrc, chr(13), '')) FROM pg_proc WHERE oid = v_emit) IS DISTINCT FROM '34dc10e07ee59ee6c3225876df28d7d9' THEN
    v_failures := v_failures || 'rpc_emit_pending_cae no quedó con el cuerpo nuevo'::text;
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'rpc_emit_pending_cae') <> 1 THEN
    v_failures := v_failures || 'hay más de una rpc_emit_pending_cae'::text;
  END IF;
  IF has_function_privilege('anon', v_emit, 'EXECUTE') OR NOT has_function_privilege('authenticated', v_emit, 'EXECUTE') THEN
    v_failures := v_failures || 'ACL de rpc_emit_pending_cae distinta de la esperada'::text;
  END IF;
  IF has_function_privilege('anon', v_next, 'EXECUTE') OR has_function_privilege('authenticated', v_next, 'EXECUTE') THEN
    v_failures := v_failures || 'rpc_next_document_number sigue ejecutable por la aplicación'::text;
  END IF;
  IF array_length(v_failures, 1) > 0 THEN
    RAISE EXCEPTION E'fiscal-emision-rol-guard (introspección) FALLÓ:\n  %', array_to_string(v_failures, E'\n  ');
  END IF;
  RAISE NOTICE 'fiscal-emision-rol-guard (introspección): OK — emiten dueño, administrador, vendedor y cajero; la reserva de número es interna.';
END $introspect$;
