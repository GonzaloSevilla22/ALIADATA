# Estado del apply A1 (grupos 1-3, sólo base de datos)

Rama: `opsx/factura-a-b-responsable-inscripto-apply-a1` (desde `origin/main` 3716e99c).

## Hecho
- 1.1-1.7: proposal actualizado, número de migración libre (`20261098000001`), md5/ACL/COMMENT de prod = local (ver `linea-base.md`), llamadores, conteos, pines de firma, red de seguridad en verde.
- 1.8 y grupo 2: gate `test_factura_ab_responsable_inscripto.sql` en rojo (`gate-rojo.log`) y fixture `backend/tests/fixtures/factura_c_reference.json`.

## Pendiente
- Migración, rollback, CI (grupo 3) · mensaje del frontend · PR.

## Próximo paso
Escribir `supabase/migrations/20261098000001_factura_ab_responsable_inscripto.sql` hasta dejar el gate en verde.
