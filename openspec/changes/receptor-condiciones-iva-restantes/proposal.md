# Condiciones de IVA del cliente que faltan

**Governance: CRÍTICO** (cambia lo que se le informa a ARCA en cada comprobante). Este PR contiene sólo artefactos. No se escribe código hasta que el PO apruebe este proposal.

## Why

ARCA exige informar la condición frente al IVA de cada cliente (RG 5616/2024) y admite once. La app ofrece cuatro: Responsable Inscripto, monotributista, exento y consumidor final. Un Monotributista Social o un consorcio «no alcanzado» se carga hoy con una condición que no es la suya, y eso es lo que recibe ARCA.

Medido el 2026-12-31 contra homologación (`factura-a-b-responsable-inscripto/evidence/`, `ESTADO-10.md` y `sonda-arca-homologacion-salida.log`):

| Id | Condición | Clases que admite | Hoy | Este change |
|---|---|---|---|---|
| 1 | IVA Responsable Inscripto | A, C | sí | sin cambios |
| 4 | IVA Sujeto Exento | B, C | sí | sin cambios |
| 5 | Consumidor Final | B, C | sí | sin cambios |
| 6 | Responsable Monotributo | A, C | sí | sin cambios |
| **13** | **Monotributista Social** | **A, C** | no | **se suma** |
| **16** | **Monotributo Trabajador Independiente Promovido** | **A, C** | no | **se suma** |
| **15** | **IVA No Alcanzado** | **B, C** | no | **se suma** |
| 7 | Sujeto No Categorizado | B, C | no | afuera |
| 8 / 9 | Proveedor / Cliente del Exterior | B, C | no | afuera |
| 10 | IVA Liberado, Ley 19.640 | B, C | no | afuera |

**Agregar una opción a la lista no alcanza.** La base decide la letra con «si es Responsable Inscripto o monotributista, A; si no, B». Un Monotributista Social cargado sin tocar esa regla saldría como Factura B, y ARCA la rechaza (10243). En la Factura C, su CUIT se perdería y saldría sin identificar.

## What Changes

- **Tres condiciones nuevas para el cliente**: Monotributista Social, Monotributo Trabajador Independiente Promovido e IVA No Alcanzado.
- **La letra correcta** para un emisor Responsable Inscripto: A para las dos primeras, B para la tercera.
- **La leyenda del crédito fiscal** en la Factura A a las dos primeras, la misma que hoy lleva el monotributista.
- **Factura C**: a los clientes con una condición nueva se los identifica con su CUIT. Los de las cuatro condiciones de hoy salen exactamente igual que ahora.
- **Una condición que el sistema no conoce frena la emisión.** Hoy, según el lugar, se convierte en Factura B o se imprime como «Consumidor Final» sin avisar.
- **Proveedores**: aceptan las mismas condiciones, porque comparten el dato con el cliente (RN-96). No tiene efecto fiscal.
- **Un solo catálogo por capa**, con un control automático que compara base, backend y pantalla.

**Datos existentes.** Ningún cliente se recategoriza solo. Los comprobantes emitidos no se tocan.

### Qué queda afuera y por qué

| Condición | Motivo |
|---|---|
| 8 y 9, Exterior | El cliente no tiene CUIT ni DNI: se identifica con pasaporte u otro documento, que la app no maneja. Una exportación lleva Factura E por otro servicio. Ofrecerlo invitaría a facturar mal una exportación |
| 7, No Categorizado | Con el CUIT genérico que ARCA reserva para este caso, la Factura B exige informar una percepción de IVA (manual, código 10067). La app no emite percepciones |
| 10, Ley 19.640 | Régimen de Tierra del Fuego. Tiene tratamiento propio y no es el mercado de la app |

También quedan afuera la condición del **emisor** (`fiscal_profiles.iva_condition`, otro dominio) y corregir el tipo de documento que hoy se informa en la Factura C a monotributistas y exentos (candidato `receptor-cuit-doctipo-factura-c`).

## Superficie frontend

No hay pantallas ni entradas de menú nuevas.

| Dónde | Cómo se llega | Qué cambia |
|---|---|---|
| Formulario de cliente | `/clientes`, y el alta o la corrección desde presupuesto, remito y vista previa de la factura | Siete opciones en «Condición IVA» y una ayuda: «Es la que figura en la constancia de inscripción de tu cliente en ARCA.» |
| Formulario de proveedor | `/proveedores` | Las mismas opciones |
| Vista previa de Factura A y B | «Facturar» | «Tu cliente figura como Monotributista Social: le corresponde Factura A.» |
| PDF | Descargar la factura | La condición con su nombre y, en la A, la leyenda |
| Exportación de proveedores | `/proveedores` → Exportar | La condición con su nombre; hoy sale el código interno |

Textos de las opciones: «Monotributista social», «Monotributo trabajador independiente promovido» e «IVA no alcanzado». El segundo es largo: se verifica a 360 px. Todo se prueba en desktop y mobile, en tema claro y oscuro.

La Factura C no tiene vista previa, así que ahí la condición se ve sólo en el cliente y en el PDF.

## Capabilities

### New Capabilities

Ninguna.

### Modified Capabilities

- `client-fiscal-identity`: siete condiciones en la base, la API y el formulario.
- `supplier-directory`: el mismo vocabulario.
- `afip-fiscal-document`: letra, condición informada, documento del receptor en la Factura C y freno ante una condición desconocida.
- `fiscal-invoice-preview`: bloqueos y texto para las condiciones nuevas.
- `fiscal-invoice-print`: condición impresa y leyenda.

## Impact

- **Base.** Los CHECK de `clients` y `suppliers`; una función interna nueva con la regla de la letra; `_fiscal_sale_invoice_plan`, `rpc_emit_pending_cae` y `rpc_emit_sale_invoice` reescritas desde su cuerpo vivo. Ninguna cambia de firma.
- **Backend.** `services/fiscal/` (catálogo del receptor, resolvedor, adaptador, PDF) y `schemas/clients.py`.
- **Frontend.** `lib/types.ts`, `lib/constants.ts`, `client-form`, `supplier-form`, `RiInvoiceDialog`, `use-invoice-preview` y la exportación de `/proveedores`.
- **Sin cambios.** Relay, marca previa, reconciliación, numeración, orden de locks, `rpc_emit_subscription_payment_cae`, perfil fiscal del emisor, importador y exportación de clientes (no traen la condición).

## Orden con los otros changes

Va **después** de las reescrituras en curso de las mismas funciones. Parte del cuerpo vivo de ese momento, con control de md5. El número de migración se toma al aplicar.

| Change | Qué comparte | Regla |
|---|---|---|
| `factura-a-b-responsable-inscripto` (apertura de producción) | `rpc_emit_pending_cae` y el plan | Va antes. Este change no condiciona la apertura |
| `fiscal-config-rol-guard`, Entrega B | `rpc_emit_pending_cae` | Va antes |
| `receptor-cuit-padron-arca`, Entrega A | `rpc_emit_pending_cae` y el plan | Va antes. Su Entrega B compara la condición con el padrón y tiene que tratar las tres variantes de monotributo como una familia (design D9) |
| `v31-wsaa-ticket-cache` | Archivo del adaptador, otra zona | Sin orden obligado |
| `reconciliacion-verifica-comprobante` | Puede comparar la condición informada | El segundo en llegar usa el catálogo único |

**Mientras tanto**, un Monotributista Social cargado como «Monotributista» recibe la letra y la leyenda correctas. Lo inexacto es la condición que se informa.

## Qué necesito del PO

1. Aprobar el proposal y responder las seis preguntas. Con un «dale» quedan todas por la recomendada.
2. En homologación, con la cuenta de pruebas: cargar los clientes de prueba y emitir (design D10). Los CUIT los tipeás vos.
3. Opcional, y es la única prueba completa: el CUIT de un Monotributista Social o de un Promovido real que lo autorice.

## Qué hay que preguntarle al contador

1. ¿La Factura A a un Monotributista Social y a un Promovido lleva la **misma leyenda** del crédito fiscal que la de cualquier monotributista? La norma dice «sujetos monotributistas» y no los distingue.
2. ¿Un consorcio de propietarios se carga como «IVA no alcanzado» o como «exento»? De eso depende la ayuda que mostremos.
3. Para el no alcanzado, ¿alcanza con imprimir «IVA No Alcanzado», el nombre que usa ARCA? La RG 1415 pide la leyenda «NO RESPONSABLE IVA».
4. ¿Hay que hacer algo con facturas ya emitidas a clientes informados con otra condición?

## Open Questions

| # | Pregunta | Recomendación |
|---|---|---|
| OQ-1 | ¿Qué condiciones se suman? (a) Sólo 13 y 16. (b) 13, 16 y 15. (c) Las siete | **(b).** Las tres usan CUIT y las letras que ya emitimos. La 15 se puede quitar sin afectar al resto. (c) trae reglas que la app no cumple |
| OQ-2 | ¿La Factura A a 13 y 16 lleva la leyenda del monotributista? | **Sí.** Por norma están dentro del Régimen Simplificado. El contador lo confirma antes de habilitar las opciones |
| OQ-3 | En la Factura C, ¿con qué documento se informa a un cliente con condición nueva? (a) CUIT como CUIT. (b) Como hoy el monotributista: el CUIT viaja rotulado como DNI. (c) Sin identificar | **(a).** Es lo correcto y no cambia ninguna factura de hoy. (b) copia un defecto conocido |
| OQ-4 | ¿Los proveedores aceptan las mismas condiciones? | **Sí.** Comparten el dato y el selector. Separarlos obliga a mantener dos listas |
| OQ-5 | ¿Qué prueba alcanza para habilitar las opciones? | **La sonda de catálogos en cero diferencias y una factura de homologación por condición nueva.** Un CUIT real de cada categoría suma, pero no se exige |
| OQ-6 | ¿Va antes o después de abrir la Factura A en producción? | **Después.** No la condiciona y evita cruzar otra reescritura de la misma función |

## Resolución del PO

2026-12-31: «sí lo apruebo, dale con las recomendadas». Las seis preguntas quedan por la opción recomendada:

- **OQ-1** (b): se suman 13 Monotributista Social, 16 Monotributo Trabajador Independiente Promovido y 15 IVA No Alcanzado.
- **OQ-2**: sí, la Factura A a 13 y 16 lleva la misma leyenda del monotributista. El contador lo confirma antes de la Entrega B.
- **OQ-3** (a): en la Factura C, un cliente con condición nueva va con su CUIT como CUIT (DocTipo 80).
- **OQ-4**: sí, los proveedores aceptan las mismas condiciones.
- **OQ-5**: alcanza con la sonda de catálogos en cero diferencias y una factura de homologación por condición nueva.
- **OQ-6**: después de abrir la Factura A en producción (ya está abierta).

Design y specs ya decían lo recomendado: no cambiaron.
