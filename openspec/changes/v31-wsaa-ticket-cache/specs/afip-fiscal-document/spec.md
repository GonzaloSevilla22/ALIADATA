## MODIFIED Requirements

### Requirement: Caché del Ticket de Acceso WSAA

El sistema SHALL cachear el Ticket de Acceso (TA) de WSAA (token + sign + expiración) keyado por `(representante de la plataforma + servicio 'wsfe' + ambiente)` y reusarlo mientras esté vigente, tanto al pedir un CAE como al consultar un comprobante en la reconciliación, re-autenticando contra WSAA (`loginCms`) solo cuando no hay un TA utilizable, cuando está próximo a expirar o cuando ARCA lo rechazó (ver "Renovación única de un ticket rechazado"). Dado que en el modelo de delegación el material criptográfico es **único por ambiente** (el del representante), la caché SHALL tener efectivamente **una entrada por ambiente** (no una por CUIT representado): todos los CUIT comparten el mismo TA del representante para un ambiente dado. El ambiente SHALL ser el del comprobante, y la credencial de ese ambiente SHALL estar configurada para usar un TA cacheado. La caché SHALL persistir **entre invocaciones del relay** (no in-process). El reúso del TA vigente SHALL evitar el lapso en que WSAA rechaza un nuevo `loginCms` con "El CEE ya posee un TA valido para el acceso al WSN solicitado" (según su manual, 10 minutos en homologación y 2 en producción, modificables sin aviso).

La vigencia SHALL ser la que informa WSAA. Un TA cuya expiración no se pudo leer SHALL usarse sólo en la invocación en curso y NOT SHALL guardarse. Con más de 30 minutos de vigencia restante el TA SHALL reusarse; entre 10 y 30 minutos el sistema SHALL intentar un `loginCms` y, si falla, SHALL usar el TA cacheado; con 10 minutos o menos el TA NOT SHALL usarse. Ante un `loginCms` fallido el sistema SHALL releer la caché una vez antes de informar el error. Un TA NOT SHALL reemplazar a otro de expiración posterior.

Todo punto del backend que construya el adaptador real SHALL hacerlo con la caché conectada, y un test SHALL fallar si se lo construye sin ella.

**MODIFIED por `fiscal-emision-segura` (2026-09-22).** Reason: el endpoint de usuario (`process-pending`) y el fire-and-forget post-emisión (`process_doc_by_id_background`) que se mencionaban como consumidores de esta caché **se retiraron** (ver "Único camino de emisión en background: el cron"). El único invocador del relay que queda es el cron (`process-pending-cron`, dispatcher de `pg_cron`), así que "entre invocaciones del relay" ahora significa concretamente "entre ticks sucesivos del cron".

**MODIFIED por `v31-wsaa-ticket-cache`.** Reason: el requirement existía y el código no lo cumplía: ningún punto del relay conectaba la caché, y cada comprobante y cada reconciliación hacían un `loginCms`. Se agregan la reconciliación, los umbrales de vigencia, el ambiente del comprobante y la construcción obligatoria con caché.

#### Scenario: Un único TA por ambiente compartido entre cuentas

- **GIVEN** dos cuentas A (CUIT C1) y B (CUIT C2) representadas por la plataforma, ambas en producción
- **WHEN** se solicita un CAE para A y luego para B mientras el TA del representante está vigente
- **THEN** ambas reusan el **mismo** TA cacheado para `(representante, 'wsfe', produccion)` — no se ejecuta un `loginCms` por cuenta

#### Scenario: Reúso del TA vigente evita un nuevo loginCms

- **GIVEN** un TA vigente cacheado para `(representante, 'wsfe', ambiente)`
- **WHEN** se solicita un CAE para cualquier CUIT representado en ese ambiente antes de que el TA expire
- **THEN** el adapter reusa el TA cacheado y NO ejecuta un nuevo `loginCms` (evita el lapso de rechazo de WSAA y el error "El CEE ya posee un TA valido")

#### Scenario: La reconciliación también reusa el TA

- **GIVEN** un comprobante con la marca de envío puesta y un TA vigente cacheado para su ambiente
- **WHEN** el relay consulta en ARCA si el comprobante existe
- **THEN** usa el TA cacheado y NO ejecuta un `loginCms`

#### Scenario: TA expirado fuerza re-autenticación WSAA

- **GIVEN** un TA cacheado cuya `expiration` ya pasó (o está dentro del margen de refresco)
- **WHEN** se solicita un CAE en ese ambiente
- **THEN** el adapter ejecuta un nuevo `loginCms` contra WSAA (con el cert del representante), obtiene un TA fresco y actualiza la caché

#### Scenario: WSAA rechaza el refresco y el TA todavía sirve

- **GIVEN** un TA cacheado al que le quedan 20 minutos
- **WHEN** se solicita un CAE y el `loginCms` falla
- **THEN** el comprobante se procesa con el TA cacheado

#### Scenario: Un TA por debajo del piso no se usa

- **GIVEN** un TA cacheado al que le quedan 5 minutos
- **WHEN** se solicita un CAE y el `loginCms` falla
- **THEN** no se envía nada a WSFEv1 y el comprobante se reprograma con backoff

#### Scenario: Otro proceso ingresó primero

- **GIVEN** dos procesos sin TA cacheado que ejecutan `loginCms` a la vez
- **WHEN** WSAA acepta el primero y rechaza el segundo por tener un TA vigente
- **THEN** el segundo relee la caché y usa el TA que guardó el primero

#### Scenario: La caché persiste entre ticks sucesivos del cron

- **GIVEN** que un tick de `process-pending-cron` obtuvo y cacheó el TA del representante para un ambiente
- **WHEN** el siguiente tick del cron procesa otro comprobante en el mismo ambiente mientras el TA sigue vigente
- **THEN** reusa el TA cacheado (la caché no es in-process: sobrevive entre invocaciones del cron)

#### Scenario: Un TA nunca cruza de ambiente

- **GIVEN** un TA vigente cacheado sólo para `homologacion`
- **WHEN** se procesa un comprobante de `produccion`
- **THEN** el adapter ingresa a WSAA de producción con la credencial de producción y no usa el TA de homologación

#### Scenario: Quitar la credencial corta la emisión aunque haya TA

- **GIVEN** un TA vigente cacheado para un ambiente cuyo juego de credenciales se quitó del backend
- **WHEN** se procesa un comprobante de ese ambiente
- **THEN** falla con `PLATFORM_CREDENTIALS_MISSING` antes de la marca previa y sin llamar a ARCA

#### Scenario: Expiración ilegible

- **GIVEN** una respuesta de WSAA cuyo `expirationTime` no se puede interpretar
- **WHEN** el adapter la procesa
- **THEN** usa el TA en esa invocación y no lo guarda

## ADDED Requirements

### Requirement: La caché del ticket no cambia el resultado de un comprobante

El sistema SHALL llevar cada comprobante al mismo resultado que tendría con un ingreso nuevo a WSAA: la caché sólo puede reducir la cantidad de ingresos. Cualquier falla de la caché (tabla o columna inexistente, falta de privilegio, demora, fila ilegible) SHALL registrarse y resolverse con un ingreso directo, y NOT SHALL impedir ni rechazar una emisión. Cada consulta de la caché SHALL tener una cota de tiempo, y NOT SHALL haber ninguna entre la marca previa al envío y la persistencia del CAE. Una invocación SHALL ejecutar a lo sumo un `loginCms`, y su duración máxima, incluida una renovación, SHALL quedar por debajo del lease de `claim_pending`. La marca previa a todo `FECAESolicitar`, la reconciliación de todo comprobante marcado, el congelamiento de un envío no confirmado y la prohibición del stub en producción SHALL regir igual con y sin caché.

**ADDED por `v31-wsaa-ticket-cache`.** Reason: la caché se agrega sobre el camino que emite facturas reales; el límite de lo que puede alterar tiene que ser normativo.

#### Scenario: La base todavía no tiene la migración

- **GIVEN** el backend nuevo desplegado contra una base sin las columnas nuevas
- **WHEN** el cron procesa un comprobante
- **THEN** el relay ingresa a WSAA directamente y el comprobante se autoriza

#### Scenario: La caché no responde

- **WHEN** la consulta del ticket supera su cota de tiempo
- **THEN** el relay ingresa a WSAA directamente y registra la falla sin el contenido del ticket

#### Scenario: Un comprobante marcado se reconcilia igual

- **GIVEN** un comprobante con la marca de envío puesta y un TA vigente cacheado
- **WHEN** el relay lo procesa
- **THEN** lo consulta en ARCA y nunca llama a `FECAESolicitar`

#### Scenario: El peor caso entra en el lease

- **WHEN** ARCA rechaza el TA cacheado, se renueva y todas las llamadas tardan su máximo
- **THEN** la invocación termina antes de los 300 segundos del lease

---

### Requirement: Renovación única de un ticket rechazado

El sistema SHALL obtener un TA nuevo y repetir la consulta una sola vez cuando ARCA rechaza con los códigos 600 o 601 un TA que provino de la caché y la invocación todavía no ejecutó un `loginCms`, y sólo en `FECompUltimoAutorizado` y `FECompConsultar`. `FECAESolicitar` NOT SHALL repetirse nunca en la misma invocación, y SHALL enviarse con el mismo TA que ARCA aceptó en la consulta inmediatamente anterior. El TA cacheado NOT SHALL borrarse antes de contar con uno nuevo. Si el ingreso falla, el sistema SHALL releer la caché una vez y repetir la consulta sólo si encuentra un TA distinto del rechazado. Si no lo hay, o si el TA nuevo también es rechazado, SHALL aplicarse el manejo de errores vigente.

**ADDED por `v31-wsaa-ticket-cache`.** Reason: el TA contiene la lista de CUIT representados al momento de emitirse. Uno guardado antes de que una cuenta acepte la delegación no la incluye, y sin renovación la dejaría sin facturar hasta su vencimiento.

#### Scenario: Una cuenta delega después de guardado el TA

- **GIVEN** un TA cacheado anterior a que la cuenta A aceptara la delegación
- **WHEN** A pide su primer CAE y `FECompUltimoAutorizado` responde 600 o 601
- **THEN** el adapter ingresa a WSAA, repite la consulta con el TA nuevo, escribe la marca previa y envía un único `FECAESolicitar`

#### Scenario: La cuenta no delegó

- **GIVEN** una cuenta sin delegación y un TA vigente que sirve para las demás
- **WHEN** ARCA rechaza el TA cacheado y también el nuevo
- **THEN** el comprobante se reprograma con backoff, no se escribe la marca previa y las demás cuentas siguen teniendo un TA utilizable

#### Scenario: Rechazo durante la reconciliación

- **GIVEN** un comprobante marcado y un TA cacheado que ARCA rechaza en `FECompConsultar`
- **WHEN** el adapter renueva el TA
- **THEN** repite la consulta una vez; si vuelve a fallar, el resultado es `unknown`, la marca se conserva y no se emite nada

#### Scenario: Rechazo en el envío

- **GIVEN** la marca previa escrita
- **WHEN** `FECAESolicitar` responde 600 o 601
- **THEN** no se renueva el TA ni se reenvía el pedido, y rige la regla del envío no confirmado

#### Scenario: Un TA recién obtenido es rechazado

- **GIVEN** que la invocación ya ejecutó un `loginCms`
- **WHEN** ARCA rechaza ese TA
- **THEN** no se ejecuta un segundo `loginCms`

---

### Requirement: Activación de la caché por ambiente

El sistema SHALL usar la caché sólo en los ambientes habilitados, con `homologacion` como único habilitado hasta que el PO apruebe por escrito la apertura en `produccion`. En un ambiente no habilitado la caché NOT SHALL leerse ni escribirse. Un ajuste del backend SHALL permitir apagarla sin desplegar código. Un valor no reconocido NOT SHALL habilitar ningún ambiente ni impedir el arranque.

**ADDED por `v31-wsaa-ticket-cache`.** Reason: el cambio se verifica con comprobantes sin validez fiscal antes de tocar los reales, y necesita un corte inmediato.

#### Scenario: Producción todavía cerrada

- **GIVEN** la caché habilitada sólo en `homologacion`
- **WHEN** se procesa un comprobante de `produccion`
- **THEN** se ejecuta un `loginCms` como antes de este change y no se guarda ningún TA de producción

#### Scenario: Corte de emergencia

- **GIVEN** un TA vigente guardado
- **WHEN** se apaga la caché con el ajuste y se reinicia el backend
- **THEN** el siguiente comprobante ingresa a WSAA directamente
