# Estado del apply B (grupos 7-9, PDF y pantallas)

Rama: `opsx/factura-a-b-responsable-inscripto-apply-b` (desde `origin/main` 551097b6). Sin migración; nada tocado en `supabase/`.

## Hecho
- 7.1-7.6: PDF de Factura A y B (`invoice_pdf.py`), `get_invoice_lines` devuelve `item_id`, golden `invoice_pdf_ab_layout.json`, páginas miradas. Los golden de C no se tocaron.
- 8.1-8.10: `useInvoicePreview`, `RiInvoiceDialog`, rama RI de `EmitInvoiceButton`, domicilio fiscal, alícuota de producto, «IVA y Factura A», observaciones de ARCA, arnés `facturar-venta?ri=` y spec `factura-ab-visual` (desktop y mobile, claro y oscuro).
- Agregado fuera del contrato de A2: `GET /fiscal/profile` devuelve `factura_a_habilitacion_pendiente` (derivado de sólo lectura) para que la configuración explique el bloqueo por la 10234.
- 9.1: backend hermético 5007 passed, 1 skipped, 7 fallos preexistentes de `test_invoice_pdf.py`, cobertura 96 % (informe de términos); integración 183 passed; frontend 7887 passed en la corrida completa, con un archivo que no cargaba (`ProductosPage-padre-variantes`), corregido y corrido aparte (9 passed); `tsc` con 8 errores, todos en archivos no tocados; `openspec validate --strict` válido.
- 9.2: pasos de homologación y primera emisión real en §15 de `docs/pendientes-manuales-po.md`.

## Revisión del PR #718
- Gate de referencias de `validate-kpis`: `pg_catalog.jsonb_array_elements` en el derivado del perfil (reproducido en rojo y en verde en local).
- «Guardar IVA y Factura A» manda la modalidad sólo si cambió; con la 10234 la confirmación es un botón propio. Spec `fiscal-profile` actualizada y las 4 capturas de configuración rehechas.
- Texto «que la app todavía no emite».
- Test de integración del PDF de A y B con filas reales (pasó a la primera; no vacuo: sin `item_id` la A da 409).
- Notas de implementación de B en `design.md`; el POS en la spec `fiscal-invoice-preview`.
- Rojos en `revision-b-rojo.log`.

## Pendiente
- 9.3 (CI, merge y verificación del despliegue): no es de esta corrida.

## Próximo paso
Revisión del PR.

## Rojos registrados
- Grupo 7: `grupo7-rojo.log` (57 fallan = 7 preexistentes + 50 nuevos; luego el de `item_id` en el repositorio). Los golden de A y B se generaron desde la implementación, después de mirar las páginas: su rojo es sólo la ausencia del archivo.
- Grupo 8: `grupo8-rojo.log` (integración del campo derivado del perfil y 59 pruebas de frontend). No quedaron en rojo aparte: el arnés y el spec visual (son verificación, no pruebas previas) y los mocks agregados a tests existentes.
