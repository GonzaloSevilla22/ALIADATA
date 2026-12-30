## RENAMED Requirements

- FROM: `### Requirement: Certificado representante de la plataforma (single secret server-side)`
- TO: `### Requirement: Certificado representante de la plataforma, uno por ambiente`

## MODIFIED Requirements

### Requirement: Certificado representante de la plataforma, uno por ambiente

El sistema SHALL custodiar un certificado y una clave privada del representante de la plataforma **por ambiente de ARCA** (producción y homologación), cada uno con su CUIT representante, en variables de entorno o secret manager del backend: `AFIP_PLATFORM_CERT`, `AFIP_PLATFORM_KEY` y `AFIP_PLATFORM_CUIT` para producción, y las mismas con el sufijo `_HOMO` para homologación. NUNCA por cuenta y NUNCA expuesto al cliente. Las claves privadas son los secretos más sensibles del sistema: con la de producción se puede facturar por **cualquier** CUIT representado. SHALL leerse solo server-side, NUNCA SHALL loguearse, aparecer en la representación de un objeto o en un mensaje de error, ni devolverse en ninguna respuesta de la API.

#### Scenario: El certificado de plataforma vive en el servidor, uno por ambiente

- **WHEN** el backend necesita autenticar contra WSAA para cualquier cuenta representada
- **THEN** lee el certificado y la clave del representante del ambiente del comprobante, no de `{account_id}/afip.crt`
- **AND** el mismo juego se usa para todos los CUIT representados de ese ambiente

#### Scenario: La clave privada del representante nunca se expone

- **WHEN** se inspecciona cualquier respuesta de la API fiscal, los logs o los mensajes de error, con cualquiera de los dos juegos
- **THEN** el contenido del certificado y de la clave privada no aparece

#### Scenario: CUIT representante configurado

- **WHEN** el backend muestra el CUIT del representante en el perfil fiscal
- **THEN** es el del ambiente del perfil, y si ese juego no está configurado no muestra ninguno

---

### Requirement: Gate de configuración del representante (real vs stub)

El sistema SHALL seleccionar el adaptador real `WSFEAdapter` cuando hay **algún** juego de credenciales de plataforma completo (certificado, clave y CUIT), y SHALL usar `WSFEStubAdapter` sólo cuando no hay ninguno. La selección NO SHALL depender de `fiscal_profiles.certificado_afip_path` por cuenta. El `WSFEStubAdapter` SHALL permanecer como **default seguro** y NO SHALL operar con comprobantes de producción.

#### Scenario: Sin certificado de plataforma configurado se usa el stub

- **GIVEN** un entorno sin ningún juego de credenciales
- **WHEN** la factory construye el adaptador
- **THEN** devuelve un `WSFEStubAdapter`, que no toca ARCA y se niega a responder por un comprobante de producción

#### Scenario: Con certificado de plataforma configurado se usa el adaptador real

- **GIVEN** un entorno con al menos un juego completo
- **WHEN** la factory construye el adaptador
- **THEN** devuelve un `WSFEAdapter` real que autentica con el juego del ambiente de cada comprobante y pone `Auth.Cuit` = CUIT del emisor

#### Scenario: Sólo homologación configurada y un comprobante de producción

- **GIVEN** un entorno con el juego de homologación y sin el de producción
- **WHEN** se procesa un comprobante de producción
- **THEN** falla sin enviar y sin CAE, nunca responde el stub

#### Scenario: La selección no depende del cert por cuenta

- **GIVEN** una cuenta con `fiscal_profiles.certificado_afip_path = NULL`
- **WHEN** hay un juego de plataforma configurado
- **THEN** la factory igualmente devuelve el `WSFEAdapter` real

## ADDED Requirements

### Requirement: La credencial se elige sólo por el ambiente del comprobante

El sistema SHALL elegir el certificado, la clave y el CUIT del representante **únicamente** por el `ambiente` del comprobante, sin fallback en ninguna dirección: nunca SHALL firmar para un ambiente con las credenciales del otro. Pedir una credencial SHALL exigir el ambiente de forma explícita. Si el juego del ambiente está incompleto, SHALL fallar antes de persistir la marca previa al envío y sin ninguna llamada de red a ARCA, con un error que nombra el ambiente y las variables que faltan, y el comprobante SHALL seguir el reintento de un error previo al envío. Un comprobante con marca previa SHALL seguir sólo por la reconciliación. El ticket de acceso SHALL guardarse separado por ambiente.

#### Scenario: Comprobante de homologación con su juego

- **GIVEN** los dos juegos configurados
- **WHEN** se procesa un comprobante de homologación
- **THEN** la TRA se firma con el certificado y la clave de homologación

#### Scenario: Falta el juego del ambiente

- **GIVEN** sólo el juego de producción
- **WHEN** se procesa un comprobante de homologación sin marca
- **THEN** no se llama a ARCA, no se marca el envío y el error nombra `homologacion` y las variables `_HOMO` que faltan

#### Scenario: Comprobante marcado sin credencial

- **GIVEN** un comprobante con marca previa y sin el juego de su ambiente
- **WHEN** el relay lo reclama
- **THEN** la consulta queda sin resolver, la marca se conserva y no se emite nada

#### Scenario: El ticket de un ambiente no sirve para el otro

- **GIVEN** un ticket de acceso vigente de producción
- **WHEN** se procesa un comprobante de homologación
- **THEN** no se usa ese ticket
