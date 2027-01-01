"""
receptor-condiciones-iva-restantes, Entrega A — el catálogo de condiciones de IVA
del receptor (`services/fiscal/receptor_condition.py`, design D2) y lo que deriva
de él: resolvedor, adaptador, API de clientes y proveedores y PDF.

La paridad con la base (CHECK y `_fiscal_receptor_letter`) es de integración:
`test_receptor_condiciones_integration.py`. Datos y CUIT sintéticos.
"""
from __future__ import annotations

from typing import get_args
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from backend.schemas.clients import IvaCondition
from backend.services.fiscal.invoice_type_resolver import DocumentType, resolve_invoice_type
from backend.services.fiscal.wsfe_adapter import WSFEAdapter
from backend.tests.conftest import make_token
from backend.tests.test_clients import FISCAL_CLIENT_ROW
from backend.tests.test_invoice_pdf import _flat, _pdf_text, _render, _view, _view_a, _view_b, sumar_doc
from backend.tests.test_suppliers_api import FISCAL_SUPPLIER_ROW
from backend.tests.test_wsfe_condicion_iva_receptor import _make_approved_wsfe_response, _make_request

# code → (id de ARCA, letra de un emisor RI, etiqueta impresa, lleva la leyenda)
EXPECTED = {
    "responsable_inscripto": (1, "A", "IVA Responsable Inscripto", False),
    "monotributista": (6, "A", "Responsable Monotributo", True),
    "monotributista_social": (13, "A", "Monotributista Social", True),
    "trabajador_independiente_promovido": (
        16, "A", "Monotributo Trabajador Independiente Promovido", True),
    "exento": (4, "B", "IVA Sujeto Exento", False),
    "no_alcanzado": (15, "B", "IVA No Alcanzado", False),
    "consumidor_final": (5, "B", "Consumidor Final", False),
}
NEW_CONDITIONS = ("monotributista_social", "trabajador_independiente_promovido", "no_alcanzado")


def _catalog():
    from backend.services.fiscal import receptor_condition

    return receptor_condition


# ── Catálogo ─────────────────────────────────────────────────────────────────

@pytest.mark.parametrize(("code", "row"), EXPECTED.items())
def test_each_condition_has_its_arca_id_letter_label_and_legend(code, row):
    condition = _catalog().receptor_condition(code)
    assert (condition.afip_id, condition.letter, condition.label, condition.credit_legend) == row


def test_the_catalog_has_exactly_these_conditions():
    assert set(_catalog().RECEPTOR_CONDITIONS) == set(EXPECTED)


def test_no_condition_is_a_final_consumer():
    assert _catalog().receptor_condition(None) == _catalog().receptor_condition("consumidor_final")


@pytest.mark.parametrize("code", ["inventada", "", "Monotributista", "no_categorizado"])
def test_an_unknown_condition_is_never_replaced(code):
    with pytest.raises(_catalog().UnknownReceptorCondition):
        _catalog().receptor_condition(code)


def test_the_api_vocabulary_is_the_catalog():
    assert set(get_args(IvaCondition)) == set(EXPECTED)


# ── Resolvedor ───────────────────────────────────────────────────────────────

@pytest.mark.parametrize("code", [*EXPECTED, None])
def test_resolver_for_a_registered_issuer(code):
    letter = EXPECTED[code or "consumidor_final"][1]
    expected = DocumentType.FACTURA_A if letter == "A" else DocumentType.FACTURA_B
    assert resolve_invoice_type("responsable_inscripto", code) == expected


def test_resolver_rejects_an_unknown_condition_of_a_registered_issuer():
    with pytest.raises(_catalog().UnknownReceptorCondition):
        resolve_invoice_type("responsable_inscripto", "inventada")


@pytest.mark.parametrize("issuer", ["monotributista", "exento"])
def test_resolver_of_another_issuer_does_not_look_at_the_receptor(issuer):
    assert resolve_invoice_type(issuer, "inventada") == DocumentType.FACTURA_C


# ── Adaptador: el id que viaja a ARCA ────────────────────────────────────────

async def _sent_request(condition: str | None) -> tuple[dict, MagicMock]:
    adapter = WSFEAdapter(supabase_service_client=MagicMock())
    captured: dict = {}
    with patch("zeep.Client") as client_cls:
        client = MagicMock()
        client_cls.return_value = client
        client.service.FECompUltimoAutorizado.return_value = MagicMock(Nro=1)

        def solicitar(**kwargs):
            captured.update(kwargs)
            return _make_approved_wsfe_response()

        client.service.FECAESolicitar.side_effect = solicitar
        await adapter._call_wsfe(
            _make_request(comprobante_type="factura_c", receptor_iva_condition=condition),
            "token", "sign")
    return captured, client


@pytest.mark.asyncio
@pytest.mark.parametrize("code", [*EXPECTED, None])
async def test_adapter_sends_the_arca_id_of_the_condition(code):
    captured, _ = await _sent_request(code)
    det = captured["FeCAEReq"]["FeDetReq"]["FECAEDetRequest"][0]
    assert det["CondicionIVAReceptorId"] == EXPECTED[code or "consumidor_final"][0]


@pytest.mark.asyncio
async def test_adapter_fails_before_sending_an_unknown_condition():
    with pytest.raises(ValueError, match="inventada"):
        await _sent_request("inventada")


# ── API de clientes y proveedores ────────────────────────────────────────────

_API = [
    ("/clients", FISCAL_CLIENT_ROW, "POST"),
    ("/clients/{id}", FISCAL_CLIENT_ROW, "PUT"),
    ("/suppliers", FISCAL_SUPPLIER_ROW, "POST"),
    ("/suppliers/{id}", FISCAL_SUPPLIER_ROW, "PUT"),
]


async def _write(async_client, pool, conn, path, row, method, condition):
    stored = {**row, "iva_condition": condition}

    async def fetchrow(query, *args):
        if "plan_limits" in query:  # el alta de cliente consulta el cupo del plan
            return {"max_products": 100, "max_clients": 50, "max_suppliers": 20}
        return {"total": 0} if "COUNT" in query else stored

    conn.fetchrow = AsyncMock(side_effect=fetchrow)
    with patch("backend.core.database.pool", pool):
        return await async_client.request(
            method, path.format(id=row["id"]),
            json={"name": "Contraparte", "iva_condition": condition},
            headers={"Authorization": f"Bearer {make_token({'role': 'user'})}"},
        )


@pytest.mark.asyncio
@pytest.mark.parametrize("condition", NEW_CONDITIONS)
@pytest.mark.parametrize(("path", "row", "method"), _API)
async def test_api_accepts_the_new_conditions(async_client, mock_pool, path, row, method, condition):
    pool, conn = mock_pool
    response = await _write(async_client, pool, conn, path, row, method, condition)
    assert response.status_code in (200, 201), response.text
    assert response.json()["iva_condition"] == condition
    sent = [arg for call in conn.fetchrow.await_args_list for arg in call.args[1:]]
    assert condition in sent, "la condición tiene que llegar a la base"


@pytest.mark.asyncio
@pytest.mark.parametrize(("path", "row", "method"), _API)
async def test_api_rejects_an_invented_condition(async_client, mock_pool, path, row, method):
    pool, conn = mock_pool
    response = await _write(async_client, pool, conn, path, row, method, "inscripto_raro")
    assert response.status_code == 422
    conn.fetchrow.assert_not_awaited()


# ── PDF ──────────────────────────────────────────────────────────────────────

def _c_doc(condition: str | None, **over):
    return sumar_doc(receptor_doc_tipo=80, receptor_doc_nro="30712345671",
                     receptor_legal_name="Contraparte Inventada",
                     receptor_iva_condition=condition, **over)


@pytest.mark.parametrize("code", [*EXPECTED, None])
def test_factura_c_prints_the_name_of_the_condition(code):
    label = EXPECTED[code or "consumidor_final"][2]
    view = _view(_c_doc(code))
    assert f"Condición frente al IVA: {label}" in view.receptor_lines
    assert view.legend is None, "la Factura C no lleva la leyenda del crédito fiscal"


@pytest.mark.parametrize("code", [c for c, row in EXPECTED.items() if row[1] == "A"])
def test_factura_a_legend_follows_the_catalog(code):
    from backend.services.fiscal.invoice_pdf import MONOTRIBUTO_CREDIT_LEGEND

    view = _view_a(receptor_iva_condition=code)
    assert view.legend == (MONOTRIBUTO_CREDIT_LEGEND if EXPECTED[code][3] else None)
    assert f"Condición frente al IVA: {EXPECTED[code][2]}" in view.receptor_lines


def test_factura_a_to_a_social_monotributista_renders_the_legend():
    text = _flat(_pdf_text(_render(_view_a(receptor_iva_condition="monotributista_social")))[0])
    assert "Ley Nº 27.618" in text
    assert "Monotributista Social" in text


def test_factura_b_to_a_not_subject_has_no_legend():
    view = _view_b(receptor_doc_tipo=80, receptor_doc_nro="30712345671",
                   receptor_legal_name="Consorcio Inventado", receptor_iva_condition="no_alcanzado")
    assert view.legend is None
    assert "Condición frente al IVA: IVA No Alcanzado" in view.receptor_lines


@pytest.mark.parametrize("build", [
    lambda: _view(_c_doc("inventada")),
    # Aunque no haya documento: «Consumidor Final» sería otra condición impresa en su lugar.
    lambda: _view(sumar_doc(receptor_iva_condition="inventada")),
    lambda: _view_a(receptor_iva_condition="inventada"),
    lambda: _view_b(receptor_iva_condition="inventada"),
], ids=["c-con-cuit", "c-sin-documento", "a", "b-sin-identificar"])
def test_an_unknown_condition_is_not_printable(build):
    from backend.services.fiscal.invoice_pdf import InvoiceNotPrintable

    with pytest.raises(InvoiceNotPrintable) as raised:
        build()
    assert raised.value.code == "invoice_receptor_condition_unknown"
