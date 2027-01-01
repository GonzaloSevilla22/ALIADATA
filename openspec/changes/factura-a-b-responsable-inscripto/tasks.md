> **Governance CRÍTICO.** Ninguna tarea empieza sin la aprobación explícita del PO sobre `proposal.md`. Tres PRs de apply: **A** (grupos 1–6), **B** (7–9), **C** (11). Las tareas `[PO]` no las hace el agente. TDD: cada prueba nueva se ejecuta y se guarda en rojo antes de implementar.

> **El PR A se divide en dos.** **A1** = grupos 1–3 (sólo base de datos, más el mensaje del token nuevo en el frontend). **A2** = grupos 4–6 (backend y API), en otra corrida. Motivo: al mergear, la migración (GitHub Actions) y el backend (Render) se despliegan por separado y sin orden garantizado; con A1 solo en producción primero, el orden queda determinista. Por eso A1 debe convivir con el backend ya desplegado. El grupo 0 se saltea (OQ-8, ver `proposal.md`).

## 0. Hotfix previo (opcional: sólo si el PO acepta OQ-8)

- [ ] 0.1 [PO] Aprobación explícita del hotfix (CRÍTICO). Sin ella, saltear el grupo
- [ ] 0.2 Releer el cuerpo vivo, permisos y `COMMENT` de `rpc_emit_pending_cae`; confirmar que ningún flujo real emite un tipo distinto de `factura_c` por ahí
- [ ] 0.3 RED: gate SQL que **ejecuta** la RPC: RI con A, B y C, y monotributista con A y B, rechazados con `P0401 ri_not_supported`, sin fila y sin avance de secuencia; monotributista con C igual que hoy. Cubrir también `_c29_confirm_order_core` con tipo
- [ ] 0.4 GREEN: migración con el primer número libre, misma firma, guard antes de reservar número; rollback; gate cableado en `KPI_Validation.yml`
- [ ] 0.5 PR, CI, merge y verificación en prod. Actualizar el md5 de partida en design y el número de migración del PR A

## 1. Preparación y línea base (PR A)

- [x] 1.1 Registrar en `proposal.md` la respuesta del PO a OQ-1…OQ-8 y ajustar design y specs si alguna difiere de la recomendada
- [x] 1.2 `git fetch` y listar `supabase/migrations`: confirmar que `20261098000001` está libre; si no, usar el siguiente
- [x] 1.3 Leer en prod (sólo `SELECT`) `pg_get_functiondef`, `COMMENT`, permisos y md5 sin CR de las funciones de la tabla de design. Si alguno cambió, partir del cuerpo vivo y actualizar la tabla
- [x] 1.4 Listar en prod todo lo que llama a `rpc_emit_pending_cae` y `rpc_fiscal_document_claim_pending`, por `pg_get_functiondef` y en `backend/`; confirmar que no hay un llamador nuevo
- [x] 1.5 Repetir los conteos de `proposal.md` (órdenes cuyo total no coincide con sus líneas, comprobantes por tipo). Guardar sólo números en `evidence/`
- [x] 1.6 Listar qué fija la firma de las cuatro funciones que se reescriben. Ya visto para `rpc_fiscal_document_authorize`: `test_fiscal_cae_numero_autoritativo`, `test_factura_fiscal_imprimible`, `test_function_acl_gate` y `test_fiscal_emision_segura.py` esperan cinco parámetros. `KPI_Validation.yml` además reaplica `20261064000001`, que recrearía la versión de cinco y dejaría dos vivas; revisar lo mismo para `rpc_emit_pending_cae` con `20261063000001`
- [x] 1.7 Red de seguridad: correr los gates `test_facturar_venta_manual`, `test_fiscal_emit_consumidor_final`, `test_factura_fiscal_imprimible`, `test_venta_editable_sin_cae`, `test_punto_venta_predeterminado`, `test_function_acl_gate` y los tests de backend de fiscal; anotar la línea base
- [x] 1.8 Capturar la referencia de Factura C: fila completa de `fiscal_documents` y `FECAEDetRequest` de una emisión monotributista (sin cliente, con DNI y con CUIT), como fixture del «no cambia»

## 2. RED: gate SQL (PR A)

- [x] 2.1 Crear `supabase/tests/test_factura_ab_responsable_inscripto.sql` en transacción con `ROLLBACK`; molde `test_facturar_venta_manual.sql`. Siembra: cuenta RI de homologación, cuenta RI de producción, cuenta monotributista, clientes de cada condición y productos con y sin alícuota
- [x] 2.2 **Ejecutar** `rpc_emit_sale_invoice`: A a RI, A a monotributista (DocTipo 80), B a consumidor final, B con DNI (96), B a exento con CUIT, B sin cliente
- [x] 2.3 Los dos caminos: orden de `rpc_quick_sale` y venta manual promovida con `rpc_promote_legacy_sale_to_order`
- [x] 2.4 Importes: los tres casos de design D5 y una venta con variante que hereda del padre, línea de servicio y alícuota por defecto. Assertar suma exacta de alícuotas, de líneas y del total
- [x] 2.5 Cada bloqueo de design D8 y D9 que controla la base, más `lines_total_mismatch` e IVA que redondea a cero: sin fila nueva y sin avance de `document_sequences`
- [x] 2.6 Guard directo en `rpc_emit_pending_cae`: RI con C, monotributista con A, B sin desglose, desglose que no suma, alícuota repetida, A con DocTipo 96, B a RI, tipo desconocido
- [x] 2.7 RI en `produccion` rechazado con `ri_production_not_enabled` por las dos funciones
- [x] 2.8 Vista previa: igual a lo emitido; no escribe; orden de otra cuenta da `P0404`; `p_expected_plan` distinto da `invoice_plan_changed`
- [x] 2.9 Re-emisión después de `rejected` y `voided`: recalcula, y el comprobante viejo conserva su desglose
- [x] 2.10 Factura C igual a la referencia de 1.8, campo por campo; ninguna línea de venta ni de orden cambia al emitir
- [x] 2.11 Observaciones: `rpc_fiscal_document_authorize` guarda la lista junto con el CAE, también en la rama de colisión; sin lista queda NULL. Con 10234 se bloquea la A siguiente por las dos funciones, la B no; confirmar la modalidad desbloquea y una 10234 posterior vuelve a bloquear; una 10234 de otra cuenta o de otro ambiente no bloquea
- [x] 2.12 Estructura: una sola versión de cada función; el plan, `claim_pending` y `authorize` sin `EXECUTE` para `anon` ni `authenticated`; `COMMENT` presentes; sin escritura directa en `fiscal_documents` ni `document_sequences`
- [x] 2.13 Ejecutar y guardar la salida en rojo

## 3. GREEN: migración `20261098000001_factura_ab_responsable_inscripto.sql` (PR A)

- [x] 3.1 Cabecera con causa, mediciones, md5 de partida y rollback. LF
- [x] 3.2 Columnas y CHECK: `products.iva_rate`, `clients.fiscal_address`, `fiscal_profiles.iva_rate_default`, `factura_a_modalidad` y `factura_a_confirmada_at`, `fiscal_documents.iva_breakdown`, `receptor_address`, `arca_observaciones` y `arca_observado_at`. Verificar los permisos por columna de cada tabla
- [x] 3.3 `v_products_with_stock`: `iva_rate` como última columna, conservando opciones y permisos vivos
- [x] 3.4 Resolución de alícuota y `_fiscal_sale_invoice_plan` (D2, D3, D5, D8), internas
- [x] 3.5 `rpc_emit_pending_cae`: `DROP` + `CREATE` con los dos parámetros nuevos al final y `DEFAULT NULL`; guard de D7 y D14 antes de `rpc_next_document_number`; permisos y `COMMENT`
- [x] 3.6 `rpc_emit_sale_invoice`: `DROP` + `CREATE` con `p_expected_plan`; rama RI por el plan; rama no RI textual; mismo orden de locks y mismos controles de orden desincronizada y re-emisión
- [x] 3.7 `rpc_preview_sale_invoice`: sólo lectura, `authenticated`, con los mismos roles que la emisión
- [x] 3.8 `rpc_fiscal_document_claim_pending`: `DROP` + `CREATE` con `iva_breakdown`; re-`REVOKE` y `COMMENT`
- [x] 3.9 `rpc_fiscal_document_authorize`: `DROP` + `CREATE` con `p_observaciones` como sexto parámetro y `DEFAULT NULL`; el resto del cuerpo textual; re-`REVOKE` y `COMMENT`. Bloqueo por 10234 en el plan y en `rpc_emit_pending_cae` (D16)
- [x] 3.10 Verificación por introspección al final de la migración; `supabase db reset`; gate en verde
- [x] 3.11 Mutaciones: quitar por separado cada control de D7, el cálculo por diferencia, el cierre de producción, la escritura de observaciones y el bloqueo por 10234; el gate debe fallar en cada una
- [x] 3.12 `rollback_20261098000001_…sql` en `supabase/migrations_bak/`, probado ida y vuelta en local
- [x] 3.13 Cablear el gate en `KPI_Validation.yml` con `run_gate_strict.py`; ajustar los gates y los pasos de reaplicación de 1.6; actualizar `MONEY_GATES` si corresponde. Correr los de 1.7 y comparar

## 4. Backend: dominio y ARCA (PR A)

- [x] 4.1 RED/GREEN `invoice_type_resolver`: monotributista → A, exento emisor → C. Corregir los tests que fijan la regla vieja
- [x] 4.2 RED/GREEN paridad: test de integración que compara el resolver con la base en todas las combinaciones
- [x] 4.3 RED/GREEN `CAERequest` con desglose por alícuota e importes `Decimal`; el relay lo construye desde la fila
- [x] 4.4 RED/GREEN `WSFEAdapter`: `AlicIva` multialícuota, controles de D5 antes de enviar, sin tipo ni alícuota por defecto (los dos `.get(…, 6)`). Leer con context7 la documentación de `zeep` si hace falta tocar el armado
- [x] 4.5 Pedido de Factura C idéntico a la referencia de 1.8
- [x] 4.6 Marca previa, reconciliación y congelamiento con comprobantes A y B: envío sin respuesta, `FECompConsultar` que lo encuentra y que no lo encuentra
- [x] 4.7 RED/GREEN observaciones de un aprobado (D16): el adapter las devuelve desde `FECAESolicitar` y desde `FECompConsultar`; el relay las pasa a `update_authorized` en los dos caminos; quedan en `arca_observaciones`. Un caso por código (10234, 10217, 10063, 10188), uno con varias, uno con un código desconocido y uno con la lista ilegible, que conserva el CAE
- [x] 4.8 El stub sigue negándose en `produccion` con A y B
- [x] 4.9 (D17) RED/GREEN `PlatformCredentialProvider` por ambiente: juegos separados, ambiente obligatorio, sin fallback, claves fuera de `repr`, logs y errores
- [x] 4.10 (D17) RED/GREEN adapter y factory: falta del juego antes de la marca y sin red; cache del ticket separada; real si hay algún juego. Las cuatro combinaciones por los dos ambientes
- [x] 4.11 (D17) RED/GREEN CUIT del representante según el ambiente del perfil; revisar el resto de los llamadores (tabla en design)
- [x] 4.12 (D17) Delta spec `afip-platform-credential` y pasos del PO en `docs/pendientes-manuales-po.md` §15
- [x] 4.13 (D18) RED/GREEN guard del relay: una A o B nunca se envía ni se reconcilia contra ARCA producción mientras esté cerrada

## 5. Backend: API (PR A)

- [x] 5.1 RED/GREEN `GET /sales-orders/{id}/invoice-preview`: router → service → repository, schema de salida con importes decimales, bloqueos y avisos
- [x] 5.2 RED/GREEN `POST /sales-orders/{id}/emit-invoice`: `expected` opcional; dígito verificador y umbral antes de llamar a la RPC, sólo para emisor RI; errores RFC 7807 con la lista de bloqueos
- [x] 5.3 RED/GREEN `POST /fiscal/documents/emit`: los rechazos del guard se traducen a 4xx
- [x] 5.4 RED/GREEN `iva_rate` en productos (alta, edición tri-estado, lectura) y `fiscal_address` en clientes
- [x] 5.5 RED/GREEN alícuota por defecto y modalidad en el perfil fiscal, tri-estado; `factura_a_confirmada_at` la pone el servidor al recibir la modalidad
- [x] 5.6 RED/GREEN observaciones en las lecturas que alimentan el detalle del comprobante (ventas y órdenes)
- [x] 5.7 Integración real (`pytest -m "integration and not arca"`): vista previa y emisión A y B por HTTP, con otra cuenta y con cada rol; relay con cliente SOAP falso que aplica 10018, 10022, 10023, 10048, 10051 y 10061

## 6. Cierre del PR A

- [x] 6.1 Suite de backend con cobertura ≥ 87 % y todos los gates SQL
- [ ] 6.2 PR, CI en verde, merge. Verificar en prod: migración, md5, permisos, `COMMENT` y que una cuenta monotributista siguió facturando C con CAE real
- [ ] 6.3 Confirmar que un RI en `produccion` sigue cerrado (sólo lectura del cuerpo vivo; no intentar emitir)

## 7. PDF (PR B)

- [x] 7.1 Red de seguridad: tests de Factura C en verde y sin editar en todo el grupo
- [x] 7.2 RED/GREEN `build_invoice_view` para A: netos por línea, IVA por alícuota, receptor completo, leyenda por condición del receptor y por observación 10217, 409 si el desglose no suma
- [x] 7.3 RED/GREEN `build_invoice_view` para B: precios finales, bloque de Transparencia Fiscal, «A CONSUMIDOR FINAL»
- [x] 7.4 Textos legales como constantes con la norma citada
- [x] 7.5 Render y golden nuevos de A y B: una página, 60 líneas, dos alícuotas, A con la leyenda disparada por 10217, con y sin marca, homologación con marca de agua. Mirar las páginas renderizadas
- [x] 7.6 QR con `tipoCmp` 1 y 6

## 8. Pantallas (PR B)

- [x] 8.1 RED/GREEN hook `useInvoicePreview`: sólo se habilita con emisor RI y diálogo abierto; se invalida al guardar cliente, producto o perfil
- [x] 8.2 RED/GREEN `EmitirComprobanteDialog`: letra y motivo, receptor, importes, avisos, bloqueos con su acción, carga, error, `invoice_plan_changed`
- [x] 8.3 RED/GREEN `EmitInvoiceButton`: RI abre siempre el diálogo; monotributista igual que hoy, con test de que no pide la vista previa
- [x] 8.4 RED/GREEN formulario de cliente desde el bloqueo, con vuelta a la vista previa recalculada
- [x] 8.5 RED/GREEN «Domicilio fiscal» en el cliente; «Alícuota de IVA» en producto simple, padre y variante, sólo RI
- [x] 8.6 RED/GREEN sección «IVA y Factura A» en `/configuracion/fiscal`, sólo RI
- [x] 8.7 Mensajes de `translateEmitInvoiceError` para los códigos nuevos; retirar «Facturación A/B no disponible aún» y mostrar el cierre de producción mientras dure
- [x] 8.8 RED/GREEN observaciones: textos por código en `lib/fiscal-comprobante.ts`; alerta de 10234 y avisos en `FiscalInvoiceSummary` y en el resultado de la emisión, también cuando la autorización llega por Realtime; nada nuevo en Factura C; bloqueo explicado en «IVA y Factura A»
- [x] 8.9 Verificación visual con el arnés `facturar-venta` y Playwright: desktop 1280 y mobile 375, claro y oscuro, para A, B, bloqueada, dos alícuotas, autorizada con 10234 y con un aviso, cargando y error; más los tres formularios. Teclado, foco y contraste AA
- [x] 8.10 Recorrer las cinco entradas: `/ventas`, `/ventas/ordenes`, POS, presupuesto → venta, remito → venta

## 9. Cierre del PR B

- [x] 9.1 Suites completas, `tsc` sin errores nuevos, `openspec validate --strict`
- [x] 9.2 `docs/pendientes-manuales-po.md`: sección nueva con los pasos de homologación (grupo 10) y la primera emisión real
- [x] 9.3 PR, CI en verde, merge y verificación del despliegue (#718)

## 10. Homologación

- [x] 10.1 [PO] Confirmar o regenerar el certificado de homologación y crear la cuenta de prueba y sus tres clientes (proposal, puntos 1 a 3). Hecho 2026-12-31 (el cliente «Responsable Inscripto» lleva un CUIT inventado)
- [x] 10.2 Consultar `FEParamGetTiposIva` y `FEParamGetCondicionIvaReceptor` en homologación y comparar con los catálogos del código. Hecho 2026-12-31: coinciden (`evidence/ESTADO-10.md`)
- [x] 10.3 [PO] Emitir desde la app: B a consumidor final, B con DNI, A a RI, A a monotributista y una con dos alícuotas. Hecho 2026-12-31: cuatro comprobantes cubren los cinco casos; el «RI» lleva un CUIT inventado
- [x] 10.4a Verificar cada una: CAE, número siguiente al último de ARCA, `FECompConsultar` igual a lo guardado, observaciones anotadas. Evidencia sin CUIT ni nombres. Hecho 2026-12-31: 114 coincidencias, 0 diferencias
- [x] 10.4b [PO] Abrir el PDF de la Factura B con DNI y leer el QR de un comprobante con un lector real. Confirmado por el PO el 2026-12-31: el QR se lee y el PDF está bien
- [x] 10.5 Si ARCA rechaza al emisor con 10000 por no ser RI: detenerse y volver al PO con las opciones del punto 4 del proposal. No ocurrió (2026-12-31): homologación autorizó A y B
- [ ] 10.6 [PO] Conseguir las respuestas de la primera cuenta RI (proposal, puntos 5 a 9) y del contador (punto 10)
- [x] 10.7 Observación 10238 (CUIT del receptor inexistente) como alerta con acción para corregir el cliente; alertas visibles también en Factura C; texto de la 10234 con dónde se anula. Sólo frontend (D16)

## 11. Apertura de producción (PR C)

- [x] 11.0a **Bloqueante para abrir producción.** Fijar el ambiente del comprobante al emitir (design D19): columna `fiscal_documents.ambiente` sellada por las dos RPCs de emisión y un disparador, `claim_pending` y `authorize` usan la del comprobante. Migración `20261099000001`. El guard de D18 NO se quita acá
- [x] 11.0b Cerrar los residuos del camino directo por PostgREST (design D20, D21 y D22). PO 2026-12-31: se cierran los dos. Tercero, `rpc_emit_subscription_payment_cae` sin control de administrador de plataforma: PO 2026-12-31: se suma y se cierra
- [x] 11.0c Después de que `20261099000001` esté en producción: pasar `_fiscal_invoice_a_block` y `fiscal_profile_repository.get_by_account_id` de `COALESCE(emisor_snapshot->>'ambiente', perfil)` a la columna `ambiente`, y revisar las tres lecturas `fd.*, fp.ambiente` del repositorio (`list_pending`, `list_pending_all`, `list_authorized_without_fecha`; esta última decide a qué ambiente consulta el backfill de fechas). El gate de A1 (bloque 11) simula «otro ambiente» editando `emisor_snapshot`: con la columna inmutable hay que cambiar esa simulación. Hecho 2026-12-31: migración `20261102000001`, espejo y las tres lecturas por la columna; un comprobante sin ambiente no cuenta para el bloqueo y el backfill no lo consulta (`evidence/ESTADO-C1.md`)
- [x] 11.0d **Orden de apertura (PR C), en dos pasos** por el despliegue: primero el backend sin el guard de D18, verificado en vivo; después la migración que quita la condición de D14. Con la migración primero, el backend viejo frenaría la primera A o B real hasta el deploy. Paso 1 hecho (2026-12-31): guard D18 retirado del relay; falta verificarlo en vivo y el paso 2. Paso 2 hecho (2026-12-31): migración `20261103000001` (`evidence/ESTADO-C2.md`)
- [x] 11.1 [PO] Visto bueno escrito para abrir producción, con 10.4 y 10.6 completos. Visto bueno escrito del PO, 2026-12-31. 10.4 completa. 10.6 sigue abierta: el PO decidió abrir sin esperar las respuestas
- [x] 11.2 RED: el gate pasa a exigir que un RI en `produccion` emita
- [x] 11.3 GREEN: migración que quita la condición de D14, desde el cuerpo vivo, y su rollback de una línea
- [x] 11.4 Retirar el mensaje de «disponible pronto»
- [ ] 11.5 PR, merge y verificación en prod
- [ ] 11.6 [PO] Primera emisión real acompañada: una B, después una A. Comprobar en ARCA y con el lector de QR
- [ ] 11.7 Verificar por SQL de sólo lectura que las dos quedaron `authorized`, sin envíos sin confirmar y sin la observación 10234

## 12. Documentación y cierre

- [ ] 12.1 KB: `04`, `05` (regla de tipo, precios finales, redondeo) y `09`; `CLAUDE.md` + `check_docs_sync.py --fix`
- [ ] 12.2 `CHANGES.md`: estado y candidatos `nc-real-emision`, `iva-debito-kpis-asientos`, `factura-a-con-leyenda`, `receptor-cuit-doctipo-factura-c`, `iva-exento-no-gravado`, `factura-concepto-servicios`, `receptor-condiciones-iva-restantes`, `reconciliacion-verifica-comprobante`
- [ ] 12.3 Archive
