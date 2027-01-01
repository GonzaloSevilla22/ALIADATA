# Estado de la Entrega A: base y backend

Rama `opsx/receptor-condiciones-iva-restantes-apply-a`, desde `origin/main` 1fbe7a50. Ninguna pantalla ofrece todavía las condiciones nuevas.

## Hecho

- Migración `20261106000001_receptor_condiciones_iva.sql` y su rollback en `supabase/migrations_bak/`.
- Catálogo `backend/services/fiscal/receptor_condition.py`; derivan de él el adaptador, el resolvedor y el PDF. `IvaCondition` (clientes y proveedores) con siete valores.
- Gate `supabase/tests/test_receptor_condiciones_iva.sql`, cableado en `KPI_Validation.yml` con su bloque de reaplicación.
- Sonda movida a `scripts/fiscal/`, con las tres descripciones, el md5 nuevo y un control negativo más.

| Función | md5 de `prosrc` sin CR, partida | nuevo |
|---|---|---|
| `_fiscal_sale_invoice_plan` | `ae0fb64bdac6cf790939ceba1dbdfd48` | `bb0f693b29fb5dcbb72939701edf7f11` |
| `rpc_emit_pending_cae` | `5af0dd1d48ac048b42814dd66c293a2a` | `a742e2c24e04cc1f6b2a18d51579501e` |
| `rpc_emit_sale_invoice` | `0d5d2562df4ca99a2284218ba8e49820` | `0771e01463bce8ac5c71b0e6f437d8c7` |
| `_fiscal_receptor_letter` | no existía | `7757abdb3d2ec8104a77df3079906350` |

Diff de los tres cuerpos: `a-diff-cuerpos.diff`. Cuerpos y comentarios de partida: `partida-*`.

## CHECK `NOT VALID` de proveedores

Se recrea con `NOT VALID`, como estaba, y el de clientes validado, como estaba. La introspección y el gate asertan los dos estados. No se validó: cambiar el estado no es parte del change.

## Orden de despliegue (D8)

- **Backend nuevo con la base vieja:** la base rechaza las condiciones nuevas por el CHECK. Las cuatro actuales funcionan igual; el catálogo las conoce con los mismos ids, letras y etiquetas.
- **Base nueva con el backend viejo:** la API rechaza el valor nuevo (422). Si entrara por la API de datos y se facturara, la Factura C nace en `pending_cae` y el adaptador viejo falla antes de la marca previa; se reintenta cuando llega el backend nuevo. No sale nada a ARCA.
- Ninguna función cambia de firma ni de permisos.

## Rollback

El script se detiene sin tocar nada si hay clientes, proveedores o comprobantes con condiciones nuevas (con los cuerpos viejos saldrían como Factura B). Con `SET receptor_condiciones.rollback_con_filas = 'si'` restaura las funciones y conserva los CHECK ampliados. Ensayo: `a-rollback-ensayo.log`.

## Verificación local (con la migración aplicada)

- Rojo: `a-gate-rojo.log` y `a-pytest-rojo.log`. El bloque (4) del gate (la Factura C de hoy) pasó en rojo, contra el cuerpo anterior: es la referencia.
- Verde: `a-gate-verde.log` y `a-pytest-verde.log`. Bloque de CI de idempotencia corrido dentro del contenedor.
- Autoprueba de la sonda: `a-sonda-autoprueba-rojo.log` (28/4) y `a-sonda-autoprueba.log` (33/0). No se corrió contra ARCA.
- PDF: el trazado de los 9 comprobantes de referencia es idéntico antes y después del cambio, comparado en la misma máquina. Los 7 fallos locales conocidos de `test_invoice_pdf.py` son los mismos antes y después.

## Fallas observadas y explicadas

1. **Tres tests de integración fallan al correr en el mismo proceso que `test_c27_document_sequence.py`** (dos de `test_receptor_cuit_freno_integration.py` y uno de `test_factura_ab_integration.py`), también sin este change. Ese test define una subclase de `asyncpg.PostgresError` con `sqlstate = "P0422"`, y asyncpg la registra de forma global para ese código: todo P0422 real posterior llega con su texto fijo («la cuenta tiene 2 puntos de venta activos»). Solos pasan. CI corre las dos tandas en procesos separados. No se tocó.
2. **Gates que confirman sus fixtures** (`test_compras_proveedor_cuenta_corriente.sql`, `test_delete_guard_ledgers.sql`) fallan por correo duplicado en la segunda corrida sobre el stack compartido. No tienen `ROLLBACK`; en CI la base es nueva.
3. **`test_ventas_sucursal_por_defecto.sql`** usa `\i` con rutas del repositorio: sólo corre desde la raíz. Corrido dentro del contenedor, pasa.

## Falta

- PR, CI, merge y tarea 4.2.
- Homologación (4.4 a 4.7), respuesta del contador (0.2) y Entrega B.
- KB 04 y 05 y `CHANGES.md` (6.2).
