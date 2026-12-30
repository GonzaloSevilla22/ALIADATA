# Línea base (medida 2026-12-30, sólo lectura en producción)

## Número de migración
`20261098000001` libre en el repo y en producción (última `20261097000001`, 344 migraciones).

## Funciones de partida (producción = stack local, md5 sin CR)
Los 9 md5 de la tabla de `design.md` coinciden. Permisos vivos:

| Función | EXECUTE |
|---|---|
| `rpc_emit_sale_invoice`, `rpc_emit_pending_cae` | `authenticated`, `service_role` |
| `rpc_fiscal_document_claim_pending`, `rpc_fiscal_document_authorize` | `service_role` |

## Llamadores (1.4)
- `rpc_emit_pending_cae`: `rpc_emit_sale_invoice`, `_c29_confirm_order_core` (4 argumentos posicionales) y `backend/services/fiscal/fiscal_profile_service.py` (9 por nombre).
- `rpc_emit_sale_invoice`: `backend/repositories/sales_order_repository.py` (2 posicionales).
- `rpc_fiscal_document_claim_pending`: `backend/repositories/fiscal_document_repository.py` (`SELECT *`, lectura por nombre).
- `rpc_fiscal_document_authorize`: mismo repositorio (5 posicionales).
- Ningún llamador nuevo. Los esquemas Pydantic ignoran columnas de más (no hay `extra="forbid"`).

## Conteos (1.5)
- Comprobantes: 74 `factura_c` `authorized`, 1 `factura_c` `rejected`. Ninguno A ni B.
- Órdenes de venta: 213; con total distinto de la suma de sus líneas: 0.
- `iva_rate_snapshot` no nulo: 0 de 398 líneas de orden y 0 de 1.614 de venta.
- Perfiles fiscales: 3, todos en `produccion` (2 monotributistas, 1 Responsable Inscripto). Ninguno en homologación.

## Pines de firma (1.6)
| Archivo | Qué fija |
|---|---|
| `test_facturar_venta_manual.sql` | firma y md5 del COMMENT de `rpc_emit_sale_invoice(uuid, uuid)` |
| `test_venta_editable_sin_cae.sql` | `rpc_emit_sale_invoice(uuid, uuid)` |
| `test_fiscal_cae_numero_autoritativo.sql` | 5 parámetros de `authorize` |
| `test_factura_fiscal_imprimible.sql` | 5 parámetros de `authorize` |
| `test_function_acl_gate.sql` | 5 parámetros de `authorize` (tolerante a deriva: una firma vieja lo apaga) |
| `test_fiscal_emit_consumidor_final.sql`, `test_punto_venta_predeterminado.sql` | 9 parámetros de `rpc_emit_pending_cae` |
| `KPI_Validation.yml` | reaplica `20261063000001`, `20261064000001` (recrearían la versión anterior al lado) y `20261066000001` (`CREATE OR REPLACE VIEW` sin `iva_rate`, falla) |
| `backend/tests/test_gate_strict_detector.py` | lista `MONEY_GATES` |

## Red de seguridad (1.7), antes de tocar nada
| Gate | Resultado |
|---|---|
| `test_facturar_venta_manual` | 6 PASS, 0 errores |
| `test_fiscal_emit_consumidor_final` | 8 PASS, 0 errores |
| `test_factura_fiscal_imprimible` | 5 PASS, 0 errores |
| `test_venta_editable_sin_cae` | 5 PASS, 0 errores |
| `test_punto_venta_predeterminado` | 4 PASS, 0 errores |
| `test_function_acl_gate` | sin errores |
| `test_fiscal_cae_numero_autoritativo` | 12 PASS, 0 errores |
| pytest (29 archivos de fiscal + detector de gates) | 573 passed, 4 deselected |
