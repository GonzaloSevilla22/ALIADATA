-- =============================================================================
-- ROLLBACK de 20261100000001_fiscal_config_rol_guard (governance CRÍTICO, Entrega A)
--
-- Deja la base como estaba antes de la migración: sin el control de rol general
-- ni el rastro, con el control puntual de is_default (cuerpo de 20261063000001),
-- con los privilegios de tabla anteriores y con las tres policies del bucket
-- afip-certs (texto de 20260627000001). Vuelve a abrir lo que la migración
-- cierra: usarlo sólo si la migración rompe una operación legítima y no se puede
-- corregir hacia adelante, y con el OK del PO.
--
-- No borra las filas de audit_logs que el disparador de rastro ya haya escrito.
-- No lo aplica el pipeline. KPI_Validation lo ejecuta en cada corrida (paso de
-- idempotencia, justo antes de reaplicar 20261063000001) y comprueba que deja el
-- estado previo: así queda probado. Re-ejecutable.
-- =============================================================================
BEGIN;

-- ── Rastro ───────────────────────────────────────────────────────────────────
DROP TRIGGER IF EXISTS trg_audit_fiscal_profiles ON public.fiscal_profiles;
DROP TRIGGER IF EXISTS trg_audit_points_of_sale ON public.points_of_sale;
DROP FUNCTION IF EXISTS public.fn_audit_fiscal_config();

-- ── Control de rol general ───────────────────────────────────────────────────
DROP TRIGGER IF EXISTS trg_authz_fiscal_profiles_owner_admin ON public.fiscal_profiles;
DROP FUNCTION IF EXISTS public.fiscal_profiles_guard_owner_admin();
DROP TRIGGER IF EXISTS trg_authz_points_of_sale_owner_admin ON public.points_of_sale;
DROP FUNCTION IF EXISTS public.points_of_sale_guard_owner_admin();

-- ── Control puntual de is_default (cuerpo de 20261063000001) ─────────────────
CREATE OR REPLACE FUNCTION public.points_of_sale_guard_default_owner_admin()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  IF (TG_OP = 'INSERT' AND NEW.is_default)
     OR (TG_OP = 'UPDATE' AND NEW.is_default IS DISTINCT FROM OLD.is_default)
  THEN
    IF NOT EXISTS (
      SELECT 1
      FROM   public.account_members am
      JOIN   LATERAL unnest(public.member_active_roles(am.id)) AS r(code) ON true
      WHERE  am.account_id = NEW.account_id
        AND  am.user_id    = (SELECT auth.uid())
        AND  r.code IN ('owner', 'admin')
    ) THEN
      RAISE EXCEPTION 'unauthorized: only owner or admin can change points_of_sale.is_default'
        USING ERRCODE = 'P0401';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;

COMMENT ON FUNCTION public.points_of_sale_guard_default_owner_admin() IS
  'punto-venta-seleccion (hallazgo de red-team): la RLS de points_of_sale '
  'habilita UPDATE a los 7 roles is_writer=true (is_account_writer), no sólo '
  'owner/admin. Este disparador cierra ESE hueco puntual para is_default '
  '(P0401 si el actor no es owner/admin de la cuenta) — no reemplaza la RLS '
  'ni protege numero/is_active/fiscal_profile_id.';

REVOKE ALL ON FUNCTION public.points_of_sale_guard_default_owner_admin() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_points_of_sale_guard_default ON public.points_of_sale;
CREATE TRIGGER trg_points_of_sale_guard_default
  BEFORE INSERT OR UPDATE ON public.points_of_sale
  FOR EACH ROW
  EXECUTE FUNCTION public.points_of_sale_guard_default_owner_admin();

-- ── Privilegios de tabla anteriores ──────────────────────────────────────────
-- Medidos en producción antes de la migración (2026-12-31): anon = SELECT,
-- REFERENCES, TRIGGER y MAINTAIN; authenticated = todos. MAINTAIN existe desde
-- PostgreSQL 17: se otorga sólo si el servidor lo conoce.
GRANT SELECT, REFERENCES, TRIGGER ON TABLE public.fiscal_profiles, public.points_of_sale TO anon;
GRANT DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE public.fiscal_profiles, public.points_of_sale TO authenticated;
DO $maintain$
BEGIN
  IF current_setting('server_version_num')::integer >= 170000 THEN
    EXECUTE 'GRANT MAINTAIN ON TABLE public.fiscal_profiles, public.points_of_sale TO anon';
  END IF;
END $maintain$;

-- ── Policies del bucket afip-certs (texto de 20260627000001) ─────────────────
DROP POLICY IF EXISTS "afip_certs_insert" ON storage.objects;
CREATE POLICY "afip_certs_insert" ON storage.objects
  FOR INSERT
  TO authenticated
  WITH CHECK (
    bucket_id = 'afip-certs'
    AND (storage.foldername(name))[1] IN (SELECT current_account_ids()::text)
    AND public.is_account_writer((storage.foldername(name))[1]::uuid)
  );

DROP POLICY IF EXISTS "afip_certs_select" ON storage.objects;
CREATE POLICY "afip_certs_select" ON storage.objects
  FOR SELECT
  TO authenticated
  USING (
    bucket_id = 'afip-certs'
    AND (storage.foldername(name))[1] IN (SELECT current_account_ids()::text)
  );

DROP POLICY IF EXISTS "afip_certs_update" ON storage.objects;
CREATE POLICY "afip_certs_update" ON storage.objects
  FOR UPDATE
  TO authenticated
  USING (
    bucket_id = 'afip-certs'
    AND (storage.foldername(name))[1] IN (SELECT current_account_ids()::text)
  )
  WITH CHECK (
    bucket_id = 'afip-certs'
    AND (storage.foldername(name))[1] IN (SELECT current_account_ids()::text)
    AND public.is_account_writer((storage.foldername(name))[1]::uuid)
  );

COMMIT;
