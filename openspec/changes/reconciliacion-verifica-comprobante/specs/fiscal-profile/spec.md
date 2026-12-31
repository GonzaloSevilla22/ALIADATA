## ADDED Requirements

### Requirement: Aviso de punto de venta de uso exclusivo

La configuración fiscal SHALL avisar, junto a la lista de puntos de venta y a todo rol que la vea, que un punto de venta cargado en la app debe usarse sólo desde la app, qué pasa si otro sistema factura con el mismo número y qué hacer si todavía se usa otro sistema: crear en ARCA un punto de venta nuevo. El aviso SHALL ser permanente e informativo: NOT SHALL impedir el alta ni la emisión, ni pedir una confirmación. SHALL verse en `/configuracion` (pestaña AFIP) y en `/configuracion/fiscal`, en escritorio y móvil, en tema claro y oscuro.

**ADDED por `reconciliacion-verifica-comprobante`.** Reason: ARCA permite que varios sistemas usen un mismo punto de venta de web services. La app impide que lo compartan dos de sus cuentas, pero no puede ver a otro sistema.

#### Scenario: El dueño abre los puntos de venta

- **WHEN** el dueño abre la sección de puntos de venta, con o sin puntos cargados
- **THEN** ve el aviso de uso exclusivo y la recomendación de crear uno nuevo en ARCA si usa otro sistema

#### Scenario: Un rol en sólo lectura

- **GIVEN** un vendedor que ve la configuración fiscal en sólo lectura
- **WHEN** abre la misma sección
- **THEN** ve el mismo aviso

#### Scenario: El aviso no bloquea

- **WHEN** el dueño registra un punto de venta nuevo
- **THEN** el alta se completa sin ninguna confirmación adicional
