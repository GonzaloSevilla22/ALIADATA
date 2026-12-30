# Factura A y B para emisores Responsables Inscriptos

**Governance: CRÍTICO** (emisión fiscal real ante ARCA). Este PR contiene sólo artefactos. No se escribe código hasta que el PO apruebe este proposal.

## Why

Hoy la plataforma sólo emite Factura C. La función que factura una venta rechaza al emisor Responsable Inscripto (RI) con `P0401 ri_not_supported`. La primera cuenta RI ya delegó Facturación Electrónica en ARCA y no puede facturar hasta que esto salga.

Medido en producción el 2026-12-30 (sólo conteos):

| Qué | Resultado |
|---|---|
| Comprobantes emitidos | 74 Factura C autorizadas, 1 rechazada. Ninguna A ni B |
| Perfil fiscal de la primera cuenta RI | **Ya está cargado y completo**, en `produccion`, con delegación marcada y 1 punto de venta (el pedido decía que todavía no) |
| Ventas de esa cuenta sin facturar | 12 órdenes confirmadas |
| Clientes de esa cuenta | 10: 6 RI (1 sin razón social), 3 monotributistas, 1 sin datos. Ninguno tiene domicilio cargado |
| Alícuota de IVA en `products` | **No existe la columna** |
| `iva_rate_snapshot` en líneas | NULL en todas (1.614 de venta, 398 de orden, 42 de presupuesto) |

Tres piezas que se daban por hechas están mal o incompletas:

1. **La regla de tipo está escrita al revés para monotributistas.** `resolve_invoice_type` y la spec dicen RI → monotributista = B. ARCA exige A y rechaza B (código 10243). Hoy nadie usa esa función.
2. **El desglose de IVA admite una sola alícuota.** Una venta con productos al 21 % y al 10,5 % no se puede representar.
3. **`rpc_emit_pending_cae` acepta el tipo que le pase quien la llama.** Tiene `EXECUTE` para `authenticated`: abrir RI sólo en la función de arriba dejaría esta puerta sin control.

## What Changes

- **Tipo correcto.** Emisor RI: A a RI y monotributistas; B a consumidor final, exento y sin datos. Monotributista y exento siguen en C.
- **IVA por alícuota.** Alícuota por producto, con una alícuota por defecto de la cuenta. Los precios se tratan como **finales, IVA incluido**: la factura vale lo que se cobró. Neto + IVA da el total exacto, al centavo.
- **Control antes de emitir.** Si falta el CUIT, la condición de IVA, la razón social o el domicilio del cliente, la app lo dice y ofrece corregirlo. No se reserva número ni se llama a ARCA.
- **Vista previa.** El usuario RI ve la letra, el neto, el IVA por alícuota, el total y el receptor antes de confirmar. Sale del mismo cálculo que emite.
- **Observaciones de ARCA.** ARCA puede autorizar un comprobante y observarlo. Hoy eso se descarta; pasa a guardarse y mostrarse. Si avisa que la habilitación para Factura A está pendiente (10234), la app alerta y frena nuevas A.
- **PDF de A y B.** A discrimina IVA. B muestra precios finales y el bloque de Transparencia Fiscal (Ley 27.743).
- **Guard en el punto de paso.** `rpc_emit_pending_cae` valida tipo, emisor, receptor y desglose sin depender de quien la llama.
- **Apertura por ambiente.** RI se habilita primero sólo en homologación. Producción se abre en un PR aparte, después de tu visto bueno.
- **Fuera de este change: notas de crédito A/B** (ver OQ-1).

El monotributista no ve ningún cambio y su Factura C sale igual que hoy.

## Superficie frontend

No hay pantalla ni entrada de menú nueva. Se llega por las que ya existen:

| Ruta | Qué cambia para una cuenta RI |
|---|---|
| `/ventas` y `/ventas/ordenes` | «Facturar» abre la vista previa (hoy muestra «Facturación A/B no disponible aún»). El comprobante autorizado muestra las observaciones de ARCA |
| `/ventas/pos`, presupuesto → venta, remito → venta | El panel «Venta registrada» usa el mismo botón y la misma vista previa |
| `/productos` | Campo «Alícuota de IVA» en el alta y la edición |
| `/clientes` | Campo «Domicilio fiscal» en Datos fiscales (visible para todas las cuentas) |
| `/configuracion/fiscal` | Sección «IVA y Factura A»: alícuota por defecto y qué Factura A te habilitó ARCA |

Se verifica en desktop y mobile, tema claro y oscuro.

## Capabilities

### New Capabilities
- `product-iva-rate`: alícuota de IVA del producto y cómo se resuelve para cada línea.
- `fiscal-invoice-preview`: plan único de facturación, vista previa y control de datos antes de emitir.

### Modified Capabilities
- `afip-fiscal-document`: regla de tipo, desglose multialícuota, guard en `rpc_emit_pending_cae`, apertura por ambiente, observaciones de ARCA.
- `fiscal-invoice-print`: PDF de Factura A y B.
- `fiscal-profile`: alícuota por defecto, modalidad de Factura A y su confirmación.
- `client-fiscal-identity`: domicilio fiscal del cliente.
- `document-snapshots`: la alícuota se congela en el comprobante al emitir, no en la línea al vender.

## Impact

- **Base:** migración desde `20261098000001`. Columnas nuevas en `products`, `clients`, `fiscal_profiles` y `fiscal_documents`; `rpc_emit_sale_invoice`, `rpc_emit_pending_cae`, `rpc_fiscal_document_claim_pending` y `rpc_fiscal_document_authorize` reescritas desde su cuerpo vivo; vista `v_products_with_stock` con una columna al final.
- **Backend:** `backend/services/fiscal/` (resolver, puerto, adapter, relay, PDF), `sales_orders`, `products`, `clients`, `fiscal`.
- **Frontend:** `EmitInvoiceButton`, `EmitirComprobanteDialog`, `FiscalInvoiceSummary`, formularios de producto y cliente, `FiscalSettings`.
- **Sin cambios:** `_c29_confirm_order_core` (bloque fiscal con sign-off propio), `rpc_emit_subscription_payment_cae`, numeración, marca previa, reconciliación y stub.
- **Tres PRs de apply** (más un hotfix previo si se acepta OQ-8): A (base y backend, sólo homologación), B (PDF y pantallas), C (abre producción).

## Qué necesito del PO

**Para probar en homologación (antes del PR C):**

1. **Certificado de homologación.** Confirmame si el de la plataforma sigue vigente. Si venció, hay que regenerarlo en WSASS (homologación) y cargarlo donde está el actual. No me lo pases por chat.
2. **Una cuenta de prueba** en la app con perfil fiscal: ambiente `homologacion`, condición «Responsable Inscripto», CUIT de la plataforma y un punto de venta que ninguna otra cuenta con ese CUIT tenga activo (la app lo rechaza si se repite).
3. **Tres clientes de prueba** en esa cuenta: un RI y un monotributista con CUIT válido y activo, y un consumidor final. ARCA exige que el CUIT receptor exista en su padrón: uno inventado no sirve.
4. **Aceptar un riesgo.** Homologación no controla la condición real del emisor en la Factura B: en junio de 2026 autorizó una con el CUIT de la plataforma, que es monotributista. **Lo que no sabemos es qué hace con la A.** Puede aprobarla, aprobarla con la observación 10234 (habilitación pendiente) o rechazarla. Si la rechaza, hace falta un CUIT RI con acceso a homologación, o una primera factura real controlada con la primera cuenta RI. Esa decisión sería tuya.

**Para preguntarle a la primera cuenta RI (antes del PR C):**

5. **Qué Factura A le habilitó ARCA**: sin leyenda, «Pago en CBU informada» u «Operación sujeta a retención». Lo ve en ARCA, en el trámite de habilitación de comprobantes. **Y que confirme que presentó ese formulario**: si está pendiente, ARCA puede autorizar la Factura A y después exigir que se anule.
6. **Que su punto de venta sea del tipo «Web Services»** y no «Comprobantes en línea». Si no lo es, ARCA rechaza todo (10005).
7. **Si los precios que carga en la app son finales o netos.** Es la pregunta que más cambia el resultado (OQ-2).
8. **Qué alícuota lleva cada producto**, si alguno no es 21 %.
9. Que cargue el **domicilio fiscal** de sus clientes RI y monotributistas, y la razón social que falta.

**Para el contador (antes del PR C):**

10. Los textos legales impresos: leyenda de Factura A a monotributista (proponemos la de la RG 1415, art. 15; el web service de ARCA usa otra redacción) y bloque de Transparencia Fiscal (design D10).

## Open Questions

Con un «dale» quedan todas por la recomendada.

**Respuesta (2026-12-30).** El PO aprobó el proposal con OQ-1 a OQ-7 por la opción recomendada, así que design y specs no cambian. **OQ-8: el hotfix previo no se hace por ahora.** Es una decisión del orquestador informada al PO, porque el primer PR de apply (A1) trae el mismo cierre (design D7 y D14) y arranca de inmediato; el grupo 0 de `tasks.md` se saltea.

**Credenciales por ambiente (2026-12-30).** El PO aprobó un segundo juego de variables de entorno para el certificado de homologación (`AFIP_PLATFORM_CERT_HOMO`, `AFIP_PLATFORM_KEY_HOMO`, `AFIP_PLATFORM_CUIT_HOMO`), sin fallback entre ambientes (design D17).

| # | Pregunta | Recomendación |
|---|---|---|
| OQ-1 | ¿Las notas de crédito A/B entran acá? | **No.** Hoy no existe nota de crédito fiscal ni para Factura C. Van en `nc-real-emision`, para A, B y C juntas, como change siguiente. Mientras tanto se emiten en ARCA, «Comprobantes en línea» |
| OQ-2 | ¿Los precios son finales o netos? | **Finales (IVA incluido).** Es lo que hoy se cobra y se registra. Si la cuenta carga netos, no hay que abrirle producción hasta resolverlo: facturaríamos menos IVA del debido |
| OQ-3 | ¿Qué alícuota lleva un producto sin alícuota cargada? | **La de la cuenta, que nace en 21 %.** La vista previa avisa cuántas líneas la usan |
| OQ-4 | ¿Qué modalidades de Factura A se emiten? | **Sólo «sin leyenda».** Con otra modalidad la A se bloquea con un mensaje claro; la B funciona igual |
| OQ-5 | ¿Falta de domicilio bloquea la Factura A? | **Sí.** La RG 1415 lo exige. La alternativa es avisar y emitir igual: ARCA no lo valida |
| OQ-6 | ¿Y un cliente con CUIT pero sin condición de IVA? | **Bloquear.** De ese dato depende la letra. Adivinar puede dar una factura inválida |
| OQ-7 | ¿Productos exentos o no gravados? | **Fuera.** Sólo alícuotas gravadas. La pantalla lo aclara |
| OQ-8 | ¿Cerramos ya la puerta directa con un hotfix chico, o esperamos al PR A? | **Hotfix ya, con tu aprobación explícita (CRÍTICO).** Hoy un RI podría emitir una A o B real llamando a la API directamente, sin vista previa, PDF ni nota de crédito. Ninguna pantalla lo hace y sólo afecta a su propia cuenta. El hotfix hace que `rpc_emit_pending_cae` rechace al emisor RI y todo tipo distinto de Factura C, con el mismo `ri_not_supported` de hoy |
