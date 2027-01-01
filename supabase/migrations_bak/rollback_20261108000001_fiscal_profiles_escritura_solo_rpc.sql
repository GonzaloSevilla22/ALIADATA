-- =============================================================================
-- ROLLBACK de 20261108000001_fiscal_profiles_escritura_solo_rpc.sql
-- (fiscal-config-rol-guard, Entrega C3). NO es una migración: se corre a mano
-- si hay que volver a un backend anterior a C2, que escribe la tabla directo.
--
-- Devuelve a `authenticated` INSERT y UPDATE sobre fiscal_profiles y recrea las
-- dos policies de escritura tal como estaban en producción antes de C3. Los
-- disparadores de rol de la Entrega A siguen activos: aun con este rollback,
-- sólo dueño y administrador escriben.
-- =============================================================================
BEGIN;

GRANT INSERT, UPDATE ON public.fiscal_profiles TO authenticated;

DROP POLICY IF EXISTS fiscal_profiles_writer_insert ON public.fiscal_profiles;
CREATE POLICY fiscal_profiles_writer_insert ON public.fiscal_profiles
  FOR INSERT TO authenticated
  WITH CHECK (public.is_account_writer(account_id));

DROP POLICY IF EXISTS fiscal_profiles_writer_update ON public.fiscal_profiles;
CREATE POLICY fiscal_profiles_writer_update ON public.fiscal_profiles
  FOR UPDATE TO authenticated
  USING (account_id IN (SELECT public.current_account_ids()))
  WITH CHECK (public.is_account_writer(account_id));

COMMIT;
