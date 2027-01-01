"""
reconciliacion-verifica-comprobante (tarea 3.3) — el stub informa el comprobante
que "autorizó", para que el camino local y de dev ejercite la comparación.
"""
from __future__ import annotations

import datetime
from decimal import Decimal

import pytest

from backend.services.fiscal import declared_voucher as dv
from backend.services.fiscal.fiscal_document_port import ArcaComprobante, CAERequest
from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter

D = Decimal
DOC = "dddddddd-dddd-dddd-dddd-dddddddddddd"
FECHA = datetime.date(2026, 6, 23)
VENTANA = (FECHA, FECHA)


def _request(comprobante_type: str = "factura_c", **overrides) -> CAERequest:
    data = dict(
        account_id="aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa", fiscal_document_id=DOC,
        comprobante_type=comprobante_type, punto_de_venta=3, number=42, total=D("1500.00"),
        cuit_emisor="20-12345678-9", ambiente="homologacion", fecha_comprobante=FECHA,
    )
    data.update(overrides)
    return CAERequest(**data)


def _factura_a() -> CAERequest:
    return _request("factura_a", total=D("1210.00"), neto=D("1000.00"), iva_amount=D("210.00"),
                    iva_alicuota_id=5, receptor_iva_condition="responsable_inscripto",
                    cuit_receptor="30-00000000-7")


def _comparar(request, rec, number=42):
    return dv.compare_voucher(request, rec.comprobante, requested_number=number, dates=VENTANA)


@pytest.mark.asyncio
@pytest.mark.parametrize("request_", [_request(), _factura_a()], ids=["c", "a"])
async def test_devuelve_lo_que_autorizo(request_):
    stub = WSFEStubAdapter()
    response = await stub.request_cae(request_)

    rec = await stub.reconcile_submitted(request_, requested_number=42)

    assert (rec.outcome, rec.cae) == ("authorized", response.cae)
    assert _comparar(request_, rec).verdict == dv.COINCIDE


@pytest.mark.asyncio
async def test_lo_que_autorizo_no_cambia_si_cambia_el_pedido():
    """ARCA guarda lo que recibió: el pedido reconstruido con otro importe difiere."""
    stub = WSFEStubAdapter()
    await stub.request_cae(_request())

    otro = _request(total=D("9.00"), fecha_comprobante=datetime.date(2026, 6, 30))
    rec = await stub.reconcile_submitted(otro, requested_number=42)

    assert (rec.comprobante.imp_total, rec.comprobante.cbte_fch) == (D("1500.00"), FECHA)


@pytest.mark.asyncio
async def test_registro_inyectado_solo_con_numeros_lo_arma_desde_el_pedido():
    stub = WSFEStubAdapter(submitted_registry={DOC: 42})

    rec = await stub.reconcile_submitted(_request(), requested_number=42)

    assert _comparar(_request(), rec).verdict == dv.COINCIDE
    # Como hoy: sin fecha registrada, la respuesta no informa `fecha_comprobante`.
    assert rec.fecha_comprobante is None


@pytest.mark.asyncio
async def test_el_numero_del_comprobante_es_el_registrado():
    stub = WSFEStubAdapter(submitted_registry={DOC: 7})
    rec = await stub.reconcile_submitted(_request(), requested_number=42)
    assert rec.comprobante.cbte_desde == 7
    assert _comparar(_request(), rec).unverifiable == ("CbteDesde",)


@pytest.mark.asyncio
async def test_un_pedido_que_no_se_puede_derivar_no_rompe_el_stub():
    sin_desglose = _request("factura_a")
    stub = WSFEStubAdapter()

    response = await stub.request_cae(sin_desglose)
    rec = await stub.reconcile_submitted(sin_desglose, requested_number=42)

    assert (response.is_approved, rec.outcome, rec.comprobante) == (True, "authorized", None)


@pytest.mark.asyncio
@pytest.mark.parametrize("enviado", [False, True], ids=["nunca_llego", "enviado"])
async def test_admite_un_comprobante_ajeno(enviado):
    """La carrera perdida: en ese número hay otra factura, haya llegado o no la nuestra."""
    ajeno = ArcaComprobante(cbte_tipo=11, punto_de_venta=3, cbte_desde=42, doc_tipo=99, doc_nro=0,
                            cbte_fch=FECHA, imp_total=D("999.00"))
    stub = WSFEStubAdapter(comprobante_ajeno=ajeno)
    nuestro = (await stub.request_cae(_request())).cae if enviado else None

    rec = await stub.reconcile_submitted(_request(), requested_number=42)

    assert (rec.outcome, rec.comprobante, rec.fecha_comprobante) == ("authorized", ajeno, FECHA)
    assert rec.cae and rec.cae != nuestro
    assert _comparar(_request(), rec).verdict == dv.ES_OTRO


@pytest.mark.asyncio
async def test_sigue_negandose_en_produccion():
    ajeno = ArcaComprobante(imp_total=D("999.00"))
    stub = WSFEStubAdapter(submitted_registry={DOC: 42}, comprobante_ajeno=ajeno)
    produccion = _request(ambiente="produccion")

    response = await stub.request_cae(produccion)
    rec = await stub.reconcile_submitted(produccion, requested_number=42)

    assert (response.cae, rec.outcome, rec.cae, rec.comprobante) == (None, "unknown", None, None)


@pytest.mark.asyncio
async def test_lo_que_no_tiene_sigue_siendo_not_found():
    rec = await WSFEStubAdapter().reconcile_submitted(_request(), requested_number=42)
    assert (rec.outcome, rec.comprobante) == ("not_found", None)
