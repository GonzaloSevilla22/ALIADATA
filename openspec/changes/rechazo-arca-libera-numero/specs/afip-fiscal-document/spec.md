## MODIFIED Requirements

### Requirement: Obtencion del CAE en background con reintento por backoff

El sistema SHALL obtener el CAE de los comprobantes `pending_cae` mediante un proceso de background idempotente que, por cada comprobante: llama `request_cae` via el adapter; al exito actualiza `status = 'authorized'`, `cae`, `cae_due_date`; al rechazo definitivo de ARCA, con la ausencia del número verificada, actualiza `status = 'rejected'` y guarda el motivo en el mismo tick (ver "Un rechazo definitivo de ARCA termina el comprobante y libera el número"); ante error transitorio incrementa `attempts` y reprograma `next_attempt_at` con backoff; ante un número retenido por otro comprobante reprograma sin incrementar `attempts`. El proceso SHALL ser idempotente: reprocesar un comprobante ya `authorized` no SHALL alterarlo.

#### Scenario: Comprobante autorizado al obtener el CAE

- **GIVEN** un comprobante en `pending_cae` y el adapter devuelve un CAE valido
- **WHEN** el proceso de background lo procesa
- **THEN** `status` pasa a `'authorized'`, se persisten `cae` y `cae_due_date`

#### Scenario: Reintento con backoff ante error transitorio de AFIP

- **GIVEN** un comprobante en `pending_cae` y el adapter falla con un error transitorio
- **WHEN** el proceso lo procesa
- **THEN** `attempts` se incrementa, `next_attempt_at` se reprograma a futuro con backoff y `status` sigue en `'pending_cae'`

#### Scenario: Rechazo definitivo de AFIP

- **GIVEN** un comprobante en `pending_cae` y el adapter devuelve un rechazo definitivo
- **AND** ARCA confirma que el número pedido no existe
- **WHEN** el proceso lo procesa
- **THEN** `status` pasa a `'rejected'` y `last_error` guarda el detalle, sin esperar a agotar los intentos

#### Scenario: Reprocesar un comprobante autorizado es idempotente

- **GIVEN** un comprobante ya `authorized` con CAE
- **WHEN** el proceso de background vuelve a recorrerlo
- **THEN** no lo modifica (no pide un nuevo CAE ni cambia el estado)

#### Scenario: Un comprobante sin marca que agota los intentos se rechaza

- **GIVEN** un comprobante que falla siempre antes de enviarse, en su último intento
- **WHEN** el proceso lo procesa
- **THEN** `status` pasa a `'rejected'` con el detalle del último error

## ADDED Requirements

### Requirement: Un rechazo definitivo de ARCA termina el comprobante y libera el número

El sistema SHALL pasar a `rejected`, en el mismo tick, un comprobante cuyo `FECAESolicitar` ARCA rechazó de forma definitiva, siempre que además se demuestre que el número pedido no existe en ARCA. Un rechazo es definitivo cuando el detalle trae `Resultado` exactamente `'R'`, hay al menos un código legible y ninguno está en la lista de reintentables. La lista SHALL contener el 10016 (el número o la fecha no es el que sigue). El sistema SHALL mirar todos los códigos informados, no sólo el primero.

La ausencia SHALL demostrarse con `FECompConsultar` = 602 **y** `FECompUltimoAutorizado` menor al número pedido. Sin esa prueba el comprobante NO SHALL cerrarse: conserva la marca y sigue la reconciliación.

El cierre SHALL ocurrir en una única escritura, mediante una función interna que limpia la marca, guarda los códigos y mensajes de ARCA y registra la transición con su motivo. Esa función SHALL repetir el control en la base: NO SHALL cerrar un comprobante sin marca, congelado, marcado con otro número, o cuyo último autorizado informado falte o no sea menor al pedido. NO SHALL tener `EXECUTE` para `PUBLIC`, `anon` ni `authenticated`.

Ésta es la única excepción a la regla de que un comprobante con marca de envío no pasa a `rejected` (ver "Un envío a ARCA no confirmado congela el documento"). La función de rechazo sin prueba de ausencia SHALL seguir negándose sobre un comprobante marcado.

#### Scenario: CUIT inexistente en una Factura B o C

- **GIVEN** un comprobante `pending_cae` cuyo envío ARCA rechaza con 10015
- **WHEN** ARCA informa 602 para el número pedido y un último autorizado menor
- **THEN** el comprobante queda `rejected` en ese tick, sin marca, con el código y el mensaje guardados, y hubo un solo `FECAESolicitar`

#### Scenario: El siguiente comprobante toma el número

- **GIVEN** un comprobante que acaba de cerrarse por rechazo y otro pendiente del mismo punto de venta y tipo
- **WHEN** el relay procesa el segundo
- **THEN** lo marca con ese número y lo envía con normalidad

#### Scenario: La verificación no demuestra la ausencia

- **GIVEN** un rechazo definitivo
- **WHEN** la consulta posterior falla, se contradice, no se hace por falta de tiempo o encuentra un comprobante en ese número
- **THEN** el comprobante sigue `pending_cae` con su marca, no adopta ningún CAE en ese tick y no se vuelve a enviar sin reconciliar

#### Scenario: Un 10016 no es definitivo

- **GIVEN** un rechazo que incluye el 10016, en cualquier posición
- **WHEN** el relay lo procesa por debajo del tope de intentos
- **THEN** conserva la marca y reconcilia en un tick posterior

#### Scenario: Un fallo sin respuesta de rechazo no cierra

- **GIVEN** un envío que termina en un `Fault`, en una conexión que no se abrió o en un `Resultado` distinto de `'R'`
- **WHEN** el relay lo procesa por debajo del tope
- **THEN** el comprobante no pasa a `rejected`

#### Scenario: Un envío no confirmado sigue congelándose

- **GIVEN** un envío que salió y cuya respuesta no llegó o no se pudo interpretar
- **WHEN** el relay lo procesa
- **THEN** el comprobante se congela y la función de cierre se niega sobre él

#### Scenario: La base rechaza un cierre sin prueba

- **WHEN** se llama a la función con otro número, sin último autorizado, con uno mayor o igual al pedido, o sobre un comprobante sin marca
- **THEN** falla y el comprobante no cambia

#### Scenario: La venta vuelve a ser editable y facturable

- **GIVEN** una venta cuyo comprobante se cerró por rechazo
- **WHEN** el usuario la edita o vuelve a facturarla
- **THEN** la operación se completa, y facturar crea un comprobante nuevo

#### Scenario: Un usuario no puede cerrar un comprobante

- **WHEN** el rol `authenticated` o `anon` intenta ejecutar la función
- **THEN** falla por falta de privilegio

### Requirement: Esperar el número de otro comprobante no gasta intentos

El sistema SHALL reprogramar, sin incrementar `attempts` ni rechazar, un comprobante que no puede marcar su envío porque otro del mismo punto de venta y tipo retiene ese número. El envío NO SHALL salir. La espera SHALL reconocerse por la restricción única de las marcas vivas y por ninguna otra falla de la base. El próximo intento SHALL calcularse a partir del próximo intento de quien retiene el número, entre 1 y 60 minutos.

#### Scenario: El vecino espera y se autoriza

- **GIVEN** un comprobante que retiene el número N y otro sano que también obtiene N como próximo número
- **WHEN** el segundo choca más veces que el tope de intentos y después el primero libera N
- **THEN** el segundo nunca pasa a `rejected`, conserva su `attempts` y se envía con N

#### Scenario: Otro error al marcar sigue siendo un fallo

- **GIVEN** un comprobante cuya marca falla por cualquier otra causa
- **WHEN** el relay lo procesa
- **THEN** `attempts` se incrementa con el backoff habitual y el envío no sale

#### Scenario: Quien retenía el número se congela

- **GIVEN** un comprobante en espera y otro que retenía el número y quedó congelado
- **WHEN** el relay vuelve a procesar el que esperaba
- **THEN** puede marcar y enviar

### Requirement: Ningún comprobante queda pendiente sin que nadie lo procese

El sistema SHALL cerrar como `rejected` un comprobante marcado que alcanza el tope de intentos con la ausencia de su número demostrada, en lugar de limpiar la marca y dejarlo `pending_cae` fuera del alcance de `claim_pending`. Si la ausencia no se demostró, SHALL congelarlo.

#### Scenario: La reconciliación demuestra la ausencia en el último intento

- **GIVEN** un comprobante marcado a un intento del tope
- **WHEN** la reconciliación demuestra que su número no existe
- **THEN** queda `rejected` y no `pending_cae` con los intentos agotados

#### Scenario: Por debajo del tope se vuelve a emitir

- **GIVEN** un comprobante marcado sin rechazo de ARCA, con intentos disponibles
- **WHEN** la reconciliación demuestra que su número no existe
- **THEN** se limpia la marca y un tick posterior vuelve a pedir el CAE

#### Scenario: Tope sin prueba

- **GIVEN** un comprobante marcado en su último intento
- **WHEN** no se puede demostrar qué pasó con su número
- **THEN** se congela

### Requirement: La venta muestra por qué se rechazó la factura

El sistema SHALL mostrar, en cada comprobante `rejected`, el motivo en lenguaje claro y que no se emitió ninguna factura, en `/ventas`, `/ventas/ordenes`, la venta generada de un presupuesto o remito y `/admin/pagos`. Cuando el motivo es el CUIT del cliente SHALL ofrecer corregirlo desde ahí. Un código sin texto propio SHALL mostrarse con su número y el mensaje de ARCA. Un rechazo sin códigos guardados SHALL mostrar un texto genérico. El detalle técnico interno NO SHALL salir en la API.

`/ventas` y `/ventas/ordenes` SHALL ofrecer volver a facturar a quien puede emitir.

#### Scenario: Rechazo por CUIT inexistente

- **GIVEN** una venta cuya factura ARCA rechazó con 10015
- **WHEN** el usuario la mira en `/ventas`
- **THEN** lee que el CUIT del cliente no está en los registros de ARCA y que no se emitió nada, puede corregirlo ahí mismo y volver a facturar

#### Scenario: El rechazo llega con la pantalla abierta

- **GIVEN** un comprobante «En trámite» a la vista
- **WHEN** el relay lo cierra por rechazo
- **THEN** el estado y el motivo aparecen sin recargar

#### Scenario: Rechazo sin códigos

- **GIVEN** un comprobante `rejected` anterior a este change o cerrado al agotar los intentos
- **WHEN** el usuario lo mira
- **THEN** lee que no se pudo autorizar después de varios intentos y que puede volver a facturar

#### Scenario: Volver a facturar desde las órdenes

- **GIVEN** una orden confirmada cuyo comprobante quedó `rejected` o `voided`
- **WHEN** alguien con permiso para facturar abre `/ventas/ordenes`
- **THEN** ve «Volver a facturar», y quien no tiene permiso no lo ve
