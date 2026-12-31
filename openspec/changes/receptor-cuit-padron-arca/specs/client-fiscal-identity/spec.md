## ADDED Requirements

### Requirement: Verificar en ARCA desde el formulario de cliente

El formulario de cliente SHALL ofrecer «Verificar en ARCA» junto al CUIT cuando el número es un CUIT válido, la cuenta tiene perfil fiscal y la consulta está encendida. SHALL mostrar el resultado en castellano y con su fecha. Si ARCA devuelve razón social, domicilio fiscal o condición de IVA, SHALL mostrarlos como propuesta y completar los campos sólo cuando el usuario elige usarlos; NOT SHALL modificar el cliente sin que el usuario guarde. NOT SHALL proponer una condición de IVA que la respuesta no permite concluir. NOT SHALL impedir guardar. SHALL funcionar en desktop y mobile, en tema claro y oscuro.

#### Scenario: Aceptar los datos

- **GIVEN** un cliente nuevo con un CUIT que existe
- **WHEN** el usuario verifica y elige «Usar estos datos»
- **THEN** los campos se completan y el cliente se guarda recién cuando el usuario confirma el formulario

#### Scenario: Rechazar los datos

- **WHEN** el usuario verifica y no acepta la propuesta
- **THEN** los campos conservan lo que él escribió

#### Scenario: No existe

- **WHEN** ARCA responde que el CUIT no existe
- **THEN** el formulario lo dice junto al campo y permite guardar

#### Scenario: Con DNI

- **WHEN** el documento cargado es un DNI
- **THEN** no se ofrece la verificación

---

### Requirement: Quitar un dato fiscal del cliente tiene efecto

La edición de un cliente SHALL borrar el CUIT, la condición de IVA o la razón social cuando el usuario vacía el campo y guarda. Un pedido que no nombra el campo SHALL conservar su valor.

#### Scenario: Vaciar el CUIT

- **GIVEN** un cliente con CUIT
- **WHEN** el usuario vacía el campo y guarda
- **THEN** el cliente queda sin CUIT

#### Scenario: Pedido parcial

- **WHEN** se actualiza sólo el teléfono sin nombrar los datos fiscales
- **THEN** el CUIT, la condición y la razón social no cambian
