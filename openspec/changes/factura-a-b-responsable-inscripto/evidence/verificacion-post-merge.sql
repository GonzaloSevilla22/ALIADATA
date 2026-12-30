-- A1: consultas de SÓLO LECTURA para producción, después del merge.

-- 1. Migración aplicada (esperado: 20261098000001 | 345).
SELECT max(version), count(*) FROM supabase_migrations.schema_migrations;

-- 2. Una versión por función, permisos y COMMENT.
--    Esperado: emit_sale/pending_cae/preview = authenticated + service_role;
--    claim/authorize = service_role; las _fiscal_* sin anon ni authenticated.
SELECT p.proname, count(*) OVER (PARTITION BY p.proname) AS versiones,
       has_function_privilege('anon', p.oid, 'EXECUTE')          AS anon,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') AS authenticated,
       has_function_privilege('service_role', p.oid, 'EXECUTE')  AS service_role,
       obj_description(p.oid, 'pg_proc') IS NOT NULL             AS comentada,
       md5(replace(p.prosrc, chr(13), ''))                       AS md5_cuerpo
FROM pg_proc p
WHERE p.pronamespace = 'public'::regnamespace
  AND (p.proname IN ('rpc_emit_sale_invoice', 'rpc_emit_pending_cae', 'rpc_preview_sale_invoice',
                     'rpc_fiscal_document_claim_pending', 'rpc_fiscal_document_authorize')
       OR p.proname LIKE '\_fiscal\_sale%' OR p.proname IN ('_fiscal_line_iva_rate', '_fiscal_invoice_a_block', '_fiscal_iva_breakdown_error'))
ORDER BY 1;

-- 3. Producción cerrada para el RI (el cuerpo vivo; NO intentar emitir).
SELECT position('ri_production_not_enabled' in p.prosrc) > 0
   AND position('v_profile.ambiente IS DISTINCT FROM ''homologacion''' in p.prosrc) > 0 AS cerrado, p.proname
FROM pg_proc p
WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('rpc_emit_pending_cae', '_fiscal_sale_invoice_plan');

-- 4. La vista conserva security_invoker y suma iva_rate al final.
SELECT c.reloptions,
       (SELECT column_name FROM information_schema.columns
         WHERE table_schema = 'public' AND table_name = 'v_products_with_stock'
         ORDER BY ordinal_position DESC LIMIT 1) AS ultima
FROM pg_class c WHERE c.oid = 'public.v_products_with_stock'::regclass;

-- 5. La Factura C sigue saliendo (comprobantes creados DESPUÉS del deploy).
--    Esperado: factura_c authorized con CAE, columnas nuevas en NULL, 0 A/B.
SELECT comprobante_type, status, count(*) AS n, count(cae) AS con_cae,
       count(iva_breakdown) AS con_desglose, count(receptor_address) AS con_domicilio,
       count(arca_observaciones) AS con_observaciones
FROM public.fiscal_documents
WHERE created_at > now() - interval '7 days'
GROUP BY 1, 2;

-- 6. Envíos sin confirmar (esperado: 0).
SELECT count(*) FROM public.fiscal_documents WHERE status = 'pending_cae' AND cae_submit_unconfirmed_at IS NOT NULL;
