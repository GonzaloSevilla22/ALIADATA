"""
factura-a-b-responsable-inscripto, entrega 11.0 (tareas 11.0a, design D19) —
integración contra el Postgres LOCAL real (`supabase start` con 20261099000001).

El relay envía y reconcilia cada comprobante en el ambiente en el que se emitió,
aunque el perfil fiscal haya cambiado después. Sólo la base cambió: el backend es
el desplegado. Se usa el adapter WSFE real con un ARCA falso, y se observa a qué
URL (homologación o producción) se conecta. Datos y CUIT sintéticos.
"""
from __future__ import annotations

import contextlib
import json
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.services.fiscal import wsfe_adapter as wsfe_module
from backend.services.fiscal.cae_relay_processor import CAERelayProcessor
from backend.services.fiscal.wsfe_adapter import WSFEAdapter
from backend.tests.test_factura_ab_integration import (
    _app,
    _document,
    _emit_path,
    _fake_arca,
    _headers,
    _issuers,
)

pytestmark = pytest.mark.integration


async def _emit_factura_c(issuer) -> str:
    """Factura C de un monotributista por el camino real (venta POS → emitir)."""
    order = await issuer.sale(None, (await issuer.product(None), "100"))
    async with _app() as http:
        emitted = await http.post(_emit_path(order), headers=_headers(issuer.user_id, issuer.account_id))
    assert emitted.status_code == 200, emitted.text
    return emitted.json()["fiscal_document_id"]


async def _switch_profile(issuer, ambiente: str) -> None:
    await issuer.conn.execute(
        "UPDATE public.fiscal_profiles SET ambiente = $2 WHERE account_id = $1",
        issuer.account_id, ambiente)


@contextlib.contextmanager
def _arca(client: MagicMock):
    """Adapter real con ARCA falso; registra las URL a las que se conectó."""
    adapter = WSFEAdapter(platform_provider=MagicMock())
    urls: list[str] = []

    def build(url: str) -> MagicMock:
        urls.append(url)
        return client

    with patch.object(adapter, "_get_wsaa_token", new=AsyncMock(return_value=("t", "s"))) as token, \
            patch.object(wsfe_module, "_build_zeep_client", side_effect=build):
        yield adapter, urls, token


async def _relay(issuer, adapter: WSFEAdapter, document_id: str) -> None:
    await CAERelayProcessor(
        adapter=adapter, repo=FiscalDocumentRepository(issuer.conn),
    ).process_document_by_id(document_id)


@pytest.mark.parametrize(
    ("born", "later"), [("homologacion", "produccion"), ("produccion", "homologacion")])
async def test_factura_c_is_sent_in_the_environment_it_was_emitted(born, later):
    async with _issuers("monotributista") as (issuer,):
        await _switch_profile(issuer, born)
        document_id = await _emit_factura_c(issuer)
        await _switch_profile(issuer, later)
        sent: list[dict] = []

        with _arca(_fake_arca(sent, [])) as (adapter, urls, token):
            await _relay(issuer, adapter, document_id)

        assert token.await_args.args[0].ambiente == born
        assert urls == [wsfe_module._WSFEV1_URLS[born]]
        assert len(sent) == 1
        document = await _document(issuer.conn, document_id)
        assert document["status"] == "authorized", document["last_error"]
        assert document["ambiente"] == born
        assert json.loads(document["emisor_snapshot"])["ambiente"] == born


async def test_a_marked_document_is_reconciled_in_the_environment_it_was_sent():
    """Envío marcado en producción y perfil pasado a homologación: preguntar en
    homologación respondería «no existe» sobre un comprobante real."""
    async with _issuers("monotributista") as (issuer,):
        await _switch_profile(issuer, "produccion")
        document_id = await _emit_factura_c(issuer)
        await FiscalDocumentRepository(issuer.conn).mark_submit_started(document_id, 7)
        await _switch_profile(issuer, "homologacion")
        found = MagicMock(
            Resultado="A", CodAutorizacion="86250464989491", FchVto="20271231",
            CbteDesde=7, CbteFch="20261231", Observaciones=None)
        client = MagicMock()
        client.service.FECompConsultar.return_value = MagicMock(Errors=None, ResultGet=found)

        with _arca(client) as (adapter, urls, token):
            await _relay(issuer, adapter, document_id)

        assert token.await_args.args[0].ambiente == "produccion"
        assert urls == [wsfe_module._WSFEV1_URLS["produccion"]]
        client.service.FECAESolicitar.assert_not_called()
        document = await _document(issuer.conn, document_id)
        assert document["status"] == "authorized", document["last_error"]
        assert (document["cae"], document["number"]) == ("86250464989491", 7)
        assert json.loads(document["emisor_snapshot"])["ambiente"] == "produccion"


async def test_factura_c_of_a_monotributista_in_production_is_authorized_as_before():
    async with _issuers("monotributista") as (issuer,):
        await _switch_profile(issuer, "produccion")
        document_id = await _emit_factura_c(issuer)
        sent: list[dict] = []

        with _arca(_fake_arca(sent, [])) as (adapter, urls, _token):
            await _relay(issuer, adapter, document_id)

        assert urls == [wsfe_module._WSFEV1_URLS["produccion"]]
        assert sent[0]["FeCabReq"]["CbteTipo"] == 11
        document = await _document(issuer.conn, document_id)
        assert (document["status"], document["comprobante_type"], document["ambiente"]) == (
            "authorized", "factura_c", "produccion")


# ── D22 — El camino real de la factura de suscripción sigue emitiendo ────────

async def test_subscription_invoice_endpoint_still_emits_for_the_platform_admin_only():
    """La base exige ahora `is_admin()`: el endpoint del backend (sin cambios)
    llega con la conexión del usuario, así que el admin de plataforma emite."""
    async with _issuers("monotributista", "monotributista") as (platform, customer):
        async with platform.conn.transaction():
            # El rol de plataforma sólo cambia desde el panel (disparador).
            await platform.conn.execute("SET LOCAL session_replication_role = replica")
            await platform.conn.execute(
                "UPDATE public.profiles SET role = 'admin' WHERE id = $1", platform.user_id)
        receipt_id = await platform.conn.fetchval(
            "INSERT INTO public.billing_events (user_id, event_type, to_plan, amount) "
            "VALUES ($1, 'subscription_payment_approved', 'inicial', 1000) RETURNING id",
            customer.user_id)
        body = {"receipt_id": str(receipt_id), "point_of_sale_id": str(platform.pv_id)}

        async with _app() as http:
            refused = await http.post(
                "/fiscal/documents/emit-subscription-payment", json=body,
                headers=_headers(customer.user_id, customer.account_id))
            emitted = await http.post(
                "/fiscal/documents/emit-subscription-payment", json=body,
                headers=_headers(platform.user_id, platform.account_id))

        assert refused.status_code == 403, refused.text
        assert emitted.status_code == 201, emitted.text
        document = await _document(platform.conn, emitted.json()["fiscal_document_id"])
        assert (document["account_id"], document["ambiente"], document["status"]) == (
            platform.account_id, "homologacion", "pending_cae")
