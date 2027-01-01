"""fiscal-config-rol-guard (Entrega C2) — integración contra el Postgres LOCAL real
(`supabase start` con 20261107000001 aplicada).

El guardado del perfil por HTTP llega a `rpc_upsert_fiscal_profile` con la app real y las
palancas de tenencia de producción: guardar completo y parcial, el alta sin CUIT, el rechazo
por rol y el rastro en `audit_logs`. Datos y CUIT sintéticos.
"""
from __future__ import annotations

from decimal import Decimal

import pytest

from backend.tests.test_factura_ab_integration import _app, _headers, _issuers

pytestmark = pytest.mark.integration


async def _row(conn, account_id) -> dict | None:
    row = await conn.fetchrow("SELECT * FROM public.fiscal_profiles WHERE account_id = $1", account_id)
    return dict(row) if row else None


async def _trail(conn, account_id) -> list[tuple[str, object]]:
    rows = await conn.fetch(
        "SELECT action, user_id FROM public.audit_logs WHERE account_id = $1 "
        "AND entity_type = 'fiscal_profile' ORDER BY created_at, id", account_id,
    )
    return [(r["action"], r["user_id"]) for r in rows]


async def test_a_full_save_and_then_a_partial_one_keep_what_was_not_sent():
    async with _issuers("monotributista") as (issuer,), _app() as http:
        headers = _headers(issuer.user_id, issuer.account_id)
        full = await http.put("/fiscal/profile", headers=headers, json={
            "cuit": "20-12345678-6", "iva_condition": "responsable_inscripto",
            "ambiente": "produccion", "razon_social": "Emisora de Integración SRL",
            "nombre_fantasia": "Emisora", "domicilio_comercial": "Calle Emisora 456",
            "iibb_condition": "local", "iibb_numero": "0712345",
            "inicio_actividades": "2019-03-01", "iva_rate_default": "10.5",
            "factura_a_modalidad": "sin_leyenda", "delegacion_autorizada": True,
        })
        assert full.status_code == 200, full.text
        before = await _row(issuer.conn, issuer.account_id)

        partial = await http.put("/fiscal/profile", headers=headers, json={"nombre_fantasia": None})

        assert partial.status_code == 200, partial.text
        after = await _row(issuer.conn, issuer.account_id)
        assert after == {**before, "nombre_fantasia": None}
        assert (after["ambiente"], after["cuit"], after["iva_condition"]) == (
            "produccion", "20-12345678-6", "responsable_inscripto")
        # La respuesta conserva la forma de siempre: la misma que la lectura.
        read = (await http.get("/fiscal/profile", headers=headers)).json()
        saved = partial.json()
        assert saved.keys() == read.keys()
        assert Decimal(saved["iva_rate_default"]) == Decimal("10.5")
        assert {k: v for k, v in saved.items() if k != "platform_representante_cuit"} == {
            k: v for k, v in read.items() if k != "platform_representante_cuit"}


async def test_creating_a_profile_without_cuit_or_condition_is_422():
    async with _issuers("monotributista") as (issuer,), _app() as http:
        headers = _headers(issuer.user_id, issuer.account_id)
        await issuer.conn.execute(
            "DELETE FROM public.points_of_sale WHERE account_id = $1", issuer.account_id)
        await issuer.conn.execute(
            "DELETE FROM public.fiscal_profiles WHERE account_id = $1", issuer.account_id)

        for body in ({"iva_condition": "monotributista"}, {"cuit": "20-12345678-6"}, {}):
            refused = await http.post("/fiscal/profile", headers=headers, json=body)
            assert (refused.status_code, refused.json()["code"]) == (422, "missing_field"), refused.text
        assert await _row(issuer.conn, issuer.account_id) is None

        created = await http.post("/fiscal/profile", headers=headers, json={
            "cuit": "20-12345678-6", "iva_condition": "monotributista"})

        assert created.status_code == 200, created.text
        assert (created.json()["ambiente"], created.json()["delegacion_autorizada"]) == (
            "homologacion", False)
        assert ("fiscal_profile.created", issuer.user_id) in await _trail(
            issuer.conn, issuer.account_id)


async def test_the_role_decides_who_saves_and_the_change_leaves_a_trail():
    async with _issuers("monotributista") as (issuer,), _app() as http:
        seller = await issuer.member("seller")
        before = await _row(issuer.conn, issuer.account_id)
        trail_before = await _trail(issuer.conn, issuer.account_id)

        refused = await http.put(
            "/fiscal/profile", json={"ambiente": "produccion"},
            headers=_headers(seller, issuer.account_id))

        assert (refused.status_code, refused.json()["code"]) == (403, "insufficient_role")
        assert await _row(issuer.conn, issuer.account_id) == before
        assert await _trail(issuer.conn, issuer.account_id) == trail_before

        admin = await issuer.member("admin")
        saved = await http.put(
            "/fiscal/profile", json={"ambiente": "produccion"},
            headers=_headers(admin, issuer.account_id))

        assert saved.status_code == 200, saved.text
        assert (await _trail(issuer.conn, issuer.account_id))[len(trail_before):] == [
            ("fiscal_profile.updated", admin)]


async def test_saving_another_field_keeps_the_factura_a_confirmation_and_its_block():
    """Sólo mandar la modalidad renueva la confirmación: guardar otra cosa no la toca
    ni levanta el bloqueo por la observación 10234."""
    async with _issuers("responsable_inscripto") as (issuer,), _app() as http:
        headers = _headers(issuer.user_id, issuer.account_id)
        confirmed = await http.put(
            "/fiscal/profile", headers=headers, json={"factura_a_modalidad": "sin_leyenda"})
        assert confirmed.status_code == 200, confirmed.text
        before = (await http.get("/fiscal/profile", headers=headers)).json()
        stored = await _row(issuer.conn, issuer.account_id)
        assert before["factura_a_modalidad"] == "sin_leyenda"
        assert stored["factura_a_confirmada_at"] is not None

        saved = await http.put(
            "/fiscal/profile", headers=headers, json={"nombre_fantasia": "Otro nombre"})

        assert saved.status_code == 200, saved.text
        after = (await http.get("/fiscal/profile", headers=headers)).json()
        assert after["nombre_fantasia"] == "Otro nombre"
        assert after["factura_a_confirmada_at"] == before["factura_a_confirmada_at"]
        assert (await _row(issuer.conn, issuer.account_id))["factura_a_confirmada_at"] == (
            stored["factura_a_confirmada_at"])
        assert after["factura_a_habilitacion_pendiente"] == before["factura_a_habilitacion_pendiente"]
