-- =============================================================================
-- CHANGE: rechazo-arca-libera-numero, Entrega B1 (design D4 y D5) — CRÍTICO
--
-- Base para que un rechazo de ARCA termine el comprobante y libere su número:
--
--   - fiscal_documents.arca_rechazos: códigos y mensajes del rechazo.
--   - rpc_fiscal_document_reject_absent: cierra un comprobante marcado como
--     rejected y borra la marca EN UNA SOLA ESCRITURA, sólo si quien llama
--     demuestra que el número pedido no existe en ARCA.
--
-- No se reescribe ninguna función existente: rpc_fiscal_document_reject sigue
-- negándose con P0438 sobre un comprobante marcado. Hasta la Entrega B2 nadie
-- llama a la función nueva.
--
-- Reaplicable. Rollback:
-- supabase/migrations_bak/rollback_20261109000001_fiscal_rechazo_libera_numero.sql
-- =============================================================================

ALTER TABLE public.fiscal_documents
  ADD COLUMN IF NOT EXISTS arca_rechazos jsonb;

COMMENT ON COLUMN public.fiscal_documents.arca_rechazos IS
  'Rechazo de ARCA que cerró el comprobante: lista de {code, msg}, con la forma '
  'de arca_observaciones. NULL si se rechazó sin códigos (o no se rechazó). La '
  'escribe sólo rpc_fiscal_document_reject_absent.';

CREATE OR REPLACE FUNCTION public.rpc_fiscal_document_reject_absent(
  p_doc_id           uuid,
  p_requested_number bigint,
  p_last_authorized  bigint,
  p_reason           text,
  p_rejections       jsonb DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_doc   record;
  v_rej   jsonb;
BEGIN
  SELECT status, cae_submit_started_at, cae_submit_unconfirmed_at, arca_requested_number
  INTO   v_doc
  FROM   public.fiscal_documents
  WHERE  id = p_doc_id
  FOR UPDATE;

  -- Terminal o inexistente: nada que cerrar.
  IF NOT FOUND OR v_doc.status <> 'pending_cae' THEN
    RETURN false;
  END IF;

  -- La base repite el control: no confía en quien la llama. Cada condición es
  -- una forma de que el CAE todavía pueda existir en ARCA.
  IF v_doc.cae_submit_started_at IS NULL
     OR v_doc.arca_requested_number IS NULL
     OR v_doc.cae_submit_unconfirmed_at IS NOT NULL
     OR v_doc.arca_requested_number IS DISTINCT FROM p_requested_number
     OR p_last_authorized IS NULL
     OR p_last_authorized >= p_requested_number THEN
    RAISE EXCEPTION
      'FISCAL_DOCUMENT_REJECT_SIN_AUSENCIA: el comprobante % no se puede cerrar sin probar que su número no existe en ARCA (started=%, unconfirmed=%, número marcado %, número informado %, último autorizado %).',
      p_doc_id,
      COALESCE(v_doc.cae_submit_started_at::text, '<NULL>'),
      COALESCE(v_doc.cae_submit_unconfirmed_at::text, '<NULL>'),
      COALESCE(v_doc.arca_requested_number::text, '<NULL>'),
      COALESCE(p_requested_number::text, '<NULL>'),
      COALESCE(p_last_authorized::text, '<NULL>')
      USING ERRCODE = 'P0438';
  END IF;

  -- Forma inesperada → NULL: el detalle nunca impide cerrar.
  IF jsonb_typeof(p_rejections) = 'array' THEN
    IF jsonb_array_length(p_rejections) > 0 THEN
      v_rej := p_rejections;
    END IF;
  END IF;

  UPDATE public.fiscal_documents
  SET status                = 'rejected',
      cae_submit_started_at = NULL,
      arca_requested_number = NULL,
      next_attempt_at       = NULL,
      last_error            = p_reason,
      arca_rechazos         = v_rej
  WHERE id = p_doc_id;

  PERFORM public.rpc_record_fiscal_transition(
    p_doc_id, 'rejected',
    concat_ws(' ', p_reason, format(
      '(número pedido %s; último autorizado por ARCA %s; ausencia verificada)',
      p_requested_number, p_last_authorized)));

  RETURN true;
END;
$function$;

COMMENT ON FUNCTION public.rpc_fiscal_document_reject_absent(uuid, bigint, bigint, text, jsonb) IS
  'rechazo-arca-libera-numero: transición terminal a rejected de un comprobante '
  'MARCADO cuyo número ARCA confirmó que no existe (602 y último autorizado menor '
  'al pedido; la consulta la hace el relay). En una sola escritura libera el '
  'número y guarda el motivo. RECHAZA con P0438 si no hay marca, está congelado, '
  'la marca es de otro número o el último autorizado falta o no es menor; '
  'devuelve false si ya no está pending_cae. Única excepción a que un marcado no '
  'pasa a rejected. Interna: sólo postgres/service_role.';

REVOKE ALL ON FUNCTION public.rpc_fiscal_document_reject_absent(uuid, bigint, bigint, text, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_fiscal_document_reject_absent(uuid, bigint, bigint, text, jsonb)
  TO postgres, service_role;
