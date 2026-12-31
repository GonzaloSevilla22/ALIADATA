# Estado de la entrega 11.0 (tareas 11.0a y 11.0b)

Rama: `opsx/factura-a-b-responsable-inscripto-apply-ambiente` (desde `origin/main` 75b49877).
Migración: `20261099000001_fiscal_documento_ambiente.sql` (D19, D20, D21 y D22).

## Hecho
- Base local en 345 migraciones: los cuatro md5 coincidían con los vivos de producción.
- Línea base: 40 gates SQL que tocan las tablas y funciones, en verde.
- Gate nuevo: rojo (`gate-ambiente-rojo.log`, `d22-rojo.log`) y verde (`gate-ambiente-verde.log`).
- Ensayo del backfill (`backfill-ensayo-*`) y del rollback, ida y vuelta (`rollback-11.0.sql`, `rollback-ensayo-salida.log`).
- Integración: rojo sin la migración (`integracion-ambiente-rojo.log`).
- Paso de idempotencia de CI ejecutado en local; gate cableado en CI y en `MONEY_GATES`.
- Artefactos del change y `openspec validate --strict`.

## Falta
- PR, CI, merge y verificación en producción (fuera de esta sesión).

## Próximo paso
Revisar y mergear el PR.
