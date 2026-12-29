## ADDED Requirements

### Requirement: Remito de venta nacido de un presupuesto
El sistema SHALL guardar en el remito de venta el presupuesto del que nació (`source_quote_id`), un dato que sólo escribe la conversión del presupuesto, que ninguna edición cambia y que un remito de compra NOT SHALL tener. La base SHALL impedir que un presupuesto tenga dos remitos no anulados.

Un remito nacido de un presupuesto SHALL comportarse como cualquier otro remito de venta: se edita mientras está `issued`, se comparte, se convierte en venta y se anula con los mismos permisos y controles. Si se edita, la venta SHALL tomar las líneas y los precios del remito; el presupuesto NOT SHALL cambiar y queda como constancia de lo cotizado.

El PDF del remito NOT SHALL mostrar precios por defecto, tampoco cuando nació de un presupuesto.

#### Scenario: El remito editado manda en la venta
- **GIVEN** un remito nacido de un presupuesto de 5 unidades a $900
- **WHEN** se lo edita a 3 unidades y se lo convierte en venta
- **THEN** vuelven 2 unidades al stock, la venta es de 3 unidades a $900 y el presupuesto conserva sus 5 unidades

#### Scenario: Editar conserva el origen
- **WHEN** se edita un remito nacido de un presupuesto
- **THEN** su `source_quote_id` no cambia y el presupuesto sigue en `delivered`

#### Scenario: Un segundo remito vigente es imposible
- **GIVEN** un presupuesto con un remito `issued` o `converted`
- **WHEN** cualquier escritor intenta insertar otro remito no anulado con ese `source_quote_id`
- **THEN** la base lo rechaza

#### Scenario: Un remito a mano no declara presupuesto
- **WHEN** se emite un remito por `POST /delivery-notes`
- **THEN** queda sin presupuesto de origen, y el contrato no admite indicarlo

## MODIFIED Requirements

### Requirement: Escritura del remito sólo por operaciones con guard de tenencia y rol
El sistema SHALL permitir escribir `delivery_notes` y `delivery_note_items` únicamente por las operaciones del remito (emitir —a mano o desde un presupuesto—, editar, anular y convertir), que verifican tenencia, rol, estado y versión antes de escribir. Ninguna política de base de datos SHALL permitir `INSERT`, `UPDATE` ni `DELETE` directos a los roles de aplicación, y los helpers internos SHALL NOT ser ejecutables por `anon` ni `authenticated`.

La cuenta del remito SHALL resolverse desde la contraparte entre las cuentas del usuario —o desde el presupuesto de origen, cuando el remito nace de uno—, nunca desde un parámetro libre. Un remito inexistente y uno de otra cuenta SHALL responder igual (`P0404 delivery_note_not_found`).

#### Scenario: Escritura directa rechazada
- **WHEN** un usuario autenticado intenta un `INSERT` o un `UPDATE` directo sobre `delivery_notes` o `delivery_note_items`
- **THEN** la base lo rechaza y no cambia ninguna fila

#### Scenario: Remito de otra cuenta
- **WHEN** un usuario intenta editar, anular, convertir o descargar el PDF de un remito de otra cuenta
- **THEN** recibe `P0404 delivery_note_not_found` (404 en la API), con el mismo cuerpo que para un remito inexistente

### Requirement: Anulación del remito con motivo que repone el stock
El sistema SHALL permitir anular un remito `issued` sólo a administradores y dueños, exigiendo un motivo no vacío y la versión vigente.

La anulación SHALL tomar con bloqueo los productos del remito, en orden ascendente de id, antes de leer el stock, y SHALL reponer, por cada par producto-sucursal con stock retenido, la cantidad retenida (la suma de las cantidades base de sus líneas vigentes, nunca un cálculo sobre el ledger), con un movimiento `type = 'sale_return'`, `reference_type = 'delivery_note_reversal'` y el costo congelado de las líneas. SHALL registrar la transición `issued → canceled` con el motivo y el actor, en la misma transacción. Si el remito nació de un presupuesto, la misma transacción SHALL reabrir ese presupuesto según la capability `quote`.

Las anulaciones rechazadas responden así:
- un remito `converted`: `P0423 delivery_note_locked_converted` (primero se borra la venta);
- uno ya `canceled`: `P0409 delivery_note_invalid_state`;
- sin motivo: `P0400 delivery_note_cancel_reason_required`;
- un rol sin permiso: `P0403 insufficient_role`;
- un remito cuya sucursal está desactivada o cerrada: `P0422 delivery_note_branch_inactive`, sin reponer stock.

#### Scenario: Anular repone el stock
- **GIVEN** un remito `issued` que retiene 3 unidades de A en la sucursal X
- **WHEN** un administrador lo anula con el motivo "cliente rechazó la entrega"
- **THEN** el stock de A en X aumenta en 3, existe un movimiento `sale_return` / `delivery_note_reversal` de `+3`, el remito queda `canceled` y el historial registra el motivo y el administrador

#### Scenario: El vendedor no anula
- **WHEN** un usuario con rol `seller` o `stock` intenta anular un remito
- **THEN** la operación falla con `P0403 insufficient_role` y el remito sigue `issued`

#### Scenario: El ledger del remito anulado cierra en cero
- **GIVEN** un remito emitido, editado dos veces y anulado
- **WHEN** se suman las `quantity_delta` de sus movimientos por par producto-sucursal
- **THEN** cada suma es `0` e iguala al cambio neto del stock de ese par

#### Scenario: Una fila forjada en el ledger es rechazada y no devuelve stock
- **GIVEN** un remito `issued` que retiene 3 unidades de A
- **WHEN** un miembro de la cuenta intenta insertar por PostgREST un movimiento de `-1000` con la referencia de ese remito
- **THEN** la inserción falla con `42501` *permission denied* (capa de privilegio) y no queda ninguna fila
- **AND** al anular el remito un administrador, el stock de A en su sucursal aumenta exactamente en 3, no en 1003

#### Scenario: Anular un remito nacido de un presupuesto
- **GIVEN** un remito `issued` que nació del presupuesto P-00000012
- **WHEN** un administrador lo anula con un motivo
- **THEN** el stock se repone, el remito queda `canceled` y P-00000012 deja de estar `delivered`, todo o nada

#### Scenario: Anular un remito cargado a mano
- **GIVEN** un remito `issued` sin presupuesto de origen
- **WHEN** un administrador lo anula
- **THEN** ningún presupuesto cambia de estado

### Requirement: Pantallas de remitos
El sistema SHALL exponer los remitos de venta en estas superficies:

- **Sidebar**: entrada "Remitos" en el grupo *Operaciones*, después de "Presupuestos", sin gate de plan.
- **`/remitos`**: listado paginado con filtros por estado y búsqueda por cliente o número, más un resumen de los pendientes (cantidad y total). La página SHALL leer de la URL un único contrato de filtros (estado, sucursal y cliente), que usan todos los enlaces que llegan filtrados.
- **`/remitos/nuevo`**: alta con el editor de líneas compartido, mostrando y haciendo cumplir el stock de la sucursal elegida (nunca el stock agregado de todas las sucursales). La sucursal SHALL ser obligatoria y visible en todos los planes, sin opción "sin sucursal", y SHALL avisar que emitir descuenta stock de esa sucursal.
- **`/remitos/[id]`**: detalle con las acciones según estado y rol. Un remito nacido de un presupuesto SHALL mostrar "Desde presupuesto P-…" con enlace, y el diálogo de anulación SHALL avisar que ese presupuesto se reabre. El diálogo "Venta" SHALL avisar que el stock ya se descontó al emitir el remito y que la venta no lo vuelve a descontar.
- **`/remitos/[id]/editar`**: edición. Todas las líneas cuentan contra un mismo disponible: el stock de la sucursal elegida más lo que el remito ya retiene en ella (cero si se cambia de sucursal). Antes de guardar SHALL mostrar qué stock vuelve y qué stock sale. Una línea de un producto dado de baja SHALL conservarse sin bloquear el guardado. Si el cliente del remito fue dado de baja, el formulario SHALL mostrarlo congelado con un aviso y exigir elegir un cliente vigente para guardar, y el detalle SHALL deshabilitar "Venta" con ese motivo.
- **Estados de página**: sin permiso, cargando, error o no encontrado, y no editable (convertido o anulado, con su explicación).
- **Ficha del cliente**: acción "Nuevo remito" con el cliente preseleccionado.
- **`/ventas`**: badge "Desde remito R-…" con enlace.
- **Panel de movimientos de stock**: rotula los movimientos del remito como "Remito", "Edición de remito" o "Anulación de remito", con su número formateado según el sentido del remito. La exportación CSV del panel SHALL usar el mismo rótulo que la fila.

Mientras no exista el remito de compra, la pantalla NO SHALL mostrar pestañas de sentido. Las pantallas SHALL verificarse en escritorio y en 375 px, en tema claro y oscuro.

#### Scenario: Acciones de un remito pendiente
- **GIVEN** un remito `issued` y un usuario administrador
- **WHEN** abre el detalle
- **THEN** ve Compartir, Editar, Venta y Anular

#### Scenario: Acciones de un remito convertido
- **GIVEN** un remito `converted`
- **WHEN** se abre el detalle
- **THEN** ve Compartir y Ver venta, sin Editar ni Anular, y la explicación de que para corregirlo hay que eliminar la venta

#### Scenario: El editor impide superar el stock de la sucursal
- **GIVEN** un producto con 2 unidades en la sucursal elegida y 10 en otra
- **WHEN** el usuario intenta cargar 3 unidades en el remito
- **THEN** el editor lo impide y muestra el disponible de la sucursal elegida, con la acción de transferir stock

#### Scenario: Línea nueva en la edición contra lo retenido
- **GIVEN** un remito que retiene 3 unidades de A en una sucursal que hoy tiene 0 de A
- **WHEN** en la edición se agrega otra línea de 2 unidades de A
- **THEN** el editor lo impide, porque el disponible de A es 3 y lo requerido 5

#### Scenario: Cuenta sin módulo de sucursales
- **GIVEN** una cuenta cuyo plan no tiene módulo de sucursales y una sola sucursal activa
- **WHEN** abre `/remitos/nuevo`
- **THEN** ve la sucursal de origen precargada y puede emitir el remito

#### Scenario: Enlace a los remitos pendientes de una sucursal
- **WHEN** el usuario sigue "Ver remitos pendientes" desde el diálogo de baja de una sucursal
- **THEN** `/remitos` abre en la pestaña Pendientes, filtrado por esa sucursal, con el filtro visible y removible

#### Scenario: Exportación del kardex
- **GIVEN** el panel de movimientos de un producto con un movimiento de emisión de remito
- **WHEN** el usuario exporta el CSV
- **THEN** la columna de tipo de esa fila dice "Remito" con su número, no "Venta"

#### Scenario: Badge en ventas
- **WHEN** el listado de ventas incluye una venta nacida de un remito
- **THEN** muestra "Desde remito R-…" con enlace al remito, y "Editar" deshabilitado con el motivo

#### Scenario: Origen visible en el remito
- **GIVEN** un remito nacido del presupuesto P-00000012
- **WHEN** se abre su detalle
- **THEN** muestra "Desde presupuesto P-00000012" con enlace a ese presupuesto

#### Scenario: Aviso al anular un remito con presupuesto
- **GIVEN** un remito `issued` nacido del presupuesto P-00000012
- **WHEN** un administrador abre el diálogo de anulación
- **THEN** ve que el stock vuelve a la sucursal y que P-00000012 vuelve a quedar abierto
