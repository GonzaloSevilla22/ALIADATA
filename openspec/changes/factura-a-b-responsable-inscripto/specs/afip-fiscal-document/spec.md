## MODIFIED Requirements

### Requirement: Resolucion del tipo de comprobante (A/B/C) como funcion pura

El sistema SHALL determinar el tipo de comprobante mediante un Domain Service puro `resolve_invoice_type(emisor_iva_condition, receptor_iva_condition) -> DocumentType`, sin I/O: emisor RI + receptor RI o monotributista → comprobante A; emisor RI + receptor consumidor final, exento o sin condición → comprobante B; emisor monotributista o exento → comprobante C. La base de datos SHALL aplicar la misma regla, y un test SHALL comparar las dos implementaciones para todas las combinaciones.

Un tipo de comprobante sin código de ARCA conocido SHALL fallar antes de enviar la solicitud. El sistema NOT SHALL sustituirlo por otro tipo.

#### Scenario: RI a RI emite factura A

- **WHEN** emisor `'responsable_inscripto'` factura a receptor `'responsable_inscripto'`
- **THEN** el resolvedor devuelve tipo A

#### Scenario: RI a monotributista emite factura A

- **WHEN** emisor `'responsable_inscripto'` factura a receptor `'monotributista'`
- **THEN** el resolvedor devuelve tipo A (en clase B, ARCA rechaza con 10243)

#### Scenario: RI a consumidor final emite factura B

- **WHEN** emisor `'responsable_inscripto'` factura a receptor `'consumidor_final'`
- **THEN** el resolvedor devuelve tipo B

#### Scenario: RI a exento o sin condición emite factura B

- **WHEN** emisor `'responsable_inscripto'` factura a receptor `'exento'` o sin condición
- **THEN** el resolvedor devuelve tipo B

#### Scenario: Monotributista emite factura C

- **WHEN** emisor `'monotributista'` factura a cualquier receptor
- **THEN** el resolvedor devuelve tipo C

#### Scenario: Un tipo desconocido no se envía

- **GIVEN** un `CAERequest` con un tipo que no está en el catálogo
- **WHEN** el `WSFEAdapter` arma la solicitud
- **THEN** falla sin llamar a `FECAESolicitar`

---

### Requirement: Array Iva real para Factura A/B desde el desglose persistido

Para comprobantes con IVA discriminado (tipo A/B), el `WSFEAdapter` SHALL construir el array `Iva` (`AlicIva {Id, BaseImp, Importe}`) con una entrada por alícuota, desde el desglose persistido en el comprobante. Un comprobante con una sola alícuota y sin desglose por alícuota SHALL armarse desde `neto`, `iva_amount` e `iva_alicuota_id`. El adapter SHALL verificar antes de enviar que ningún `Id` se repite, que la suma de `BaseImp` es `ImpNeto`, que la suma de `Importe` es `ImpIVA` y que `ImpNeto + ImpIVA = ImpTotal`, con aritmética decimal exacta; si algo no cierra SHALL fallar sin enviar. El adapter NOT SHALL asumir `ImpIVA = 0` ni una alícuota por defecto cuando falta el desglose. Para comprobante tipo C se mantiene la omisión del array `Iva` (`ImpIVA = 0`, `ImpNeto = ImpTotal`), sin cambios.

#### Scenario: Factura B con IVA discriminado desde el desglose

- **GIVEN** un comprobante tipo B con `neto`, `iva_amount` (21%) e `iva_alicuota_id = 5` persistidos
- **WHEN** el `WSFEAdapter` arma el `FECAEDetRequest`
- **THEN** incluye el array `Iva` con `AlicIva {Id: 5, BaseImp: neto, Importe: iva_amount}` y `ImpNeto + ImpIVA = ImpTotal`

#### Scenario: Factura A/B sin desglose no se emite con IVA en cero silenciosamente

- **GIVEN** un comprobante tipo A/B sin desglose de IVA disponible
- **WHEN** el sistema intenta solicitar el CAE
- **THEN** el comprobante NO se emite con `ImpIVA = 0` de forma silenciosa: el desglose es requerido para tipo A/B (falla explícita o se completa antes de emitir)

#### Scenario: Factura C mantiene la omisión del array Iva

- **GIVEN** un comprobante tipo C (emisor monotributista)
- **WHEN** el `WSFEAdapter` arma el `FECAEDetRequest`
- **THEN** NO incluye el array `Iva`, con `ImpIVA = 0` e `ImpNeto = ImpTotal` (sin cambios)

#### Scenario: Comprobante con dos alícuotas

- **GIVEN** un comprobante de total 1.333,32 con bases 826,44 al 21 % (IVA 173,55) y 301,66 al 10,5 % (IVA 31,67)
- **WHEN** el `WSFEAdapter` arma el `FECAEDetRequest`
- **THEN** el array `Iva` tiene las entradas `Id 5` y `Id 4` con esos importes, `ImpNeto = 1128,10`, `ImpIVA = 205,22` e `ImpTotal = 1333,32`

#### Scenario: Un desglose que no cierra no se envía

- **GIVEN** un comprobante A o B cuyo desglose suma un centavo menos que el total
- **WHEN** el adapter arma la solicitud
- **THEN** falla sin llamar a `FECAESolicitar`

## ADDED Requirements

### Requirement: Cálculo del IVA contenido en el precio final

Para un emisor RI, el sistema SHALL tratar los importes de la venta como finales con IVA incluido, y el total del comprobante SHALL ser igual al total de la venta. SHALL agrupar los subtotales por alícuota, calcular el IVA de cada grupo como `redondear(total_grupo × alícuota ÷ (100 + alícuota), 2)` y obtener el neto por diferencia, de modo que neto más IVA dé el total exacto. SHALL bloquear la emisión cuando la suma de líneas no coincide con el total de la orden (`lines_total_mismatch`), cuando el total no es positivo, cuando un grupo es negativo o cuando el IVA de un grupo redondea a cero.

#### Scenario: Una alícuota

- **WHEN** se factura una venta de 100,00 al 21 %
- **THEN** el neto es 82,64, el IVA 17,36 y el total 100,00

#### Scenario: Dos alícuotas

- **WHEN** se factura una venta con 999,99 al 21 % y 333,33 al 10,5 %
- **THEN** el neto es 1.128,10, el IVA 205,22 y el total 1.333,32

#### Scenario: La orden no suma sus líneas

- **GIVEN** una orden cuyas líneas suman un centavo menos que su total
- **WHEN** se intenta emitir desde una cuenta RI
- **THEN** se bloquea con `lines_total_mismatch` y no se reparte la diferencia

---

### Requirement: Desglose de IVA congelado en el comprobante

El sistema SHALL persistir al emitir una Factura A o B el desglose completo en `fiscal_documents.iva_breakdown JSONB`: por alícuota (id de ARCA, porcentaje, base, importe) y por línea (alícuota, neto, IVA), junto con los totales en `neto` e `iva_amount`. `iva_alicuota_id` SHALL completarse sólo si hay una única alícuota. Los netos y los IVA de las líneas SHALL sumar los de su alícuota. El desglose NOT SHALL modificarse después de emitir. La cola del relay SHALL devolverlo y el `CAERequest` SHALL llevarlo hasta el adapter. SHALL congelarse también el domicilio fiscal del receptor en `receptor_address`. En una Factura C, `iva_breakdown`, `neto` e `iva_amount` SHALL quedar en NULL, como hoy.

#### Scenario: Cambiar la alícuota después de emitir

- **GIVEN** una Factura B emitida con una línea al 21 %
- **WHEN** el producto pasa a 10,5 %
- **THEN** el comprobante conserva su desglose al 21 %

#### Scenario: Volver a facturar después de una anulación

- **GIVEN** un comprobante `voided` de una venta que después se editó
- **WHEN** se vuelve a facturar
- **THEN** el comprobante nuevo calcula su desglose desde la venta actual y el anulado conserva el suyo

---

### Requirement: La emisión valida tipo, emisor y desglose en el punto de paso

`rpc_emit_pending_cae` SHALL validar por sí misma, sin depender de quien la llama y antes de reservar número: que un emisor RI sólo emita `factura_a` o `factura_b`; que un emisor que no es RI no emita comprobantes A ni B; que A y B traigan un desglose válido y consistente con el total; que A lleve DocTipo 80 y receptor RI o monotributista; y que B no lleve un receptor RI ni monotributista. El rechazo SHALL usar un código de negocio. Para un emisor que no es RI y emite Factura C, el comportamiento SHALL ser idéntico al anterior a este change.

#### Scenario: Un RI no puede emitir Factura C

- **GIVEN** una cuenta RI
- **WHEN** se llama a `rpc_emit_pending_cae` directamente con `factura_c`
- **THEN** se rechaza y no se crea comprobante ni avanza la secuencia

#### Scenario: Un monotributista no puede emitir Factura A

- **GIVEN** una cuenta monotributista
- **WHEN** se llama a `POST /fiscal/documents/emit` con `factura_a`
- **THEN** se rechaza y no se crea comprobante

#### Scenario: Factura B sin desglose

- **GIVEN** una cuenta RI
- **WHEN** se llama a la RPC con `factura_b` y sin desglose
- **THEN** se rechaza antes de reservar número

#### Scenario: La Factura C no cambia

- **GIVEN** una cuenta monotributista y una venta confirmada
- **WHEN** se factura
- **THEN** la fila de `fiscal_documents` en `pending_cae` y la solicitud a ARCA son iguales, campo por campo, a las de antes de este change, con las columnas nuevas en NULL

---

### Requirement: Receptor de los comprobantes de un emisor RI

Para un emisor RI, el sistema SHALL derivar el documento del receptor por su cantidad de dígitos: 11 → DocTipo 80; 7 u 8 → DocTipo 96; sin documento → DocTipo 99 y número 0. La condición de IVA del cliente NOT SHALL cambiar el tipo de documento.

#### Scenario: Monotributista con CUIT

- **GIVEN** un cliente monotributista con CUIT de 11 dígitos
- **WHEN** una cuenta RI le factura
- **THEN** el comprobante es Factura A con DocTipo 80

#### Scenario: Consumidor final con DNI

- **GIVEN** un cliente consumidor final con DNI de 8 dígitos
- **WHEN** una cuenta RI le factura
- **THEN** el comprobante es Factura B con DocTipo 96

---

### Requirement: Apertura gradual de la emisión RI por ambiente

El sistema SHALL habilitar la emisión A y B primero sólo para perfiles con `ambiente = 'homologacion'`. Mientras producción no esté abierta, SHALL rechazar en la base la emisión de un RI en `produccion` con `P0401 ri_production_not_enabled`, por cualquier camino, y la interfaz SHALL explicarlo. La apertura de producción SHALL ser una migración separada, posterior a la validación en homologación y a la aprobación explícita del PO.

#### Scenario: Producción todavía cerrada

- **GIVEN** una cuenta RI con `ambiente = 'produccion'` y la apertura sin aplicar
- **WHEN** intenta facturar, desde la app o llamando a la RPC
- **THEN** se rechaza con `ri_production_not_enabled` y no se crea comprobante

#### Scenario: Producción abierta

- **GIVEN** la migración de apertura aplicada
- **WHEN** una cuenta RI en `produccion` factura una venta sin bloqueos
- **THEN** se crea el comprobante A o B en `pending_cae`

---

### Requirement: Observaciones de ARCA en comprobantes autorizados

El sistema SHALL conservar las observaciones que ARCA devuelve junto con un comprobante autorizado: el adapter SHALL normalizarlas a código y mensaje, tanto en la respuesta de `FECAESolicitar` como en la de `FECompConsultar`, y `rpc_fiscal_document_authorize` SHALL guardarlas en `fiscal_documents.arca_observaciones` con su fecha, en la misma escritura que el CAE. Ningún otro camino SHALL escribirlas y la función SHALL seguir sin `EXECUTE` para `anon` ni `authenticated`. Una observación NOT SHALL cambiar el resultado: el comprobante queda `authorized`. Una lista de observaciones ilegible NOT SHALL impedir guardar el CAE ni congelar el comprobante. Un comprobante sin observaciones SHALL quedar con la columna en NULL.

#### Scenario: Aprobado con observación

- **GIVEN** una respuesta de ARCA con `Resultado = 'A'`, un CAE y la observación 10188
- **WHEN** el relay la procesa
- **THEN** el comprobante queda `authorized` con su CAE, y `arca_observaciones` contiene 10188 y su mensaje

#### Scenario: Observación recuperada al reconciliar

- **GIVEN** un envío sin respuesta confirmada, cuyo comprobante ARCA autorizó con la observación 10217
- **WHEN** la reconciliación lo encuentra con `FECompConsultar`
- **THEN** queda `authorized` con el CAE y con la observación 10217

#### Scenario: Observaciones ilegibles

- **GIVEN** una respuesta aprobada con CAE y una lista de observaciones con forma inesperada
- **WHEN** el adapter la interpreta
- **THEN** el comprobante se autoriza con su CAE y el problema queda en el log

---

### Requirement: Las observaciones se muestran al usuario en lenguaje claro

La interfaz SHALL mostrar las observaciones de una factura autorizada en el resultado de la emisión, cuando llega la autorización, y de forma persistente en el detalle del comprobante. Los códigos 10234, 10238, 10217, 10063 y 10188 SHALL tener texto propio en castellano; cualquier otro SHALL mostrarse con el mensaje de ARCA. La 10234 y la 10238 SHALL mostrarse como alertas destacadas que indican que la factura debe anularse con una nota de crédito y dónde se hace hoy (ARCA, «Comprobantes en línea»); las demás, como avisos. La 10234 SHALL enlazar a la configuración fiscal y la 10238 SHALL ofrecer corregir el CUIT del cliente (su formulario en el lugar cuando se conoce el cliente; si no, un enlace a `/clientes`). Las alertas SHALL mostrarse en cualquier factura, también en una Factura C; los avisos, sólo en Factura A y B. En una nota de crédito NOT SHALL mostrarse nada. SHALL funcionar en desktop y mobile, en tema claro y oscuro.

#### Scenario: Habilitación pendiente

- **GIVEN** una Factura A autorizada con la observación 10234
- **WHEN** el usuario ve el comprobante
- **THEN** ve la alerta de que hay que anularla con una nota de crédito desde ARCA y un enlace a `/configuracion/fiscal`

#### Scenario: CUIT del receptor inexistente

- **GIVEN** una factura autorizada con la observación 10238 a un cliente de la cuenta
- **WHEN** el usuario ve el comprobante
- **THEN** ve la alerta de que ese CUIT no existe para ARCA y de que hay que anular la factura, y puede abrir el formulario del cliente para corregirlo sin salir de la pantalla
- **AND** la alerta sigue después de corregirlo, porque el comprobante emitido no cambia

#### Scenario: Aviso que no bloquea

- **GIVEN** una Factura A autorizada con la observación 10063 o 10188
- **WHEN** el usuario vuelve a abrir el comprobante otro día
- **THEN** sigue viendo el aviso y puede emitir otras facturas

---

### Requirement: La observación 10234 bloquea nuevas Facturas A

Cuando un perfil fiscal tiene, en su ambiente actual, una Factura A autorizada con la observación 10234 posterior a la última confirmación de su modalidad, el sistema SHALL bloquear nuevas Facturas A con `invoice_a_habilitation_pending`, antes de reservar número, tanto en el plan de facturación como en `rpc_emit_pending_cae`. La Factura B NOT SHALL bloquearse. Volver a confirmar la modalidad en `/configuracion/fiscal` SHALL levantar el bloqueo. Una 10234 posterior SHALL volver a bloquear.

#### Scenario: La siguiente Factura A se bloquea

- **GIVEN** una cuenta RI con una Factura A autorizada con 10234
- **WHEN** intenta emitir otra Factura A, desde la app o llamando a la RPC
- **THEN** se rechaza con `invoice_a_habilitation_pending`, sin comprobante nuevo y sin avance de la secuencia

#### Scenario: La Factura B sigue funcionando

- **GIVEN** la misma cuenta bloqueada para A
- **WHEN** factura a un consumidor final
- **THEN** la Factura B se emite normalmente

#### Scenario: Confirmar la modalidad levanta el bloqueo

- **GIVEN** la misma cuenta bloqueada para A
- **WHEN** el owner vuelve a guardar «Sin leyenda» en `/configuracion/fiscal`
- **THEN** puede emitir Factura A

---

### Requirement: Un comprobante A o B no llega a ARCA producción mientras producción esté cerrada

El sistema SHALL NOT enviar ni reconciliar contra ARCA producción un comprobante `factura_a` o `factura_b` mientras la emisión del Responsable Inscripto en producción esté cerrada, aunque el perfil fiscal haya cambiado de ambiente después de emitirlo. El relay SHALL controlarlo por sí mismo, antes de llamar al adapter y sin depender de otro guard, para el adapter real y para el stub. Sin marca previa, el comprobante SHALL seguir el reintento de un error previo al envío con el código `RI_PRODUCTION_NOT_ENABLED`; con marca previa SHALL reintentarse y, en el tope, congelarse, y NOT SHALL quedar `rejected`. La Factura C NOT SHALL verse afectada. Con el ambiente fijado al emitir este control es redundante y SHALL retirarse sólo junto con la apertura de producción.

#### Scenario: El perfil pasa a producción antes del envío

- **GIVEN** una Factura B `pending_cae` emitida con el perfil en `homologacion`
- **WHEN** el perfil pasa a `produccion` y el relay la reclama
- **THEN** no se llama a ARCA y queda en reintento con `RI_PRODUCTION_NOT_ENABLED`

#### Scenario: Comprobante marcado

- **GIVEN** una Factura A con marca previa y el perfil en `produccion`
- **WHEN** se agotan los intentos
- **THEN** queda congelada, sin consultar a ARCA y sin pasar a `rejected`

#### Scenario: La Factura C y la homologación siguen igual

- **WHEN** el relay procesa una Factura C en `produccion`, o una A o B en `homologacion`
- **THEN** llama al adapter como antes

---

### Requirement: El comprobante conserva el ambiente en el que se emitió
El sistema SHALL guardar en cada comprobante fiscal el ambiente (`homologacion` o `produccion`) del perfil en el momento de emitirlo, y el relay SHALL enviarlo y reconciliarlo en ese ambiente, para todos los tipos, aunque el perfil cambie después. La emisión de venta, la de pago de suscripción y cualquier inserción que no lo indique SHALL sellarlo. Un comprobante `pending_cae` NOT SHALL existir sin ambiente, y un ambiente ya escrito NOT SHALL cambiar. La autorización SHALL registrar en la foto del emisor el ambiente del comprobante. Los comprobantes terminales anteriores sin ambiente registrado SHALL quedar en NULL.

#### Scenario: El perfil cambia de ambiente antes del envío

- **GIVEN** una Factura C `pending_cae` emitida con el perfil en `homologacion`
- **WHEN** el perfil pasa a `produccion` y el relay la reclama
- **THEN** se envía a ARCA homologación

#### Scenario: Comprobante marcado en producción

- **GIVEN** un comprobante con marca previa emitido en `produccion`
- **WHEN** el perfil pasa a `homologacion` y el relay reconcilia
- **THEN** consulta ARCA producción

#### Scenario: El ambiente no se reescribe

- **WHEN** se intenta cambiar el ambiente de un comprobante que ya lo tiene
- **THEN** se rechaza

#### Scenario: Comprobante histórico sin foto del emisor

- **GIVEN** un comprobante autorizado antes de este change y sin foto del emisor
- **WHEN** se migra
- **THEN** su ambiente queda en NULL

---

### Requirement: La llamada directa de un RI exige domicilio en la Factura A y el documento del cliente
Para un emisor Responsable Inscripto, `rpc_emit_pending_cae` SHALL rechazar, antes de reservar número, una Factura A sin domicilio del receptor (`receptor_address_required`) y una Factura A o B con cliente y DocTipo 80 o 96 cuyo número no sea el documento de ese cliente (`receptor_document_mismatch`), con la misma normalización que el plan de facturación. Una Factura C NOT SHALL verse afectada.

#### Scenario: Factura A sin domicilio

- **WHEN** se llama a la RPC con `factura_a` y sin domicilio
- **THEN** se rechaza sin comprobante ni avance de la numeración

#### Scenario: Documento ajeno al cliente

- **WHEN** se llama a la RPC con un cliente y un CUIT o DNI distinto del suyo
- **THEN** se rechaza

#### Scenario: La Factura C no cambia

- **GIVEN** un monotributista con un cliente y un documento tipeado distinto
- **WHEN** emite una Factura C
- **THEN** se emite como antes

---

### Requirement: La factura de un pago de suscripción exige administrador de plataforma
`rpc_emit_subscription_payment_cae` SHALL rechazar con `P0401`, antes de leer el recibo y de reservar número, a quien no sea administrador de plataforma, incluida una llamada sin usuario y la de un owner o admin de la cuenta emisora. El administrador de plataforma SHALL seguir emitiendo por el endpoint del backend.

#### Scenario: Escritor de la cuenta emisora que no es administrador de plataforma

- **WHEN** llama a la RPC con un recibo válido
- **THEN** se rechaza sin comprobante ni avance de la numeración

#### Scenario: Llamada sin usuario

- **WHEN** se llama a la RPC sin sesión de usuario
- **THEN** se rechaza

#### Scenario: Administrador de plataforma

- **WHEN** factura un pago desde el panel de administración
- **THEN** se emite la Factura C en `pending_cae` con el ambiente del perfil

