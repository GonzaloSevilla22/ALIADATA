-- =============================================================================
-- presupuesto-a-remito (governance MEDIO con tramo ALTO: reescribe RPCs que
-- mueven stock). openspec/changes/presupuesto-a-remito/design.md.
--
-- Presupuesto -> Remito -> Venta -> Factura con UN solo descuento de stock:
--   1. delivery_notes.source_quote_id (FK NO ACTION, sólo sentido venta, un
--      remito vigente por presupuesto).
--   2. quotes.status suma `delivered` (no terminal) y el catálogo, 4 filas.
--   3. _delivery_note_issue_sale_core: núcleo interno de emisión compartido.
--   4. rpc_convert_quote_to_delivery_note (nueva).
--   5. rpc_create_sale_delivery_note (envoltorio, misma firma, errores y
--      respuesta), rpc_cancel_delivery_note (reabre), rpc_update_quote
--      (quote_locked_delivered), rpc_delete_quote (sin remitos que lo refieran).
--
-- Los cuatro cuerpos reescritos parten de pg_get_functiondef VIVO (verificado
-- contra prod el 2026-12-29; CREATE OR REPLACE conserva firma, COMMENT y ACL).
-- Idempotente y transaccional (la CLI aplica cada archivo en una transacción).
-- =============================================================================


-- =============================================================================
-- 1. Enlace en el remito
-- =============================================================================
ALTER TABLE public.delivery_notes ADD COLUMN IF NOT EXISTS source_quote_id uuid;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.delivery_notes'::regclass
                   AND conname = 'delivery_notes_source_quote_id_fkey') THEN
    ALTER TABLE public.delivery_notes ADD CONSTRAINT delivery_notes_source_quote_id_fkey
      FOREIGN KEY (source_quote_id) REFERENCES public.quotes (id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.delivery_notes'::regclass
                   AND conname = 'delivery_notes_source_quote_direction') THEN
    ALTER TABLE public.delivery_notes ADD CONSTRAINT delivery_notes_source_quote_direction
      CHECK (source_quote_id IS NULL OR direction = 'sale');
  END IF;
END $$;

-- Un presupuesto tiene a lo sumo un remito VIGENTE (los anulados conservan el enlace).
CREATE UNIQUE INDEX IF NOT EXISTS delivery_notes_source_quote_active_uidx
  ON public.delivery_notes (source_quote_id)
  WHERE source_quote_id IS NOT NULL AND status <> 'canceled';
-- Cubre también los anulados (lo usa el borrado del presupuesto y la FK).
CREATE INDEX IF NOT EXISTS delivery_notes_source_quote_idx
  ON public.delivery_notes (source_quote_id) WHERE source_quote_id IS NOT NULL;


-- =============================================================================
-- 2. Estado y transiciones
-- =============================================================================
-- CHECK compartido en la cadena de reaplicación: se amplía por agregado sobre la
-- lista VIVA, nunca escrita a mano.
DO $$
DECLARE
  v_def     text;
  v_comment text;
  v_values  text[];
BEGIN
  SELECT pg_get_constraintdef(c.oid), obj_description(c.oid, 'pg_constraint')
  INTO   v_def, v_comment
  FROM   pg_constraint c
  WHERE  c.conrelid = 'public.quotes'::regclass AND c.conname = 'quotes_status_check';
  IF v_def IS NULL THEN
    RAISE EXCEPTION 'presupuesto-a-remito: no existe quotes_status_check';
  END IF;

  SELECT array_agg(r.m[1] ORDER BY r.o) INTO v_values
  FROM   regexp_matches(v_def, '''([^'']+)''', 'g') WITH ORDINALITY AS r(m, o);

  IF NOT ('delivered' = ANY (v_values)) THEN
    v_values := v_values || 'delivered'::text;
    ALTER TABLE public.quotes DROP CONSTRAINT quotes_status_check;
    EXECUTE format('ALTER TABLE public.quotes ADD CONSTRAINT quotes_status_check CHECK (status = ANY (ARRAY[%s]::text[]))',
                   (SELECT string_agg(quote_literal(v), ', ' ORDER BY o) FROM unnest(v_values) WITH ORDINALITY AS u(v, o)));
    IF v_comment IS NOT NULL THEN
      EXECUTE format('COMMENT ON CONSTRAINT quotes_status_check ON public.quotes IS %L', v_comment);
    END IF;
  END IF;
END $$;

-- draft|sent -> delivered la produce la conversión (vendedor, admin, dueño); la
-- vuelta la produce la anulación del remito (sistema: ya exigió admin/dueño).
INSERT INTO public.document_status_transitions
  (document_type, from_status, to_status, is_terminal_to, requires_reason, allowed_role)
VALUES
  ('quote', 'draft',     'delivered', false, false, ARRAY['seller', 'admin', 'owner']),
  ('quote', 'sent',      'delivered', false, false, ARRAY['seller', 'admin', 'owner']),
  ('quote', 'delivered', 'draft',     false, false, NULL),
  ('quote', 'delivered', 'sent',      false, false, NULL)
ON CONFLICT (document_type, from_status, to_status) WHERE from_status IS NOT NULL DO NOTHING;


-- =============================================================================
-- 3. Núcleo interno de emisión (venta)
-- =============================================================================
-- Domicilio y notas, normalizados y con los mismos límites y literales que el
-- remito a mano (la emisión a mano y la nacida de un presupuesto comparten uno).
CREATE OR REPLACE FUNCTION public._delivery_note_clean_header(
  p_delivery_address text, p_notes text, OUT o_address text, OUT o_notes text)
LANGUAGE plpgsql
IMMUTABLE
SET search_path TO 'public'
AS $function$
BEGIN
  o_address := NULLIF(btrim(COALESCE(p_delivery_address, '')), '');
  IF o_address IS NOT NULL AND char_length(o_address) > 500 THEN
    RAISE EXCEPTION 'delivery_note_address_too_long: el domicilio admite hasta 500 caracteres' USING ERRCODE = 'P0400';
  END IF;
  o_notes := NULLIF(btrim(COALESCE(p_notes, '')), '');
  IF o_notes IS NOT NULL AND char_length(o_notes) > 2000 THEN
    RAISE EXCEPTION 'delivery_note_notes_too_long: las notas admiten hasta 2.000 caracteres' USING ERRCODE = 'P0400';
  END IF;
END;
$function$;

-- Única definición de cómo un remito de venta nace y descuenta stock. El que
-- llama ya autorizó, bloqueó los productos y validó las líneas (`p_valid`, la
-- salida de _delivery_note_validate_items). Numeración e historial: disparadores.
CREATE OR REPLACE FUNCTION public._delivery_note_issue_sale_core(
  p_account_id uuid, p_dn_id uuid, p_client_id uuid, p_branch_id uuid,
  p_delivery_address text, p_notes text, p_valid jsonb, p_carry jsonb,
  p_source_quote_id uuid, p_user_id uuid)
RETURNS void
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
BEGIN
  INSERT INTO public.delivery_notes
    (id, account_id, direction, branch_id, client_id, status, issued_on,
     delivery_address, notes, total, created_by, source_quote_id)
  VALUES
    (p_dn_id, p_account_id, 'sale', p_branch_id, p_client_id, 'issued', public.reporting_local_today(),
     p_delivery_address, p_notes, (p_valid->>'total')::numeric, p_user_id, p_source_quote_id);

  PERFORM public._delivery_note_insert_items(p_account_id, p_dn_id, p_valid->'lines', p_carry);

  PERFORM public._delivery_note_apply_stock(p_account_id, p_dn_id, gen_random_uuid(),
                                            public._delivery_note_held_pairs(p_dn_id));
END;
$function$;


-- =============================================================================
-- 4. Conversión de presupuesto a remito (D6)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.rpc_convert_quote_to_delivery_note(
  p_idempotency_key text, p_quote_id uuid, p_expected_revision integer,
  p_branch_id uuid, p_delivery_address text, p_notes text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_uid         uuid;
  v_quote       public.quotes%ROWTYPE;
  v_dn_id       uuid;
  v_inserted    integer;
  v_existing_op uuid;
  v_branch      RECORD;
  v_address     text;
  v_notes       text;
  v_item        RECORD;
  v_product     RECORD;
  v_products    uuid[];
  v_items       jsonb;
  v_carry       jsonb;
  v_valid       jsonb;
BEGIN
  v_uid := auth.uid();
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_idempotency_key IS NULL OR btrim(p_idempotency_key) = '' THEN
    RAISE EXCEPTION 'idempotency_key_required: la emisión del remito necesita una clave de idempotencia'
      USING ERRCODE = 'P0400';
  END IF;
  IF p_expected_revision IS NULL THEN
    RAISE EXCEPTION 'quote_revision_required: falta la versión del presupuesto que se confirmó'
      USING ERRCODE = 'P0400';
  END IF;

  -- 1. Lock del documento de origen, filtrado por la cuenta activa.
  SELECT * INTO v_quote
  FROM   public.quotes
  WHERE  id = p_quote_id AND account_id IN (SELECT public.current_account_ids())
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'quote_not_found: %', p_quote_id USING ERRCODE = 'P0404';
  END IF;

  -- 2. Rol: quien puede escribir presupuestos Y emitir remitos.
  PERFORM public._quote_assert_can_write(v_quote.account_id);
  PERFORM public._delivery_note_assert_role(v_quote.account_id, 'issue');

  -- 3. Idempotencia, ya bajo el lock del presupuesto (molde DEC-06: la fila se
  -- inserta antes de escribir y revierte con el remito).
  v_dn_id := gen_random_uuid();
  INSERT INTO public.operation_idempotency (user_id, operation_kind, idempotency_key, operation_id)
  VALUES (v_uid, 'delivery_note_sale', p_idempotency_key, v_dn_id)
  ON CONFLICT (user_id, operation_kind, idempotency_key) DO NOTHING;
  GET DIAGNOSTICS v_inserted = ROW_COUNT;

  IF v_inserted = 0 THEN
    SELECT o.operation_id INTO v_existing_op
    FROM   public.operation_idempotency o
    WHERE  o.user_id = v_uid AND o.operation_kind = 'delivery_note_sale' AND o.idempotency_key = p_idempotency_key;
    IF EXISTS (
      SELECT 1 FROM public.delivery_notes dn
      WHERE dn.id = v_existing_op AND dn.source_quote_id = p_quote_id AND dn.account_id = v_quote.account_id
    ) THEN
      -- La clave identifica el intento: devuelve el mismo remito aunque hoy esté anulado.
      RETURN public._delivery_note_payload(v_existing_op) || jsonb_build_object('replayed', true);
    END IF;
    RAISE EXCEPTION 'idempotency_key_conflict: la clave ya se usó para otra operación' USING ERRCODE = 'P0409';
  END IF;

  -- 4. Estado, vencimiento (día ART), versión, líneas y cliente, sobre la fila bloqueada.
  IF v_quote.status NOT IN ('draft', 'sent') THEN
    RAISE EXCEPTION 'quote_invalid_state: estado % no es convertible', v_quote.status
      USING ERRCODE = 'P0409';
  END IF;
  IF v_quote.valid_until IS NOT NULL AND v_quote.valid_until < public.reporting_local_today() THEN
    RAISE EXCEPTION 'quote_expired: valid_until % ya pasó', v_quote.valid_until USING ERRCODE = 'P0409';
  END IF;
  IF p_expected_revision <> v_quote.revision THEN
    RAISE EXCEPTION 'quote_changed: el presupuesto cambió mientras se confirmaba el remito (versión %, vigente %)',
      p_expected_revision, v_quote.revision
      USING ERRCODE = 'P0409';
  END IF;
  -- Rechazar y no omitir: una venta nacida del remito saldría por menos de lo cotizado.
  IF EXISTS (SELECT 1 FROM public.quote_items qi WHERE qi.quote_id = p_quote_id AND qi.product_id IS NULL) THEN
    RAISE EXCEPTION 'quote_has_service_lines: el presupuesto tiene líneas de servicio y el remito sólo lleva productos'
      USING ERRCODE = 'P0400';
  END IF;
  IF v_quote.client_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.clients c
    WHERE c.id = v_quote.client_id AND c.account_id = v_quote.account_id AND c.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'quote_client_unavailable: el cliente fue dado de baja: editá el presupuesto y elegí un cliente vigente'
      USING ERRCODE = 'P0404';
  END IF;

  -- 5. Sucursal de la que sale la mercadería (bloqueada contra baja concurrente).
  IF p_branch_id IS NULL THEN
    RAISE EXCEPTION 'delivery_note_branch_required: el remito necesita la sucursal de la que sale la mercadería'
      USING ERRCODE = 'P0400';
  END IF;
  SELECT id, status INTO v_branch
  FROM   public.branches
  WHERE  id = p_branch_id AND account_id = v_quote.account_id AND is_active = TRUE
  FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'branch_not_found or not active for this account' USING ERRCODE = 'P0404';
  END IF;
  IF v_branch.status = 'closed' THEN
    RAISE EXCEPTION 'branch_closed: la sucursal está cerrada' USING ERRCODE = 'P0422';
  END IF;

  SELECT h.o_address, h.o_notes INTO v_address, v_notes
  FROM   public._delivery_note_clean_header(p_delivery_address, p_notes) AS h;

  -- 6. Productos bloqueados por id ascendente; guards con los errores del
  -- presupuesto (los mismos que la conversión a venta).
  SELECT array_agg(DISTINCT qi.product_id) INTO v_products
  FROM   public.quote_items qi WHERE qi.quote_id = p_quote_id;
  PERFORM public._delivery_note_lock_products(v_quote.account_id, v_products);

  FOR v_item IN
    SELECT qi.product_id, qi.name_snapshot
    FROM   public.quote_items qi
    WHERE  qi.quote_id = p_quote_id
    ORDER BY qi.line_no NULLS LAST, qi.id
  LOOP
    SELECT p.id, p.name, p.stock_control_type INTO v_product
    FROM   public.products p
    WHERE  p.id = v_item.product_id AND p.account_id = v_quote.account_id AND p.deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'quote_product_unavailable: %', COALESCE(v_item.name_snapshot, v_item.product_id::text)
        USING ERRCODE = 'P0404';
    END IF;
    IF v_product.stock_control_type = 'variant_only' OR EXISTS (
      SELECT 1 FROM public.products c WHERE c.parent_id = v_item.product_id AND c.deleted_at IS NULL
    ) THEN
      RAISE EXCEPTION 'product_is_parent: "%" se vende a través de sus variantes', v_product.name
        USING ERRCODE = 'P0400';
    END IF;
  END LOOP;

  -- D4: producto, unidad, cantidad, precio y subtotal salen del presupuesto sin
  -- recalcular (el descuento ya está adentro).
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'product_id', qi.product_id, 'unit_id', qi.unit_id, 'quantity', qi.quantity,
           'price', qi.price, 'subtotal', qi.subtotal) ORDER BY qi.line_no NULLS LAST, qi.id), '[]'::jsonb)
  INTO   v_items
  FROM   public.quote_items qi WHERE qi.quote_id = p_quote_id;

  v_valid := public._delivery_note_validate_items(v_quote.account_id, p_branch_id, v_items, NULL);

  -- Nombre, SKU e IVA congelados en el presupuesto; costo del día de la emisión.
  -- El arrastre es por producto: con dos líneas del mismo, la de menor line_no.
  SELECT jsonb_object_agg(s.product_id, jsonb_build_object(
           'name_snapshot', s.name_snapshot, 'sku_snapshot', s.sku_snapshot,
           'unit_cost_snapshot', s.cost, 'iva_rate_snapshot', s.iva_rate_snapshot))
  INTO   v_carry
  FROM  (SELECT DISTINCT ON (qi.product_id)
                qi.product_id, COALESCE(qi.name_snapshot, p.name) AS name_snapshot,
                qi.sku_snapshot, p.cost, qi.iva_rate_snapshot
         FROM   public.quote_items qi
         JOIN   public.products p ON p.id = qi.product_id AND p.account_id = v_quote.account_id
         WHERE  qi.quote_id = p_quote_id
         ORDER BY qi.product_id, qi.line_no NULLS LAST, qi.id) s;

  -- 7. Núcleo compartido, estado e historial.
  PERFORM public._delivery_note_issue_sale_core(
    v_quote.account_id, v_dn_id, v_quote.client_id, p_branch_id, v_address, v_notes,
    v_valid, v_carry, p_quote_id, v_uid);

  PERFORM public.record_status_transition(
    v_quote.account_id, 'quote', p_quote_id, v_quote.status, 'delivered', v_uid, NULL);
  UPDATE public.quotes
  SET    status = 'delivered', updated_at = now(), updated_by = v_uid
  WHERE  id = p_quote_id;

  RETURN public._delivery_note_payload(v_dn_id) || jsonb_build_object('replayed', false);
END;
$function$;


-- =============================================================================
-- 5. Cuerpos reescritos (desde el vivo)
-- =============================================================================
CREATE OR REPLACE FUNCTION public.rpc_create_sale_delivery_note(p_idempotency_key text, p_client_id uuid, p_branch_id uuid, p_delivery_address text, p_notes text, p_items jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid         uuid;
  v_dn_id       uuid;
  v_inserted    integer;
  v_existing_op uuid;
  v_account_id  uuid;
  v_branch      RECORD;
  v_address     text;
  v_notes       text;
  v_products    uuid[];
  v_valid       jsonb;
BEGIN
  v_uid := auth.uid();
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_idempotency_key IS NULL OR btrim(p_idempotency_key) = '' THEN
    RAISE EXCEPTION 'idempotency_key_required: la emisión del remito necesita una clave de idempotencia'
      USING ERRCODE = 'P0400';
  END IF;

  -- DEC-06, molde exacto de _c29_confirm_order_core: la fila se inserta ANTES
  -- de escribir y revierte con el remito. Un envío concurrente con la misma
  -- clave espera acá al primero y cae en DO NOTHING (nunca un 23505).
  v_dn_id := gen_random_uuid();
  INSERT INTO public.operation_idempotency (user_id, operation_kind, idempotency_key, operation_id)
  VALUES (v_uid, 'delivery_note_sale', p_idempotency_key, v_dn_id)
  ON CONFLICT (user_id, operation_kind, idempotency_key) DO NOTHING;
  GET DIAGNOSTICS v_inserted = ROW_COUNT;

  IF v_inserted = 0 THEN
    SELECT operation_id INTO v_existing_op
    FROM   public.operation_idempotency
    WHERE  user_id = v_uid AND operation_kind = 'delivery_note_sale' AND idempotency_key = p_idempotency_key;
    IF v_existing_op IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.delivery_notes dn
      WHERE dn.id = v_existing_op AND dn.direction = 'sale'
        AND dn.account_id IN (SELECT public.current_account_ids())
    ) THEN
      RETURN public._delivery_note_payload(v_existing_op) || jsonb_build_object('replayed', true);
    END IF;
    RAISE EXCEPTION 'idempotency_key_conflict: la clave ya se usó para otra operación' USING ERRCODE = 'P0409';
  END IF;

  IF p_client_id IS NULL THEN
    RAISE EXCEPTION 'delivery_note_client_required: el remito necesita un cliente' USING ERRCODE = 'P0400';
  END IF;

  -- La cuenta es la del cliente, entre las del usuario (molde de rpc_create_quote).
  SELECT c.account_id INTO v_account_id
  FROM   public.clients c
  WHERE  c.id = p_client_id
    AND  c.account_id IN (SELECT public.current_account_ids());
  IF v_account_id IS NULL THEN
    RAISE EXCEPTION 'client_not_found: %', p_client_id USING ERRCODE = 'P0404';
  END IF;

  PERFORM public._delivery_note_assert_role(v_account_id, 'issue');

  IF NOT EXISTS (SELECT 1 FROM public.clients WHERE id = p_client_id AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'client_not_found: %', p_client_id USING ERRCODE = 'P0404';
  END IF;

  IF p_branch_id IS NULL THEN
    RAISE EXCEPTION 'delivery_note_branch_required: el remito necesita la sucursal de la que sale la mercadería'
      USING ERRCODE = 'P0400';
  END IF;
  SELECT id, status INTO v_branch
  FROM   public.branches
  WHERE  id = p_branch_id AND account_id = v_account_id AND is_active = TRUE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'branch_not_found or not active for this account' USING ERRCODE = 'P0404';
  END IF;
  IF v_branch.status = 'closed' THEN
    RAISE EXCEPTION 'branch_closed: la sucursal está cerrada' USING ERRCODE = 'P0422';
  END IF;

  SELECT h.o_address, h.o_notes INTO v_address, v_notes
  FROM   public._delivery_note_clean_header(p_delivery_address, p_notes) AS h;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'delivery_note_items_required: el remito necesita al menos una línea' USING ERRCODE = 'P0400';
  END IF;

  -- Lock de los productos ANTES de validarlos (TOCTOU, D4 paso 5).
  SELECT array_agg(DISTINCT NULLIF(e->>'product_id', '')::uuid) INTO v_products
  FROM   jsonb_array_elements(p_items) AS e
  WHERE  jsonb_typeof(e) = 'object';
  PERFORM public._delivery_note_lock_products(v_account_id, v_products);

  v_valid := public._delivery_note_validate_items(v_account_id, p_branch_id, p_items, NULL);

  -- presupuesto-a-remito: inserción, numeración, historial y stock viven en el
  -- núcleo que comparte con la conversión de un presupuesto.
  PERFORM public._delivery_note_issue_sale_core(
    v_account_id, v_dn_id, p_client_id, p_branch_id, v_address, v_notes, v_valid, NULL, NULL, v_uid);

  RETURN public._delivery_note_payload(v_dn_id) || jsonb_build_object('replayed', false);
END;
$function$;

CREATE OR REPLACE FUNCTION public.rpc_cancel_delivery_note(p_delivery_note_id uuid, p_expected_revision integer, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid      uuid;
  v_dn       RECORD;
  v_reason   text;
  v_products uuid[];
  v_quote    public.quotes%ROWTYPE;
  v_reopen   text;
BEGIN
  v_uid := auth.uid();
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- remitos-compra (D6): sin filtro de sentido; rol, historial y textos salen
  -- de la fila del remito.
  SELECT * INTO v_dn
  FROM   public.delivery_notes
  WHERE  id = p_delivery_note_id
    AND  account_id IN (SELECT public.current_account_ids())
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'delivery_note_not_found: %', p_delivery_note_id USING ERRCODE = 'P0404';
  END IF;

  PERFORM public._delivery_note_assert_role_dir(v_dn.account_id, 'void', v_dn.direction);

  IF v_dn.status = 'converted' THEN
    IF v_dn.direction = 'purchase' THEN
      RAISE EXCEPTION 'delivery_note_locked_converted: el remito ya se convirtió en compra: para anularlo, primero eliminá la compra'
        USING ERRCODE = 'P0423';
    END IF;
    RAISE EXCEPTION 'delivery_note_locked_converted: el remito ya se convirtió en venta: para anularlo, primero eliminá la venta'
      USING ERRCODE = 'P0423';
  END IF;
  IF v_dn.status <> 'issued' THEN
    RAISE EXCEPTION 'delivery_note_invalid_state: el remito está % y no se puede anular', v_dn.status
      USING ERRCODE = 'P0409';
  END IF;
  IF p_expected_revision IS NULL THEN
    RAISE EXCEPTION 'delivery_note_revision_required: falta la versión del remito que se anula' USING ERRCODE = 'P0400';
  END IF;
  IF p_expected_revision <> v_dn.revision THEN
    RAISE EXCEPTION 'delivery_note_changed: el remito cambió desde que lo abriste (versión % vs %) — recargalo',
      p_expected_revision, v_dn.revision
      USING ERRCODE = 'P0409';
  END IF;

  v_reason := NULLIF(btrim(COALESCE(p_reason, '')), '');
  IF v_reason IS NULL THEN
    RAISE EXCEPTION 'delivery_note_cancel_reason_required: anular un remito exige un motivo' USING ERRCODE = 'P0400';
  END IF;
  IF char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'delivery_note_cancel_reason_too_long: el motivo admite hasta 500 caracteres' USING ERRCODE = 'P0400';
  END IF;

  -- Autosuficiente (D9/D16): nunca mover stock en una sucursal que no opera.
  IF NOT EXISTS (
    SELECT 1 FROM public.branches
    WHERE id = v_dn.branch_id AND is_active = TRUE AND status IS DISTINCT FROM 'closed'
  ) THEN
    RAISE EXCEPTION 'delivery_note_branch_inactive: la sucursal del remito está desactivada o cerrada — reactivala para anular el remito'
      USING ERRCODE = 'P0422';
  END IF;

  -- presupuesto-a-remito (D3): el presupuesto de origen se bloquea ANTES que los
  -- productos (orden delivery_notes -> quotes -> products; la conversión toma
  -- quotes -> branches -> products). Se actualiza al final.
  IF v_dn.source_quote_id IS NOT NULL THEN
    SELECT * INTO v_quote
    FROM   public.quotes
    WHERE  id = v_dn.source_quote_id AND account_id = v_dn.account_id
    FOR UPDATE;
  END IF;

  -- Lock de los productos ANTES de leer branch_stock (D16 paso 7).
  SELECT array_agg(DISTINCT i.product_id) INTO v_products
  FROM   public.delivery_note_items i WHERE i.delivery_note_id = v_dn.id;
  PERFORM public._delivery_note_lock_products(v_dn.account_id, v_products);

  -- Venta: repone lo retenido. Compra: resta lo aportado, con gate
  -- (P0409 delivery_note_stock_consumed si ya se consumió; el RAISE revierte
  -- todo, ningún par queda restado a medias).
  PERFORM public._delivery_note_reverse_held(v_dn.account_id, v_dn.id, gen_random_uuid(),
                                             public._delivery_note_held_pairs(v_dn.id),
                                             'delivery_note_reversal', 'delivery_note_cancel');

  PERFORM public.record_status_transition(v_dn.account_id, 'delivery_note_' || v_dn.direction, v_dn.id,
                                          'issued', 'canceled', v_uid, v_reason);
  UPDATE public.delivery_notes
  SET    status = 'canceled', updated_at = now(), updated_by = v_uid
  WHERE  id = v_dn.id;

  -- presupuesto-a-remito (D3): la anulación reabre el presupuesto. Vuelve a
  -- `sent` si alguna vez se envió, a `draft` si no. La versión no cambia (el
  -- contenido es el mismo). El rol ya lo exigió la anulación.
  IF v_quote.id IS NOT NULL AND v_quote.status = 'delivered' THEN
    v_reopen := CASE WHEN v_quote.sent_at IS NOT NULL THEN 'sent' ELSE 'draft' END;
    PERFORM public.record_status_transition(v_dn.account_id, 'quote', v_quote.id,
                                            'delivered', v_reopen, v_uid, v_reason);
    UPDATE public.quotes
    SET    status = v_reopen, updated_at = now(), updated_by = v_uid
    WHERE  id = v_quote.id;
  END IF;

  RETURN public._delivery_note_payload(v_dn.id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.rpc_update_quote(p_quote_id uuid, p_expected_revision integer, p_client_id uuid, p_branch_id uuid, p_valid_until date, p_notes text, p_items jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid        uuid;
  v_quote      public.quotes%ROWTYPE;
  v_branch     RECORD;
  v_notes      text;
  v_total      numeric;
  v_new_status text;
BEGIN
  v_uid := auth.uid();
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT * INTO v_quote
  FROM   public.quotes
  WHERE  id = p_quote_id AND account_id IN (SELECT public.current_account_ids())
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'quote_not_found: %', p_quote_id USING ERRCODE = 'P0404';
  END IF;

  PERFORM public._quote_assert_can_write(v_quote.account_id);

  IF p_expected_revision IS NULL THEN
    RAISE EXCEPTION 'quote_revision_required: falta la versión del presupuesto que se editó' USING ERRCODE = 'P0400';
  END IF;
  IF p_expected_revision <> v_quote.revision THEN
    RAISE EXCEPTION 'quote_changed: el presupuesto cambió mientras lo editabas (versión % -> %): revisalo',
      p_expected_revision, v_quote.revision USING ERRCODE = 'P0409';
  END IF;

  IF v_quote.status = 'accepted' THEN
    RAISE EXCEPTION 'quote_locked_converted: el presupuesto ya se convirtió en venta; los cambios se hacen sobre la venta'
      USING ERRCODE = 'P0423';
  END IF;

  -- presupuesto-a-remito (D1): con remito vigente los cambios van sobre el remito.
  IF v_quote.status = 'delivered' THEN
    RAISE EXCEPTION 'quote_locked_delivered: el presupuesto tiene un remito vigente; los cambios se hacen sobre el remito'
      USING ERRCODE = 'P0423';
  END IF;

  IF p_valid_until IS NULL THEN
    RAISE EXCEPTION 'quote_valid_until_required: la edición exige la fecha de validez' USING ERRCODE = 'P0400';
  END IF;
  IF p_valid_until < public.reporting_local_today() THEN
    RAISE EXCEPTION 'quote_valid_until_in_past: la validez no puede ser anterior a hoy (%)', p_valid_until
      USING ERRCODE = 'P0400';
  END IF;

  IF p_client_id IS NULL THEN
    RAISE EXCEPTION 'quote_client_required: el presupuesto necesita un cliente' USING ERRCODE = 'P0400';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.clients
    WHERE id = p_client_id AND account_id = v_quote.account_id AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'client_not_found: %', p_client_id USING ERRCODE = 'P0404';
  END IF;

  IF p_branch_id IS NOT NULL THEN
    SELECT id, status INTO v_branch
    FROM   public.branches
    WHERE  id = p_branch_id AND account_id = v_quote.account_id AND is_active = TRUE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'branch_not_found or not active for this account' USING ERRCODE = 'P0404';
    END IF;
    IF v_branch.status = 'closed' THEN
      RAISE EXCEPTION 'branch_closed: la sucursal está cerrada' USING ERRCODE = 'P0422';
    END IF;
  END IF;

  v_notes := NULLIF(btrim(COALESCE(p_notes, '')), '');
  IF v_notes IS NOT NULL AND char_length(v_notes) > 2000 THEN
    RAISE EXCEPTION 'quote_notes_too_long: las notas admiten hasta 2.000 caracteres' USING ERRCODE = 'P0400';
  END IF;

  v_total := public._quote_validate_items(v_quote.account_id, p_items);

  -- D5: editar un expired o rejected lo reabre a draft (historial con el editor
  -- como actor, en la misma transacción). draft y sent conservan su estado.
  v_new_status := v_quote.status;
  IF v_quote.status IN ('expired', 'rejected') THEN
    PERFORM public.record_status_transition(
      v_quote.account_id, 'quote', p_quote_id, v_quote.status, 'draft', v_uid, NULL);
    v_new_status := 'draft';
  END IF;

  -- Reemplazo atómico con snapshots RE-TOMADOS del maestro vigente (D5).
  DELETE FROM public.quote_items WHERE quote_id = p_quote_id;
  PERFORM public._quote_insert_items(v_quote.account_id, p_quote_id, p_items);

  UPDATE public.quotes
  SET    client_id   = p_client_id,
         branch_id   = p_branch_id,
         valid_until = p_valid_until,
         notes       = v_notes,
         total       = v_total,
         status      = v_new_status,
         updated_at  = now(),
         updated_by  = v_uid,
         revision    = revision + 1
  WHERE  id = p_quote_id;

  RETURN public._quote_payload(p_quote_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.rpc_delete_quote(p_quote_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid     uuid;
  v_quote   public.quotes%ROWTYPE;
  v_deleted integer;
BEGIN
  v_uid := auth.uid();
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- Bajo lock: un borrado que leyó draft y una conversión que commitea en el
  -- medio no pueden terminar borrando un presupuesto ya accepted.
  SELECT * INTO v_quote
  FROM   public.quotes
  WHERE  id = p_quote_id AND account_id IN (SELECT public.current_account_ids())
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'quote_not_found: %', p_quote_id USING ERRCODE = 'P0404';
  END IF;

  PERFORM public._quote_assert_can_write(v_quote.account_id);

  IF v_quote.status <> 'draft' OR v_quote.sent_at IS NOT NULL THEN
    RAISE EXCEPTION 'quote_not_deletable: sólo se elimina un borrador que nunca se envió (estado %)', v_quote.status
      USING ERRCODE = 'P0409';
  END IF;

  -- presupuesto-a-remito (D3): un borrador nunca enviado que tuvo un remito (aun
  -- anulado) queda como constancia; sin esto la FK respondería un 23503 crudo.
  IF EXISTS (SELECT 1 FROM public.delivery_notes dn WHERE dn.source_quote_id = p_quote_id) THEN
    RAISE EXCEPTION 'quote_not_deletable: el presupuesto tiene un remito asociado y queda como constancia'
      USING ERRCODE = 'P0409';
  END IF;

  -- quote_items se va por CASCADE; el historial de estados es append-only y queda.
  DELETE FROM public.quotes
  WHERE  id = p_quote_id AND status = 'draft' AND sent_at IS NULL;
  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  IF v_deleted <> 1 THEN
    RAISE EXCEPTION 'quote_not_deletable: el presupuesto cambió de estado' USING ERRCODE = 'P0409';
  END IF;
END;
$function$;


-- =============================================================================
-- 6. ACL (CREATE OR REPLACE las conserva; se re-afirman en el mismo archivo)
-- =============================================================================
REVOKE ALL ON FUNCTION public.rpc_convert_quote_to_delivery_note(text, uuid, integer, uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_convert_quote_to_delivery_note(text, uuid, integer, uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_create_sale_delivery_note(text, uuid, uuid, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_create_sale_delivery_note(text, uuid, uuid, text, text, jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_cancel_delivery_note(uuid, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_cancel_delivery_note(uuid, integer, text) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_update_quote(uuid, integer, uuid, uuid, date, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_update_quote(uuid, integer, uuid, uuid, date, text, jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_delete_quote(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_delete_quote(uuid) TO authenticated;
-- Internas: sólo las llaman las RPCs DEFINER.
REVOKE ALL ON FUNCTION public._delivery_note_issue_sale_core(uuid, uuid, uuid, uuid, text, text, jsonb, jsonb, uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._delivery_note_clean_header(text, text) FROM PUBLIC, anon, authenticated;

COMMENT ON FUNCTION public.rpc_convert_quote_to_delivery_note(text, uuid, integer, uuid, text, text) IS
  'presupuesto-a-remito (D6): emite el remito de venta de un presupuesto draft|sent (descuenta stock una vez), lo deja delivered y enlazado. Idempotente por clave.';
COMMENT ON FUNCTION public._delivery_note_issue_sale_core(uuid, uuid, uuid, uuid, text, text, jsonb, jsonb, uuid, uuid) IS
  'presupuesto-a-remito (D6): núcleo interno de emisión del remito de venta (inserta, numera por disparador y descuenta stock); sin EXECUTE para clientes.';


-- =============================================================================
-- 7. Introspección final
-- =============================================================================
DO $$
DECLARE
  v_bad text[] := ARRAY[]::text[];
  v_fn  text;
BEGIN
  FOREACH v_fn IN ARRAY ARRAY[
    'rpc_convert_quote_to_delivery_note', '_delivery_note_issue_sale_core', '_delivery_note_clean_header',
    'rpc_create_sale_delivery_note', 'rpc_cancel_delivery_note', 'rpc_update_quote', 'rpc_delete_quote'
  ] LOOP
    IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'public' AND p.proname = v_fn) <> 1 THEN
      v_bad := v_bad || (v_fn || ': se esperaba exactamente una definición');
    END IF;
  END LOOP;

  IF EXISTS (
    SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN ('rpc_convert_quote_to_delivery_note', '_delivery_note_issue_sale_core', '_delivery_note_clean_header',
                        'rpc_create_sale_delivery_note', 'rpc_cancel_delivery_note', 'rpc_update_quote', 'rpc_delete_quote')
      AND has_function_privilege('anon', p.oid, 'EXECUTE')
  ) OR has_function_privilege('authenticated', 'public._delivery_note_issue_sale_core(uuid,uuid,uuid,uuid,text,text,jsonb,jsonb,uuid,uuid)', 'EXECUTE')
    OR NOT has_function_privilege('authenticated', 'public.rpc_convert_quote_to_delivery_note(text,uuid,integer,uuid,text,text)', 'EXECUTE') THEN
    v_bad := v_bad || 'ACL inesperada'::text;
  END IF;

  IF (SELECT count(*) FROM public.document_status_transitions
      WHERE document_type = 'quote' AND (to_status = 'delivered' OR from_status = 'delivered')) <> 4 THEN
    v_bad := v_bad || 'catálogo: se esperaban 4 transiciones de delivered'::text;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'public' AND indexname = 'delivery_notes_source_quote_active_uidx') THEN
    v_bad := v_bad || 'falta el índice único del remito vigente'::text;
  END IF;

  IF array_length(v_bad, 1) > 0 THEN
    RAISE EXCEPTION 'presupuesto-a-remito (introspección) FALLÓ: %', array_to_string(v_bad, ' | ');
  END IF;
  RAISE NOTICE 'presupuesto-a-remito (introspección): OK';
END $$;
