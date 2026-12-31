## ADDED Requirements

### Requirement: Verificación del CUIT de un cliente en el padrón de ARCA

El sistema SHALL ofrecer a un usuario que puede guardar clientes la verificación de un CUIT en el padrón de ARCA, en el ambiente del perfil fiscal de la cuenta, con la credencial de la plataforma de ese mismo ambiente y sin usar la del otro. SHALL validar el dígito verificador antes de consultar. SHALL disparar la verificación después de guardar un cliente con CUIT nuevo o cambiado, a pedido del usuario, y al abrir la vista previa de una factura si el dato falta o venció. Guardar el cliente NOT SHALL depender del resultado.

#### Scenario: Guardar un cliente con CUIT

- **WHEN** el usuario guarda un cliente con un CUIT nuevo
- **THEN** el cliente se guarda de inmediato y la verificación corre después

#### Scenario: ARCA no responde al guardar

- **GIVEN** el servicio de ARCA caído
- **WHEN** el usuario guarda un cliente
- **THEN** el cliente queda guardado y no aparece un error de guardado

#### Scenario: Cuenta en homologación

- **GIVEN** una cuenta con perfil en homologación
- **WHEN** verifica un CUIT
- **THEN** se consulta el padrón de homologación, y si falta esa credencial el resultado es «no disponible»

#### Scenario: Dígito verificador incorrecto

- **WHEN** se pide verificar un CUIT con dígito verificador incorrecto
- **THEN** se rechaza sin llamar a ARCA

---

### Requirement: Interpretación conservadora de la respuesta

El sistema SHALL clasificar cada respuesta como «existe», «inactivo», «no existe», «ambiguo» o «no disponible». Sólo un mensaje incluido en una lista cerrada de respuestas de inexistencia SHALL clasificarse como «no existe». Un error de constancia con cualquier otro mensaje SHALL ser «ambiguo». Un timeout, un error de red, de ticket o de lectura SHALL ser «no disponible». Los resultados «ambiguo» y «no disponible» SHALL registrar el intento y NOT SHALL reemplazar un resultado definitivo anterior.

#### Scenario: Error de constancia de un contribuyente que existe

- **GIVEN** una respuesta con un error de constancia que no figura en la lista de inexistencia
- **WHEN** se interpreta
- **THEN** el resultado es «ambiguo» y no frena ninguna factura

#### Scenario: Falla después de un resultado bueno

- **GIVEN** un CUIT con resultado «existe» guardado
- **WHEN** una verificación posterior termina en timeout
- **THEN** el resultado guardado sigue siendo «existe» y se actualiza sólo la fecha del intento

---

### Requirement: Resultado guardado por cuenta, CUIT y ambiente

El sistema SHALL guardar por cuenta, CUIT y ambiente el resultado definitivo, su fecha, la condición de IVA cuando se puede concluir y la fecha del último intento. NOT SHALL guardar nombre, domicilio ni la respuesta completa. Un usuario SHALL poder leer sólo los resultados de su cuenta activa y NOT SHALL poder escribirlos por ningún camino directo a la base. Con un resultado vigente, abrir la vista previa NOT SHALL llamar a ARCA. «Existe» SHALL valer 30 días; «no existe» e «inactivo», 24 horas.

#### Scenario: Dato vigente

- **GIVEN** un «existe» de hace 10 días
- **WHEN** se abre la vista previa de una factura a ese cliente
- **THEN** no se llama a ARCA

#### Scenario: Escritura directa

- **WHEN** un usuario intenta insertar o cambiar un resultado por PostgREST, o llamar a la función que los guarda
- **THEN** la base lo rechaza

#### Scenario: Otra cuenta

- **WHEN** un usuario consulta los resultados
- **THEN** no ve los de ninguna otra cuenta

---

### Requirement: Tiempo acotado y sin retener recursos

La verificación SHALL hacer un solo intento y terminar en 5 segundos como máximo, incluidos el ticket de acceso y la descripción del servicio. Mientras espera a ARCA NOT SHALL retener una conexión ni una transacción de la base, y NOT SHALL impedir que el proceso atienda otros pedidos. SHALL limitar la cantidad de consultas por cuenta y SHALL dejar de consultar por un lapso después de fallas consecutivas.

#### Scenario: ARCA lenta

- **GIVEN** un servicio que tarda 20 segundos
- **WHEN** el usuario verifica un CUIT
- **THEN** recibe «no disponible» en 5 segundos o menos

#### Scenario: Recursos durante la espera

- **GIVEN** una verificación esperando a ARCA
- **WHEN** otro usuario hace un pedido
- **THEN** se atiende con normalidad y la verificación no tiene tomada ninguna conexión

#### Scenario: Límite alcanzado

- **GIVEN** una cuenta que llegó a su límite por hora
- **WHEN** pide otra verificación
- **THEN** se le avisa que pruebe más tarde, y puede seguir facturando

---

### Requirement: La verificación se apaga sin despliegue

El sistema SHALL tener, por ambiente, un interruptor para la consulta y otro para el freno por «no existe», ambos apagados al instalarse y modificables sin desplegar. Con la consulta apagada, la app NOT SHALL llamar al padrón ni mostrar sus controles. Con el freno apagado, un «no existe» SHALL mostrarse como aviso.

#### Scenario: Apagar la consulta

- **WHEN** soporte apaga la consulta de un ambiente
- **THEN** desde la operación siguiente no hay llamadas al padrón y la facturación sigue igual que sin él

#### Scenario: Consulta encendida y freno apagado

- **GIVEN** un «no existe» recién obtenido con el freno apagado
- **WHEN** se abre la vista previa
- **THEN** aparece como aviso y se puede emitir
