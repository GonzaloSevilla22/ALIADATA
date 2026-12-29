## Context

- **Presupuesto** (`quotes`): `draft`, `sent`, `accepted`, `expired`, `rejected`. `accepted` es terminal y significa "convertido en venta". `rpc_convert_quote_to_sale` sólo acepta `draft|sent`, bloquea el presupuesto primero y descuenta stock al confirmar.
- **Remito de venta** (`delivery_notes`, `direction = 'sale'`): `issued`, `converted`, `canceled`. No tiene borrador: emitir descuenta stock. `rpc_convert_delivery_note_to_sale` crea la venta sin volver a moverlo. Borrar esa venta devuelve el remito a `issued`.
- Todo se escribe por RPC `SECURITY DEFINER`; el catálogo `document_status_transitions` declara cada transición y su rol, y un gate lo compara de forma exacta.

La fuente de los cuerpos de las funciones es **prod**, no el repo: este propose leyó las migraciones, no prod.

## Goals / Non-Goals

**Goals**
- Presupuesto → Remito → Venta → Factura sin recargar datos y con un solo descuento de stock.
- Que sea imposible vender dos veces el mismo presupuesto.
- Que se vea de dónde viene y adónde fue cada documento.

**Non-Goals**
- **Entregas parciales**: un presupuesto con varios remitos vigentes. Exige saldo pendiente por línea, un estado "parcial" y facturar varios remitos juntos.
- **Vincular remitos ya cargados a mano.** Salida actual: rechazar el presupuesto abierto con el motivo "entregado con remito R-…".
- Remito en borrador; precios en el PDF del remito por defecto.
- Remitos con líneas de servicio (D5).

## Decisions

### D1. Estado `delivered` y enlace en el remito

El presupuesto suma el estado **no terminal** `delivered` (en pantalla, "Con remito"). El enlace vive en el hijo: `delivery_notes.source_quote_id`.

| Transición de `quote` | Quién la produce | `allowed_role` |
|---|---|---|
| `draft → delivered`, `sent → delivered` | `rpc_convert_quote_to_delivery_note` | seller, admin, owner |
| `delivered → draft`, `delivered → sent` | `rpc_cancel_delivery_note` | NULL (sistema) |

- FK a `quotes` **NO ACTION**; CHECK: sólo con `direction = 'sale'`; índice único parcial `(source_quote_id) WHERE source_quote_id IS NOT NULL AND status <> 'canceled'`, más un índice simple que cubra también los anulados (lo usa el borrado). Mismo molde que `sales_orders.source_delivery_note_id`.
- `quotes.status` amplía su CHECK **por agregación sobre la lista viva**, nunca con una lista escrita a mano: es la regla de los CHECK compartidos en la cadena de reaplicación de CI.
- El presupuesto sigue en `delivered` cuando el remito se convierte. La venta se alcanza por `source_quote_id` → `source_delivery_note_id`. Por eso no se tocan los núcleos de venta ni el borrado de ventas.
- El barrido de vencimientos y `is_expired` miran sólo `draft|sent`: `delivered` queda fuera sin cambios.

*Descartado: reutilizar `accepted`.* Es terminal, y anular el remito exigiría salir de un terminal; además haría que "convertido en venta" dejara de ser cierto. *Descartado: no agregar estado y deducirlo del enlace.* Cada guard, filtro y pantalla tendría que recordar el JOIN, y olvidarlo en uno solo reabre el doble descuento.

### D2. El remito nace emitido y completo

Un paso: emite, numera y descuenta. El diálogo lo avisa antes de confirmar. Pasan todas las líneas a un único remito; si se entrega menos, se edita el remito antes de convertirlo. Un borrador agregaría un estado nuevo a un documento que hoy no lo tiene, con el presupuesto trabado y sin stock reservado.

### D3. Anular el remito reabre el presupuesto

`rpc_cancel_delivery_note`, después de reponer el stock y pasar a `canceled`, si hay `source_quote_id`: bloquea el presupuesto, lo devuelve a `sent` si `sent_at` no es nulo o a `draft` si lo es, y registra el historial con el actor y el motivo de la anulación. No cambia `revision`: el contenido es el mismo.

- El rol ya lo exigió la anulación (admin/owner); por eso la transición es de sistema.
- Si la validez pasó, aparece como vencido y sigue las reglas de siempre.
- Borrar la **venta** no reabre el presupuesto: el remito vuelve a `issued` y sigue vigente.
- **Consecuencia sobre el borrado**: un borrador nunca enviado y reabierto cumpliría hoy el predicado de `rpc_delete_quote`, pero la FK del remito anulado lo rechazaría con un `23503` crudo. `rpc_delete_quote` suma la condición "ningún remito lo referencia" y responde `P0409 quote_not_deletable`. La API informa `has_delivery_notes` para que la pantalla no ofrezca el botón.

### D4. Precios y snapshots

| Dato de la línea del remito | Sale de |
|---|---|
| producto, unidad, cantidad, precio, subtotal | línea del presupuesto, sin recalcular (el descuento ya está adentro) |
| nombre, SKU, IVA congelados | línea del presupuesto |
| costo congelado | maestro, el día de la emisión |
| cantidad base | normalización vigente, bajo el bloqueo del producto |

El costo es el del día porque es el momento en que sale la mercadería: mismo criterio que la conversión a venta. Las notas del presupuesto (condiciones comerciales) no se copian al remito; el diálogo ofrece notas propias.

Si el remito se edita, **manda el remito**: la venta toma sus líneas, precios y cliente. El presupuesto queda como constancia de lo cotizado.

`_delivery_note_insert_items` recibe los snapshots por **producto**, no por línea. Con dos líneas del mismo producto se usa la de menor `line_no`; sólo afecta nombre/SKU/IVA, nunca precio ni cantidad.

### D5. Casos límite

| Caso | Respuesta |
|---|---|
| Falta stock | `P0409` con el literal de la venta; el diálogo sigue abierto y permite cambiar de sucursal |
| Sucursal | obligatoria; preseleccionada la del presupuesto si está activa, si no `resolveDefaultBranch`; visible en todos los planes |
| Vencido | `P0409 quote_expired`; botón deshabilitado con "ampliá la validez o duplicalo" |
| Línea sin producto | `P0400 quote_has_service_lines`; botón deshabilitado con el motivo, y "Venta" sigue disponible |
| Producto o cliente de baja, producto con variantes | los mismos errores `quote_*` / `product_is_parent` de la conversión a venta |
| Cambió desde que se abrió | `P0409 quote_changed` |

Las líneas de servicio se **rechazan** en vez de omitirse: omitirlas haría que la venta nacida del remito saliera por menos de lo cotizado, en silencio.

### D6. RPC, permisos y atomicidad

```
rpc_convert_quote_to_delivery_note(
  p_idempotency_key, p_quote_id, p_expected_revision,
  p_branch_id, p_delivery_address, p_notes) RETURNS jsonb
```

`SECURITY DEFINER`, `search_path` fijo, `EXECUTE` sólo para `authenticated`. Orden de la transacción:

1. Bloquear el presupuesto (`FOR UPDATE`) filtrando por `current_account_ids()`; si no está, `P0404 quote_not_found`.
2. Rol: `_quote_assert_can_write` **y** `_delivery_note_assert_role(…, 'issue')`.
3. Idempotencia, ya bajo el bloqueo: `INSERT … ON CONFLICT DO NOTHING` en `operation_idempotency` con el tipo `delivery_note_sale`. Si la clave existía, se devuelve su remito **sólo si** su `source_quote_id` es este presupuesto; si no, `idempotency_key_conflict`.
4. Estado, vencimiento, versión, líneas sin producto, cliente vivo.
5. Sucursal con `FOR SHARE`, de la cuenta, activa y no cerrada.
6. Productos con `FOR UPDATE`, por id ascendente; validación con los errores del presupuesto.
7. Núcleo de emisión compartido; `quotes → delivered`; historial.

Una repetición después de anular devuelve ese mismo remito, ya anulado: la clave identifica el intento, no el resultado vigente. El diálogo genera una clave nueva cada vez que se abre.

**Núcleo compartido.** La inserción, numeración, historial y stock de `rpc_create_sale_delivery_note` pasan a una función interna `_delivery_note_issue_sale_core`, sin `EXECUTE` para `anon` ni `authenticated`, que recibe además los snapshots y `source_quote_id`. La RPC pública conserva firma, errores y respuesta, y queda como envoltorio. *Descartado: copiar el bloque*: serían dos definiciones de cómo un remito descuenta stock.

**Orden de bloqueos.** Conversión: `quotes → branches → products`. Anulación: `delivery_notes → quotes → products` *(el presupuesto se bloquea antes de los productos, aunque se actualice al final)*. No hay ciclo: los demás caminos que bloquean un presupuesto no bloquean después un remito existente. Ninguno toca `sales`, `sales_orders` ni `fiscal_documents`, así que el orden global se respeta. Un `40P01` sobre productos sale como `409 concurrent_update_retry`.

**Permisos.** Efectivos: vendedor, administrador y dueño (`CAN_QUOTE`, incluido en `CAN_DELIVER_SALE`). Depósito emite remitos pero no convierte presupuestos (OQ-3). No hace falta una capacidad nueva.

### D7. API y backend

- `POST /quotes/{id}/delivery-note` con `Idempotency-Key`; cuerpo `{revision, branch_id, delivery_address?, notes?}`; respuesta: remito + `replayed`. El esquema no declara líneas ni precios: salen siempre del presupuesto.
- `GET /quotes/{id}` suma `delivery_note_id`, `delivery_note_number`, `delivery_note_status` (el no anulado) y `has_delivery_notes`; `sales_order_id` se resuelve también por el remito.
- `GET /delivery-notes/{id}` suma `source_quote_id` y `source_quote_number`. Todos los JOIN filtran por `account_id`.
- El mapeo de `40P01` vive hoy en el service de remitos: se mueve a un lugar compartido y lo usan los dos.
- El sello del PDF para `delivered` es "ACEPTADO": el cliente final no conoce el estado interno.

### D8. Frontend

- `ConvertQuoteToDeliveryNoteDialog` sobre `ConvertDocumentDialogShell`, con `BranchSelect`, el domicilio de `primaryDeliveryAddress` y el aviso de `describeEmitNotice`. Al terminar: "Ver remito".
- `quoteActions` suma `convertToDeliveryNote: {visible, disabledReason}` y es la única fuente de qué se ofrece.
- Detalle del presupuesto: sección "Remito generado" y, si existe, "Venta generada" con la tarjeta actual.
- Detalle del remito: `SourceDocumentBadge kind="quote"`, que ya existe.
- Invalidación: pasar a remito invalida presupuestos, remitos, stock y productos; anular un remito invalida además presupuestos. Se exporta la función de `use-delivery-notes`, no se copia.

## Risks / Trade-offs

- **Reescribir RPCs que mueven stock** → partir de `pg_get_functiondef` vivo, conservar firma, ACL y COMMENT, y correr sin cambios los gates existentes de remitos como red.
- **Un paso viejo de la cadena de CI deja el cuerpo anterior** (`rpc_cancel_delivery_note`) → el paso de esta migración va **último** y se corre dos veces, comparando el esquema.
- **Otro código que enumere los estados del presupuesto** → `Record<QuoteStatus, …>` hace fallar a `tsc`; en SQL y Python se busca con grep antes de escribir.
- **Ventana entre migración y despliegue** → la base nueva acepta al backend viejo. El backend viejo sólo fallaría al leer un `delivered`, que no puede existir hasta que esté la pantalla nueva.
- **Un vendedor pasa a remito por error y no puede anular** (es de admin/owner) → regla vigente de los remitos; puede editarlo. El diálogo avisa del descuento antes de confirmar.

## Migration Plan

1. `20261096000001_presupuesto_a_remito.sql` — número **libre al 2026-12-29; re-verificar al aplicar** (última en `origin/main`: `20261095000001_ia_copilot_v2`). Idempotente, en una transacción, con introspección final.
2. El merge despliega migración, backend y frontend. Sin backfill.
3. **Rollback** en `supabase/migrations_bak/`: restaura los cuatro cuerpos, elimina la RPC, el núcleo y las cuatro transiciones. **Aborta si existe algún presupuesto en `delivered`** en vez de cambiarle el estado; la columna y su FK se conservan.

Una sola tanda de apply, un PR: el backend sin pantalla no le sirve a nadie, y el tamaño lo permite. Si se corta, el punto natural es el final del grupo 5 (base + backend).

## Open Questions

**Resueltas por el PO (2026-12-29): las cuatro por la opción recomendada** — OQ-1 (a) rechazar el remito si el presupuesto tiene líneas de servicio; OQ-2 (a) anular el remito reabre el presupuesto automáticamente; OQ-3 (a) el rol `stock` no convierte; OQ-4 (a) entregas parciales fuera de alcance.

- **OQ-1. Presupuesto con líneas de servicio.** (a) *Recomendada*: no pasa a remito; se convierte directo en venta. (b) El remito lleva sólo los productos y el servicio se agrega a mano en la venta: riesgo de facturar de menos. (c) Permitir servicios en los remitos: cambio propio.
- **OQ-2. ¿Anular el remito reabre el presupuesto?** (a) *Recomendada*: sí, automático. (b) No: queda cerrado y hay que duplicarlo.
- **OQ-3. ¿Depósito puede pasar un presupuesto a remito?** (a) *Recomendada*: no; es una decisión comercial, y puede emitir el remito a mano. (b) Sí: obliga a abrirle a depósito una transición de presupuestos.
- **OQ-4. Entregas parciales.** (a) *Recomendada*: cambio posterior, si aparece el pedido. (b) Incluirlas ahora: duplica el alcance.
