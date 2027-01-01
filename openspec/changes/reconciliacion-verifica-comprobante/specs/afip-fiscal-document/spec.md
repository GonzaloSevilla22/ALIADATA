## MODIFIED Requirements

### Requirement: Un envío a ARCA no confirmado congela el documento

El sistema SHALL acotar la llamada SOAP completa (carga del WSDL + cada operación) muy por debajo del lease de `claim_pending`. Cuando un `FECAESolicitar` SALE hacia ARCA y su resultado NO puede confirmarse (fallo de transporte después del envío, o una respuesta que no se puede interpretar), el sistema SHALL tratarlo como un caso DISTINTO de un error normal: NO SHALL reintentarlo con el backoff habitual (que pediría un número nuevo), SHALL **congelar** el documento (permanece `pending_cae`, pero `claim_pending` deja de reclamarlo) y SHALL registrar el número que se le pidió a ARCA, para que la resolución sea manual (consultar ese número en ARCA antes de decidir). Un fallo ANTES de enviar el `FECAESolicitar` (p. ej. al consultar `FECompUltimoAutorizado`, o un error de serialización que nunca llegó a salir por la red, o un rechazo de ARCA que sí respondió — como un token de autenticación vencido) NO SHALL congelar: sigue el backoff normal, reintentable.

**ADDED por `fiscal-emision-segura` (2026-09-22).** Reason: `zeep.Transport` corría sin ninguna cota de tiempo (`operation_timeout = None` y, hasta el BLOCKER del red team, también sin `timeout` para la carga del WSDL — ambos quedaban en el default de zeep, 300s, IGUAL al lease de 5 minutos de `claim_pending`). Con la sección crítica sin cota real y el candado con cota fija, el próximo tick del cron podía re-reclamar el mismo documento con el `FECAESolicitar` anterior todavía en vuelo y pedir un CAE por segunda vez — o, más sutil: un timeout de red DESPUÉS de que ARCA ya aprobó el comprobante hacía que el reintento normal pidiera `FECompUltimoAutorizado + 1` (que ya había avanzado) y emitiera una segunda factura real, sin ninguna excepción visible (el fallo caía al backoff normal).

#### Scenario: Un timeout de red después de enviar el pedido congela el documento

- **GIVEN** un documento `pending_cae` reclamado por el cron
- **WHEN** el `FECAESolicitar` sale hacia ARCA y la conexión se corta antes de recibir una respuesta
- **THEN** el documento queda `pending_cae` pero CONGELADO (no reclamable por `claim_pending`), con el número pedido a ARCA registrado para la resolución manual

#### Scenario: Un fallo antes de enviar el pedido no congela (no regresión)

- **GIVEN** un documento `pending_cae`
- **WHEN** falla la consulta a `FECompUltimoAutorizado` (antes de llegar a `FECAESolicitar`)
- **THEN** el documento sigue el backoff normal (reintento con `next_attempt_at` futuro), sin congelarse

#### Scenario: Un rechazo de autenticación que ARCA sí respondió no congela

- **GIVEN** un documento `pending_cae`
- **WHEN** `FECAESolicitar` recibe un rechazo por token de autenticación vencido (ARCA respondió, no es un fallo de transporte)
- **THEN** el documento sigue el backoff normal — congelar cada rechazo de autenticación acumularía documentos que se auto-resuelven en el próximo intento

#### Scenario: Un documento congelado no vuelve a ser reclamado automáticamente

- **GIVEN** un documento congelado por un envío no confirmado
- **WHEN** el cron corre su próximo tick
- **THEN** `claim_pending` no lo reclama (0 filas) — un documento hermano sin congelar en el mismo estado sí se reclama (1 fila)

**MODIFIED por `fiscal-riesgos-residuales` (2026-09-22).** Reason: el congelamiento de arriba se escribe DESPUÉS del intento (dentro del `except` que atrapa el fallo de transporte). Si el PROCESO MUERE (OOM, `SIGKILL`, redeploy de Render) o la base de datos está caída en el instante exacto entre que ARCA aprueba y que la respuesta se persiste (`authorize` o el propio `freeze_unconfirmed`), no hay excepción de Python que atrapar: no se escribe ni el CAE ni el congelamiento. Pasados los 5 minutos del lease, el próximo tick reclama el mismo documento, pide `FECompUltimoAutorizado + 1` (que YA avanzó) y emite una SEGUNDA factura real. Reproducido en local (base caída entre el envío y la persistencia: 2 llamadas a `request_cae`). El sistema SHALL cerrar esto moviendo la marca de "esto se va a enviar" de DESPUÉS a ANTES del envío, en su propia transacción committeada, y reemplazando el reintento ciego por una reconciliación activa contra ARCA:

- El sistema SHALL persistir `arca_requested_number` junto con una marca `cae_submit_started_at`, en una transacción propia (vía un hook `on_submit_start` que el adapter awaitea inmediatamente antes de invocar `FECAESolicitar`), ANTES de que la llamada SOAP salga. Si esa persistencia falla o rechaza (p. ej. porque ya existe una marca viva), el `FECAESolicitar` NO SHALL ejecutarse.
- `claim_pending` SHALL seguir reclamando un documento marcado (`cae_submit_started_at IS NOT NULL`) — excluirlo lo dejaría inalcanzable para siempre si el proceso murió — pero el relay SHALL tratarlo como un caso DISTINTO: en vez de invocar `FECAESolicitar` de nuevo, SHALL reconciliar primero contra ARCA consultando `FECompConsultar(PtoVta, CbteTipo, CbteNro=arca_requested_number)`.
  - Si ARCA responde que hay un comprobante autorizado con ese número, el sistema SHALL comprobar primero que es el que se envió (ver "La reconciliación compara el comprobante antes de adoptar su CAE"). Sólo si coincide SHALL adoptar su CAE/vencimiento/número y autorizar el documento. Si no coincide, o si no se puede comprobar, NO SHALL adoptarlo. En ningún caso SHALL pedir un CAE nuevo.
  - Si ARCA responde el código 602 ("no existe") **y**, como cross-check obligatorio, su último autorizado (`FECompUltimoAutorizado`) todavía NO alcanzó el número pedido, el sistema SHALL interpretar que el envío nunca llegó: limpia la marca (incrementando `attempts`, con el mismo tope que el resto del relay) y recién en un tick posterior vuelve a pedir un CAE. Un 602 SIN ese cross-check NO SHALL limpiar la marca (el código también aparece cuando el PtoVta/CbteTipo consultado no matchea, no sólo cuando el número no existe).
  - Ante cualquier otra respuesta (rechazado, timeout, transporte, respuesta ilegible, excepción) el sistema NO SHALL emitir a ciegas: deja la marca como está y reintenta la consulta en un tick posterior.
- Un documento con la marca de envío viva (`cae_submit_started_at` o `cae_submit_unconfirmed_at`) NO SHALL poder transicionar a `rejected` (estado terminal): la RPC de rechazo SHALL rechazar ese intento — el envío puede existir en ARCA y `rejected` lo taparía para siempre. Este guard SHALL vivir en la RPC (choke point), no sólo en el código que la invoca, para cubrir también un camino futuro que no la respete.

#### Scenario: El proceso muere entre el envío y la persistencia — no hay segunda factura

- **GIVEN** un documento `pending_cae` cuya marca de envío se committeó y cuyo `FECAESolicitar` fue aprobado por ARCA
- **WHEN** el proceso muere antes de persistir el resultado y, en un tick posterior, `claim_pending` reclama el mismo documento
- **THEN** el relay reconcilia contra ARCA en vez de invocar `FECAESolicitar` de nuevo, comprueba que el comprobante es el que se envió, adopta el CAE que ARCA ya había aprobado, y en total se registra una sola llamada a `request_cae`

#### Scenario: La base de datos está caída al momento de decidir — mismo resultado

- **GIVEN** el mismo documento marcado y aprobado por ARCA, pero esta vez ni `authorize` ni `freeze_unconfirmed` pudieron escribir porque la base estaba caída
- **WHEN** la base vuelve y un tick posterior reclama el documento
- **THEN** la reconciliación contra ARCA se ejecuta igual (la marca sobrevive porque se escribió ANTES, en su propia transacción) y, como el comprobante coincide con el enviado, el documento se autoriza con el CAE real, sin una segunda solicitud

#### Scenario: ARCA demuestra que el envío marcado nunca existió

- **GIVEN** un documento marcado cuyo `FECompConsultar` responde 602 y cuyo `FECompUltimoAutorizado` es menor al número pedido
- **WHEN** el relay reconcilia
- **THEN** limpia la marca (incrementando `attempts`) y un tick posterior vuelve a pedir un CAE — exactamente una vez más

#### Scenario: Un 602 sin el cross-check del último autorizado no limpia la marca

- **GIVEN** un documento marcado cuyo `FECompConsultar` responde 602, pero cuyo `FECompUltimoAutorizado` ya alcanzó o superó el número pedido
- **WHEN** el relay reconcilia
- **THEN** NO limpia la marca ni re-emite — el 602 sin ese cross-check no demuestra que el comprobante no exista

#### Scenario: Un rechazo terminal nunca tapa un envío que puede existir en ARCA

- **GIVEN** un documento con `cae_submit_started_at` o `cae_submit_unconfirmed_at` no nulos
- **WHEN** cualquier camino del relay intenta marcarlo `rejected`
- **THEN** la RPC de rechazo lo rechaza — `rejected` es terminal y el envío puede tener un CAE real esperando del otro lado

**MODIFIED por `reconciliacion-verifica-comprobante`.** Reason: la reconciliación adoptaba el CAE de cualquier comprobante autorizado en el número pedido, sin mirar si era el propio. Otro sistema que factura con el mismo CUIT, punto de venta y tipo puede haber tomado ese número, incluso después de que ARCA rechazó el envío propio de forma explícita (10016): la marca ya estaba escrita y el reintento reconciliaba.

#### Scenario: Otro sistema ganó el número y ARCA rechazó el envío propio

- **GIVEN** un documento marcado con el número N, cuyo `FECAESolicitar` ARCA rechazó con el código 10016 porque otro sistema autorizó N primero
- **WHEN** el relay lo reconcilia y ARCA informa en N un comprobante de otro importe
- **THEN** el documento NO se autoriza ni recibe ese CAE, queda congelado, y no se vuelve a llamar a `FECAESolicitar`

## ADDED Requirements

### Requirement: La reconciliación compara el comprobante antes de adoptar su CAE

El sistema SHALL comparar el comprobante que ARCA tiene en el número pedido con lo que se declaró al enviarlo antes de adoptar su CAE, y SHALL llegar a uno de tres veredictos: coincide, es otro, o sin veredicto.

- **Campos exigidos:** importe total, fecha, tipo y número de documento del receptor; en Factura A y B, además, neto, IVA y desglose por alícuota. Si uno falta o no se puede leer, NOT SHALL haber coincidencia.
- **Campos complementarios:** los demás importes, concepto, moneda, cotización, condición de IVA del receptor y tipo de emisión. Uno presente y distinto SHALL contar como diferencia; uno ausente o ilegible NOT SHALL impedir la adopción.
- **Campos de impresión:** el vencimiento del CAE y las observaciones NOT SHALL intervenir en el veredicto, y un valor ilegible en ellos NOT SHALL costar el CAE.

La comparación de importes SHALL ser exacta, sin tolerancia. El número de documento SHALL compararse como entero y el desglose, sin importar el orden. La fecha SHALL compararse con la del día en Argentina del momento en que se escribió la marca, admitiendo el día contiguo sólo si la marca se escribió en los minutos que rodean la medianoche. Una respuesta sobre otro tipo, punto de venta o número que los consultados NOT SHALL producir coincidencia ni diferencia.

El relay SHALL adoptar el CAE sólo si coincide. Sin veredicto, SHALL conservar la marca, reintentar la consulta con el backoff y el tope vigentes y, en el tope, congelar el documento dejando anotado el CAE visto. La falta de información sobre el comprobante SHALL equivaler a «sin veredicto». La comparación NOT SHALL agregar llamadas a ARCA. Los registros del servidor SHALL nombrar los campos que difieren y NOT SHALL incluir importes ni documentos. Una señal que diga que un documento se autoriza con el CAE encontrado SHALL emitirse sólo después de un veredicto de coincidencia.

**ADDED por `reconciliacion-verifica-comprobante`.** Reason: la consulta a ARCA identifica un número, no un comprobante propio. Los envíos propios vuelven exactamente como se declararon (114 coincidencias sobre 114 en homologación), así que una tolerancia sólo sumaría coincidencias falsas.

#### Scenario: Es el comprobante enviado

- **GIVEN** un documento marcado y un comprobante autorizado en ARCA con el mismo importe, fecha y receptor
- **WHEN** el relay reconcilia
- **THEN** adopta el CAE, el vencimiento, el número, la fecha y las observaciones, y el documento queda `authorized`

#### Scenario: Difiere un centavo

- **GIVEN** un comprobante en ARCA igual en todo salvo un centavo en el importe total
- **WHEN** el relay reconcilia
- **THEN** el veredicto es «es otro» y no se adopta el CAE

#### Scenario: Mismo importe, otro receptor

- **GIVEN** un documento sin cliente identificado y un comprobante en ARCA del mismo importe y día a nombre de un CUIT
- **WHEN** el relay reconcilia
- **THEN** el veredicto es «es otro» y no se adopta el CAE

#### Scenario: Mismo total, otro desglose

- **GIVEN** una Factura B y un comprobante en ARCA con el mismo total y otra alícuota
- **WHEN** el relay reconcilia
- **THEN** el veredicto es «es otro» y no se adopta el CAE

#### Scenario: Reconciliación al día siguiente

- **GIVEN** un documento marcado ayer a las 15:00 de Argentina
- **WHEN** el relay lo reconcilia hoy y ARCA informa la fecha de ayer
- **THEN** la fecha coincide

#### Scenario: Marca escrita apenas pasada la medianoche

- **GIVEN** un documento cuya marca se escribió a las 00:01 de Argentina
- **WHEN** ARCA informa la fecha del día anterior
- **THEN** la fecha coincide

#### Scenario: Falta un campo exigido

- **GIVEN** una respuesta de ARCA autorizada, sin importe total
- **WHEN** el relay reconcilia por debajo del tope de intentos
- **THEN** no adopta el CAE, conserva la marca y reprograma la consulta

#### Scenario: Se agotan los intentos sin veredicto

- **GIVEN** la misma respuesta en el último intento
- **WHEN** el relay reconcilia
- **THEN** el documento queda congelado con el CAE visto en el detalle, y no pasa a `rejected`

#### Scenario: Un dato de impresión ilegible no cuesta el CAE

- **GIVEN** un comprobante que coincide en todos los campos exigidos, con el vencimiento del CAE ilegible
- **WHEN** el relay reconcilia
- **THEN** adopta el CAE y el vencimiento queda NULL

#### Scenario: Un adaptador que no informa el comprobante

- **GIVEN** un adaptador que responde «autorizado» sin los datos del comprobante
- **WHEN** el relay reconcilia
- **THEN** no adopta el CAE

---

### Requirement: Una sola definición de lo que se declara a ARCA

El sistema SHALL derivar los datos fiscales que declara a ARCA de una única función pura, usada tanto para armar el `FECAESolicitar` como para comparar en la reconciliación. Esa función NOT SHALL depender de SOAP, de la red ni de la configuración. El pedido que se envía a ARCA NOT SHALL cambiar en ningún campo por este requirement, para ningún tipo de comprobante. El control del umbral de identificación del receptor SHALL seguir aplicándose sólo al enviar.

**ADDED por `reconciliacion-verifica-comprobante`.** Reason: dos derivaciones paralelas divergen, y cada divergencia es una diferencia falsa que congela una factura propia.

#### Scenario: La Factura C se envía igual que antes

- **GIVEN** un emisor monotributista
- **WHEN** el adaptador arma el pedido de una Factura C
- **THEN** el detalle enviado es idéntico, campo por campo, al anterior a este cambio

#### Scenario: Cambia el umbral después de enviar

- **GIVEN** un documento marcado sin receptor identificado, y un umbral que después bajó por debajo de su importe
- **WHEN** el relay lo reconcilia
- **THEN** la comparación se hace igual, sin fallar por el umbral

---

### Requirement: Un número tomado por otro comprobante congela el documento sin re-emitir

El sistema SHALL congelar el documento en el mismo intento cuando el comprobante de ARCA es otro, con un motivo propio y distinguible (`ARCA_NUMBER_TAKEN`) que diga que el número pedido lo tiene otro comprobante y qué campos difieren. NOT SHALL pedir un CAE nuevo, limpiar la marca, pasar el documento a `rejected` ni guardar el CAE, la fecha o las observaciones del otro comprobante como propios. El detalle NOT SHALL incluir importes ni documentos del otro comprobante.

**ADDED por `reconciliacion-verifica-comprobante`.** Reason: si la comparación se equivocara, re-emitir solo produciría una segunda factura real; congelar cuesta una revisión.

#### Scenario: Se congela en el primer intento

- **GIVEN** un documento marcado con cero intentos y un comprobante ajeno en ese número
- **WHEN** el relay reconcilia
- **THEN** el documento queda `pending_cae` y congelado con el motivo `ARCA_NUMBER_TAKEN`, y el cron no lo vuelve a reclamar

#### Scenario: Falla la escritura del congelamiento

- **GIVEN** el mismo caso con la base caída al congelar
- **WHEN** un tick posterior lo reclama
- **THEN** la marca sigue puesta, se consulta otra vez y se llega al mismo resultado, sin ningún envío nuevo

#### Scenario: Las observaciones ajenas no se guardan

- **GIVEN** un comprobante ajeno que ARCA autorizó con la observación 10238
- **WHEN** el relay reconcilia
- **THEN** el documento local no guarda esa observación

---

### Requirement: El rechazo explícito de un envío marcado queda registrado como prueba

El sistema SHALL registrar que ARCA rechazó de forma explícita (`Resultado = 'R'`) el envío de un documento marcado, con el número y el código, en columnas propias de `fiscal_documents` y mediante una función interna sin `EXECUTE` para `PUBLIC`, `anon` ni `authenticated`. Un `Fault`, una conexión fallida o cualquier otro resultado NOT SHALL registrarse como rechazo. El registro SHALL valer sólo para el número y la marca vigentes: una marca posterior SHALL dejarlo sin efecto.

Con un rechazo válido registrado, el relay NOT SHALL adoptar el CAE encontrado aunque el comprobante coincida en todo: SHALL congelar el documento con un motivo propio (`RECONCILE_CONTRADICTORIO`). Si el registro no se puede escribir, el reintento SHALL seguir su curso; si no se puede leer, el resultado SHALL ser «sin veredicto».

**ADDED por `reconciliacion-verifica-comprobante` (Entrega B).** Reason: un comprobante ajeno idéntico, a consumidor final y del mismo importe y día, no se distingue por su contenido. Que ARCA haya rechazado el envío propio sí lo distingue.

#### Scenario: Factura ajena idéntica después de un rechazo

- **GIVEN** un documento cuyo envío ARCA rechazó con 10016, y un comprobante de otro sistema con el mismo importe, fecha y receptor sin identificar
- **WHEN** el relay reconcilia
- **THEN** no adopta el CAE y congela el documento

#### Scenario: Un rechazo de una marca anterior no cuenta

- **GIVEN** un documento con un rechazo registrado, cuya marca se limpió y se volvió a escribir con el mismo número
- **WHEN** el relay reconcilia el envío nuevo y el comprobante coincide
- **THEN** adopta el CAE

#### Scenario: Una conexión fallida no es un rechazo

- **GIVEN** un envío marcado cuya conexión nunca se estableció
- **WHEN** el relay procesa el error
- **THEN** no se registra ningún rechazo

#### Scenario: Un usuario no puede registrar un rechazo

- **WHEN** el rol `authenticated` o `anon` intenta ejecutar la función
- **THEN** falla por falta de privilegio

---

### Requirement: Salida de un documento congelado por número ajeno

El sistema SHALL permitir devolver a la cola un documento congelado con el motivo `ARCA_NUMBER_TAKEN`, sólo mediante una función interna sin `EXECUTE` para `PUBLIC`, `anon` ni `authenticated`, invocada por un procedimiento de soporte. El procedimiento SHALL consultar de nuevo a ARCA y exigir que el veredicto siga siendo «es otro», con una diferencia en el importe total o en el receptor; si difiere sólo otro campo, SHALL exigir además un rechazo explícito registrado. Una diferencia sólo en la fecha NOT SHALL alcanzar en ningún caso. SHALL correr en modo ensayo por omisión.

La función SHALL rechazar un documento que no esté `pending_cae` y congelado por ese motivo, o cuyo número pedido no sea el esperado; NOT SHALL servir para un envío sin confirmar ni para un documento congelado con `RECONCILE_NO_VERIFICABLE` o `RECONCILE_CONTRADICTORIO`, que conservan la resolución manual. SHALL exigir un motivo escrito y dejarlo en `audit_logs`. El documento liberado SHALL volver a emitirse por el camino de siempre, con su marca previa y un número nuevo. Ningún proceso automático SHALL invocarla.

**ADDED por `reconciliacion-verifica-comprobante` (Entrega C).** Reason: un documento congelado no tenía salida, y su venta queda sin poder facturarse, editarse ni borrarse. Si el número lo tiene otro comprobante, el propio no se autorizó: ARCA no repite números.

#### Scenario: Se libera después de confirmar la diferencia

- **GIVEN** un documento congelado por `ARCA_NUMBER_TAKEN` y ARCA que sigue informando otro importe en ese número
- **WHEN** soporte aplica el procedimiento
- **THEN** la marca y el congelamiento se limpian, queda el registro en `audit_logs` y el cron lo emite con un número nuevo, una sola vez

#### Scenario: Un envío sin confirmar no se libera

- **GIVEN** un documento congelado porque su envío nunca se confirmó
- **WHEN** se invoca la función sobre él
- **THEN** se rechaza y el documento no cambia

#### Scenario: Sólo difiere la fecha

- **GIVEN** un documento congelado por `ARCA_NUMBER_TAKEN` cuyo comprobante en ARCA difiere sólo en la fecha
- **WHEN** soporte corre el procedimiento
- **THEN** no se libera, aunque haya un rechazo registrado

#### Scenario: Congelado por otro motivo

- **GIVEN** un documento congelado con `RECONCILE_NO_VERIFICABLE` o `RECONCILE_CONTRADICTORIO`
- **WHEN** se invoca la función sobre él
- **THEN** se rechaza y el documento no cambia

#### Scenario: Esta vez coincide

- **GIVEN** un documento congelado por `ARCA_NUMBER_TAKEN` cuya nueva consulta coincide con lo enviado
- **WHEN** soporte corre el procedimiento
- **THEN** no se libera y se informa la contradicción

#### Scenario: Ensayo

- **WHEN** el procedimiento corre sin la opción de aplicar
- **THEN** informa qué haría y no escribe nada

---

### Requirement: La venta explica por qué su comprobante quedó congelado

La interfaz SHALL distinguir un comprobante congelado porque su número lo tiene otro sistema de uno congelado por un envío sin confirmar. En el primer caso SHALL mostrar, junto al comprobante de la venta y sin depender de pasar el cursor, que ARCA tiene otro comprobante con ese número, que la venta no tiene factura confirmada, que no debe facturarse por otro lado y qué hacer, con un enlace a la configuración fiscal según el rol. SHALL verse igual al cargar la página y cuando el cambio llega en tiempo real. La API SHALL informar el motivo como un valor cerrado y NOT SHALL exponer el texto interno del error. Un motivo desconocido SHALL mostrarse con el texto genérico. SHALL funcionar en escritorio y móvil, en tema claro y oscuro.

**ADDED por `reconciliacion-verifica-comprobante`.** Reason: el texto genérico pide «verificar en ARCA» y no dice que otro sistema está usando el punto de venta, que es lo que el dueño puede corregir.

#### Scenario: Número usado por otro sistema

- **GIVEN** una venta cuyo comprobante está congelado por `ARCA_NUMBER_TAKEN`
- **WHEN** el dueño la mira en `/ventas` o en `/ventas/ordenes`
- **THEN** ve «Congelado — número usado por otro sistema», la explicación y un enlace a los puntos de venta

#### Scenario: Envío sin confirmar

- **GIVEN** una venta congelada por un envío sin confirmar
- **WHEN** el dueño la mira
- **THEN** ve el texto genérico de revisión manual, como antes

#### Scenario: Quien no configura

- **GIVEN** un vendedor que mira la misma venta
- **THEN** ve la explicación y la indicación de pedírselo al dueño o a un administrador

---

### Requirement: Auditoría de sólo lectura de los comprobantes autorizados

El sistema SHALL ofrecer un procedimiento que compare los comprobantes ya autorizados con lo que ARCA tiene en su número, con la misma comparación que la reconciliación y sin escribir ningún comprobante ni secuencia: lo único que puede guardarse es el ticket de acceso de ARCA en su caché, donde esté habilitada. SHALL informar también como no auditable el que no tenga el CUIT emisor congelado. SHALL usar el CUIT y el ambiente congelados en cada comprobante, y SHALL informar como no auditable el que no tenga ambiente registrado. La fecha NOT SHALL compararse con la guardada, que pudo copiarse de ARCA, sino con el lapso entre el alta y la autorización. Sus resultados publicables SHALL limitarse a conteos y nombres de campo. Correrlo contra ARCA producción SHALL requerir el visto bueno del PO en el momento.

**ADDED por `reconciliacion-verifica-comprobante`.** Reason: la base no registra si una autorización fue directa o por reconciliación, así que no se puede descartar una adopción anterior sin consultar a ARCA.

#### Scenario: Un comprobante autorizado que no coincide

- **GIVEN** un comprobante autorizado cuyo importe no es el que ARCA tiene en ese número
- **WHEN** corre la auditoría
- **THEN** se informa como diferencia, con el campo, y nada se modifica

#### Scenario: Sin ambiente registrado

- **GIVEN** un comprobante anterior al registro del ambiente
- **WHEN** corre la auditoría
- **THEN** se cuenta como no auditable y no se consulta a ningún ambiente supuesto
