"""
C-27 v21-fiscal-profile — FiscalProfileRepository.

Acceso a datos de fiscal_profiles vía JWT-passthrough (NUNCA service_role).
fiscal-config-rol-guard (D11): el guardado es `rpc_upsert_fiscal_profile`, que resuelve la
cuenta activa, exige dueño o administrador y escribe sólo las claves del pedido.

Design ref: D9 (RLS por account_id), D1 (1:1 con accounts)
"""
from __future__ import annotations

import datetime
import json
import uuid
from decimal import Decimal

from backend.repositories.base import BaseRepository


def _json_value(value: object) -> object:
    """Fechas como `AAAA-MM-DD` y decimales como número: la función rechaza el texto."""
    if isinstance(value, Decimal):
        return float(value)
    if isinstance(value, datetime.date):
        return value.isoformat()
    raise TypeError(f"{type(value).__name__} no viaja en el perfil fiscal")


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
                       AND fd.ambiente = fp.ambiente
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

    async def upsert(self, account_id: str | uuid.UUID, data: dict) -> dict:
        """Crea o actualiza el perfil de la cuenta activa con las claves de `data`.

        Una clave ausente conserva el valor; `None` lo borra. La función no recibe
        la cuenta: la resuelve del token. Si la fila guardada es de otra que
        `account_id`, se falla para que la transacción del request se revierta.
        """
        raw = await self._conn.fetchval(
            "SELECT public.rpc_upsert_fiscal_profile($1::jsonb)",
            json.dumps(data, default=_json_value),
        )
        # parse_float: `iva_rate_default` conserva la escala de la columna.
        row = json.loads(raw, parse_float=Decimal)
        if uuid.UUID(row["account_id"]) != uuid.UUID(str(account_id)):
            raise RuntimeError("fiscal_profile_account_mismatch")
        return row
