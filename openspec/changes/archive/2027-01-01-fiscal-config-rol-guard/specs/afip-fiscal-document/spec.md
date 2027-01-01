## ADDED Requirements

### Requirement: Quién puede emitir un comprobante de venta

El sistema SHALL permitir la emisión de un comprobante fiscal de venta sólo a un usuario con un rol activo de dueño, administrador, vendedor o cajero en la cuenta (capacidad `CAN_INVOICE`). El control SHALL vivir en `rpc_emit_pending_cae`, de modo que alcance a la facturación de una venta, a la emisión sin venta, al POS y a la llamada directa por PostgREST, y SHALL repetirse en el backend para responder 403 con `code = insufficient_role` antes de tocar la base. Un rol de carga sin esa capacidad (depósito, compras, contable) SHALL ser rechazado con `P0403 insufficient_role` sin reservar número; un observador, con `P0401`. La emisión de comprobantes de pago de suscripción de la plataforma NOT SHALL quedar alcanzada por este requirement. El conjunto de roles SHALL declararse una vez en la base, una en el backend y una en la interfaz, y un test SHALL fallar si divergen.

**ADDED por `fiscal-config-rol-guard`.** Reason: ningún requirement decía quién puede emitir. `rpc_emit_pending_cae` comentaba «solo owner/admin puede emitir» y validaba con `is_account_writer`, que desde `v3-rbac-multirole` es verdadera para siete de los ocho roles: depósito, compras y contable, que no pueden registrar una venta por el formulario, podían convertirla en una factura.

#### Scenario: Un cajero factura una venta

- **GIVEN** un miembro cuyo único rol activo es cajero y una orden confirmada sin comprobante
- **WHEN** invoca `POST /sales-orders/{id}/emit-invoice`
- **THEN** el comprobante se crea en `pending_cae` con su número reservado

#### Scenario: Un usuario de depósito no puede facturar

- **GIVEN** un miembro cuyo único rol activo es depósito y una orden confirmada sin comprobante
- **WHEN** invoca `POST /sales-orders/{id}/emit-invoice`
- **THEN** la API responde 403 con `code = insufficient_role`, no se crea ningún comprobante y la secuencia de numeración no avanza

#### Scenario: La llamada directa también se rechaza

- **GIVEN** un miembro cuyo único rol activo es contable
- **WHEN** invoca `rpc_emit_pending_cae` o `rpc_emit_sale_invoice` por PostgREST
- **THEN** la base rechaza la llamada con `P0403` y no reserva ningún número

#### Scenario: El observador no emite

- **GIVEN** un miembro cuyo único rol activo es observador
- **WHEN** intenta emitir un comprobante por cualquier camino
- **THEN** la operación es rechazada con `P0401`

#### Scenario: El POS con comprobante respeta la misma regla

- **GIVEN** un miembro cuyo único rol activo es compras
- **WHEN** confirma una orden del POS pidiendo un comprobante
- **THEN** la confirmación se rechaza completa: no queda la venta ni el comprobante

#### Scenario: La vista previa y la promoción no se ofrecen a quien no emite

- **GIVEN** un miembro cuyo único rol activo es depósito
- **WHEN** invoca `GET /sales-orders/{id}/invoice-preview` o `POST /sales/{id}/promote-to-order`
- **THEN** la API responde 403 con `code = insufficient_role`

#### Scenario: La interfaz ofrece «Facturar» sólo a quien puede emitir

- **GIVEN** un vendedor y un usuario de depósito mirando la misma venta sin facturar
- **WHEN** cada uno abre `/ventas`
- **THEN** el vendedor ve la acción «Facturar» y el usuario de depósito no

#### Scenario: La facturación de suscripciones no cambia

- **GIVEN** el administrador de la plataforma
- **WHEN** emite el comprobante de un pago de suscripción
- **THEN** la emisión sigue las reglas que ya tenía, sin pasar por esta capacidad

---

### Requirement: La reserva de número de comprobante es interna

El sistema NOT SHALL permitir que los roles `anon` y `authenticated` ejecuten `rpc_next_document_number`. La reserva de número SHALL ocurrir únicamente dentro de las funciones de emisión, que la invocan con sus propios privilegios.

**ADDED por `fiscal-config-rol-guard`.** Reason: la función tenía `EXECUTE` para `authenticated` y su único control era `is_account_writer`, así que cualquier rol de carga podía adelantar la secuencia local de un punto de venta sin emitir nada.

#### Scenario: Un rol de carga no puede reservar un número suelto

- **GIVEN** un miembro autenticado con cualquier rol de la cuenta
- **WHEN** invoca `rpc_next_document_number` por PostgREST
- **THEN** la llamada es rechazada por falta de privilegio y la secuencia del punto de venta no cambia

#### Scenario: La emisión sigue reservando su número

- **GIVEN** un vendedor y una orden confirmada sin comprobante
- **WHEN** factura la venta
- **THEN** el comprobante toma el siguiente número de la secuencia del punto de venta
