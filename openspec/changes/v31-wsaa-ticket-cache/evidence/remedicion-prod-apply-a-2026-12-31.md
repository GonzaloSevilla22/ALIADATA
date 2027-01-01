# Re-medición en producción antes de la Entrega A — 2026-12-31 (tarea 0.2)

Sólo lectura (MCP de sólo lectura). Una sola consulta sobre catálogos y `count(*)`: no lista filas ni datos de usuarios.

## Consulta

```sql
SELECT
 (SELECT json_agg(x) FROM (SELECT c.relname, c.relrowsecurity rls, c.relforcerowsecurity force,
         pg_get_userbyid(c.relowner) owner, c.relacl::text acl
    FROM pg_class c WHERE c.relnamespace='public'::regnamespace
     AND c.relname IN ('wsaa_access_tickets','platform_wsaa_tickets')) x) tablas,
 (SELECT count(*) FROM public.wsaa_access_tickets) n_wsaa,
 (SELECT count(*) FROM public.platform_wsaa_tickets) n_platform,
 (SELECT json_agg(x) FROM (SELECT table_name, column_name, data_type, is_nullable, column_default
    FROM information_schema.columns WHERE table_schema='public'
     AND table_name IN ('wsaa_access_tickets','platform_wsaa_tickets') ORDER BY 1, ordinal_position) x) columnas,
 (SELECT json_agg(x) FROM (SELECT tablename, policyname, cmd, roles::text FROM pg_policies
   WHERE schemaname='public' AND tablename IN ('wsaa_access_tickets','platform_wsaa_tickets')) x) policies,
 (SELECT json_agg(x) FROM (SELECT conrelid::regclass::text t, conname, pg_get_constraintdef(oid) def
    FROM pg_constraint WHERE conrelid::regclass::text IN
    ('wsaa_access_tickets','platform_wsaa_tickets','public.wsaa_access_tickets','public.platform_wsaa_tickets')) x) constraints,
 (SELECT json_agg(x) FROM (SELECT indexname FROM pg_indexes WHERE schemaname='public'
     AND tablename IN ('wsaa_access_tickets','platform_wsaa_tickets')) x) indices,
 (SELECT count(*) FROM pg_attribute a JOIN pg_class c ON c.oid=a.attrelid
   WHERE c.relnamespace='public'::regnamespace
     AND c.relname IN ('wsaa_access_tickets','platform_wsaa_tickets') AND a.attacl IS NOT NULL) col_acl,
 (SELECT count(*) FROM pg_publication_tables WHERE tablename IN ('wsaa_access_tickets','platform_wsaa_tickets')) publicaciones,
 (SELECT count(*) FROM pg_depend d JOIN pg_rewrite r ON d.classid='pg_rewrite'::regclass AND r.oid=d.objid
    JOIN pg_class t ON t.oid=d.refobjid
   WHERE t.relname IN ('wsaa_access_tickets','platform_wsaa_tickets') AND r.ev_class<>t.oid) vistas,
 (SELECT count(*) FROM pg_proc WHERE prosrc ILIKE '%wsaa_access_tickets%' OR prosrc ILIKE '%platform_wsaa_tickets%') funciones,
 (SELECT max(version) FROM supabase_migrations.schema_migrations) max_mig,
 (SELECT count(*) FROM supabase_migrations.schema_migrations) n_mig,
 now() medido;
```

## Resultado (medido 2026-12-31 22:11 UTC)

| Qué | `platform_wsaa_tickets` | `wsaa_access_tickets` |
|---|---|---|
| Filas | **0** | **0** |
| RLS / FORCE | sí / no | sí / no |
| Dueño | `postgres` | `postgres` |
| ACL de tabla | `anon=rxtm`, `authenticated=arwdDxtm`, `service_role=arwdDxtm` | ídem |
| Policies | ninguna | `wsaa_tickets_owner_only` (ALL, `{public}`) |
| Columnas | `ambiente`, `token`, `sign`, `expires_at`, `updated_at` | `account_id`, `cuit`, `ambiente`, `token`, `sign`, `expires_at`, `updated_at` |
| Clave primaria | `(ambiente)` | `(account_id, cuit, ambiente)` |
| `CHECK` | ambiente | ambiente |
| Índices | pkey, `platform_wsaa_tickets_expires_at_idx` | pkey, `wsaa_access_tickets_expires_at_idx` |

Comunes a las dos: 0 ACL de columna, 0 publicaciones, 0 vistas dependientes, 0 funciones que las nombren.

Migraciones: máximo `20261100000001`, 347 filas (la medición anterior del mismo día vio `20261099000001` y 346: en el medio entró `fiscal-config-rol-guard` Entrega A, que no toca estas tablas).

Sin cambios respecto de `medicion-prod-2026-12-31.md` en lo que la migración necesita. Ninguna tabla tiene filas: se sigue.
