-- =============================================================================
-- ROLLBACK de 20261109000001_fiscal_rechazo_libera_numero.sql — CRÍTICO
--
-- Borra rpc_fiscal_document_reject_absent. La columna arca_rechazos se CONSERVA:
-- es NULL, no la lee nadie sin la función y puede guardar el motivo de
-- comprobantes ya cerrados. Los cerrados siguen rejected, y es correcto.
--
-- ⚠️ ANTES: revertir el backend que la llama (Entrega B2). Sin la función, ese
-- backend conserva la marca y reintenta como antes.
-- =============================================================================

BEGIN;

DROP FUNCTION IF EXISTS public.rpc_fiscal_document_reject_absent(uuid, bigint, bigint, text, jsonb);

COMMIT;
