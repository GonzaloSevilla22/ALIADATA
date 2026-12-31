# Estado de la apertura, paso 1 (tareas 11.0c y 11.0d paso 1)

Rama: `opsx/factura-a-b-responsable-inscripto-apply-c1` (desde `origin/main` 1d8fad2e).
**Producción sigue cerrada**: D14 no se tocó.

## Hecho

- Migración `20261102000001_fiscal_invoice_a_block_ambiente.sql`: el bloqueo por la 10234 lee `fiscal_documents.ambiente`. Cuerpo de partida (md5 de `prosrc` sin CR) `e9a4eddaa6816b02b6e2a2954482d755`; nuevo `e4717cdea030ea95231208fa6c32274f`. Rollback en `supabase/migrations_bak/`, ensayado ida y vuelta (`c1-rollback-ensayo.log`).
- Espejo del perfil y las tres lecturas del repositorio por la columna.
- Guard D18 retirado del relay. El guard del stub, la marca previa y la reconciliación no cambian.
- Gate de A1, bloque 11: el comprobante de «otro ambiente» nace con él; suma el caso sin ambiente y un control que sí bloquea.
- Bloque de reaplicación en `KPI_Validation.yml`.

## Comprobantes sin ambiente (NULL)

| Lectura | Qué hace |
|---|---|
| `_fiscal_invoice_a_block` y el espejo del perfil | No cuentan para ningún ambiente |
| `list_pending`, `list_pending_all` | No pueden aparecer: `CHECK` «pendiente ⇒ ambiente». `list_pending` no tiene consumidores; de `list_pending_all` el relay usa el id y trabaja con la fila de `claim_pending` |
| `list_authorized_without_fecha` | Los devuelve con NULL; el backfill no consulta a ARCA y los informa como `ambiente_unknown` (código de salida 1) |

## Orden de despliegue

- **Backend nuevo con la función vieja.** Las lecturas usan `fiscal_documents.ambiente`, que existe desde `20261099000001` (ya en producción). La migración de este PR no cambia firma ni forma del resultado.
- **Backend viejo con la función nueva.** El backend no llama a la función (es interna): la llaman el plan y la emisión en la base.
- **Diferencia transitoria.** Entre las dos publicaciones, el aviso del perfil y la base pueden discrepar sólo ante un comprobante sin foto del emisor (congelado por colisión de número) con el perfil en otro ambiente. Quien bloquea es la base; no hay Factura A en producción.
- **Relay sin D18.** D14 sigue cerrado: ninguna A o B puede nacer en `produccion`, y el ambiente del comprobante no cambia después.

## Verificación local

- Rojo: `c1-gate-rojo.log` (con la función vieja, la A observada de producción bloqueaba una cuenta en homologación) y `c1-pytest-rojo.log` (14 fallos, todos los tests nuevos).
- Verde: `c1-gate-verde.log` y `c1-pytest-verde.log`. Gates de permisos y de ambiente (`test_function_acl_gate.sql`, `test_fiscal_documento_ambiente.sql`) en verde.
- Stack local compartido y **no** al nivel de `main`: llegaba a `20261099000001` (sin `20261100000001`) y `rpc_emit_pending_cae` tenía el cuerpo de otra sesión. Por eso fallan en local los tres casos `stock`, `purchases` y `accountant` de `test_every_writer_role_can_preview_and_emit`, igual antes y después de este cambio. El juez es CI.
- Suite hermética completa (`-m "not integration"`): 5046 pasan, 1 salteado y los 7 fallos locales conocidos de `test_invoice_pdf.py`.
- `openspec validate factura-a-b-responsable-inscripto --strict`: válido.
- La función quedó restaurada en el stack con el rollback.

## Falta

- PR, CI, merge y verificar el relay en vivo sin D18.
- Paso 2: migración que quita la condición de D14, mensaje y pantallas (11.2 en adelante).
