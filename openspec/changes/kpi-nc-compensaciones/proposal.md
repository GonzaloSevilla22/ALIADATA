## Why

«Ventas del mes» del Tablero da menos que el total de `/ventas` del mismo mes. La diferencia es exactamente lo que el sistema escribe en la cuenta corriente cuando se **edita o se borra** una venta a crédito: una compensación con tipo `credit_note`, que los reportes restan como si fuera una devolución. Pero `sales` ya refleja la edición o el borrado, así que la venta vieja se descuenta dos veces.

Medido en prod (sólo lectura, 2026-12-29): 17 movimientos `credit_note` desde agosto de 2026, los 17 compensaciones (7 por borrado, 10 por edición); 2 cuentas afectadas en diciembre; 0 notas de crédito reales emitidas alguna vez. Hoy, el 100 % de lo que el Tablero resta como «devoluciones» es un error. Aprobado por el PO («dale») el 2026-12-29.

## What Changes

- **Marca al escribir**: `customer_account_movements` y `supplier_account_movements` suman `is_compensation`. La fija el helper compartido de reversión, por el que pasan todas las ediciones y borrados.
- **Backfill** de las compensaciones existentes, sin tocar importes, saldos ni fechas.
- **El helper único de notas de crédito excluye las compensaciones.** Con eso se corrigen «Ventas del mes», las dos ganancias netas, el gráfico del Tablero y `/estadisticas`, sin tocar esas RPCs.
- **`rpc_period_comparison` pasa a usar el helper único.** Hoy tiene su propia copia de la regla y el mismo error; alimenta `/reportes/comparativo`, su análisis de IA y el Copiloto.
- **«Cobrado» usa cargos netos.** Tiene un segundo doble descuento que el helper no arregla: suma como cargo el importe viejo y el nuevo de una venta editada, y el de una venta ya borrada.
- **Textos «de dónde sale»**: tres tarjetas aclaran que editar o borrar una venta a cuenta corriente no cuenta como devolución.
- Una nota de crédito real (`rpc_issue_credit_note`) sigue restando y atribuyéndose a su sucursal igual que hoy.

Sin cambios incompatibles: ninguna firma ni columna de salida cambia. Los números históricos de las cuentas afectadas **suben** al valor correcto al desplegar.

**Sin superficie frontend nueva más allá de los textos de explicación**: el diálogo ya existe y se abre desde las tarjetas del Tablero.

## Capabilities

### New Capabilities

Ninguna.

### Modified Capabilities

- `reporting-invariants`: las compensaciones no restan (RN-D1); la regla única alcanza a todos los read-models que restan notas de crédito; el percibido usa cargos netos por operación (RN-D3).
- `dashboard-kpi-summary`: cálculo mensual, «Cobrado» y textos de explicación.
- `comparative-reports`: el comparativo consume el helper único.
- `customer-account`: marca `is_compensation` en el ledger y en la reversión.
- `supplier-account`: la misma marca, por simetría.
- `party-account-charge`: el helper de reversión es el único productor de la marca.

## Impact

- **Base de datos**: migración `20261096000001_kpi_nc_compensaciones.sql` (o el siguiente número libre). Dos columnas y dos CHECK; `CREATE OR REPLACE` de cuatro funciones: `_pay_reverse_party_charge`, `reporting_credit_notes_in_window`, `rpc_period_comparison` y `rpc_dashboard_kpi_summary`.
- **CI**: gate SQL nuevo y paso de reaplicación en `KPI_Validation.yml`.
- **Frontend**: `lib/dashboard-kpi-explanations.ts`, su test y `lib/database.types.ts`.
- **Backend y Edge Functions**: sin cambios.
- **Governance**: MEDIO. Es reporting; el único cambio en un camino que escribe dinero es la marca.
