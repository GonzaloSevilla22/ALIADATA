## Context

Governance **CRÍTICO**. Código leído el 2026-12-31 sobre `main` en `7bf7b51e`. Las mediciones de producción son conteos y catálogo, de sólo lectura (`evidence/medicion-prod-2026-12-31.md`).

### Cómo se usa hoy el ticket

`WSFEAdapter._get_wsaa_token` consulta `self._ticket_cache`. Con `None` hace un `loginCms` siempre. Lo llaman dos caminos: `request_cae` (emisión) y `_consultar_fecompconsultar` (reconciliación y backfill de fechas).

| Punto que arma el adapter | Caché |
|---|---|
| `routers/fiscal.py`, `POST /fiscal/documents/process-pending-cron`: único camino de emisión | No la pasa |
| `fiscal_profile_service.py`, rama `adapter is None` de `process_all_pending_documents`: sin callers, el cron siempre pasa el adapter | No la pasa |
| `scripts/backfill_fecha_comprobante.py` | No la pasa |

### Dos tablas, ninguna en uso

| | `wsaa_access_tickets` (C-31) | `platform_wsaa_tickets` (v22) |
|---|---|---|
| Modelo | Certificado por cuenta, retirado | Delegación, el vigente |
| Clave | `(account_id, cuit, ambiente)` | `(ambiente)` |
| Clase que la usa | `PostgresTicketCache`, sin instanciar | `PlatformPostgresTicketCache`, **nunca escrita** |
| `token` y `sign` | En claro | En claro |
| Filas insertadas en su historia | 0 | 0 |

En las dos: RLS activa, dueño `postgres`; `authenticated` y `service_role` tienen todos los privilegios de tabla y `anon` conserva `SELECT`. `TRUNCATE` no pasa por la RLS. El ACL por defecto del esquema concede lo mismo a cualquier tabla nueva.

### Orden de una emisión

```
ticket → FECompUltimoAutorizado → marca previa → FECAESolicitar → guardar CAE
         (sólo lectura)           (commit)       (irreversible)
```

### Qué dice ARCA

Las dos fuentes son los manuales oficiales, leídos el 2026-12-31.

- **Ventana de rechazo** ([Manual del Desarrollador de WSAA](https://www.afip.gob.ar/ws/WSAA/WSAAmanualDev.pdf), publicación 20.2.19, §10.6): con un ticket vigente, WSAA puede rechazar otro pedido dentro de 10 minutos en testing y 2 minutos en producción; los valores cambian sin aviso. Recomienda reutilizar el ticket mientras dure.
- **El ticket lleva la lista de CUIT representados** (ídem, §6.3): el token es un XML en base64 con un nodo `relations`.
- **Códigos de ticket no válido** ([Manual de WSFEv1](https://www.afip.gob.ar/fe/ayuda/documentos/wsfev1-COMPG.pdf), §1.5): `600` (token y firma no se corresponden, usuario no autorizado) y `601` (CUIT representada no incluida en el token). Un ejemplo del mismo manual devuelve la CUIT ausente de la lista de relaciones con el **600**. Hay que tratar los dos.

De lo segundo sale el riesgo principal: un ticket guardado **antes** de que una cuenta acepte la delegación no la incluye. Reutilizarlo sin más la dejaría sin facturar hasta 12 horas, y el comprobante agotaría sus 10 intentos en unas cinco horas y media y quedaría `rejected`. Hoy no pasa porque cada comprobante ingresa de nuevo.

No está verificado que un ingreso nuevo traiga la relación apenas se acepta. Una [guía de terceros](https://yo-facturo.com/dev/errores-arca/600-delegacion/) cuenta un caso en que no la trajo. Eso no depende de la caché: hoy pasa lo mismo.

### Restricciones

- El backend no usa `service_role` ni `supabase-py` para datos. `get_service_conn` entrega una conexión `postgres` en autocommit.
- El lease de `claim_pending` dura 300 s. El peor caso actual es 175 s, fijado por un test.
- Render publica el backend en alrededor de un minuto; la migración llega minutos después, o antes.

## Goals / Non-Goals

**Goals:**

- Un ingreso a WSAA por ambiente mientras el ticket dure, en vez de uno por comprobante.
- Que ningún comprobante termine distinto de como terminaría con un ingreso nuevo.
- Que el ticket no lo pueda leer nadie que hoy no pueda facturar.
- Que cada entrega sea segura en cualquier orden de despliegue.

**Non-Goals:**

- `zeep` sincrónico y el corte de 5 s de `pg_net` (`fiscal-cron-timeout-5s`).
- Cambiar backoff, tope de intentos o lease.
- Abrir producción para Responsables Inscriptos (PR C de `factura-a-b-responsable-inscripto`).
- Corregir el mensaje de delegación faltante (hallazgo lateral 1).

## Decisions

### D1 — La caché nunca cambia el resultado

Un comprobante procesado con un ticket guardado termina igual que con un ingreso nuevo. De ahí se deriva el resto: ante una duda sobre el ticket se ingresa de nuevo (D6, D7), ante una falla de la caché se la ignora (D8) y la irreversibilidad del envío no se toca (D7).

Tampoco hace **más** ingresos que hoy: a lo sumo uno por invocación.

### D2 — Una fila por ambiente, servicio y representante

La tabla es `platform_wsaa_tickets`. La clave primaria pasa a `(ambiente, servicio, cuit_representante)`, uno a uno con la clave que ya arma el adapter, `{cuit_del_representante}:wsfe:{ambiente}`. Se reconcilia a favor del adapter: el `account_id` del docstring viejo pertenece al certificado por cuenta.

- **El servicio entra en la clave** aunque hoy sólo exista `wsfe`: ARCA emite cada ticket para un servicio. Un `CHECK` lo limita a `wsfe` hasta que haya otro.
- **El CUIT entra** para que cambiar de representante no encuentre el ticket del anterior. Se normaliza a once dígitos al armar la clave: `AFIP_PLATFORM_CUIT` admite guiones, y con ellos el `CHECK` rechazaría cada guardado y la caché quedaría inerte sin que nadie lo note.

Columnas: las tres de la clave, `ticket_cifrado bytea`, `expires_at`, `updated_at`. Se van `token`, `sign` y el índice por vencimiento, inútil con una fila por ambiente. `CHECK (expires_at <= updated_at + interval '24 hours')`: una fila con vencimiento absurdo no puede bloquear el reemplazo para siempre (D9).

Se altera la tabla en vez de recrearla, para no volver a recibir el ACL por defecto.

`wsaa_access_tickets` y `PostgresTicketCache` se eliminan (OQ-1).

*Alternativas descartadas:* usar `wsaa_access_tickets` (un ingreso por cuenta para un ticket que es uno solo); Redis (suma un segundo lugar con el secreto y no aporta nada a una lectura por comprobante); memoria del proceso (se pierde en cada reinicio de Render, justo cuando WSAA rechaza el ingreso siguiente).

### D3 — Acceso por asyncpg, con un puerto asíncrono

| Pieza | Responsabilidad |
|---|---|
| `repositories/platform_wsaa_ticket_repository.py` (nuevo) | Dos consultas sobre `public.platform_wsaa_tickets`: leer una fila, guardar una fila. Bytes cifrados, sin saber qué contienen |
| `services/fiscal/platform_ticket_cache.py` (nuevo) | Implementa el puerto: ambientes habilitados (D11), cifrado (D5), cota de tiempo y fallo abierto (D8) |
| `services/fiscal/ticket_cache_port.py` | `async get(key)` y `async set(key, ticket)` con un `WsaaTicket(token, sign, expires_at)` inmutable cuyo `repr` no muestra los secretos |
| `services/fiscal/wsfe_adapter.py` | Política: cuándo un ticket sirve (D6) y cuándo se renueva (D7) |

`build_cae_adapter_from_settings(conn)` recibe la conexión como argumento **obligatorio** y arma la caché. Es el único constructor para producción: llamarlo sin conexión es un error inmediato, no una caché apagada en silencio. La rama `adapter is None` de `process_all_pending_documents`, sin callers, se elimina y `adapter` pasa a ser obligatorio; quedan dos puntos.

Un candado de test recorre `backend/` (sin tests) y falla si alguien instancia `WSFEAdapter` o llama a `build_cae_adapter` fuera de la factory.

**Migran en el mismo PR** por el cambio a asíncrono: `test_wsfe_ta_cache.py` (`FakeTicketCache`), `test_platform_credential_by_environment.py` (`_MemoryCache`), `test_c22_v22_wsfe_adapter_delegation.py` (cinco `MagicMock` como caché) y `test_c31_wsfe_homologacion_wiring.py` (uno).

El script de backfill también usa la caché. Su ensayo sigue sin tocar comprobantes, pero puede guardar un ticket: hay que corregir su docstring, que promete no escribir en la base.

### D4 — Nadie salvo el dueño (OQ-2)

`REVOKE ALL` a `PUBLIC`, `anon`, `authenticated` y `service_role`. RLS activa, cero policies. Ninguna función ni vista de acceso.

El PO pidió «sólo el rol de servicio». El relay no entra por `service_role`, que es el rol de la API REST y las Edge Functions: entra como `postgres`, dueño de la tabla.

**Gate SQL** `test_platform_wsaa_tickets_cerrada.sql`:

1. Ningún beneficiario distinto del dueño en el ACL de tabla (`aclexplode`) ni en el de columna. Enumerar beneficiarios y no privilegios cubre `TRUNCATE`, `REFERENCES`, `TRIGGER`, `MAINTAIN` y los que agregue Postgres.
2. RLS activa, cero policies, fuera de toda publicación.
3. Ninguna vista depende de la tabla y ninguna función ejecutable por roles de aplicación la nombra.
4. Comportamiento: con `SET LOCAL ROLE` a `anon`, `authenticated` y `service_role`, leer, insertar, actualizar, borrar y truncar fallan con `42501`.
5. Control negativo: dentro de un savepoint se repone un privilegio y la verificación tiene que detectarlo.
6. `wsaa_access_tickets` no existe.

**Deuda que se anota:** el Paso 3 pendiente de `v31-tenancy-pool-rls` (rol de login del backend sin `BYPASSRLS`) va a necesitar un `GRANT` explícito y una policy para ese rol. El gate lo va a frenar, que es lo correcto. Sin ese permiso la caché falla abierta: no se corta la emisión.

### D5 — Ticket cifrado con una clave derivada (OQ-3)

Quien lee la base hoy no puede facturar: la clave privada vive sólo en el backend. Un ticket en claro rompería esa separación durante 12 horas renovables. La RLS no alcanza: las herramientas de lectura con `BYPASSRLS` y los respaldos la ignoran.

- **Clave:** HKDF-SHA256 sobre la clave privada del representante de **ese** ambiente (DER normalizado), con `info` propio de este uso, versión, ambiente, servicio y CUIT.
- **Cifrado:** AES-256-GCM, nonce aleatorio de 96 bits por guardado, identidad de la fila como dato asociado. Formato con byte de versión.
- **Contenido:** token, sign y vencimiento. Al leer manda el vencimiento de adentro; si no coincide con el de la columna, la fila es ilegible.

Consecuencias: un ticket de un ambiente no se descifra con la credencial del otro (D17 por construcción) ni copiado a otra fila; rotar la clave privada invalida lo guardado sin ningún paso manual.

**Qué no cubre:** quien tiene las variables del backend ya tiene la clave privada.

*Alternativas:* variable nueva (un secreto más para cargar y rotar, y si falta la caché queda apagada); en claro (ver arriba); Supabase Vault (descifra dentro de la base: quien puede consultar la vista descifrada lee el ticket).

### D6 — Vigencia: margen de refresco y piso

La vigencia es el `expirationTime` que devuelve WSAA. Hoy, si no se puede leer, el código supone 12 horas. Pasa a «desconocida»: ese ticket se usa en la llamada en curso y **no se guarda**. Lo mismo si viene sin huso horario.

| Le queda | Qué se hace |
|---|---|
| Más de 30 minutos | Se usa |
| Entre 10 y 30 minutos | Se ingresa de nuevo. Si el ingreso falla **por cualquier motivo**, se usa el guardado |
| 10 minutos o menos | No se usa nunca |

El piso es mayor que el lease (300 s) y que el peor caso (D10): un ticket no puede vencer entre la consulta y el envío.

Siempre que un ingreso falla se relee la caché **una vez**, porque otro proceso pudo haber guardado el suyo: es la explicación más probable del rechazo por ticket vigente. La regla no mira el texto del error, así que no depende de cómo lo redacte ARCA.

`require_configured(ambiente)` sigue **antes** de la caché: quitar el juego de credenciales de un ambiente corta la emisión aunque haya un ticket guardado.

### D7 — Ticket rechazado: una renovación, sólo en consultas

Se dispara con los códigos **600 o 601** en el cuerpo de la respuesta y sólo si el ticket **vino de la caché**.

| Llamada | ¿Renueva y reintenta? |
|---|---|
| `FECompUltimoAutorizado` en la emisión (antes de la marca) | Sí, una vez |
| `FECompConsultar` en la reconciliación | Sí, una vez |
| `FECompUltimoAutorizado` como cross-check del 602 | Sí, si no se usó antes en la misma invocación |
| **`FECAESolicitar`** | **Nunca** |

- **Por qué nunca en el envío.** Después de la marca rige lo de siempre: congelar o reconciliar. Estructuralmente, `FECAESolicitar` sale con el mismo ticket que ARCA acaba de aceptar en la llamada anterior de la misma invocación.
- **Renovar es ingresar primero y pisar después.** El guardado no se borra: puede ser bueno para las demás cuentas. No hace falta ningún borrado en todo el diseño.
- **Si el ingreso falla**, se relee la caché: con un ticket distinto del rechazado se reintenta con ése; si no, sale el error de siempre, con el mismo destino que hoy.
- **Un solo ingreso por invocación.** Si ya se ingresó por el margen de refresco, un 600 posterior no dispara otro.
- **El ticket nuevo también es rechazado:** la delegación falta de verdad. Reintento con backoff, como hoy.

Una cuenta recién delegada paga a lo sumo un ingreso y una consulta de más. Una cuenta sin delegación hace un ingreso por intento, igual que hoy.

*Alternativas descartadas:*
- **Mirar la lista de relaciones del token antes de usarlo.** Ahorra una llamada, pero ata la emisión a un formato que el manual sólo muestra como ejemplo. La autoridad es ARCA.
- **Borrar el ticket ante el 600.** Una cuenta sin delegar le quitaría el ticket a todas, y dentro de la ventana de WSAA nadie podría reponerlo.
- **Limitar la renovación a una por ambiente y por tick.** Exige estado compartido entre comprobantes y, si el guardado viene fallando, demora a una cuenta recién delegada detrás de otra que no lo está. Con el límite por invocación ya no se ingresa más que hoy.

### D8 — La caché falla abierta

Tabla o columna inexistente, falta de privilegio, demora, fila ilegible, descifrado fallido: se registra el **tipo** de error, sin el ticket, y se sigue con un ingreso directo.

- Cada consulta lleva una cota de **2 segundos**.
- **Ninguna operación de la caché ocurre entre la marca previa y el guardado del CAE.** Comparte conexión con el relay: si una consulta cortada la dejara inservible, fallaría la escritura de la marca y el comprobante no saldría. En la reconciliación ocurre antes de guardar el resultado, y la marca ya está puesta.

### D9 — Concurrencia sin candado

Dos procesos sin ticket ingresan a la vez. WSAA acepta uno y puede rechazar al otro; el rechazado relee (D6). En el peor caso reintenta en un minuto, como hoy.

Guardado: `INSERT … ON CONFLICT DO UPDATE … WHERE` el vencimiento nuevo es igual o posterior al guardado. Un ticket más viejo no pisa a uno más nuevo.

Alcanza hoy: una instancia, y `zeep` bloquea el event loop. Sigue siendo seguro con varias, o durante el solapamiento de un deploy, porque no depende de exclusión mutua: dos ingresos aceptados dan dos tickets válidos.

*Alternativa descartada:* advisory lock. Retiene una conexión durante una llamada SOAP de hasta 65 s, y con el pooler en modo transacción exige una transacción abierta todo ese tiempo.

### D10 — Presupuesto de tiempo

| Peor caso | Clientes SOAP (20 s) | Operaciones (45 s) | Caché (2 s) | Total |
|---|---|---|---|---|
| Hoy | 2 | 3 | — | 175 s |
| Emisión, ticket rechazado y renovado | 2 | 4 | 2 | **224 s** |
| Reconciliación, ídem, con cross-check | 2 | 4 | 2 | **224 s** |

Quedan 76 s contra el lease (hoy 125 s). El cliente de WSFEv1 se construye una vez y se reutiliza en el reintento. Sin la cota de un solo ingreso por invocación, el total se acercaría al lease.

`test_presupuesto_total_peor_caso_queda_bajo_el_lease` pasa a 2 clientes, 4 operaciones y 2 consultas, y otro test **cuenta** las llamadas reales en cada rama: si alguien agrega una, falla.

### D11 — Etapas y corte de emergencia (OQ-4)

`AFIP_TA_CACHE_AMBIENTES`, lista de ambientes separados por coma. El valor por defecto vive en el código: `homologacion` en la Entrega B, `homologacion,produccion` en la C. En Render **no se define**, salvo para cortar: `ninguno` la apaga con un reinicio, sin revertir código. Un nombre desconocido se ignora con una advertencia; nunca habilita ni impide el arranque.

En un ambiente apagado la caché no lee ni guarda, y el comportamiento es el de hoy.

**Retiro:** 30 días después de la Entrega C sin haberla usado, se quita del código. Es condición para archivar el change: el proyecto ya tiene palancas que quedaron para siempre.

### D12 — Rastro sin secretos

- `token` y `sign` fuera de `repr`, logs, excepciones y `last_error`. Un test recorre los caminos de error con valores centinela.
- En cada ingreso nuevo, un INFO con ambiente, motivo (sin ticket, por vencer, rechazado), vencimiento y **cantidad** de relaciones del ticket, sin ningún CUIT. Si el token no se puede interpretar, no se informa la cantidad y nada más cambia.
- La verificación en producción es SQL de sólo lectura: `ambiente`, `servicio`, `expires_at`, `updated_at`. Un `updated_at` que no cambia mientras se autorizan comprobantes prueba el reúso.

### D13 — Orden de despliegue y convivencia

| Entrega | Base nueva, backend viejo | Backend nuevo, base vieja |
|---|---|---|
| A (sólo migración) | El backend viejo no consulta ninguna de las dos tablas | No aplica |
| B (sólo backend) | Es el estado después de A | `ticket_cifrado` no existe: la consulta falla, D8 ingresa directo y no guarda nada |
| C (sólo el valor por defecto) | No aplica | No aplica |

B se mergea con A verificada en producción, pero no depende de eso para ser segura. En la migración los `REVOKE` van primero: en ningún momento hay una columna utilizable con la tabla abierta.

**Con los otros changes activos:**
- `fiscal-config-rol-guard`: su Entrega A toca `routers/fiscal.py`, `fiscal_profile_service.py` y quita `_read_cert_from_storage` de `wsfe_adapter.py`; tiene reservada la migración `20261100000001`. Va primero; la Entrega B de este change se rebasa.
- `factura-a-b-responsable-inscripto`: su PR C y la 11.0c tocan `cae_relay_processor.py` y el repository de comprobantes, que acá no se modifican. Sin orden obligatorio. No conviene abrir los dos en producción el mismo día.
- Los dos agregan gates a `KPI_Validation.yml` y a la lista `MONEY_GATES`: conflicto textual, se rebasa.

### D14 — Verificación

1. **Gate SQL** de D4.
2. **Unitarios del adapter:** cada fila de las tablas de D6 y D7; las cuatro combinaciones de juegos configurados por los dos ambientes; conteo de llamadas (D10).
3. **Unitarios de la caché:** ida y vuelta, ambiente cruzado, fila copiada, clave rotada, vencimiento alterado, cada falla de D8.
4. **Reglas intactas:** un 600 en `FECAESolicitar` congela y no reenvía; con marca viva nunca se llama a `request_cae`; el stub no toca la caché; la marca queda guardada antes del envío también después de una renovación.
5. **Integración contra Postgres real:** el SQL del repository, «gana el vencimiento más tardío», y un tick completo con WSAA y WSFEv1 simulados: dos comprobantes de cuentas distintas, un ingreso.
6. **Homologación** con la cuenta de pruebas, y **producción** con SQL de sólo lectura.

## Risks / Trade-offs

- **[Un ticket guardado antes de una delegación deja a la cuenta sin facturar]** → D7. Está documentado que la lista viaja en el ticket; no está verificado cuánto tarda ARCA en reflejar una relación nueva, y eso es igual con o sin caché. El log con la cantidad de relaciones permite verlo en homologación.
- **[ARCA rechaza el ticket con un código distinto de 600 o 601]** → El comprobante reintenta con el mismo ticket hasta que entre en el margen de refresco. Señal: varios comprobantes con el mismo código en `last_error`. Salida: `AFIP_TA_CACHE_AMBIENTES=ninguno`.
- **[ARCA acepta el ticket en la consulta y lo rechaza en el envío]** → Congela, como hoy. Las dos operaciones validan el mismo token y al ticket le quedan más de 10 minutos.
- **[Un ticket para todas las cuentas: si sale mal, afecta a todas]** → Fallo abierto, renovación por comprobante, corte con un reinicio y homologación primero.
- **[La caché queda inerte sin que nadie lo note, como hasta ahora]** → Candado de construcción, prueba de integración con un tick completo y verificación por SQL en cada entrega.
- **[Una consulta cortada deja mal la conexión del relay]** → D8: no hay operaciones de la caché entre la marca y el CAE.
- **[Menos margen contra el lease]** → 76 s. El test falla si una constante cambia.
- **[Cambia la representación de la clave privada]** → Lo guardado queda ilegible y se ingresa de nuevo.

## Migration Plan

1. **Entrega A.** Un PR con migración, gate y tipos generados. Verificar en producción ACL, columnas y ausencia de la tabla vieja.
2. **Entrega B.** Un PR de backend. Verificar el deploy y probar en homologación.
3. **Entrega C.** Un PR de una línea y sus tests, con visto bueno escrito del PO. Verificar con las siguientes emisiones reales; no se emite ninguna de prueba.
4. **Retiro del ajuste** a los 30 días.

La migración, en este orden: `REVOKE` sobre las dos tablas; aborta si `wsaa_access_tickets` tiene filas; descarta los tickets en claro que hubiera; cambia columnas y clave; elimina la tabla vieja; comentarios. Reaplicable sin error y sin borrar tickets cifrados.

**Rollback.** C: volver el valor por defecto, o el ajuste en `ninguno`. B: revertir el PR; la fila guardada vence sola. A: script en `supabase/migrations_bak/` que restaura columnas y tabla **sin** devolver los privilegios. Ningún paso toca comprobantes.

## Hallazgos laterales

No entran en este change.

1. **La delegación faltante no da el mensaje accionable.** Leído, no ejecutado: desde `fiscal-riesgos-residuales`, un 600 en `FECompUltimoAutorizado` se convierte en un error que lleva los códigos y no el mensaje de ARCA, y `_is_delegation_error` busca texto. El usuario vería `WSFE_ERROR` en vez de las instrucciones que exige `afip-platform-credential`. Candidato `fiscal-mensaje-delegacion-600`.
2. **`afip-platform-credential` todavía dice «un único certificado».** El juego por ambiente (D17) está en el delta de `factura-a-b-responsable-inscripto` y llega a la spec cuando ese change se archive.
3. **Los docstrings de `process_pending_cae_cron` y de la factory** describen el relay anterior a v22. Se corrigen sólo las líneas que se tocan.

## Open Questions

Las cuatro preguntas están en `proposal.md`. Qué cambia si el PO elige la alternativa:

| OQ | Cambio |
|---|---|
| OQ-1 (conservar la tabla vieja) | La migración sólo le revoca los privilegios y retira su policy; el gate le aplica los controles 1, 2 y 4. La clase se elimina igual |
| OQ-2 (dejar a `service_role`) | D4 no le revoca; el gate lo admite como único beneficiario además del dueño |
| OQ-3 (variable nueva) | D5 cambia el origen de la clave; el PO carga una variable por ambiente antes de la Entrega B |
| OQ-3 (en claro) | Se quita D5, y vuelven `token` y `sign`. La separación entre ambientes queda sostenida sólo por la clave de la fila |
| OQ-4 (los dos ambientes juntos) | La Entrega C se funde con la B y su visto bueno pasa a la B. El ajuste queda como corte |
