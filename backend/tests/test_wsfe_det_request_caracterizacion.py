"""
reconciliacion-verifica-comprobante (tarea 1.2) — caracterización del envío a ARCA.

Fija, ANTES de extraer nada del adaptador, lo que hoy sale hacia ARCA:
  * el `FECAEDetRequest` completo de A, B y C, en VALOR y en TIPO (`int` o
    `float`: zeep serializa distinto y ARCA devuelve lo que recibió);
  * cada error previo al envío: su texto, qué llamadas a ARCA hubo antes y si
    hubo marca.

Todo pasa por `request_cae`, que es la puerta que usa el relay. El SOAP es un
`SimpleNamespace` (en un `MagicMock` ningún campo falta). Datos sintéticos.
"""
from __future__ import annotations

import datetime
from decimal import Decimal
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import pytest

from backend.core.config import settings
from backend.services.fiscal import wsfe_adapter
from backend.services.fiscal.fiscal_document_port import CAERequest, IvaRateAmount

FECHA = datetime.date(2026, 6, 23)
ULTIMO = 41


class _Arca:
    """WSFEv1 enlatado que anota el orden de llamadas y de la marca."""

    def __init__(self) -> None:
        self.log: list[str] = []
        self.det_requests: list[dict] = []
        self.service = SimpleNamespace(
            FECompUltimoAutorizado=self._ultimo,
            FECAESolicitar=self._solicitar,
        )

    def _ultimo(self, **_kwargs):
        self.log.append("FECompUltimoAutorizado")
        return SimpleNamespace(Errors=None, CbteNro=ULTIMO)

    def _solicitar(self, **kwargs):
        self.log.append("FECAESolicitar")
        self.det_requests.extend(kwargs["FeCAEReq"]["FeDetReq"]["FECAEDetRequest"])
        det = SimpleNamespace(
            Resultado="A", CAE="12345678901234", CAEFchVto="20260703",
            CbteDesde=ULTIMO + 1, CbteFch="20260623", Observaciones=None,
        )
        return SimpleNamespace(FeDetResp=SimpleNamespace(FECAEDetResponse=[det]))

    async def marca(self, numero: int) -> None:
        self.log.append(f"marca:{numero}")


def _request(comprobante_type: str, **overrides) -> CAERequest:
    data = dict(
        account_id="aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
        fiscal_document_id="dddddddd-dddd-dddd-dddd-dddddddddddd",
        comprobante_type=comprobante_type,
        punto_de_venta=1,
        number=42,
        total=Decimal("1500.00"),
        cuit_emisor="20-12345678-9",
        ambiente="homologacion",
        fecha_comprobante=FECHA,
    )
    data.update(overrides)
    return CAERequest(**data)


def _factura_a(**overrides) -> CAERequest:
    data = dict(
        total=Decimal("2315.00"),
        receptor_iva_condition="responsable_inscripto",
        receptor_doc_tipo=80,
        receptor_doc_nro="20-00000000-1",
        neto=Decimal("2000.00"),
        iva_amount=Decimal("315.00"),
        iva_breakdown=(
            IvaRateAmount(id=5, base=Decimal("1000.00"), amount=Decimal("210.00")),
            IvaRateAmount(id=4, base=Decimal("1000.00"), amount=Decimal("105.00")),
        ),
    )
    data.update(overrides)
    return _request("factura_a", **data)


def _factura_b(**overrides) -> CAERequest:
    data = dict(
        total=Decimal("1210.00"),
        neto=Decimal("1000.00"),
        iva_amount=Decimal("210.00"),
        iva_alicuota_id=5,
    )
    data.update(overrides)
    return _request("factura_b", **data)


async def _emitir(request: CAERequest) -> tuple[_Arca, object]:
    arca = _Arca()
    request.on_submit_start = arca.marca
    adapter = wsfe_adapter.WSFEAdapter()
    with patch.object(adapter, "_get_wsaa_token", AsyncMock(return_value=("token", "sign"))), \
            patch.object(wsfe_adapter, "_build_zeep_client", return_value=arca):
        response = await adapter.request_cae(request)
    return arca, response


def _tipado(value):
    """El valor junto con su tipo, recursivo: `0 != 0.0` para esta comparación."""
    if isinstance(value, dict):
        return {key: _tipado(item) for key, item in value.items()}
    if isinstance(value, list):
        return [_tipado(item) for item in value]
    return (type(value).__name__, value)


def _det(**overrides) -> dict:
    """El detalle de una Factura C sin identificar; los demás tipos lo ajustan."""
    det = {
        "Concepto": 1,
        "DocTipo": 99,
        "DocNro": 0,
        "CbteDesde": 42,
        "CbteHasta": 42,
        "CbteFch": "20260623",
        "ImpTotal": 1500.0,
        "ImpTotConc": 0,
        "ImpNeto": 1500.0,
        "ImpOpEx": 0,
        "ImpIVA": 0.0,
        "ImpTrib": 0,
        "MonId": "PES",
        "MonCotiz": 1,
        "CondicionIVAReceptorId": 5,
    }
    det.update(overrides)
    return det


CASOS = {
    "a_dos_alicuotas": (
        _factura_a(),
        _det(
            DocTipo=80, DocNro=20000000001, ImpTotal=2315.0, ImpNeto=2000.0, ImpIVA=315.0,
            CondicionIVAReceptorId=1,
            Iva={"AlicIva": [
                {"Id": 5, "BaseImp": 1000.0, "Importe": 210.0},
                {"Id": 4, "BaseImp": 1000.0, "Importe": 105.0},
            ]},
        ),
    ),
    "b_una_alicuota": (
        _factura_b(),
        _det(
            ImpTotal=1210.0, ImpNeto=1000.0, ImpIVA=210.0,
            Iva={"AlicIva": [{"Id": 5, "BaseImp": 1000.0, "Importe": 210.0}]},
        ),
    ),
    "b_con_dni": (
        _factura_b(receptor_doc_tipo=96, receptor_doc_nro="12345678"),
        _det(
            DocTipo=96, DocNro=12345678, ImpTotal=1210.0, ImpNeto=1000.0, ImpIVA=210.0,
            Iva={"AlicIva": [{"Id": 5, "BaseImp": 1000.0, "Importe": 210.0}]},
        ),
    ),
    "c_sin_identificar": (_request("factura_c"), _det()),
    "c_con_cuit": (
        _request("factura_c", cuit_receptor="30-00000000-7", receptor_iva_condition="monotributista"),
        _det(DocTipo=80, DocNro=30000000007, CondicionIVAReceptorId=6),
    ),
    "c_ignora_desglose": (
        _request("factura_c", neto=Decimal("1.00"), iva_amount=Decimal("0.21"), iva_alicuota_id=5),
        _det(),
    ),
}


@pytest.mark.asyncio
@pytest.mark.parametrize("caso", CASOS)
async def test_el_detalle_que_sale_hacia_arca(caso):
    request, esperado = CASOS[caso]

    arca, response = await _emitir(request)

    assert response.is_approved, response.error_detail
    assert arca.log == ["FECompUltimoAutorizado", "marca:42", "FECAESolicitar"]
    assert [_tipado(det) for det in arca.det_requests] == [_tipado(esperado)]
    assert list(arca.det_requests[0]) == list(esperado), "cambió el orden de los campos"


_CONDICIONES = (
    "['responsable_inscripto', 'monotributista', 'monotributista_social', "
    "'trabajador_independiente_promovido', 'exento', 'no_alcanzado', 'consumidor_final']"
)
_TEXTO_CONDICION = (
    "CondicionIVAReceptorId: condicion IVA del receptor desconocida: 'otra'. "
    f"Valores validos: {_CONDICIONES}"
)

# Levantan ANTES de consultar el último autorizado: ninguna llamada a ARCA.
ERRORES_ANTES_DE_ARCA = {
    "tipo_desconocido": (
        _request("factura_x", receptor_iva_condition="otra"),
        "Tipo de comprobante sin código de ARCA: 'factura_x'",
    ),
    "condicion_desconocida": (
        _request("factura_c", receptor_iva_condition="otra", total=Decimal("999999999.00")),
        _TEXTO_CONDICION,
    ),
    "documento_no_numerico": (
        _request("factura_c", receptor_doc_tipo=96, receptor_doc_nro="abc"),
        "invalid literal for int() with base 10: 'abc'",
    ),
}


@pytest.mark.asyncio
@pytest.mark.parametrize("caso", ERRORES_ANTES_DE_ARCA)
async def test_error_previo_a_la_consulta_del_ultimo(caso):
    request, texto = ERRORES_ANTES_DE_ARCA[caso]

    arca, response = await _emitir(request)

    assert (response.error_code, response.error_detail) == ("WSFE_ERROR", texto)
    assert response.submitted is False
    assert arca.log == []


@pytest.mark.asyncio
@pytest.mark.parametrize("exceso", [Decimal("0"), Decimal("1.00")])
async def test_el_umbral_levanta_antes_de_la_consulta(exceso):
    umbral = settings.afip_consumidor_final_threshold
    total = Decimal(str(umbral)) + exceso

    arca, response = await _emitir(_request("factura_c", total=total))

    assert response.error_detail == (
        f"RECEPTOR_REQUIRED: el comprobante de ${float(total):,.2f} alcanza el umbral de "
        f"identificación obligatoria del receptor (${umbral:,.0f}, RG 5824/2026). "
        "Identificá al receptor con CUIT o DNI para emitirlo."
    )
    assert arca.log == []


_SIN_DESGLOSE = (
    "IVA_BREAKDOWN_REQUIRED: Factura A/B requiere el desglose de IVA "
    "(neto + iva_amount). La venta debe proveerlo antes de emitir."
)

# Levantan DESPUÉS de consultar el último autorizado y ANTES de la marca.
ERRORES_DE_DESGLOSE = {
    "sin_neto": (_factura_b(neto=None), _SIN_DESGLOSE),
    "sin_iva": (_factura_b(iva_amount=None), _SIN_DESGLOSE),
    "sin_alicuota": (
        _factura_b(iva_alicuota_id=None),
        "IVA_BREAKDOWN_REQUIRED: Factura A/B sin desglose por alícuota ni iva_alicuota_id.",
    ),
    "alicuota_repetida": (
        _factura_a(iva_breakdown=(
            IvaRateAmount(id=5, base=Decimal("1000.00"), amount=Decimal("210.00")),
            IvaRateAmount(id=5, base=Decimal("1000.00"), amount=Decimal("105.00")),
        )),
        "IVA_BREAKDOWN_INVALID: alícuota repetida (ids [5, 5])",
    ),
    "desglose_ilegible": (
        _factura_a(iva_breakdown=()),
        "IVA_BREAKDOWN_INVALID: las bases no suman ImpNeto",
    ),
    "importes_no_suman": (
        _factura_a(iva_amount=Decimal("316.00")),
        "IVA_BREAKDOWN_INVALID: los importes no suman ImpIVA",
    ),
    "total_no_cierra": (
        _factura_a(total=Decimal("2316.00")),
        "IVA_BREAKDOWN_INVALID: ImpNeto + ImpIVA no da ImpTotal",
    ),
}


@pytest.mark.asyncio
@pytest.mark.parametrize("caso", ERRORES_DE_DESGLOSE)
async def test_error_de_desglose_entre_la_consulta_y_la_marca(caso):
    request, texto = ERRORES_DE_DESGLOSE[caso]

    arca, response = await _emitir(request)

    assert (response.error_code, response.error_detail) == ("WSFE_ERROR", texto)
    assert arca.log == ["FECompUltimoAutorizado"]
