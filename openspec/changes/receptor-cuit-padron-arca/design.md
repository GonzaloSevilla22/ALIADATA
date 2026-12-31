# Design — Freno por CUIT, padrón de ARCA y aviso

## Context

### Estado actual (leído en el código el 2026-12-31)

| Pieza | Qué hay |
|---|---|
| Plan de factura RI | `_fiscal_sale_invoice_plan` devuelve `blockers` y `warnings`. La vista previa y `rpc_emit_sale_invoice` usan el mismo |
| Punto de paso de las ventas | `rpc_emit_pending_cae`. Valida por sí misma antes de `rpc_next_document_number` |
| Factura C | No pasa por el plan. `rpc_emit_sale_invoice` manda DocTipo 80 sólo si el cliente es Responsable Inscripto, con `tax_id` tal como está cargado, con guiones o sin ellos |
| Bloqueo existente por observación | `_fiscal_invoice_a_block` deriva la 10234 de `fiscal_documents`. No escribe nada |
| Observaciones | `arca_observaciones` y `arca_observado_at`, escritas sólo por `rpc_fiscal_document_authorize` junto con el CAE |
| Ambiente del comprobante | `fiscal_documents.ambiente`, inmutable desde `20261099000001` |
| Control del CUIT | Dígito verificador: `is_valid_cuit` en el backend, `isValidCuit` en el frontend |

### Hallazgos que condicionan el diseño

1. **Hay dos tablas para el ticket de WSAA y ninguna se usa.** `wsaa_access_tickets` (`account_id, cuit, ambiente`) quedó inerte al pasar a la delegación. La reemplaza `platform_wsaa_tickets` (`ambiente`), que tampoco tiene código: la clase `PlatformPostgresTicketCache` que nombran los comentarios no existe. Ninguna de las dos distingue el servicio.
2. **El adapter tiene `wsfe` fijo** en el pedido de acceso (`_sign_tra`).
3. **`get_db_conn` abre una transacción por request** y la mantiene hasta responder. Un endpoint que llame a ARCA con esa dependencia retiene transacción y conexión durante toda la espera, con un corte por inactividad de 30 segundos.
4. **`zeep` es sincrónico.** El adapter lo llama dentro de funciones `async`, así que bloquea el proceso mientras espera. En el relay es tolerable; en un endpoint interactivo frenaría a todos los usuarios.
5. **El backend corre como `authenticated`.** La base no distingue una escritura del backend de una llamada directa del mismo usuario por PostgREST. Una función con `EXECUTE` para `authenticated` que reciba el resultado del padrón se podría llamar con un resultado inventado.
6. **`PUT /clients/{id}` descarta los nulos** de `tax_id`, `iva_condition` y `legal_name`. El CUIT se puede cambiar, pero vaciar el campo no lo borra.

### Restricciones que no se negocian

1. Ninguna llamada de red dentro de la transacción de emisión ni en el relay por este change.
2. Si el padrón no responde, tarda o contesta ambiguo, se avisa y se deja emitir.
3. Una observación nunca puede costar un CAE: el camino que lo guarda no suma escrituras ni locks.
4. El ambiente consultado es el del comprobante. Sin fallback entre ambientes (D17 y D19 de `factura-a-b-responsable-inscripto`).
5. Marca previa, reconciliación, congelamiento y orden de locks (`sales` → `sales_orders` → `fiscal_documents`) no cambian.
6. Toda reescritura de función parte del cuerpo vivo.

## Goals / Non-Goals

**Goals:** no repetir una factura que ARCA mandó anular; detectar un CUIT inexistente antes de emitir; que el dueño se entere aunque no esté mirando.

**Non-Goals:**
- Notas de crédito desde la app (`nc-real-emision`). Mientras tanto se anula en ARCA.
- Garantizar que ARCA no observe ni rechace. El padrón y WSFEv1 son servicios distintos.
- Consultar el padrón para cualquier cosa que no sea el CUIT de un cliente al que se le va a facturar.
- Cambiar cómo el relay obtiene su ticket (D8).
- La factura de un pago de suscripción (`rpc_emit_subscription_payment_cae`): la emite un administrador de plataforma y no es una venta.

## Fuentes de ARCA

Consultadas el 2026-12-31.

| Tema | Fuente |
|---|---|
| 10238 y demás validaciones del receptor | [Manual WSFEv1 v4.8](https://www.arca.gob.ar/ws/documentacion/manuales/manual-desarrollador-ARCA-COMPG.pdf), pp. 74-76. «Validación no excluyente» sobre `DocNro`, sin restricción de clase |
| Constancia de inscripción | [Manual v4.1](https://www.afip.gob.ar/ws/WSCI/manual_ws_sr_ws_constancia_inscripcion.pdf). WSDL de [homologación](https://awshomo.arca.gob.ar/sr-padron/webservices/personaServiceA5?WSDL) y [producción](https://aws.arca.gob.ar/sr-padron/webservices/personaServiceA5?WSDL) |
| `getPersona_v3`, en producción desde febrero de 2027 | [Manual v4.2](https://www.afip.gob.ar/ws/WSCI/Manual-Constancia-inscripcion.pdf) |
| Padrón A13 | [Manual v1.4](https://www.afip.gob.ar/ws/ws-padron-a13/manual-ws-sr-padron-a13-v1.4.pdf) |
| Autorizar un servicio en homologación | [Manual WSASS](https://www.arca.gob.ar/ws/WSASS/WSASS_manual.pdf) |
| Autorizar un servicio en producción | [Asociar certificado a un WSN](https://www.afip.gob.ar/ws/WSAA/wsaa_asociar_certificado_a_wsn_produccion.pdf) |
| Ticket de acceso | [Manual WSAA](https://www.afip.gob.ar/ws/WSAA/WSAAmanualDev.pdf), §10.6 |

**Otras observaciones del receptor.** De las que no rechazan, sólo la 10234 y la 10238 ordenan anular. 10017 (A: el receptor debe estar en el padrón y activo), 10063, 10217, 10245 y 10249 (receptor fallecido sin sucesión) informan: no frenan ni notifican. Rechazan, y no dejan nada que anular: 10015, 10069, 10242, 10243, 10246, 10247, 10248 y 10284. WSFEv1 no permite consultar un CUIT.

### Lo que no está verificado

| Duda | Quién la resuelve | Si la respuesta es mala |
|---|---|---|
| Con `cuitRepresentada` = CUIT de la plataforma, ¿se consulta a cualquier tercero sin delegación por cuenta? Es una inferencia del manual | B0 | B exigiría una delegación por cuenta: se frena y se vuelve al PO |
| ¿Cómo llega un CUIT inexistente en `getPersona_v2`: fault o `errorConstancia`? | B0 | Se usa A13 (OQ-6) |
| ¿El padrón de homologación tiene CUIT reales? Fuentes secundarias dicen que es un juego de prueba | B0 | Homologación prueba el circuito, no los datos |
| Latencia y caídas | B0 y los primeros días en producción | Se ajusta el presupuesto de D10 |
| Identificador del impuesto de un exento | B0, contador | No se concluye «exento» (D12) |
| Condiciones de uso y cuotas | PO con ARCA o contador | Sin respuesta, B no se prende en producción |
| ¿«Comprobantes en línea» deja anular una factura de web service a un CUIT inexistente? | PO con contador | Cambia el texto de ayuda, no este diseño |

## Decisions

### D1 — El freno se deriva, no se escribe (Entrega A)

`_fiscal_receptor_block(p_account_id, p_ambiente, p_cuit)` devuelve un código o NULL. Devuelve `client_cuit_observed` si existe un comprobante:

- de esa cuenta y con `ambiente = p_ambiente`,
- con `cae IS NOT NULL` (incluye al congelado por colisión de número: ARCA lo autorizó igual),
- con `receptor_doc_tipo = 80` y `receptor_doc_nro`, reducido a dígitos, igual a `p_cuit`,
- con la observación 10238 en `arca_observaciones`,
- y con `arca_observado_at` posterior a la última prueba en contrario (D3).

Es el patrón de `_fiscal_invoice_a_block`. El camino que guarda el CAE no se entera.

Como la clave es el CUIT, cambiarlo en el cliente levanta el freno, y dos fichas con el mismo CUIT quedan frenadas por igual. La comparación reduce los dos lados a dígitos porque la Factura C guarda el número con guiones si así está en el cliente.

La función usa la columna `ambiente`, sin respaldo en `emisor_snapshot`. Los terminales viejos con `ambiente` NULL son anteriores al guardado de observaciones.

*Descartadas:* una marca en `clients` (escribiría en el camino del CAE, no cubriría fichas duplicadas y habría que limpiarla al editar); buscar por `client_id` (corregir el CUIT no levantaría el freno).

### D2 — Dónde se controla (Entrega A)

| Camino | Control |
|---|---|
| Vista previa y emisión A o B | `_fiscal_sale_invoice_plan` agrega el bloqueo cuando `doc_tipo = 80` |
| Todos los de venta, incluida la Factura C y la llamada directa | `rpc_emit_pending_cae`, para `p_receptor_doc_tipo = 80` y los tres tipos de factura, antes de resolver el punto de venta y de reservar número. `P0422` |

El segundo no confía en el primero. Usa el número recibido, no el del cliente, así que también cubre una Factura C directa sin `client_id`.

**No alcanza a las notas de crédito.** La que anula la factura va al mismo receptor, y frenarla impediría resolver el problema. Hoy `rpc_emit_pending_cae` sólo acepta facturas; `nc-real-emision` tiene que respetar esta regla.

**Factura C (OQ-2).** `factura-a-b-responsable-inscripto` se comprometió a no cambiarla. Acá cambia sólo para un CUIT ya observado; en cualquier otro caso la fila, el pedido a ARCA y la pantalla quedan iguales. El gate lo compara campo por campo.

**Una B rechazada por 10015 no frena.** No tiene CAE, no hay nada que anular y el usuario ya ve el rechazo.

**Comprobantes en cola.** Si hay otro `pending_cae` al mismo CUIT cuando llega la 10238, sale igual. El freno alcanza a las emisiones nuevas, como el de la 10234.

### D3 — La salida del freno (Entrega A, OQ-1)

Levantan el freno, si son posteriores a la observación:

1. la confirmación de un dueño o administrador (`confirmed_at`);
2. una verificación en el padrón con resultado `exists` (`padron_checked_at`, desde la Entrega B).

Una 10238 posterior vuelve a frenar: es lo que ARCA dijo sobre un comprobante real y pesa más que las dos.

`rpc_confirm_receptor_cuit(p_client_id uuid)`, `SECURITY DEFINER`:

- resuelve la cuenta con `current_account_ids()` y exige dueño o administrador con `_account_assert_capability`;
- lee el CUIT de la ficha del cliente y el ambiente del perfil: ninguno viaja como parámetro;
- exige que haya un freno activo (`P0409` si no lo hay), para que nadie confirme por adelantado;
- pone la fecha con `clock_timestamp()`, la misma fuente que `arca_observado_at`. Con `now()` se desordenan dentro de una transacción (ya pasó en D21 de `factura-a-b`);
- guarda `confirmed_by` y deja una fila en `audit_logs` con el cliente y el ambiente, sin el CUIT.

El backend declara `CAN_CONFIRM_RECEPTOR = {owner, admin}` en `core/rbac.py`, con el test de espejo de las demás capacidades.

*Descartada:* que confirme cualquiera que pueda facturar. Quien tiene apuro por emitir no debería ser quien declara correcto el dato.

### D4 — Modelo de datos

```
fiscal_receptor_checks
  account_id           uuid  FK accounts ON DELETE CASCADE
  ambiente             text  homologacion | produccion
  cuit                 text  11 dígitos
  confirmed_at         timestamptz   ┐ Entrega A
  confirmed_by         uuid          ┘
  padron_status        text  exists | not_found | inactive        ┐
  padron_iva_condition text  responsable_inscripto | monotributista│ Entrega B
  padron_checked_at    timestamptz  último resultado definitivo   │
  padron_attempted_at  timestamptz  último intento                ┘
  PRIMARY KEY (account_id, ambiente, cuit)
```

Una sola tabla responde «qué sabemos de este CUIT». La Entrega A la crea con las dos columnas de confirmación; B agrega las suyas.

**No se guardan** nombre, domicilio ni la respuesta de ARCA: son datos de terceros con condiciones de uso sin confirmar. Lo que el usuario acepta queda en su cliente.

**Por cuenta, aunque el dato sea público.** Una tabla compartida ahorraría consultas, pero dejaría inferir qué CUIT factura otra cuenta y complicaría la RLS.

### D5 — Seguridad

| Objeto | `anon` | `authenticated` | Quién escribe |
|---|---|---|---|
| `fiscal_receptor_checks` | Nada | `SELECT` de la cuenta activa, por RLS | `rpc_confirm_receptor_cuit` y el backend por el contexto de servicio |
| `fiscal_padron_settings` | Nada | Nada; la leen las funciones internas | Soporte |
| `platform_wsaa_tickets` | Nada | Nada (se revocan los privilegios heredados) | Backend, contexto de servicio |
| `_fiscal_receptor_block`, `_fiscal_record_padron_result`, barrido de D13 | Sin `EXECUTE` | Sin `EXECUTE` | — |
| `rpc_confirm_receptor_cuit` | Sin `EXECUTE` | `EXECUTE` | — |

Toda función lleva `SET search_path` y filtra por `account_id` de forma explícita. El ticket permite operar en nombre de la plataforma: nunca se registra en logs ni sale en una respuesta.

**El resultado del padrón se guarda por el contexto de servicio** (hallazgo 5), con la cuenta que el backend ya autorizó. El ticket exige lo mismo, porque ningún usuario debe poder leerlo. Es una cuarta categoría de endpoint y se declara en la spec `python-backend`. No usa la clave `service_role`: es `get_service_conn`, como el relay.

*Descartada:* una función con `EXECUTE` para `authenticated` que reciba el resultado. Un vendedor podría declarar «existe» y saltear la confirmación del dueño.

### D6 — La verificación corre fuera de la emisión (Entrega B)

`POST /fiscal/receptor-checks` recibe un CUIT. Tres pasos, sin conexión retenida en el del medio:

1. **Contexto de request, transacción corta.** Autoriza con el mismo criterio que guardar un cliente, resuelve cuenta y ambiente, valida el dígito verificador y aplica el límite (D10). Se cierra.
2. **Sin base.** Consulta a ARCA en un hilo aparte, con presupuesto de tiempo.
3. **Contexto de servicio, transacción corta.** Guarda el resultado.

`get_db_conn` se separa en un administrador de contexto reutilizable y la dependencia actual pasa a envolverlo, sin cambiar su comportamiento. El endpoint usa el primero directamente.

Quién lo dispara:

| Momento | Espera el usuario |
|---|---|
| Después de guardar un cliente con CUIT nuevo o cambiado | No. El cliente ya se guardó |
| «Verificar en ARCA» en el formulario | Sí, con indicador |
| Al abrir la vista previa, si falta el dato o venció | Hasta 6 segundos; la factura ya se ve |

La Factura C no espera nunca. `rpc_emit_pending_cae` lee lo que haya.

*Descartadas:* consultar en la RPC con `http` o `pg_net` (red dentro de la transacción); consultar en el relay (tarde y en el camino del CAE); un trabajo por `pg_cron` cada minuto (demasiado lento para el botón y la vista previa).

### D7 — Qué servicio y cómo se interpreta (OQ-6)

`ws_sr_constancia_inscripcion`, método `getPersona_v2`, con `cuitRepresentada` = CUIT de la plataforma del ambiente. La migración a `getPersona_v3` se evalúa cuando esté en producción.

| Respuesta | Resultado | Se guarda |
|---|---|---|
| `datosGenerales` con `estadoClave` activo | `exists` | Sí |
| `datosGenerales` con otro `estadoClave` | `inactive` | Sí |
| Mensaje reconocido de «no existe», de una lista cerrada tomada de B0 | `not_found` | Sí |
| `errorConstancia` con cualquier otro mensaje | ambiguo | Sólo el intento |
| Fault, timeout, error de red, de ticket o de lectura | no disponible | Sólo el intento |

**`errorConstancia` no significa «no existe»**: el anexo del manual lista bloqueos de constancia de contribuyentes que existen. Por defecto es ambiguo.

**Un intento fallido no borra un resultado anterior.** Se actualiza sólo `padron_attempted_at`.

Si B0 muestra que el servicio no distingue el inexistente, se usa `ws_sr_padron_a13`, que responde «La Clave (CUIT/CUIL) consultada es inexistente» o «…se encuentra INACTIVA», y se resigna la condición de IVA. No se combinan los dos: sería doble autorización y doble latencia.

### D8 — El ticket de acceso, por servicio

`platform_wsaa_tickets` gana `service` y su clave pasa a `(service, ambiente)`. Se escribe la clase que falta, sobre esa tabla, y `_sign_tra` recibe el servicio. `wsaa_access_tickets` sigue inerte.

- Se reutiliza con 30 minutos de margen antes del vencimiento.
- Si dos procesos piden a la vez, WSAA rechaza al segundo («ya posee un TA valido»). El segundo relee la tabla una vez; si no hay ticket, el resultado es «no disponible».
- Si la caché falla, la consulta es «no disponible». No se insiste.

**El relay no usa esta caché en este change.** El manual exige que el CUIT representado figure en las relaciones que lista el propio token. Un ticket guardado hasta 12 horas no incluiría a una cuenta que delegó después de emitido, y su primera factura podría fallar. Hoy cada pedido trae las relaciones frescas. Es una inferencia sin probar, pero alcanza para no tocar el camino crítico de paso. Queda como candidato `wsaa-ticket-relay`, con reintento sin caché ante un error de delegación. El ticket del padrón no sufre esto si, como se supone, siempre consulta con el CUIT de la plataforma.

*Descartadas:* la caché en memoria (se pierde en cada reinicio de Render, y pedir otro ticket con uno vigente falla); `wsaa_access_tickets` (es por cuenta y el ticket es de la plataforma).

### D9 — Qué hace la emisión con el dato (Entrega B2, OQ-5)

| Dato guardado | Vista previa | `rpc_emit_pending_cae` |
|---|---|---|
| `exists` | Nada | Emite |
| `not_found` de hasta 7 días, sin confirmación | Bloqueo `client_cuit_not_in_padron` | `P0422` |
| `not_found` más viejo | Aviso `client_cuit_not_verified` | Emite |
| `inactive` | Aviso `client_cuit_inactive`: ARCA la va a rechazar | Emite |
| Condición de IVA distinta | Aviso `client_condition_mismatch` | Emite |
| Sin dato, vencido o no disponible | Aviso `client_cuit_not_verified`: «No pudimos verificar el CUIT en ARCA. Podés emitir igual» | Emite |
| Interruptor apagado | Como si no hubiera padrón | Emite |

La regla nueva vive en `_fiscal_receptor_block`, que ya consultan el plan y `rpc_emit_pending_cae`. **B no vuelve a reescribir `rpc_emit_pending_cae`.**

El tope de 7 días evita que un «no existe» viejo frene para siempre si ARCA deja de responder. La confirmación de D3 levanta también este bloqueo, y un `not_found` posterior no la anula: sólo una 10238 lo hace.

El inactivo no frena porque ARCA rechaza el comprobante y no queda nada que anular.

### D10 — Presupuesto de tiempo y límites

| Concepto | Valor inicial |
|---|---|
| Intentos | 1 |
| Total de la consulta, incluidos ticket y WSDL | 5 s en el servidor, 6 s en la pantalla |
| Vigencia de `exists` | 30 días |
| Vigencia de `not_found` e `inactive` | 24 horas; después se vuelve a consultar |
| Límite por cuenta | 20 consultas por hora |
| Pausa por fallas | 3 seguidas en un ambiente: 5 minutos sin consultar |
| Con dato vigente | 0 llamadas a ARCA |

La consulta corre en un hilo (hallazgo 4) y el cliente SOAP se reutiliza por proceso y ambiente, para no bajar el WSDL cada vez. Las constantes del relay (20 s y 45 s) no se comparten: allá conviene esperar, acá no.

Si se agota el tiempo mientras se pedía un ticket nuevo, el hilo termina y lo guarda igual, para que sirva al próximo.

El límite por cuenta evita que el endpoint se use para recorrer el padrón. Los valores se revisan con lo medido en B0.

### D11 — Interruptor sin deploy

`fiscal_padron_settings(ambiente PK, lookup_enabled, block_on_not_found)`, con todo en `false` al nacer. Permite prender homologación primero, prender la consulta sin el freno y apagar cualquiera de los dos con un `UPDATE`, con efecto en la operación siguiente. Lo leen el backend y `_fiscal_receptor_block`.

*Descartada:* una variable de entorno. En Render cambiarla reinicia el servicio y la base no la ve.

No tiene pantalla: se espera moverla dos o tres veces. Si se usa seguido, corresponde sumarla al panel de administración.

### D12 — Condición de IVA y datos para completar (Entrega B1, OQ-7)

- `datosMonotributo` presente → monotributista. Impuesto IVA activo en `datosRegimenGeneral` → Responsable Inscripto. Cualquier otra combinación no concluye nada: no se infiere «exento» ni «consumidor final». Los identificadores se fijan con la respuesta real de B0.
- La respuesta de «Verificar en ARCA» incluye razón social, domicilio fiscal y condición. El formulario muestra lo cargado y lo de ARCA, y «Usar estos datos» completa los campos. El usuario guarda después, como siempre.
- La letra de la factura sigue saliendo de la condición guardada en el cliente. Con una diferencia, el aviso ofrece corregirlo.

*Descartada:* actualizar el cliente solo. Cambia la letra y los datos impresos de una factura sin que nadie lo decida.

### D13 — Aviso de comprobante observado (Entrega C, OQ-8)

`_produce_fiscal_observation_alerts()`, cada 5 minutos por `pg_cron`. Busca comprobantes con CAE, `arca_observado_at` de los últimos 7 días y observación 10234 o 10238, e inserta en `events` un `FiscalDocumentObserved` por comprobante. Sólo lee `fiscal_documents`, sin locks.

- **Dedup.** Índice único parcial `events (aggregate_id) WHERE event_type = 'FiscalDocumentObserved'`, con `ON CONFLICT DO NOTHING`. A diferencia del resumen de cobranzas, que se repite por día, acá es uno por comprobante para siempre.
- **Contenido.** Id del comprobante, tipo, punto de venta, número, ambiente y códigos. Sin nombre, CUIT ni importe.
- **Entrega.** `_notification_from_event` suma el tipo a su lista (pasa de 10 a 11), con severidad `urgent` y destino `URGENT_FISCAL`, que hoy son los dueños. Misma firma.
- **Asientos.** No entra en el conjunto canónico de eventos contables.
- **Pantalla.** Rótulo en la campana y destino `/ventas`, donde el fix de pantalla ya muestra la alerta y sus acciones.

Los códigos que obligan a anular quedan escritos en el frontend (`ARCA_OBSERVATION_RULES`) y en el barrido. Un test lee los dos y falla si divergen.

*Descartadas:* emitir el evento en `rpc_fiscal_document_authorize` o con un disparador sobre `fiscal_documents` (suma una escritura a la transacción del CAE: si falla, se pierde el CAE); que lo inserte el relay después (una caída entre los dos pasos pierde el aviso).

### D14 — Pantallas

**Bloqueo en la vista previa.** Los dos códigos nuevos entran en `CLIENT_BLOCKERS`. El botón dice «Corregir el CUIT del cliente» y abre `ClientFixDialog`. Dueño y administrador ven además «El CUIT es correcto», que pide una segunda confirmación: «Si ARCA vuelve a observarlo, vas a tener que anular también la próxima factura».

**Factura C.** `EmitInvoiceButton` abre un diálogo con el mismo contenido cuando el rechazo trae uno de esos códigos. No llama a `onEmitFailed`, porque en `/ventas` desmonta la fila y se llevaría el diálogo. El contenido es un componente compartido.

Quien no puede confirmar lee «Si el CUIT es correcto, pedile al dueño o a un administrador que lo confirme».

**Vaciar el CUIT.** Por el hallazgo 6, borrar el campo no tiene efecto. La Entrega A lo corrige con el mismo criterio de tres estados que ya usa `fiscal_address`: si no, quien intente resolver el freno quitando el CUIT vería «Cliente actualizado» y seguiría frenado.

Tokens semánticos, foco al título, `role="status"` durante la verificación y acciones apiladas en mobile.

### D15 — Verificación

1. **Gates SQL que ejecutan las funciones.** Freno en A, B y C; CUIT con y sin guiones; otra cuenta; otro ambiente; comprobante sin CAE; secuencia que no avanza; confirmación por cada rol; nueva 10238 después de confirmar; C sin freno idéntica a la de hoy; privilegios de tabla y función; barrido dos veces.
2. **Integración** (`integration and not arca`): vista previa, emisión y confirmación por HTTP contra Postgres real, y el endpoint de verificación con un cliente SOAP falso para cada fila de D7. Un caso comprueba que no hay conexión tomada mientras el falso espera, y otro que el proceso atiende otros pedidos.
3. **Control negativo.** Con el padrón caído, la emisión tarda lo mismo y sale.
4. **Homologación.** A: la cuenta de pruebas ya tiene el caso. B: matriz de B0 repetida desde la app.
5. **Visual.** Desktop y mobile, claro y oscuro.

## Risks / Trade-offs

- **[El freno traba una venta legítima]** → Salida inmediata del dueño o administrador. Si no están, el vendedor registra la venta y la factura después: el freno es sobre la factura, no sobre la venta.
- **[Homologación observa CUIT reales porque su padrón es de prueba]** → El freno es por ambiente y se levanta confirmando.
- **[Dos reescrituras cruzadas de `rpc_emit_pending_cae`]** → Cuerpo vivo, control de md5 y orden declarado en el proposal.
- **[Se interpreta como «no existe» algo que no lo es]** → Lista cerrada de mensajes, ambiguo por defecto, tope de 7 días, confirmación e interruptor.
- **[ARCA cambia el texto del mensaje]** → El caso cae en «ambiguo»: se deja de frenar, nunca se frena de más. Se registra para detectarlo.
- **[El usuario emite antes de que termine la verificación]** → La vista previa espera hasta 6 segundos y después deja emitir. Es la política elegida.
- **[El vendedor cambia el CUIT por otro inventado]** → El dígito verificador y el padrón lo cubren en parte. No es objetivo de este change impedir una carga maliciosa.
- **[La plataforma queda como consultora de datos de terceros]** → No se guardan nombre ni domicilio, hay límite por cuenta y B no se prende en producción sin la respuesta sobre condiciones de uso.
- **[La campana llega sólo a los dueños]** → Es el mapeo actual de `URGENT_FISCAL`. Ampliarlo toca todos los avisos fiscales.
- **[La observación se guardó hace más de 7 días sin aviso]** → Sólo pasaría con el barrido detenido una semana. La alerta en la venta sigue estando.

## Migration Plan

Los números de migración se asignan en cada apply. El siguiente a `20261099000001` lo toma `fiscal-config-rol-guard`.

1. **Entrega A.** Migración, backend y frontend en un PR. La base nueva funciona con el frontend viejo: el bloqueo se ve con su mensaje, sin el botón de confirmar.
2. **Entrega B0.** Script de prueba fuera del producto y evidencia sin CUIT ni nombres. Decisión del PO.
3. **Entrega B1.** Ticket, cliente del padrón, tabla ampliada, endpoint y formulario. Nace apagada. Se prende la consulta en homologación y, con el trámite hecho, en producción.
4. **Entrega B2.** Vista previa y freno por `not_found`. Se prende después de una semana de resultados sin falsos «no existe».
5. **Entrega C.** Independiente de B. Puede ir antes.

**Rollback.** A: recrear las dos funciones con el cuerpo anterior, guardado en `evidence/`; la tabla puede quedar. B: `UPDATE` del interruptor, sin deploy. C: `cron.unschedule`. Ningún paso modifica comprobantes ni clientes.

## Hallazgos laterales

No se corrigen acá. Quedan como candidatos:

- **`factura-c-doctipo-cuit`.** En la Factura C, un cliente monotributista o exento con CUIT viaja con DocTipo 96 (DNI) y 11 dígitos. Está en `rpc_emit_sale_invoice` y es anterior a la A y la B. Como no es DocTipo 80, este change no lo alcanza. Falta ver qué responde ARCA.
- **`wsaa-ticket-relay`.** El relay pide un ticket por comprobante. Dos facturas seguidas pueden chocar con la retención de WSAA y esperar al reintento (D8).
- **Llamadas sincrónicas en el relay.** Bloquean el proceso mientras ARCA responde (hallazgo 4).

## Open Questions

Las nueve están en `proposal.md`, con recomendación. Las dudas técnicas sobre ARCA están en «Lo que no está verificado».
