# Design — Factura A y B para Responsables Inscriptos

## Context

Hay dos caminos para facturar una venta y **los dos terminan en la misma función**, `rpc_emit_sale_invoice`:

```
POS / presupuesto → venta / remito → venta ─► orden confirmada ─┐
                                                                ├─► rpc_emit_sale_invoice ─► rpc_emit_pending_cae ─► relay ─► ARCA
Venta manual ─► rpc_promote_legacy_sale_to_order ─► orden ──────┘
```

A `rpc_emit_pending_cae` también llegan `POST /fiscal/documents/emit` (sin pantalla que lo use), PostgREST directo y `_c29_confirm_order_core` cuando recibe un tipo (ninguna pantalla lo manda).

### Cuerpos vivos de partida (producción, 2026-12-30, md5 sin CR)

| Función | md5 | Qué se hace |
|---|---|---|
| `rpc_emit_sale_invoice(uuid, uuid)` | `1c18392b98e93567bef959aaaef81759` | Se reescribe |
| `rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer)` | `c5bc5a1579973f11499ccc6824d014e5` | Se reescribe |
| `rpc_fiscal_document_claim_pending` | `b5d0265fdeba5805afcec92f62a33c9a` | Se reescribe (devuelve una columna más) |
| `_c29_confirm_order_core` | `fc02e6c36989ad4fdbcde1e68e93af90` | **No se toca** |
| `rpc_promote_legacy_sale_to_order(uuid)` | `fb978efee5a0b675a0e85e8855a86cfe` | No se toca |
| `_sales_order_sync_from_operation` | `6518af5b08eb64e4755419cff41c6b5a` | No se toca |
| `rpc_next_document_number(uuid, text)` | `245db8751dd1255d4be69cbd21187699` | No se toca |
| `rpc_fiscal_document_authorize(uuid, text, date, bigint, date)` | `643636397071edd6b5e548c14c339aae` | Se reescribe (guarda las observaciones, D16) |
| `rpc_emit_subscription_payment_cae` | `a74f516057f5346fe88d8ba026f918d8` | No se toca |

El apply los vuelve a leer antes de escribir SQL. Si alguno cambió, parte del cuerpo nuevo.

### Restricciones que no se negocian

1. Marca previa (`arca_requested_number` + `cae_submit_started_at`, en su propia transacción) antes de todo `FECAESolicitar`. Todo reintento pasa por `FECompConsultar`. Un envío no confirmado se congela.
2. El stub de WSFE nunca opera con `ambiente='produccion'` (dos capas).
3. Orden de locks: `sales` → `sales_orders` → `fiscal_documents`. La emisión sólo **lee** `sales`.
4. `fiscal_documents` y `document_sequences` sin escritura directa por PostgREST.
5. La Factura C del monotributista no cambia: misma fila al emitir, mismo pedido a ARCA, mismo PDF, mismas pantallas (salvo las alertas de ARCA que obligan a anular, D16).

## Goals / Non-Goals

**Goals:** Factura A y B con CAE real desde los dos caminos; IVA exacto por alícuota; error claro antes de emitir; PDF válido; apertura gradual.

**Non-Goals:**
- Notas de crédito y débito A/B (D12).
- Factura A con leyenda de retención (código 51) o de pago en CBU (D9).
- Factura de Crédito Electrónica MiPyME. ARCA la sugiere con la observación 10188, que no rechaza.
- `Concepto`. El adapter informa siempre 1 (Productos), así que una línea de servicio se factura como producto. Es una limitación heredada: la Factura C ya funciona así. Informar 2 o 3 exige `FchServDesde`, `FchServHasta` y `FchVtoPago` (candidato `factura-concepto-servicios`).
- Operaciones exentas o no gravadas, alícuota 0 %, percepciones, moneda extranjera.
- Libro IVA, asiento con IVA débito fiscal, KPIs netos de IVA. Las ventas se siguen registrando por el importe cobrado.
- Alícuota en el importador CSV de productos.

## Fuentes de ARCA

| Tema | Fuente |
|---|---|
| Letra según emisor y receptor | [ARCA, Régimen general, comprobantes](https://www.arca.gob.ar/facturacion/regimen-general/comprobantes.asp) |
| Validaciones del servicio | [Manual WSFEv1 v4.8](https://www.arca.gob.ar/ws/documentacion/manuales/manual-desarrollador-ARCA-COMPG.pdf). Observaciones que no rechazan: pp. 74-76. Condición de IVA del receptor por clase: p. 203 |
| Modalidades de Factura A | [RG 5762/2025](https://www.argentina.gob.ar/normativa/nacional/norma-417981/texto), vigente desde 2025-12-01 |
| Excepción a la RG 5762 | [RG 5830/2026](https://www.argentina.gob.ar/normativa/nacional/norma-423403/texto): exceptúa del Título I a entidades financieras y de seguros desde 2026-07-01. No cambia modalidades ni códigos |
| Factura A a monotributista | RG 1415, art. 15 inc. a), texto según [RG 5003/2021](https://biblioteca.afip.gob.ar/dcp/REAG01005003_2021_05_31), art. 20 |
| Umbral para identificar | [RG 5824/2026](https://www.argentina.gob.ar/normativa/nacional/norma-423160/texto) |
| Transparencia Fiscal | [RG 5614/2024](https://www.argentina.gob.ar/normativa/nacional/norma-407183/texto) |
| Datos del comprador | [RG 1415, Anexo II](https://www.argentina.gob.ar/normativa/nacional/norma-81316/texto) |

## Decisions

### D1 — Regla de tipo

| Emisor | Receptor | Comprobante | Código |
|---|---|---|---|
| RI | RI, monotributista | A | 1 |
| RI | consumidor final, exento, sin condición | B | 6 |
| monotributista, exento | cualquiera | C | 11 (como hoy) |

La tabla de condiciones por clase del manual lo confirma: clase A admite 1, 6, 13 y 16; clase B admite 4, 5, 7, 8, 9, 10 y 15. Un monotributista (6) en clase B se rechaza con 10243.

`resolve_invoice_type` se corrige (hoy da B para RI → monotributista, y B para emisor exento) y la SQL lo espeja. Un test recorre las combinaciones en los dos lados.

**La Factura M ya no existe**: la RG 5762/2025 reemplazó el régimen anterior. En su lugar hay dos variantes de A (D9).

El adapter hoy traduce un tipo desconocido a Factura B (`_COMPROBANTE_AFIP_CODE.get(tipo, 6)`, en dos lugares). Pasa a fallar antes de enviar.

### D2 — Un solo plan para la vista previa y para emitir

Función interna `_fiscal_sale_invoice_plan(order, account)`, sin `EXECUTE` para roles de aplicación. Devuelve tipo, desglose, receptor, bloqueos y avisos. La usan:

- `rpc_preview_sale_invoice(order_id)`: sólo lectura, sin locks de escritura. Endpoint `GET /sales-orders/{id}/invoice-preview`.
- `rpc_emit_sale_invoice`: bajo el lock de la orden. Con bloqueos, falla con `P0422 invoice_data_incomplete` y la lista en `DETAIL`.

Es el patrón de `edicion-operaciones-con-dinero`: la misma cuenta en seco y en firme.

**Lo confirmado es lo que se emite.** El diálogo envía el tipo y el IVA que mostró (`p_expected_plan jsonb DEFAULT NULL`). Si al emitir el plan da otra cosa, falla con `P0409 invoice_plan_changed` y la pantalla vuelve a mostrar la vista previa. Es una comprobación: el tipo lo sigue decidiendo el servidor.

**La rama del emisor no RI no pasa por el plan.** Conserva su código actual, incluido un detalle conocido: a un receptor monotributista con CUIT le asigna DocTipo 96 en vez de 80. Corregirlo cambiaría la Factura C; queda como candidato (0 casos en ventas).

### D3 — De dónde sale la alícuota

`products.iva_rate numeric(5,2) NULL`, CHECK en 2,5 / 5 / 10,5 / 21 / 27. Resolución por línea:

```
variante → producto padre → alícuota por defecto de la cuenta (nace en 21)
```

Una línea de servicio sin producto usa la de la cuenta. La pantalla ofrece 10,5, 21 y 27; las otras dos sólo se aceptan por API.

**Se resuelve al emitir y se congela en el comprobante** (D6), no en `iva_rate_snapshot` de la línea:

- Las líneas de un documento confirmado son inmutables (`document-snapshots`). Completarlas al emitir rompería esa regla.
- Congelarla al vender obligaría a tocar una docena de funciones que mueven dinero, y las ventas ya cargadas (todas en NULL) igual necesitarían la resolución al emitir.
- Si el usuario corrige una alícuota antes de facturar, tiene que valer la corregida.

*Consecuencia:* `iva_rate_snapshot` sigue en NULL en ventas. La spec `document-snapshots` se ajusta para decirlo.

### D4 — Los precios son finales

La factura vale exactamente lo que se cobró. El neto se extrae: `neto = total ÷ (1 + alícuota)`.

*Alternativa descartada:* precios netos con IVA sumado al facturar. El total facturado sería distinto del de la venta, la cuenta corriente, la caja y el banco. Necesita un change propio que sume el IVA al vender, no al facturar. Ver OQ-2.

### D5 — Redondeo exacto

Por cada alícuota `r`, con `Decimal` y redondeo al medio hacia arriba:

```
T_r    = Σ subtotal de las líneas con alícuota r      (2 decimales)
IVA_r  = redondear(T_r × r ÷ (100 + r), 2)
Neto_r = T_r − IVA_r                                  (por diferencia, nunca redondeado aparte)
```

Como el neto sale por diferencia, `Σ Neto + Σ IVA = Total` se cumple siempre.

Entre líneas (lo que imprime la A), el IVA del grupo se reparte por resto mayor: cada línea toma el piso en centavos de su IVA exacto y los centavos que faltan van a las de mayor resto (desempate por `item_id`); ninguna queda negativa ni por encima de su subtotal, y los importes por alícuota no cambian.

| Caso | Neto | IVA | Total |
|---|---|---|---|
| 1.210,00 al 21 % | 1.000,00 | 210,00 | 1.210,00 |
| 100,00 al 21 % | 82,64 | 17,36 | 100,00 |
| 999,99 al 21 % + 333,33 al 10,5 % | 826,44 + 301,66 = 1.128,10 | 173,55 + 31,67 = 205,22 | 1.333,32 |

Contra las validaciones de ARCA:

| Código | Regla | Cómo queda |
|---|---|---|
| 10048 | Total = neto + IVA | Exacto |
| 10023 / 10061 | Σ importes = ImpIVA; Σ bases = ImpNeto | Exacto |
| 10051 | Importe ≈ base × alícuota, tolerancia 0,01 | Error máximo teórico 0,00635. En 400.000 casos al azar, 0,0063 |
| 10022 | Cada alícuota aparece una sola vez | Se agrupa por alícuota |
| 10018 | IVA 0 sólo con alícuota 0 % | Si un grupo da IVA 0,00 (menos de 3 centavos al 21 %), se bloquea antes |

ARCA documenta que redondea al par más cercano. La diferencia cae dentro de la tolerancia.

Si la suma de líneas no da el total de la orden, se bloquea (`lines_total_mismatch`). No se reparte la diferencia: hoy hay 0 órdenes así en producción. Un grupo con total cero no se informa; uno negativo se bloquea.

El puerto y el adapter pasan estos importes como `Decimal` y convierten recién al armar el SOAP.

### D6 — Cómo se guarda

`fiscal_documents.iva_breakdown jsonb NULL`, escrito sólo por la emisión y nunca reescrito:

```json
{"alicuotas": [{"id": 5, "rate": "21", "base": "826.44", "amount": "173.55"}],
 "lineas":    [{"item_id": "…", "rate": "21", "net": "826.44", "iva": "173.55"}]}
```

- `alicuotas` va a ARCA (`4` = 10,5 %, `5` = 21 %, `6` = 27 %, `8` = 5 %, `9` = 2,5 %).
- `lineas` va al PDF de la A. El residuo de redondeo se reparte por resto mayor (D5), así suman igual que el total.
- `neto` e `iva_amount` guardan los totales. `iva_alicuota_id` se completa sólo si hay una alícuota.
- Los importes van como texto para no perder precisión.

*Alternativa descartada:* tabla hija. El dato se lee siempre entero con su comprobante, y `emisor_snapshot` ya usa este patrón.

`rpc_emit_pending_cae` suma `p_iva_breakdown jsonb DEFAULT NULL` y `p_receptor_address text DEFAULT NULL` con `DROP` + `CREATE`: un `CREATE OR REPLACE` dejaría dos versiones vivas (`42725`). `rpc_fiscal_document_claim_pending` también necesita `DROP` + `CREATE` porque cambia lo que devuelve. En ambos casos se reponen permisos y `COMMENT` en el mismo archivo, y la segunda queda sin `EXECUTE` para `anon` y `authenticated`.

*Ventana de despliegue:* la base se actualiza antes que el backend. El backend viejo llama por nombre de parámetro y tolera una columna de más; producción sigue cerrada para RI (D14). No hay instante en que un RI real emita con el backend viejo.

### D7 — Guard en `rpc_emit_pending_cae`

Es el punto por el que pasan todos los caminos, así que valida él, sin confiar en quien llama:

- Emisor RI: sólo `factura_a` y `factura_b`. Emisor no RI: ni A ni B.
- A y B exigen `iva_breakdown` válido: ids conocidos y sin repetir, base e importe positivos, importe coherente con la alícuota, y sumas iguales a neto, IVA y total.
- A exige DocTipo 80 y condición RI o monotributista. B rechaza esas dos condiciones.
- Un tipo fuera del catálogo se rechaza.
- La apertura por ambiente (D14) se controla también acá.

Para un emisor no RI que emite C nada cambia.

**Hoy esta puerta está abierta.** Ya hay un emisor RI en producción, y por PostgREST, `POST /fiscal/documents/emit` o `_c29_confirm_order_core` podría salir una A o B real con el neto y el IVA que pase quien llama. Ninguna pantalla lo hace y sólo alcanza a la propia cuenta. La OQ-8 propone cerrarla ya con un hotfix que rechaza al emisor RI y todo tipo distinto de C. Es un subconjunto de D7 y D14: el PR A lo absorbe.

### D8 — Datos del receptor

| Dato del cliente | DocTipo |
|---|---|
| 11 dígitos | 80 (CUIT) |
| 7 u 8 dígitos | 96 (DNI) |
| Sin documento | 99, número 0 |

**Bloqueos** (no se reserva número ni se crea el comprobante):

| Código | Cuándo | Mensaje |
|---|---|---|
| `client_condition_missing` | Tiene CUIT y no condición de IVA | «Indicá la condición frente al IVA de este cliente: de eso depende si va Factura A o B.» |
| `client_cuit_missing` | RI, monotributista o exento sin CUIT | «Falta el CUIT del cliente.» |
| `client_cuit_invalid` | Dígito verificador incorrecto | «El CUIT del cliente no es válido.» |
| `client_document_invalid` | El documento no tiene 7, 8 ni 11 dígitos | «Revisá el CUIT o DNI del cliente.» |
| `client_is_issuer` | El CUIT es el del propio emisor (10069) | «El cliente tiene tu mismo CUIT.» |
| `client_legal_name_missing` | Factura A sin razón social ni nombre | «Falta la razón social del cliente.» |
| `client_address_missing` | Factura A sin domicilio fiscal | «Falta el domicilio fiscal del cliente.» |
| `receptor_required` | B desde el umbral, sin identificar | «Desde $ 10.000.000 hay que identificar al comprador.» |
| `invoice_a_mode_missing` / `invoice_a_mode_unsupported` | D9 | Lleva a `/configuracion/fiscal` |

**Avisos** (no bloquean): venta sin cliente o cliente sin datos («Va a salir Factura B a consumidor final. Si tu cliente es Responsable Inscripto o monotributista, cargá sus datos antes»); líneas que usan la alícuota por defecto; razón social ausente, se usa el nombre.

El dígito verificador y el umbral se controlan en el servicio, con `is_valid_cuit` y `afip_consumidor_final_threshold`, que ya existen. El control de umbral del adapter queda como segunda red. Hoy ese control recién actúa en el relay, con el comprobante ya creado.

**No se consulta el padrón de ARCA.** Si el CUIT existe en formato pero está inactivo, ARCA rechaza y el usuario ve el motivo, como hoy.

`clients.fiscal_address text NULL` es un campo nuevo. `client_addresses` guarda direcciones de entrega y su spec las declara distintas de la fiscal. Al emitir se congela en `fiscal_documents.receptor_address`.

### D9 — Qué Factura A tiene habilitada el emisor

La RG 5762/2025 define tres: sin leyenda, «PAGO EN CBU INFORMADA» (mismo código 1, con leyenda) y «OPERACIÓN SUJETA A RETENCIÓN» (código 51). ARCA puede rechazar la que no corresponde (10000), o autorizarla con la observación 10234 y exigir que se anule con una nota de crédito, que la app no puede hacer (D16).

`fiscal_profiles.factura_a_modalidad` guarda la respuesta, sin valor por defecto. Esta versión emite sólo `sin_leyenda`. Sin respuesta o con otra modalidad, la A se bloquea; la B no depende de esto.

### D10 — PDF

El modelo puro (`build_invoice_view`) decide; el render dibuja. `PRINTABLE_TYPES` suma A y B.

| | Factura A (COD. 001) | Factura B (COD. 006) |
|---|---|---|
| Líneas | Precio y subtotal netos, alícuota | Precio y subtotal finales |
| Totales | Neto gravado, IVA por alícuota, total | Total |
| Emisor | «IVA RESPONSABLE INSCRIPTO» | Igual |
| Receptor | Razón social, domicilio, CUIT, condición | «A CONSUMIDOR FINAL», o sus datos si está identificado |
| Leyenda | Si el receptor es monotributista, según el cliente o según ARCA (10217) | Bloque de Transparencia Fiscal |

**Bloque de la B:** título «Régimen de Transparencia Fiscal al Consumidor (Ley 27.743)», «IVA Contenido» con el importe y «Otros Impuestos Nacionales Indirectos» en $ 0,00.

**Leyenda de la A a monotributista.** Se propone el texto de la norma (RG 1415, art. 15 inc. a), según RG 5003/2021), que es también el que publica hoy la página de ARCA:

> «El crédito fiscal discriminado en el presente comprobante, sólo podrá ser computado a efectos del Régimen de Sostenimiento e Inclusión Fiscal para Pequeños Contribuyentes de la Ley Nº 27.618»

Alternativa documentada: el mensaje de la observación 10217 del manual WSFEv1 termina en «…a efectos del Procedimiento permanente de transición al Régimen General». **El texto lo confirma el contador antes del PR C.**

Se imprime si la condición congelada del receptor es monotributista **o** si ARCA devolvió 10217: el padrón de ARCA manda sobre un cliente mal cargado. La condición impresa del receptor sigue siendo la declarada.

El QR ya es genérico: cambia sólo `tipoCmp`. La marca de la cuenta se aplica igual que en C. El control de «las líneas suman el total» compara finales en B y neto + IVA en A. Los golden de C no se modifican; si uno cambia, es una regresión.

### D11 — Numeración

Sin cambios. `document_sequences` ya separa por punto de venta y tipo: la primera A y la primera B abren cada una su secuencia. ARCA manda: el número sale de `FECompUltimoAutorizado + 1` y la secuencia local se ajusta al autorizar. Una cuenta que ya facturaba por otro sistema con ese punto de venta sigue desde su último número.

### D12 — Notas de crédito: fuera

- Tampoco existen para Factura C. `rpc_issue_credit_note` no tiene llamadores y registra el importe con signo positivo, es decir, **aumenta** la deuda del cliente.
- Una nota de crédito real mueve cuenta corriente, stock y KPIs. Es otro change crítico, no un tipo más.
- La primera factura se puede emitir sin ella.

El change siguiente, `nc-real-emision`, cubre A, B y C. Usará los códigos 3, 8 y 13 y necesitará el comprobante asociado (`CbtesAsoc`). El desglose de D6 le sirve tal cual.

*Riesgo aceptado:* una factura RI mal hecha se corrige en ARCA, «Comprobantes en línea», y la app no se entera. La vista previa existe para que pase poco.

### D13 — Pantallas

`EmitInvoiceButton` se reutiliza en todos los lugares donde ya está. Con emisor RI abre siempre `EmitirComprobanteDialog`, también con un solo punto de venta: antes de una A o B siempre se confirma. Con emisor no RI hace exactamente lo de hoy.

El diálogo muestra, en este orden: «Factura A» o «Factura B» y por qué, receptor, neto / IVA por alícuota / total, avisos, punto de venta y «Emitir Factura A». Con bloqueos, el botón se deshabilita y cada uno trae su acción:

- Datos del cliente: abre el formulario de cliente existente encima. Al guardar, la vista previa se recalcula sin salir de la venta.
- Venta sin cliente: explica que hay que asignarlo editando la venta.
- Configuración: enlace a `/configuracion/fiscal`.

Estados de carga y error propios, foco al título, importes con `tabular-nums`, tokens semánticos. En mobile el pie queda fijo y el contenido hace scroll.

El campo «Alícuota de IVA» del producto aparece sólo con perfil RI, para que el monotributista no vea cambios. El domicilio fiscal del cliente se muestra a todos: es un dato del cliente, opcional.

### D14 — Producción se abre al final

Los PR A y B dejan la emisión RI habilitada **sólo** con `ambiente='homologacion'`. En producción, `rpc_emit_pending_cae` y el plan responden `P0401 ri_production_not_enabled` y la pantalla dice «La Factura A y B estará disponible pronto». El PR C es una migración chica que quita esa condición. Se mergea cuando están las evidencias de homologación y las respuestas del PO.

*Alternativa descartada:* variable de entorno en el backend. No cubre el acceso directo por PostgREST.

**ABIERTA el 2026-12-31** (tarea 11.3, visto bueno escrito del PO): la migración `20261103000001_ri_produccion_abierta.sql` quita la condición de las dos funciones y nadie emite ya `ri_production_not_enabled`. Lo de arriba describe el período anterior. La tarea 10.6 (respuestas de la primera cuenta y del contador) sigue abierta por decisión del PO. Rollback: `migrations_bak/rollback_20261103000001_ri_produccion_abierta.sql`, que vuelve a cerrar.

### D15 — Verificación

1. **Gate SQL** `test_factura_ab_responsable_inscripto.sql`, que **ejecuta** la emisión: A, B, multialícuota, venta manual promovida, orden del POS, cada bloqueo, el guard llamado directo, el cierre de producción, otra cuenta y una C comparada campo por campo con la de hoy.
2. **Integración** (`pytest -m "integration and not arca"`): vista previa y emisión por HTTP contra Postgres real, y el relay con un cliente SOAP falso que captura el pedido y aplica las validaciones de D5.
3. **PDF:** golden nuevos de A y B. Los de C, intactos.
4. **Homologación:** B a consumidor final, B con DNI, A a RI, A a monotributista, y una con dos alícuotas. Se comprueba CAE, número, `FECompConsultar` contra lo enviado y QR, y se anotan las observaciones devueltas. También las consultas de sólo lectura `FEParamGetTiposIva` y `FEParamGetCondicionIvaReceptor` contra nuestros catálogos.

### D16 — Observaciones de ARCA en un comprobante autorizado

ARCA puede autorizar con observaciones. Hoy el adapter las descarta cuando `Resultado = 'A'`. Para A y B importan cuatro:

| Código | Qué dice ARCA | Qué hace la app |
|---|---|---|
| 10234 | La habilitación de comprobantes del emisor está pendiente. La A emitida se debe anular con nota de crédito | Alerta destacada y bloqueo de nuevas A |
| 10238 | El CUIT del receptor no existe. Se debe anular con nota de crédito | Alerta destacada con acción para corregir el cliente |
| 10217 | El receptor está activo en monotributo | Aviso y leyenda en el PDF (D10) |
| 10063 | El receptor de una A debe estar activo en IVA o monotributo | Aviso persistente |
| 10188 | Correspondía una Factura de Crédito Electrónica | Aviso persistente |

Otro código se guarda igual y se muestra con el mensaje de ARCA.

**Dónde se guardan.** `fiscal_documents.arca_observaciones jsonb NULL` (lista de código y mensaje) y `arca_observado_at timestamptz NULL`. Las escribe sólo `rpc_fiscal_document_authorize`, en el mismo `UPDATE` que guarda el CAE, con un sexto parámetro `p_observaciones jsonb DEFAULT NULL`. Va con `DROP` + `CREATE`, re-`REVOKE` y `COMMENT`; sigue interna. El backend viejo llama con cinco argumentos posicionales y sigue funcionando.

*Alternativa descartada:* una función aparte. Serían dos escrituras, y una caída entre ambas perdería la 10234.

**Los dos caminos de autorización las llevan:** la respuesta de `FECAESolicitar` y la reconciliación, porque `FECompConsultar` también devuelve `Observaciones`. La rama de colisión de número, que guarda el CAE y congela, también las guarda.

**Una observación nunca puede costar un CAE.** Si la lista no se puede leer, se registra en el log y el comprobante se autoriza sin ella.

**Bloqueo por 10234.** Se deriva, no se escribe en el perfil: el camino que guarda el CAE no toma locks nuevos. `fiscal_profiles.factura_a_confirmada_at` lo pone el servidor cada vez que el usuario guarda su modalidad, aunque elija la misma. Una A se bloquea con `invoice_a_habilitation_pending` si ese perfil tiene, en su ambiente actual, una A autorizada con 10234 y `arca_observado_at` posterior a esa confirmación. Lo controlan el plan y `rpc_emit_pending_cae`. La B no se bloquea. Si ya había otra A en la cola, sale: el bloqueo alcanza a las emisiones nuevas.

**Qué ve el usuario.** El CAE llega en segundo plano, así que las observaciones aparecen cuando el comprobante pasa a autorizado, en el resultado de la emisión y en `FiscalInvoiceSummary` (`/ventas`, `/ventas/ordenes`). La 10234 dice: «ARCA autorizó esta Factura A, pero indica que tu habilitación de comprobantes está pendiente. Hay que anularla con una nota de crédito: por ahora se hace desde ARCA, en «Comprobantes en línea».», con enlace a `/configuracion/fiscal`. Ahí se explica que confirmar la modalidad vuelve a habilitar la A y que antes hay que resolver el trámite en ARCA.

**Factura C.** Las observaciones se guardan para cualquier tipo. Los avisos se muestran sólo en A y B, para que el monotributista no vea cambios; las alertas (10234 y 10238) se muestran en cualquier factura, también C, porque una orden de anular no se puede esconder. En las notas de crédito no se muestra nada.

**Hallazgo de homologación (2026-12-31).** Una Factura A a un cliente cuyo CUIT tenía dígito verificador válido pero no existe en el padrón salió **autorizada** (con CAE) con la observación 10238, que la app mostraba como un aviso genérico. Ahora es alerta: «ARCA autorizó esta factura, pero avisa que el CUIT del cliente no existe en sus registros. Hay que anularla con una nota de crédito: por ahora se hace desde ARCA, en «Comprobantes en línea». Corregí el CUIT del cliente antes de volver a facturarle.», con el formulario del cliente en el lugar (o un enlace a `/clientes` si la pantalla no conoce al cliente). Que una factura emitida por web service se pueda anular desde «Comprobantes en línea» **no está verificado en fuente oficial**: lo confirma el contador. No se agrega bloqueo de nuevas emisiones a ese cliente ni consulta previa al padrón (quedan para decisión del PO).

### D17 — Credenciales de plataforma por ambiente

**Problema.** `PlatformCredentialProvider` leía un solo juego de variables y el `ambiente` del comprobante sólo elegía las URLs. Un perfil en `homologacion` intentaba entrar al WSAA de homologación con el certificado de producción y fallaba siempre: la A y la B no se podían probar desde la app.

**Decisión (PO, 2026-12-30).** Un segundo juego de variables de entorno: `AFIP_PLATFORM_CERT_HOMO`, `AFIP_PLATFORM_KEY_HOMO`, `AFIP_PLATFORM_CUIT_HOMO`. El juego sin sufijo es el de producción.

- La credencial se elige **sólo** por `CAERequest.ambiente`, sin fallback en ninguna dirección. Pedir certificado, clave o CUIT exige el ambiente.
- Si falta el juego del ambiente, el adapter falla antes de la marca previa y sin red (`PLATFORM_CREDENTIALS_MISSING`, misma semántica que `WSFE_ERROR`: reintento con backoff). El mensaje nombra ambiente y variables.
- Un comprobante marcado sigue yendo sólo a la reconciliación; sin credencial devuelve `unknown` y la marca se conserva.
- La cache del ticket de acceso ya se separaba por `{cuit}:wsfe:{ambiente}`.
- Gate de la factory: adapter real si hay **algún** juego completo; stub sólo si no hay ninguno. Los dos guards «el stub nunca opera en producción» no cambian.

| Llamador | Qué juego usa |
|---|---|
| `wsfe_adapter.py` (firma, cache, emisión, reconciliación, mensaje de delegación) | El del `ambiente` del comprobante |
| `adapter_factory.py` | Ninguno: sólo pregunta si hay algún juego (real vs stub) |
| `cae_relay_processor.py` | Ninguno. El mensaje del guard de producción sigue nombrando las variables de producción |
| `fiscal_profile_service.py` (CUIT del representante que se muestra) | El del `ambiente` del perfil; si falta, no muestra ninguno |
| `routers/fiscal.py` (cron del relay) | Ninguno: arma el adapter y éste elige por comprobante |
| `scripts/backfill_fecha_comprobante.py` | Igual que el cron |

*Alternativas descartadas:* reusar el certificado de producción (ARCA no lo reconoce en homologación); certificado por cuenta en el bucket (deprecado desde la delegación, y suma secretos por cuenta).

### D18 — Producción cerrada también en el envío

**RETIRADO el 2026-12-31** (tarea 11.0d, paso 1). El guard ya no está en el relay: desde D19 el comprobante guarda su ambiente y ninguna A o B puede nacer en `produccion` mientras D14 siga cerrado. Una A o B se envía y se reconcilia igual que una C; el guard del stub (G2) no cambia. Lo que sigue describe cómo fue.

**Hueco.** D14 sólo se controla al emitir. `rpc_fiscal_document_claim_pending` devuelve el ambiente **actual** del perfil (`emisor_snapshot` se escribe recién al autorizar). Un RI podía pasar el perfil a `homologacion`, emitir una A o B que queda `pending_cae`, volver a `produccion`, y el relay la mandaba a ARCA producción: una factura real antes del PR C.

**Guard.** `CAERelayProcessor.process_document`, único lugar del backend que envía o reconcilia: con `ambiente = 'produccion'` y tipo `factura_a` o `factura_b` no se llama al adapter, ni `request_cae` ni `reconcile_submitted`, sea el real o el stub. Se evalúa antes que el guard del stub (G2) y que la reconciliación, sin delegar en ellos. Sin marca: `RI_PRODUCTION_NOT_ENABLED`, reintento con backoff y `rejected` en el tope. Con marca: reintento y, en el tope, congelado; nunca `rejected`. La Factura C no cambia.

**Desde 11.0 (D19)** el ambiente queda fijado al emitir, el hueco está cerrado para todos los tipos y este guard es redundante (ningún A o B puede nacer en `produccion` mientras D14 siga cerrado). Se retira en el PR C: quitarlo es código del backend y va con la apertura.

Desde la apertura (`20261103000001`) sí nacen A y B en `produccion`: el envío va al ambiente guardado en el comprobante (D19), así que el hueco que cubría este guard sigue cerrado.

### D19 — El comprobante guarda su ambiente (11.0a)

**Problema.** `fiscal_documents` no tenía ambiente propio. `rpc_fiscal_document_claim_pending` devolvía el del perfil al reclamar, así que un `pending_cae` se enviaba y se reconciliaba en el ambiente vigente en ese momento: una Factura C de homologación salía real si el perfil pasaba a producción antes del envío, y un envío marcado en producción se reconciliaba contra homologación (ARCA respondería «no existe» sobre un comprobante real). `rpc_fiscal_document_authorize` además congelaba en `emisor_snapshot.ambiente` el del perfil.

**Decisión (PO, 2026-12-31), para todos los tipos.** Migración `20261099000001_fiscal_documento_ambiente`:

1. `fiscal_documents.ambiente text`, con `CHECK` de valores y `CHECK (status <> 'pending_cae' OR ambiente IS NOT NULL)`.
2. Backfill antes de los `CHECK`: desde `emisor_snapshot->>'ambiente'` si es válido; los `pending_cae` (marcados y congelados incluidos), el ambiente actual del perfil; los terminales sin foto quedan NULL («no registrado», no se inventa). No produce efectos: los disparadores de `UPDATE` de la tabla actúan sólo ante un cambio de `status`.
3. Sello: `rpc_emit_pending_cae` y `rpc_emit_subscription_payment_cae` insertan `v_profile.ambiente` (en la primera, la lectura del perfil que hasta la apertura también decidía D14). Como punto de paso obligado, `fn_fiscal_document_ambiente` completa en `BEFORE INSERT` un NULL con el del perfil y en `BEFORE UPDATE OF ambiente` rechaza cambiar un valor escrito (`P0423`, familia de conflicto de estado, 409). De NULL a un valor se permite.
4. `claim_pending` devuelve `fd.ambiente` en la misma columna: misma firma, sin `COALESCE` al perfil.
5. `authorize` congela en `emisor_snapshot.ambiente` el del comprobante.

El relay procesa siempre la fila reclamada, así que credenciales (D17), guard del stub y reconciliación siguen al comprobante sin tocar el backend. No cambia ninguna firma: las dos combinaciones de despliegue (base nueva con backend viejo y al revés) son seguras.

**Entró después (tarea 11.0c, 2026-12-31, con la columna ya en producción).** `_fiscal_invoice_a_block` (migración `20261102000001`), su espejo `fiscal_profile_repository.get_by_account_id` y las tres lecturas del repositorio usan la columna, sin respaldo en el perfil. Un comprobante con `ambiente` NULL no cuenta para el bloqueo por la 10234 en ningún ambiente, y el backfill de fechas no lo consulta: lo informa como `ambiente_unknown`.

*Alternativas descartadas:* leer el ambiente del perfil con lock al enviar (no congela nada: sigue siendo estado mutable); `COALESCE` al perfil en el relay (respaldo silencioso que reabre el hueco); exigir la columna en cada `INSERT` sin disparador (rompe las fixtures de cinco gates y deja sin cubrir caminos futuros); quitar D18 ahora (ventana de despliegue).

### D20 — La Factura A por el camino directo (11.0b a)

Sólo dentro de la rama RI de `rpc_emit_pending_cae`: la Factura A exige `p_receptor_address` no vacío (`receptor_address_required`), y con `p_client_id` y DocTipo 80 o 96 el número tiene que ser el del cliente, normalizado como en `_fiscal_sale_invoice_plan` (`receptor_document_mismatch`), en A y en B. Ambos `P0422`. El plan ya cumplía las dos reglas, así que sólo la llamada directa puede verlos. La rama de Factura C no cambia.

### D21 — La confirmación de la modalidad la fecha el servidor (11.0b b)

`fn_fiscal_profile_factura_a_confirmada` (`BEFORE INSERT OR UPDATE OF factura_a_confirmada_at`): un valor no nulo en un `INSERT`, o distinto del anterior, se reemplaza por la hora del servidor; NULL se permite; un valor que no cambia no se toca. El upsert del backend no cambia.

Usa `clock_timestamp()` y no `now()`: la fecha se compara contra `arca_observado_at`, que es `clock_timestamp()`. Con `now()` (inicio de la transacción), confirmar y observar dentro de una misma transacción quedan desordenados y el gate de A1 (bloque 11, «confirmar desbloquea») falla (`evidence/d21-con-now-rojo.log`).

*Alternativa descartada:* privilegios por columna más una RPC `SECURITY DEFINER` para confirmar. Es el patrón canónico para columnas de privilegio, pero obliga a cambiar el upsert del backend y rompe las dos combinaciones de despliegue. Candidato aparte: cerrar la escritura directa de `fiscal_profiles` en general.

### D22 — La factura de un pago de suscripción exige administrador de plataforma (11.0b)

**Problema.** `rpc_emit_subscription_payment_cae` es `SECURITY DEFINER`, tiene `EXECUTE` para `authenticated` y no controlaba quién la llama; sólo el backend (`require_platform_admin`). Lo que sí frenaba por PostgREST era la numeración: `rpc_next_document_number` exige ser owner o admin de la cuenta emisora. El hueco era, entonces: un owner o admin de la cuenta emisora **que no es administrador de plataforma** podía emitir la Factura C de cualquier pago y elegir el documento del receptor (probado en rojo, `evidence/d22-rojo.log`); y cualquier usuario con sesión llegaba a leer el recibo y el control de duplicado antes del rechazo.

**Decisión (PO, 2026-12-31).** Primera sentencia de la función: `IF NOT public.is_admin()` → `P0401`. `is_admin()` es el mismo predicado que `require_platform_admin` (`profiles.role = 'admin'` del `auth.uid()`). Sin `auth.uid()` también rechaza. Firma y permisos iguales: el backend la llama con la conexión del usuario administrador. El único llamador es `POST /fiscal/documents/emit-subscription-payment`.

*Alternativa descartada:* quitar `EXECUTE` a `authenticated` y pasar el endpoint a una conexión de servicio. Obliga a cambiar el backend y rompe con el orden de despliegue.

### Notas de implementación de A2

- **Emisión y vista previa responden distinto ante el mismo `P0422`.** La emisión conserva su contrato (`P0422` → 409) y devuelve `code = invoice_data_incomplete` con la lista en `blockers`; `invoice_plan_changed` lleva su `code`. La vista previa usa el mapeo estándar (`invoice_preview_not_applicable` → 422) y devuelve los bloqueos en el cuerpo, con 200.
- **Los dos bloqueos del servicio** (`client_cuit_invalid`, `receptor_required`) viven en `services/fiscal/invoice_blockers.py`. La emisión pide la vista previa sólo si el emisor es RI; si el servicio no tiene nada que bloquear, los bloqueos de la base siguen saliendo de la RPC.
- **`observaciones` viaja sólo cuando existe**: sin ella `update_authorized` llama a la RPC con cinco argumentos, igual que antes. Un elemento ilegible se descarta solo, para no perder una 10234 que venga con él; el NUL se quita porque jsonb lo rechaza.
- **Si falla la persistencia de un aprobado observado**, los códigos quedan en el detalle del congelamiento.
- El listado de ventas y el de órdenes devuelven `fiscal_observaciones` para cualquier tipo; mostrarlas sólo en A y B es de la interfaz.

### Notas de implementación de B

- **Campo derivado `factura_a_habilitacion_pendiente`.** La spec `fiscal-profile` pide que `/configuracion/fiscal` explique el bloqueo por la 10234 y ningún endpoint lo informaba. `GET /fiscal/profile` lo calcula al leer, con el mismo predicado de `_fiscal_invoice_a_block` (interna, sin `EXECUTE` para el backend). Quien bloquea sigue siendo la base; un test de integración compara los dos. La respuesta del upsert trae `false` y la pantalla vuelve a leer el perfil.
- **`RiInvoiceDialog` es un componente aparte.** La tarea 8.2 nombra `EmitirComprobanteDialog`: ése quedó como el diálogo del monotributista, para no tocar su flujo, y sólo comparte el aviso de delegación (`DelegationNotice`).
- **409 `invoice_receptor_incomplete` en el PDF.** Una Factura A sin razón social o domicilio congelados no se imprime (RG 1415). Sólo se llega por la llamada directa a la base, el residuo anotado en la tarea 11.0b.
- **El POS no tiene botón propio.** Enlaza a `/ventas/ordenes`, y desde ahí se facturan sus ventas. El panel «Venta registrada» (`SaleCheckoutSuccess`) lo usan las conversiones de presupuesto y de remito.
- **Guardar la sección «IVA y Factura A» no confirma la modalidad.** La modalidad viaja sólo si el usuario la cambió. Mandarla siempre renovaba `factura_a_confirmada_at` al cambiar la alícuota y levantaba el bloqueo por la 10234 sin querer. Con la habilitación pendiente, la confirmación es un botón propio. El servidor no cambió: confirma cuando le llega una modalidad.

## Risks / Trade-offs

| Riesgo | Mitigación |
|---|---|
| La cuenta carga precios netos y facturamos menos IVA del debido | OQ-2 se responde antes del PR C |
| Homologación no controla la condición real del emisor. Para la B está comprobado: en junio de 2026 autorizó una con el CUIT de la plataforma, que es monotributista. Una B aprobada ahí no prueba que el emisor esté habilitado | Primera emisión real acompañada, empezando por una B |
| Para la A no se sabe: puede aprobar, aprobar con 10234 o rechazar con 10000 | Se anota lo que devuelva. Si rechaza, decide el PO (proposal, punto 4) |
| ARCA autoriza una A que después hay que anular (10234) | Pedir antes la constancia del trámite (proposal, punto 5); alerta y bloqueo de nuevas A (D16) |
| Alícuota mal cargada: factura válida con IVA equivocado | La vista previa muestra el IVA por alícuota y avisa cuántas líneas usan la de defecto |
| No hay nota de crédito en la app | Manual en ARCA; `nc-real-emision` después |
| Textos legales desactualizados | Contador, antes del PR C. Son constantes |
| Las ventas y KPIs de una cuenta RI incluyen IVA: la «ganancia» queda sobreestimada | Declarado. Candidato `iva-debito-kpis-asientos` |
| El umbral de $ 10.000.000 cambia por norma | Ya es configuración |
| La primera cuenta RI factura de golpe las ventas viejas | Salen con fecha del día de emisión, como en C. Avisarle |
| El relay usaba el ambiente **actual** del perfil (`fiscal_documents` no guardaba el de emisión) | Cerrado para todos los tipos y en los dos sentidos por D19 (11.0a). El guard D18, redundante, se retiró el 2026-12-31 |
| Los terminales anteriores sin foto del emisor quedan sin ambiente registrado | Declarado: no se inventa. No se envían (no son `pending_cae`); desde 11.0c no cuentan para el bloqueo por la 10234 y el backfill de fechas no los consulta |

## Migration Plan

0. **Opcional, según OQ-8:** hotfix que cierra la puerta directa de `rpc_emit_pending_cae`. Toma el primer número de migración libre; el PR A usa el siguiente y parte del cuerpo que deje el hotfix.
1. **PR A:** migración `20261098000001` y backend. RI sólo en homologación.
2. **PR B:** PDF y pantallas. Sin migración.
3. **Homologación** con la cuenta de prueba. Evidencias sin CUIT, nombres ni importes reales.
4. **PR C:** migración que abre producción, con el visto bueno escrito del PO.
5. Primera emisión real, acompañada.

**Rollback:** volver a cerrar producción es una migración de una línea y no afecta lo emitido. Las columnas son aditivas. Las funciones previas se guardan en `supabase/migrations_bak/`. Un comprobante autorizado nunca se deshace desde la app.

## Open Questions

Las ocho están en `proposal.md`, con recomendación.
