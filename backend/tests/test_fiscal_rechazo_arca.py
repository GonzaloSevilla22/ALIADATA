"""
rechazo-arca-libera-numero, Entrega B2 (grupo 4) — qué es un rechazo definitivo
(D1/D2), la verificación de que el número no existe (D3), su presupuesto de
tiempo y el stub.

Adapter WSFE real con ARCA falso al nivel de `_build_zeep_client` (respuestas
`SimpleNamespace`: ningún campo aparece solo). Datos sintéticos.
"""
from __future__ import annotations

from types import SimpleNamespace
from unittest.mock import patch

import pytest

from backend.services.fiscal import wsfe_adapter as wsfe_module
from backend.services.fiscal.arca_rejection import (
    RETRYABLE_REJECTION_CODES,
    is_definitive_rejection,
    is_explicit_rejection,
)
from backend.services.fiscal.fiscal_document_port import CAERequest, CAEResponse
from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter
from backend.tests.test_wsfe_ticket_policy import (
    Scenario,
    _found,
    _rejection,
    _secret,
    _ticket,
    _ultimo,
)


def _codes(*codes: int) -> list[dict]:
    return [{"code": c, "message": f"mensaje {c}"} for c in codes]


# ── 4.2 — D1/D2: qué rechazos son definitivos ────────────────────────────────

def test_the_only_retryable_code_is_10016():
    assert RETRYABLE_REJECTION_CODES == frozenset({10016})


@pytest.mark.parametrize("resultado", ["R"])
def test_only_an_exact_r_is_an_explicit_rejection(resultado):
    assert is_explicit_rejection(resultado) is True


@pytest.mark.parametrize("resultado", ["", None, "A", "P", "r", " R", "R ", "RECHAZADO"])
def test_anything_else_is_not_an_explicit_rejection(resultado):
    assert is_explicit_rejection(resultado) is False


@pytest.mark.parametrize("codes", [(10015,), (10247,), (10015, 10247), (99999,)])
def test_a_rejection_with_codes_is_definitive(codes):
    assert is_definitive_rejection(True, _codes(*codes)) is True


@pytest.mark.parametrize("codes", [(10016,), (10015, 10016), (10016, 10015)])
def test_a_10016_in_any_position_is_not_definitive(codes):
    assert is_definitive_rejection(True, _codes(*codes)) is False


@pytest.mark.parametrize("rejections", [None, []])
def test_without_any_readable_code_it_is_not_definitive(rejections):
    assert is_definitive_rejection(True, rejections) is False


def test_without_an_explicit_rejection_no_code_is_definitive():
    assert is_definitive_rejection(False, _codes(10015)) is False


# ── 4.3 — CAEResponse informa el rechazo ─────────────────────────────────────

def _rejected_answer(*codes: int, resultado: str = "R", errors: tuple[int, ...] = ()) -> SimpleNamespace:
    det = SimpleNamespace(
        Resultado=resultado,
        Observaciones=SimpleNamespace(
            Obs=[SimpleNamespace(Code=c, Msg=f"mensaje {c}") for c in codes]) if codes else None,
    )
    return SimpleNamespace(
        Errors=SimpleNamespace(
            Err=[SimpleNamespace(Code=c, Msg=f"error {c}") for c in errors]) if errors else None,
        FeDetResp=SimpleNamespace(FECAEDetResponse=[det]),
    )


def _absent() -> dict:
    """La verificación que demuestra que el número no existe: 602 + último menor."""
    return {"consultar": [_rejection(602)], "ultimo": [_ultimo(1), _ultimo(1)]}


def test_a_cae_response_defaults_to_the_current_behaviour():
    response = CAEResponse(cae=None, cae_due_date=None, is_approved=False)

    assert (response.rejected_by_arca, response.rejections, response.absence_check) == (
        False, None, None)


async def test_the_rejection_carries_every_code_of_observations_and_errors():
    s = Scenario(solicitar=[_rejected_answer(10015, 10247, errors=(500,))], login=[None], **_absent())

    response = await s.emit()

    assert response.rejected_by_arca is True
    assert response.rejections == [
        {"code": 10015, "message": "mensaje 10015"},
        {"code": 10247, "message": "mensaje 10247"},
        {"code": 500, "message": "error 500"},
    ]
    # Lo de siempre: el primer código y su mensaje.
    assert (response.error_code, response.error_detail) == ("10015", "mensaje 10015")
    assert response.submitted is False


@pytest.mark.parametrize("resultado", ["", "P", None])
async def test_any_other_result_is_not_flagged_as_rejected(resultado):
    s = Scenario(login=[None], ultimo=[_ultimo(1)], solicitar=[_rejected_answer(10015, resultado=resultado)])

    response = await s.emit()

    assert (response.is_approved, response.rejected_by_arca, response.absence_check) == (
        False, False, None)
    assert s.arca.count("FECompConsultar") == 0


# ── 4.5 — D3: la ausencia se verifica en el mismo envío ──────────────────────

async def test_a_definitive_rejection_is_verified_with_the_same_ticket_and_one_login():
    s = Scenario(login=[None], solicitar=[_rejected_answer(10015)], **_absent())

    response = await s.emit()

    assert (response.absence_check.outcome, response.absence_check.ultimo_autorizado) == ("not_found", 1)
    assert s.events == [
        "cache_get", "loginCms", "cache_set", "FECompUltimoAutorizado", "mark",
        "FECAESolicitar", "FECompConsultar", "FECompUltimoAutorizado",
    ]
    assert s.arca.count("loginCms") == 1
    assert len([u for u in s.arca.builds if "wsfev1" in u]) == 1
    consulted = s.arca.tokens["FECompConsultar"] + s.arca.tokens["FECompUltimoAutorizado"][1:]
    assert consulted == [_secret("TOKEN-NUEVO")] * 2
    assert s.marks == [2]


async def test_the_verification_asks_for_the_number_that_was_sent():
    asked: list[dict] = []

    def consultar(kwargs):
        asked.append(kwargs["FeCompConsReq"])
        return _rejection(602)

    s = Scenario(
        login=[None], solicitar=[_rejected_answer(10015)],
        ultimo=[_ultimo(41), _ultimo(41)], consultar=[consultar])

    await s.emit()

    assert asked == [{"CbteTipo": 11, "CbteNro": 42, "PtoVta": 3}]


@pytest.mark.parametrize("codes", [(10016,), (10015, 10016), ()])
async def test_a_retryable_rejection_is_not_verified(codes):
    s = Scenario(login=[None], ultimo=[_ultimo(1)], solicitar=[_rejected_answer(*codes)])

    response = await s.emit()

    assert (response.rejected_by_arca, response.absence_check) == (True, None)
    assert s.arca.count("FECompConsultar") == 0


async def test_a_10016_in_errors_is_not_verified():
    s = Scenario(
        login=[None], ultimo=[_ultimo(1)], solicitar=[_rejected_answer(10015, errors=(10016,))])

    response = await s.emit()

    assert response.absence_check is None and s.arca.count("FECompConsultar") == 0


@pytest.mark.parametrize("code", [600, 601])
async def test_a_rejected_ticket_during_the_verification_never_logs_in_again(code):
    s = Scenario(
        _ticket("VIEJO", 600), login=[None], ultimo=[_ultimo(1)],
        solicitar=[_rejected_answer(10015)], consultar=[_rejection(code)])

    response = await s.emit()

    assert response.absence_check.outcome == "unknown"
    assert s.arca.count("loginCms") == 0


@pytest.mark.parametrize(
    ("queues", "outcome"),
    [
        (dict(consultar=[OSError("red")], ultimo=[_ultimo(1)]), "unknown"),
        (dict(consultar=[_rejection(602)], ultimo=[_ultimo(1), OSError("red")]), "unknown"),
        (dict(consultar=[_found()], ultimo=[_ultimo(1)]), "authorized"),
        (dict(consultar=[None], ultimo=[_ultimo(1)]), "unknown"),
    ],
    ids=["consulta_caida", "ultimo_caido", "hay_comprobante", "respuesta_vacia"],
)
async def test_the_verification_informs_what_it_saw_and_never_raises(queues, outcome):
    s = Scenario(login=[None], solicitar=[_rejected_answer(10015)], **queues)

    response = await s.emit()

    assert response.rejected_by_arca is True
    assert response.absence_check.outcome == outcome
    assert response.submitted is False and response.error_code == "10015"


async def test_an_exception_inside_the_verification_is_swallowed():
    s = Scenario(login=[None], ultimo=[_ultimo(1)], solicitar=[_rejected_answer(10015)])

    with patch.object(s.adapter, "_consultar_en", side_effect=RuntimeError("boom")):
        response = await s.emit()

    assert (response.rejected_by_arca, response.absence_check) == (True, None)
    assert response.error_code == "10015"


@pytest.mark.parametrize(("elapsed", "verified"), [(0, True), (180, True), (180.5, False), (224, False)])
async def test_the_verification_only_starts_within_180_seconds(elapsed, verified):
    clock = SimpleNamespace(now=1000.0)

    def solicitar(_):
        clock.now += elapsed
        return _rejected_answer(10015)

    queues = _absent() if verified else {"ultimo": [_ultimo(1)]}
    s = Scenario(login=[None], solicitar=[solicitar], **queues)

    with patch.object(wsfe_module.time, "monotonic", lambda: clock.now):
        response = await s.emit()

    assert (response.absence_check is not None) is verified
    assert s.arca.count("FECompConsultar") == (1 if verified else 0)


# ── 4.6 — presupuesto de tiempo ──────────────────────────────────────────────

_REJECTED_BRANCHES = {
    "sin_ticket": (None, dict(login=[None], ultimo=[_ultimo(1), _ultimo(1)])),
    "reuso": (600, dict(ultimo=[_ultimo(1), _ultimo(1)])),
    "rechazado_y_renovado": (
        600, dict(login=[None], ultimo=[_rejection(600), _ultimo(1), _ultimo(1)])),
}


@pytest.mark.parametrize("branch", list(_REJECTED_BRANCHES))
async def test_a_rejected_send_adds_exactly_two_queries(branch):
    minutes, queues = _REJECTED_BRANCHES[branch]
    s = Scenario(
        None if minutes is None else _ticket("VIEJO", minutes),
        solicitar=[_rejected_answer(10015)], consultar=[_rejection(602)],
        **{name: list(values) for name, values in queues.items()},
    )

    response = await s.emit()

    assert response.absence_check.outcome == "not_found"
    operations = sum(s.arca.count(op) for op in
                     ("loginCms", "FECompUltimoAutorizado", "FECompConsultar", "FECAESolicitar"))
    assert len(s.arca.builds) <= 2 and operations <= 4 + 2, (s.events,)
    assert s.arca.count("cache_get") + s.arca.count("cache_set") <= 2
    assert s.arca.count("loginCms") <= 1


def test_the_worst_case_with_the_verification_stays_under_the_lease():
    """El envío puede consumir hasta 224 s (D10); la verificación sólo empieza
    si van 180 s o menos, y suma a lo sumo dos operaciones."""
    worst = (wsfe_module._ABSENCE_CHECK_DEADLINE_SECONDS
             + 2 * wsfe_module._SOAP_OPERATION_TIMEOUT_SECONDS)

    assert wsfe_module._ABSENCE_CHECK_DEADLINE_SECONDS == 180
    assert worst == 270
    assert worst < 5 * 60


# ── 4.7 — el stub ────────────────────────────────────────────────────────────

def _stub_request(ambiente: str = "homologacion", hook=None) -> CAERequest:
    return CAERequest(
        account_id="acc", fiscal_document_id="doc-1", comprobante_type="factura_c",
        punto_de_venta=3, number=7, total=100.0, cuit_emisor="20111111112",
        ambiente=ambiente, on_submit_start=hook,
    )


async def test_the_stub_can_reject_with_a_proven_absence():
    marks: list[int] = []

    async def hook(numero):
        marks.append(numero)

    stub = WSFEStubAdapter(rejection_codes=(10015,))
    response = await stub.request_cae(_stub_request(hook=hook))

    assert marks == [7]
    assert (response.is_approved, response.rejected_by_arca, response.error_code) == (False, True, "10015")
    assert [r["code"] for r in response.rejections] == [10015]
    assert (response.absence_check.outcome, response.absence_check.ultimo_autorizado) == ("not_found", 6)
    # "ARCA" no lo tiene: la reconciliación dice lo mismo.
    assert (await stub.reconcile_submitted(_stub_request(), 7)).outcome == "not_found"


async def test_the_stub_does_not_verify_a_10016():
    response = await WSFEStubAdapter(rejection_codes=(10016,)).request_cae(_stub_request())

    assert (response.rejected_by_arca, response.absence_check) == (True, None)


async def test_the_stub_still_refuses_production_even_when_told_to_reject():
    response = await WSFEStubAdapter(rejection_codes=(10015,)).request_cae(_stub_request("produccion"))

    assert response.error_code == "STUB_FORBIDDEN_IN_PRODUCTION"
    assert (response.rejected_by_arca, response.absence_check) == (False, None)
