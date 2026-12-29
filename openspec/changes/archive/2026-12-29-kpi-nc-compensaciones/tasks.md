## 1. Preparación

- [x] 1.1 `git fetch` y `ls supabase/migrations | tail`: confirmar que `20261097000001` está libre; si no, usar el siguiente y renombrar en estos artefactos
- [x] 1.2 Leer en prod (sólo `SELECT`) `pg_get_functiondef`, `COMMENT` y permisos de las cuatro funciones de design D6, y comparar el md5 de `prosrc` sin `\r`. Si alguno cambió, partir del cuerpo vivo y actualizar D6
- [x] 1.3 Repetir la medición del design (Context): `credit_note` totales, con evento de reversión y con evento de emisión. Si aparece una nota de crédito real, revisar D5 antes de seguir
- [x] 1.4 Guardar en `openspec/changes/kpi-nc-compensaciones/evidence/` los conteos previos, sin ids, nombres ni importes de cuentas reales
- [x] 1.5 Red de seguridad: correr en local `test_kpis.sql`, `test_kpis_edge_cases.sql`, `test_estadisticas_ventas.sql`, `test_estadisticas_ventas_e2.sql`, `test_op_money_footprint.sql`, `test_aging_reversal_pairing.sql`, `test_edicion_dinero_venta.sql`, `test_edicion_dinero_compra_gasto.sql`, `test_delete_guard_ledgers.sql`, `test_productos_costo_nullable.sql`, `test_ventas_unidades_conversion.sql`, `test_multiusuario_cuenta_activa.sql` y `test_function_acl_gate.sql`, y anotar el resultado

## 2. RED: gate SQL

- [x] 2.1 Crear `supabase/tests/test_kpi_nc_compensaciones.sql` en una transacción con `ROLLBACK`, con cuenta sembrada, dos sucursales, cliente, proveedor y formas de pago (molde: `test_edicion_dinero_venta.sql`). Toda degradación emite un mensaje que empieza con `GATE` y contiene `DEGRADED`
- [x] 2.2 Edición: venta a crédito de 1.000 creada con la RPC real y editada a 1.200. Esperar 1.200 en `get_dashboard_financials`, `rpc_dashboard_kpi_summary`, la fila `current` de `rpc_sales_evolution` y `rpc_period_comparison`, y 0 en el helper
- [x] 2.3 Borrado: venta al contado de 500 más venta a crédito de 1.000 borrada con la RPC real. Esperar 500 en las cuatro RPCs
- [x] 2.4 POS: venta a crédito con `rpc_quick_sale`, editada y luego borrada. Assertar que la compensación referencia la `sales_orders` (prueba de que la alternativa (b) es ambigua) y que no resta con filtro de su sucursal ni sin filtro
- [x] 2.5 Nota de crédito real con `rpc_issue_credit_note` sobre una orden de la sucursal A: resta sin filtro y en A, no resta en B, y queda con `is_compensation = false`. Repetir sobre una venta del POS ya editada: resta sólo la nota real
- [x] 2.6 «Cobrado»: venta a crédito editada sin cobros → 0; borrada → 0; con cobro parcial → el cobro; editada dos veces → 0; cambio de crédito a efectivo → el importe vigente; `NULL` con filtro de sucursal
- [x] 2.7 «Cobrado» entre meses: cargo del mes anterior (retroceder su `created_at` dentro del gate) editado en el mes actual, por formulario y por POS → 0 en ambos meses
- [x] 2.8 Marca: edición y borrado de compra a crédito dejan `debit_note` con `is_compensation = true`; un `sale` con la marca da `check_violation`
- [x] 2.9 Lo que no debe cambiar: saldo, `op_money_footprint` y aging del cliente iguales a los esperados después de editar y borrar
- [x] 2.10 Estructura: ningún read-model filtra `'credit_note'` fuera del helper; una sola definición de cada función; permisos según D6
- [x] 2.11 Ejecutar el gate y guardar la salida en rojo. Confirmar que falla por el doble descuento y no por la fixture

## 3. GREEN: migración

- [x] 3.1 Crear `supabase/migrations/20261097000001_kpi_nc_compensaciones.sql` con cabecera (causa, mediciones, md5 de partida, rollback), en LF
- [x] 3.2 Columnas `is_compensation` y backfill dentro del bloque condicionado a que la columna no exista (D5), con `NOTICE` del conteo; CHECK con guarda; `COMMENT` de las columnas
- [x] 3.3 `_pay_reverse_party_charge`: marcar la fila recién insertada en las dos ramas (D2). Ningún otro cambio de comportamiento
- [x] 3.4 `reporting_credit_notes_in_window`: excluir `is_compensation`. Conservar la atribución de sucursal
- [x] 3.5 `rpc_period_comparison`: reemplazar `nc_a` y `nc_b` por el helper (D3)
- [x] 3.6 `rpc_dashboard_kpi_summary`: `charges_agg` con cargos netos por operación (D4). El resto del cuerpo queda igual
- [x] 3.7 Reafirmar permisos y `COMMENT` de las cuatro funciones; verificación final de introspección en la propia migración
- [x] 3.8 `supabase db reset` local y gate en verde

## 4. TRIANGULATE y regresión

- [x] 4.1 Backfill: en una transacción, quitar la columna, sembrar una compensación y una nota de crédito real con su evento, aplicar la migración y comprobar que marca sólo la compensación. Aplicarla otra vez y comprobar que nada cambia
- [x] 4.2 Mutaciones: quitar por separado el filtro del helper, la marca de cada rama y la compensación de `charges_agg`; el gate debe fallar en las cuatro
- [x] 4.3 `EXPLAIN ANALYZE` de `charges_agg` con un ledger de unas 10.000 filas; anotar el resultado en el design
- [x] 4.4 Repetir los gates de 1.5 y comparar con la línea base
- [x] 4.5 Crear `supabase/migrations_bak/rollback_20261097000001_kpi_nc_compensaciones.sql` y probar ida y vuelta en local

## 5. CI

- [x] 5.1 Cablear el gate en `KPI_Validation.yml` con `run_gate_strict.py` y sumarlo a `MONEY_GATES` en `backend/tests/test_gate_strict_detector.py`, que fija la cantidad (hoy 36) y la compara con el workflow
- [x] 5.2 Agregar la reaplicación de `20261097000001` **al final** de la cadena, después de `20261095000001`: dos pasadas sin tolerancia, `schema_snapshot` idéntico al eslabón previo y comprobación de los cuerpos finales
- [x] 5.3 Buscar en el workflow las cuatro funciones y sus md5. Si un paso anterior fija alguna, retirar o ajustar ese bloque en el mismo PR
- [x] 5.4 Correr la cadena completa en local o confirmar el paso en verde en el PR — confirmado: `validate-kpis` en verde en el PR #711 (9m10s), con la cadena de reaplicación completa

## 6. Frontend: textos y tipos

- [x] 6.1 RED: en `__tests__/dashboard-kpi-explanations.test.ts`, exigir que `month_sales`, `net_profit` y `month_net_profit` digan en `excludes` que editar o borrar una venta a cuenta corriente no cuenta como devolución, y que `month_sales` conserve «descontadas las devoluciones»
- [x] 6.2 GREEN: agregar en `lib/dashboard-kpi-explanations.ts` la línea «Ventas a cuenta corriente que editaste o borraste: no cuentan como devolución. La venta suma como quedó.» y actualizar en la cabecera el md5 de `rpc_dashboard_kpi_summary` y la fecha
- [x] 6.3 Agregar `is_compensation` a los dos ledgers en `lib/database.types.ts`
- [x] 6.4 `pnpm vitest run` de las suites de KPI y `tsc` sin errores nuevos
- [x] 6.5 Revisar el diálogo de «Ventas del mes» en escritorio y móvil, tema claro y oscuro

## 7. Cierre del apply

- [x] 7.1 `openspec validate kpi-nc-compensaciones --strict` y tabla de evidencia TDD
- [x] 7.2 Actualizar la ficha en `CHANGES.md` y sumar el humo a `docs/pendientes-manuales-po.md`; actualizar la cantidad de migraciones en `CLAUDE.md` y correr `python scripts/ci/check_docs_sync.py --fix`
- [x] 7.3 Abrir el PR. No mergear con checks en rojo

## 8. Después del merge

- [x] 8.1 Verificar en prod (sólo `SELECT`): versión, columnas y CHECK, 0 compensaciones sin marca, una definición por función y permisos
- [x] 8.2 Comparar, por cuenta afectada, «Ventas del mes» con el total de ventas del mes
- [ ] [PO] 8.3 Humo: «Ventas del mes» coincide con `/ventas` filtrado al mes; editar una venta a crédito de prueba mueve el Tablero sólo por la diferencia
