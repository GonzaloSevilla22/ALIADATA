## MODIFIED Requirements

### Requirement: Congelamiento de snapshots en la transacción de escritura

Toda ruta de creación de línea confirmada SHALL congelar `name_snapshot`, `sku_snapshot` y `unit_cost_snapshot` desde el maestro `products` **en la misma transacción** que inserta la línea, leyendo `products.name`, `products.sku` y `products.cost`. El congelamiento MUST ocurrir en el mismo `INSERT` (o `INSERT ... SELECT` del maestro) que crea la línea, sin una escritura posterior. Cuando la línea no referencia un producto del maestro (`product_id IS NULL`, p. ej. una línea de servicio), `name_snapshot` MUST proveerse desde el payload de la operación y `sku_snapshot`/`unit_cost_snapshot`/`iva_rate_snapshot` MAY quedar en NULL.

La alícuota de IVA NOT SHALL congelarse en la línea al crearla: `iva_rate_snapshot` queda en NULL. Se resuelve al emitir el comprobante y se congela en él (`afip-fiscal-document`, "Desglose de IVA congelado en el comprobante"), para que valga la alícuota vigente al facturar sin modificar líneas de un documento confirmado. Esta regla prevalece sobre las menciones a `iva_rate_snapshot` de `sale-line-items`, `sales-order` y `quote`.

#### Scenario: Una venta nueva congela el costo del maestro al crearse

- **GIVEN** un producto con `products.cost = 600` y `products.name = 'Yerba 1kg'`
- **WHEN** se crea una venta de ese producto por la ruta de escritura vigente
- **THEN** la fila en `sale_items` queda con `unit_cost_snapshot = 600` y `name_snapshot = 'Yerba 1kg'`, escritos en la misma transacción del header

#### Scenario: Remarcar el maestro luego de la venta no altera el snapshot

- **GIVEN** una venta cuya línea congeló `unit_cost_snapshot = 600`
- **WHEN** posteriormente el costo del producto sube a `products.cost = 900`
- **THEN** la línea de la venta original conserva `unit_cost_snapshot = 600` sin cambios

#### Scenario: Línea de servicio sin producto del maestro

- **WHEN** se crea una línea con `product_id IS NULL` y un nombre en el payload
- **THEN** la línea queda con `name_snapshot` igual al nombre del payload y `sku_snapshot`/`unit_cost_snapshot`/`iva_rate_snapshot` en NULL, sin error

#### Scenario: Emitir no modifica las líneas de la venta

- **GIVEN** una orden confirmada de una cuenta RI con un producto al 10,5 %
- **WHEN** se emite su comprobante
- **THEN** el desglose del comprobante registra 10,5 % y ninguna línea de la orden ni de la venta cambia
