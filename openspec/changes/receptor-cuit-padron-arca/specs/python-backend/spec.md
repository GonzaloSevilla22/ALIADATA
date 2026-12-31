## MODIFIED Requirements

### Requirement: Service-role pool initialization (C-17)

El módulo `backend/core/database.py` SHALL exponer `get_service_conn()` como dependencia FastAPI que provee una conexión asyncpg usando el pool regular (usuario `postgres` con BYPASSRLS), separado del pool con JWT-passthrough para usuarios autenticados.

#### Scenario: Service pool es inicializado al startup

- **WHEN** la aplicación FastAPI arranca
- **THEN** `init_pool()` inicializa el pool compartido y `get_service_conn()` retorna una conexión válida sin JWT-passthrough

#### Scenario: get_service_conn está confinado a los routers exentos (webhooks/relays y disparadores de plataforma)

- **WHEN** cualquier router distinto de `payments`, `fiscal` y `outbox` es llamado
- **THEN** usa `get_db_conn` (JWT-passthrough pool), no `get_service_conn`
- **AND** dentro de `payments`, `fiscal` y `outbox` cada dependencia de `get_service_conn` corresponde a una de las cuatro categorías exentas del requirement "Separación explícita entre el contexto de conexión de request y el de servicio": (a) un camino de máquina sin usuario final (`payments.mercadopago_webhook`, `fiscal.process_pending_cae_cron`); (b) un endpoint gateado por `require_platform_admin`/`require_admin` que opera a través de todas las cuentas por diseño (`outbox.process_pending_outbox`, y los endpoints de administración de `payments`: `list_ambiguous_subscriptions`, `resolve_ambiguous_subscription_endpoint`, `replay_subscription_charges_endpoint`, `discard_ambiguous_subscription_endpoint`, `list_recent_subscriptions_endpoint`, `search_accounts`, `list_payment_receipts`, `download_payment_receipt`, `resend_payment_receipt`); (c) un endpoint de autoservicio de suscripción que atiende a un usuario autenticado pero resuelve la cuenta explícitamente por `Depends(get_account_id)` y filtra por ella en cada consulta, sin apoyarse en RLS (`payments.create_subscription`, `payments.get_subscription_status`, `payments.delete_subscription`); o (d) la verificación del CUIT de un cliente en el padrón de ARCA (`fiscal.check_receptor`), que autoriza al usuario y resuelve su cuenta por el contexto de request y usa el de servicio sólo para el ticket de acceso de la plataforma, el interruptor y el guardado del resultado de esa cuenta

#### Scenario: Exception handler global captura errores asyncpg
- **WHEN** cualquier endpoint lanza `asyncpg.PostgresError` no manejado explícitamente
- **THEN** el exception handler registrado en `main.py` lo convierte en respuesta HTTP con código y mensaje apropiado según `core/errors.py`

### Requirement: Separación explícita entre el contexto de conexión de request y el de servicio

El backend SHALL exponer dos contextos de conexión a base de datos, con contratos distintos y documentados:

- **Contexto de request**: para toda operación originada por un usuario autenticado. Inyecta los claims del usuario con alcance transaccional, opera dentro de una transacción explícita por request, y queda sujeto a la evaluación de las policies de seguridad a nivel de fila.
- **Contexto de servicio**: para operaciones de máquina sin usuario (recepción de avisos de pago, procesos programados, tareas en segundo plano). NOT SHALL inyectar claims de usuario ni quedar envuelto en la transacción de un request, porque opera de forma transversal a las cuentas por diseño.

Cada punto de entrada del backend SHALL declarar cuál de los dos contextos usa. Un endpoint que atiende a un usuario autenticado NOT SHALL usar el contexto de servicio, salvo que caiga en una de cuatro categorías verificadas: (a) un camino de máquina sin usuario final (`payments.mercadopago_webhook`, `fiscal.process_pending_cae_cron`); (b) un endpoint gateado por un guard de administrador de plataforma (`require_platform_admin`/`require_admin`) que lo habilita a operar a través de todas las cuentas por diseño (`outbox.process_pending_outbox`, `payments.list_ambiguous_subscriptions`, `payments.resolve_ambiguous_subscription_endpoint`, `payments.replay_subscription_charges_endpoint`, `payments.discard_ambiguous_subscription_endpoint`, `payments.list_recent_subscriptions_endpoint`, `payments.search_accounts`, `payments.list_payment_receipts`, `payments.download_payment_receipt`, `payments.resend_payment_receipt`); (c) un endpoint de autoservicio de suscripción que resuelve la cuenta explícitamente por `Depends(get_account_id)` y filtra por ella en cada consulta, sin apoyarse en RLS (`payments.create_subscription`, `payments.get_subscription_status`, `payments.delete_subscription`); o (d) la verificación del CUIT de un cliente en el padrón de ARCA (`fiscal.check_receptor`), que autoriza al usuario y resuelve su cuenta por el contexto de request y usa el de servicio sólo para el ticket de acceso de la plataforma, el interruptor y el guardado del resultado de esa cuenta. Cualquier endpoint nuevo que no encaje en ninguna de estas cuatro categorías NOT SHALL usar el contexto de servicio.

#### Scenario: Un endpoint de usuario usa el contexto de request

- **WHEN** un usuario autenticado ejercita cualquier endpoint de negocio
- **THEN** la conexión proviene del contexto de request, con sus claims inyectados y dentro de su transacción

#### Scenario: El aviso de pago usa el contexto de servicio

- **WHEN** llega un aviso de pago del proveedor de cobros, sin usuario autenticado
- **THEN** la operación usa el contexto de servicio y se completa sin requerir claims de usuario

#### Scenario: Una tarea en segundo plano no reutiliza la conexión del request

- **GIVEN** un endpoint que agenda trabajo para después de responder
- **WHEN** ese trabajo se ejecuta
- **THEN** obtiene su propia conexión del contexto de servicio, sin depender de la conexión ni de la transacción del request que ya terminó

#### Scenario: La verificación del CUIT separa los dos contextos

- **WHEN** un usuario verifica el CUIT de un cliente en el padrón de ARCA
- **THEN** la autorización y la cuenta salen del contexto de request, que se cierra antes de llamar a ARCA
- **AND** el contexto de servicio se usa sólo para el ticket, el interruptor y el resultado, siempre con la cuenta ya autorizada

#### Scenario: Un usuario sin permiso no llega al contexto de servicio

- **WHEN** un usuario que no puede guardar clientes pide la verificación
- **THEN** se rechaza en el contexto de request, sin abrir el de servicio y sin llamar a ARCA
