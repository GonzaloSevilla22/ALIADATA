-- =============================================================================
-- MIGRATION: 20261105000001_platform_wsaa_tickets_cerrada.sql
-- CHANGE:    v31-wsaa-ticket-cache, Entrega A (governance CRÍTICO, H-18)
--
-- platform_wsaa_tickets pasa a guardar un ticket de acceso de WSAA CIFRADO por
-- (ambiente, servicio, CUIT del representante), accesible sólo para el dueño de
-- la tabla (OQ-2), y se elimina wsaa_access_tickets, del modelo de certificado
-- por cuenta, que nunca tuvo una fila (OQ-1).
--
-- Con ese ticket se puede facturar por cualquier cuenta representada mientras
-- esté vigente, y el ACL por defecto del esquema le daba privilegios a anon,
-- authenticated y service_role (TRUNCATE no pasa por la RLS).
--
-- ORDEN (design.md, Migration Plan): REVOKE primero; abortar si la tabla vieja
-- tiene filas; descartar tickets en claro; columnas y clave; eliminar la tabla
-- vieja; comentarios. Reaplicable: la segunda aplicación no falla ni borra un
-- ticket_cifrado.
--
-- Compatibilidad: el backend desplegado no consulta ninguna de las dos tablas.
--
-- DEUDA DECLARADA: el Paso 3 de v31-tenancy-pool-rls (rol de login del backend
-- sin BYPASSRLS) va a necesitar un GRANT y una policy explícitos para esta
-- tabla. El gate test_platform_wsaa_tickets_cerrada.sql lo va a frenar.
--
-- ROLLBACK: supabase/migrations_bak/rollback_20261105000001_platform_wsaa_tickets_cerrada.sql
-- APPLY:    por el pipeline (supabase db push). NUNCA MCP apply_migration.
-- =============================================================================

-- 1. REVOKE primero: en ningún momento hay una columna utilizable con la tabla
--    abierta. REVOKE de tabla revoca también los privilegios de columna.
REVOKE ALL ON TABLE public.platform_wsaa_tickets FROM PUBLIC, anon, authenticated, service_role;

DO $$
BEGIN
  IF to_regclass('public.wsaa_access_tickets') IS NOT NULL THEN
    REVOKE ALL ON TABLE public.wsaa_access_tickets FROM PUBLIC, anon, authenticated, service_role;
  END IF;
END $$;

ALTER TABLE public.platform_wsaa_tickets ENABLE ROW LEVEL SECURITY;

-- 2..5 en un solo bloque: o se aplica todo o nada.
DO $$
DECLARE
  v_rows bigint;
BEGIN
  -- 2. La tabla vieja sólo se elimina vacía.
  IF to_regclass('public.wsaa_access_tickets') IS NOT NULL THEN
    LOCK TABLE public.wsaa_access_tickets IN ACCESS EXCLUSIVE MODE;
    SELECT count(*) INTO v_rows FROM public.wsaa_access_tickets;
    IF v_rows > 0 THEN
      RAISE EXCEPTION 'v31-wsaa-ticket-cache: public.wsaa_access_tickets tiene % fila(s); no se elimina. Revisar antes de seguir.', v_rows;
    END IF;
  END IF;

  -- 3. Tickets en claro: sólo pueden existir mientras exista la columna token.
  --    Con la forma nueva (segunda aplicación) no se borra nada.
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'platform_wsaa_tickets' AND column_name = 'token'
  ) THEN
    DELETE FROM public.platform_wsaa_tickets;
  END IF;

  -- 4. Columnas y clave. Se altera (no se recrea) para no volver a recibir el
  --    ACL por defecto.
  DROP INDEX IF EXISTS public.platform_wsaa_tickets_expires_at_idx;

  ALTER TABLE public.platform_wsaa_tickets
    DROP COLUMN IF EXISTS token,
    DROP COLUMN IF EXISTS sign,
    ADD COLUMN IF NOT EXISTS servicio            text  NOT NULL,
    ADD COLUMN IF NOT EXISTS cuit_representante  text  NOT NULL,
    ADD COLUMN IF NOT EXISTS ticket_cifrado      bytea NOT NULL;

  ALTER TABLE public.platform_wsaa_tickets
    DROP CONSTRAINT IF EXISTS platform_wsaa_tickets_pkey,
    DROP CONSTRAINT IF EXISTS platform_wsaa_tickets_servicio_check,
    DROP CONSTRAINT IF EXISTS platform_wsaa_tickets_cuit_check,
    DROP CONSTRAINT IF EXISTS platform_wsaa_tickets_vigencia_check;

  ALTER TABLE public.platform_wsaa_tickets
    ADD CONSTRAINT platform_wsaa_tickets_pkey PRIMARY KEY (ambiente, servicio, cuit_representante),
    ADD CONSTRAINT platform_wsaa_tickets_servicio_check CHECK (servicio IN ('wsfe')),
    ADD CONSTRAINT platform_wsaa_tickets_cuit_check CHECK (cuit_representante ~ '^[0-9]{11}$'),
    -- Un vencimiento absurdo no puede bloquear el reemplazo para siempre.
    ADD CONSTRAINT platform_wsaa_tickets_vigencia_check CHECK (expires_at <= updated_at + interval '24 hours');

  -- 5. La tabla del modelo por cuenta (sin CASCADE: si algo dependiera, falla).
  DROP TABLE IF EXISTS public.wsaa_access_tickets;
END $$;

-- 6. Comentarios.
COMMENT ON TABLE public.platform_wsaa_tickets IS
  'Ticket de acceso de WSAA del representante de la plataforma, CIFRADO: una fila por (ambiente, servicio, '
  'CUIT del representante), compartida entre todas las cuentas representadas. Lo lee y escribe sólo el backend, '
  'por su conexión de servicio (dueña de la tabla), mediante PlatformPostgresTicketCache '
  '(backend/services/fiscal/platform_ticket_cache.py, v31-wsaa-ticket-cache Entrega B). Ningún otro rol, '
  'incluido service_role, tiene privilegios; RLS activa sin policies. No conceder GRANTs: ver '
  'supabase/tests/test_platform_wsaa_tickets_cerrada.sql.';

COMMENT ON COLUMN public.platform_wsaa_tickets.ambiente           IS 'homologacion | produccion';
COMMENT ON COLUMN public.platform_wsaa_tickets.servicio           IS 'Servicio de ARCA para el que se emitió el ticket (hoy sólo wsfe)';
COMMENT ON COLUMN public.platform_wsaa_tickets.cuit_representante IS 'CUIT del representante de la plataforma, once dígitos sin guiones';
COMMENT ON COLUMN public.platform_wsaa_tickets.ticket_cifrado     IS 'Token, sign y vencimiento cifrados con AES-256-GCM; la clave deriva de la clave privada del representante y no está en la base';
COMMENT ON COLUMN public.platform_wsaa_tickets.expires_at         IS 'expirationTime del ticket (del XML de respuesta de WSAA)';
COMMENT ON COLUMN public.platform_wsaa_tickets.updated_at         IS 'Última vez que se guardó un ticket';
