# Estado de la apertura, paso 2 (tareas 11.2 a 11.4)

Rama: `opsx/factura-a-b-responsable-inscripto-apply-c2` (desde `origin/main` b2a3447b).
**Este PR abre la emisión fiscal real de Factura A y B.**

## Hecho

- Migración `20261103000001_ri_produccion_abierta.sql` y su rollback en `supabase/migrations_bak/`.

| Función | md5 de `prosrc` sin CR, partida | nuevo |
|---|---|---|
| `_fiscal_sale_invoice_plan` | `ea8cc580f72a005d7f595a181e073b42` | `491319cdca250c0c88ef9caa0eaad9ff` |
| `rpc_emit_pending_cae` | `34dc10e07ee59ee6c3225876df28d7d9` | `16bb191c76ec1f4b740880a486752acb` |

- Gates y tests que afirmaban el cierre: ahora exigen que un RI en `produccion` emita.
- Frontend: retirado el manejo especial del mensaje; caso `cerrada` fuera del arnés y de su spec visual.
- Spec, design (D14, D18, D19), tasks y pendientes del PO (15.c).
- Bloque de reaplicación al final de `KPI_Validation.yml`.

## Diff de los cuerpos (partida → nuevo)

`_fiscal_sale_invoice_plan`:

```diff
@@ -37,9 +37,4 @@
     RAISE EXCEPTION 'invoice_preview_not_applicable: la vista previa es sólo para emisores Responsables Inscriptos'
       USING ERRCODE = 'P0422';
-  END IF;
-  -- design D14: producción cerrada hasta la migración de apertura (PR C).
-  IF v_profile.ambiente IS DISTINCT FROM 'homologacion' THEN
-    RAISE EXCEPTION 'ri_production_not_enabled: la Factura A y B estará disponible pronto.'
-      USING ERRCODE = 'P0401';
   END IF;
 
```

`rpc_emit_pending_cae` (el bloque quitado y la frase del comentario que quedaba falsa):

```diff
@@ -56,11 +56,6 @@
   -- factura-a-b-responsable-inscripto (D7, D14): este es el punto por el que
   -- pasan todos los caminos, así que valida por sí mismo y ANTES de reservar
-  -- número. Producción cerrada para el RI hasta la migración de apertura.
+  -- número. El Responsable Inscripto emite en el ambiente de su perfil (producción abierta: 20261103000001).
   v_is_ri := v_profile.iva_condition = 'responsable_inscripto';
-
-  IF v_is_ri AND v_profile.ambiente IS DISTINCT FROM 'homologacion' THEN
-    RAISE EXCEPTION 'ri_production_not_enabled: la Factura A y B estará disponible pronto.'
-      USING ERRCODE = 'P0401';
-  END IF;
 
   IF p_comprobante_type IS NULL OR p_comprobante_type NOT IN ('factura_a', 'factura_b', 'factura_c') THEN
```

La migración también actualiza los `COMMENT` de las dos funciones y el de `rpc_emit_sale_invoice` (su cuerpo no se toca); el rollback restaura los tres. La introspección exige que ninguno de los dos cuerpos contenga ya `ri_production_not_enabled`.

## Orden de despliegue

- **Base nueva con frontend y backend viejos:** un RI en producción ya emite; el código viejo conserva un mensaje que nunca aparece.
- **Frontend o backend nuevos con la base vieja:** la base responde `403` con `Sin permiso: ri_production_not_enabled: la Factura A y B estará disponible pronto.` El manejo genérico mostraba ese texto crudo; `translateEmitInvoiceError` ahora quita los rótulos técnicos de cualquier rechazo sin traducción propia. El usuario ve «La Factura A y B estará disponible pronto.» con «Reintentar», y «Emitir» deshabilitado.
- La migración no cambia firmas, permisos ni datos.

## Verificación local

- Rojo: `c2-gate-rojo.log`, `c2-pytest-rojo.log`, `c2-vitest-rojo.log`. Verde: `c2-gate-verde.log`, `c2-pytest-verde.log`; vitest, 9 archivos y 94 tests.
- Rollback ida y vuelta: `c2-rollback-ensayo.log`. El bloque nuevo de CI se corrió en local contra el stack.
- En verde también los demás gates SQL que tocan la emisión, `test_function_acl_gate.sql` y `test_errcode_5char_gate.sql`.
- Suite hermética (`-m "not integration"`): sólo los 7 fallos locales conocidos de `test_invoice_pdf.py`.
- Pasada visual del diálogo con el arnés (1280 y 375, claro y oscuro): 24 casos en verde.
- `openspec validate factura-a-b-responsable-inscripto --strict`: válido.
- Stack compartido: se le aplicaron `20261101000001` y `20261102000001` (de `main`). Al terminar, las dos funciones quedan con sus cuerpos de partida (rollback).

## Quedó viejo

`sonda-arca-homologacion.py` tiene fijado el md5 de partida del plan (`PROD_PLAN_MD5`): es evidencia fechada, no se toca. Desde `receptor-condiciones-iva-restantes` vive en `scripts/fiscal/` y su md5 se actualiza con la migración que redefine el plan.

## Falta

- PR, CI, merge y verificación en producción (11.5).
- 11.6 (primera emisión real acompañada) y 11.7.

## Enmienda 2

`test_facturar_venta_manual.sql` fija en su bloque (0) el md5 del `COMMENT` de `rpc_emit_sale_invoice`; CI falló por eso en `ff7082b6`. Pin actualizado a `8b9cbdfb5e2ef9cecd9ce0883f14a080` (antes `6f677b792987774ad687a1fef0b1763f`). Es el único pin de estado final que la apertura rompía. Salida en `c2-gate-venta-manual-verde.log`.
