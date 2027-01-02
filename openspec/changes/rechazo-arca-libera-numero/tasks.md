# Tasks — rechazo-arca-libera-numero

> **Governance CRÍTICO.** Nada empieza sin la aprobación del PO (0.1). Un solo agente por entrega. Cada PR con CI en verde y verificación en producción antes del siguiente.
> TDD estricto: red de seguridad → RED → GREEN → triangulación → refactor. La salida en rojo se guarda en `evidence/`.
> Repo público: nada de CUIT, documentos, CAE, nombres, ids ni importes reales. Producción, sólo con `SELECT`. Migraciones, sólo por el pipeline.

## 0. Antes de escribir código

- [x] 0.1 [PO] Aprobar el proposal y responder OQ-1 a OQ-5. Anotar respuesta y fecha en `proposal.md`; si alguna difiere, ajustar con la tabla final del design — aprobado por el PO el 2027-01-02, las cinco por la opción recomendada (a)
- [x] 0.2 Partir de `origin/main` actualizado. Ver si `reconciliacion-verifica-comprobante` mergeó A2 o su Entrega B, y avisar a esa sesión — `origin/main` en `bc9239fd`; del otro change sólo A1 está en `main` (ni A2 ni B). Falta avisar a esa sesión

## 1. Auditoría y manual (sólo lectura)

- [x] 1.1 Producción, **sólo conteos**, por ambiente y tipo, guardados en `evidence/`: — producción sin casos; los tres pendientes son de una cuenta de prueba en homologación; nada que cerrar a mano (`evidence/auditoria-1.1.md`)
  - `rejected` cuyo historial o `last_error` nombra `fiscal_documents_submit_mark_uq`: sanos volteados por un choque
  - `rejected` por agotar intentos por otra causa
  - `pending_cae` con `attempts >= 10` y sin congelar: pendientes sin dueño
  - congelados cuyo `last_error` empieza con un código numérico de ARCA: rechazos congelados
  - congelados por una respuesta sin detalle (OQ-4)
  - `pending_cae` y marcas vivas en este momento
- [ ] 1.2 Revisar la tabla de códigos de rechazo del manual vigente de WSFEv1 y anotar si alguno, además del 10016, es pasajero. Si aparece uno, sumarlo a D2 y avisar al PO
- [x] 1.3 Si 1.1 encuentra pendientes sin dueño o rechazos congelados, informar al PO antes de seguir (OQ-5). No se toca ninguno — producción sin casos; los tres pendientes son de una cuenta de prueba en homologación; nada que cerrar a mano

## 2. Entrega A — esperar no es fallar

- [x] 2.1 Red de seguridad: suite fiscal del backend completa. Anotar el resultado; si algo falla antes de tocar, detenerse e informarlo — antes de tocar: 1228 en verde (archivos fiscales, sin integración)
- [x] 2.2 (RED) Processor: doce choques seguidos no cambian `attempts` ni rechazan; al liberarse el número, el comprobante se envía — salida en rojo en `evidence/entrega-a-red.txt`
- [x] 2.3 (RED) Repository: la violación de `fiscal_documents_submit_mark_uq` se traduce a la excepción de dominio; otra violación única, un `P0437` y una base caída salen sin traducir
- [x] 2.4 (GREEN) Excepción de dominio, lectura del próximo intento de quien retiene el número, anotación en `_MarcaDelTick` y rama propia antes de la de error
- [x] 2.5 (RED y GREEN) Próximo intento: uno después del de quien retiene, mínimo 1 y máximo 60 minutos; nadie lo retiene, 1 minuto
- [x] 2.6 Integración contra Postgres real (`-m "integration and not arca"`): dos comprobantes y la excepción real de asyncpg — en local: 76 de integración fiscal en verde
- [x] 2.7 Log `WARNING` sin datos del cliente. Revisión del diff, PR, merge y deploy de Render verificado — PR #754, deploy de Render verificado 2027-01-02
- [ ] 2.8 Producción, sólo lectura: las siguientes facturas se autorizan con `attempts = 0` — al 2027-01-02 no hubo facturas nuevas desde el deploy; repetir

## 3. Entrega B1 — base

- [x] 3.1 Asignar el próximo número de migración libre mirando `main`, los PR abiertos y las ramas en curso. Tomar los md5 vivos de las funciones del relay: no deben cambiar — migración `20261109000001`; md5 del relay iguales antes y después en el stack local
- [x] 3.2 Red de seguridad: gates SQL fiscales en verde en el stack local — 14 en verde antes de tocar
- [x] 3.3 (RED) Gate `supabase/tests/test_fiscal_rechazo_libera_numero.sql`, que **ejecuta** la función. Caso válido: estado, marca y número en NULL, `arca_rechazos`, `last_error` e historial con su motivo — rojo en `evidence/b1-gate-rojo.txt`
- [x] 3.4 (RED) Mismo gate, negativas: sin marca, congelado, otro número, último autorizado NULL, igual y mayor; documento ya terminal devuelve `false`; `p_rejections` con forma inesperada cierra igual y guarda NULL
- [x] 3.5 (RED) Mismo gate, efectos: otro comprobante toma ese número con `rpc_fiscal_document_mark_submit_started`; la venta se edita; `rpc_emit_sale_invoice` crea uno nuevo; `rpc_fiscal_document_reject` sigue negándose con `P0438` sobre un marcado; permisos por rol
- [x] 3.6 (GREEN) Migración: columna `arca_rechazos` y `rpc_fiscal_document_reject_absent`, con `SECURITY DEFINER`, `search_path`, `REVOKE`, `GRANT` y `COMMENT` en el mismo archivo. Reaplicable. Rollback en `supabase/migrations_bak/`
- [x] 3.7 Cablear el gate en `KPI_Validation.yml` con `run_gate_strict.py`, sumarlo a `MONEY_GATES` y a sus conteos, y la función a `test_function_acl_gate.sql`. Regenerar `database.types.ts` — `database.types.ts` editado a mano (columna y función); además, los dos gates de receptor que comparan la fila entera suman `arca_rechazos`
- [x] 3.8 PR sólo de base. Después del merge: columna, permisos, una sola definición y md5 del relay sin cambios — PR #756; verificado en producción 2027-01-02

## 4. Entrega B2 — adaptador y dominio

- [x] 4.1 Red de seguridad: suite fiscal completa — antes de tocar: 1146 en verde (archivos fiscales, sin integración)
- [x] 4.2 (RED y GREEN) `arca_rejection.py`: definitivo con 10015; no con 10016 solo, en segundo lugar o en `Errors`; no sin códigos legibles; no con `Resultado` vacío o distinto de `R` — salidas en rojo de B2 en `evidence/entrega-b2-red.txt`
- [x] 4.3 (RED y GREEN) `CAEResponse`: `rejected_by_arca`, `rejections` y `absence_check`, con valores por omisión que dejan el comportamiento actual. Si la Entrega B del otro change ya agregó el primero, reutilizarlo — el otro change todavía no agregó `rejected_by_arca`; `rejections` usa `{code, message}`, como `arca_observaciones`
- [x] 4.4 (REFACTOR) Extraer el núcleo de `_consultar_fecompconsultar` para recibir cliente y autenticación. Commit propio, con los tests de reconciliación en verde sin editarse — commit propio; tests de reconciliación sin editar
- [x] 4.5 (RED y GREEN) Verificación dentro del envío rechazado: un solo ingreso a WSAA; nunca levanta; no se hace con 10016 ni pasados 180 s — la verificación no renueva el ticket
- [x] 4.6 (RED y GREEN) Presupuesto de tiempo: los tests del peor caso cuentan las dos consultas nuevas y quedan bajo el lease — 180 + 2 × 45 = 270 s, bajo el lease de 300
- [x] 4.7 (RED y GREEN) Stub: puede simular un rechazo con ausencia demostrada. Sigue negándose en producción — `WSFEStubAdapter(rejection_codes=...)`

## 5. Entrega B2 — processor

- [x] 5.1 (RED) Dos comprobantes, adaptador real y SOAP simulado: 10015 termina `rejected` en el mismo tick con un solo envío, y el vecino se autoriza en ese tick
- [x] 5.2 (RED) Las dos paridades medidas (0 y 1 intento previo), con la verificación inmediata caída: ninguna termina pendiente con `attempts = 10`, y con ausencia demostrada ninguna se congela — con la verificación inmediata caída: con 0 intentos previos termina rechazada; con 1, el último es un envío sin prueba y se congela
- [x] 5.3 (RED) Cada fila de D1 y D3, por debajo del tope y en el tope. Un comprobante encontrado en la verificación no se adopta en ese tick
- [x] 5.4 (RED) La función de cierre falla o no existe: la marca queda y el documento sigue el reintento de hoy
- [x] 5.5 (GREEN) Repository y processor según D3 a D5. Motivo con número pedido y último autorizado; en los logs, sólo códigos
- [x] 5.6 Reglas intactas, con sus tests **sin editar**: marca previa, guard del stub en sus dos capas, envío no confirmado, 602 por debajo del tope, `test_el_error_ordinario_tras_marcar_en_este_tick_congela`. Si uno se pone rojo, parar y revisarlo — ningún test existente editado
- [x] 5.7 Integración contra Postgres real, por el repositorio verdadero, con Factura B y Factura C — `test_fiscal_rechazo_integration.py`; integración fiscal completa: 68 en verde en local

## 6. Entrega B2 — cierre

- [x] 6.1 Suite completa y cobertura sobre el umbral. Revisión adversarial del diff con una pregunta: ¿hay algún camino que cierre un comprobante que ARCA pudo autorizar? — revisión hecha: ningún camino nuevo cierra un comprobante que ARCA pudo autorizar
- [x] 6.2 PR, merge y deploy de Render verificado — PR #757, deploy verificado 2027-01-02
- [ ] 6.3 Producción, sólo lectura: las siguientes facturas con `attempts = 0`, ningún congelado nuevo, ningún pendiente con los intentos agotados — al 2027-01-02: ningún congelado; un único pendiente con intentos agotados, de prueba en homologación, anterior al deploy (ver 9.3); sin facturas nuevas, repetir

## 7. Entrega C — lectura y textos

- [x] 7.1 Red de seguridad: suites de ventas, órdenes y componentes fiscales — antes de tocar: 238 de componentes y lib fiscales y 267 de ventas, órdenes y fiscal del backend en verde
- [x] 7.2 (RED y GREEN) `fiscal_rejections` en `/sales`, `/sales-orders` y la consulta de `/admin/pagos`, sólo con estado `rejected`. Un test impone que `last_error` no salga — incluye `GET /sales-orders/{id}`, que no traía el comprobante: la venta generada se veía siempre «En trámite»; rojo en `evidence/entrega-c-red.txt`
- [x] 7.3 (RED y GREEN) `lib/types.ts` y tabla de textos en `lib/fiscal-comprobante.ts`: 10015, 10247, código desconocido y sin códigos — `fiscalRejectionNotices`

## 8. Entrega C — pantallas

- [x] 8.1 (RED y GREEN) Motivo y acción en `FiscalInvoiceSummary`, compartiendo piezas con `ArcaObservations`. `ClientFixDialog` con la descripción de un rechazo — `ArcaRejections`, en el archivo de `ArcaObservations`; al cerrar el diálogo el foco vuelve al botón
- [x] 8.2 (RED y GREEN) Realtime entrega el motivo; `EmitInvoiceButton` lo muestra y vuelve a ofrecer la emisión
- [x] 8.3 (RED y GREEN) «Volver a facturar» en `/ventas/ordenes` para `rejected` y `voided`, sólo para quien puede emitir
- [x] 8.4 (RED y GREEN) «Rechazado por ARCA» con tokens semánticos; motivo en `/admin/pagos`, sin ofrecer volver a emitir
- [x] 8.5 Comprobar que corregir el CUIT y volver a facturar manda el CUIT nuevo, desde `/ventas` y desde `/ventas/ordenes` — integración contra Postgres local, por los dos caminos, con Factura C
- [x] 8.6 Verificación visual en `/ventas`, `/ventas/ordenes`, el detalle de presupuesto y de remito, y `/admin/pagos`: escritorio y móvil, claro y oscuro, contraste y teclado — arnés `/dev-harness/rechazo-arca` y `e2e/harness/rechazo-arca-visual.spec.ts`: 20 en verde (5 superficies × 2 anchos × 2 temas), contraste ≥ 4,5 y teclado; con backend simulado
- [x] 8.7 Suites completas, `tsc`, PR, merge y deploy verificado — PR #758, deploy de Render y Vercel verificado 2027-01-02

## 9. Prueba y casos trabados

- [ ] 9.1 [PO] Homologación: facturar una B o una C a un CUIT inexistente y, enseguida, otra a un cliente sano. La primera se rechaza con su motivo; la segunda se autoriza. Corregir el CUIT y volver a facturar
- [ ] 9.2 Repetir los conteos de 1.1 a los 7 días
- [ ] 9.3 [PO] Si 1.1 encontró casos trabados: consultar cada número en ARCA y cerrarlos uno por uno con su OK

## 10. Cierre

- [ ] 10.1 KB: `05` (un rechazo de ARCA con el número verificado como inexistente es terminal; esperar un número no gasta intentos) y `07` (flujo de facturación)
- [ ] 10.2 `CLAUDE.md`, si el PO quiere la regla ahí, con `python scripts/ci/check_docs_sync.py --fix` en el mismo PR. `CHANGES.md`: estado y candidatos
- [ ] 10.3 Specs: integrar la excepción de «Un rechazo definitivo de ARCA…» al requirement «Un envío a ARCA no confirmado congela el documento». Si `reconciliacion-verifica-comprobante` ya se archivó, con un `MODIFIED` sobre el texto de `main`. Si no, también en su delta, en el mismo PR, para que al archivarse no la borre
- [ ] 10.4 `openspec validate --specs --strict` y `/opsx:archive`. Verificar en `openspec/specs/` que los requirements modificados conservan todos sus escenarios
