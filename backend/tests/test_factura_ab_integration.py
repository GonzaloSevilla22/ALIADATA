"""
factura-a-b-responsable-inscripto, entrega A2 (tareas 4.2 y 5.7) — integración
contra el Postgres LOCAL real (`supabase start` con 20261098000001 aplicada).

Vista previa y emisión A y B por HTTP, con la app real y las dos palancas de
tenencia de producción encendidas (transacción por request y rol
`authenticated`); paridad del resolver de tipo con la base; y el relay contra un
ARCA falso que aplica las validaciones 10018, 10022, 10023, 10048, 10051 y
10061. Datos y CUIT sintéticos.
"""
from __future__ import annotations

import contextlib
import io
import json
import re
import uuid
from decimal import Decimal
from unittest.mock import AsyncMock, MagicMock, patch

import asyncpg
import pytest
from httpx import ASGITransport, AsyncClient

from backend.core import database
from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.repositories.fiscal_profile_repository import FiscalProfileRepository
from backend.services.fiscal import wsfe_adapter as wsfe_module
from backend.services.fiscal.cae_relay_processor import CAERelayProcessor
from backend.services.fiscal.invoice_type_resolver import resolve_invoice_type
from backend.services.fiscal.receptor_condition import RECEPTOR_CONDITIONS as CATALOG
from backend.services.fiscal.wsfe_adapter import WSFEAdapter
from backend.services.receipts import _format_amount
from backend.tests.conftest import TEST_SECRET, make_token
from backend.tests.integration_db import (
    assert_local_dsn,
    cleanup_account,
    connect,
    seed_account,
    set_claims,
)

pytestmark = pytest.mark.integration

ISSUER_CONDITIONS = ("responsable_inscripto", "monotributista", "exento", "consumidor_final")
RECEPTOR_CONDITIONS = (*CATALOG, None)
# CUITs sintéticos (allow-list de test_fixtures_sin_cuit_real.py).
ISSUER_CUITS = {
    "responsable_inscripto": "30000000007", "monotributista": "20111111112",
    "exento": "20123456786", "consumidor_final": "20055361682",
}
CLIENT_CUIT = "30712345671"
# fiscal-config-rol-guard: quién factura (`CAN_INVOICE`) y qué roles de carga quedan afuera.
INVOICING_ROLES = ("owner", "admin", "seller", "cashier")
NON_INVOICING_ROLES = ("stock", "purchases", "accountant", "viewer")


class Issuer:
    """Una cuenta emisora: perfil fiscal, punto de venta, stock y clientes."""

    def __init__(self, conn: asyncpg.Connection) -> None:
        self.conn = conn
        self.user_id: uuid.UUID
        self.account_id: uuid.UUID
        self.branch_id: uuid.UUID
        self.pv_id: uuid.UUID
        self.members: dict[str, uuid.UUID] = {}

    @classmethod
    async def create(cls, conn, condition: str, *, cuit: str | None = None,
                     ambiente: str = "homologacion") -> "Issuer":
        self = cls(conn)
        self.user_id, self.account_id = await seed_account(conn, "fab")
        self.branch_id = await conn.fetchval("SELECT public.c26_default_branch($1)", self.account_id)
        profile_id = await conn.fetchval(
            "INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente, "
            "factura_a_modalidad, factura_a_confirmada_at) "
            "VALUES ($1, $2, $3, $4, 'sin_leyenda', now()) RETURNING id",
            self.account_id, cuit or ISSUER_CUITS[condition], condition, ambiente,
        )
        self.pv_id = await conn.fetchval(
            "INSERT INTO public.points_of_sale (account_id, fiscal_profile_id, numero) "
            "VALUES ($1, $2, $3) RETURNING id",
            self.account_id, profile_id, 1 + uuid.uuid4().int % 9000,
        )
        return self

    async def client(self, condition: str | None, tax_id: str | None,
                     address: str | None = "Calle Integración 123") -> uuid.UUID:
        return await self.conn.fetchval(
            "INSERT INTO public.clients (user_id, account_id, name, legal_name, tax_id, "
            "iva_condition, fiscal_address) VALUES ($1, $2, 'Cliente Integ', 'Cliente Integ SA', "
            "$3, $4, $5) RETURNING id",
            self.user_id, self.account_id, tax_id, condition, address,
        )

    async def product(self, iva_rate: str | None) -> uuid.UUID:
        product_id = await self.conn.fetchval(
            "INSERT INTO public.products (user_id, account_id, name, cost, price, iva_rate) "
            "VALUES ($1, $2, '__fab_integ', 1, 10, $3) RETURNING id",
            self.user_id, self.account_id, None if iva_rate is None else Decimal(iva_rate),
        )
        await self.conn.execute(
            "SELECT public.c21_apply_branch_stock_delta($1, $2, $3, 1000)",
            self.account_id, product_id, self.branch_id,
        )
        return product_id

    async def sale(self, client_id, *lines: tuple[uuid.UUID, str]) -> uuid.UUID:
        """Venta confirmada por el camino real del POS; devuelve la orden."""
        items = [
            {"product_id": str(product), "quantity": 1, "price": float(price),
             "subtotal": float(price)}
            for product, price in lines
        ]
        async with self.conn.transaction():
            await set_claims(self.conn, self.user_id)
            raw = await self.conn.fetchval(
                "SELECT public.rpc_quick_sale($1, $2, $3::jsonb, 'other', NULL, NULL, NULL, $4)",
                f"fab-{uuid.uuid4()}", client_id, json.dumps(items), self.branch_id,
            )
        return uuid.UUID(json.loads(raw)["sales_order_id"])

    async def member(self, role: str) -> uuid.UUID:
        """Usuario con exactamente ese rol en la cuenta emisora."""
        if role == "owner":
            return self.user_id
        if role not in self.members:
            user_id, _ = await seed_account(self.conn, f"fab-{role}")
            member_id = await self.conn.fetchval(
                "INSERT INTO public.account_members (account_id, user_id, role) "
                "VALUES ($1, $2, 'member') RETURNING id", self.account_id, user_id,
            )
            await self.conn.execute(
                "DELETE FROM public.account_member_roles WHERE member_id = $1", member_id)
            await self.conn.execute(
                "INSERT INTO public.account_member_roles (account_id, member_id, role) "
                "VALUES ($1, $2, $3)", self.account_id, member_id, role,
            )
            self.members[role] = user_id
        return self.members[role]

    async def set_ambiente(self, ambiente: str) -> None:
        await self.conn.execute(
            "UPDATE public.fiscal_profiles SET ambiente = $2 WHERE account_id = $1",
            self.account_id, ambiente)

    async def marks(self) -> tuple[int, int]:
        """(comprobantes, números reservados) — lo que un rechazo no puede tocar."""
        return (
            await self.conn.fetchval(
                "SELECT count(*) FROM public.fiscal_documents WHERE account_id = $1",
                self.account_id),
            await self.conn.fetchval(
                "SELECT COALESCE(sum(last_number), 0) FROM public.document_sequences "
                "WHERE point_of_sale_id = $1", self.pv_id),
        )

    async def cleanup(self) -> None:
        for user_id in self.members.values():
            own = await self.conn.fetchval(
                "SELECT account_id FROM public.account_members WHERE user_id = $1 "
                "AND account_id <> $2 LIMIT 1", user_id, self.account_id)
            if own is not None:
                await cleanup_account(self.conn, user_id, own)
        await cleanup_account(
            self.conn, self.user_id, self.account_id,
            before=(("DELETE FROM public.document_sequences WHERE point_of_sale_id = $1",
                     (self.pv_id,)),),
        )
        await self.conn.execute(
            "DELETE FROM auth.users WHERE id = ANY($1::uuid[])",
            [self.user_id, *self.members.values()])


@contextlib.asynccontextmanager
async def _issuers(*conditions: str):
    conn = await connect()
    created: list[Issuer] = []
    try:
        for position, condition in enumerate(conditions):
            # Dos emisores de la misma condición necesitan CUIT distintos.
            cuit = "20422662457" if condition in conditions[:position] else None
            issuer = await Issuer.create(conn, condition, cuit=cuit)
            created.append(issuer)
        yield created
    finally:
        for issuer in created:
            await issuer.cleanup()
        await conn.close()


@contextlib.asynccontextmanager
async def _app():
    """La app real sobre un pool local, con las palancas de tenencia de prod."""
    from backend.main import app

    pool = await asyncpg.create_pool(assert_local_dsn(), min_size=1, max_size=3)
    try:
        with patch("backend.core.auth.settings") as auth_settings, \
                patch.object(database, "pool", pool), \
                patch.object(database.settings, "tenancy_tx_scope_enabled", True), \
                patch.object(database.settings, "tenancy_rls_role_enabled", True):
            auth_settings.supabase_url = ""
            auth_settings.supabase_jwt_secret = TEST_SECRET
            auth_settings.auth_allow_hs256_fallback = True
            async with AsyncClient(
                transport=ASGITransport(app=app), base_url="http://test"
            ) as client:
                yield client
    finally:
        await pool.close()


def _headers(user_id: uuid.UUID, account_id: uuid.UUID) -> dict:
    token = make_token({
        "sub": str(user_id), "role": "user",
        "app_metadata": {"account_id": str(account_id)},
    })
    return {"Authorization": f"Bearer {token}"}


def _preview_path(order_id) -> str:
    return f"/sales-orders/{order_id}/invoice-preview"


def _emit_path(order_id) -> str:
    return f"/sales-orders/{order_id}/emit-invoice"


async def _document(conn, document_id: str) -> asyncpg.Record:
    return await conn.fetchrow("SELECT * FROM public.fiscal_documents WHERE id = $1", document_id)


# ── 4.2 — El resolver y la base deciden igual ────────────────────────────────

async def test_resolver_matches_the_database_for_every_combination():
    async with _issuers(*ISSUER_CONDITIONS) as issuers:
        compared = 0
        for issuer, condition in zip(issuers, ISSUER_CONDITIONS):
            product = await issuer.product("21")
            for receptor in RECEPTOR_CONDITIONS:
                client_id = await issuer.client(
                    receptor, None if receptor is None else CLIENT_CUIT)
                order = await issuer.sale(client_id, (product, "121"))
                async with issuer.conn.transaction():
                    await set_claims(issuer.conn, issuer.user_id)
                    if condition == "responsable_inscripto":
                        raw = await issuer.conn.fetchval(
                            "SELECT public.rpc_preview_sale_invoice($1)", order)
                    else:
                        raw = await issuer.conn.fetchval(
                            "SELECT public.rpc_emit_sale_invoice($1)", order)

                expected = resolve_invoice_type(condition, receptor).value
                assert json.loads(raw)["comprobante_type"] == expected, (condition, receptor)
                compared += 1

        assert compared == len(ISSUER_CONDITIONS) * len(RECEPTOR_CONDITIONS)


# ── 5.7 — Vista previa y emisión A y B por HTTP ──────────────────────────────

# 11.2: producción está abierta; lo mismo tiene que pasar en los dos ambientes.
@pytest.mark.parametrize("ambiente", ["homologacion", "produccion"])
@pytest.mark.parametrize(
    ("condition", "tax_id", "comprobante_type"),
    [("responsable_inscripto", CLIENT_CUIT, "factura_a"),
     ("consumidor_final", "30111222", "factura_b")],
)
async def test_preview_and_emission_agree(condition, tax_id, comprobante_type, ambiente):
    async with _issuers("responsable_inscripto") as (issuer,):
        await issuer.set_ambiente(ambiente)
        order = await issuer.sale(
            await issuer.client(condition, tax_id),
            (await issuer.product("21"), "999.99"), (await issuer.product("10.5"), "333.33"),
        )
        headers = _headers(issuer.user_id, issuer.account_id)
        before = await issuer.marks()

        async with _app() as http:
            preview = (await http.get(_preview_path(order), headers=headers)).json()
            assert await issuer.marks() == before, "la vista previa no escribe"
            emitted = await http.post(
                _emit_path(order), headers=headers,
                json={"expected": {"comprobante_type": preview["comprobante_type"],
                                   "iva_amount": preview["iva_amount"]}},
            )

        assert emitted.status_code == 200, emitted.text
        assert preview["comprobante_type"] == comprobante_type
        assert preview["blockers"] == []
        document = await _document(issuer.conn, emitted.json()["fiscal_document_id"])
        assert document["comprobante_type"] == comprobante_type
        assert document["ambiente"] == ambiente
        assert (document["total"], document["neto"], document["iva_amount"]) == (
            Decimal("1333.32"), Decimal("1128.10"), Decimal("205.22"))
        assert json.loads(document["iva_breakdown"])["alicuotas"] == [
            {"id": 5, "rate": "21", "base": "826.44", "amount": "173.55"},
            {"id": 4, "rate": "10.5", "base": "301.66", "amount": "31.67"},
        ]


@pytest.mark.parametrize(
    ("client", "price", "codes"),
    [
        pytest.param({"condition": "responsable_inscripto", "tax_id": "30712345670",
                      "address": None}, "100",
                     ["client_address_missing", "client_cuit_invalid"], id="cuit_y_domicilio"),
        pytest.param(None, "10000000", ["receptor_required"], id="venta_grande_sin_cliente"),
    ],
)
async def test_blocked_emission_leaves_no_trace(client, price, codes):
    async with _issuers("responsable_inscripto") as (issuer,):
        client_id = None if client is None else await issuer.client(**client)
        order = await issuer.sale(client_id, (await issuer.product("21"), price))
        headers = _headers(issuer.user_id, issuer.account_id)
        before = await issuer.marks()

        async with _app() as http:
            preview = await http.get(_preview_path(order), headers=headers)
            emitted = await http.post(_emit_path(order), headers=headers)

        assert sorted(b["code"] for b in preview.json()["blockers"]) == codes
        assert emitted.status_code == 409, emitted.text
        assert sorted(b["code"] for b in emitted.json()["blockers"]) == codes
        assert await issuer.marks() == before


async def test_in_production_without_a_confirmed_mode_only_the_factura_b_goes_out():
    """Así está la cuenta real el día de la apertura."""
    async with _issuers("responsable_inscripto") as (issuer,):
        await issuer.set_ambiente("produccion")
        await issuer.conn.execute(
            "UPDATE public.fiscal_profiles SET factura_a_modalidad = NULL "
            "WHERE account_id = $1", issuer.account_id)
        product = await issuer.product("21")
        a_order = await issuer.sale(
            await issuer.client("responsable_inscripto", CLIENT_CUIT), (product, "121"))
        b_order = await issuer.sale(None, (product, "121"))
        headers = _headers(issuer.user_id, issuer.account_id)
        before = await issuer.marks()

        async with _app() as http:
            a_preview = await http.get(_preview_path(a_order), headers=headers)
            a_emitted = await http.post(_emit_path(a_order), headers=headers)
            assert await issuer.marks() == before
            b_emitted = await http.post(_emit_path(b_order), headers=headers)

        assert a_preview.status_code == 200, a_preview.text
        assert [b["code"] for b in a_preview.json()["blockers"]] == ["invoice_a_mode_missing"]
        assert a_emitted.status_code == 409, a_emitted.text
        assert [b["code"] for b in a_emitted.json()["blockers"]] == ["invoice_a_mode_missing"]
        assert b_emitted.status_code == 200, b_emitted.text
        document = await _document(issuer.conn, b_emitted.json()["fiscal_document_id"])
        assert (document["comprobante_type"], document["ambiente"]) == ("factura_b", "produccion")


async def test_another_account_cannot_preview_or_emit():
    async with _issuers("responsable_inscripto", "responsable_inscripto") as (issuer, other):
        order = await issuer.sale(None, (await issuer.product("21"), "100"))
        headers = _headers(other.user_id, other.account_id)
        before = (await issuer.marks(), await other.marks())

        async with _app() as http:
            preview = await http.get(_preview_path(order), headers=headers)
            emitted = await http.post(_emit_path(order), headers=headers)

        assert (preview.status_code, emitted.status_code) == (404, 404)
        assert (await issuer.marks(), await other.marks()) == before


@pytest.mark.parametrize("role", INVOICING_ROLES)
async def test_every_invoicing_role_can_preview_and_emit(role):
    async with _issuers("responsable_inscripto") as (issuer,):
        order = await issuer.sale(None, (await issuer.product("21"), "100"))
        headers = _headers(await issuer.member(role), issuer.account_id)

        async with _app() as http:
            preview = await http.get(_preview_path(order), headers=headers)
            emitted = await http.post(_emit_path(order), headers=headers)

        assert preview.status_code == 200, preview.text
        assert emitted.status_code == 200, emitted.text
        assert emitted.json()["comprobante_type"] == "factura_b"


@pytest.mark.parametrize("role", ("stock", "purchases", "accountant"))
async def test_the_database_rejects_emission_without_the_backend_guard(role):
    """Con un backend anterior al change: la función de la base rechaza y no reserva número."""
    async with _issuers("responsable_inscripto") as (issuer,):
        order = await issuer.sale(None, (await issuer.product("21"), "100"))
        user = await issuer.member(role)
        before = await issuer.marks()
        with pytest.raises(asyncpg.PostgresError) as raised:
            async with issuer.conn.transaction():
                await set_claims(issuer.conn, user, {"app_metadata": {"account_id": str(issuer.account_id)}})
                await issuer.conn.execute("SET LOCAL ROLE authenticated")
                await issuer.conn.fetchval("SELECT public.rpc_emit_sale_invoice($1)", order)
        assert raised.value.sqlstate == "P0403"
        assert await issuer.marks() == before


@pytest.mark.parametrize("role", NON_INVOICING_ROLES)
async def test_a_role_that_does_not_invoice_cannot_preview_or_emit(role):
    async with _issuers("responsable_inscripto") as (issuer,):
        order = await issuer.sale(None, (await issuer.product("21"), "100"))
        headers = _headers(await issuer.member(role), issuer.account_id)
        before = await issuer.marks()

        async with _app() as http:
            preview = await http.get(_preview_path(order), headers=headers)
            emitted = await http.post(_emit_path(order), headers=headers)

        assert (preview.status_code, emitted.status_code) == (403, 403)
        assert await issuer.marks() == before


async def test_profile_product_and_client_fields_persist_over_http():
    async with _issuers("responsable_inscripto") as (issuer,):
        headers = _headers(issuer.user_id, issuer.account_id)
        await issuer.conn.execute(
            "UPDATE public.fiscal_profiles SET factura_a_modalidad = NULL, "
            "factura_a_confirmada_at = NULL WHERE account_id = $1", issuer.account_id)
        product_id = await issuer.product("10.5")
        profile = {"cuit": ISSUER_CUITS["responsable_inscripto"],
                   "iva_condition": "responsable_inscripto", "ambiente": "homologacion"}

        async with _app() as http:
            first = (await http.put("/fiscal/profile", headers=headers, json={
                **profile, "factura_a_modalidad": "sin_leyenda", "iva_rate_default": "10.5",
            })).json()
            kept = (await http.put("/fiscal/profile", headers=headers, json=profile)).json()
            again = (await http.put("/fiscal/profile", headers=headers, json={
                **profile, "factura_a_modalidad": "sin_leyenda",
            })).json()
            product = await http.put(
                f"/products/{product_id}", headers=headers, json={"iva_rate": "27"})
            client = await http.post("/clients", headers=headers, json={
                "name": "Cliente Alta", "fiscal_address": "Calle Alta 1"})

        assert Decimal(first["iva_rate_default"]) == Decimal("10.5")
        assert (kept["factura_a_modalidad"], kept["factura_a_confirmada_at"]) == (
            "sin_leyenda", first["factura_a_confirmada_at"])
        assert again["factura_a_confirmada_at"] > first["factura_a_confirmada_at"]
        assert Decimal(product.json()["iva_rate"]) == Decimal("27")
        assert client.json()["fiscal_address"] == "Calle Alta 1", client.text


# ── 5.7 — Relay contra un ARCA que valida los importes ───────────────────────

_RATES = {3: "0", 4: "10.5", 5: "21", 6: "27", 8: "5", 9: "2.5"}


def arca_rejections(det: dict) -> list[int]:
    """Códigos con los que WSFEv1 rechazaría los importes de un FECAEDetRequest."""
    def money(value) -> Decimal:
        return Decimal(str(value))

    rates = det.get("Iva", {}).get("AlicIva", [])
    codes: list[int] = []
    if any(money(a["Importe"]) == 0 and a["Id"] != 3 for a in rates):
        codes.append(10018)
    if len({a["Id"] for a in rates}) != len(rates):
        codes.append(10022)
    if sum((money(a["Importe"]) for a in rates), Decimal(0)) != money(det["ImpIVA"]):
        codes.append(10023)
    if money(det["ImpTotal"]) != sum(
        (money(det[k]) for k in ("ImpTotConc", "ImpNeto", "ImpOpEx", "ImpTrib", "ImpIVA")),
        Decimal(0),
    ):
        codes.append(10048)
    if any(
        abs(money(a["Importe"]) - money(a["BaseImp"]) * Decimal(_RATES[a["Id"]]) / 100)
        > Decimal("0.01")
        for a in rates
    ):
        codes.append(10051)
    if rates and sum((money(a["BaseImp"]) for a in rates), Decimal(0)) != money(det["ImpNeto"]):
        codes.append(10061)
    return codes


def test_fake_arca_detects_every_rule_it_claims_to_apply():
    bad = {
        "ImpTotal": 100.0, "ImpTotConc": 0, "ImpNeto": 80.0, "ImpOpEx": 0, "ImpTrib": 0,
        "ImpIVA": 17.0,
        "Iva": {"AlicIva": [{"Id": 5, "BaseImp": 50.0, "Importe": 0.0},
                            {"Id": 5, "BaseImp": 20.0, "Importe": 9.0}]},
    }

    assert arca_rejections(bad) == [10018, 10022, 10023, 10048, 10051, 10061]


def _fake_arca(sent: list[dict], observaciones) -> MagicMock:
    client = MagicMock()
    client.service.FECompUltimoAutorizado.return_value = MagicMock(CbteNro=0, Errors=None)

    def solicitar(**body):
        det = body["FeCAEReq"]["FeDetReq"]["FECAEDetRequest"][0]
        sent.append(body["FeCAEReq"])
        codes = arca_rejections(det)
        answer = MagicMock(
            Resultado="R" if codes else "A", CAE="86250464989491", CAEFchVto="20271231",
            CbteDesde=det["CbteDesde"], CbteFch=det["CbteFch"],
        )
        notes = [MagicMock(Code=c, Msg="rechazo") for c in codes] or [
            MagicMock(Code=c, Msg=m) for c, m in observaciones]
        answer.Observaciones = MagicMock(Obs=notes) if notes else None
        response = MagicMock()
        response.FeDetResp.FECAEDetResponse = [answer]
        return response

    client.service.FECAESolicitar.side_effect = solicitar
    return client


@pytest.mark.parametrize(
    ("condition", "tax_id", "cbte_tipo"),
    [("responsable_inscripto", CLIENT_CUIT, 1), (None, None, 6)],
)
async def test_relay_authorizes_what_the_database_froze(condition, tax_id, cbte_tipo):
    async with _issuers("responsable_inscripto") as (issuer,):
        client_id = None if condition is None else await issuer.client(condition, tax_id)
        order = await issuer.sale(
            client_id,
            (await issuer.product("21"), "999.99"), (await issuer.product("10.5"), "333.33"),
        )
        headers = _headers(issuer.user_id, issuer.account_id)
        async with _app() as http:
            emitted = await http.post(_emit_path(order), headers=headers)
        document_id = emitted.json()["fiscal_document_id"]
        sent: list[dict] = []
        adapter = WSFEAdapter(platform_provider=MagicMock())

        with patch.object(adapter, "_get_wsaa_token", new=AsyncMock(return_value=("t", "s"))), \
                patch.object(wsfe_module, "_build_zeep_client",
                             return_value=_fake_arca(sent, [(10217, "monotributo")])):
            await CAERelayProcessor(
                adapter=adapter, repo=FiscalDocumentRepository(issuer.conn),
            ).process_document_by_id(document_id)

        document = await _document(issuer.conn, document_id)
        assert document["status"] == "authorized", document["last_error"]
        assert sent[0]["FeCabReq"]["CbteTipo"] == cbte_tipo
        assert json.loads(document["arca_observaciones"]) == [
            {"code": 10217, "message": "monotributo"}]
        async with _app() as http:
            orders = (await http.get("/sales-orders", headers=headers)).json()
            sales = (await http.get("/sales", headers=headers)).json()
        assert orders[0]["fiscal_observaciones"] == [{"code": 10217, "message": "monotributo"}]
        assert sales["items"][0]["fiscal_observaciones"] == [
            {"code": 10217, "message": "monotributo"}]


# ── Grupo 8 — el perfil avisa que la Factura A quedó bloqueada (D16) ─────────

async def test_profile_reports_the_10234_block_until_the_mode_is_confirmed_again():
    """`/configuracion/fiscal` explica el bloqueo: el dato derivado del perfil
    tiene que coincidir con lo que bloquea la base."""
    async with _issuers("responsable_inscripto") as (issuer,):
        client_id = await issuer.client("responsable_inscripto", CLIENT_CUIT)
        product = await issuer.product("21")
        order = await issuer.sale(client_id, (product, "121"))
        next_order = await issuer.sale(client_id, (product, "121"))
        headers = _headers(issuer.user_id, issuer.account_id)
        async with _app() as http:
            before = (await http.get("/fiscal/profile", headers=headers)).json()
            emitted = await http.post(_emit_path(order), headers=headers)
        assert before["factura_a_habilitacion_pendiente"] is False
        adapter = WSFEAdapter(platform_provider=MagicMock())
        with patch.object(adapter, "_get_wsaa_token", new=AsyncMock(return_value=("t", "s"))), \
                patch.object(wsfe_module, "_build_zeep_client",
                             return_value=_fake_arca([], [(10234, "habilitación pendiente")])):
            await CAERelayProcessor(
                adapter=adapter, repo=FiscalDocumentRepository(issuer.conn),
            ).process_document_by_id(emitted.json()["fiscal_document_id"])

        async with _app() as http:
            blocked = (await http.get("/fiscal/profile", headers=headers)).json()
            preview = (await http.get(_preview_path(next_order), headers=headers)).json()
            confirmed = await http.post("/fiscal/profile", headers=headers, json={
                "cuit": before["cuit"], "iva_condition": "responsable_inscripto",
                "ambiente": "homologacion", "factura_a_modalidad": "sin_leyenda",
            })
            after = (await http.get("/fiscal/profile", headers=headers)).json()

        assert blocked["factura_a_habilitacion_pendiente"] is True
        assert "invoice_a_habilitation_pending" in [b["code"] for b in preview["blockers"]]
        assert confirmed.status_code == 200, confirmed.text
        assert after["factura_a_habilitacion_pendiente"] is False


# ── 11.0c — el ambiente es el del comprobante, no el del perfil ──────────────

async def test_10234_of_another_environment_does_not_block_base_or_mirror():
    """A de homologación con CAE congelada por colisión de número (sin
    `emisor_snapshot`): si el perfil pasa a producción, no bloquea producción."""
    async with _issuers("responsable_inscripto") as (issuer,):
        client_id = await issuer.client("responsable_inscripto", CLIENT_CUIT)
        order = await issuer.sale(client_id, (await issuer.product("21"), "121"))
        async with _app() as http:
            emitted = await http.post(
                _emit_path(order), headers=_headers(issuer.user_id, issuer.account_id))
        assert emitted.status_code == 200, emitted.text
        await issuer.conn.execute(
            "UPDATE public.fiscal_documents SET cae = '86250464989491', "
            "arca_observaciones = $2::jsonb, arca_observado_at = clock_timestamp() "
            "WHERE id = $1",
            uuid.UUID(emitted.json()["fiscal_document_id"]),
            json.dumps([{"code": 10234, "message": "pendiente"}]),
        )
        profiles = FiscalProfileRepository(issuer.conn)

        async def blocks() -> tuple[str | None, bool]:
            profile = await profiles.get_by_account_id(issuer.account_id)
            base = await issuer.conn.fetchval(
                "SELECT public._fiscal_invoice_a_block($1)", profile["id"])
            return base, profile["factura_a_habilitacion_pendiente"]

        assert await blocks() == ("invoice_a_habilitation_pending", True)
        await issuer.conn.execute(
            "UPDATE public.fiscal_profiles SET ambiente = 'produccion' WHERE account_id = $1",
            issuer.account_id)
        assert await blocks() == (None, False)


@pytest.mark.parametrize("reader", ["list_pending", "list_pending_all"])
async def test_pending_reads_return_the_environment_of_the_document(reader):
    async with _issuers("monotributista") as (issuer,):
        order = await issuer.sale(None, (await issuer.product(None), "100"))
        async with _app() as http:
            emitted = await http.post(
                _emit_path(order), headers=_headers(issuer.user_id, issuer.account_id))
        assert emitted.status_code == 200, emitted.text
        document_id = uuid.UUID(emitted.json()["fiscal_document_id"])
        await issuer.conn.execute(
            "UPDATE public.fiscal_profiles SET ambiente = 'produccion' WHERE account_id = $1",
            issuer.account_id)

        rows = await getattr(FiscalDocumentRepository(issuer.conn), reader)(limit=1000)

        (row,) = [r for r in rows if r["id"] == document_id]
        assert row["ambiente"] == "homologacion"


async def test_backfill_read_returns_the_environment_of_the_document():
    async with _issuers("monotributista") as (issuer,):
        order = await issuer.sale(None, (await issuer.product(None), "100"))
        async with _app() as http:
            emitted = await http.post(
                _emit_path(order), headers=_headers(issuer.user_id, issuer.account_id))
        assert emitted.status_code == 200, emitted.text
        document_id = uuid.UUID(emitted.json()["fiscal_document_id"])
        await issuer.conn.execute(
            "UPDATE public.fiscal_documents SET status = 'authorized', cae = '86250464989491' "
            "WHERE id = $1", document_id)
        await issuer.conn.execute(
            "UPDATE public.fiscal_profiles SET ambiente = 'produccion' WHERE account_id = $1",
            issuer.account_id)

        rows = await FiscalDocumentRepository(issuer.conn).list_authorized_without_fecha()

        (row,) = [r for r in rows if r["id"] == document_id]
        assert row["ambiente"] == "homologacion"


# ── Grupo 7 — el PDF se arma con lo que la base guardó de verdad ─────────────

def _flat_pdf_text(content: bytes) -> str:
    pypdf = pytest.importorskip("pypdf")
    reader = pypdf.PdfReader(io.BytesIO(content))
    return " ".join(" ".join(page.extract_text() or "" for page in reader.pages).split())


def _amount_after(label: str, amount: str) -> str:
    """`rótulo: $ 1.234,56`, como lo imprime la factura."""
    return re.escape(label) + r"\s*" + re.escape(_format_amount(Decimal(amount), "ARS"))


@pytest.mark.parametrize(
    ("condition", "tax_id", "comprobante_type"),
    [("monotributista", CLIENT_CUIT, "factura_a"), (None, None, "factura_b")],
)
async def test_the_pdf_of_an_authorized_document_prints_what_the_database_froze(
        condition, tax_id, comprobante_type):
    """`iva_breakdown`, los `item_id` de las líneas y el receptor congelado salen
    del plan real: el PDF tiene que saber leerlos."""
    async with _issuers("responsable_inscripto") as (issuer,):
        client_id = None if condition is None else await issuer.client(condition, tax_id)
        order = await issuer.sale(
            client_id,
            (await issuer.product("21"), "999.99"), (await issuer.product("10.5"), "333.33"),
        )
        headers = _headers(issuer.user_id, issuer.account_id)
        async with _app() as http:
            profile = (await http.get("/fiscal/profile", headers=headers)).json()
            saved = await http.post("/fiscal/profile", headers=headers, json={
                "cuit": profile["cuit"], "iva_condition": profile["iva_condition"],
                "ambiente": profile["ambiente"], "razon_social": "Emisora de Integración SRL",
                "domicilio_comercial": "Calle Emisora 456", "iibb_numero": "0712345",
                "inicio_actividades": "2019-03-01",
            })
            preview = (await http.get(_preview_path(order), headers=headers)).json()
            emitted = await http.post(_emit_path(order), headers=headers)
        assert saved.status_code == 200, saved.text
        assert emitted.status_code == 200, emitted.text
        document_id = emitted.json()["fiscal_document_id"]
        adapter = WSFEAdapter(platform_provider=MagicMock())
        with patch.object(adapter, "_get_wsaa_token", new=AsyncMock(return_value=("t", "s"))), \
                patch.object(wsfe_module, "_build_zeep_client", return_value=_fake_arca([], [])):
            await CAERelayProcessor(
                adapter=adapter, repo=FiscalDocumentRepository(issuer.conn),
            ).process_document_by_id(document_id)
        assert (await _document(issuer.conn, document_id))["status"] == "authorized"

        async with _app() as http:
            response = await http.get(f"/fiscal/documents/{document_id}/pdf", headers=headers)

        assert response.status_code == 200, response.text
        assert response.headers["content-type"] == "application/pdf"
        text = _flat_pdf_text(response.content)
        assert preview["comprobante_type"] == comprobante_type
        assert re.search(_amount_after("Importe Total:", preview["total"]), text), text
        if comprobante_type == "factura_a":
            assert re.search(_amount_after("Importe Neto Gravado:", preview["neto"]), text), text
            rates = preview["iva_breakdown"]["alicuotas"]
            assert len(rates) == 2
            for rate in rates:
                label = f"IVA {str(rate['rate']).replace('.', ',')}%:"
                assert re.search(_amount_after(label, rate["amount"]), text), (label, text)
            assert "Ley Nº 27.618" in text
            assert "Domicilio: Calle Integración 123" in text
        else:
            assert re.search(_amount_after("IVA Contenido:", preview["iva_amount"]), text), text
            assert "A CONSUMIDOR FINAL" in text
