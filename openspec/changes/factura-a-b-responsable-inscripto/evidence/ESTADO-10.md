# Estado del grupo 10: homologación de Factura A y B

Fecha: 2026-12-31. Rama: `opsx/factura-a-b-responsable-inscripto-apply-homologacion`.

Todo se probó contra el ambiente de **homologación** de ARCA: ningún comprobante tiene validez fiscal y los
importes que aparecen acá son inventados.

## Resultado

- Los catálogos de ARCA coinciden con los del código.
- Los cuatro comprobantes de prueba quedaron autorizados y ARCA los guarda con los mismos datos que la base.
- La sonda dio **114 coincidencias, 0 diferencias, 0 sin comparar y 0 errores** (salida 0).
- Falta leer un QR con un lector real, abrir un PDF (10.4b) y las respuestas pendientes (10.6).

## Cómo se probó

| Qué | Dónde está |
|---|---|
| Sonda de sólo lectura (usa el acceso del adaptador del relay) | `scripts/fiscal/sonda-arca-homologacion.py` (movida por `receptor-condiciones-iva-restantes`) |
| Autoprueba sin red, en rojo y en verde | `sonda-arca-autoprueba-rojo.log`, `sonda-arca-autoprueba.log` |
| Corrida contra homologación, 2026-12-31 21:05:39 UTC | `sonda-arca-homologacion-salida.log` |
| Control por mutación del test del QR de la B con DNI | `qr-b-dni-mutacion-rojo.log` |

La sonda sólo llama a `FEParamGet*` y a `FECompConsultar`. Compara CUIT, documento y CAE por hash con sal y
no los escribe.

## 10.1: certificado y cuenta de prueba

Hechos observados por el orquestador (no surgen del registro de la sonda). Los pasos los hizo el PO.

- Se generó en WSASS un certificado de homologación nuevo (vence el 2028-12-30) y la autorización del
  servicio `wsfe`.
- Se cargaron en Render `AFIP_PLATFORM_CERT_HOMO`, `AFIP_PLATFORM_KEY_HOMO` y `AFIP_PLATFORM_CUIT_HOMO`
  (design D17). Verificado sin mostrar valores: las tres están, certificado y clave están bien formados, la
  clave no tiene contraseña, son par y el CUIT configurado es el del certificado. Deploy vivo y `/health` en 200.
- La cuenta de pruebas quedó como Responsable Inscripto, en homologación, punto de venta 1 y Factura A «sin
  leyenda», con tres clientes y dos productos (21 % y 10,5 %), rotulados como prueba.
- **Desvío**: no había a mano el CUIT de un Responsable Inscripto real, así que ese cliente lleva un CUIT
  inventado con dígito verificador válido.

## 10.2: catálogos

Del registro de la sonda: 26 controles, todos en orden.

- El código entre sí: la asignación alícuota a id de `_fiscal_sale_invoice_plan` es la de producción (literal y
  md5 del cuerpo), y coincide con la de `_fiscal_iva_breakdown_error`, los dos CHECK de la base,
  `IVA_RATES` y las opciones de la pantalla.
- `FEParamGetTiposIva`: 2,5 %, 5 %, 10,5 %, 21 % y 27 % con los ids del código, todos vigentes. El código no
  usa el id 3 (0 %).
- `FEParamGetCondicionIvaReceptor`: Responsable Inscripto (1) y monotributista (6) admiten clase A; exento (4)
  y consumidor final (5), clase B. Las clases vienen como `A/ALEY/C`; en las consultas por A, B y C no aparece
  la clase M, coherente con la RG 5762/2025.
- `FEParamGetTiposCbte` y `FEParamGetTiposDoc`: los siete tipos de comprobante del código y los documentos 80,
  96 y 99 existen y están vigentes.

## 10.3: emisiones

Hechos observados por el orquestador: los emitió él desde la app de producción, con la sesión del PO y a su
pedido; los CUIT y el DNI los tipeó el PO. Los cinco escenarios se cubrieron con cuatro comprobantes, todos
`authorized` con `ambiente = 'homologacion'`, igual a la foto del emisor.

| Etiqueta | Escenario | Receptor (DocTipo) | Alícuotas | Total de prueba | Observación de ARCA | Intentos previos fallidos |
|---|---|---|---|---|---|---|
| B-0003 | Factura B a consumidor final | sin identificar (99) | 21 % | 1.210 | ninguna | 0 |
| A-0001 | Factura A a monotributista | CUIT (80) | 21 % | 1.210 | 10217 | 0 |
| B-0004 | Factura B con DNI | DNI (96) | 21 % | 1.210 | ninguna | 0 |
| A-0002 | Factura A a «Responsable Inscripto», dos alícuotas | CUIT inventado (80) | 21 % y 10,5 % | 2.315 (neto 2.000, IVA 210 + 105) | 10238 | 2 |

- B-0003 se emitió minutos antes de que la migración `20261099000001` llegara a producción: su columna
  `ambiente` la completó el backfill desde la foto del emisor. Las otras tres la sellaron al emitir.
- **Numeración.** ARCA ya tenía dos Facturas B de ese punto de venta (de una validación de homologación de
  junio). La secuencia local iba en 1 y la primera B salió con el 3: el relay tomó el número de ARCA. Las A
  salieron 1 y 2.
- **10217** (A a monotributista): la app la muestra como aviso y el PDF imprime la leyenda del crédito fiscal.
  Para el contador: ARCA la redacta como «Procedimiento permanente de transición al Régimen General» y el PDF
  imprime el texto de la RG 5003/2021.
- **10238** (A al CUIT inventado): ARCA autoriza igual y avisa que el CUIT receptor no existe y que hay que
  anular con nota de crédito. Es consecuencia del desvío de 10.1, no un defecto. Desde #725 la app la muestra
  como alerta y permite corregir el cliente.
- **WSAA.** A-0002 falló dos veces con «El CEE ya posee un TA valido para el acceso al WSN solicitado» (se
  pidió 2,5 minutos después de B-0004) y se autorizó sola unos 10 minutos más tarde. Causa: el relay pide un
  ticket nuevo en cada emisión. En producción no pasó nunca (68 Facturas C, 24 a menos de 10 minutos de la
  anterior, 0 reintentos). Change propuesto: `v31-wsaa-ticket-cache` (#722).

## 10.4: verificación

**Del registro de la sonda** (88 controles, 22 por comprobante, todos en orden): tipo, punto de venta, número,
fecha, concepto, moneda, importes, alícuotas, documento, condición del receptor, resultado, CAE, vencimiento
y observaciones. ARCA sí devuelve `CondicionIVAReceptorId` y las observaciones en `FECompConsultar`. ARCA
tiene los cuatro números con nuestros CAE.

**PDF y QR**, observado por el orquestador:

- B-0003: leyó su texto: «(HOMOLOGACION)», la marca «COMPROBANTE DE PRUEBA - SIN VALIDEZ FISCAL», el CAE y el
  bloque de Transparencia Fiscal con el IVA de 210.
- A-0001 y A-0002: vio capturas enviadas por el PO: letra A código 001, bloque del receptor, precios netos con
  columna de alícuota, la leyenda en la A a monotributista, las dos alícuotas en A-0002, QR y CAE.
- **B-0004: no se abrió su PDF.**
- El QR estaba presente en los PDF mirados. **Ningún lector lo leyó.**

## 10.5: no ocurrió

Homologación autorizó A y B para el emisor: sin rechazo 10000 y sin la 10234 de habilitación pendiente.
Límite: homologación no controla la condición real del emisor; eso recién se ve en producción con la primera
cuenta Responsable Inscripto (tarea 11.6).

## Hallazgos (ninguno bloquea)

1. **Condiciones de IVA sin mapear.** ARCA admite clase A para 13 (Monotributista Social) y 16 (Monotributo
   Trabajador Independiente Promovido), y clase B para 7, 8, 9, 10 y 15. El código no las contempla: el
   formulario de cliente ofrece cuatro condiciones (`frontend/lib/constants.ts`, `IVA_CONDITION_OPTIONS`, usado
   por `frontend/components/forms/client-form.tsx`). Candidato `receptor-condiciones-iva-restantes`.
2. **El id 3 (0 %) no se usa**: es el candidato `iva-exento-no-gravado` de la tarea 12.2.
3. **La reconciliación adopta el CAE sin comparar importe ni receptor** (`_reconcile_marked_document`). Dentro
   de la app lo cubren los índices únicos `fiscal_documents_submit_mark_uq` y
   `fiscal_documents_authorized_number_uq` (por punto de venta, dos comprobantes locales no quedan con el mismo
   número) y, entre cuentas con el mismo CUIT, el disparador que impide activar el mismo punto de venta. Queda
   sin cubrir otro sistema que facture por web services en el mismo punto de venta. Es un endurecimiento
   candidato (`reconciliacion-verifica-comprobante`), no un defecto confirmado.
4. **Cobertura del QR.** Había tests del QR de la A con CUIT y de la B sin identificar, pero ninguno de la
   **B con DNI**. Se agregó `test_el_qr_a_consumidor_final_con_dni`; como el comportamiento ya existía, se probó
   por mutación que no es vacío.

## Qué falta del grupo 10

- **10.4b** (PO, un minuto): leer un QR con un lector real y abrir el PDF de B-0004.
- **10.6** (PO): respuestas de la cuenta Responsable Inscripto y del contador.
- Opcional: repetir la A con el CUIT de un Responsable Inscripto real.
