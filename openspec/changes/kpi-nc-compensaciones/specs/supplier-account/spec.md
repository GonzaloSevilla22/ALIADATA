## MODIFIED Requirements

### Requirement: Ledger append-only de movimientos del proveedor con balance_after
El sistema SHALL proveer un ledger `supplier_account_movements` (`id`, `supplier_account_id` FK→`supplier_accounts`, `account_id` desnormalizado para RLS, `amount numeric(15,2)`, `balance_after numeric(15,2)`, `movement_type` CHECK `purchase|payment_made|payment_made_reversal|debit_note|adjustment`, `reference_id uuid` nullable, **`due_date date` nullable**, `created_by`, `created_at`). El ledger SHALL ser **append-only** (RLS solo SELECT, sin UPDATE/DELETE). Cada movimiento SHALL persistir su `balance_after`, computado a partir del saldo materializado de la cabecera bajo `SELECT ... FOR UPDATE`, **nunca** sumando el ledger en el hot path.

El tipo `payment_made_reversal` SHALL designar la anulación de un pago a proveedor y SHALL postearse con importe **positivo** (repone la deuda con el proveedor). SHALL ser un tipo propio y SHALL NOT reutilizarse `debit_note`, que designa la reversión de un **cargo** y se postea negativo, ni `adjustment`, reservado a la corrección manual.

`due_date` SHALL designar el **vencimiento del cargo** —la fecha en que corresponde pagarle al proveedor— y SHALL poblarse únicamente en los movimientos que constituyen un cargo; en los demás SHALL quedar nulo. SHALL escribirse en el mismo `INSERT` que crea el movimiento y NO SHALL actualizarse después salvo por la corrección puntual y auditada que describe la capability `receivables-aging` ("Cambiar el vencimiento de un cargo abierto") — la única excepción a la inmutabilidad del ledger, y sólo sobre esta columna. Su ausencia SHALL significar "cargo sin vencimiento", y los movimientos anteriores a la incorporación de la columna SHALL conservarla nula, sin backfill. Es el espejo exacto del lado cliente.

La ampliación del CHECK SHALL ser aditiva e idempotente: ninguna fila existente SHALL ser invalidada ni reescrita. La incorporación de `due_date` SHALL ser igualmente aditiva y nullable.

El ledger SHALL llevar además la marca `is_compensation boolean NOT NULL DEFAULT false`, que distingue la reversión de un cargo escrita por la edición o el borrado de una compra (marca verdadera) de una nota de débito real (marca falsa). Sólo un movimiento `debit_note` SHALL poder llevarla, y un CHECK SHALL garantizarlo. La marca SHALL quedar fijada en la misma transacción que crea el movimiento, por el helper compartido de reversión, antes de que la fila sea visible para otra sesión, y NOT SHALL cambiar después. NOT SHALL alterar el saldo, el importe, el tipo ni la imputación del movimiento.

#### Scenario: movimiento persiste balance_after
- **WHEN** se postea un movimiento de `amount = 1000` (purchase) sobre una cuenta con `balance = 0`
- **THEN** la fila del ledger tiene `balance_after = 1000` y la cabecera `supplier_accounts.balance` queda en `1000`

#### Scenario: ledger es append-only
- **WHEN** un usuario intenta UPDATE o DELETE sobre `supplier_account_movements`
- **THEN** la operación es denegada por RLS

#### Scenario: movement_type fuera del dominio es rechazado
- **WHEN** se intenta insertar un movimiento con `movement_type = 'sale'` (tipo de cliente, no de proveedor)
- **THEN** el CHECK rechaza la fila (`check_violation`)

#### Scenario: El enum incluye la reversa de pago
- **WHEN** se inspecciona el CHECK de `supplier_account_movements.movement_type`
- **THEN** incluye los cinco tipos `purchase`, `payment_made`, `payment_made_reversal`, `debit_note` y `adjustment`

#### Scenario: Los movimientos históricos siguen siendo válidos tras ampliar el enum
- **GIVEN** los movimientos de cuenta corriente de proveedor existentes al momento de la migración
- **WHEN** se amplía el CHECK con `payment_made_reversal`
- **THEN** ninguna fila existente es invalidada ni reescrita
- **AND** la ampliación es idempotente ante una reaplicación de la migración

#### Scenario: El cargo de compra lleva su vencimiento y el pago no
- **WHEN** se postea un cargo por una compra a crédito con vencimiento y luego un pago sobre la misma cuenta
- **THEN** la fila del cargo lleva su `due_date` y la del pago lo tiene nulo

#### Scenario: Los movimientos históricos de proveedor quedan sin vencimiento
- **GIVEN** los movimientos existentes al momento de incorporar la columna
- **WHEN** se aplica la migración, incluso dos veces
- **THEN** todas esas filas quedan con vencimiento nulo y ninguna es reescrita

#### Scenario: La única corrección posible sobre un movimiento persistido es su vencimiento

- **WHEN** quien puede escribir en la cuenta corrige el `due_date` de un cargo de compra abierto vía la RPC dedicada (`receivables-aging`)
- **THEN** esa fila cambia únicamente su `due_date`; ningún otro campo del movimiento se modifica jamás por ningún camino

#### Scenario: La compensación de una compra a crédito queda marcada
- **WHEN** se edita o se borra una compra a crédito que cargó la cuenta del proveedor
- **THEN** el movimiento `debit_note` resultante tiene `is_compensation = true`
