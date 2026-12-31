# CUIT del cliente: freno, padrón de ARCA y aviso

**Governance: CRÍTICO** (decide si una factura sale o no hacia ARCA). Este PR contiene sólo artefactos. No se escribe código hasta que el PO apruebe este proposal, y cada entrega necesita su propia aprobación.

## Why

En la homologación del 2026-12-31 se emitió una Factura A a un cliente cuyo CUIT tiene el dígito verificador correcto pero no existe. ARCA la **autorizó con CAE** y agregó la observación 10238: el CUIT receptor no existe y hay que emitir una nota de crédito o anular la operación.

La app controla que el CUIT esté bien escrito, no que exista. Quedan tres huecos:

1. **Se puede repetir el error.** Nada impide facturarle otra vez al mismo CUIT, y cada factura nueva es otra que hay que anular a mano en ARCA: la app no emite notas de crédito (candidato `nc-real-emision`).
2. **Nos enteramos tarde.** El dato se puede consultar en el padrón de ARCA antes de emitir.
3. **El aviso llega cuando nadie mira.** El CAE se obtiene en segundo plano. Si el usuario ya cerró la pantalla, sólo ve la alerta si vuelve a abrir esa venta.

Qué hace ARCA con un CUIT que no sirve (manual WSFEv1 v4.8):

| CUIT del cliente | Factura A | Factura B individual |
|---|---|---|
| No existe | **Autoriza** y observa 10238: hay que anular | Rechaza (10015) |
| Inactivo | Rechaza (10247) | Rechaza (10247) |

El rechazo no deja nada que anular. El caso que cuesta es el autorizado con observación. La 10238 no está restringida a una clase de comprobante, así que también puede llegar en una Factura C.

Medido en producción el 2026-12-31 (sólo conteos): 68 Facturas C autorizadas, 0 observaciones guardadas (se guardan desde este diciembre), 1.310 clientes, 12 con CUIT de 11 dígitos. La Factura A y la B siguen cerradas en producción. **No hay daño que reparar.** El riesgo crece cuando se abra la A.

El fix de pantalla que muestra la 10238 como alerta (rama `fix/arca-observacion-10238-alerta`) va aparte y no es parte de este change.

## What Changes

Tres entregas. Cada una va en su PR, sirve sola y espera tu aprobación.

**Entrega A. Freno por CUIT observado.** No usa servicios nuevos de ARCA.
- Si la cuenta tiene un comprobante con CAE y observación 10238 para un CUIT, no se emite otra factura a ese CUIT. Se controla antes de reservar número, en la vista previa y en el punto por el que pasan todos los caminos.
- Se levanta solo al corregir el CUIT del cliente.
- Si el CUIT es correcto y ARCA ya lo reconoce, el dueño o un administrador lo confirma y puede seguir. Queda registrado quién y cuándo. Si ARCA vuelve a observarlo, se frena de nuevo.

**Entrega B. Verificación en el padrón de ARCA.**
- B0: prueba en homologación, sin tocar el producto. Con el resultado decidís si se sigue.
- B1: la app consulta el CUIT al guardar el cliente y con un botón «Verificar en ARCA». Guarda el resultado y ofrece completar razón social, domicilio y condición de IVA. Nunca los cambia sola.
- B2: la vista previa usa ese resultado. Sólo un «no existe» explícito frena.
- **Si ARCA no responde, tarda o contesta algo ambiguo, se avisa y se deja emitir.**
- La emisión y el envío a ARCA nunca esperan al padrón: leen el dato guardado.
- Se apaga sin deploy, por ambiente.

**Entrega C. Aviso en la campana.** Cuando ARCA autoriza con una observación que obliga a anular (10234 o 10238), el dueño recibe una notificación que lleva a Ventas. La genera un proceso aparte: el camino que guarda el CAE no cambia.

**Fuera de alcance.** Emitir notas de crédito; verificar el CUIT del emisor; verificar proveedores; verificar en lote los clientes ya cargados; usar la caché de credenciales en el envío de facturas (design D8).

## Superficie frontend

No hay pantallas ni entradas de menú nuevas.

| Dónde | Cómo se llega | Qué cambia | Entrega |
|---|---|---|---|
| Vista previa de Factura A y B | «Facturar» en `/ventas`, `/ventas/ordenes`, presupuesto o remito convertido | Bloqueo «ARCA avisó que el CUIT de este cliente no existe», con «Corregir el CUIT del cliente» y, para dueño y administrador, «El CUIT es correcto» | A |
| Factura C (sin vista previa) | El mismo botón «Facturar» | Al frenarse abre un diálogo con el mismo texto y las mismas acciones, en lugar de un aviso que desaparece | A |
| Formulario de cliente | `/clientes`, y el alta de cliente desde presupuesto, remito y vista previa | Botón «Verificar en ARCA», resultado y fecha, y propuesta de datos con «Usar estos datos» | B1 |
| Vista previa | Igual que arriba | «Verificando el CUIT en ARCA…» hasta 6 segundos; después, bloqueo, aviso o nada | B2 |
| Campana de notificaciones | Encabezado | «ARCA observó una factura: hay que anularla» → `/ventas` | C |

El interruptor del padrón no tiene pantalla: lo opera soporte con una sentencia SQL y tu OK (design D11).

Todo se verifica en desktop y mobile, en tema claro y oscuro.

## Capabilities

### New Capabilities

- `receptor-padron-check`: consulta del CUIT de un cliente en el padrón de ARCA, qué se guarda, cuándo se refresca, qué pasa si el servicio no responde y cómo se apaga.

### Modified Capabilities

- `afip-fiscal-document`: freno por CUIT observado y su salida.
- `fiscal-invoice-preview`: bloqueos y avisos del CUIT del receptor en la vista previa (capability que crea `factura-a-b-responsable-inscripto`).
- `client-fiscal-identity`: verificación y propuesta de datos en el formulario.
- `afip-platform-credential`: ticket de acceso guardado por servicio y ambiente.
- `in-app-notifications`: tipo nuevo para un comprobante observado.
- `python-backend`: cuarta categoría de endpoint que puede usar el contexto de servicio.

## Impact

- **Base.** A: tabla `fiscal_receptor_checks`, función interna `_fiscal_receptor_block`, `rpc_confirm_receptor_cuit`, y `_fiscal_sale_invoice_plan` y `rpc_emit_pending_cae` reescritas desde su cuerpo vivo. B: columnas del padrón en la misma tabla, `platform_wsaa_tickets` con servicio, `fiscal_padron_settings`; no vuelve a tocar `rpc_emit_pending_cae`. C: `_notification_from_event`, función de barrido y un `pg_cron`.
- **Backend.** `services/fiscal/` (cliente del padrón, ticket por servicio), `routers/fiscal.py`, `core/database.py`, `core/rbac.py`.
- **Frontend.** `RiInvoiceDialog`, `EmitInvoiceButton`, `client-form`, `use-sales-orders`, `NotificationBell`, `notification-routes`.
- **Sin cambios.** Relay del CAE, marca previa, reconciliación, numeración, `rpc_fiscal_document_authorize`, PDF y `rpc_emit_subscription_payment_cae`.
- **Dependencias.** Ninguna nueva: `zeep` ya está.

## Orden con los otros changes

| Paso | Qué | Por qué |
|---|---|---|
| 1 | Fix de pantalla de la 10238 | La Entrega A reutiliza su diálogo para corregir el cliente |
| 2 | `fiscal-config-rol-guard`, Entrega A | En curso. No toca las mismas funciones |
| 3 | **Entrega A de este change** | Conviene tenerla antes de abrir la Factura A en producción |
| 4 | `fiscal-config-rol-guard`, Entrega B | Reescribe `rpc_emit_pending_cae` |
| 5 | PR C de `factura-a-b-responsable-inscripto` | Reescribe `rpc_emit_pending_cae` y el plan |
| 6 | Entregas C y B de este change | No condicionan la apertura |

El orden entre 3, 4 y 5 puede cambiar. La regla no: cada uno parte del `pg_get_functiondef` **vivo**, con control de md5 que aborta si el cuerpo cambió.

## Qué necesito del PO

1. Aprobar el proposal y responder las nueve preguntas. Con un «dale» quedan por la recomendada. La aprobación de la Entrega A no habilita las otras.
2. Para B0: entrar a WSASS con la clave fiscal de la plataforma y autorizar el certificado de homologación al servicio `ws_sr_constancia_inscripcion` («Crear Autorización a Servicio»). Te paso el paso a paso cuando llegue.
3. Para prender B en producción: en el Administrador de Relaciones de ARCA, «Nueva Relación» con ese servicio y el Computador Fiscal de la plataforma como representante.
4. Preguntarle al contador o a ARCA:
   - ¿Una plataforma privada puede consultar y mostrar datos del padrón de los clientes de sus usuarios? ¿Con qué condiciones y límites?
   - ¿«Comprobantes en línea» deja hacer una nota de crédito de una factura emitida por web service desde otro punto de venta y a un CUIT que no existe? La RG 4540 (art. 3) pide el mismo receptor, identificar la factura y hacerlo dentro de los 15 días corridos.

## Open Questions

| # | Pregunta | Recomendación |
|---|---|---|
| OQ-1 | ¿Qué pasa al facturarle de nuevo a un CUIT que ARCA observó como inexistente? (a) Sólo un aviso. (b) Freno sin salida: hay que cambiar el CUIT. (c) Freno con salida: el dueño o un administrador confirma que es correcto | **(c).** Con (a) se repite una factura que hay que anular a mano. Con (b) un CUIT recién dado de alta queda trabado sin remedio |
| OQ-2 | ¿El freno alcanza a la Factura C? | **Sí.** ARCA también puede ordenar anular una C, y hoy es lo único que se emite en producción. Sólo afecta a clientes Responsables Inscriptos con CUIT |
| OQ-3 | ¿El freno funciona también en homologación? | **Sí, separado por ambiente.** Es la única forma de probarlo, y una prueba nunca frena una venta real |
| OQ-4 | ¿Se consulta el padrón de ARCA (Entrega B)? | **Sí, si B0 sale bien** y no hay objeción sobre el uso de los datos. Sin B, el primer error con cada CUIT se sigue descubriendo después de emitir |
| OQ-5 | Si el padrón dice «no existe», ¿frena antes de la primera factura? | **Sí, con la misma salida que OQ-1.** En una A habría que anularla y en una B ARCA la rechaza. Inactivo o condición de IVA distinta: sólo aviso. La alternativa es avisar siempre y no frenar nunca por el padrón |
| OQ-6 | ¿Qué servicio de ARCA se usa? | **`ws_sr_constancia_inscripcion`**, que además informa la condición de IVA. Si en B0 no distingue «no existe» de otros errores, se usa `ws_sr_padron_a13`, que lo dice de forma explícita pero no trae impuestos |
| OQ-7 | ¿Se ofrecen los datos del padrón para completar el cliente? | **Sí, sólo si el usuario los acepta.** Nunca se pisan solos y no se guardan aparte |
| OQ-8 | ¿A quién y cómo se avisa una factura que hay que anular? | **Al dueño, por la campana.** Es quien puede entrar a ARCA. La alternativa es sumar un email |
| OQ-9 | ¿Cuándo va cada entrega respecto de abrir la Factura A en producción (PR C)? | **A antes; B y C después.** A es chica y no depende de trámites. B depende de ARCA y no debería demorar la apertura |

Que ARCA no responda no es una pregunta abierta: se deja emitir, salvo que decidas lo contrario por escrito.

## Respuesta del PO

2026-12-31, textual: «dale, apruebo la Entrega A con las recomendadas».

- Queda aprobada **sólo la Entrega A**. Las Entregas B y C no están aprobadas para implementar.
- OQ-1 a OQ-9 quedan por la opción recomendada: OQ-1 (c), freno con salida de dueño o administrador; OQ-2 alcanza a la Factura C; OQ-3 también en homologación, separado por ambiente; OQ-9, A antes del PR C.
- Como ninguna respuesta difiere de la recomendada, design y specs no cambian.
