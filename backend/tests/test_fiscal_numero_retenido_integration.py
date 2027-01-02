"""
rechazo-arca-libera-numero, Entrega A (tarea 2.6) — integración contra el
Postgres LOCAL real: dos comprobantes del mismo punto de venta y tipo, la
violación real de `fiscal_documents_submit_mark_uq` y el relay sobre el
repositorio verdadero. ARCA simulado; datos y CUIT sintéticos.
"""
from __future__ import annotations

import datetime

import asyncpg
import pytest

from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.services.fiscal.fiscal_document_port import SubmitNumberHeldError
from backend.tests.test_factura_ab_integration import _document, _fake_arca, _issuers
from backend.tests.test_fiscal_documento_ambiente_integration import (
    _arca,
    _emit_factura_c,
    _relay,
)

pytestmark = pytest.mark.integration


async def test_the_real_unique_violation_becomes_the_domain_error():
    async with _issuers("monotributista") as (issuer,):
        holder_id = await _emit_factura_c(issuer)
        waiting_id = await _emit_factura_c(issuer)
        repo = FiscalDocumentRepository(issuer.conn)
        await repo.mark_submit_started(holder_id, 1)

        with pytest.raises(SubmitNumberHeldError) as raised:
            await repo.mark_submit_started(waiting_id, 1)

        assert isinstance(raised.value.__cause__, asyncpg.UniqueViolationError)
        assert raised.value.__cause__.constraint_name == "fiscal_documents_submit_mark_uq"

        # Otra falla de la marca (P0437: ya tiene una viva) sale sin traducir.
        with pytest.raises(asyncpg.PostgresError) as other:
            await repo.mark_submit_started(holder_id, 2)
        assert other.value.sqlstate == "P0437"

        waiting = await _document(issuer.conn, waiting_id)
        holder = await repo.get_submit_number_holder(
            doc_id=waiting_id, account_id=str(issuer.account_id),
            point_of_sale_id=waiting["point_of_sale_id"],
            comprobante_type=waiting["comprobante_type"], arca_requested_number=1)
        assert str(holder["id"]) == holder_id


async def test_the_neighbour_waits_and_is_authorized_when_the_number_is_free():
    async with _issuers("monotributista") as (issuer,):
        holder_id = await _emit_factura_c(issuer)
        waiting_id = await _emit_factura_c(issuer)
        await FiscalDocumentRepository(issuer.conn).mark_submit_started(holder_id, 1)
        await issuer.conn.execute(
            "UPDATE public.fiscal_documents SET next_attempt_at = now() + interval '10 minutes' "
            "WHERE id = $1", holder_id)
        sent: list[dict] = []

        with _arca(_fake_arca(sent, [])) as (adapter, _urls, _token):
            for _ in range(12):
                await issuer.conn.execute(
                    "UPDATE public.fiscal_documents SET next_attempt_at = NULL WHERE id = $1",
                    waiting_id)
                await _relay(issuer, adapter, waiting_id)

            waiting = await _document(issuer.conn, waiting_id)
            holder = await _document(issuer.conn, holder_id)
            assert sent == []
            assert (waiting["status"], waiting["attempts"]) == ("pending_cae", 0)
            assert waiting["cae_submit_started_at"] is None
            gap = waiting["next_attempt_at"] - holder["next_attempt_at"]
            assert datetime.timedelta(seconds=55) <= gap <= datetime.timedelta(seconds=65)

            await FiscalDocumentRepository(issuer.conn).clear_submit_mark(holder_id, "liberado")
            await issuer.conn.execute(
                "UPDATE public.fiscal_documents SET next_attempt_at = NULL WHERE id = $1",
                waiting_id)
            await _relay(issuer, adapter, waiting_id)

        waiting = await _document(issuer.conn, waiting_id)
        assert waiting["status"] == "authorized", waiting["last_error"]
        assert (waiting["number"], waiting["attempts"], len(sent)) == (1, 0, 1)
