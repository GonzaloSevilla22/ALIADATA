"""
rechazo-arca-libera-numero, Entrega B2 (tarea 5.7) — integración contra el
Postgres LOCAL real (con 20261109000001): el relay sobre el repositorio
verdadero cierra un rechazo con la función de la base, libera el número y deja
la venta lista para volver a facturar. Factura B y Factura C. ARCA simulado;
datos y CUIT sintéticos.
"""
from __future__ import annotations

import json

import pytest

from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.tests.test_factura_ab_integration import (
    CLIENT_CUIT,
    _app,
    _document,
    _emit_path,
    _headers,
    _issuers,
)
from backend.tests.test_fiscal_documento_ambiente_integration import _arca, _relay
from backend.tests.test_fiscal_rechazo_processor import ARCA_TEXT, Arca

pytestmark = pytest.mark.integration

LETTERS = [("monotributista", None, "factura_c"), ("responsable_inscripto", "21", "factura_b")]


async def _sale_and_emit(issuer, rate: str | None, price: str) -> tuple[str, str]:
    order = await issuer.sale(None, (await issuer.product(rate), price))
    return order, await _emit(issuer, order)


async def _emit(issuer, order) -> str:
    async with _app() as http:
        emitted = await http.post(_emit_path(order), headers=_headers(issuer.user_id, issuer.account_id))
    assert emitted.status_code == 200, emitted.text
    return emitted.json()["fiscal_document_id"]


async def _history(conn, document_id: str) -> str:
    return await conn.fetchval(
        "SELECT reason FROM public.document_status_history "
        "WHERE document_id = $1 AND to_status = 'rejected'", document_id)


@pytest.mark.parametrize(("condition", "rate", "comprobante_type"), LETTERS)
async def test_a_rejection_closes_frees_the_number_and_the_sale_can_be_invoiced_again(
    condition, rate, comprobante_type,
):
    async with _issuers(condition) as (issuer,):
        order, rejected_id = await _sale_and_emit(issuer, rate, "1500")
        _, healthy_id = await _sale_and_emit(issuer, rate, "900")
        arca = Arca()

        with _arca(arca.client) as (adapter, _urls, _token):
            await _relay(issuer, adapter, rejected_id)
            await _relay(issuer, adapter, healthy_id)

        rejected = await _document(issuer.conn, rejected_id)
        assert rejected["comprobante_type"] == comprobante_type
        assert (rejected["status"], rejected["attempts"]) == ("rejected", 0), rejected["last_error"]
        assert (rejected["arca_requested_number"], rejected["cae_submit_started_at"],
                rejected["next_attempt_at"]) == (None, None, None)
        assert json.loads(rejected["arca_rechazos"]) == [{"code": 10015, "message": ARCA_TEXT}]
        assert rejected["last_error"] == f"[10015] {ARCA_TEXT}"
        assert "número pedido 1; último autorizado por ARCA 0" in await _history(
            issuer.conn, rejected_id)

        healthy = await _document(issuer.conn, healthy_id)
        assert (healthy["status"], healthy["number"]) == ("authorized", 1), healthy["last_error"]
        assert arca.sends == [1, 1]

        # La venta quedó libre: facturar de nuevo crea otro comprobante.
        again = await _emit(issuer, order)
        assert again != rejected_id
        assert (await _document(issuer.conn, again))["status"] == "pending_cae"


async def test_the_last_attempt_closes_instead_of_leaving_it_ownerless():
    async with _issuers("monotributista") as (issuer,):
        _, document_id = await _sale_and_emit(issuer, None, "1500")
        await FiscalDocumentRepository(issuer.conn).mark_submit_started(document_id, 1)
        await issuer.conn.execute(
            "UPDATE public.fiscal_documents SET attempts = 9, next_attempt_at = NULL WHERE id = $1",
            document_id)
        arca = Arca()

        with _arca(arca.client) as (adapter, _urls, _token):
            await _relay(issuer, adapter, document_id)

        document = await _document(issuer.conn, document_id)
        assert (document["status"], document["arca_rechazos"]) == ("rejected", None)
        assert document["cae_submit_started_at"] is None and arca.sends == []


async def test_when_the_base_refuses_to_close_the_mark_stays():
    """La función repite el control: un último autorizado que alcanza el número
    es P0438 y no cambia nada."""
    async with _issuers("monotributista") as (issuer,):
        _, document_id = await _sale_and_emit(issuer, None, "1500")
        repo = FiscalDocumentRepository(issuer.conn)
        await repo.mark_submit_started(document_id, 1)

        with pytest.raises(Exception) as refused:
            await repo.reject_absent(document_id, 1, 1, "motivo", None)

        assert refused.value.sqlstate == "P0438"
        document = await _document(issuer.conn, document_id)
        assert (document["status"], document["arca_requested_number"]) == ("pending_cae", 1)


# ── Entrega C — la lectura dice por qué, y corregir el CUIT alcanza (7.2, 8.5) ─

CORRECTED_CUIT = "20422662457"


@pytest.mark.parametrize("surface", ["ventas", "ordenes"])
async def test_the_reason_is_read_and_the_corrected_cuit_travels_on_the_new_invoice(surface):
    """El receptor se resuelve al emitir: corregir el cliente y volver a facturar
    manda el CUIT nuevo, desde `/ventas` (prepara la venta y emite) y desde
    `/ventas/ordenes` (emite la orden)."""
    async with _issuers("monotributista") as (issuer,):
        client_id = await issuer.client("responsable_inscripto", CLIENT_CUIT)
        order = await issuer.sale(client_id, (await issuer.product(None), "1500"))
        rejected_id = await _emit(issuer, order)
        headers = _headers(issuer.user_id, issuer.account_id)

        with _arca(Arca().client) as (adapter, _urls, _token):
            await _relay(issuer, adapter, rejected_id)

        async with _app() as http:
            orders = (await http.get("/sales-orders", headers=headers)).json()
            sales = (await http.get("/sales", headers=headers)).json()
        expected = [{"code": 10015, "message": ARCA_TEXT}]
        assert orders[0]["fiscal_document_status"] == "rejected"
        assert orders[0]["fiscal_rejections"] == expected
        assert sales["items"][0]["fiscal_rejections"] == expected
        async with _app() as http:
            detail = (await http.get(f"/sales-orders/{order}", headers=headers)).json()
        assert (detail["fiscal_document_status"], detail["fiscal_rejections"]) == ("rejected", expected)
        assert "last_error" not in detail
        assert "last_error" not in orders[0] and "last_error" not in sales["items"][0]

        await issuer.conn.execute(
            "UPDATE public.clients SET tax_id = $2 WHERE id = $1", client_id, CORRECTED_CUIT)
        if surface == "ventas":
            operation_id = sales["items"][0]["operation_id"]
            async with _app() as http:
                promoted = await http.post(
                    f"/sales/{operation_id}/promote-to-order", headers=headers)
            assert promoted.status_code == 200, promoted.text
            assert promoted.json()["sales_order_id"] == str(order)
        again = await _emit(issuer, order)

        assert (await _document(issuer.conn, rejected_id))["receptor_doc_nro"] == CLIENT_CUIT
        assert (await _document(issuer.conn, again))["receptor_doc_nro"] == CORRECTED_CUIT
        async with _app() as http:
            orders = (await http.get("/sales-orders", headers=headers)).json()
        assert orders[0]["fiscal_document_status"] == "pending_cae"
        assert orders[0]["fiscal_rejections"] is None
