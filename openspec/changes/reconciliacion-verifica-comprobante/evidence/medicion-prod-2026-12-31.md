# Medición y traza de código — 2026-12-31

Código leído en `main`, commit `5681486e`. Las mediciones de producción son sólo `SELECT` y sólo conteos o catálogo: ningún id de cuenta, CUIT, documento, CAE ni importe. Las hizo la sesión que coordina este change; quien redactó los artefactos no consultó la base.

## 1. Producción

Primera medición: 2026-12-31, alrededor de las 18:30 de Argentina.

| Qué | Valor |
|---|---|
| Comprobantes (`fiscal_documents`) | 79 |
| Autorizados | 78 |
| — Factura C en producción | 68 |
| — Factura A / Factura B en homologación | 2 / 2 |
| — Factura C anteriores a la columna `ambiente` | 6 |
| Rechazados | 1 |
| **En `pending_cae`** | **0** |
| **Con marca de envío esperando reconciliación** | **0** |
| **Congelados, hoy y en toda la historia** | **0** |
| Facturas C de producción con receptor sin identificar (`DocTipo` 99) | 66 de 68 |
| Perfiles fiscales (en producción) | 4 (3) |
| Puntos de venta (con comprobantes autorizados en producción) | 6 (2) |
| Transiciones a `authorized` sin motivo / con `ARCA_NUMBER_MISMATCH` | 75 / 2 |
| Última migración | `20261100000001` (347 filas) |

**Segunda medición, 19:25 del mismo día** (producción siguió emitiendo; última alta, 18:54): 80 comprobantes, 79 autorizados, 69 Facturas C de producción, 67 sin identificar. Sin cambios en el resto: 0 en `pending_cae`, 0 marcas vivas, 0 congelados en la historia, 6 sin ambiente, 4 en homologación, 1 rechazado.

### Lo que respalda comparar sin tolerancia y sin guardar una foto (design, D1 y D4)

Sobre los 80 comprobantes de la segunda medición:

- `fiscal_documents.total` es `numeric` con escala 2.
- 0 tienen total, neto o IVA con más de dos decimales, y 0 tienen `receptor_doc_nro` no numérico.
- `pg_proc`: 9 funciones hacen `UPDATE` sobre `fiscal_documents` y ninguna asigna importes, receptor, tipo ni punto de venta.

Dos lecturas:

- **No se puede saber desde la base cuántos comprobantes se autorizaron por reconciliación.** La marca no se limpia al autorizar (las 68 la conservan) y el historial no distingue los dos caminos. Por eso la auditoría (design, D13) mira todos los autorizados.
- Los dos `ARCA_NUMBER_MISMATCH` tienen `local = 1`: son puntos de venta que ya traían numeración de otro sistema cuando se cargaron en la app. No prueban que ese sistema siga emitiendo.

### Índices y disparadores que ya cubren el caso dentro de la app

| Objeto | Qué impide |
|---|---|
| `fiscal_documents_submit_mark_uq` | Dos marcas vivas con el mismo punto de venta, tipo y número |
| `fiscal_documents_authorized_number_uq` | Dos autorizados con el mismo punto de venta, tipo y número |
| `trg_guard_pos_cuit_cross_account` | Dos cuentas de la app con el mismo CUIT y punto de venta activo |

### RPC del relay vivas

`SECURITY DEFINER`, `EXECUTE` sólo para `postgres` y `service_role`. md5 de `pg_get_functiondef` (en Windows, comparar por líneas sin CR).

| Función | md5 |
|---|---|
| `rpc_fiscal_document_authorize(uuid, text, date, bigint, date, jsonb)` | `bd9351084a2a7dd41e8528585d37b1f5` |
| `rpc_fiscal_document_claim_pending(uuid, integer)` | `014b18bb1ddc6d7c88eefc18c369f90a` |
| `rpc_fiscal_document_mark_submit_started(uuid, bigint)` | `359496b3b054b8f5c15ab51c24bc0baf` |
| `rpc_fiscal_document_freeze_unconfirmed(uuid, bigint, text)` | `35c2e3fd1aec4beb95a9fddeb0e0d854` |
| `rpc_fiscal_document_clear_submit_mark(uuid, text)` | `9c55964796185dde6f7a0fd201da8882` |

Ninguna entrega de este change las reescribe.

## 2. Traza: por qué se adopta un comprobante ajeno

Líneas de `5681486e`. En `main` ya se corrieron (entraron #729 y #732): hoy `_reconcile_marked_document` empieza en la línea 366 y `_consultar_fecompconsultar` en la 1031. Manda el nombre de la función.

| Afirmación | Dónde |
|---|---|
| La reconciliación adopta con `outcome == "authorized"`, sin comparar | `backend/services/fiscal/cae_relay_processor.py:441-454` |
| La respuesta de la consulta no trae importes ni receptor | `backend/services/fiscal/fiscal_document_port.py:155-167` |
| Se consulta sólo por tipo, punto de venta y número | `backend/services/fiscal/wsfe_adapter.py:895-902` |
| El adaptador ya registra en `CRITICAL` que el documento «se autoriza con ese CAE», antes de que nadie decida | `wsfe_adapter.py:828-833` |
| La marca se escribe antes del envío | `wsfe_adapter.py:1181-1182` |
| Un `Resultado` distinto de `A` vuelve como error común, sin `submitted` | `wsfe_adapter.py:1248-1257` |
| Con marca escrita en el mismo tick, ese error se reintenta con la marca puesta | `cae_relay_processor.py:377-381` |
| El tick siguiente reconcilia, porque la marca existe | `cae_relay_processor.py:180` y `265-280` |
| `claim_pending` devuelve los comprobantes marcados y excluye los congelados | `supabase/migrations/20261099000001_fiscal_documento_ambiente.sql:529-562` |
| Nada saca a un comprobante de congelado: `clear_submit_mark` se niega | `supabase/migrations/20261059000001_fiscal_marca_previa_e_insert_interno.sql`, bloque R1.4 |
| Ninguna función cambia importes ni receptor después de emitir | Medido en `pg_proc` de producción (sección 1). En las migraciones, los `UPDATE public.fiscal_documents` tocan sólo estado, CAE, marca, intentos, número, fecha, foto del emisor, observaciones y ambiente |
| La fecha enviada es la del día del tick y no se guarda | `cae_relay_processor.py:172` |

Los tests vigentes fijan ese recorrido: `backend/tests/test_fiscal_emision_segura.py`, `test_rechazo_explicito_sigue_siendo_rechazo` (10016 con `submitted = False`), y `backend/tests/test_fiscal_riesgos_residuales.py`, `test_el_error_ordinario_tras_marcar_reintenta_antes_del_tope`.

## 3. Comprobado por ejecución

Dos arneses en esta carpeta, reproducibles, sin red, sin base y con datos sintéticos. No son tests del proyecto. Los registros son de `5681486e`; vueltos a correr sobre `main` después de #729 y #732, dan el mismo resultado.

| Arnés | Registro | Qué es real | Qué cubre |
|---|---|---|---|
| `reproduccion-10016-adaptador-real.py` | `reproduccion-10016-adaptador-real.log` | `WSFEAdapter` y `CAERelayProcessor`; el SOAP es enlatado | Las dos formas de informar el 10016 |
| `reproduccion-adopcion-ajena.py` | `reproduccion-adopcion-ajena.log` | `CAERelayProcessor`; el adaptador es falso | La carrera perdida, el envío perdido y el comprobante propio como control |

Resultado del primero:

| Caso | Primer tick | Segundo tick |
|---|---|---|
| Otro sistema gana el número; ARCA rechaza el nuestro con 10016 en `FeDetResp.Observaciones` | `pending_cae`, marca puesta, sin congelar | **`authorized` con el CAE del otro**, aunque el importe y el receptor son distintos. Un solo envío nuestro |
| El mismo 10016, informado sólo en `Errors` y sin `FeDetResp` | Congelado: la respuesta no se puede interpretar | — |

Resultado del segundo: adoptó el comprobante ajeno en 2 de 2 escenarios, y en el control hizo exactamente la misma secuencia de llamadas. Hoy el relay no tiene con qué distinguirlos.

La primera forma del 10016 es la que documenta ARCA (sección 4). **La carrera perdida alcanza para adoptar un comprobante ajeno: no hace falta que nuestro envío se pierda.**

El primer test en rojo de la compuerta (A2) reproduce el primer caso (tasks, 7.2).

## 4. Qué dice ARCA

[Manual del desarrollador de WSFEv1](https://www.arca.gob.ar/ws/documentacion/manuales/manual-desarrollador-ARCA-COMPG.pdf), revisión del 1 de diciembre de 2026, leído el 2026-12-31.

- **10016**: el número tiene que ser el siguiente al último informado para ese punto de venta y tipo. El ejemplo de rechazo lo muestra en `FECAEDetResponse` con `Resultado = R` y el código dentro de `Observaciones`.
- **`FECompConsultar`** devuelve los campos del pedido original más `Resultado`, `CodAutorizacion`, `EmisionTipo`, `FchVto`, `FchProceso`, `Observaciones`, `PtoVta` y `CbteTipo`.
- **`FchProceso`** figura como obligatorio en esa respuesta. El formato no está claro: para la respuesta de `FECAESolicitar` el manual indica 14 posiciones (fecha y hora), y el ejemplo de `FECompConsultar` muestra 8 (sólo fecha). El huso no se menciona.
- `CondicionIVAReceptorId` no aparece en el ejemplo de respuesta de `FECompConsultar`, pero ARCA lo devolvió en la sonda.

## 5. La sonda de homologación

`openspec/changes/factura-a-b-responsable-inscripto/evidence/sonda-arca-homologacion.py` y su registro (PR #726, mergeado el 2026-12-31). Sobre 2 Facturas A y 2 Facturas B: 114 coincidencias, 0 diferencias. Los importes volvieron exactamente como se enviaron. Cubrió `DocTipo` 80, 96 y 99 (con `DocNro` 0).

**Lo que no comprobó, y este change no da por cierto:**

1. La respuesta de una **Factura C**, el único tipo que hoy se emite en producción. La sonda sabe comparar una C, pero no hubo ninguna en la corrida. En producción exige `--confirmo-produccion` y sólo consulta catálogos: no admite `--expected`. Y el certificado de producción está sólo en el backend desplegado.
2. El formato real y el huso de **`FchProceso`**: no lo imprime.

Las dos tienen tarea propia antes de que el código dependa de ellas (tasks, grupo 6 y 11.1).

### Las 6 Facturas C sin `ambiente`

Medido: son de perfiles que hoy están en producción, con alta entre 2026-06 y 2026-09, sin `emisor_snapshot` y las 6 con `fecha_comprobante` cargada. La base no registra en qué ambiente se emitieron.

El repositorio sí deja un indicio fuerte de que son de producción. La ficha de `factura-fiscal-imprimible` en `CHANGES.md` registra que el 2026-09-27, con el OK del PO, se completó la fecha de los 6 autorizados que no la tenían, consultando `FECompConsultar` en el ambiente del perfil: en los 6, ARCA informó un comprobante autorizado con el mismo CAE y una fecha legible. Coinciden la cantidad, el período y la fecha cargada; no se cruzaron fila por fila.

Dos consecuencias: no son candidatas para consultar una C en homologación, y ya se sabe que producción devuelve `Resultado`, `CodAutorizacion` y `CbteFch` para una C. Falta el importe y el documento del receptor.

## 6. Hallazgo lateral: el CUIT del emisor no queda fijado

Leído, no ejecutado. `claim_pending` devuelve el CUIT **actual** del perfil (`fp.cuit`); el del comprobante se congela recién al autorizar (`emisor_snapshot`). Ni la migración `20261100000001` ni el servicio del perfil controlan que haya comprobantes pendientes al cambiar el CUIT. Si cambia entre el envío y la reconciliación, se consulta por el CUIT nuevo: un «no existe» sobre ese CUIT no demuestra nada sobre el envío hecho con el anterior. Es la misma clase de hueco que el del ambiente (cerrado en `20261099000001`). Exposición medida: 0 comprobantes pendientes. Queda como candidato `fiscal-cuit-emisor-fijado`.
