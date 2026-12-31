"""fiscal-config-rol-guard (Entrega B, backend) — facturar es del dueño, el administrador, el vendedor y el cajero.

Las cuatro puertas de «Facturar» (vista previa, promoción de la venta manual, emisión de la orden y emisión sin
venta) se autorizaban con `require_role` (el rol de PLATAFORMA del token, que todo usuario tiene). Ahora exigen
`CAN_INVOICE`, con el 403 como RFC 7807 `insufficient_role` y sin tocar la base de dominio.
"""
from __future__ import annotations

import json
import re
import uuid
from pathlib import Path
from unittest.mock import AsyncMock, patch

import pytest

from backend.core.errors import ProblemHTTPException
from backend.schemas.fiscal import EmitPendingCAERequest
from backend.services import sales as sales_service
from backend.services import sales_orders as so_service
from backend.services.fiscal import fiscal_profile_service as fiscal_service
from backend.tests.conftest import TEST_ACCOUNT_ID, account_roles_fetchval, tenant_token

REPO = Path(__file__).resolve().parents[2]
MIGRATION = REPO / "supabase" / "migrations" / "20261101000001_fiscal_emision_rol_guard.sql"
FRONTEND_CAPABILITIES = REPO / "frontend" / "lib" / "rbac-capabilities.ts"

ACCOUNT_ID = str(TEST_ACCOUNT_ID)
ORDER_ID = str(uuid.UUID("eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"))
OPERATION_ID = str(uuid.UUID("cccccccc-cccc-cccc-cccc-cccccccccccc"))

EMITTING = ["owner", "admin", "seller", "cashier"]
NOT_EMITTING = ["stock", "purchases", "accountant", "viewer"]

EMITTED = {
    "fiscal_document_id": "dddddddd-dddd-dddd-dddd-dddddddddddd",
    "point_of_sale_id": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb",
    "punto_de_venta": 1,
    "comprobante_type": "factura_c",
    "number": 1,
    "status": "pending_cae",
    "sales_order_id": ORDER_ID,
}


def _auth(*claim_roles: str, platform_role: str = "user") -> dict:
    return {
        "user_id": "11111111-1111-1111-1111-111111111111",
        "role": platform_role,
        "account_role": None,
        "account_roles": list(claim_roles),
        "account_id": ACCOUNT_ID,
        "plan": "pro",
    }


def _conn(db_roles: list[str] | None = None) -> AsyncMock:
    conn = AsyncMock()
    conn.fetchval = account_roles_fetchval(db_roles or [])
    conn.fetchrow = AsyncMock(return_value={"result": json.dumps(EMITTED)})
    return conn


# Cada puerta: (llamada al service, método del repo que sólo puede tocarse autorizado).


async def _emit_invoice(repo, auth, conn):
    profile_repo = AsyncMock()
    profile_repo.get_by_account_id.return_value = {"iva_condition": "monotributista"}
    return await so_service.emit_invoice(
        repo=repo, auth=auth, sales_order_id=ORDER_ID, point_of_sale_id=None,
        profile_repo=profile_repo, account_id=ACCOUNT_ID, conn=conn,
    )


async def _preview(repo, auth, conn):
    return await so_service.get_invoice_preview(repo, auth, ORDER_ID, conn=conn)


async def _promote(repo, auth, conn):
    return await sales_service.promote_to_order(repo, auth, OPERATION_ID, conn=conn)


async def _emit_without_sale(repo, auth, conn):
    payload = EmitPendingCAERequest(comprobante_type="factura_c", total=1000.0)
    return await fiscal_service.emit_pending_cae(conn, auth, ACCOUNT_ID, payload)


DOORS = [_emit_invoice, _preview, _promote, _emit_without_sale]
DOOR_IDS = ["emit_invoice", "invoice_preview", "promote_to_order", "emit_pending_cae"]


def _repo() -> AsyncMock:
    repo = AsyncMock()
    repo.emit_sale_invoice.return_value = EMITTED
    repo.preview_sale_invoice.return_value = {"blockers": [], "total": 100,
                                              "comprobante_type": "factura_b",
                                              "receptor": {"doc_tipo": 99, "doc_nro": "0"}}
    repo.promote_to_order.return_value = {"sales_order_id": ORDER_ID, "replayed": False}
    return repo


def _domain_calls(repo: AsyncMock, conn: AsyncMock) -> list:
    return [*repo.method_calls, *conn.fetchrow.await_args_list]


@pytest.mark.parametrize("door", DOORS, ids=DOOR_IDS)
@pytest.mark.parametrize("role", NOT_EMITTING)
async def test_a_role_that_does_not_invoice_is_403_without_reaching_the_domain(door, role):
    repo, conn = _repo(), _conn([role])

    with pytest.raises(ProblemHTTPException) as exc:
        await door(repo, _auth(role), conn)

    assert exc.value.status_code == 403
    assert exc.value.code == "insufficient_role"
    assert _domain_calls(repo, conn) == []


@pytest.mark.parametrize("door", DOORS, ids=DOOR_IDS)
@pytest.mark.parametrize("role", EMITTING)
async def test_a_role_that_invoices_gets_through(door, role):
    repo, conn = _repo(), _conn([role])

    await door(repo, _auth(role), conn)

    assert _domain_calls(repo, conn) != []


@pytest.mark.parametrize("door", DOORS, ids=DOOR_IDS)
@pytest.mark.parametrize(("db_roles", "allowed"), [(["cashier"], True), (["stock"], False)])
async def test_a_token_without_role_claims_is_decided_by_the_database(door, db_roles, allowed):
    repo, conn = _repo(), _conn(db_roles)
    auth = {**_auth(), "account_roles": None, "account_id": None}

    if allowed:
        await door(repo, auth, conn)
        assert _domain_calls(repo, conn) != []
    else:
        with pytest.raises(ProblemHTTPException) as exc:
            await door(repo, auth, conn)
        assert exc.value.code == "insufficient_role"
        assert _domain_calls(repo, conn) == []


@pytest.mark.parametrize("door", DOORS, ids=DOOR_IDS)
async def test_one_emitting_role_among_several_is_enough(door):
    repo, conn = _repo(), _conn(["stock", "seller"])

    await door(repo, _auth("stock", "seller"), conn)

    assert _domain_calls(repo, conn) != []


@pytest.mark.parametrize("door", DOORS, ids=DOOR_IDS)
async def test_platform_role_outside_user_and_admin_is_still_403(door):
    """El guard de plataforma se conserva delante del de la cuenta."""
    repo, conn = _repo(), _conn(["owner"])

    with pytest.raises(Exception) as exc:
        await door(repo, _auth("owner", platform_role="member"), conn)

    assert exc.value.status_code == 403
    assert _domain_calls(repo, conn) == []


# ── HTTP: el router entrega la conexión al service ────────────────────────────

HTTP_DOORS = [
    ("POST", f"/sales-orders/{ORDER_ID}/emit-invoice", None),
    ("GET", f"/sales-orders/{ORDER_ID}/invoice-preview", None),
    ("POST", f"/sales/{OPERATION_ID}/promote-to-order", None),
    ("POST", "/fiscal/documents/emit", {"comprobante_type": "factura_c", "total": 1000}),
]


@pytest.mark.parametrize(("method", "path", "body"), HTTP_DOORS)
async def test_http_by_a_stock_user_is_403_problem(async_client, mock_pool, method, path, body):
    pool, conn = mock_pool
    conn.fetchval = account_roles_fetchval(["stock"], otherwise=TEST_ACCOUNT_ID)

    with patch("backend.core.database.pool", pool):
        response = await async_client.request(
            method, path, json=body, headers={"Authorization": f"Bearer {tenant_token(['stock'])}"}
        )

    assert response.status_code == 403
    assert response.headers["content-type"].startswith("application/problem+json")
    assert response.json()["code"] == "insufficient_role"
    conn.fetchrow.assert_not_awaited()


# ── Una regla, tres capas ────────────────────────────────────────────────────


def test_can_invoice_is_the_four_emitting_roles_and_not_sensitive():
    from backend.core.rbac import CAN_INVOICE, is_sensitive_capability

    assert CAN_INVOICE == frozenset(EMITTING)
    assert not is_sensitive_capability(CAN_INVOICE)


def test_frontend_declares_the_same_roles():
    from backend.core.rbac import CAN_INVOICE

    source = FRONTEND_CAPABILITIES.read_text(encoding="utf-8")
    match = re.search(r"export const CAN_INVOICE: readonly OrgRole\[\] = \[([^\]]*)\]", source)

    assert match, "frontend/lib/rbac-capabilities.ts no declara CAN_INVOICE"
    assert set(re.findall(r'"([a-z_]+)"', match.group(1))) == set(CAN_INVOICE)


def _emit_guard_roles(sql: str) -> list[set[str]]:
    """Los `ARRAY[...]` de cada `_account_assert_capability` del cuerpo de `rpc_emit_pending_cae`."""
    body = re.search(
        r"CREATE (?:OR REPLACE )?FUNCTION public\.rpc_emit_pending_cae\(.*?AS\s+(\$\w*\$)(.*?)\1", sql, re.S
    )
    assert body, "la migración no define public.rpc_emit_pending_cae"
    code = re.sub(r"--[^\n]*", "", body.group(2))
    return [
        set(re.findall(r"'([a-z_]+)'", array))
        for array in re.findall(r"_account_assert_capability\(\s*[\w.]+\s*,\s*ARRAY\[([^\]]*)\]", code)
    ]


@pytest.mark.skipif(
    not MIGRATION.exists(),
    reason="la migración 20261101000001 (Entrega B, base) todavía no está en esta rama: se integra después",
)
def test_the_migration_declares_the_same_roles():
    from backend.core.rbac import CAN_INVOICE

    assert _emit_guard_roles(MIGRATION.read_text(encoding="utf-8")) == [set(CAN_INVOICE)]


def test_the_migration_reader_finds_the_array_in_the_function_body():
    """El lector del test de arriba, probado sin la migración: ignora comentarios y otras funciones."""
    sql = """
    CREATE OR REPLACE FUNCTION public.otra() RETURNS void LANGUAGE plpgsql AS $function$
    BEGIN PERFORM public._account_assert_capability(v_account_id, ARRAY['owner'], 'x'); END $function$;
    CREATE OR REPLACE FUNCTION public.rpc_emit_pending_cae(p_total numeric)
    RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER AS $function$
    BEGIN
      -- PERFORM public._account_assert_capability(v_account_id, ARRAY['viewer'], 'viejo');
      PERFORM public._account_assert_capability(
        v_account_id, ARRAY['owner', 'admin', 'seller', 'cashier'], 'sin permiso');
    END $function$;
    """

    assert _emit_guard_roles(sql) == [set(EMITTING)]
