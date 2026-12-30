# Estado del apply A2 (grupos 4-6 + D17, backend y API)

Rama: `opsx/factura-a-b-responsable-inscripto-apply-a2` (desde `origin/main` bf64765a). Sin migración.

## Línea base (antes de tocar código, 2026-12-30)
36 archivos de pytest de fiscal: 738 passed, 6 deselected, 7 fallos preexistentes (`test_invoice_pdf.py`).

## Hecho
- D17 (tareas 4.9-4.12): credenciales por ambiente. Rojo en `d17-rojo.log` (29 fallan); verde 121 passed en sus archivos.
- 4.1 y 4.3-4.8 (dominio y ARCA). Rojo en `grupo4-rojo.log` (31 fallan); la referencia de Factura C pasaba antes del cambio y sigue igual.
- 5.1-5.6 (API). El rojo original no quedó registrado (fue un error de colección y el log quedó vacío); `grupo5-rojo.log` es una reproducción posterior contra `origin/main`: 62 fallan, 6 pasan.
- 4.2 y 5.7: `test_factura_ab_integration.py` 18 passed; contra el backend de `origin/main` fallan 16 (`integracion-rojo.log`).
- 6.1: suite hermética 4938 passed, 1 skipped, 7 fallos preexistentes, cobertura 92,63 %; integración 182 passed; gates SQL 125/125 (39 estrictos). Sin correr: las carreras y los pasos de reaplicación del workflow (A2 no toca `supabase/`).
- 4.13 (D18, pedido en la revisión del PR): el relay no envía ni reconcilia una A o B contra ARCA producción. Rojo en `d18-rojo.log` (16 fallan). Después de D18: suite hermética 4957 passed, 1 skipped, 7 preexistentes, cobertura 92,64 %; integración 182 passed. Gates SQL no se repitieron (D18 no toca `supabase/`). Stack local reseteado, 345.

## Pendiente
- 6.2 y 6.3 (CI, merge y verificación en producción): no son de esta corrida.

## Próximo paso
Revisión del PR, CI y merge; después, verificación en producción y §15 de pendientes del PO.
