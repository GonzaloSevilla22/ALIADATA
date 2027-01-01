"""
v21-wsfe-production-hardening — TicketCache port (D5).
v31-wsaa-ticket-cache — el puerto pasa a ser asíncrono (D3).

El Ticket de Acceso (TA) de WSAA dura ~12 h, y WSAA rechaza un nuevo loginCms
dentro de un lapso (10 min en homologación, 2 en producción, modificables sin
aviso). La caché DEBE sobrevivir entre invocaciones del relay.

La implementación concreta vive en platform_ticket_cache.py. La política
(cuándo un ticket sirve y cuándo se renueva) es del adapter, no de la caché.

Cache key: "{cuit_del_representante}:wsfe:{ambiente}".
"""
from __future__ import annotations

import datetime
from abc import ABC, abstractmethod
from dataclasses import dataclass, field


@dataclass(frozen=True)
class WsaaTicket:
    """Un TA de WSAA. `token` y `sign` nunca aparecen en repr/str (D12)."""

    token: str = field(repr=False)
    sign: str = field(repr=False)
    expires_at: datetime.datetime


class TicketCache(ABC):
    """Puerto de la caché del TA.

    Contrato de las implementaciones: ni `get` ni `set` levantan. Un fallo de la
    caché es «sin ticket» (D8) y el adapter ingresa a WSAA como sin caché.
    """

    @abstractmethod
    async def get(self, key: str) -> WsaaTicket | None:
        """El ticket guardado para la key, vigente o no, o None."""
        ...

    @abstractmethod
    async def set(self, key: str, ticket: WsaaTicket) -> None:
        """Guardar el ticket."""
        ...
