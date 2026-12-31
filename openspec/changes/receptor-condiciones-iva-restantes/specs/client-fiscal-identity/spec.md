## MODIFIED Requirements

### Requirement: Persistencia de identidad fiscal del cliente
La tabla `clients` SHALL incluir tres columnas opcionales (nullable): `tax_id TEXT` (CUIT o DNI), `iva_condition TEXT` y `legal_name TEXT` (razón social). `iva_condition` MUST estar restringida por CHECK constraint a los valores `'responsable_inscripto'`, `'monotributista'`, `'monotributista_social'`, `'trabajador_independiente_promovido'`, `'exento'`, `'no_alcanzado'`, `'consumidor_final'`. Ampliar el conjunto NOT SHALL modificar la condición de ningún cliente existente.

#### Scenario: Cliente sin datos fiscales sigue siendo válido
- **WHEN** se crea un cliente solo con `name`
- **THEN** la fila se persiste con `tax_id`, `iva_condition` y `legal_name` en NULL

#### Scenario: Condición IVA inválida es rechazada por la DB
- **WHEN** se intenta insertar un cliente con `iva_condition = 'inscripto_raro'`
- **THEN** el INSERT falla por violación del CHECK constraint

#### Scenario: Las condiciones nuevas se aceptan
- **WHEN** se insertan clientes con `'monotributista_social'`, `'trabajador_independiente_promovido'` y `'no_alcanzado'`
- **THEN** las tres filas se persisten

#### Scenario: Ningún cliente se recategoriza
- **GIVEN** clientes cargados antes del cambio, con y sin condición
- **WHEN** se aplica la migración
- **THEN** la condición de cada uno es la misma que antes

### Requirement: API de clientes acepta y devuelve identidad fiscal
Los schemas Pydantic `ClientCreate` y `ClientUpdate` SHALL aceptar `tax_id`, `iva_condition` y `legal_name` como campos opcionales, y `ClientOut` SHALL devolverlos. `iva_condition` MUST validarse en el endpoint (Pydantic `Literal` con el mismo conjunto de valores que el CHECK de la base) antes de tocar la DB.

#### Scenario: Crear cliente con identidad fiscal completa
- **WHEN** se hace POST `/clients` con `{"name": "ACME SRL", "tax_id": "30-71234567-1", "iva_condition": "responsable_inscripto", "legal_name": "ACME S.R.L."}`
- **THEN** la respuesta 201 incluye los tres campos fiscales persistidos

#### Scenario: Crear cliente sin identidad fiscal
- **WHEN** se hace POST `/clients` con `{"name": "Juan Pérez"}`
- **THEN** la respuesta 201 devuelve `tax_id`, `iva_condition` y `legal_name` en `null`

#### Scenario: Condición IVA inválida rechazada en el endpoint
- **WHEN** se hace POST `/clients` con `iva_condition = "otro"`
- **THEN** la API responde 422 sin tocar la DB

#### Scenario: Actualizar solo los datos fiscales
- **WHEN** se hace PUT `/clients/{id}` con `{"tax_id": "20-12345678-6", "iva_condition": "monotributista"}`
- **THEN** la respuesta 200 refleja los campos fiscales actualizados y `name`/`email`/`phone` quedan intactos

#### Scenario: Cambiar a una condición nueva
- **WHEN** se hace PUT `/clients/{id}` con `{"iva_condition": "monotributista_social"}`
- **THEN** la respuesta 200 devuelve esa condición y el resto de los datos queda intacto

### Requirement: Captura de datos fiscales en el formulario de cliente
El formulario de cliente SHALL ofrecer una sección "Datos fiscales" con los campos opcionales CUIT/DNI, Condición IVA (select con las siete condiciones + vacío) y Razón social, tanto en alta como en edición. Bajo el select SHALL mostrar una ayuda, asociada al campo para lectores de pantalla, que diga que la condición es la que figura en la constancia de inscripción del cliente en ARCA. El hook `use-clients` SHALL mapear los tres campos entre la API y el tipo `Client`. El select SHALL funcionar a 360 px de ancho sin desbordar, en tema claro y oscuro.

#### Scenario: Alta de cliente con datos fiscales
- **WHEN** el usuario completa nombre + CUIT válido + condición IVA y guarda
- **THEN** la mutación envía `tax_id`, `iva_condition` y `legal_name` a la API y el cliente listado refleja los datos

#### Scenario: Edición preserva datos fiscales existentes
- **WHEN** el usuario abre un cliente con identidad fiscal cargada
- **THEN** la sección "Datos fiscales" muestra los valores persistidos

#### Scenario: Elegir una condición nueva
- **WHEN** el usuario elige «Monotributo trabajador independiente promovido», guarda y vuelve a abrir el cliente
- **THEN** el select muestra esa condición

## ADDED Requirements

### Requirement: El catálogo de condiciones del cliente es el mismo en todas las capas

El conjunto de condiciones de IVA admitidas para un cliente SHALL ser idéntico en el CHECK de la base, la validación de la API, el catálogo fiscal del backend, la regla de letra de la base y el selector de la interfaz. Un test SHALL compararlos y SHALL fallar si alguno difiere. El catálogo del cliente NOT SHALL usarse para validar la condición del emisor (`fiscal_profiles.iva_condition`).

#### Scenario: Una capa queda atrás

- **GIVEN** una condición agregada al selector y no a la base
- **WHEN** corre el test de paridad
- **THEN** falla e indica qué capa difiere

#### Scenario: El emisor no cambia

- **WHEN** se intenta guardar un perfil fiscal con `iva_condition = 'monotributista_social'`
- **THEN** se rechaza, como antes
