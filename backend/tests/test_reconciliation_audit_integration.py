"""
reconciliacion-verifica-comprobante (D13) — la lectura de la auditoría contra el
Postgres LOCAL real: las columnas que nombra existen, el CUIT sale de la foto
del comprobante y la autorización sale del historial.

Todo corre dentro de una transacción que se revierte: no queda ninguna fila.
La lectura es de todas las cuentas a propósito (como el backfill), así que las
afirmaciones miran sólo los comprobantes que crea el test.
"""
from __future__ import annotations

import uuid

import pytest

from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.tests.integration_db import connect

pytestmark = pytest.mark.integration


async def _comprobantes(conn) -> tuple[uuid.UUID, uuid.UUID]:
    """(autorizado, pendiente) de una cuenta sintética."""
    user_id = uuid.uuid4()
    await conn.execute(
        """
        INSERT INTO auth.users (id, aud, role, email, created_at, updated_at, raw_user_meta_data)
        VALUES ($1, 'authenticated', 'authenticated', $2, now(), now(),
                jsonb_build_object('name', 'Auditoria', 'phone', '', 'locality', '', 'province', ''))
        """,
        user_id, f"rvc-auditoria-{user_id}@test.local",
    )
    account_id = await conn.fetchval(
        "SELECT account_id FROM public.account_members WHERE user_id = $1 ORDER BY created_at LIMIT 1",
        user_id,
    )
    profile_id = await conn.fetchval(
        """
        INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente, delegacion_autorizada)
        VALUES ($1, '20-12345678-6', 'monotributista', 'homologacion', true) RETURNING id
        """,
        account_id,
    )
    pos_id = await conn.fetchval(
        "INSERT INTO public.points_of_sale (fiscal_profile_id, account_id, numero, is_active) "
        "VALUES ($1, $2, 8071, true) RETURNING id",
        profile_id, account_id,
    )
    await conn.execute(
        "INSERT INTO public.document_sequences (point_of_sale_id, comprobante_type, last_number) "
        "VALUES ($1, 'factura_c', 0)",
        pos_id,
    )
    docs = [
        await conn.fetchval(
            """
            INSERT INTO public.fiscal_documents
              (account_id, fiscal_profile_id, point_of_sale_id, comprobante_type, punto_de_venta,
               number, total, status, attempts)
            VALUES ($1, $2, $3, 'factura_c', 8071, $4, 1000, 'pending_cae', 0) RETURNING id
            """,
            account_id, profile_id, pos_id, number,
        )
        for number in (1, 2)
    ]
    assert await conn.fetchval(
        "SELECT public.rpc_fiscal_document_authorize($1::uuid, $2, CURRENT_DATE + 10, 1::bigint, CURRENT_DATE)",
        docs[0], "71234567890123",
    ) is True, "SETUP: la RPC del relay no autorizó el comprobante"
    return docs[0], docs[1]


async def test_la_lectura_de_la_auditoria():
    conn = await connect()
    transaction = conn.transaction()
    await transaction.start()
    try:
        autorizado, pendiente = await _comprobantes(conn)
        repo = FiscalDocumentRepository(conn)

        todos = await repo.list_authorized_for_audit()
        por_id = {doc["id"]: doc for doc in todos}
        assert pendiente not in por_id
        doc = por_id[autorizado]
        assert doc["emisor_cuit"] == "20-12345678-6"
        assert doc["ambiente"] == "homologacion"
        assert doc["authorized_at"] is not None and doc["authorized_at"].utcoffset() is not None
        assert doc["created_at"] <= doc["authorized_at"]

        # El CUIT no sigue al perfil: es el del comprobante.
        await conn.execute(
            "UPDATE public.fiscal_profiles SET cuit = '20-11111111-2' "
            "WHERE account_id = (SELECT account_id FROM public.fiscal_documents WHERE id = $1)",
            autorizado,
        )
        uno = await repo.list_authorized_for_audit(
            limit=1, comprobante_type="factura_c", ambiente="homologacion")
        assert [d["id"] for d in uno] == [autorizado]
        assert uno[0]["emisor_cuit"] == "20-12345678-6"

        for filtro in (dict(comprobante_type="factura_a"), dict(ambiente="produccion")):
            assert autorizado not in {d["id"] for d in await repo.list_authorized_for_audit(**filtro)}
    finally:
        await transaction.rollback()
        await conn.close()
