## MODIFIED Requirements

### Requirement: Control de datos del receptor antes de emitir

El sistema SHALL detectar antes de reservar número todo dato faltante o inválido, y SHALL responder con la lista completa de bloqueos, cada uno con código y mensaje en castellano. Para un emisor RI, SHALL bloquear cuando:

- el cliente tiene CUIT y no condición de IVA (`client_condition_missing`);
- su condición no está en el catálogo (`client_condition_unsupported`);
- tiene una condición distinta de consumidor final y no tiene CUIT (`client_cuit_missing`);
- el CUIT tiene dígito verificador incorrecto (`client_cuit_invalid`) o el documento no tiene 7, 8 ni 11 dígitos (`client_document_invalid`);
- el CUIT es el del emisor (`client_is_issuer`);
- corresponde Factura A y falta la razón social y el nombre (`client_legal_name_missing`) o el domicilio fiscal (`client_address_missing`);
- corresponde Factura B, el total alcanza `afip_consumidor_final_threshold` y el receptor no está identificado (`receptor_required`).

Con al menos un bloqueo, la emisión SHALL fallar sin crear `fiscal_documents`, sin avanzar la secuencia y sin contactar a ARCA. La base SHALL aplicar por su cuenta todos los controles salvo el dígito verificador y el umbral, que aplica el servicio.

#### Scenario: Cliente RI sin CUIT

- **GIVEN** una venta a un cliente `responsable_inscripto` sin `tax_id`
- **WHEN** se intenta emitir
- **THEN** la respuesta es 409 con `client_cuit_missing`, no hay comprobante nuevo y la secuencia no avanza

#### Scenario: Condición nueva sin CUIT

- **GIVEN** ventas a clientes `monotributista_social`, `trabajador_independiente_promovido` y `no_alcanzado` sin `tax_id` o con DNI
- **WHEN** una cuenta RI pide la vista previa
- **THEN** cada una devuelve `client_cuit_missing`

#### Scenario: Condición fuera del catálogo

- **GIVEN** un cliente con una condición que el sistema no conoce
- **WHEN** una cuenta RI pide la vista previa
- **THEN** devuelve `client_condition_unsupported` y no propone ninguna letra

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

## ADDED Requirements

### Requirement: La vista previa nombra la condición real del cliente

La vista previa SHALL explicar la letra con el nombre de la condición cargada en el cliente. Si la condición no tiene nombre conocido, NOT SHALL afirmar otra. El bloqueo `client_condition_unsupported` SHALL ofrecer abrir el formulario del cliente y recalcular al guardar.

#### Scenario: Factura A a un Monotributista Social

- **GIVEN** una cuenta RI y un cliente `monotributista_social` completo
- **WHEN** el usuario toca «Facturar»
- **THEN** ve «Factura A» y «Tu cliente figura como Monotributista social: le corresponde Factura A.»

#### Scenario: Factura B a un no alcanzado

- **GIVEN** una cuenta RI y un cliente `no_alcanzado` con CUIT
- **WHEN** el usuario toca «Facturar»
- **THEN** ve «Factura B» y «Tu cliente figura como IVA no alcanzado: le corresponde Factura B.»
