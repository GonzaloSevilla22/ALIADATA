## ADDED Requirements

### Requirement: Condición de IVA del receptor impresa sin sustituciones

El PDF de una factura con receptor identificado SHALL imprimir el nombre de la condición congelada en el comprobante, también para «Monotributista Social», «Monotributo Trabajador Independiente Promovido» e «IVA No Alcanzado». Un comprobante sin condición guardada SHALL imprimirse como consumidor final. Con una condición guardada fuera del catálogo, la respuesta SHALL ser 409 `invoice_receptor_condition_unknown` y NOT SHALL imprimirse otra en su lugar.

#### Scenario: Factura C a un Promovido con CUIT

- **GIVEN** una `factura_c` autorizada a un receptor `trabajador_independiente_promovido` con CUIT
- **WHEN** se genera su PDF
- **THEN** contiene el CUIT y «Condición frente al IVA: Monotributo Trabajador Independiente Promovido»

#### Scenario: Condición desconocida

- **GIVEN** un comprobante autorizado con CUIT y una condición fuera del catálogo
- **WHEN** se pide su PDF
- **THEN** la respuesta es 409 `invoice_receptor_condition_unknown`

#### Scenario: Las facturas de hoy no cambian

- **WHEN** se generan los PDF de referencia de Factura A, B y C
- **THEN** son iguales a los de antes de este change

---

### Requirement: Leyenda del crédito fiscal para todas las variantes de monotributo

El PDF de una `factura_a` SHALL imprimir la leyenda sobre el crédito fiscal (RG 1415, art. 15 inc. a) cuando la condición congelada del receptor es monotributista, Monotributista Social o Trabajador Independiente Promovido, o cuando `arca_observaciones` contiene 10217. El texto SHALL ser el mismo en todos los casos. NOT SHALL imprimirse en Factura B ni C.

#### Scenario: Factura A a un Monotributista Social

- **GIVEN** una `factura_a` a un receptor `monotributista_social`, sin observaciones de ARCA
- **WHEN** se genera su PDF
- **THEN** contiene la leyenda sobre el crédito fiscal

#### Scenario: Factura C a un Monotributista Social

- **GIVEN** una `factura_c` a un receptor `monotributista_social`
- **WHEN** se genera su PDF
- **THEN** no contiene la leyenda
