-- =============================================================================
-- CHANGE: fiscal-config-rol-guard, Entrega C1 (design D11 y D12) — CRÍTICO
--
-- La función única por la que se va a escribir `fiscal_profiles`. En esta
-- entrega NADIE la llama todavía: el backend pasa a usarla en C2 y la escritura
-- directa de la tabla se retira en C3. Sólo agrega; no cambia ningún permiso ni
-- ningún camino existente.
--
--   rpc_upsert_fiscal_profile(p_patch jsonb) RETURNS jsonb   SECURITY DEFINER
--     - Cuenta: la de current_account_ids(). No la recibe por parámetro.
--     - Rol: dueño o administrador (_account_assert_capability).
--     - Lista cerrada de claves; otra clave es P0400.
--     - Guardado parcial: clave ausente conserva; null borra donde la columna
--       lo admite y es P0400 donde no. El alta exige cuit e iva_condition.
--     - La fecha de confirmación de la modalidad de Factura A la pone la función.
--
--   _fiscal_is_valid_cuit(text) RETURNS boolean   interna
--     Misma regla que `is_valid_cuit` (backend) e `isValidCuit` (frontend).
--
-- Reaplicable: CREATE OR REPLACE con la misma firma, y los REVOKE/GRANT se
-- repiten sin efecto.
-- =============================================================================

-- ── Validación de CUIT ───────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._fiscal_is_valid_cuit(p_value text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
SET search_path = pg_catalog
AS $function$
DECLARE
  v_text   text := btrim(COALESCE(p_value, ''));
  v_digits text;
  v_weights constant integer[] := ARRAY[5, 4, 3, 2, 7, 6, 5, 4, 3, 2];
  v_sum    integer := 0;
  v_check  integer;
  i        integer;
BEGIN
  -- Once dígitos, con o sin los dos guiones de `NN-NNNNNNNN-N`. [0-9] y no \d:
  -- \d acepta dígitos que no son ASCII.
  IF v_text !~ '^[0-9]{2}-?[0-9]{8}-?[0-9]$' THEN
    RETURN false;
  END IF;
  v_digits := replace(v_text, '-', '');
  FOR i IN 1..10 LOOP
    v_sum := v_sum + substr(v_digits, i, 1)::integer * v_weights[i];
  END LOOP;
  v_check := 11 - (v_sum % 11);
  IF v_check = 11 THEN
    v_check := 0;
  ELSIF v_check = 10 THEN
    v_check := 9;
  END IF;
  RETURN v_check = substr(v_digits, 11, 1)::integer;
END;
$function$;

COMMENT ON FUNCTION public._fiscal_is_valid_cuit(text) IS
  'fiscal-config-rol-guard (D11): ¿es un CUIT válido? Once dígitos, con o sin guiones, y dígito '
  'verificador módulo 11. Misma regla que is_valid_cuit (backend) e isValidCuit (frontend); un test '
  'compara las tres con los mismos casos. Interna: sin EXECUTE para los roles de la aplicación.';

REVOKE ALL ON FUNCTION public._fiscal_is_valid_cuit(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._fiscal_is_valid_cuit(text) TO service_role;

-- ── La función única de escritura del perfil fiscal ──────────────────────────
CREATE OR REPLACE FUNCTION public.rpc_upsert_fiscal_profile(p_patch jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_allowed   constant text[] := ARRAY[
    'cuit', 'iva_condition', 'iibb_condition', 'ambiente', 'delegacion_autorizada',
    'razon_social', 'nombre_fantasia', 'domicilio_comercial', 'iibb_numero',
    'inicio_actividades', 'iva_rate_default', 'factura_a_modalidad'];
  -- Textos: clave -> largo máximo (0 = sin tope). Se recortan; en blanco es null.
  v_texts     constant jsonb := jsonb_build_object(
    'iibb_condition', 0, 'razon_social', 120, 'nombre_fantasia', 120,
    'domicilio_comercial', 200, 'iibb_numero', 30);
  v_account   uuid;
  v_key       text;
  v_type      text;
  v_text      text;
  v_max       integer;
  v_row       public.fiscal_profiles%ROWTYPE;
  v_exists    boolean;
  v_today     date := (now() AT TIME ZONE 'America/Argentina/Buenos_Aires')::date;
BEGIN
  -- ── Forma del pedido ───────────────────────────────────────────────────────
  IF p_patch IS NULL OR jsonb_typeof(p_patch) <> 'object' THEN
    RAISE EXCEPTION 'invalid_patch: el pedido tiene que ser un objeto' USING ERRCODE = 'P0400';
  END IF;

  -- ── Cuenta y rol ───────────────────────────────────────────────────────────
  SELECT a INTO v_account FROM public.current_account_ids() AS a LIMIT 1;
  IF v_account IS NULL THEN
    RAISE EXCEPTION 'unauthorized' USING ERRCODE = 'P0401';
  END IF;
  PERFORM public._account_assert_capability(
    v_account, ARRAY['owner', 'admin'],
    'la configuración fiscal la cambia el dueño o un administrador de la cuenta');

  -- ── Lista cerrada ──────────────────────────────────────────────────────────
  FOR v_key IN SELECT jsonb_object_keys(p_patch) ORDER BY 1 LOOP
    IF NOT (v_key = ANY (v_allowed)) THEN
      RAISE EXCEPTION 'invalid_field: el campo % no se puede escribir', v_key USING ERRCODE = 'P0400';
    END IF;
  END LOOP;

  -- ── Un solo escritor por cuenta, también en el alta ────────────────────────
  PERFORM pg_advisory_xact_lock(hashtextextended('fiscal_profile:' || v_account::text, 0));
  SELECT * INTO v_row FROM public.fiscal_profiles WHERE account_id = v_account FOR UPDATE;
  v_exists := FOUND;

  IF NOT v_exists THEN
    IF NOT (p_patch ? 'cuit') OR NOT (p_patch ? 'iva_condition') THEN
      RAISE EXCEPTION 'missing_field: para crear el perfil fiscal hacen falta el CUIT y la condición frente al IVA'
        USING ERRCODE = 'P0400';
    END IF;
    v_row.account_id            := v_account;
    v_row.ambiente              := 'homologacion';
    v_row.delegacion_autorizada := false;
    v_row.iva_rate_default      := 21;
  END IF;

  -- ── Campos obligatorios de texto con lista de valores ──────────────────────
  IF p_patch ? 'cuit' THEN
    IF jsonb_typeof(p_patch->'cuit') <> 'string' OR NOT public._fiscal_is_valid_cuit(p_patch->>'cuit') THEN
      RAISE EXCEPTION 'invalid_cuit: el CUIT no es válido' USING ERRCODE = 'P0400';
    END IF;
    v_row.cuit := btrim(p_patch->>'cuit');
  END IF;

  IF p_patch ? 'iva_condition' THEN
    IF jsonb_typeof(p_patch->'iva_condition') <> 'string'
       OR NOT (p_patch->>'iva_condition' = ANY (ARRAY['responsable_inscripto', 'monotributista', 'exento', 'consumidor_final'])) THEN
      RAISE EXCEPTION 'invalid_iva_condition: la condición frente al IVA no es válida' USING ERRCODE = 'P0400';
    END IF;
    v_row.iva_condition := p_patch->>'iva_condition';
  END IF;

  IF p_patch ? 'ambiente' THEN
    IF jsonb_typeof(p_patch->'ambiente') <> 'string'
       OR NOT (p_patch->>'ambiente' = ANY (ARRAY['homologacion', 'produccion'])) THEN
      RAISE EXCEPTION 'invalid_ambiente: el ambiente no es válido' USING ERRCODE = 'P0400';
    END IF;
    v_row.ambiente := p_patch->>'ambiente';
  END IF;

  IF p_patch ? 'delegacion_autorizada' THEN
    IF jsonb_typeof(p_patch->'delegacion_autorizada') <> 'boolean' THEN
      RAISE EXCEPTION 'invalid_delegacion_autorizada: tiene que ser verdadero o falso' USING ERRCODE = 'P0400';
    END IF;
    v_row.delegacion_autorizada := (p_patch->>'delegacion_autorizada')::boolean;
  END IF;

  IF p_patch ? 'iva_rate_default' THEN
    IF jsonb_typeof(p_patch->'iva_rate_default') <> 'number'
       OR NOT ((p_patch->>'iva_rate_default')::numeric = ANY (ARRAY[2.5, 5, 10.5, 21, 27]::numeric[])) THEN
      RAISE EXCEPTION 'invalid_iva_rate_default: la alícuota por defecto no es válida' USING ERRCODE = 'P0400';
    END IF;
    v_row.iva_rate_default := (p_patch->>'iva_rate_default')::numeric;
  END IF;

  -- ── Textos opcionales: null borra, en blanco es null ───────────────────────
  FOR v_key, v_max IN SELECT t.key, (t.value)::integer FROM jsonb_each_text(v_texts) AS t ORDER BY 1 LOOP
    CONTINUE WHEN NOT (p_patch ? v_key);
    v_type := jsonb_typeof(p_patch->v_key);
    IF v_type = 'null' THEN
      v_text := NULL;
    ELSIF v_type = 'string' THEN
      v_text := NULLIF(btrim(p_patch->>v_key), '');
      IF v_max > 0 AND char_length(v_text) > v_max THEN
        RAISE EXCEPTION 'invalid_%: admite hasta % caracteres', v_key, v_max USING ERRCODE = 'P0400';
      END IF;
    ELSE
      RAISE EXCEPTION 'invalid_%: tiene que ser un texto', v_key USING ERRCODE = 'P0400';
    END IF;
    CASE v_key
      WHEN 'iibb_condition'      THEN v_row.iibb_condition      := v_text;
      WHEN 'razon_social'        THEN v_row.razon_social        := v_text;
      WHEN 'nombre_fantasia'     THEN v_row.nombre_fantasia     := v_text;
      WHEN 'domicilio_comercial' THEN v_row.domicilio_comercial := v_text;
      WHEN 'iibb_numero'         THEN v_row.iibb_numero         := v_text;
    END CASE;
  END LOOP;

  -- ── Inicio de actividades: fecha AAAA-MM-DD no futura, o null ──────────────
  IF p_patch ? 'inicio_actividades' THEN
    v_type := jsonb_typeof(p_patch->'inicio_actividades');
    IF v_type = 'null' THEN
      v_row.inicio_actividades := NULL;
    ELSIF v_type = 'string' AND p_patch->>'inicio_actividades' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
      BEGIN
        v_row.inicio_actividades := (p_patch->>'inicio_actividades')::date;
      EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
        RAISE EXCEPTION 'invalid_inicio_actividades: la fecha no es válida' USING ERRCODE = 'P0400';
      END;
      IF v_row.inicio_actividades > v_today THEN
        RAISE EXCEPTION 'invalid_inicio_actividades: la fecha de inicio de actividades no puede ser posterior a hoy'
          USING ERRCODE = 'P0400';
      END IF;
    ELSE
      RAISE EXCEPTION 'invalid_inicio_actividades: la fecha no es válida' USING ERRCODE = 'P0400';
    END IF;
  END IF;

  -- ── Modalidad de Factura A: la confirmación la fecha el servidor ───────────
  -- Cada vez que llega una modalidad, aunque sea la misma: es lo que levanta el
  -- bloqueo por la observación 10234. Un null borra la modalidad y no confirma.
  IF p_patch ? 'factura_a_modalidad' THEN
    v_type := jsonb_typeof(p_patch->'factura_a_modalidad');
    IF v_type = 'null' THEN
      v_row.factura_a_modalidad := NULL;
    ELSIF v_type = 'string'
          AND p_patch->>'factura_a_modalidad' = ANY (ARRAY['sin_leyenda', 'pago_cbu_informada', 'sujeta_a_retencion']) THEN
      v_row.factura_a_modalidad     := p_patch->>'factura_a_modalidad';
      v_row.factura_a_confirmada_at := clock_timestamp();
    ELSE
      RAISE EXCEPTION 'invalid_factura_a_modalidad: la modalidad de Factura A no es válida' USING ERRCODE = 'P0400';
    END IF;
  END IF;

  -- ── Escritura ──────────────────────────────────────────────────────────────
  IF v_exists THEN
    UPDATE public.fiscal_profiles fp
       SET cuit                    = v_row.cuit,
           iva_condition           = v_row.iva_condition,
           iibb_condition          = v_row.iibb_condition,
           ambiente                = v_row.ambiente,
           delegacion_autorizada   = v_row.delegacion_autorizada,
           razon_social            = v_row.razon_social,
           nombre_fantasia         = v_row.nombre_fantasia,
           domicilio_comercial     = v_row.domicilio_comercial,
           iibb_numero             = v_row.iibb_numero,
           inicio_actividades      = v_row.inicio_actividades,
           iva_rate_default        = v_row.iva_rate_default,
           factura_a_modalidad     = v_row.factura_a_modalidad,
           factura_a_confirmada_at = v_row.factura_a_confirmada_at
     WHERE fp.id = v_row.id
    RETURNING fp.* INTO v_row;
  ELSE
    INSERT INTO public.fiscal_profiles
      (account_id, cuit, iva_condition, iibb_condition, ambiente, delegacion_autorizada,
       razon_social, nombre_fantasia, domicilio_comercial, iibb_numero, inicio_actividades,
       iva_rate_default, factura_a_modalidad, factura_a_confirmada_at)
    VALUES
      (v_row.account_id, v_row.cuit, v_row.iva_condition, v_row.iibb_condition, v_row.ambiente,
       v_row.delegacion_autorizada, v_row.razon_social, v_row.nombre_fantasia, v_row.domicilio_comercial,
       v_row.iibb_numero, v_row.inicio_actividades, v_row.iva_rate_default, v_row.factura_a_modalidad,
       v_row.factura_a_confirmada_at)
    RETURNING * INTO v_row;
  END IF;

  RETURN to_jsonb(v_row);
END;
$function$;

COMMENT ON FUNCTION public.rpc_upsert_fiscal_profile(jsonb) IS
  'fiscal-config-rol-guard (D11): única vía de escritura de fiscal_profiles. Opera sobre la cuenta '
  'activa (current_account_ids), exige dueño o administrador, acepta una lista cerrada de claves '
  '(otra: P0400) y guarda sólo lo que se envía: una clave ausente conserva el valor, null borra donde '
  'la columna lo admite. El alta exige cuit e iva_condition. No escribe id, account_id, created_at ni '
  'certificado_afip_path, y la fecha de confirmación de la modalidad de Factura A la pone ella.';

REVOKE ALL ON FUNCTION public.rpc_upsert_fiscal_profile(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rpc_upsert_fiscal_profile(jsonb) TO authenticated, service_role;

-- ── Introspección: falla el despliegue si el resultado no es el esperado ─────
DO $$
DECLARE
  v_fn  oid := to_regprocedure('public.rpc_upsert_fiscal_profile(jsonb)');
  v_aux oid := to_regprocedure('public._fiscal_is_valid_cuit(text)');
BEGIN
  IF v_fn IS NULL OR v_aux IS NULL THEN
    RAISE EXCEPTION 'fiscal-profile-upsert: falta una de las dos funciones';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'rpc_upsert_fiscal_profile') <> 1 THEN
    RAISE EXCEPTION 'fiscal-profile-upsert: hay más de una definición de rpc_upsert_fiscal_profile';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = v_fn) THEN
    RAISE EXCEPTION 'fiscal-profile-upsert: rpc_upsert_fiscal_profile no es SECURITY DEFINER';
  END IF;
  IF has_function_privilege('anon', v_fn, 'EXECUTE') OR NOT has_function_privilege('authenticated', v_fn, 'EXECUTE') THEN
    RAISE EXCEPTION 'fiscal-profile-upsert: ACL inesperada en rpc_upsert_fiscal_profile';
  END IF;
  IF has_function_privilege('anon', v_aux, 'EXECUTE') OR has_function_privilege('authenticated', v_aux, 'EXECUTE') THEN
    RAISE EXCEPTION 'fiscal-profile-upsert: _fiscal_is_valid_cuit no puede ser ejecutable por la aplicación';
  END IF;
  RAISE NOTICE 'fiscal-profile-upsert (introspección): OK';
END $$;
