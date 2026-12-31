"""
C-27 v21-fiscal-profile — FiscalProfileRepository.

Acceso a datos de fiscal_profiles vía JWT-passthrough (NUNCA service_role).
`certificado_afip_path` ya no es una entrada (fiscal-config-rol-guard): el upsert lo manda
siempre en NULL y el COALESCE conserva lo guardado.

Design ref: D9 (RLS por account_id), D1 (1:1 con accounts)
"""
from __future__ import annotations

import asyncpg

from backend.repositories.base import BaseRepository


# factura-fiscal-imprimible (D7): columnas con semántica PATCH tri-estado en el
# upsert. Presente en `data` (aunque sea None) = escribir ese valor; ausente =
# conservar el guardado. Antes `iibb_condition` se pisaba con NULL cada vez que
# el payload no lo traía.
PROFILE_TRI_STATE_FIELDS: tuple[str, ...] = (
    "iibb_condition",
    "razon_social",
    "nombre_fantasia",
    "domicilio_comercial",
    "iibb_numero",
    "inicio_actividades",
    # factura-a-b-responsable-inscripto (D9)
    "factura_a_modalidad",
)


class FiscalProfileRepository(BaseRepository):
    """Repository para operaciones de lectura/escritura de fiscal_profiles."""

    async def get_by_account_id(self, account_id: str) -> dict | None:
        """Lee el perfil fiscal de la cuenta. Retorna None si no existe.

        `factura_a_habilitacion_pendiente` es un derivado de SÓLO LECTURA para
        que `/configuracion/fiscal` explique el bloqueo por la observación 10234
        (factura-a-b-responsable-inscripto, D16). Repite el predicado de
        `_fiscal_invoice_a_block` (interna, sin EXECUTE para el backend); quien
        bloquea es la base, y un test de integración compara los dos.
        """
        row = await self.fetchrow(
            """
            SELECT fp.*,
                   EXISTS (
                     SELECT 1 FROM public.fiscal_documents fd
                     WHERE fd.account_id = fp.account_id
                       AND fd.fiscal_profile_id = fp.id
                       AND fd.arca_observaciones IS NOT NULL
                       AND fd.comprobante_type = 'factura_a'
                       AND fd.cae IS NOT NULL
                       AND COALESCE(fd.emisor_snapshot->>'ambiente', fp.ambiente) = fp.ambiente
                       AND fd.arca_observado_at
                           > COALESCE(fp.factura_a_confirmada_at, '-infinity'::timestamptz)
                       AND EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(fd.arca_observaciones) o
                                   WHERE o->>'code' = '10234')
                   ) AS factura_a_habilitacion_pendiente
            FROM public.fiscal_profiles fp
            WHERE fp.account_id = $1
            """,
            account_id,
        )
        return dict(row) if row else None

    async def upsert(self, account_id: str, data: dict) -> dict | None:
        """Crea o actualiza el perfil fiscal de la cuenta.

        Usa INSERT … ON CONFLICT (account_id) DO UPDATE (seguro: no hay CHECK
        que pueda disparar el gotcha — la constraint es UNIQUE, no CHECK de valor).
        Retorna el perfil actualizado.

        factura-fiscal-imprimible (D7): las columnas de PROFILE_TRI_STATE_FIELDS
        se actualizan SÓLO si vienen en `data` (aunque sea con None, que borra);
        `$13` lleva la lista de las presentes.
        """
        present = [field for field in PROFILE_TRI_STATE_FIELDS if field in data]
        row = await self.fetchrow(
            """
            INSERT INTO public.fiscal_profiles
              (account_id, cuit, iva_condition, iibb_condition, ambiente, certificado_afip_path,
               delegacion_autorizada, razon_social, nombre_fantasia, domicilio_comercial,
               iibb_numero, inicio_actividades, iva_rate_default, factura_a_modalidad,
               factura_a_confirmada_at)
            VALUES ($1, $2, $3, $4, $5, $6, COALESCE($7::boolean, false), $8, $9, $10, $11, $12::date,
                    COALESCE($14::numeric, 21), $15::text,
                    CASE WHEN $15::text IS NOT NULL THEN now() END)
            ON CONFLICT (account_id) DO UPDATE
              SET cuit                  = EXCLUDED.cuit,
                  iva_condition         = EXCLUDED.iva_condition,
                  iibb_condition = CASE WHEN 'iibb_condition' = ANY($13::text[]) THEN EXCLUDED.iibb_condition ELSE fiscal_profiles.iibb_condition END,
                  ambiente              = EXCLUDED.ambiente,
                  certificado_afip_path = COALESCE(EXCLUDED.certificado_afip_path, fiscal_profiles.certificado_afip_path),
                  -- v22: la atestación sólo viaja cuando el payload la trae (semántica PATCH);
                  -- NULL conserva el valor vivo en vez de resetearlo a false.
                  delegacion_autorizada = COALESCE($7::boolean, fiscal_profiles.delegacion_autorizada),
                  -- factura-fiscal-imprimible (D7): tri-estado (ausente = conservar).
                  razon_social = CASE WHEN 'razon_social' = ANY($13::text[]) THEN EXCLUDED.razon_social ELSE fiscal_profiles.razon_social END,
                  nombre_fantasia = CASE WHEN 'nombre_fantasia' = ANY($13::text[]) THEN EXCLUDED.nombre_fantasia ELSE fiscal_profiles.nombre_fantasia END,
                  domicilio_comercial = CASE WHEN 'domicilio_comercial' = ANY($13::text[]) THEN EXCLUDED.domicilio_comercial ELSE fiscal_profiles.domicilio_comercial END,
                  iibb_numero = CASE WHEN 'iibb_numero' = ANY($13::text[]) THEN EXCLUDED.iibb_numero ELSE fiscal_profiles.iibb_numero END,
                  inicio_actividades = CASE WHEN 'inicio_actividades' = ANY($13::text[]) THEN EXCLUDED.inicio_actividades ELSE fiscal_profiles.inicio_actividades END,
                  -- factura-a-b-responsable-inscripto (D9): ausente conserva. La
                  -- confirmación la pone el servidor cada vez que llega una
                  -- modalidad, aunque sea la misma (levanta el bloqueo 10234).
                  iva_rate_default = COALESCE($14::numeric, fiscal_profiles.iva_rate_default),
                  factura_a_modalidad = CASE WHEN 'factura_a_modalidad' = ANY($13::text[]) THEN EXCLUDED.factura_a_modalidad ELSE fiscal_profiles.factura_a_modalidad END,
                  factura_a_confirmada_at = CASE WHEN $15::text IS NOT NULL THEN now() ELSE fiscal_profiles.factura_a_confirmada_at END
            RETURNING *
            """,
            account_id,
            data.get("cuit"),
            data.get("iva_condition"),
            data.get("iibb_condition"),
            data.get("ambiente", "homologacion"),
            None,  # certificado_afip_path: sin entrada de usuario (D7)
            data.get("delegacion_autorizada"),
            data.get("razon_social"),
            data.get("nombre_fantasia"),
            data.get("domicilio_comercial"),
            data.get("iibb_numero"),
            data.get("inicio_actividades"),
            present,
            data.get("iva_rate_default"),
            data.get("factura_a_modalidad"),
        )
        return dict(row) if row else None
