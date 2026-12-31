## ADDED Requirements

### Requirement: La vista previa muestra el freno por CUIT con sus salidas

La vista previa SHALL mostrar `client_cuit_observed` y `client_cuit_not_in_padron` como bloqueos, con una acción para corregir el CUIT del cliente sin salir de la venta. A dueño y administrador SHALL ofrecerles además confirmar que el CUIT es correcto, con un segundo paso que explica la consecuencia. A los demás roles SHALL indicarles que lo pidan al dueño o a un administrador. Al corregir o confirmar, la vista previa SHALL recalcularse. En una Factura C, que no tiene vista previa, el rechazo SHALL abrir un diálogo con el mismo texto y las mismas acciones. SHALL funcionar en desktop y mobile, en tema claro y oscuro.

#### Scenario: Corregir desde la vista previa

- **GIVEN** una vista previa bloqueada con `client_cuit_observed`
- **WHEN** el usuario corrige el CUIT y guarda
- **THEN** la vista previa se recalcula y permite emitir

#### Scenario: El dueño confirma desde la vista previa

- **GIVEN** la misma vista previa
- **WHEN** el dueño elige «El CUIT es correcto» y acepta la advertencia
- **THEN** el bloqueo desaparece y puede emitir

#### Scenario: Un vendedor ve el freno

- **WHEN** un vendedor abre la misma vista previa
- **THEN** puede corregir el CUIT, no ve la confirmación y lee a quién pedírsela

#### Scenario: Factura C frenada

- **GIVEN** un emisor monotributista en `/ventas`
- **WHEN** «Facturar» se rechaza por el CUIT del cliente
- **THEN** se abre un diálogo con el motivo y las acciones, y permanece hasta que el usuario lo cierra

---

### Requirement: La vista previa espera poco al padrón y nunca depende de él

Cuando el dato del padrón falta o venció y la consulta está encendida, la vista previa SHALL mostrar la factura de inmediato, pedir la verificación y deshabilitar la emisión 6 segundos como máximo, con un indicador. Si no hay respuesta definitiva, SHALL habilitar la emisión y avisar que el CUIT no se pudo verificar. Un contribuyente inactivo y una condición de IVA distinta de la cargada SHALL mostrarse como avisos con acceso a corregir el cliente.

#### Scenario: Respuesta a tiempo

- **GIVEN** un cliente sin dato del padrón
- **WHEN** se abre la vista previa y ARCA responde «existe» en un segundo
- **THEN** la emisión se habilita sin avisos sobre el CUIT

#### Scenario: Sin respuesta

- **GIVEN** el padrón sin responder
- **WHEN** pasan 6 segundos
- **THEN** la emisión se habilita con el aviso «No pudimos verificar el CUIT en ARCA. Podés emitir igual»

#### Scenario: Condición de IVA distinta

- **GIVEN** un cliente cargado como Responsable Inscripto que figura como monotributista en ARCA
- **WHEN** se abre la vista previa
- **THEN** aparece un aviso con acceso a corregirlo, y la letra sigue siendo la que corresponde al dato cargado
