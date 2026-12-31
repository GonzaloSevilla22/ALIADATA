# Configuración fiscal sólo para dueño y administrador

**Governance: CRÍTICO** (la configuración fiscal decide con qué CUIT y en qué ambiente emite la cuenta ante ARCA). Este PR contiene sólo artefactos. No se escribe código hasta que el PO apruebe este proposal.

## Why

La spec `fiscal-profile` dice que el perfil fiscal y los puntos de venta los cambian sólo el dueño y el administrador. El código no lo cumple por ninguna de sus dos puertas:

1. **API.** `upsert_fiscal_profile`, `create_point_of_sale`, `deactivate_point_of_sale` y las dos funciones del certificado autorizan con `require_role(auth, ["user", "admin"])`. Ése es el rol de plataforma del token, y todo usuario común es `user`: pasa cualquiera. En el mismo archivo, marcar el punto de venta predeterminado sí exige `require_account_role(conn, auth, CAN_CONFIGURE)`.
2. **Base.** Las policies de escritura de `fiscal_profiles` y `points_of_sale` sólo piden `is_account_writer(account_id)`. Cuando se escribieron (junio) esa función significaba «dueño o administrador». `v3-rbac-multirole` (septiembre) la redefinió como «algún rol activo que escribe», que hoy son siete de los ocho roles, y estas dos tablas no se revisaron. Por PostgREST el resultado es el mismo que por la API.

Sonda ejecutada en el stack local, dentro de una transacción revertida (`evidence/sonda-roles-salida.log`):

| Rol | Cambiar el perfil | Alta y baja de punto de venta | Emitir un comprobante | Reservar un número suelto |
|---|---|---|---|---|
| Dueño, administrador | Sí | Sí | Sí | Sí |
| Vendedor, cajero, depósito, compras, contable | **Sí** | **Sí** | Sí | **Sí** |
| Observador | No | No | No | No |

«Cambiar el perfil» incluye el ambiente (producción ↔ homologación), el CUIT, la condición de IVA, la atestación de delegación y la modalidad de Factura A.

Medido en producción el 2026-12-31 (sólo catálogo y conteos):

| Qué | Resultado |
|---|---|
| Cuentas / perfiles fiscales / puntos de venta activos | 42 / 3 (los tres en `produccion`, con delegación) / 5 |
| Asignaciones de rol activas | 43, **todas de dueño** |
| Cuentas con alguien que escribe y no es dueño ni administrador | **0** |
| Rastro de cambios de configuración fiscal en `audit_logs` | No existe |
| Certificado por cuenta (bucket `afip-certs`) | 0 objetos, 0 perfiles con certificado |

**Hoy nadie puede aprovecharlo y no hay daño que reparar.** El hueco se abre el día que una cuenta invite a su primer vendedor o cajero, que es para lo que salió `multiusuario-operativo` en octubre. Conviene cerrarlo antes de eso y antes de abrir producción para Responsables Inscriptos.

Sobre la pregunta de la emisión: `rpc_emit_pending_cae` comenta «solo owner/admin puede emitir» y su mensaje de error dice lo mismo, pero valida con `is_account_writer`. Emiten los siete roles de carga, incluidos depósito, compras y contable, que no pueden registrar una venta por el formulario.

## What Changes

Tres entregas. Cada una va en su PR y sirve sola.

**Entrega A. La configuración fiscal queda para dueño y administrador.**
- La base rechaza toda alta y todo cambio de `fiscal_profiles` y `points_of_sale` de quien no sea dueño o administrador activo de la cuenta, en un punto de paso que cubre la API y PostgREST. Hoy ese control existe sólo para la marca de predeterminado.
- El backend exige `CAN_CONFIGURE` en el perfil y en el alta y la baja de puntos de venta.
- La pantalla se muestra en sólo lectura a quien no configura (OQ-3).
- Cada cambio queda registrado con quién y cuándo (OQ-5).
- Se retira la carga de certificado por cuenta, que nadie usa desde la delegación (OQ-6).
- Se quitan privilegios que sobran: `anon` no conserva ninguno sobre las dos tablas y `authenticated` pierde `DELETE` y `TRUNCATE`.

**Entrega B. Emitir queda para quien vende y cobra** (OQ-2).
- Capacidad nueva `CAN_INVOICE`: dueño, administrador, vendedor y cajero. Se controla en `rpc_emit_pending_cae`, por donde pasan «Facturar», el POS, la API y PostgREST, y se repite en el backend.
- `rpc_next_document_number` deja de ser invocable por los roles de aplicación: sólo la usan las funciones de emisión.
- «Facturar» se ofrece sólo a quien puede emitir.
- **BREAKING para depósito, compras y contable**: dejan de poder emitir. Hoy no hay ningún miembro con esos roles.

**Entrega C. El perfil fiscal se escribe por una sola función** (OQ-4). Es el candidato que dejó anotado `factura-a-b-responsable-inscripto` (design D21).
- Una función de la base con el control de rol adentro pasa a ser el único camino de escritura; `authenticated` pierde `INSERT` y `UPDATE` sobre `fiscal_profiles`. Tres pasos con verificación entre uno y otro: función, backend, retiro de permisos.
- Guardar pasa a tocar sólo lo que el usuario cambió. Hoy cada formulario de la pantalla reenvía CUIT, condición y ambiente tomados de la copia que tiene en pantalla, que puede estar desactualizada, y un guardado que no trae ambiente deja la cuenta en homologación (`evidence/sonda-upsert-salida.log`).
- El servidor valida el CUIT del emisor. Hoy el dígito verificador lo controla sólo la pantalla: por la API se guarda cualquier texto.

**Fuera de alcance.** Que el dueño cargue un CUIT ajeno sigue siendo una atestación (no se verifica contra ARCA). Los puntos de venta no pasan a función propia: la base ya controla todo lo que su API valida. Los catálogos de configuración con la misma causa raíz quedan como candidato (design, «Hallazgos laterales»).

## Superficie frontend

No hay pantalla ni entrada de menú nueva. Se llega por las que existen: **Configuración → pestaña AFIP** (`/configuracion?tab=fiscal`) y `/configuracion/fiscal`.

| Quién | Qué ve hoy | Qué ve después |
|---|---|---|
| Dueño, administrador | Todo editable | Igual |
| Vendedor, cajero, depósito, compras, contable, observador | Todo editable; al observador le falla al guardar | Los mismos datos en sólo lectura, sin botones de guardar ni de puntos de venta, con el aviso «Sólo el dueño o un administrador pueden cambiar la configuración fiscal» |

| Otra superficie | Cambio |
|---|---|
| «Facturar» en `/ventas`, `/ventas/ordenes`, POS y los paneles «Venta registrada» | Se ofrece sólo a dueño, administrador, vendedor y cajero |
| Avisos que mandan a configurar (falta la delegación, falta el punto de venta, datos para imprimir) | A quien no configura le dicen que se lo pida al dueño o a un administrador |

Se verifica en desktop y mobile, tema claro y oscuro.

## Capabilities

### New Capabilities

_(ninguna)_

### Modified Capabilities

- `fiscal-profile`: quién escribe el perfil y los puntos de venta y dónde se controla (base, API e interfaz); sólo lectura para el resto; rastro de cambios; retiro del certificado por cuenta; escritura por una sola función y guardado parcial (Entrega C).
- `afip-fiscal-document`: quién puede emitir un comprobante, y la reserva de número como función interna.

## Impact

- **Base.** Entrega A: disparadores de control y de rastro sobre `fiscal_profiles` y `points_of_sale` (el de `is_default` se generaliza), privilegios de tabla, policies del bucket `afip-certs`. Entrega B: `rpc_emit_pending_cae` reescrita desde su cuerpo vivo, `rpc_next_document_number` sin `EXECUTE` para `authenticated`. Entrega C: `rpc_upsert_fiscal_profile`, retiro de `INSERT`/`UPDATE` y de las dos policies de escritura. Los números de migración se asignan en cada apply; el próximo libre hoy es `20261100000001`.
- **Backend.** `backend/services/fiscal/fiscal_profile_service.py`, `backend/routers/fiscal.py`, `backend/repositories/fiscal_profile_repository.py`, `backend/schemas/fiscal.py`, `backend/core/rbac.py`, `backend/services/sales_orders.py`, `backend/services/sales.py` y sus tests.
- **Frontend.** `components/settings/FiscalSettings.tsx`, `lib/rbac-capabilities.ts`, `components/fiscal/EmitInvoiceButton.tsx`, `components/ventas/sale-operations-list.tsx` y los avisos que enlazan a `/configuracion/fiscal`.
- **CI.** Gate SQL nuevo que ejecuta cada rol; `test_punto_venta_predeterminado.sql` (su caso (i-c) hoy afirma que un vendedor puede escribir el punto de venta); `test_function_acl_gate.sql`; `test_is_account_writer_pivot.sql` (el conteo baja en la Entrega C); paso de idempotencia de `KPI_Validation.yml`.
- **Sin cambios.** `_c29_confirm_order_core` (bloque fiscal con sign-off propio), `rpc_emit_sale_invoice`, `rpc_emit_subscription_payment_cae`, el relay, la numeración ante ARCA y el PDF.
- **Convive con `factura-a-b-responsable-inscripto`.** La Entrega B reescribe `rpc_emit_pending_cae`, que también tocan su migración `20261099000001` (en curso) y su PR C. Va después de la primera; con el PR C, el que llegue segundo parte del cuerpo vivo.

## Qué necesito del PO

1. Tu aprobación del proposal y la respuesta a las seis preguntas. Con un «dale» quedan todas por la recomendada.
2. Para la prueba real después de la Entrega A: un segundo usuario invitado como Vendedor o Cajero en una cuenta de prueba, como en la demo de `multiusuario-operativo`.

No hace falta ninguna credencial ni trámite.

## Open Questions

**Respuesta (2026-12-31).** El PO aprobó el proposal («apruebo») con OQ-1 a OQ-6 por la opción recomendada. Design, specs y tasks no cambian. Queda pendiente de su parte la prueba real con un segundo usuario Vendedor o Cajero, después de la Entrega A.

| # | Pregunta | Recomendación |
|---|---|---|
| OQ-1 | ¿Quién puede cambiar la configuración fiscal? | **Dueño y administrador.** Es lo que ya dice la spec y lo que usa el resto de Configuración. La alternativa es que CUIT, ambiente y delegación sean sólo del dueño: suma una regla distinta para una sola pantalla |
| OQ-2 | ¿Quién puede emitir facturas? | **Dueño, administrador, vendedor y cajero.** Quien no puede registrar una venta tampoco la convierte en una factura real. Alternativas: dejar los siete roles de carga como hoy, o sumar al contable |
| OQ-3 | ¿Qué ve en Configuración → AFIP quien no configura? | **Todo, en sólo lectura y con un aviso**, igual que Documentos y Balanza. Son datos que ya salen impresos en cada factura. La alternativa es ocultarle la pestaña |
| OQ-4 | ¿Se cierra también la escritura directa del perfil (Entrega C)? | **Sí, después de verificar la Entrega A en producción.** Sin ella queda un residuo: el dueño o un administrador pueden escribir su propio perfil por PostgREST salteando las validaciones de la API, y un formulario desactualizado puede pisar el ambiente. La alternativa es terminar en la Entrega B y dejarlo como candidato |
| OQ-5 | ¿Se registra quién cambió la configuración fiscal? | **Sí**, en `audit_logs`: qué cambió, quién y cuándo. No suma pantalla: es para soporte. Hoy, si alguien pasa una cuenta a homologación, no hay forma de saber quién fue |
| OQ-6 | ¿Qué se hace con la carga de certificado por cuenta? | **Retirarla**: los dos endpoints, la sección que ya no se muestra y los permisos del bucket. Nada lee lo que se sube, el segundo endpoint falla siempre y el bucket le dejaría leer una clave privada a cualquier miembro de la cuenta. La alternativa es conservarla y exigir dueño o administrador |
