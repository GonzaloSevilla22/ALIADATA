"""
rechazo-arca-libera-numero, Entrega A (D7) — esperar el número de otro
comprobante no es un intento.

Un comprobante que no puede marcar su envío porque otro del mismo punto de venta
y tipo retiene ese número (índice `fiscal_documents_submit_mark_uq`) se
reprograma sin gastar `attempts` y sin rechazarse. El envío no sale.

Adapter WSFE real con SOAP simulado (respuestas `SimpleNamespace`: ningún campo
aparece solo) y un repositorio en memoria que aplica el predicado del índice.
Datos sintéticos.
"""
from __future__ import annotations

import datetime
import logging
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock, patch

import asyncpg
import pytest

from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.services.fiscal import wsfe_adapter as wsfe_module
from backend.services.fiscal.cae_relay_processor import CAERelayProcessor
from backend.services.fiscal.fiscal_document_port import SubmitNumberHeldError
from backend.services.fiscal.wsfe_adapter import WSFEAdapter
from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter

ACCOUNT_ID = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
POS_ID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
HOLDER_ID = "11111111-1111-1111-1111-111111111111"
NEIGHBOUR_ID = "22222222-2222-2222-2222-222222222222"
MAX_ATTEMPTS = 10


def _now() -> datetime.datetime:
    return datetime.datetime.now(datetime.timezone.utc)


def _doc(doc_id: str, **overrides) -> dict:
    base = {
        "id": doc_id,
        "account_id": ACCOUNT_ID,
        "point_of_sale_id": POS_ID,
        "comprobante_type": "factura_c",
        "punto_de_venta": 3,
        "number": 7,
        "total": 1500,
        "status": "pending_cae",
        "attempts": 0,
        "next_attempt_at": None,
        "last_error": None,
        "cuit": "20111111112",
        "ambiente": "homologacion",
        "arca_requested_number": None,
        "cae_submit_started_at": None,
        "cae_submit_unconfirmed_at": None,
        "receptor_iva_condition": None,
    }
    base.update(overrides)
    return base


def _holder(**overrides) -> dict:
    return _doc(
        HOLDER_ID,
        **{"arca_requested_number": 1, "cae_submit_started_at": _now(), **overrides},
    )


class MemoryRepo:
    """`fiscal_documents` en memoria, con el predicado del índice de marcas vivas."""

    def __init__(self, *docs: dict) -> None:
        self.docs = {d["id"]: d for d in docs}
        self.rejected: list[str] = []

    def _holders(self, exclude: str, point_of_sale_id: str, comprobante_type: str, number: int):
        return [
            d for d in self.docs.values()
            if d["id"] != exclude
            and d["point_of_sale_id"] == point_of_sale_id
            and d["comprobante_type"] == comprobante_type
            and d["arca_requested_number"] == number
            and d["status"] == "pending_cae"
            and d["cae_submit_started_at"] is not None
            and d["cae_submit_unconfirmed_at"] is None
        ]

    async def mark_submit_started(self, doc_id: str, arca_requested_number: int) -> None:
        doc = self.docs[doc_id]
        if self._holders(doc_id, doc["point_of_sale_id"], doc["comprobante_type"],
                         arca_requested_number):
            raise SubmitNumberHeldError(arca_requested_number)
        doc["arca_requested_number"] = arca_requested_number
        doc["cae_submit_started_at"] = _now()

    async def get_submit_number_holder(
        self, *, doc_id: str, account_id: str, point_of_sale_id: str,
        comprobante_type: str, arca_requested_number: int,
    ) -> dict | None:
        found = [
            d for d in self._holders(doc_id, point_of_sale_id, comprobante_type,
                                     arca_requested_number)
            if d["account_id"] == account_id
        ]
        return dict(found[0]) if found else None

    async def update_retry(self, doc_id, attempts, next_attempt_at, last_error) -> None:
        self.docs[doc_id].update(
            attempts=attempts, next_attempt_at=next_attempt_at, last_error=last_error)

    async def update_authorized(self, doc_id, cae, cae_due_date, number=None, **_) -> bool:
        self.docs[doc_id].update(status="authorized", cae=cae, number=number)
        return True

    async def update_rejected(self, doc_id, last_error) -> None:
        self.rejected.append(doc_id)
        self.docs[doc_id].update(status="rejected", last_error=last_error)

    async def freeze_unconfirmed(self, doc_id, arca_requested_number, detail) -> None:
        self.docs[doc_id]["cae_submit_unconfirmed_at"] = _now()


def _soap(last_authorized: int = 0) -> MagicMock:
    """ARCA que aprueba todo lo que le llega."""
    client = MagicMock()
    client.service.FECompUltimoAutorizado.return_value = SimpleNamespace(
        CbteNro=last_authorized, Errors=None)

    def solicitar(**body):
        det = body["FeCAEReq"]["FeDetReq"]["FECAEDetRequest"][0]
        answer = SimpleNamespace(
            Resultado="A", CAE="86250464989491", CAEFchVto="20271231",
            CbteDesde=det["CbteDesde"], CbteFch=det["CbteFch"], Observaciones=None)
        return SimpleNamespace(
            Errors=None, FeDetResp=SimpleNamespace(FECAEDetResponse=[answer]))

    client.service.FECAESolicitar.side_effect = solicitar
    return client


async def _run(repo: MemoryRepo, doc_id: str, client: MagicMock) -> None:
    adapter = WSFEAdapter(platform_provider=MagicMock())
    with patch.object(adapter, "_get_wsaa_token", new=AsyncMock(return_value=("t", "s"))), \
            patch.object(wsfe_module, "_build_zeep_client", return_value=client):
        await CAERelayProcessor(adapter=adapter, repo=repo).process_document(
            dict(repo.docs[doc_id]))


# ── 2.2 — Esperar el número no es un intento ─────────────────────────────────

@pytest.mark.parametrize("attempts", [0, MAX_ATTEMPTS - 1])
async def test_twelve_collisions_keep_attempts_and_never_reject(attempts):
    """Más choques que el tope; el comprobante en espera no gasta nada y, al
    liberarse el número, se envía con él."""
    repo = MemoryRepo(_holder(), _doc(NEIGHBOUR_ID, attempts=attempts))
    client = _soap()

    for _ in range(12):
        await _run(repo, NEIGHBOUR_ID, client)

    neighbour = repo.docs[NEIGHBOUR_ID]
    assert neighbour["status"] == "pending_cae"
    assert neighbour["attempts"] == attempts
    assert neighbour["cae_submit_started_at"] is None
    assert repo.rejected == []
    client.service.FECAESolicitar.assert_not_called()

    repo.docs[HOLDER_ID].update(arca_requested_number=None, cae_submit_started_at=None)
    await _run(repo, NEIGHBOUR_ID, client)

    assert client.service.FECAESolicitar.call_count == 1
    assert (neighbour["status"], neighbour["number"]) == ("authorized", 1)
    assert neighbour["attempts"] == attempts


async def test_a_frozen_holder_no_longer_holds_the_number():
    repo = MemoryRepo(
        _holder(cae_submit_unconfirmed_at=_now()), _doc(NEIGHBOUR_ID))
    client = _soap()

    await _run(repo, NEIGHBOUR_ID, client)

    assert client.service.FECAESolicitar.call_count == 1
    assert repo.docs[NEIGHBOUR_ID]["status"] == "authorized"


async def test_the_stub_adapter_also_waits_for_the_number():
    """El stub no envuelve el error del hook: la excepción de dominio sale de
    `request_cae` y el relay la trata igual."""
    repo = MemoryRepo(
        _holder(arca_requested_number=7), _doc(NEIGHBOUR_ID, attempts=MAX_ATTEMPTS - 1))

    await CAERelayProcessor(adapter=WSFEStubAdapter(), repo=repo).process_document(
        dict(repo.docs[NEIGHBOUR_ID]))

    neighbour = repo.docs[NEIGHBOUR_ID]
    assert (neighbour["status"], neighbour["attempts"]) == ("pending_cae", MAX_ATTEMPTS - 1)
    assert neighbour["next_attempt_at"] > _now()
    assert repo.rejected == []


@pytest.mark.parametrize(
    ("attempts", "status"), [(0, "pending_cae"), (MAX_ATTEMPTS - 1, "rejected")])
async def test_any_other_marking_error_is_still_a_failure(attempts, status):
    repo = MemoryRepo(_doc(NEIGHBOUR_ID, attempts=attempts))
    repo.mark_submit_started = AsyncMock(side_effect=RuntimeError("base caída"))
    client = _soap()

    await _run(repo, NEIGHBOUR_ID, client)

    client.service.FECAESolicitar.assert_not_called()
    assert repo.docs[NEIGHBOUR_ID]["status"] == status
    if status == "pending_cae":
        assert repo.docs[NEIGHBOUR_ID]["attempts"] == attempts + 1


# ── 2.5 — Cuándo vuelve ──────────────────────────────────────────────────────

@pytest.mark.parametrize(
    ("holder_in", "expected_minutes"),
    [
        (10, 11),     # un minuto después del próximo intento de quien retiene
        (5, 6),
        (59, 60),     # máximo 60
        (240, 60),
        (0, 1),       # mínimo 1
        (-30, 1),
        (None, 1),    # sin próximo intento
    ],
)
async def test_next_attempt_follows_the_holder(holder_in, expected_minutes):
    holder_next = (
        None if holder_in is None else _now() + datetime.timedelta(minutes=holder_in))
    repo = MemoryRepo(_holder(next_attempt_at=holder_next), _doc(NEIGHBOUR_ID))
    before = _now()

    await _run(repo, NEIGHBOUR_ID, _soap())

    waited = repo.docs[NEIGHBOUR_ID]["next_attempt_at"] - before
    expected = datetime.timedelta(minutes=expected_minutes)
    assert expected - datetime.timedelta(seconds=2) <= waited
    assert waited <= expected + datetime.timedelta(seconds=5)


async def test_next_attempt_is_one_minute_when_nobody_holds_the_number_anymore():
    """La marca falló por la restricción, pero el número se liberó antes de leer."""
    repo = MemoryRepo(_doc(NEIGHBOUR_ID))
    repo.mark_submit_started = AsyncMock(side_effect=SubmitNumberHeldError(1))
    before = _now()

    await _run(repo, NEIGHBOUR_ID, _soap())

    waited = repo.docs[NEIGHBOUR_ID]["next_attempt_at"] - before
    assert datetime.timedelta(seconds=58) <= waited <= datetime.timedelta(seconds=65)
    assert repo.docs[NEIGHBOUR_ID]["attempts"] == 0


# ── 2.7 — Rastro ─────────────────────────────────────────────────────────────

async def test_waiting_logs_a_warning_with_internal_ids_and_no_client_data(caplog):
    neighbour = _doc(
        NEIGHBOUR_ID, receptor_doc_tipo=96, receptor_doc_nro="11222333",
        receptor_iva_condition="consumidor_final")
    repo = MemoryRepo(_holder(), neighbour)

    with caplog.at_level(logging.DEBUG, logger="backend.services.fiscal.cae_relay_processor"):
        await _run(repo, NEIGHBOUR_ID, _soap())

    records = [
        r for r in caplog.records
        if r.name == "backend.services.fiscal.cae_relay_processor"]
    assert [r.levelno for r in records] == [logging.WARNING]
    message = records[0].getMessage()
    assert NEIGHBOUR_ID in message and HOLDER_ID in message
    assert "11222333" not in message and "20111111112" not in message


# ── 2.3 — El repository traduce sólo esa violación ───────────────────────────

def _pg_error(sqlstate: str, constraint: str | None = None) -> asyncpg.PostgresError:
    """La excepción que construye asyncpg a partir del mensaje del servidor."""
    fields = {"S": "ERROR", "C": sqlstate, "M": "error simulado"}
    if constraint:
        fields["n"] = constraint
    return asyncpg.PostgresError.new(fields)


def _repo_failing_with(error: BaseException) -> FiscalDocumentRepository:
    conn = MagicMock()
    conn.execute = AsyncMock(side_effect=error)
    return FiscalDocumentRepository(conn)


async def test_the_submit_mark_violation_becomes_a_domain_error():
    original = _pg_error("23505", "fiscal_documents_submit_mark_uq")

    with pytest.raises(SubmitNumberHeldError) as raised:
        await _repo_failing_with(original).mark_submit_started(NEIGHBOUR_ID, 41)

    assert raised.value.arca_requested_number == 41
    assert raised.value.__cause__ is original


@pytest.mark.parametrize(
    "error",
    [
        _pg_error("23505", "fiscal_documents_pkey"),
        _pg_error("23505"),
        _pg_error("P0437"),
        asyncpg.exceptions.ConnectionDoesNotExistError("sin conexión"),
        OSError("base caída"),
    ],
    ids=["otra-unica", "unica-sin-nombre", "p0437", "conexion", "os"],
)
async def test_any_other_error_comes_out_untranslated(error):
    with pytest.raises(BaseException) as raised:
        await _repo_failing_with(error).mark_submit_started(NEIGHBOUR_ID, 41)

    assert raised.value is error


async def test_the_holder_query_is_scoped_to_the_account_and_the_live_marks():
    conn = MagicMock()
    conn.fetchrow = AsyncMock(return_value={"id": HOLDER_ID, "next_attempt_at": None})

    holder = await FiscalDocumentRepository(conn).get_submit_number_holder(
        doc_id=NEIGHBOUR_ID, account_id=ACCOUNT_ID, point_of_sale_id=POS_ID,
        comprobante_type="factura_c", arca_requested_number=41)

    assert holder == {"id": HOLDER_ID, "next_attempt_at": None}
    query, *args = conn.fetchrow.await_args.args
    assert args == [ACCOUNT_ID, POS_ID, "factura_c", 41, NEIGHBOUR_ID]
    for predicate in ("account_id = $1", "status = 'pending_cae'",
                      "cae_submit_started_at IS NOT NULL", "cae_submit_unconfirmed_at IS NULL"):
        assert predicate in query


async def test_the_holder_query_returns_none_without_a_holder():
    conn = MagicMock()
    conn.fetchrow = AsyncMock(return_value=None)

    assert await FiscalDocumentRepository(conn).get_submit_number_holder(
        doc_id=NEIGHBOUR_ID, account_id=ACCOUNT_ID, point_of_sale_id=POS_ID,
        comprobante_type="factura_c", arca_requested_number=41) is None
