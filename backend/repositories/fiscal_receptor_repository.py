"""
receptor-cuit-padron-arca — acceso a lo que la app sabe de un CUIT de receptor
(`fiscal_receptor_checks`). La escritura es siempre una función de la base.
"""
from __future__ import annotations

import uuid

from backend.repositories.base import BaseRepository


class FiscalReceptorRepository(BaseRepository):
    async def confirm_receptor_cuit(self, client_id: uuid.UUID) -> None:
        """`rpc_confirm_receptor_cuit` resuelve la cuenta, el CUIT (de la ficha),
        el ambiente (del perfil), quién confirma y cuándo: acá viaja sólo el
        cliente."""
        await self._conn.fetchval("SELECT public.rpc_confirm_receptor_cuit($1)", client_id)
