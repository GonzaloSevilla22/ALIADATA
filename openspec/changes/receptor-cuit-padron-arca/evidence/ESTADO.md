# Estado de la Entrega A (2026-12-31)

**Código completo en la rama** (base, backend y frontend). Falta PR, merge y verificación en producción.

## Base

- Migración `20261104000001_receptor_cuit_freno`; rollback en `supabase/migrations_bak/`.
- md5 de `prosrc` sin CR: `_fiscal_sale_invoice_plan` `491319cdca250c0c88ef9caa0eaad9ff` → `ae0fb64bdac6cf790939ceba1dbdfd48`;
  `rpc_emit_pending_cae` `16bb191c76ec1f4b740880a486752acb` → `5af0dd1d48ac048b42814dd66c293a2a`.
- `20261105000001` ya está en producción: `deploy.yml` aplica ésta con `--include-all`. En local se aplicó así, fuera de orden.
- Evidencia: `red-gate-sql.txt`, `green-gate-sql.txt`, `migration-reapply-rollback.txt`.

## No verificado

- La cadena completa de idempotencia de `KPI_Validation.yml` (incluye `supabase db reset`, no permitido en el stack
  compartido). El bloque nuevo se ensayó suelto: reaplicar dos veces, rollback y reaplicar.
- Producción (tarea 6.2) y homologación (6.3).

## Contrato entre base y backend

| Pieza | Contrato |
|---|---|
| `rpc_confirm_receptor_cuit(p_client_id uuid)` | Devuelve `void`; el backend responde 204. `P0403` rol, `P0401` sin rol de escritura, `P0404` cliente (ajeno o dado de baja), `P0409` sin freno |
| Rechazo de la emisión | `P0422` con el mensaje empezando en `client_cuit_observed` |
| Vista previa | Bloqueo con ese código |
| Capacidad | `ARRAY['owner','admin']`, espejo de `CAN_CONFIRM_RECEPTOR` |
| Cliente sin CUIT | `tax_id` puede quedar en `NULL` desde la edición |

## Corrección sobre la nota anterior

El POS con comprobante **no** rechaza la venta a un CUIT frenado: `_c29_confirm_order_core` llama a
`rpc_emit_pending_cae` sin documento del receptor, así que a ARCA no viaja ningún CUIT. El gate lo fija: si
alguna vez lo manda, falla.

## Otro change que toca lo mismo

`receptor-condiciones-iva-restantes` (propose #728) reescribe las dos funciones: tiene que partir de los md5 nuevos
y rebasar el bloque `RCF_*` de `KPI_Validation.yml`.

## Hallazgo fuera de alcance, sin corregir

`/clientes` edita desde la lista de actividad, que no trae el plazo de pago: el formulario manda
`paymentTermsDays: null` y borra el plazo propio del cliente al guardar. Es anterior a este change.
