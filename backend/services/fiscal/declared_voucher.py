"""
reconciliacion-verifica-comprobante — lo que se le declara a ARCA por un
comprobante, y la comparación contra lo que ARCA tiene en ese número.

Módulo puro (design D1/D6): sin SOAP, sin red, sin configuración y sin reloj.
Lo usan el envío, para armar el `FECAEDetRequest`, y la reconciliación, para
comparar: con dos derivaciones paralelas, cada divergencia sería una diferencia
falsa que congela una factura propia.

No forman parte de lo declarado el número (lo asigna ARCA), la fecha (la del
día del envío) ni el umbral `RECEPTOR_REQUIRED` (depende de configuración y
queda en el envío).
"""
from __future__ import annotations

import datetime
from dataclasses import dataclass
from decimal import Decimal

from backend.core.timezone import today_in_argentina
from backend.services.fiscal.comprobante import (
    COMPROBANTE_AFIP_CODE,
    DOC_TIPO_SIN_IDENTIFICAR,
    resolve_receptor_doc,
)
from backend.services.fiscal.fiscal_document_port import (
    ArcaComprobante,
    CAERequest,
    IvaRateAmount,
)
from backend.services.fiscal.receptor_condition import RECEPTOR_CONDITIONS

# Tipos de comprobante que discriminan IVA (tipo A y B).
# Tipo C (monotributista emisor) no lleva array Iva.
CBTE_CON_IVA = {1, 2, 3, 6, 7, 8}   # factura/nota A y B

# La app siempre declara productos, en pesos.
CONCEPTO_PRODUCTOS = 1
MONEDA_PESOS = "PES"

# Ventana de fecha (D3). La fecha enviada no se guarda: se calculó al empezar el
# tick, a lo sumo unos minutos antes de la marca (hay cuatro esperas de red en
# el medio). El minuto cubre la diferencia de reloj entre el backend y la base.
_MARGEN_ENVIO = datetime.timedelta(minutes=5)
_MARGEN_RELOJ = datetime.timedelta(minutes=1)

# Primer y último día admitidos para `CbteFch`, ambos inclusive.
DateWindow = tuple[datetime.date, datetime.date]

# Veredictos de la comparación (D5).
COINCIDE = "coincide"
ES_OTRO = "es_otro"
SIN_VEREDICTO = "sin_veredicto"

# Lo que emite la app: comprobantes con CAE (un `CAEA` es ajeno).
_EMISION_CON_CAE = "CAE"


@dataclass(frozen=True)
class DeclaredVoucher:
    """El contenido fiscal que se declara a ARCA, en tipos de dominio."""

    cbte_tipo: int
    punto_de_venta: int
    concepto: int
    doc_tipo: int
    doc_nro: int
    imp_total: Decimal
    imp_tot_conc: Decimal
    imp_neto: Decimal
    imp_op_ex: Decimal
    imp_iva: Decimal
    imp_trib: Decimal
    iva: tuple[IvaRateAmount, ...] | None   # None = tipo C, sin array Iva
    mon_id: str
    mon_cotiz: Decimal
    condicion_iva_receptor_id: int


def cbte_tipo_arca(comprobante_type: str) -> int:
    """CbteTipo de ARCA. Un tipo desconocido falla: nunca se sustituye por otro."""
    if comprobante_type not in COMPROBANTE_AFIP_CODE:
        raise ValueError(f"Tipo de comprobante sin código de ARCA: {comprobante_type!r}")
    return COMPROBANTE_AFIP_CODE[comprobante_type]


def receptor_condition_id(invoice_data: CAERequest) -> int:
    """CondicionIVAReceptorId (RG 5616/2024).

    La ausencia del campo provoca Code 10246 en ARCA: sin condición se declara
    consumidor final y ante una desconocida se falla, nunca se omite.
    """
    code = invoice_data.receptor_iva_condition
    if code is None:
        # Default seguro para flujos que aun no envian la condicion
        code = "consumidor_final"
    if code not in RECEPTOR_CONDITIONS:
        raise ValueError(
            f"CondicionIVAReceptorId: condicion IVA del receptor desconocida: "
            f"'{code}'. Valores validos: {list(RECEPTOR_CONDITIONS)}"
        )
    return RECEPTOR_CONDITIONS[code].afip_id


def _money(value: object) -> Decimal:
    return Decimal(str(value))


def _desglose_verificado(
    invoice_data: CAERequest,
) -> tuple[Decimal, Decimal, tuple[IvaRateAmount, ...]]:
    """(neto, IVA, alícuotas) de un comprobante A o B, verificados.

    Desde el desglose persistido; sin él, desde neto + iva_amount +
    iva_alicuota_id (comprobante de una sola alícuota). Sin desglose no hay
    default: ni IVA en cero ni alícuota supuesta.
    """
    if invoice_data.neto is None or invoice_data.iva_amount is None:
        raise ValueError(
            "IVA_BREAKDOWN_REQUIRED: Factura A/B requiere el desglose de IVA "
            "(neto + iva_amount). La venta debe proveerlo antes de emitir."
        )
    neto = _money(invoice_data.neto)
    iva = _money(invoice_data.iva_amount)

    if invoice_data.iva_breakdown is not None:
        rates = [(r.id, r.base, r.amount) for r in invoice_data.iva_breakdown]
    elif invoice_data.iva_alicuota_id is not None:
        rates = [(invoice_data.iva_alicuota_id, neto, iva)]
    else:
        raise ValueError(
            "IVA_BREAKDOWN_REQUIRED: Factura A/B sin desglose por alícuota ni "
            "iva_alicuota_id."
        )

    ids = [rate_id for rate_id, _, _ in rates]
    if len(set(ids)) != len(ids):
        raise ValueError(f"IVA_BREAKDOWN_INVALID: alícuota repetida (ids {ids})")
    if sum((base for _, base, _ in rates), Decimal(0)) != neto:
        raise ValueError("IVA_BREAKDOWN_INVALID: las bases no suman ImpNeto")
    if sum((amount for _, _, amount in rates), Decimal(0)) != iva:
        raise ValueError("IVA_BREAKDOWN_INVALID: los importes no suman ImpIVA")
    if neto + iva != _money(invoice_data.total):
        raise ValueError("IVA_BREAKDOWN_INVALID: ImpNeto + ImpIVA no da ImpTotal")

    return neto, iva, tuple(IvaRateAmount(rate_id, base, amount) for rate_id, base, amount in rates)


def alic_iva(rate: IvaRateAmount) -> dict:
    """Una entrada `AlicIva` del pedido. A float recién acá, en el borde SOAP."""
    return {"Id": rate.id, "BaseImp": float(rate.base), "Importe": float(rate.amount)}


def iva_discriminado(invoice_data: CAERequest) -> tuple[Decimal, Decimal, list[dict]]:
    """(neto, IVA, AlicIva) de un comprobante A o B, verificados antes de enviar."""
    neto, iva, rates = _desglose_verificado(invoice_data)
    return neto, iva, [alic_iva(rate) for rate in rates]


def declared_voucher(invoice_data: CAERequest) -> DeclaredVoucher:
    """Lo que se declara a ARCA por `invoice_data`.

    Levanta (`ValueError` / `ArithmeticError`) si no se puede derivar: tipo o
    condición desconocidos, documento no numérico o desglose ilegible.
    """
    cbte_tipo = cbte_tipo_arca(invoice_data.comprobante_type)
    condicion_id = receptor_condition_id(invoice_data)
    # 80=CUIT, 96=DNI, 99=sin identificar (DocNro=0). La regla vive en
    # `comprobante.py`, compartida con la factura impresa y su QR.
    doc_tipo, doc_nro = resolve_receptor_doc(
        invoice_data.receptor_doc_tipo,
        invoice_data.receptor_doc_nro,
        invoice_data.cuit_receptor,
    )
    total = _money(invoice_data.total)

    if cbte_tipo in CBTE_CON_IVA:
        # Tipo A/B: IVA discriminado, una entrada por alícuota (D6).
        neto, iva, rates = _desglose_verificado(invoice_data)
    else:
        # Tipo C (monotributista emisor): sin IVA discriminado.
        neto, iva, rates = total, Decimal(0), None

    return DeclaredVoucher(
        cbte_tipo=cbte_tipo,
        punto_de_venta=invoice_data.punto_de_venta,
        concepto=CONCEPTO_PRODUCTOS,
        doc_tipo=doc_tipo,
        doc_nro=doc_nro,
        imp_total=total,
        imp_tot_conc=Decimal(0),
        imp_neto=neto,
        imp_op_ex=Decimal(0),
        imp_iva=iva,
        imp_trib=Decimal(0),
        iva=rates,
        mon_id=MONEDA_PESOS,
        mon_cotiz=Decimal(1),
        condicion_iva_receptor_id=condicion_id,
    )


def _tiene_huso(instant: object) -> bool:
    return isinstance(instant, datetime.datetime) and instant.utcoffset() is not None


def submit_window(submit_started_at: object) -> DateWindow | None:
    """Los días en Argentina que pudo llevar un envío marcado en ese instante.

    None si no hay marca o no tiene huso: nunca se supone uno.
    """
    if not _tiene_huso(submit_started_at):
        return None
    return (
        today_in_argentina(submit_started_at - _MARGEN_ENVIO),
        today_in_argentina(submit_started_at + _MARGEN_RELOJ),
    )


def lapse_window(created_at: object, authorized_at: object) -> DateWindow | None:
    """Los días entre el alta y la autorización que registra el historial.

    Es la ventana de la auditoría (D13): la fecha guardada pudo copiarse de
    ARCA, así que compararla contra ARCA no prueba nada.
    """
    if not (_tiene_huso(created_at) and _tiene_huso(authorized_at)):
        return None
    return (
        today_in_argentina(created_at - _MARGEN_RELOJ),
        today_in_argentina(authorized_at + _MARGEN_RELOJ),
    )


@dataclass(frozen=True)
class VoucherComparison:
    """El veredicto y NOMBRES de campo; nunca valores (son de un tercero).

    `differing`: campos legibles y distintos. `unverifiable`: lo que impide
    afirmar que coincide (`comprobante`, `pedido_local`, un eco que no es lo
    consultado o un campo exigido ausente o ilegible).
    """

    verdict: str
    differing: tuple[str, ...] = ()
    unverifiable: tuple[str, ...] = ()


def _mismas_alicuotas(enviadas: tuple[IvaRateAmount, ...], arca: tuple[IvaRateAmount, ...]) -> bool:
    """Sin orden, pero con multiplicidad: una alícuota repetida es una diferencia."""
    def clave(rate: IvaRateAmount):
        return (rate.id, rate.base, rate.amount)

    return sorted(map(clave, enviadas)) == sorted(map(clave, arca))


def compare_voucher(
    invoice_data: CAERequest,
    comprobante: ArcaComprobante | None,
    *,
    requested_number: int,
    dates: DateWindow | None,
) -> VoucherComparison:
    """¿El comprobante que ARCA tiene en `requested_number` es el que se envió?

    Sin tolerancia. `dates` sale de `submit_window` (reconciliación) o de
    `lapse_window` (auditoría); la fecha de `invoice_data` no se usa, porque el
    pedido reconstruido lleva la de hoy.
    """
    if comprobante is None:
        return VoucherComparison(SIN_VEREDICTO, unverifiable=("comprobante",))
    try:
        declarado = declared_voucher(invoice_data)
    except (ValueError, TypeError, ArithmeticError):
        return VoucherComparison(SIN_VEREDICTO, unverifiable=("pedido_local",))

    # Eco de la consulta: si la respuesta es sobre otra cosa, no sirve ni para
    # coincidir ni para diferir. Ausente = se usa lo pedido.
    ajeno_a_la_consulta = tuple(
        nombre
        for nombre, valor, pedido in (
            ("CbteTipo", comprobante.cbte_tipo, declarado.cbte_tipo),
            ("PtoVta", comprobante.punto_de_venta, declarado.punto_de_venta),
            ("CbteDesde", comprobante.cbte_desde, requested_number),
        )
        if nombre in comprobante.unreadable or (valor is not None and valor != pedido)
    )
    if ajeno_a_la_consulta:
        return VoucherComparison(SIN_VEREDICTO, unverifiable=ajeno_a_la_consulta)

    differing: list[str] = []
    unverifiable: list[str] = []

    def comparar(nombre: str, enviado: object, arca: object, *, exigido: bool) -> None:
        if arca is None:
            if exigido:
                unverifiable.append(nombre)
        elif arca != enviado:
            differing.append(nombre)

    discrimina_iva = declarado.cbte_tipo in CBTE_CON_IVA
    doc_nro = comprobante.doc_nro
    if doc_nro is None and comprobante.doc_tipo == DOC_TIPO_SIN_IDENTIFICAR \
            and "DocNro" not in comprobante.unreadable:
        doc_nro = 0

    comparar("ImpTotal", declarado.imp_total, comprobante.imp_total, exigido=True)

    if comprobante.cbte_fch is None or dates is None:
        unverifiable.append("CbteFch")
    elif not dates[0] <= comprobante.cbte_fch <= dates[1]:
        differing.append("CbteFch")

    comparar("DocTipo", declarado.doc_tipo, comprobante.doc_tipo, exigido=True)
    comparar("DocNro", declarado.doc_nro, doc_nro, exigido=True)
    comparar("ImpNeto", declarado.imp_neto, comprobante.imp_neto, exigido=discrimina_iva)
    comparar("ImpIVA", declarado.imp_iva, comprobante.imp_iva, exigido=discrimina_iva)

    if comprobante.iva is None:
        if discrimina_iva:
            unverifiable.append("Iva")
    elif not _mismas_alicuotas(declarado.iva or (), comprobante.iva):
        differing.append("Iva")

    for nombre, enviado, arca in (
        ("ImpTotConc", declarado.imp_tot_conc, comprobante.imp_tot_conc),
        ("ImpOpEx", declarado.imp_op_ex, comprobante.imp_op_ex),
        ("ImpTrib", declarado.imp_trib, comprobante.imp_trib),
        ("Concepto", declarado.concepto, comprobante.concepto),
        ("MonId", declarado.mon_id, comprobante.mon_id),
        ("MonCotiz", declarado.mon_cotiz, comprobante.mon_cotiz),
        ("CondicionIVAReceptorId", declarado.condicion_iva_receptor_id,
         comprobante.condicion_iva_receptor_id),
        ("EmisionTipo", _EMISION_CON_CAE, comprobante.emision_tipo),
    ):
        comparar(nombre, enviado, arca, exigido=False)

    if differing:
        verdict = ES_OTRO
    elif unverifiable:
        verdict = SIN_VEREDICTO
    else:
        verdict = COINCIDE
    return VoucherComparison(verdict, tuple(differing), tuple(unverifiable))
