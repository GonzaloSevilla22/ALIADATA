"""
fiscal-config-rol-guard, Entrega A (tarea 2.5) — integración contra el Postgres LOCAL real
(`supabase start` con 20261100000001 aplicada).

La configuración fiscal por HTTP, con la app real y las dos palancas de tenencia de producción
(transacción por request y rol `authenticated`): un vendedor recibe 403 `insufficient_role` y
nada cambia; un administrador escribe y queda rastro. Además, el control de la base sin el
guard del backend delante: el repository llamado directo como vendedor recibe `P0403`, que es
lo que pasaría con un backend anterior a este change. Datos y CUIT sintéticos.
"""
from __future__ import annotations

import asyncpg
import pytest

from backend.repositories.point_of_sale_repository import PointOfSaleRepository
from backend.tests.integration_db import set_claims
from backend.tests.test_factura_ab_integration import _app, _headers, _issuers

pytestmark = pytest.mark.integration

PROFILE_BODY = {"cuit": "20111111112", "iva_condition": "monotributista", "ambiente": "produccion"}


async def _config(conn: asyncpg.Connection, issuer) -> tuple:
    row = await conn.fetchrow(
        "SELECT fp.ambiente, fp.iva_condition, "
        "       (SELECT count(*) FROM public.points_of_sale pv WHERE pv.account_id = fp.account_id) AS pvs, "
        "       (SELECT bool_and(pv.is_active) FROM public.points_of_sale pv WHERE pv.account_id = fp.account_id) AS active "
        "FROM public.fiscal_profiles fp WHERE fp.account_id = $1",
        issuer.account_id,
    )
    return tuple(row.values())


async def _trail(conn: asyncpg.Connection, issuer) -> list[tuple[str, object]]:
    rows = await conn.fetch(
        "SELECT action, user_id FROM public.audit_logs WHERE account_id = $1 "
        "AND entity_type IN ('fiscal_profile', 'point_of_sale') ORDER BY created_at, id",
        issuer.account_id,
    )
    return [(r["action"], r["user_id"]) for r in rows]


async def test_a_seller_cannot_change_the_fiscal_configuration_over_http():
    async with _issuers("monotributista") as (issuer,), _app() as http:
        seller = await issuer.member("seller")
        headers = _headers(seller, issuer.account_id)
        before, trail_before = await _config(issuer.conn, issuer), await _trail(issuer.conn, issuer)

        responses = [
            await http.post("/fiscal/profile", json=PROFILE_BODY, headers=headers),
            await http.put("/fiscal/profile", json=PROFILE_BODY, headers=headers),
            await http.post("/fiscal/points-of-sale", json={"numero": 9001}, headers=headers),
            await http.patch(f"/fiscal/points-of-sale/{issuer.pv_id}", json={"is_active": False}, headers=headers),
            await http.post(f"/fiscal/points-of-sale/{issuer.pv_id}/default", headers=headers),
        ]

        assert [r.status_code for r in responses] == [403] * 5, [r.text for r in responses]
        assert {r.json().get("code") for r in responses} == {"insufficient_role"}
        assert await _config(issuer.conn, issuer) == before
        assert await _trail(issuer.conn, issuer) == trail_before
        # Leer sigue disponible: la pantalla se muestra en sólo lectura.
        assert (await http.get("/fiscal/profile", headers=headers)).status_code == 200


async def test_an_admin_changes_the_fiscal_configuration_over_http_and_leaves_a_trail():
    async with _issuers("monotributista") as (issuer,), _app() as http:
        admin = await issuer.member("admin")
        headers = _headers(admin, issuer.account_id)
        assert (await _config(issuer.conn, issuer))[0] == "homologacion"

        saved = await http.post("/fiscal/profile", json=PROFILE_BODY, headers=headers)
        created = await http.post("/fiscal/points-of-sale", json={"numero": 9002}, headers=headers)
        assert saved.status_code == 200, saved.text
        assert created.status_code == 201, created.text
        down = await http.patch(
            f"/fiscal/points-of-sale/{created.json()['id']}", json={"is_active": False}, headers=headers
        )
        assert down.status_code == 200, down.text

        ambiente, _, pvs, _ = await _config(issuer.conn, issuer)
        assert (ambiente, pvs) == ("produccion", 2)
        by_admin = [action for action, user in await _trail(issuer.conn, issuer) if user == admin]
        assert by_admin == ["fiscal_profile.updated", "point_of_sale.created", "point_of_sale.deactivated"]


@pytest.mark.parametrize("role", ["seller", "cashier", "accountant"])
async def test_the_database_rejects_a_writer_without_the_role_even_without_the_backend_guard(role: str):
    """Lo que pasa con un backend anterior al change: el repository escribe y la base rechaza."""
    async with _issuers("monotributista") as (issuer,):
        user = await issuer.member(role)
        repo = PointOfSaleRepository(issuer.conn)
        with pytest.raises(asyncpg.PostgresError) as raised:
            async with issuer.conn.transaction():
                await set_claims(issuer.conn, user, {"app_metadata": {"account_id": str(issuer.account_id)}})
                await issuer.conn.execute("SET LOCAL ROLE authenticated")
                await repo.deactivate(str(issuer.pv_id), str(issuer.account_id))
        assert raised.value.sqlstate == "P0403"
        assert "insufficient_role" in str(raised.value)
        assert (await _config(issuer.conn, issuer))[3] is True
