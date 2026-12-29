# Mediciones previas al apply (prod, sólo `SELECT`, 2026-12-29)

Sólo conteos; sin ids, nombres ni importes de cuentas reales.

| Medición | Resultado |
|---|---|
| `max(version)` / migraciones aplicadas | `20261095000001` / 342 |
| md5 de `prosrc` sin `\r` de las cuatro funciones de design D6 | idénticos a los del design (4/4) |
| Permisos de los dos helpers | `postgres`, `service_role` |
| Permisos de las dos RPCs | `postgres`, `authenticated`, `service_role` |
| `COMMENT` previo | sólo en los dos helpers |
| `credit_note` en `customer_account_movements` (total / negativos) | 17 / 17 |
| Cuentas con `credit_note` | 2 |
| `credit_note` que referencian una `sales_orders` | 0 |
| Eventos `CustomerAccountChargeReversed` / `CreditNoteIssued` | 17 / 0 |
| Operaciones idempotentes de tipo nota de crédito | 0 |
| `debit_note` en `supplier_account_movements` (total / negativos) | 1 / 1 |
| Columnas `is_compensation` existentes | 0 |

Conclusión: no apareció ninguna nota de crédito real; D5 se mantiene.
