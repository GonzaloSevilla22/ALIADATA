# Un rechazo de ARCA termina la factura y libera su número

**Governance: CRÍTICO** (emisión fiscal real ante ARCA). Este PR contiene sólo artefactos. No se escribe código hasta que el PO apruebe este proposal.

## Why

Una factura que ARCA rechaza por sus datos (por ejemplo, un CUIT que no existe en una Factura B o C, código 10015) no queda «Rechazada». Sigue «En trámite», se vuelve a enviar igual varias veces durante unas tres horas y, mientras tanto, retiene el número que pidió. Las demás facturas del mismo tipo y punto de venta de esa cuenta no pueden salir: chocan con ese número, cada choque les cuenta como un intento fallido, y una factura sana puede terminar rechazada sin haberse enviado nunca.

**Una sola factura con el CUIT mal cargado frena por horas la facturación de ese punto de venta.** Se midió en homologación el 2027-01-02. Alcanza también a producción: el código es el mismo.

Al reproducirlo con el código de `main` y respuestas de ARCA simuladas apareció algo más: **la factura rechazada casi nunca llega a «Rechazada»**. Según cuántos intentos llevaba, termina de una de estas dos formas:

- «En trámite» para siempre: agotó los intentos, pero nadie la cierra ni la vuelve a tomar.
- «Congelada», como si no se supiera si ARCA la autorizó, y con la venta trabada.

La causa está en el design («Por qué pasa»).

## What Changes

Regla que ordena todo: **sólo se cierra una factura cuando ARCA la rechazó y además confirma que ese número no existe.** Ante cualquier duda, todo sigue como hoy: se consulta, y si no se aclara, se congela.

**Entrega A. Esperar no es fallar.** Sólo backend.
- Una factura que encuentra su número retenido por otra espera su turno. No gasta intentos ni se rechaza por eso.

**Entrega B. El rechazo termina la factura.** Una migración (B1) y backend (B2).
- Cuando ARCA responde «rechazado», la app le pregunta en el momento si ese número existe. Si no existe, la factura pasa a «Rechazada», guarda el motivo y libera el número, todo en una sola escritura.
- Excepción: el código 10016 (el número o la fecha no es el que sigue). No es un error de los datos, así que conserva el camino actual.
- Una factura que agota los intentos y que ARCA confirma que no existe también se cierra. Deja de quedar «En trámite» para siempre.

**Entrega C. La venta dice por qué.** Lectura del backend y frontend.
- El motivo del rechazo en lenguaje claro, con la acción para corregirlo.

**Auditoría de lo ocurrido**, de sólo lectura y sólo conteos: cuántas facturas pasaron por esto. Es la primera tarea del apply.

### Lo que no cambia

- La marca previa antes de todo envío, y la consulta a ARCA en todo reintento con marca.
- Un envío sin confirmar se congela y nunca se reintenta a ciegas.
- Lo que se le manda a ARCA, campo por campo.
- Las funciones actuales del relay en la base, sus permisos y el orden de locks. Se agrega una función nueva, interna.
- El simulador, que nunca opera en producción.

**Fuera de alcance.** Validar el CUIT antes de enviar (es la Entrega B de `receptor-cuit-padron-arca`: evita el rechazo; este change evita que el rechazo frene a los demás), comprobar de quién es una factura encontrada en ARCA (`reconciliacion-verifica-comprobante`), avisar el rechazo en la campana, y volver a facturar un pago de suscripción rechazado.

## Superficie frontend

No hay pantallas ni entradas de menú nuevas.

**Hoy.** Una factura rechazada muestra «Rechazado por AFIP» sin motivo. En `/ventas` el botón «Volver a facturar» ya existe. En `/ventas/ordenes` no aparece ninguno. Mientras sigue «En trámite», la venta no se puede editar durante los tramos en que el número está retenido.

| Dónde | Cómo se llega | Qué cambia |
|---|---|---|
| Comprobante de una venta | Menú **Ventas** (`/ventas`) | Debajo de «Rechazado por ARCA», el motivo y «Corregir el CUIT del cliente» cuando corresponde. «Volver a facturar» queda como está |
| Órdenes | `/ventas/ordenes` | Lo mismo, y se agrega «Volver a facturar» |
| Venta generada | Detalle de un presupuesto (`/presupuestos/[id]`) o un remito (`/remitos/[id]`) | El motivo |
| Pagos de suscripción | `/admin/pagos` | El motivo |

El dueño lee, por ejemplo: «ARCA rechazó esta factura: el CUIT del cliente no está en sus registros. No se emitió nada. Corregí el CUIT y volvé a facturar.»

Se verifica en escritorio y móvil, en tema claro y oscuro.

## Capabilities

### New Capabilities

_(ninguna)_

### Modified Capabilities

- `afip-fiscal-document`: qué es un rechazo definitivo y qué hace el relay con él, la espera por un número retenido, el cierre al agotar intentos y cómo se muestra el motivo.

## Impact

- **Backend.** `cae_relay_processor.py`, `wsfe_adapter.py`, `fiscal_document_port.py`, `wsfe_stub_adapter.py`, `fiscal_document_repository.py`; un módulo puro nuevo en `services/fiscal/`. Lecturas en `sales_repository.py`, `sales_order_repository.py` y `routers/fiscal.py`, con sus esquemas.
- **Base.** Una columna NULL en `fiscal_documents` y una función interna. Número de migración: el próximo libre al aplicar (`20261109000001` al escribir esto).
- **Frontend.** `FiscalInvoiceSummary`, `FiscalDocumentBadge`, `EmitInvoiceButton`, `lib/fiscal-comprobante.ts`, `lib/types.ts`, `/ventas/ordenes`, `/admin/pagos`.
- **Llamadas a ARCA.** Hasta dos consultas más, sólo cuando ARCA rechaza, y con el mismo ticket. Se ahorran los reenvíos: hoy son cinco por factura rechazada.
- **Dependencias.** Ninguna nueva.

## Convivencia con los otros changes

| Change | Qué se toca en común | Orden |
|---|---|---|
| `reconciliacion-verifica-comprobante` (A1 en producción) | El mismo procesador y el mismo adaptador. Su Entrega B guarda el rechazo de ARCA; acá se usa la misma definición de «rechazado» | **Este change, Entregas A y B, antes de su A2**, que espera una comprobación. Si A2 llega primero, se rebasa: tocan ramas distintas |
| `receptor-cuit-padron-arca` (Entrega A en producción) | El diálogo para corregir el cliente, que se reutiliza | Sin orden obligado |
| `factura-a-b-responsable-inscripto` | Tabla de mensajes de ARCA en `lib/fiscal-comprobante.ts` | Sin conflicto: su código ya está en `main` |
| `v31-wsaa-ticket-cache` | El ticket del adaptador | Sin orden obligado: la consulta reutiliza el ticket del envío, así que funciona con la caché apagada en producción |

## Qué necesito del PO

1. Aprobar el proposal y responder las cinco preguntas. Con un «dale» quedan por la recomendada y se habilitan las tres entregas.
2. Después de la Entrega C: en homologación, facturar a un CUIT inexistente, ver el motivo, corregirlo y volver a facturar. Te paso el paso a paso.
3. Si la auditoría encuentra facturas trabadas en «En trámite», tu OK para cerrarlas.

## Open Questions

> **Resueltas el 2027-01-02.** El PO aprobó el proposal y respondió las cinco por la opción recomendada (a).

| # | Pregunta | Opciones | Recomendación |
|---|---|---|---|
| OQ-1 | ¿Qué rechazos terminan la factura? | (a) Todos los que ARCA responde con un código, menos el 10016. (b) Sólo una lista de códigos conocidos | **(a).** Si un rechazo resultara pasajero, el costo es tocar «Volver a facturar». Con (b), cada código que falte en la lista vuelve a frenar el punto de venta por horas |
| OQ-2 | ¿Se confirma con ARCA que el número no existe antes de cerrar? | (a) Sí, siempre. (b) Alcanza con el rechazo | **(a).** «Rechazada» es definitivo y habilita volver a facturar. Con (b), una respuesta equivocada podría terminar en dos facturas reales |
| OQ-3 | ¿Qué pasa con una factura que espera el número de otra? | (a) Espera sin límite propio: la que lo retiene siempre termina. (b) Espera un máximo y se rechaza | **(a).** Con (b) se vuelve a voltear una factura sana |
| OQ-4 | ARCA puede informar el error fuera del detalle de la factura. Hoy eso congela. ¿Se cambia? | (a) No, hasta ver un caso real en la auditoría. (b) Tratarlo como rechazo | **(a).** Es una respuesta que no se pudo interpretar sobre un envío que salió. Congelado ya no retiene el número |
| OQ-5 | ¿Qué se hace con las facturas que ya quedaron trabadas en «En trámite»? | (a) Contarlas primero y cerrarlas a mano con tu OK. (b) Cerrarlas solas en la migración | **(a).** No se sabe si hay alguna, y una migración no puede preguntarle a ARCA |
