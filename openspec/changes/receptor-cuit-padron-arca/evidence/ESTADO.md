# Estado de la Entrega A (2026-12-31)

**Parcial.** Hecho lo que no depende de la base. Falta la base, la integración y el cierre.

## Decisión de orden

La Entrega B de `fiscal-config-rol-guard` va primero. La parte de base de esta entrega espera a que
esté en `main`, usa la migración `20261104000001` o posterior (acordado el 2026-12-31: `20261101000001` es la Entrega B de `fiscal-config-rol-guard`; `20261102000001` y `20261103000001` son de la apertura de Factura A y B) y parte del cuerpo vivo que deje la apertura.

**Esta rama no se mergea sin la migración:** `POST /fiscal/receptor-checks/confirm` llama a una
función que todavía no existe.

## Otro change que toca lo mismo

`receptor-condiciones-iva-restantes` (propose #728) reescribe `_fiscal_sale_invoice_plan`,
`rpc_emit_pending_cae` y `RiInvoiceDialog`. La base de esta entrega parte del cuerpo que esté vivo
ese día, con control de md5.

## Falta

- 1.2 a 1.4 y la línea base SQL de 1.3.
- 2.1 a 2.6 y 3.1 a 3.4 (gate, migración, `KPI_Validation`).
- 4.1: el test contra la base. 4.5: integración contra Postgres real.
- 6.1 a 6.4 (KB 05 y `CHANGES.md` incluidos).

## Contrato que la base tiene que respetar

| Pieza | Contrato |
|---|---|
| `rpc_confirm_receptor_cuit(p_client_id uuid)` | El backend ignora lo que devuelva y responde 204. `P0403` rol, `P0404` cliente, `P0409` sin freno. Mensajes con literal al principio (`insufficient_role:`, `client_not_found:`, `receptor_block_not_active:`): es el `code` del 7807 |
| Rechazo de la emisión | `P0422` con el mensaje empezando en `client_cuit_observed` o `client_cuit_not_in_padron` |
| Vista previa | Bloqueos con esos mismos dos códigos |
| Capacidad | `ARRAY['owner','admin']`, espejo de `CAN_CONFIRM_RECEPTOR` |
| Cliente sin CUIT | `tax_id` puede quedar en `NULL` desde la edición |

## Para la base

- `rpc_emit_pending_cae` la llaman `rpc_emit_sale_invoice` y `_c29_confirm_order_core`. Un confirm o
  un quick-sale por API con `comprobante_type` a un CUIT frenado rechaza la venta entera. La app no
  manda `comprobante_type`.
- El stack local tiene aplicada la migración de la otra entrega sin registrar en `schema_migrations`.

## Hallazgo fuera de alcance, sin corregir

`/clientes` edita desde la lista de actividad, que no trae el plazo de pago: el formulario manda
`paymentTermsDays: null` y borra el plazo propio del cliente al guardar. Es anterior a este change.
