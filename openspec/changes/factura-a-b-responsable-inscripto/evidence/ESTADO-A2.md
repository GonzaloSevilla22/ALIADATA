# Estado del apply A2 (grupos 4-6 + D17, backend y API)

Rama: `opsx/factura-a-b-responsable-inscripto-apply-a2` (desde `origin/main` bf64765a). Sin migración.

## Línea base (antes de tocar código, 2026-12-30)
36 archivos de pytest de fiscal: 738 passed, 6 deselected, 7 fallos preexistentes (`test_invoice_pdf.py`).

## Hecho
- D17 (tareas 4.9-4.12): credenciales por ambiente. Rojo en `d17-rojo.log` (29 fallan); verde 121 passed en sus archivos.
- 4.1 y 4.3-4.8 (dominio y ARCA). Rojo en `grupo4-rojo.log` (31 fallan); la referencia de Factura C pasaba antes del cambio y sigue igual.
- 5.1-5.6 (API). Rojo en `grupo5-rojo.log`.
- 4.2 y 5.7: `test_factura_ab_integration.py` 18 passed; contra el backend de `origin/main` fallan 16 (`integracion-rojo.log`).

## Pendiente
- 6.1 y PR.

## Próximo paso
6.1: suite completa y gates SQL.
