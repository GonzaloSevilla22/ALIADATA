## ADDED Requirements

### Requirement: Domicilio fiscal del cliente

El sistema SHALL persistir el domicilio fiscal del cliente en `clients.fiscal_address TEXT`, NULLABLE y de hasta 200 caracteres. La API de clientes SHALL aceptarlo y devolverlo, y el formulario SHALL ofrecerlo en «Datos fiscales», en alta y edición. SHALL ser distinto de las direcciones de entrega (`client-addresses`) y NOT SHALL completarse desde ellas. Es opcional para guardar un cliente; sólo la emisión de Factura A lo exige.

#### Scenario: Guardar el domicilio fiscal

- **WHEN** el usuario carga «Av. Siempreviva 742, Mendoza» y guarda
- **THEN** la API lo persiste y el formulario lo muestra al reabrir el cliente

#### Scenario: Cliente sin domicilio

- **WHEN** se crea un cliente sólo con nombre
- **THEN** se guarda con `fiscal_address` NULL

#### Scenario: Texto demasiado largo

- **WHEN** se envía un domicilio de 201 caracteres
- **THEN** la API responde 422 sin tocar la base
