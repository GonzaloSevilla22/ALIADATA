## Why

Una clienta lo pidió el 2026-12-28, textual: «Del presupuesto no me permite pasar por el remito y después a este comprobante?». Hoy hay dos caminos que no se tocan: Presupuesto → Venta y Remito → Venta. Quien presupuesta, entrega con remito y factura después tiene que volver a cargar el remito a mano, y si además convierte el presupuesto queda con la venta duplicada y el stock descontado dos veces. El PO quiere la cadena completa: **Presupuesto → Remito → Venta → Factura**.

## What Changes

- **Acción "Remito" en el detalle del presupuesto**, al lado de "Venta". Emite en un solo paso un remito de venta con las líneas y los precios del presupuesto, y descuenta el stock de la sucursal elegida. No hay remito borrador.
- **Estado nuevo del presupuesto, `delivered` ("Con remito")**. Mientras el remito esté vigente, el presupuesto no se edita, no se rechaza, no se elimina, no vence y **no se puede convertir en venta por su lado**: la venta nace del remito. Así se cierra el doble descuento.
- **Enlace `delivery_notes.source_quote_id`**, con la garantía en la base de un solo remito no anulado por presupuesto. La venta se alcanza a través del remito.
- **Anular el remito reabre el presupuesto** en la misma transacción (a `sent`, o a `draft` si nunca se envió), con el motivo en el historial.
- **Los precios del presupuesto llegan hasta la venta.** Si el remito se edita, manda el remito.
- **Trazabilidad en pantalla**: el presupuesto muestra su remito y su venta; el remito muestra "Desde presupuesto P-…"; el diálogo de anulación avisa que el presupuesto se reabre.
- **Regla nueva al eliminar**: un borrador del que alguna vez nació un remito ya no se elimina, aunque el remito esté anulado.

Fuera de alcance: entregas parciales (un presupuesto → varios remitos vigentes), vincular remitos ya cargados a mano, y pasar a remito presupuestos con líneas de servicio.

### Superficie frontend

- **Entrada**: `/presupuestos` (sidebar → Operaciones → Presupuestos) → `/presupuestos/[id]` → botón **Remito** → diálogo "Pasar a remito". Sin ruta ni entrada de menú nuevas.
- **Pantallas tocadas**: `/presupuestos` (filtro "Con remito"), `/presupuestos/[id]`, `/presupuestos/[id]/editar` (bloqueo), `/clientes/[id]/presupuestos` (rótulo del estado), `/remitos/[id]` (origen y anulación).
- Se verifica en escritorio y móvil (375 px), en tema claro y oscuro, con los tokens y componentes existentes.

### Governance

**MEDIO, con un tramo ALTO**: la operación nueva descuenta stock, y se reescriben dos RPCs que lo mueven (emitir y anular remito). Ese tramo exige revisar el diff SQL antes del merge. No toca caja, banco, cuenta corriente, comprobantes fiscales ni pagos.

## Capabilities

### New Capabilities

Ninguna.

### Modified Capabilities

- `quote`: estado `delivered`, conversión atómica en remito, reapertura al anular, inmutabilidad, borrado, permisos, sello del PDF y pantallas.
- `delivery-note`: remito nacido de un presupuesto, efecto de la anulación sobre el presupuesto y trazabilidad en pantalla.
- `document-status-history`: cuatro transiciones nuevas de `quote` en el catálogo.

## Impact

- **Base de datos**: una migración (`20261096000001`, libre al 2026-12-29; re-verificar al aplicar). RPC nueva `rpc_convert_quote_to_delivery_note`; núcleo interno extraído de `rpc_create_sale_delivery_note`; reescritas `rpc_create_sale_delivery_note`, `rpc_cancel_delivery_note`, `rpc_update_quote` y `rpc_delete_quote`, desde su definición viva y con la misma firma.
- **CI**: gate SQL nuevo, gate de concurrencia nuevo, paso de reaplicación al final de la cadena de `KPI_Validation.yml`, y actualización de la matriz de roles del catálogo.
- **Backend**: `POST /quotes/{id}/delivery-note`; `GET /quotes/{id}` y `GET /delivery-notes/{id}` suman datos de enlace (aditivo).
- **Frontend**: diálogo nuevo sobre `ConvertDocumentDialogShell`; estados, acciones, hooks y mensajes de error.
- **Sin cambios**: `rpc_convert_quote_to_sale`, `rpc_convert_delivery_note_to_sale`, `_c29_confirm_order_core` y `rpc_delete_sale_operation`.
- **Datos existentes**: sin backfill; ningún presupuesto ni remito cambia de estado al desplegar.
