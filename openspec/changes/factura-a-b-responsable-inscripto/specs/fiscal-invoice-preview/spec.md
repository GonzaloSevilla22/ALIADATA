## ADDED Requirements

### Requirement: Plan único de facturación para la vista previa y la emisión

El sistema SHALL calcular el comprobante de una venta de un emisor Responsable Inscripto en una sola función interna que devuelve tipo, letra, receptor, desglose de IVA, bloqueos y avisos. La vista previa y la emisión SHALL usar esa misma función. La función NOT SHALL tener `EXECUTE` para `anon` ni `authenticated`. La vista previa NOT SHALL escribir, reservar número ni contactar a ARCA, y SHALL limitarse a órdenes de la cuenta activa.

#### Scenario: La vista previa coincide con lo emitido

- **GIVEN** una orden confirmada de una cuenta RI sin bloqueos
- **WHEN** se pide la vista previa y luego se emite
- **THEN** tipo, neto, IVA, desglose y receptor del `fiscal_documents` son los de la vista previa

#### Scenario: La vista previa no deja rastro

- **WHEN** se pide la vista previa dos veces
- **THEN** no hay filas nuevas en `fiscal_documents` y `document_sequences` no avanza

#### Scenario: Orden de otra cuenta

- **WHEN** se pide la vista previa de una orden de otra cuenta
- **THEN** la respuesta es 404 y no revela ningún dato

---

### Requirement: Control de datos del receptor antes de emitir

El sistema SHALL detectar antes de reservar número todo dato faltante o inválido, y SHALL responder con la lista completa de bloqueos, cada uno con código y mensaje en castellano. Para un emisor RI, SHALL bloquear cuando:

- el cliente tiene CUIT y no condición de IVA (`client_condition_missing`);
- es RI, monotributista o exento y no tiene CUIT (`client_cuit_missing`);
- el CUIT tiene dígito verificador incorrecto (`client_cuit_invalid`) o el documento no tiene 7, 8 ni 11 dígitos (`client_document_invalid`);
- el CUIT es el del emisor (`client_is_issuer`);
- corresponde Factura A y falta la razón social y el nombre (`client_legal_name_missing`) o el domicilio fiscal (`client_address_missing`);
- corresponde Factura B, el total alcanza `afip_consumidor_final_threshold` y el receptor no está identificado (`receptor_required`).

Con al menos un bloqueo, la emisión SHALL fallar sin crear `fiscal_documents`, sin avanzar la secuencia y sin contactar a ARCA. La base SHALL aplicar por su cuenta todos los controles salvo el dígito verificador y el umbral, que aplica el servicio.

#### Scenario: Cliente RI sin CUIT

- **GIVEN** una venta a un cliente `responsable_inscripto` sin `tax_id`
- **WHEN** se intenta emitir
- **THEN** la respuesta es 409 con `client_cuit_missing`, no hay comprobante nuevo y la secuencia no avanza

#### Scenario: Varios datos faltantes se informan juntos

- **GIVEN** un cliente RI con CUIT inválido y sin domicilio fiscal
- **WHEN** se pide la vista previa
- **THEN** devuelve `client_cuit_invalid` y `client_address_missing` en la misma respuesta

#### Scenario: CUIT sin condición de IVA

- **GIVEN** un cliente con CUIT válido e `iva_condition` NULL
- **WHEN** se pide la vista previa
- **THEN** devuelve `client_condition_missing` y no propone ninguna letra

#### Scenario: Venta grande sin identificar

- **GIVEN** una venta sin cliente por un total igual al umbral
- **WHEN** se intenta emitir desde una cuenta RI
- **THEN** la respuesta es 409 con `receptor_required` antes de crear el comprobante

---

### Requirement: Venta sin datos de cliente emite Factura B con aviso

Una venta de un emisor RI sin cliente, o con un cliente sin documento ni condición de IVA, por debajo del umbral, SHALL poder facturarse como Factura B a consumidor final. La vista previa SHALL avisar que si el comprador es Responsable Inscripto o monotributista hay que cargar sus datos antes de emitir.

#### Scenario: Venta de mostrador

- **GIVEN** una venta del POS sin cliente, por debajo del umbral
- **WHEN** una cuenta RI pide la vista previa
- **THEN** propone Factura B a consumidor final, sin bloqueos y con el aviso

---

### Requirement: Lo confirmado es lo que se emite

La emisión SHALL aceptar opcionalmente el tipo y el IVA que el usuario vio. Si al emitir el plan vigente difiere, SHALL fallar con 409 `invoice_plan_changed` sin crear comprobante. Ese dato es sólo una comprobación y NOT SHALL determinar el tipo ni los importes.

#### Scenario: El cliente cambió entre la vista previa y la emisión

- **GIVEN** una vista previa que mostró Factura B
- **WHEN** otro usuario marca al cliente como RI y luego se confirma la emisión
- **THEN** la respuesta es 409 `invoice_plan_changed` y no se crea ningún comprobante

---

### Requirement: Confirmación con vista previa en la interfaz para emisores RI

Con un emisor RI, el botón «Facturar» SHALL abrir siempre un diálogo con la letra que se va a emitir y su motivo, el receptor, el neto, el IVA por alícuota, el total, los avisos y el punto de venta, también cuando hay un solo punto de venta. SHALL comportarse igual en `/ventas`, `/ventas/ordenes` y las conversiones de presupuesto y de remito. El POS no tiene un botón de facturar propio: sus ventas se facturan desde `/ventas/ordenes`. Con bloqueos, la acción de emitir SHALL estar deshabilitada y cada bloqueo SHALL ofrecer cómo resolverlo: el formulario del cliente, que al guardar recalcula la vista previa, o el enlace a `/configuracion/fiscal`. El diálogo SHALL tener estados de carga y de error, foco en su título y funcionar en desktop y mobile, en tema claro y oscuro.

Con un emisor que no es RI, el botón SHALL comportarse exactamente como antes de este change y NOT SHALL pedir la vista previa.

#### Scenario: Emitir una Factura A

- **GIVEN** una cuenta RI, un solo punto de venta y una venta a un cliente RI completo por 1.210,00 al 21 %
- **WHEN** el usuario toca «Facturar»
- **THEN** ve «Factura A», neto 1.000,00, IVA 21 % 210,00 y total 1.210,00, y no se emite nada hasta que confirma

#### Scenario: Completar el cliente sin salir

- **GIVEN** la vista previa bloqueada por falta de domicilio fiscal
- **WHEN** el usuario abre los datos del cliente desde el bloqueo, carga el domicilio y guarda
- **THEN** la vista previa se recalcula, el bloqueo desaparece y puede emitir

#### Scenario: Monotributista sin cambios

- **GIVEN** una cuenta monotributista con un solo punto de venta
- **WHEN** toca «Facturar»
- **THEN** emite Factura C al primer clic, como hoy, y no se llama a la vista previa
