## MODIFIED Requirements

### Requirement: Ledger append-only de movimientos con balance_after
El sistema SHALL proveer un ledger `customer_account_movements` (`id`, `customer_account_id` FK→`customer_accounts`, `account_id` desnormalizado para RLS, `amount numeric(15,2)`, `balance_after numeric(15,2)`, `movement_type` CHECK `sale|payment_received|payment_received_reversal|credit_note|adjustment`, `reference_id uuid` nullable, **`due_date date` nullable**, `created_by`, `created_at`). El ledger SHALL ser **append-only**: la RLS SHALL tener únicamente política SELECT (sin UPDATE ni DELETE). Cada movimiento SHALL persistir su `balance_after` (saldo de la cuenta tras aplicar el movimiento). El `balance_after` SHALL computarse a partir del saldo materializado de la cabecera bajo `SELECT ... FOR UPDATE`, **nunca** sumando el ledger en el hot path.

El tipo `payment_received_reversal` SHALL designar la anulación de un cobro y SHALL postearse con importe **positivo** (repone la deuda). SHALL ser un tipo propio y SHALL NOT reutilizarse `credit_note` para expresarlo: `credit_note` designa la reversión de un **cargo** y se postea negativo, de modo que un `credit_note` positivo invertiría el significado del tipo para todo lector que dependa de su signo. Tampoco SHALL reutilizarse `adjustment`, reservado a la corrección manual.

`due_date` SHALL designar el **vencimiento del cargo** y SHALL poblarse únicamente en los movimientos que constituyen un cargo; en los demás SHALL quedar nulo. SHALL escribirse en el mismo `INSERT` que crea el movimiento y NO SHALL actualizarse después salvo por la corrección puntual y auditada que describe la capability `receivables-aging` ("Cambiar el vencimiento de un cargo abierto") — la única excepción a la inmutabilidad de un movimiento ya confirmado, y sólo sobre esta columna. Su ausencia SHALL significar **"cargo sin vencimiento"**, y los movimientos anteriores a la incorporación de la columna SHALL conservarla nula, sin backfill.

La ampliación del CHECK SHALL ser aditiva e idempotente: ninguna fila existente SHALL ser invalidada ni reescrita. La incorporación de `due_date` SHALL ser igualmente aditiva y nullable: NO SHALL requerir valor para las filas existentes ni imponer restricción alguna sobre ellas.

El ledger SHALL llevar además la marca `is_compensation boolean NOT NULL DEFAULT false`, que distingue la reversión de un cargo escrita por la edición o el borrado de una venta (marca verdadera) de una nota de crédito real (marca falsa). Sólo un movimiento `credit_note` SHALL poder llevarla, y un CHECK SHALL garantizarlo. La marca SHALL quedar fijada en la misma transacción que crea el movimiento, por el helper compartido de reversión, antes de que la fila sea visible para otra sesión, y NOT SHALL cambiar después. NOT SHALL alterar el saldo, el importe, el tipo ni la imputación del movimiento.

#### Scenario: movimiento persiste balance_after
- **WHEN** se postea un movimiento de `amount = 1000` sobre una cuenta con `balance = 0`
- **THEN** la fila del ledger tiene `balance_after = 1000` y la cabecera `customer_accounts.balance` queda en `1000`

#### Scenario: ledger es append-only
- **WHEN** un usuario intenta UPDATE o DELETE sobre `customer_account_movements`
- **THEN** la operación es denegada por RLS (no hay política de UPDATE/DELETE)

#### Scenario: movement_type fuera del dominio es rechazado
- **WHEN** se intenta insertar un movimiento con `movement_type = 'foo'`
- **THEN** el CHECK rechaza la fila (`check_violation`)

#### Scenario: balance_after acumula correctamente en movimientos sucesivos
- **WHEN** sobre una cuenta en `balance = 0` se postea `+1000` (sale) y luego `−400` (payment_received)
- **THEN** el primer movimiento tiene `balance_after = 1000`, el segundo `balance_after = 600`, y la cabecera queda en `600`

#### Scenario: El enum incluye la reversa de cobro
- **WHEN** se inspecciona el CHECK de `customer_account_movements.movement_type`
- **THEN** incluye los cinco tipos `sale`, `payment_received`, `payment_received_reversal`, `credit_note` y `adjustment`

#### Scenario: Los movimientos históricos siguen siendo válidos tras ampliar el enum
- **GIVEN** los movimientos de cuenta corriente existentes al momento de la migración
- **WHEN** se amplía el CHECK con `payment_received_reversal`
- **THEN** ninguna fila existente es invalidada ni reescrita
- **AND** la ampliación es idempotente ante una reaplicación de la migración

#### Scenario: El cargo lleva su vencimiento y el cobro no
- **WHEN** se postea un cargo con vencimiento y luego un cobro sobre la misma cuenta
- **THEN** la fila del cargo lleva su `due_date` y la del cobro lo tiene nulo

#### Scenario: Los movimientos históricos quedan sin vencimiento
- **GIVEN** los movimientos existentes al momento de incorporar la columna
- **WHEN** se aplica la migración, incluso dos veces
- **THEN** todas esas filas quedan con vencimiento nulo, ninguna es reescrita y ninguna restricción nueva las invalida

#### Scenario: La única corrección posible sobre un movimiento persistido es su vencimiento

- **WHEN** quien puede escribir en la cuenta corrige el `due_date` de un cargo abierto vía la RPC dedicada (`receivables-aging`)
- **THEN** esa fila cambia únicamente su `due_date`; ningún otro campo del movimiento (`amount`, `movement_type`, `balance_after`, `reference_id`) se modifica jamás por ningún camino

#### Scenario: Sólo una nota de crédito puede ser compensación
- **WHEN** se intenta registrar un movimiento `sale` con `is_compensation = true`
- **THEN** el CHECK rechaza la fila (`check_violation`)

#### Scenario: Las compensaciones históricas quedan marcadas
- **GIVEN** los movimientos `credit_note` anteriores a la marca, todos escritos por una edición o un borrado
- **WHEN** se aplica la migración
- **THEN** quedan con `is_compensation = true`, sin cambios en su importe, saldo, referencia ni fecha
- **AND** una nota de crédito que tenga su evento de emisión no se marca

#### Scenario: Reaplicar la migración no vuelve a clasificar
- **GIVEN** la marca ya incorporada y una nota de crédito real posterior
- **WHEN** la migración se ejecuta otra vez
- **THEN** la nota de crédito real conserva `is_compensation = false`

### Requirement: Reversión del cargo de cuenta corriente por borrado de venta
El sistema SHALL registrar un movimiento de tipo `credit_note` por el importe negativo de la huella neta de cargo cuando se borra una venta que había generado un cargo en la cuenta corriente del cliente, dejando el saldo exactamente en el valor previo a esa venta. El movimiento SHALL llevar la misma referencia que el cargo que revierte —el `operation_id` en el camino del formulario, el `id` de la orden en el camino del POS—, para que la derivación del aging lo empareje con ese cargo, y SHALL llevar `is_compensation = true`, para que ningún reporte de ingresos lo lea como una devolución.

#### Scenario: Venta a crédito impaga
- **WHEN** se borra una venta que cargó la cuenta corriente de un cliente y el cargo sigue impago
- **THEN** se registra un movimiento `credit_note` por el importe negativo del cargo
- **AND** el movimiento lleva la misma referencia que el cargo que revierte y la marca de compensación
- **AND** el saldo del cliente vuelve exactamente al valor previo a la venta

#### Scenario: Venta sin cargo en cuenta corriente
- **WHEN** se borra una venta que no cargó ninguna cuenta corriente
- **THEN** no se registra ningún movimiento de cuenta corriente

#### Scenario: El ledger permanece append-only
- **WHEN** se compensa el cargo de una venta borrada
- **THEN** el movimiento original permanece en el ledger
- **AND** la compensación se expresa como un movimiento nuevo, no como una baja ni una modificación del original
