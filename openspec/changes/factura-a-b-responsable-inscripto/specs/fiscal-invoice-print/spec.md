## MODIFIED Requirements

### Requirement: Representación impresa de la Factura C autorizada

El sistema SHALL generar en el backend un PDF de la representación impresa de un comprobante fiscal `authorized` de tipo `factura_c` que contenga, como mínimo: la leyenda de copia ("ORIGINAL" por defecto, o "DUPLICADO" cuando se pide con `copia=duplicado`); los datos del emisor (razón social, nombre de fantasía si existe, domicilio comercial, CUIT, la leyenda "IVA RESPONSABLE MONOTRIBUTO", Ingresos Brutos como número o condición, fecha de inicio de actividades); la letra "C" y el código "011"; el punto de venta en 4 dígitos y el número en 8 (`0003-00000501`); la fecha de emisión; el bloque del receptor; la condición de venta; el detalle de líneas (descripción, cantidad, precio unitario, subtotal); el importe total; el CAE; la fecha de vencimiento del CAE; y el QR de ARCA. Todo dato fiscal impreso (número, fecha, tipo, importe, receptor, CAE, vencimiento) SHALL salir de lo persistido en `fiscal_documents` al autorizar, nunca del estado actual de la venta ni del cliente. El importe total impreso SHALL ser `fiscal_documents.total`.

#### Scenario: La factura de Sumar se imprime con sus datos autorizados

- **GIVEN** el comprobante `factura_c` autorizado con `punto_de_venta = 3`, `number = 501`, `fecha_comprobante = 2026-09-25`, `total = 32500`, `cae_due_date = 2026-10-05`, sin receptor identificado, con una línea "Ciclista Lycra con Bolsillos Kaese Talle 2 Negro" × 1 a $32.500
- **WHEN** se genera su PDF
- **THEN** el texto del PDF contiene "ORIGINAL", "C", "011", "0003-00000501", "25/09/2026", "Consumidor Final", "Contado", la descripción de la línea, "$ 32.500,00", el CAE completo y "05/10/2026"

#### Scenario: Duplicado a pedido

- **GIVEN** el comprobante autorizado de Sumar
- **WHEN** se pide su PDF con `copia=duplicado`
- **THEN** el texto del PDF contiene "DUPLICADO" y no contiene "ORIGINAL", y el resto de la factura es idéntico

#### Scenario: La fecha impresa es la del comprobante, no la de la venta

- **GIVEN** una venta cargada el 21/09 cuyo comprobante se autorizó con `fecha_comprobante = 2026-09-25`
- **WHEN** se genera el PDF
- **THEN** la fecha de emisión impresa es "25/09/2026"

#### Scenario: El detalle que no suma el total autorizado no se imprime

- **GIVEN** un comprobante autorizado cuya suma de subtotales de líneas difiere de `total` en más de $0,01
- **WHEN** se pide su PDF
- **THEN** la respuesta es 409 con `code = "invoice_lines_mismatch"` y no se genera ningún PDF

#### Scenario: Un tipo de comprobante todavía no soportado se rechaza

- **GIVEN** un comprobante autorizado de tipo `nota_credito_b`
- **WHEN** se pide su PDF
- **THEN** la respuesta es 409 con `code = "invoice_type_not_printable"`

## ADDED Requirements

### Requirement: Representación impresa de la Factura A autorizada

El sistema SHALL generar el PDF de una `factura_a` autorizada con la letra «A», el código «001», la leyenda «IVA RESPONSABLE INSCRIPTO» del emisor y el resto del contenido exigido a la Factura C. SHALL discriminar el IVA: precio unitario y subtotal netos y alícuota por línea; neto gravado, IVA por cada alícuota y total al pie. El receptor SHALL mostrar razón social, domicilio, CUIT y condición de IVA. SHALL imprimir la leyenda legal sobre el crédito fiscal (RG 1415, art. 15 inc. a) cuando la condición congelada del receptor es monotributista o cuando `arca_observaciones` contiene 10217. Los importes SHALL salir del desglose congelado en el comprobante; si falta o no suma el total autorizado, la respuesta SHALL ser 409 `invoice_lines_mismatch`. La marca de la cuenta y la marca de agua de homologación SHALL aplicarse como en la Factura C.

#### Scenario: Factura A con dos alícuotas

- **GIVEN** una `factura_a` autorizada por 1.333,32 con 826,44 + 173,55 al 21 % y 301,66 + 31,67 al 10,5 %
- **WHEN** se genera su PDF
- **THEN** contiene «A», «001», el neto gravado 1.128,10, «IVA 21%» 173,55, «IVA 10,5%» 31,67 y el total 1.333,32

#### Scenario: Receptor monotributista

- **GIVEN** una `factura_a` a un receptor monotributista
- **WHEN** se genera su PDF
- **THEN** contiene la leyenda sobre el crédito fiscal, que no aparece si el receptor es RI y ARCA no devolvió 10217

#### Scenario: ARCA informa que el receptor es monotributista

- **GIVEN** una `factura_a` a un receptor cargado como RI, autorizada con la observación 10217
- **WHEN** se genera su PDF
- **THEN** contiene la leyenda sobre el crédito fiscal

---

### Requirement: Representación impresa de la Factura B autorizada

El sistema SHALL generar el PDF de una `factura_b` autorizada con la letra «B», el código «006» y precios finales, sin discriminar IVA en las líneas ni en los totales. SHALL incluir un bloque titulado «Régimen de Transparencia Fiscal al Consumidor (Ley 27.743)» con «IVA Contenido» igual a `fiscal_documents.iva_amount` y «Otros Impuestos Nacionales Indirectos». Un receptor sin identificar SHALL imprimirse como «A CONSUMIDOR FINAL».

#### Scenario: Factura B a consumidor final

- **GIVEN** una `factura_b` autorizada por 100,00 al 21 %, sin receptor identificado
- **WHEN** se genera su PDF
- **THEN** contiene «B», «006», «A CONSUMIDOR FINAL», el total 100,00 y, en el bloque de Transparencia Fiscal, IVA contenido 17,36
- **AND** las líneas muestran el precio final

---

### Requirement: El QR y la Factura C no cambian al sumar A y B

El QR de una Factura A SHALL llevar `tipoCmp` 1 y el de una B `tipoCmp` 6, con el resto del formato de la RG 4892 sin cambios. El PDF de una Factura C SHALL ser igual al de antes de este change: los tests de referencia existentes SHALL pasar sin modificarse.

#### Scenario: QR de una Factura B

- **WHEN** se decodifica el QR de una Factura B a consumidor final sin identificar
- **THEN** `tipoCmp` es 6, `tipoDocRec` es 99 y `nroDocRec` es 0

#### Scenario: Referencias de Factura C intactas

- **WHEN** se corren los tests de referencia de Factura C sin editarlos
- **THEN** todos pasan
