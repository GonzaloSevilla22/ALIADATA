# Estado del apply A1 (grupos 1-3, sólo base de datos)

Rama: `opsx/factura-a-b-responsable-inscripto-apply-a1` (desde `origin/main` 3716e99c).

## Hecho
- 1.1-1.7: proposal actualizado, número de migración libre (`20261098000001`), md5/ACL/COMMENT de prod = local (ver `linea-base.md`), llamadores, conteos, pines de firma, red de seguridad en verde.
- 1.8 y grupo 2: gate `test_factura_ab_responsable_inscripto.sql` en rojo (`gate-rojo.log`) y fixture `backend/tests/fixtures/factura_c_reference.json`.
- 3.1-3.10, 3.12: migración `20261098000001` en verde (`gate-verde.log`), `db reset` limpio (345), rollback probado ida y vuelta (md5/ACL/COMMENT y vista iguales a prod).
- Mensaje del token nuevo en el frontend (test en rojo y en verde).
- 3.13: pines de firma ajustados (8 gates + balanza), gate propio en `KPI_Validation.yml`, `fab_rollback` en la cadena y reaplicación al final; `MONEY_GATES` 38 → 39.
- 3.11: 26 mutaciones, 0 sobreviven (`mutaciones.md`). Residuo entre líneas por resto mayor.
- Verificación local final: `db reset`, paso de reaplicación, gates SQL y 14 carreras del workflow, integración 164 passed, backend 4784 passed (7 fallos locales preexistentes de `test_invoice_pdf.py`).

## Pendiente
- Nada de A1: queda la revisión, el CI, el merge y la verificación en producción (`verificacion-post-merge.sql`).

## Próximo paso
Revisar el PR; después del merge, verificar prod y arrancar A2 (grupos 4-6).
