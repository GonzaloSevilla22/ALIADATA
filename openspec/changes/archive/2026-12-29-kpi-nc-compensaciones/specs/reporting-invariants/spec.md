## MODIFIED Requirements

### Requirement: RN-D1 — Documentos cancelados jamás suman; las notas de crédito restan
Ningún read-model financiero SHALL incluir documentos cancelados/anulados en ingresos, costos ni cantidades. Las ventas legacy se anulan por DELETE físico con reposición de stock (quedan fuera por construcción); las `sales_orders` en estado `canceled` nunca escriben filas en `sales`. Las notas de crédito (registradas en `customer_account_movements` con `movement_type = 'credit_note'` y **sin** la marca `is_compensation`) SHALL restarse del revenue del período en el que fueron emitidas (`created_at`) en los read-models de ingresos (`rpc_dashboard_kpi_summary`, `rpc_period_comparison`, `get_dashboard_financials`). Excepción documentada: `rpc_dashboard_channel_margin` no resta NC hasta que exista una regla de atribución por canal (las NC no tienen canal — decisión D6).

Cuando el read-model se consulta con filtro de sucursal, la nota de crédito SHALL atribuirse a la sucursal de su documento origen (`customer_account_movements.reference_id` → `sales_orders.branch_id`, que es NOT NULL): la NC es el contra-documento de una venta que sí está filtrada por sucursal, y dejarla a nivel cuenta restaría las NC de toda la cuenta del revenue de una sola sucursal. Una NC cuya referencia no resuelva a una orden de venta no resta en ninguna sucursal bajo filtro (fail-closed), y sí resta en la vista sin filtro.

Una **compensación** (la reversión de un cargo que escriben la edición y el borrado de una venta a crédito, marcada `is_compensation = true`) NOT SHALL restarse del revenue en ningún read-model, con o sin filtro de sucursal: la tabla `sales` ya refleja el resultado de la edición o del borrado, y restar además la compensación descontaría la misma venta dos veces. La distinción SHALL leerse de la marca escrita por el productor y NOT SHALL inferirse de la referencia del movimiento, que en una venta del POS es la misma orden para una devolución real y para una compensación.

#### Scenario: Una nota de crédito resta del revenue del período de su emisión
- **GIVEN** una cuenta con $10.000 facturados en julio y una NC de $1.000 emitida en julio
- **WHEN** se calcula el revenue de julio en el dashboard o el comparativo
- **THEN** el revenue del período es $9.000 (la NC resta)
- **AND** el revenue de junio no cambia (la NC se imputa al período de emisión, no al de la venta original)

#### Scenario: Una orden cancelada no aporta a ningún KPI
- **GIVEN** una `sales_order` en estado `canceled` (nunca confirmada)
- **WHEN** se calcula cualquier KPI de ingresos, costos u operaciones
- **THEN** la orden no aporta filas a `sales` y por lo tanto no suma en ningún read-model

#### Scenario: La nota de crédito resta en la sucursal de su venta original
- **GIVEN** una NC de $1.000 sobre una orden de venta de la sucursal A, en una cuenta con sucursales A y B
- **WHEN** se consulta el revenue del período con filtro de sucursal A
- **THEN** el revenue de A se reduce en $1.000
- **AND** al consultar con filtro de sucursal B el revenue de B no se reduce
- **AND** al consultar sin filtro de sucursal la NC resta una sola vez

#### Scenario: Editar una venta a crédito no resta una devolución
- **GIVEN** una venta a crédito de $1.000 en el período
- **WHEN** se edita su importe a $1.200, lo que registra una compensación de $1.000 y un cargo de $1.200
- **THEN** el revenue del período es $1.200 en el Tablero, en la evolución de ventas y en el comparativo
- **AND** las notas de crédito informadas del período son $0

#### Scenario: Borrar una venta a crédito no resta una devolución
- **GIVEN** un período con una venta al contado de $500 y una venta a crédito de $1.000
- **WHEN** se borra la venta a crédito
- **THEN** el revenue del período es $500 (no −$500)

#### Scenario: Editar una venta del POS a crédito no resta en su sucursal
- **GIVEN** una venta del POS a crédito en la sucursal A, cuyo cargo referencia su orden de venta
- **WHEN** se edita y se consulta el revenue con filtro de sucursal A
- **THEN** el revenue de A es el importe editado, aunque la compensación referencie una orden de A

#### Scenario: Una devolución real sobre una venta editada sigue restando
- **GIVEN** una venta del POS a crédito que fue editada y sobre la que después se emite una nota de crédito real de $100
- **WHEN** se calcula el revenue del período
- **THEN** resta exactamente $100

### Requirement: La regla de notas de crédito existe una sola vez y los read-models diario y mensual coinciden
Los read-models diario (`get_dashboard_financials`) y mensual (`rpc_dashboard_kpi_summary`) SHALL informar el mismo ingreso devengado y la misma ganancia neta cuando se los consulta sobre la misma ventana, la misma cuenta y el mismo filtro de sucursal. Para garantizarlo, la regla de notas de crédito (tipo de movimiento, exclusión de las compensaciones, imputación por `created_at`, signo, y atribución de sucursal) SHALL estar implementada en un único helper de base de datos consumido por **todo** read-model que reste notas de crédito —el diario, el mensual, la evolución de ventas (`rpc_sales_evolution`) y el comparativo (`rpc_period_comparison`)—, nunca replicada en cada RPC.

Este requirement nace de una divergencia real: el mensual restaba las NC y el diario no, así que dos tarjetas del mismo Tablero informaban ganancias distintas de la misma ventana sin que nada lo detectara.

#### Scenario: Diario y mensual informan la misma ganancia neta
- **GIVEN** una ventana con ventas, gastos, compras y al menos una nota de crédito
- **WHEN** se consultan el read-model diario y el mensual sobre esa misma ventana y cuenta
- **THEN** ambos devuelven la misma ganancia neta
- **AND** ambos devuelven el mismo ingreso devengado

#### Scenario: La coincidencia se sostiene con filtro de sucursal
- **GIVEN** la misma ventana consultada con un filtro de sucursal
- **WHEN** se comparan el read-model diario y el mensual
- **THEN** ambos devuelven la misma ganancia neta y el mismo ingreso devengado

#### Scenario: Un cambio en la regla de NC no puede desalinearlos
- **GIVEN** una modificación de la regla de notas de crédito
- **WHEN** se implementa
- **THEN** se aplica en el helper único que todos los read-models que restan notas de crédito consumen, y un gate automatizado verifica que sigan coincidiendo

#### Scenario: Ningún read-model lee el tipo de movimiento por su cuenta
- **WHEN** se inspeccionan los cuerpos vigentes de los read-models que restan notas de crédito
- **THEN** ninguno filtra `customer_account_movements` por `movement_type = 'credit_note'` fuera del helper único

### Requirement: RN-D3 — Ingresos percibidos y devengados como métricas separadas
El sistema SHALL distinguir: **devengado** (`invoiced_revenue`) = Σ `COALESCE(total, amount)` de ventas del período − Σ NC del período; **percibido** (`collected_revenue`) = devengado − Σ cargos **netos** a cuenta corriente del período (`customer_account_movements.movement_type = 'sale'` más las compensaciones de esos cargos) + Σ cobros del período (`payments_received.created_at` en el período). Semántica de caja: un cobro suma al percibido del período en que se registra, aunque la venta sea de un período anterior. La rama `mp_status = approved` de RN-D3 es N/A: no existe pasarela de cobro MercadoPago a clientes finales (MP procesa solo el billing de la plataforma).

El cargo neto SHALL calcularse por operación: la suma de todos los cargos de la operación y de sus compensaciones, imputada al período del **primer** cargo de esa operación. El cargo de una venta del POS (que referencia la orden) y el que registra su edición (que referencia la operación) SHALL contarse como la misma operación. Así, una venta editada resta su importe vigente una sola vez y una venta borrada no resta nada, igual que en `sales`.

El par cargos + cobros es una métrica de **nivel cuenta** y no se filtra por sucursal: los cargos son atribuibles vía el documento origen, pero los cobros no lo son (`payments_received` no tiene sucursal y su `reference_sale_id` es opcional y en la práctica nulo), y `percibido = devengado − cargos + cobros` es una identidad cuyos tres términos deben vivir en el mismo universo. En consecuencia, cuando el read-model se consulta con filtro de sucursal, `collected_revenue` y `prev_collected_revenue` SHALL devolverse como `NULL` —métrica no computable por sucursal— en lugar de un valor que mezcle un devengado de sucursal con movimientos de toda la cuenta. Esta excepción queda documentada acá conforme al requirement de filtro uniforme.

#### Scenario: Venta a cuenta corriente devenga pero no percibe
- **GIVEN** una venta de $5.000 confirmada a cuenta corriente (cargo de $5.000 en `customer_account_movements`) en el período
- **WHEN** se calculan las métricas del período
- **THEN** `invoiced_revenue` incluye los $5.000 y `collected_revenue` no los incluye

#### Scenario: El cobro de cta cte percibe en el período del cobro
- **GIVEN** la venta anterior, cobrada con un `payment_received` de $5.000 el mes siguiente
- **WHEN** se calculan las métricas del mes siguiente
- **THEN** `collected_revenue` del mes siguiente incluye los $5.000 y `invoiced_revenue` de ese mes no los incluye

#### Scenario: Cuenta sin cuenta corriente percibe todo lo devengado
- **GIVEN** una cuenta cuyas ventas son todas de contado (sin movimientos de cta cte)
- **WHEN** se calculan las métricas de cualquier período
- **THEN** `collected_revenue = invoiced_revenue`

#### Scenario: El percibido no es computable por sucursal
- **GIVEN** una cuenta con movimientos de cuenta corriente y más de una sucursal
- **WHEN** se consulta el resumen del período con filtro de sucursal
- **THEN** `collected_revenue` y `prev_collected_revenue` son `NULL`
- **AND** `invoiced_revenue` sí se calcula, filtrado por esa sucursal

#### Scenario: Una venta a crédito editada no altera el percibido
- **GIVEN** un período cuya única actividad es una venta a crédito de $1.000 sin cobros
- **WHEN** se edita su importe a $1.200
- **THEN** `invoiced_revenue` es $1.200 y `collected_revenue` es $0

#### Scenario: Una venta a crédito borrada no altera el percibido
- **GIVEN** un período con una venta al contado de $500 y una venta a crédito de $1.000 sin cobros
- **WHEN** se borra la venta a crédito
- **THEN** `invoiced_revenue` y `collected_revenue` son $500

#### Scenario: La edición en un mes posterior no mueve el cargo de mes
- **GIVEN** una venta a crédito de $1.000 de noviembre, sin cobros
- **WHEN** se edita en diciembre a $1.200 conservando su fecha
- **THEN** `collected_revenue` de noviembre es $0 y el de diciembre también es $0
