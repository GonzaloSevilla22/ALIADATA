"""
C-27 v21-fiscal-profile — Router fiscal.
C-31 v21-wsfe-homologacion-wiring — factory del adapter.

Endpoints:
  GET  /fiscal/profile          — obtener perfil fiscal de la cuenta
  POST /fiscal/profile          — crear/actualizar perfil fiscal
  PUT  /fiscal/profile          — alias de POST (upsert)
  GET  /fiscal/points-of-sale   — listar PVs
  POST /fiscal/points-of-sale   — crear PV
  PATCH /fiscal/points-of-sale/{id} — desactivar PV
  POST /fiscal/points-of-sale/{id}/default — marcar PV predeterminado (punto-venta-seleccion)
  DELETE /fiscal/points-of-sale/default    — dejar la cuenta sin predeterminado
  POST /fiscal/documents/emit   — emitir comprobante pending_cae (OQ-3)
  POST /fiscal/receptor-checks/confirm — dueño o administrador declaran correcto el CUIT de un
                                    cliente frenado (receptor-cuit-padron-arca)
  GET  /fiscal/documents/{id}/pdf — factura impresa (PDF) de un comprobante autorizado
                                    (factura-fiscal-imprimible; ?disposition, ?copia)
  POST /fiscal/documents/process-pending-cron — relay del CAE (máquina, pg_cron, Bearer secret)

fiscal-emision-segura (G1, 2026-09-22): el relay del CAE tiene UN SOLO camino —
el cron. Se retiraron el disparo inmediato (`background_tasks.add_task`) de los
dos endpoints de emisión y el endpoint de usuario
`POST /fiscal/documents/process-pending`:
  - el disparo inmediato instanciaba el STUB a mano (CAE inventado) y sólo lo
    desarmaba un AttributeError de tipo; con `authorized` como estado terminal,
    un CAE falso ahí no lo corregía nadie;
  - `process-pending` construía el adapter REAL y NO llamaba `claim_pending`
    (docstring propio: "el endpoint de usuario ya es single-threaded", falso
    como argumento de concurrencia frente al cron), sin ningún caller en el
    frontend y expuesto a cualquier JWT válido.

Sin lógica de negocio en el router: solo parse + DI + response.
Design ref: D9, D10, D11; 3 capas: router → service → repository.
C-31 Design ref: W4 (factory)

fiscal-config-rol-guard: se retiró la carga de certificado por cuenta. Las escrituras del
perfil y de los puntos de venta pasan la conexión al service, que exige `CAN_CONFIGURE`.
"""
from __future__ import annotations

import logging
import uuid
from typing import Literal

import asyncpg
from fastapi import APIRouter, Depends, HTTPException, Response

from backend.core.auth import get_current_user
from backend.core.config import settings  # noqa: F401 — los tests del relay lo parchean por este nombre
from backend.core.guards import require_relay_secret
from backend.core.database import get_db_conn, get_service_conn
from backend.core.deps import get_account_id
from backend.repositories.client_repository import ClientRepository
from backend.repositories.document_branding_repository import DocumentBrandingRepository
from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.repositories.fiscal_profile_repository import FiscalProfileRepository
from backend.repositories.fiscal_receptor_repository import FiscalReceptorRepository
from backend.repositories.point_of_sale_repository import PointOfSaleRepository
from backend.schemas.common import arca_messages
from backend.schemas.fiscal import (
    EmitPendingCAERequest,
    EmitSubscriptionPaymentRequest,
    FiscalProfileCreate,
    FiscalProfileOut,
    PointOfSaleCreate,
    PointOfSaleOut,
    ReceptorConfirmIn,
)
from backend.services.fiscal import fiscal_profile_service as svc
from backend.services.fiscal import invoice_print_service, receptor_check_service
from backend.services.fiscal.adapter_factory import build_cae_adapter, build_cae_adapter_from_settings

logger = logging.getLogger(__name__)

router = APIRouter(prefix="/fiscal", tags=["fiscal"])


# ── Dependency factories ──────────────────────────────────────────────────────

def get_fp_repo(conn: asyncpg.Connection = Depends(get_db_conn)) -> FiscalProfileRepository:
    return FiscalProfileRepository(conn)


def get_pv_repo(conn: asyncpg.Connection = Depends(get_db_conn)) -> PointOfSaleRepository:
    return PointOfSaleRepository(conn)


def get_fd_repo(conn: asyncpg.Connection = Depends(get_db_conn)) -> FiscalDocumentRepository:
    return FiscalDocumentRepository(conn)


def get_branding_repo(conn: asyncpg.Connection = Depends(get_db_conn)) -> DocumentBrandingRepository:
    """La marca de la cuenta (logo, contacto y color) que lleva la factura impresa."""
    return DocumentBrandingRepository(conn)


# ── FiscalProfile endpoints ───────────────────────────────────────────────────

@router.get("/profile", response_model=FiscalProfileOut)
async def get_profile(
    auth: dict = Depends(get_current_user),
    account_id: uuid.UUID = Depends(get_account_id),
    repo: FiscalProfileRepository = Depends(get_fp_repo),
):
    return await svc.get_fiscal_profile(repo, str(account_id))


@router.post("/profile", response_model=FiscalProfileOut, status_code=200)
async def create_or_update_profile(
    payload: FiscalProfileCreate,
    auth: dict = Depends(get_current_user),
    account_id: uuid.UUID = Depends(get_account_id),
    repo: FiscalProfileRepository = Depends(get_fp_repo),
    conn: asyncpg.Connection = Depends(get_db_conn),
):
    return await svc.upsert_fiscal_profile(repo, auth, str(account_id), payload, conn=conn)


@router.put("/profile", response_model=FiscalProfileOut, status_code=200)
async def update_profile(
    payload: FiscalProfileCreate,
    auth: dict = Depends(get_current_user),
    account_id: uuid.UUID = Depends(get_account_id),
    repo: FiscalProfileRepository = Depends(get_fp_repo),
    conn: asyncpg.Connection = Depends(get_db_conn),
):
    return await svc.upsert_fiscal_profile(repo, auth, str(account_id), payload, conn=conn)


# ── PointOfSale endpoints ─────────────────────────────────────────────────────

@router.get("/points-of-sale", response_model=list[PointOfSaleOut])
async def list_points_of_sale(
    auth: dict = Depends(get_current_user),
    account_id: uuid.UUID = Depends(get_account_id),
    repo: PointOfSaleRepository = Depends(get_pv_repo),
):
    return await svc.list_points_of_sale(repo, str(account_id))


@router.post("/points-of-sale", response_model=PointOfSaleOut, status_code=201)
async def create_point_of_sale(
    payload: PointOfSaleCreate,
    auth: dict = Depends(get_current_user),
    account_id: uuid.UUID = Depends(get_account_id),
    pv_repo: PointOfSaleRepository = Depends(get_pv_repo),
    fp_repo: FiscalProfileRepository = Depends(get_fp_repo),
    conn: asyncpg.Connection = Depends(get_db_conn),
):
    return await svc.create_point_of_sale(
        pv_repo, fp_repo, auth, str(account_id), payload, conn=conn
    )


@router.patch("/points-of-sale/{pv_id}", response_model=PointOfSaleOut)
async def deactivate_point_of_sale(
    pv_id: str,
    auth: dict = Depends(get_current_user),
    account_id: uuid.UUID = Depends(get_account_id),
    repo: PointOfSaleRepository = Depends(get_pv_repo),
    conn: asyncpg.Connection = Depends(get_db_conn),
):
    return await svc.deactivate_point_of_sale(repo, auth, str(account_id), pv_id, conn=conn)


# punto-venta-seleccion (D9): `/default` como sub-recurso — no choca con el
# PATCH /{pv_id} de arriba, cuyo cuerpo vacío significa "desactivar" (contrato
# legacy que no se toca). El guard de rol vive en el service.
@router.post("/points-of-sale/{pv_id}/default", response_model=PointOfSaleOut)
async def set_default_point_of_sale(
    pv_id: uuid.UUID,
    auth: dict = Depends(get_current_user),
    account_id: uuid.UUID = Depends(get_account_id),
    conn: asyncpg.Connection = Depends(get_db_conn),
):
    return await svc.set_default_point_of_sale(
        PointOfSaleRepository(conn), auth, str(account_id), str(pv_id), conn=conn
    )


@router.delete("/points-of-sale/default", status_code=204)
async def clear_default_point_of_sale(
    auth: dict = Depends(get_current_user),
    account_id: uuid.UUID = Depends(get_account_id),
    conn: asyncpg.Connection = Depends(get_db_conn),
) -> Response:
    await svc.clear_default_point_of_sale(
        PointOfSaleRepository(conn), auth, str(account_id), conn=conn
    )
    return Response(status_code=204)


# ── CUIT del receptor ─────────────────────────────────────────────────────────

@router.post("/receptor-checks/confirm", status_code=204)
async def confirm_receptor_cuit(
    payload: ReceptorConfirmIn,
    auth: dict = Depends(get_current_user),
    account_id: uuid.UUID = Depends(get_account_id),
    conn: asyncpg.Connection = Depends(get_db_conn),
) -> Response:
    """Levanta el freno por CUIT observado. El guard de rol vive en el service."""
    await receptor_check_service.confirm_receptor_cuit(
        FiscalReceptorRepository(conn), ClientRepository(conn), auth, str(account_id),
        payload.client_id, conn=conn,
    )
    return Response(status_code=204)


# ── FiscalDocument endpoints ──────────────────────────────────────────────────

@router.get("/documents/by-receipt/{receipt_id}")
async def get_fiscal_doc_by_receipt(
    receipt_id: str,
    auth: dict = Depends(get_current_user),
    conn: asyncpg.Connection = Depends(get_db_conn),
):
    """Retorna el fiscal_document vinculado a un receipt de suscripción (si existe).

    Usado por el admin en admin/pagos para mostrar el CAE status en vez del botón
    'Enviar al ARCA' en rows ya facturadas (idempotency check on page load).
    Governance: solo admin puede consultar este endpoint.
    v22-admin — PO sign-off 2026-06-24.
    """
    from backend.core.guards import require_platform_admin
    await require_platform_admin(conn, auth)

    # fiscal-emision-segura (G7): punto_de_venta + number son lo que identifica
    # al comprobante ante ARCA ("Factura C 0003-00000002"). Sin ellos acá, el
    # número que G3 persiste no lo ve nadie.
    # (M-4, red team 2026-09-22): cae_submit_unconfirmed_at → is_frozen. Un
    # comprobante CONGELADO (G4) sigue reportando status='pending_cae' — sin
    # esta bandera, /admin/pagos lo muestra "En trámite" para siempre y nadie
    # sabe que necesita revisión manual en ARCA.
    row = await conn.fetchrow(
        """
        SELECT id, status, cae, cae_due_date, comprobante_type, total,
               subscription_payment_id, punto_de_venta, number,
               cae_submit_unconfirmed_at, arca_rechazos
        FROM   public.fiscal_documents
        WHERE  subscription_payment_id = $1
        LIMIT  1
        """,
        receipt_id,
    )
    if row is None:
        return None
    doc = dict(row)
    return {
        "id":                     str(doc["id"]),
        "status":                 doc["status"],
        "cae":                    doc.get("cae"),
        "cae_due_date":           str(doc["cae_due_date"]) if doc.get("cae_due_date") else None,
        "comprobante_type":       doc["comprobante_type"],
        "total":                  float(doc["total"]),
        "subscription_payment_id": doc["subscription_payment_id"],
        "punto_de_venta":         doc["punto_de_venta"],
        "number":                 doc["number"],
        # rechazo-arca-libera-numero (D8): por qué ARCA la rechazó; `last_error`
        # es texto interno y no sale.
        "fiscal_rejections": (
            arca_messages(doc.get("arca_rechazos")) if doc["status"] == "rejected" else None
        ),
        # B2-3 (segundo red team, 2026-09-22): la bandera vale MIENTRAS el
        # documento siga esperando CAE. `cae_submit_unconfirmed_at` no la limpia
        # ningún camino (todas las escrituras son `COALESCE(..., now())`), así
        # que sin la condición de status un comprobante resuelto a mano —la
        # única salida prevista del congelamiento— seguía mostrándose
        # "Congelado" para siempre, tapando el CAE y el número reales.
        "is_frozen": (
            doc.get("cae_submit_unconfirmed_at") is not None
            and doc["status"] == "pending_cae"
        ),
    }


@router.post("/documents/emit")
async def emit_pending_cae(
    payload: EmitPendingCAERequest,
    auth: dict = Depends(get_current_user),
    account_id: uuid.UUID = Depends(get_account_id),
    conn: asyncpg.Connection = Depends(get_db_conn),
):
    """Emite un comprobante fiscal en pending_cae (OQ-3: solo maquinaria).

    Resuelve el PV efectivo (D11): error P0422 si hay varios y no se especifica.
    No toca AFIP: persiste en pending_cae. El CAE lo obtiene el cron
    (`relay-process-pending-cae`, cada minuto), que es el único camino de
    emisión — fiscal-emision-segura G1 retiró el disparo inmediato.
    """
    return await svc.emit_pending_cae(conn, auth, str(account_id), payload)


@router.get("/documents/{doc_id}/pdf")
async def get_fiscal_document_pdf(
    doc_id: uuid.UUID,
    disposition: Literal["inline", "attachment"] = "inline",
    copia: Literal["original", "duplicado"] = "original",
    auth: dict = Depends(get_current_user),
    account_id: uuid.UUID = Depends(get_account_id),
    doc_repo: FiscalDocumentRepository = Depends(get_fd_repo),
    profile_repo: FiscalProfileRepository = Depends(get_fp_repo),
    branding_repo: DocumentBrandingRepository = Depends(get_branding_repo),
) -> Response:
    """Factura impresa (PDF) de un comprobante autorizado — factura-fiscal-imprimible.

    Reglas en `invoice_print_service`: 404 idéntico para uno ajeno o
    inexistente, 409 RFC 7807 si no está autorizado o faltan datos para
    imprimirlo. `copia=duplicado` cambia la leyenda (OQ-2). `no-store`: una
    factura con datos fiscales no se guarda en cachés compartidas. Lleva la
    marca de la cuenta (documentos-marca-empresa): logo, contacto y color de
    la banda y del título; lo fiscal no cambia.
    """
    pdf, filename = await invoice_print_service.get_invoice_pdf(
        doc_repo, profile_repo, branding_repo, str(account_id), doc_id, copy=copia,
    )
    return Response(
        content=pdf,
        media_type="application/pdf",
        headers={
            "Content-Disposition": f'{disposition}; filename="{filename}"',
            "Cache-Control": "private, no-store",
        },
    )


@router.post("/documents/emit-subscription-payment", status_code=201)
async def emit_subscription_payment(
    payload: EmitSubscriptionPaymentRequest,
    auth: dict = Depends(get_current_user),
    conn: asyncpg.Connection = Depends(get_db_conn),
):
    """Emite Factura C por un pago de suscripción (flujo admin Aliadata).

    Governance: CRÍTICO — solo admin. El service valida el rol antes de tocar la DB.
    Idempotency: si el receipt_id ya tiene un fiscal_document asociado, retorna el
    existente con already_emitted=True (HTTP 200 → el frontend muestra el badge).

    Pago identificado por receipt_id; receptor por CUIT (DocTipo=80), DNI
    (DocTipo=96) o consumidor final sin identificar (G5, DocTipo=99).
    El CAE lo obtiene el cron — sin disparo inmediato (G1).
    v22-admin — PO sign-off 2026-06-24.
    """
    return await svc.emit_subscription_payment_cae(conn, auth, payload)


@router.post("/documents/process-pending-cron", dependencies=[Depends(require_relay_secret)])
async def process_pending_cae_cron(
    conn: asyncpg.Connection = Depends(get_service_conn),
):
    """Machine endpoint: relay del CAE cross-account para pg_cron (OQ-1=A, D6).

    Autenticación: shared secret ONLY (no JWT).
    Requiere header 'Authorization: Bearer <RELAY_SECRET>'.
    Si RELAY_SECRET no está configurado o la cabecera es incorrecta → 401 (fail-closed).

    Usa get_service_conn() (BYPASSRLS) para procesar docs de TODAS las cuentas.
    Anti-double-CAE: claim_pending garantiza que cada doc es procesado por exactamente
    un caller (fire-and-forget vs pg_cron no duplican la llamada a request_cae).

    El adapter es el del representante de la plataforma, uno para todo el tick,
    con la caché del TA sobre la misma conexión de servicio
    (`build_cae_adapter_from_settings`). Sin credencial de plataforma es el stub,
    que no llama a ARCA.
    """
    # ── Auth: shared secret vía `require_relay_secret` (backend/core/guards.py,
    # mp-cuota-acreditacion-resiliente D5): la misma dependencia que el barrido
    # de suscripciones; se evalúa ANTES de adquirir la conexión de servicio.

    # ── Process all pending docs cross-account ────────────────────────────────
    # v22: adapter real vs stub → gate de plataforma (cert en env vars).
    # Un único adapter para todos los docs del cron (todos usan el mismo cert de plataforma).
    # Auth.Cuit = cuit_emisor de cada doc (no el del representante) — ver WSFEAdapter._call_wsfe.
    doc_repo = FiscalDocumentRepository(conn)

    # v22: build desde settings (AFIP_PLATFORM_CERT/KEY/CUIT) — no per-account
    # v31-wsaa-ticket-cache: con la conexión de servicio, que es la única que
    # alcanza la tabla del TA; la comparte con el repository del relay.
    platform_adapter = build_cae_adapter_from_settings(conn)
    summary = await svc.process_all_pending_documents(doc_repo, adapter=platform_adapter)
    logger.info("[process_pending_cae_cron] %s", summary)
    return summary
