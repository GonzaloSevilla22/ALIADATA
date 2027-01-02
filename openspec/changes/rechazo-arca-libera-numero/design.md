# Design — Un rechazo de ARCA termina la factura y libera su número

## Context

Governance **CRÍTICO**. Código leído el 2027-01-02 sobre `main` en `277d74fb`. Ubicar por nombre de función.

### Por qué pasa

El relay no distingue «ARCA rechazó» de «algo falló después de marcar».

1. El adaptador escribe la marca (`arca_requested_number` + `cae_submit_started_at`) antes del `FECAESolicitar`. Es correcto y no cambia.
2. ARCA responde `Resultado = R`. `_call_wsfe` devuelve un `CAEResponse` con el código en `error_code`, igual en su forma a un `Fault` o a una conexión que no se abrió.
3. En `process_document`, la rama de error ve `marca_del_tick.viva` y va a `_retry_or_freeze_reconcile`, que **nunca rechaza**: reprograma y conserva la marca.
4. Al vencer el backoff, `_reconcile_marked_document` consulta. ARCA dice que el número no existe (602, con el último autorizado por debajo). Se limpia la marca y se suma un intento.
5. El tick siguiente **vuelve a enviar lo mismo** y ARCA vuelve a rechazar. Vuelta al paso 2.

La reconciliación sí demuestra que el número no existe, pero interpreta «el envío nunca llegó». No sabe que ARCA lo rechazó.

### Qué se midió al ejecutarlo

`WSFEAdapter` y `CAERelayProcessor` reales, SOAP y repositorio simulados, rechazo 10015 permanente, reloj por minutos:

| Caso | Envíos | Minutos con el número retenido | Final |
|---|---|---|---|
| Sin fallos previos | 5 | 186 de 190 | `pending_cae`, `attempts = 10`, sin marca ni congelamiento |
| Con un fallo previo | 5 | 137 de 141 | **Congelado** |

**Corrige la descripción inicial**, que esperaba `rejected` al agotar los intentos. Con marca viva el relay no llega a `update_rejected` por ningún camino:

- **Final 1, pendiente sin dueño.** El último intento lo suma `rpc_fiscal_document_clear_submit_mark`, que deja `attempts = 10` en `pending_cae`. `claim_pending` exige `attempts < 10`: nadie lo vuelve a tomar. La pantalla dice «En trámite» para siempre, y «Volver a facturar» no aparece. Editar la venta sí lo anula.
- **Final 2, congelado.** El último intento es un envío. El tope congela, aunque ARCA haya respondido.

El que sí termina `rejected` es **el vecino**. `mark_submit_started` le falla por `fiscal_documents_submit_mark_uq`, el hook relanza, el adaptador lo convierte en `WSFE_ERROR`, no hay marca del tick, y la rama común suma intentos y rechaza en el tope. En la simulación, sus siete primeros intentos se fueron en choques; en homologación se vio a comprobantes agotarlos todos.

El índice funciona bien: impide pedir dos veces el mismo número. Lo que está mal es tratar el choque como un fallo.

### Reglas que no se rompen

| Regla | Cómo se respeta |
|---|---|
| Marca previa antes de todo `FECAESolicitar`; reconciliación en todo reintento con marca | No se tocan. El cierre exige la misma prueba que hoy limpia la marca |
| Un envío no confirmado se congela y no se reintenta a ciegas | `submitted = True` sigue yendo a `freeze_unconfirmed`. La función nueva se niega sobre un congelado |
| El stub jamás opera en producción | El guard de ambiente se evalúa antes, igual que hoy |
| Orden de locks `sales → sales_orders → fiscal_documents` | La función nueva toma sólo `fiscal_documents` |
| `fiscal_documents` y `document_sequences` sin escritura por PostgREST; RPC del relay internas | Función nueva con `REVOKE` a `PUBLIC`, `anon` y `authenticated` |
| Una venta es inmutable sólo si su comprobante salió hacia ARCA | D6 |
| Toda reescritura parte del cuerpo vivo; `DROP + CREATE` resetea permisos | No se reescribe ninguna función existente. Si el apply descubre que hace falta, parte de `pg_get_functiondef` |

## Goals / Non-Goals

**Goals:**

- Que un rechazo por datos termine en el acto, con motivo, y libere el número.
- Que ningún comprobante sano gaste intentos por culpa de otro.
- Que ningún comprobante quede pendiente sin que nadie lo procese.

**Non-Goals:**

- Validar los datos antes de enviar.
- Decidir de quién es un comprobante encontrado en ARCA.
- Cambiar backoff, tope de intentos o lease para los fallos transitorios.
- Interpretar respuestas de ARCA que hoy congelan (OQ-4).

## Decisions

### D1 — Cuatro resultados de un envío

| Resultado | Cómo se reconoce | Qué hace el relay |
|---|---|---|
| **Rechazo definitivo** | `Resultado` exactamente `R`, al menos un código legible y ninguno reintentable (D2) | Verifica la ausencia (D3) y cierra (D4) |
| **Rechazo reintentable** | `R` con 10016, o sin ningún código legible | Como hoy: conserva la marca y reconcilia |
| **Fallo transitorio** | `Fault`, conexión que no se abrió, WSAA, error previo al envío | Como hoy |
| **Envío no confirmado** | `submitted = True` | Como hoy: congela |

Hoy el `else` de `_call_wsfe` trata como rechazo cualquier `Resultado` distinto de `A`, incluso vacío. Pasa a ser estricto sólo para la señal nueva: con otro valor, `rejected_by_arca` queda falso y el recorrido es el actual.

`CAEResponse` suma `rejected_by_arca` (falso por omisión), con **la misma definición** que fija D8 de `reconciliacion-verifica-comprobante`, y `rejections`, la lista de códigos y mensajes. Quien llegue segundo la reutiliza.

### D2 — Qué códigos son definitivos (OQ-1)

Todos menos los de una lista corta de reintentables, que hoy tiene uno: **10016**. Significa que el número o la fecha no es el que sigue. Lo produce una carrera con otro sistema, no un dato de la venta, y qué hacer después lo decidió el PO en `reconciliacion-verifica-comprobante` (OQ-1 a).

Los costos de equivocarse no son parejos:

| Error | Consecuencia |
|---|---|
| Dar por definitivo algo pasajero | El usuario toca «Volver a facturar». No hay doble emisión: la ausencia se verificó |
| Dar por pasajero algo definitivo | El problema de hoy |

Por eso la lista es de excepciones. La decisión vive en una función pura de un módulo nuevo (`services/fiscal/arca_rejection.py`), junto con la lista.

**Se miran todos los códigos**, no sólo el primero de `Observaciones` como hoy, y también los de `Errors` si acompañan al detalle. Un 10016 en segundo lugar cuenta. Sin ningún código legible no se puede descartar un 10016, así que no es definitivo.

*No verificado:* que ningún otro código de rechazo sea pasajero. La tarea 1.2 revisa la tabla del manual de WSFEv1 antes de escribir código.

### D3 — La ausencia se verifica en el momento y con el mismo ticket (OQ-2)

Después de un rechazo definitivo, el adaptador hace `FECompConsultar` del número pedido y, ante un 602, `FECompUltimoAutorizado`. Es la misma consulta de la reconciliación: se extrae el núcleo de `_consultar_fecompconsultar` para que reciba cliente y autenticación ya armados. El resultado viaja en `CAEResponse.absence_check`, un `ReconcileResponse`. El adaptador informa; decide el processor.

**Ausencia demostrada** = `outcome == "not_found"` y `ultimo_autorizado < número pedido`. Es la condición que hoy habilita a limpiar la marca.

**Por qué con el mismo ticket.** Llamar a `reconcile_submitted` pediría otro ingreso a WSAA segundos después del anterior. En producción la caché del ticket está apagada y ARCA puede negar un segundo ingreso muy seguido.

**Tiempo.** El peor caso documentado del envío es 224 s y las dos consultas suman hasta 90 s: pasarían el lease de 300 s. Por eso la verificación **sólo empieza si transcurrieron 180 s o menos**. Si no, se saltea y resuelve el tick siguiente. Aun con el lease vencido no habría doble emisión: el documento está marcado y otro tick sólo consultaría.

La verificación nunca levanta. Cualquier falla equivale a «sin demostrar»:

| Verificación | Qué hace el relay |
|---|---|
| Ausencia demostrada | Cierra (D4) |
| Hay un comprobante en ese número | No lo adopta en este tick. Conserva la marca y reconcilia el siguiente, con las reglas vigentes |
| Sin respuesta, contradictoria o salteada | Conserva la marca y reintenta la consulta, como hoy |

*Descartadas:* cerrar sólo con el `R` (una respuesta equivocada sobre un estado terminal permite dos facturas); limpiar la marca sin consultar (descartada también en `reconciliacion-verifica-comprobante`, D8); dejar la verificación para el tick siguiente guardando el rechazo (un minuto más de retención y una escritura extra, para llegar a lo mismo).

### D4 — Cerrar y liberar en una sola escritura

`rpc_fiscal_document_reject` se niega con `P0438` sobre un documento marcado. Ese guard es correcto y **no se afloja**. Se agrega una función con otro contrato:

```
rpc_fiscal_document_reject_absent(
  p_doc_id uuid, p_requested_number bigint, p_last_authorized bigint,
  p_reason text, p_rejections jsonb DEFAULT NULL) RETURNS boolean
```

Bajo `FOR UPDATE` de la fila:

- Devuelve `false` si el documento ya no está `pending_cae`.
- Levanta `P0438` si no hay marca, si está congelado, si el número de la marca no es `p_requested_number`, o si `p_last_authorized` es NULL o no es menor. La base repite el control: no confía en quien la llama.
- En un solo `UPDATE`: `status = 'rejected'`, marca y número en NULL, `next_attempt_at` en NULL, `last_error` y `arca_rechazos`. Después registra la transición con `rpc_record_fiscal_transition`, con el número pedido y el último autorizado en el motivo.

**Por qué una sola escritura.** Limpiar y después rechazar deja una ventana: si el proceso muere en el medio, el documento queda sin marca y se reenvía.

**Por qué se borra la marca**, si el índice ya excluye a los `rejected`. Porque `/sales` deriva de `cae_submit_started_at` el dato «ya se envió a ARCA», y la pantalla lo usa para explicar por qué no se puede editar. Con la marca puesta, una venta rechazada diría que espera respuesta. El rastro queda en el historial.

**`arca_rechazos jsonb`**, NULL, con la forma de `arca_observaciones`. No se reutiliza esa columna: el freno por CUIT observado se deriva de ella y es sobre comprobantes autorizados. Un `p_rejections` con forma inesperada se guarda como NULL y no impide cerrar.

Interna: `SECURITY DEFINER`, `search_path`, `REVOKE` y `GRANT` en el mismo archivo.

Si la función falla o no existe, el processor sigue por `_retry_or_freeze_reconcile`. La marca quedó puesta: no se pierde nada.

### D5 — Cierre al agotar intentos

La misma función cierra un documento que llega al tope **con la ausencia demostrada**, aunque no haya un rechazo definitivo:

- En `_reconcile_marked_document`, rama `not_found`: si `attempts + 1` alcanza el tope, cierra en vez de limpiar. Elimina el final 1.
- En la rama de error con marca del tick: si alcanza el tope y la verificación demostró la ausencia, cierra en vez de congelar. Elimina el final 2 para los rechazos.

Por debajo del tope, `not_found` limpia y reenvía como hoy. Un `Fault` o una conexión que no se abrió no traen verificación: en el tope siguen congelando.

`arca_rechazos` queda NULL si no hubo rechazo, y la pantalla lo distingue (D8).

### D6 — Qué pasa con la venta

| Momento | Hoy | Con el change |
|---|---|---|
| Entre la marca y la respuesta | Inmutable | Inmutable, unos segundos más por la verificación |
| Rechazada | Inmutable por tramos durante unas tres horas; al final, trabada o congelada | `rejected`: editable, borrable y re-facturable |

No hace falta tocar `_fiscal_void_pending_for_sale_edit` ni `rpc_emit_sale_invoice`: los dos ya tratan `rejected` como «nunca tuvo efecto fiscal». La diferencia es que ahora se llega. La venta se libera **en la misma transacción** que demuestra la ausencia, nunca antes.

Si el usuario edita justo durante el cierre, el `NOWAIT` del helper le pide reintentar, como con cualquier escritura del relay.

El número local no se reutiliza. No deja hueco en ARCA: el número que se pide es siempre el último autorizado más uno.

### D7 — Esperar el número no es un intento (OQ-3)

`mark_submit_started` del repository traduce **sólo** la violación de `fiscal_documents_submit_mark_uq`, por nombre de constraint, a una excepción de dominio. Cualquier otro error sale como hoy. El hook la anota en `_MarcaDelTick` y la relanza: el envío no sale.

El processor mira esa anotación **antes** de la rama de error y reprograma con el **mismo** `attempts`.

**Cuándo vuelve.** Un minuto después del `next_attempt_at` de quien retiene el número, con un mínimo de un minuto y un máximo de 60. Si ya no lo retiene nadie, en un minuto. Así no consulta a ARCA cada minuto: en producción cada consulta pide un ticket.

**Por qué no hay espera infinita.** Quien retiene termina siempre: autorizado, rechazado, limpio o congelado, y el índice excluye a los congelados. El tope de intentos lo acota.

Se registra en `WARNING`, con los ids internos de los dos comprobantes y sin datos del cliente. La pantalla sigue diciendo «En trámite», que es cierto.

*Descartadas:* ordenar la cola para que nunca choquen (el índice seguiría siendo necesario y el choque, posible); saltear al vecino antes de llamar a ARCA (una segunda definición de «número retenido»).

### D8 — Qué ve el usuario

`/sales`, `/sales-orders` y la consulta de `/admin/pagos` informan `fiscal_rejections` sólo con estado `rejected`. `last_error` no sale: es texto interno.

Los textos van en una tabla de `lib/fiscal-comprobante.ts`, hermana de la de observaciones:

| Caso | Texto | Acción |
|---|---|---|
| 10015 | «ARCA rechazó esta factura: el CUIT del cliente no está en sus registros. No se emitió nada. Corregí el CUIT y volvé a facturar.» | Corregir el CUIT del cliente (`ClientFixDialog`) |
| 10247 | «…el CUIT del cliente figura inactivo en ARCA…» | La misma |
| Otro código | «ARCA rechazó esta factura (código N): mensaje de ARCA. No se emitió nada.» | — |
| Sin rechazo guardado | «No se pudo autorizar esta factura después de varios intentos. No se emitió nada. Podés volver a facturar.» | — |

El texto de ARCA se muestra como texto plano. El último caso cubre también los rechazos anteriores al deploy.

- El UPDATE de Realtime ya trae la columna, como con las observaciones: el motivo aparece sin recargar.
- `EmitInvoiceButton` muestra el motivo y vuelve a ofrecer la emisión si el rechazo llega en la misma sesión.
- `/ventas/ordenes` gana «Volver a facturar» para `rejected` y `voided`, con `EmitInvoiceButton`.
- La descripción de `ClientFixDialog` habla de anular una factura emitida: acá necesita otra.
- «Rechazado por AFIP» pasa a «Rechazado por ARCA», y su color literal a tokens semánticos.

**Límite.** La re-emisión de un pago de suscripción está bloqueada en la base aunque el anterior esté rechazado (`already_emitted`). `/admin/pagos` muestra el motivo y no ofrece volver a emitir. Candidato `suscripcion-reemitir-rechazada`.

### D9 — Entregas y convivencia

| Entrega | Contenido | Combinaciones durante el deploy |
|---|---|---|
| A | D7. Backend | Ninguna |
| B1 | Columna y función | Backend viejo: no las usa |
| B2 | D1 a D5. Backend | Sin la función: reintenta como hoy |
| C | D8. Lecturas y pantalla. Después de B1 | Pantalla nueva con backend viejo: texto genérico |

Cada PR se verifica en producción antes del siguiente. C va enseguida de B2.

**Con `reconciliacion-verifica-comprobante`:**

- **Código.** Su A2 cambia la rama `authorized` de `_reconcile_marked_document`; acá se tocan `not_found` y la rama de error. Conviene que A y B de este change vayan primero, porque A2 espera una comprobación. Sus tests afirman «cero `update_rejected` y cero `clear_submit_mark`» sólo para los veredictos sobre un comprobante encontrado: no chocan.
- **Su Entrega B** sigue siendo necesaria para el 10016 y para los rechazos sin verificar. Los definitivos verificados terminan acá. Reutiliza `rejected_by_arca`.
- **Sus md5** de las cinco funciones del relay siguen valiendo: no se reescribe ninguna.
- **Specs.** Los dos changes afectan «Un envío a ARCA no confirmado congela el documento», que hoy dice que un documento marcado nunca pasa a `rejected`. Dos deltas `MODIFIED` sobre un mismo requirement se pisan al archivar. Por eso acá la excepción va en un requirement **nuevo**, que la declara de forma explícita, y se integra al texto del otro al cerrar (tarea 10.3).

**Con `receptor-cuit-padron-arca`:** su Entrega B evita la mayoría de los 10015. No reemplaza a este change: el padrón puede no responder y hay otros rechazos.

### D10 — Verificación

1. **Primer rojo de A:** dos documentos del mismo punto de venta, el primero marcado. El segundo no cambia `attempts` en doce choques y se autoriza cuando se libera el número.
2. **Primer rojo de B2:** adaptador real con SOAP simulado y rechazo 10015. Un solo `FECAESolicitar`, `rejected` en el mismo tick, y el vecino autorizado en ese tick con el mismo número.
3. **Tabla de D1 y D3 completa**, por debajo del tope y en el tope.
4. **Las dos paridades** de «Qué se midió», arrancando con 0 y con 1 intento: ninguna termina pendiente sin dueño ni congelada.
5. **Gate SQL** `test_fiscal_rechazo_libera_numero.sql`, que **ejecuta** la función: el caso válido; cada negativa; el índice libre después; la venta editable y re-facturable después, con `rpc_emit_sale_invoice`; el historial; los permisos por rol.
6. **Integración contra Postgres real**, por el repositorio verdadero: el choque con la excepción real de asyncpg, y B2 de punta a punta.
7. **Presupuesto de tiempo:** los tests que cuentan llamadas y suman el peor caso incluyen la verificación.
8. **Respuestas simuladas con `SimpleNamespace`**, no `MagicMock`: en un `MagicMock` ningún campo falta.

Los tests `test_el_error_ordinario_tras_marcar_en_este_tick_congela` y los de `602` por debajo del tope **no cambian**. Si alguno se pone rojo, parar y revisarlo.

## Risks / Trade-offs

- **[Cerrar una factura que ARCA sí autorizó]** → Es el peor caso: habilitaría una segunda. Hacen falta tres respuestas equivocadas a la vez: el rechazo, el 602 y el último autorizado. La base repite el control numérico.
- **[Otro sistema toma el número entre el rechazo y la consulta]** → El último autorizado alcanza el pedido o la consulta encuentra un comprobante. No hay ausencia demostrada: sigue el camino actual.
- **[Un rechazo pasajero tratado como definitivo]** → Un toque en «Volver a facturar» (D2).
- **[El usuario vuelve a facturar sin corregir]** → Otro rechazo inmediato, con motivo, y sin frenar a los demás.
- **[El cambio de CUIT del emisor entre el envío y la consulta]** → En la verificación inmediata no puede pasar: usa la misma autenticación. En un tick posterior es el candidato `fiscal-cuit-emisor-fijado`, preexistente.
- **[Un fallo transitorio con marca sigue reteniendo el número]** → Los vecinos esperan sin perder intentos. Acortar esa espera queda fuera de alcance.
- **[El mensaje de ARCA trae datos del cliente]** → Lo ve sólo la cuenta dueña. En los logs, sólo códigos.

## Migration Plan

1. Auditoría de sólo lectura. Si hay documentos trabados, informar al PO antes de seguir.
2. A → B1 → B2 → C, con verificación de sólo lectura entre cada una.
3. Prueba del PO en homologación.
4. Documentos trabados, si los hay: consultar a ARCA cada uno y cerrarlos con el OK del PO. Los pendientes sin marca, con `rpc_fiscal_document_reject`, que ya los admite. Los congelados, por la salida manual de hoy.

**Rollback.** A, B2 y C: revertir el PR. B1 puede quedar: sin B2 nadie la llama. Los cerrados siguen cerrados, y es correcto. Script en `supabase/migrations_bak/`.

## Candidatos que quedan afuera

- **`fiscal-rechazo-notificacion`**: avisar el rechazo en la campana, junto con la Entrega C de `receptor-cuit-padron-arca`.
- **`suscripcion-reemitir-rechazada`**: D8, límite.
- **`fiscal-errores-sin-detalle`**: OQ-4, si la auditoría muestra casos.

## Open Questions

Las cinco están en `proposal.md`. Qué cambia con otra respuesta:

| OQ | Cambio |
|---|---|
| OQ-1 (b) | La lista de D2 pasa a ser de definitivos. El resto reintenta como hoy y se cierra en el tope por D5 |
| OQ-2 (b) | Se quita D3, y la función pierde el control numérico. No se recomienda |
| OQ-3 (b) | D7 suma un tiempo máximo y un motivo propio |
| OQ-4 (b) | D1 suma una fila: `Errors` sin detalle, con la misma verificación |
| OQ-5 (b) | No es implementable con la prueba que exige este change |
