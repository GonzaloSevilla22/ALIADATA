"""fiscal-config-rol-guard (Entrega A, backend) — la configuración fiscal es del dueño y del administrador.

El perfil fiscal y el alta y la baja de puntos de venta se autorizaban con `require_role` (el rol de
PLATAFORMA del token, que todo usuario tiene). Ahora exigen `CAN_CONFIGURE`, resuelta contra la base
(capacidad sensible) y con el 403 como RFC 7807 `insufficient_role`. De paso se retira la carga de
certificado por cuenta (design D7).
"""
from __future__ import annotations

import json
import uuid
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from backend.core.errors import ProblemHTTPException
from backend.schemas.fiscal import FiscalProfileCreate, PointOfSaleCreate
from backend.services.fiscal import fiscal_profile_service as svc
from backend.tests.conftest import TEST_ACCOUNT_ID, account_roles_fetchval, tenant_token

ACCOUNT_ID = str(TEST_ACCOUNT_ID)
PV_ID = str(uuid.UUID("cccccccc-cccc-cccc-cccc-cccccccccccc"))
PROFILE_ID = str(uuid.UUID("dddddddd-dddd-dddd-dddd-dddddddddddd"))

PROFILE_ROW = {
    "id": PROFILE_ID,
    "account_id": ACCOUNT_ID,
    "cuit": "20-12345678-6",
    "iva_condition": "monotributista",
    "iibb_condition": None,
    "ambiente": "homologacion",
    "certificado_afip_path": None,
    "delegacion_autorizada": False,
    "created_at": "2026-06-23T00:00:00Z",
}
PV_ROW = {
    "id": PV_ID,
    "account_id": ACCOUNT_ID,
    "fiscal_profile_id": PROFILE_ID,
    "branch_id": None,
    "numero": 3,
    "is_active": True,
    "is_default": False,
    "created_at": "2026-06-23T00:00:00Z",
}
PROFILE_BODY = {"cuit": "20-12345678-6", "iva_condition": "monotributista"}

NON_CONFIGURING = ["seller", "cashier", "stock", "purchases", "accountant", "viewer"]
CONFIGURING = ["owner", "admin"]


def _auth(*claim_roles: str, platform_role: str = "user") -> dict:
    return {
        "user_id": "11111111-1111-1111-1111-111111111111",
        "role": platform_role,
        "account_role": None,
        "account_roles": list(claim_roles),
        "account_id": ACCOUNT_ID,
        "plan": "pro",
    }


def _conn(db_roles: list[str]) -> AsyncMock:
    conn = AsyncMock()
    conn.fetchval = account_roles_fetchval(db_roles)
    return conn


def _repos() -> tuple[AsyncMock, AsyncMock]:
    profile_repo = AsyncMock()
    profile_repo.upsert.return_value = PROFILE_ROW
    profile_repo.get_by_account_id.return_value = PROFILE_ROW
    pv_repo = AsyncMock()
    pv_repo.create.return_value = PV_ROW
    pv_repo.deactivate.return_value = {**PV_ROW, "is_active": False}
    return profile_repo, pv_repo


async def _upsert(profile_repo, pv_repo, auth, conn):
    return await svc.upsert_fiscal_profile(
        profile_repo, auth, ACCOUNT_ID, FiscalProfileCreate(**PROFILE_BODY), conn=conn
    )


async def _create_pv(profile_repo, pv_repo, auth, conn):
    return await svc.create_point_of_sale(
        pv_repo, profile_repo, auth, ACCOUNT_ID, PointOfSaleCreate(numero=3), conn=conn
    )


async def _deactivate_pv(profile_repo, pv_repo, auth, conn):
    return await svc.deactivate_point_of_sale(pv_repo, auth, ACCOUNT_ID, PV_ID, conn=conn)


WRITES = [_upsert, _create_pv, _deactivate_pv]


# ── Servicios ─────────────────────────────────────────────────────────────────


@pytest.mark.parametrize("write", WRITES)
@pytest.mark.parametrize("role", NON_CONFIGURING)
async def test_write_by_non_configuring_role_is_403_without_touching_the_repo(write, role):
    profile_repo, pv_repo = _repos()

    with pytest.raises(ProblemHTTPException) as exc:
        await write(profile_repo, pv_repo, _auth(role), _conn([role]))

    assert exc.value.status_code == 403
    assert exc.value.code == "insufficient_role"
    assert profile_repo.method_calls == []
    assert pv_repo.method_calls == []


@pytest.mark.parametrize(
    ("write", "repo_index", "method"),
    [(_upsert, 0, "upsert"), (_create_pv, 1, "create"), (_deactivate_pv, 1, "deactivate")],
)
@pytest.mark.parametrize("role", CONFIGURING)
async def test_write_by_owner_or_admin_reaches_the_repo(write, repo_index, method, role):
    repos = _repos()

    await write(*repos, _auth(role), _conn([role]))

    getattr(repos[repo_index], method).assert_awaited_once()


@pytest.mark.parametrize("write", WRITES)
async def test_admin_claim_revoked_in_the_database_is_403(write):
    """`CAN_CONFIGURE` es sensible: el claim es un caché, la base es la autoridad."""
    profile_repo, pv_repo = _repos()
    conn = _conn(["seller"])

    with pytest.raises(ProblemHTTPException) as exc:
        await write(profile_repo, pv_repo, _auth("admin"), conn)

    assert exc.value.code == "insufficient_role"
    assert "rpc_my_active_account_roles" in conn.fetchval.await_args.args[0]
    assert profile_repo.method_calls == []
    assert pv_repo.method_calls == []


@pytest.mark.parametrize("write", WRITES)
async def test_platform_role_outside_user_and_admin_is_still_403(write):
    """El guard de plataforma se conserva delante del de la cuenta."""
    profile_repo, pv_repo = _repos()

    with pytest.raises(Exception) as exc:
        await write(profile_repo, pv_repo, _auth("owner", platform_role="member"), _conn(["owner"]))

    assert exc.value.status_code == 403
    assert profile_repo.method_calls == []
    assert pv_repo.method_calls == []


@pytest.mark.parametrize(
    "write",
    [
        lambda repo, conn: svc.set_default_point_of_sale(repo, _auth("seller"), ACCOUNT_ID, PV_ID, conn=conn),
        lambda repo, conn: svc.clear_default_point_of_sale(repo, _auth("seller"), ACCOUNT_ID, conn=conn),
    ],
    ids=["set_default", "clear_default"],
)
async def test_default_point_of_sale_rejection_carries_the_same_code(write):
    repo = AsyncMock()

    with pytest.raises(ProblemHTTPException) as exc:
        await write(repo, _conn(["seller"]))

    assert exc.value.code == "insufficient_role"
    assert repo.method_calls == []


# ── HTTP: el router entrega la conexión al service ────────────────────────────


@pytest.mark.parametrize(
    ("method", "path", "body"),
    [
        ("POST", "/fiscal/profile", PROFILE_BODY),
        ("PUT", "/fiscal/profile", PROFILE_BODY),
        ("POST", "/fiscal/points-of-sale", {"numero": 3}),
        ("PATCH", f"/fiscal/points-of-sale/{PV_ID}", None),
    ],
)
async def test_http_write_by_a_seller_is_403_problem(async_client, mock_pool, method, path, body):
    pool, conn = mock_pool
    conn.fetchval = account_roles_fetchval(["seller"], otherwise=TEST_ACCOUNT_ID)

    with patch("backend.core.database.pool", pool):
        response = await async_client.request(
            method, path, json=body, headers={"Authorization": f"Bearer {tenant_token(['seller'])}"}
        )

    assert response.status_code == 403
    assert response.json()["code"] == "insufficient_role"
    conn.fetchrow.assert_not_awaited()


# ── Retiro del certificado por cuenta (design D7) ─────────────────────────────


@pytest.mark.parametrize(
    ("method", "path", "body"),
    [
        ("POST", "/fiscal/profile/cert-upload-url",
         {"filename": "cert.crt", "content_type": "application/x-pem-file", "kind": "cert"}),
        ("PUT", "/fiscal/profile/cert-path", {"path": f"{ACCOUNT_ID}/afip.crt"}),
    ],
)
async def test_certificate_routes_no_longer_exist(async_client, mock_pool, method, path, body):
    pool, conn = mock_pool
    conn.fetchval = account_roles_fetchval(["owner"], otherwise=TEST_ACCOUNT_ID)

    with patch("backend.core.database.pool", pool):
        response = await async_client.request(
            method, path, json=body, headers={"Authorization": f"Bearer {tenant_token(['owner'])}"}
        )

    assert response.status_code in (404, 405)


async def test_certificate_path_sent_by_the_client_never_reaches_the_repo():
    repo = AsyncMock()
    repo.upsert.return_value = PROFILE_ROW
    payload = FiscalProfileCreate(**PROFILE_BODY, certificado_afip_path="otra-cuenta/afip.crt")

    await svc.upsert_fiscal_profile(repo, _auth("owner"), ACCOUNT_ID, payload, conn=_conn(["owner"]))

    assert "certificado_afip_path" not in repo.upsert.await_args.args[1]


async def test_certificate_path_is_not_part_of_the_patch_the_database_receives():
    """La función rechaza esa clave: el pedido real, armado por el repository, no la lleva."""
    from backend.repositories.fiscal_profile_repository import FiscalProfileRepository

    conn = _conn(["owner"])
    roles = conn.fetchval
    sent: list[str] = []

    async def fetchval(query, *args):
        if "rpc_upsert_fiscal_profile" in query:
            sent.append(args[0])
            return json.dumps(PROFILE_ROW)
        return await roles(query, *args)

    conn.fetchval = fetchval
    payload = FiscalProfileCreate(**PROFILE_BODY, certificado_afip_path="otra-cuenta/afip.crt")

    await svc.upsert_fiscal_profile(
        FiscalProfileRepository(conn), _auth("owner"), ACCOUNT_ID, payload, conn=conn
    )

    assert [json.loads(patch_json) for patch_json in sent] == [PROFILE_BODY]

