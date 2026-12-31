## ADDED Requirements

### Requirement: Notificación de comprobante observado que hay que anular

El sistema SHALL crear una notificación `FiscalDocumentObserved` cuando ARCA autoriza un comprobante con una observación que obliga a anularlo (10234 o 10238), con severidad `urgent` y el destino de los avisos fiscales urgentes. SHALL generarla un proceso programado que sólo lee los comprobantes: la escritura del CAE NOT SHALL emitir el evento ni sumar disparadores, escrituras o locks. El contenido SHALL identificar el comprobante, su ambiente y los códigos, y NOT SHALL incluir nombre, CUIT ni importe. La campana SHALL mostrar un rótulo en castellano y llevar a `/ventas`. El tipo NOT SHALL incorporarse a los eventos que producen asiento contable, y los tipos existentes SHALL despacharse igual.

#### Scenario: Factura observada con la pantalla cerrada

- **GIVEN** una factura que ARCA autorizó con la observación 10238 cuando nadie la miraba
- **WHEN** corren el proceso y el relay de eventos
- **THEN** el dueño ve la notificación y al tocarla llega a `/ventas`

#### Scenario: Observación que no obliga a anular

- **GIVEN** una factura autorizada con la observación 10217
- **WHEN** corre el proceso
- **THEN** no se crea ninguna notificación

#### Scenario: Falla del proceso

- **GIVEN** el proceso de avisos fallando
- **WHEN** ARCA autoriza un comprobante observado
- **THEN** el CAE y la observación se guardan con normalidad

#### Scenario: Sin asiento

- **WHEN** el relay procesa un `FiscalDocumentObserved`
- **THEN** no se crea ningún asiento contable

---

### Requirement: Un solo aviso por comprobante observado

El sistema SHALL emitir a lo sumo un `FiscalDocumentObserved` por comprobante, sin importar cuántas veces corra el proceso ni cuántos códigos tenga la observación. SHALL garantizarlo la base, también ante dos ejecuciones simultáneas. SHALL considerar sólo las observaciones de los últimos 7 días, para no avisar de golpe sobre comprobantes viejos.

#### Scenario: El proceso corre dos veces

- **GIVEN** un comprobante ya avisado
- **WHEN** el proceso vuelve a correr, el mismo día u otro
- **THEN** no se crea otra notificación

#### Scenario: Dos códigos en un comprobante

- **GIVEN** una factura con las observaciones 10234 y 10238
- **WHEN** corre el proceso
- **THEN** se crea una sola notificación, con los dos códigos
