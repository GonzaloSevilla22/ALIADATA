"""
reconciliacion-verifica-comprobante (tareas 4.1 y 4.2) — auditoría de sólo
lectura de los comprobantes ya autorizados (D13), con la misma comparación que
la reconciliación. Datos sintéticos.
"""
from __future__ import annotations

import datetime
import json
import uuid
from decimal import Decimal
from unittest.mock import AsyncMock, MagicMock

import pytest

from backend.services.fiscal import declared_voucher as dv
from backend.services.fiscal import reconciliation_audit as audit
from backend.services.fiscal.fiscal_document_port import (
    ArcaComprobante,
    IvaRateAmount,
    ReconcileResponse,
)

D = Decimal
ART = datetime.timezone(datetime.timedelta(hours=-3))
ALTA = datetime.datetime(2026, 6, 22, 15, 0, tzinfo=ART)
AUTORIZADO = datetime.datetime(2026, 6, 23, 10, 0, tzinfo=ART)
CAE = "71234567890123"
DOC = "aaaaaaaa-0000-4000-8000-000000000001"


def _doc(**overrides) -> dict:
    base = {
        "id": DOC, "account_id": "acc00000-0000-4000-8000-000000000000",
        "comprobante_type": "factura_c", "punto_de_venta": 3, "number": 501,
        "total": D("32500.00"), "cae": CAE, "emisor_cuit": "20-12345678-6",
        "cuit": "20-11111111-2", "ambiente": "produccion", "status": "authorized",
        "created_at": ALTA, "authorized_at": AUTORIZADO,
        "fecha_comprobante": datetime.date(2026, 6, 23),
        "receptor_iva_condition": None, "receptor_doc_tipo": None, "receptor_doc_nro": None,
        "neto": None, "iva_amount": None, "iva_alicuota_id": None, "iva_breakdown": None,
    }
    base.update(overrides)
    return base


def _voucher(**overrides) -> ArcaComprobante:
    data = dict(
        cbte_tipo=11, punto_de_venta=3, cbte_desde=501, concepto=1, doc_tipo=99, doc_nro=0,
        cbte_fch=datetime.date(2026, 6, 22), imp_total=D("32500.0"), imp_tot_conc=D("0"),
        imp_neto=D("32500.0"), imp_op_ex=D("0"), imp_iva=D("0"), imp_trib=D("0"), mon_id="PES",
        mon_cotiz=D("1"), condicion_iva_receptor_id=5, emision_tipo="CAE",
        fch_proceso="20260622150005",
    )
    data.update(overrides)
    return ArcaComprobante(**data)


def _rec(comprobante=None, **overrides) -> ReconcileResponse:
    data = dict(outcome="authorized", cae=CAE, number=501, comprobante=comprobante or _voucher())
    data.update(overrides)
    return ReconcileResponse(**data)


class _Repo:
    """Sólo sabe leer: cualquier intento de escribir sería un AttributeError."""

    def __init__(self, docs):
        self.docs = docs
        self.calls: list[dict] = []

    async def list_authorized_for_audit(self, *, limit, comprobante_type, ambiente):
        self.calls.append(dict(limit=limit, comprobante_type=comprobante_type, ambiente=ambiente))
        return self.docs


def _adapter(*responses):
    adapter = MagicMock()
    adapter.consultar_comprobante = AsyncMock(side_effect=list(responses))
    adapter.reconcile_submitted = AsyncMock(side_effect=AssertionError("la auditoría no reconcilia"))
    adapter.request_cae = AsyncMock(side_effect=AssertionError("la auditoría no emite"))
    return adapter


async def _auditar(doc=None, rec=None, **kwargs):
    repo, adapter = _Repo([doc or _doc()]), _adapter(rec or _rec())
    rows = await audit.audit_authorized(repo, adapter, **kwargs)
    assert len(rows) == 1
    return rows[0], adapter


@pytest.mark.asyncio
async def test_un_comprobante_que_coincide():
    row, adapter = await _auditar()

    assert (row.result, row.differing, row.unverifiable) == (dv.COINCIDE, (), ())
    assert (row.doc_id, row.comprobante) == (DOC, "0003-00000501")
    request, = adapter.consultar_comprobante.await_args.args
    assert adapter.consultar_comprobante.await_args.kwargs == {"number": 501}
    # El CUIT es el congelado en el comprobante, no el actual del perfil.
    assert (request.cuit_emisor, request.ambiente, request.comprobante_type) == (
        "20-12345678-6", "produccion", "factura_c")


@pytest.mark.asyncio
async def test_un_autorizado_que_no_coincide_informa_el_campo():
    row, _ = await _auditar(rec=_rec(_voucher(imp_total=D("1.00"), imp_neto=D("1.00"))))
    assert (row.result, row.differing) == (dv.ES_OTRO, ("ImpTotal", "ImpNeto"))


@pytest.mark.asyncio
async def test_otro_cae_en_ese_numero_es_una_diferencia():
    row, _ = await _auditar(rec=_rec(cae="79999999999999"))
    assert (row.result, row.differing) == (dv.ES_OTRO, ("CodAutorizacion",))


@pytest.mark.asyncio
async def test_falta_un_exigido():
    row, _ = await _auditar(rec=_rec(_voucher(imp_total=None)))
    assert (row.result, row.unverifiable) == (dv.SIN_VEREDICTO, ("ImpTotal",))


@pytest.mark.asyncio
async def test_factura_b_arma_el_pedido_con_el_receptor_y_el_desglose():
    desglose = json.dumps({"alicuotas": [{"id": 5, "base": "1000.00", "amount": "210.00"}]})
    doc = _doc(comprobante_type="factura_b", total=D("1210.00"), neto=D("1000.00"),
               iva_amount=D("210.00"), iva_breakdown=desglose, receptor_doc_tipo=96,
               receptor_doc_nro="12345678", receptor_iva_condition="consumidor_final")
    comprobante = _voucher(cbte_tipo=6, doc_tipo=96, doc_nro=12345678, imp_total=D("1210"),
                           imp_neto=D("1000"), imp_iva=D("210"),
                           iva=(IvaRateAmount(5, D("1000"), D("210")),))

    row, _ = await _auditar(doc, _rec(comprobante))

    assert row.result == dv.COINCIDE


class TestFecha:
    """No se compara con la guardada: si hubo adopción, se copió de ARCA."""

    @pytest.mark.asyncio
    async def test_dentro_del_lapso_aunque_la_guardada_sea_otra(self):
        row, _ = await _auditar(_doc(fecha_comprobante=datetime.date(2026, 1, 1)))
        assert row.result == dv.COINCIDE

    @pytest.mark.asyncio
    async def test_igual_a_la_guardada_pero_fuera_del_lapso(self):
        ajena = datetime.date(2026, 6, 20)
        row, _ = await _auditar(_doc(fecha_comprobante=ajena), _rec(_voucher(cbte_fch=ajena)))
        assert (row.result, row.differing) == (dv.ES_OTRO, ("CbteFch",))

    @pytest.mark.asyncio
    async def test_sin_autorizacion_en_el_historial(self):
        row, _ = await _auditar(_doc(authorized_at=None))
        assert (row.result, row.unverifiable) == (dv.SIN_VEREDICTO, ("CbteFch",))


@pytest.mark.asyncio
@pytest.mark.parametrize("overrides", [{"ambiente": None}, {"emisor_cuit": None}],
                         ids=["sin_ambiente", "sin_cuit_congelado"])
async def test_no_auditable_no_se_consulta_a_ningun_ambiente(overrides):
    repo, adapter = _Repo([_doc(**overrides)]), _adapter()

    row, = await audit.audit_authorized(repo, adapter)

    assert row.result == audit.NO_AUDITABLE
    adapter.consultar_comprobante.assert_not_awaited()


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("respuesta", "resultado"),
    [
        (ReconcileResponse(outcome="unknown", error_code="RECONCILE_CALL_FAILED"), audit.SIN_CONSULTAR),
        (RuntimeError("sin red"), audit.SIN_CONSULTAR),
        (ReconcileResponse(outcome="not_found", ultimo_autorizado=500), audit.NO_ENCONTRADO),
        (ReconcileResponse(outcome="rejected"), audit.NO_AUTORIZADO),
    ],
)
async def test_lo_que_no_es_un_autorizado_no_es_una_diferencia(respuesta, resultado):
    row, _ = await _auditar(rec=respuesta)
    assert (row.result, row.differing) == (resultado, ())


@pytest.mark.asyncio
async def test_un_documento_que_falla_no_corta_la_corrida():
    repo = _Repo([_doc(), _doc(id=str(uuid.uuid4()))])
    adapter = _adapter(RuntimeError("sin red"), _rec())

    rows = await audit.audit_authorized(repo, adapter)

    assert [r.result for r in rows] == [audit.SIN_CONSULTAR, dv.COINCIDE]


@pytest.mark.asyncio
async def test_los_limites_viajan_a_la_lectura():
    repo = _Repo([])
    await audit.audit_authorized(repo, _adapter(), limit=1, comprobante_type="factura_c",
                                 ambiente="produccion")
    assert repo.calls == [dict(limit=1, comprobante_type="factura_c", ambiente="produccion")]


def test_la_vista_de_solo_lectura_no_tiene_metodos_de_escritura():
    from backend.repositories.fiscal_document_repository import FiscalDocumentRepository

    vista = audit.ReadOnlyAuditRepository(FiscalDocumentRepository(MagicMock()))

    publicos = {nombre for nombre in dir(vista) if not nombre.startswith("_")}
    assert publicos == {"list_authorized_for_audit"}


@pytest.mark.asyncio
async def test_la_lectura_es_un_select_con_filtros():
    from backend.repositories.fiscal_document_repository import FiscalDocumentRepository

    conn = MagicMock()
    conn.fetch = AsyncMock(return_value=[])
    await FiscalDocumentRepository(conn).list_authorized_for_audit(
        limit=2, comprobante_type="factura_c", ambiente="produccion")

    sql, *params = conn.fetch.await_args.args
    assert sql.split()[0] == "SELECT"
    assert not {"INSERT", "UPDATE", "DELETE", "rpc_"} & set(sql.replace("(", " ").split())
    assert "emisor_snapshot->>'cuit'" in sql and "fd.status = 'authorized'" in sql
    assert params == ["factura_c", "produccion", 2]


# ── 4.2 La salida que puede ir a evidence/ ───────────────────────────────────

@pytest.mark.asyncio
async def test_el_resumen_lleva_conteos_nombres_y_la_forma_de_fch_proceso():
    ajeno = _voucher(imp_total=D("98765.43"), doc_tipo=80, doc_nro=30712345671,
                     cbte_fch=datetime.date(2026, 6, 1), fch_proceso="20260601")
    ilegible = _voucher(imp_total=None, mon_id=None, fch_proceso=None,
                        unreadable=frozenset({"ImpTotal"}))
    ids = [str(uuid.uuid4()) for _ in range(4)]
    repo = _Repo([_doc(id=ids[0]), _doc(id=ids[1]), _doc(id=ids[2]), _doc(id=ids[3], ambiente=None)])
    adapter = _adapter(_rec(), _rec(ajeno, cae="79999999999999"), _rec(ilegible))

    rows = await audit.audit_authorized(repo, adapter)
    resumen = audit.evidence_summary(rows)

    for esperado in (
        "Comprobantes: 4", "coincide: 1", "es_otro: 1", "sin_veredicto: 1", "no_auditable: 1",
        "ImpTotal: 1", "DocNro: 1", "CodAutorizacion: 1", "factura_c",
        "14 posiciones: 1", "8 posiciones: 1",
    ):
        assert esperado in resumen, esperado
    # Qué vino, sobre los 3 comprobantes que ARCA informó.
    assert "ImpTotal: 2 de 3, 1 ilegible" in resumen
    assert "MonId: 2 de 3" in resumen
    assert "Iva: 0 de 3" in resumen

    prohibidos = ids + [CAE, "79999999999999", "32500", "98765", "30712345671", "12345678",
                        "2026", "501", "PES"]
    for valor in prohibidos:
        assert valor not in resumen, valor


def test_resumen_de_una_corrida_vacia():
    assert "Comprobantes: 0" in audit.evidence_summary([])


# ── El script ────────────────────────────────────────────────────────────────

def _script():
    from backend.scripts import auditar_comprobantes_autorizados as script
    return script


def test_el_script_no_tiene_opcion_de_aplicar():
    parser = _script().build_parser()
    opciones = {opt for action in parser._actions for opt in action.option_strings}
    assert opciones == {"-h", "--help", "--limit", "--tipo", "--ambiente", "--evidencia"}


@pytest.mark.parametrize("limite", ["0", "-1", "x"])
def test_el_limite_tiene_que_ser_positivo(limite):
    with pytest.raises(SystemExit):
        _script().build_parser().parse_args(["--limit", limite])


async def _correr(monkeypatch, tmp_path, adapter, docs):
    script = _script()
    conn = MagicMock()
    conn.fetch = AsyncMock(return_value=docs)
    conn.close = AsyncMock()
    monkeypatch.setenv("DATABASE_URL", "postgresql://u:p@127.0.0.1:1/x")
    monkeypatch.setattr(script.asyncpg, "connect", AsyncMock(return_value=conn))
    monkeypatch.setattr(script, "build_cae_adapter_from_settings", lambda _conn: adapter)
    salida = tmp_path / "resumen.txt"
    code = await script._run(script.build_parser().parse_args(["--evidencia", str(salida)]))
    return code, salida, conn


@pytest.mark.asyncio
async def test_el_script_se_niega_con_el_stub(monkeypatch, tmp_path, capsys):
    """El stub respondería «no existe» por todo: sería una auditoría falsa."""
    from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter

    code, salida, conn = await _correr(monkeypatch, tmp_path, WSFEStubAdapter(), [_doc()])

    assert code == 2
    assert not salida.exists()
    conn.fetch.assert_not_awaited()
    assert "certificado" in capsys.readouterr().out


@pytest.mark.asyncio
@pytest.mark.parametrize(("respuesta", "esperado"), [(_rec(), 0), (_rec(cae="79999999999999"), 1)])
async def test_el_script_escribe_solo_el_resumen(monkeypatch, tmp_path, capsys, respuesta, esperado):
    from backend.services.fiscal.wsfe_adapter import WSFEAdapter

    adapter = WSFEAdapter()
    adapter.consultar_comprobante = AsyncMock(return_value=respuesta)

    code, salida, conn = await _correr(monkeypatch, tmp_path, adapter, [_doc()])

    consola, archivo = capsys.readouterr().out, salida.read_text(encoding="utf-8")
    assert code == esperado
    assert DOC in consola and DOC not in archivo
    assert "Comprobantes: 1" in archivo and "0003-00000501" not in archivo
    conn.close.assert_awaited_once()


@pytest.mark.asyncio
async def test_una_respuesta_sobre_otro_numero_no_es_una_diferencia():
    """Ni por el CAE: la respuesta no es sobre el comprobante consultado."""
    row, _ = await _auditar(rec=_rec(_voucher(cbte_desde=502), cae="79999999999999"))

    assert (row.result, row.differing, row.unverifiable) == (dv.SIN_VEREDICTO, (), ("CbteDesde",))
