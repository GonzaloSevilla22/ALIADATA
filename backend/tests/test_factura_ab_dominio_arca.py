"""
factura-a-b-responsable-inscripto, entrega A2 (tareas 4.3-4.8) — desglose de IVA
hasta ARCA, Factura C intacta, marca/reconciliación con A y B, y observaciones.

SOAP, WSAA y repositorio simulados; CUIT inventados.
"""
from __future__ import annotations

import datetime
import json
import logging
import pathlib
from decimal import Decimal
from unittest.mock import AsyncMock, MagicMock, patch

import pytest
import requests

from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.services.fiscal import cae_relay_processor as relay_module
from backend.services.fiscal import wsfe_adapter as wsfe_module
from backend.services.fiscal.cae_relay_processor import CAERelayProcessor
from backend.services.fiscal.fiscal_document_port import CAERequest, CAEResponse, ReconcileResponse
from backend.services.fiscal.wsfe_adapter import WSFEAdapter
from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter

REFERENCE = json.loads(
    (pathlib.Path(__file__).parent / "fixtures" / "factura_c_reference.json")
    .read_text(encoding="utf-8")
)
TWO_RATES = {
    "alicuotas": [
        {"id": 5, "rate": "21", "base": "826.44", "amount": "173.55"},
        {"id": 4, "rate": "10.5", "base": "301.66", "amount": "31.67"},
    ],
    "lineas": [],
}
ONE_RATE = {"alicuotas": [{"id": 5, "rate": "21", "base": "82.64", "amount": "17.36"}], "lineas": []}


def _doc(**overrides) -> dict:
    doc = {
        "id": "dddddddd-dddd-dddd-dddd-dddddddddddd",
        "account_id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
        "comprobante_type": "factura_b",
        "punto_de_venta": 1,
        "number": 1,
        "total": Decimal("1333.32"),
        "status": "pending_cae",
        "attempts": 0,
        "cuit": "20333333336",
        "ambiente": "homologacion",
        "receptor_doc_tipo": 99,
        "receptor_doc_nro": "0",
        "receptor_iva_condition": None,
        "neto": Decimal("1128.10"),
        "iva_amount": Decimal("205.22"),
        "iva_alicuota_id": None,
        # asyncpg sin codec devuelve jsonb como texto
        "iva_breakdown": json.dumps(TWO_RATES),
    }
    doc.update(overrides)
    return doc


def _repo() -> MagicMock:
    repo = MagicMock()
    for name in ("update_authorized", "update_rejected", "update_retry", "mark_submit_started",
                 "clear_submit_mark", "freeze_unconfirmed"):
        setattr(repo, name, AsyncMock(return_value=True))
    return repo


def _arca_response(observaciones=None, resultado="A"):
    det = MagicMock()
    det.Resultado = resultado
    det.CAE = "86250464989491"
    det.CAEFchVto = "20271231"
    det.CbteDesde = 1
    det.CbteFch = "20261230"
    det.Observaciones = observaciones
    response = MagicMock()
    response.FeDetResp.FECAEDetResponse = [det]
    return response


def _consulta(observaciones=None):
    det = MagicMock()
    det.Resultado = "A"
    det.CodAutorizacion = "86250464989491"
    det.FchVto = "20271231"
    det.CbteDesde = 7
    det.CbteFch = "20261230"
    det.Observaciones = observaciones
    response = MagicMock()
    response.Errors = None
    response.ResultGet = det
    return response


def _obs(*pairs):
    node = MagicMock()
    node.Obs = [MagicMock(Code=code, Msg=msg) for code, msg in pairs]
    return node


class _Arca:
    """Cliente SOAP falso: captura el pedido de FECAESolicitar."""

    def __init__(self, response=None, consulta=None, ultimo=0, submit_error=None):
        self.requests: list[dict] = []
        self.client = MagicMock()
        self.client.service.FECompUltimoAutorizado.return_value = MagicMock(
            CbteNro=ultimo, Errors=None,
        )
        self.client.service.FECompConsultar.return_value = consulta

        def solicitar(**body):
            self.requests.append(body)
            if submit_error is not None:
                raise submit_error
            return response or _arca_response()

        self.client.service.FECAESolicitar.side_effect = solicitar

    async def relay(self, doc: dict, repo=None) -> MagicMock:
        repo = repo or _repo()
        adapter = WSFEAdapter(platform_provider=MagicMock())
        with patch.object(adapter, "_get_wsaa_token", new=AsyncMock(return_value=("t", "s"))), \
                patch.object(wsfe_module, "_build_zeep_client", return_value=self.client):
            await CAERelayProcessor(adapter=adapter, repo=repo).process_document(doc)
        return repo

    @property
    def det(self) -> dict:
        return self.requests[0]["FeCAEReq"]["FeDetReq"]["FECAEDetRequest"][0]


# ── 4.5 — La Factura C no cambia ─────────────────────────────────────────────

class TestFacturaCUnchanged:
    @pytest.mark.parametrize("case", REFERENCE["casos"], ids=lambda c: c["caso"])
    async def test_factura_c_request_is_identical_to_the_reference(self, case):
        fila = case["fila"]
        doc = _doc(
            comprobante_type=fila["comprobante_type"], punto_de_venta=fila["punto_de_venta"],
            number=fila["number"], total=Decimal(fila["total"]), cuit=REFERENCE["cuit_emisor"],
            receptor_doc_tipo=fila.get("receptor_doc_tipo"),
            receptor_doc_nro=fila.get("receptor_doc_nro"),
            receptor_iva_condition=fila.get("receptor_iva_condition"),
            neto=None, iva_amount=None, iva_alicuota_id=None, iva_breakdown=None,
        )
        arca = _Arca()
        fecha = datetime.date.fromisoformat(REFERENCE["fecha_comprobante"])

        with patch.object(relay_module, "today_in_argentina", return_value=fecha):
            await arca.relay(doc)

        # json.dumps: también fija los tipos (float y no Decimal, int y no float).
        assert json.dumps(arca.requests[0]["FeCAEReq"], sort_keys=True) == json.dumps(
            case["fe_cae_req"], sort_keys=True
        )


# ── 4.3 / 4.4 — Desglose por alícuota ────────────────────────────────────────

class TestIvaBreakdownReachesArca:
    async def test_two_rates_send_two_alic_iva_entries(self):
        arca = _Arca()

        await arca.relay(_doc())

        assert arca.det["Iva"] == {"AlicIva": [
            {"Id": 5, "BaseImp": 826.44, "Importe": 173.55},
            {"Id": 4, "BaseImp": 301.66, "Importe": 31.67},
        ]}
        assert (arca.det["ImpNeto"], arca.det["ImpIVA"], arca.det["ImpTotal"]) == (
            1128.10, 205.22, 1333.32)

    async def test_factura_a_single_rate_sends_cuit_and_one_entry(self):
        arca = _Arca()
        doc = _doc(
            comprobante_type="factura_a", total=Decimal("100.00"), neto=Decimal("82.64"),
            iva_amount=Decimal("17.36"), iva_alicuota_id=5, iva_breakdown=ONE_RATE,
            receptor_doc_tipo=80, receptor_doc_nro="30712345671",
            receptor_iva_condition="monotributista",
        )

        await arca.relay(doc)

        assert arca.requests[0]["FeCAEReq"]["FeCabReq"]["CbteTipo"] == 1
        assert arca.det["DocTipo"] == 80
        assert arca.det["DocNro"] == 30712345671
        assert arca.det["CondicionIVAReceptorId"] == 6
        assert arca.det["Iva"] == {"AlicIva": [{"Id": 5, "BaseImp": 82.64, "Importe": 17.36}]}

    @pytest.mark.parametrize("doc_tipo, doc_nro", [(99, "0"), (None, None)])
    async def test_unidentified_receptor_is_sent_as_99_zero(self, doc_tipo, doc_nro):
        arca = _Arca()

        await arca.relay(_doc(receptor_doc_tipo=doc_tipo, receptor_doc_nro=doc_nro))

        assert (arca.det["DocTipo"], arca.det["DocNro"]) == (99, 0)

    async def test_single_rate_without_breakdown_uses_the_header_columns(self):
        arca = _Arca()
        doc = _doc(total=Decimal("100.00"), neto=Decimal("82.64"), iva_amount=Decimal("17.36"),
                   iva_alicuota_id=4, iva_breakdown=None)

        await arca.relay(doc)

        assert arca.det["Iva"] == {"AlicIva": [{"Id": 4, "BaseImp": 82.64, "Importe": 17.36}]}

    @pytest.mark.parametrize(
        "overrides",
        [
            pytest.param({"total": Decimal("1333.33")}, id="neto_mas_iva_no_da_el_total"),
            pytest.param({"neto": Decimal("1128.11"), "total": Decimal("1333.33")},
                         id="bases_no_suman_el_neto"),
            pytest.param({"iva_amount": Decimal("205.23"), "total": Decimal("1333.33")},
                         id="importes_no_suman_el_iva"),
            pytest.param({"iva_breakdown": {"alicuotas": [TWO_RATES["alicuotas"][0]] * 2},
                          "neto": Decimal("1652.88"), "iva_amount": Decimal("347.10"),
                          "total": Decimal("1999.98")}, id="alicuota_repetida"),
            pytest.param({"iva_breakdown": "no es json"}, id="desglose_ilegible"),
            pytest.param({"iva_breakdown": {"alicuotas": []}}, id="desglose_vacio"),
            pytest.param({"iva_breakdown": None, "iva_alicuota_id": None},
                         id="sin_desglose_ni_alicuota"),
            pytest.param({"iva_breakdown": None, "neto": None, "iva_alicuota_id": 5},
                         id="sin_desglose_ni_neto"),
            pytest.param({"comprobante_type": "factura_m"}, id="tipo_desconocido"),
        ],
    )
    async def test_inconsistent_document_is_never_sent(self, overrides):
        arca = _Arca()

        repo = await arca.relay(_doc(**overrides))

        assert arca.requests == []
        repo.mark_submit_started.assert_not_awaited()
        repo.update_authorized.assert_not_awaited()
        repo.update_retry.assert_awaited_once()

    async def test_unknown_type_reconciliation_stays_unknown_without_querying(self):
        arca = _Arca()

        repo = await arca.relay(_doc(
            comprobante_type="factura_m", cae_submit_started_at=datetime.datetime.now(),
            arca_requested_number=7,
        ))

        arca.client.service.FECompConsultar.assert_not_called()
        repo.clear_submit_mark.assert_not_awaited()
        repo.update_retry.assert_awaited_once()


# ── 4.6 — Marca previa, reconciliación y congelamiento con A y B ─────────────

@pytest.mark.parametrize("comprobante_type", ["factura_a", "factura_b"])
class TestSubmitSafetyForAAndB:
    async def test_unanswered_submit_is_marked_first_and_frozen(self, comprobante_type):
        arca = _Arca(submit_error=requests.exceptions.ReadTimeout("sin respuesta"))

        repo = await arca.relay(_doc(comprobante_type=comprobante_type))

        repo.mark_submit_started.assert_awaited_once()
        repo.freeze_unconfirmed.assert_awaited_once()
        repo.update_retry.assert_not_awaited()

    async def test_marked_document_found_in_arca_is_authorized_without_resending(
        self, comprobante_type,
    ):
        arca = _Arca(consulta=_consulta())

        repo = await arca.relay(_doc(
            comprobante_type=comprobante_type, cae_submit_started_at=datetime.datetime.now(),
            arca_requested_number=7,
        ))

        assert arca.requests == []
        assert repo.update_authorized.await_args.kwargs["number"] == 7

    async def test_marked_document_missing_in_arca_only_clears_the_mark(self, comprobante_type):
        not_found = MagicMock()
        not_found.Errors.Err = [MagicMock(Code=602)]
        arca = _Arca(consulta=not_found, ultimo=6)

        repo = await arca.relay(_doc(
            comprobante_type=comprobante_type, cae_submit_started_at=datetime.datetime.now(),
            arca_requested_number=7,
        ))

        assert arca.requests == []
        repo.clear_submit_mark.assert_awaited_once()
        repo.update_authorized.assert_not_awaited()


# ── 4.7 — Observaciones de un aprobado (D16) ─────────────────────────────────

OBSERVATION_CASES = [
    pytest.param([(10234, "Habilitación pendiente")], id="10234"),
    pytest.param([(10217, "Receptor monotributista")], id="10217"),
    pytest.param([(10063, "Receptor inactivo")], id="10063"),
    pytest.param([(10188, "Correspondía MiPyME")], id="10188"),
    pytest.param([(10217, "uno"), (10188, "dos")], id="varias"),
    pytest.param([(99999, "Código que la app no conoce")], id="desconocido"),
]


def _as_list(pairs):
    return [{"code": code, "message": msg} for code, msg in pairs]


class TestApprovedObservations:
    @pytest.mark.parametrize("pairs", OBSERVATION_CASES)
    async def test_observations_from_cae_solicitar_reach_update_authorized(self, pairs):
        arca = _Arca(response=_arca_response(_obs(*pairs)))

        repo = await arca.relay(_doc())

        kwargs = repo.update_authorized.await_args.kwargs
        assert kwargs["cae"] == "86250464989491"
        assert kwargs["observaciones"] == _as_list(pairs)

    @pytest.mark.parametrize("pairs", OBSERVATION_CASES)
    async def test_observations_from_comp_consultar_reach_update_authorized(self, pairs):
        arca = _Arca(consulta=_consulta(_obs(*pairs)))

        repo = await arca.relay(_doc(
            cae_submit_started_at=datetime.datetime.now(), arca_requested_number=7,
        ))

        assert repo.update_authorized.await_args.kwargs["observaciones"] == _as_list(pairs)

    async def test_approval_without_observations_does_not_send_the_argument(self):
        arca = _Arca()

        repo = await arca.relay(_doc())

        assert "observaciones" not in repo.update_authorized.await_args.kwargs

    @pytest.mark.parametrize(
        "illegible",
        [
            pytest.param(object(), id="sin_Obs"),
            pytest.param(MagicMock(Obs=42), id="Obs_no_iterable"),
            pytest.param(MagicMock(Obs=[object()]), id="elemento_sin_Code"),
        ],
    )
    async def test_illegible_observations_keep_the_cae_and_are_logged(self, illegible, caplog):
        arca = _Arca(response=_arca_response(illegible))

        with caplog.at_level(logging.WARNING):
            repo = await arca.relay(_doc())

        assert repo.update_authorized.await_args.kwargs["cae"] == "86250464989491"
        repo.freeze_unconfirmed.assert_not_awaited()
        assert "bservaci" in caplog.text

    async def test_one_bad_element_does_not_lose_the_others(self):
        node = MagicMock(Obs=[object(), MagicMock(Code=10234, Msg="pendiente\x00")])
        arca = _Arca(response=_arca_response(node))

        repo = await arca.relay(_doc())

        assert repo.update_authorized.await_args.kwargs["observaciones"] == [
            {"code": 10234, "message": "pendiente"}]

    async def test_persist_failure_keeps_the_observation_codes_in_the_frozen_detail(self):
        repo = _repo()
        repo.update_authorized = AsyncMock(side_effect=RuntimeError("base caída"))
        arca = _Arca(response=_arca_response(_obs((10234, "pendiente"))))

        await arca.relay(_doc(), repo=repo)

        assert "10234" in repo.freeze_unconfirmed.await_args.kwargs["detail"]

    async def test_repository_passes_observations_as_sixth_argument(self):
        conn = AsyncMock()
        conn.fetchval = AsyncMock(return_value=True)
        observaciones = [{"code": 10234, "message": "pendiente"}]

        await FiscalDocumentRepository(conn).update_authorized(
            doc_id="d", cae="c", cae_due_date=datetime.date(2027, 1, 1), number=1,
            fecha_comprobante=datetime.date(2026, 12, 30), observaciones=observaciones,
        )

        query, *args = conn.fetchval.await_args.args
        assert "$6::jsonb" in query
        assert json.loads(args[5]) == observaciones


# ── 4.8 — El stub sigue negándose en producción con A y B ────────────────────

class TestStubStillRefusesProduction:
    @pytest.mark.parametrize("comprobante_type", ["factura_a", "factura_b"])
    async def test_stub_gives_no_cae_to_a_production_document(self, comprobante_type):
        request = CAERequest(
            account_id="a", fiscal_document_id="d", comprobante_type=comprobante_type,
            punto_de_venta=1, number=1, total=Decimal("100.00"), cuit_emisor="20333333336",
            ambiente="produccion",
        )

        response = await WSFEStubAdapter().request_cae(request)

        assert response.cae is None
        assert response.error_code == "STUB_FORBIDDEN_IN_PRODUCTION"


# ── 4.13 (D18) — Producción cerrada también en el envío ──────────────────────

RI_CODE = "RI_PRODUCTION_NOT_ENABLED"
ADAPTERS = [pytest.param(WSFEAdapter, id="real"), pytest.param(WSFEStubAdapter, id="stub")]


def _spy_adapter(kind):
    """Adapter espiado: pasa el isinstance del guard G2 cuando es el real."""
    adapter = MagicMock(spec=kind)
    adapter.request_cae = AsyncMock(return_value=CAEResponse(
        cae="86250464989491", cae_due_date=datetime.date(2027, 1, 1), is_approved=True, number=1,
    ))
    adapter.reconcile_submitted = AsyncMock(return_value=ReconcileResponse(outcome="unknown"))
    return adapter


async def _process(kind, **overrides):
    adapter, repo = _spy_adapter(kind), _repo()
    await CAERelayProcessor(adapter=adapter, repo=repo).process_document(_doc(**overrides))
    return adapter, repo


MARKED = {"cae_submit_started_at": datetime.datetime(2026, 12, 30), "arca_requested_number": 7}


@pytest.mark.parametrize("kind", ADAPTERS)
@pytest.mark.parametrize("comprobante_type", ["factura_a", "factura_b"])
class TestRiProductionClosedAtSubmit:
    async def test_unmarked_document_is_retried_without_touching_the_adapter(
        self, comprobante_type, kind, caplog,
    ):
        with caplog.at_level(logging.CRITICAL):
            adapter, repo = await _process(
                kind, comprobante_type=comprobante_type, ambiente="produccion")

        adapter.request_cae.assert_not_awaited()
        adapter.reconcile_submitted.assert_not_awaited()
        assert RI_CODE in repo.update_retry.await_args.kwargs["last_error"]
        repo.update_authorized.assert_not_awaited()
        repo.mark_submit_started.assert_not_awaited()
        (record,) = [r for r in caplog.records if r.levelno == logging.CRITICAL]
        assert comprobante_type in record.getMessage()
        assert "20333333336" not in record.getMessage()

    async def test_unmarked_document_is_rejected_at_the_attempts_limit(
        self, comprobante_type, kind,
    ):
        adapter, repo = await _process(
            kind, comprobante_type=comprobante_type, ambiente="produccion", attempts=9)

        adapter.request_cae.assert_not_awaited()
        assert RI_CODE in repo.update_rejected.await_args.kwargs["last_error"]

    async def test_marked_document_is_retried_without_reconciling(self, comprobante_type, kind):
        adapter, repo = await _process(
            kind, comprobante_type=comprobante_type, ambiente="produccion", **MARKED)

        adapter.request_cae.assert_not_awaited()
        adapter.reconcile_submitted.assert_not_awaited()
        assert RI_CODE in repo.update_retry.await_args.kwargs["last_error"]
        repo.clear_submit_mark.assert_not_awaited()

    async def test_marked_document_is_frozen_and_never_rejected_at_the_limit(
        self, comprobante_type, kind,
    ):
        adapter, repo = await _process(
            kind, comprobante_type=comprobante_type, ambiente="produccion", attempts=9, **MARKED)

        adapter.reconcile_submitted.assert_not_awaited()
        assert repo.freeze_unconfirmed.await_args.kwargs["arca_requested_number"] == 7
        assert RI_CODE in repo.freeze_unconfirmed.await_args.kwargs["detail"]
        repo.update_rejected.assert_not_awaited()


class TestDocumentsStillReachTheAdapter:
    @pytest.mark.parametrize(
        ("comprobante_type", "ambiente"),
        [("factura_c", "produccion"), ("factura_a", "homologacion"),
         ("factura_b", "homologacion")],
    )
    async def test_submit_and_reconcile_are_still_called(self, comprobante_type, ambiente):
        submitted, _ = await _process(
            WSFEAdapter, comprobante_type=comprobante_type, ambiente=ambiente)
        reconciled, _ = await _process(
            WSFEAdapter, comprobante_type=comprobante_type, ambiente=ambiente, **MARKED)

        submitted.request_cae.assert_awaited_once()
        reconciled.reconcile_submitted.assert_awaited_once()
