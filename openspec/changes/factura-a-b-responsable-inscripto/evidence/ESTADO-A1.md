# Estado del apply A1 (grupos 1-3, sólo base de datos)

Rama: `opsx/factura-a-b-responsable-inscripto-apply-a1` (desde `origin/main` 3716e99c).

## Hecho
- 1.1-1.7: proposal actualizado, número de migración libre (`20261098000001`), md5/ACL/COMMENT de prod = local (ver `linea-base.md`), llamadores, conteos, pines de firma, red de seguridad en verde.

## Pendiente
- 1.8 referencia de Factura C · grupo 2 (gate en rojo) · grupo 3 (migración, rollback, CI) · mensaje del frontend · PR.

## Próximo paso
Escribir `supabase/tests/test_factura_ab_responsable_inscripto.sql` y correrlo en rojo.
