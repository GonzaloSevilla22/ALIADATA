# Medición en producción — 2026-12-31

Sólo lectura y sólo agregados: ninguna consulta lista filas de usuarios, ids de cuenta, CUIT ni importes.
La sesión que midió es la de sólo lectura del proyecto, que tiene `BYPASSRLS`: los conteos no los filtra la RLS.

## 1. Las dos tablas del ticket de acceso

```sql
SELECT c.relname, c.relrowsecurity, c.relforcerowsecurity,
       pg_get_userbyid(c.relowner) AS owner, c.relacl::text,
       s.n_live_tup, s.n_tup_ins, s.n_tup_upd, s.n_tup_del
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
LEFT JOIN pg_stat_user_tables s ON s.relid = c.oid
WHERE n.nspname = 'public'
  AND c.relname IN ('wsaa_access_tickets', 'platform_wsaa_tickets');
```

| Tabla | RLS | FORCE | Dueño | Filas vivas | Inserciones desde que existe | Updates | Deletes |
|---|---|---|---|---|---|---|---|
| `wsaa_access_tickets` | sí | no | `postgres` | 0 | 0 | 0 | 0 |
| `platform_wsaa_tickets` | sí | no | `postgres` | 0 | 0 | 0 | 0 |

ACL de tabla, idéntica en las dos:

```
{postgres=arwdDxtm/postgres,anon=rxtm/postgres,authenticated=arwdDxtm/postgres,service_role=arwdDxtm/postgres}
```

## 2. Privilegios efectivos por rol

```sql
SELECT t, r, p, has_table_privilege(r, ('public.' || t)::regclass, p)
FROM unnest(ARRAY['wsaa_access_tickets','platform_wsaa_tickets']) t
CROSS JOIN unnest(ARRAY['anon','authenticated','service_role']) r
CROSS JOIN unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p;
```

Mismo resultado para las dos tablas:

| Rol | SELECT | INSERT | UPDATE | DELETE | TRUNCATE | REFERENCES | TRIGGER |
|---|---|---|---|---|---|---|---|
| `anon` | sí | no | no | no | no | sí | sí |
| `authenticated` | sí | sí | sí | sí | sí | sí | sí |
| `service_role` | sí | sí | sí | sí | sí | sí | sí |

Sin ACL de columna en ninguna de las dos (`pg_attribute.attacl` nulo en todas las columnas).

## 3. Policies, publicaciones y dependientes

```sql
SELECT tablename, policyname, cmd, roles::text, permissive, qual, with_check
FROM pg_policies
WHERE schemaname = 'public'
  AND tablename IN ('wsaa_access_tickets', 'platform_wsaa_tickets');
```

| Tabla | Policy | Comando | Roles | Condición |
|---|---|---|---|---|
| `wsaa_access_tickets` | `wsaa_tickets_owner_only` | ALL | `{public}` | `account_id = ((auth.jwt() ->> 'account_id'))::uuid` (igual en `USING` y `WITH CHECK`) |
| `platform_wsaa_tickets` | (ninguna) | — | — | — |

- `pg_publication_tables`: ninguna de las dos está en una publicación.
- `pg_depend`: sólo dependen de ellas sus propios `CHECK` de ambiente y la policy de arriba. Ninguna vista ni función.

## 4. ACL por defecto de las tablas nuevas en `public`

```sql
SELECT defaclrole::regrole, defaclobjtype, defaclacl::text
FROM pg_default_acl
WHERE defaclnamespace = 'public'::regnamespace AND defaclobjtype = 'r';
```

| Creador | ACL por defecto |
|---|---|
| `postgres` | `anon=rxtm`, `authenticated=arwdDxtm`, `service_role=arwdDxtm` |
| `supabase_admin` | `anon=arwdDxtm`, `authenticated=arwdDxtm`, `service_role=arwdDxtm` |

Una tabla creada o recreada por una migración nace con esos privilegios: hay que revocarlos en el mismo archivo.

## 5. Cron del relay

```sql
SELECT jobname, schedule, active
FROM cron.job
WHERE jobname ILIKE '%cae%' OR jobname ILIKE '%fiscal%' OR jobname ILIKE '%wsaa%';
```

| Job | Frecuencia | Activo |
|---|---|---|
| `relay-process-pending-cae` | `* * * * *` | sí |

(No se leyó la columna `command`.)

## 6. Comprobantes por ambiente

```sql
WITH docs AS (
  SELECT ambiente, status, attempts, created_at, last_error, cae_submit_started_at,
         created_at - lag(created_at) OVER (PARTITION BY ambiente ORDER BY created_at) AS gap_prev
  FROM public.fiscal_documents
)
SELECT coalesce(ambiente, '(sin ambiente)') AS ambiente, status,
       count(*)                                                  AS comprobantes,
       count(*) FILTER (WHERE gap_prev < interval '10 minutes')  AS a_menos_de_10_min,
       count(*) FILTER (WHERE gap_prev < interval '2 minutes')   AS a_menos_de_2_min,
       count(*) FILTER (WHERE attempts > 0)                      AS con_reintentos,
       max(attempts)                                             AS max_attempts,
       count(*) FILTER (WHERE last_error ILIKE '%TA valido%')    AS ultimo_error_ticket_vigente,
       round(avg(extract(epoch FROM (cae_submit_started_at - created_at)))
             FILTER (WHERE attempts = 0))                        AS seg_alta_a_marca_sin_reintentos,
       round(max(extract(epoch FROM (cae_submit_started_at - created_at)))
             FILTER (WHERE attempts > 0))                        AS seg_alta_a_marca_con_reintentos
FROM docs
GROUP BY 1, 2
ORDER BY 1, 2;
```

| Ambiente | Estado | Comprobantes | A < 10 min del anterior | A < 2 min | Con reintentos | Máx. intentos | Último error = ticket vigente | Seg. alta → marca (sin reintentos) | Seg. alta → marca (con reintentos) |
|---|---|---|---|---|---|---|---|---|---|
| `produccion` | `authorized` | 68 | 24 | 2 | 0 | 0 | 0 | 33 | — |
| `homologacion` | `authorized` | 4 | 1 | 0 | 1 | 2 | 1 | 52 | 314 |
| (sin ambiente) | `authorized` | 6 | 2 | 1 | 1 | 9 | 0 | 47 | — |
| (sin ambiente) | `rejected` | 1 | 0 | 0 | 1 | 9 | 0 | — | — |

Los 7 sin ambiente son terminales anteriores a la columna `fiscal_documents.ambiente` (migración `20261099000001`); no se les inventa un valor.

Lectura:

- Producción nunca tuvo un reintento: 68 de 68 con `attempts = 0`, incluidos 24 a menos de 10 minutos del anterior y 2 a menos de 2 minutos.
- Homologación sí: 1 de 4 quedó dos intentos atrás por el rechazo de WSAA y tardó 314 s en llegar a la marca previa, contra ~50 s de los demás.

## 7. Migraciones

```sql
SELECT max(version), count(*) FROM supabase_migrations.schema_migrations;
```

`20261099000001`, 346 filas.
