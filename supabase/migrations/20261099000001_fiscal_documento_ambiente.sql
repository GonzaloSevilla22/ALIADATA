-- =============================================================================
-- factura-a-b-responsable-inscripto, entrega 11.0 (11.0a + 11.0b) — governance CRÍTICO
--
-- CAUSA: fiscal_documents no guardaba el ambiente en el que se emitió.
-- rpc_fiscal_document_claim_pending devolvía el ambiente ACTUAL del perfil, así
-- que un pending_cae se enviaba (y se reconciliaba) en el ambiente que tuviera el
-- perfil al reclamarlo: una Factura C de homologación salía REAL si el perfil
-- pasaba a producción antes del envío. Además quedaban dos residuos del acceso
-- directo por PostgREST (Factura A sin domicilio o con documento ajeno;
-- factura_a_confirmada_at escribible con cualquier fecha). Y
-- rpc_emit_subscription_payment_cae (EXECUTE para authenticated) no controlaba
-- que quien llama sea administrador de plataforma: sólo la numeración exigía ser
-- owner/admin de la cuenta emisora.
--
-- QUÉ HACE (design D19, D20, D21):
--   1. fiscal_documents.ambiente + CHECK de valores + CHECK «pendiente ⇒ ambiente».
--   2. Backfill: foto del emisor; pendientes, ambiente actual del perfil; los
--      terminales sin foto quedan NULL («no registrado», no se inventa).
--      Sólo escribe la columna nueva: los disparadores de UPDATE de la tabla
--      actúan sólo ante un cambio de status, así que no hay eventos, historial
--      ni notificaciones.
--   3. Sello en las dos RPCs de emisión + disparador (completa el NULL e impide
--      cambiarlo).
--   4. claim_pending devuelve fd.ambiente (misma firma y columnas) y authorize
--      congela en emisor_snapshot el ambiente del comprobante.
--   5. D20: la rama RI de rpc_emit_pending_cae exige domicilio en la A y el
--      documento del cliente. La rama de Factura C no cambia.
--   6. D21: factura_a_confirmada_at la fecha el servidor.
--   7. D22: rpc_emit_subscription_payment_cae exige is_admin() (P0401).
--
-- CONVIVENCIA: no cambia ninguna firma ni la forma de ningún resultado. El
-- backend desplegado funciona igual antes y después.
--
-- MEDICIONES (producción, 2026-12-31): 3 perfiles (los tres en produccion); sólo
-- Facturas C; 0 pendientes; 68 autorizadas con foto en produccion; 7 terminales
-- (6 autorizadas y 1 rechazada) sin foto.
--
-- CUERPOS DE PARTIDA (md5 de pg_get_functiondef VIVO, sin CR):
--   rpc_emit_pending_cae               b4c6bfeaa7aa12192524faee1b7b3675
--   rpc_emit_subscription_payment_cae  a74f516057f5346fe88d8ba026f918d8
--   rpc_fiscal_document_claim_pending  7dbe50162a26a18a2788b478a74a8a79
--   rpc_fiscal_document_authorize      ead94f48ae021cbb902dbd826033c251
-- El preflight compara md5(prosrc) y aborta si alguno no es ni el de partida ni
-- el que deja esta migración (reaplicación).
--
-- ⚠️ Toda migración posterior que redefina estas funciones tiene que rebasar el
-- paso de idempotencia de KPI_Validation.yml en el mismo PR.
--
-- ROLLBACK: openspec/changes/factura-a-b-responsable-inscripto/evidence/rollback-11.0.sql
-- =============================================================================

-- ── 0. Preflight ─────────────────────────────────────────────────────────────
DO $preflight$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text)', 'f93c829c88a9455a10d10be07ad9da24', 'a289c8f94530784c365f2b09e3ee5eff'),
    ('public.rpc_emit_subscription_payment_cae(text, uuid, integer, text)', 'e74c2ca7524c74cbeb3fa6640ecc3403', 'be61cf34d64cb2f6f61b18af633aa97e'),
    ('public.rpc_fiscal_document_claim_pending(uuid, integer)', '77764ced80a0eb18e0b3ec70fcb7c91e', '7ecbfa5cc556424e17f92c30e6a25e5e'),
    ('public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date, jsonb)', '898c21d354479894b2bbd3cd9e45bd65', '689a163deb812867f99b1a850aec85f2')
  ) AS t(sig, md5_old, md5_new)
  LOOP
    SELECT md5(replace(prosrc, chr(13), '')) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure(r.sig);
    IF v_md5 IS NULL OR v_md5 NOT IN (r.md5_old, r.md5_new) THEN
      RAISE EXCEPTION 'fiscal-documento-ambiente PREFLIGHT: el cuerpo vivo de % cambió (md5 %, se esperaba % o %). Partir del cuerpo nuevo antes de aplicar.', r.sig, COALESCE(v_md5, '<no existe>'), r.md5_old, r.md5_new;
    END IF;
  END LOOP;
END $preflight$;

-- ── 1. Columna y disparador (antes del backfill y de los CHECK) ──────────────
ALTER TABLE public.fiscal_documents ADD COLUMN IF NOT EXISTS ambiente text;

COMMENT ON COLUMN public.fiscal_documents.ambiente IS
  'Ambiente de ARCA (homologacion | produccion) en el que se emitió el comprobante. El relay envía y reconcilia en él. NULL sólo en terminales anteriores a 20261099000001 sin foto del emisor: no registrado.';

CREATE OR REPLACE FUNCTION public.fn_fiscal_document_ambiente()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF TG_OP = 'INSERT' THEN
    -- Punto de paso obligado: cubre todo camino que inserte sin nombrar la columna.
    IF NEW.ambiente IS NULL THEN
      SELECT fp.ambiente INTO NEW.ambiente
      FROM   public.fiscal_profiles fp
      WHERE  fp.id = NEW.fiscal_profile_id;
    END IF;
  ELSIF OLD.ambiente IS NOT NULL AND NEW.ambiente IS DISTINCT FROM OLD.ambiente THEN
    RAISE EXCEPTION 'FISCAL_AMBIENTE_INMUTABLE: el ambiente en el que se emitió el comprobante no cambia (% → %)',
      OLD.ambiente, COALESCE(NEW.ambiente, '<NULL>')
      USING ERRCODE = 'P0423';
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_fiscal_document_ambiente() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_fiscal_document_ambiente_sello ON public.fiscal_documents;
CREATE TRIGGER trg_fiscal_document_ambiente_sello
  BEFORE INSERT ON public.fiscal_documents
  FOR EACH ROW EXECUTE FUNCTION public.fn_fiscal_document_ambiente();

DROP TRIGGER IF EXISTS trg_fiscal_document_ambiente_inmutable ON public.fiscal_documents;
CREATE TRIGGER trg_fiscal_document_ambiente_inmutable
  BEFORE UPDATE OF ambiente ON public.fiscal_documents
  FOR EACH ROW EXECUTE FUNCTION public.fn_fiscal_document_ambiente();

-- ── 2. Backfill ──────────────────────────────────────────────────────────────
UPDATE public.fiscal_documents
SET    ambiente = emisor_snapshot->>'ambiente'
WHERE  ambiente IS NULL
  AND  emisor_snapshot->>'ambiente' IN ('homologacion', 'produccion');

-- Los pendientes (marcados y congelados incluidos): el ambiente que hoy usaría el relay.
UPDATE public.fiscal_documents fd
SET    ambiente = fp.ambiente
FROM   public.fiscal_profiles fp
WHERE  fp.id = fd.fiscal_profile_id
  AND  fd.ambiente IS NULL
  AND  fd.status = 'pending_cae';

-- ── 3. CHECK ─────────────────────────────────────────────────────────────────
DO $checks$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('fiscal_documents_ambiente_check',         'ambiente IN (''homologacion'', ''produccion'')'),
    ('fiscal_documents_pending_ambiente_check', 'status <> ''pending_cae'' OR ambiente IS NOT NULL')
  ) AS t(con, expr)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                   WHERE conname = r.con AND conrelid = 'public.fiscal_documents'::regclass) THEN
      EXECUTE format('ALTER TABLE public.fiscal_documents ADD CONSTRAINT %I CHECK (%s)', r.con, r.expr);
    END IF;
  END LOOP;
END $checks$;

-- ── 4. Funciones (CREATE OR REPLACE, firma idéntica: conserva COMMENT) ───────

-- 4.1 Emisión de una venta: sello + D20.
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

REVOKE ALL ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text) TO authenticated, service_role;

-- 4.2 Emisión por pago de suscripción: sello + D22.
CREATE OR REPLACE FUNCTION public.rpc_emit_subscription_payment_cae(p_receipt_id text, p_point_of_sale_id uuid DEFAULT NULL::uuid, p_receptor_doc_tipo integer DEFAULT 99, p_receptor_doc_nro text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_receipt          RECORD;
  v_profile          RECORD;
  v_pv               RECORD;
  v_effective_pv_id  uuid;
  v_active_pv_count  integer;
  v_doc_number       bigint;
  v_doc_id           uuid;
  v_receipt_uuid     uuid;
BEGIN
  -- factura-a-b-responsable-inscripto 11.0b (D22): antes de leer nada y de
  -- reservar número. Sin auth.uid() también rechaza.
  IF NOT public.is_admin() THEN
    RAISE EXCEPTION 'unauthorized: only a platform admin can emit subscription payment documents'
      USING ERRCODE = 'P0401';
  END IF;

  BEGIN
    v_receipt_uuid := p_receipt_id::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'receipt_not_found: receipt_id is not a valid UUID: %', p_receipt_id
      USING ERRCODE = 'P0404';
  END;

  SELECT be.id, be.amount, be.user_id, be.to_plan
  INTO   v_receipt
  FROM   billing_events be
  WHERE  be.id = v_receipt_uuid
    AND  be.event_type IN ('plan_upgraded', 'subscription_payment_approved');

  IF NOT FOUND THEN
    RAISE EXCEPTION 'receipt_not_found: no se encontró el recibo de pago: %', p_receipt_id
      USING ERRCODE = 'P0404';
  END IF;

  IF EXISTS (
    SELECT 1 FROM fiscal_documents
    WHERE  subscription_payment_id = p_receipt_id
  ) THEN
    RAISE EXCEPTION 'already_emitted: ya existe un comprobante para el recibo: %', p_receipt_id
      USING ERRCODE = 'P0409';
  END IF;

  -- Perfil fiscal del admin de plataforma (Aliadata). owner_user_id (no owner_id).
  SELECT fp.id, fp.iva_condition, fp.ambiente, fp.account_id
  INTO   v_profile
  FROM   fiscal_profiles fp
  JOIN   accounts a ON a.id = fp.account_id
  JOIN   profiles pr ON pr.id = a.owner_user_id
  WHERE  pr.role = 'admin'
  LIMIT  1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'fiscal_profile_not_found: la cuenta admin no tiene perfil fiscal configurado'
      USING ERRCODE = 'P0404';
  END IF;

  IF p_point_of_sale_id IS NOT NULL THEN
    SELECT id, numero INTO v_pv
    FROM   points_of_sale
    WHERE  id = p_point_of_sale_id
      AND  account_id = v_profile.account_id
      AND  is_active = TRUE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'point_of_sale_not_found_or_inactive: el punto de venta no existe o está inactivo'
        USING ERRCODE = 'P0404';
    END IF;
    v_effective_pv_id := v_pv.id;

  ELSE
    SELECT count(*) INTO v_active_pv_count
    FROM   points_of_sale
    WHERE  account_id = v_profile.account_id AND is_active = TRUE;

    IF v_active_pv_count = 0 THEN
      RAISE EXCEPTION 'no_active_point_of_sale: la cuenta no tiene puntos de venta activos'
        USING ERRCODE = 'P0404';
    ELSIF v_active_pv_count > 1 THEN
      RAISE EXCEPTION 'ambiguous_point_of_sale: la cuenta tiene % puntos de venta activos — especificá point_of_sale_id', v_active_pv_count
        USING ERRCODE = 'P0422';
    ELSE
      SELECT id, numero INTO v_pv
      FROM   points_of_sale
      WHERE  account_id = v_profile.account_id AND is_active = TRUE;
      v_effective_pv_id := v_pv.id;
    END IF;
  END IF;

  v_doc_number := public.rpc_next_document_number(v_effective_pv_id, 'factura_c');

  -- INSERT con subscription_payment_id (idempotencia) + receptor persistido.
  -- Normalizamos DocTipo=99 → NULL para que el adapter aplique su default consistente.
  -- v3-snapshot-pattern: no hay fila en clients para el suscriptor de plataforma
  -- → receptor_legal_name/receptor_iva_condition quedan NULL (sin fuente, D3/D4).
  INSERT INTO public.fiscal_documents (
    account_id, fiscal_profile_id, point_of_sale_id,
    comprobante_type, punto_de_venta, number,
    total, status,
    subscription_payment_id,
    receptor_doc_tipo, receptor_doc_nro,
    ambiente
  ) VALUES (
    v_profile.account_id, v_profile.id, v_effective_pv_id,
    'factura_c', v_pv.numero, v_doc_number,
    COALESCE(v_receipt.amount, 0), 'pending_cae',
    p_receipt_id,
    NULLIF(p_receptor_doc_tipo, 99), p_receptor_doc_nro,
    v_profile.ambiente
  )
  RETURNING id INTO v_doc_id;

  RETURN jsonb_build_object(
    'fiscal_document_id',       v_doc_id,
    'point_of_sale_id',         v_effective_pv_id,
    'punto_de_venta',           v_pv.numero,
    'comprobante_type',         'factura_c',
    'number',                   v_doc_number,
    'status',                   'pending_cae',
    'subscription_payment_id',  p_receipt_id,
    'total',                    COALESCE(v_receipt.amount, 0)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_emit_subscription_payment_cae(text, uuid, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_emit_subscription_payment_cae(text, uuid, integer, text) TO authenticated, service_role;

-- 4.3 Relay: el ambiente es el del comprobante (sin respaldo al del perfil).
CREATE OR REPLACE FUNCTION public.rpc_fiscal_document_claim_pending(p_doc_id uuid, p_max_attempts integer DEFAULT 10)
 RETURNS TABLE(id uuid, account_id uuid, fiscal_profile_id uuid, point_of_sale_id uuid, comprobante_type text, punto_de_venta integer, number bigint, total numeric, status text, cae text, cae_due_date date, attempts integer, next_attempt_at timestamp with time zone, last_error text, receptor_doc_tipo smallint, receptor_doc_nro text, neto numeric, iva_amount numeric, iva_alicuota_id smallint, cuit text, ambiente text, cae_submit_unconfirmed_at timestamp with time zone, arca_requested_number bigint, cae_submit_started_at timestamp with time zone, receptor_iva_condition text, iva_breakdown jsonb)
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
    fp.cuit, fd.ambiente,
    fd.cae_submit_unconfirmed_at, fd.arca_requested_number,
    fd.cae_submit_started_at, fd.receptor_iva_condition,
    fd.iva_breakdown;
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_fiscal_document_claim_pending(uuid, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_fiscal_document_claim_pending(uuid, integer) TO service_role;

-- 4.4 Autorización: la foto del emisor lleva el ambiente del comprobante.
CREATE OR REPLACE FUNCTION public.rpc_fiscal_document_authorize(p_doc_id uuid, p_cae text, p_cae_due_date date, p_number bigint DEFAULT NULL::bigint, p_fecha_comprobante date DEFAULT NULL::date, p_observaciones jsonb DEFAULT NULL::jsonb)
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
  v_obs       jsonb;        -- factura-a-b-responsable-inscripto (D16)
  v_obs_at    timestamptz;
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

  -- D16: una observación NUNCA puede costar un CAE — una lista con forma
  -- inesperada se descarta en vez de hacer fallar la escritura.
  IF jsonb_typeof(p_observaciones) = 'array' THEN
    IF jsonb_array_length(p_observaciones) > 0 THEN
      v_obs := p_observaciones;
      v_obs_at := clock_timestamp();
    END IF;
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
        arca_observaciones = v_obs,
        arca_observado_at  = v_obs_at,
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
                   'ambiente',            fiscal_documents.ambiente)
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
        arca_observaciones        = v_obs,
        arca_observado_at         = v_obs_at,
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
$function$;

REVOKE ALL ON FUNCTION public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date, jsonb) TO service_role;

-- ── 5. D21: la confirmación de la modalidad de Factura A la fecha el servidor ─
-- clock_timestamp() (no now()): se compara contra fiscal_documents.arca_observado_at,
-- que también es clock_timestamp().
CREATE OR REPLACE FUNCTION public.fn_fiscal_profile_factura_a_confirmada()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
BEGIN
  IF NEW.factura_a_confirmada_at IS NOT NULL THEN
    IF TG_OP = 'INSERT' THEN
      NEW.factura_a_confirmada_at := clock_timestamp();
    ELSIF NEW.factura_a_confirmada_at IS DISTINCT FROM OLD.factura_a_confirmada_at THEN
      NEW.factura_a_confirmada_at := clock_timestamp();
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.fn_fiscal_profile_factura_a_confirmada() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_fiscal_profile_factura_a_confirmada ON public.fiscal_profiles;
CREATE TRIGGER trg_fiscal_profile_factura_a_confirmada
  BEFORE INSERT OR UPDATE OF factura_a_confirmada_at ON public.fiscal_profiles
  FOR EACH ROW EXECUTE FUNCTION public.fn_fiscal_profile_factura_a_confirmada();

-- ── 6. Introspección ─────────────────────────────────────────────────────────
DO $verify$
DECLARE
  r record;
  v_n int;
BEGIN
  FOR r IN SELECT unnest(ARRAY['rpc_emit_pending_cae', 'rpc_emit_subscription_payment_cae',
                               'rpc_fiscal_document_claim_pending', 'rpc_fiscal_document_authorize']) AS fn LOOP
    SELECT count(*) INTO v_n FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION 'fiscal-documento-ambiente: se esperaba UNA definición de % y hay %', r.fn, v_n;
    END IF;
  END LOOP;
  SELECT count(*) INTO v_n FROM public.fiscal_documents WHERE status = 'pending_cae' AND ambiente IS NULL;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'fiscal-documento-ambiente: quedaron % pendientes sin ambiente', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM public.fiscal_documents WHERE ambiente IS NULL;
  RAISE NOTICE 'fiscal-documento-ambiente (introspección): OK. Comprobantes terminales sin ambiente registrado: %.', v_n;
END $verify$;
