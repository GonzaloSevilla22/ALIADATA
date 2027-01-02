"""
rechazo-arca-libera-numero, Entrega B2 (grupo 5) — el relay cierra un rechazo
definitivo con la ausencia demostrada (D3/D4) y no deja ningún comprobante
pendiente sin dueño (D5). Ante cualquier duda, no cierra.

Adapter WSFE real con SOAP simulado (respuestas `SimpleNamespace`: ningún campo
aparece solo) y un repositorio en memoria con las reglas de la base. Datos
sintéticos.
"""
from __future__ import annotations

import datetime
import json
import logging
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock, patch

import asyncpg
import pytest
import requests
import zeep.exceptions

from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.services.fiscal import wsfe_adapter as wsfe_module
from backend.services.fiscal.cae_relay_processor import CAERelayProcessor
from backend.services.fiscal.fiscal_document_port import (
    CAEResponse,
    FiscalDocumentPort,
    ReconcileResponse,
)
from backend.services.fiscal.wsfe_adapter import WSFEAdapter
from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter
from backend.tests.test_fiscal_numero_retenido import (
    HOLDER_ID,
    MAX_ATTEMPTS,
    NEIGHBOUR_ID,
    MemoryRepo,
    _doc,
    _now,
)

ARCA_TEXT = "DocNro 20999999999 no registrado"
LAST_TRY = MAX_ATTEMPTS - 1


class Repo(MemoryRepo):
    """`MemoryRepo` con la limpieza de marca y el cierre, con sus reglas de base."""

    def __init__(self, *docs: dict) -> None:
        super().__init__(*docs)
        self.closed: list[dict] = []
        self.writes: list[str] = []
        self.close_error: BaseException | None = None
        self.close_returns: bool | None = None

    async def update_retry(self, doc_id, attempts, next_attempt_at, last_error) -> None:
        self.writes.append("retry")
        await super().update_retry(doc_id, attempts, next_attempt_at, last_error)

    async def freeze_unconfirmed(self, doc_id, arca_requested_number, detail) -> None:
        self.writes.append("freeze")
        await super().freeze_unconfirmed(doc_id, arca_requested_number, detail)

    async def clear_submit_mark(self, doc_id, detail) -> bool:
        self.writes.append("clear")
        doc = self.docs[doc_id]
        doc.update(arca_requested_number=None, cae_submit_started_at=None,
                   attempts=doc["attempts"] + 1, next_attempt_at=None)
        return True

    async def reject_absent(
        self, doc_id, requested_number, last_authorized, reason, rejections=None,
    ) -> bool:
        self.writes.append("close")
        if self.close_error is not None:
            raise self.close_error
        if self.close_returns is not None:
            return self.close_returns
        doc = self.docs[doc_id]
        assert doc["cae_submit_started_at"] is not None, "P0438: sin marca"
        assert doc["cae_submit_unconfirmed_at"] is None, "P0438: congelado"
        assert doc["arca_requested_number"] == requested_number, "P0438: otro número"
        assert last_authorized < requested_number, "P0438: sin ausencia"
        doc.update(status="rejected", arca_requested_number=None, cae_submit_started_at=None,
                   next_attempt_at=None, last_error=reason, arca_rechazos=rejections)
        self.closed.append({"doc_id": doc_id, "number": requested_number,
                            "last_authorized": last_authorized, "reason": reason})
        return True


def _rechazo(*codes: int, resultado: str = "R") -> SimpleNamespace:
    det = SimpleNamespace(
        Resultado=resultado,
        Observaciones=SimpleNamespace(
            Obs=[SimpleNamespace(Code=c, Msg=ARCA_TEXT) for c in codes]) if codes else None,
    )
    return SimpleNamespace(Errors=None, FeDetResp=SimpleNamespace(FECAEDetResponse=[det]))


def _no_existe() -> SimpleNamespace:
    return SimpleNamespace(
        Errors=SimpleNamespace(Err=[SimpleNamespace(Code=602, Msg="sin datos")]), ResultGet=None)


def _existe(numero: int) -> SimpleNamespace:
    det = SimpleNamespace(
        Resultado="A", CodAutorizacion="86250464989491", FchVto="20271231",
        CbteDesde=numero, CbteFch="20260101", Observaciones=None)
    return SimpleNamespace(Errors=None, ResultGet=det)


class Arca:
    """ARCA simulada. Rechaza las facturas de total 1500 (la «holder») con
    `reject_codes`; aprueba las demás. Las rechazadas no consumen número."""

    def __init__(self, *, reject_codes: tuple[int, ...] = (10015,), resultado: str = "R") -> None:
        self.reject_codes = reject_codes
        self.resultado = resultado
        self.last = 0
        self.sends: list[int] = []
        self.consults = 0
        self.ultimo_override: int | None = None
        self.consult_answer = None          # None = 602
        self.send_error: BaseException | None = None
        self.sent_in_tick = False
        self.immediate_check_down = False
        self.clock = 1000.0
        self.send_seconds = 0.0
        service = SimpleNamespace(
            FECompUltimoAutorizado=self._ultimo,
            FECAESolicitar=self._solicitar,
            FECompConsultar=self._consultar,
        )
        self.client = SimpleNamespace(service=service)

    def _ultimo(self, **_):
        number = self.last if self.ultimo_override is None else self.ultimo_override
        return SimpleNamespace(Errors=None, CbteNro=number)

    def _solicitar(self, **body):
        det = body["FeCAEReq"]["FeDetReq"]["FECAEDetRequest"][0]
        self.sends.append(det["CbteDesde"])
        self.sent_in_tick = True
        self.clock += self.send_seconds
        if self.send_error is not None:
            raise self.send_error
        if det["ImpTotal"] == 1500.0:
            return _rechazo(*self.reject_codes, resultado=self.resultado)
        self.last = det["CbteDesde"]
        answer = SimpleNamespace(
            Resultado="A", CAE="86250464989491", CAEFchVto="20271231",
            CbteDesde=det["CbteDesde"], CbteFch=det["CbteFch"], Observaciones=None)
        return SimpleNamespace(Errors=None, FeDetResp=SimpleNamespace(FECAEDetResponse=[answer]))

    def _consultar(self, **_):
        self.consults += 1
        if self.immediate_check_down and self.sent_in_tick:
            raise OSError("red")
        if isinstance(self.consult_answer, BaseException):
            raise self.consult_answer
        return _no_existe() if self.consult_answer is None else self.consult_answer


async def _tick(repo: Repo, doc_id: str, arca: Arca) -> None:
    arca.sent_in_tick = False
    adapter = WSFEAdapter(platform_provider=MagicMock())
    with patch.object(adapter, "_get_wsaa_token", new=AsyncMock(return_value=("t", "s"))), \
            patch.object(wsfe_module, "_build_zeep_client", return_value=arca.client), \
            patch.object(wsfe_module.time, "monotonic", lambda: arca.clock):
        await CAERelayProcessor(adapter=adapter, repo=repo).process_document(
            dict(repo.docs[doc_id]))


async def _until_unclaimable(repo: Repo, doc_id: str, arca: Arca) -> int:
    """Lo que hace el cron: reclama mientras el comprobante sea reclamable."""
    ticks = 0
    while ticks < 40:
        doc = repo.docs[doc_id]
        if (doc["status"] != "pending_cae" or doc["attempts"] >= MAX_ATTEMPTS
                or doc["cae_submit_unconfirmed_at"] is not None):
            break
        await _tick(repo, doc_id, arca)
        ticks += 1
    return ticks


def _rejected_doc(**overrides) -> dict:
    return _doc(HOLDER_ID, **overrides)


def _neighbour(**overrides) -> dict:
    return _doc(NEIGHBOUR_ID, total=900, **overrides)


def _state(repo: Repo, doc_id: str = HOLDER_ID) -> str:
    doc = repo.docs[doc_id]
    if doc["status"] != "pending_cae":
        return doc["status"]
    if doc["cae_submit_unconfirmed_at"] is not None:
        return "frozen"
    return "marked" if doc["cae_submit_started_at"] is not None else "pending"


# ── 5.1 — el primer rojo de B2 ───────────────────────────────────────────────

async def test_a_10015_closes_in_the_same_tick_and_frees_the_number():
    repo, arca = Repo(_rejected_doc(), _neighbour()), Arca()

    await _tick(repo, HOLDER_ID, arca)
    await _tick(repo, NEIGHBOUR_ID, arca)

    holder, neighbour = repo.docs[HOLDER_ID], repo.docs[NEIGHBOUR_ID]
    assert (holder["status"], holder["attempts"]) == ("rejected", 0)
    assert (holder["cae_submit_started_at"], holder["arca_requested_number"]) == (None, None)
    assert holder["arca_rechazos"] == [{"code": 10015, "message": ARCA_TEXT}]
    assert (neighbour["status"], neighbour["number"]) == ("authorized", 1)
    assert arca.sends == [1, 1]
    assert repo.writes == ["close"]


async def test_the_reason_keeps_the_code_and_the_numbers_reach_the_function():
    repo, arca = Repo(_rejected_doc()), Arca()
    arca.last = 41

    await _tick(repo, HOLDER_ID, arca)

    assert repo.closed == [{
        "doc_id": HOLDER_ID, "number": 42, "last_authorized": 41,
        "reason": f"[10015] {ARCA_TEXT}",
    }]


# ── 5.2 — las dos paridades medidas ──────────────────────────────────────────

@pytest.mark.parametrize("prior", [0, 1])
async def test_with_a_working_check_both_parities_close_on_the_first_send(prior):
    repo, arca = Repo(_rejected_doc(attempts=prior)), Arca()

    await _until_unclaimable(repo, HOLDER_ID, arca)

    assert _state(repo) == "rejected"
    assert len(arca.sends) == 1


@pytest.mark.parametrize(("prior", "final"), [(0, "rejected"), (1, "frozen")])
async def test_with_the_immediate_check_down_nothing_stays_ownerless(prior, final):
    """0 intentos previos: la última es una reconciliación y demuestra la
    ausencia. 1 previo: la última es un envío sin prueba, y se congela."""
    repo, arca = Repo(_rejected_doc(attempts=prior)), Arca()
    arca.immediate_check_down = True

    await _until_unclaimable(repo, HOLDER_ID, arca)

    assert _state(repo) == final
    assert len(arca.sends) == 5
    assert not (repo.docs[HOLDER_ID]["status"] == "pending_cae"
                and repo.docs[HOLDER_ID]["cae_submit_unconfirmed_at"] is None)


async def test_a_check_that_recovers_for_the_last_send_closes_instead_of_freezing():
    repo, arca = Repo(_rejected_doc(attempts=1)), Arca()
    arca.immediate_check_down = True
    for _ in range(MAX_ATTEMPTS):
        if repo.docs[HOLDER_ID]["attempts"] >= LAST_TRY:
            break
        await _tick(repo, HOLDER_ID, arca)
    assert (_state(repo), repo.docs[HOLDER_ID]["attempts"]) == ("pending", LAST_TRY)
    arca.immediate_check_down = False

    await _tick(repo, HOLDER_ID, arca)

    assert _state(repo) == "rejected"
    assert "freeze" not in repo.writes


# ── 5.3 — cada fila de D1 y D3, por debajo del tope y en el tope ─────────────

def _set(**attrs):
    def apply(arca: Arca) -> None:
        for name, value in attrs.items():
            setattr(arca, name, value)
    return apply


#: (códigos, resultado, ajuste de ARCA) que NO permiten cerrar.
_NOT_CLOSABLE = {
    "hay_comprobante": ((10015,), "R", _set(consult_answer=_existe(1))),
    "consulta_caida": ((10015,), "R", _set(consult_answer=OSError("red"))),
    "consulta_sin_sentido": ((10015,), "R", _set(
        consult_answer=SimpleNamespace(Errors=None, ResultGet=None))),
    "sin_tiempo": ((10015,), "R", _set(send_seconds=181.0)),
    "10016": ((10016,), "R", _set()),
    "10016_en_segundo_lugar": ((10015, 10016), "R", _set()),
    "sin_codigos": ((), "R", _set()),
    "resultado_vacio": ((10015,), "", _set()),
    "resultado_parcial": ((10015,), "P", _set()),
    "fault": ((10015,), "R", _set(send_error=zeep.exceptions.Fault("token vencido"))),
    "no_conecto": ((10015,), "R", _set(send_error=requests.exceptions.ConnectTimeout("x"))),
}


@pytest.mark.parametrize(("attempts", "state"), [(0, "marked"), (LAST_TRY, "frozen")])
@pytest.mark.parametrize("row", list(_NOT_CLOSABLE))
async def test_without_proof_nothing_is_closed(row, attempts, state):
    codes, resultado, setup = _NOT_CLOSABLE[row]
    repo, arca = Repo(_rejected_doc(attempts=attempts)), Arca(reject_codes=codes, resultado=resultado)
    setup(arca)

    await _tick(repo, HOLDER_ID, arca)

    assert _state(repo) == state
    assert repo.closed == [] and "close" not in repo.writes
    assert "cae" not in repo.docs[HOLDER_ID], "no se adopta nada en este tick"
    assert repo.docs[HOLDER_ID]["arca_requested_number"] == 1
    assert len(arca.sends) == 1


@pytest.mark.parametrize(("attempts", "state"), [(0, "marked"), (LAST_TRY, "frozen")])
async def test_an_arca_that_contradicts_itself_proves_nothing(attempts, state):
    """602 sobre el N, pero el último autorizado ya lo alcanzó."""
    repo, arca = Repo(_rejected_doc(attempts=attempts)), Arca()
    original = arca._solicitar

    def solicitar(**body):
        answer = original(**body)
        arca.ultimo_override = 1
        return answer

    arca.client.service.FECAESolicitar = solicitar

    await _tick(repo, HOLDER_ID, arca)

    assert _state(repo) == state
    assert "close" not in repo.writes, "ni siquiera se le pide el cierre a la base"


@pytest.mark.parametrize("attempts", [0, LAST_TRY])
async def test_an_unconfirmed_send_freezes_and_is_never_closed(attempts):
    repo, arca = Repo(_rejected_doc(attempts=attempts)), Arca()
    arca.send_error = requests.exceptions.ReadTimeout("sin respuesta")

    await _tick(repo, HOLDER_ID, arca)

    assert _state(repo) == "frozen" and repo.writes == ["freeze"]
    assert arca.consults == 0


@pytest.mark.parametrize("attempts", [0, LAST_TRY])
async def test_a_proven_absence_closes_below_and_at_the_cap(attempts):
    repo, arca = Repo(_rejected_doc(attempts=attempts)), Arca()

    await _tick(repo, HOLDER_ID, arca)

    assert _state(repo) == "rejected" and repo.writes == ["close"]


class _AbsentNotDefinitive(FiscalDocumentPort):
    """Informa la ausencia sin un rechazo definitivo: la decisión es del processor."""

    async def request_cae(self, invoice_data):
        await invoice_data.on_submit_start(1)
        return CAEResponse(
            cae=None, cae_due_date=None, is_approved=False, error_code="10016",
            error_detail="x", rejected_by_arca=True,
            rejections=[{"code": 10016, "message": "x"}],
            absence_check=ReconcileResponse(outcome="not_found", ultimo_autorizado=0),
        )


@pytest.mark.parametrize(("attempts", "state"), [(0, "marked"), (LAST_TRY, "rejected")])
async def test_absence_without_a_definitive_rejection_only_closes_at_the_cap(attempts, state):
    repo = Repo(_rejected_doc(attempts=attempts))

    await CAERelayProcessor(adapter=_AbsentNotDefinitive(), repo=repo).process_document(
        dict(repo.docs[HOLDER_ID]))

    assert _state(repo) == state


async def test_a_production_document_never_reaches_the_stub_nor_closes():
    repo = Repo(_rejected_doc(ambiente="produccion", attempts=LAST_TRY))
    stub = WSFEStubAdapter(rejection_codes=(10015,))

    with patch.object(stub, "request_cae", new=AsyncMock()) as request_cae:
        await CAERelayProcessor(adapter=stub, repo=repo).process_document(
            dict(repo.docs[HOLDER_ID]))

    request_cae.assert_not_awaited()
    assert "close" not in repo.writes


async def test_the_stub_rejection_closes_in_homologation():
    repo = Repo(_rejected_doc())

    await CAERelayProcessor(
        adapter=WSFEStubAdapter(rejection_codes=(10015,)), repo=repo,
    ).process_document(dict(repo.docs[HOLDER_ID]))

    assert _state(repo) == "rejected"


# ── 5.3 / D5 — la reconciliación en el tope ──────────────────────────────────

def _marked(attempts: int, **overrides) -> dict:
    return _rejected_doc(
        attempts=attempts, arca_requested_number=1, cae_submit_started_at=_now(), **overrides)


async def test_reconciliation_at_the_cap_closes_instead_of_clearing():
    repo, arca = Repo(_marked(LAST_TRY)), Arca()

    await _tick(repo, HOLDER_ID, arca)

    assert _state(repo) == "rejected" and repo.writes == ["close"]
    assert repo.docs[HOLDER_ID]["arca_rechazos"] is None
    assert (repo.closed[0]["number"], repo.closed[0]["last_authorized"]) == (1, 0)
    assert arca.sends == []


async def test_reconciliation_below_the_cap_still_clears_the_mark():
    repo, arca = Repo(_marked(LAST_TRY - 1)), Arca()

    await _tick(repo, HOLDER_ID, arca)

    assert repo.writes == ["clear"]
    assert (_state(repo), repo.docs[HOLDER_ID]["attempts"]) == ("pending", LAST_TRY)


@pytest.mark.parametrize(
    "setup", [_set(consult_answer=OSError("red")), _set(consult_answer=_existe(1), ultimo_override=1),
              _set(ultimo_override=1)],
    ids=["consulta_caida", "hay_comprobante", "contradiccion"],
)
async def test_reconciliation_at_the_cap_never_closes_without_proof(setup):
    repo, arca = Repo(_marked(LAST_TRY)), Arca()
    setup(arca)

    await _tick(repo, HOLDER_ID, arca)

    assert "close" not in repo.writes
    assert _state(repo) in ("frozen", "authorized")


# ── 5.4 — el cierre falla o no existe ────────────────────────────────────────

_MISSING = asyncpg.exceptions.UndefinedFunctionError("function does not exist")


@pytest.mark.parametrize("error", [_MISSING, OSError("base caída")], ids=["no_existe", "caida"])
@pytest.mark.parametrize(("attempts", "state"), [(0, "marked"), (LAST_TRY, "frozen")])
async def test_a_failing_close_keeps_the_mark_and_retries_as_today(error, attempts, state):
    repo, arca = Repo(_rejected_doc(attempts=attempts)), Arca()
    repo.close_error = error

    await _tick(repo, HOLDER_ID, arca)

    assert _state(repo) == state
    assert repo.docs[HOLDER_ID]["arca_requested_number"] == 1
    assert repo.writes == ["close", "retry" if state == "marked" else "freeze"]


async def test_a_failing_close_during_reconciliation_freezes_and_never_clears():
    repo, arca = Repo(_marked(LAST_TRY)), Arca()
    repo.close_error = _MISSING

    await _tick(repo, HOLDER_ID, arca)

    assert repo.writes == ["close", "freeze"] and _state(repo) == "frozen"


@pytest.mark.parametrize("doc", [_rejected_doc, lambda: _marked(LAST_TRY)],
                         ids=["envio", "reconciliacion"])
async def test_a_close_that_finds_the_document_terminal_writes_nothing_else(doc):
    repo, arca = Repo(doc()), Arca()
    repo.close_returns = False

    await _tick(repo, HOLDER_ID, arca)

    assert repo.writes == ["close"]


# ── 5.5 — en los logs, sólo códigos ──────────────────────────────────────────

@pytest.mark.parametrize(
    "setup",
    [lambda repo, arca: None,
     lambda repo, arca: setattr(repo, "close_error", OSError(ARCA_TEXT)),
     lambda repo, arca: setattr(arca, "consult_answer", OSError("red"))],
    ids=["cierra", "cierre_falla", "sin_prueba"],
)
@pytest.mark.parametrize("attempts", [0, LAST_TRY])
async def test_rejections_are_logged_with_codes_only(setup, attempts, caplog):
    repo, arca = Repo(_rejected_doc(attempts=attempts)), Arca()
    setup(repo, arca)

    with caplog.at_level(logging.DEBUG):
        await _tick(repo, HOLDER_ID, arca)

    assert "10015" in caplog.text and HOLDER_ID in caplog.text
    assert ARCA_TEXT not in caplog.text and "20111111112" not in caplog.text


# ── 5.5 — el repository ──────────────────────────────────────────────────────

def _repo_over(fetchval):
    return FiscalDocumentRepository(SimpleNamespace(fetchval=fetchval))


@pytest.mark.parametrize(
    ("rejections", "encoded"),
    [([{"code": 10015, "message": "m"}], json.dumps([{"code": 10015, "message": "m"}])),
     (None, None), ([], None)],
)
async def test_reject_absent_calls_the_internal_function(rejections, encoded):
    fetchval = AsyncMock(return_value=True)

    closed = await _repo_over(fetchval).reject_absent(HOLDER_ID, 42, 41, "motivo", rejections)

    assert closed is True
    query, *args = fetchval.await_args.args
    assert "public.rpc_fiscal_document_reject_absent(" in query
    assert args == [HOLDER_ID, 42, 41, "motivo", encoded]
