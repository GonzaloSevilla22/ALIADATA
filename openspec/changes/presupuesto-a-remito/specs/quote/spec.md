## ADDED Requirements

### Requirement: Conversión atómica del presupuesto en remito de venta
El sistema SHALL proveer la operación `rpc_convert_quote_to_delivery_note` (`SECURITY DEFINER`, expuesta como `POST /quotes/{id}/delivery-note` con `Idempotency-Key` por header) que, en **una sola transacción**, emite un remito de venta con las líneas del presupuesto, descuenta el stock de la sucursal elegida y deja el presupuesto en `delivered`.

El remito SHALL emitirse con la misma lógica que un remito cargado a mano (número, stock, historial y controles), y SHALL quedar `issued`: no existe un remito borrador. Todas las líneas del presupuesto SHALL pasar a un único remito.

Las líneas SHALL ser las del presupuesto y nunca las del request:

- producto, unidad, cantidad, precio unitario y subtotal SHALL copiarse sin recalcular, con el descuento ya incluido;
- el nombre, el SKU y la alícuota de IVA congelados SHALL ser los del presupuesto;
- el costo congelado SHALL ser el del maestro al momento de emitir.

La operación SHALL bloquear el presupuesto antes de cualquier otra lectura o escritura y SHALL rechazar, sin dejar ningún efecto:

- un presupuesto inexistente o de otra cuenta: `P0404 quote_not_found`;
- un rol sin permiso sobre presupuestos o sin permiso para emitir remitos: `P0403`;
- un presupuesto que no está en `draft` ni en `sent`: `P0409 quote_invalid_state`;
- un presupuesto vencido: `P0409 quote_expired`;
- una versión distinta de la que el usuario confirmó: `P0409 quote_changed`;
- un presupuesto con alguna línea sin producto: `P0400 quote_has_service_lines`;
- un cliente dado de baja: `quote_client_unavailable`;
- un producto dado de baja: `quote_product_unavailable`; un producto que pasó a tener variantes: `product_is_parent`;
- sin sucursal: `P0400 delivery_note_branch_required`; una sucursal ajena o inactiva: `P0404`; una cerrada: `P0422 branch_closed`;
- stock insuficiente en la sucursal: `P0409`, con el mismo literal que la emisión del remito.

Una reinvocación con la misma clave sobre el mismo presupuesto SHALL devolver el remito original con `replayed = true`, sin efectos nuevos. Una clave ya usada para otro remito u otro presupuesto SHALL rechazarse con `idempotency_key_conflict`. Un presupuesto SHALL tener como máximo un remito no anulado, garantizado por la base.

La operación NOT SHALL escribir caja, banco, cuenta corriente, órdenes de venta ni eventos de venta.

#### Scenario: presupuesto enviado pasa a remito
- **GIVEN** un presupuesto vigente en `sent` con 2 unidades de un producto con `branch_stock = 5`
- **WHEN** un vendedor lo pasa a remito en esa sucursal
- **THEN** en la misma transacción existe un remito `issued` numerado con `source_quote_id`, `branch_stock` queda en 3, el presupuesto queda `delivered` y el historial de ambos documentos registra la transición

#### Scenario: cadena completa con un solo descuento de stock
- **GIVEN** un presupuesto de 2 unidades de un producto con `branch_stock = 5`
- **WHEN** se lo pasa a remito y ese remito se convierte en venta
- **THEN** existe una sola venta, `branch_stock` queda en 3 y la venta es facturable por las acciones vigentes

#### Scenario: los precios del presupuesto llegan a la venta
- **GIVEN** un presupuesto con una línea de 2 unidades a $900 (10 % de descuento sobre $1.000) y el producto remarcado después a $1.200
- **WHEN** se lo pasa a remito y el remito se convierte en venta
- **THEN** el remito y la venta registran la línea a $900 con subtotal $1.800

#### Scenario: el costo es el del día de la emisión
- **GIVEN** un presupuesto cotizado con el costo del producto en $500 y el costo actual en $600
- **WHEN** se lo pasa a remito
- **THEN** la línea del remito congela el nombre cotizado y el costo $600

#### Scenario: stock insuficiente no deja nada
- **GIVEN** un presupuesto de 5 unidades de un producto con `branch_stock = 3` en la sucursal elegida
- **WHEN** se intenta pasarlo a remito
- **THEN** la operación falla con `P0409`, el presupuesto conserva su estado, no existe el remito, no se consume un número y el stock sigue en 3

#### Scenario: presupuesto vencido
- **WHEN** se intenta pasar a remito un presupuesto con `valid_until` anterior a hoy (ART)
- **THEN** la operación falla con `quote_expired`, sin efectos

#### Scenario: línea de servicio
- **GIVEN** un presupuesto con un producto y la línea de servicio "Instalación"
- **WHEN** se intenta pasarlo a remito
- **THEN** la operación falla con `P0400 quote_has_service_lines`, sin efectos, y el presupuesto sigue pudiendo convertirse directo en venta

#### Scenario: presupuesto de otra cuenta
- **WHEN** un usuario intenta pasar a remito un presupuesto de otra cuenta
- **THEN** la operación falla con `quote_not_found`, igual que con un id inexistente

#### Scenario: doble clic con la misma clave
- **WHEN** la operación se invoca dos veces con la misma `Idempotency-Key` sobre el mismo presupuesto
- **THEN** existe un solo remito, el stock se descuenta una sola vez y la segunda respuesta devuelve ese remito con `replayed = true`

#### Scenario: clave reutilizada en otro presupuesto
- **GIVEN** una clave ya usada para pasar a remito el presupuesto A
- **WHEN** se la usa para el presupuesto B
- **THEN** la operación falla con `idempotency_key_conflict` y B no cambia

#### Scenario: remito y venta concurrentes sobre el mismo presupuesto
- **WHEN** una sesión pasa un presupuesto a remito mientras otra lo convierte en venta
- **THEN** exactamente una se completa, la otra falla con `quote_invalid_state` y el stock se descuenta una sola vez

### Requirement: Reapertura del presupuesto al anular su remito
El sistema SHALL reabrir el presupuesto de origen cuando se anula el remito que nació de él, en la misma transacción que la anulación: SHALL volver a `sent` si alguna vez se envió y a `draft` si nunca se envió, conservando sus líneas, su total, su validez y su versión.

La reapertura SHALL registrar el historial con el usuario que anuló y el motivo de la anulación, y NOT SHALL exigir un rol propio: ya lo exigió la anulación. Un presupuesto reabierto cuya validez pasó SHALL informarse como vencido y seguir las reglas de cualquier presupuesto vencido. Un presupuesto reabierto y vigente SHALL poder editarse, convertirse en venta o pasarse otra vez a remito.

Borrar la venta nacida del remito NOT SHALL reabrir el presupuesto: el remito vuelve a `issued` y el presupuesto sigue en `delivered`.

#### Scenario: anular el remito reabre el presupuesto enviado
- **GIVEN** un presupuesto que se envió, se pasó a remito y está en `delivered`
- **WHEN** un administrador anula el remito con un motivo
- **THEN** el stock vuelve, el remito queda `canceled` y el presupuesto queda en `sent`

#### Scenario: anular el remito de un presupuesto nunca enviado
- **GIVEN** un presupuesto que pasó de `draft` a `delivered`
- **WHEN** se anula su remito
- **THEN** el presupuesto queda en `draft`

#### Scenario: reapertura con la validez pasada
- **GIVEN** un presupuesto en `delivered` cuya validez venció ayer
- **WHEN** se anula su remito
- **THEN** el presupuesto se informa como vencido y convertirlo exige ampliar la validez

#### Scenario: segundo remito después de anular el primero
- **GIVEN** un presupuesto vigente reabierto por la anulación de su remito
- **WHEN** se lo pasa otra vez a remito
- **THEN** nace un remito nuevo con otro número, el anulado conserva su enlace y el presupuesto vuelve a `delivered`

#### Scenario: borrar la venta no reabre el presupuesto
- **GIVEN** un presupuesto en `delivered` cuyo remito se convirtió en venta
- **WHEN** se borra esa venta
- **THEN** el remito vuelve a `issued` y el presupuesto sigue en `delivered`

## MODIFIED Requirements

### Requirement: Agregado Quote con ciclo de vida
El sistema SHALL proveer un agregado `Quote` (tabla `quotes`) que representa un presupuesto/cotización con un estado de un conjunto cerrado: `draft`, `sent`, `delivered`, `accepted`, `expired`, `rejected`. La tabla SHALL tener:

- `id` y `account_id` (tenancy);
- `number` (número interno correlativo por cuenta, asignado según la capability `internal-document-numbering`, único por cuenta);
- `branch_id` (FK→`branches`, nullable) y `client_id` (FK→`clients`);
- `status` (CHECK sobre el enum) y `valid_until` (date);
- `total numeric(15,2)` y `notes` (texto opcional, hasta 2.000 caracteres);
- `sent_at` (primera vez que pasó a `sent`);
- `updated_at` y `updated_by` (última edición);
- `revision` (versión del contenido: empieza en 1 y cada edición la incrementa);
- `created_by` y `created_at`.

Las transiciones válidas SHALL ser exactamente las del catálogo `document_status_transitions` para `quote`: `draft → sent`, `draft | sent → accepted`, `draft | sent → rejected`, `draft | sent → expired`, `expired | rejected → draft`, `draft | sent → delivered` y `delivered → draft | sent`. Un Quote en `accepted` es terminal y MUST NOT volver a ningún otro estado; es el único estado terminal de `quote` en el catálogo, y `expired` y `rejected` NOT SHALL estar marcados como terminales. Un Quote en `expired` o `rejected` SHALL volver a `draft` sólo cuando se lo edita (reapertura), y ninguna otra operación SHALL reabrirlo. Un Quote en `delivered` tiene un remito de venta vigente que nació de él; NOT SHALL ser terminal, y SHALL volver a su estado abierto anterior únicamente cuando ese remito se anula. Editar un presupuesto en `draft` o `sent` NOT SHALL cambiar su estado. En la interfaz, `accepted` SHALL significar "convertido en venta" y `delivered` SHALL significar "pasado a remito".

#### Scenario: crear un presupuesto en draft
- **WHEN** un usuario con rol de vendedor, administrador o dueño crea un presupuesto con ítems para un cliente de su cuenta
- **THEN** se persiste una fila en `quotes` con `status = 'draft'`, su `account_id` igual a la cuenta del usuario y un `number` asignado

#### Scenario: transición a sent
- **WHEN** se envía un presupuesto en `draft`
- **THEN** su `status` pasa a `sent` y `sent_at` queda con el momento del envío

#### Scenario: rechazar una transición inválida
- **WHEN** se intenta aceptar un presupuesto ya en estado `rejected`
- **THEN** la operación falla con un error de estado inválido y el `status` no cambia

#### Scenario: un borrador puede aceptarse o rechazarse sin haberse enviado
- **WHEN** un presupuesto en `draft` se rechaza, o se convierte en venta
- **THEN** la transición se registra, porque `draft → rejected` y `draft → accepted` están en el catálogo

#### Scenario: editar no cambia el estado
- **GIVEN** un presupuesto en `sent`
- **WHEN** se editan sus líneas
- **THEN** su `status` sigue siendo `sent` y `updated_at` queda posterior a `sent_at`

#### Scenario: editar un presupuesto rechazado lo reabre
- **GIVEN** un presupuesto en `rejected`
- **WHEN** se lo edita con una fecha de validez igual o posterior a hoy (ART)
- **THEN** su `status` pasa a `draft` y el historial registra `rejected → draft` con el usuario que lo editó

#### Scenario: pasar a remito no es terminal
- **WHEN** se consulta el catálogo de transiciones de `quote`
- **THEN** `delivered` tiene transiciones salientes a `draft` y a `sent`, no está marcado como terminal, y `accepted` sigue siendo el único estado terminal

#### Scenario: un presupuesto pasado a remito no vence
- **GIVEN** un presupuesto en `delivered` con `valid_until` anterior a hoy (ART)
- **WHEN** corre el barrido diario de vencimientos
- **THEN** el presupuesto sigue en `delivered` y no se informa como vencido

### Requirement: El presupuesto registra sus transiciones de estado en el historial

El sistema SHALL registrar en `document_status_history` (con `document_type = 'quote'`), en la misma transacción que la operación de negocio, todas las transiciones de estado del presupuesto:

- la creación (`from_status = NULL`, `to_status = 'draft'`);
- el envío (`sent`);
- el rechazo (`rejected`, con el motivo si se informó);
- la aceptación (`accepted`, durante la aceptación o la conversión a venta);
- el vencimiento (`expired`, con el actor de sistema);
- la reapertura por edición (`expired | rejected → draft`, con el usuario que editó);
- el paso a remito (`draft | sent → delivered`, con el usuario que lo emitió);
- la reapertura por anulación del remito (`delivered → draft | sent`, con el usuario que anuló y el motivo de la anulación).

Ningún camino de escritura SHALL cambiar el estado de un presupuesto sin registrar su historial.

#### Scenario: Crear un presupuesto registra su estado inicial
- **WHEN** se crea un presupuesto en estado `draft`
- **THEN** el sistema inserta una fila de historial con `document_type = 'quote'`, `from_status = NULL`, `to_status = 'draft'` y `performed_by` = el usuario que lo creó

#### Scenario: Aceptar un presupuesto registra la transición
- **WHEN** la aceptación transiciona el presupuesto a `accepted`
- **THEN** el sistema inserta una fila de historial con `from_status` = estado previo (`draft` o `sent`) y `to_status = 'accepted'` en la misma transacción, y la aceptación no se confirma si el registro falla

#### Scenario: Enviar y rechazar registran historial
- **WHEN** un presupuesto pasa de `draft` a `sent` y luego a `rejected` con el motivo "eligió otro proveedor"
- **THEN** el historial contiene las dos transiciones, la segunda con ese motivo

#### Scenario: Reenviar un presupuesto ya enviado no duplica el historial
- **GIVEN** un presupuesto en `sent`
- **WHEN** se lo vuelve a marcar como enviado
- **THEN** la operación responde con éxito y no se inserta una fila de historial nueva

#### Scenario: Pasar a remito y anular registran historial
- **GIVEN** un presupuesto en `sent`
- **WHEN** se lo pasa a remito y después se anula ese remito con el motivo "cliente no recibió"
- **THEN** el historial del presupuesto contiene `sent → delivered` y `delivered → sent`, la segunda con el usuario que anuló y ese motivo

### Requirement: Edición del presupuesto mientras no esté convertido
El sistema SHALL permitir editar un presupuesto en cualquier estado salvo `accepted` y `delivered`: su cliente, su sucursal, su fecha de validez, sus notas y sus líneas. La edición SHALL reemplazar las líneas de forma atómica, volviendo a congelar los snapshots desde el maestro, y SHALL registrar `updated_at` y `updated_by`. La fecha de validez SHALL ser obligatoria en la edición e igual o posterior al día de negocio argentino. Editar un presupuesto en `expired` o `rejected` SHALL reabrirlo a `draft`, registrando la transición en el historial en la misma transacción. Un presupuesto en `accepted` (convertido en venta) SHALL ser inmutable: toda edición SHALL rechazarse con `P0423` y el motivo "ya convertido en venta", sin modificar nada. Un presupuesto en `delivered` SHALL ser inmutable mientras su remito esté vigente: toda edición SHALL rechazarse con `P0423 quote_locked_delivered`, sin modificar nada; los cambios se hacen sobre el remito.

La edición SHALL indicar la versión (`revision`) del presupuesto sobre la que se hizo; si no coincide con la vigente, SHALL rechazarse con `quote_changed` sin modificar nada, de modo que dos editores simultáneos no se pisen en silencio. Cada edición aceptada SHALL incrementar la versión.

La edición de un presupuesto SHALL volver a congelar los snapshots de **todas** sus líneas desde el maestro vigente, aunque el producto de la línea no cambie. La política de preservación de snapshots al editar de `document-snapshots` rige para las operaciones de venta y compra, NOT para el presupuesto: un documento todavía no confirmado no tiene costo histórico que proteger, y el precio prometido viaja en la propia línea.

#### Scenario: editar un presupuesto enviado
- **GIVEN** un presupuesto en `sent` con dos líneas
- **WHEN** se edita quitando una línea y cambiando la cantidad de la otra
- **THEN** el presupuesto queda con una sola línea, el total recalculado, `updated_at` actualizado y el estado `sent`

#### Scenario: la edición re-toma los snapshots
- **GIVEN** un presupuesto cuyo producto cambió de nombre en el catálogo después de cotizarlo
- **WHEN** se edita el presupuesto
- **THEN** las líneas quedan con el nombre vigente del producto en `name_snapshot`

#### Scenario: un presupuesto convertido no se edita
- **GIVEN** un presupuesto en `accepted` (convertido en venta)
- **WHEN** se intenta editarlo
- **THEN** la operación falla con `P0423` indicando que ya se convirtió en venta, y sus líneas no cambian

#### Scenario: editar un presupuesto vencido lo reabre
- **GIVEN** un presupuesto en `expired`
- **WHEN** se lo edita fijando `valid_until` = hoy + 10 días
- **THEN** la edición se acepta, el presupuesto queda en `draft` y el historial registra `expired → draft`

#### Scenario: la edición exige fecha de validez
- **WHEN** se edita un presupuesto sin fecha de validez
- **THEN** la operación falla con un error de payload inválido y el presupuesto no cambia

#### Scenario: ampliar la validez de un presupuesto abierto vencido
- **GIVEN** un presupuesto en `sent` con `valid_until` = ayer y el barrido todavía sin correr
- **WHEN** se lo edita fijando `valid_until` = hoy + 10 días
- **THEN** la edición se acepta y el presupuesto deja de informarse como vencido

#### Scenario: la edición re-congela aunque el producto no cambie
- **GIVEN** un presupuesto con una línea de un producto cuyo costo al cotizar era $500 y hoy es $600
- **WHEN** se edita el presupuesto cambiando sólo la cantidad de esa línea
- **THEN** la línea queda con `unit_cost_snapshot = 600`

#### Scenario: dos editores simultáneos
- **GIVEN** dos usuarios que abrieron la edición del mismo presupuesto en la versión 3
- **WHEN** el primero guarda y después guarda el segundo
- **THEN** la edición del primero se acepta y deja la versión 4, y la del segundo falla con `quote_changed` sin modificar nada

#### Scenario: edición atómica
- **WHEN** la edición falla en la validación de la tercera línea
- **THEN** el presupuesto conserva todas sus líneas y datos anteriores

#### Scenario: un presupuesto pasado a remito no se edita
- **GIVEN** un presupuesto en `delivered`
- **WHEN** se intenta editarlo
- **THEN** la operación falla con `P0423 quote_locked_delivered`, y sus líneas, su total y su versión no cambian

### Requirement: Enviar, rechazar y eliminar un presupuesto
El sistema SHALL permitir, en un presupuesto abierto (`draft` o `sent`):

- marcarlo como **enviado** (`draft → sent`); en un presupuesto que ya está en `sent`, la operación SHALL ser un no-op idempotente;
- **rechazarlo** (`→ rejected`), con un motivo opcional.

La interfaz SHALL marcar automáticamente como enviado un presupuesto en `draft` cuando el usuario lo descarga o lo envía por WhatsApp; verlo o imprimirlo NOT SHALL cambiar su estado, ni tampoco cancelar el menú de compartir del dispositivo. La marca automática SHALL aplicarse sólo si el usuario tiene permiso para enviar presupuestos: la descarga de un rol de sólo lectura no cambia el estado. El sistema SHALL permitir **eliminar** sólo un presupuesto en `draft` que nunca se envió y del que nunca nació un remito (borrado físico de sus líneas y de la cabecera; el historial de estados se conserva). El borrado SHALL decidirse bajo bloqueo del presupuesto y con el estado como condición de la propia eliminación, de modo que nunca borre un presupuesto que otra operación concurrente convirtió en venta. Un presupuesto en cualquier otro estado SHALL rechazar el borrado con `quote_not_deletable`. Un presupuesto en `delivered` NOT SHALL poder enviarse ni rechazarse (`quote_invalid_state`). La API NOT SHALL exponer la transición a `accepted` fuera de la conversión a venta, ni la transición a `delivered` fuera de la conversión a remito, ni la transición a `expired`, que es exclusiva del barrido.

#### Scenario: descargar marca como enviado
- **GIVEN** un presupuesto en `draft`
- **WHEN** el usuario descarga su PDF desde el detalle
- **THEN** el presupuesto pasa a `sent`

#### Scenario: ver no marca como enviado
- **GIVEN** un presupuesto en `draft`
- **WHEN** el usuario elige "Ver / Imprimir"
- **THEN** el presupuesto sigue en `draft`

#### Scenario: rechazar con motivo
- **WHEN** se rechaza un presupuesto en `sent` con el motivo "precio alto"
- **THEN** el presupuesto queda `rejected` y el historial guarda el motivo

#### Scenario: eliminar un borrador
- **WHEN** se elimina un presupuesto en `draft`
- **THEN** el presupuesto y sus líneas dejan de existir

#### Scenario: no se elimina un presupuesto enviado
- **WHEN** se intenta eliminar un presupuesto en `sent`
- **THEN** la operación falla con `quote_not_deletable` y el presupuesto no cambia

#### Scenario: cancelar el envío no marca enviado
- **GIVEN** un presupuesto en `draft`, en un dispositivo con share nativo
- **WHEN** el usuario elige "Enviar por WhatsApp" y cancela el menú de compartir
- **THEN** el presupuesto sigue en `draft`

#### Scenario: no se elimina un borrador reabierto que ya se envió
- **GIVEN** un presupuesto que se envió, se rechazó y se reabrió a `draft` al editarlo
- **WHEN** se intenta eliminarlo
- **THEN** la operación falla con `quote_not_deletable`

#### Scenario: borrado concurrente con la conversión
- **WHEN** una sesión elimina un presupuesto en `draft` nunca enviado mientras otra lo convierte en venta
- **THEN** gana una sola: o la venta queda con el presupuesto `accepted` y enlazado, y el borrado falla con `quote_not_deletable`, o el presupuesto se elimina y la conversión falla con `quote_not_found`; nunca queda una venta sin su presupuesto de origen

#### Scenario: la API no expone expirar
- **WHEN** se pide por la API transicionar un presupuesto a `expired` o a `accepted`
- **THEN** la API responde con un error de payload inválido

#### Scenario: no se elimina un borrador con un remito anulado
- **GIVEN** un presupuesto nunca enviado que se pasó a remito, y cuyo remito se anuló, de modo que volvió a `draft`
- **WHEN** se intenta eliminarlo
- **THEN** la operación falla con `quote_not_deletable` y el remito anulado conserva su presupuesto de origen

#### Scenario: no se rechaza un presupuesto pasado a remito
- **WHEN** se intenta rechazar un presupuesto en `delivered`
- **THEN** la operación falla con `quote_invalid_state` y el presupuesto no cambia

### Requirement: Conversión atómica del presupuesto en venta
El sistema SHALL proveer la operación `rpc_convert_quote_to_sale` (`SECURITY DEFINER`, expuesta como `POST /quotes/{id}/convert` con `Idempotency-Key` por header) que, en **una sola transacción**, ejecuta estos pasos:

- acepta el presupuesto con el núcleo de aceptación compartido con `accept()`;
- confirma la orden de venta resultante con el mismo núcleo que usa la venta rápida del POS, con la forma de pago del catálogo, la sucursal, la sesión de caja, la cuenta bancaria y el canal indicados.

La venta resultante SHALL:

- descontar stock por sucursal en la unidad base;
- registrar caja, banco o cuenta corriente según la forma de pago, con el vencimiento resuelto por la cascada vigente;
- emitir `SaleConfirmed`;
- quedar como una orden `confirmed` facturable por las acciones vigentes.

Las líneas SHALL ser las del presupuesto y nunca las del request: producto, cantidad, unidad, precio y subtotal vienen del presupuesto, y las líneas de la orden (`sales_order_items`) heredan sus snapshots sin volver a leer el maestro. Las filas legacy de la venta (`sales`/`sale_items`) y el costo de los movimientos de stock SHALL congelarse al confirmar desde el maestro vigente, igual que en una venta del POS: el costo de la venta es el del momento de la venta. Una línea de servicio SHALL convertirse con su descripción, y la venta SHALL mostrarla.

La operación SHALL:

- bloquear el presupuesto antes de cualquier otra lectura o escritura;
- validar sobre el presupuesto bloqueado, antes de los guards de convertibilidad, que esté abierto —`draft` o `sent`; un presupuesto en `delivered` no lo está, porque su venta nace del remito— (`quote_invalid_state`), que no esté vencido (`quote_expired`) y que su versión sea la que el usuario confirmó (`quote_changed`), para no cobrar líneas o un total distintos de los que se mostraron;
- exigir una forma de pago del catálogo;
- rechazar con `quote_product_unavailable` una línea cuyo producto fue dado de baja o no pertenece a la cuenta, antes de escribir;
- rechazar con `product_is_parent` una línea cuyo producto pasó a tener variantes;
- rechazar con `quote_client_unavailable` un presupuesto cuyo cliente fue dado de baja, antes de escribir;
- exigir, con una forma de pago de `kind = 'cash'`, una sesión de caja abierta de la sucursal (`cash_requires_session`), igual que el POS.

Ante cualquier fallo —stock insuficiente (`P0409`), presupuesto vencido o no abierto, caja inválida, forma de pago inválida— NO SHALL quedar ningún efecto: ni presupuesto aceptado, ni orden, ni stock, ni caja, ni cuenta corriente, ni banco, ni eventos.

Idempotencia:

- una reinvocación con la misma clave SHALL devolver la venta original con `replayed = true` sin efectos nuevos;
- una clave ya usada por otra operación SHALL rechazarse con `idempotency_key_conflict`, también cuando dos conversiones con la misma clave sobre presupuestos distintos corren en paralelo.

La conversión SHALL estar permitida a los roles vendedor, administrador y dueño.

#### Scenario: presupuesto aceptado se convierte en venta en efectivo
- **GIVEN** un presupuesto en `sent` con 2 unidades de un producto con `branch_stock = 5` y una caja abierta en la sucursal
- **WHEN** se lo convierte con una forma de pago de `kind = 'cash'` y esa sesión de caja
- **THEN** en la misma transacción el presupuesto queda `accepted`, se crea una orden `confirmed` con `source_quote_id`, `branch_stock` queda en 3, existe un movimiento de caja por el total, un evento `SaleConfirmed` y el historial de ambos documentos

#### Scenario: conversión a crédito
- **WHEN** se convierte un presupuesto con una forma de pago de `kind = 'credit'`
- **THEN** se postea el cargo en la cuenta corriente del cliente, con el vencimiento de la cascada, y no se crea movimiento de caja

#### Scenario: la venta usa el precio del presupuesto
- **GIVEN** un presupuesto con una línea a $1.000 y el producto remarcado a $1.200 después de cotizar
- **WHEN** se convierte el presupuesto
- **THEN** la venta registra la línea a $1.000

#### Scenario: stock insuficiente no deja nada
- **GIVEN** un presupuesto de 5 unidades de un producto con `branch_stock = 3` en la sucursal elegida
- **WHEN** se intenta convertirlo
- **THEN** la operación falla con `P0409`, el presupuesto conserva su estado, no se crea ninguna orden y `branch_stock` sigue en 3

#### Scenario: producto dado de baja
- **GIVEN** un presupuesto con una línea de un producto dado de baja después de cotizar
- **WHEN** se intenta convertirlo
- **THEN** la operación falla con `quote_product_unavailable` nombrando el producto, sin efectos

#### Scenario: presupuesto vencido
- **WHEN** se intenta convertir un presupuesto con `valid_until` anterior a hoy (ART)
- **THEN** la operación falla indicando que está vencido, sin efectos

#### Scenario: presupuesto de otra cuenta
- **WHEN** un usuario intenta convertir un presupuesto de otra cuenta
- **THEN** la operación falla con `quote_not_found`, igual que con un id inexistente

#### Scenario: doble clic con la misma clave
- **WHEN** la conversión se invoca dos veces con la misma `Idempotency-Key`
- **THEN** se crea una sola venta y la segunda respuesta devuelve la misma venta con `replayed = true`

#### Scenario: clave reutilizada en otro presupuesto
- **GIVEN** una clave ya usada para convertir el presupuesto A
- **WHEN** se la usa para convertir el presupuesto B
- **THEN** la operación falla con `idempotency_key_conflict` y B no cambia

#### Scenario: conversiones concurrentes con claves distintas
- **WHEN** dos sesiones convierten el mismo presupuesto al mismo tiempo con claves distintas
- **THEN** exactamente una crea la venta y la otra falla con un error de estado inválido

#### Scenario: misma clave en paralelo sobre dos presupuestos
- **WHEN** dos sesiones convierten al mismo tiempo los presupuestos A y B con la misma `Idempotency-Key`
- **THEN** exactamente una crea su venta, la otra falla con `idempotency_key_conflict`, su presupuesto conserva el estado y no queda ninguna orden `draft`

#### Scenario: el presupuesto cambió mientras se confirmaba la venta
- **GIVEN** un usuario que abrió "Convertir en venta" sobre la versión 2 de un presupuesto, y otro usuario que después le agregó una línea (versión 3)
- **WHEN** el primero confirma la conversión
- **THEN** la operación falla con `quote_changed` y no queda ningún efecto

#### Scenario: el estado se informa antes que un producto dado de baja
- **GIVEN** un presupuesto ya convertido cuyo producto se dio de baja después
- **WHEN** se intenta convertirlo otra vez con otra clave
- **THEN** la operación falla con el error de estado inválido y no con `quote_product_unavailable`

#### Scenario: efectivo sin caja abierta
- **WHEN** se convierte un presupuesto con una forma de pago de `kind = 'cash'` sin sesión de caja
- **THEN** la operación falla con `cash_requires_session` y no queda ningún efecto

#### Scenario: cliente dado de baja
- **GIVEN** un presupuesto cuyo cliente se dio de baja después de cotizar
- **WHEN** se intenta convertirlo a crédito
- **THEN** la operación falla con `quote_client_unavailable` y no se postea ningún cargo en la cuenta corriente

#### Scenario: el costo de la venta es el del día
- **GIVEN** un presupuesto cotizado cuando el costo del producto era $500, y el costo actual es $600
- **WHEN** se lo convierte
- **THEN** la venta registra el precio del presupuesto y congela el costo en $600, y las líneas de la orden conservan los snapshots del presupuesto

#### Scenario: línea de servicio en la venta
- **GIVEN** un presupuesto con la línea de servicio "Instalación"
- **WHEN** se lo convierte
- **THEN** la venta incluye esa línea con su importe y la muestra con la descripción "Instalación"

#### Scenario: la venta generada es facturable
- **GIVEN** una venta generada por la conversión de un presupuesto
- **WHEN** el usuario elige "Facturar"
- **THEN** la emisión del comprobante procede exactamente igual que para una venta del POS

#### Scenario: un cajero no convierte presupuestos
- **WHEN** un usuario cuyo único rol es cajero intenta convertir un presupuesto
- **THEN** la operación se rechaza por permisos insuficientes y no hay efectos

#### Scenario: un presupuesto pasado a remito no se convierte en venta
- **GIVEN** un presupuesto en `delivered` cuyo remito descontó 2 unidades de stock
- **WHEN** se intenta convertirlo directamente en venta
- **THEN** la operación falla con `quote_invalid_state`, no se crea ninguna orden y el stock no vuelve a descontarse

#### Scenario: venta directa tras anular el remito
- **GIVEN** un presupuesto vigente que volvió a `sent` porque su remito se anuló
- **WHEN** se lo convierte en venta
- **THEN** la venta se confirma, el stock se descuenta una sola vez y el presupuesto queda `accepted`

### Requirement: Permisos sobre presupuestos
El sistema SHALL permitir leer presupuestos, su historial y su PDF a cualquier miembro de la cuenta. Crear, editar, enviar, rechazar, eliminar y convertir presupuestos (en venta o en remito) SHALL estar permitido sólo a los roles vendedor, administrador y dueño —el mismo conjunto que el catálogo de transiciones declara para `quote`—, verificado en el backend y en la base de datos. La interfaz SHALL ocultar las acciones que el rol del usuario no permite, decidiendo sobre el conjunto completo de sus roles activos. Un rechazo por rol SHALL usar el código `P0403` (403 en la API).

#### Scenario: un cajero consulta pero no crea
- **GIVEN** un usuario cuyo único rol es cajero
- **WHEN** abre `/presupuestos` e intenta crear un presupuesto por la API
- **THEN** ve el listado, no ve el botón "Nuevo presupuesto", y la API responde 403

#### Scenario: un vendedor crea y convierte
- **GIVEN** un usuario cuyo único rol es vendedor
- **WHEN** crea un presupuesto y lo convierte en venta
- **THEN** las dos operaciones se completan

#### Scenario: un cajero descarga sin cambiar el estado
- **GIVEN** un usuario cuyo único rol es cajero y un presupuesto en `draft`
- **WHEN** descarga su PDF
- **THEN** recibe el archivo y el presupuesto sigue en `draft`

#### Scenario: el depósito no pasa un presupuesto a remito
- **GIVEN** un usuario cuyo único rol es `stock`, que puede emitir remitos
- **WHEN** intenta pasar un presupuesto a remito
- **THEN** la operación falla con `P0403`, sin efectos, y la interfaz no le ofrece la acción

### Requirement: PDF y envío del presupuesto
El sistema SHALL generar el PDF del presupuesto según la capability `commercial-document-pdf`, desde `GET /quotes/{id}/pdf`, para un presupuesto de la cuenta del usuario en cualquier estado. El PDF SHALL contener:

- el título "PRESUPUESTO" y el número visible;
- las fechas de emisión y de validez;
- el cliente;
- las líneas con su cantidad, unidad, precio unitario y subtotal;
- el total y las notas;
- la leyenda "Presupuesto — documento no válido como factura. Precios válidos hasta el dd/mm/aaaa.";
- un sello "VENCIDO", "RECHAZADO" o "ACEPTADO" según el estado; un presupuesto en `delivered` lleva "ACEPTADO".

El archivo SHALL llamarse `presupuesto-P-NNNNNNNN.pdf`. Desde el detalle, el usuario SHALL poder verlo o imprimirlo, descargarlo y enviarlo por WhatsApp al teléfono del cliente mediante el menú de compartir de esa capability, con un texto corto que nombra el presupuesto, el total y la validez.

#### Scenario: descargar el PDF de un presupuesto
- **WHEN** el dueño del presupuesto P-00000012 lo descarga
- **THEN** recibe `presupuesto-P-00000012.pdf` con el número, el cliente, las líneas, el total y la leyenda de no válido como factura

#### Scenario: PDF de un presupuesto vencido
- **WHEN** se descarga el PDF de un presupuesto vencido
- **THEN** el PDF lleva el sello "VENCIDO"

#### Scenario: WhatsApp al cliente con teléfono
- **GIVEN** un presupuesto de un cliente con teléfono válido, en un dispositivo sin share de archivos
- **WHEN** el usuario elige "Enviar por WhatsApp"
- **THEN** se descarga el PDF y se abre WhatsApp dirigido a ese número con el texto corto del presupuesto

#### Scenario: WhatsApp en el celular
- **GIVEN** un dispositivo con share nativo de archivos
- **WHEN** el usuario elige "Enviar por WhatsApp"
- **THEN** se comparte el archivo PDF del presupuesto junto con el texto corto

#### Scenario: PDF de un presupuesto pasado a remito
- **WHEN** se descarga el PDF de un presupuesto en `delivered`
- **THEN** el PDF lleva el sello "ACEPTADO" y no "VENCIDO", aunque su validez haya pasado

### Requirement: Pantallas de presupuestos
El sistema SHALL exponer el módulo de presupuestos en `/presupuestos`, con entrada "Presupuestos" en el grupo *Operaciones* del sidebar (entre "POS — Venta Rápida" y "Compras") y sin gate de plan. Incluye:

- **Listado** paginado, con filtros por estado (incluido "Con remito"), búsqueda por cliente o número, fecha, validez con el indicador "Vencido" y total.
- **Alta** (`/presupuestos/nuevo`, con cliente preseleccionable por `?cliente=` y duplicado por `?duplicar=`) y **edición** (`/presupuestos/[id]/editar`), con el mismo editor de líneas de la venta:
  - buscador de productos, lector de códigos y etiquetas de balanza, unidades, descuento por línea y líneas de servicio;
  - cliente obligatorio, con alta en el lugar;
  - validez y notas;
  - el stock disponible sólo informado, sin bloquear.
- **Detalle** (`/presupuestos/[id]`): cabecera, líneas, total, notas, historial y las acciones permitidas por su estado y el rol del usuario (editar, compartir, Venta, Remito, rechazar, duplicar, eliminar). "Editar" SHALL estar disponible en todo estado salvo `accepted` y `delivered`. Un presupuesto en `delivered` SHALL mostrar el remito vigente con su número, su estado y un enlace, y, si ese remito ya se convirtió, el enlace a la venta y el estado de su comprobante.
- **Diálogo "Convertir en venta"**: sucursal, forma de pago del catálogo, cuenta bancaria cuando corresponde, la sesión de caja abierta de la sucursal cuando el pago es en efectivo (obligatoria, como en el POS: sin caja abierta, la acción se deshabilita con el motivo y un acceso a Caja) y, si es a crédito, saldo del cliente. Al completarse ofrece "Facturar" y "Ver venta".
- **Diálogo "Pasar a remito"**: resumen de las líneas, sucursal de origen obligatoria y visible en todos los planes, domicilio de entrega precargado desde el cliente, notas y el aviso de que al emitir se descuenta el stock de esa sucursal. Al completarse ofrece "Ver remito".

La ficha del cliente SHALL ofrecer "Nuevo presupuesto" con el cliente preseleccionado, visible en todas sus pestañas, y una pestaña "Presupuestos" con sus últimos presupuestos. Todas estas pantallas SHALL verse correctamente en escritorio y en móvil (375 px, sin desborde horizontal) y en tema claro y oscuro.

#### Scenario: llegar al módulo
- **WHEN** un usuario abre el sidebar
- **THEN** ve "Presupuestos" en el grupo Operaciones y lo lleva a `/presupuestos`

#### Scenario: presupuesto desde la ficha del cliente
- **WHEN** el usuario toca "Nuevo presupuesto" en la ficha de un cliente
- **THEN** se abre `/presupuestos/nuevo` con ese cliente seleccionado

#### Scenario: duplicar con precios de hoy
- **GIVEN** un presupuesto vencido con una línea a $1.000 de un producto que hoy vale $1.200
- **WHEN** el usuario elige "Duplicar"
- **THEN** se abre el alta con las mismas líneas, esa línea a $1.200 y un aviso de que el precio cambió

#### Scenario: la acción Venta de un vencido está deshabilitada
- **GIVEN** un presupuesto abierto informado como vencido
- **WHEN** el usuario abre su detalle
- **THEN** "Venta" está deshabilitada con la explicación "ampliá la validez o duplicalo"

#### Scenario: error de stock al convertir
- **WHEN** la conversión falla por stock insuficiente
- **THEN** el diálogo muestra qué producto no alcanza y el presupuesto sigue abierto

#### Scenario: efectivo sin caja abierta en el diálogo
- **GIVEN** una sucursal sin sesión de caja abierta
- **WHEN** el usuario elige una forma de pago en efectivo en el diálogo de conversión
- **THEN** "Venta" queda deshabilitada con el motivo y un acceso a Caja

#### Scenario: venta generada visible desde el presupuesto
- **GIVEN** un presupuesto convertido
- **WHEN** el usuario abre su detalle
- **THEN** ve el enlace a la venta generada y el estado de su comprobante

#### Scenario: acciones de un presupuesto abierto
- **GIVEN** un presupuesto vigente en `sent`, sólo con líneas de producto, y un usuario vendedor
- **WHEN** abre el detalle
- **THEN** ve "Venta" y "Remito" habilitadas

#### Scenario: Remito deshabilitado por una línea de servicio
- **GIVEN** un presupuesto abierto con la línea de servicio "Instalación"
- **WHEN** un vendedor abre el detalle
- **THEN** "Remito" está deshabilitada con la explicación de que el remito sólo lleva productos y que puede pasarlo directo a venta

#### Scenario: acciones de un presupuesto pasado a remito
- **GIVEN** un presupuesto en `delivered`
- **WHEN** un vendedor abre el detalle
- **THEN** ve el enlace a su remito, "Compartir" y "Duplicar", y no ve "Editar", "Venta", "Remito", "Rechazar" ni "Eliminar"

#### Scenario: la cadena completa se sigue desde el presupuesto
- **GIVEN** un presupuesto cuyo remito ya se convirtió en venta
- **WHEN** el usuario abre el detalle del presupuesto
- **THEN** ve el enlace al remito, el enlace a la venta y el estado de su comprobante

#### Scenario: error de stock al pasar a remito
- **WHEN** la emisión falla por stock insuficiente en la sucursal elegida
- **THEN** el diálogo sigue abierto, nombra el producto que no alcanza y permite elegir otra sucursal, y el presupuesto sigue abierto
