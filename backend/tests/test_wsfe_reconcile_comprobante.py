"""
reconciliacion-verifica-comprobante (tarea 3.1) — `ReconcileResponse.comprobante`:
la traducción del `ResultGet` de `FECompConsultar`.

Los fakes son `SimpleNamespace`: en un `MagicMock` ningún campo falta. Datos
sintéticos.
"""
from __future__ import annotations

import datetime
from decimal import Decimal
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import pytest

from backend.services.fiscal import wsfe_adapter
from backend.services.fiscal.fiscal_document_port import (
    ArcaComprobante,
    CAERequest,
    IvaRateAmount,
    ReconcileResponse,
)

D = Decimal


def _result_get(**overrides) -> SimpleNamespace:
    data = dict(
        Resultado="A", CodAutorizacion="12345678901234", FchVto="20260703", Observaciones=None,
        CbteTipo=6, PtoVta=3, CbteDesde=42, Concepto=1, DocTipo=96, DocNro=12345678,
        CbteFch="20260623", ImpTotal=1210.0, ImpTotConc=0.0, ImpNeto=1000.0, ImpOpEx=0.0,
        ImpIVA=210.0, ImpTrib=0.0, MonId="PES", MonCotiz=1.0, CondicionIVAReceptorId=5,
        EmisionTipo="CAE", FchProceso="20260623150003",
        Iva=SimpleNamespace(AlicIva=[SimpleNamespace(Id=5, BaseImp=1000.0, Importe=210.0)]),
    )
    data.update(overrides)
    return SimpleNamespace(**data)


def _sin(campo: str) -> SimpleNamespace:
    det = _result_get()
    delattr(det, campo)
    return det


def _request() -> CAERequest:
    return CAERequest(
        account_id="aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
        fiscal_document_id="dddddddd-dddd-dddd-dddd-dddddddddddd",
        comprobante_type="factura_b",
        punto_de_venta=3,
        number=42,
        total=D("1210.00"),
        cuit_emisor="20-12345678-9",
        ambiente="homologacion",
    )


async def _consultar(det, errors=None) -> ReconcileResponse:
    client = SimpleNamespace(service=SimpleNamespace(
        FECompConsultar=lambda **_: SimpleNamespace(Errors=errors, ResultGet=det),
    ))
    adapter = wsfe_adapter.WSFEAdapter()
    with patch.object(adapter, "_get_wsaa_token", AsyncMock(return_value=("token", "sign"))), \
            patch.object(wsfe_adapter, "_build_zeep_client", return_value=client):
        return await adapter.consultar_comprobante(_request(), number=42)


def test_por_omision_no_hay_comprobante():
    assert ReconcileResponse().comprobante is None
    assert ReconcileResponse(outcome="authorized", cae="1").comprobante is None


@pytest.mark.asyncio
async def test_traduce_todo_lo_que_arca_informa():
    rec = await _consultar(_result_get())

    assert rec.comprobante == ArcaComprobante(
        cbte_tipo=6, punto_de_venta=3, cbte_desde=42, concepto=1, doc_tipo=96, doc_nro=12345678,
        cbte_fch=datetime.date(2026, 6, 23), imp_total=D("1210.0"), imp_tot_conc=D("0.0"),
        imp_neto=D("1000.0"), imp_op_ex=D("0.0"), imp_iva=D("210.0"), imp_trib=D("0.0"),
        mon_id="PES", mon_cotiz=D("1.0"), condicion_iva_receptor_id=5, emision_tipo="CAE",
        iva=(IvaRateAmount(5, D("1000.0"), D("210.0")),), fch_proceso="20260623150003",
    )
    # Los demás campos conservan su significado.
    assert (rec.outcome, rec.cae, rec.number, rec.cae_due_date, rec.fecha_comprobante) == (
        "authorized", "12345678901234", 42, datetime.date(2026, 7, 3), datetime.date(2026, 6, 23))


CAMPOS = {
    "CbteTipo": "cbte_tipo", "PtoVta": "punto_de_venta", "CbteDesde": "cbte_desde",
    "Concepto": "concepto", "DocTipo": "doc_tipo", "DocNro": "doc_nro", "CbteFch": "cbte_fch",
    "ImpTotal": "imp_total", "ImpTotConc": "imp_tot_conc", "ImpNeto": "imp_neto",
    "ImpOpEx": "imp_op_ex", "ImpIVA": "imp_iva", "ImpTrib": "imp_trib", "MonId": "mon_id",
    "MonCotiz": "mon_cotiz", "CondicionIVAReceptorId": "condicion_iva_receptor_id",
    "EmisionTipo": "emision_tipo", "Iva": "iva", "FchProceso": "fch_proceso",
}


@pytest.mark.asyncio
@pytest.mark.parametrize("vacio", ["ausente", "none", "vacio"])
@pytest.mark.parametrize("campo", CAMPOS)
async def test_campo_ausente(campo, vacio):
    det = {"ausente": lambda: _sin(campo),
           "none": lambda: _result_get(**{campo: None}),
           "vacio": lambda: _result_get(**{campo: "  "})}[vacio]()

    rec = await _consultar(det)

    assert rec.outcome == "authorized"
    assert getattr(rec.comprobante, CAMPOS[campo]) is None
    assert rec.comprobante.unreadable == frozenset()


ILEGIBLES = {
    "CbteTipo": "seis", "PtoVta": 3.5, "CbteDesde": object(), "Concepto": True,
    "DocTipo": "DNI", "DocNro": "abc", "CbteFch": "23/06/2026", "ImpTotal": "1.210,00",
    "ImpTotConc": float("nan"), "ImpNeto": float("inf"), "ImpOpEx": object(), "ImpIVA": "x",
    "ImpTrib": [], "MonId": object(), "MonCotiz": "uno", "CondicionIVAReceptorId": "cinco",
    "EmisionTipo": 7.5, "FchProceso": object(),
    "Iva": SimpleNamespace(AlicIva=[SimpleNamespace(Id=5, BaseImp=None, Importe=210.0)]),
}


@pytest.mark.asyncio
@pytest.mark.parametrize("campo", ILEGIBLES)
async def test_campo_ilegible_queda_nombrado_y_no_cuesta_el_cae(campo):
    rec = await _consultar(_result_get(**{campo: ILEGIBLES[campo]}))

    assert (rec.outcome, rec.cae) == ("authorized", "12345678901234")
    assert getattr(rec.comprobante, CAMPOS[campo]) is None
    assert rec.comprobante.unreadable == frozenset({campo})
    assert rec.comprobante.imp_total is not None or campo == "ImpTotal"


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "iva",
    [
        SimpleNamespace(AlicIva=None),
        SimpleNamespace(AlicIva=[]),
    ],
)
async def test_iva_sin_alicuotas_es_ausente(iva):
    rec = await _consultar(_result_get(Iva=iva))
    assert rec.comprobante.iva is None
    assert "Iva" not in rec.comprobante.unreadable


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "iva",
    [
        SimpleNamespace(),                       # un nodo sin AlicIva: forma desconocida
        SimpleNamespace(AlicIva=5),
        SimpleNamespace(AlicIva=[SimpleNamespace(Id=5, BaseImp=1.0, Importe=0.21), SimpleNamespace()]),
    ],
    ids=["sin_alic_iva", "no_iterable", "un_elemento_roto"],
)
async def test_el_desglose_nunca_queda_a_medias(iva):
    rec = await _consultar(_result_get(Iva=iva))
    assert rec.comprobante.iva is None
    assert rec.comprobante.unreadable == frozenset({"Iva"})


@pytest.mark.asyncio
async def test_un_campo_que_levanta_al_leerse_no_rompe_la_consulta():
    class _Roto:
        Resultado, CodAutorizacion, FchVto, Observaciones = "A", "12345678901234", "20260703", None
        CbteDesde = 42
        CbteFch = "20260623"

        @property
        def ImpTotal(self):
            raise RuntimeError("nodo roto")

    rec = await _consultar(_Roto())

    assert (rec.outcome, rec.cae) == ("authorized", "12345678901234")
    assert rec.comprobante.imp_total is None
    assert rec.comprobante.unreadable == frozenset({"ImpTotal"})


@pytest.mark.asyncio
async def test_si_la_traduccion_entera_falla_queda_sin_comprobante():
    with patch.object(wsfe_adapter, "ArcaComprobante", side_effect=RuntimeError("boom")):
        rec = await _consultar(_result_get())

    assert (rec.outcome, rec.cae, rec.comprobante) == ("authorized", "12345678901234", None)


@pytest.mark.asyncio
@pytest.mark.parametrize("crudo", ["20260623", "20260623150003", 20260623])
async def test_fch_proceso_viaja_sin_interpretar(crudo):
    rec = await _consultar(_result_get(FchProceso=crudo))
    assert rec.comprobante.fch_proceso == str(crudo)


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "det",
    [_result_get(Resultado="R"), _result_get(Resultado=None), _result_get(CodAutorizacion=None), None],
    ids=["rechazado", "sin_resultado", "sin_cae", "sin_result_get"],
)
async def test_sin_autorizado_no_hay_comprobante(det):
    rec = await _consultar(det)
    assert rec.outcome != "authorized"
    assert rec.comprobante is None


@pytest.mark.asyncio
async def test_la_traduccion_no_escribe_valores_en_el_log(caplog):
    caplog.set_level("DEBUG")
    await _consultar(_result_get(ImpTotal=98765.43, DocNro="30712345671x", MonCotiz="uno"))
    assert "98765" not in caplog.text
    assert "30712345671" not in caplog.text
