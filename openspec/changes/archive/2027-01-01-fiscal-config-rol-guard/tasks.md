Governance CRÍTICO. Nada de esto empieza sin la aprobación del PO (0.1). Cada entrega va en su PR, con CI en verde antes del merge y verificación en producción antes de la siguiente. Toda reescritura de una función parte de su `pg_get_functiondef` vivo. Las migraciones llegan a producción por el pipeline, nunca por el MCP.

## 0. Antes de escribir código

- [x] 0.1 Aprobación escrita del PO y respuesta a OQ-1 a OQ-6, anotadas en `proposal.md`. Si alguna va por la alternativa, ajustar design, specs y tasks con la tabla «Open Questions» del design antes de empezar. **PO 2026-12-31: «apruebo», las seis por la recomendada**
- [x] 0.2 Re-medir en producción, sólo con `SELECT`: privilegios, policies y disparadores de `fiscal_profiles` y `points_of_sale`; ACL y md5 del cuerpo de `rpc_emit_pending_cae` y `rpc_next_document_number`; policies y objetos del bucket `afip-certs`; asignaciones de rol activas por rol. Guardar la salida en `evidence/`
- [x] 0.3 Elegir el número de migración mirando `main`, los PRs abiertos y las ramas en curso

## 1. Entrega A: base

- [x] 1.1 (RED) Gate `supabase/tests/test_fiscal_config_rol_guard.sql`, a partir de `evidence/sonda-roles.sql`. Con cada uno de los ocho roles como `authenticated`: `UPDATE` y upsert del perfil, alta y baja de punto de venta, predeterminado, cambio de `account_id` y de `fiscal_profile_id`. Esperado: dueño y administrador escriben; vendedor, cajero, depósito, compras y contable reciben `P0403`; el observador es rechazado; un administrador con el rol vencido recibe `P0403`. Guardar la corrida en rojo en `evidence/`
- [x] 1.2 (RED) En el mismo gate: una sesión privilegiada escribe aunque le queden los claims de un caso anterior; `authenticated` sin claims no escribe; una función `SECURITY DEFINER` invocada por un vendedor no escribe; `anon` no tiene ningún privilegio; `authenticated` no tiene `DELETE` ni `TRUNCATE` y un borrado directo se rechaza; eliminar una cuenta sigue borrando en cascada su perfil y sus puntos de venta; las funciones de disparador no tienen `EXECUTE` para `PUBLIC`, `anon` ni `authenticated`
- [x] 1.3 (RED) En el mismo gate, el rastro: alta del perfil, cambio de ambiente con valor anterior y nuevo, guardado idéntico sin fila nueva, baja de punto de venta, y la misma fila cuando el cambio entra sin pasar por la API
- [x] 1.4 Revisar las fixtures de los quince gates y los dos tests de integración que siembran estas tablas: ninguna puede hacerlo bajo `SET LOCAL ROLE authenticated` con un usuario que no sea dueño o administrador (design D3). Confirmar con PostgREST y con el backend locales que `current_setting('role', true)` vale `authenticated` en una escritura real
- [x] 1.5 Migración: control de escritura en `fiscal_profiles` (`BEFORE INSERT OR UPDATE`, sin `DELETE`: design D2) con `_account_assert_capability` y `account_id` inmutable. Comparar contra `OLD` sólo en `UPDATE`. `REVOKE` de la función y `COMMENT`
- [x] 1.6 Migración: reemplazar `trg_points_of_sale_guard_default` y `points_of_sale_guard_default_owner_admin` por el control de toda escritura en `points_of_sale`, con `account_id` y `fiscal_profile_id` inmutables
- [x] 1.7 Migración: `REVOKE ALL` a `anon` y `REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER` a `authenticated` en las dos tablas
- [x] 1.8 Migración: disparador de rastro `AFTER INSERT OR UPDATE` sobre las dos tablas (design D8)
- [x] 1.9 Migración: retirar las policies `afip_certs_select`, `afip_certs_insert` y `afip_certs_update`
- [x] 1.10 Script de rollback en `supabase/migrations_bak/rollback_20261100000001_fiscal_config_rol_guard.sql` (lo ejecuta y comprueba `KPI_Validation` antes de reaplicar `20261063000001`) y ensayo en el stack local (`evidence/ensayo-rollback.log`)
- [x] 1.11 `test_punto_venta_predeterminado.sql`: (i-a) e (i-b) esperan `P0403`; (i-c) se invierte (el vendedor ya no escribe ningún campo)
- [x] 1.12 `supabase db reset` limpio, gate nuevo en verde, los gates fiscales existentes y `test_function_acl_gate.sql` en verde. Cablear el gate nuevo en `KPI_Validation.yml` con `run_gate_strict.py` **Hecho: la migración se aplicó a mano sobre el stack recién reseteado y CI la aplicó por el camino real (`supabase start`) en #723**
- [x] 1.13 `KPI_Validation.yml`: rebasar el paso que reaplica `20261063000001` (rollback comprobado, reaplicación y `20261100000001` dos veces) y `test_gate_strict_detector.py` de 40 a 41 gates
- [x] 1.14 El rastro resuelve el usuario contra `auth.users` (producción tiene una clave foránea en `audit_logs.user_id` que la historia de migraciones no crea); el gate agrega esa clave dentro de su transacción

## 2. Entrega A: backend

- [x] 2.1 (RED) Tests de `upsert_fiscal_profile`, `create_point_of_sale` y `deactivate_point_of_sale`: 403 con `code = insufficient_role` para cada rol que no configura; éxito para dueño y administrador; un token que declara administrador cuando la base ya no lo tiene recibe 403
- [x] 2.2 Los tres servicios reciben la conexión y llaman `require_account_capability(conn, auth, CAN_CONFIGURE)`; el router agrega `Depends(get_db_conn)`
- [x] 2.3 (RED) Tests del retiro del certificado: las dos rutas no existen y `certificado_afip_path` en el cuerpo de `POST /fiscal/profile` no se guarda
- [x] 2.4 Quitar los dos endpoints, `create_cert_upload_url`, `set_cert_path`, `get_storage_service_client`, `CertUploadUrlRequest`, `CertUploadUrlOut`, `CertPathUpdate`, `_read_cert_from_storage` y el campo de entrada. Ajustar `test_c31_wsfe_homologacion_wiring.py`
- [x] 2.5 Test de integración contra Postgres real (`-m "integration and not arca"`): un vendedor y un administrador por HTTP sobre el perfil y los puntos de venta
- [x] 2.6 Suite del backend completa, con la cobertura por encima del umbral

## 3. Entrega A: frontend

- [x] 3.1 (RED) Tests de `FiscalSettings`: como vendedor, campos deshabilitados, sin acciones y con el aviso; como administrador, todo editable; con los roles sin resolver, igual que hoy
- [x] 3.2 `FiscalSettings` y sus secciones leen `hasCapability(roles, CAN_CONFIGURE, rolesResolved)`. Aviso con los tokens del design system
- [x] 3.3 Quitar `SingleCertUpload` y `CertUploadSection`
- [x] 3.4 (RED y GREEN) Los avisos que enlazan a `/configuracion/fiscal` (`EmitInvoiceButton`, `EmitirComprobanteDialog`, `RiInvoiceDialog`, `ArcaObservations`, `sale-receipt-button`) le dicen a quien no configura que se lo pida al dueño o a un administrador
- [x] 3.5 Verificación visual como dueño y como vendedor, en desktop y mobile, tema claro y oscuro. Capturas en `evidence/`
- [x] 3.6 `pnpm vitest run` y `tsc` sin errores nuevos **vitest y tsc en verde en CI (#723)**

## 4. Entrega A: cierre

- [x] 4.1 PR con el análisis de las dos combinaciones de despliegue (design D12). CI en verde. Merge **PR #723, mergeado 2026-12-31 (`a16bb22e`)**
- [x] 4.2 Verificar el deploy de Render y, en producción, la versión de la migración, los disparadores, los privilegios de las dos tablas y la ausencia de policies del bucket **Verificado 2026-12-31: `20261100000001` / 347, disparadores, privilegios, bucket sin policies, deploy del pipeline en verde y backend respondiendo**
- [x] 4.3 Sumar a `docs/pendientes-manuales-po.md` la prueba real con un segundo usuario Vendedor: ve la pestaña en sólo lectura, no puede guardar, el dueño sí
- [x] 4.4 `knowledge-base/03_actores_y_roles.md` (quién configura lo fiscal) y `CHANGES.md`

## 5. Entrega B: base

- [x] 5.1 Precondición: `20261099000001` está en producción. Tomar el `pg_get_functiondef` vivo de `rpc_emit_pending_cae` (md5 sin CR) y guardarlo en `evidence/` como cuerpo de partida y de rollback
- [x] 5.2 (RED) Gate de emisión por rol: dueño, administrador, vendedor y cajero emiten; depósito, compras y contable reciben `P0403` y la secuencia no avanza; el observador recibe `P0401`. Lo mismo llamando `rpc_emit_sale_invoice`. Una confirmación del POS con comprobante hecha por compras se rechaza completa. La emisión de suscripción no cambia
- [x] 5.3 (RED) En el mismo gate: `rpc_next_document_number` llamada como `authenticated` se rechaza por falta de privilegio, y la emisión sigue reservando su número
- [x] 5.4 Migración: `rpc_emit_pending_cae` desde el cuerpo vivo. Cambian sólo el bloque del guard, su comentario y su mensaje. Preflight por md5, `REVOKE` y `GRANT` repetidos, `COMMENT` conservado
- [x] 5.5 Migración: `REVOKE EXECUTE` de `rpc_next_document_number` a `PUBLIC`, `anon` y `authenticated`
- [x] 5.6 `KPI_Validation.yml`: rebasar el paso de idempotencia y sumar el gate. `test_function_acl_gate.sql` en verde
- [x] 5.7 Buscar gates y tests que emitan con un rol fuera de `CAN_INVOICE` y ajustarlos

## 6. Entrega B: backend y frontend

- [x] 6.1 (RED) Test que lee el `ARRAY[...]` de la migración, `CAN_INVOICE` de `backend/core/rbac.py` y `CAN_INVOICE` de `frontend/lib/rbac-capabilities.ts`, y falla si divergen (`test_fiscal_invoice_rol_guard.py`; la comparación contra la migración se saltea hasta que `20261101000001` esté en la rama)
- [x] 6.2 (RED) Tests de `emit_invoice`, `get_invoice_preview`, `promote_to_order` y `emit_pending_cae`: 403 con `code = insufficient_role` para depósito, compras, contable y observador; éxito para los cuatro roles que emiten
- [x] 6.3 `CAN_INVOICE` en `backend/core/rbac.py` y `require_account_capability` en los cuatro servicios
- [x] 6.4 (RED y GREEN) `CAN_INVOICE` en `frontend/lib/rbac-capabilities.ts`. `EmitInvoiceButton` y el botón «Facturar» de `sale-operations-list` se ofrecen sólo con esa capacidad (pieza compartida `useCanInvoice`; alcanza también el enlace «Facturar esta venta» del POS y el subtítulo de `/ventas/ordenes`)
- [x] 6.5 Test de integración contra Postgres real: un cajero factura y un usuario de depósito recibe 403
- [x] 6.6 Verificación visual de `/ventas`, `/ventas/ordenes` y el panel «Venta registrada» como vendedor y como depósito, en desktop y mobile, tema claro y oscuro (`evidence/capturas-b/`, `fiscal-emision-rol-visual.spec.ts`)
- [x] 6.7 Suites de backend y frontend completas (backend `-m "not integration"`: sólo los 7 fallos locales previos de `test_invoice_pdf.py`; el tier de integración queda para CI)

## 7. Entrega B: cierre

- [x] 7.1 PR, CI en verde, merge (#727)
- [x] 7.2 Verificar en producción el cuerpo vivo de `rpc_emit_pending_cae`, su ACL y la de `rpc_next_document_number`. Emitir una Factura C de prueba con la cuenta de homologación. **Hecho el 2026-12-31 lo verificable por catálogo** (una sola definición de `rpc_emit_pending_cae` con el control de rol y ACL sin `anon`; `rpc_next_document_number` sólo para `service_role`; la apertura de Factura A y B (#733) conservó el control de rol). La emisión posterior al despliegue quedó comprobada el 2027-01-01 sin una prueba dedicada: hay un comprobante emitido por el dueño después de la Entrega B (pasó por la función con el control de rol), a la espera del CAE sólo porque el servicio de homologación de ARCA estaba caído
- [x] 7.3 `knowledge-base/03_actores_y_roles.md` (quién emite), `CHANGES.md` y el paso de humo del PO (un vendedor factura)

## 8. Entrega C1: la función

- [x] 8.1 Precondición: OQ-4 aceptada y Entrega A verificada en producción
- [x] 8.2 (RED) Gate que **ejecuta** `rpc_upsert_fiscal_profile` con cada rol: dueño y administrador guardan; los demás reciben `P0403` o `P0401`. Casos: alta sin CUIT, guardado parcial que conserva el ambiente, `null` en campo obligatorio, clave fuera de la lista, CUIT inválido, fecha de confirmación de la modalidad puesta por el servidor, cuenta activa distinta de la del perfil que se quiere tocar
- [x] 8.3 (`20261107000001_fiscal_profile_upsert_rpc.sql`; el `20261106` lo tomó otro change) Migración: la función (design D11), con su helper de validación de CUIT, `REVOKE` a `PUBLIC` y `anon`, `GRANT` a `authenticated` y `COMMENT`. Todavía no la llama nadie
- [x] 8.4 Test que compara con los mismos casos la validación de CUIT de la interfaz, del backend y de la base
- [x] 8.5 Gate cableado en `KPI_Validation.yml`. PR, CI en verde, merge. Verificar en producción la función y su ACL

## 9. Entrega C2: backend

- [x] 9.1 Precondición: C1 verificada en producción. Anotar la evidencia en la descripción del PR
- [x] 9.2 (RED) Tests del repository y del service: el guardado llama a la función con sólo las claves enviadas; `cuit` e `iva_condition` son opcionales cuando el perfil existe; un CUIT inválido responde 422; un cuerpo sin ambiente no lo cambia
- [x] 9.3 `FiscalProfileRepository.upsert` llama a la función. Schema con `cuit` e `iva_condition` opcionales y validador de CUIT con `is_valid_cuit`
- [x] 9.4 Test de integración contra Postgres real: guardado completo, guardado parcial y rechazo por rol
- [x] 9.5 PR sólo de backend, CI en verde, merge. Verificar el deploy de Render y guardar un perfil de la cuenta de homologación

## 10. Entrega C3: retiro de la escritura directa

- [x] 10.1 Precondición: C2 desplegada y verificada. Anotar el deploy y la prueba en la descripción del PR
- [x] 10.2 (RED) Gate: `INSERT` y `UPDATE` directos sobre `fiscal_profiles` como `authenticated` se rechazan por falta de privilegio, también para el dueño; la función sigue guardando; la tabla no tiene policies de escritura
- [x] 10.3 Migración: `REVOKE INSERT, UPDATE` a `authenticated` y `DROP POLICY` de `fiscal_profiles_writer_insert` y `fiscal_profiles_writer_update`
- [x] 10.4 `test_is_account_writer_pivot.sql`: el conteo baja dos policies y una tabla, con la explicación en su cabecera
- [x] 10.5 (#746 mergeado y verificado en producción por catálogo el 2027-01-01; el PO guardó el perfil desde la pantalla después de C3, con rastro posterior al deploy) PR sólo de migración, CI en verde, merge. Verificar en producción privilegios y policies, y guardar un perfil desde la pantalla

## 11. Entrega C4: guardado parcial en la pantalla

- [x] 11.1 Precondición: C2 en producción
- [x] 11.2 (RED) Tests: cada sección de `FiscalSettings` envía sólo los campos que edita; guardar los datos para imprimir con una copia vieja del perfil no envía ambiente, CUIT ni condición
- [x] 11.3 `FiscalProfileForm`, `IssuerPrintDataSection`, `DelegationSection` e `IvaFacturaASection` dejan de reenviar lo que no editan. Tipos de `use-fiscal-profile.ts`
- [x] 11.4 Verificación visual y suites. PR, CI en verde, merge

## 12. Cierre del change

- [x] 12.1 `CLAUDE.md`: regla dura «`is_account_writer` separa escritura de lectura; nunca es el guard de una acción reservada a dueño y administrador», y `python scripts/ci/check_docs_sync.py --fix`
- [x] 12.2 `CHANGES.md`: estado final y los candidatos `config-catalogos-rol-en-la-base`, el guard de rol del POS y la titularidad del CUIT
- [x] 12.3 Humo real del PO registrado en `docs/pendientes-manuales-po.md`
- [x] 12.4 `openspec validate --specs --strict` y `/opsx:archive`
