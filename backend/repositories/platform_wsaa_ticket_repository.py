"""v31-wsaa-ticket-cache — acceso a `public.platform_wsaa_tickets` (D3).

Sólo bytes cifrados: este módulo no sabe qué contienen. La tabla no tiene
privilegios para ningún rol salvo su dueño, así que sólo funciona con la
conexión de servicio (`get_service_conn`), nunca con la del request.

Cada consulta lleva una cota de tiempo (D8): la conexión se comparte con el
relay.
"""
from __future__ import annotations

import datetime

import asyncpg

CACHE_QUERY_TIMEOUT_SECONDS = 2


class PlatformWsaaTicketRepository:
    def __init__(self, conn: asyncpg.Connection) -> None:
        self.conn = conn

    async def fetch(
        self, ambiente: str, servicio: str, cuit: str,
    ) -> tuple[bytes, datetime.datetime] | None:
        """(ticket_cifrado, expires_at) de la fila, o None."""
        row = await self.conn.fetchrow(
            """
            SELECT ticket_cifrado, expires_at
              FROM public.platform_wsaa_tickets
             WHERE ambiente = $1 AND servicio = $2 AND cuit_representante = $3
            """,
            ambiente, servicio, cuit,
            timeout=CACHE_QUERY_TIMEOUT_SECONDS,
        )
        if row is None:
            return None
        return bytes(row["ticket_cifrado"]), row["expires_at"]

    async def save(
        self,
        ambiente: str,
        servicio: str,
        cuit: str,
        ticket_cifrado: bytes,
        expires_at: datetime.datetime,
    ) -> None:
        """Inserta o pisa la fila. Gana el vencimiento más tardío (D9)."""
        await self.conn.execute(
            """
            INSERT INTO public.platform_wsaa_tickets AS t
                   (ambiente, servicio, cuit_representante, ticket_cifrado, expires_at, updated_at)
            VALUES ($1, $2, $3, $4, $5, now())
            ON CONFLICT (ambiente, servicio, cuit_representante) DO UPDATE
               SET ticket_cifrado = EXCLUDED.ticket_cifrado,
                   expires_at     = EXCLUDED.expires_at,
                   updated_at     = now()
             WHERE EXCLUDED.expires_at >= t.expires_at
            """,
            ambiente, servicio, cuit, ticket_cifrado, expires_at,
            timeout=CACHE_QUERY_TIMEOUT_SECONDS,
        )
