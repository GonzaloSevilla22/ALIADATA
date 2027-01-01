Governance CRÍTICO. Nada de esto empieza sin la aprobación del PO (0.1). Cada entrega va en su PR, con CI en verde y verificación en producción antes de la siguiente. La migración llega a producción por el pipeline, nunca por el MCP. En ningún log, evidencia, commit ni PR: tickets, claves, CUIT, CAE ni importes.

## 0. Antes de escribir código

- [x] 0.1 Aprobación escrita del PO y respuesta a OQ-1 a OQ-4, anotadas en `proposal.md` (2026-12-31: «Dale, apruebo», las cuatro por la recomendada). Si alguna va por la alternativa, ajustar design, specs y tasks con la tabla «Open Questions» del design
- [x] 0.2 Re-medir en producción, sólo con `SELECT`: columnas, ACL, policies y cantidad de filas de las dos tablas; vistas y funciones que las nombran. Si alguna tiene filas, parar y avisar. Guardar en `evidence/` — hecho 2026-12-31: 0 filas en las dos, sin vistas ni funciones (`evidence/remedicion-prod-apply-a-2026-12-31.md`)
- [x] 0.3 Elegir el número de migración mirando `main`, los PRs abiertos y las ramas en curso (`20261100000001` está reservado por `fiscal-config-rol-guard`) — elegido `20261105000001` (`main` termina en `20261100000001`; `20261101000001` a `20261104000001` están reservados por otros changes)
- [x] 0.4 Volver a leer en los manuales de ARCA la ventana de rechazo de WSAA (§10.6) y los códigos 600 y 601 de WSFEv1 (§1.5). Si cambiaron, ajustar D6 y D7 antes de seguir — releídos 2026-12-31 sobre los dos PDF oficiales: WSAA publicación 20.2.19 §10.6 (10 min testing, 2 min producción, modificables sin aviso) y §6.3 (`relations`); WSFEv1 §1.5 (600 y 601). Sin cambios: D6 y D7 quedan como están

## 1. Entrega A: base

- [x] 1.1 (RED) Gate `supabase/tests/test_platform_wsaa_tickets_cerrada.sql` con los seis controles de D4, dentro de `BEGIN … ROLLBACK`. Guardar la corrida en rojo en `evidence/` — en rojo: `evidence/gate-rojo-entrega-a-2026-12-31.txt`
- [x] 1.2 (RED) En el mismo gate: la clave es `(ambiente, servicio, cuit_representante)`; no existen `token` ni `sign`; los `CHECK` rechazan un ambiente o un servicio desconocido, un CUIT con guiones y un vencimiento a más de 24 horas de la actualización — bloques (7) y (8) del gate
- [x] 1.3 Migración, en el orden del design (Migration Plan): `REVOKE` primero; abortar si `wsaa_access_tickets` tiene filas; columnas y clave; eliminar la tabla vieja; `COMMENT` que nombre la clase real y a quién le corresponde el acceso
- [x] 1.4 Aplicarla dos veces en el stack local: la segunda no falla ni borra un ticket cifrado — `evidence/verde-y-rollback-entrega-a-2026-12-31.txt`
- [x] 1.5 Rollback en `supabase/migrations_bak/`, sin devolver privilegios, y ensayo local — ídem (dos veces, y reaplicada la migración después)
- [x] 1.6 `supabase db reset` limpio. Gate en verde, y en verde los existentes de ACL (`test_function_acl_gate.sql`, `test_anon_table_writes_revoked.sql`) — corrido el 2026-12-31 con el stack local ya libre: reset limpio desde esta rama, gate nuevo (8 bloques) y los dos de ACL en verde
- [x] 1.7 Cablear el gate en `KPI_Validation.yml` con `run_gate_strict.py` y sumarlo a `MONEY_GATES` en `test_gate_strict_detector.py` — 42 gates; `test_gate_strict_detector.py` 120 passed
- [x] 1.8 `frontend/lib/database.types.ts`: actualizar `platform_wsaa_tickets` y quitar `wsaa_access_tickets`. Si la regeneración trae diferencias ajenas, dejar sólo esos dos bloques. `tsc` sin errores nuevos — sólo los dos bloques; `tsc` con la misma salida que la línea base (10 errores preexistentes)

## 2. Entrega A: cierre

- [x] 2.1 PR sólo con la base y el análisis de las dos combinaciones de despliegue. CI en verde. Merge — PR #730 (`c86acdee`), 2026-12-31
- [x] 2.2 Verificar en producción: versión de la migración, ACL sin beneficiarios fuera del dueño, RLS activa sin policies, cero filas, `wsaa_access_tickets` inexistente. Confirmar que el siguiente comprobante se autoriza como siempre — verificado el 2026-12-31 con SQL de sólo lectura: migración `20261105000001` aplicada (349 en total), ACL sólo del dueño, RLS activa sin policies, cero filas, clave `(ambiente, servicio, cuit_representante)`, `wsaa_access_tickets` inexistente, cero comprobantes pendientes. **Sin confirmar todavía**: no hubo ninguna emisión en la hora posterior al despliegue; se confirma con la primera que ocurra (o con 6.2)

## 3. Entrega B: puerto, cifrado y repository

- [x] 3.1 Precondición: 2.2 hecha y Entrega A de `fiscal-config-rol-guard` mergeada, o rebase acordado. Anotar la línea base de la suite fiscal — 2.2 hecha; Entrega A de `fiscal-config-rol-guard` ya en `main` (`20261100000001`). Línea base: hermética 5048 pasan / 7 fallan (`test_invoice_pdf`, preexistentes) / 1 salta, cobertura 96 %; integración 199 pasan
- [x] 3.2 (RED) `WsaaTicket`: `repr` y `str` sin token ni sign
- [x] 3.3 (RED) Cifrado: ida y vuelta; dos guardados del mismo ticket dan bytes distintos; falla con el otro ambiente, otro servicio, otro CUIT, otra clave privada, un byte alterado o una versión desconocida; vencimiento de la columna distinto del cifrado es ilegible
- [x] 3.4 (RED) Caché: ambiente apagado no toca la base; tabla o columna inexistente, falta de privilegio, demora y fila ilegible devuelven «sin ticket» y no levantan; guardar tampoco levanta; CUIT con guiones usa la misma fila que sin guiones
- [x] 3.5 `ticket_cache_port.py` asíncrono con `WsaaTicket`; `platform_wsaa_ticket_repository.py` con la tabla calificada por esquema y cota de 2 s por consulta; `platform_ticket_cache.py`
- [x] 3.6 (RED) Integración contra Postgres real (`-m "integration and not arca"`): guardar y leer; un vencimiento anterior no pisa a uno posterior; uno igual o posterior sí; después de una consulta cortada por demora la conexión sigue sirviendo — el rojo se demostró por mutación (sin el `WHERE` de «gana el más tardío» y con cota de 30 s), porque la implementación de 3.5 ya existía
- [x] 3.7 Eliminar `wsaa_ticket_cache.py`. Migrar los fakes de los cuatro archivos de D3

## 4. Entrega B: el adapter

- [x] 4.1 (RED) Vigencia: cada fila de la tabla de D6, con el ingreso aceptado y fallido; relectura única después de un ingreso fallido; expiración ilegible o sin huso no se guarda — `test_wsfe_ticket_policy.py`
- [x] 4.2 (RED) Ambiente: las cuatro combinaciones de juegos configurados por los dos ambientes; sin juego falla antes de mirar la caché
- [x] 4.3 (RED) Emisión con 600 y con 601 en `FECompUltimoAutorizado`: ticket de la caché renueva y repite una vez; ticket nuevo no renueva; ingreso fallido con ticket distinto en la caché usa ése; ingreso fallido sin él devuelve el error de hoy; ningún camino borra la fila; otros códigos no renuevan
- [x] 4.4 (RED) Reconciliación con 600 y con 601 en `FECompConsultar` y en el cross-check del 602: una sola renovación por invocación; al agotarse, `unknown` con la marca intacta
- [x] 4.5 (RED) Reglas intactas: 600 y 601 en `FECAESolicitar` no renuevan ni reenvían y congelan; después de una renovación la marca se escribe antes del envío y con el número de la última consulta; un comprobante marcado nunca llega a `request_cae`; el stub y sus dos guards no cambian; ninguna operación de la caché entre la marca y el guardado del CAE
- [x] 4.6 (RED) Presupuesto: actualizar `test_presupuesto_total_peor_caso_queda_bajo_el_lease` a 2 clientes, 4 operaciones y 2 consultas; test nuevo que cuenta las llamadas de cada rama
- [x] 4.7 (RED) Secretos: con valores centinela, recorrer las fallas de 3.4, 4.1, 4.3 y 4.4 y verificar logs, excepciones y `last_error`
- [x] 4.8 Implementar D6 y D7 en `wsfe_adapter.py`. `WSFEUltimoAutorizadoIlegibleError` lleva los códigos. Un solo cliente de WSFEv1 por invocación. INFO por ingreso con la cantidad de relaciones (D12)

## 5. Entrega B: conexión

- [x] 5.1 (RED) Candado: falla si algún módulo de `backend/` fuera de la factory instancia `WSFEAdapter` o llama a `build_cae_adapter`. Verificar que falla con una violación sembrada — `test_wsfe_ticket_wiring.py`; violación sembrada en un módulo real y en fuentes de prueba: detectada
- [x] 5.2 (RED) `AFIP_TA_CACHE_AMBIENTES`: por defecto sólo `homologacion`; `ninguno` apaga; un nombre desconocido se ignora con advertencia y no impide el arranque
- [x] 5.3 `build_cae_adapter_from_settings(conn)` con la conexión obligatoria; `routers/fiscal.py` y el script de backfill la pasan; quitar la rama `adapter is None` y volver obligatorio el argumento
- [x] 5.4 Docstrings de la factory, del endpoint del cron y del script (su ensayo puede guardar un ticket)
- [x] 5.5 (RED) Integración con WSAA y WSFEv1 simulados y el endpoint real del cron: dos comprobantes de cuentas distintas en homologación hacen un ingreso; dos ticks seguidos también; en producción, un ingreso por comprobante y ninguna fila; con `ticket_cifrado` inexistente los dos se autorizan — `test_wsfe_ticket_wiring_integration.py`; la columna inexistente se simula reescribiendo su nombre en el SQL, sin DDL sobre el stack compartido
- [x] 5.6 Suite completa del backend con la cobertura sobre el umbral; `check_backend_table_refs.py` en verde — 5184 pasan / 7 preexistentes / 1 salta, cobertura 97 %; integración 210; referencias de tablas en verde (con `psql` del contenedor)
- [x] 5.7 Revisión adversarial del diff antes del PR: doble envío, ticket cruzado de ambiente, filtración del ticket, caché inerte — `evidence/revision-adversarial-entrega-b-2026-12-31.md`

## 6. Entrega B: verificación en homologación

- [ ] 6.1 PR sólo de backend. CI en verde. Merge. Verificar el deploy en Render
- [ ] 6.2 Con la cuenta de pruebas del PO: cuatro emisiones, las tres últimas a menos de 10 minutos de la primera. Esperado: cuatro autorizadas sin reintentos
- [ ] 6.3 SQL de sólo lectura: una fila de homologación, ninguna de producción, `updated_at` sin cambios entre la primera y la cuarta emisión. Guardar en `evidence/`, sin leer `ticket_cifrado`
- [ ] 6.4 Una emisión después de reiniciar el backend: el ticket sobrevive (`updated_at` no cambia)
- [ ] 6.5 Una emisión con el ticket en el margen de refresco o vencido: `updated_at` avanza y el comprobante se autoriza
- [ ] 6.6 Leer en los logs de Render la cantidad de relaciones del ticket. Si el PO puede sumar una delegación en homologación con un ticket vigente, confirmar que el primer comprobante de esa cuenta renueva y se autoriza; si no se puede probar, anotarlo como no verificado en vivo
- [ ] 6.7 Confirmar que las emisiones de producción de esos días siguieron con `attempts = 0`

## 7. Entrega C: producción

- [ ] 7.1 Precondición: grupo 6 completo y **visto bueno escrito del PO**, citado en el PR
- [ ] 7.2 (RED y GREEN) El valor por defecto pasa a los dos ambientes
- [ ] 7.3 PR, CI en verde, merge en un horario con el PO disponible. No el mismo día que el PR C de `factura-a-b-responsable-inscripto`
- [ ] 7.4 Con las siguientes emisiones reales, sin emitir ninguna de prueba, SQL de sólo lectura: una fila de producción, `updated_at` estable entre comprobantes, `attempts = 0`, ningún congelado nuevo. Guardar conteos en `evidence/`
- [ ] 7.5 Repetir a las 24 horas, cuando el ticket ya se renovó al menos una vez, y a los 7 días
- [ ] 7.6 Ante un problema: `AFIP_TA_CACHE_AMBIENTES=ninguno` en Render y reinicio. Dejar el procedimiento en la descripción del PR

## 8. Cierre

- [ ] 8.1 `knowledge-base/08_arquitectura_propuesta.md` (ticket de acceso: dónde vive y quién lo lee) y `knowledge-base/04_modelo_de_datos.md` (`platform_wsaa_tickets`)
- [ ] 8.2 `CLAUDE.md`: regla dura «el ticket de WSAA se reutiliza por ambiente; ante un 600 o 601 se renueva una vez y sólo en consultas, nunca en `FECAESolicitar`», y `python scripts/ci/check_docs_sync.py --fix`
- [ ] 8.3 `CHANGES.md`: H-18 y `fiscal-ta-cache-inerte` cerrados; candidato `fiscal-mensaje-delegacion-600`; en el Paso 3 de `v31-tenancy-pool-rls`, el `GRANT` y la policy que va a necesitar esta tabla
- [ ] 8.4 30 días después de la Entrega C, si no hubo que usarlo: quitar `AFIP_TA_CACHE_AMBIENTES` del código en un PR, y ajustar el requirement «Activación de la caché por ambiente». Es condición para 8.5
- [ ] 8.5 `openspec validate --specs --strict` y `/opsx:archive`. Si `factura-a-b-responsable-inscripto` se archivó antes, revisar que los dos deltas de `afip-platform-credential` no se pisen
