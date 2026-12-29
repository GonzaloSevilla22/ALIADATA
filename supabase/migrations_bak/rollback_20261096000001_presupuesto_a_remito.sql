-- =============================================================================
-- ROLLBACK de 20261096000001_presupuesto_a_remito.sql
--
-- Se aplica por CLI, con aprobación del PO, después de revertir el backend y el
-- frontend. Qué hace:
--   1. ABORTA si existe algún presupuesto en `delivered` (no le cambia el estado).
--   2. Restaura los cuatro cuerpos previos (pg_get_functiondef vivo al 2026-12-29).
--   3. Elimina la RPC, el núcleo, el normalizador y las cuatro transiciones.
-- NO toca delivery_notes.source_quote_id ni su FK (conserva la trazabilidad), ni
-- quita `delivered` del CHECK de quotes.status (ningún camino puede producirlo).
-- =============================================================================

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.quotes WHERE status = 'delivered') THEN
    RAISE EXCEPTION 'rollback abortado: hay presupuestos en delivered; anulá sus remitos antes de revertir';
  END IF;
END $$;

-- ── rpc_create_sale_delivery_note (cuerpo previo) ──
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

  v_address := NULLIF(btrim(COALESCE(p_delivery_address, '')), '');
  IF v_address IS NOT NULL AND char_length(v_address) > 500 THEN
    RAISE EXCEPTION 'delivery_note_address_too_long: el domicilio admite hasta 500 caracteres' USING ERRCODE = 'P0400';
  END IF;
  v_notes := NULLIF(btrim(COALESCE(p_notes, '')), '');
  IF v_notes IS NOT NULL AND char_length(v_notes) > 2000 THEN
    RAISE EXCEPTION 'delivery_note_notes_too_long: las notas admiten hasta 2.000 caracteres' USING ERRCODE = 'P0400';
  END IF;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'delivery_note_items_required: el remito necesita al menos una línea' USING ERRCODE = 'P0400';
  END IF;

  -- Lock de los productos ANTES de validarlos (TOCTOU, D4 paso 5).
  SELECT array_agg(DISTINCT NULLIF(e->>'product_id', '')::uuid) INTO v_products
  FROM   jsonb_array_elements(p_items) AS e
  WHERE  jsonb_typeof(e) = 'object';
  PERFORM public._delivery_note_lock_products(v_account_id, v_products);

  v_valid := public._delivery_note_validate_items(v_account_id, p_branch_id, p_items, NULL);

  -- delivery_notes_assign_number_sale numera y
  -- delivery_notes_record_status_creation_sale registra NULL -> issued.
  INSERT INTO public.delivery_notes
    (id, account_id, direction, branch_id, client_id, status, issued_on,
     delivery_address, notes, total, created_by)
  VALUES
    (v_dn_id, v_account_id, 'sale', p_branch_id, p_client_id, 'issued', public.reporting_local_today(),
     v_address, v_notes, (v_valid->>'total')::numeric, v_uid);

  PERFORM public._delivery_note_insert_items(v_account_id, v_dn_id, v_valid->'lines', NULL);

  PERFORM public._delivery_note_apply_stock(v_account_id, v_dn_id, gen_random_uuid(),
                                            public._delivery_note_held_pairs(v_dn_id));

  RETURN public._delivery_note_payload(v_dn_id) || jsonb_build_object('replayed', false);
END;
$function$;

-- ── rpc_cancel_delivery_note (cuerpo previo) ──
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

  RETURN public._delivery_note_payload(v_dn.id);
END;
$function$;

-- ── rpc_update_quote (cuerpo previo) ──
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

-- ── rpc_delete_quote (cuerpo previo) ──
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

  -- quote_items se va por CASCADE; el historial de estados es append-only y queda.
  DELETE FROM public.quotes
  WHERE  id = p_quote_id AND status = 'draft' AND sent_at IS NULL;
  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  IF v_deleted <> 1 THEN
    RAISE EXCEPTION 'quote_not_deletable: el presupuesto cambió de estado' USING ERRCODE = 'P0409';
  END IF;
END;
$function$;

DROP FUNCTION IF EXISTS public.rpc_convert_quote_to_delivery_note(text, uuid, integer, uuid, text, text);
DROP FUNCTION IF EXISTS public._delivery_note_issue_sale_core(uuid, uuid, uuid, uuid, text, text, jsonb, jsonb, uuid, uuid);
DROP FUNCTION IF EXISTS public._delivery_note_clean_header(text, text);

DELETE FROM public.document_status_transitions
WHERE document_type = 'quote' AND (to_status = 'delivered' OR from_status = 'delivered');

REVOKE ALL ON FUNCTION public.rpc_create_sale_delivery_note(text, uuid, uuid, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_create_sale_delivery_note(text, uuid, uuid, text, text, jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_cancel_delivery_note(uuid, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_cancel_delivery_note(uuid, integer, text) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_update_quote(uuid, integer, uuid, uuid, date, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_update_quote(uuid, integer, uuid, uuid, date, text, jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.rpc_delete_quote(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_delete_quote(uuid) TO authenticated;
