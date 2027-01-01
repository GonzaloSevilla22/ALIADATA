"""
receptor-condiciones-iva-restantes, Entrega A — integración contra el Postgres
LOCAL real (con 20261106000001 aplicada): paridad del catálogo entre la base y el
backend, y el camino completo cliente por HTTP → vista previa → emisión → relay
con un ARCA falso. Datos y CUIT sintéticos.
"""
from __future__ import annotations

import re
from typing import get_args
from unittest.mock import AsyncMock, MagicMock, patch

import pytest
from httpx import AsyncClient

from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.schemas.clients import IvaCondition
from backend.services.fiscal import wsfe_adapter as wsfe_module
from backend.services.fiscal.cae_relay_processor import CAERelayProcessor
from backend.services.fiscal.receptor_condition import RECEPTOR_CONDITIONS
from backend.services.fiscal.wsfe_adapter import WSFEAdapter
from backend.tests.integration_db import connect
from backend.tests.test_factura_ab_integration import (
    CLIENT_CUIT,
    _app,
    _document,
    _emit_path,
    _fake_arca,
    _headers,
    _issuers,
    _preview_path,
)

pytestmark = pytest.mark.integration


async def test_database_and_backend_have_the_same_conditions():
    """CHECK de clientes y proveedores, `Literal` de la API, catálogo y la regla
    de la letra de la base: si una capa queda atrás, esto dice cuál."""
    conn = await connect()
    try:
        catalog = set(RECEPTOR_CONDITIONS)
        assert set(get_args(IvaCondition)) == catalog, "Literal de la API"
        for table in ("clients", "suppliers"):
            definition = await conn.fetchval(
                "SELECT pg_get_constraintdef(oid) FROM pg_constraint "
                "WHERE conrelid = $1::regclass AND conname = $2",
                f"public.{table}", f"{table}_iva_condition_check")
            assert set(re.findall(r"'([a-z_]+)'::text", definition)) == catalog, f"CHECK de {table}"
        for code, condition in RECEPTOR_CONDITIONS.items():
            letter = await conn.fetchval("SELECT public._fiscal_receptor_letter($1)", code)
            assert letter == condition.letter, code
        assert await conn.fetchval("SELECT public._fiscal_receptor_letter(NULL)") == "B"
        assert await conn.fetchval("SELECT public._fiscal_receptor_letter('inventada')") is None
    finally:
        await conn.close()


async def _create_client(http: AsyncClient, headers: dict, condition: str) -> str:
    created = await http.post("/clients", headers=headers, json={
        "name": "Cliente Condición", "legal_name": "Cliente Condición SA", "tax_id": CLIENT_CUIT,
        "iva_condition": "consumidor_final", "fiscal_address": "Calle Condición 1",
    })
    assert created.status_code == 201, created.text
    changed = await http.put(
        f"/clients/{created.json()['id']}", headers=headers, json={"iva_condition": condition})
    assert changed.status_code == 200, changed.text
    assert (changed.json()["iva_condition"], changed.json()["tax_id"]) == (condition, CLIENT_CUIT)
    return changed.json()["id"]


async def _authorize(issuer, document_id: str) -> dict:
    sent: list[dict] = []
    adapter = WSFEAdapter(platform_provider=MagicMock())
    with patch.object(adapter, "_get_wsaa_token", new=AsyncMock(return_value=("t", "s"))), \
            patch.object(wsfe_module, "_build_zeep_client", return_value=_fake_arca(sent, [])):
        await CAERelayProcessor(
            adapter=adapter, repo=FiscalDocumentRepository(issuer.conn),
        ).process_document_by_id(document_id)
    document = await _document(issuer.conn, document_id)
    assert document["status"] == "authorized", document["last_error"]
    return sent[0]


@pytest.mark.parametrize(
    ("issuer_condition", "condition", "cbte_tipo", "afip_id"),
    [
        ("responsable_inscripto", "monotributista_social", 1, 13),
        ("responsable_inscripto", "trabajador_independiente_promovido", 1, 16),
        ("responsable_inscripto", "no_alcanzado", 6, 15),
        ("monotributista", "monotributista_social", 11, 13),
        ("monotributista", "no_alcanzado", 11, 15),
    ],
)
async def test_new_condition_reaches_arca(issuer_condition, condition, cbte_tipo, afip_id):
    async with _issuers(issuer_condition) as (issuer,):
        headers = _headers(issuer.user_id, issuer.account_id)
        product = await issuer.product("21")
        async with _app() as http:
            client_id = await _create_client(http, headers, condition)
        order = await issuer.sale(client_id, (product, "121"))

        async with _app() as http:
            if issuer_condition == "responsable_inscripto":
                preview = (await http.get(_preview_path(order), headers=headers)).json()
                assert preview["blockers"] == []
                assert preview["letter"] == ("A" if cbte_tipo == 1 else "B")
            emitted = await http.post(_emit_path(order), headers=headers)
        assert emitted.status_code == 200, emitted.text

        request = await _authorize(issuer, emitted.json()["fiscal_document_id"])
        det = request["FeDetReq"]["FECAEDetRequest"][0]
        assert request["FeCabReq"]["CbteTipo"] == cbte_tipo
        assert (det["CondicionIVAReceptorId"], det["DocTipo"], det["DocNro"]) == (
            afip_id, 80, int(CLIENT_CUIT))


async def test_an_unknown_pending_document_is_never_sent():
    """Sólo posible si alguien agrega la condición a la base y no al backend:
    el relay falla antes de la marca previa y no le manda nada a ARCA."""
    async with _issuers("monotributista") as (issuer,):
        headers = _headers(issuer.user_id, issuer.account_id)
        order = await issuer.sale(
            await issuer.client(None, None), (await issuer.product("21"), "121"))
        async with _app() as http:
            emitted = await http.post(_emit_path(order), headers=headers)
        document_id = emitted.json()["fiscal_document_id"]
        await issuer.conn.execute(
            "UPDATE public.fiscal_documents SET receptor_iva_condition = 'inventada' WHERE id = $1",
            document_id)

        arca = _fake_arca([], [])
        adapter = WSFEAdapter(platform_provider=MagicMock())
        with patch.object(adapter, "_get_wsaa_token", new=AsyncMock(return_value=("t", "s"))), \
                patch.object(wsfe_module, "_build_zeep_client", return_value=arca):
            await CAERelayProcessor(
                adapter=adapter, repo=FiscalDocumentRepository(issuer.conn),
            ).process_document_by_id(document_id)

        document = await _document(issuer.conn, document_id)
        arca.service.FECAESolicitar.assert_not_called()
        assert document["cae_submit_started_at"] is None
        assert "inventada" in (document["last_error"] or "")
