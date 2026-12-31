## MODIFIED Requirements

### Requirement: El proveedor es un maestro con identidad fiscal compartida

El sistema SHALL persistir el proveedor en `public.suppliers` con `id`, `account_id` (tenancy, FK→`accounts`), `name` obligatorio, y los atributos de identidad fiscal y contacto `tax_id`, `iva_condition`, `legal_name`, `email`, `phone`, todos nullable. Los atributos de identidad fiscal SHALL usar los **mismos nombres de columna, los mismos tipos y el mismo vocabulario cerrado de condición IVA** que `public.clients`, porque `FiscalIdentity` es un Value Object compartido entre Customer y Supplier (RN-96, DEC-18) y una divergencia de nombres impediría extraerlo a una tabla común. La validación de CUIT SHALL reutilizar la del cliente, sin una segunda implementación. La exportación de proveedores SHALL mostrar la condición con su nombre y no con su código interno.

#### Scenario: Alta de un proveedor con identidad fiscal

- **WHEN** se crea un proveedor con nombre, CUIT, razón social y condición IVA `responsable_inscripto`
- **THEN** la fila queda persistida con esos valores y `account_id` = la cuenta del usuario

#### Scenario: Alta de un proveedor solo con nombre

- **WHEN** se crea un proveedor informando únicamente el nombre
- **THEN** la fila se persiste y todos los atributos fiscales y de contacto quedan en `NULL`

#### Scenario: Condición IVA fuera del vocabulario es rechazada

- **WHEN** se intenta persistir un proveedor con una condición IVA que no pertenece al conjunto `{responsable_inscripto, monotributista, monotributista_social, trabajador_independiente_promovido, exento, no_alcanzado, consumidor_final}`
- **THEN** la operación es rechazada y no se crea el proveedor

#### Scenario: El vocabulario fiscal es el mismo que el del cliente

- **WHEN** se comparan las columnas de identidad fiscal de `suppliers` con las de `clients`
- **THEN** coinciden en nombre, tipo y conjunto de valores admitidos para la condición IVA

#### Scenario: Exportar un proveedor Monotributista Social

- **GIVEN** un proveedor con condición `monotributista_social`
- **WHEN** el usuario exporta la lista
- **THEN** la columna «Condición IVA» dice «Monotributista social»
