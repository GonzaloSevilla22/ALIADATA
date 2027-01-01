-- =============================================================================
-- factura-a-b-responsable-inscripto, tarea 11.0c (apertura, paso 1) — CRÍTICO
--
-- CAUSA: _fiscal_invoice_a_block (bloqueo de la Factura A por la observación
-- 10234) decidía de qué ambiente era cada comprobante con
-- COALESCE(emisor_snapshot->>'ambiente', <ambiente actual del perfil>). Un
-- comprobante sin foto (congelado por colisión de número) se contaba en el
-- ambiente que tuviera HOY el perfil. Desde 20261099000001 el comprobante guarda
-- su ambiente: se lee la columna. Con ambiente NULL no cuenta para ninguno.
--
-- QUÉ HACE: CREATE OR REPLACE desde el cuerpo vivo; cambia sólo esa condición.
-- Misma firma, mismos permisos, sin cambios de datos. Idempotente.
--
-- CONVIVENCIA: el backend viejo y el nuevo funcionan con la función vieja y con
-- la nueva (no cambia firma ni resultado; la columna existe desde 20261099000001).
--
-- CUERPO DE PARTIDA (md5 de prosrc sin CR): e9a4eddaa6816b02b6e2a2954482d755
-- CUERPO NUEVO:                             e4717cdea030ea95231208fa6c32274f
--
-- ⚠️ Toda migración posterior que redefina esta función tiene que rebasar el
-- paso de idempotencia de KPI_Validation.yml en el mismo PR.
--
-- ROLLBACK: supabase/migrations_bak/rollback_20261102000001_fiscal_invoice_a_block_ambiente.sql
-- =============================================================================

-- ── 0. Preflight ─────────────────────────────────────────────────────────────
DO $preflight$
DECLARE
  v_md5 text;
BEGIN
  SELECT md5(replace(prosrc, chr(13), '')) INTO v_md5 FROM pg_proc
  WHERE oid = to_regprocedure('public._fiscal_invoice_a_block(uuid)');
  IF v_md5 IS NULL OR v_md5 NOT IN ('e9a4eddaa6816b02b6e2a2954482d755', 'e4717cdea030ea95231208fa6c32274f') THEN
    RAISE EXCEPTION 'fiscal-invoice-a-block-ambiente PREFLIGHT: el cuerpo vivo de _fiscal_invoice_a_block cambió (md5 %, se esperaba e9a4eddaa6816b02b6e2a2954482d755 o e4717cdea030ea95231208fa6c32274f). Partir del cuerpo nuevo antes de aplicar.', COALESCE(v_md5, '<no existe>');
  END IF;
END $preflight$;

-- ── 1. Función ───────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._fiscal_invoice_a_block(p_fiscal_profile_id uuid)
RETURNS text
LANGUAGE plpgsql STABLE
SET search_path TO 'public'
AS $fn$
DECLARE
  v_profile record;
BEGIN
  SELECT factura_a_modalidad, factura_a_confirmada_at, ambiente INTO v_profile
  FROM   public.fiscal_profiles WHERE id = p_fiscal_profile_id;

  IF v_profile.factura_a_modalidad IS NULL THEN
    RETURN 'invoice_a_mode_missing';
  END IF;
  IF v_profile.factura_a_modalidad <> 'sin_leyenda' THEN
    RETURN 'invoice_a_mode_unsupported';
  END IF;

  -- 10234 sobre una A con CAE (autorizada, o congelada por colisión de número:
  -- ARCA la autorizó igual), del ambiente actual y posterior a la confirmación.
  -- (11.0c) El ambiente es el del comprobante; sin ambiente no cuenta para ninguno.
  IF EXISTS (
    SELECT 1 FROM public.fiscal_documents fd
    WHERE  fd.fiscal_profile_id = p_fiscal_profile_id
      AND  fd.arca_observaciones IS NOT NULL
      AND  fd.comprobante_type = 'factura_a'
      AND  fd.cae IS NOT NULL
      AND  fd.ambiente = v_profile.ambiente
      AND  fd.arca_observado_at > COALESCE(v_profile.factura_a_confirmada_at, '-infinity'::timestamptz)
      AND  EXISTS (SELECT 1 FROM jsonb_array_elements(fd.arca_observaciones) o WHERE o->>'code' = '10234')
  ) THEN
    RETURN 'invoice_a_habilitation_pending';
  END IF;

  RETURN NULL;
END;
$fn$;

REVOKE ALL ON FUNCTION public._fiscal_invoice_a_block(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._fiscal_invoice_a_block(uuid) TO service_role;

COMMENT ON FUNCTION public._fiscal_invoice_a_block(uuid) IS
  'Interna. Motivo por el que un perfil no puede emitir Factura A (modalidad u observación 10234 de un comprobante del ambiente actual), o NULL. El ambiente es fiscal_documents.ambiente (11.0c). factura-a-b-responsable-inscripto (D9, D16).';

-- ── 2. Introspección ─────────────────────────────────────────────────────────
DO $introspect$
DECLARE
  v_oid regprocedure := to_regprocedure('public._fiscal_invoice_a_block(uuid)');
BEGIN
  IF v_oid IS NULL OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
                       AND proname = '_fiscal_invoice_a_block') <> 1 THEN
    RAISE EXCEPTION 'fiscal-invoice-a-block-ambiente: _fiscal_invoice_a_block debe tener UNA definición';
  END IF;
  IF (SELECT md5(replace(prosrc, chr(13), '')) FROM pg_proc WHERE oid = v_oid) <> 'e4717cdea030ea95231208fa6c32274f' THEN
    RAISE EXCEPTION 'fiscal-invoice-a-block-ambiente: el cuerpo aplicado no es el esperado';
  END IF;
  IF has_function_privilege('anon', v_oid, 'EXECUTE')
     OR has_function_privilege('authenticated', v_oid, 'EXECUTE')
     OR NOT has_function_privilege('service_role', v_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'fiscal-invoice-a-block-ambiente: permisos inesperados';
  END IF;
  IF obj_description(v_oid, 'pg_proc') IS NULL THEN
    RAISE EXCEPTION 'fiscal-invoice-a-block-ambiente: sin COMMENT';
  END IF;
  RAISE NOTICE 'fiscal-invoice-a-block-ambiente (introspección): OK — una definición, cuerpo nuevo, permisos y COMMENT.';
END $introspect$;
