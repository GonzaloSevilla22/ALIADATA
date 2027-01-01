"""
factura-a-b-responsable-inscripto, entrega A2 (tareas 5.1-5.6) — API: vista
previa, emisión con comprobación de lo confirmado, alícuota, domicilio fiscal,
perfil fiscal y observaciones en las lecturas.

Base simulada (la real la cubre test_factura_ab_integration.py); CUIT inventados.
"""
from __future__ import annotations

import datetime
import json
import uuid
from decimal import Decimal
from unittest.mock import AsyncMock, MagicMock, patch

import asyncpg
import pytest
from pydantic import ValidationError

from backend.repositories.client_repository import ClientRepository
from backend.repositories.fiscal_profile_repository import FiscalProfileRepository
from backend.repositories.product_repository import ProductRepository
from backend.schemas.clients import ClientCreate, ClientOut, ClientUpdate
from backend.schemas.fiscal import FiscalProfileCreate, FiscalProfileOut
from backend.schemas.products import ProductCreate, ProductOut, ProductUpdate
from backend.schemas.sales import SaleItemOut
from backend.schemas.sales_orders import SalesOrderOut
from backend.tests.conftest import TEST_ACCOUNT_ID, account_roles_fetchval, make_token


def _owner_conn() -> AsyncMock:
    """La base confirma que el actor es dueño (`CAN_CONFIGURE` se resuelve contra ella)."""
    conn = AsyncMock()
    conn.fetchval = account_roles_fetchval(["owner"])
    return conn


ORDER_ID = "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
DOC_ID = "dddddddd-dddd-dddd-dddd-dddddddddddd"
ISSUER_CUIT = "20333333336"
VALID_CUIT = "30712345671"
BAD_CUIT = "30712345670"

EMITTED = {"fiscal_document_id": DOC_ID, "comprobante_type": "factura_b", "status": "pending_cae",
           "punto_de_venta": 1, "number": 1, "sales_order_id": ORDER_ID}


def _preview(**overrides) -> dict:
    preview = {
        "comprobante_type": "factura_b", "letter": "B", "total": 100.00, "neto": 82.64,
        "iva_amount": 17.36, "iva_alicuota_id": 5,
        "iva_breakdown": {
            "alicuotas": [{"id": 5, "rate": "21", "base": "82.64", "amount": "17.36"}],
            "lineas": [{"item_id": str(uuid.uuid4()), "rate": "21", "net": "82.64",
                        "iva": "17.36"}],
        },
        "receptor": {"client_id": None, "legal_name": None, "iva_condition": None,
                     "doc_tipo": 99, "doc_nro": "0", "address": None},
        "blockers": [], "warnings": [],
    }
    preview.update(overrides)
    return preview


def _receptor(doc_tipo: int, doc_nro: str, condition: str = "responsable_inscripto") -> dict:
    return {"client_id": str(uuid.uuid4()), "legal_name": "Cliente Uno", "address": None,
            "iva_condition": condition, "doc_tipo": doc_tipo, "doc_nro": doc_nro}


def _pg_error(sqlstate: str, message: str, detail: str | None = None):
    error = asyncpg.exceptions.RaiseError(message)
    error.sqlstate = sqlstate
    error.detail = detail
    return error


class _Db:
    """Despacha `fetchrow` por el texto de la consulta y registra lo pedido."""

    def __init__(self, *, iva_condition="responsable_inscripto", preview=None, emit=None):
        self.iva_condition = iva_condition
        self.preview = preview if preview is not None else _preview()
        self.emit = emit if emit is not None else EMITTED
        self.queries: list[tuple[str, tuple]] = []

    async def fetchrow(self, query, *args):
        self.queries.append((query, args))
        if "fiscal_profiles" in query:
            return {"iva_condition": self.iva_condition, "cuit": ISSUER_CUIT,
                    "ambiente": "homologacion"}
        value = self.preview if "rpc_preview_sale_invoice" in query else self.emit
        if isinstance(value, Exception):
            raise value
        return {"result": json.dumps(value)}

    def called(self, rpc: str) -> list[tuple]:
        return [args for query, args in self.queries if rpc in query]


async def _call(async_client, mock_pool, db: _Db, method: str, path: str, *,
                role: str = "user", **kwargs):
    pool, conn = mock_pool
    conn.fetchrow = AsyncMock(side_effect=db.fetchrow)
    # fiscal-config-rol-guard: la emisión exige `CAN_INVOICE` en la cuenta.
    conn.fetchval = account_roles_fetchval(["owner"])
    with patch("backend.core.database.pool", pool):
        return await async_client.request(
            method, path, headers={"Authorization": f"Bearer {make_token({'role': role})}"},
            **kwargs,
        )


PREVIEW_PATH = f"/sales-orders/{ORDER_ID}/invoice-preview"
EMIT_PATH = f"/sales-orders/{ORDER_ID}/emit-invoice"


# ── 5.1 — Vista previa ───────────────────────────────────────────────────────

class TestInvoicePreview:
    async def test_preview_returns_amounts_as_exact_decimals(self, async_client, mock_pool):
        response = await _call(async_client, mock_pool, _Db(), "GET", PREVIEW_PATH)

        assert response.status_code == 200
        body = response.json()
        assert body["letter"] == "B"
        assert [Decimal(body[k]) for k in ("total", "neto", "iva_amount")] == [
            Decimal("100.00"), Decimal("82.64"), Decimal("17.36")]
        assert Decimal(body["iva_breakdown"]["alicuotas"][0]["base"]) == Decimal("82.64")
        assert body["blockers"] == []
        assert body["receptor"]["doc_tipo"] == 99

    async def test_preview_adds_the_check_digit_blocker_to_the_database_ones(
        self, async_client, mock_pool,
    ):
        db = _Db(preview=_preview(
            comprobante_type="factura_a", letter="A", receptor=_receptor(80, BAD_CUIT),
            blockers=[{"code": "client_address_missing", "message": "Falta el domicilio."}],
        ))

        response = await _call(async_client, mock_pool, db, "GET", PREVIEW_PATH)

        assert [b["code"] for b in response.json()["blockers"]] == [
            "client_address_missing", "client_cuit_invalid"]

    @pytest.mark.parametrize(
        ("total", "doc_tipo", "doc_nro", "blocked"),
        [(10_000_000.00, 99, "0", True), (9_999_999.99, 99, "0", False),
         (10_000_000.00, 96, "30111222", False)],
    )
    async def test_preview_requires_identification_from_the_threshold(
        self, async_client, mock_pool, total, doc_tipo, doc_nro, blocked,
    ):
        db = _Db(preview=_preview(
            total=total, receptor=_receptor(doc_tipo, doc_nro, "consumidor_final"),
        ))

        response = await _call(async_client, mock_pool, db, "GET", PREVIEW_PATH)

        codes = [b["code"] for b in response.json()["blockers"]]
        assert codes == (["receptor_required"] if blocked else [])

    async def test_preview_without_letter_is_returned_as_null(self, async_client, mock_pool):
        db = _Db(preview=_preview(
            comprobante_type=None, letter=None, receptor=_receptor(80, VALID_CUIT, None),
            blockers=[{"code": "client_condition_missing", "message": "Indicá la condición."}],
        ))

        body = (await _call(async_client, mock_pool, db, "GET", PREVIEW_PATH)).json()

        assert body["comprobante_type"] is None
        assert [b["code"] for b in body["blockers"]] == ["client_condition_missing"]

    @pytest.mark.parametrize(
        ("sqlstate", "message", "status", "code"),
        [("P0404", "sales_order_not_found: no", 404, "sales_order_not_found"),
         ("P0422", "invoice_preview_not_applicable: no", 422, "invoice_preview_not_applicable"),
         ("P0409", "already_invoiced: ya", 409, "already_invoiced")],
    )
    async def test_preview_database_rejections_keep_their_code(
        self, async_client, mock_pool, sqlstate, message, status, code,
    ):
        db = _Db(preview=_pg_error(sqlstate, message))

        response = await _call(async_client, mock_pool, db, "GET", PREVIEW_PATH)

        assert response.status_code == status
        assert response.json()["code"] == code

    async def test_preview_member_returns_403_without_querying(self, async_client, mock_pool):
        db = _Db()

        response = await _call(async_client, mock_pool, db, "GET", PREVIEW_PATH, role="member")

        assert response.status_code == 403
        assert db.queries == []


# ── 5.2 — Emisión ────────────────────────────────────────────────────────────

class TestEmitInvoice:
    async def test_expected_plan_travels_to_the_rpc(self, async_client, mock_pool):
        db = _Db()

        response = await _call(
            async_client, mock_pool, db, "POST", EMIT_PATH,
            json={"expected": {"comprobante_type": "factura_b", "iva_amount": "17.36"}},
        )

        assert response.status_code == 200
        (args,) = db.called("rpc_emit_sale_invoice")
        assert json.loads(args[2]) == {"comprobante_type": "factura_b", "iva_amount": "17.36"}

    async def test_without_expected_plan_the_rpc_keeps_two_arguments(self, async_client, mock_pool):
        db = _Db()

        await _call(async_client, mock_pool, db, "POST", EMIT_PATH)

        (args,) = db.called("rpc_emit_sale_invoice")
        assert len(args) == 2

    @pytest.mark.parametrize(
        "expected",
        [{"comprobante_type": "factura_c", "iva_amount": "0"},
         {"comprobante_type": "factura_a"},
         {"comprobante_type": "factura_a", "iva_amount": "-1"},
         {"comprobante_type": "factura_a", "iva_amount": "17.361"}],
    )
    async def test_malformed_expected_plan_is_rejected(self, async_client, mock_pool, expected):
        db = _Db()

        response = await _call(
            async_client, mock_pool, db, "POST", EMIT_PATH, json={"expected": expected},
        )

        assert response.status_code == 422
        assert db.called("rpc_emit_sale_invoice") == []

    async def test_invalid_check_digit_blocks_before_the_rpc(self, async_client, mock_pool):
        db = _Db(preview=_preview(
            comprobante_type="factura_a", letter="A", receptor=_receptor(80, BAD_CUIT),
            blockers=[{"code": "client_address_missing", "message": "Falta el domicilio."}],
        ))

        response = await _call(async_client, mock_pool, db, "POST", EMIT_PATH)

        assert response.status_code == 409
        assert response.headers["content-type"].startswith("application/problem+json")
        body = response.json()
        assert body["code"] == "invoice_data_incomplete"
        assert [b["code"] for b in body["blockers"]] == [
            "client_address_missing", "client_cuit_invalid"]
        assert db.called("rpc_emit_sale_invoice") == []

    async def test_big_unidentified_sale_blocks_before_the_rpc(self, async_client, mock_pool):
        db = _Db(preview=_preview(total=10_000_000.00))

        response = await _call(async_client, mock_pool, db, "POST", EMIT_PATH)

        assert response.status_code == 409
        assert [b["code"] for b in response.json()["blockers"]] == ["receptor_required"]
        assert db.called("rpc_emit_sale_invoice") == []

    async def test_database_blockers_are_returned_as_a_list(self, async_client, mock_pool):
        blockers = [{"code": "client_cuit_missing", "message": "Falta el CUIT del cliente."}]
        db = _Db(emit=_pg_error(
            "P0422", "invoice_data_incomplete: Falta el CUIT del cliente.", json.dumps(blockers),
        ))

        response = await _call(async_client, mock_pool, db, "POST", EMIT_PATH)

        assert response.status_code == 409
        assert response.json()["code"] == "invoice_data_incomplete"
        assert response.json()["blockers"] == blockers

    async def test_plan_changed_is_a_409_with_its_code(self, async_client, mock_pool):
        db = _Db(emit=_pg_error("P0409", "invoice_plan_changed: cambió"))

        response = await _call(async_client, mock_pool, db, "POST", EMIT_PATH)

        assert response.status_code == 409
        assert response.json()["code"] == "invoice_plan_changed"
        assert "invoice_plan_changed" in response.json()["detail"]

    async def test_non_ri_issuer_never_asks_for_the_preview(self, async_client, mock_pool):
        db = _Db(iva_condition="monotributista",
                 preview=AssertionError("no debe pedirse"),
                 emit={**EMITTED, "comprobante_type": "factura_c"})

        response = await _call(async_client, mock_pool, db, "POST", EMIT_PATH)

        assert response.status_code == 200
        assert db.called("rpc_preview_sale_invoice") == []

    async def test_issuer_profile_is_read_for_the_active_account(self, async_client, mock_pool):
        db = _Db()

        await _call(async_client, mock_pool, db, "POST", EMIT_PATH)

        (args,) = db.called("fiscal_profiles")
        assert args == (str(TEST_ACCOUNT_ID),)


# ── 5.3 — Emisión directa: los rechazos del guard son 4xx ────────────────────

class TestEmitPendingCaeGuard:
    @pytest.mark.parametrize(
        ("sqlstate", "message", "status", "code"),
        [("P0422", "invalid_comprobante_for_issuer: no", 422, "invalid_comprobante_for_issuer"),
         ("P0422", "iva_breakdown_invalid: falta", 422, "iva_breakdown_invalid"),
         ("P0422", "receptor_invalid_for_type: no", 422, "receptor_invalid_for_type")],
    )
    async def test_guard_rejection_is_a_4xx_with_a_stable_code(
        self, async_client, mock_pool, sqlstate, message, status, code,
    ):
        db = _Db(emit=_pg_error(sqlstate, message))

        response = await _call(
            async_client, mock_pool, db, "POST", "/fiscal/documents/emit",
            json={"comprobante_type": "factura_a", "total": 100},
        )

        assert response.status_code == status
        assert response.json()["code"] == code


# ── 5.4 — Alícuota del producto y domicilio fiscal del cliente ───────────────

def _product_row(**extra) -> dict:
    return {"id": uuid.uuid4(), "user_id": uuid.uuid4(), "name": "P", "category": None,
            "price": Decimal("1"), "cost": None, "stock": Decimal("0"), "min_stock": Decimal("0"),
            "barcode": None, "sku": None, "parent_id": None, "is_variant": False,
            "stock_control_type": "unit",
            "created_at": datetime.datetime(2026, 12, 30), **extra}


class TestProductIvaRate:
    @pytest.mark.parametrize("rate", ["2.5", "5", "10.5", "21", "27"])
    def test_catalog_rate_is_accepted(self, rate):
        assert ProductCreate(name="P", iva_rate=rate).iva_rate == Decimal(rate)

    @pytest.mark.parametrize("schema", [ProductCreate, ProductUpdate])
    @pytest.mark.parametrize("rate", ["15", "0", "-21"])
    def test_rate_outside_the_catalog_is_rejected(self, schema, rate):
        with pytest.raises(ValidationError, match="iva_rate"):
            schema(name="P", iva_rate=rate)

    def test_output_exposes_the_rate_and_defaults_to_none(self):
        assert ProductOut.model_validate(_product_row(iva_rate=Decimal("10.50"))).iva_rate == 10.5
        assert ProductOut.model_validate(_product_row()).iva_rate is None

    async def test_create_inserts_the_rate(self):
        conn = AsyncMock()
        conn.fetchrow = AsyncMock(return_value={"id": uuid.uuid4()})
        conn.transaction = MagicMock(return_value=AsyncMock())

        await ProductRepository(conn).create("u", "a", {"name": "P", "iva_rate": Decimal("10.5")})

        query, *args = conn.fetchrow.await_args_list[0].args
        assert "iva_rate" in query
        assert Decimal("10.5") in args

    @pytest.mark.parametrize(
        ("body", "written"),
        [({"name": "Q"}, None), ({"iva_rate": "27"}, Decimal("27")), ({"iva_rate": None}, "NULL")],
    )
    async def test_update_is_tri_state(self, async_client, mock_pool, body, written):
        pool, conn = mock_pool
        row = _product_row(iva_rate=Decimal("10.5"), category_id=None, base_unit_id=None,
                           scale_plu=None)
        conn.fetchrow = AsyncMock(return_value=row)

        with patch("backend.core.database.pool", pool):
            response = await async_client.put(
                f"/products/{row['id']}", json=body,
                headers={"Authorization": f"Bearer {make_token({'role': 'user'})}"},
            )

        assert response.status_code == 200
        updates = [c.args for c in conn.execute.await_args_list
                   if c.args[0].startswith("UPDATE products")]
        if written is None:
            assert not any("iva_rate" in args[0] for args in updates)
        else:
            (args,) = [a for a in updates if "iva_rate" in a[0]]
            assert (None if written == "NULL" else written) in args[3:]


class TestClientFiscalAddress:
    def test_address_of_201_characters_is_rejected(self):
        with pytest.raises(ValidationError, match="fiscal_address"):
            ClientCreate(name="C", fiscal_address="x" * 201)

    @pytest.mark.parametrize(("sent", "stored"), [("  Calle 1  ", "Calle 1"), ("   ", None)])
    def test_address_is_trimmed_and_blank_is_null(self, sent, stored):
        assert ClientCreate(name="C", fiscal_address=sent).fiscal_address == stored
        assert ClientUpdate(fiscal_address=sent).fiscal_address == stored

    def test_output_exposes_the_address(self):
        row = {"id": uuid.uuid4(), "user_id": uuid.uuid4(), "name": "C", "email": None,
               "phone": None, "created_at": datetime.datetime(2026, 12, 30),
               "fiscal_address": "Calle 1"}

        assert ClientOut.model_validate(row).fiscal_address == "Calle 1"

    async def test_create_inserts_the_address(self):
        conn = AsyncMock()

        await ClientRepository(conn).create("u", "a", {"name": "C", "fiscal_address": "Calle 1"})

        query, *args = conn.fetchrow.await_args.args
        assert "fiscal_address" in query
        assert "Calle 1" in args

    @pytest.mark.parametrize(
        ("payload", "expected"),
        [({"name": "C2"}, "ausente"), ({"fiscal_address": "Calle 2"}, "Calle 2"),
         ({"fiscal_address": None}, None)],
    )
    async def test_update_is_tri_state(self, payload, expected):
        from backend.services import clients as clients_service

        conn = AsyncMock()
        conn.fetchrow = AsyncMock(return_value={"id": "c"})

        await clients_service.update_client(
            ClientRepository(conn), {"role": "user"}, "a", "c", ClientUpdate(**payload),
        )

        query, *args = conn.fetchrow.await_args.args
        if expected == "ausente":
            assert "fiscal_address" not in query
        else:
            assert "fiscal_address = $" in query
            assert expected in args

    async def test_activity_list_reads_the_address(self):
        sql = ClientRepository(AsyncMock())._classified_activity_cte("TRUE")

        assert "c.fiscal_address" in sql


# ── 5.5 — Alícuota por defecto y modalidad del perfil fiscal ─────────────────

def _profile(**extra) -> FiscalProfileCreate:
    return FiscalProfileCreate(cuit=VALID_CUIT, iva_condition="responsable_inscripto", **extra)


class TestFiscalProfileIvaSettings:
    @pytest.mark.parametrize(
        ("extra", "match"),
        [({"iva_rate_default": None}, "iva_rate_default"),
         ({"iva_rate_default": "15"}, "iva_rate_default"),
         ({"factura_a_modalidad": "con_leyenda"}, "factura_a_modalidad")],
    )
    def test_invalid_values_are_rejected(self, extra, match):
        with pytest.raises(ValidationError, match=match):
            _profile(**extra)

    def test_confirmation_date_is_not_an_input(self):
        payload = _profile(factura_a_confirmada_at="2020-01-01T00:00:00Z")

        assert "factura_a_confirmada_at" not in payload.model_dump()

    @pytest.mark.parametrize(
        ("extra", "sent"),
        [({}, {}),
         ({"factura_a_modalidad": "sin_leyenda"}, {"factura_a_modalidad": "sin_leyenda"}),
         ({"factura_a_modalidad": None}, {"factura_a_modalidad": None}),
         ({"iva_rate_default": "10.5"}, {"iva_rate_default": Decimal("10.5")})],
    )
    async def test_upsert_sends_only_what_arrived(self, extra, sent):
        from backend.services.fiscal import fiscal_profile_service as svc

        repo = MagicMock()
        repo.upsert = AsyncMock(return_value={})

        await svc.upsert_fiscal_profile(repo, {"role": "user"}, "a", _profile(**extra), conn=_owner_conn())

        data = repo.upsert.await_args.args[1]
        keys = ("factura_a_modalidad", "iva_rate_default")
        assert {k: data[k] for k in keys if k in data} == sent
        assert "factura_a_confirmada_at" not in data

    async def test_repository_leaves_the_confirmation_date_to_the_database(self):
        """La fecha la pone `rpc_upsert_fiscal_profile` (el gate SQL y el test de
        integración del perfil lo verifican): el backend sólo manda la modalidad."""
        account = str(uuid.uuid4())
        conn = AsyncMock()
        conn.fetchval = AsyncMock(return_value=json.dumps({"account_id": account}))

        await FiscalProfileRepository(conn).upsert(account, {"factura_a_modalidad": "sin_leyenda"})

        query, patch_json = conn.fetchval.await_args.args
        assert "rpc_upsert_fiscal_profile" in query
        assert json.loads(patch_json) == {"factura_a_modalidad": "sin_leyenda"}

    def test_output_exposes_the_settings(self):
        row = {"id": uuid.uuid4(), "account_id": uuid.uuid4(), "cuit": ISSUER_CUIT,
               "iva_condition": "responsable_inscripto", "ambiente": "homologacion",
               "created_at": datetime.datetime(2026, 12, 30), "iva_rate_default": Decimal("21"),
               "factura_a_modalidad": "sin_leyenda",
               "factura_a_confirmada_at": datetime.datetime(2026, 12, 30)}

        out = FiscalProfileOut.model_validate(row)

        assert (out.iva_rate_default, out.factura_a_modalidad) == (21, "sin_leyenda")
        assert out.factura_a_confirmada_at is not None


# ── 5.6 — Observaciones en las lecturas ──────────────────────────────────────

OBSERVED = [{"code": 10234, "message": "pendiente"}]


class TestObservationsInReadModels:
    @pytest.mark.parametrize("stored", [json.dumps(OBSERVED), OBSERVED])
    @pytest.mark.parametrize("schema", [SaleItemOut, SalesOrderOut])
    def test_stored_json_is_returned_as_a_list(self, schema, stored):
        field = schema.model_fields["fiscal_observaciones"]
        parsed = schema.__pydantic_validator__.validate_assignment(
            schema.model_construct(), "fiscal_observaciones", stored,
        ).fiscal_observaciones

        assert field.default is None
        assert [o.model_dump() for o in parsed] == OBSERVED

    async def test_orders_list_reads_the_observations(self):
        from backend.repositories.sales_order_repository import SalesOrderRepository

        conn = AsyncMock()
        await SalesOrderRepository(conn).list_orders("a")

        assert "fd.arca_observaciones" in conn.fetch.await_args.args[0]

    async def test_sales_list_reads_the_observations(self):
        import inspect

        from backend.repositories.sales_repository import SalesRepository

        source = inspect.getsource(SalesRepository.list_paginated_by_operation)

        assert "fd.arca_observaciones" in source
        assert "AS fiscal_observaciones" in source
