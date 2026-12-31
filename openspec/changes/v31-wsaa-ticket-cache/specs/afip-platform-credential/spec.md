## ADDED Requirements

### Requirement: El ticket de acceso del representante es un secreto de plataforma

El sistema SHALL impedir que cualquier rol de base de datos distinto del dueño de la tabla acceda al ticket de acceso de WSAA guardado, incluidos `PUBLIC`, `anon`, `authenticated` y `service_role`, y para cualquier privilegio de tabla o de columna. La tabla SHALL tener RLS activa y ninguna policy, NOT SHALL pertenecer a ninguna publicación de replicación y NOT SHALL ser alcanzable por una vista ni por una función ejecutable por un rol de aplicación. El backend SHALL accederla sólo con su conexión de servicio, nunca por PostgREST. Un gate SQL SHALL verificarlo sobre el catálogo y por ejecución, y SHALL fallar si se repone un privilegio.

**ADDED por `v31-wsaa-ticket-cache`.** Reason: con el ticket del representante se puede facturar por cualquier cuenta representada mientras esté vigente. Las tablas que iban a guardarlo conservaban los privilegios por defecto del esquema y sólo las frenaba la RLS, que no alcanza a `TRUNCATE`. Nunca tuvieron una fila.

#### Scenario: Un usuario de la aplicación no accede al ticket

- **GIVEN** un ticket guardado
- **WHEN** una sesión con el rol `authenticated` o `anon` intenta leer, insertar, actualizar, borrar o truncar la tabla
- **THEN** la base rechaza cada operación por falta de privilegio (`42501`), sin llegar a evaluar la RLS

#### Scenario: La llave de la API tampoco lo lee

- **WHEN** una sesión con el rol `service_role` intenta leer la tabla
- **THEN** la base la rechaza por falta de privilegio

#### Scenario: Reponer un privilegio hace fallar el gate

- **WHEN** una migración posterior concede cualquier privilegio sobre la tabla a un rol distinto de su dueño
- **THEN** el gate SQL falla en CI

#### Scenario: La tabla del modelo por cuenta no existe

- **WHEN** se inspecciona el esquema después de este change
- **THEN** `public.wsaa_access_tickets` no existe y ningún módulo del backend la nombra

---

### Requirement: El ticket se guarda cifrado con la credencial de su ambiente

El sistema SHALL guardar el ticket de acceso sólo con cifrado autenticado, con una clave derivada de la clave privada del representante del mismo ambiente y con el ambiente, el servicio y el CUIT del representante como datos autenticados. La clave derivada NOT SHALL guardarse en la base ni requerir una variable de entorno propia. Un ticket que no se puede descifrar o autenticar, o cuyo vencimiento cifrado no coincide con el de la fila, SHALL tratarse como inexistente.

**ADDED por `v31-wsaa-ticket-cache`.** Reason: la clave privada vive sólo en el backend, así que un acceso de sólo lectura a la base (panel, herramientas, respaldos) no permite facturar. Un ticket en claro rompería esa separación.

#### Scenario: Leer la base no alcanza para usar el ticket

- **WHEN** alguien con acceso de lectura a la base obtiene la fila completa
- **THEN** no obtiene ni el token ni la firma

#### Scenario: Un ticket no sirve en el otro ambiente

- **GIVEN** un ticket guardado para `homologacion`
- **WHEN** se intenta descifrarlo como ticket de `produccion`, aunque la fila se haya copiado
- **THEN** falla la autenticación y el sistema actúa como si no hubiera ticket

#### Scenario: Rotar la clave privada invalida lo guardado

- **GIVEN** un ticket guardado con la clave privada anterior del representante
- **WHEN** el backend arranca con una clave nueva y procesa un comprobante de ese ambiente
- **THEN** no usa el ticket anterior, ingresa a WSAA con la credencial nueva y guarda el ticket nuevo, sin ningún paso manual

---

### Requirement: El ticket nunca aparece en registros ni errores

El sistema SHALL mantener el token y la firma del ticket fuera de todo log, representación de objeto, mensaje de excepción, `last_error` de un comprobante y respuesta de la API. El registro de un ingreso a WSAA SHALL limitarse al ambiente, el motivo, el vencimiento y la cantidad de CUIT relacionados, sin enumerarlos.

**ADDED por `v31-wsaa-ticket-cache`.** Reason: el ticket pasa de vivir unos segundos en memoria a persistir horas y circular por más código.

#### Scenario: Una falla no filtra el ticket

- **GIVEN** un ticket con valores centinela
- **WHEN** falla el guardado, la lectura, el descifrado o la llamada a ARCA que lo usa
- **THEN** ningún log, excepción ni `last_error` contiene esos valores

#### Scenario: La verificación no requiere leer el secreto

- **WHEN** se quiere confirmar que el ticket se reutiliza
- **THEN** alcanza con consultar el ambiente, el vencimiento y la última actualización de la fila
