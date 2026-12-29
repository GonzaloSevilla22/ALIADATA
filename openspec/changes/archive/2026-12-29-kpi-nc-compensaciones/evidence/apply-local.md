# Verificación local del apply (2026-12-29)

Stack aislado (sólo base), `supabase db reset` limpio con `20261097000001`; el backfill marca 0/0 en base vacía.

| Verificación | Resultado |
|---|---|
| Gate nuevo, antes de la migración | rojo: `GATE KPI-NC FAILED [2.2 editada diario]: esperaba <1200.00> y dio <200.00>` |
| Gate nuevo, después | 12 PASS, sin degradaciones |
| 13 gates de línea base (task 1.5), antes y después | mismos exit 0 y mismos conteos PASS (9, 18, 14, 11, 9, 3, 11, 6, 13, 15, 17, 21, ACL) |
| Backfill con fixtures (4.1) | marca 1 compensación de cliente y 1 de proveedor; la nota real no; segunda pasada 0/0 |
| Mutaciones (4.2) | filtro del helper, marca de cliente, marca de proveedor y compensación de `charges_agg`: el gate falla en las cuatro |
| `EXPLAIN ANALYZE` de los cargos netos, 10.000 movimientos en una cuenta | 17,6 ms de ejecución |
| Rollback y reaplicación (4.5) | md5 y permisos de prod restaurados; reaplicar deja los mismos cuerpos |
| Paso de reaplicación del workflow (5.2) | ejecutado aislado tras reaplicar `20261005000001`: verde |
