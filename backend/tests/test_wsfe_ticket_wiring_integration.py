"""v31-wsaa-ticket-cache, tarea 5.5 — el tick completo, contra Postgres LOCAL real.

El endpoint real del cron, la factory, la firma de la TRA con un certificado
sintético, el repository y la tabla `platform_wsaa_tickets`; sólo ARCA (WSAA y
WSFEv1) es falso, al nivel de `_build_zeep_client`. Sin red.
"""
from __future__ import annotations

import contextlib
import datetime
from types import SimpleNamespace
from unittest.mock import patch

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import NameOID

from backend.core import database
from backend.core.config import settings
from backend.repositories import platform_wsaa_ticket_repository as repo_module
from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.services.fiscal import wsfe_adapter as wsfe_module
from backend.tests.test_factura_ab_integration import (
    _app,
    _document,
    _emit_path,
    _headers,
    _issuers,
)

pytestmark = pytest.mark.integration

PLATFORM_CUIT = "20000000001"  # sintético
SECRET = "relay-secret-de-test"


def _synthetic_credential() -> tuple[str, str]:
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "test-integracion")])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (
        x509.CertificateBuilder().subject_name(name).issuer_name(name)
        .public_key(key.public_key()).serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(days=1))
        .not_valid_after(now + datetime.timedelta(days=1))
        .sign(key, hashes.SHA256())
    )
    return (
        cert.public_bytes(serialization.Encoding.PEM).decode(),
        key.private_bytes(
            serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        ).decode(),
    )


CERT, KEY = _synthetic_credential()


class _Arca:
    def __init__(self):
        self.logins = 0
        self.numero = 100
        self.tokens: list[str] = []

    def _login(self, **_kwargs):
        self.logins += 1
        expires = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=12)
        return (
            f"<loginTicketResponse><header><expirationTime>{expires.isoformat()}</expirationTime>"
            f"</header><credentials><token>TOKEN-INTEGRACION-{self.logins:04d}-0123456789</token>"
            "<sign>SIGN-INTEGRACION-0123456789abcdef</sign></credentials></loginTicketResponse>"
        )

    def _ultimo(self, **_kwargs):
        return SimpleNamespace(Errors=None, CbteNro=self.numero)

    def _solicitar(self, **body):
        det = body["FeCAEReq"]["FeDetReq"]["FECAEDetRequest"][0]
        self.tokens.append(body["Auth"]["Token"])
        self.numero = det["CbteDesde"]
        answer = SimpleNamespace(
            Resultado="A", CAE="86250464989491", CAEFchVto="20271231",
            CbteDesde=det["CbteDesde"], CbteFch=det["CbteFch"], Observaciones=None,
        )
        return SimpleNamespace(FeDetResp=SimpleNamespace(FECAEDetResponse=[answer]))

    def build(self, _url: str):
        return SimpleNamespace(service=SimpleNamespace(
            loginCms=self._login,
            FECompUltimoAutorizado=self._ultimo,
            FECAESolicitar=self._solicitar,
        ))


class _Pending:
    """Comprobantes pendientes de dos cuentas distintas + el endpoint del cron."""

    def __init__(self, issuers, arca, http):
        self.issuers, self.arca, self.http = issuers, arca, http
        self.ids: list[str] = []

    async def emit(self, position: int) -> str:
        issuer = self.issuers[position]
        order = await issuer.sale(None, (await issuer.product(None), "100"))
        response = await self.http.post(
            _emit_path(order), headers=_headers(issuer.user_id, issuer.account_id))
        assert response.status_code == 200, response.text
        document_id = response.json()["fiscal_document_id"]
        self.ids.append(document_id)
        return document_id

    async def tick(self) -> None:
        response = await self.http.post(
            "/fiscal/documents/process-pending-cron",
            headers={"Authorization": f"Bearer {SECRET}"},
        )
        assert response.status_code == 200, response.text

    async def assert_authorized(self, position: int, document_id: str) -> None:
        document = await _document(self.issuers[position].conn, document_id)
        assert document["status"] == "authorized", document["last_error"]
        assert document["attempts"] == 0

    async def rows(self) -> list:
        return await self.issuers[0].conn.fetch(
            "SELECT ambiente, updated_at, expires_at, ticket_cifrado "
            "FROM public.platform_wsaa_tickets WHERE cuit_representante = $1", PLATFORM_CUIT)


@contextlib.asynccontextmanager
async def _relay(ambiente: str = "homologacion"):
    arca = _Arca()
    list_pending = FiscalDocumentRepository.list_pending_all
    async with _issuers("monotributista", "monotributista") as issuers:
        conn = issuers[0].conn
        clean = "DELETE FROM public.platform_wsaa_tickets WHERE cuit_representante = $1"
        await conn.execute(clean, PLATFORM_CUIT)
        for issuer in issuers:
            await conn.execute(
                "UPDATE public.fiscal_profiles SET ambiente = $2 WHERE account_id = $1",
                issuer.account_id, ambiente)
        try:
            async with _app() as http:
                pending = _Pending(issuers, arca, http)

                async def only_mine(repo, limit=50):
                    # El stack local es compartido: el tick no toca pendientes ajenos.
                    docs = await list_pending(repo, limit=1000)
                    return [d for d in docs if str(d["id"]) in pending.ids]

                credential = {
                    f"afip_platform_{part}{suffix}": value
                    for suffix in ("", "_homo")
                    for part, value in (("cert", CERT), ("key", KEY), ("cuit", PLATFORM_CUIT))
                }
                with contextlib.ExitStack() as patches:
                    for name, value in {**credential, "relay_secret": SECRET}.items():
                        patches.enter_context(patch.object(settings, name, value))
                    patches.enter_context(patch.object(wsfe_module, "_build_zeep_client", arca.build))
                    patches.enter_context(patch.object(
                        FiscalDocumentRepository, "list_pending_all", only_mine))
                    yield pending
        finally:
            await conn.execute(clean, PLATFORM_CUIT)


async def test_two_accounts_in_one_tick_log_in_once():
    async with _relay() as relay:
        first, second = await relay.emit(0), await relay.emit(1)

        await relay.tick()

        await relay.assert_authorized(0, first)
        await relay.assert_authorized(1, second)
        assert relay.arca.logins == 1
        assert len(set(relay.arca.tokens)) == 1
        (row,) = await relay.rows()
        assert row["ambiente"] == "homologacion"
        assert b"TOKEN-INTEGRACION" not in row["ticket_cifrado"]


async def test_the_ticket_survives_between_ticks():
    async with _relay() as relay:
        first = await relay.emit(0)
        await relay.tick()
        (before,) = await relay.rows()
        second = await relay.emit(1)

        await relay.tick()

        await relay.assert_authorized(0, first)
        await relay.assert_authorized(1, second)
        assert relay.arca.logins == 1
        (after,) = await relay.rows()
        assert after["updated_at"] == before["updated_at"]


async def test_production_stays_as_before_with_one_login_per_document_and_no_row():
    async with _relay("produccion") as relay:
        first, second = await relay.emit(0), await relay.emit(1)

        await relay.tick()

        await relay.assert_authorized(0, first)
        await relay.assert_authorized(1, second)
        assert relay.arca.logins == 2
        assert await relay.rows() == []


async def test_the_emergency_switch_logs_in_every_time():
    async with _relay() as relay:
        with patch.object(settings, "afip_ta_cache_ambientes", "ninguno"):
            first, second = await relay.emit(0), await relay.emit(1)
            await relay.tick()

        await relay.assert_authorized(0, first)
        await relay.assert_authorized(1, second)
        assert relay.arca.logins == 2
        assert await relay.rows() == []


async def test_a_database_without_the_new_column_still_authorizes(caplog):
    """D13: backend nuevo, base vieja. Se reescribe el nombre de la columna en el
    SQL del repository (sin DDL: el stack es compartido), así el error es el real
    de Postgres sobre la misma conexión del relay."""
    real_fetch = repo_module.PlatformWsaaTicketRepository

    class _OldSchema:
        def __init__(self, conn):
            self.conn = conn

        async def fetchrow(self, query, *args, **kwargs):
            return await self.conn.fetchrow(
                query.replace("ticket_cifrado", "columna_inexistente"), *args, **kwargs)

        async def execute(self, query, *args, **kwargs):
            return await self.conn.execute(
                query.replace("ticket_cifrado", "columna_inexistente"), *args, **kwargs)

    original_init = real_fetch.__init__

    async with _relay() as relay:
        first, second = await relay.emit(0), await relay.emit(1)
        with patch.object(
            real_fetch, "__init__",
            lambda self, conn: original_init(self, _OldSchema(conn)),
        ):
            await relay.tick()

        await relay.assert_authorized(0, first)
        await relay.assert_authorized(1, second)
        assert relay.arca.logins == 2
        assert await relay.rows() == []
        assert "UndefinedColumnError" in caplog.text
