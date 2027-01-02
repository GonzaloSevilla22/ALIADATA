"""
rechazo-arca-libera-numero, Entrega C (tarea 7.2) — las lecturas dicen por qué
se rechazó una factura.

`/sales`, `/sales-orders` y `GET /fiscal/documents/by-receipt/{id}` (la consulta
de `/admin/pagos`) informan `fiscal_rejections` (códigos y mensaje de ARCA) sólo
con el comprobante `rejected`. `last_error` es texto interno (puede traer el
documento del cliente) y no sale por ninguna de las tres.
"""
from __future__ import annotations

import json
import uuid
from unittest.mock import AsyncMock

import pytest
from httpx import ASGITransport, AsyncClient

from backend.core.auth import get_current_user
from backend.core.database import get_db_conn
from backend.main import app
from backend.repositories.sales_order_repository import SalesOrderRepository
from backend.repositories.sales_repository import SalesRepository
from backend.schemas.sales import SaleItemOut
from backend.schemas.sales_orders import SalesOrderOut
from backend.tests.conftest import TEST_ACCOUNT_ID
from backend.tests.test_factura_fiscal_read_models import _normalized, _order_row, _sale_row

REJECTIONS = [{"code": 10015, "message": "DocNro no registrado"}]
INTERNAL = "texto interno del relay"
SCHEMAS = [(SaleItemOut, _sale_row), (SalesOrderOut, _order_row)]
ONLY_REJECTED = "CASE WHEN fd.status = 'rejected' THEN fd.arca_rechazos END AS fiscal_rejections"


@pytest.mark.parametrize(("schema", "row"), SCHEMAS)
@pytest.mark.parametrize("stored", [json.dumps(REJECTIONS), REJECTIONS])
def test_the_read_models_expose_codes_and_messages(schema, row, stored):
    """asyncpg entrega el jsonb como texto; con codec, como lista."""
    out = schema.model_validate(row(fiscal_rejections=stored)).model_dump()

    assert out["fiscal_rejections"] == REJECTIONS


@pytest.mark.parametrize(("schema", "row"), SCHEMAS)
def test_the_internal_error_text_never_leaves_the_read_models(schema, row):
    out = schema.model_validate(row(last_error=INTERNAL, fiscal_last_error=INTERNAL)).model_dump()

    assert out["fiscal_rejections"] is None
    assert INTERNAL not in json.dumps(out, default=str)


async def _sql(repository, method: str, *args) -> str:
    conn = AsyncMock()
    conn.fetch = AsyncMock(return_value=[])
    conn.fetchval = AsyncMock(return_value=0)
    await getattr(repository(conn), method)(*args)
    return _normalized(conn.fetch.await_args.args[0])


async def test_sales_list_reads_the_rejection_only_when_rejected():
    sql = await _sql(
        SalesRepository, "list_paginated_by_operation", str(TEST_ACCOUNT_ID), 0, 25)

    assert ONLY_REJECTED in sql
    assert "fd.last_error" not in sql


async def test_sales_orders_list_reads_the_rejection_only_when_rejected():
    sql = await _sql(SalesOrderRepository, "list_orders", str(TEST_ACCOUNT_ID))

    assert ONLY_REJECTED in sql
    assert "fd.last_error" not in sql


async def _by_receipt(status: str) -> tuple[dict, str]:
    conn = AsyncMock()
    conn.fetchval = AsyncMock(return_value="admin")
    conn.fetchrow = AsyncMock(return_value={
        "id": uuid.uuid4(), "status": status, "cae": None, "cae_due_date": None,
        "comprobante_type": "factura_c", "total": 12000.0,
        "subscription_payment_id": "receipt-x", "punto_de_venta": 3, "number": 8,
        "cae_submit_unconfirmed_at": None, "arca_rechazos": json.dumps(REJECTIONS),
        "last_error": INTERNAL,
    })

    async def fake_conn():
        yield conn

    app.dependency_overrides[get_current_user] = lambda: {
        "user_id": str(uuid.uuid4()), "role": "admin", "plan": "pro"}
    app.dependency_overrides[get_db_conn] = fake_conn
    try:
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            response = await client.get("/fiscal/documents/by-receipt/receipt-x")
    finally:
        app.dependency_overrides.pop(get_current_user, None)
        app.dependency_overrides.pop(get_db_conn, None)
    assert response.status_code == 200, response.text
    return response.json(), _normalized(conn.fetchrow.await_args.args[0])


async def test_by_receipt_reports_the_rejection():
    body, sql = await _by_receipt("rejected")

    assert body["fiscal_rejections"] == REJECTIONS
    assert "arca_rechazos" in sql
    assert "last_error" not in sql and INTERNAL not in json.dumps(body)


@pytest.mark.parametrize("status", ["pending_cae", "authorized", "voided"])
async def test_by_receipt_reports_nothing_outside_rejected(status):
    body, _ = await _by_receipt(status)

    assert body["fiscal_rejections"] is None


async def test_the_order_detail_reads_the_same_fiscal_state_as_the_list():
    """La venta generada de un presupuesto o remito lee el DETALLE: sin las
    columnas del comprobante se veía «En trámite» aunque estuviera rechazado."""
    conn = AsyncMock()
    conn.fetchrow = AsyncMock(return_value=None)
    await SalesOrderRepository(conn).get_order(str(uuid.uuid4()), str(TEST_ACCOUNT_ID))
    sql = _normalized(conn.fetchrow.await_args.args[0])

    assert ONLY_REJECTED in sql
    assert "fd.status AS fiscal_document_status" in sql
    assert "AND fd.account_id = so.account_id" in sql
    assert "fd.last_error" not in sql
