## MODIFIED Requirements

### Requirement: Resolucion del tipo de comprobante (A/B/C) como funcion pura

El sistema SHALL determinar el tipo de comprobante mediante un Domain Service puro `resolve_invoice_type(emisor_iva_condition, receptor_iva_condition) -> DocumentType`, sin I/O: emisor RI + receptor RI, monotributista, Monotributista Social o Trabajador Independiente Promovido → comprobante A; emisor RI + receptor consumidor final, exento, no alcanzado o sin condición → comprobante B; emisor monotributista o exento → comprobante C, sea cual sea el receptor. La base de datos SHALL aplicar la misma regla desde una única función interna, y un test SHALL comparar las dos implementaciones para todas las combinaciones.

Con un emisor RI, una condición del receptor que no está en el catálogo SHALL rechazarse. El sistema NOT SHALL asignarle una letra por defecto.

Un tipo de comprobante sin código de ARCA conocido SHALL fallar antes de enviar la solicitud. El sistema NOT SHALL sustituirlo por otro tipo.

#### Scenario: RI a RI emite factura A

- **WHEN** emisor `'responsable_inscripto'` factura a receptor `'responsable_inscripto'`
- **THEN** el resolvedor devuelve tipo A

#### Scenario: RI a monotributista emite factura A

- **WHEN** emisor `'responsable_inscripto'` factura a receptor `'monotributista'`
- **THEN** el resolvedor devuelve tipo A (en clase B, ARCA rechaza con 10243)

#### Scenario: RI a las otras variantes de monotributo emite factura A

- **WHEN** emisor `'responsable_inscripto'` factura a receptor `'monotributista_social'` o `'trabajador_independiente_promovido'`
- **THEN** el resolvedor devuelve tipo A

#### Scenario: RI a consumidor final emite factura B

- **WHEN** emisor `'responsable_inscripto'` factura a receptor `'consumidor_final'`
- **THEN** el resolvedor devuelve tipo B

#### Scenario: RI a exento, no alcanzado o sin condición emite factura B

- **WHEN** emisor `'responsable_inscripto'` factura a receptor `'exento'`, `'no_alcanzado'` o sin condición
- **THEN** el resolvedor devuelve tipo B

#### Scenario: RI a una condición desconocida

- **WHEN** emisor `'responsable_inscripto'` factura a un receptor con una condición fuera del catálogo
- **THEN** el resolvedor falla y no devuelve ningún tipo

#### Scenario: Monotributista emite factura C

- **WHEN** emisor `'monotributista'` factura a cualquier receptor
- **THEN** el resolvedor devuelve tipo C

#### Scenario: Un tipo desconocido no se envía

- **GIVEN** un `CAERequest` con un tipo que no está en el catálogo
- **WHEN** el `WSFEAdapter` arma la solicitud
- **THEN** falla sin llamar a `FECAESolicitar`

---

### Requirement: La emisión valida tipo, emisor y desglose en el punto de paso

`rpc_emit_pending_cae` SHALL validar por sí misma, sin depender de quien la llama y antes de reservar número: que un emisor RI sólo emita `factura_a` o `factura_b`; que un emisor que no es RI no emita comprobantes A ni B; que A y B traigan un desglose válido y consistente con el total; que A lleve DocTipo 80 y un receptor cuya condición corresponde a la letra A; y que B lleve un receptor cuya condición corresponde a la letra B. La correspondencia SHALL salir de la misma función interna que usa el plan. Una condición fuera del catálogo SHALL rechazarse tanto en A como en B. El rechazo SHALL usar un código de negocio. Para un emisor que no es RI y emite Factura C, el comportamiento SHALL ser idéntico al anterior a este change.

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

#### Scenario: Factura B directa a un Monotributista Social

- **GIVEN** una cuenta RI y un cliente `monotributista_social`
- **WHEN** se llama a `rpc_emit_pending_cae` directamente con `factura_b`
- **THEN** se rechaza con `receptor_invalid_for_type` y la secuencia no avanza

#### Scenario: Factura A directa a un no alcanzado

- **GIVEN** una cuenta RI y un cliente `no_alcanzado` con CUIT
- **WHEN** se llama a `rpc_emit_pending_cae` directamente con `factura_a`
- **THEN** se rechaza con `receptor_invalid_for_type` y la secuencia no avanza

#### Scenario: La Factura C no cambia

- **GIVEN** una cuenta monotributista y ventas confirmadas a clientes RI, monotributista, exento, consumidor final y sin condición
- **WHEN** se facturan
- **THEN** la fila de `fiscal_documents` en `pending_cae` y la solicitud a ARCA son iguales, campo por campo, a las de antes de este change

## ADDED Requirements

### Requirement: Condición de IVA del receptor informada a ARCA

El sistema SHALL informar en `CondicionIVAReceptorId` el id de ARCA de la condición congelada en el comprobante: Responsable Inscripto 1, exento 4, consumidor final 5, monotributista 6, Monotributista Social 13, no alcanzado 15 y Trabajador Independiente Promovido 16. Sin condición SHALL informar 5. Una condición fuera del catálogo SHALL fallar antes de la marca previa y del envío, y NOT SHALL reemplazarse por otra. Los comprobantes ya emitidos NOT SHALL modificarse.

#### Scenario: Factura C a un Monotributista Social

- **GIVEN** un emisor monotributista y un cliente `monotributista_social`
- **WHEN** el relay pide el CAE
- **THEN** la solicitud lleva `CbteTipo` 11 y `CondicionIVAReceptorId` 13

#### Scenario: Factura A a un Promovido

- **GIVEN** un emisor RI y un cliente `trabajador_independiente_promovido` con CUIT, razón social y domicilio
- **WHEN** el relay pide el CAE
- **THEN** la solicitud lleva `CbteTipo` 1, `DocTipo` 80 y `CondicionIVAReceptorId` 16

#### Scenario: Condición desconocida

- **GIVEN** un comprobante pendiente con una condición fuera del catálogo
- **WHEN** el relay lo procesa
- **THEN** no hay marca previa ni solicitud a ARCA, y el error nombra la condición

---

### Requirement: Documento del receptor con condición nueva en la Factura C

En la Factura C de una venta, un cliente `monotributista_social`, `trabajador_independiente_promovido` o `no_alcanzado` SHALL informarse por la cantidad de dígitos de su documento, sin guiones: 11 → DocTipo 80; 7 u 8 → DocTipo 96; sin documento → DocTipo 99 y número 0. Para las demás condiciones y para un cliente sin condición, el documento informado SHALL ser el mismo que antes de este change.

#### Scenario: Monotributista Social con CUIT

- **GIVEN** un emisor monotributista y un cliente `monotributista_social` con CUIT cargado con guiones
- **WHEN** se factura la venta
- **THEN** el comprobante queda con DocTipo 80 y los 11 dígitos

#### Scenario: No alcanzado sin documento

- **GIVEN** un emisor monotributista y un cliente `no_alcanzado` sin documento, por debajo del umbral de identificación
- **WHEN** se factura la venta
- **THEN** la solicitud a ARCA lleva DocTipo 99 y número 0

#### Scenario: El monotributista sigue igual

- **GIVEN** un emisor monotributista y un cliente `monotributista` con CUIT
- **WHEN** se factura la venta
- **THEN** el tipo y el número de documento son los mismos que antes de este change
