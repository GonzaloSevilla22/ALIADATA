# Entrega B — revisión adversarial del diff (tarea 5.7, 2026-12-31)

Hecha por quien implementó la entrega; no es una lectura independiente.
Sin llamadas a ARCA: WSAA y WSFEv1 simulados. Datos, claves y CUIT sintéticos.

## Suite

| | Antes | Después |
|---|---|---|
| Hermética (`-m "not integration"`) | 5048 pasan, 7 fallan, 1 salta, cobertura 96 % | 5184 pasan, 7 fallan, 1 salta, cobertura 97 % |
| Integración (`-m "integration and not arca"`) | 199 pasan | 210 pasan |

Las 7 fallas son de `test_invoice_pdf.py` y estaban antes de tocar nada.
`check_backend_table_refs.py`: en verde (185 archivos). Python local 3.13; CI usa 3.12.
Después de esa corrida se agregó un test más; la corrida final hermética (sin cobertura) dio 5185 pasan, 7 fallan, 1 salta.

## Mutaciones (cada una sobre el código final, contra los tres archivos nuevos de la caché)

| Mutación | Tests que fallan |
|---|---|
| Renovar aunque la invocación ya ejecutó un `loginCms` | 2 |
| Renovar también un TA recién obtenido | 8 |
| Reenviar `FECAESolicitar` ante un 600 | 2 |
| Quitar el ambiente de la identidad cifrada | 1 |
| Quitar la redacción de secretos | 10 |
| La factory no conecta la caché (caché inerte) | 4 |
| Piso de vigencia en 0 | 1 |
| Consultar la caché entre la marca previa y el envío | 9 |

## Los cuatro ejes

**Doble envío.** La renovación sólo la llaman `_ultimo_autorizado_renovando` y la
consulta de `_consultar_fecompconsultar`. `FECAESolicitar` sigue con una sola
llamada, dentro del mismo `try`, y sale con el `auth` que ARCA aceptó en la
consulta anterior. La marca, la reconciliación y el congelado no cambiaron
(`cae_relay_processor.py` no se tocó). Peor caso 224 s contra 300 s de lease.

**Ticket cruzado de ambiente.** El ambiente es el de `CAERequest.ambiente`, que
sale del comprobante. Va en la clave de la fila, en la derivación y en el dato
autenticado, y la clave privada es la del mismo ambiente. `require_configured`
sigue antes de la caché.

**Filtración.** `repr` sin secretos; de una falla de la caché se registra sólo el
tipo; todo mensaje que sale del adapter pasa por la redacción. Límites:
- La redacción reemplaza el token y la firma **completos**. Un eco truncado no se cubre.
- Las observaciones de un comprobante aprobado (`arca_observaciones`) no se redactan.
- zeep registra los sobres SOAP en nivel DEBUG, con el `Auth`. Hoy el logger raíz
  no está en DEBUG. Es anterior a este change, pero ahora el ticket dura horas.

**Caché inerte.** Factory con conexión obligatoria, candado sobre el resto de
`backend/`, y tick completo por el endpoint real contra Postgres (dos cuentas, un
ingreso, una fila). Lo que sólo se puede confirmar en homologación (grupo 6): que
el `expirationTime` real de WSAA se lee (antes un fallo de lectura quedaba tapado
por el valor supuesto de 12 h; ahora el TA no se guardaría) y que el rol de la
conexión de Render es el dueño de la tabla.

## No verificado

- El corte por tiempo de una consulta se probó contra Postgres directo, no a
  través del pooler de Supabase en modo transacción.
- Un ticket rechazado por ARCA dentro de la ventana de WSAA no se puede renovar:
  el comprobante reintenta con backoff hasta que el ingreso se acepte.
