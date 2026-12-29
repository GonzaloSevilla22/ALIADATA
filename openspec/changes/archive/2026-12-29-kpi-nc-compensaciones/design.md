## Context

Editar o borrar una venta a crédito revierte su cargo con `_pay_reverse_party_charge`, que inserta `-importe` con tipo `credit_note`. El mismo tipo usa `rpc_issue_credit_note`, el productor de devoluciones reales, que no tiene ningún llamador en la app. `reporting_credit_notes_in_window` suma todo `credit_note` y los reportes lo restan.

Consultado en prod el 2026-12-29 (sólo `SELECT`, última migración `20261095000001`):

| Medición | Resultado |
|---|---|
| Movimientos `credit_note` | 17, todos negativos, 2 cuentas, desde 2026-08-31 |
| … con su evento `CustomerAccountChargeReversed` | 17 |
| … cuya referencia es una `sales_orders` | 0 |
| Eventos `CreditNoteIssued` / claves de idempotencia `credit_note` | 0 / 0 |
| Movimientos `debit_note` de proveedor | 1, negativo |
| Triggers sobre los dos ledgers | ninguno |

**Quién lee `credit_note`** (barrido de `pg_proc.prosrc` en prod; ninguna vista lo hace):

| Función | Qué hace | Acción |
|---|---|---|
| `reporting_credit_notes_in_window` | regla única de NC | excluir compensaciones |
| `get_dashboard_financials`, `rpc_sales_evolution` | restan vía el helper | ninguna, lo heredan |
| `rpc_dashboard_kpi_summary` | resta vía el helper; además calcula «Cobrado» | corregir los cargos (D4) |
| `rpc_period_comparison` | **copia propia de la regla** | pasar al helper (D3) |
| `op_money_footprint`, `_customer_open_items` | saldo y aging | ninguna: ahí la compensación sí debe contar |
| `rpc_receivables_report` | consume `_customer_open_items` | ninguna |
| `rpc_product_ranking`, `rpc_sales_breakdown`, `rpc_product_profitability`, `reporting_sales_lines_in_window` | no restan NC | ninguna |

Las Edge Functions y el Copiloto leen estas RPCs y no vuelven a restar. `buildBusinessSnapshot.ts` ya no existe (se retiró en `ia-copilot-v2`).

## Goals / Non-Goals

**Goals**
- Los reportes restan sólo devoluciones reales.
- «Ventas del mes» coincide con el listado de ventas del mismo mes cuando no hay devoluciones.
- «Cobrado» no cambia por corregir una venta a crédito.
- La regla queda en un solo lugar.

**Non-Goals**
- Cambiar importes, saldos, tipos, eventos o asientos.
- Cambiar `rpc_issue_credit_note` o darle una pantalla.
- Cambiar el rótulo «Nota de crédito» del historial de cuenta corriente (OQ-3).

## Decisions

### D1. Marcar la compensación al escribirla

`is_compensation boolean NOT NULL DEFAULT false` en los dos ledgers, con CHECK: sólo `credit_note` (cliente) o `debit_note` (proveedor) puede llevarla. Es aditiva: ningún lector que no la mire cambia.

Un booleano alcanza: la pregunta es una sola, y edición o borrado ya se distinguen por los eventos y la auditoría.

Alternativas descartadas:

- **(a) Un `movement_type` nuevo.** Cambia el CHECK, `op_money_footprint`, `_customer_open_items`, `_account_aging_sql.py`, los schemas del backend y el historial del frontend. Olvidar uno rompe un saldo o el aging, no un reporte. Demasiado riesgo para un arreglo de lectura.
- **(b) Distinguir al leer por `reference_id` → `sales_orders`.** Es **ambigua, verificado en el código**. `_c29_confirm_order_core` (vigente en `20261091000001`) registra el cargo del POS con `p_sales_order_id` como referencia. El borrado busca la huella con `[operación, orden]` y la edición usa la misma huella; los dos compensan con la referencia de esa huella. La compensación de una venta del POS referencia entonces la orden, igual que una devolución real. Los 0 casos en prod sólo dicen que nadie editó ni borró todavía una venta del POS a crédito.
- **(c) Distinguir al leer por eventos del outbox.** Los eventos sirven como evidencia para un backfill, pero haría depender cada KPI de una cola de mensajes.

### D2. La marca la fija `_pay_reverse_party_charge`, con un `UPDATE` de la fila recién insertada

El helper recibe el id del movimiento de `c30_register_*_account_movement` y marca esa fila en la misma transacción. Ninguna otra sesión la ve sin marca. Firma, traducción a `P0425` y evento no cambian.

La alternativa es sumar un parámetro a los dos `c30_register_*`. Evita el `UPDATE`, pero cambia la firma de los helpers por los que pasa todo cargo y cobro: exige `DROP` + `CREATE`, reafirmar permisos y ajustar gates que nombran la firma de 5 argumentos. Además, la cadena de reaplicación de CI recrea esa firma y dejaría dos versiones ambiguas (`42725`).

El ledger es append-only y la spec de `customer-account` declara `due_date` como única excepción. El delta lo precisa: la inmutabilidad rige para movimientos **ya confirmados**, y la marca se fija antes. Ver OQ-1.

### D3. `rpc_period_comparison` consume el helper

Tiene dos copias de la regla (`nc_a`, `nc_b`). Se reemplazan por el helper con sucursal `NULL` y la misma ventana: desde `p_start` hasta `p_end + 1 día − 1 µs`, la forma que ya usa `rpc_sales_evolution`. `created_at` tiene precisión de microsegundos, así que equivale al `<` actual. Se suma sobre las cuentas activas, como en `get_dashboard_financials`.

### D4. «Cobrado» resta cargos netos por operación

`percibido = devengado − cargos + cobros`, donde «cargos» suma hoy todo `sale` positivo del período. Una venta a crédito de 1.000 editada a 1.200, sin cobros, debería dar 0:

| | Devengado | Cargos | «Cobrado» |
|---|---|---|---|
| Hoy | 1.200 − 1.000 | 2.200 | −2.000 |
| Sólo con el helper corregido | 1.200 | 2.200 | −1.000 |
| Con D4 | 1.200 | 1.200 | **0** |

`charges_agg` pasa a agrupar los movimientos `sale` y las compensaciones por operación:

- **Clave**: `COALESCE(so.sale_operation_id, cam.reference_id, cam.id)`, con `LEFT JOIN sales_orders so ON so.id = cam.reference_id`. Une el cargo original del POS (referencia la orden) con el de su edición (referencia la operación). El `operation_id` es estable al editar.
- **Período**: el del primer cargo de la operación. Con `created_at` de cada fila, editar en diciembre una venta de noviembre dejaría noviembre inflado y diciembre negativo.
- El prefiltro por ventana sale de la consulta, porque hay que ver la operación completa. El índice por `account_id` ya existe. El apply mide el plan con `EXPLAIN ANALYZE`.

Una venta registrada con fecha de otro mes conserva el desfase actual entre la fecha de la venta y la del cargo. No se toca.

### D5. Backfill: una vez y con evidencia

Dentro de un bloque que corre **sólo si la columna todavía no existe**, la migración la agrega y marca los `credit_note` y `debit_note` que cumplan:

- importe negativo, y
- en clientes, ningún evento `CreditNoteIssued` de la misma cuenta con esa orden de origen.

Se justifica por la medición: 17 de 17 tienen su evento de reversión y no existe ninguna nota de crédito real. La condición de columna ausente evita que una reaplicación futura clasifique como compensación una devolución real. La migración informa cuántas filas marcó, sin abortar por el conteo: puede haber ediciones nuevas entre hoy y el despliegue.

### D6. Punto de partida de cada función

El md5 de `prosrc` en prod (sin `\r`) coincide con el del archivo citado:

| Función | Última migración que la define | md5 de `prosrc` |
|---|---|---|
| `_pay_reverse_party_charge` | `20261005000001_delete_guard_ledgers` | `b63b0b0dc29ec395548e6ea113471f70` |
| `reporting_credit_notes_in_window` | `20260920000001_kpi_branch_nc_attribution` | `147a3947f524b77669d40abaea97d628` |
| `rpc_period_comparison` | `20260814000001_v3_reporting_invariants` | `21e0192da76da374b34c168a3d4194ce` |
| `rpc_dashboard_kpi_summary` | `20261062000001_ventas_unidades_conversion` | `bba246e4a9e507b19a56e1cc01ec8bcd` |

`get_dashboard_financials` (`20260916000001`) y `rpc_sales_evolution` (`20261024000001`) no se redefinen.

Ninguna firma cambia, así que va `CREATE OR REPLACE`. Igual se reafirman los permisos vigentes: los dos helpers sin `EXECUTE` para `anon` ni `authenticated`; las dos RPCs para `authenticated` y `service_role`, sin `anon`. Los `COMMENT` se conservan y se amplían.

### D7. Gate y CI

`supabase/tests/test_kpi_nc_compensaciones.sql` ejecuta las RPCs reales en una transacción con `ROLLBACK` (molde: `test_edicion_dinero_venta.sql`), así que no necesita borrar sucursales. Es un gate de dinero: corre con `run_gate_strict.py`.

La cadena de reaplicación de `KPI_Validation.yml` vuelve a dejar los cuerpos viejos de `_pay_reverse_party_charge` (`20261005000001`) y `rpc_dashboard_kpi_summary` (`20261042000001`). La migración nueva va **al final**, después de `20261095000001`. Ningún md5 de los pasos actuales fija las cuatro funciones, así que hoy no hay bloque que retirar; el apply lo vuelve a comprobar.

### Notas del apply (2026-12-29)

- **Número de migración**: `20261097000001`. El `20261096000001` ya lo usa otro change en curso (PR #709); el despliegue corre con `--include-all`, así que el orden de merge no importa.
- **`EXPLAIN ANALYZE` de D4**: con 10.000 movimientos en una sola cuenta, los cargos netos tardan 17,6 ms (0,9 ms de planificación; `HashAggregate` de 5.001 grupos, `hash left join` contra `sales_orders`). D4 queda.
- **Barrido estructural**: además del helper, `_customer_open_items` (aging) menciona `credit_note` y ahí la compensación **sí** cuenta; el gate la excluye de forma explícita.

## Risks / Trade-offs

- **Los números históricos suben sin aviso** → es la corrección pedida. Se mide antes y después por cuenta, y el PO avisa a las dos cuentas afectadas si quiere.
- **Un camino futuro compensa sin pasar por el helper** → volvería a restar. El gate ejecuta edición y borrado, desde el formulario y desde el POS, y la spec fija un único productor.
- **`UPDATE` sobre un ledger append-only** → acotado a la fila insertada por la misma transacción (D2, OQ-1).
- **Las pruebas insertan `credit_note` a mano** (`test_kpis_edge_cases`, `test_estadisticas_ventas`) → con `false` por defecto siguen siendo devoluciones reales y siguen restando.
- **Los textos del Tablero citan md5 de las RPCs** → se actualiza el de `rpc_dashboard_kpi_summary`.

**Defectos latentes de `rpc_issue_credit_note`, encontrados y no corregidos.** No afectan a nadie hoy porque nadie la llama, pero hay que resolverlos antes de darle una pantalla (candidato `nc-real-emision`):

1. Registra el importe **positivo**, así que la nota de crédito **aumenta** la deuda del cliente. Contradice su comentario y la spec de `customer-account`. El reporte no lo nota porque usa `ABS()`.
2. Borrar una venta que ya tiene una nota de crédito real deja la devolución restando sin su venta.
3. En «Cobrado», una nota de crédito real sobre una venta a crédito resta también de lo percibido.

## Migration Plan

1. Merge → CI aplica la migración: columnas, CHECK, backfill y funciones en una sola transacción.
2. Verificar en prod, sólo con `SELECT`: versión, 0 `credit_note` sin marca y sin evento de emisión, permisos, una sola definición por función.
3. Comparar «Ventas del mes» con el total de ventas del mes en las cuentas afectadas.
4. Humo del PO.

**Rollback**: `supabase/migrations_bak/rollback_20261097000001_kpi_nc_compensaciones.sql` restaura los cuatro cuerpos de D6. Las columnas quedan: no las lee nadie y conservan la clasificación.

## Open Questions

- **OQ-1. ¿`UPDATE` en la misma transacción o parámetro nuevo en `c30_register_*`?** Recomendado: **`UPDATE`** (D2). Mismo resultado visible y sin cambiar la firma de los helpers por los que pasa todo el dinero.
- **OQ-2. ¿Corregir «Cobrado» en este change?** Recomendado: **sí** (D4). Es el mismo error visto por el PO en otra línea de la misma tarjeta; sin D4 seguiría mal después del arreglo.
- **OQ-3. ¿Cambiar «Nota de crédito» por «Corrección de venta» en el historial del cliente cuando es una compensación?** Recomendado: **no ahora**, candidato `cuenta-corriente-rotulo-compensacion`. Exige exponer la marca por la API y tocar el historial y su impresión.
- **OQ-4. ¿Marcar también el ledger de proveedor?** Recomendado: **sí**. Ningún reporte lo lee hoy, pero el helper es el mismo y evita repetir el problema si un reporte de compras llega a restar notas de débito.
