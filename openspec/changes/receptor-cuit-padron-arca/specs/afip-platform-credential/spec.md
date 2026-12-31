## ADDED Requirements

### Requirement: Ticket de acceso de la plataforma por servicio y ambiente

El sistema SHALL guardar el ticket de acceso del padrón por servicio y ambiente, y reutilizarlo hasta 30 minutos antes de su vencimiento. Un ticket de un servicio NOT SHALL usarse para otro. Ningún rol de aplicación SHALL poder leer ni escribir los tickets, y su contenido NOT SHALL aparecer en logs, errores ni respuestas. Si otro proceso ya obtuvo un ticket y ARCA rechaza el pedido por ese motivo, el sistema SHALL releer el guardado una vez. Una falla al obtener o guardar el ticket del padrón NOT SHALL afectar la emisión. El envío de comprobantes SHALL seguir obteniendo su ticket como antes de este cambio.

#### Scenario: Segunda consulta con ticket vigente

- **GIVEN** un ticket del padrón vigente
- **WHEN** se verifica otro CUIT en el mismo ambiente
- **THEN** no se pide un ticket nuevo

#### Scenario: Dos servicios

- **GIVEN** un ticket guardado del padrón
- **WHEN** el relay envía un comprobante
- **THEN** no usa ese ticket

#### Scenario: Dos pedidos simultáneos

- **GIVEN** dos procesos sin ticket guardado
- **WHEN** los dos lo piden y ARCA rechaza al segundo
- **THEN** el segundo usa el que guardó el primero, o termina en «no disponible» sin reintentar

#### Scenario: Lectura por un usuario

- **WHEN** un usuario con sesión consulta la tabla de tickets
- **THEN** la base lo rechaza
