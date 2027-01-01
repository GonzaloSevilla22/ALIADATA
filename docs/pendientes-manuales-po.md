# Pendientes manuales del PO

> Documento vivo. Lo mantiene el orquestador: cada change que se mergea agrega acá lo que **sólo vos** podés hacer (demos reales en prod, decisiones de negocio, configuración en paneles de terceros). Lo que el agente puede verificar solo, no está acá.
>
> Convención: una sección por change o tema, con los pasos concretos y qué esperar en cada uno. Cuando lo hagas, marcá `[x]` o decime «pasó» / «falló en el paso N» y lo cierro.
>
> Última actualización: 2027-01-01.

---

## 1. `multiusuario-operativo` — demo real con un segundo usuario (task 18.4)

En prod desde el 2026-10-17 (PRs #651, #652, #653, #654; archivado en #655). Nadie usó todavía una invitación real: hoy hay 0 invitaciones y 0 emails de invitación en la historia. Necesitás un **segundo email propio** (el de tu familiar), distinto del tuyo.

- [x] 1. Desde tu cuenta: **Organización → Invitar miembro**, cargá el email y elegí los roles. Tiene que llegarle un email «Te invitaron a sumarte a un equipo» con el botón **Ver la invitación**.
- [x] 2. Que abra el link **sin sesión** (ventana de incógnito): tiene que ver un mensaje genérico, sin el nombre del negocio, con «Ingresar» y «Crear cuenta».
- [x] 3. Que elija «Crear cuenta» y se registre **con ese mismo email**. Al verificar el email vuelve solo a la invitación.
- [x] 4. Con sesión ve la vista previa (tu negocio, quién invita, roles, vencimiento). Al **Aceptar** cae en el Tablero de tu negocio y el selector de cuentas del menú muestra las dos (la suya y la tuya).
  - Nota (2026-11-06): el fix de cuenta cacheada al cambiar de negocio está en `main` desde #682 (Ventas y Stock mostraban la cuenta anterior). Repetí este paso estando parado en **Ventas** o **Productos** y también con «Nueva venta» abierta (2ª ronda #685: sucursal y caja), **recargando la página primero**.
- [x] 5. Que registre una **venta de prueba**: tiene que quedar en tu negocio, no en su cuenta personal. Después borrala.
- [x] 6. De vuelta en tu cuenta, en **Organización → Invitar miembro**: creá otra invitación a un email cualquiera, probá **Reenviar** (el link del primer email deja de servir) y **Revocar** (el link queda «no disponible»).
- [x] 7. Si todo pasó: decidí cuándo activar **«Enforce single session per user»** en el Dashboard de Supabase (Authentication → Settings). Con eso cada persona tiene que usar su propio usuario: dos dispositivos con el mismo login se desconectan entre sí.

**✅ DEMO REAL PASÓ (PO, 2026-11-06)**: los 7 pasos confirmados. El paso 4 falló dos veces en el camino (Ventas/Stock de la cuenta anterior → #682; «Sin sucursal disponible» y caja cerrada → #685) y pasó tras recargar con #685 desplegado. El paso 7 quedó hecho: **«Enforce single session per user» = ON** en el Dashboard de Supabase (Authentication → Sessions), con «Time-box user sessions» y «Inactivity timeout» en 0 (nunca). Desde ahora, dos dispositivos con el mismo login se desconectan entre sí: cada persona usa su propio usuario.

## 2. Humos reales pendientes de changes ya en prod

Cada uno es un chequeo de dos minutos. Son changes verificados en la base, pero sin tu prueba de uso real. **2026-11-06: los seis PASARON** (el sexto tras el fix #688) (sucursal por defecto en ventas, compras y gastos; marca en PDFs; saldo según libro; líneas de servicio).

- [x] **`ventas-sucursal-por-defecto`** (PR #627, 2026-10-10): hacé una venta por el formulario **sin elegir sucursal** → en el detalle tiene que figurar tu sucursal principal (nunca «sin sucursal»).
- [x] **`stock-movimientos-sucursal-origen`** (PR #631, 2026-10-11): abrí **Stock → Movimientos** y mirá un movimiento viejo de una venta o compra: tiene que mostrar la sucursal de origen.
  - **Falló el 2026-11-06 («no veo la sucursal en los movimientos»)**: no era una regresión — el change completó la sucursal en la base pero declaró «sin superficie frontend» y el panel nunca la mostró; el humo estaba mal redactado. Fix ad-hoc `stock-movimientos-sucursal-visible` (PR #688): cada movimiento muestra su sucursal (o «Sin sucursal» cuando el ledger no la registra) y el CSV gana la columna. **Repetí este chequeo con el fix desplegado (recargá primero).** → **PASÓ el 2026-11-06** con el fix #688 (`cda6bbfb`) desplegado.
- [x] **`compras-gastos-sucursal-por-defecto`** (PR #635, 2026-10-12): cargá una compra y un gasto **sin elegir sucursal** → los dos quedan en la principal.
- [x] **`documentos-marca-empresa`** (PRs #636/#638, 2026-10-11): configurá logo y datos de marca en Configuración y descargá un PDF (recibo, presupuesto o remito): tiene que salir con tu marca.
- [x] **`banco-saldo-segun-libro`** (PR #673, 2026-11-05): en **Banco**, elegí una cuenta real y comparé el **Saldo según libro** con el saldo de tu home banking (la diferencia debería ser sólo lo que todavía no cargaste o conciliaste).
- [x] **`v31-document-lines-consistency`** (PR #675): cargá una venta y una compra de **servicio** (sin producto) y verificá que aparecen normales en los listados y en Estadísticas; en `/clientes` el total de un cliente con ventas viejas de variantes ya no cuenta doble.

Ya probados por vos y cerrados: `balanza-etiquetas-pos`, `presupuestos-modulo`, `remitos-venta`, `remitos-compra` (2026-10-16).

## 3. Decisiones de negocio abiertas

- [x] **Cuenta `usuario-redactado`**: su plan Pro venció el 2026-10-09 y pasó a gratis por la regla general. Decidí si le das una cortesía (se configura desde `/admin`, exención o plan con vencimiento) o si queda en gratis.
  - **Decidido 2026-11-06: queda en gratis** («dejalo así»), sin cortesía.
- [x] **Candidatos de seguridad que dejó `multiusuario-operativo`** (ninguno es urgente; decidí si querés que los haga en un change chico): el token de invitación se guarda en claro en dos tablas; el dueño puede escribir invitaciones por PostgREST saltando la RPC (sólo en su propia cuenta); el token viaja en el path de la API; la lista no muestra entregas de email fallidas.
  - **Decidido 2026-11-06: hacerlo** («dale hacelo») → change `invitaciones-hardening` (propose en revisión; governance CRÍTICO, los cuatro candidatos en una sola tanda).
- [x] **`fiscal-config-rol-guard` (propose PR #719, governance CRÍTICO)**: aprobar el proposal y responder sus seis preguntas (`openspec/changes/fiscal-config-rol-guard/proposal.md`, «Open Questions»). Hoy cualquier rol de carga (vendedor, cajero, depósito, compras, contable) puede cambiar el ambiente, el CUIT y los puntos de venta de la cuenta; no hay ninguna cuenta expuesta porque las 43 asignaciones de rol son de dueño. Con un «dale» quedan todas por la recomendada: (1) configuran lo fiscal el dueño y el administrador; (2) emiten el dueño, el administrador, el vendedor y el cajero; (3) el resto ve Configuración → AFIP en sólo lectura; (4) se cierra también la escritura directa del perfil, después de verificar la primera entrega; (5) se registra quién cambió la configuración; (6) se retira la carga de certificado por cuenta. No se escribe código hasta tu respuesta.
  - **Decidido 2026-12-31: aprobado** («apruebo»), las seis por la recomendada. La prueba real con un segundo usuario Vendedor o Cajero se agrega acá cuando la primera entrega esté en producción.
- [x] **`v31-wsaa-ticket-cache` (propose, governance CRÍTICO)** — aprobado el 2026-12-31 («Dale, apruebo»), las cuatro por la recomendada. Era: aprobar el proposal y responder sus cuatro preguntas (`openspec/changes/v31-wsaa-ticket-cache/proposal.md`, «Open Questions»). Hoy cada factura pide un ticket de acceso nuevo a ARCA, y ARCA puede rechazarlo si el anterior es muy reciente: la factura sale igual, unos minutos más tarde. En producción todavía no pasó. Con un «dale» quedan todas por la recomendada: (1) se elimina la tabla vieja sin uso; (2) nadie salvo el backend accede al ticket guardado; (3) el ticket se guarda cifrado; (4) primero homologación, y producción en otro PR con tu visto bueno escrito. No tenés que cargar ninguna variable.
- [x] **`reconciliacion-verifica-comprobante` (propose, governance CRÍTICO)** — aprobado el 2027-01-01 («aprobado con lo recomendado»), las cinco por la recomendada. Era: aprobar el proposal y responder sus cinco preguntas (`openspec/changes/reconciliacion-verifica-comprobante/proposal.md`, «Open Questions»). Si otro sistema factura con el mismo CUIT y el mismo punto de venta, una venta podría quedar con el CAE de una factura que no es la nuestra. Hoy no hay ningún comprobante en esa situación. Con un «dale» quedan todas por la recomendada: (1) si el número lo tiene otra factura, la nuestra se congela y la venta explica por qué; nunca se re-emite sola; (2) la libera soporte, con un procedimiento escrito y tu OK en cada caso; (3) se guarda como prueba cuando ARCA nos rechaza; (4) los comprobantes ya autorizados (78 al medir) se revisan cuando el ticket de ARCA se reutilice en producción; (5) antes de activar la comparación se comprueba cómo responde ARCA por una Factura C. El «dale» habilita las Entregas A y B. Te voy a pedir aparte: consultar **una** Factura C de producción, sin modificar nada, en el medio de la Entrega A; la Entrega C; y la revisión de los autorizados.
- [ ] **`reconciliacion-verifica-comprobante` — consultar una Factura C de producción**: cuando la primera parte (A1) esté en producción, te pido el OK para consultarle a ARCA **una** Factura C real, sin modificar nada. Es la condición para activar la comparación (A2).
- [ ] **`reconciliacion-verifica-comprobante` — ¿alguien lee `soporte@alia-data.com`?** La venta congelada le va a pedir al dueño que escriba a ese correo.
- [ ] **¿Algún cliente sigue facturando con otro sistema en el mismo punto de venta que cargó en la app?** Si es así, conviene que cree en ARCA un punto de venta nuevo para Aliadata, sin esperar al change.

## 4. Externos (paneles de terceros)

- [x] **ARCA — homologación de la facturación electrónica** con el certificado real de producción (prerequisito para facturar de verdad a todos los clientes; hoy sólo un cliente factura real). (confirmado por el PO 2026-11-06)
- [x] **Supabase Auth — verificación de email**: revisar que «Confirm email» esté como lo querés en Authentication → Providers → Email (pendiente desde hace meses). (confirmado por el PO 2026-11-06)
- [x] **MercadoPago — cobro de noviembre** de la suscripción `id-redactado` (usuario-redactado): la cuota de octubre se reparó a mano el 2026-10-14; la de noviembre debería acreditarse sola. Si no aparece en `/admin/pagos` la primera semana de noviembre, avisame y lo investigo. (confirmado por el PO 2026-11-06)

---

## 5. `edicion-operaciones-con-dinero` — humo real en prod (task 17.4)

Las tres tandas (#659 cimientos, #660 edición con dinero, #661 superficie) deshabilitaron el bloqueo por dinero: ahora se puede **editar** una venta, compra o gasto con cuenta corriente, caja o banco, y antes de guardar la pantalla muestra **qué se va a ajustar en cada libro**. Esto sólo lo podés probar vos, con datos reales. Usá operaciones **tuyas de prueba** (después las borrás) y mirá siempre tres cosas en cada caso: el **plan** del diálogo, los **libros** resultantes (Caja, Banco, cuenta corriente del cliente o proveedor) y el **«Historial de cambios»** del detalle de la operación.

- [x] 1. **Venta a crédito, subir el total y cambiar el vencimiento.** Cargá una venta a una cuenta corriente de un cliente de prueba, abrila con el lápiz, subí el total y cambiá el vencimiento. Al guardar tiene que aparecer el diálogo: «se revertirá el cargo de $X» + «se registrará un cargo de $Y, con vencimiento el …» + el saldo antes → después. Confirmá: el saldo del cliente queda en el total nuevo, el vencimiento es el elegido, y el historial muestra «Total $X → $Y».
- [x] 2. **Venta en efectivo del día.** Con la caja abierta, cargá una venta en efectivo tildando «Registrar en caja», editala (cambiá el importe): el diálogo dice que **salen** $X de la caja y **entran** $Y. En `/caja` el arqueo de hoy tiene que reflejar el cambio. Probá también destildar «Registrado en caja»: el efectivo sale de la caja y la venta queda sin movimiento de caja.
- [x] 3. **Compra por transferencia.** Cargá una compra por transferencia con cuenta bancaria, editala (cambiá el importe): el diálogo muestra el **egreso** nuevo y el movimiento inverso, ambos «pendientes de conciliar». En `/banco` tienen que aparecer los dos.
- [x] 4. **Gasto en efectivo de una sesión ya cerrada, con la caja de hoy abierta.** Elegí un gasto en efectivo de un día cuya caja ya cerraste, editá su importe: el diálogo tiene que decir que la corrección se asienta en la **sesión abierta de hoy** (no toca la cerrada). Cerrá la caja de hoy, repetí la edición y verificá que el diálogo **bloquea** con «Abrí la caja para poder corregir esta operación» y el botón de confirmar deshabilitado.
- [x] 5. **Rol.** Si tenés un usuario vendedor o cajero de prueba: sobre una operación con dinero registrado, el lápiz tiene que aparecer deshabilitado con «Solo el dueño o un administrador pueden corregir dinero ya registrado».

Si algo falla o el diálogo muestra algo que no coincide con los libros, decime el número de paso.

**✅ PASÓ (PO, 2026-11-06)**, los cinco casos con operaciones reales de prueba.

---

## 6. `v31-ia-ratelimit-budget` — límites de la lectura de facturas con IA (valores por defecto: aplican salvo que objetes)

Este change pone un tope a la lectura de facturas con IA (`/compras` → «Subir factura IA»). Hoy no tiene ninguno: cualquier usuario, incluso del plan gratis, puede dispararla sin límite, y es la llamada de IA más cara. Uso real: 2 facturas leídas en toda la historia y ninguna en los últimos 90 días, así que nadie se va a cruzar con estos límites.

- [x] **Lecturas de factura por mes y por usuario**: gratis **5** · inicial **30** · avanzado **120** · pro **300**, el mismo número que las consultas IA. Si querés otros números, decímelo; se cambian sin deploy (es una fila de `plan_limits`).
- [x] **Ráfaga**: como máximo **3 lecturas por minuto** por usuario. Una lectura que falla del lado de OpenAI **cuenta igual**, porque OpenAI la cobra igual.
- [x] **Tope de gasto en OpenAI** (recomendado, sólo lo podés hacer vos): en el panel de OpenAI → *Settings → Limits* del proyecto que usa la app, fijá un **tope mensual de gasto**. Te sugiero unos US$20 hoy, y lo ajustás cuando crezca el uso. Es la red de último recurso si algo se escapa. No bloquea el change.
- [x] **Humo real del OCR con clave real de OpenAI** (sólo se hizo humo local con clave dummy): en `/compras` → «Subir factura IA», ver «Te quedan N lecturas…», leer una factura y verificar que el contador baja de N a N-1. Opcional: 4 lecturas en un minuto → aviso «Esperá N segundos». (**PASÓ, PO 2026-12-29**: «el OCR salió bien»)

---

## 7. `v31-money-integration-tests` — volver obligatorio el check de CI (sólo lo podés hacer vos)

Este change hace que los tests contra una base real y los gates de dinero corran en cada PR y no puedan pasar en verde «salteándose». Hoy `main` no tiene ninguna regla de protección (medido el 2026-11-05), así que «obligatorio» depende de que se mergee sólo con la CI en verde.

- [x] **Cuando el apply esté mergeado**: en GitHub → *Settings → Branches* (o *Rules → Rulesets*), creá una regla para `main` que exija el check **`validate-kpis`** (workflow «KPI Validation») antes de mergear. No marques `pytest` (Backend Tests) como obligatorio mientras tenga filtro de rutas: en los PRs que no tocan el backend quedaría «esperando» para siempre y bloquearía el merge. No bloquea el change. (hecho por el PO 2026-11-06: regla de `main` con `validate-kpis` obligatorio)

---

## 8. `mp-cuota-acreditacion-resiliente` — cobro mensual de la suscripción (propose PR #677, apply PR #678)

- [x] **Antes del apply**: OK dado el 2026-11-05 («apague la pc asi que continua y avanza con todo lo recomendado») — las cinco OQs por la recomendada.
- [x] **Verificado post-merge en prod (orquestador, sólo lectura, 2026-11-05 22:13 UTC)**: migración `20261092000001` viva, job `subscription-reconcile-charges` activo y primera corrida real `succeeded` con respuesta 200. No hizo falta configurar nada: reutiliza los secretos del relay fiscal.
- [x] **Humo real el 2026-12-04 (o al día siguiente)**: entrá a `/admin/pagos/ambiguas` → "Suscripciones recientes" y fijate en la fila de la suscripción real: **"Último cobro acreditado"** debe mostrar una fecha de diciembre y **"Plan vence"** ≈ 14/01/2027, **sin** que toques "Replicar cuotas". Anotá por qué camino se acreditó (barrido horario, notificación de la cuota o webhook `payment`). Si a las ~2 h del cobro no entró, tocá "Replicar cuotas" y avisame. Próximo cobro: 2026-12-04.
  - **PASÓ (PO, 2026-12-29)**: «el cobro de Mercado Pago se resolvió ya». Verificado en la base el mismo día (sólo lectura): las suscripciones autorizadas tienen el último pago aprobado en diciembre y el próximo vencimiento en enero; además hay suscripciones nuevas creadas en diciembre (cliente nuevo que ya pagó).

---

## 9. `productos-padre-variantes` — humo real de la tanda B (frontend; propose #679, tanda A #681, tanda B PR #683)

La tanda A (padre sin precio/costo, relabel de unidad, precios en lote) ya está en prod y verificada; la tanda B es la pantalla. Cuando el PR esté mergeado y desplegado, en `/productos` con la cuenta de un negocio real (dueño o administrador):

- [x] **Crear un producto con variantes**: «Nuevo producto» → «Producto con variantes» → completá nombre, categoría y unidad (por ejemplo kg) → «Crear y agregar variantes». Tiene que pasar solo a «Agregar la primera variante» con el padre ya fijado; el formulario del padre **no** debe mostrar precio, costo, stock, SKU, código de barras ni código de balanza. Cargá una variante con su precio y costo.
- [x] **Sugerencia × 1,5**: en esa variante (o en un producto simple) escribí un costo de 1.000 → el precio tiene que completarse con 1.500. Cambiá el precio a mano (1.700) y volvé a cambiar el costo: el precio **no** se pisa.
- [x] **Corregir la unidad de una familia con historia**: editá un padre cuyas variantes tengan stock → en lugar del selector de unidad tiene que aparecer «Corregir unidad». Elegí la unidad nueva: antes de confirmar tienen que verse las variantes, los productos con stock, los movimientos y un ejemplo con una cantidad real («12 u pasarán a leerse 12 kg»). Confirmá y revisá que el padre **y todas sus variantes** muestren la unidad nueva y que el stock siga igual (no se convierte ninguna cantidad). Con una familia que tenga ventas en otra unidad, el diálogo tiene que explicar el conflicto y no dejar confirmar.
- [x] **Aumentar precios de una selección**: tildá 3 o 4 productos (con un padre entre ellos) → «Modificar precios» → Aumentar, Porcentaje, 10 → «Ver vista previa» (revisá antes → después y el aviso de que el padre se omite) → «Aplicar cambio de precios». Los precios del listado tienen que cambiar y el padre debe seguir mostrando «desde $X» con el mínimo de sus variantes. Probá también que con un usuario que **no** sea dueño ni administrador la acción «Modificar precios» no aparezca.

**✅ PASÓ (PO, 2026-11-06)**: los cuatro pasos («funciona bien» en cada uno).

## 10. `invitaciones-hardening` — humo real (DB + backend + frontend; propose #689, apply #696)

El apply deja la invitación con el token sólo como hash, `account_invitations` sólo por RPC, el token fuera del path de la API y el estado de entrega del email en la lista. **La URL del enlace no cambia** (`/invitacion/<token>`, decisión tuya). Cuando el PR esté mergeado y desplegado (Vercel + Render + la migración `20261094000001`), con el dueño de un negocio real y un email tuyo que no sea el del dueño:

- [x] **Invitar y ver «Enviado»**: en Organización → Invitar, invitá a un email propio (con rol Vendedor). En la lista, la fila nueva tiene que mostrar el distintivo **«Enviado»** (verde) unos segundos después de «En cola». Si se queda en «En cola» o pasa a «Sin confirmación», avisame: significa que el correo no salió.
- [x] **Abrir el enlace sin sesión**: abrí el link del email (desde la PC y, si podés, desde el celular) **sin haber iniciado sesión**. Tiene que mostrar «Tenés una invitación» con «Ingresar» y «Crear cuenta», sin el nombre del negocio.
- [x] **Registrarte o ingresar y aceptar**: creá la cuenta (o ingresá) con ese email, volvé a la invitación, aceptá. Tiene que llevarte al Tablero del negocio. Después ingresá con el mismo usuario desde **otro dispositivo o navegador**: tiene que entrar al negocio sin volver a tocar la invitación.
- [x] **Reenviar invalida el enlace anterior**: invitá a un segundo email propio, copiá el enlace del correo, y en la lista tocá «Reenviar»; abrí el enlace VIEJO con ese usuario ya con sesión: tiene que decir que la invitación no está disponible. El enlace NUEVO (el del segundo correo, o «Copiar link nuevo») tiene que funcionar.
- [ ] **«No se pudo enviar» (sólo si se puede forzar)**: invitá a una dirección inventada con dominio inexistente (por ejemplo `prueba@dominio-que-no-existe-xyz.com`). Si el proveedor rechaza el correo, la fila tiene que decir **«No se pudo enviar»** con «Reenviar» destacado y el texto «El email no llegó a salir. Revisá la dirección y reenviala.»; tocá «Reenviar» enseguida (no debería hacerte esperar 10 minutos). Si el proveedor acepta igual la dirección, esta prueba no se puede forzar: dejala sin tildar.

**✅ PASÓ (PO, 2026-12-29)**: «los humos de invitación y de tablero están completos y salió bien». El quinto paso («No se pudo enviar») no se fuerza: queda sin tildar por diseño.

## 11. `tablero-explicable` — humo real (frontend; propose #692, apply: ver registro)
Cuando el PR esté mergeado y desplegado, en el Tablero (`/dashboard`) con la cuenta de un negocio real:
- [x] **Rango y comparación del gráfico**: en «Ventas · últimos 7 días» elegí «30 días» y después «Personalizado» con dos fechas. Tiene que verse la línea del período anterior (punteada) y la variación contra ese período. Si tu plan no llega a ese historial, tiene que avisarlo con el enlace a Planes en vez de comparar.
- [x] **«De dónde sale»**: tocá «Ganancia neta del mes» (y otras dos tarjetas). Se abre un cuadro con la cuenta, el mes y la sucursal que tenés elegidos, de dónde salen los datos y qué no incluye; se cierra con la cruz, con `Esc` o tocando afuera. «Por cobrar» tiene que seguir llevándote a Cobranzas.
- [x] **Campana**: tocá una notificación de stock: tiene que llevarte a Stock con el producto elegido, cerrarse sola y bajar el contador. Descartá otra con la cruz (desaparece sin navegar) y probá «Marcar todas como leídas».
- [x] **Resumen IA del día**: recargá el Tablero. Tiene que mostrar «Generando el resumen… suele tardar unos segundos» y después el texto del día. «Regenerar» pide uno nuevo; volver al Tablero desde otra pantalla no vuelve a generarlo.

**✅ PASÓ (PO, 2026-12-29)**: los cuatro pasos («completos y salió bien»).

## 12. `ia-copilot-v2` — lo que corre el PO con su clave de OpenAI (tanda A: propose #694, apply #699; tanda B: apply en su PR)
La tanda A deja la base, la Edge Function `ai-copilot` y las evals listas, **sin cambio visible** (la pantalla pasó a usarla recién con la tanda B; ver el humo de más abajo). Falta lo que sólo se puede hacer con la clave real. Se corre desde la raíz del repo con Deno (`npx deno@2` si no lo tenés instalado), con la clave **sólo en la variable de entorno de esa terminal** (nunca en un archivo; los scripts no la imprimen).
- [x] **Verificar los modelos (task 0)**: `OPENAI_API_KEY=sk-... deno run --allow-net=api.openai.com --allow-env=OPENAI_API_KEY scripts/ai/verify-copilot-models.ts` (en PowerShell: `$env:OPENAI_API_KEY="sk-..."` y después el mismo `deno run`). Tarda menos de un minuto y gasta centavos. **Qué esperar**: una tabla con, por cada modelo de la lista (`gpt-6.1-terra`, `gpt-6-luna`, `gpt-4o-mini`, `gpt-5-mini`, `gpt-4.1-mini`), si existe para tu clave, qué parámetro de tope de salida acepta, si acepta `temperature`, `tools` y `json_schema`. Pegá la tabla y el JSON en `openspec/changes/ia-copilot-v2/design.md` §Notas de la tanda A, o pasámelos y los registro yo. Si `gpt-6.1-terra` no existe o no acepta herramientas, **no hace falta tocar nada para que ande**: la función salta sola al siguiente modelo de la lista y lo deja en el log.
  - **Hecho (PO, 2026-11-06)**: los cinco existen. `gpt-6.1-terra` y `gpt-6-luna` **rechazan las herramientas** en `/v1/chat/completions` (aun sin `reasoning_effort`); con herramientas sirven `gpt-5-mini` (2,7 s), `gpt-4.1-mini` (0,6 s) y `gpt-4o-mini` (0,7 s); ninguno de la familia 5/6 acepta `temperature`. Fix `copilot-modelo-verificado`: default `gpt-5-mini`, familia 6 fuera de la lista, y el 400 «tools not supported» dispara el salto de modelo. No hace falta fijar `COPILOT_AI_MODEL`.
- [ ] **Correr las evals (task 5.4)**: necesita la función **ya desplegada** (se despliega sola al mergear la tanda A) y una cuenta de prueba con datos del mes, plan con cuota para 40 preguntas (avanzado o pro) y al menos dos productos que coincidan con «remera», con «gorra» y con «campera» (para las repreguntas). `SUPABASE_URL=https://<ref>.supabase.co SUPABASE_ANON_KEY=<clave publicable> EVAL_EMAIL=<cuenta de prueba> EVAL_PASSWORD=<su clave> deno run --allow-net --allow-env --allow-write=openspec/changes/ia-copilot-v2/evals scripts/ai/copilot-evals.ts`. Tarda unos 9 minutos (una pregunta cada 13 s por la ráfaga de 5 por minuto) y gasta del orden de 40 consultas de la cuota mensual de esa cuenta. **Qué esperar**: escribe `openspec/changes/ia-copilot-v2/evals/<fecha>-<modelo>.md` con aciertos numéricos contra las RPCs, repreguntas correctas, negativas a escribir, latencia media y tokens, y lista cada falla con su motivo. Un caso cuya RPC no devuelve datos se omite (no cuenta).
- [ ] **Comparar modelos (opcional, recomendado)**: para correr las evals con otro modelo, cambiá el secreto de Supabase y volvé a correr el comando de arriba (el modelo **no** se elige por request). Con la CLI: `supabase secrets set COPILOT_AI_MODEL=gpt-4o-mini --project-ref gxdhpxvdjjkmxhdkkwyb` (o en el panel: Edge Functions → Secrets). Valores permitidos: `gpt-6.1-terra`, `gpt-6-luna`, `gpt-4o-mini`, `gpt-5-mini`, `gpt-4.1-mini`; cualquier otro se ignora con una advertencia en el log. **Para fijar el modelo definitivo que elijas** (o forzar uno distinto del default), dejá ese mismo secreto con el modelo ganador: no hace falta deploy. Criterio pactado: mayor tasa de aciertos numéricos; a igualdad, menor latencia; el costo es informativo (≈ US$ 0,01 por pregunta con `gpt-6.1-terra`).

**Humo real de la pantalla (tanda B; apply en el PR de la tanda B)** — en `/copiloto-ia`, con tu usuario, en desktop y en el celular:

- [x] Preguntá **«¿Cuánto vendí hoy?»**. **Qué esperar**: una respuesta con el total de hoy y, debajo, una línea «Miré: …» con lo que consultó (por ejemplo «ventas de hoy»); mientras espera ves «Pensando…» y, si tarda más de 2 s, «Consultando tus datos…».
- [x] Preguntá **«¿Qué cliente compró más este mes?»**. **Qué esperar**: el nombre y el importe, con «Miré: …» de los clientes del mes. Contrastá el número con `/estadisticas`.
- [x] Mandá una pregunta **vaga** (por ejemplo «¿cuánto stock queda de la remera?» si tenés más de una remera, o «cómo vengo»). **Qué esperar**: o una repregunta corta («¿de cuál?») o una respuesta con el período que eligió dicho en voz alta; nunca un número sin decir de qué período.
- [x] En una respuesta tocá **«Me sirvió»** y después de nuevo para sacarla; probá «No me sirvió». **Qué esperar**: el botón queda marcado y se desmarca al tocarlo otra vez; recargá la página: la valoración sigue en «Conversaciones anteriores».
- [x] Mirá el contador de arriba («Te quedan N consultas este mes») antes y después de preguntar. **Qué esperar**: baja de N a N-1 por cada pregunta contestada. Si llegás a 0, el campo se bloquea y dice cuándo se renuevan.
- [x] Tocá **«Nueva conversación»**. **Qué esperar**: la conversación se limpia, lo anterior queda arriba en «Conversaciones anteriores» y una pregunta de seguimiento («¿y el mes pasado?») ya no arrastra el contexto viejo.

**✅ PASÓ (PO, 2026-12-29)**: «el humo 12 salió bien». Las evals (task 5.4) y la comparación de modelos quedan como opcionales: el default `gpt-5-mini` ya está verificado en uso real.

## 13. `kpi-nc-compensaciones` — humo real (DB + textos del Tablero; propose #710, apply en su PR)
Cuando el PR esté mergeado y desplegado:

- [x] **«Ventas del mes» coincide con `/ventas`**: filtrá `/ventas` al mes en curso y compará el total con la tarjeta «Ventas del mes» del Tablero (sin sucursal elegida). Tienen que coincidir.
- [x] **Editar una venta a crédito**: creá una venta de prueba a cuenta corriente, anotá la tarjeta, editá el importe y volvé al Tablero. Se tiene que mover **sólo por la diferencia**. Después borrala: tiene que volver al valor inicial.

**✅ PASÓ (PO, 2026-12-29)**: «el humo salió bien, funciona todo».

## 14. `presupuesto-a-remito` — humo real (después del merge)

- [ ] Con un presupuesto de productos (no vencido), tocá **«Remito»**: elegí sucursal y confirmá. **Qué esperar**: aparece «Remito R-… emitido», el stock de esa sucursal baja una sola vez y el presupuesto queda **«Con remito»**.
- [ ] Abrí el remito desde «Ver remito». **Qué esperar**: «Desde presupuesto P-…» con enlace.
- [ ] Convertí el remito en venta y facturala. **Qué esperar**: el stock **no** vuelve a bajar y el presupuesto muestra «Venta generada».
- [ ] Con otro presupuesto, pasalo a remito y **anulá** el remito. **Qué esperar**: el aviso dice que el presupuesto se reabre; el stock vuelve y el presupuesto queda editable.
- [ ] Un presupuesto con una línea de servicio: **«Remito»** aparece deshabilitado y explica por qué.

## 15. `factura-a-b-responsable-inscripto` — certificado de homologación en Render (D17)

Sin esto, una cuenta en `homologacion` no puede pedir CAE desde la app: el comprobante queda pendiente y su error dice qué variables faltan. No me pases ningún valor por chat.

- [x] En Render, en el servicio del backend → **Environment**, agregá tres variables con el certificado, la clave y el CUIT del representante de **homologación** (el que se generó en WSASS), en el mismo formato que las de producción (el PEM completo, con sus líneas `BEGIN` y `END`): `AFIP_PLATFORM_CERT_HOMO`, `AFIP_PLATFORM_KEY_HOMO`, `AFIP_PLATFORM_CUIT_HOMO`. Hecho 2026-12-31.
- [x] **No toques** `AFIP_PLATFORM_CERT`, `AFIP_PLATFORM_KEY` ni `AFIP_PLATFORM_CUIT`: son las de producción y siguen facturando. Hecho 2026-12-31.
- [x] Guardá con **redeploy** y esperá a que el deploy termine en verde. Hecho 2026-12-31.
- [x] Comprobación: con la cuenta de prueba en `homologacion`, abrí **Configuración → Fiscal**. **Qué esperar**: el CUIT del representante que muestra es el de homologación. Si no aparece ninguno, falta `AFIP_PLATFORM_CUIT_HOMO`. Comprobado 2026-12-31 con las emisiones.
- Cada comprobante sale por el ambiente en el que se emitió, aunque después cambies el del perfil (desde la migración `20261099000001`).
- [x] La prueba completa es la primera emisión de homologación (grupo 10 de las tareas, abajo): tiene que terminar con CAE. Si queda pendiente con un aviso de variables sin configurar, falta alguna de las tres. Hecho 2026-12-31: terminó con CAE.

### 15.b Prueba en homologación desde la app (antes de abrir producción)

**Lo que te queda de esta prueba:**

- [x] Leé con el teléfono el código QR de una de las facturas de prueba. **Qué esperar**: se lee y abre una dirección de ARCA. Como la factura es de prueba, ARCA puede decir que no la encuentra, y está bien. Hecho 2026-12-31.
- [x] Abrí el PDF de la **Factura B con DNI** (la B número 4). **Qué esperar**: abre, muestra el DNI del cliente, dice «(HOMOLOGACION)» y tiene la marca de prueba. Hecho 2026-12-31.
- [ ] Opcional: cargá en el cliente de prueba el CUIT de un Responsable Inscripto real y avisame para repetir esa factura.
- [ ] Traé las respuestas de la primera cuenta Responsable Inscripto y las del contador.

Hacelo cuando las pantallas de Factura A y B estén desplegadas. Todo es de prueba: no sale ningún comprobante con validez fiscal.

**La cuenta de prueba** (una sola vez):

- [x] En la app, con una cuenta **distinta de tu negocio y de la de la primera cuenta Responsable Inscripto**, abrí **Configuración → Fiscal** y cargá: condición «Responsable Inscripto», ambiente **Homologación**, el CUIT de la plataforma y un punto de venta que ninguna otra cuenta con ese CUIT tenga activo. Hecho 2026-12-31.
- [x] En la sección **«IVA y Factura A»**: dejá la alícuota en 21 % y en «Factura A habilitada por ARCA» elegí **Sin leyenda**. Hecho 2026-12-31.

**Tres clientes** (en Clientes, con «Datos fiscales»):

- [x] Un **Responsable Inscripto** con razón social y **domicilio fiscal**. Hecho 2026-12-31 con un CUIT inventado: ARCA autoriza la factura igual y avisa que ese CUIT no existe (observación 10238).
- [x] Un **monotributista** con CUIT real y activo, razón social y domicilio fiscal. Hecho 2026-12-31.
- [x] Un **consumidor final** con DNI. Hecho 2026-12-31.

**Las cinco emisiones.** En cada una: cargá la venta, tocá **«Facturar»**, mirá la vista previa y confirmá.

- [x] 1. **Factura B a consumidor final**: venta sin cliente. Hecho 2026-12-31.
- [x] 2. **Factura B con DNI**: venta al consumidor final con DNI. Hecho 2026-12-31.
- [x] 3. **Factura A a Responsable Inscripto**. Hecho 2026-12-31.
- [x] 4. **Factura A a monotributista**: el PDF tiene que traer la leyenda sobre el crédito fiscal. Hecho 2026-12-31.
- [x] 5. **Una con dos alícuotas**: dos productos, uno con «Alícuota de IVA» 10,5 % y otro 21 %. Hecho 2026-12-31.

**Qué esperar en cada una:** pasa de «En trámite» a «Autorizado por AFIP» con su CAE; el PDF abre, dice «(HOMOLOGACION)» y la marca de prueba; el QR se puede leer; el total es exactamente lo cobrado.

- [x] Avisos de ARCA: la factura al monotributista trajo el aviso de la leyenda y la del Responsable Inscripto inventado, la alerta de CUIT inexistente. Ninguna habla de habilitación pendiente. Anotado 2026-12-31.
- [x] ARCA no rechazó al emisor. 2026-12-31.

### 15.c Primera emisión real

Con tu visto bueno escrito del 2026-12-31, la facturación real queda abierta para Responsables Inscriptos. Lo que te toca es acompañar la primera emisión. La Factura B se puede emitir enseguida; la Factura A, recién cuando la cuenta indique en **Configuración → Fiscal** qué Factura A le habilitó ARCA.

- [ ] Acordá un momento con la primera cuenta y acompañá la emisión.
- [ ] Primero **una Factura B** chica y real. Verificá el CAE con «Verificar en ARCA» y escaneá el QR.
- [ ] Después **una Factura A** a un cliente Responsable Inscripto conocido. Mismas verificaciones.
- [ ] Avisale que las ventas viejas sin facturar salen con la fecha del día en que se emiten.
- [ ] Recordale que la app **todavía no hace notas de crédito**: una factura mal hecha se anula en ARCA, «Comprobantes en línea».

## 16. `fiscal-config-rol-guard` — prueba real con un segundo usuario (change completo, en producción)

La configuración fiscal (perfil y puntos de venta) pasa a ser sólo del dueño y del administrador. Hoy todos los miembros con rol son dueños, así que nadie nota el cambio; la prueba necesita un segundo usuario.

- [ ] En una cuenta de prueba, invitar a un segundo usuario con rol **Vendedor** (o Cajero) desde Configuración → Equipo.
- [ ] Entrar como ese usuario a **Configuración → Fiscal**: se ve todo, con el aviso «Sólo el dueño o un administrador pueden cambiar la configuración fiscal», los campos deshabilitados y sin botones de guardar, agregar ni desactivar puntos de venta.
- [ ] Como ese usuario, en una venta sin datos fiscales completos, el aviso dice «Pedile al dueño o a un administrador que complete la configuración fiscal».
- [ ] Entrar como dueño: guardar el perfil y dar de alta y de baja un punto de venta funciona igual que antes.

- [ ] (Entrega B) Con el usuario **Vendedor**: en `/ventas`, facturar una venta sin comprobante funciona. Si podés sumar un usuario con rol **Depósito** o **Contable**: no ve la acción «Facturar» en `/ventas` ni en `/ventas/ordenes`.

- [x] (Entrega C2, 2027-01-01) Como dueño, guardar el perfil fiscal con el backend nuevo: hecho, nombre de fantasía y condición frente al IVA, dos veces cada uno.
- [ ] (Entrega C3) Como dueño, guardar una vez más el perfil fiscal (por ejemplo el nombre de fantasía) ahora que la tabla sólo se escribe por su función. Si falla, avisar: hay rollback preparado.
- [ ] (Entrega C4) Cambiar sólo los datos para imprimir y comprobar que el ambiente y el CUIT siguen como estaban.
- [ ] (Entrega B, pendiente de antes) Emitir una Factura C de prueba en homologación con la cuenta de pruebas, cuando vuelva el servicio de homologación de ARCA.

Si algo de esto falla, avisame con la pantalla y el rol del usuario.

## 17. `receptor-condiciones-iva-restantes` — aprobar la propuesta (governance CRÍTICO)

ARCA admite once condiciones de IVA para un cliente y la app ofrece cuatro. La propuesta suma tres: **Monotributista social**, **Monotributo trabajador independiente promovido** e **IVA no alcanzado**. No cambia ningún cliente cargado ni ninguna factura emitida, y tus Facturas C a los clientes de hoy salen igual. Detalle: `openspec/changes/receptor-condiciones-iva-restantes/proposal.md`. No se escribe código hasta tu respuesta.

- [x] Aprobar la propuesta y responder. **Aprobada el 2026-12-31 con las seis por la recomendada** («sí lo apruebo, dale con las recomendadas»):
  1. **Qué condiciones se suman.** Recomendada: esas tres. Quedan afuera los clientes del exterior, los no categorizados y los de Tierra del Fuego, porque tienen reglas que la app no cumple.
  2. **Si la Factura A a los dos tipos nuevos de monotributista lleva la leyenda del crédito fiscal.** Recomendada: sí, la misma de hoy.
  3. **Cómo se informa su CUIT en la Factura C.** Recomendada: como CUIT.
  4. **Si los proveedores tienen las mismas opciones.** Recomendada: sí.
  5. **Qué prueba alcanza antes de mostrarlas.** Recomendada: comparar las listas con ARCA y emitir una factura de prueba por cada condición nueva.
  6. **Cuándo se hace.** Recomendada: después de abrir la Factura A en producción.
- [ ] Preguntarle al contador:
  1. ¿La Factura A a un Monotributista Social y a un Promovido lleva la misma leyenda que la de cualquier monotributista?
  2. ¿Un consorcio de propietarios es «IVA no alcanzado» o «exento»?
  3. ¿En la factura a un no alcanzado alcanza con «IVA No Alcanzado», o tiene que decir «NO RESPONSABLE IVA»?
  4. ¿Hay que hacer algo con facturas ya emitidas a clientes informados con otra condición?

Mientras tanto, a un Monotributista Social cargalo como «Monotributista»: la letra y la leyenda salen bien.

## 18. Datos reales en el repositorio público — lo que queda por decidir (PRs #734, #737, #738)

El repositorio es público. Se quitaron los datos de clientes de la documentación, de las reglas de los agentes y de los tests, y una guardia de CI frena que vuelva a entrar un correo real. Quedan dos cosas que sólo vos podés decidir o hacer:

- [ ] **Capturas de evidencia de `documentos-marca-empresa`** (113 archivos entre imágenes, PDF y páginas de prueba, en la carpeta `evidence/screenshots/` del change archivado). No se pueden redactar como un texto. Opciones: (a) borrar la carpeta y dejar una nota de qué mostraba (recomendada); (b) dejarla como está. Decime cuál y lo hago.
- [ ] **Volver obligatorio el check nuevo.** En GitHub → *Settings → Rules → Rulesets* → la regla `validate kpi rule`, que hoy exige `validate-kpis`: sumá **`Sin correos reales en tests ni documentación`**. Sin eso la guardia queda en rojo pero no impide el merge.

Lo que ningún PR limpia: las migraciones ya aplicadas, que no se editan, y el historial de git, que conserva las versiones anteriores de todos los archivos (también las capturas, si se borran). Cerrarlo del todo es volver privado el repositorio (*Settings → General → Danger Zone → Change repository visibility*) o reescribir el historial; las dos son decisiones tuyas. Con el repositorio privado, los minutos de GitHub Actions dejan de ser ilimitados.

## Registro de la corrida autónoma del 2026-11-04 (lo que hizo el agente)

Se completa a medida que se mergea cada PR. Orden pactado: changes de a uno, siempre con la opción recomendada en cada OQ.

| Hora (UTC) | Qué | PR | Estado |
|---|---|---|---|
| 17:48 | Propose `edicion-operaciones-con-dinero` mergeado (las 6 OQs se resuelven por su opción recomendada, según tu indicación) | #644 | mergeado |
| 18:25 | Pin de la CLI de Supabase a 2.105.0 (la 3.0.0 rechaza `[inbucket]` y rompió playwright y el deploy) | #658 | mergeado |
| 18:25 | Este documento vivo de pendientes manuales | #657 | mergeado |
| 18:35 | Fix: el temporizador de descarga de `lib/excel.ts` no sobrevive a jsdom (flake de vitest en la CI de #654) | #656 | mergeado |
| 18:43 | `fix/importador-productos-stock-apertura`: el stock del archivo es de apertura, no pisa el saldo vivo (R1 de la auditoría de stock; migración `20261086000001`) | #645 | mergeado |
| 18:58 | `fix/stock-edicion-sucursal-y-piso`: editar valida el stock por sucursal, el piso deja un solo movimiento (R2/R4/R5; migración `20261087000001`; va antes del change por diseño) | #646 | mergeado |
| 19:40 | `edicion-operaciones-con-dinero` tanda A (huella neta, aging, consumidor contable; migración `20261088000001`; sin superficie: nada que probar a mano) | #659 | mergeado |
| 02:20 (5-nov) | `edicion-operaciones-con-dinero` tanda B (edición con dinero; migración `20261089000001`; sin superficie nueva: la ve la tanda C) | #660 | mergeado |
| 04:17 (5-nov) | `edicion-operaciones-con-dinero` tanda C (superficie: formularios de edición con dinero, diálogo del plan, historial de cambios; sin migración) | #661 | mergeado |
| 04:33 (5-nov) | Archive `edicion-operaciones-con-dinero` (specs sincronizadas, change cerrado) | #662 | mergeado |
| 04:52 (5-nov) | Propose v31-ia-ratelimit-budget (H-11: cuota y techo de costo del OCR) | #663 | mergeado |
| 06:04 (5-nov) | Apply v31-ia-ratelimit-budget (cuota mensual + ráfaga + techo por llamada del OCR; migración 20261090000001) | #664 | mergeado (07:00, 5-nov) |
| 07:05 (5-nov) | Archive v31-ia-ratelimit-budget (specs sincronizadas, change cerrado) | #665 | en revisión |
| 14:30 UTC (5-nov) | Fix: el temporizador del lector de código de barras no sobrevive al desmontaje (flake de vitest, chip del 17-10) | #670 | en revisión |
| 15:10 UTC (5-nov) | Fix: fecha real en el historial de compras del cliente (doble corrimiento de zona) + enlace a la venta | #674 (reemplaza al #672) | en revisión |
| 07:17 (5-nov) | Propose v31-money-integration-tests (H-34: tier de integración real contra Postgres en CI; todas las OQs por la recomendada) | #666 | en revisión |
| 08:20 UTC (5-nov) | Apply v31-money-integration-tests (tier de integración real contra Postgres en KPI_Validation + 33 gates de dinero estrictos; sin migración) | #667 | mergeado 08:41 |
| 08:52 UTC (5-nov) | Archive v31-money-integration-tests (spec integration-test-tier sincronizada, change cerrado) | #669 | en revisión |
| 14:48 UTC (5-nov) | Propose v31-document-lines-consistency (H-15: retiro del flag y la rama legacy, backfill de 6 documentos sin línea, invariante de líneas; OQs por la recomendada) | #671 | mergeado |
| 15:20 UTC (5-nov) | Feature: saldo según libro al elegir una cuenta en /banco (saldo inicial + movimientos, como caja) | #673 | en revisión |
| 16:30 UTC (5-nov) | Apply v31-document-lines-consistency (retiro del flag y la rama legacy, línea de servicio, backfill de 6 documentos y 79 líneas, name_snapshot NOT NULL, fix doble conteo en clientes; migración 20261091000001) | #675 | mergeado 16:20 |
| 16:45 UTC (5-nov) | Archive v31-document-lines-consistency (spec sale-line-items sincronizada, change cerrado) | #676 | en revisión |
| 16:55 UTC (5-nov) | Propose mp-cuota-acreditacion-resiliente (cobro mensual de suscripción sin depender de la notificación de la cuota: barrido horario + acelerador en el webhook `payment`; OQs por la recomendada, apply bloqueado a sign-off — governance CRÍTICO) | #677 | mergeado |
| 18:45 UTC (5-nov) | Apply mp-cuota-acreditacion-resiliente (núcleo único de reconciliación, barrido horario `pg_cron` + endpoint de máquina, acelerador en el webhook `payment`, lock por preapproval, logging INFO, dos columnas en `/admin/pagos/ambiguas`; migración 20261092000001; sign-off del PO 5-nov) | #678 | mergeado 22:10 UTC |
| 5-nov (tras #678) | Archive mp-cuota-acreditacion-resiliente (specs `payment-webhook` y `subscription-lifecycle` sincronizadas, change cerrado; humo real del cobro 2026-12-04 pendiente, §8) | #680 | en revisión |
| 22:25 UTC (5-nov) | Propose productos-padre-variantes (alta diferenciada padre/simple, padre sin precio/costo con CHECK, corrección de unidad de la familia sin convertir, precios en lote con vista previa, sugerencia costo × 1,5; migración reservada 20261093000001; OQs por la recomendada) | #679 | en revisión |
| 00:25 UTC (6-nov) | Apply tanda A productos-padre-variantes (padre sin precio/costo con CHECK, corrección de unidad de la familia sin convertir, precios en lote con vista previa; DB + backend, sin cambio visible; migración 20261093000001) | #681 | mergeado |
| 23:10 ART (5-nov) | Apply tanda B productos-padre-variantes (frontend: paso «¿Qué querés crear?», formularios de padre / simple / variante, sugerencia costo × 1,5, «Corregir unidad» con vista previa, «Modificar precios» en lote; sin migración; pasada visual en 4 combinaciones) | #683 | mergeado |
| 23:30 ART (5-nov) | Fix ad-hoc: al cambiar de negocio, Ventas y Stock mostraban la cuenta anterior (cache cargada con el token viejo; resincroniza antes de descartar; sin migración) | #682 | mergeado |
| 23:59 ART (5-nov) | Archive productos-padre-variantes (specs `product-variants` y `product-bulk-pricing` nuevas; `units-of-measure`, `product-sku`, `product-category` modificadas; change cerrado) | #684 | mergeado |
| 00:45 ART (6-nov) | Fix ad-hoc, 2ª ronda: «Sin sucursal disponible» y caja cerrada al cambiar de negocio (el descarte de caché corría antes del commit de React; ahora va en un efecto; sin migración). Recargar la página antes de probar | #685 | mergeado |
| 01:15 ART (6-nov) | Demo real de `multiusuario-operativo` PASÓ (7/7, segundo usuario real; `Enforce single session per user` activado por el PO) — sólo docs | PR de docs | mergeado |
| 01:40 ART (6-nov) | Humos §2: 5/6 PASARON; `stock-movimientos-sucursal-origen` falló por panel sin sucursal → fix ad-hoc `stock-movimientos-sucursal-visible` (sucursal por movimiento + columna CSV; sin migración) | #688 | en revisión |
| 12:21 ART (6-nov) | Propose invitaciones-hardening (token de invitación sólo como hash, `account_invitations` sólo por RPC, token fuera del path de la API (la URL pública se conserva por decisión del PO), estado de entrega del email en `/organizacion/invitar`; migración reservada 20261094000001; OQs por la recomendada, sign-off del PO «dale hacelo»). Docs: §3 decisiones del PO (usuario-redactado queda en gratis; candidatos de seguridad → este change), §4 externos confirmados por el PO, §5 humo de `edicion-operaciones-con-dinero` PASÓ 5/5, §2 `stock-movimientos-sucursal-origen` PASÓ tras #688 | PR propose | en revisión |
| 13:05 ART (6-nov) | Explore `mejora-ia`: inventario de las funciones de IA, causas de por qué el Copilot exige preguntas específicas, opciones de modelo con costo y plan en 3 changes (`openspec/explore/2026-11-06-mejora-ia.md`; sólo análisis) | #690 | en revisión |
| 13:30 ART (6-nov) | Propose tablero-explicable (Tablero: gráfico de ventas con rango 7/30/90/personalizado y comparación desde la fuente canónica; las 9 tarjetas KPI abren «de dónde sale» con cruz; campana con descartar / ir a la alerta / cierre solo / marcar todas; Resumen IA con carga visible, error legible y sin gastar cuota por visita —el fix del campo va en el PR ad-hoc del orquestador—; 100 % frontend, sin migración; OQs por la recomendada) | PR propose | en revisión |
| 17:10 ART (6-nov) | Humo real de `productos-padre-variantes` (§9) PASÓ 4/4 — sólo docs | PR de docs | mergeado |
| 16:17 ART (6-nov) | Propose `ia-copilot-v2` (change 1 del explore `mejora-ia`): Edge Function `ai-copilot` con herramientas de sólo lectura sobre las RPCs canónicas, prompt de asistente con la fecha de hoy, memoria corta, modelo por variable (`gpt-6.1-terra` sujeto a verificación con la clave real), cuota con reserva y ráfaga de 5/min, valoración «me sirvió / no» en `ai_feedback` (reutilizable por los insights), registro de conversaciones arreglado (el guardado fallaba por RLS desde junio) y ~40 evals; migración reservada `20261095000001`; OQs por la recomendada. Docs: §7 regla de `main` con `validate-kpis` hecha por el PO | PR propose | en revisión |
| 13:30 ART (6-nov) | Apply invitaciones-hardening (DB + backend + frontend: token sólo como hash y rotado por envío, `account_invitations` sólo por RPC con gate de ataque real, `POST /invitations/preview` y `/accept` con el token en el cuerpo, estado de entrega del email en `/organizacion/invitar`; migración 20261094000001; la URL pública se conserva). Humo real del PO pendiente, §10 | #696 | en revisión |
| 18:30 ART (6-nov) | Archive invitaciones-hardening (spec `account-invitation-flow` sincronizada; CLAUDE.md ítem 43 y 341 migraciones; verificado en prod sólo SELECT). Humo real del PO sigue pendiente, §10 | PR de archive | en revisión |
| 15:10 ART (6-nov) | Apply A `ia-copilot-v2` (migración `20261095000001`: `ai_feedback`, `rpc_set_ai_feedback`, reserva `queries` con ráfaga de 5, columnas del registro; Edge Function `ai-copilot` con 12 herramientas de lectura; 40 evals). Sin cambio visible. Pendiente tuyo con la clave: §12 | PR de la tanda A | en revisión |
| 15:10 ART (6-nov) | Apply `tablero-explicable` (gráfico con rango y comparación, 9 tarjetas «de dónde sale», campana accionable, Resumen IA con estados y tope; sin migración; humo del PO en §11) | PR de apply | en revisión |
| 19:30 ART (6-nov) | Archive tablero-explicable (specs `dashboard-kpi-summary` y `in-app-notifications` sincronizadas; CLAUDE.md ítem 44; sin migración). Humo real del PO sigue pendiente, §11 | PR de archive | en revisión |
| 18:51 ART (6-nov) | Apply B `ia-copilot-v2` (frontend: `/copiloto-ia` sobre la Edge Function `ai-copilot` con sugerencias, «Miré: …», valoración, contador de cuota y estados legibles; retiro de la ruta de Next, `buildBusinessSnapshot` y `aiCopilotService`; arnés y 28 pruebas visuales). Pendiente tuyo: humo de la pantalla en §12 | PR de la tanda B | en revisión |
| 22:50 ART (6-nov) | Archive ia-copilot-v2 (5 specs sincronizadas: `ai-copilot` y `ai-feedback` nuevas; CLAUDE.md ítem 45, 342 migraciones y 13 Edge Functions; verificado en prod sólo SELECT). Siguen pendientes tuyos, §12: modelos y evals con la clave real, humo de `/copiloto-ia` | PR de archive | en revisión |
| 00:20 ART (7-nov) | Fix ad-hoc `copilot-modelo-verificado`: task 0 corrida por el PO; default `gpt-5-mini`, familia 6 fuera, salto ante «tools not supported» (sin migración) | PR de fix | en revisión |
