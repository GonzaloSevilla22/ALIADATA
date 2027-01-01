# Tasks — receptor-cuit-padron-arca

> **Governance CRÍTICO.** Ninguna tarea de código empieza sin la aprobación del PO de **esa** entrega. Un solo agente por entrega. En cada bloque el test va primero y se guarda su salida en rojo en `evidence/`.
> Repo público: evidencias sin CUIT, nombres, ids de cuenta ni importes reales.

## 0. Aprobación y preparación

- [x] 0.1 [PO] Aprobar el proposal y responder OQ-1 a OQ-9 (2026-12-31; la aprobación alcanza **sólo a la Entrega A**; B y C siguen sin aprobar)
- [ ] 0.2 [PO] Consultar al contador o a ARCA los dos puntos del proposal («Qué necesito del PO», 4). La primera respuesta condiciona prender B en producción; la segunda, el texto de ayuda
- [x] 0.3 Volcar las respuestas en `proposal.md` y ajustar design y specs si alguna difiere de la recomendada

## 1. Entrega A — línea base

- [x] 1.1 Precondiciones: fix de pantalla de la 10238 en `main`; `20261099000001` en producción. Ver si `fiscal-config-rol-guard` (Entrega B) o el PR C de `factura-a-b-responsable-inscripto` ya reescribieron `rpc_emit_pending_cae`, y avisar a esas sesiones
- [x] 1.2 Tomar el `pg_get_functiondef` **vivo** de `rpc_emit_pending_cae` y `_fiscal_sale_invoice_plan`, con md5 sin CR, y guardarlo en `evidence/` como partida y rollback (md5 de partida iguales a producción; los cuerpos quedan en `supabase/migrations_bak/rollback_20261104000001_receptor_cuit_freno.sql`)
- [ ] 1.3 Safety net: correr los gates fiscales y los tests de `sales_orders`, `clients`, `RiInvoiceDialog` y `EmitInvoiceButton`. Anotar el resultado. Si algo falla antes de tocar, detenerse e informarlo
- [x] 1.4 Asignar el número de migración libre

## 2. Entrega A — RED

- [x] 2.1 Gate `test_receptor_cuit_freno.sql`, que **ejecuta** las funciones: freno en A, B y C; por la vista previa, por `rpc_emit_sale_invoice` y por la llamada directa; la secuencia no avanza
- [x] 2.2 Mismo gate, bordes: CUIT con y sin guiones; dos fichas con el mismo CUIT; otra cuenta; otro ambiente; comprobante sin CAE; DocTipo 96 y 99; autorizado congelado por colisión de número
- [x] 2.3 Mismo gate, salida: confirma cada rol; sin freno activo da `P0409`; una 10238 posterior vuelve a frenar en la misma transacción (`clock_timestamp`); queda la fila en `audit_logs` sin el CUIT
- [x] 2.4 Mismo gate, no regresión: una Factura C sin observación es idéntica campo por campo a la del cuerpo anterior
- [x] 2.5 Mismo gate, permisos: `anon` y `authenticated` sin escritura sobre `fiscal_receptor_checks`; función interna sin `EXECUTE`; lectura sólo de la cuenta activa
- [x] 2.6 Correrlo y guardar la salida en rojo

## 3. Entrega A — GREEN en la base

- [x] 3.1 Migración con control de md5 previo: `fiscal_receptor_checks`, RLS y privilegios; `_fiscal_receptor_block`; `rpc_confirm_receptor_cuit`
- [x] 3.2 `_fiscal_sale_invoice_plan` y `rpc_emit_pending_cae` desde el cuerpo vivo. En la segunda, sólo el bloque nuevo, antes de resolver el punto de venta. Conservar `COMMENT` y repetir `REVOKE` y `GRANT`
- [x] 3.3 Comprobar que la consulta usa el índice parcial `fiscal_documents_observed_idx`; ajustar el filtro si no lo hace
- [x] 3.4 Sumar el gate a `KPI_Validation.yml`, actualizar el paso de idempotencia y `test_function_acl_gate.sql`. Todo en verde (en local; el gate de ACL no necesitó cambios y CI corre en el PR)

## 4. Entrega A — backend

- [x] 4.1 RED y GREEN: `CAN_CONFIRM_RECEPTOR` en `core/rbac.py`, con su espejo en el frontend y el test que compara base, backend y frontend (atado a la base en `test_receptor_cuit_freno.py`)
- [x] 4.2 RED y GREEN: `POST /fiscal/receptor-checks/confirm`, con `client_id` como único dato. 403, 404 y 409 en formato RFC 7807
- [x] 4.3 RED y GREEN: la emisión devuelve el código del freno también en la Factura C (con la base simulada; el `RAISE` llega con la migración)
- [x] 4.4 RED y GREEN: `PUT /clients/{id}` borra `tax_id`, `iva_condition` y `legal_name` cuando llegan en NULL explícito y los conserva si no se nombran. Revisar **todos** los que llaman a ese endpoint
- [x] 4.5 Integración contra Postgres real: vista previa frenada, confirmación y emisión

## 5. Entrega A — frontend

- [x] 5.1 RED y GREEN: contenido compartido del freno, con corregir y confirmar según el rol
- [x] 5.2 RED y GREEN: los dos códigos en `CLIENT_BLOCKERS` y sus textos en `use-sales-orders`; la vista previa se recalcula al corregir y al confirmar
- [x] 5.3 RED y GREEN: diálogo de la Factura C desde `EmitInvoiceButton`, sin llamar a `onEmitFailed`. Probarlo en `/ventas`, `/ventas/ordenes` y las conversiones
- [x] 5.4 RED y GREEN: el formulario de cliente manda NULL al vaciar un dato fiscal
- [x] 5.5 Verificación visual en desktop y mobile, claro y oscuro; foco, teclado y contraste

## 6. Entrega A — cierre

- [ ] 6.1 Suites completas, gates y PR. Revisar el diff de las dos funciones contra el cuerpo de partida
- [ ] 6.2 Después del merge: md5 vivos, privilegios y una sola definición de cada función, con `SELECT` de sólo lectura
- [ ] 6.3 [PO] Homologación con la cuenta de pruebas: volver a facturar al CUIT observado (tiene que frenarse), confirmarlo, emitir, ver que ARCA lo observe y que se frene otra vez; corregir el CUIT y emitir
- [x] 6.4 Actualizar KB 05 (regla nueva) y `CHANGES.md`

## 7. Entrega B0 — prueba en homologación, sin código de producto

- [ ] 7.1 [PO] Aprobar B0 y autorizar en WSASS el certificado de homologación a `ws_sr_constancia_inscripcion`
- [ ] 7.2 Script fuera del producto: ticket del servicio y `getPersona_v2` con el CUIT de la plataforma como representado
- [ ] 7.3 Matriz: CUIT propio de la plataforma; un tercero sin delegación; dígito verificador válido inexistente; inactivo; monotributista; Responsable Inscripto; exento. Anotar la forma exacta de cada respuesta, sin datos personales
- [ ] 7.4 Medir latencia: WSDL, ticket y consulta por separado, con al menos 30 consultas
- [ ] 7.5 Pedir un segundo ticket con uno vigente y comprobar que el del padrón no invalida ni bloquea el de `wsfe`
- [ ] 7.6 Si no distingue el inexistente, repetir 7.1 a 7.4 con `ws_sr_padron_a13`
- [ ] 7.7 Completar «Lo que no está verificado» y los valores de D10
- [ ] 7.8 [PO] Decidir si se sigue con B1. Si hace falta delegación por cuenta, B se frena y se rediseña

## 8. Entrega B1 — ticket y cliente del padrón

- [ ] 8.1 [PO] Aprobar B1
- [ ] 8.2 Confirmar con `SELECT` que `platform_wsaa_tickets` está vacía y sin lectores. RED: gate de permisos y de la clave por servicio
- [ ] 8.3 GREEN: migración con `service` en la clave de `platform_wsaa_tickets` y revocación de privilegios; columnas del padrón; `fiscal_padron_settings` apagada; función interna que guarda el resultado
- [ ] 8.4 RED y GREEN: caché del ticket por servicio, con margen, relectura única y falla sin efecto. Un test busca token, firma y clave en los logs
- [ ] 8.5 RED y GREEN: `_sign_tra` recibe el servicio. Un test fija que el pedido de `wsfe` no cambia y que el relay sigue sin caché
- [ ] 8.6 RED y GREEN: cliente del padrón con un caso por fila de D7. Las respuestas de prueba salen de B0 con datos sintéticos
- [ ] 8.7 RED y GREEN: presupuesto de 5 segundos, hilo aparte y pausa por fallas

## 9. Entrega B1 — endpoint y formulario

- [ ] 9.1 Safety net y refactor: administrador de contexto extraído de `get_db_conn`, sin cambio de comportamiento. Los tests de `test_database.py` pasan sin editarse
- [ ] 9.2 RED y GREEN: `POST /fiscal/receptor-checks` en tres pasos. Un test comprueba que no hay conexión tomada durante la espera, y otro que el proceso atiende otro pedido
- [ ] 9.3 RED y GREEN: rol sin permiso, otra cuenta, límite por hora, interruptor apagado y credencial del ambiente ausente
- [ ] 9.4 RED y GREEN: botón, resultado y «Usar estos datos» en `ClientForm`; verificación posterior al guardado sin demorar ni fallar el alta
- [ ] 9.5 Comprobar el formulario en todos los lugares donde se usa: `/clientes`, presupuesto, remito y vista previa
- [ ] 9.6 Verificación visual en desktop y mobile, claro y oscuro
- [ ] 9.7 PR, merge y verificación con todo apagado
- [ ] 9.8 [PO] Prender la consulta en homologación y repetir la matriz desde la app
- [ ] 9.9 [PO] Autorizar el servicio en producción (Administrador de Relaciones), con la respuesta de 0.2. Después prender la consulta, con el freno apagado

## 10. Entrega B2 — vista previa y freno por «no existe»

- [ ] 10.1 [PO] Aprobar B2. Precondición: una semana de resultados en producción sin un «no existe» falso
- [ ] 10.2 RED: gate con cada fila de D9, incluidos el tope de 7 días, la confirmación, el interruptor y el «existe» que levanta una 10238 anterior
- [ ] 10.3 GREEN: migración de `_fiscal_receptor_block` y de los avisos del plan, desde el cuerpo vivo. `rpc_emit_pending_cae` no se toca: comprobar que su md5 no cambia
- [ ] 10.4 RED y GREEN: la vista previa pide la verificación, espera 6 segundos como máximo y se recalcula
- [ ] 10.5 Control negativo: con el padrón caído, A, B y C salen, y la emisión tarda lo mismo
- [ ] 10.6 Verificación visual en las cuatro combinaciones, con cada bloqueo y aviso
- [ ] 10.7 PR, merge y verificación con el freno apagado
- [ ] 10.8 [PO] Prender el freno en homologación, probarlo y después prenderlo en producción

## 11. Entrega C — aviso en la campana

- [ ] 11.1 [PO] Aprobar C
- [ ] 11.2 Tomar el cuerpo vivo de `_notification_from_event` y confirmar que ningún `CHECK` restringe `notifications.type` ni `events.event_type`
- [ ] 11.3 RED: gate que ejecuta barrido y relay. 10234 y 10238 avisan; 10217 no; dos corridas, un aviso; dos códigos, un aviso; más de 7 días, nada; sin asiento; los diez tipos anteriores igual
- [ ] 11.4 GREEN: índice único parcial, barrido, `pg_cron` y tipo nuevo en el despacho. Comprobar que `rpc_fiscal_document_authorize` y los disparadores de `fiscal_documents` no cambian
- [ ] 11.5 RED y GREEN: rótulo en `NotificationBell`, destino en `notification-routes` y tipo en `lib/types`. Test que compara los códigos del barrido con los del frontend
- [ ] 11.6 Verificación visual de la campana en las cuatro combinaciones
- [ ] 11.7 PR, merge, y comprobar en `cron.job_run_details` que el barrido corre bien
- [ ] 11.8 [PO] Humo en homologación: emitir al CUIT inexistente, cerrar la pantalla y ver el aviso

## 12. Cierre

- [ ] 12.1 KB: 04 (tablas nuevas), 05 (freno, salida y política ante falla del padrón), 07 (flujo de facturación) y 10 (dudas de ARCA que sigan abiertas)
- [ ] 12.2 `CHANGES.md` con lo verificado y los candidatos `factura-c-doctipo-cuit` y `wsaa-ticket-relay`; condición sobre notas de crédito anotada en `nc-real-emision`
- [ ] 12.3 `CLAUDE.md` sólo si queda una regla nueva, y `python scripts/ci/check_docs_sync.py --fix` en el mismo PR
- [ ] 12.4 `docs/pendientes-manuales-po.md` con lo que quede en manos del PO
- [ ] 12.5 Archivar después de `factura-a-b-responsable-inscripto`, que crea la capability `fiscal-invoice-preview`. Verificar los requirements en `openspec/specs/`
