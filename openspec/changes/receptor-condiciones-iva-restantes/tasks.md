# Tasks — receptor-condiciones-iva-restantes

> **Governance CRÍTICO.** Ninguna tarea de código empieza sin la aprobación del PO. Un solo agente por entrega. En cada bloque el test va primero y su salida en rojo se guarda en `evidence/`.
> Repo público: sin CUIT, DNI, CAE, nombres, ids de cuenta ni importes reales.

## 0. Aprobación y preparación

- [x] 0.1 [PO] Aprobar el proposal y responder OQ-1 a OQ-6 — 2026-12-31: «sí lo apruebo, dale con las recomendadas»
- [ ] 0.2 [PO] Hacerle al contador las cuatro preguntas del proposal. La primera (leyenda) condiciona la Entrega B
- [x] 0.3 Volcar las respuestas en `proposal.md` y ajustar design y specs si alguna difiere de la recomendada

## 1. Entrega A — línea base

- [x] 1.1 Precondiciones: en producción la apertura de `factura-a-b-responsable-inscripto`, la Entrega B de `fiscal-config-rol-guard` y la Entrega A de `receptor-cuit-padron-arca`. Si alguna se posterga, acordar el orden con el PO y avisar a esa sesión
- [x] 1.2 Tomar los `pg_get_functiondef` **vivos** de `_fiscal_sale_invoice_plan`, `rpc_emit_pending_cae` y `rpc_emit_sale_invoice`, con md5 sin CR, y guardarlos en `evidence/` como partida y rollback
- [x] 1.3 Medir en producción, sólo conteos: clientes y proveedores por condición, comprobantes por `receptor_iva_condition` (buscar valores fuera del catálogo) y CHECK vivos de las dos tablas — 2026-12-31: sin ningún valor fuera del catálogo; `suppliers_iva_condition_check` está `NOT VALID` (ver `evidence/ESTADO-A.md`)
- [x] 1.4 Repetir la búsqueda de copias del catálogo del design: los otros changes pudieron agregar alguna (bloqueos, padrón, reconciliación)
- [x] 1.5 Safety net: gates fiscales y tests de clientes, proveedores, órdenes de venta, adaptador y PDF. Si algo falla antes de tocar, detenerse e informarlo
- [x] 1.6 Asignar el número de migración libre — `20261106000001`

## 2. Entrega A — base

- [x] 2.1 RED: gate `test_receptor_condiciones_iva.sql`, que **ejecuta** las funciones. Emisor RI por las siete condiciones y NULL: letra, bloqueos y fila en `pending_cae`
- [x] 2.2 RED, bordes: llamada directa a `rpc_emit_pending_cae` con la letra equivocada; CUIT faltante; condición desconocida en el plan y en la emisión; la secuencia no avanza en ningún rechazo
- [x] 2.3 RED, Factura C: condición nueva con 11, 8 y 0 dígitos, con y sin guiones. No regresión: las cuatro actuales y NULL, idénticas campo por campo al cuerpo anterior
- [x] 2.4 RED, permisos y dominio: `_fiscal_receptor_letter` sin `EXECUTE` para `anon` y `authenticated`; los dos CHECK con el mismo conjunto. Correr y guardar la salida
- [x] 2.5 GREEN: migración con preflight por md5: `_fiscal_receptor_letter`, los dos CHECK y las tres funciones desde el cuerpo vivo. Conservar `COMMENT`, repetir `REVOKE` y `GRANT`, sin cambiar firmas
- [x] 2.6 Sumar el gate a `KPI_Validation.yml`, reconverger el paso de idempotencia (`20261009000001` recrea el CHECK de `suppliers`) y actualizar `test_function_acl_gate.sql`
- [x] 2.7 Rollback escrito y ensayado, con el conteo previo de filas con valores nuevos

## 3. Entrega A — backend

- [x] 3.1 RED y GREEN: catálogo `services/fiscal/receptor_condition.py`; el adaptador y el resolvedor derivan de él. Un caso por condición y uno desconocido
- [x] 3.2 RED y GREEN: `IvaCondition` de `schemas/clients.py` con siete valores; alta y edición de cliente y de proveedor; 422 con un valor inventado
- [x] 3.3 RED y GREEN: PDF. Etiqueta por condición, leyenda en 13 y 16, sin leyenda en el resto, 409 con una condición desconocida. Los PDF de referencia no cambian
- [x] 3.4 Test de paridad entre los CHECK, el `Literal`, el catálogo y `_fiscal_receptor_letter`
- [x] 3.5 Integración contra Postgres real: cliente por HTTP → vista previa → emisión → relay con SOAP falso, comprobando `CondicionIVAReceptorId`, `DocTipo` y `CbteTipo`. `RECEPTOR_CONDITIONS` sale del catálogo
- [x] 3.6 Actualizar los comentarios de `fiscal_document_port.py`

## 4. Entrega A — cierre y homologación

- [x] 4.1 Suites completas, gates y PR. Revisar el diff de las tres funciones contra el cuerpo de partida — PR #739
- [x] 4.2 Después del merge: md5 vivos, permisos, una sola definición por función y CHECK, con `SELECT` de sólo lectura. Backend desplegado y `/health` en 200 — medido el 2027-01-02: las cinco funciones con una sola definición y el cuerpo esperado, sin `EXECUTE` para `anon`, la API guarda las tres condiciones nuevas y `/health` responde 200
- [x] 4.3 Mover la sonda a `scripts/fiscal/`, corregir su raíz de repo, sumar las tres descripciones y el md5 nuevo. Autoprueba en rojo y en verde. Actualizar las referencias a su ruta
- [x] 4.4 Correr la sonda contra homologación: 0 diferencias. Guardar la salida — 2027-01-02 (el servicio de prueba de ARCA estuvo caído el 2027-01-01): autoprueba 33 pasan y 0 fallan; corrida real 29 coinciden y 0 difieren. ARCA asigna 13, 16 y 15 a las tres condiciones nuevas, con clase A, A y B
- [x] 4.5 [PO] Cargar los clientes de prueba (tipea los CUIT). Como ninguna pantalla ofrece todavía las opciones, la condición se fija con `PUT /clients/{id}` desde la sesión del PO, sólo en esos clientes de prueba — 2027-01-02, con el visto bueno del PO: se reutilizaron tres clientes de prueba que ya tenían CUIT; al terminar, clientes y perfil fiscal quedaron con la misma huella de fila que antes
- [ ] 4.6 [PO] Emitir en homologación: A a Monotributista Social, A a Promovido, B a no alcanzado y una C a una condición nueva (con el perfil de pruebas como monotributista, y volverlo después)
  - Hecho el 2027-01-02: las dos Facturas A, autorizadas con CAE al primer envío (condiciones 13 y 16).
  - Falta: la Factura B a no alcanzado y la Factura C. ARCA las rechazó con el código 10015 porque el CUIT inventado del cliente de prueba no figura en su padrón (en Factura A eso mismo es sólo la observación 10238). Hace falta un cliente de prueba con un CUIT que exista en el padrón de homologación; lo tiene que cargar el PO.
  - Hallazgo aparte, para un change propio: un comprobante que ARCA rechaza por sus datos sigue reintentando con el número reservado y, mientras tanto, ningún otro comprobante del mismo tipo y punto de venta de la cuenta puede tomar número
- [ ] 4.7 Comparar cada una con `FECompConsultar` y anotar las observaciones, en particular si ARCA devuelve 10217
  - Hecho el 2027-01-02 para las dos Facturas A: 73 coinciden y 0 difieren; ARCA guarda `CondicionIVAReceptorId` 13 y 16. Única observación en ambas: 10238 (CUIT de prueba inexistente). ARCA no devolvió 10217.
  - Falta para la B y la C, cuando se emitan

## 5. Entrega B — frontend

- [ ] 5.1 Precondiciones: 4.2, 4.4, 4.7 y la respuesta del contador sobre la leyenda
- [ ] 5.2 RED y GREEN: `IvaCondition`, `IVA_CONDITION_OPTIONS` e `ivaConditionLabel`; extender la paridad (3.4) a `lib/constants.ts`
- [ ] 5.3 RED y GREEN: `client-form` y `supplier-form` con las siete opciones y la ayuda; guardar, reabrir y editar cada condición nueva
- [ ] 5.4 RED y GREEN: vista previa con el texto nuevo, sin afirmar una condición desconocida; `client_condition_unsupported` abre el formulario del cliente; tipo del receptor corregido en `use-invoice-preview`
- [ ] 5.5 RED y GREEN: exportación de proveedores con la etiqueta
- [ ] 5.6 Verificación visual en desktop y 360 px, claro y oscuro: selector con la opción larga, ayuda, vista previa. Teclado y lector de pantalla
- [ ] 5.7 Suites, PR y despliegue

## 6. Cierre

- [ ] 6.1 [PO] Prueba real: cargar un cliente con una condición nueva, facturarle y abrir el PDF
- [ ] 6.2 KB 04 y 05 (condiciones, letra, leyenda y documento), y `CHANGES.md` con el estado
- [ ] 6.3 Avisar a `receptor-cuit-padron-arca` (Entrega B) la regla de familia del design D9, o implementarla acá si ya está en `main`
- [ ] 6.4 Antes del archive: `factura-a-b-responsable-inscripto` tiene que estar archivado. Rehacer los requirements MODIFIED sobre el texto vigente en `openspec/specs/`, porque el segundo delta pisa al primero
- [ ] 6.5 Archive
