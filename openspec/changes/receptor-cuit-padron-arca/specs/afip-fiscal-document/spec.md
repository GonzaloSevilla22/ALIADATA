## ADDED Requirements

### Requirement: Un CUIT observado como inexistente frena nuevas facturas a ese CUIT

El sistema SHALL rechazar con `client_cuit_observed` toda Factura A, B o C con DocTipo 80 cuyo número de receptor sea un CUIT que ARCA observó como inexistente (10238) en un comprobante con CAE de la misma cuenta y del mismo ambiente, antes de reservar número. El control SHALL estar en el plan de facturación y también en `rpc_emit_pending_cae`, sin que uno dependa del otro. SHALL derivarse de los comprobantes guardados: el camino que guarda el CAE NOT SHALL sumar escrituras ni locks. La comparación SHALL ignorar guiones y separadores. Cambiar el CUIT del cliente SHALL levantar el freno. NOT SHALL alcanzar a las notas de crédito, a los receptores sin DocTipo 80 ni a otras cuentas.

#### Scenario: Segunda factura al mismo CUIT

- **GIVEN** una cuenta con una Factura A autorizada con la observación 10238 a un CUIT
- **WHEN** intenta emitir otra factura a ese CUIT, desde la app o llamando a la RPC
- **THEN** se rechaza con `client_cuit_observed`, sin comprobante nuevo y sin avance de la secuencia

#### Scenario: Corregir el CUIT levanta el freno

- **GIVEN** la misma cuenta y el mismo cliente
- **WHEN** se corrige el CUIT del cliente y se vuelve a facturar
- **THEN** la factura se emite

#### Scenario: Dos fichas con el mismo CUIT

- **GIVEN** dos clientes de la cuenta con el mismo CUIT observado, uno cargado con guiones y otro sin ellos
- **WHEN** se intenta facturar a cualquiera de los dos
- **THEN** los dos quedan frenados

#### Scenario: Factura C frenada

- **GIVEN** un emisor monotributista con una Factura C autorizada con 10238 a un cliente Responsable Inscripto
- **WHEN** vuelve a facturarle
- **THEN** se rechaza con `client_cuit_observed`

#### Scenario: Factura C sin observación

- **GIVEN** un emisor monotributista sin observaciones 10238
- **WHEN** emite una Factura C
- **THEN** la fila creada es idéntica, campo por campo, a la de antes de este cambio

#### Scenario: Otro ambiente

- **GIVEN** una observación 10238 de un comprobante de homologación
- **WHEN** la cuenta emite en producción al mismo CUIT
- **THEN** esa observación no la frena

#### Scenario: Otra cuenta

- **GIVEN** un CUIT observado en la cuenta X
- **WHEN** la cuenta Y le factura al mismo CUIT
- **THEN** no hay freno y ninguna respuesta revela la observación de la cuenta X

---

### Requirement: El dueño o un administrador puede confirmar que el CUIT es correcto

El sistema SHALL permitir que el dueño o un administrador de la cuenta levante el freno por CUIT declarando que es correcto, mediante una función que toma el CUIT de la ficha del cliente y el ambiente del perfil fiscal, y que registra quién confirmó y la hora del servidor. NOT SHALL aceptar el CUIT, el ambiente ni la fecha como parámetros. SHALL rechazar a cualquier otro rol y SHALL rechazar la confirmación si no hay un freno activo. Una observación 10238 posterior SHALL volver a frenar. Una verificación en el padrón con resultado «existe», posterior a la observación, SHALL levantar el freno sin confirmación.

#### Scenario: El dueño confirma

- **GIVEN** un cliente con el freno activo
- **WHEN** el dueño confirma que el CUIT es correcto
- **THEN** puede emitirle, y queda guardado quién confirmó y cuándo

#### Scenario: Un vendedor intenta confirmar

- **GIVEN** el mismo freno
- **WHEN** un vendedor o un cajero llama a la confirmación, por la app o directo a la base
- **THEN** se rechaza por falta de permiso y el freno sigue

#### Scenario: Confirmar por adelantado

- **GIVEN** un cliente sin freno activo
- **WHEN** el dueño llama a la confirmación
- **THEN** se rechaza y no se guarda nada

#### Scenario: ARCA lo observa otra vez

- **GIVEN** un CUIT confirmado
- **WHEN** ARCA autoriza una factura nueva a ese CUIT con la observación 10238
- **THEN** el freno vuelve a estar activo

---

### Requirement: Un CUIT inexistente en el padrón frena la emisión sólo con dato explícito

El sistema SHALL rechazar con `client_cuit_not_in_padron` una factura con DocTipo 80 cuando el dato guardado del padrón, para esa cuenta, CUIT y ambiente, es «no existe», tiene hasta 7 días y nadie confirmó el CUIT, siempre que ese freno esté encendido para el ambiente. La emisión SHALL leer sólo datos guardados: NOT SHALL hacer llamadas de red ni esperar una verificación. La falta de dato, un dato vencido, una respuesta ambigua, un contribuyente inactivo o una condición de IVA distinta NOT SHALL frenar la emisión.

#### Scenario: No existe

- **GIVEN** un «no existe» guardado hoy y el freno encendido
- **WHEN** se intenta facturar a ese CUIT
- **THEN** se rechaza con `client_cuit_not_in_padron`, sin reservar número

#### Scenario: Padrón caído

- **GIVEN** un cliente sin dato del padrón y el servicio de ARCA sin responder
- **WHEN** se emite la factura
- **THEN** se emite, sin demora adicional

#### Scenario: Dato viejo

- **GIVEN** un «no existe» de hace más de 7 días
- **WHEN** se emite la factura
- **THEN** no se frena por el padrón

#### Scenario: Interruptor apagado

- **GIVEN** un «no existe» guardado hoy
- **WHEN** se apaga el freno del ambiente y se emite
- **THEN** la factura sale, sin necesidad de un despliegue
