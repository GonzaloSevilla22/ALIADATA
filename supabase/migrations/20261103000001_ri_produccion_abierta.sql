-- =============================================================================
-- factura-a-b-responsable-inscripto, tarea 11.3 (apertura, paso 2) — CRÍTICO
-- (visto bueno escrito del PO para abrir producción: 2026-12-31)
--
-- HABILITA LA EMISIÓN FISCAL REAL de Factura A y B: un Responsable Inscripto
-- con ambiente 'produccion' deja de recibir P0401 ri_production_not_enabled.
--
-- QUÉ HACE (design D14): CREATE OR REPLACE desde el cuerpo vivo de las dos
-- funciones que tenían la condición, quitando ese bloque IF (y, en el plan, el
-- comentario que lo precedía; en la emisión, se corrige la frase del comentario
-- que decía que producción seguía cerrada). Actualiza los COMMENT de las dos y
-- el de rpc_emit_sale_invoice (su cuerpo no se toca). Misma firma, mismos
-- permisos, sin cambios de datos. Idempotente. No toca el control de rol de la emisión, el
-- sello del ambiente (D19), los controles de la Factura A (D20) ni la Factura C.
--
-- CUERPOS (md5 de prosrc sin CR)            partida -> nuevo
--   _fiscal_sale_invoice_plan  ea8cc580f72a005d7f595a181e073b42 -> 491319cdca250c0c88ef9caa0eaad9ff
--   rpc_emit_pending_cae       34dc10e07ee59ee6c3225876df28d7d9 -> 16bb191c76ec1f4b740880a486752acb
--
-- CONVIVENCIA: el backend y el frontend anteriores funcionan con las funciones
-- nuevas. Los nuevos, con las viejas, muestran el texto de la base sin el código.
--
-- ⚠️ Toda migración posterior que redefina alguna de estas dos funciones tiene
-- que rebasar el paso de idempotencia de KPI_Validation.yml en el mismo PR.
--
-- ROLLBACK (vuelve a cerrar producción):
--   supabase/migrations_bak/rollback_20261103000001_ri_produccion_abierta.sql
-- =============================================================================

-- ── 0. Preflight ─────────────────────────────────────────────────────────────
DO $preflight$
DECLARE r record; v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public._fiscal_sale_invoice_plan(uuid, uuid)',
     'ea8cc580f72a005d7f595a181e073b42', '491319cdca250c0c88ef9caa0eaad9ff'),
    ('public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text)',
     '34dc10e07ee59ee6c3225876df28d7d9', '16bb191c76ec1f4b740880a486752acb')
  ) AS t(sig, md5_partida, md5_nuevo)
  LOOP
    SELECT md5(replace(prosrc, chr(13), '')) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure(r.sig);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.md5_partida, r.md5_nuevo) THEN
      RAISE EXCEPTION 'ri-produccion-abierta PREFLIGHT: el cuerpo vivo de % cambió (md5 %, se esperaba % o %). Partir del cuerpo nuevo antes de aplicar.',
        r.sig, COALESCE(v_md5, '<no existe>'), r.md5_partida, r.md5_nuevo;
    END IF;
  END LOOP;
END $preflight$;

-- ── 1. El plan de la vista previa y de «Facturar» ────────────────────────────
CREATE OR REPLACE FUNCTION public._fiscal_sale_invoice_plan(p_sales_order_id uuid, p_account_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path TO 'public'
AS $fn$
DECLARE
  v_profile       record;
  v_order         record;
  v_client        record;
  v_doc           text := '';
  v_doc_valid     boolean := true;
  v_cond          text;
  v_type          text;
  v_doc_tipo      integer := 99;
  v_doc_nro       text := '0';
  v_legal         text;
  v_address       text;
  v_block         text;
  v_blockers      jsonb := '[]'::jsonb;
  v_warnings      jsonb := '[]'::jsonb;
  v_lines_total   numeric;
  v_default_lines integer;
  v_alicuotas     jsonb;
  v_lineas        jsonb;
  v_neto          numeric(15,2);
  v_iva           numeric(15,2);
  v_negative      boolean;
  v_zero_iva      boolean;
BEGIN
  SELECT id, cuit, iva_condition, ambiente, iva_rate_default INTO v_profile
  FROM   public.fiscal_profiles WHERE account_id = p_account_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'fiscal_profile_not_found: la cuenta no tiene perfil fiscal configurado'
      USING ERRCODE = 'P0404';
  END IF;
  IF v_profile.iva_condition <> 'responsable_inscripto' THEN
    RAISE EXCEPTION 'invoice_preview_not_applicable: la vista previa es sólo para emisores Responsables Inscriptos'
      USING ERRCODE = 'P0422';
  END IF;

  SELECT id, total, client_id INTO v_order
  FROM   public.sales_orders WHERE id = p_sales_order_id AND account_id = p_account_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'sales_order_not_found: orden de venta no encontrada o no pertenece a la cuenta'
      USING ERRCODE = 'P0404';
  END IF;

  -- ── Receptor ───────────────────────────────────────────────────────────────
  IF v_order.client_id IS NOT NULL THEN
    SELECT name, legal_name, iva_condition, tax_id, fiscal_address INTO v_client
    FROM   public.clients WHERE id = v_order.client_id AND account_id = p_account_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'client_not_found: el cliente no existe o no pertenece a la cuenta'
        USING ERRCODE = 'P0404';
    END IF;
    v_cond := v_client.iva_condition;
    v_doc := regexp_replace(COALESCE(v_client.tax_id, ''), '[[:space:].-]', '', 'g');
  END IF;

  IF v_doc <> '' AND (v_doc !~ '^[0-9]+$' OR length(v_doc) NOT IN (7, 8, 11)) THEN
    v_doc_valid := false;
    v_blockers := v_blockers || jsonb_build_object('code', 'client_document_invalid',
      'message', 'Revisá el CUIT o DNI del cliente.');
  ELSIF length(v_doc) = 11 THEN
    v_doc_tipo := 80;
    v_doc_nro := v_doc;
    IF v_doc = regexp_replace(v_profile.cuit, '[^0-9]', '', 'g') THEN
      v_blockers := v_blockers || jsonb_build_object('code', 'client_is_issuer',
        'message', 'El cliente tiene tu mismo CUIT.');
    END IF;
  ELSIF length(v_doc) IN (7, 8) THEN
    v_doc_tipo := 96;
    v_doc_nro := v_doc;
  END IF;

  IF v_doc_valid AND v_cond IS NULL AND length(v_doc) = 11 THEN
    -- De la condición depende la letra: no se adivina.
    v_blockers := v_blockers || jsonb_build_object('code', 'client_condition_missing',
      'message', 'Indicá la condición frente al IVA de este cliente: de eso depende si va Factura A o B.');
  ELSE
    v_type := CASE WHEN v_cond IN ('responsable_inscripto', 'monotributista') THEN 'factura_a' ELSE 'factura_b' END;
  END IF;

  IF v_doc_valid AND v_cond IN ('responsable_inscripto', 'monotributista', 'exento') AND length(v_doc) <> 11 THEN
    v_blockers := v_blockers || jsonb_build_object('code', 'client_cuit_missing',
      'message', 'Falta el CUIT del cliente.');
  END IF;

  IF v_order.client_id IS NOT NULL THEN
    IF v_type = 'factura_a' OR v_doc_tipo IN (80, 96) THEN
      v_legal := COALESCE(NULLIF(btrim(v_client.legal_name), ''), NULLIF(btrim(v_client.name), ''));
      v_address := NULLIF(btrim(v_client.fiscal_address), '');
    END IF;
  END IF;

  IF v_type = 'factura_a' THEN
    IF v_legal IS NULL THEN
      v_blockers := v_blockers || jsonb_build_object('code', 'client_legal_name_missing',
        'message', 'Falta la razón social del cliente.');
    ELSIF NULLIF(btrim(v_client.legal_name), '') IS NULL THEN
      v_warnings := v_warnings || jsonb_build_object('code', 'legal_name_missing_uses_name',
        'message', 'El cliente no tiene razón social cargada: se usa su nombre.');
    END IF;
    IF v_address IS NULL THEN
      v_blockers := v_blockers || jsonb_build_object('code', 'client_address_missing',
        'message', 'Falta el domicilio fiscal del cliente.');
    END IF;
    v_block := public._fiscal_invoice_a_block(v_profile.id);
    IF v_block IS NOT NULL THEN
      v_blockers := v_blockers || jsonb_build_object('code', v_block, 'message', CASE v_block
        WHEN 'invoice_a_mode_missing' THEN 'Indicá en la configuración fiscal qué Factura A te habilitó ARCA.'
        WHEN 'invoice_a_mode_unsupported' THEN 'La app todavía emite sólo la Factura A sin leyenda.'
        ELSE 'ARCA indicó que tu habilitación para emitir Factura A está pendiente. Resolvé el trámite y volvé a confirmar la modalidad en la configuración fiscal.' END);
    END IF;
  ELSIF v_type = 'factura_b' AND v_doc = '' AND v_cond IS NULL THEN
    v_warnings := v_warnings || jsonb_build_object('code', 'consumer_final_without_data',
      'message', 'Va a salir Factura B a consumidor final. Si tu cliente es Responsable Inscripto o monotributista, cargá sus datos antes.');
  END IF;

  -- ── Importes: precios finales, neto por diferencia (design D4 y D5) ────────
  WITH lines AS (
    SELECT i.id, i.subtotal,
           public._fiscal_line_iva_rate(p_account_id, i.product_id, NULL) AS own_rate
    FROM   public.sales_order_items i
    WHERE  i.sales_order_id = p_sales_order_id AND i.account_id = p_account_id
  ), rated AS (
    SELECT id, subtotal, COALESCE(own_rate, v_profile.iva_rate_default) AS rate, own_rate IS NULL AS used_default
    FROM   lines
  ), groups AS (
    SELECT rate, sum(subtotal) AS total, round(sum(subtotal) * rate / (100 + rate), 2) AS iva
    FROM   rated GROUP BY rate
  ), per_line AS (
    -- Reparto entre líneas por RESTO MAYOR: cada línea parte del piso en
    -- centavos de su IVA exacto, y los centavos que faltan para llegar al IVA
    -- del grupo van a las de mayor resto (desempate por id). Así ninguna queda
    -- negativa ni por encima de su subtotal y todas quedan a menos de un centavo
    -- de su valor exacto. El IVA y el neto por alícuota salen del total del grupo.
    SELECT e.id, e.subtotal, e.rate,
           floor(e.exact * 100) / 100 AS floor_iva,
           row_number() OVER (PARTITION BY e.rate
                              ORDER BY e.exact * 100 - floor(e.exact * 100) DESC, e.id) AS remainder_rank
    FROM   (SELECT r.id, r.subtotal, r.rate, r.subtotal * r.rate / (100 + r.rate) AS exact FROM rated r) e
  ), adjusted AS (
    SELECT p.id, p.subtotal, p.rate,
           p.floor_iva
           + CASE WHEN p.remainder_rank <= (g.iva - sum(p.floor_iva) OVER (PARTITION BY p.rate)) * 100
                  THEN 0.01 ELSE 0 END AS iva
    FROM   per_line p JOIN groups g ON g.rate = p.rate
  )
  SELECT
    (SELECT COALESCE(sum(total), 0) FROM groups),
    (SELECT count(*) FROM rated WHERE used_default),
    (SELECT COALESCE(jsonb_agg(jsonb_build_object(
              'id', CASE g.rate WHEN 2.5 THEN 9 WHEN 5 THEN 8 WHEN 10.5 THEN 4 WHEN 21 THEN 5 WHEN 27 THEN 6 END,
              'rate', trim_scale(g.rate)::text,
              'base', (g.total - g.iva)::numeric(15,2)::text,
              'amount', g.iva::numeric(15,2)::text) ORDER BY g.rate DESC), '[]'::jsonb)
       FROM groups g WHERE g.total <> 0),
    (SELECT COALESCE(jsonb_agg(jsonb_build_object(
              'item_id', a.id,
              'rate', trim_scale(a.rate)::text,
              'net', (a.subtotal - a.iva)::numeric(15,2)::text,
              'iva', a.iva::numeric(15,2)::text) ORDER BY a.id), '[]'::jsonb)
       FROM adjusted a),
    (SELECT COALESCE(sum(total - iva), 0) FROM groups),
    (SELECT COALESCE(sum(iva), 0) FROM groups),
    (SELECT COALESCE(bool_or(total < 0), false) FROM groups),
    (SELECT COALESCE(bool_or(total > 0 AND iva = 0), false) FROM groups)
  INTO v_lines_total, v_default_lines, v_alicuotas, v_lineas, v_neto, v_iva, v_negative, v_zero_iva;

  IF round(v_lines_total, 2) IS DISTINCT FROM round(v_order.total, 2) THEN
    v_blockers := v_blockers || jsonb_build_object('code', 'lines_total_mismatch',
      'message', 'El total de la venta no coincide con la suma de sus líneas.');
  END IF;
  IF v_order.total <= 0 THEN
    v_blockers := v_blockers || jsonb_build_object('code', 'total_not_positive',
      'message', 'No se puede facturar una venta sin importe positivo.');
  END IF;
  IF v_negative THEN
    v_blockers := v_blockers || jsonb_build_object('code', 'iva_group_negative',
      'message', 'Las líneas de una alícuota suman un importe negativo.');
  END IF;
  IF v_zero_iva THEN
    v_blockers := v_blockers || jsonb_build_object('code', 'iva_rounds_to_zero',
      'message', 'El importe es tan chico que el IVA de una alícuota redondea a cero.');
  END IF;
  IF v_default_lines > 0 THEN
    v_warnings := v_warnings || jsonb_build_object('code', 'default_iva_rate_used',
      'message', format('%s línea(s) usan la alícuota por defecto de la cuenta (%s %%).',
                        v_default_lines, trim_scale(v_profile.iva_rate_default)));
  END IF;

  RETURN jsonb_build_object(
    'comprobante_type', v_type,
    'letter', CASE v_type WHEN 'factura_a' THEN 'A' WHEN 'factura_b' THEN 'B' END,
    'total', v_order.total,
    'neto', v_neto,
    'iva_amount', v_iva,
    'iva_alicuota_id', CASE WHEN jsonb_array_length(v_alicuotas) = 1 THEN (v_alicuotas->0->>'id')::integer END,
    'iva_breakdown', jsonb_build_object('alicuotas', v_alicuotas, 'lineas', v_lineas),
    'receptor', jsonb_build_object(
      'client_id', v_order.client_id,
      'legal_name', v_legal,
      'iva_condition', v_cond,
      'doc_tipo', v_doc_tipo,
      'doc_nro', v_doc_nro,
      'address', v_address),
    'blockers', v_blockers,
    'warnings', v_warnings);
END;
$fn$;

COMMENT ON FUNCTION public._fiscal_sale_invoice_plan(uuid, uuid) IS
  'Interna. Plan único de facturación de un emisor RI: tipo, receptor, desglose, bloqueos y avisos. Lo usan rpc_preview_sale_invoice y rpc_emit_sale_invoice. factura-a-b-responsable-inscripto (D2). Vale en homologacion y en produccion (apertura, 20261103000001).';

-- ── 2. rpc_emit_pending_cae: el punto por el que pasan todos los caminos ─────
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
  -- número. El Responsable Inscripto emite en el ambiente de su perfil (producción abierta: 20261103000001).
  v_is_ri := v_profile.iva_condition = 'responsable_inscripto';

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
  'Emite un comprobante fiscal en pending_cae para una VENTA. RPC de USUARIO: conserva EXECUTE para authenticated. fiscal-riesgos-residuales (R4): el client_id tiene que pertenecer a la cuenta (P0404) — sin ese filtro copiaba la identidad fiscal de un cliente ajeno, que desde OQ-3 viaja a ARCA como CondicionIVAReceptorId. punto-venta-seleccion (D3): sin point_of_sale_id y con varios PV activos usa el predeterminado de la cuenta (is_default); sin predeterminado, P0422 ambiguous_point_of_sale como antes. factura-a-b-responsable-inscripto (D7/D14): valida tipo, emisor, receptor y desglose antes de reservar número (P0422); el Responsable Inscripto emite en el ambiente de su perfil, también en produccion (apertura, 20261103000001). fiscal-config-rol-guard (D9): sólo emiten dueño, administrador, vendedor y cajero (CAN_INVOICE): P0401 sin rol de escritura, P0403 insufficient_role con un rol de carga que no emite.';

-- rpc_emit_sale_invoice: sólo el texto descriptivo; decía que producción seguía cerrada.
COMMENT ON FUNCTION public.rpc_emit_sale_invoice(uuid, uuid, jsonb) IS
  'facturar-venta-afip (D1/D2/D3/D5/D6): emite un comprobante AFIP para una SalesOrder confirmada sin comprobante. Atómico: valida (P0404/P0400/P0409) + resuelve tipo (monotributista→factura_c; OQ-1: bloquea RI con P0401) + deriva receptor (CUIT→80, DNI→96, sin id→NULL/NULL) + llama rpc_emit_pending_cae + UPDATE sales_orders.fiscal_document_id en un commit. Apply manual: npx supabase db push (nunca MCP apply_migration). factura-a-b-responsable-inscripto: el RI ya no se bloquea en homologacion — emite A o B por _fiscal_sale_invoice_plan (P0422 invoice_data_incomplete, P0409 invoice_plan_changed); el Responsable Inscripto emite A o B en el ambiente de su perfil, también en produccion (apertura, 20261103000001).';

-- ── 3. Permisos (los vivos) ──────────────────────────────────────────────────
REVOKE ALL ON FUNCTION public._fiscal_sale_invoice_plan(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._fiscal_sale_invoice_plan(uuid, uuid) TO service_role;

REVOKE ALL ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text) TO authenticated, service_role;

-- ── 4. Introspección ─────────────────────────────────────────────────────────
DO $introspect$
DECLARE r record; v_oid oid;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('_fiscal_sale_invoice_plan', 'public._fiscal_sale_invoice_plan(uuid, uuid)',
     '491319cdca250c0c88ef9caa0eaad9ff', false, false),
    ('rpc_emit_pending_cae', 'public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text)',
     '16bb191c76ec1f4b740880a486752acb', true, true)
  ) AS t(name, sig, md5_body, auth_x, definer)
  LOOP
    v_oid := to_regprocedure(r.sig);
    IF v_oid IS NULL OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.name) <> 1 THEN
      RAISE EXCEPTION 'ri-produccion-abierta (introspección): % debe tener UNA definición', r.name;
    END IF;
    IF (SELECT md5(replace(prosrc, chr(13), '')) FROM pg_proc WHERE oid = v_oid) <> r.md5_body THEN
      RAISE EXCEPTION 'ri-produccion-abierta (introspección): el cuerpo de % no es el esperado', r.name;
    END IF;
    IF position('ri_production_not_enabled' in (SELECT prosrc FROM pg_proc WHERE oid = v_oid)) > 0 THEN
      RAISE EXCEPTION 'ri-produccion-abierta (introspección): % todavía cierra producción', r.name;
    END IF;
    IF has_function_privilege('anon', v_oid, 'EXECUTE')
       OR has_function_privilege('authenticated', v_oid, 'EXECUTE') IS DISTINCT FROM r.auth_x
       OR NOT has_function_privilege('service_role', v_oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'ri-produccion-abierta (introspección): permisos inesperados en %', r.name;
    END IF;
    IF (SELECT prosecdef FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM r.definer THEN
      RAISE EXCEPTION 'ri-produccion-abierta (introspección): SECURITY DEFINER inesperado en %', r.name;
    END IF;
    IF obj_description(v_oid, 'pg_proc') IS NULL THEN
      RAISE EXCEPTION 'ri-produccion-abierta (introspección): % sin COMMENT', r.name;
    END IF;
  END LOOP;
  RAISE NOTICE 'ri-produccion-abierta (introspección): OK — un Responsable Inscripto emite A y B también en produccion.';
END $introspect$;
