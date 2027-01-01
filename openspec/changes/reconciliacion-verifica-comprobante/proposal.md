# La reconciliación verifica el comprobante antes de adoptar su CAE

**Governance: CRÍTICO** (emisión fiscal real ante ARCA). El PR del propose contiene sólo artefactos: no se escribió código hasta la aprobación del PO.

**Visto bueno del PO:** aprobado el 2027-01-01 («aprobado con lo recomendado»). Las cinco preguntas quedan por la opción recomendada. Habilita las Entregas A y B. La Entrega C y la corrida de la auditoría siguen esperando su propio visto bueno.

## Why

Cuando un envío a ARCA queda sin resolver, el backend no vuelve a pedir un CAE: le pregunta a ARCA qué hay en el número que había pedido. Si hay una factura autorizada, toma su CAE y da la nuestra por autorizada. **No mira si esa factura es la nuestra.**

ARCA permite que varios sistemas facturen con el mismo CUIT y el mismo punto de venta de web services. Si el sistema anterior de un cliente sigue encendido, puede ocupar ese número. El resultado sería una venta con el CAE de otra factura: otro importe, otro cliente, y la nuestra sin emitir.

**El camino más probable no es un envío perdido, es una carrera común.** Los dos sistemas leen el mismo último número y el otro llega primero. ARCA rechaza el nuestro de forma explícita (10016). Como el número ya estaba anotado, el intento siguiente consulta, encuentra la factura del otro y la adopta. Lo comprobé ejecutando el código de `main` con respuestas de ARCA simuladas: `evidence/reproduccion-10016-adaptador-real.py` y `evidence/reproduccion-adopcion-ajena.py`, cada uno con su registro `.log` (resumen en `evidence/medicion-prod-2026-12-31.md`, sección 3).

Dentro de la app no puede pasar entre dos comprobantes propios: lo impiden dos índices únicos y un disparador.

Medido en producción el 2026-12-31 (sólo conteos):

| Qué | Cantidad |
|---|---|
| Comprobantes ya autorizados | 78 al medir (68 Facturas C de producción) |
| Esperando reconciliación | **0** |
| Congelados en toda la historia | **0** |
| Facturas C de producción sin cliente identificado | 66 de 68 |

**Hoy no hay ningún comprobante expuesto.** No se sabe si alguno de los autorizados pasó por esto antes, porque la base no guarda por qué camino se autorizó cada una. La auditoría de más abajo lo responde.

El riesgo crece con cada cliente que llega desde otro sistema de facturación, y la Factura A y B ya está abierta en producción (#733).

## What Changes

Regla que ordena todo: **ante la duda, el comprobante se congela; nunca se adopta un CAE sin comprobar y nunca se vuelve a emitir solo.**

Tres entregas y una auditoría. Cada PR se puede publicar solo.

**Entrega A. Comparar antes de adoptar.** Sin tocar la base, en dos PR:
- **A1, preparación.** La comparación, los datos que faltaban en la respuesta de ARCA y el programa de auditoría. No cambia qué se le envía a ARCA ni qué hace la app con la respuesta.
- **Comprobación de la Factura C**, entre los dos PR: cómo responde ARCA por el único tipo que hoy se emite en producción (OQ-5).
- **A2, la compuerta.** La app empieza a exigir la comparación, y la pantalla lo explica. No se publica sin la comprobación anterior.

Qué hace la compuerta:
- Se compara la factura de ARCA con lo que nosotros enviamos: importe total, documento del cliente, fecha, y el resto de los importes. Sin tolerancia: ARCA devuelve exactamente lo que se le envió.
- **Coincide:** se adopta el CAE, como hoy.
- **Es otra:** el comprobante se congela con el motivo «el número pedido lo tiene otro comprobante en ARCA».
- **ARCA no trae un dato o no se puede leer:** se vuelve a consultar y, si no se resuelve en los diez intentos de siempre, se congela con el CAE visto anotado.
- La venta explica qué pasó y Configuración avisa que el punto de venta tiene que ser sólo de Aliadata.

**Entrega B. Guardar que ARCA nos rechazó.** Una migración y backend.
- Si ARCA rechazó nuestro envío, la factura que después aparece en ese número no es la nuestra, aunque tenga el mismo importe y la misma fecha. Hoy ese dato se pierde.
- Si ARCA informa la hora en que procesó cada factura, se usa también.

**Entrega C. La salida de un congelado por este motivo.** Una función interna y un procedimiento escrito (OQ-2). Hoy un congelado sólo se resuelve a mano. La función sirve únicamente para «el número lo tiene otro comprobante», y sólo si lo que difiere es el importe o el cliente: una diferencia sólo en la fecha no alcanza. Los que se congelan porque no se pudo comprobar, o porque la respuesta de ARCA se contradice, conservan la salida manual de hoy. **Necesita visto bueno aparte.**

**Auditoría de los autorizados**, de sólo lectura. El programa llega con A1. **Correrlo sobre todos en producción necesita tu visto bueno en el momento** (OQ-4).

### Lo que esto no resuelve

Una factura ajena **idéntica** (consumidor final sin identificar, mismo importe, mismo día) no se distingue por su contenido. Con 66 de 68 facturas sin cliente identificado, en un comercio de precios repetidos puede pasar. La Entrega B cierra el caso de la carrera, que es el más probable. Queda el envío que se perdió sin respuesta seguido de una factura idéntica del otro sistema. Lo que lo evita de verdad es no compartir el punto de venta, y por eso el aviso.

### Lo que no cambia

- Marca previa antes de todo envío y reconciliación en todo reintento con marca. Un envío sin confirmar se congela.
- Lo que se le manda a ARCA, campo por campo. El monotributista emite Factura C exactamente como hoy.
- Las cinco funciones del relay en la base, sus permisos, el orden de locks y el stub, que nunca opera en producción.
- Un comprobante sin marca, que es el caso normal, no pasa por nada de esto.

**Fuera de alcance.** Detectar solo que otro sistema usa el punto de venta (candidato `fiscal-alerta-pv-compartido`), fijar el CUIT del emisor en el comprobante (candidato `fiscal-cuit-emisor-fijado`), notas de crédito y una pantalla para liberar congelados.

## Superficie frontend

No hay pantallas ni entradas de menú nuevas.

| Dónde | Cómo se llega | Qué cambia | Entrega |
|---|---|---|---|
| Comprobante de una venta | Menú **Ventas** (`/ventas`), órdenes (`/ventas/ordenes`) y la sección de venta generada de un presupuesto o un remito | La etiqueta pasa de «Congelado — requiere revisión manual» a «Congelado — número usado por otro sistema», con una explicación debajo y un enlace a los puntos de venta | A2 |
| Lápiz deshabilitado y aviso del formulario de venta | `/ventas` | El motivo nombra esta causa | A2 |
| Pagos de suscripción | `/admin/pagos` | La misma etiqueta | A2 |
| Puntos de venta | Menú **Configuración**, pestaña **AFIP**, y `/configuracion/fiscal` | Aviso fijo de uso exclusivo | A2 |

El dueño lee: «ARCA ya tiene otro comprobante con el número que se pidió para esta factura. Lo emitió otro sistema que usa el mismo punto de venta. Esta venta no tiene factura confirmada. No la factures por otro lado: escribinos a soporte@alia-data.com y lo resolvemos.» Es el correo que la app ya publica en sus páginas legales.

El PR A1, las Entregas B y C y la auditoría no tienen superficie: son internos.

Todo se verifica en escritorio y móvil, en tema claro y oscuro.

## Capabilities

### New Capabilities

_(ninguna)_

### Modified Capabilities

- `afip-fiscal-document`: qué exige la reconciliación para adoptar un CAE, qué pasa cuando el número es de otro comprobante, el rechazo explícito como prueba, la salida de ese congelamiento, cómo se muestra y la auditoría.
- `fiscal-profile`: aviso de punto de venta de uso exclusivo.

## Impact

- **Backend, A1.** Módulo nuevo en `services/fiscal/` con la definición de lo que se declara a ARCA y la comparación; servicio y script de auditoría. `wsfe_adapter.py`, `fiscal_document_port.py`, `wsfe_stub_adapter.py` y una lectura nueva en `fiscal_document_repository.py`.
- **Backend, A2.** `cae_relay_processor.py`, el registro `CRITICAL` de `wsfe_adapter.py`; el motivo del congelamiento en `sales_repository.py`, `sales_order_repository.py`, `routers/fiscal.py` y sus esquemas.
- **Frontend, A2.** `lib/aliadata-contact.ts` (el correo de soporte, que hoy está escrito a mano en las dos páginas legales), `FiscalDocumentBadge`, `FiscalInvoiceSummary`, `FiscalSettings`, `sale-operations-list`, `sale-form`, `lib/fiscal-comprobante.ts`, `lib/types.ts`.
- **Base.** Nada en la A. B: tres columnas y una función interna. C: una función interna. Número de migración: el próximo libre al momento de cada apply (la última en `main` al actualizar este documento es `20261106000001`).
- **Llamadas a ARCA.** Ninguna de más: la consulta que ya se hace trae todos los datos.
- **Dependencias.** Ninguna nueva.
- **Convive con** `v31-wsaa-ticket-cache` y `factura-a-b-responsable-inscripto`, que tocan los mismos archivos. Orden en el design, D15. La Factura A y B ya está habilitada en producción (#729 y #733): eso vuelve más urgente la Entrega A.

## Qué necesito del PO

1. Tu aprobación y la respuesta a las cinco preguntas. **Recibida el 2027-01-01:** las cinco por la recomendada, y quedan habilitadas las Entregas A y B. La Entrega C y la auditoría esperan su propio visto bueno.
2. Entre A1 y A2, y salvo que aparezca una Factura C en homologación: tu OK para consultar **una** de producción, sin modificar nada. Lo esperable es que haga falta.
3. Saber si algún cliente sigue facturando con otro sistema en el mismo punto de venta que cargó en la app.
4. Confirmar que alguien lee `soporte@alia-data.com`: es el correo al que la venta congelada le pide escribir al dueño.

## Open Questions

**Decididas el 2027-01-01** («aprobado con lo recomendado»): las cinco por la recomendada, que en todas es la opción (a). La tabla queda como registro de lo que se eligió y de lo que se descartó.

| # | Pregunta | Opciones | Recomendación |
|---|---|---|---|
| OQ-1 | ¿Qué hace la app cuando el número lo tiene otro comprobante? | (a) Congela y explica. (b) Pide un número nuevo sola. (c) Igual que (b), pero sólo si además ARCA había rechazado nuestro envío | **(a).** Si la comparación se equivocara, (b) emitiría una segunda factura real. (c) es mucho más segura y se puede reconsiderar cuando la Entrega B tenga casos reales; hoy hay cero |
| OQ-2 | ¿Es seguro liberar ese comprobante para que se emita con otro número, y quién lo hace? | (a) Soporte, con un procedimiento escrito que vuelve a consultar a ARCA y tu OK en cada caso. (b) El dueño o un administrador, desde una pantalla con los dos comprobantes a la vista. (c) Nadie: queda congelado | **(a).** Es seguro si la diferencia es verdadera: ARCA no repite números, así que si lo tiene otro, el nuestro no se emitió. El peligro es una diferencia falsa. (b) es más ágil, pero le pide a quien tiene apuro que decida algo irreversible, y todavía no hubo ningún caso. (c) deja la venta trabada para siempre |
| OQ-3 | ¿Se guarda el rechazo de ARCA como prueba (Entrega B)? | (a) Sí. (b) No, alcanza con comparar | **(a).** Es lo único que resuelve una factura ajena idéntica en el caso más probable |
| OQ-4 | ¿Cuándo se corre la auditoría de lo ya autorizado? | (a) Cuando el ticket de ARCA se reutilice en producción (Entrega C de `v31-wsaa-ticket-cache`). (b) Antes, con un único ticket para toda la corrida. (c) No se audita | **(a).** Hoy cada consulta pide un ticket nuevo y ARCA puede rechazarlo si el anterior es muy reciente: consultarlos todos seguidos podría demorar facturas reales. (b) sirve si querés la respuesta ya, y es posible desde A1 |
| OQ-5 | ¿Cómo se comprueba la respuesta de ARCA por una Factura C antes de publicar la compuerta (A2)? | (a) Buscando una C en homologación y, si no hay, consultando una de producción con tu OK. (b) Publicando sin comprobar | **(a).** Con (b), si ARCA responde distinto por una C, toda reconciliación legítima terminaría congelada |

La exclusividad del punto de venta se avisa con un texto fijo y no se pregunta: no cambia ningún dato y se puede quitar.
