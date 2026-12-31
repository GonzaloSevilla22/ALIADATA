# Estado de la entrega 11.0 (tareas 11.0a y 11.0b)

Rama: `opsx/factura-a-b-responsable-inscripto-apply-ambiente` (desde `origin/main` 75b49877).
Migración: `20261099000001_fiscal_documento_ambiente.sql`.

## Hecho
- Base local en 345 migraciones: los cuatro md5 coinciden con los vivos de producción.
- Línea base: 40 gates SQL que tocan las tablas y funciones, en verde.
- Gate nuevo en rojo (`gate-ambiente-rojo.log`).

## Falta
- Ensayo del backfill, migración, rollback, tests de integración, CI, artefactos, PR.

## Próximo paso
Sembrar el ensayo del backfill (antes de crear la migración).
