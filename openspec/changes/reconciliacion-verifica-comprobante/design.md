# Design — La reconciliación verifica el comprobante

## Context

Governance **CRÍTICO**. Código leído el 2026-12-31 sobre `main` en `5681486e`. Traza por archivo y línea, mediciones y comprobación por ejecución en `evidence/medicion-prod-2026-12-31.md`.

### Recorrido actual

```
tick N    ticket → FECompUltimoAutorizado → marca previa → FECAESolicitar → resultado
                                            (commit)       (irreversible)
tick N+1  con marca: FECompConsultar(tipo, punto de venta, número) → autorizado → adopta el CAE
```

Llegan a la reconciliación dos clases de comprobante:

| Origen | ¿ARCA pudo autorizar el nuestro? |
|---|---|
| **Sin respuesta conocida.** El proceso murió, o la base se cayó, después de marcar | Sí |
| **Con error en el mismo tick, después de marcar.** Rechazo explícito (`Resultado = R`), `Fault`, o conexión que nunca se abrió | No, según lo que ARCA o la red respondieron |

Un envío sin confirmar (`submitted = True`) se congela en el acto y no llega nunca.

Las dos clases adoptan hoy lo que haya en ese número. **La segunda es la que produce la carrera perdida**: 10016, reintento con la marca puesta, y el tick siguiente encuentra la factura del otro sistema.

### Restricciones

- Todo `FECAESolicitar` va precedido de la marca y todo reintento con marca pasa por la reconciliación.
- `rejected` es terminal: nunca sobre un envío que puede existir.
- Lo que se le envía a ARCA no cambia en ningún campo.
- Un dato que sólo sirve para imprimir nunca puede costar un CAE.
- En los logs del servidor, nombres de campo sí; importes y documentos no.

## Goals / Non-Goals

**Goals:**

- Que ningún comprobante quede autorizado con un CAE que no se comprobó que es suyo.
- Que ninguna respuesta de ARCA, rara o incompleta, provoque una adopción o una segunda emisión.
- Que el dueño entienda por qué esa venta quedó trabada.
- Que exista una salida segura.

**Non-Goals:**

- Distinguir un comprobante ajeno idéntico cuando no hay ninguna otra prueba («Límite», abajo).
- Detectar por sí solo un punto de venta compartido (`fiscal-alerta-pv-compartido`).
- Fijar el CUIT del emisor en el comprobante (`fiscal-cuit-emisor-fijado`).
- Cambiar backoff, tope de intentos, lease o el camino del comprobante sin marca.
- Una pantalla para liberar congelados.

## Decisions

### D1 — Se compara contra lo que se declara a ARCA, con una sola definición

La derivación «comprobante → lo que se le declara a ARCA» sale de `_call_wsfe` a una función pura. La usan el envío, para armar `det_request`, y la comparación.

| | (a) Reconstruir desde la fila | (b) Guardar una foto junto con la marca |
|---|---|---|
| Base | Nada | Columna nueva y cambio de firma de `rpc_fiscal_document_mark_submit_started`, la más delicada del relay |
| Marcas anteriores al deploy | Funciona | No tienen foto: hace falta (a) igual |
| Si cambian los datos entre envío y reconciliación | Fallaría, pero ninguna de las 9 funciones de producción que actualizan la tabla cambia importes, receptor, tipo ni punto de venta, y PostgREST no puede escribir la tabla | Resiste |
| Si un deploy cambia la derivación | Da una diferencia falsa: congela, no adopta ni re-emite | Resiste |
| Fecha exacta | No: ventana (D3) | Sí |

**Decisión: (a).** Lo único que (b) agrega es resistencia a un deploy en el medio, que falla del lado seguro, y una fecha que la ventana ya acota casi siempre a un día.

*Descartada:* una segunda derivación escrita para comparar. Divergiría de la del envío, y cada divergencia es una diferencia falsa.

El control de umbral (`RECEPTOR_REQUIRED`) queda en el envío. Depende de una configuración que puede cambiar, y no es parte de lo declarado.

### D2 — Qué campos y cuánto vale cada uno

| Campo | Clase | Qué aporta con los datos reales |
|---|---|---|
| `ImpTotal` | **Exigido** | El que más discrimina. En una C, casi el único |
| `CbteFch` | **Exigido** | Acota a un día (D3). Con la mayoría sin identificar, es el segundo en importancia |
| `DocTipo`, `DocNro` | **Exigido** | En 66 de 68 el nuestro es 99/0. Discrimina cuando el otro sistema sí identificó al cliente |
| `ImpNeto`, `ImpIVA`, `Iva` | **Exigido en A y B** | Dos facturas del mismo total con otra alícuota |
| `ImpNeto`, `ImpIVA` en C | Complementario | Redundante: neto = total, IVA = 0 |
| `ImpTotConc`, `ImpOpEx`, `ImpTrib` | Complementario | La app manda siempre 0; otro sistema puede tener tributos o exentos |
| `Concepto`, `MonId`, `MonCotiz` | Complementario | La app manda siempre productos, en pesos. Una factura de servicios o en dólares es ajena |
| `CondicionIVAReceptorId` | Complementario | La sonda la recibió; el manual no la muestra en la respuesta |
| `EmisionTipo` | Complementario | La app emite siempre con CAE. `CAEA` es ajeno |

- **Exigido:** si falta o es ilegible, no hay veredicto (D5).
- **Complementario:** si viene y es distinto, es una diferencia. Si falta o es ilegible, no impide adoptar.
- **Sólo de impresión:** `FchVto` y `Observaciones` no se comparan y degradan como hoy.
- **Eco de la consulta** (`CbteTipo`, `PtoVta`, `CbteDesde`): si viene y no es lo que se preguntó, la respuesta no sirve y no hay veredicto. Si falta, se usa el número pedido, como hoy.

`CbteFch` cambia de clase: para autorizar un envío propio sigue siendo un dato de impresión; para adoptar uno encontrado es identidad. No contradice la regla vigente, porque el CAE no se pierde: queda anotado en el detalle.

Un `Iva` ausente en una C es lo esperado. Uno con alícuotas es una diferencia.

### D3 — La fecha: una ventana desde la marca

La fecha enviada no se guarda, y el pedido reconstruido lleva la del día en que se reconcilia: no sirve para comparar. La que se envió se calculó al empezar el tick, a lo sumo unos minutos antes de la marca, y la marca sí está guardada.

Se admite la fecha argentina de `cae_submit_started_at − 5 minutos` y la de `cae_submit_started_at + 1 minuto`.

**De dónde salen los cinco minutos.** Entre que se calcula la fecha y se escribe la marca hay cuatro esperas de red, todas por el transporte de `_build_zeep_client`: bajar el WSDL de WSAA (20 s), `loginCms` (45 s), bajar el WSDL de WSFEv1 (20 s) y `FECompUltimoAutorizado` (45 s). Son 130 s, y 175 s con la consulta que agrega la renovación de `v31-wsaa-ticket-cache`. **No es una cota dura:** los tiempos de `requests` valen para conectar y para cada espera de datos, no para la duración total, y un WSDL puede bajar más de un archivo. El lease tampoco corta el proceso. Una respuesta que llega de a poco podría pasar los cinco minutos.

Si eso ocurriera justo alrededor de la medianoche, la única diferencia sería la fecha, y el comprobante propio quedaría congelado: el lado seguro. Por eso una diferencia sólo en la fecha no se puede liberar (D10). El margen se mantiene.

El minuto cubre la diferencia de reloj entre el backend y la base. Fuera de los minutos que rodean la medianoche es un solo día.

*Descartada:* admitir siempre el día y el anterior. Duplica la ventana en la que una factura ajena de igual importe pasa por nuestra, para cubrir unos minutos por día.

### D4 — Sin tolerancia

Nuestro comprobante vuelve con exactamente lo que se envió: 114 de 114 en la sonda. Y del lado local no hay nada que redondear: `total` tiene escala 2 en la base, y ningún comprobante de producción tiene total, neto o IVA con más de dos decimales ni un documento no numérico. Una tolerancia sólo agregaría coincidencias falsas.

- **Importes:** los de ARCA son `double`; se pasan a `Decimal` desde su texto y se comparan sin redondear. `1500.0` y `1500.00` son iguales.
- **`DocNro`:** los dos lados como entero. El local, por `resolve_receptor_doc`, la misma regla del envío. Con `DocTipo` 99, un `DocNro` ausente vale 0.
- **`Iva`:** como conjunto de (id, base, importe), sin orden.
- **Lado local que no se puede derivar** (desglose ilegible, documento no numérico): no hay veredicto.

### D5 — Tres veredictos, y qué hace el relay con cada uno

`outcome` no cambia de significado: dice si ARCA tiene **un** comprobante autorizado en ese número. El veredicto dice si es **el nuestro**.

| Veredicto | Cuándo | El relay |
|---|---|---|
| **Coincide** | Todos los exigidos presentes e iguales, ningún complementario distinto | Adopta CAE, vencimiento, número, fecha y observaciones |
| **Es otro** | Algún campo legible distinto, aunque falten otros | Congela en el acto con `ARCA_NUMBER_TAKEN` (D7) |
| **Sin veredicto** | Falta un exigido, eco distinto, o el lado local no se puede derivar | Conserva la marca y reintenta la consulta; en el tope, congela con `RECONCILE_NO_VERIFICABLE` y el CAE visto |

«Es otro» no se reintenta: un comprobante autorizado no cambia, y la respuesta sería la misma.

Todo pasa por `freeze_unconfirmed` y `_retry_or_freeze_reconcile`, que ya existen. En ningún camino se llama a `request_cae`, `update_rejected` ni `clear_submit_mark`. Las ramas `not_found`, `rejected` y `unknown` no cambian.

Si falla la escritura del congelamiento, la marca sigue puesta: el tick siguiente consulta otra vez y llega al mismo veredicto.

El default es «sin veredicto». Un adaptador que no informe el comprobante termina congelando, nunca adoptando.

### D6 — Dónde vive

| Pieza | Responsabilidad |
|---|---|
| `services/fiscal/declared_voucher.py` (nuevo) | Dominio puro, sin SOAP ni I/O: `DeclaredVoucher`, su derivación desde un `CAERequest`, la ventana de D3 y `compare_voucher(...)`, que devuelve veredicto y nombres de campo |
| `fiscal_document_port.py` | `ReconcileResponse` suma `comprobante`, con lo que ARCA informó en tipos de dominio. `None` por omisión |
| `wsfe_adapter.py` | Traduce: `DeclaredVoucher` → `FECAEDetRequest`, y `ResultGet` → comprobante. No decide. El parseo nunca levanta |
| `cae_relay_processor.py` | Pide el veredicto y actúa |
| `wsfe_stub_adapter.py` | Recuerda lo que «autorizó» y lo devuelve en `comprobante`. Con un registro inyectado que sólo trae números, lo arma desde el pedido. Se le puede inyectar un comprobante ajeno |

`_iva_discriminado`, `_CBTE_CON_IVA` y `_cbte_tipo` pasan al módulo puro. El adaptador conserva los nombres como alias, porque la sonda de homologación los importa de ahí.

La tabla de condiciones de IVA del receptor ya tiene dueño: `receptor-condiciones-iva-restantes` la dejó en `receptor_condition.py` (`RECEPTOR_CONDITIONS`, en `main` desde #739), y el adaptador deriva de ahí `_CONDICION_IVA_RECEPTOR_ID`. `declared_voucher.py` importa ese catálogo y no define una segunda tabla (D15).

**El `CRITICAL` del adaptador se muda, en A2.** Hoy `reconcile_submitted` registra que el documento «se autoriza con ese CAE» antes de que nadie lo decida. Esa señal es la que se vigila en producción, y con este change sería falsa en dos de los tres veredictos. La emite el processor, una por veredicto, con nombres de campo y sin valores.

`consultar_comprobante` conserva su semántica: sólo lectura, sin `CRITICAL`. El comprobante llega como dato agregado y `fecha_backfill.py` lo ignora.

*Descartada:* que el adaptador devuelva `outcome = "foreign"`. Mezclaría la regla de dominio con la traducción de SOAP, y el script de fechas la heredaría sin pedirla.

### D7 — El congelamiento dice por qué

`last_error` empieza con un código entre corchetes, la convención del relay:

| Código | Detalle |
|---|---|
| `[ARCA_NUMBER_TAKEN]` | El número pedido lo tiene otro comprobante en ARCA; qué campos difieren; el CAE visto |
| `[RECONCILE_NO_VERIFICABLE]` | Qué campos faltan o no se pueden leer; el CAE visto |
| `[RECONCILE_CONTRADICTORIO]` | Coincide en todo, pero ARCA había rechazado nuestro envío (D8) |

Sin importes ni documentos: `last_error` lo puede leer cualquier miembro de la cuenta, y los datos del otro comprobante son de un tercero.

No se guardan las observaciones ni la fecha del comprobante ajeno: son de otra factura.

### D8 — El rechazo explícito es una prueba (Entrega B)

Si ARCA respondió `Resultado = R` a **nuestro** envío, lo que después aparece autorizado en ese número no es nuestro, tenga el contenido que tenga. Hoy ese dato vive sólo en `last_error`, que el reintento siguiente pisa.

**Qué cuenta como rechazo explícito:** `Resultado` exactamente `R` en el detalle. `CAEResponse` suma `rejected_by_arca`, falso por omisión. No cuentan un `Fault`, una conexión fallida ni cualquier otro `Resultado`.

**Dónde se guarda:** tres columnas en `fiscal_documents` (`arca_submit_rejected_at`, `arca_submit_rejected_number`, `arca_submit_rejected_code`) y una función interna que las escribe sólo si el comprobante está `pending_cae`, marcado, con ese número y sin congelar.

**Cuándo vale:** el número rechazado es el de la marca vigente **y** la fecha del rechazo es posterior a la de la marca. Así una marca nueva invalida sola la prueba vieja, y no hay que reescribir `clear_submit_mark` ni `mark_submit_started`. La hora va con `clock_timestamp()`.

**Cómo se lee:** una consulta aparte, sólo cuando la reconciliación encontró un autorizado. `claim_pending` no se toca.

| | Coincide | Es otro | Sin veredicto |
|---|---|---|---|
| **Sin rechazo guardado** | Adopta | `ARCA_NUMBER_TAKEN` | Reintenta |
| **Con rechazo guardado** | **`RECONCILE_CONTRADICTORIO`** | `ARCA_NUMBER_TAKEN`, con doble prueba | Reintenta |

**Por qué «rechazado y coincide» no se da por ajeno.** Si algo entre nosotros y ARCA entregó el pedido dos veces, el primero se autorizó y el segundo se rechazó con 10016: la factura **sí** es nuestra. Es muy improbable y nuestro cliente no reintenta, pero no se puede descartar. Tampoco se adopta: lo resuelve una persona.

Si falla el guardado, el relay sigue como en la Entrega A. Si falla la lectura, no hay veredicto: se reintenta.

*Descartadas:* leer el código desde `last_error` (texto que otro camino pisa); limpiar la marca en el acto ante un rechazo (saltea la reconciliación, y la doble entrega de arriba terminaría en una segunda factura).

### D9 — La hora de proceso de ARCA, si sirve (Entrega B)

El rechazo guardado no ayuda con un envío perdido sin respuesta. `FchProceso` podría: si ARCA procesó esa factura una hora después de nuestro envío, no es la nuestra.

No se da por cierto. El manual la documenta con 14 posiciones en un método y la muestra con 8 en éste, sin huso (tarea 11.1). `comprobante` lo lleva sin interpretar desde A1, para poder ver su forma; el comparador lo ignora hasta la Entrega B.

- **Trae hora y el huso se confirma:** una hora de proceso fuera de `[marca − 2 min, marca + 5 min]` es una diferencia, como campo complementario.
- **Trae sólo la fecha, o el huso no se puede confirmar:** no se usa. Aporta casi lo mismo que `CbteFch`.

### D10 — La salida de un congelado por número ajeno (Entrega C, OQ-2)

**Por qué es seguro si la diferencia es verdadera.** ARCA numera sin huecos y no renumera, y cada número tiene un solo comprobante. Si lo tiene otro, el nuestro no se autorizó con ese número. Y no pudo autorizarse con otro: sin marca no hay envío, y hay una sola marca por vez.

**Qué lo vuelve peligroso.** Que la diferencia sea falsa: un error del comparador, o un deploy que cambió la derivación. Liberar ahí emite una segunda factura real.

**Procedimiento (OQ-2 a).** Un script con ensayo por omisión, como el de fechas:

1. Exige `ARCA_NUMBER_TAKEN` como motivo del congelamiento.
2. **Vuelve a consultar a ARCA** y exige otra vez «es otro».
3. Exige que la diferencia incluya el importe total o el documento del cliente. **Una diferencia sólo en la fecha no alcanza nunca,** ni con un rechazo guardado (D3). Si difiere sólo otro campo, exige además un rechazo guardado.
4. Muestra los campos que difieren.
5. Con `--apply` y el OK del PO para ese caso, llama a `rpc_fiscal_document_release_taken_number(p_doc_id, p_expected_number, p_reason)`.

La función es interna. Repite el control de estado, motivo y número bajo el lock de la fila, limpia la marca y el congelamiento, vuelve `attempts` a 0 y deja la fila en `audit_logs`. El cron lo toma y pide un número nuevo por el camino de siempre, con su marca previa.

Exigir el motivo es lo que impide usarla sobre un envío sin confirmar: ésos nunca lo tienen.

**Los otros motivos conservan la salida manual de hoy.** La función no les aplica a `RECONCILE_NO_VERIFICABLE`, donde no se sabe de quién es el comprobante, ni a `RECONCILE_CONTRADICTORIO`, donde podría ser el nuestro. Tampoco a un `ARCA_NUMBER_TAKEN` que no pasa el paso 3. En todos ellos una persona mira el comprobante en ARCA y decide, como hasta ahora.

**Costo de no tenerla.** Cada carrera perdida deja una venta que no se puede facturar, editar ni borrar. Con un cliente que comparte el punto de venta y factura seguido, puede repetirse. Por eso se diseña ahora, aunque hoy haya cero casos. El procedimiento empieza por pedirle al cliente que deje de compartirlo.

*Descartadas:*
- **Re-emitir solo.** Deja la segunda factura a un error de distancia, sin que nadie mire.
- **Anular (`voided`) y volver a facturar.** Ese estado significa «nunca se envió a ARCA», y la venta pasaría a ser editable.
- **Una pantalla para el dueño (OQ-2 b).** Candidato `fiscal-liberar-congelado-guiado`, si hay casos.

### D11 — Qué ve el dueño

El backend agrega `fiscal_frozen_reason` (`number_taken`, `unconfirmed` o nulo) donde hoy informa el congelamiento: `/sales`, `/sales-orders` y la consulta de `/admin/pagos`. Lo deriva del código de `last_error`, con la misma condición de estado. El texto crudo no se expone.

En tiempo real el motivo sale del `last_error` que ya viaja en el aviso, con una función en `lib/fiscal-comprobante.ts`. Un test compara el código del backend con el del frontend.

| Lugar | Texto |
|---|---|
| Etiqueta | «Congelado — número usado por otro sistema» |
| Explicación, en `FiscalInvoiceSummary` | «ARCA ya tiene otro comprobante con el número que se pidió para esta factura. Lo emitió otro sistema que usa el mismo punto de venta. Esta venta no tiene factura confirmada. No la factures por otro lado: escribinos a soporte@alia-data.com y lo resolvemos.» |
| Acción | `FiscalSetupAction`, que ya distingue a quien configura: «Revisar los puntos de venta» o «Ver configuración fiscal» |
| Motivo del lápiz deshabilitado y del formulario | «El número de este comprobante lo usó otro sistema en ARCA. Lo tenemos que resolver nosotros antes de que puedas editar la venta.» |

**El canal ya existe.** `soporte@alia-data.com` es el correo que publican Términos y Privacidad, hoy escrito a mano en cada página. Pasa a una constante en `lib/aliadata-contact.ts` y se muestra como enlace `mailto:`. El WhatsApp de Aliadata se descartó acá: su número es una variable del servidor, y el comprobante se dibuja en componentes de cliente de cinco pantallas.

«No la factures por otro lado» importa: si el dueño la emite a mano en ARCA y después se libera, quedan dos.

`RECONCILE_NO_VERIFICABLE` y `RECONCILE_CONTRADICTORIO` muestran el texto genérico de hoy, que es correcto para ellos. Un motivo desconocido, también.

Tokens semánticos en lo nuevo, `role="status"`, y el texto completo fuera del `title`, que en un teléfono no se ve.

### D12 — Aviso de punto de venta exclusivo

Texto fijo debajo de la lista, en `PointsOfSaleSection`, visible para todos los roles:

> **Usá este punto de venta sólo en Aliadata.** Si otro sistema factura con el mismo número, las numeraciones se cruzan y una factura puede quedar trabada. Si todavía usás otro sistema, creá en ARCA un punto de venta nuevo para Aliadata.

*Descartadas:* una casilla para confirmarlo (suma un dato que nadie verifica); bloquear el alta (no hay forma de saberlo).

**La alerta con evidencia queda como candidato.** El dato ya se guarda: si entre dos facturas nuestras el número de ARCA avanza más de uno, emitió otro. Los dos desfasajes registrados son los iniciales de un punto de venta con historia, así que hoy no habría nada que mostrar. `fiscal-alerta-pv-compartido` tiene que distinguir esos dos casos.

### D13 — Auditoría de lo ya autorizado (OQ-4)

El servicio y el script llegan con A1, porque también sirven para D14; correrlos sobre todos los autorizados es otro paso, con su OK. Recorre los autorizados con `consultar_comprobante` y la misma comparación. Antecedente y molde: `fecha_backfill.py` y su script.

- **Sólo lectura, sin `--apply`.** No puede escribir ni corregir.
- **Limitable** a una cantidad de comprobantes, por tipo y ambiente.
- **Qué prueba.** Los importes y el receptor locales son nuestros. **El número, el CAE y la fecha no:** si hubo adopción, se copiaron del otro comprobante y van a coincidir siempre. Por eso la fecha de ARCA no se compara con la guardada, sino con el lapso entre el alta y la autorización que registra el historial.
- **CUIT y ambiente:** los de `emisor_snapshot` y la columna `ambiente`. Los 6 sin ambiente se informan como no auditables, sin suponer uno.
- **Evidencia:** conteos por veredicto y, si algo difiere, los campos. Los ids van a la consola de quien la corre, nunca al repositorio.
- **Si aparece una diferencia,** se informa al PO y no se toca nada.
- **Un error de red o de ticket** se informa como «sin consultar», no como diferencia. En la corrida del completado de fechas, `FECompConsultar` falló dos veces y respondió minutos después.
- **No detecta** un comprobante ajeno idéntico. Un resultado limpio no lo descarta.

La corrida completa depende del ticket de acceso: hoy cada consulta pide uno. Va después de la Entrega C de `v31-wsaa-ticket-cache`. Si el PO la quiere antes, usa un único ticket en memoria por el puerto que el adaptador ya acepta, en un horario sin facturación: un ticket pedido por el script puede demorar unos minutos la siguiente factura real.

### D14 — La Factura C se comprueba entre A1 y A2 (OQ-5)

La sonda probó A y B. Producción emite sólo C. Si para una C faltara un campo exigido, toda reconciliación legítima terminaría congelada.

**Qué se sabe ya.** El 2026-09-27 se completó la fecha de 6 Facturas C reales con esta misma consulta (`CHANGES.md`, `factura-fiscal-imprimible`): ARCA las informó autorizadas, con el CAE guardado y una fecha legible. Faltan el importe y el documento del receptor, que nadie miró.

1. **Intento en homologación.** Si ahí existe una Factura C que el certificado de homologación pueda consultar, se usa la sonda que ya existe. No hay ninguna identificada: los comprobantes de homologación que registra la base son A y B.
2. **Lo esperable: una de producción,** con el OK del PO. La sonda no sirve: en producción exige `--confirmo-produccion` y sólo consulta catálogos (no admite `--expected`). Se usa la auditoría de A1 limitada a un comprobante, donde estén las credenciales de producción.

En la misma consulta se anota la forma de `FchProceso`. **A2 no se mergea sin esto.** Si un exigido no viene en una C, pasa a complementario para la C y se vuelve al PO con el cambio.

**Por qué dos PR.** El paso 2 necesita el comparador y la respuesta ampliada, que son código de la Entrega A. En un solo PR, cada cosa esperaría a la otra.

### D15 — Despliegue y convivencia

| Entrega | Orden | Combinaciones |
|---|---|---|
| A1 | Un PR de backend. Pasa por el envío de todas las facturas, aunque no lo cambia: se verifica en producción antes de seguir | Ninguna: no cambia la API ni la base |
| A2 | Un PR de backend y frontend, después de D14 | Pantalla vieja con backend nuevo: ignora el motivo. Pantalla nueva con backend viejo: texto genérico |
| B | Dos PR: primero la migración, verificada en producción; después el backend | Backend viejo con base nueva: no usa las columnas. Al revés no se despliega |
| C | Un PR con migración y script | El script falla sin tocar nada si la función no existe |

**Con los changes activos:**

| Change | Qué comparte | Regla |
|---|---|---|
| `v31-wsaa-ticket-cache` | `wsfe_adapter.py`: su Entrega B cambia cómo se obtiene el ticket y reintenta consultas. También el puerto y el script de fechas | Sus Entregas A y B ya están en `main` (#730 y #732; la caché vale sólo en homologación). A1 parte de ese código: se tocan zonas distintas del mismo archivo. Su candado de construcción alcanza a la auditoría y al script de D10: los dos usan la factory |
| `factura-a-b-responsable-inscripto` | `cae_relay_processor.py` y `fiscal_document_repository.py`, en su apertura de producción, ya completa en `main` (#729 y #733; detalle abajo) | Sin conflicto de lógica. Abrir A y B suma emisores que ya facturan con otro sistema: con la apertura hecha, la Entrega A es más urgente |
| `receptor-cuit-padron-arca` | Su freno se deriva de las observaciones guardadas, y su Entrega A ya está en `main` (#736) | Sin conflicto. Este change evita que la observación de una factura ajena frene a un cliente nuestro |
| `fiscal-config-rol-guard` | `FiscalSettings.tsx` ya mergeado; su delta modifica «UI de configuración fiscal» | El aviso de D12 va como requirement nuevo, para que los deltas no se pisen |
| `receptor-condiciones-iva-restantes` (Entrega A en `main`, #739) | El catálogo de condiciones de IVA del receptor: vive en `receptor_condition.py` (`RECEPTOR_CONDITIONS`) con tres condiciones nuevas, y el adaptador deriva de ahí `_CONDICION_IVA_RECEPTOR_ID` | Una sola tabla: `declared_voucher.py` la importa, sin copiarla (D6). La comparación usa la misma tabla que el envío, así que las condiciones nuevas quedan cubiertas sin tocar este change |

**Apertura de producción de `factura-a-b-responsable-inscripto`.** Se completó el 2026-12-31 en dos pasos (#729 y #733). Verificado en `main`:

- Retiró el guard D18 de `process_document` (la constante `_RI_CLOSED_IN_PRODUCTION` y el bloque «RI cerrado en producción»): ya no existe. No tocó `_reconcile_marked_document`, `reconcile_submitted` ni `ReconcileResponse`.
- `list_pending`, `list_pending_all` y `list_authorized_without_fecha` leen el ambiente del comprobante.
- La Factura A y B quedó habilitada en producción para Responsables Inscriptos.

Consecuencias para este change: el apply parte de `origin/main` actualizado; las líneas citadas acá y en la evidencia son de `5681486e` y ya se corrieron, así que manda el nombre de la función; y desde ahora también se reconcilian Facturas A y B de producción, que la comparación ya cubre.

**Número de migración.** La última en `main` al actualizar este documento es `20261106000001`. Las Entregas B y C usan el próximo libre al momento de cada apply.

Las Entregas B y C suman gates a `KPI_Validation.yml` y a `MONEY_GATES`: conflicto textual, se rebasa.

### D16 — Verificación

1. **Red de seguridad** al abrir cada PR, antes del primer rojo.
2. **Primer rojo de A2:** los dos ticks de la carrera perdida, con el adaptador real y SOAP enlatado. Hoy termina `authorized` con el CAE ajeno. No se adelanta a A1 como `xfail`: su verde está en A2, y el comportamiento de hoy ya quedó registrado en los dos arneses de `evidence/`.
3. **A1 no cambia el comportamiento.** El `FECAEDetRequest` completo de A, B y C, igual campo por campo antes y después; los mismos errores, con el mismo texto y en el mismo punto respecto de las llamadas a ARCA y de la marca; el processor sin tocar y sus tests en verde sin editarse.
4. **Comparador:** cada fila de D2 en sus tres estados; la medianoche de D3; `Iva` desordenado; `1500.0` contra `1500.00`; un centavo de diferencia.
5. **Processor:** cada veredicto, por debajo del tope y en el tope. En todos, cero llamadas a `request_cae`, `update_rejected` y `clear_submit_mark`.
6. **Adaptador:** respuestas con cada campo ausente e ilegible. `SimpleNamespace` y no `MagicMock`: en un `MagicMock` ningún campo falta.
7. **Integración contra Postgres real:** la carrera, el envío perdido y el control propio, por el repositorio verdadero.
8. **Gates SQL** en B y C, que ejecutan las funciones nuevas.
9. **Mutación:** quitar cada comparación tiene que poner en rojo algún test.

**Fakes que hay que migrar en A2.** Afirman lo mismo que antes; les falta el comprobante, y a varios la fecha no les coincide con la de la marca:

| Test | Qué le falta |
|---|---|
| `test_fiscal_riesgos_residuales.py`: `test_si_la_persistencia_del_reconciliado_falla_se_congela` | Comprobante y fecha |
| `test_factura_fiscal_fecha.py`: `test_camino_de_reconciliacion` | Comprobante. Marca de hoy con fecha fija del 2026-09-25 |
| `test_factura_ab_dominio_arca.py`: `test_marked_document_found_in_arca_is_authorized_without_resending` | `_consulta()` es un `MagicMock` sin importes, con fecha fija y una marca sin huso |
| `test_fiscal_documento_ambiente_integration.py`: `test_a_marked_document_is_reconciled_in_the_environment_it_was_sent` | Ídem, con la fecha fija del 2026-12-31 y la marca puesta por la base |

**Expectativas que cambian en A2.** No son migraciones de fake: el test afirma algo que deja de ser cierto.

| Test | Afirma hoy | Pasa a afirmar |
|---|---|---|
| `test_fiscal_riesgos_residuales.py`: `test_marcado_y_aprobado_en_arca_se_autoriza_sin_pedir_cae` | Una respuesta **sin fecha** autoriza, con `fecha_comprobante=None` | Con comprobante y fecha que coinciden, autoriza con esa fecha. Un test nuevo fija que sin fecha no hay veredicto |
| `test_factura_fiscal_backfill.py`: `test_la_reconciliacion_del_relay_sigue_en_critical` | El **adaptador** registra «se autoriza con ese CAE» | El adaptador no registra nada en `CRITICAL`; la señal se afirma en el processor, sólo con veredicto de coincidencia |

Los tests del adaptador con la fecha ausente o ilegible (`test_sin_cbtefch_queda_none_nunca_hoy`, `test_cbtefch_deforme_no_descarta_el_cae`) **no cambian**: afirman `outcome = "authorized"`, que conserva su significado. Los de `test_platform_credential_by_environment.py` tampoco: sólo cubren `unknown`.

## Límite

Una factura ajena idéntica en todo no se distingue por su contenido. Con 66 de 68 sin cliente identificado, «idéntica» quiere decir mismo importe y mismo día.

| Situación | Con la A | Con la B |
|---|---|---|
| Carrera perdida (rechazo explícito), contenido distinto | Congela | Congela, con doble prueba |
| Carrera perdida, contenido idéntico | **Adopta el ajeno** | Congela |
| Envío perdido sin respuesta, contenido distinto | Congela | Congela |
| Envío perdido sin respuesta, contenido idéntico | **Adopta el ajeno** | **Adopta el ajeno**, salvo que `FchProceso` sirva |

La última fila exige que coincidan un proceso muerto en segundos precisos, un punto de venta compartido y una factura igual del otro sistema. Lo que la elimina es no compartir el punto de venta.

## Risks / Trade-offs

- **[Una diferencia falsa congela una factura que sí es nuestra]** → Es el lado seguro: el CAE queda anotado y nada se vuelve a emitir. Lo acotan la función única, la caracterización del envío y D14.
- **[ARCA responde distinto por una Factura C]** → D14 antes del merge.
- **[Extraer la derivación cambia lo que se envía]** → Caracterización previa, el refactor en su propio commit y A1 publicado y verificado antes de A2.
- **[Un deploy cambia la derivación con un comprobante marcado en el medio]** → Diferencia falsa: congela. Antes de publicar un cambio así, verificar que no haya marcas vivas.
- **[Más congelados que antes]** → Es lo buscado: eran adopciones sin comprobar. Hoy hay cero. La Entrega C da salida a los de otro importe u otro cliente; el resto se resuelve a mano, como hoy.
- **[Un cliente con el punto de venta compartido acumula ventas trabadas]** → El aviso, la explicación en la venta y el `CRITICAL` del relay. La solución es separar los puntos de venta.
- **[Alguien usa la salida sobre un envío sin confirmar]** → La función exige el motivo `ARCA_NUMBER_TAKEN`.
- **[Un `last_error` con otro formato]** → El motivo cae en el texto genérico y la salida se niega.

## Migration Plan

1. **A1.** Verificar en producción que las facturas se siguen autorizando igual.
2. **Comprobación de la Factura C** (D14).
3. **A2.**
4. **Entrega B**, migración y después backend.
5. **Entrega C**, con su propio visto bueno.
6. **Corrida de la auditoría**, cuando el ticket se reutilice en producción y con el OK del PO.

**Verificación en producción, sólo lectura.** Después de A1: las siguientes facturas se autorizan con `attempts = 0`. Es la verificación que más importa, porque A1 toca el armado del envío. Después de A2: lo mismo, y ningún congelado nuevo. Buscar en los logs las señales `CRITICAL` nuevas. No se fuerza ningún caso real. Después de B y C: columnas, permisos y una sola definición de cada función; md5 de las cinco del relay sin cambios.

**Rollback.** A1: revertir el PR; si A2 ya está, se revierte primero A2. A2: revertir el PR; los congelados siguen congelados, y volver atrás reabre la adopción sin comprobar. B: revertir el backend; las columnas pueden quedar. C: retirar la función. Ningún paso toca comprobantes.

## Candidatos que quedan afuera

- **`fiscal-alerta-pv-compartido`**: avisar cuando la numeración de ARCA avanza entre dos facturas nuestras (D12).
- **`fiscal-cuit-emisor-fijado`**: el relay usa el CUIT actual del perfil. Si cambia entre el envío y la reconciliación, se consulta por otro CUIT, y un «no existe» ahí no demuestra nada. Leído, no ejecutado; 0 comprobantes pendientes hoy.
- **`fiscal-liberar-congelado-guiado`**: la pantalla de OQ-2 (b).
- **`fiscal-origen-de-la-autorizacion`**: que el historial distinga una autorización directa de una reconciliada.

## Open Questions

Las cinco están en `proposal.md`. **Decididas el 2027-01-01, todas por la recomendada: no se aplica ningún cambio de esta tabla.** Queda como registro de qué habría cambiado con otra opción:

| OQ | Cambio |
|---|---|
| OQ-1 (b) | No se recomienda implementarla: contradice «nunca se reintenta a ciegas» |
| OQ-1 (c) | Se suma a la Entrega B, sólo para «es otro» con rechazo guardado. Reutiliza la función de D10, que pasa a ser condición de la B |
| OQ-2 (b) | La Entrega C suma endpoint, pantalla y capacidad de rol, y necesita su propio diseño |
| OQ-2 (c) | Se retiran la Entrega C y su requirement |
| OQ-3 (b) | Se retiran la Entrega B y su requirement. En «Límite» queda sólo la primera columna |
| OQ-4 (b) | La auditoría usa un ticket en memoria y se puede correr desde A1 |
| OQ-5 (b) | Se quita D14. No se recomienda |
