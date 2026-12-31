# El relay de CAE reutiliza el ticket de acceso de ARCA

**Governance: CRÍTICO** (emisión fiscal ante ARCA, y un secreto con el que se puede facturar por cualquier cuenta representada). Este PR contiene sólo artefactos. No se escribe código hasta que el PO apruebe este proposal.

## Why

Para pedir un CAE, el backend primero ingresa a WSAA (el servicio de autenticación de ARCA) y recibe un ticket que dura unas 12 horas. ARCA pide usar ese ticket muchas veces. Nosotros pedimos uno nuevo por cada comprobante y por cada reconciliación, y lo descartamos.

La spec `afip-fiscal-document` ya exige reutilizarlo («Caché del Ticket de Acceso WSAA»). El código no la cumple: el puerto existe, pero ningún punto del relay lo conecta, y la única implementación apunta a la tabla del modelo viejo de certificado por cuenta. Es el hallazgo H-18 del Roadmap v3.1 y el candidato `fiscal-ta-cache-inerte`.

El manual de WSAA dice qué pasa cuando se piden dos tickets seguidos: puede rechazar el segundo dentro de un lapso de **10 minutos en homologación y 2 minutos en producción**, valores que ARCA cambia sin aviso.

Medido el 2026-12-31 (`evidence/medicion-prod-2026-12-31.md`, sólo conteos):

| Qué | Producción | Homologación |
|---|---|---|
| Comprobantes autorizados | 68 | 4 |
| Creados a menos de 10 minutos del anterior | 24 | — |
| Creados a menos de 2 minutos del anterior | 2 | — |
| Con reintentos | **0** | 1 (dos reintentos, por este rechazo) |
| Del alta a la marca previa al envío | ~33 s en promedio | 314 s el rechazado, ~50 s los otros |

**No es un incidente.** El rechazo ocurre antes de enviar el comprobante: demora la autorización, no puede duplicar una factura. En producción todavía no pasó, ni siquiera en los dos comprobantes creados a menos de 2 minutos del anterior. Puede pasar cuando dos cuentas facturen casi a la vez, porque el ticket es uno solo para todas y el manual admite el rechazo; no sabemos con qué frecuencia.

Las dos tablas de tickets están además mal cerradas: `anon` y `authenticated` conservan privilegios de tabla y sólo las frena la RLS. **Exposición medida: cero**, porque nunca tuvieron una fila. Hay que cerrarlas antes de guardar el primer ticket.

## What Changes

Regla que ordena todo lo demás: **la caché es una optimización y nunca cambia el resultado de un comprobante respecto de un ingreso nuevo a WSAA.** Sólo cambia cuántos ingresos se hacen.

Tres entregas, cada una en su PR.

**Entrega A. La base.**
- `platform_wsaa_tickets` pasa a guardar un ticket cifrado por ambiente, servicio y CUIT del representante, compartido entre cuentas.
- Ningún rol salvo el dueño de la tabla conserva privilegios sobre ella (OQ-2), con un gate SQL que lo verifica.
- Se elimina `wsaa_access_tickets`, la tabla por cuenta que nadie usa (OQ-1).

**Entrega B. El backend, sólo en homologación** (OQ-4).
- El relay reutiliza el ticket vigente al emitir y al reconciliar. El ambiente es el del comprobante, nunca el del perfil ni el otro.
- Si ARCA rechaza un ticket guardado, se pide uno nuevo y se reintenta **una vez**, y sólo en consultas. Un pedido de CAE nunca se reenvía en el mismo proceso.
- Si la caché falla por cualquier motivo, el relay sigue como hoy.
- El ticket se guarda cifrado (OQ-3) y nunca aparece en logs ni errores.

**Entrega C. Producción**, en un PR aparte y con tu visto bueno escrito.

**Reglas que no se tocan**, con tests que lo fijan: marca previa antes de todo `FECAESolicitar`, reconciliación en todo reintento con marca, envío sin confirmar congelado, el stub jamás opera en producción (sus dos guards) y el orden de locks.

**Fuera de alcance.** `zeep` sincrónico y el corte de 5 segundos de `pg_net` (`fiscal-cron-timeout-5s`), backoff y tope de intentos, validación de CUIT contra el padrón, apertura de producción para Responsables Inscriptos.

## Superficie frontend

**Sin superficie frontend.** Es interno del relay: no hay pantalla, menú ni texto nuevo. Lo único que toca `frontend/` son los tipos generados de la base (`lib/database.types.ts`).

## Capabilities

### New Capabilities

_(ninguna)_

### Modified Capabilities

- `afip-fiscal-document`: identidad, vigencia y reúso del ticket también en la reconciliación; la caché no cambia el resultado; renovación única ante un ticket rechazado; activación por ambiente.
- `afip-platform-credential`: el ticket del representante como secreto de plataforma: quién puede leerlo, cómo se guarda y dónde no puede aparecer.

## Impact

- **Base.** Una migración: `platform_wsaa_tickets` (columnas, clave, privilegios) y eliminación de `wsaa_access_tickets`. Número: el siguiente libre al momento del apply. Gate SQL nuevo en `KPI_Validation.yml`.
- **Backend.** `services/fiscal/wsfe_adapter.py`, `adapter_factory.py`, `ticket_cache_port.py` (pasa a asíncrono), `fiscal_profile_service.py`, `routers/fiscal.py`, `scripts/backfill_fecha_comprobante.py`, `core/config.py`. Nuevos: un repository y la implementación de la caché. Se elimina `wsaa_ticket_cache.py`.
- **Dependencias.** Ninguna nueva: `cryptography` ya se usa para firmar el ingreso a WSAA.
- **Convive con** `fiscal-config-rol-guard` (toca `routers/fiscal.py`, `fiscal_profile_service.py` y `wsfe_adapter.py`) y `factura-a-b-responsable-inscripto` (relay y repository). Orden en el design, D13.

## Qué necesito del PO

1. Tu aprobación del proposal y la respuesta a las cuatro preguntas. Con un «dale» quedan todas por la recomendada.
2. Después de la Entrega B: cuatro emisiones seguidas con la cuenta de pruebas en homologación.
3. Antes de la Entrega C: tu visto bueno escrito para producción.

No hace falta ninguna credencial, variable ni trámite.

## Open Questions

| # | Pregunta | Recomendación |
|---|---|---|
| OQ-1 | ¿Qué se hace con la tabla y la clase viejas, del certificado por cuenta? | **Eliminarlas.** Nunca guardaron un ticket y son la causa de que se confundiera el modelo. La alternativa es dejar la tabla cerrada y vacía |
| OQ-2 | ¿Quién conserva acceso a la tabla del ticket? | **Nadie salvo su dueño.** Pediste «sólo el rol de servicio». El relay no entra con `service_role`: usa la conexión directa del backend, que es la dueña de la tabla. `service_role` es la llave de la API REST y de las Edge Functions, y ninguna necesita el ticket. La alternativa es dejárselo a `service_role`: funciona igual, con una puerta más |
| OQ-3 | ¿Cómo se guarda el ticket? | **Cifrado, con una clave derivada de la clave privada del representante de ese ambiente.** Hoy quien sólo puede leer la base (panel, herramientas, respaldos) no puede facturar. Con el ticket en claro, sí podría. No suma variables. Alternativas: cifrarlo con una variable nueva que cargás vos en Render, o guardarlo en claro |
| OQ-4 | ¿Se activa por etapas? | **Sí: homologación primero, producción en otro PR.** La alternativa es activar los dos ambientes juntos: ahorra un PR y estrena el cambio con facturas reales |

**Respuesta (2026-12-31).** El PO aprobó el proposal («Dale, apruebo») con OQ-1 a OQ-4 por la opción recomendada. Design, specs y tasks no cambian. Quedan de su parte las cuatro emisiones en homologación después de la Entrega B y el visto bueno escrito antes de la Entrega C.
