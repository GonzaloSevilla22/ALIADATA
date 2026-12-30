## ADDED Requirements

### Requirement: Alícuota de IVA del producto

El sistema SHALL persistir la alícuota de IVA del producto en `products.iva_rate NUMERIC(5,2)`, NULLABLE y restringida por CHECK a 2,5, 5, 10,5, 21 y 27. NULL significa «usa la alícuota por defecto de la cuenta» y NOT SHALL interpretarse como exento ni como 0 %. El alta y la edición SHALL aceptar el campo; en la edición es tri-estado: ausente conserva, valor asigna, `null` borra. La lectura de productos SHALL devolverlo. La migración NOT SHALL asignar una alícuota a los productos existentes.

#### Scenario: Producto con alícuota reducida

- **WHEN** se crea un producto con `iva_rate = 10.5`
- **THEN** se persiste y la API lo devuelve con `10.5`

#### Scenario: Alícuota inexistente rechazada

- **WHEN** se envía `iva_rate = 15`
- **THEN** la API responde 422 sin tocar la base, y un INSERT directo falla por el CHECK

#### Scenario: Editar otro campo no borra la alícuota

- **GIVEN** un producto con `iva_rate = 10.5`
- **WHEN** se edita sólo el precio, sin enviar `iva_rate`
- **THEN** conserva `10.5`

---

### Requirement: Resolución de la alícuota de una línea

El sistema SHALL resolver la alícuota de cada línea al emitir, en este orden: la del producto; si es NULL y el producto es una variante, la de su padre; si no, `fiscal_profiles.iva_rate_default` de la cuenta emisora. Una línea sin producto SHALL usar la de la cuenta. La resolución SHALL existir en una sola función de base de datos, usada por la vista previa y por la emisión.

#### Scenario: La variante hereda del padre

- **GIVEN** un padre con `iva_rate = 10.5`, una variante con NULL y una cuenta con alícuota por defecto 21
- **WHEN** se factura una venta de la variante
- **THEN** la línea usa 10,5 %

#### Scenario: Sin alícuota cargada usa la de la cuenta

- **GIVEN** un producto sin alícuota ni padre y una cuenta con alícuota por defecto 21
- **WHEN** se factura
- **THEN** la línea usa 21 % y la vista previa avisa que se usó la alícuota por defecto

#### Scenario: Corregir la alícuota antes de facturar

- **GIVEN** una venta cargada cuando el producto no tenía alícuota
- **WHEN** el usuario carga 10,5 % en el producto y después factura
- **THEN** el comprobante usa 10,5 %

---

### Requirement: Campo de alícuota en el formulario de producto

El formulario de producto SHALL mostrar un selector «Alícuota de IVA» con «Usar la de la cuenta», 10,5 %, 21 % y 27 % sólo cuando el perfil fiscal de la cuenta es Responsable Inscripto. En una variante, la opción vacía SHALL decir que hereda la del producto padre. Con otra condición, o sin perfil, el formulario NOT SHALL mostrar el campo ni cambiar en nada. El campo SHALL funcionar en desktop y mobile, en tema claro y oscuro.

#### Scenario: Cuenta RI

- **GIVEN** una cuenta con perfil `responsable_inscripto`
- **WHEN** abre el alta de un producto
- **THEN** ve el selector de alícuota con «Usar la de la cuenta» elegido

#### Scenario: Cuenta monotributista

- **GIVEN** una cuenta con perfil `monotributista`
- **WHEN** abre el alta de un producto
- **THEN** no ve ningún campo de IVA
