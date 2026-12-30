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
| `rpc_fiscal_document_authorize` | `643636397071edd6b5e548c14c339aae` | No se toca |
| `rpc_emit_subscription_payment_cae` | `a74f516057f5346fe88d8ba026f918d8` | No se toca |

El apply los vuelve a leer antes de escribir SQL. Si alguno cambió, parte del cuerpo nuevo.

### Restricciones que no se negocian

1. Marca previa (`arca_requested_number` + `cae_submit_started_at`, en su propia transacción) antes de todo `FECAESolicitar`. Todo reintento pasa por `FECompConsultar`. Un envío no confirmado se congela.
2. El stub de WSFE nunca opera con `ambiente='produccion'` (dos capas).
3. Orden de locks: `sales` → `sales_orders` → `fiscal_documents`. La emisión sólo **lee** `sales`.
4. `fiscal_documents` y `document_sequences` sin escritura directa por PostgREST.
5. La Factura C del monotributista no cambia: misma fila, mismo pedido a ARCA, mismo PDF.

## Goals / Non-Goals

**Goals:** Factura A y B con CAE real desde los dos caminos; IVA exacto por alícuota; error claro antes de emitir; PDF válido; apertura gradual.

**Non-Goals:**
- Notas de crédito y débito A/B (D12).
- Factura A con leyenda de retención (código 51) o de pago en CBU (D9).
- Factura de Crédito Electrónica MiPyME. ARCA la sugiere con la observación 10188, que no rechaza.
- Operaciones exentas o no gravadas, alícuota 0 %, percepciones, moneda extranjera.
- Libro IVA, asiento con IVA débito fiscal, KPIs netos de IVA. Las ventas se siguen registrando por el importe cobrado.
- Alícuota en el importador CSV de productos.

## Fuentes de ARCA

| Tema | Fuente |
|---|---|
| Letra según emisor y receptor | [ARCA, Régimen general, comprobantes](https://www.arca.gob.ar/facturacion/regimen-general/comprobantes.asp) |
| Validaciones del servicio | [Manual WSFEv1 v4.8](https://www.arca.gob.ar/ws/documentacion/manuales/manual-desarrollador-ARCA-COMPG.pdf) |
| Modalidades de Factura A | [RG 5762/2025](https://www.argentina.gob.ar/normativa/nacional/norma-417981/texto), vigente desde 2025-12-01 |
| Factura A a monotributista | [RG 5003/2021](https://biblioteca.afip.gob.ar/dcp/REAG01005003_2021_05_31) |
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
- `lineas` va al PDF de la A. El residuo de redondeo cae en la última línea de cada alícuota, así suman igual que el total.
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

La RG 5762/2025 define tres: sin leyenda, «PAGO EN CBU INFORMADA» (mismo código 1, con leyenda) y «OPERACIÓN SUJETA A RETENCIÓN» (código 51). ARCA rechaza la que no corresponde (10000), y una A emitida sin estar habilitado hay que anularla con nota de crédito, que la app no puede hacer.

`fiscal_profiles.factura_a_modalidad` guarda la respuesta, sin valor por defecto. Esta versión emite sólo `sin_leyenda`. Sin respuesta o con otra modalidad, la A se bloquea; la B no depende de esto.

### D10 — PDF

El modelo puro (`build_invoice_view`) decide; el render dibuja. `PRINTABLE_TYPES` suma A y B.

| | Factura A (COD. 001) | Factura B (COD. 006) |
|---|---|---|
| Líneas | Precio y subtotal netos, alícuota | Precio y subtotal finales |
| Totales | Neto gravado, IVA por alícuota, total | Total |
| Emisor | «IVA RESPONSABLE INSCRIPTO» | Igual |
| Receptor | Razón social, domicilio, CUIT, condición | «A CONSUMIDOR FINAL», o sus datos si está identificado |
| Leyenda | Si el receptor es monotributista | Bloque de Transparencia Fiscal |

**Bloque de la B:** título «Régimen de Transparencia Fiscal al Consumidor (Ley 27.743)», «IVA Contenido» con el importe y «Otros Impuestos Nacionales Indirectos» en $ 0,00.

**Leyenda de la A a monotributista.** Hay dos redacciones. El manual WSFEv1 vigente (observación 10217) dice «…sólo podrá ser computado a efectos del Procedimiento permanente de transición al Régimen General»; la RG 5003 cita el Régimen de Sostenimiento e Inclusión Fiscal de la Ley 27.618. Se propone la del manual, por ser la más reciente. **La confirma el contador antes del PR C.**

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

### D15 — Verificación

1. **Gate SQL** `test_factura_ab_responsable_inscripto.sql`, que **ejecuta** la emisión: A, B, multialícuota, venta manual promovida, orden del POS, cada bloqueo, el guard llamado directo, el cierre de producción, otra cuenta y una C comparada campo por campo con la de hoy.
2. **Integración** (`pytest -m "integration and not arca"`): vista previa y emisión por HTTP contra Postgres real, y el relay con un cliente SOAP falso que captura el pedido y aplica las validaciones de D5.
3. **PDF:** golden nuevos de A y B. Los de C, intactos.
4. **Homologación:** B a consumidor final, B con DNI, A a RI, A a monotributista, y una con dos alícuotas. Se comprueba CAE, número, `FECompConsultar` contra lo enviado y QR. También las consultas de sólo lectura `FEParamGetTiposIva` y `FEParamGetCondicionIvaReceptor` contra nuestros catálogos.

## Risks / Trade-offs

| Riesgo | Mitigación |
|---|---|
| La cuenta carga precios netos y facturamos menos IVA del debido | OQ-2 se responde antes del PR C |
| Homologación no controla la condición real del emisor: pasa ahí y falla en producción | Primera emisión real acompañada, empezando por una B |
| Homologación sí la controla y no tenemos CUIT RI | Decisión del PO (proposal, punto 4) |
| Alícuota mal cargada: factura válida con IVA equivocado | La vista previa muestra el IVA por alícuota y avisa cuántas líneas usan la de defecto |
| No hay nota de crédito en la app | Manual en ARCA; `nc-real-emision` después |
| Textos legales desactualizados | Contador, antes del PR C. Son constantes |
| Las ventas y KPIs de una cuenta RI incluyen IVA: la «ganancia» queda sobreestimada | Declarado. Candidato `iva-debito-kpis-asientos` |
| El umbral de $ 10.000.000 cambia por norma | Ya es configuración |
| La primera cuenta RI factura de golpe las ventas viejas | Salen con fecha del día de emisión, como en C. Avisarle |

## Migration Plan

1. **PR A:** migración `20261098000001` y backend. RI sólo en homologación.
2. **PR B:** PDF y pantallas. Sin migración.
3. **Homologación** con la cuenta de prueba. Evidencias sin CUIT, nombres ni importes reales.
4. **PR C:** migración que abre producción, con el visto bueno escrito del PO.
5. Primera emisión real, acompañada.

**Rollback:** volver a cerrar producción es una migración de una línea y no afecta lo emitido. Las columnas son aditivas. Las funciones previas se guardan en `supabase/migrations_bak/`. Un comprobante autorizado nunca se deshace desde la app.

## Open Questions

Las siete están en `proposal.md`, con recomendación.
