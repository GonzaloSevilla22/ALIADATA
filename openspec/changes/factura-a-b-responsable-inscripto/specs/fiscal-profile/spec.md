## ADDED Requirements

### Requirement: Alícuota por defecto y modalidad de Factura A del emisor

El perfil fiscal SHALL persistir `iva_rate_default NUMERIC(5,2) NOT NULL DEFAULT 21`, con el mismo CHECK de alícuotas que el producto, y `factura_a_modalidad TEXT` NULLABLE, restringida a `'sin_leyenda'`, `'pago_cbu_informada'` y `'sujeta_a_retencion'` (RG 5762/2025). NULL significa «el usuario no lo declaró» y NOT SHALL interpretarse como ninguna de las tres. `factura_a_confirmada_at TIMESTAMPTZ` SHALL registrar la fecha de la última confirmación: la pone el servidor cada vez que el upsert incluye una modalidad no nula, aunque no cambie, y la API NOT SHALL aceptarla como entrada. El upsert SHALL ser tri-estado para la modalidad; para la alícuota, ausente conserva y `null` se rechaza con 422.

#### Scenario: Perfil existente después de la migración

- **WHEN** se migra una cuenta con perfil fiscal
- **THEN** queda con `iva_rate_default = 21` y `factura_a_modalidad` NULL

#### Scenario: Guardar otra sección no borra la modalidad

- **GIVEN** un perfil con `factura_a_modalidad = 'sin_leyenda'`
- **WHEN** se guarda el domicilio comercial sin enviar la modalidad
- **THEN** la modalidad y su fecha de confirmación se conservan

#### Scenario: Confirmar la misma modalidad actualiza la fecha

- **GIVEN** un perfil con `factura_a_modalidad = 'sin_leyenda'` confirmada ayer
- **WHEN** el owner la vuelve a guardar sin cambiarla
- **THEN** `factura_a_confirmada_at` pasa a ser la fecha actual

---

### Requirement: La Factura A exige una modalidad soportada

El sistema SHALL emitir Factura A sólo si el perfil declara `factura_a_modalidad = 'sin_leyenda'`. Con NULL SHALL bloquear con `invoice_a_mode_missing`, y con otro valor con `invoice_a_mode_unsupported`, antes de reservar número. La Factura B NOT SHALL depender de este dato.

#### Scenario: Modalidad sin declarar

- **GIVEN** una cuenta RI con `factura_a_modalidad` NULL
- **WHEN** intenta facturar a un cliente RI
- **THEN** la emisión se bloquea con `invoice_a_mode_missing` y la pantalla ofrece ir a `/configuracion/fiscal`

#### Scenario: Factura B con modalidad no soportada

- **GIVEN** una cuenta RI con `factura_a_modalidad = 'sujeta_a_retencion'`
- **WHEN** factura a un consumidor final
- **THEN** la Factura B se emite normalmente

---

### Requirement: Sección de IVA y Factura A en la configuración fiscal

`/configuracion/fiscal` SHALL mostrar a los emisores Responsables Inscriptos una sección «IVA y Factura A» con la alícuota por defecto y la modalidad de Factura A, indicando dónde consultarla en ARCA y que hoy sólo se emite la Factura A sin leyenda. Al guardar la sección, la modalidad SHALL enviarse sólo si el usuario la cambió; con una habilitación pendiente, la confirmación de la modalidad vigente SHALL ser una acción propia. Con otra condición NOT SHALL mostrarla. SHALL usar los componentes y tokens del resto de la página y funcionar en desktop y mobile, en tema claro y oscuro.

#### Scenario: Declarar la modalidad

- **GIVEN** una cuenta RI sin modalidad declarada
- **WHEN** el owner elige «Sin leyenda» y guarda
- **THEN** el perfil la persiste y el aviso de dato pendiente desaparece

#### Scenario: Monotributista

- **WHEN** una cuenta monotributista abre la página
- **THEN** no ve la sección

#### Scenario: Factura A bloqueada por habilitación pendiente

- **GIVEN** una cuenta RI bloqueada por la observación 10234
- **WHEN** el owner abre la página
- **THEN** la sección explica el bloqueo, indica resolver primero el trámite en ARCA y ofrece una acción propia («Ya resolví el trámite: volver a emitir Factura A») que confirma la modalidad vigente

#### Scenario: Cambiar sólo la alícuota no levanta el bloqueo

- **GIVEN** una cuenta RI bloqueada por la observación 10234
- **WHEN** el owner cambia la alícuota por defecto y guarda la sección
- **THEN** se persiste la alícuota sin enviar la modalidad, `factura_a_confirmada_at` no cambia y el bloqueo sigue

---

### Requirement: La fecha de confirmación de la modalidad la pone el servidor por cualquier camino
La base SHALL reemplazar por la hora del servidor cualquier valor no nulo de `factura_a_confirmada_at` que se inserte o que difiera del guardado, incluida la escritura directa por PostgREST. SHALL aceptar NULL y NOT SHALL mover la fecha cuando su valor no cambia.

#### Scenario: Fecha futura por PostgREST

- **GIVEN** el dueño de una cuenta
- **WHEN** escribe directo una fecha futura en `factura_a_confirmada_at`
- **THEN** queda la hora del servidor y un 10234 posterior vuelve a bloquear la Factura A

#### Scenario: Cambiar otra columna

- **WHEN** se actualiza otro dato del perfil
- **THEN** `factura_a_confirmada_at` no cambia

