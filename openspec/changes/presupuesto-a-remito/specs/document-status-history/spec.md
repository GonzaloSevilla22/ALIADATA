## MODIFIED Requirements

### Requirement: Seed del catálogo refleja las máquinas de estado vigentes

El sistema SHALL sembrar el catálogo con las transiciones que las tablas de documentos permiten actualmente: Quote (`draft→sent`, `draft|sent→accepted`, `draft|sent→expired`, `draft|sent→rejected`, la reapertura por edición `expired|rejected→draft`, el paso a remito `draft|sent→delivered` y la reapertura por anulación del remito `delivered→draft|sent`), SalesOrder (`draft→confirmed`, `confirmed→canceled`), FiscalDocument (`pending_cae→authorized`, `pending_cae→rejected`, `pending_cae→voided`), CashSession (`open→closed`), ReconciliationSession (`open→closed`), StockTransfer (terminal en `completed`), más la fila de creación (`from_status = NULL`) de cada tipo. El sistema NOT SHALL sembrar transiciones que ninguna operación vigente ejecuta.

Para Quote, un estado SHALL estar marcado como terminal (`is_terminal_to`) sólo si no tiene transiciones salientes catalogadas, y el único estado terminal SHALL ser `accepted`: `expired` y `rejected` admiten la reapertura a `draft` al editar el presupuesto, y `delivered` admite la vuelta a `draft` o `sent` al anular su remito, y por eso NOT SHALL estar marcados como terminales. El paso a remito SHALL declarar los roles vendedor, administrador y dueño; la vuelta desde `delivered` SHALL ser una transición de sistema, sin rol, porque sólo la produce la anulación del remito, que ya exige administrador o dueño.

#### Scenario: El seed cubre las transiciones ejecutadas por los RPCs actuales
- **WHEN** cualquier RPC de transición vigente registra su cambio de estado
- **THEN** la transición correspondiente existe en el catálogo y el registro tiene éxito

#### Scenario: Transiciones sin operación no se siembran
- **WHEN** una transición es posible en el modelo pero ningún RPC la ejecuta (por ejemplo reabrir una sesión de caja cerrada, `cash_session closed → open`)
- **THEN** esa transición no está en el seed inicial y se agregará cuando exista la operación que la aplique

#### Scenario: La reapertura del presupuesto está catalogada
- **WHEN** la edición de un presupuesto en `expired` o `rejected` registra su vuelta a `draft`
- **THEN** la transición existe en el catálogo, con los roles de vendedor, administrador y dueño, y el registro tiene éxito

#### Scenario: Sólo accepted es terminal para el presupuesto
- **WHEN** se consulta `is_terminal_status` para `quote` en `accepted`, `delivered`, `expired` y `rejected`
- **THEN** sólo `accepted` es terminal, y ninguna transición de `quote` sale de un estado marcado terminal

#### Scenario: El paso a remito y su vuelta están catalogados
- **WHEN** se consultan las transiciones de `quote` desde y hacia `delivered`
- **THEN** existen exactamente `draft→delivered` y `sent→delivered`, con los roles vendedor, administrador y dueño, y `delivered→draft` y `delivered→sent`, sin rol
