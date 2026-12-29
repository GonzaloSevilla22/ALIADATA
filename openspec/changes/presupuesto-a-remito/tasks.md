> Una sola tanda, un PR, un agente. TDD estricto: en cada tarea, el test que falla va primero y se registra en la tabla de evidencia. Governance MEDIO con tramo ALTO (grupos 2 y 3: mueven stock): el diff SQL se revisa antes del merge.

## 1. Preparación

- [ ] 1.1 Confirmar el número de migración libre en `origin/main` y en prod (`20261096000001` lo estaba el 2026-12-29); si se ocupó, renumerar
- [ ] 1.2 Bajar de **prod** el `pg_get_functiondef`, las ACL y el COMMENT de `rpc_create_sale_delivery_note`, `rpc_cancel_delivery_note`, `rpc_update_quote` y `rpc_delete_quote`; comparar por líneas sin CR contra la última migración de cada una. Si difieren, manda prod
- [ ] 1.3 Leer en prod el nombre y la definición vigentes del CHECK de `quotes.status`, y las filas de `quote` en `document_status_transitions`
- [ ] 1.4 Red de seguridad: correr en verde y anotar los conteos de `test_presupuestos_modulo`, `test_presupuesto_a_venta` (+ race), `test_remitos_venta` (+ race), `test_remito_a_venta`, `test_remitos_compra`, `test_remito_a_compra`, `test_document_status_transition_role_matrix`, `test_function_acl_gate`, y los tests de backend y frontend de presupuestos y remitos
- [ ] 1.5 Buscar con grep todo lector que enumere estados de `quote` (SQL, Python, TS, Edge Functions) y anotar cuáles deben conocer `delivered`

## 2. Gates SQL (en rojo)

- [ ] 2.1 `supabase/tests/test_presupuesto_a_remito.sql`, que **ejecuta** la RPC. Camino feliz: remito `issued` numerado y enlazado, stock descontado una vez, presupuesto `delivered`, historial de ambos, sin caja, banco, cuenta corriente, orden ni evento
- [ ] 2.2 Mismo gate: precio con descuento, unidad distinta de la base, nombre/SKU/IVA del presupuesto y costo del día; dos líneas del mismo producto controladas juntas
- [ ] 2.3 Mismo gate: cada rechazo de la spec (otra cuenta, roles `cashier` y `stock`, estado, vencido, versión, servicio, cliente y producto de baja, producto padre, sucursal ausente/ajena/inactiva/cerrada, stock) y que ninguno deje efectos ni consuma número
- [ ] 2.4 Mismo gate: repetición con la misma clave, clave usada en otro presupuesto, clave usada en un remito a mano, repetición después de anular
- [ ] 2.5 Mismo gate: en `delivered`, `rpc_update_quote` da `quote_locked_delivered`; rechazar y convertir en venta dan `quote_invalid_state`; el barrido no lo vence
- [ ] 2.6 Mismo gate: anular devuelve a `sent` o a `draft` según `sent_at`, con el motivo; un segundo remito es posible; `rpc_delete_quote` da `quote_not_deletable`; anular un remito sin presupuesto no cambia ninguno
- [ ] 2.7 Mismo gate: cadena completa con un solo descuento; remito editado manda en la venta; borrar la venta deja el presupuesto en `delivered`; el índice único y el CHECK de sentido rechazan la escritura directa; ACL de la RPC y del núcleo
- [ ] 2.8 `test_presupuesto_a_remito_race.sh` con dos conexiones: remito contra venta, remito contra remito con claves distintas, misma clave en paralelo, y anulación contra edición del presupuesto
- [ ] 2.9 Actualizar `test_document_status_transition_role_matrix.sql`: +4 filas (2 con roles, 2 NULL), pares producidos y la lista de llamadores
- [ ] 2.10 Confirmar que 2.1–2.9 fallan por lo que falta implementar y no por la fixture

## 3. Migración

- [ ] 3.1 Columna `delivery_notes.source_quote_id`, FK NO ACTION, CHECK de sentido, índice único parcial e índice de la FK
- [ ] 3.2 CHECK de `quotes.status` ampliado por agregación sobre la lista viva; cuatro transiciones en el catálogo
- [ ] 3.3 Extraer `_delivery_note_issue_sale_core` desde el cuerpo vivo y dejar `rpc_create_sale_delivery_note` como envoltorio con la misma firma, errores y respuesta; los gates de remitos siguen en verde **sin editarlos**
- [ ] 3.4 `rpc_convert_quote_to_delivery_note` con el orden de D6
- [ ] 3.5 `rpc_cancel_delivery_note`: reapertura del presupuesto, bloqueándolo antes que los productos
- [ ] 3.6 `rpc_update_quote` (`P0423 quote_locked_delivered`) y `rpc_delete_quote` (sin remitos que lo referencien)
- [ ] 3.7 ACL explícitas (sin `anon`; el núcleo tampoco para `authenticated`), COMMENT conservados e introspección final
- [ ] 3.8 Rollback en `supabase/migrations_bak/`, que aborta si hay presupuestos en `delivered`; probarlo en local
- [ ] 3.9 Todos los gates del grupo 2 y de 1.4 en verde sobre un `supabase db reset` local

## 4. CI

- [ ] 4.1 Cablear el gate y la carrera en `KPI_Validation.yml`, junto a los de remitos, en modo estricto
- [ ] 4.2 Paso de reaplicación al **final** de la cadena (después de `20261095000001`): dos corridas, esquema idéntico y los cuatro cuerpos vigentes

## 5. Backend

- [ ] 5.1 Test → esquemas: estado `delivered`, entrada y salida de la conversión (sin líneas ni precios), campos de enlace
- [ ] 5.2 Test → repositorio: llamada a la RPC; `get_quote` con el remito vigente, `has_delivery_notes` y la venta transitiva; `get_delivery_note` con el presupuesto de origen; filtro por `account_id` en cada JOIN
- [ ] 5.3 Test → service: `CAN_QUOTE`, errores nuevos como RFC 7807 y `40P01` → `concurrent_update_retry` con el ayudante compartido con remitos
- [ ] 5.4 Test → router: `POST /quotes/{id}/delivery-note`, `Idempotency-Key` obligatoria, 401/403/404/409
- [ ] 5.5 Test → sello "ACEPTADO" en el PDF de un presupuesto `delivered`, también con la validez pasada
- [ ] 5.6 Test de integración contra Postgres real: presupuesto → remito → venta, y anulación con reapertura
- [ ] 5.7 Suite completa del backend con la cobertura exigida

## 6. Frontend

- [ ] 6.1 Test → tipos, rótulo "Con remito", insignia con tokens semánticos y filtro del listado
- [ ] 6.2 Test → `quoteActions`: "Remito" visible y deshabilitada con motivo (vencido, servicio, cliente de baja); en `delivered` sólo compartir y duplicar; eliminar oculto con `has_delivery_notes`
- [ ] 6.3 Test → mensajes de `quote_has_service_lines` y `quote_locked_delivered` en `operation-errors.ts`
- [ ] 6.4 Test → `useConvertQuoteToDeliveryNote` y las invalidaciones, incluida la de presupuestos al anular un remito
- [ ] 6.5 Test → `ConvertQuoteToDeliveryNoteDialog`: sucursal obligatoria y preseleccionada, domicilio precargado, aviso de stock, error de stock con el diálogo abierto, doble clic, clave nueva por apertura y "Ver remito"
- [ ] 6.6 Test → `/presupuestos/[id]`: botón, "Remito generado" y "Venta generada" por el remito
- [ ] 6.7 Test → `/presupuestos/[id]/editar` bloquea `delivered` y ofrece ir al remito
- [ ] 6.8 Test → `/remitos/[id]`: "Desde presupuesto P-…"; `CancelDeliveryNoteDialog` avisa que el presupuesto se reabre
- [ ] 6.9 `pnpm vitest run` y `tsc --noEmit` sin errores nuevos
- [ ] 6.10 Verificación visual del detalle, el diálogo, el listado y el remito en escritorio y 375 px, en claro y oscuro: sin desborde, con la barra de acciones completa, foco y teclado en el diálogo

## 7. Documentación

- [ ] 7.1 KB: `04` (columna y estado), `05` (reglas RN-P y RN-R), `06` y `07` (flujo Presupuesto → Remito → Venta → Factura)
- [ ] 7.2 `CHANGES.md`; `CLAUDE.md` + `python scripts/ci/check_docs_sync.py --fix`; humo del PO en `docs/pendientes-manuales-po.md`
- [ ] 7.3 `openspec validate presupuesto-a-remito --strict`

## 8. Después del merge

- [ ] 8.1 Verificar en prod: última migración, cuerpos y ACL de las seis funciones, índice, CHECK y cuatro transiciones; ningún presupuesto cambió de estado; backend y frontend desplegados
- [ ] 8.2 [PO] Humo real: presupuesto → remito → venta → "Facturar" disponible, con un solo descuento de stock; anular un remito y ver el presupuesto reabierto
- [ ] 8.3 Avisar al PO para que le responda a la clienta
