-- =============================================================================
-- ROLLBACK de 20261105000001_platform_wsaa_tickets_cerrada.sql
-- CHANGE: v31-wsaa-ticket-cache, Entrega A
--
-- Restaura las columnas y la clave anteriores de platform_wsaa_tickets y vuelve
-- a crear wsaa_access_tickets (vacía, como estaba), SIN devolver ningún
-- privilegio a PUBLIC, anon, authenticated ni service_role. No toca
-- comprobantes. Reaplicable.
--
-- Los tickets cifrados no se pueden convertir a la forma vieja: se descartan
-- (es una caché; el siguiente ingreso a WSAA la repone).
--
-- Después de este rollback el gate test_platform_wsaa_tickets_cerrada.sql falla:
-- hay que sacar su paso de KPI_Validation.yml en el mismo PR. No borra la fila
-- de supabase_migrations.schema_migrations (ver `supabase migration repair`).
--
-- Manual: psql -v ON_ERROR_STOP=1 -f <este archivo>. No lo corre el pipeline.
-- =============================================================================

BEGIN;

DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'platform_wsaa_tickets' AND column_name = 'ticket_cifrado'
  ) THEN
    DELETE FROM public.platform_wsaa_tickets;
  END IF;
END $$;

ALTER TABLE public.platform_wsaa_tickets
  DROP CONSTRAINT IF EXISTS platform_wsaa_tickets_pkey,
  DROP CONSTRAINT IF EXISTS platform_wsaa_tickets_servicio_check,
  DROP CONSTRAINT IF EXISTS platform_wsaa_tickets_cuit_check,
  DROP CONSTRAINT IF EXISTS platform_wsaa_tickets_vigencia_check;

ALTER TABLE public.platform_wsaa_tickets
  DROP COLUMN IF EXISTS servicio,
  DROP COLUMN IF EXISTS cuit_representante,
  DROP COLUMN IF EXISTS ticket_cifrado,
  ADD COLUMN IF NOT EXISTS token text NOT NULL,
  ADD COLUMN IF NOT EXISTS sign  text NOT NULL;

ALTER TABLE public.platform_wsaa_tickets
  ADD CONSTRAINT platform_wsaa_tickets_pkey PRIMARY KEY (ambiente);

CREATE INDEX IF NOT EXISTS platform_wsaa_tickets_expires_at_idx
  ON public.platform_wsaa_tickets (expires_at);

COMMENT ON TABLE public.platform_wsaa_tickets IS
  'v22: caché del Ticket de Acceso de WSAA del representante, una fila por ambiente. '
  '(Restaurada por el rollback de v31-wsaa-ticket-cache; sin privilegios para roles de aplicación.)';

CREATE TABLE IF NOT EXISTS public.wsaa_access_tickets (
  account_id uuid        NOT NULL,
  cuit       text        NOT NULL,
  ambiente   text        NOT NULL CHECK (ambiente IN ('homologacion', 'produccion')),
  token      text        NOT NULL,
  sign       text        NOT NULL,
  expires_at timestamptz NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT wsaa_access_tickets_pkey PRIMARY KEY (account_id, cuit, ambiente)
);

-- Una tabla nueva nace con el ACL por defecto del esquema: se revoca acá mismo.
REVOKE ALL ON TABLE public.platform_wsaa_tickets FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.wsaa_access_tickets   FROM PUBLIC, anon, authenticated, service_role;

CREATE INDEX IF NOT EXISTS wsaa_access_tickets_expires_at_idx
  ON public.wsaa_access_tickets (expires_at);

ALTER TABLE public.wsaa_access_tickets ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "wsaa_tickets_owner_only" ON public.wsaa_access_tickets;
CREATE POLICY "wsaa_tickets_owner_only" ON public.wsaa_access_tickets
  USING      (account_id = (auth.jwt() ->> 'account_id')::uuid)
  WITH CHECK (account_id = (auth.jwt() ->> 'account_id')::uuid);

COMMIT;
