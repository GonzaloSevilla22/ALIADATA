# Estado de la Entrega A (2026-12-31)

**Detenida antes de escribir código.** Hechas sólo 0.1 y 0.3. Pendientes: 1.1 a 6.4.

## Bloqueo: la base local compartida tiene otra entrega aplicada

| Qué | Medido (sólo lectura) |
|---|---|
| `max(version)` en `schema_migrations` local | `20261099000001` (346 filas) |
| Objetos de `20261100000001` | Aplicados sin registrar (disparadores presentes) |
| md5 vivo de `rpc_emit_pending_cae` | `814222c746281618e49e5b5fe5b824c7` (11.431 caracteres) |
| md5 en producción | `e2df79b7e589fb80ba29d973e676ea61` |
| Diferencia con el cuerpo de `main` | Un solo bloque: el control de rol de `fiscal-config-rol-guard`, Entrega B (`_account_assert_capability`) |

`_fiscal_sale_invoice_plan` (`4c961570…`), `rpc_emit_sale_invoice` (`5c81cf59…`), `rpc_preview_sale_invoice`
(`acb7afa7…`) y `_fiscal_invoice_a_block` (`5ddf9f3a…`) coinciden con producción.

El cuerpo de `main` está bien: al reemplazar en la definición local ese cuerpo por el de
`20261099000001` se obtiene exactamente el md5 de producción, `e2df79b7…`.

## Choques con la Entrega B de `fiscal-config-rol-guard`

- Su migración se llama `20261101000001_fiscal_emision_rol_guard.sql` (rama local
  `opsx/fiscal-config-rol-guard-apply-b-db`, commit `787b9340`, sin publicar). El número que este
  brief daba por libre está tomado.
- Las dos entregas reescriben `rpc_emit_pending_cae`. Su control previo sólo admite el md5 de `prosrc`
  `a289c8f9…` (main) o `34dc10e0…` (el suyo): si esta Entrega A se mergea antes, su migración aborta.

## Qué hace falta para retomar

1. Decidir el orden: A antes que B (orden del proposal) o B antes que A.
2. Una base para esta entrega que no pise la de la otra sesión: que la otra sesión termine y la base
   vuelva a `main`, o una base aislada (otro stack u otra base de datos).
3. Elegir el número de migración: `20261102000001` si B conserva `20261101000001`.
