# Design — Condiciones de IVA del receptor que faltan

## Context

### Dónde vive hoy el catálogo (medido en `main`, commit `1d8fad2e`)

| Capa | Lugar | Qué hace con una condición que no conoce |
|---|---|---|
| Base | CHECK `clients_iva_condition_check` (`20260614000000`) | Rechaza |
| Base | CHECK `suppliers_iva_condition_check` (`20261009000001`) | Rechaza |
| Base | `_fiscal_sale_invoice_plan` (`20261098000001`): dos listas, letra y CUIT obligatorio | **Factura B**, y no exige CUIT |
| Base | `rpc_emit_pending_cae` (`20261099000001`): dos listas, A y B | Rechaza en A, **acepta en B** |
| Base | `rpc_emit_sale_invoice` (`20261098000001`), rama de la Factura C: DocTipo según la condición | **Pierde el documento** (99, número 0) |
| Base | `fiscal_documents.receptor_iva_condition` (`20260806000001`) | Sin CHECK: guarda cualquier texto |
| Backend | `IvaCondition` en `schemas/clients.py`; la importa `schemas/suppliers.py` | 422 |
| Backend | `resolve_invoice_type` | **Factura B** |
| Backend | `_CONDICION_IVA_RECEPTOR_ID` en `wsfe_adapter.py` | Falla antes de la marca previa y se reintenta |
| Backend | `_RECEPTOR_IVA_LABEL` en `invoice_pdf.py`, usada en dos lugares | **Imprime «Consumidor Final»** |
| Backend | Condición de la leyenda, `== "monotributista"` en `invoice_pdf.py` | No la imprime |
| Frontend | `IvaCondition` en `lib/types.ts` | — |
| Frontend | `IVA_CONDITION_OPTIONS` en `lib/constants.ts`: `client-form`, `supplier-form`, `RiInvoiceDialog` y, sólo como rótulo de respaldo, `DocumentBrandingSettings` | Sin etiqueta |
| Frontend | `letterReason` en `RiInvoiceDialog` | **Dice «Tu cliente es Responsable Inscripto»** |
| Frontend | `use-invoice-preview.ts` tipa al receptor con el tipo del **emisor** | — |
| Frontend | Exportación de `/proveedores` | Muestra el código interno |
| Test | `RECEPTOR_CONDITIONS` en `test_factura_ab_integration.py` | No la recorre |
| Herramienta | `_condition_matches` en la sonda de homologación | Informa diferencia |

Sin copias: importador y exportación de clientes, Edge Functions y `database.types.ts` (es `string`). Los comentarios de `fiscal_document_port.py` y la KB 04 repiten la lista y se actualizan.

**Es otro dominio y no se toca:** la condición del emisor, en `fiscal_profiles`, `schemas/fiscal.py`, `FiscalSettings.tsx`, `use-fiscal-profile.ts`, `ISSUER_IVA_LEGEND` y `document-branding.ts`. Ya está separado, salvo el tipo mal usado en `use-invoice-preview.ts`.

### Lo que dicen las fuentes oficiales (leídas el 2026-12-31)

| Afirmación | Fuente |
|---|---|
| Hay que informar la condición de IVA del cliente en los comprobantes electrónicos | [RG 5616/2024](https://www.argentina.gob.ar/normativa/nacional/norma-407369/texto), texto que agrega a la RG 4291 |
| Condiciones por clase: 1, 6, 13 y 16 en A; 4, 5, 7, 8, 9, 10 y 15 en B; todas en C | [Manual WSFEv1 v4.8](https://www.arca.gob.ar/ws/documentacion/manuales/manual-desarrollador-ARCA-COMPG.pdf), p. 203, y la sonda |
| 10242: condición no permitida. 10243: no válida para la clase. 10246: falta informarla | Mismo manual, a partir de la p. 71 |
| La clase A exige DocTipo 80 (10013) | Mismo manual, p. 41 |
| Letra A a adheridos al Régimen Simplificado. «Los comprobantes emitidos a sujetos monotributistas» llevan la leyenda | [RG 1415, texto actualizado](https://www.argentina.gob.ar/normativa/nacional/norma-81316/actualizacion), art. 15 inc. a), según RG 5003/2021 |
| Letra B a exentos, no responsables, consumidores finales y no categorizados | Misma norma, art. 15 inc. b) |
| Del exento o no alcanzado se consignan razón social, domicilio, CUIT y la leyenda «NO RESPONSABLE IVA» o «IVA EXENTO» | Misma norma, Anexo II |
| El Promovido está dentro del Régimen Simplificado | [Ley 26.565](https://biblioteca.afip.gob.ar/dcp/LEY_C_026565_2009_11_25), art. 31 del Anexo |
| Los inscriptos en el Registro de Efectores (monotributo social) adhieren al Régimen Simplificado | [RG 4309/2018](https://biblioteca.afip.gob.ar/dcp/REAG01004309_2018_09_17), Título I |
| No categorizado con el CUIT genérico: la B exige informar la percepción de IVA | Manual WSFEv1, código 10067 |

### Lo que no se pudo verificar

- Si ARCA contrasta la condición informada con la categoría real del CUIT, y si devuelve la observación 10217 para 13 y 16.
- Qué responde ARCA a un CUIT informado como DNI en la Factura C (D5).
- Que la leyenda valga para 13 y 16: es la lectura de la norma, sin una fuente que los nombre. Lo confirma el contador.
- Que un consorcio corresponda a «no alcanzado». Es un ejemplo de uso, no una regla del código.
- El detalle de la exportación (Factura E, otro servicio) y del régimen de la Ley 19.640. Alcanza para dejarlos afuera, no para implementarlos.
- Cuántos clientes hay por condición en producción. Se mide en el apply.

## Goals / Non-Goals

**Goals:** informar la condición real del cliente; que letra, documento y leyenda salgan de una sola regla por capa; que una condición desconocida nunca se transforme en otra.

**Non-Goals:** condiciones 7, 8, 9 y 10; Factura E; percepciones; condición del emisor; recategorizar clientes; deducir la condición desde el padrón; corregir el DocTipo de los monotributistas y exentos en la Factura C.

## Decisions

### D1 — Tres condiciones nuevas

| Código | Id | Letra (emisor RI) | CUIT obligatorio (emisor RI) | Leyenda del crédito fiscal | Etiqueta impresa |
|---|---|---|---|---|---|
| `monotributista_social` | 13 | A | sí | sí | Monotributista Social |
| `trabajador_independiente_promovido` | 16 | A | sí | sí | Monotributo Trabajador Independiente Promovido |
| `no_alcanzado` | 15 | B | sí | no | IVA No Alcanzado |

Las cuatro actuales conservan código, id, letra y etiqueta. La etiqueta sigue el criterio vigente: el nombre del catálogo de ARCA.

`no_alcanzado` se comporta como `exento`: mismo artículo de la norma, misma letra y mismos datos del comprador.

*Descartada:* guardar el id numérico de ARCA. Ataría el modelo a un proveedor, y el código de texto ya está congelado en los comprobantes emitidos.

### D2 — Un catálogo en el backend

Módulo puro `backend/services/fiscal/receptor_condition.py`: una fila por condición con id, letra, etiqueta y leyenda. De ahí salen el mapeo del adaptador (que conserva el nombre `_CONDICION_IVA_RECEPTOR_ID`, lo importa la sonda), el resolvedor, la etiqueta y la leyenda del PDF.

`resolve_invoice_type` pasa a fallar con una condición desconocida cuando el emisor es RI. `None` sigue siendo consumidor final. Para un emisor que no es RI devuelve C sin mirar al receptor, como hoy.

### D3 — La regla de la letra, una vez en la base

Función interna `_fiscal_receptor_letter(p_condition text) RETURNS text`, `IMMUTABLE`, sin `EXECUTE` para `anon` ni `authenticated`:

- `A`: Responsable Inscripto y las tres variantes de monotributo.
- `B`: exento, no alcanzado, consumidor final y NULL.
- NULL: cualquier otro valor.

Reemplaza las listas repetidas:

| Función | Cambio |
|---|---|
| `_fiscal_sale_invoice_plan` | La letra sale de la función. Una condición desconocida agrega el bloqueo `client_condition_unsupported` y no propone letra. El CUIT es obligatorio para toda condición informada distinta de consumidor final, que para las cuatro actuales da la misma lista de hoy |
| `rpc_emit_pending_cae`, rama RI | A exige letra A; B exige letra B. Una desconocida se rechaza en las dos |
| `rpc_emit_sale_invoice`, rama no RI | Sólo el tipo de documento (D5) |

El mensaje de rechazo de `rpc_emit_pending_cae` y el aviso de «consumidor final sin datos» conservan su código. No cambia ninguna firma: `CREATE OR REPLACE`, con `COMMENT`, `REVOKE` y `GRANT` repetidos.

*Descartadas:* agregar los valores a cada lista (son cuatro, y olvidar una produce una B a quien le toca A); una tabla de catálogo (suma privilegios, RLS y una lectura por emisión para siete filas que cambian por norma y necesitan código igual).

### D4 — CHECK de `clients` y `suppliers`

`DROP CONSTRAINT` + `ADD CONSTRAINT` con los siete valores, conservando los nombres. El conjunto nuevo contiene al anterior, así que ninguna fila existente falla. `suppliers` cambia en la misma migración: comparten tipo, API y selector (RN-96). Si sólo cambiara `clients`, el formulario de proveedor ofrecería opciones que la base rechaza.

`fiscal_documents.receptor_iva_condition` sigue sin CHECK: es una foto histórica, la escriben sólo las funciones de emisión y el valor viene de `clients`, que sí está controlado.

### D5 — Documento del receptor en la Factura C

Hoy, en la rama no RI de `rpc_emit_sale_invoice`:

| Cliente con documento | DocTipo de hoy | Con este change |
|---|---|---|
| Responsable Inscripto | 80 | igual |
| Monotributista o exento | 96, aunque sea un CUIT | **igual** |
| Consumidor final o sin condición | 99, número 0 | igual |
| Condición nueva | 99, número 0 (cae en el `ELSE`) | 11 dígitos → 80; 7 u 8 → 96; otra cosa → 99, número 0 |

Es la regla que ya usa el emisor RI. Sólo alcanza a valores que hoy no existen, así que **ninguna Factura C actual cambia**.

Consecuencia que hay que aceptar: con DocTipo 80, ARCA rechaza un CUIT inactivo (10247) y se aplica el freno por CUIT observado de `receptor-cuit-padron-arca`. Un cliente que pasa de «monotributista» a una condición nueva entra en esos controles. Es lo correcto: el dato informado es un CUIT.

### D6 — PDF

- La etiqueta sale del catálogo de D2.
- La leyenda se imprime si la condición congelada la lleva **o** si ARCA devolvió 10217. Mismo texto de hoy.
- Una condición guardada que no está en el catálogo deja de imprimirse como «Consumidor Final»: responde 409 `invoice_receptor_condition_unknown`. NULL sigue siendo consumidor final. Antes de aplicarlo se cuentan los valores distintos en producción; si hay alguno fuera del catálogo, se resuelve primero.
- Los PDF de referencia de A, B y C no se modifican. Si uno cambia, es una regresión.

### D7 — Pantallas

- `IvaCondition` y `IVA_CONDITION_OPTIONS` pasan a siete valores, en este orden: Responsable inscripto, Monotributista, Monotributista social, Monotributo trabajador independiente promovido, Exento, IVA no alcanzado, Consumidor final. «Sin especificar» sigue primero.
- `ivaConditionLabel(value)` en `lib/constants.ts`, que hoy está repetido en `RiInvoiceDialog` y `DocumentBrandingSettings`. Lo usan la vista previa y la exportación de proveedores.
- Ayuda bajo el selector, asociada con `aria-describedby`: «Es la que figura en la constancia de inscripción de tu cliente en ARCA.» En el proveedor, «de tu proveedor».
- Vista previa: «Tu cliente figura como {condición}: le corresponde Factura A.» La frase actual, «Tu cliente es IVA no alcanzado», no se lee bien. Sin etiqueta conocida no se afirma ninguna.
- `client_condition_unsupported` abre el formulario del cliente, como los demás bloqueos del cliente.
- `use-invoice-preview.ts` tipa al receptor con el tipo de `lib/types.ts` y al emisor con el suyo.
- El texto de la observación 10217 no cambia.
- El selector ofrece las opciones nuevas a todas las cuentas. En la opción larga el disparador recorta sin desbordar y la lista la muestra entera, a 360 px.

### D8 — Dos entregas, por el despliegue

La base y el backend se despliegan por separado, y la pantalla no puede ofrecer algo que el resto no entiende.

1. **Entrega A: base y backend.** Entienden las siete condiciones. Ninguna pantalla las ofrece.
2. **Entrega B: pantallas.** Con la A verificada en producción, la homologación hecha y la leyenda confirmada.

| Situación durante la A | Qué pasa |
|---|---|
| Base nueva, backend viejo | La API rechaza el valor nuevo con 422. Si alguien lo escribe por la API de datos y factura, el adaptador viejo falla antes de la marca previa y se reintenta cuando llega el backend nuevo. No sale nada a ARCA |
| Backend nuevo, base vieja | La base rechaza el valor (422). Los cuatro actuales funcionan igual |

### D9 — Cruce con el padrón

La Entrega B de `receptor-cuit-padron-arca` deduce «monotributista» de `datosMonotributo` y avisa `client_condition_mismatch` si el cliente dice otra cosa. Un Monotributista Social bien cargado daría un aviso falso, y «Usar estos datos» lo pisaría con «monotributista».

Regla: la comparación trata `monotributista`, `monotributista_social` y `trabajador_independiente_promovido` como una familia, y no propone reemplazar una variante por la genérica. La implementa el que llegue segundo.

### D10 — Verificación

1. **Gate SQL** `test_receptor_condiciones_iva.sql`, que **ejecuta** la emisión: emisor RI por las siete condiciones y NULL; llamada directa con la letra equivocada; CUIT faltante; condición desconocida (quitando el CHECK dentro de la transacción de prueba); Factura C con cada condición; comparación campo por campo de la C de las cuatro actuales contra el cuerpo anterior; permisos de la función nueva.
2. **Paridad**: CHECK de `clients`, CHECK de `suppliers`, `Literal` de Pydantic, catálogo del backend, `_fiscal_receptor_letter` y `IVA_CONDITION_OPTIONS`. Falla si uno difiere.
3. **Unitarios** del catálogo, resolvedor, adaptador (id enviado por condición) y PDF. **Integración** por HTTP: alta de cliente, vista previa, emisión y relay con el cliente SOAP falso. `RECEPTOR_CONDITIONS` pasa a derivarse del catálogo.
4. **Sonda de homologación.** Se reutiliza la de `factura-a-b-responsable-inscripto`: toma `_CONDICION_IVA_RECEPTOR_ID` y `resolve_invoice_type` del código, así que las tres condiciones entran solas al cruce de id y letra. Hace falta: sumar sus tres descripciones a `_condition_matches` (sin eso informa diferencia: falla del lado seguro), actualizar el md5 esperado del plan y su autoprueba. Se mueve a `scripts/fiscal/`, porque la carpeta de evidencias se archiva, y se ajusta su cálculo de la raíz del repo. Tiene que terminar en 0 diferencias.
5. **Emisiones de homologación**, con la cuenta de pruebas: A a Monotributista Social, A a Promovido, B a no alcanzado. Y una C a una condición nueva, con el perfil de la cuenta de pruebas pasado a monotributista por el PO. Se compara lo guardado por ARCA (`FECompConsultar`) con lo enviado. Con un CUIT de otra categoría, la prueba demuestra que ARCA acepta el id en esa clase, **no** que contraste la categoría.
6. **Visual**: desktop y 360 px, claro y oscuro.

`KPI_Validation` reaplica migraciones viejas, entre ellas `20261009000001`, que vuelve a crear el CHECK de `suppliers` con cuatro valores, y las que redefinen las tres funciones. El paso de idempotencia se reconverge al final con la migración nueva.

## Risks / Trade-offs

- **[Letra equivocada por una lista olvidada]** → D3 deja una sola regla; la paridad y el gate recorren todas las combinaciones.
- **[Cambiar sin querer la Factura C de hoy]** → comparación campo por campo contra el cuerpo anterior y PDF de referencia intactos.
- **[El usuario elige mal entre las variantes de monotributo]** → la letra y la leyenda son las mismas; la ayuda lo manda a la constancia.
- **[Leyenda incorrecta para 13 y 16]** → el contador confirma antes de la Entrega B. Es un campo del catálogo.
- **[ARCA contrasta la categoría y rechaza]** → rechaza sin CAE: nada que anular. El usuario ve el motivo y corrige el cliente.
- **[Cinco changes tocan las mismas funciones]** → va último, desde el cuerpo vivo y con preflight por md5.
- **[Un cliente recategorizado deja de facturar por CUIT inactivo]** → declarado en D5.

## Migration Plan

1. Precondición: las reescrituras de los otros changes, en producción. Releer los tres cuerpos vivos.
2. Entrega A: una migración (función interna, CHECK, tres funciones) y el backend. Verificar md5, permisos y CHECK con `SELECT`.
3. Homologación (D10.4 y D10.5) y respuesta del contador.
4. Entrega B: pantallas.

**Rollback.** Entrega B: revertir el PR deja de ofrecer las opciones; los clientes ya cargados siguen funcionando. Entrega A: se restauran los tres cuerpos guardados, pero **el CHECK no se achica** si ya hay filas con valores nuevos, y con esas filas el cuerpo viejo volvería a dar Factura B. Antes de revertir la A hay que contar esas filas y decidir con el PO. Un comprobante autorizado nunca se deshace desde la app.

## Open Questions

Las seis están en `proposal.md`, con recomendación.
