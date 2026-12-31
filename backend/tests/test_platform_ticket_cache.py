"""v31-wsaa-ticket-cache, Entrega B (grupo 3) — el ticket, su cifrado y la caché.

Claves privadas sintéticas generadas en el test; CUIT sintéticos; token y sign
con valores centinela.
"""
from __future__ import annotations

import asyncio
import datetime
import logging
from unittest.mock import AsyncMock, MagicMock

import asyncpg
import pytest
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa

from backend.repositories.platform_wsaa_ticket_repository import (
    CACHE_QUERY_TIMEOUT_SECONDS,
    PlatformWsaaTicketRepository,
)
from backend.services.fiscal.platform_credential_provider import PlatformCredentialProvider
from backend.services.fiscal.platform_ticket_cache import (
    PlatformPostgresTicketCache,
    TicketIlegibleError,
    ambientes_habilitados,
    decrypt_ticket,
    encrypt_ticket,
)
from backend.services.fiscal.ticket_cache_port import TicketCache, WsaaTicket

TOKEN = "TOKEN-CENTINELA-0123456789abcdef0123456789"
SIGN = "SIGN-CENTINELA-fedcba9876543210fedcba9876"
CUIT = "20422662457"
CUIT_CON_GUIONES = "20-42266245-7"
BOTH = frozenset({"homologacion", "produccion"})


def _pem() -> str:
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    return key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    ).decode()


KEY_A = _pem()
KEY_B = _pem()


def _expires(hours: float = 12) -> datetime.datetime:
    return datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=hours)


def _ticket(hours: float = 12) -> WsaaTicket:
    return WsaaTicket(token=TOKEN, sign=SIGN, expires_at=_expires(hours))


def _identity(**changes) -> dict:
    return {"ambiente": "homologacion", "servicio": "wsfe", "cuit": CUIT, **changes}


def _provider(key_homo: str = KEY_A, key_prod: str = KEY_B) -> PlatformCredentialProvider:
    settings = MagicMock(
        afip_platform_cert="c", afip_platform_key=key_prod, afip_platform_cuit=CUIT,
        afip_platform_cert_homo="c", afip_platform_key_homo=key_homo, afip_platform_cuit_homo=CUIT,
    )
    return PlatformCredentialProvider(settings=settings)


class FakeRepo:
    """Doble del repository: una fila por (ambiente, servicio, cuit)."""

    def __init__(self, error: BaseException | None = None):
        self.rows: dict[tuple, tuple[bytes, datetime.datetime]] = {}
        self.error = error
        self.calls: list[str] = []

    async def fetch(self, ambiente, servicio, cuit):
        self.calls.append("fetch")
        if self.error is not None:
            raise self.error
        return self.rows.get((ambiente, servicio, cuit))

    async def save(self, ambiente, servicio, cuit, ticket_cifrado, expires_at):
        self.calls.append("save")
        if self.error is not None:
            raise self.error
        self.rows[(ambiente, servicio, cuit)] = (ticket_cifrado, expires_at)


def _cache(repo: FakeRepo, *, ambientes=BOTH, provider=None) -> PlatformPostgresTicketCache:
    return PlatformPostgresTicketCache(repo, provider or _provider(), ambientes)


# ── 3.2 — el ticket no se muestra ────────────────────────────────────────────

class TestWsaaTicket:
    def test_repr_and_str_hide_token_and_sign(self):
        ticket = _ticket()

        rendered = f"{ticket!r} {ticket}"

        assert TOKEN not in rendered and SIGN not in rendered
        assert "expires_at" in rendered

    def test_is_immutable(self):
        with pytest.raises(Exception):
            _ticket().token = "otro"  # type: ignore[misc]

    def test_port_is_asynchronous(self):
        assert asyncio.iscoroutinefunction(TicketCache.get)
        assert asyncio.iscoroutinefunction(TicketCache.set)


# ── 3.3 — cifrado ────────────────────────────────────────────────────────────

class TestEncryption:
    def test_round_trip(self):
        ticket = _ticket()

        blob = encrypt_ticket(ticket, KEY_A.encode(), **_identity())

        assert decrypt_ticket(blob, KEY_A.encode(), **_identity()) == ticket
        assert TOKEN.encode() not in blob and SIGN.encode() not in blob

    def test_two_saves_of_the_same_ticket_give_different_bytes(self):
        ticket = _ticket()

        first = encrypt_ticket(ticket, KEY_A.encode(), **_identity())
        second = encrypt_ticket(ticket, KEY_A.encode(), **_identity())

        assert first != second

    @pytest.mark.parametrize(
        "changes", [{"ambiente": "produccion"}, {"servicio": "otro"}, {"cuit": "20111111112"}],
        ids=["otro_ambiente", "otro_servicio", "otro_cuit"],
    )
    def test_another_identity_cannot_decrypt(self, changes):
        blob = encrypt_ticket(_ticket(), KEY_A.encode(), **_identity())

        with pytest.raises(TicketIlegibleError):
            decrypt_ticket(blob, KEY_A.encode(), **_identity(**changes))

    def test_another_private_key_cannot_decrypt(self):
        blob = encrypt_ticket(_ticket(), KEY_A.encode(), **_identity())

        with pytest.raises(TicketIlegibleError):
            decrypt_ticket(blob, KEY_B.encode(), **_identity())

    @pytest.mark.parametrize("position", [1, 14, -1], ids=["nonce", "cuerpo", "tag"])
    def test_one_altered_byte_cannot_decrypt(self, position):
        blob = bytearray(encrypt_ticket(_ticket(), KEY_A.encode(), **_identity()))
        blob[position] ^= 0x01

        with pytest.raises(TicketIlegibleError):
            decrypt_ticket(bytes(blob), KEY_A.encode(), **_identity())

    @pytest.mark.parametrize("blob", [b"", b"\x01", b"\x02" + b"x" * 80])
    def test_unknown_version_or_truncated_is_unreadable(self, blob):
        with pytest.raises(TicketIlegibleError):
            decrypt_ticket(blob, KEY_A.encode(), **_identity())

    def test_key_representation_does_not_matter(self):
        """La clave sale del DER normalizado: un PEM PKCS1 de la misma clave sirve."""
        key = serialization.load_pem_private_key(KEY_A.encode(), password=None)
        pkcs1 = key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.TraditionalOpenSSL,
            serialization.NoEncryption(),
        )
        blob = encrypt_ticket(_ticket(), KEY_A.encode(), **_identity())

        assert decrypt_ticket(blob, pkcs1, **_identity()).token == TOKEN

    async def test_column_expiry_different_from_the_encrypted_one_is_unreadable(self):
        repo = FakeRepo()
        cache = _cache(repo)
        await cache.set(f"{CUIT}:wsfe:homologacion", _ticket())
        row_key = ("homologacion", "wsfe", CUIT)
        blob, expires_at = repo.rows[row_key]
        repo.rows[row_key] = (blob, expires_at + datetime.timedelta(seconds=1))

        assert await cache.get(f"{CUIT}:wsfe:homologacion") is None


# ── 3.4 — la caché falla abierta y respeta los ambientes ─────────────────────

class TestCache:
    async def test_round_trip_through_the_repository(self):
        repo = FakeRepo()
        ticket = _ticket()
        await _cache(repo).set(f"{CUIT}:wsfe:homologacion", ticket)

        assert await _cache(repo).get(f"{CUIT}:wsfe:homologacion") == ticket
        assert TOKEN.encode() not in repo.rows[("homologacion", "wsfe", CUIT)][0]

    async def test_no_row_is_no_ticket(self):
        assert await _cache(FakeRepo()).get(f"{CUIT}:wsfe:homologacion") is None

    async def test_disabled_environment_never_touches_the_database(self):
        repo = FakeRepo()
        cache = _cache(repo, ambientes=frozenset({"homologacion"}))

        await cache.set(f"{CUIT}:wsfe:produccion", _ticket())
        found = await cache.get(f"{CUIT}:wsfe:produccion")

        assert found is None
        assert repo.calls == []

    async def test_cuit_with_dashes_uses_the_same_row(self):
        repo = FakeRepo()
        cache = _cache(repo)
        ticket = _ticket()

        await cache.set(f"{CUIT_CON_GUIONES}:wsfe:homologacion", ticket)

        assert list(repo.rows) == [("homologacion", "wsfe", CUIT)]
        assert await cache.get(f"{CUIT}:wsfe:homologacion") == ticket

    async def test_each_environment_encrypts_with_its_own_key(self):
        repo = FakeRepo()
        cache = _cache(repo)
        await cache.set(f"{CUIT}:wsfe:homologacion", _ticket())
        # La fila copiada al otro ambiente no autentica.
        repo.rows[("produccion", "wsfe", CUIT)] = repo.rows[("homologacion", "wsfe", CUIT)]

        assert await cache.get(f"{CUIT}:wsfe:produccion") is None

    async def test_rotated_private_key_makes_the_saved_ticket_unreadable(self):
        repo = FakeRepo()
        await _cache(repo).set(f"{CUIT}:wsfe:homologacion", _ticket())

        rotated = _cache(repo, provider=_provider(key_homo=_pem()))

        assert await rotated.get(f"{CUIT}:wsfe:homologacion") is None

    @pytest.mark.parametrize(
        "error",
        [
            asyncpg.UndefinedTableError(f"relation does not exist {TOKEN}"),
            asyncpg.UndefinedColumnError(f"column does not exist {TOKEN}"),
            asyncpg.InsufficientPrivilegeError(f"permission denied {TOKEN}"),
            asyncio.TimeoutError(),
            OSError(f"connection reset {TOKEN}"),
        ],
        ids=["sin_tabla", "sin_columna", "sin_privilegio", "demora", "conexion"],
    )
    async def test_database_failures_are_no_ticket_and_never_raise(self, error, caplog):
        cache = _cache(FakeRepo(error=error))

        with caplog.at_level(logging.DEBUG):
            found = await cache.get(f"{CUIT}:wsfe:homologacion")
            await cache.set(f"{CUIT}:wsfe:homologacion", _ticket())

        assert found is None
        assert type(error).__name__ in caplog.text
        assert TOKEN not in caplog.text and SIGN not in caplog.text

    async def test_unreadable_row_is_no_ticket_and_logs_without_secrets(self, caplog):
        repo = FakeRepo()
        repo.rows[("homologacion", "wsfe", CUIT)] = (b"basura", _expires())

        with caplog.at_level(logging.DEBUG):
            found = await _cache(repo).get(f"{CUIT}:wsfe:homologacion")

        assert found is None
        assert "TicketIlegibleError" in caplog.text

    async def test_missing_credential_is_no_ticket(self):
        cache = _cache(FakeRepo(), provider=_provider(key_homo=""))

        await cache.set(f"{CUIT}:wsfe:homologacion", _ticket())

        assert await cache.get(f"{CUIT}:wsfe:homologacion") is None

    @pytest.mark.parametrize("key", ["", "sin-formato", "123:wsfe:homologacion"])
    async def test_malformed_key_never_raises(self, key):
        repo = FakeRepo()

        await _cache(repo).set(key, _ticket())

        assert await _cache(repo).get(key) is None
        assert repo.calls == []


# ── 5.2 — el ajuste de ambientes ─────────────────────────────────────────────

class TestAmbientesHabilitados:
    @pytest.mark.parametrize(
        ("raw", "expected"),
        [
            ("homologacion", {"homologacion"}),
            (" Homologacion , produccion ", {"homologacion", "produccion"}),
            ("ninguno", set()),
            ("homologacion,ninguno", set()),
            ("", set()),
        ],
    )
    def test_parses_the_list(self, raw, expected, caplog):
        with caplog.at_level(logging.WARNING):
            assert ambientes_habilitados(raw) == frozenset(expected)
        assert caplog.records == []

    @pytest.mark.parametrize(
        ("raw", "expected"),
        [("testing", set()), ("homologacion,produccion2", {"homologacion"}), ("all", set())],
    )
    def test_unknown_names_enable_nothing_and_warn(self, raw, expected, caplog):
        with caplog.at_level(logging.WARNING):
            assert ambientes_habilitados(raw) == frozenset(expected)
        assert any(r.levelno == logging.WARNING for r in caplog.records)


# ── Repository ───────────────────────────────────────────────────────────────

class TestRepository:
    def test_timeout_bound_is_two_seconds(self):
        assert CACHE_QUERY_TIMEOUT_SECONDS == 2

    async def test_fetch_is_schema_qualified_and_bounded(self):
        conn = MagicMock()
        expires = _expires()
        conn.fetchrow = AsyncMock(return_value={"ticket_cifrado": b"x", "expires_at": expires})

        row = await PlatformWsaaTicketRepository(conn).fetch("homologacion", "wsfe", CUIT)

        assert row == (b"x", expires)
        query, *args = conn.fetchrow.await_args.args
        assert "public.platform_wsaa_tickets" in query
        assert args == ["homologacion", "wsfe", CUIT]
        assert conn.fetchrow.await_args.kwargs == {"timeout": CACHE_QUERY_TIMEOUT_SECONDS}

    async def test_fetch_without_row(self):
        conn = MagicMock()
        conn.fetchrow = AsyncMock(return_value=None)

        assert await PlatformWsaaTicketRepository(conn).fetch("homologacion", "wsfe", CUIT) is None

    async def test_save_is_an_upsert_bounded_that_never_deletes(self):
        conn = MagicMock()
        conn.execute = AsyncMock()
        expires = _expires()

        await PlatformWsaaTicketRepository(conn).save("homologacion", "wsfe", CUIT, b"x", expires)

        query, *args = conn.execute.await_args.args
        assert "INSERT INTO public.platform_wsaa_tickets" in query
        assert "ON CONFLICT (ambiente, servicio, cuit_representante)" in query
        assert "DELETE" not in query.upper()
        assert args == ["homologacion", "wsfe", CUIT, b"x", expires]
        assert conn.execute.await_args.kwargs == {"timeout": CACHE_QUERY_TIMEOUT_SECONDS}
