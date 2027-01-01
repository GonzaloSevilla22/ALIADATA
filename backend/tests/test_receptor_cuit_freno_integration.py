"""
receptor-cuit-padron-arca, Entrega A (tarea 4.5) — integración contra el Postgres
LOCAL real (`supabase start` con 20261104000001 aplicada).

Vista previa frenada, confirmación y emisión por HTTP, con la app real y las dos
palancas de tenencia de producción encendidas. La 10238 se guarda por el mismo
camino que usa el relay (`rpc_fiscal_document_authorize`). Datos y CUIT
sintéticos.
"""
from __future__ import annotations

import datetime as dt

import pytest

from backend.tests.test_factura_ab_integration import (
    CLIENT_CUIT,
    _app,
    _emit_path,
    _headers,
    _issuers,
    _preview_path,
)

pytestmark = pytest.mark.integration

OTHER_CUIT = "20123456786"
CONFIRM_PATH = "/fiscal/receptor-checks/confirm"


async def _observe(conn, document_id: str) -> None:
    """Lo que hace el relay cuando ARCA autoriza con la observación 10238."""
    assert await conn.fetchval(
        "SELECT public.rpc_fiscal_document_authorize($1, '70000000000001', $2, NULL, $3, "
        "'[{\"code\": 10238, \"message\": \"CUIT inexistente\"}]'::jsonb)",
        document_id, dt.date(2026, 12, 20), dt.date(2026, 12, 10),
    ) is not None


async def test_factura_c_is_braked_and_the_owner_confirms():
    async with _issuers("monotributista", "monotributista") as (issuer, other):
        client_id = await issuer.client("responsable_inscripto", CLIENT_CUIT)
        product = await issuer.product("21")
        first, second = [await issuer.sale(client_id, (product, "121")) for _ in range(2)]
        owner = _headers(issuer.user_id, issuer.account_id)
        seller = _headers(await issuer.member("seller"), issuer.account_id)
        stranger = _headers(other.user_id, other.account_id)
        body = {"client_id": str(client_id)}

        async with _app() as http:
            early = await http.post(CONFIRM_PATH, headers=owner, json=body)
            assert (early.status_code, early.json()["code"]) == (409, "receptor_block_not_active")

            emitted = await http.post(_emit_path(first), headers=owner)
            assert emitted.status_code == 200, emitted.text
            await _observe(issuer.conn, emitted.json()["fiscal_document_id"])
            before = await issuer.marks()

            braked = await http.post(_emit_path(second), headers=owner)
            assert (braked.status_code, braked.json()["code"]) == (409, "client_cuit_observed"), braked.text
            assert await issuer.marks() == before

            refused = await http.post(CONFIRM_PATH, headers=seller, json=body)
            assert (refused.status_code, refused.json()["code"]) == (403, "insufficient_role")
            foreign = await http.post(CONFIRM_PATH, headers=stranger, json=body)
            assert (foreign.status_code, foreign.json()["code"]) == (404, "client_not_found")

            confirmed = await http.post(CONFIRM_PATH, headers=owner, json=body)
            assert confirmed.status_code == 204, confirmed.text
            retried = await http.post(_emit_path(second), headers=owner)
            assert retried.status_code == 200, retried.text

        row = await issuer.conn.fetchrow(
            "SELECT ambiente, cuit, confirmed_by FROM public.fiscal_receptor_checks "
            "WHERE account_id = $1", issuer.account_id)
        assert tuple(row) == ("homologacion", CLIENT_CUIT, issuer.user_id)


async def test_preview_is_braked_until_the_cuit_is_corrected():
    async with _issuers("responsable_inscripto") as (issuer,):
        client_id = await issuer.client("responsable_inscripto", CLIENT_CUIT)
        product = await issuer.product("21")
        first, second = [await issuer.sale(client_id, (product, "121")) for _ in range(2)]
        owner = _headers(issuer.user_id, issuer.account_id)

        async with _app() as http:
            emitted = await http.post(_emit_path(first), headers=owner)
            assert emitted.status_code == 200, emitted.text
            await _observe(issuer.conn, emitted.json()["fiscal_document_id"])
            before = await issuer.marks()

            preview = (await http.get(_preview_path(second), headers=owner)).json()
            assert [b["code"] for b in preview["blockers"]] == ["client_cuit_observed"]
            braked = await http.post(_emit_path(second), headers=owner)
            assert braked.status_code == 409, braked.text
            assert [b["code"] for b in braked.json()["blockers"]] == ["client_cuit_observed"]
            assert await issuer.marks() == before

            fixed = await http.put(f"/clients/{client_id}", headers=owner, json={"tax_id": OTHER_CUIT})
            assert fixed.status_code == 200, fixed.text
            preview = (await http.get(_preview_path(second), headers=owner)).json()
            assert preview["blockers"] == []
            retried = await http.post(_emit_path(second), headers=owner)
            assert retried.status_code == 200, retried.text
