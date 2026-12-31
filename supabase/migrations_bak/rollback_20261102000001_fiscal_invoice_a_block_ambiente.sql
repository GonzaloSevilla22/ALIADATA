-- Rollback de 20261102000001_fiscal_invoice_a_block_ambiente.sql: devuelve
-- _fiscal_invoice_a_block al cuerpo de 20261098000001 (md5 e9a4eddaa6816b02b6e2a2954482d755),
-- con sus permisos y COMMENT. Sólo cambia la función: no toca datos.
-- Aplicar con: psql -v ON_ERROR_STOP=1 -f <este archivo>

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
  IF EXISTS (
    SELECT 1 FROM public.fiscal_documents fd
    WHERE  fd.fiscal_profile_id = p_fiscal_profile_id
      AND  fd.arca_observaciones IS NOT NULL
      AND  fd.comprobante_type = 'factura_a'
      AND  fd.cae IS NOT NULL
      AND  COALESCE(fd.emisor_snapshot->>'ambiente', v_profile.ambiente) = v_profile.ambiente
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
  'Interna. Motivo por el que un perfil no puede emitir Factura A (modalidad u observación 10234), o NULL. factura-a-b-responsable-inscripto (D9, D16).';
