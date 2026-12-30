-- =============================================================================
-- factura-a-b-responsable-inscripto, PR A1 — governance CRÍTICO
--
-- CAUSA: la plataforma sólo emite Factura C; el emisor Responsable Inscripto (RI)
-- recibe P0401 ri_not_supported al facturar una venta. Además
-- rpc_emit_pending_cae (EXECUTE para authenticated) acepta el tipo, el neto y el
-- IVA que le pase quien la llama: un RI podía emitir una A o B real salteando la
-- app.
--
-- QUÉ HACE: columnas de IVA, domicilio fiscal, modalidad de Factura A, desglose y
-- observaciones de ARCA; alícuota por línea, plan único (vista previa = emisión);
-- guard en rpc_emit_pending_cae; observaciones en rpc_fiscal_document_authorize.
-- El RI emite SÓLO con ambiente = 'homologacion': producción queda CERRADA
-- (design D14) y la abre una migración posterior (PR C).
--
-- CONVIVENCIA: el backend desplegado sigue llamando con las aridades viejas
-- (los parámetros nuevos tienen DEFAULT NULL y claim_pending sólo suma una
-- columna al final). La Factura C no cambia.
--
-- MEDICIONES (producción, 2026-12-30): 74 factura_c autorizadas y 1 rechazada;
-- ninguna A ni B; 3 perfiles fiscales, todos en produccion (1 RI sin
-- comprobantes); 0 órdenes cuyo total difiera de sus líneas; iva_rate_snapshot
-- NULL en todas las líneas.
--
-- CUERPOS DE PARTIDA (pg_get_functiondef VIVO, md5 sin CR):
--   rpc_emit_sale_invoice              1c18392b98e93567bef959aaaef81759
--   rpc_emit_pending_cae               c5bc5a1579973f11499ccc6824d014e5
--   rpc_fiscal_document_claim_pending  b5d0265fdeba5805afcec92f62a33c9a
--   rpc_fiscal_document_authorize      643636397071edd6b5e548c14c339aae
-- El preflight de abajo compara md5(prosrc) y aborta si alguno cambió.
--
-- ROLLBACK: supabase/migrations_bak/rollback_20261098000001_factura_ab_responsable_inscripto.sql
-- (restaura funciones y vista; las columnas, aditivas, quedan).
-- =============================================================================

-- ── 0. Preflight ─────────────────────────────────────────────────────────────
DO $preflight$
DECLARE
  r record;
  v_md5 text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('public.rpc_emit_sale_invoice(uuid, uuid)', 'e16253203e6d51f21b9f30fdfb4f7568'),
    ('public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer)', 'ee6a392d268a04d19b970d3eb3cf5303'),
    ('public.rpc_fiscal_document_claim_pending(uuid, integer)', '897d8fd85f177aff686d46649c69fb9c'),
    ('public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date)', 'd440288027b6528612629321e4914a94')
  ) AS t(sig, md5)
  LOOP
    -- En una reaplicación la firma vieja ya no existe (y claim_pending, que no
    -- cambia de argumentos, ya devuelve iva_breakdown): no hay nada que comparar.
    IF to_regprocedure(r.sig) IS NULL THEN CONTINUE; END IF;
    IF r.sig LIKE '%claim_pending%'
       AND position('iva_breakdown' in pg_get_function_result(to_regprocedure(r.sig))) > 0 THEN CONTINUE; END IF;
    SELECT md5(replace(prosrc, chr(13), '')) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure(r.sig);
    IF v_md5 IS DISTINCT FROM r.md5 THEN
      RAISE EXCEPTION 'factura-ab-responsable-inscripto PREFLIGHT: el cuerpo vivo de % cambió (md5 %, se esperaba %). Partir del cuerpo nuevo antes de aplicar.', r.sig, v_md5, r.md5;
    END IF;
  END LOOP;
END $preflight$;

-- ── 1. Columnas y CHECK ──────────────────────────────────────────────────────
ALTER TABLE public.products         ADD COLUMN IF NOT EXISTS iva_rate numeric(5,2);
ALTER TABLE public.clients          ADD COLUMN IF NOT EXISTS fiscal_address text;
ALTER TABLE public.fiscal_profiles  ADD COLUMN IF NOT EXISTS iva_rate_default numeric(5,2) NOT NULL DEFAULT 21;
ALTER TABLE public.fiscal_profiles  ADD COLUMN IF NOT EXISTS factura_a_modalidad text;
ALTER TABLE public.fiscal_profiles  ADD COLUMN IF NOT EXISTS factura_a_confirmada_at timestamptz;
ALTER TABLE public.fiscal_documents ADD COLUMN IF NOT EXISTS iva_breakdown jsonb;
ALTER TABLE public.fiscal_documents ADD COLUMN IF NOT EXISTS receptor_address text;
ALTER TABLE public.fiscal_documents ADD COLUMN IF NOT EXISTS arca_observaciones jsonb;
ALTER TABLE public.fiscal_documents ADD COLUMN IF NOT EXISTS arca_observado_at timestamptz;

DO $checks$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('products',        'products_iva_rate_check',               'iva_rate IN (2.5, 5, 10.5, 21, 27)'),
    ('clients',         'clients_fiscal_address_len_check',      'char_length(fiscal_address) <= 200'),
    ('fiscal_profiles', 'fiscal_profiles_iva_rate_default_check', 'iva_rate_default IN (2.5, 5, 10.5, 21, 27)'),
    ('fiscal_profiles', 'fiscal_profiles_factura_a_modalidad_check',
       'factura_a_modalidad IN (''sin_leyenda'', ''pago_cbu_informada'', ''sujeta_a_retencion'')')
  ) AS t(tbl, con, expr)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                   WHERE conname = r.con AND conrelid = ('public.' || r.tbl)::regclass) THEN
      EXECUTE format('ALTER TABLE public.%I ADD CONSTRAINT %I CHECK (%s)', r.tbl, r.con, r.expr);
    END IF;
  END LOOP;
END $checks$;

COMMENT ON COLUMN public.products.iva_rate IS
  'Alícuota de IVA del producto. NULL = usa la del padre (variante) o la de la cuenta (fiscal_profiles.iva_rate_default); nunca significa exento ni 0 %.';
COMMENT ON COLUMN public.clients.fiscal_address IS
  'Domicilio fiscal del cliente (distinto de las direcciones de entrega). Lo exige la Factura A.';
COMMENT ON COLUMN public.fiscal_profiles.factura_a_modalidad IS
  'Qué Factura A habilitó ARCA (RG 5762/2025). NULL = no declarado; sólo se emite sin_leyenda.';
COMMENT ON COLUMN public.fiscal_profiles.factura_a_confirmada_at IS
  'Última confirmación de la modalidad por el usuario (la pone el servidor). Levanta el bloqueo por la observación 10234.';
COMMENT ON COLUMN public.fiscal_documents.iva_breakdown IS
  'Desglose de IVA congelado al emitir una A o B: {alicuotas:[{id,rate,base,amount}], lineas:[{item_id,rate,net,iva}]}. NULL en Factura C.';
COMMENT ON COLUMN public.fiscal_documents.arca_observaciones IS
  'Observaciones de ARCA sobre un comprobante con CAE: [{"code": 10234, "message": "..."}]. La escribe sólo rpc_fiscal_document_authorize.';

CREATE INDEX IF NOT EXISTS fiscal_documents_observed_idx
  ON public.fiscal_documents (fiscal_profile_id) WHERE arca_observaciones IS NOT NULL;

-- ── 2. Vista de productos: iva_rate como ÚLTIMA columna ──────────────────────
CREATE OR REPLACE VIEW public.v_products_with_stock
WITH (security_invoker = true) AS
 SELECT p.id,
    p.user_id,
    p.name,
    p.price,
    p.cost,
    p.created_at,
    pc.name AS category,
    COALESCE(( SELECT max(bs.min_stock) AS max
           FROM public.branch_stock bs
          WHERE (bs.product_id = p.id)), (0)::numeric) AS min_stock,
    p.parent_id,
    p.barcode,
    p.is_variant,
    p.company_id,
    p.sku,
    p.account_id,
    p.deleted_at,
    p.stock_control_type,
    COALESCE(( SELECT sum(bs.quantity) AS sum
           FROM public.branch_stock bs
          WHERE (bs.product_id = p.id)), (0)::numeric) AS stock,
    p.category_id,
    COALESCE(p.base_unit_id, pp.base_unit_id) AS base_unit_id,
    p.scale_plu,
    p.iva_rate
   FROM ((public.products p
     LEFT JOIN public.product_categories pc ON ((pc.id = p.category_id)))
     LEFT JOIN public.products pp ON ((pp.id = p.parent_id)));

COMMENT ON VIEW public.v_products_with_stock IS
  'C-21: vista de compatibilidad con stock = Σ branch_stock. productos-categorias-sku: + category_id (última columna) — la fuente de verdad de la categoría. ventas-unidades-conversion: min_stock numeric(15,4) (unidad base del producto). balanza-etiquetas-pos: + scale_plu (última columna). factura-a-b-responsable-inscripto: + iva_rate propia del producto (última columna).';

-- ── 3. Helpers internos ──────────────────────────────────────────────────────

-- Alícuota de una línea (design D3): producto → padre de la variante → p_default.
-- Con p_default NULL dice si el producto tiene alícuota propia o heredada.
CREATE OR REPLACE FUNCTION public._fiscal_line_iva_rate(p_account_id uuid, p_product_id uuid, p_default numeric)
RETURNS numeric
LANGUAGE sql STABLE
SET search_path TO 'public'
AS $fn$
  SELECT COALESCE(
    (SELECT COALESCE(p.iva_rate, pp.iva_rate)
     FROM public.products p
     LEFT JOIN public.products pp ON pp.id = p.parent_id AND pp.account_id = p.account_id
     WHERE p.id = p_product_id AND p.account_id = p_account_id),
    p_default);
$fn$;

-- Por qué no puede salir una Factura A (design D9 y D16). NULL = puede.
-- Una sola definición para el plan y para rpc_emit_pending_cae.
CREATE OR REPLACE FUNCTION public._fiscal_invoice_a_block(p_fiscal_profile_id uuid)
RETURNS text
LANGUAGE plpgsql STABLE
SET search_path TO 'public'
AS $fn$
DECLARE
  v_profile record;
BEGIN
  SELECT factura_a_modalidad, factura_a_confirmada_at, ambiente INTO v_profile
  FROM   public.fiscal_profiles WHERE id = p_fiscal_profile_id;

  IF v_profile.factura_a_modalidad IS NULL THEN
    RETURN 'invoice_a_mode_missing';
  END IF;
  IF v_profile.factura_a_modalidad <> 'sin_leyenda' THEN
    RETURN 'invoice_a_mode_unsupported';
  END IF;

  -- 10234 sobre una A con CAE (autorizada, o congelada por colisión de número:
  -- ARCA la autorizó igual), del ambiente actual y posterior a la confirmación.
  IF EXISTS (
    SELECT 1 FROM public.fiscal_documents fd
    WHERE  fd.fiscal_profile_id = p_fiscal_profile_id
      AND  fd.arca_observaciones IS NOT NULL
      AND  fd.comprobante_type = 'factura_a'
      AND  fd.cae IS NOT NULL
      AND  COALESCE(fd.emisor_snapshot->>'ambiente', v_profile.ambiente) = v_profile.ambiente
      AND  fd.arca_observado_at > COALESCE(v_profile.factura_a_confirmada_at, '-infinity'::timestamptz)
      AND  EXISTS (SELECT 1 FROM jsonb_array_elements(fd.arca_observaciones) o WHERE o->>'code' = '10234')
  ) THEN
    RETURN 'invoice_a_habilitation_pending';
  END IF;

  RETURN NULL;
END;
$fn$;

-- Valida el desglose de una A o B (design D7). Devuelve el motivo, o NULL.
CREATE OR REPLACE FUNCTION public._fiscal_iva_breakdown_error(
  p_breakdown jsonb, p_total numeric, p_neto numeric, p_iva_amount numeric, p_iva_alicuota_id integer)
RETURNS text
LANGUAGE plpgsql IMMUTABLE
SET search_path TO 'public'
AS $fn$
DECLARE
  c_money constant text := '^-?[0-9]{1,13}(\.[0-9]{1,2})?$';
  e           jsonb;
  v_id        integer;
  v_rate      numeric;
  v_base      numeric;
  v_amount    numeric;
  v_ids       integer[] := '{}';
  v_rates     numeric[] := '{}';
  v_sum_base  numeric := 0;
  v_sum_iva   numeric := 0;
  v_line_net  numeric;
  v_line_iva  numeric;
BEGIN
  IF p_breakdown IS NULL
     OR jsonb_typeof(p_breakdown) <> 'object'
     OR jsonb_typeof(p_breakdown->'alicuotas') IS DISTINCT FROM 'array'
     OR jsonb_typeof(p_breakdown->'lineas') IS DISTINCT FROM 'array' THEN
    RETURN 'falta el desglose con alicuotas y lineas';
  END IF;
  IF jsonb_array_length(p_breakdown->'alicuotas') = 0 THEN
    RETURN 'no informa ninguna alícuota';
  END IF;

  FOR e IN SELECT value FROM jsonb_array_elements(p_breakdown->'lineas') LOOP
    IF COALESCE(e->>'rate', '') !~ c_money OR COALESCE(e->>'net', '') !~ c_money
       OR COALESCE(e->>'iva', '') !~ c_money THEN
      RETURN 'una línea tiene importes ilegibles';
    END IF;
    IF (e->>'net')::numeric < 0 OR (e->>'iva')::numeric < 0 THEN
      RETURN 'una línea tiene neto o IVA negativo';
    END IF;
  END LOOP;

  FOR e IN SELECT value FROM jsonb_array_elements(p_breakdown->'alicuotas') LOOP
    IF COALESCE(e->>'id', '') !~ '^[0-9]{1,2}$' OR COALESCE(e->>'rate', '') !~ c_money
       OR COALESCE(e->>'base', '') !~ c_money OR COALESCE(e->>'amount', '') !~ c_money THEN
      RETURN 'una alícuota tiene datos ilegibles';
    END IF;
    v_id := (e->>'id')::integer;
    v_rate := (e->>'rate')::numeric;
    v_base := (e->>'base')::numeric;
    v_amount := (e->>'amount')::numeric;
    IF NOT ((v_id, v_rate) IN ((9, 2.5), (8, 5), (4, 10.5), (5, 21), (6, 27))) THEN
      RETURN format('alícuota desconocida (id %s, %s %%)', v_id, v_rate);
    END IF;
    IF v_id = ANY (v_ids) THEN
      RETURN format('la alícuota %s está repetida', v_id);
    END IF;
    IF v_base <= 0 OR v_amount <= 0 THEN
      RETURN 'base e importe tienen que ser positivos';
    END IF;
    -- Tolerancia de ARCA (10051): 0,01.
    IF abs(v_amount - v_base * v_rate / 100) > 0.01 THEN
      RETURN format('el importe %s no corresponde a %s %% de %s', v_amount, v_rate, v_base);
    END IF;

    SELECT COALESCE(sum((l->>'net')::numeric), 0), COALESCE(sum((l->>'iva')::numeric), 0)
    INTO   v_line_net, v_line_iva
    FROM   jsonb_array_elements(p_breakdown->'lineas') l
    WHERE  (l->>'rate')::numeric = v_rate;
    IF v_line_net <> v_base OR v_line_iva <> v_amount THEN
      RETURN format('las líneas al %s %% no suman su alícuota', v_rate);
    END IF;

    v_ids := v_ids || v_id;
    v_rates := v_rates || v_rate;
    v_sum_base := v_sum_base + v_base;
    v_sum_iva := v_sum_iva + v_amount;
  END LOOP;

  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_breakdown->'lineas') l
             WHERE NOT ((l->>'rate')::numeric = ANY (v_rates))
               AND ((l->>'net')::numeric <> 0 OR (l->>'iva')::numeric <> 0)) THEN
    RETURN 'hay líneas con una alícuota que no se informa';
  END IF;
  IF p_neto IS DISTINCT FROM v_sum_base THEN
    RETURN 'las bases no suman el neto';
  END IF;
  IF p_iva_amount IS DISTINCT FROM v_sum_iva THEN
    RETURN 'los importes no suman el IVA';
  END IF;
  IF p_total IS NULL OR p_total IS DISTINCT FROM p_neto + p_iva_amount THEN
    RETURN 'neto más IVA no da el total';
  END IF;
  IF p_iva_alicuota_id IS DISTINCT FROM (CASE WHEN cardinality(v_ids) = 1 THEN v_ids[1] END) THEN
    RETURN 'iva_alicuota_id sólo se informa, y tiene que ser esa, cuando hay una única alícuota';
  END IF;
  RETURN NULL;
END;
$fn$;

-- Plan único de facturación de un emisor RI (design D2, D3, D5, D8): lo usan la
-- vista previa y la emisión. El dígito verificador del CUIT y el umbral de
-- identificación los controla el servicio.
CREATE OR REPLACE FUNCTION public._fiscal_sale_invoice_plan(p_sales_order_id uuid, p_account_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path TO 'public'
AS $fn$
DECLARE
  v_profile       record;
  v_order         record;
  v_client        record;
  v_doc           text := '';
  v_doc_valid     boolean := true;
  v_cond          text;
  v_type          text;
  v_doc_tipo      integer := 99;
  v_doc_nro       text := '0';
  v_legal         text;
  v_address       text;
  v_block         text;
  v_blockers      jsonb := '[]'::jsonb;
  v_warnings      jsonb := '[]'::jsonb;
  v_lines_total   numeric;
  v_default_lines integer;
  v_alicuotas     jsonb;
  v_lineas        jsonb;
  v_neto          numeric(15,2);
  v_iva           numeric(15,2);
  v_negative      boolean;
  v_zero_iva      boolean;
BEGIN
  SELECT id, cuit, iva_condition, ambiente, iva_rate_default INTO v_profile
  FROM   public.fiscal_profiles WHERE account_id = p_account_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'fiscal_profile_not_found: la cuenta no tiene perfil fiscal configurado'
      USING ERRCODE = 'P0404';
  END IF;
  IF v_profile.iva_condition <> 'responsable_inscripto' THEN
    RAISE EXCEPTION 'invoice_preview_not_applicable: la vista previa es sólo para emisores Responsables Inscriptos'
      USING ERRCODE = 'P0422';
  END IF;
  -- design D14: producción cerrada hasta la migración de apertura (PR C).
  IF v_profile.ambiente IS DISTINCT FROM 'homologacion' THEN
    RAISE EXCEPTION 'ri_production_not_enabled: la Factura A y B estará disponible pronto.'
      USING ERRCODE = 'P0401';
  END IF;

  SELECT id, total, client_id INTO v_order
  FROM   public.sales_orders WHERE id = p_sales_order_id AND account_id = p_account_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'sales_order_not_found: orden de venta no encontrada o no pertenece a la cuenta'
      USING ERRCODE = 'P0404';
  END IF;

  -- ── Receptor ───────────────────────────────────────────────────────────────
  IF v_order.client_id IS NOT NULL THEN
    SELECT name, legal_name, iva_condition, tax_id, fiscal_address INTO v_client
    FROM   public.clients WHERE id = v_order.client_id AND account_id = p_account_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'client_not_found: el cliente no existe o no pertenece a la cuenta'
        USING ERRCODE = 'P0404';
    END IF;
    v_cond := v_client.iva_condition;
    v_doc := regexp_replace(COALESCE(v_client.tax_id, ''), '[[:space:].-]', '', 'g');
  END IF;

  IF v_doc <> '' AND (v_doc !~ '^[0-9]+$' OR length(v_doc) NOT IN (7, 8, 11)) THEN
    v_doc_valid := false;
    v_blockers := v_blockers || jsonb_build_object('code', 'client_document_invalid',
      'message', 'Revisá el CUIT o DNI del cliente.');
  ELSIF length(v_doc) = 11 THEN
    v_doc_tipo := 80;
    v_doc_nro := v_doc;
    IF v_doc = regexp_replace(v_profile.cuit, '[^0-9]', '', 'g') THEN
      v_blockers := v_blockers || jsonb_build_object('code', 'client_is_issuer',
        'message', 'El cliente tiene tu mismo CUIT.');
    END IF;
  ELSIF length(v_doc) IN (7, 8) THEN
    v_doc_tipo := 96;
    v_doc_nro := v_doc;
  END IF;

  IF v_doc_valid AND v_cond IS NULL AND length(v_doc) = 11 THEN
    -- De la condición depende la letra: no se adivina.
    v_blockers := v_blockers || jsonb_build_object('code', 'client_condition_missing',
      'message', 'Indicá la condición frente al IVA de este cliente: de eso depende si va Factura A o B.');
  ELSE
    v_type := CASE WHEN v_cond IN ('responsable_inscripto', 'monotributista') THEN 'factura_a' ELSE 'factura_b' END;
  END IF;

  IF v_doc_valid AND v_cond IN ('responsable_inscripto', 'monotributista', 'exento') AND length(v_doc) <> 11 THEN
    v_blockers := v_blockers || jsonb_build_object('code', 'client_cuit_missing',
      'message', 'Falta el CUIT del cliente.');
  END IF;

  IF v_order.client_id IS NOT NULL THEN
    IF v_type = 'factura_a' OR v_doc_tipo IN (80, 96) THEN
      v_legal := COALESCE(NULLIF(btrim(v_client.legal_name), ''), NULLIF(btrim(v_client.name), ''));
      v_address := NULLIF(btrim(v_client.fiscal_address), '');
    END IF;
  END IF;

  IF v_type = 'factura_a' THEN
    IF v_legal IS NULL THEN
      v_blockers := v_blockers || jsonb_build_object('code', 'client_legal_name_missing',
        'message', 'Falta la razón social del cliente.');
    ELSIF NULLIF(btrim(v_client.legal_name), '') IS NULL THEN
      v_warnings := v_warnings || jsonb_build_object('code', 'legal_name_missing_uses_name',
        'message', 'El cliente no tiene razón social cargada: se usa su nombre.');
    END IF;
    IF v_address IS NULL THEN
      v_blockers := v_blockers || jsonb_build_object('code', 'client_address_missing',
        'message', 'Falta el domicilio fiscal del cliente.');
    END IF;
    v_block := public._fiscal_invoice_a_block(v_profile.id);
    IF v_block IS NOT NULL THEN
      v_blockers := v_blockers || jsonb_build_object('code', v_block, 'message', CASE v_block
        WHEN 'invoice_a_mode_missing' THEN 'Indicá en la configuración fiscal qué Factura A te habilitó ARCA.'
        WHEN 'invoice_a_mode_unsupported' THEN 'La app todavía emite sólo la Factura A sin leyenda.'
        ELSE 'ARCA indicó que tu habilitación para emitir Factura A está pendiente. Resolvé el trámite y volvé a confirmar la modalidad en la configuración fiscal.' END);
    END IF;
  ELSIF v_type = 'factura_b' AND v_doc = '' AND v_cond IS NULL THEN
    v_warnings := v_warnings || jsonb_build_object('code', 'consumer_final_without_data',
      'message', 'Va a salir Factura B a consumidor final. Si tu cliente es Responsable Inscripto o monotributista, cargá sus datos antes.');
  END IF;

  -- ── Importes: precios finales, neto por diferencia (design D4 y D5) ────────
  WITH lines AS (
    SELECT i.id, i.subtotal,
           public._fiscal_line_iva_rate(p_account_id, i.product_id, NULL) AS own_rate
    FROM   public.sales_order_items i
    WHERE  i.sales_order_id = p_sales_order_id AND i.account_id = p_account_id
  ), rated AS (
    SELECT id, subtotal, COALESCE(own_rate, v_profile.iva_rate_default) AS rate, own_rate IS NULL AS used_default
    FROM   lines
  ), groups AS (
    SELECT rate, sum(subtotal) AS total, round(sum(subtotal) * rate / (100 + rate), 2) AS iva
    FROM   rated GROUP BY rate
  ), per_line AS (
    -- Reparto entre líneas por RESTO MAYOR: cada línea parte del piso en
    -- centavos de su IVA exacto, y los centavos que faltan para llegar al IVA
    -- del grupo van a las de mayor resto (desempate por id). Así ninguna queda
    -- negativa ni por encima de su subtotal y todas quedan a menos de un centavo
    -- de su valor exacto. El IVA y el neto por alícuota salen del total del grupo.
    SELECT e.id, e.subtotal, e.rate,
           floor(e.exact * 100) / 100 AS floor_iva,
           row_number() OVER (PARTITION BY e.rate
                              ORDER BY e.exact * 100 - floor(e.exact * 100) DESC, e.id) AS remainder_rank
    FROM   (SELECT r.id, r.subtotal, r.rate, r.subtotal * r.rate / (100 + r.rate) AS exact FROM rated r) e
  ), adjusted AS (
    SELECT p.id, p.subtotal, p.rate,
           p.floor_iva
           + CASE WHEN p.remainder_rank <= (g.iva - sum(p.floor_iva) OVER (PARTITION BY p.rate)) * 100
                  THEN 0.01 ELSE 0 END AS iva
    FROM   per_line p JOIN groups g ON g.rate = p.rate
  )
  SELECT
    (SELECT COALESCE(sum(total), 0) FROM groups),
    (SELECT count(*) FROM rated WHERE used_default),
    (SELECT COALESCE(jsonb_agg(jsonb_build_object(
              'id', CASE g.rate WHEN 2.5 THEN 9 WHEN 5 THEN 8 WHEN 10.5 THEN 4 WHEN 21 THEN 5 WHEN 27 THEN 6 END,
              'rate', trim_scale(g.rate)::text,
              'base', (g.total - g.iva)::numeric(15,2)::text,
              'amount', g.iva::numeric(15,2)::text) ORDER BY g.rate DESC), '[]'::jsonb)
       FROM groups g WHERE g.total <> 0),
    (SELECT COALESCE(jsonb_agg(jsonb_build_object(
              'item_id', a.id,
              'rate', trim_scale(a.rate)::text,
              'net', (a.subtotal - a.iva)::numeric(15,2)::text,
              'iva', a.iva::numeric(15,2)::text) ORDER BY a.id), '[]'::jsonb)
       FROM adjusted a),
    (SELECT COALESCE(sum(total - iva), 0) FROM groups),
    (SELECT COALESCE(sum(iva), 0) FROM groups),
    (SELECT COALESCE(bool_or(total < 0), false) FROM groups),
    (SELECT COALESCE(bool_or(total > 0 AND iva = 0), false) FROM groups)
  INTO v_lines_total, v_default_lines, v_alicuotas, v_lineas, v_neto, v_iva, v_negative, v_zero_iva;

  IF round(v_lines_total, 2) IS DISTINCT FROM round(v_order.total, 2) THEN
    v_blockers := v_blockers || jsonb_build_object('code', 'lines_total_mismatch',
      'message', 'El total de la venta no coincide con la suma de sus líneas.');
  END IF;
  IF v_order.total <= 0 THEN
    v_blockers := v_blockers || jsonb_build_object('code', 'total_not_positive',
      'message', 'No se puede facturar una venta sin importe positivo.');
  END IF;
  IF v_negative THEN
    v_blockers := v_blockers || jsonb_build_object('code', 'iva_group_negative',
      'message', 'Las líneas de una alícuota suman un importe negativo.');
  END IF;
  IF v_zero_iva THEN
    v_blockers := v_blockers || jsonb_build_object('code', 'iva_rounds_to_zero',
      'message', 'El importe es tan chico que el IVA de una alícuota redondea a cero.');
  END IF;
  IF v_default_lines > 0 THEN
    v_warnings := v_warnings || jsonb_build_object('code', 'default_iva_rate_used',
      'message', format('%s línea(s) usan la alícuota por defecto de la cuenta (%s %%).',
                        v_default_lines, trim_scale(v_profile.iva_rate_default)));
  END IF;

  RETURN jsonb_build_object(
    'comprobante_type', v_type,
    'letter', CASE v_type WHEN 'factura_a' THEN 'A' WHEN 'factura_b' THEN 'B' END,
    'total', v_order.total,
    'neto', v_neto,
    'iva_amount', v_iva,
    'iva_alicuota_id', CASE WHEN jsonb_array_length(v_alicuotas) = 1 THEN (v_alicuotas->0->>'id')::integer END,
    'iva_breakdown', jsonb_build_object('alicuotas', v_alicuotas, 'lineas', v_lineas),
    'receptor', jsonb_build_object(
      'client_id', v_order.client_id,
      'legal_name', v_legal,
      'iva_condition', v_cond,
      'doc_tipo', v_doc_tipo,
      'doc_nro', v_doc_nro,
      'address', v_address),
    'blockers', v_blockers,
    'warnings', v_warnings);
END;
$fn$;

REVOKE ALL ON FUNCTION public._fiscal_line_iva_rate(uuid, uuid, numeric) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._fiscal_invoice_a_block(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._fiscal_iva_breakdown_error(jsonb, numeric, numeric, numeric, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._fiscal_sale_invoice_plan(uuid, uuid) FROM PUBLIC, anon, authenticated;

COMMENT ON FUNCTION public._fiscal_line_iva_rate(uuid, uuid, numeric) IS
  'Interna. Alícuota de una línea: producto → padre de la variante → p_default. factura-a-b-responsable-inscripto (D3).';
COMMENT ON FUNCTION public._fiscal_invoice_a_block(uuid) IS
  'Interna. Motivo por el que un perfil no puede emitir Factura A (modalidad u observación 10234), o NULL. factura-a-b-responsable-inscripto (D9, D16).';
COMMENT ON FUNCTION public._fiscal_iva_breakdown_error(jsonb, numeric, numeric, numeric, integer) IS
  'Interna. Motivo por el que un desglose de IVA no es válido, o NULL. factura-a-b-responsable-inscripto (D7).';
COMMENT ON FUNCTION public._fiscal_sale_invoice_plan(uuid, uuid) IS
  'Interna. Plan único de facturación de un emisor RI: tipo, receptor, desglose, bloqueos y avisos. Lo usan rpc_preview_sale_invoice y rpc_emit_sale_invoice. factura-a-b-responsable-inscripto (D2).';

-- ── 4. rpc_emit_pending_cae: guard en el punto de paso (D7, D14) ─────────────
DROP FUNCTION IF EXISTS public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer);
DROP FUNCTION IF EXISTS public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text);

CREATE FUNCTION public.rpc_emit_pending_cae(p_comprobante_type text, p_total numeric, p_client_id uuid DEFAULT NULL::uuid, p_point_of_sale_id uuid DEFAULT NULL::uuid, p_receptor_doc_tipo integer DEFAULT NULL::integer, p_receptor_doc_nro text DEFAULT NULL::text, p_neto numeric DEFAULT NULL::numeric, p_iva_amount numeric DEFAULT NULL::numeric, p_iva_alicuota_id integer DEFAULT NULL::integer, p_iva_breakdown jsonb DEFAULT NULL::jsonb, p_receptor_address text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid                    uuid;
  v_account_id             uuid;
  v_profile                RECORD;
  v_pv                     RECORD;
  v_effective_pv_id        uuid;
  v_active_pv_count        integer;
  v_doc_number             bigint;
  v_doc_id                 uuid;
  -- fiscal-emit-cae-consumidor-final (#579): escalares en vez de
  -- `v_client RECORD`. Un escalar declarado sin asignar es NULL al leerlo;
  -- un RECORD sin asignar levanta 55000 al leer cualquiera de sus campos —
  -- y el caso "sin cliente" (consumidor final) nunca lo asigna a propósito.
  v_client_legal_name      text;
  v_client_iva_condition   text;
  -- factura-a-b-responsable-inscripto
  v_client_name            text;
  v_is_ri                  boolean;
  v_error                  text;
BEGIN
  v_uid := (SELECT auth.uid());
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT cai INTO v_account_id FROM current_account_ids() AS cai LIMIT 1;
  IF v_account_id IS NULL THEN
    RAISE EXCEPTION 'Usuario sin cuenta activa' USING ERRCODE = 'P0403';
  END IF;

  -- Guard: solo owner/admin puede emitir
  IF NOT public.is_account_writer(v_account_id) THEN
    RAISE EXCEPTION 'unauthorized: only owner or admin can emit fiscal documents'
      USING ERRCODE = 'P0401';
  END IF;

  -- Obtener perfil fiscal de la cuenta
  SELECT id, iva_condition, ambiente INTO v_profile
  FROM   public.fiscal_profiles
  WHERE  account_id = v_account_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'fiscal_profile_not_found: la cuenta no tiene perfil fiscal configurado'
      USING ERRCODE = 'P0404';
  END IF;

  -- factura-a-b-responsable-inscripto (D7, D14): este es el punto por el que
  -- pasan todos los caminos, así que valida por sí mismo y ANTES de reservar
  -- número. Producción cerrada para el RI hasta la migración de apertura.
  v_is_ri := v_profile.iva_condition = 'responsable_inscripto';

  IF v_is_ri AND v_profile.ambiente IS DISTINCT FROM 'homologacion' THEN
    RAISE EXCEPTION 'ri_production_not_enabled: la Factura A y B estará disponible pronto.'
      USING ERRCODE = 'P0401';
  END IF;

  IF p_comprobante_type IS NULL OR p_comprobante_type NOT IN ('factura_a', 'factura_b', 'factura_c') THEN
    RAISE EXCEPTION 'invalid_comprobante_type: tipo de comprobante no soportado (%)', p_comprobante_type
      USING ERRCODE = 'P0422';
  END IF;

  IF v_is_ri IS DISTINCT FROM (p_comprobante_type IN ('factura_a', 'factura_b')) THEN
    RAISE EXCEPTION 'invalid_comprobante_for_issuer: un emisor % no emite %', v_profile.iva_condition, p_comprobante_type
      USING ERRCODE = 'P0422';
  END IF;

  -- v3-snapshot-pattern (D4): FiscalIdentitySnapshot del receptor — derivar
  -- razón social y condición IVA desde clients si hay client_id. NULL si
  -- no hay cliente identificado (consumidor final, comportamiento previo).
  --
  -- fiscal-riesgos-residuales (R4): `AND account_id = v_account_id`. Sin ese
  -- filtro, un client_id ajeno copiaba la identidad fiscal de otra cuenta al
  -- comprobante propio — y desde OQ-3 esa condición IVA viaja a ARCA.
  IF p_client_id IS NOT NULL THEN
    SELECT legal_name, iva_condition, name INTO v_client_legal_name, v_client_iva_condition, v_client_name
    FROM   public.clients
    WHERE  id = p_client_id
      AND  account_id = v_account_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'client_not_found: el cliente no existe o no pertenece a la cuenta'
        USING ERRCODE = 'P0404';
    END IF;
  END IF;

  IF v_is_ri THEN
    IF p_comprobante_type = 'factura_a' THEN
      IF p_receptor_doc_tipo IS DISTINCT FROM 80
         OR COALESCE(p_receptor_doc_nro, '') !~ '^[0-9]{11}$'
         OR COALESCE(v_client_iva_condition, '') NOT IN ('responsable_inscripto', 'monotributista') THEN
        RAISE EXCEPTION 'receptor_invalid_for_type: la Factura A exige CUIT y un cliente Responsable Inscripto o monotributista'
          USING ERRCODE = 'P0422';
      END IF;
      v_error := public._fiscal_invoice_a_block(v_profile.id);
      IF v_error IS NOT NULL THEN
        RAISE EXCEPTION '%: no se puede emitir Factura A con la configuración fiscal actual', v_error
          USING ERRCODE = 'P0422';
      END IF;
    ELSIF v_client_iva_condition IN ('responsable_inscripto', 'monotributista')
          OR p_receptor_doc_tipo NOT IN (80, 96, 99) THEN
      RAISE EXCEPTION 'receptor_invalid_for_type: a un Responsable Inscripto o monotributista le corresponde Factura A'
        USING ERRCODE = 'P0422';
    END IF;

    v_error := public._fiscal_iva_breakdown_error(p_iva_breakdown, p_total, p_neto, p_iva_amount, p_iva_alicuota_id);
    IF v_error IS NOT NULL THEN
      RAISE EXCEPTION 'iva_breakdown_invalid: %', v_error USING ERRCODE = 'P0422';
    END IF;

    -- La razón social del comprobante de un RI: la del cliente o, si falta, su
    -- nombre; sólo cuando el receptor está identificado o va Factura A.
    v_client_legal_name := CASE
      WHEN p_comprobante_type = 'factura_a' OR p_receptor_doc_tipo IN (80, 96)
      THEN COALESCE(NULLIF(btrim(v_client_legal_name), ''), NULLIF(btrim(v_client_name), ''))
    END;
  END IF;

  -- Resolver PV efectivo (D11). Los tres SELECT toman FOR SHARE: conflictúa
  -- con el FOR NO KEY UPDATE que toma una desactivación/cambio de
  -- predeterminado concurrente (fiscal-riesgos-residuales / TOCTOU hallado en
  -- red-team de punto-venta-seleccion), así que esta RPC espera a que esa
  -- transacción termine y vuelve a evaluar is_active/is_default con datos
  -- ya committeados en vez de emitir sobre un PV que está a punto de
  -- desactivarse.
  IF p_point_of_sale_id IS NOT NULL THEN
    SELECT id, numero INTO v_pv
    FROM   public.points_of_sale
    WHERE  id = p_point_of_sale_id
      AND  account_id = v_account_id
      AND  is_active = TRUE
    FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'point_of_sale_not_found_or_inactive: el punto de venta no existe, no pertenece a la cuenta o está inactivo'
        USING ERRCODE = 'P0404';
    END IF;
    v_effective_pv_id := v_pv.id;

  ELSE
    SELECT count(*) INTO v_active_pv_count
    FROM   public.points_of_sale
    WHERE  account_id = v_account_id AND is_active = TRUE;

    IF v_active_pv_count = 0 THEN
      RAISE EXCEPTION 'no_active_point_of_sale: la cuenta no tiene puntos de venta activos'
        USING ERRCODE = 'P0404';
    ELSIF v_active_pv_count > 1 THEN
      -- punto-venta-seleccion (D3): con varios activos y sin PV explícito, el
      -- predeterminado de la cuenta resuelve la ambigüedad. Sin predeterminado,
      -- P0422 como antes. `is_active` redundante con el CHECK
      -- points_of_sale_default_is_active: defensa en profundidad.
      SELECT id, numero INTO v_pv
      FROM   public.points_of_sale
      WHERE  account_id = v_account_id
        AND  is_active  = TRUE
        AND  is_default = TRUE
      FOR SHARE;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'ambiguous_point_of_sale: la cuenta tiene % puntos de venta activos — especificá point_of_sale_id', v_active_pv_count
          USING ERRCODE = 'P0422';
      END IF;
      v_effective_pv_id := v_pv.id;
    ELSE
      SELECT id, numero INTO v_pv
      FROM   public.points_of_sale
      WHERE  account_id = v_account_id AND is_active = TRUE
      FOR SHARE;
      -- Hallazgo de red-team (TOCTOU): con FOR SHARE, si el ÚNICO activo se
      -- desactivó en la transacción que este SELECT esperó, la fila deja de
      -- matchear el WHERE al re-evaluarse y NOT FOUND es real (no sólo
      -- teórico) — P0404 explícito en vez de dejar v_pv.id en NULL y
      -- reventar más abajo, en rpc_next_document_number, con otro error.
      IF NOT FOUND THEN
        RAISE EXCEPTION 'no_active_point_of_sale: la cuenta no tiene puntos de venta activos'
          USING ERRCODE = 'P0404';
      END IF;
      v_effective_pv_id := v_pv.id;
    END IF;
  END IF;

  -- Reservar número (lock corto, fuera de transacción larga de la venta — C-29)
  v_doc_number := public.rpc_next_document_number(v_effective_pv_id, p_comprobante_type);

  -- Insertar comprobante en pending_cae (SIN tocar AFIP — D5). v3-snapshot-pattern:
  -- persistir receptor_legal_name/receptor_iva_condition (D4), además del
  -- receptor + IVA ya existentes (fiscal-receptor-iva-relay).
  INSERT INTO public.fiscal_documents (
    account_id, fiscal_profile_id, point_of_sale_id,
    comprobante_type, punto_de_venta, number,
    client_id, total, status,
    receptor_doc_tipo, receptor_doc_nro, neto, iva_amount, iva_alicuota_id,
    receptor_legal_name, receptor_iva_condition,
    iva_breakdown, receptor_address
  ) VALUES (
    v_account_id, v_profile.id, v_effective_pv_id,
    p_comprobante_type, v_pv.numero, v_doc_number,
    p_client_id, COALESCE(p_total, 0), 'pending_cae',
    p_receptor_doc_tipo, p_receptor_doc_nro, p_neto, p_iva_amount, p_iva_alicuota_id,
    v_client_legal_name, v_client_iva_condition,
    -- En una Factura C quedan NULL, venga lo que venga.
    CASE WHEN v_is_ri THEN p_iva_breakdown END,
    CASE WHEN v_is_ri THEN NULLIF(btrim(p_receptor_address), '') END
  )
  RETURNING id INTO v_doc_id;

  -- v3-document-status-history (RN-A2): creación del comprobante → historial
  PERFORM public.record_status_transition(
    v_account_id, 'fiscal_document', v_doc_id, NULL, 'pending_cae', v_uid, NULL);

  RETURN jsonb_build_object(
    'fiscal_document_id', v_doc_id,
    'point_of_sale_id',   v_effective_pv_id,
    'punto_de_venta',     v_pv.numero,
    'comprobante_type',   p_comprobante_type,
    'number',             v_doc_number,
    'status',             'pending_cae'
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text) TO authenticated, service_role;

COMMENT ON FUNCTION public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text) IS
  'Emite un comprobante fiscal en pending_cae para una VENTA. RPC de USUARIO: conserva EXECUTE para authenticated. fiscal-riesgos-residuales (R4): el client_id tiene que pertenecer a la cuenta (P0404) — sin ese filtro copiaba la identidad fiscal de un cliente ajeno, que desde OQ-3 viaja a ARCA como CondicionIVAReceptorId. punto-venta-seleccion (D3): sin point_of_sale_id y con varios PV activos usa el predeterminado de la cuenta (is_default); sin predeterminado, P0422 ambiguous_point_of_sale como antes. factura-a-b-responsable-inscripto (D7/D14): valida tipo, emisor, receptor y desglose antes de reservar número (P0422); el Responsable Inscripto sólo emite con ambiente homologacion (P0401 ri_production_not_enabled).';

-- ── 5. rpc_emit_sale_invoice: rama RI por el plan; rama no RI textual ────────
DROP FUNCTION IF EXISTS public.rpc_emit_sale_invoice(uuid, uuid);
DROP FUNCTION IF EXISTS public.rpc_emit_sale_invoice(uuid, uuid, jsonb);

CREATE FUNCTION public.rpc_emit_sale_invoice(p_sales_order_id uuid, p_point_of_sale_id uuid DEFAULT NULL::uuid, p_expected_plan jsonb DEFAULT NULL::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid               uuid;
  v_account_id        uuid;
  v_order             RECORD;
  v_profile           RECORD;
  v_client            RECORD;
  v_comprobante_type  text;
  v_receptor_doc_tipo integer;
  v_receptor_doc_nro  text;
  v_emit_result       jsonb;
  v_existing_status   text;   -- venta-editable-sin-cae (D5)
  -- venta-editable-vs-promocion-legacy (D6): la orden tiene que reflejar su venta.
  v_ops_rows          integer;
  v_ops_total         numeric(15,2);
  v_ops_client_diff   integer;
  v_plan              jsonb;  -- factura-a-b-responsable-inscripto (D2)
BEGIN
  -- ── 0. Autenticación ──────────────────────────────────────────────────────
  v_uid := (SELECT auth.uid());
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT cai INTO v_account_id FROM current_account_ids() AS cai LIMIT 1;
  IF v_account_id IS NULL THEN
    RAISE EXCEPTION 'Usuario sin cuenta activa' USING ERRCODE = 'P0403';
  END IF;

  -- ── 1. Cargar la orden con lock (anti doble-emisión concurrente) ──────────
  SELECT so.id, so.account_id, so.status, so.fiscal_document_id,
         so.total, so.client_id, so.sale_operation_id
  INTO   v_order
  FROM   public.sales_orders so
  WHERE  so.id = p_sales_order_id
    AND  so.account_id = v_account_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'sales_order_not_found: orden de venta no encontrada o no pertenece a la cuenta'
      USING ERRCODE = 'P0404';
  END IF;

  -- Validar estado: solo confirmadas
  IF v_order.status != 'confirmed' THEN
    RAISE EXCEPTION 'order_not_confirmed: la orden debe estar en estado confirmed para facturar (estado actual: %)',
      v_order.status
      USING ERRCODE = 'P0400';
  END IF;

  -- Idempotencia: si ya tiene un comprobante que NO es terminal-inocuo → 409.
  -- venta-editable-sin-cae (D5): ALLOW-LIST deliberada, no deny-list. Sólo
  -- 'rejected' (nunca existió fiscalmente) y 'voided' (anulado por editar o
  -- borrar la venta, antes de salir hacia ARCA) habilitan volver a facturar.
  -- Cualquier otro valor —incluido uno que no exista hoy— BLOQUEA: un
  -- deny-list ("NOT IN (pending_cae, authorized)") convertiría un status
  -- futuro desconocido en una SEGUNDA factura real, que es el peor bug
  -- posible en este dominio (lección de #577/#580: guards cerrados por
  -- defecto). v_existing_status NULL (FK colgada, imposible hoy) bloquea igual.
  -- La orden ya está tomada con FOR UPDATE más arriba, y acá se toma también
  -- el comprobante, así que este chequeo y el UPDATE de más abajo son
  -- atómicos contra otra emisión Y contra la anulación de la edición.
  -- Efecto lateral DECLARADO y deseado: cierra el bug preexistente de que una
  -- orden cuyo único comprobante quedó 'rejected' no se podía volver a
  -- facturar NUNCA (el guard era incondicional al status).
  IF v_order.fiscal_document_id IS NOT NULL THEN
    SELECT fd.status INTO v_existing_status
    FROM   public.fiscal_documents fd
    WHERE  fd.id = v_order.fiscal_document_id
    FOR UPDATE;

    IF v_existing_status IS NULL OR v_existing_status NOT IN ('rejected', 'voided') THEN
      RAISE EXCEPTION 'already_invoiced: la orden ya tiene un comprobante fiscal asociado (fiscal_document_id=%, status=%)',
        v_order.fiscal_document_id, COALESCE(v_existing_status, 'desconocido')
        USING ERRCODE = 'P0409';
    END IF;
  END IF;

  -- ── 1-bis. La orden coincide con su venta (venta-editable-vs-promocion-legacy, D6)
  -- Guard FAIL-CLOSED en el punto donde el daño se vuelve real: un comprobante
  -- por un importe o un receptor que ya no son los de la venta. La orden la
  -- mantienen sincronizada la promoción y la edición (helper único
  -- _sales_order_sync_from_operation); si algún camino, hoy o futuro, la
  -- desincroniza, acá se RECHAZA en vez de facturar. sales se LEE sin lock a
  -- propósito: tomarla después de sales_orders invertiría el orden global de
  -- locks (sales → sales_orders → fiscal_documents) y abriría un deadlock
  -- contra la edición. No hace falta: con la orden tomada, ninguna edición ni
  -- borrado de esta operación puede commitear (los dos pasan por esta fila).
  -- Importes a 2 decimales de los dos lados (hay filas de sales con más).
  IF v_order.sale_operation_id IS NULL THEN
    RAISE EXCEPTION 'sales_order_out_of_sync: la orden % no está vinculada a ninguna venta — no se puede facturar', p_sales_order_id
      USING ERRCODE = 'P0409';
  END IF;

  SELECT count(*),
         round(COALESCE(sum(COALESCE(s.total, s.amount * s.quantity)), 0), 2),
         count(*) FILTER (WHERE s.client_id IS DISTINCT FROM v_order.client_id)
  INTO   v_ops_rows, v_ops_total, v_ops_client_diff
  FROM   public.sales s
  WHERE  s.operation_id = v_order.sale_operation_id
    AND  s.account_id   = v_account_id;

  IF v_ops_rows = 0
     OR v_ops_total IS DISTINCT FROM round(v_order.total, 2)
     OR v_ops_client_diff > 0 THEN
    RAISE EXCEPTION 'sales_order_out_of_sync: la orden % no coincide con su venta (orden %, venta %, líneas %) — volvé a preparar la venta para facturar',
      p_sales_order_id, round(v_order.total, 2), v_ops_total, v_ops_rows
      USING ERRCODE = 'P0409';
  END IF;

  -- ── 2. Leer perfil fiscal del emisor ──────────────────────────────────────
  SELECT id, iva_condition INTO v_profile
  FROM   public.fiscal_profiles
  WHERE  account_id = v_account_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'fiscal_profile_not_found: la cuenta no tiene perfil fiscal configurado'
      USING ERRCODE = 'P0404';
  END IF;

  IF v_profile.iva_condition = 'responsable_inscripto' THEN
    -- ── 3-RI. Factura A o B por el plan único (factura-a-b-responsable-inscripto) ──
    -- El plan rechaza producción (D14), calcula tipo, receptor y desglose y
    -- junta los bloqueos. rpc_emit_pending_cae vuelve a validar lo suyo.
    v_plan := public._fiscal_sale_invoice_plan(p_sales_order_id, v_account_id);

    IF jsonb_array_length(v_plan->'blockers') > 0 THEN
      RAISE EXCEPTION 'invoice_data_incomplete: %',
        (SELECT string_agg(b->>'message', ' ') FROM jsonb_array_elements(v_plan->'blockers') b)
        USING ERRCODE = 'P0422', DETAIL = (v_plan->'blockers')::text;
    END IF;

    -- Lo confirmado es lo que se emite: el dato del cliente sólo se COMPRUEBA.
    IF p_expected_plan IS NOT NULL AND (
         p_expected_plan->>'comprobante_type' IS DISTINCT FROM v_plan->>'comprobante_type'
         OR CASE WHEN p_expected_plan->>'iva_amount' ~ '^[0-9]{1,13}(\.[0-9]+)?$'
                 THEN (p_expected_plan->>'iva_amount')::numeric END
            IS DISTINCT FROM (v_plan->>'iva_amount')::numeric) THEN
      RAISE EXCEPTION 'invoice_plan_changed: los datos de la venta cambiaron desde la vista previa. Revisala de nuevo antes de emitir.'
        USING ERRCODE = 'P0409';
    END IF;

    v_emit_result := public.rpc_emit_pending_cae(
      p_comprobante_type  => v_plan->>'comprobante_type',
      p_total             => v_order.total,
      p_client_id         => v_order.client_id,
      p_point_of_sale_id  => p_point_of_sale_id,
      p_receptor_doc_tipo => (v_plan#>>'{receptor,doc_tipo}')::integer,
      p_receptor_doc_nro  => v_plan#>>'{receptor,doc_nro}',
      p_neto              => (v_plan->>'neto')::numeric,
      p_iva_amount        => (v_plan->>'iva_amount')::numeric,
      p_iva_alicuota_id   => (v_plan->>'iva_alicuota_id')::integer,
      p_iva_breakdown     => v_plan->'iva_breakdown',
      p_receptor_address  => v_plan#>>'{receptor,address}'
    );
  ELSE
    -- ── 3. Resolver tipo de comprobante (D3) ─────────────────────────────────
    -- MVP: monotributista → factura_c (único caso soportado tras el guard OQ-1)
    v_comprobante_type := 'factura_c';

    -- ── 4. Derivar receptor desde clients (C-22) (D5) ────────────────────────
    -- Sin client_id o sin tax_id → NULL/NULL (el WSFEAdapter lo convierte a 99/0)
    v_receptor_doc_tipo := NULL;
    v_receptor_doc_nro  := NULL;

    IF v_order.client_id IS NOT NULL THEN
      SELECT iva_condition, tax_id INTO v_client
      FROM   public.clients
      WHERE  id = v_order.client_id
        AND  account_id = v_account_id;

      IF FOUND AND v_client.tax_id IS NOT NULL THEN
        -- Responsable Inscripto con CUIT → DocTipo 80
        IF v_client.iva_condition = 'responsable_inscripto' THEN
          v_receptor_doc_tipo := 80;
          v_receptor_doc_nro  := v_client.tax_id;
        -- Monotributista u otro con tax_id → tratar como DNI (DocTipo 96)
        ELSIF v_client.iva_condition IN ('monotributista', 'exento') THEN
          v_receptor_doc_tipo := 96;
          v_receptor_doc_nro  := v_client.tax_id;
        END IF;
        -- consumidor_final con tax_id → seguir como NULL (99/0)
      END IF;
    END IF;

    -- ── 5. Emitir comprobante vía pipeline existente ──────────────────────────
    -- Llama rpc_emit_pending_cae con neto/IVA en NULL (Factura C no discrimina)
    v_emit_result := public.rpc_emit_pending_cae(
      p_comprobante_type  => v_comprobante_type,
      p_total             => v_order.total,
      p_client_id         => v_order.client_id,
      p_point_of_sale_id  => p_point_of_sale_id,
      p_receptor_doc_tipo => v_receptor_doc_tipo,
      p_receptor_doc_nro  => v_receptor_doc_nro,
      p_neto              => NULL,
      p_iva_amount        => NULL,
      p_iva_alicuota_id   => NULL
    );
  END IF;

  -- ── 6. Vincular el comprobante a la orden (mismo commit) ─────────────────
  UPDATE public.sales_orders
  SET    fiscal_document_id = (v_emit_result->>'fiscal_document_id')::uuid
  WHERE  id = p_sales_order_id;

  -- Enriquecer la respuesta con el status de la orden (OQ-3)
  v_emit_result := v_emit_result || jsonb_build_object(
    'sales_order_id', p_sales_order_id,
    'status',         'pending_cae'
  );

  RETURN v_emit_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_emit_sale_invoice(uuid, uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_emit_sale_invoice(uuid, uuid, jsonb) TO postgres, authenticated, service_role;

COMMENT ON FUNCTION public.rpc_emit_sale_invoice(uuid, uuid, jsonb) IS
  'facturar-venta-afip (D1/D2/D3/D5/D6): emite un comprobante AFIP para una SalesOrder confirmada sin comprobante. Atómico: valida (P0404/P0400/P0409) + resuelve tipo (monotributista→factura_c; OQ-1: bloquea RI con P0401) + deriva receptor (CUIT→80, DNI→96, sin id→NULL/NULL) + llama rpc_emit_pending_cae + UPDATE sales_orders.fiscal_document_id en un commit. Apply manual: npx supabase db push (nunca MCP apply_migration). factura-a-b-responsable-inscripto: el RI ya no se bloquea en homologacion — emite A o B por _fiscal_sale_invoice_plan (P0422 invoice_data_incomplete, P0409 invoice_plan_changed); en produccion sigue cerrado (P0401 ri_production_not_enabled).';

-- ── 6. Vista previa: sólo lectura ────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.rpc_preview_sale_invoice(p_sales_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_account_id      uuid;
  v_order           record;
  v_existing_status text;
  v_ops_rows        integer;
  v_ops_total       numeric(15,2);
  v_ops_client_diff integer;
BEGIN
  IF (SELECT auth.uid()) IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT cai INTO v_account_id FROM current_account_ids() AS cai LIMIT 1;
  IF v_account_id IS NULL THEN
    RAISE EXCEPTION 'Usuario sin cuenta activa' USING ERRCODE = 'P0403';
  END IF;

  -- Mismos roles que la emisión.
  IF NOT public.is_account_writer(v_account_id) THEN
    RAISE EXCEPTION 'unauthorized: only owner or admin can emit fiscal documents'
      USING ERRCODE = 'P0401';
  END IF;

  SELECT status, fiscal_document_id, total, client_id, sale_operation_id INTO v_order
  FROM   public.sales_orders
  WHERE  id = p_sales_order_id AND account_id = v_account_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'sales_order_not_found: orden de venta no encontrada o no pertenece a la cuenta'
      USING ERRCODE = 'P0404';
  END IF;

  -- Los mismos controles de estado que rpc_emit_sale_invoice, sin locks: allí
  -- se repiten bajo el lock de la orden, que es donde protegen.
  IF v_order.status <> 'confirmed' THEN
    RAISE EXCEPTION 'order_not_confirmed: la orden debe estar en estado confirmed para facturar (estado actual: %)', v_order.status
      USING ERRCODE = 'P0400';
  END IF;

  IF v_order.fiscal_document_id IS NOT NULL THEN
    SELECT fd.status INTO v_existing_status
    FROM   public.fiscal_documents fd WHERE fd.id = v_order.fiscal_document_id;
    IF v_existing_status IS NULL OR v_existing_status NOT IN ('rejected', 'voided') THEN
      RAISE EXCEPTION 'already_invoiced: la orden ya tiene un comprobante fiscal asociado (fiscal_document_id=%, status=%)',
        v_order.fiscal_document_id, COALESCE(v_existing_status, 'desconocido')
        USING ERRCODE = 'P0409';
    END IF;
  END IF;

  SELECT count(*),
         round(COALESCE(sum(COALESCE(s.total, s.amount * s.quantity)), 0), 2),
         count(*) FILTER (WHERE s.client_id IS DISTINCT FROM v_order.client_id)
  INTO   v_ops_rows, v_ops_total, v_ops_client_diff
  FROM   public.sales s
  WHERE  s.operation_id = v_order.sale_operation_id
    AND  s.account_id   = v_account_id;

  IF v_ops_rows = 0
     OR v_ops_total IS DISTINCT FROM round(v_order.total, 2)
     OR v_ops_client_diff > 0 THEN
    RAISE EXCEPTION 'sales_order_out_of_sync: la orden % no coincide con su venta — volvé a preparar la venta para facturar', p_sales_order_id
      USING ERRCODE = 'P0409';
  END IF;

  RETURN public._fiscal_sale_invoice_plan(p_sales_order_id, v_account_id);
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_preview_sale_invoice(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_preview_sale_invoice(uuid) TO authenticated, service_role;

COMMENT ON FUNCTION public.rpc_preview_sale_invoice(uuid) IS
  'Vista previa de la Factura A o B de una venta (emisor RI): tipo, receptor, desglose, bloqueos y avisos. Sólo lectura: no reserva número ni contacta a ARCA. factura-a-b-responsable-inscripto (D2).';

-- ── 7. rpc_fiscal_document_claim_pending: devuelve también el desglose ───────
DROP FUNCTION IF EXISTS public.rpc_fiscal_document_claim_pending(uuid, integer);

CREATE FUNCTION public.rpc_fiscal_document_claim_pending(p_doc_id uuid, p_max_attempts integer DEFAULT 10)
 RETURNS TABLE(id uuid, account_id uuid, fiscal_profile_id uuid, point_of_sale_id uuid, comprobante_type text, punto_de_venta integer, number bigint, total numeric, status text, cae text, cae_due_date date, attempts integer, next_attempt_at timestamp with time zone, last_error text, receptor_doc_tipo smallint, receptor_doc_nro text, neto numeric, iva_amount numeric, iva_alicuota_id smallint, cuit text, ambiente text, cae_submit_unconfirmed_at timestamp with time zone, arca_requested_number bigint, cae_submit_started_at timestamp with time zone, receptor_iva_condition text, iva_breakdown jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
  UPDATE public.fiscal_documents fd
  SET next_attempt_at = now() + interval '5 minutes'
  FROM public.fiscal_profiles fp
  WHERE fd.id = p_doc_id
    AND fp.id = fd.fiscal_profile_id
    AND fd.status = 'pending_cae'
    AND (fd.next_attempt_at IS NULL OR fd.next_attempt_at <= now())
    AND fd.attempts < p_max_attempts
    -- G4 (#577): un envío no confirmado NUNCA se vuelve a reclamar automáticamente.
    -- R1: cae_submit_started_at NO aparece acá A PROPÓSITO — un documento
    -- MARCADO sí se reclama, para RECONCILIARLO. Si lo excluyéramos, un
    -- documento cuyo proceso murió quedaría inalcanzable para siempre.
    AND fd.cae_submit_unconfirmed_at IS NULL
  RETURNING
    fd.id, fd.account_id, fd.fiscal_profile_id, fd.point_of_sale_id,
    fd.comprobante_type, fd.punto_de_venta, fd.number, fd.total,
    fd.status, fd.cae, fd.cae_due_date, fd.attempts, fd.next_attempt_at,
    fd.last_error,
    fd.receptor_doc_tipo, fd.receptor_doc_nro,
    fd.neto, fd.iva_amount, fd.iva_alicuota_id,
    fp.cuit, fp.ambiente,
    fd.cae_submit_unconfirmed_at, fd.arca_requested_number,
    fd.cae_submit_started_at, fd.receptor_iva_condition,
    fd.iva_breakdown;
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_fiscal_document_claim_pending(uuid, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_fiscal_document_claim_pending(uuid, integer) TO service_role;

COMMENT ON FUNCTION public.rpc_fiscal_document_claim_pending(uuid, integer) IS
  'Lease optimista de 5 minutos sobre un comprobante pending_cae. Excluye a los CONGELADOS (#577) y NO excluye a los MARCADOS (fiscal-riesgos-residuales R1): un documento con cae_submit_started_at se reclama para RECONCILIARLO contra ARCA, nunca para pedirle un CAE nuevo. Interna: sólo postgres/service_role. factura-a-b-responsable-inscripto: devuelve además iva_breakdown (última columna).';

-- ── 8. rpc_fiscal_document_authorize: guarda las observaciones (D16) ─────────
DROP FUNCTION IF EXISTS public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date);
DROP FUNCTION IF EXISTS public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date, jsonb);

CREATE FUNCTION public.rpc_fiscal_document_authorize(p_doc_id uuid, p_cae text, p_cae_due_date date, p_number bigint DEFAULT NULL::bigint, p_fecha_comprobante date DEFAULT NULL::date, p_observaciones jsonb DEFAULT NULL::jsonb)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_matched   boolean;
  v_doc       RECORD;
  v_collision uuid;
  v_reason    text;
  v_new_num   bigint;
  v_obs       jsonb;        -- factura-a-b-responsable-inscripto (D16)
  v_obs_at    timestamptz;
BEGIN
  SELECT fd.id, fd.point_of_sale_id, fd.comprobante_type, fd.number
    INTO v_doc
  FROM public.fiscal_documents fd
  WHERE fd.id = p_doc_id AND fd.status = 'pending_cae'
  FOR UPDATE;

  -- Idempotencia: ya authorized/rejected (o inexistente) → no-op, mismo
  -- contrato que el cuerpo anterior (UPDATE que no matcheaba → false).
  IF NOT FOUND THEN
    RETURN false;
  END IF;

  -- D16: una observación NUNCA puede costar un CAE — una lista con forma
  -- inesperada se descarta en vez de hacer fallar la escritura.
  IF jsonb_typeof(p_observaciones) = 'array' THEN
    IF jsonb_array_length(p_observaciones) > 0 THEN
      v_obs := p_observaciones;
      v_obs_at := clock_timestamp();
    END IF;
  END IF;

  v_new_num := v_doc.number;

  IF p_number IS NOT NULL AND p_number <> v_doc.number THEN
    SELECT fd.id INTO v_collision
    FROM public.fiscal_documents fd
    WHERE fd.point_of_sale_id = v_doc.point_of_sale_id
      AND fd.comprobante_type = v_doc.comprobante_type
      AND fd.number           = p_number
      AND fd.status           = 'authorized'
      AND fd.id              <> p_doc_id
    LIMIT 1;

    IF v_collision IS NULL THEN
      -- ARCA es la fuente de verdad del número: lo adoptamos.
      v_new_num := p_number;
      v_reason  := format('ARCA_NUMBER_MISMATCH: local=%s arca=%s',
                          v_doc.number, p_number);

      -- Resincronizar el contador local SOLO hacia adelante (nunca hacia
      -- atrás: retroceder re-entregaría un número ya usado).
      UPDATE public.document_sequences ds
      SET last_number = p_number
      WHERE ds.point_of_sale_id = v_doc.point_of_sale_id
        AND ds.comprobante_type = v_doc.comprobante_type
        AND ds.last_number      < p_number;
    ELSE
      -- NUNCA sacrificar el CAE real por una colisión de número: se persiste
      -- el CAE y se conserva el número local, con rastro para revisión.
      v_reason := format(
        'ARCA_NUMBER_COLLISION: arca=%s ya usado por el documento %s; '
        'se conserva el numero local %s — requiere revision manual',
        p_number, v_collision, v_doc.number);
    END IF;
  END IF;

  BEGIN
    UPDATE public.fiscal_documents
    SET status       = 'authorized',
        cae          = p_cae,
        cae_due_date = p_cae_due_date,
        number       = v_new_num,
        arca_observaciones = v_obs,
        arca_observado_at  = v_obs_at,
        -- factura-fiscal-imprimible (D5/D6): la fecha que ARCA confirmó y la
        -- foto del emisor se congelan en la MISMA transición real a authorized.
        -- Ni el camino idempotente (NOT FOUND arriba) ni la colisión
        -- irresoluble (EXCEPTION de abajo) las escriben.
        fecha_comprobante = p_fecha_comprobante,
        emisor_snapshot   = (
          SELECT jsonb_build_object(
                   'cuit',                fp.cuit,
                   'razon_social',        fp.razon_social,
                   'nombre_fantasia',     fp.nombre_fantasia,
                   'domicilio_comercial', fp.domicilio_comercial,
                   'iva_condition',       fp.iva_condition,
                   'iibb_condition',      fp.iibb_condition,
                   'iibb_numero',         fp.iibb_numero,
                   'inicio_actividades',  fp.inicio_actividades,
                   'ambiente',            fp.ambiente)
          FROM public.fiscal_profiles fp
          WHERE fp.id = fiscal_documents.fiscal_profile_id)
    WHERE id = p_doc_id AND status = 'pending_cae';

    v_matched := FOUND;
  EXCEPTION WHEN unique_violation THEN
    -- Red de la red (ronda adversarial de la implementación): el índice único
    -- parcial de arriba puede RECHAZAR este UPDATE si el número que queda
    -- (el de ARCA o, en la rama de colisión, el local) ya lo tiene otro
    -- comprobante autorizado del mismo PV y tipo. Sin este bloque, la
    -- excepción abortaría la RPC, el CAE REAL se perdería, el documento
    -- seguiría pending_cae y el próximo tick del cron le pediría OTRO CAE:
    -- una SEGUNDA factura real, que es justo el error que este change viene a
    -- cerrar. Así que el CAE se persiste igual, el estado NO se transiciona
    -- (honestamente no sabemos con qué número quedó el comprobante) y el
    -- documento se CONGELA con el mismo mecanismo de G4 para que el relay no
    -- vuelva a pedir nada. Resolución manual, con el CAE y el número ya
    -- guardados como pistas.
    UPDATE public.fiscal_documents
    SET cae                       = p_cae,
        cae_due_date              = p_cae_due_date,
        arca_observaciones        = v_obs,
        arca_observado_at         = v_obs_at,
        arca_requested_number     = COALESCE(p_number, arca_requested_number),
        cae_submit_unconfirmed_at = COALESCE(cae_submit_unconfirmed_at, now()),
        next_attempt_at           = NULL,
        last_error                = format(
          'ARCA_NUMBER_UNRESOLVABLE: el CAE %s se guardó pero el numero %s ya '
          'esta tomado por otro comprobante autorizado del mismo punto de venta '
          'y tipo. El documento queda CONGELADO (no se reintenta) y requiere '
          'resolucion manual.', p_cae, COALESCE(p_number, v_new_num))
    WHERE id = p_doc_id AND status = 'pending_cae';

    RETURN false;
  END;

  IF v_matched THEN
    -- El catálogo declara pending_cae→authorized con requires_reason=false:
    -- v_reason es NULL en el caso normal y lleva el desfasaje cuando lo hay.
    PERFORM public.rpc_record_fiscal_transition(p_doc_id, 'authorized', v_reason);
  END IF;

  RETURN v_matched;
END;
$function$;

REVOKE ALL ON FUNCTION public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date, jsonb) TO service_role;

COMMENT ON FUNCTION public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date, jsonb) IS
  'Transiciona un comprobante pending_cae → authorized con el CAE de ARCA y, si ARCA autorizó un número distinto al reservado localmente, PERSISTE el de ARCA (fuente de verdad) resincronizando document_sequences hacia adelante y dejando el desfasaje en document_status_history.reason. Ante colisión con otro comprobante ya autorizado conserva el número local y NUNCA pierde el CAE; si ni ese número es libre, guarda el CAE y CONGELA el documento en vez de dejar que la excepción del índice único haga perder el CAE (lo que provocaría una segunda factura real en el próximo tick del relay). p_number con DEFAULT NULL sostiene la ventana de despliegue (backend viejo, 3 args) — no es un overload: hay una sola función. factura-fiscal-imprimible: p_fecha_comprobante (DEFAULT NULL, misma ventana de despliegue) persiste la CbteFch que ARCA confirmó, y la misma transición real congela emisor_snapshot desde fiscal_profiles; ni el camino idempotente ni la colisión irresoluble escriben ninguna de las dos. factura-a-b-responsable-inscripto: p_observaciones (DEFAULT NULL) guarda arca_observaciones y arca_observado_at en la misma escritura que el CAE, también en la colisión irresoluble; una lista que no sea un array se descarta.';

-- ── 9. Introspección ─────────────────────────────────────────────────────────
DO $introspect$
DECLARE
  r        record;
  v_count  integer;
  v_oid    regprocedure;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('rpc_emit_sale_invoice',             'public.rpc_emit_sale_invoice(uuid, uuid, jsonb)', true),
    ('rpc_emit_pending_cae',              'public.rpc_emit_pending_cae(text, numeric, uuid, uuid, integer, text, numeric, numeric, integer, jsonb, text)', true),
    ('rpc_preview_sale_invoice',          'public.rpc_preview_sale_invoice(uuid)', true),
    ('rpc_fiscal_document_claim_pending', 'public.rpc_fiscal_document_claim_pending(uuid, integer)', false),
    ('rpc_fiscal_document_authorize',     'public.rpc_fiscal_document_authorize(uuid, text, date, bigint, date, jsonb)', false),
    ('_fiscal_sale_invoice_plan',         'public._fiscal_sale_invoice_plan(uuid, uuid)', false),
    ('_fiscal_line_iva_rate',             'public._fiscal_line_iva_rate(uuid, uuid, numeric)', false),
    ('_fiscal_iva_breakdown_error',       'public._fiscal_iva_breakdown_error(jsonb, numeric, numeric, numeric, integer)', false),
    ('_fiscal_invoice_a_block',           'public._fiscal_invoice_a_block(uuid)', false)
  ) AS t(name, sig, user_rpc)
  LOOP
    SELECT count(*) INTO v_count FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.name;
    v_oid := to_regprocedure(r.sig);
    IF v_count <> 1 OR v_oid IS NULL THEN
      RAISE EXCEPTION 'factura-ab-responsable-inscripto: % debe tener UNA definición con la firma esperada (hay %)', r.name, v_count;
    END IF;
    IF has_function_privilege('anon', v_oid, 'EXECUTE')
       OR has_function_privilege('authenticated', v_oid, 'EXECUTE') IS DISTINCT FROM r.user_rpc THEN
      RAISE EXCEPTION 'factura-ab-responsable-inscripto: permisos inesperados en %', r.sig;
    END IF;
    IF obj_description(v_oid, 'pg_proc') IS NULL THEN
      RAISE EXCEPTION 'factura-ab-responsable-inscripto: % sin COMMENT', r.sig;
    END IF;
  END LOOP;

  IF (SELECT column_name FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'v_products_with_stock'
      ORDER BY ordinal_position DESC LIMIT 1) IS DISTINCT FROM 'iva_rate' THEN
    RAISE EXCEPTION 'factura-ab-responsable-inscripto: iva_rate no es la última columna de v_products_with_stock';
  END IF;

  RAISE NOTICE 'factura-ab-responsable-inscripto (introspección): OK — una versión por función, permisos, COMMENT y vista.';
END $introspect$;
