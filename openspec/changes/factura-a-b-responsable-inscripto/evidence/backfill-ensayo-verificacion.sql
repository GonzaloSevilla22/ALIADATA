\set ON_ERROR_STOP 1
SELECT f.caso, fd.status, fd.emisor_snapshot->>'ambiente' AS foto, p.ambiente AS perfil, fd.ambiente,
       CASE WHEN fd.ambiente IS NOT DISTINCT FROM f.esperado THEN 'OK' ELSE 'MAL' END AS resultado
FROM ensayo_110.filas f
JOIN public.fiscal_documents fd ON fd.id = f.id
JOIN public.fiscal_profiles p ON p.id = fd.fiscal_profile_id
ORDER BY f.caso;

SELECT count(*) FILTER (WHERE fd.ambiente IS DISTINCT FROM f.esperado) AS filas_mal
FROM ensayo_110.filas f JOIN public.fiscal_documents fd ON fd.id = f.id;

SELECT count(*) AS filas_con_otra_columna_cambiada
FROM ensayo_110.antes a JOIN public.fiscal_documents fd ON fd.id = a.id
WHERE a.huella <> md5((to_jsonb(fd) - 'ambiente')::text);

SELECT (SELECT count(*) FROM public.events) - c.events AS events_nuevos,
       (SELECT count(*) FROM public.document_status_history) - c.historial AS historial_nuevo,
       (SELECT count(*) FROM public.notifications) - c.notificaciones AS notificaciones_nuevas
FROM ensayo_110.conteos c;
