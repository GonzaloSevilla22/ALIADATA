# Tasks — reconciliacion-verifica-comprobante

> **Governance CRÍTICO.** Nada de esto empieza sin la aprobación del PO (0.1). Cada PR con CI en verde y verificación en producción antes del siguiente. La Entrega C y la corrida de la auditoría tienen visto bueno propio.
> TDD estricto: red de seguridad → RED → GREEN → triangulación → refactor. La salida en rojo de cada bloque se guarda en `evidence/`.
> Repo público: ninguna evidencia, commit ni PR con CUIT, documentos, CAE, ids ni importes reales. Producción, sólo con `SELECT`. Migraciones, sólo por el pipeline.
> Orden: A1 (grupos 1 a 5) → comprobación de la Factura C (6) → A2 (7 a 10) → Entrega B (11 y 12) → Entrega C (13 y 14) → corrida de la auditoría (15) → cierre (16).

## 0. Antes de escribir código

- [x] 0.1 [PO] Aprobar el proposal y responder OQ-1 a OQ-5. Anotar la respuesta y la fecha en `proposal.md`. Si alguna va por otra opción, ajustar design, specs y tasks con la tabla «Open Questions» del design. **Aprobado el 2027-01-01** («aprobado con lo recomendado»): las cinco por la recomendada, sin ajustes
- [ ] 0.2 [PO] Decir si algún cliente sigue facturando con otro sistema en un punto de venta cargado en la app
- [x] 0.3 Re-medir en producción, sólo conteos: `pending_cae`, marcas vivas y congelados. Si hay alguno, parar y avisar: A2 cambia cómo se resuelve. **Medido el 2027-01-01 13:42 ART, sólo conteos: 0 en `pending_cae`, 0 marcas vivas, 0 congelados en la historia**
- [x] 0.4 Partir de `origin/main` actualizado. Ver el estado de `v31-wsaa-ticket-cache` (Entrega B) y del PR de apertura de producción de `factura-a-b-responsable-inscripto`, que toca el processor y el repository, y avisar a esas sesiones (design, D15). Ubicar el código por nombre de función: las líneas citadas son de `5681486e`

## 1. A1 — línea base

- [x] 1.1 Red de seguridad: correr la suite fiscal completa y anotar el resultado. Si algo falla antes de tocar, detenerse e informarlo. **Resultado: 53 archivos, 1431 pasan y 7 fallan; los 7 son los preexistentes de `test_invoice_pdf` (layout del PDF en local). Arneses iguales a sus `.log`; autoprueba de la sonda 33/0**
- [x] 1.2 Caracterización del envío, en verde **antes** de extraer nada: el `FECAEDetRequest` completo de una A con dos alícuotas, una B, una C sin identificar y una C con CUIT. También los errores previos al envío (desglose, condición de IVA, umbral, tipo desconocido): su texto y qué llamadas a ARCA y qué marca hubo antes de cada uno

## 2. A1 — dominio puro

- [x] 2.1 (RED) `declared_voucher.py`: lo declarado para A, B y C, con los casos de 1.2. Con desglose ilegible o documento no numérico, el comparador obtiene «no se puede derivar» y el envío conserva el error de hoy
- [x] 2.2 (GREEN) Módulo puro, con `_iva_discriminado`, `_cbte_tipo` y `_CBTE_CON_IVA` mudados desde el adaptador. La tabla de condiciones de IVA no se muda: se importa de `receptor_condition.py`. Alias en `wsfe_adapter.py` para quien los importa de ahí (la sonda)
- [x] 2.3 (REFACTOR) `_call_wsfe` arma `det_request` desde esa función, en el mismo punto que hoy. 1.2 sigue en verde sin editarse. El umbral `RECEPTOR_REQUIRED` queda en el envío. Commit propio
- [x] 2.4 (RED) Ventana de fecha: 15:00; 00:01 y 00:04 admiten el día anterior; 00:06 no; 23:59:30 admite el siguiente; marca en UTC de otro día calendario; marca sin huso
- [x] 2.5 (RED) `compare_voucher`: una fila por campo de D2 en igual, distinto, ausente e ilegible. Un centavo; `1500.0` y `1500.00`; `Iva` desordenado; alícuotas en una C; `DocTipo` 99 sin `DocNro`; eco de otro número; una diferencia junto con un campo ausente
- [x] 2.6 (GREEN) Comparador con los tres veredictos y los nombres de campo. Un test impone que el resultado no contenga valores
- [x] 2.7 Mutación: quitar cada comparación pone en rojo algún test. Guardar la salida

## 3. A1 — adaptador, puerto y stub

- [x] 3.1 (RED) `ReconcileResponse.comprobante`: `None` por omisión; traducción de `ResultGet` con cada campo ausente e ilegible, sin levantar nunca. `FchProceso` viaja sin interpretar. Fakes con `SimpleNamespace`
- [x] 3.2 (GREEN) Traducción en `_consultar_fecompconsultar`. `outcome` y los demás campos conservan su significado. El `CRITICAL` de `reconcile_submitted` **no se toca** en A1
- [x] 3.3 (RED y GREEN) Stub: devuelve lo que «autorizó»; con un registro inyectado sólo con números, lo arma desde el pedido; admite un comprobante ajeno. Sigue negándose en producción
- [x] 3.4 Todos los tests que ya existían pasan **sin editarse**, incluidos los del processor. Si alguno hay que tocarlo, lo que lo rompe no es de A1: moverlo a A2

## 4. A1 — servicio y script de auditoría

- [x] 4.1 (RED y GREEN) Servicio y script de sólo lectura según D13, con el molde de `fecha_backfill.py` y de `list_authorized_without_fecha` (leída de `main` al momento: pasa a usar el ambiente del comprobante): veredictos, no auditables, sin consultar, fecha contra el lapso del historial, límite de cantidad y filtro por tipo y ambiente. Un test impone que el repositorio que recibe no tenga métodos de escritura
- [x] 4.2 (RED y GREEN) La salida para `evidence/` lleva sólo conteos, nombres de campo, qué campos vinieron y la **forma** de `FchProceso` (cantidad de posiciones), nunca valores

## 5. A1 — cierre

- [x] 5.1 Suite completa del backend con la cobertura sobre el umbral. Revisión adversarial del diff con una sola pregunta: ¿cambia algo de lo que se envía o de lo que hace el relay?
- [x] 5.2 **Hecho el 2027-01-01** (PR #749, `0ad74af3`; deploy de Render `live` y `/health` en ok). PR sólo de backend. El diff no toca `cae_relay_processor.py`. CI en verde, merge, deploy de Render verificado
- [ ] 5.3 **Medido el 2027-01-01 tras el deploy: todavía no se emitió ninguna factura (feriado); 0 congelados y la base sigue en 2 autorizados con reintentos. Se cierra con la primera factura real.** Producción, sólo lectura: las siguientes facturas se autorizan con `attempts = 0`. Es la condición para seguir: A1 toca el armado del envío

## 6. Cómo responde ARCA por una Factura C (condición para mergear A2)

- [ ] 6.1 Si en homologación existe una Factura C que el certificado de homologación pueda consultar, consultarla con `sonda-arca-homologacion.py`. No emite nada. No hay ninguna identificada: lo esperable es pasar a 6.2
- [ ] 6.2 [PO] OK para consultar **una** de producción, sólo lectura
- [ ] 6.3 Correr la auditoría de A1 limitada a ese comprobante, donde estén las credenciales de producción y en un horario sin facturación: pide un ticket de acceso. Antecedente: el completado de fechas del 2026-09-27 (`python -m backend.scripts.backfill_fecha_comprobante`, con la conexión y el certificado del backend). Dejar escrito desde dónde se corre antes de pedir el OK de 6.2
- [ ] 6.4 Anotar qué campos de D2 vienen, cuáles faltan y si coinciden, y la forma de `FchProceso`. Sin valores reales. Si falta un exigido, parar: ajustar D2 y la spec, y volver al PO

## 7. A2 — línea base y primer rojo

- [ ] 7.1 Red de seguridad: suite fiscal completa sobre `main` con A1 adentro
- [ ] 7.2 (RED) Test de los dos ticks de la carrera perdida, con el `WSFEAdapter` real, SOAP enlatado y un repositorio en memoria: 10016 en `FeDetResp.Observaciones`, después `FECompConsultar` con un comprobante ajeno. Tiene que fallar porque hoy termina `authorized` con el CAE del otro. Partida: `evidence/reproduccion-10016-adaptador-real.py`
- [ ] 7.3 (RED) El mismo test para un envío perdido sin respuesta. Control positivo: con el comprobante propio se adopta el CAE

## 8. A2 — processor

- [ ] 8.1 (RED) Cada veredicto, por debajo del tope y en el tope. En todos los casos: cero `request_cae`, cero `update_rejected`, cero `clear_submit_mark`
- [ ] 8.2 (RED) Adaptador que no informa el comprobante, o que lo informa sin fecha: no adopta. Vencimiento y observaciones ilegibles: adopta. Falla al congelar: la marca queda y el tick siguiente llega a lo mismo
- [ ] 8.3 (RED) Logs y `last_error`: con valores centinela, ningún importe ni documento; códigos `ARCA_NUMBER_TAKEN` y `RECONCILE_NO_VERIFICABLE` al principio
- [ ] 8.4 (GREEN) `_reconcile_marked_document` según D5. 7.2 y 7.3 pasan a verde
- [ ] 8.5 (RED y GREEN) El `CRITICAL` «se autoriza con ese CAE» sale de `reconcile_submitted` y lo emite el processor, sólo con veredicto de coincidencia. `consultar_comprobante` sigue sin `CRITICAL` y `fecha_backfill` no cambia
- [ ] 8.6 Migrar los fakes de la primera tabla de D16: ganan el comprobante y una fecha coherente con su marca, sin aflojar lo que afirman
- [ ] 8.7 Cambiar las **dos expectativas** de la segunda tabla de D16, en un commit propio y nombradas en el PR: `test_marcado_y_aprobado_en_arca_se_autoriza_sin_pedir_cae` (hoy afirma que sin fecha se autoriza) y `test_la_reconciliacion_del_relay_sigue_en_critical` (hoy afirma el `CRITICAL` del adaptador). Ningún otro test cambia de expectativa; si aparece uno, parar y revisarlo
- [ ] 8.8 Integración contra Postgres real (`-m "integration and not arca"`): carrera, envío perdido y control propio, por el repositorio verdadero, con Factura C y Factura B
- [ ] 8.9 Reglas intactas: marca previa, guard del stub en sus dos capas, ramas `not_found`, `rejected` y `unknown`. El guard D18 ya no existe en `main` (lo retiró #729) y este change no lo repone

## 9. A2 — pantalla

- [ ] 9.1 (RED y GREEN) `fiscal_frozen_reason` en `/sales`, `/sales-orders` y la consulta de `/admin/pagos`, con la misma condición de estado que el congelamiento. Un comprobante ya resuelto no lo informa. El texto interno no sale
- [ ] 9.2 (RED y GREEN) `lib/fiscal-comprobante.ts` y `lib/types.ts`: motivo desde la API y desde el aviso en tiempo real. Test que compara el código con el del backend. Motivo desconocido, texto genérico
- [ ] 9.3 (RED y GREEN) Correo de soporte como constante en `lib/aliadata-contact.ts`, usada también por las páginas legales que hoy lo escriben a mano
- [ ] 9.4 (RED y GREEN) `FiscalDocumentBadge`, `FiscalInvoiceSummary`, `sale-operations-list` y `sale-form` con los textos de D11. La explicación no depende del `title`
- [ ] 9.5 (RED y GREEN) Aviso de D12 en `PointsOfSaleSection`: con y sin puntos cargados, y en sólo lectura
- [ ] 9.6 Verificación visual en `/ventas`, `/ventas/ordenes`, el detalle de un presupuesto y de un remito convertidos, `/admin/pagos`, `/configuracion` (pestaña AFIP) y `/configuracion/fiscal`: escritorio y móvil, claro y oscuro, contraste y teclado

## 10. A2 — cierre

- [ ] 10.1 Suites completas de backend y frontend, `tsc`, cobertura sobre el umbral
- [ ] 10.2 Revisión adversarial del diff: adopción sin comprobar, segunda emisión, filtración en logs
- [ ] 10.3 PR. **No se mergea sin 6.4 completo.** CI en verde, merge, deploy de Render verificado
- [ ] 10.4 Producción, sólo lectura: cero congelados nuevos y las siguientes facturas con `attempts = 0`. Repetir a los 7 días

## 11. Entrega B — el rechazo como prueba: base

- [ ] 11.1 Con lo anotado en 6.4, decidir si `FchProceso` sirve (D9) y dejarlo escrito en el design. Si no trae hora o no se puede confirmar el huso, 12.6 no se hace
- [ ] 11.2 Elegir el próximo número de migración libre mirando `main`, los PR abiertos y las ramas en curso (la última en `main` al escribir esto es `20261106000001`). Tomar los md5 vivos de las cinco funciones del relay
- [ ] 11.3 Red de seguridad: los gates SQL fiscales existentes, en verde en el stack local
- [ ] 11.4 (RED) Gate `supabase/tests/test_fiscal_rechazo_explicito.sql`, que **ejecuta** la función: escribe con marca y número correctos; se niega sin marca, con otro número, congelado, autorizado o inexistente; una marca nueva con el mismo número deja el registro sin efecto; permisos por rol
- [ ] 11.5 (GREEN) Migración: tres columnas NULL y `rpc_fiscal_document_record_submit_rejection`, `SECURITY DEFINER`, `search_path`, `REVOKE` y `GRANT` en el mismo archivo, `COMMENT`. Reaplicable. Rollback en `supabase/migrations_bak/`
- [ ] 11.6 Cablear el gate en `KPI_Validation.yml` con `run_gate_strict.py`, sumarlo a `MONEY_GATES`, y la función a `test_function_acl_gate.sql`. Regenerar `database.types.ts`
- [ ] 11.7 PR sólo de base. Merge. En producción: columnas, permisos y los cinco md5 sin cambios

## 12. Entrega B — el rechazo como prueba: backend

- [ ] 12.1 Red de seguridad: suite fiscal completa
- [ ] 12.2 (RED y GREEN) `CAEResponse.rejected_by_arca`: verdadero sólo con `Resultado = 'R'`. `Fault`, `ConnectTimeout`, resultado ausente u otro valor: falso
- [ ] 12.3 (RED) Processor: registra el rechazo antes de reprogramar; si falla el registro, el reintento sigue; no registra sin marca del tick
- [ ] 12.4 (RED) Las seis combinaciones de D8. «Rechazado y coincide» congela con `RECONCILE_CONTRADICTORIO`. Falla de lectura: sin veredicto
- [ ] 12.5 (GREEN) Repository y processor. La prueba se lee sólo cuando la consulta encontró un autorizado
- [ ] 12.6 (RED y GREEN) Sólo si 11.1 dio que sí: `FchProceso` como complementario, con sus bordes
- [ ] 12.7 Integración: carrera con una factura ajena idéntica. Con A2 se adoptaba; ahora congela
- [ ] 12.8 Suites completas, revisión adversarial, PR, merge y verificación en producción como en 10.4

## 13. Entrega C — salida de un congelado: base

- [ ] 13.1 [PO] **Visto bueno escrito de la Entrega C**, citado en el PR
- [ ] 13.2 Red de seguridad: suite fiscal y gates SQL fiscales
- [ ] 13.3 (RED) Gate `supabase/tests/test_fiscal_liberar_numero_tomado.sql`, que **ejecuta** la función: libera el caso válido; se niega con otro motivo (envío sin confirmar, `RECONCILE_NO_VERIFICABLE`, `RECONCILE_CONTRADICTORIO`), otro número, sin congelar, autorizado, o sin motivo escrito; deja una fila en `audit_logs` sin CAE ni documentos; permisos por rol
- [ ] 13.4 (GREEN) Migración con `rpc_fiscal_document_release_taken_number`. Toma sólo el lock de `fiscal_documents`. Número: el próximo libre, como en 11.2. Mismos cuidados que 11.5 y 11.6

## 14. Entrega C — procedimiento

- [ ] 14.1 (RED y GREEN) Lógica en `services/fiscal/` y script con ensayo por omisión: vuelve a consultar; exige «es otro» con diferencia en importe total o receptor; si difiere sólo otro campo, además un rechazo registrado; **sólo la fecha, nunca**. Se detiene si coincide, si no hay veredicto o si ARCA no responde
- [ ] 14.2 Integración: carrera → congelado → liberado → emitido con el número siguiente. Un solo envío nuevo, con su marca previa
- [ ] 14.3 Procedimiento escrito en `docs/`: pedirle al cliente que deje de compartir el punto de venta, mirar los dos comprobantes en ARCA, confirmar que no facturó esa venta por otro lado, ensayo, OK del PO, aplicar y verificar. Y qué hacer con los congelados a los que no se aplica
- [ ] 14.4 PR, merge y verificación en producción. No se ejecuta sobre ningún comprobante

## 15. Corrida de la auditoría sobre los autorizados

- [ ] 15.1 Precondición: Entrega C de `v31-wsaa-ticket-cache` en producción, o la alternativa de OQ-4 (b)
- [ ] 15.2 [PO] **OK en el momento** para correrla en producción sobre todos los autorizados
- [ ] 15.3 Correrla y guardar los conteos. Si aparece una diferencia: no tocar nada, informar al PO y abrir un change propio

## 16. Cierre

- [ ] 16.1 KB: `05` (regla nueva: un CAE encontrado se adopta sólo si el comprobante coincide), `07` (flujo de facturación) y `10` (punto de venta compartido)
- [ ] 16.2 `CLAUDE.md`: sumar a la regla de la marca previa «y un CAE encontrado al reconciliar sólo se adopta si el comprobante coincide con lo enviado», y `python scripts/ci/check_docs_sync.py --fix` en el mismo PR
- [ ] 16.3 `CHANGES.md`: estado, y los candidatos del design. `docs/pendientes-manuales-po.md`: lo que quede en manos del PO
- [ ] 16.4 Si la Entrega B o la C no se aprobaron, retirar su requirement del delta antes de archivar
- [ ] 16.5 `openspec validate --specs --strict` y `/opsx:archive`. Verificar en `openspec/specs/` que el requirement modificado conserva todos sus escenarios
