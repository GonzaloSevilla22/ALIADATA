# Estado del apply B (grupos 7-9, PDF y pantallas)

Rama: `opsx/factura-a-b-responsable-inscripto-apply-b` (desde `origin/main` 551097b6). Sin migración.

## Hecho
- 7.1-7.6: PDF de Factura A y B (`invoice_pdf.py`), `get_invoice_lines` devuelve `item_id`, golden `invoice_pdf_ab_layout.json`, páginas miradas. Los golden de C no se tocaron; fallan localmente los mismos 7 de la línea base.

## Pendiente
- Grupo 8 (pantallas), 9.1 y 9.2.

## Próximo paso
Grupo 8.

## Rojos registrados
- Grupo 7: `grupo7-rojo.log` (57 fallan = 7 preexistentes + 50 nuevos; luego el de `item_id` en el repositorio). Los golden de A y B se generaron desde la implementación, después de mirar las páginas: su rojo es sólo la ausencia del archivo.
