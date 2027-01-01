"""v31-wsaa-ticket-cache, tarea 3.6 — la caché contra el Postgres LOCAL real
(`supabase start` con 20261105000001). Datos, claves y CUIT sintéticos.
"""
from __future__ import annotations

import contextlib
import datetime
import time

import pytest

from backend.repositories.platform_wsaa_ticket_repository import PlatformWsaaTicketRepository
from backend.services.fiscal.platform_ticket_cache import PlatformPostgresTicketCache
from backend.services.fiscal.ticket_cache_port import WsaaTicket
from backend.tests.integration_db import connect
from backend.tests.test_platform_ticket_cache import BOTH, SIGN, TOKEN, _provider

pytestmark = pytest.mark.integration

CUIT = "20000000001"  # sintético, sólo de este archivo
KEY = f"{CUIT}:wsfe:homologacion"
NOW = datetime.datetime.now(datetime.timezone.utc)


def _ticket(hours: float, suffix: str = "") -> WsaaTicket:
    return WsaaTicket(TOKEN + suffix, SIGN + suffix, NOW + datetime.timedelta(hours=hours))


@contextlib.asynccontextmanager
async def _cache():
    conn = await connect()

    async def clean():
        await conn.execute(
            "DELETE FROM public.platform_wsaa_tickets WHERE cuit_representante = $1", CUIT)

    try:
        await clean()
        yield conn, PlatformPostgresTicketCache(
            PlatformWsaaTicketRepository(conn), _provider(), BOTH)
    finally:
        await clean()
        await conn.close()


async def test_save_and_read_back_the_same_ticket():
    async with _cache() as (conn, cache):
        await cache.set(KEY, _ticket(10))

        assert await cache.get(KEY) == _ticket(10)
        stored = await conn.fetchval(
            "SELECT ticket_cifrado FROM public.platform_wsaa_tickets WHERE cuit_representante = $1",
            CUIT)
        assert TOKEN.encode() not in stored and SIGN.encode() not in stored


async def test_an_earlier_expiry_never_overwrites_a_later_one():
    async with _cache() as (_, cache):
        await cache.set(KEY, _ticket(10, "-tarde"))

        await cache.set(KEY, _ticket(5, "-temprano"))

        assert (await cache.get(KEY)).token == TOKEN + "-tarde"


@pytest.mark.parametrize("hours", [10, 11], ids=["igual", "posterior"])
async def test_an_equal_or_later_expiry_does_overwrite(hours):
    async with _cache() as (conn, cache):
        await cache.set(KEY, _ticket(10, "-viejo"))

        await cache.set(KEY, _ticket(hours, "-nuevo"))

        assert (await cache.get(KEY)).token == TOKEN + "-nuevo"
        assert await conn.fetchval(
            "SELECT count(*) FROM public.platform_wsaa_tickets WHERE cuit_representante = $1",
            CUIT) == 1


@pytest.mark.parametrize("operation", ["get", "set"])
async def test_a_query_cut_by_time_leaves_the_connection_usable(operation, caplog):
    """Otra sesión toma la tabla en exclusiva: la consulta se corta a los 2 s, la
    caché responde «sin ticket» y la MISMA conexión sigue sirviendo."""
    async with _cache() as (conn, cache):
        await cache.set(KEY, _ticket(10))
        blocker = await connect()
        try:
            async with blocker.transaction():
                await blocker.execute(
                    "LOCK TABLE public.platform_wsaa_tickets IN ACCESS EXCLUSIVE MODE")

                started = time.monotonic()
                if operation == "get":
                    assert await cache.get(KEY) is None
                else:
                    await cache.set(KEY, _ticket(11, "-tardio"))

                assert time.monotonic() - started < 4, "la cota de 2 s no cortó la consulta"
                assert await conn.fetchval("SELECT 1") == 1
        finally:
            await blocker.close()

        assert "TimeoutError" in caplog.text
        assert (await cache.get(KEY)).token == TOKEN
