"""fiscal-config-rol-guard (Entrega C2, design D11) — el backend guarda el perfil por la función.

`rpc_upsert_fiscal_profile(p_patch jsonb)` es la vía de escritura: el backend manda SÓLO las
claves que llegaron en el pedido, así que guardar nunca cambia lo que no se envió (antes un
cuerpo sin `ambiente` devolvía la cuenta a homologación). CUIT sintéticos.
"""
from __future__ import annotations

import json
import uuid
from decimal import Decimal
from unittest.mock import AsyncMock, patch

import asyncpg
import pytest
from pydantic import ValidationError

from backend.core.errors import ProblemHTTPException
from backend.repositories.fiscal_profile_repository import FiscalProfileRepository
from backend.schemas.fiscal import FiscalProfileCreate, FiscalProfileOut
from backend.services.fiscal import fiscal_profile_service as svc
from backend.tests.conftest import TEST_ACCOUNT_ID, account_roles_fetchval, tenant_token

ACCOUNT_ID = str(TEST_ACCOUNT_ID)
CUIT = "20-12345678-6"

# Lo que devuelve la función: to_jsonb(fila), con la escala de numeric(5,2).
RPC_ROW = (
    '{"id": "ffffffff-ffff-ffff-ffff-ffffffffffff", "account_id": "' + ACCOUNT_ID + '", '
    '"cuit": "20-12345678-6", "iva_condition": "monotributista", "iibb_condition": null, '
    '"ambiente": "produccion", "certificado_afip_path": null, "delegacion_autorizada": false, '
    '"created_at": "2026-06-27T00:00:00.123456+00:00", "razon_social": null, '
    '"nombre_fantasia": null, "domicilio_comercial": null, "iibb_numero": null, '
    '"inicio_actividades": "2019-03-01", "iva_rate_default": 21.00, '
    '"factura_a_modalidad": null, "factura_a_confirmada_at": null}'
)


def _conn(row: str = RPC_ROW, *, error: Exception | None = None) -> AsyncMock:
    """Conexión de un dueño: el guard de rol consulta por `fetchval` igual que el guardado."""
    roles = account_roles_fetchval(["owner"])

    async def fetchval(query, *args):
        if "rpc_upsert_fiscal_profile" in query:
            if error is not None:
                raise error
            return row
        return await roles(query, *args)

    conn = AsyncMock()
    conn.fetchval = AsyncMock(side_effect=fetchval)
    return conn


def _saved(conn: AsyncMock) -> dict:
    (call,) = [c for c in conn.fetchval.await_args_list if "rpc_upsert_fiscal_profile" in c.args[0]]
    return json.loads(call.args[1])


def _pg_error(sqlstate: str, message: str) -> asyncpg.PostgresError:
    """Instancia con `sqlstate`: una subclase quedaría registrada en asyncpg."""
    error = asyncpg.PostgresError(message)
    error.sqlstate = sqlstate
    return error


# ── Schema ───────────────────────────────────────────────────────────────────

class TestSchema:
    def test_no_field_is_required_and_the_environment_has_no_default(self):
        payload = FiscalProfileCreate()

        assert payload.model_dump(exclude_unset=True) == {}
        assert (payload.cuit, payload.iva_condition, payload.ambiente) == (None, None, None)

    @pytest.mark.parametrize(
        "cuit", ["20-12345678-0", "20123456789", "30-71234567-0", "20-1234567-6", "abc", ""]
    )
    def test_an_invalid_cuit_is_rejected(self, cuit):
        with pytest.raises(ValidationError, match="cuit"):
            FiscalProfileCreate(cuit=cuit)

    @pytest.mark.parametrize("cuit", ["20-12345678-6", "30712345671", " 20-12345678-6 "])
    def test_a_valid_cuit_is_accepted_trimmed(self, cuit):
        assert FiscalProfileCreate(cuit=cuit).cuit == cuit.strip()

    @pytest.mark.parametrize(
        "field", ["cuit", "iva_condition", "ambiente", "delegacion_autorizada", "iva_rate_default"]
    )
    def test_an_explicit_null_is_rejected_where_the_column_does_not_admit_it(self, field):
        with pytest.raises(ValidationError, match=field):
            FiscalProfileCreate(**{field: None})

    @pytest.mark.parametrize(
        "field",
        ["iibb_condition", "razon_social", "nombre_fantasia", "domicilio_comercial",
         "iibb_numero", "inicio_actividades", "factura_a_modalidad"],
    )
    def test_an_explicit_null_travels_where_it_erases(self, field):
        assert FiscalProfileCreate(**{field: None}).model_dump(exclude_unset=True) == {field: None}


# ── Repository ───────────────────────────────────────────────────────────────

class TestRepository:
    async def test_calls_the_database_function_with_the_patch_as_json(self):
        conn = _conn()

        await FiscalProfileRepository(conn).upsert(
            ACCOUNT_ID,
            FiscalProfileCreate(
                inicio_actividades="2019-03-01", iva_rate_default="10.5",
                razon_social=None, delegacion_autorizada=False,
            ).model_dump(exclude_unset=True),
        )

        query = conn.fetchval.await_args.args[0]
        assert "public.rpc_upsert_fiscal_profile($1::jsonb)" in query
        assert _saved(conn) == {
            "inicio_actividades": "2019-03-01", "iva_rate_default": 10.5,
            "razon_social": None, "delegacion_autorizada": False,
        }
        conn.fetchrow.assert_not_awaited()

    async def test_returns_the_row_with_the_shape_the_api_already_answers(self):
        row = await FiscalProfileRepository(_conn()).upsert(ACCOUNT_ID, {})

        out = FiscalProfileOut(**row).model_dump(mode="json")
        assert out["iva_rate_default"] == "21.00"
        assert out["inicio_actividades"] == "2019-03-01"
        assert out["created_at"] == "2026-06-27T00:00:00.123456Z"
        assert out["factura_a_habilitacion_pendiente"] is False

    async def test_a_row_of_another_account_is_an_error(self):
        """La función resuelve la cuenta sola: si no es la que el backend esperaba, el
        request falla y su transacción se revierte."""
        other = str(uuid.UUID("99999999-9999-9999-9999-999999999999"))

        with pytest.raises(RuntimeError, match="fiscal_profile_account_mismatch"):
            await FiscalProfileRepository(_conn()).upsert(other, {})

    async def test_an_uuid_account_is_compared_by_value(self):
        row = await FiscalProfileRepository(_conn()).upsert(TEST_ACCOUNT_ID, {})

        assert row["account_id"] == ACCOUNT_ID


# ── Service y endpoint ───────────────────────────────────────────────────────

async def _put(async_client, mock_pool, body: dict, conn_error: Exception | None = None):
    pool, conn = mock_pool
    fake = _conn(error=conn_error)
    conn.fetchval = fake.fetchval
    with patch("backend.core.database.pool", pool):
        response = await async_client.put(
            "/fiscal/profile", json=body,
            headers={"Authorization": f"Bearer {tenant_token(['owner'])}"},
        )
    return response, conn


class TestEndpoint:
    @pytest.mark.parametrize(
        "body",
        [{"razon_social": "Emisora SRL"},
         {"ambiente": "produccion"},
         {"cuit": CUIT, "iva_condition": "monotributista"},
         {"nombre_fantasia": None, "iibb_condition": None}],
    )
    async def test_only_the_keys_of_the_body_reach_the_database(self, async_client, mock_pool, body):
        response, conn = await _put(async_client, mock_pool, body)

        assert response.status_code == 200, response.text
        assert _saved(conn) == body

    async def test_unknown_keys_never_reach_the_database(self, async_client, mock_pool):
        response, conn = await _put(async_client, mock_pool, {
            "razon_social": "Emisora SRL", "certificado_afip_path": "otra/afip.crt",
            "account_id": str(uuid.uuid4()), "factura_a_confirmada_at": "2020-01-01T00:00:00Z",
        })

        assert response.status_code == 200, response.text
        assert _saved(conn) == {"razon_social": "Emisora SRL"}

    @pytest.mark.parametrize(
        "body",
        [{"cuit": "20-12345678-0"}, {"cuit": None}, {"iva_condition": None},
         {"ambiente": None}, {"delegacion_autorizada": None}, {"iva_rate_default": None}],
    )
    async def test_invalid_input_is_422_before_the_database(self, async_client, mock_pool, body):
        response, conn = await _put(async_client, mock_pool, body)

        assert response.status_code == 422, response.text
        assert not [c for c in conn.fetchval.await_args_list if "rpc_upsert" in c.args[0]]

    @pytest.mark.parametrize(
        ("error", "status", "code"),
        [(_pg_error("P0400", "missing_field: para crear el perfil fiscal hacen falta el CUIT"), 422, "missing_field"),
         (_pg_error("P0400", "invalid_cuit: el CUIT no es válido"), 422, "invalid_cuit"),
         (_pg_error("P0403", "insufficient_role: la configuración fiscal la cambia el dueño"), 403, "insufficient_role"),
         (_pg_error("P0401", "unauthorized"), 403, "P0401")],
    )
    async def test_database_rejections_are_problems(self, async_client, mock_pool, error, status, code):
        response, _ = await _put(async_client, mock_pool, {"razon_social": "x"}, conn_error=error)

        assert (response.status_code, response.json()["code"]) == (status, code), response.text

    async def test_service_raises_422_for_a_patch_the_database_refuses(self):
        conn = _conn(error=_pg_error("P0400", "missing_field: falta el CUIT"))

        with pytest.raises(ProblemHTTPException) as raised:
            await svc.upsert_fiscal_profile(
                FiscalProfileRepository(conn), {"role": "user"}, ACCOUNT_ID,
                FiscalProfileCreate(razon_social="x"), conn=conn,
            )

        assert (raised.value.status_code, raised.value.code) == (422, "missing_field")

    async def test_service_keeps_the_iva_rate_as_decimal_until_serialization(self):
        conn = _conn()
        repo = AsyncMock()
        repo.upsert.return_value = {}

        await svc.upsert_fiscal_profile(
            repo, {"role": "user"}, ACCOUNT_ID,
            FiscalProfileCreate(iva_rate_default="27"), conn=conn,
        )

        assert repo.upsert.await_args.args == (ACCOUNT_ID, {"iva_rate_default": Decimal("27")})
