## Context

Governance **CRÍTICO**. Verificado el 2026-12-31 sobre `main` en `75b49877`. Producción se consultó sólo con `SELECT` de catálogo y conteos; lo ejecutado corrió en el stack local, dentro de transacciones revertidas.

### Qué autoriza hoy cada camino

| Acción | Endpoint | Guard del backend | Guard de la base |
|---|---|---|---|
| Crear o cambiar el perfil | `POST` / `PUT /fiscal/profile` | `require_role(["user","admin"])` (rol de plataforma) | Policy `is_account_writer` |
| Alta de punto de venta | `POST /fiscal/points-of-sale` | Ídem | Policy `is_account_writer` |
| Baja de punto de venta | `PATCH /fiscal/points-of-sale/{id}` | Ídem | Policy `is_account_writer` |
| Marcar o quitar el predeterminado | `POST …/{id}/default`, `DELETE …/default` | `require_account_role(CAN_CONFIGURE)` | Disparador `trg_points_of_sale_guard_default` |
| Subir certificado por cuenta | `POST /fiscal/profile/cert-upload-url`, `PUT /fiscal/profile/cert-path` | `require_role(["user","admin"])` | Policies del bucket `afip-certs` con `is_account_writer` |
| Facturar una venta | `POST /sales-orders/{id}/emit-invoice` | `require_role(["user","admin"])` | `is_account_writer` dentro de `rpc_emit_pending_cae` |
| Emitir sin venta | `POST /fiscal/documents/emit` | Ídem | Ídem |

`require_role` compara contra `auth["role"]`, que es `app_metadata.role` del token o `user` por defecto (`backend/core/auth.py`). No distingue roles de la cuenta.

### Cómo llegó la base a este estado

- `20260606010000_roles_internos.sql`: `is_account_writer` es `role IN ('owner','admin')`.
- `20260627000001_c27_fiscal_profile.sql`: crea las policies de escritura de `fiscal_profiles` y `points_of_sale` con esa función y el comentario «solo owner/admin».
- `20261048000001_v3_rbac_multirole_parte_b.sql`: `is_account_writer` pasa a ser «algún rol activo cuyo `is_writer` del catálogo sea verdadero». En el catálogo lo son `owner`, `admin`, `seller`, `cashier`, `stock`, `purchases` y `accountant`.
- `20261063000001_punto_venta_predeterminado.sql`: un red team lo detecta para `is_default` y agrega un disparador sólo para esa columna. Su gate afirma el resto como deuda: el caso (i-c) de `test_punto_venta_predeterminado.sql` exige que un vendedor **pueda** escribir los demás campos del punto de venta.

### Estado vivo en producción

- Privilegios de tabla de `authenticated` sobre `fiscal_profiles` y `points_of_sale`: `SELECT`, `INSERT`, `UPDATE`, `DELETE`, `TRUNCATE`. `anon` conserva `SELECT`. No hay policy de `DELETE`, así que un borrado afecta cero filas.
- Disparadores: `trg_guard_fiscal_profile_cuit_cross_account`, `trg_guard_pos_cuit_cross_account` y `trg_points_of_sale_guard_default`. Ninguno mira el rol salvo el último.
- `rpc_emit_pending_cae`, `rpc_emit_sale_invoice` y `rpc_next_document_number` tienen `EXECUTE` para `authenticated`. Los callers de `rpc_next_document_number` son las dos funciones de emisión, ambas `SECURITY DEFINER`.
- Bucket `afip-certs` (privado): `afip_certs_select` deja leer a todo miembro de la cuenta; `afip_certs_insert` y `afip_certs_update` exigen `is_account_writer`. Cero objetos. En el backend nada lee lo subido: `_read_cert_from_storage` no tiene callers y `certificado_afip_path` no se consulta al firmar.
- Los tres perfiles tienen el CUIT con formato y dígito verificador válidos.

### Restricciones

- El backend escribe como `authenticated` con los claims del usuario (`SET LOCAL ROLE`, `v31-tenancy-pool-rls`). Para la base, una escritura del backend y una de PostgREST son la misma cosa.
- Render despliega el backend alrededor de un minuto después del merge. La migración llega por GitHub Actions unos minutos después, o antes. Cada PR tiene que funcionar en las dos combinaciones.
- Quince gates SQL y dos tests de integración siembran filas en estas dos tablas directamente, como `postgres`. Varios dejan en la sesión los claims del caso anterior.
- `factura-a-b-responsable-inscripto` está activo y reescribe `rpc_emit_pending_cae` en su migración `20261099000001` (en curso) y otra vez en su PR C.

## Goals / Non-Goals

**Goals:**

- Que sólo el dueño y el administrador cambien el perfil fiscal y los puntos de venta, por la API y por PostgREST.
- Que la emisión tenga una regla de rol escrita, la misma en la base, el backend y la interfaz.
- Que cada entrega se pueda desplegar en cualquier orden entre backend y migración.
- Dejar rastro de quién cambió la configuración fiscal.

**Non-Goals:**

- Verificar contra ARCA que el CUIT cargado es del titular de la cuenta. Sigue siendo una atestación.
- Función propia para los puntos de venta (D11).
- Los catálogos de configuración con la misma causa raíz (hallazgos laterales).
- `rpc_emit_subscription_payment_cae`: lo trata la entrega 11.0 de `factura-a-b-responsable-inscripto`.
- Una pantalla para consultar el rastro de cambios.
- Borrar la columna `certificado_afip_path` o el bucket.

## Decisions

### D1 — Una regla, tres capas

| Regla | Roles | Base | Backend | Interfaz |
|---|---|---|---|---|
| Configurar lo fiscal | dueño, administrador | `ARRAY['owner','admin']` en el disparador | `CAN_CONFIGURE` | `CAN_CONFIGURE` |
| Emitir un comprobante | dueño, administrador, vendedor, cajero | `ARRAY['owner','admin','seller','cashier']` en `rpc_emit_pending_cae` | `CAN_INVOICE` (nueva) | `CAN_INVOICE` (nueva) |

La base es la autoridad, el backend repite la regla para responder un 403 limpio antes de tocar la base, y la interfaz sólo decide qué ofrecer. Un test lee las tres declaraciones de cada regla y falla si divergen, como ya ocurre con `CAN_SELL`, `CAN_STOCK` y `CAN_CORRECT_MONEY`.

`CAN_INVOICE` lleva nombre propio aunque hoy coincide con `CAN_SELL`, igual que `CAN_DELIVER_SALE` o `CAN_RECEIVE_PURCHASE`: si facturar y vender se separan (sumar al contable, OQ-2), cambia una constante.

### D2 — El control de la base va en un disparador, en el punto de paso

`BEFORE INSERT OR UPDATE` sobre `fiscal_profiles` y sobre `points_of_sale`. Llama a `_account_assert_capability(account_id, ARRAY['owner','admin'], mensaje)`, el helper que ya usan las funciones de ventas y compras: `P0401` para quien no escribe en la cuenta y `P0403 insufficient_role` para quien escribe pero no configura. El handler global ya responde 403 a los dos.

Además: `account_id` no se puede cambiar en ninguna de las dos tablas, ni `fiscal_profile_id` en `points_of_sale`.

**El borrado no pasa por el disparador.** Se cierra con el privilegio (D5): hoy no hay policy de `DELETE` y `authenticated` pierde además el permiso. Un disparador de `DELETE` se cruzaría con el borrado en cascada de una cuenta, donde la membresía puede borrarse antes que el perfil, y con la limpieza de los gates. Es la lección de `sucursal-guard-vaciado-auditoria`, que tuvo que envolver cuarenta y un bloques de limpieza. Los tres disparadores de rol existentes tampoco cubren `DELETE`.

*Alternativas descartadas:*
- **Cambiar la policy a «dueño o administrador».** Un `WITH CHECK` que falla sale como `42501`, que el backend convierte en un 500 genérico (le pasa hoy al observador), y un `USING` que no matchea devuelve cero filas sin error. Además haría falta una función booleana nueva con `EXECUTE` para `authenticated`.
- **Copiar el `EXISTS` de los tres disparadores existentes** (`points_of_sale_guard_default_owner_admin`, `scale_settings_guard_owner_admin`, `account_branding_guard_owner_admin`). Sería la cuarta copia de una regla que ya tiene helper.
- **Sólo el guard del backend.** Deja abierta la puerta de PostgREST.
- **Función `SECURITY DEFINER` más `REVOKE` en un solo paso.** No se puede desplegar en un PR (D12). Es la Entrega C.

### D3 — El control aplica a los roles de aplicación

El disparador actúa cuando la sesión corre con el rol `authenticated` o `anon` (`current_setting('role', true)`), que es como llegan PostgREST y el backend. Con cualquier otro rol deja pasar: migraciones, cron, `service_role`, editor de tablas y fixtures.

Medido en el stack local: dentro de una función `SECURITY DEFINER`, `current_user` es siempre `postgres`, pero `current_setting('role')` conserva `authenticated`. El control sigue activo para una escritura hecha desde una función que invocó un usuario, incluida la de la Entrega C.

`authenticated` sin claims queda rechazado: sin usuario, `_account_assert_capability` no encuentra ningún rol.

*Alternativas descartadas:*
- **Eximir cuando `auth.uid()` es NULL.** Medido: los claims puestos con `set_config(…, true)` sobreviven a `RESET ROLE`. Una fixture sembrada como `postgres` más abajo en el mismo bloque corre con el usuario del caso anterior y sería rechazada.
- **Sin exención**, como los tres disparadores de rol existentes, envolviendo las fixtures con `session_replication_role = replica`. Obliga a tocar diecisiete archivos y deja una trampa: una migración futura que actualice `fiscal_profiles` pasaría en CI, donde la tabla está vacía, y abortaría en producción.
- **Eximir por `current_user = 'postgres'`**, ya descartada en `fiscal-riesgos-residuales`. Dentro de una función `SECURITY DEFINER` siempre vale `postgres`, así que apagaría el control justo para las funciones.

### D4 — El guard de `is_default` se generaliza

`points_of_sale_guard_default_owner_admin` y su disparador se reemplazan por el de D2, que cubre toda escritura. El caso (i-c) de `test_punto_venta_predeterminado.sql` se invierte, y (i-a) e (i-b) pasan a esperar `P0403` en vez de `P0401` para el vendedor.

### D5 — Privilegios que sobran

En las dos tablas: `REVOKE ALL` a `anon` y `REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER` a `authenticated`, como `account_branding`. El backend no borra filas de estas tablas (la baja de un punto de venta es un `UPDATE`) y `TRUNCATE` no pasa por la RLS.

### D6 — Backend

`upsert_fiscal_profile`, `create_point_of_sale` y `deactivate_point_of_sale` reciben la conexión y llaman `require_account_capability(conn, auth, CAN_CONFIGURE)`, que responde 403 con `code = insufficient_role`. `CAN_CONFIGURE` está registrada como capacidad sensible: la decisión se toma con lo que dice la base, no con el claim del token, así que un rol revocado deja de autorizar sin esperar a que venza el token.

El router agrega `conn = Depends(get_db_conn)`. FastAPI resuelve una sola conexión por request, la misma que usa el repository.

### D7 — El certificado por cuenta se retira (OQ-6)

Se eliminan los dos endpoints, `create_cert_upload_url`, `set_cert_path`, `get_storage_service_client`, sus schemas, `_read_cert_from_storage`, los componentes `SingleCertUpload` y `CertUploadSection` y las tres policies del bucket. `certificado_afip_path` deja de aceptarse como entrada de `POST /fiscal/profile`, que hoy lo guarda tal cual llega.

Quedan la columna, el campo en la respuesta (siempre `null`) y el bucket vacío, sin policies: sólo `service_role` puede tocarlo.

El flujo ya estaba roto de punta a punta: `PUT /fiscal/profile/cert-path` manda un upsert sin CUIT y falla con `23502` aunque el perfil exista (ejecutado en el stack local).

*Alternativa (OQ-6 b):* conservar los endpoints con `CAN_CONFIGURE` y retirar sólo `afip_certs_select`.

### D8 — Rastro de cambios (OQ-5)

Disparador `AFTER INSERT OR UPDATE` sobre las dos tablas que escribe en `audit_logs`, con el molde de `fn_audit_branch_lifecycle`. Al ser un disparador registra las dos puertas. No cubre `DELETE` por la misma razón que D2: el único borrado posible es la cascada de una cuenta que se elimina.

- Acciones: `fiscal_profile.created`, `fiscal_profile.updated`, `point_of_sale.created`, `point_of_sale.deactivated`, `point_of_sale.reactivated`, `point_of_sale.default_changed`, `point_of_sale.updated`.
- `metadata`: valor anterior y nuevo de `ambiente`, `cuit`, `iva_condition`, `delegacion_autorizada`, `factura_a_modalidad` e `iva_rate_default`, y los nombres de las demás columnas que cambiaron.
- No escribe nada si no cambió ningún valor. El upsert de hoy reescribe todas las columnas en cada guardado.
- `user_id` es `auth.uid()`; queda NULL en un contexto sin usuario.

Sin pantalla. Es un rastro para soporte y se consulta por SQL.

### D9 — La emisión se controla en `rpc_emit_pending_cae` (OQ-2)

Todos los caminos de emisión de una venta terminan en esa función:

| Camino | Pasa por `rpc_emit_pending_cae` | Cambio en el backend |
|---|---|---|
| «Facturar» (`emit-invoice` → `rpc_emit_sale_invoice`) | Sí | `require_account_capability(CAN_INVOICE)` |
| Vista previa (`invoice-preview`) | No emite | Ídem, para no ofrecer lo que después se rechaza |
| Promoción de la venta manual, primer paso de «Facturar» (`promote-to-order`) | No emite | Ídem |
| Emisión sin venta (`POST /fiscal/documents/emit`, sin pantalla que la use) | Sí | Ídem |
| POS con `comprobante_type` (`_c29_confirm_order_core`; la pantalla ya no lo manda) | Sí | Ninguno |
| Llamada directa por PostgREST | Sí | No aplica |

En la función, el `IF NOT is_account_writer(...)` se reemplaza por `_account_assert_capability(v_account_id, ARRAY['owner','admin','seller','cashier'], mensaje)`, y se corrigen el comentario y el mensaje que hoy dicen «owner/admin». Es el único cambio del cuerpo. Se parte del `pg_get_functiondef` vivo y se actualiza el paso de idempotencia de `KPI_Validation.yml`, como pide la cabecera de `20261099000001`.

No se tocan `rpc_emit_sale_invoice` ni `_c29_confirm_order_core`, cuyo bloque fiscal tiene sign-off propio: quedan cubiertos por la función a la que llaman. `rpc_promote_legacy_sale_to_order` conserva `is_account_writer`; promover sin poder emitir deja una orden equivalente a la venta y nada más.

*Alternativa descartada:* poner el control en cada caller. Deja afuera la llamada directa por PostgREST y cualquier caller futuro.

### D10 — `rpc_next_document_number` pasa a ser interna

`REVOKE EXECUTE` a `authenticated`, sin `GRANT`. Hoy cualquier rol de carga puede adelantar la secuencia local de un punto de venta sin emitir nada (ejecutado en la sonda), y la deja por delante de la de ARCA. Las funciones de emisión la siguen llamando como dueñas.

### D11 — Entrega C: el perfil se escribe por una sola función (OQ-4)

`rpc_upsert_fiscal_profile(p_patch jsonb) RETURNS jsonb`, `SECURITY DEFINER`.

- **Cuenta:** la de `current_account_ids()`. No recibe la cuenta por parámetro.
- **Rol:** `_account_assert_capability(…, ARRAY['owner','admin'], …)`.
- **Claves aceptadas:** `cuit`, `iva_condition`, `iibb_condition`, `ambiente`, `delegacion_autorizada`, `razon_social`, `nombre_fantasia`, `domicilio_comercial`, `iibb_numero`, `inicio_actividades`, `iva_rate_default`, `factura_a_modalidad`. Otra clave: `P0400`. Quedan fuera por construcción `id`, `account_id`, `created_at`, `certificado_afip_path` y `factura_a_confirmada_at`.
- **Guardado parcial:** una clave ausente conserva el valor; `null` borra donde la columna lo admite y es `P0400` donde no. El alta exige `cuit` e `iva_condition`.
- **Validación:** CUIT de once dígitos con dígito verificador, largos de texto, fecha de inicio no futura. Lo demás, los `CHECK` de la tabla.
- **Fecha de confirmación de la modalidad:** la pone la función con `clock_timestamp()` cada vez que llega una modalidad, como hoy. El disparador de D21 de `factura-a-b` queda como segunda capa.
- **Concurrencia:** `SELECT … FOR UPDATE` sobre la fila antes de escribir.

`jsonb` y no doce parámetros: «ausente» y «null» tienen que poder distinguirse, y sumar una columna no cambia la firma, así que no aparece un overload.

Para la API el contrato se amplía sin romper: `cuit` e `iva_condition` pasan a ser opcionales cuando el perfil ya existe. Después el frontend deja de reenviar lo que no editó.

**Los puntos de venta no pasan a función propia.** Todo lo que su API valida ya lo controla la base: número positivo, unicidad, predeterminado activo, colisión de CUIT entre cuentas y, desde la Entrega A, el rol. `set_default` tiene además una transacción con lock revisada por un red team que no conviene reescribir.

*Alternativas descartadas:* guardar el contrato actual dentro de la función (conserva el pisado por formulario desactualizado); privilegios por columna (no impide escribir `ambiente` ni `cuit`, que son justamente las columnas en juego).

### D12 — Orden de despliegue

| PR | Contiene | Backend primero | Migración primero |
|---|---|---|---|
| A | Migración, backend y frontend | El backend rechaza con 403 a quien no configura. La base sigue como hoy unos minutos | La base rechaza con `P0401` o `P0403`. El backend viejo lo devuelve como 403 por el handler global |
| B | Migración, backend y frontend | Ídem con `CAN_INVOICE` | Ídem |
| C1 | Sólo migración: la función, que nadie llama | No aplica | No aplica |
| C2 | Sólo backend: el repository llama a la función | Requiere C1 verificada en producción | No aplica |
| C3 | Sólo migración: `REVOKE INSERT, UPDATE` y retiro de las dos policies | No aplica | Requiere C2 desplegada y verificada en Render |
| C4 | Sólo frontend: cada formulario manda lo que edita | Requiere C2 | No aplica |

En A y B, dueño y administrador (y vendedor y cajero para emitir) no ven diferencia en ninguna combinación: cada lado sólo agrega un rechazo para roles que hoy no tiene nadie.

C3 no se puede adelantar: con el backend viejo, que escribe la tabla directo, el perfil fiscal no se podría guardar. C4 tampoco: un frontend que omite el ambiente contra un backend viejo dejaría la cuenta en homologación.

### D13 — Interfaz

`FiscalSettings` calcula `hasCapability(roles, CAN_CONFIGURE, rolesResolved)`, como `DocumentBrandingSettings`.

- Quien no configura ve los mismos datos con los campos deshabilitados, sin «Guardar», sin la casilla de delegación operable y sin las acciones de puntos de venta (registrar, desactivar, predeterminado). Arriba, un aviso con los tokens del design system: «Sólo el dueño o un administrador pueden cambiar la configuración fiscal».
- Mientras el conjunto de roles no resolvió, la pantalla se comporta como hoy. La barrera es el servidor.
- `EmitInvoiceButton` y el botón «Facturar» de `sale-operations-list` se ofrecen sólo con `CAN_INVOICE`. Al ser el único componente de emisión, alcanza a `/ventas`, `/ventas/ordenes`, el POS y los paneles «Venta registrada».
- Los avisos que enlazan a `/configuracion/fiscal` (`EmitInvoiceButton`, `EmitirComprobanteDialog`, `RiInvoiceDialog`, `ArcaObservations`, `sale-receipt-button`) le dicen a quien no configura que se lo pida al dueño o a un administrador.

### D14 — Verificación

1. **Gate SQL nuevo**, que ejecuta cada caso con cada uno de los ocho roles como `authenticated`: escribir el perfil, alta y baja de punto de venta, predeterminado, cambio de `account_id`, emisión y reserva de número. Más: nadie borra por PostgREST, una sesión privilegiada escribe aunque le queden claims de un caso anterior, `authenticated` sin claims no escribe, una función invocada por un vendedor tampoco, el borrado de una cuenta sigue cascadeando y el rastro queda escrito. La sonda de `evidence/` es su borrador.
2. **Gates existentes:** `test_punto_venta_predeterminado.sql` (D4), `test_function_acl_gate.sql` (`rpc_next_document_number` y las funciones de disparador nuevas), `test_is_account_writer_pivot.sql` (baja dos policies y una tabla en C3).
3. **Backend:** cada servicio con cada rol; el test que ata `CAN_INVOICE` y `CAN_CONFIGURE` a la migración y al frontend; integración por HTTP contra Postgres real.
4. **Frontend:** `FiscalSettings` como configurador y como vendedor; «Facturar» visible u oculto según el rol. Desktop y mobile, tema claro y oscuro.
5. **Producción, después de cada merge:** versión de la migración, disparadores, ACLs y cuerpo vivo.
6. **Humo del PO** con un segundo usuario Vendedor: ve la pestaña en sólo lectura, no puede guardar y sí puede facturar.

## Risks / Trade-offs

- **[Un dueño o administrador queda sin poder guardar por un error del disparador]** → El gate ejecuta el camino feliz con los dos roles; verificación en producción después del merge; el rollback es `DROP TRIGGER`.
- **[Un contexto legítimo con usuario que no es dueño ni administrador escribe estas tablas]** → Se buscó en backend, frontend y Edge Functions: no hay ninguno. El alta de cuenta no crea perfil fiscal.
- **[Se apaga la adopción de rol del pool]** → Si se desactivara la palanca de `v31-tenancy-pool-rls`, el backend volvería a correr como `postgres` y el disparador dejaría de alcanzarlo. Quedan el guard del backend y, para PostgREST, el disparador. Es el mismo estado degradado que esa palanca produce para toda la RLS.
- **[Choque con `factura-a-b` sobre `rpc_emit_pending_cae`]** → La Entrega B espera a que `20261099000001` esté en producción y parte del cuerpo vivo. Con el PR C, el segundo en llegar se rebasa. El preflight por md5 aborta si el cuerpo cambió.
- **[El backend sale a la base una vez más por request de configuración]** → Son pantallas de uso esporádico. Es el costo ya aceptado para las capacidades sensibles.
- **[Un contable que hoy factura deja de poder]** → Cero miembros con ese rol. La cuenta puede darle además el rol de vendedor.
- **[C3 aplicada antes que C2]** → El PR de C3 sólo se abre con la evidencia del deploy de C2, y su descripción la cita.
- **[El rastro crece]** → Sólo escribe cuando cambia un valor; la configuración fiscal cambia pocas veces por cuenta.

## Migration Plan

1. **Entrega A.** Un PR. Verificación en producción y humo del PO con un vendedor.
2. **Entrega B.** Un PR, cuando `20261099000001` esté en producción.
3. **Entrega C**, si se acepta OQ-4: C1, C2, C3 y C4, cada uno con su verificación antes del siguiente.

**Rollback.** A: quitar los dos disparadores, restaurar `trg_points_of_sale_guard_default` y volver los privilegios; el backend se revierte con el PR. B: recrear `rpc_emit_pending_cae` con el cuerpo anterior, guardado en `evidence/`, y devolver el `EXECUTE`. C3: volver a otorgar `INSERT` y `UPDATE` y recrear las dos policies; C1 y C2 no necesitan rollback de datos. Ningún paso migra ni borra datos.

## Hallazgos laterales

Medidos durante el análisis. No entran en este change salvo donde se indica.

1. **Catálogos de configuración con la misma causa raíz.** `payment_methods`, `cost_centers` y `product_categories` exigen `CAN_CONFIGURE` en el backend, pero su policy de escritura es `is_account_writer` y no tienen disparador de rol: por PostgREST los escribe cualquier rol de carga. `branches` y `cashboxes` tienen además sólo el guard de plataforma en el backend. `account_feature_flags` no tiene servicio que lo escriba y sí policies de escritura. `scale_settings` y `account_branding` ya tienen su disparador. Candidato `config-catalogos-rol-en-la-base`.
2. **El POS autoriza con `is_account_writer`.** `_c29_confirm_order_core` y `rpc_quick_sale` usan ese guard, mientras que el formulario de venta exige `CAN_SELL`. Leído en el cuerpo vivo, no ejecutado: habría que confirmar si depósito, compras y contable pueden vender por el POS. Candidato a revisar con el PO.
3. **Guardado sin ambiente y pisado por formulario desactualizado.** Entra en la Entrega C (D11).
4. **El CUIT del emisor no se valida en el servidor.** Entra en la Entrega C (D11).
5. **`certificado_afip_path` se acepta tal cual en `POST /fiscal/profile`.** Entra en la Entrega A (D7).
6. **La titularidad del CUIT es una atestación.** El guard de colisión entre cuentas (`P0435`) cubre sólo el mismo número de punto de venta. Fuera de alcance; candidato.
7. **Los tres disparadores de rol existentes repiten el mismo `EXISTS`.** Migrarlos a `_account_assert_capability` es una limpieza aparte.

## Open Questions

Las seis preguntas y su recomendación están en `proposal.md`. Las decisiones que dependen de cada una:

| OQ | Si el PO elige la alternativa |
|---|---|
| OQ-1 (sólo el dueño para CUIT, ambiente y delegación) | D1 suma una capacidad `CAN_CONFIGURE_FISCAL_IDENTITY` y el disparador distingue columnas |
| OQ-2 (siete roles, o sumar al contable) | Cambia el conjunto de `CAN_INVOICE`. Con los siete roles, la Entrega B se reduce a corregir comentario, mensaje y spec, más D10 |
| OQ-3 (ocultar la pestaña) | D13 oculta la pestaña AFIP y `/configuracion/fiscal` muestra sólo el aviso |
| OQ-4 (sin Entrega C) | Se quitan D11, los pasos C de D12 y el requirement de escritura por función. Los hallazgos 3 y 4 pasan a candidato |
| OQ-5 (sin rastro) | Se quita D8 |
| OQ-6 (conservar el certificado por cuenta) | D7 se reduce a `CAN_CONFIGURE` en los dos servicios y al retiro de `afip_certs_select` |
