CREATE OR REPLACE FUNCTION public._fiscal_sale_invoice_plan(p_sales_order_id uuid, p_account_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public'
AS $function$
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
  v_letter        text;   -- receptor-condiciones-iva-restantes (D3)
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
    v_letter := public._fiscal_receptor_letter(v_cond);
    IF v_letter IS NULL THEN
      -- Una condición que el sistema no conoce no recibe letra: nunca Factura B por defecto.
      v_blockers := v_blockers || jsonb_build_object('code', 'client_condition_unsupported',
        'message', 'La condición frente al IVA de este cliente no está admitida. Corregila en su ficha.');
    ELSE
      v_type := CASE v_letter WHEN 'A' THEN 'factura_a' ELSE 'factura_b' END;
    END IF;
  END IF;

  IF v_doc_valid AND v_cond <> 'consumidor_final' AND length(v_doc) <> 11 THEN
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

  -- receptor-cuit-padron-arca (D1, D2): un CUIT que ARCA observó como
  -- inexistente frena la factura siguiente. La regla vive en una sola función.
  IF v_doc_tipo = 80 THEN
    v_block := public._fiscal_receptor_block(p_account_id, v_profile.ambiente, v_doc_nro);
    IF v_block IS NOT NULL THEN
      v_blockers := v_blockers || jsonb_build_object('code', v_block, 'message',
        'El CUIT de este cliente no existe según ARCA. Corregilo, o pedile al dueño o a un administrador que confirme que es correcto.');
    END IF;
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
$function$
