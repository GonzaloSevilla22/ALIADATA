"""
reconciliacion-verifica-comprobante (A1) — `declared_voucher`: lo que se declara
a ARCA, la ventana de fecha y la comparación. Módulo puro: sin SOAP, sin red,
sin configuración. Datos sintéticos.
"""
from __future__ import annotations

import datetime
from decimal import Decimal

import pytest

from backend.services.fiscal import declared_voucher as dv
from backend.services.fiscal.fiscal_document_port import ArcaComprobante, CAERequest, IvaRateAmount

D = Decimal


def _request(comprobante_type: str = "factura_c", **overrides) -> CAERequest:
    data = dict(
        account_id="aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
        fiscal_document_id="dddddddd-dddd-dddd-dddd-dddddddddddd",
        comprobante_type=comprobante_type,
        punto_de_venta=3,
        number=42,
        total=D("1500.00"),
        cuit_emisor="20-12345678-9",
        ambiente="homologacion",
    )
    data.update(overrides)
    return CAERequest(**data)


def _factura_a(**overrides) -> CAERequest:
    data = dict(
        total=D("2315.00"),
        receptor_iva_condition="responsable_inscripto",
        receptor_doc_tipo=80,
        receptor_doc_nro="20-00000000-1",
        neto=D("2000.00"),
        iva_amount=D("315.00"),
        iva_breakdown=(
            IvaRateAmount(id=5, base=D("1000.00"), amount=D("210.00")),
            IvaRateAmount(id=4, base=D("1000.00"), amount=D("105.00")),
        ),
    )
    data.update(overrides)
    return _request("factura_a", **data)


def _factura_b(**overrides) -> CAERequest:
    data = dict(total=D("1210.00"), neto=D("1000.00"), iva_amount=D("210.00"), iva_alicuota_id=5)
    data.update(overrides)
    return _request("factura_b", **data)


# ── 2.1 Lo declarado ─────────────────────────────────────────────────────────

class TestLoDeclarado:

    def test_factura_c_sin_identificar(self):
        assert dv.declared_voucher(_request()) == dv.DeclaredVoucher(
            cbte_tipo=11, punto_de_venta=3, concepto=1, doc_tipo=99, doc_nro=0,
            imp_total=D("1500.00"), imp_tot_conc=D(0), imp_neto=D("1500.00"), imp_op_ex=D(0),
            imp_iva=D(0), imp_trib=D(0), iva=None, mon_id="PES", mon_cotiz=D(1),
            condicion_iva_receptor_id=5,
        )

    def test_factura_c_con_cuit(self):
        declarado = dv.declared_voucher(
            _request(cuit_receptor="30-00000000-7", receptor_iva_condition="monotributista")
        )
        assert (declarado.doc_tipo, declarado.doc_nro) == (80, 30000000007)
        assert declarado.condicion_iva_receptor_id == 6
        assert declarado.iva is None

    def test_factura_a_con_dos_alicuotas(self):
        declarado = dv.declared_voucher(_factura_a())
        assert declarado.cbte_tipo == 1
        assert (declarado.imp_total, declarado.imp_neto, declarado.imp_iva) == (
            D("2315.00"), D("2000.00"), D("315.00"))
        assert declarado.iva == (
            IvaRateAmount(5, D("1000.00"), D("210.00")),
            IvaRateAmount(4, D("1000.00"), D("105.00")),
        )

    def test_factura_b_con_una_sola_alicuota(self):
        declarado = dv.declared_voucher(_factura_b())
        assert declarado.cbte_tipo == 6
        assert declarado.iva == (IvaRateAmount(5, D("1000.00"), D("210.00")),)

    @pytest.mark.parametrize(
        ("request_", "texto"),
        [
            (_request("factura_x"), "Tipo de comprobante sin código de ARCA"),
            (_request(receptor_iva_condition="otra"), "condicion IVA del receptor desconocida"),
            (_request(receptor_doc_tipo=96, receptor_doc_nro="abc"), "invalid literal"),
            (_factura_b(neto=None), "IVA_BREAKDOWN_REQUIRED"),
            (_factura_a(iva_breakdown=()), "las bases no suman ImpNeto"),
        ],
    )
    def test_lo_que_no_se_puede_derivar_levanta_con_el_texto_de_siempre(self, request_, texto):
        with pytest.raises(ValueError, match=texto):
            dv.declared_voucher(request_)

    def test_no_depende_del_umbral_de_identificacion(self):
        """El umbral es configuración y queda en el envío."""
        declarado = dv.declared_voucher(_request(total=D("999999999.00")))
        assert declarado.doc_tipo == 99


# ── 2.4 La ventana de fecha (D3) ─────────────────────────────────────────────

ART = datetime.timezone(datetime.timedelta(hours=-3))
HOY_ = datetime.date(2026, 6, 23)
AYER = datetime.date(2026, 6, 22)
MANANA = datetime.date(2026, 6, 24)


def _marca(hora: int, minuto: int, segundo: int = 0) -> datetime.datetime:
    return datetime.datetime(2026, 6, 23, hora, minuto, segundo, tzinfo=ART)


class TestVentanaDeLaMarca:

    @pytest.mark.parametrize(
        ("marca", "desde", "hasta"),
        [
            (_marca(15, 0), HOY_, HOY_),
            (_marca(0, 1), AYER, HOY_),
            (_marca(0, 4), AYER, HOY_),
            (_marca(0, 5), HOY_, HOY_),
            (_marca(0, 6), HOY_, HOY_),
            (_marca(23, 59, 30), HOY_, MANANA),
        ],
    )
    def test_dias_admitidos(self, marca, desde, hasta):
        assert dv.submit_window(marca) == (desde, hasta)

    def test_marca_en_utc_de_otro_dia_calendario(self):
        """01:00 UTC del 24 son las 22:00 del 23 en Argentina."""
        marca = datetime.datetime(2026, 6, 24, 1, 0, tzinfo=datetime.timezone.utc)
        assert dv.submit_window(marca) == (HOY_, HOY_)

    @pytest.mark.parametrize("marca", [datetime.datetime(2026, 6, 23, 15, 0), None, "2026-06-23T15:00:00-03:00"])
    def test_sin_huso_o_sin_marca_no_hay_ventana(self, marca):
        assert dv.submit_window(marca) is None

    def test_lapso_entre_el_alta_y_la_autorizacion(self):
        """La auditoría no compara con la fecha guardada sino con el lapso."""
        alta = datetime.datetime(2026, 6, 22, 15, 0, tzinfo=ART)
        autorizacion = datetime.datetime(2026, 6, 24, 9, 0, tzinfo=ART)
        assert dv.lapse_window(alta, autorizacion) == (AYER, MANANA)

    @pytest.mark.parametrize(("alta", "autorizacion"), [(None, _marca(15, 0)), (_marca(15, 0), None)])
    def test_lapso_incompleto_no_hay_ventana(self, alta, autorizacion):
        assert dv.lapse_window(alta, autorizacion) is None


# ── 2.5 / 2.6 El comparador (D2, D4, D5) ─────────────────────────────────────

NUMERO = 42
VENTANA = (HOY_, HOY_)


def _en_arca(request: CAERequest, **overrides) -> ArcaComprobante:
    """Lo que ARCA devuelve cuando tiene exactamente lo enviado (floats → texto)."""
    declarado = dv.declared_voucher(request)
    data = dict(
        cbte_tipo=declarado.cbte_tipo, punto_de_venta=3, cbte_desde=NUMERO,
        concepto=1, doc_tipo=declarado.doc_tipo, doc_nro=declarado.doc_nro, cbte_fch=HOY_,
        imp_total=D(str(float(declarado.imp_total))), imp_tot_conc=D("0"),
        imp_neto=D(str(float(declarado.imp_neto))), imp_op_ex=D("0"),
        imp_iva=D(str(float(declarado.imp_iva))), imp_trib=D("0"),
        mon_id="PES", mon_cotiz=D("1"),
        condicion_iva_receptor_id=declarado.condicion_iva_receptor_id, emision_tipo="CAE",
        iva=None if declarado.iva is None else tuple(
            IvaRateAmount(r.id, D(str(float(r.base))), D(str(float(r.amount))))
            for r in declarado.iva
        ),
        fch_proceso="20260623150003",
    )
    data.update(overrides)
    return ArcaComprobante(**data)


def _comparar(request, comprobante, fechas=VENTANA):
    return dv.compare_voucher(request, comprobante, requested_number=NUMERO, dates=fechas)


TIPOS = {"a": _factura_a, "b": _factura_b, "c": _request}
SIEMPRE_EXIGIDOS = {
    "ImpTotal": ("imp_total", D("1.00")),
    "CbteFch": ("cbte_fch", AYER),
    "DocTipo": ("doc_tipo", 96),
    "DocNro": ("doc_nro", 12345678),
}
EXIGIDOS_EN_A_Y_B = {
    "ImpNeto": ("imp_neto", D("1.00")),
    "ImpIVA": ("imp_iva", D("1.00")),
    "Iva": ("iva", (IvaRateAmount(5, D("1.00"), D("0.21")),)),
}
SIEMPRE_COMPLEMENTARIOS = {
    "ImpTotConc": ("imp_tot_conc", D("1.00")),
    "ImpOpEx": ("imp_op_ex", D("1.00")),
    "ImpTrib": ("imp_trib", D("1.00")),
    "Concepto": ("concepto", 2),
    "MonId": ("mon_id", "DOL"),
    "MonCotiz": ("mon_cotiz", D("1200.5")),
    "CondicionIVAReceptorId": ("condicion_iva_receptor_id", 4),
    "EmisionTipo": ("emision_tipo", "CAEA"),
}
COMPLEMENTARIOS_EN_C = {"ImpNeto": EXIGIDOS_EN_A_Y_B["ImpNeto"], "ImpIVA": EXIGIDOS_EN_A_Y_B["ImpIVA"]}


def _filas(tipos, campos):
    return [
        pytest.param(tipo, nombre, atributo, otro, id=f"{tipo}-{nombre}")
        for tipo in tipos for nombre, (atributo, otro) in campos.items()
    ]


EXIGIDOS = _filas("abc", SIEMPRE_EXIGIDOS) + _filas("ab", EXIGIDOS_EN_A_Y_B)
COMPLEMENTARIOS = _filas("abc", SIEMPRE_COMPLEMENTARIOS) + _filas("c", COMPLEMENTARIOS_EN_C)


def _sin(request, atributo, nombre, ilegible):
    """El campo ausente o ilegible, con un receptor identificado (DocNro no es 0)."""
    extra = {"unreadable": frozenset({nombre})} if ilegible else {}
    return _en_arca(request, **{atributo: None}, **extra)


def _identificado(tipo: str) -> CAERequest:
    return TIPOS[tipo](receptor_doc_tipo=80, receptor_doc_nro="20000000001")


class TestCampoPorCampo:

    @pytest.mark.parametrize("tipo", TIPOS)
    def test_todo_igual_coincide(self, tipo):
        resultado = _comparar(TIPOS[tipo](), _en_arca(TIPOS[tipo]()))
        assert resultado == dv.VoucherComparison(dv.COINCIDE)

    @pytest.mark.parametrize(("tipo", "nombre", "atributo", "otro"), EXIGIDOS + COMPLEMENTARIOS)
    def test_distinto_es_otro(self, tipo, nombre, atributo, otro):
        request = TIPOS[tipo]()
        resultado = _comparar(request, _en_arca(request, **{atributo: otro}))
        assert (resultado.verdict, resultado.differing) == (dv.ES_OTRO, (nombre,))

    @pytest.mark.parametrize("ilegible", [False, True], ids=["ausente", "ilegible"])
    @pytest.mark.parametrize(("tipo", "nombre", "atributo", "otro"), EXIGIDOS)
    def test_exigido_que_falta_no_da_veredicto(self, tipo, nombre, atributo, otro, ilegible):
        request = _identificado(tipo)
        resultado = _comparar(request, _sin(request, atributo, nombre, ilegible))
        assert (resultado.verdict, resultado.unverifiable) == (dv.SIN_VEREDICTO, (nombre,))
        assert resultado.differing == ()

    @pytest.mark.parametrize("ilegible", [False, True], ids=["ausente", "ilegible"])
    @pytest.mark.parametrize(("tipo", "nombre", "atributo", "otro"), COMPLEMENTARIOS)
    def test_complementario_que_falta_no_impide_coincidir(self, tipo, nombre, atributo, otro, ilegible):
        request = _identificado(tipo)
        resultado = _comparar(request, _sin(request, atributo, nombre, ilegible))
        assert resultado.verdict == dv.COINCIDE


class TestBordes:

    def test_un_centavo(self):
        resultado = _comparar(_request(), _en_arca(_request(), imp_total=D("1500.01"), imp_neto=D("1500.01")))
        assert resultado.verdict == dv.ES_OTRO
        assert resultado.differing == ("ImpTotal", "ImpNeto")

    def test_1500_0_es_1500_00(self):
        assert _comparar(_request(), _en_arca(_request(), imp_total=D("1500.0"))).verdict == dv.COINCIDE

    def test_iva_en_otro_orden(self):
        comprobante = _en_arca(_factura_a())
        al_reves = _en_arca(_factura_a(), iva=tuple(reversed(comprobante.iva)))
        assert _comparar(_factura_a(), al_reves).verdict == dv.COINCIDE

    def test_alicuota_repetida_en_arca_es_otro(self):
        comprobante = _en_arca(_factura_b())
        duplicada = _en_arca(_factura_b(), iva=comprobante.iva * 2)
        assert _comparar(_factura_b(), duplicada).differing == ("Iva",)

    def test_alicuotas_en_una_c(self):
        con_iva = _en_arca(_request(), iva=(IvaRateAmount(5, D("1239.67"), D("260.33")),))
        assert _comparar(_request(), con_iva).differing == ("Iva",)

    def test_doctipo_99_sin_docnro_vale_cero(self):
        assert _comparar(_request(), _en_arca(_request(), doc_nro=None)).verdict == dv.COINCIDE

    def test_doctipo_99_con_docnro_ilegible_no_vale_cero(self):
        comprobante = _en_arca(_request(), doc_nro=None, unreadable=frozenset({"DocNro"}))
        resultado = _comparar(_request(), comprobante)
        assert (resultado.verdict, resultado.unverifiable) == (dv.SIN_VEREDICTO, ("DocNro",))

    def test_mismo_importe_otro_receptor(self):
        ajeno = _en_arca(_request(), doc_tipo=80, doc_nro=30000000007)
        assert _comparar(_request(), ajeno).differing == ("DocTipo", "DocNro")

    def test_diferencia_junto_con_un_campo_ausente_es_otro(self):
        comprobante = _en_arca(_request(), imp_total=D("1.00"), cbte_fch=None)
        resultado = _comparar(_request(), comprobante)
        assert (resultado.verdict, resultado.differing, resultado.unverifiable) == (
            dv.ES_OTRO, ("ImpTotal",), ("CbteFch",))

    @pytest.mark.parametrize(
        ("atributo", "otro", "nombre"),
        [("cbte_desde", 43, "CbteDesde"), ("punto_de_venta", 4, "PtoVta"), ("cbte_tipo", 6, "CbteTipo")],
    )
    def test_eco_de_otra_consulta_no_da_veredicto_ni_diferencia(self, atributo, otro, nombre):
        comprobante = _en_arca(_request(), imp_total=D("1.00"), **{atributo: otro})
        resultado = _comparar(_request(), comprobante)
        assert resultado == dv.VoucherComparison(dv.SIN_VEREDICTO, unverifiable=(nombre,))

    def test_eco_ausente_usa_lo_pedido(self):
        comprobante = _en_arca(_request(), cbte_desde=None, punto_de_venta=None, cbte_tipo=None)
        assert _comparar(_request(), comprobante).verdict == dv.COINCIDE

    def test_eco_ilegible_no_da_veredicto(self):
        comprobante = _en_arca(_request(), cbte_desde=None, unreadable=frozenset({"CbteDesde"}))
        assert _comparar(_request(), comprobante).unverifiable == ("CbteDesde",)

    def test_sin_ventana_la_fecha_no_se_puede_comprobar(self):
        resultado = _comparar(_request(), _en_arca(_request()), fechas=None)
        assert (resultado.verdict, resultado.unverifiable) == (dv.SIN_VEREDICTO, ("CbteFch",))

    @pytest.mark.parametrize("fecha", [AYER, HOY_])
    def test_los_dos_extremos_de_la_ventana(self, fecha):
        comprobante = _en_arca(_request(), cbte_fch=fecha)
        assert _comparar(_request(), comprobante, fechas=(AYER, HOY_)).verdict == dv.COINCIDE

    def test_sin_comprobante_no_hay_veredicto(self):
        resultado = _comparar(_request(), None)
        assert resultado == dv.VoucherComparison(dv.SIN_VEREDICTO, unverifiable=("comprobante",))

    @pytest.mark.parametrize(
        "request_",
        [_factura_b(iva_breakdown=()), _request(receptor_doc_tipo=96, receptor_doc_nro="abc"),
         _request(total="no-es-un-numero")],
        ids=["desglose", "documento", "total"],
    )
    def test_lado_local_que_no_se_puede_derivar(self, request_):
        resultado = _comparar(request_, _en_arca(_request()))
        assert resultado == dv.VoucherComparison(dv.SIN_VEREDICTO, unverifiable=("pedido_local",))

    def test_la_comparacion_no_mira_la_fecha_del_pedido_reconstruido(self):
        """El pedido que arma el relay lleva la fecha de hoy, no la enviada."""
        request = _request(fecha_comprobante=MANANA)
        assert _comparar(request, _en_arca(_request())).verdict == dv.COINCIDE

    def test_el_resultado_no_lleva_valores(self):
        ajeno = _en_arca(
            _factura_a(), imp_total=D("98765.43"), doc_nro=30712345671, cbte_fch=AYER,
            mon_id="DOL", imp_trib=D("777.77"), iva=(IvaRateAmount(9, D("55555.55"), D("1388.89")),),
        )
        resultado = _comparar(_factura_a(), ajeno)
        nombres = {"ImpTotal", "ImpNeto", "ImpIVA", "Iva", "DocNro", "CbteFch", "MonId", "ImpTrib"}
        assert set(resultado.differing) == nombres - {"ImpNeto", "ImpIVA"}
        assert not any(c.isdigit() for c in repr(resultado))


def test_los_nombres_que_usan_el_adapter_y_la_sonda_siguen_estando():
    from backend.services.fiscal import wsfe_adapter

    assert wsfe_adapter._CBTE_CON_IVA == {1, 2, 3, 6, 7, 8}
    assert wsfe_adapter._cbte_tipo("factura_c") == 11
    assert wsfe_adapter._iva_discriminado(_factura_b()) == (
        D("1000.00"), D("210.00"), [{"Id": 5, "BaseImp": 1000.0, "Importe": 210.0}])
    assert wsfe_adapter._CONDICION_IVA_RECEPTOR_ID["consumidor_final"] == 5
