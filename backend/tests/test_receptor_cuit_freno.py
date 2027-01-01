"""
receptor-cuit-padron-arca, Entrega A — backend: capacidad de confirmar el CUIT,
`POST /fiscal/receptor-checks/confirm`, el código del freno en la emisión y el
borrado de los datos fiscales del cliente.

Base simulada: las reglas del freno las decide la base (`rpc_confirm_receptor_cuit`,
`rpc_emit_pending_cae`) y las cubre su gate SQL. CUIT inventados.
"""
from __future__ import annotations

import re
import uuid
from pathlib import Path
from unittest.mock import AsyncMock, patch

import asyncpg
import pytest

from backend.core import rbac
from backend.repositories.client_repository import ClientRepository
from backend.schemas.clients import ClientUpdate
from backend.services import clients as client_service
from backend.tests.conftest import TEST_ACCOUNT_ID, make_token

CLIENT_ID = "cccccccc-cccc-cccc-cccc-cccccccccccc"
ORDER_ID = "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
CONFIRM_PATH = "/fiscal/receptor-checks/confirm"
EMIT_PATH = f"/sales-orders/{ORDER_ID}/emit-invoice"
CONFIRM_RPC = "rpc_confirm_receptor_cuit"


def _pg_error(sqlstate: str, message: str):
    error = asyncpg.exceptions.RaiseError(message)
    error.sqlstate = sqlstate
    error.detail = None
    return error


class _Db:
    """Despacha `fetchval`/`fetchrow` por el texto de la consulta."""

    def __init__(self, *, roles=("owner",), client_exists=True, confirm_error=None, emit_error=None):
        self.roles = list(roles)
        self.client_exists = client_exists
        self.confirm_error = confirm_error
        self.emit_error = emit_error
        self.queries: list[tuple[str, tuple]] = []

    async def fetchval(self, query, *args):
        self.queries.append((query, args))
        if "rpc_my_active_account_roles" in query:
            return self.roles
        if CONFIRM_RPC in query and self.confirm_error:
            raise self.confirm_error
        return None

    async def fetchrow(self, query, *args):
        self.queries.append((query, args))
        if "FROM clients" in query:
            return {"id": CLIENT_ID} if self.client_exists else None
        if "fiscal_profiles" in query:
            return {"iva_condition": "monotributista", "cuit": "20333333336",
                    "ambiente": "homologacion"}
        if self.emit_error:
            raise self.emit_error
        return None

    def called(self, needle: str) -> list[tuple]:
        return [args for query, args in self.queries if needle in query]


async def _post(async_client, mock_pool, db: _Db, path: str, body: dict):
    pool, conn = mock_pool
    conn.fetchval = AsyncMock(side_effect=db.fetchval)
    conn.fetchrow = AsyncMock(side_effect=db.fetchrow)
    with patch("backend.core.database.pool", pool):
        return await async_client.post(
            path, json=body,
            headers={"Authorization": f"Bearer {make_token({'role': 'user'})}"},
        )


# ── 4.1 — Capacidad ──────────────────────────────────────────────────────────

def test_can_confirm_receptor_is_owner_and_admin():
    assert rbac.CAN_CONFIRM_RECEPTOR == frozenset({"owner", "admin"})
    # Se decide contra la base: un rol revocado deja de confirmar sin esperar al token.
    assert rbac.is_sensitive_capability(rbac.CAN_CONFIRM_RECEPTOR)


# ── 4.2 — POST /fiscal/receptor-checks/confirm ───────────────────────────────

class TestConfirmReceptorCuit:
    @pytest.mark.parametrize("role", ["owner", "admin"])
    async def test_confirms_passing_only_the_client_id(self, async_client, mock_pool, role):
        db = _Db(roles=[role])

        response = await _post(async_client, mock_pool, db, CONFIRM_PATH, {"client_id": CLIENT_ID})

        assert response.status_code == 204, response.text
        assert db.called(CONFIRM_RPC) == [(uuid.UUID(CLIENT_ID),)]
        # Tenencia explícita: la ficha se busca en la cuenta activa.
        assert db.called("FROM clients") == [(CLIENT_ID, str(TEST_ACCOUNT_ID))]

    @pytest.mark.parametrize("role", ["seller", "cashier", "accountant"])
    async def test_other_roles_get_403_without_reaching_the_rpc(self, async_client, mock_pool, role):
        db = _Db(roles=[role])

        response = await _post(async_client, mock_pool, db, CONFIRM_PATH, {"client_id": CLIENT_ID})

        assert response.status_code == 403
        assert response.headers["content-type"].startswith("application/problem+json")
        assert response.json()["code"] == "insufficient_role"
        assert db.called(CONFIRM_RPC) == []

    async def test_client_of_another_account_is_404_without_reaching_the_rpc(
        self, async_client, mock_pool,
    ):
        db = _Db(client_exists=False)

        response = await _post(async_client, mock_pool, db, CONFIRM_PATH, {"client_id": CLIENT_ID})

        assert response.status_code == 404
        assert response.headers["content-type"].startswith("application/problem+json")
        assert response.json()["code"] == "client_not_found"
        assert db.called(CONFIRM_RPC) == []

    @pytest.mark.parametrize("sqlstate,message,status,code", [
        ("P0409", "receptor_block_not_active: no hay un freno que confirmar", 409,
         "receptor_block_not_active"),
        ("P0404", "client_not_found: el cliente no existe", 404, "client_not_found"),
        ("P0403", "insufficient_role: sólo dueño o administrador", 403, "insufficient_role"),
    ])
    async def test_rpc_rejections_are_problem_json(
        self, async_client, mock_pool, sqlstate, message, status, code,
    ):
        db = _Db(confirm_error=_pg_error(sqlstate, message))

        response = await _post(async_client, mock_pool, db, CONFIRM_PATH, {"client_id": CLIENT_ID})

        assert response.status_code == status
        assert response.headers["content-type"].startswith("application/problem+json")
        assert response.json()["code"] == code

    @pytest.mark.parametrize("extra", [
        {"cuit": "30712345671"}, {"ambiente": "produccion"}, {"confirmed_at": "2026-01-01"},
    ])
    async def test_cuit_ambiente_and_date_are_not_accepted(self, async_client, mock_pool, extra):
        db = _Db()

        response = await _post(async_client, mock_pool, db, CONFIRM_PATH,
                               {"client_id": CLIENT_ID, **extra})

        assert response.status_code == 422
        assert db.called(CONFIRM_RPC) == []


# ── 4.3 — La emisión devuelve el código del freno ────────────────────────────

class TestEmissionReturnsTheBlockCode:
    @pytest.mark.parametrize("code", ["client_cuit_observed", "client_cuit_not_in_padron"])
    async def test_factura_c_rejection_carries_the_code(self, async_client, mock_pool, code):
        db = _Db(emit_error=_pg_error("P0422", f"{code}: ARCA avisó que el CUIT no existe"))

        response = await _post(async_client, mock_pool, db, EMIT_PATH, {})

        assert response.status_code == 409
        assert response.headers["content-type"].startswith("application/problem+json")
        assert response.json()["code"] == code

    async def test_other_p0422_rejections_keep_their_shape(self, async_client, mock_pool):
        db = _Db(emit_error=_pg_error("P0422", "no_active_point_of_sale: sin puntos de venta"))

        response = await _post(async_client, mock_pool, db, EMIT_PATH, {})

        assert response.status_code == 409
        assert response.json()["code"] == "http_error"
        assert "no_active_point_of_sale" in response.json()["detail"]


    async def test_direct_fiscal_emit_keeps_the_code_as_422(self, async_client, mock_pool):
        """Caracterización: `POST /fiscal/documents/emit` ya traducía con el `code` estable."""
        db = _Db(emit_error=_pg_error("P0422", "client_cuit_observed: ARCA avisó que no existe"))

        response = await _post(async_client, mock_pool, db, "/fiscal/documents/emit", {
            "comprobante_type": "factura_c", "total": "100.00",
            "receptor_doc_tipo": 80, "receptor_doc_nro": "30712345671",
        })

        assert response.status_code == 422, response.text
        assert response.json()["code"] == "client_cuit_observed"


# ── 4.4 — PUT /clients/{id}: vaciar un dato fiscal tiene efecto ──────────────

async def _update(payload: dict) -> tuple[str, tuple]:
    conn = AsyncMock()
    conn.fetchrow = AsyncMock(return_value={"id": CLIENT_ID})
    await client_service.update_client(
        ClientRepository(conn), {"role": "user"}, str(TEST_ACCOUNT_ID), CLIENT_ID,
        ClientUpdate(**payload),
    )
    query, *args = conn.fetchrow.call_args.args
    return query, tuple(args)


class TestClearingFiscalData:
    @pytest.mark.parametrize("field", ["tax_id", "iva_condition", "legal_name"])
    async def test_explicit_null_clears_the_column(self, field):
        query, args = await _update({field: None})

        assert query.startswith("UPDATE clients SET " + field + " = $3 ")
        assert args[2:] == (None,)

    @pytest.mark.parametrize("field", ["tax_id", "legal_name"])
    async def test_blank_string_clears_too(self, field):
        query, args = await _update({field: "   "})

        assert f"{field} = $3" in query
        assert args[2:] == (None,)

    async def test_fields_not_named_are_preserved(self):
        query, args = await _update({"phone": "2615550000"})

        assert query.startswith("UPDATE clients SET phone = $3 WHERE")
        for field in ("tax_id", "iva_condition", "legal_name"):
            assert field not in query
        assert args[2:] == ("2615550000",)

    async def test_values_are_still_written(self):
        query, args = await _update({"tax_id": "30712345671", "iva_condition": "exento",
                                     "legal_name": "Cliente Uno"})

        assert args[2:] == ("30712345671", "exento", "Cliente Uno")

    async def test_name_null_is_still_ignored(self):
        query, _ = await _update({"name": None, "email": None, "phone": "1"})

        assert "name" not in query and "email" not in query


# ── 4.1 — La capacidad, atada a la base ──────────────────────────────────────

def test_database_and_frontend_declare_the_same_confirm_roles():
    root = Path(__file__).resolve().parents[2]
    sql = (root / "supabase/migrations/20261104000001_receptor_cuit_freno.sql").read_text(encoding="utf-8")
    body = re.search(
        r"FUNCTION public\.rpc_confirm_receptor_cuit\(.*?AS\s+(\$\w*\$)(.*?)\1", sql, re.S,
    )
    assert body, "la migración no define rpc_confirm_receptor_cuit"
    in_database = re.findall(
        r"_account_assert_capability\(\s*\w+\s*,\s*ARRAY\[([^\]]*)\]", re.sub(r"--[^\n]*", "", body.group(2)),
    )
    source = (root / "frontend/lib/rbac-capabilities.ts").read_text(encoding="utf-8")
    in_frontend = re.search(r"CAN_CONFIRM_RECEPTOR: readonly OrgRole\[\] = \[([^\]]*)\]", source)

    assert len(in_database) == 1 and in_frontend
    assert set(re.findall(r"'([a-z_]+)'", in_database[0])) == set(rbac.CAN_CONFIRM_RECEPTOR)
    assert set(re.findall(r'"([a-z_]+)"', in_frontend.group(1))) == set(rbac.CAN_CONFIRM_RECEPTOR)
