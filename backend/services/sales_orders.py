"""
C-29 v21-quote-salesorder — Service layer para SalesOrder / quickSale.

Regla dura: NO lógica de negocio en routers.
Todos los guards (rol, dominio) viven aquí.
Los repositories manejan solo acceso a datos (RPCs + SELECT).
"""
from __future__ import annotations

import json

import asyncpg
from fastapi import HTTPException

from backend.core import config
from backend.core.errors import ProblemHTTPException, pg_errors_as_problems, pg_stable_code
from backend.core.guards import require_account_capability, require_role
from backend.core.rbac import CAN_INVOICE
from backend.repositories.fiscal_profile_repository import FiscalProfileRepository
from backend.repositories.sales_order_repository import SalesOrderRepository
from backend.schemas.sales_orders import ConfirmIn, ExpectedInvoicePlanIn, QuickSaleIn
from backend.services.fiscal.invoice_blockers import service_blockers
from backend.services.fiscal.invoice_type_resolver import resolve_invoice_type  # noqa: F401 — importado para trazabilidad y tests

# Códigos de `_fiscal_receptor_block`: el receptor está frenado por su CUIT.
RECEPTOR_BLOCK_CODES = frozenset({"client_cuit_observed", "client_cuit_not_in_padron"})


async def list_orders(
    repo: SalesOrderRepository,
    account_id: str,
) -> list:
    """Lista las órdenes de venta de la cuenta."""
    return await repo.list_orders(account_id)


async def get_order(
    repo: SalesOrderRepository,
    sales_order_id: str,
    account_id: str,
) -> dict:
    """Obtiene una orden de venta por id, scopeada a la cuenta del caller.
    404 si no existe O no le pertenece (fix/tenancy-bank-accounts-leak)."""
    record = await repo.get_order(sales_order_id, account_id)
    if record is None:
        raise HTTPException(status_code=404, detail="Orden de venta no encontrada")
    return dict(record)


async def confirm(
    repo: SalesOrderRepository,
    auth: dict,
    sales_order_id: str,
    payload: ConfirmIn,
) -> dict:
    """
    Confirma una SalesOrder existente.
    Hot path transaccional: stock + caja + fiscal + outbox en un commit.
    Guard: writer.
    """
    require_role(auth, ["user", "admin"])

    try:
        result = await repo.confirm(
            idempotency_key=payload.idempotency_key,
            sales_order_id=sales_order_id,
            payment_method=payload.payment_method.value,
            cash_session_id=str(payload.cash_session_id) if payload.cash_session_id else None,
            comprobante_type=payload.comprobante_type,
            point_of_sale_id=str(payload.point_of_sale_id) if payload.point_of_sale_id else None,
            branch_id=str(payload.branch_id) if payload.branch_id else None,
            canal=payload.canal,
            # pos-catalogo-pagos (D2): passthrough — la RPC resuelve el kind,
            # no el service (D6, sin round-trip extra a la DB acá).
            payment_method_id=str(payload.payment_method_id) if payload.payment_method_id else None,
            # pos-banco-movimientos (D2): passthrough del override — ídem.
            bank_account_id=str(payload.bank_account_id) if payload.bank_account_id else None,
        )
    except asyncpg.PostgresError as exc:
        _map_postgres_error(exc)

    return result


async def quick_sale(
    repo: SalesOrderRepository,
    auth: dict,
    payload: QuickSaleIn,
    account_id: str,
) -> dict:
    """
    Crea + confirma una SalesOrder en un solo paso (POS).
    Idempotente por idempotency_key (DEC-06).
    Guard: writer.
    """
    require_role(auth, ["user", "admin"])

    # Serializar ítems para el RPC
    items = [
        {
            "product_id": str(item.product_id) if item.product_id else None,
            "unit_id":    str(item.unit_id) if item.unit_id else None,
            "quantity":   float(item.quantity),
            "price":      float(item.price),
            "subtotal":   float(item.subtotal) if item.subtotal is not None
                          else float(item.price * item.quantity),
        }
        for item in payload.items
    ]

    try:
        result = await repo.quick_sale(
            idempotency_key=payload.idempotency_key,
            client_id=str(payload.client_id) if payload.client_id else None,
            items=items,
            payment_method=payload.payment_method.value,
            cash_session_id=str(payload.cash_session_id) if payload.cash_session_id else None,
            comprobante_type=payload.comprobante_type,
            point_of_sale_id=str(payload.point_of_sale_id) if payload.point_of_sale_id else None,
            branch_id=str(payload.branch_id) if payload.branch_id else None,
            canal=payload.canal,
            # pos-catalogo-pagos (D2): passthrough — ídem confirm().
            payment_method_id=str(payload.payment_method_id) if payload.payment_method_id else None,
            # pos-banco-movimientos (D2): passthrough — ídem confirm().
            bank_account_id=str(payload.bank_account_id) if payload.bank_account_id else None,
        )
    except asyncpg.PostgresError as exc:
        _map_postgres_error(exc)

    return result


async def get_invoice_preview(
    repo: SalesOrderRepository,
    auth: dict,
    sales_order_id: str,
    *,
    conn,
) -> dict:
    """Vista previa de la Factura A o B (D2): el plan de la base más los
    bloqueos del servicio. Sólo lectura; la tenencia la resuelve la RPC.
    Mismos roles que la emisión (`CAN_INVOICE`): no se ofrece lo que después
    se rechaza."""
    require_role(auth, ["user", "admin"])
    await require_account_capability(conn, auth, CAN_INVOICE)
    with pg_errors_as_problems():
        preview = await repo.preview_sale_invoice(sales_order_id)
    preview["blockers"] = preview["blockers"] + service_blockers(
        preview, config.settings.afip_consumidor_final_threshold,
    )
    return preview


async def emit_invoice(
    repo: SalesOrderRepository,
    auth: dict,
    sales_order_id: str,
    point_of_sale_id: str | None,
    *,
    profile_repo: FiscalProfileRepository,
    account_id: str,
    conn,
    expected: ExpectedInvoicePlanIn | None = None,
) -> dict:
    """
    Emite un comprobante AFIP para una SalesOrder confirmada sin comprobante.

    El tipo lo decide la base (el cliente NUNCA lo elige, D3); `expected` sólo
    comprueba que lo que se emite sea lo que se mostró (D2). Para un emisor RI,
    antes de la RPC se controlan el dígito verificador del CUIT y el umbral de
    identificación (D8); para los demás no cambia nada.

    Sólo `CAN_INVOICE` (dueño, administrador, vendedor, cajero); el resto, 403
    `insufficient_role` antes de tocar la base de dominio.

    Errores: P0401 → 403, P0400 → 400, P0404 → 404, P0409/P0422 → 409; los
    bloqueos viajan como lista en `blockers` (RFC 7807).

    Governance: FISCAL = CRÍTICO.
    """
    require_role(auth, ["user", "admin"])
    await require_account_capability(conn, auth, CAN_INVOICE)

    try:
        profile = await profile_repo.get_by_account_id(account_id)
        if profile is not None and profile.get("iva_condition") == "responsable_inscripto":
            await _check_receptor(repo, sales_order_id)

        expected_plan = None
        if expected is not None:
            expected_plan = {
                "comprobante_type": expected.comprobante_type,
                "iva_amount": format(expected.iva_amount, "f"),
            }
        result = await repo.emit_sale_invoice(
            sales_order_id=sales_order_id,
            point_of_sale_id=point_of_sale_id,
            **({"expected_plan": expected_plan} if expected_plan else {}),
        )
    except asyncpg.PostgresError as exc:
        _map_emit_error(exc)

    return result


async def _check_receptor(repo: SalesOrderRepository, sales_order_id: str) -> None:
    """Si el servicio tiene algo que bloquear, responde con TODOS los bloqueos
    (los de la base y los suyos) sin llegar a reservar número."""
    preview = await repo.preview_sale_invoice(sales_order_id)
    own = service_blockers(preview, config.settings.afip_consumidor_final_threshold)
    if own:
        raise _incomplete_data(preview["blockers"] + own)


def _incomplete_data(blockers: list[dict]) -> ProblemHTTPException:
    return ProblemHTTPException(
        status_code=409,
        detail="invoice_data_incomplete: " + " ".join(b["message"] for b in blockers),
        code="invoice_data_incomplete",
        extensions={"blockers": blockers},
    )


def _map_emit_error(exc: asyncpg.PostgresError) -> None:
    """Los rechazos propios de la emisión con su `code` estable; el resto, el
    mapeo común."""
    code = pg_stable_code(exc)
    # receptor-cuit-padron-arca (D2/D14): el freno por CUIT llega también acá en
    # la Factura C (sin vista previa). El `code` estable abre el diálogo.
    if code in RECEPTOR_BLOCK_CODES:
        raise ProblemHTTPException(status_code=409, detail=f"Conflicto: {exc}", code=code)
    if code == "invoice_data_incomplete" and getattr(exc, "detail", None):
        raise _incomplete_data(json.loads(exc.detail))
    if code == "invoice_plan_changed":
        raise ProblemHTTPException(status_code=409, detail=f"Conflicto: {exc}", code=code)
    _map_postgres_error(exc)


# ── Error mapping ─────────────────────────────────────────────────────────────

def _map_postgres_error(exc: asyncpg.PostgresError) -> None:
    """Mapea errores PostgreSQL → HTTPException con código HTTP apropiado."""
    sqlstate = getattr(exc, "sqlstate", None)
    message  = str(exc)

    if sqlstate == "P0401":
        raise HTTPException(status_code=403, detail=f"Sin permiso: {message}")
    if sqlstate == "P0400":
        raise HTTPException(status_code=400, detail=f"Payload inválido: {message}")
    if sqlstate == "P0404":
        raise HTTPException(status_code=404, detail=f"No encontrado: {message}")
    # pos-banco-movimientos: P0412 (cuenta bancaria no encontrada/inactiva/
    # borrada) es un 404 — mismo criterio que _BUSINESS_ERRCODE_STATUS en
    # backend/core/errors.py; P0424 (período conciliado cerrado) es un 409,
    # misma familia de conflicto de estado que P0409/P0422/P0423.
    if sqlstate == "P0412":
        raise HTTPException(status_code=404, detail=f"No encontrado: {message}")
    if sqlstate in ("P0409", "P0422", "P0423", "P0424"):
        raise HTTPException(status_code=409, detail=f"Conflicto: {message}")

    # venta-editable-vs-promocion-legacy (espejo de services/sales.py): un
    # sqlstate SIN mapear ya no viaja crudo en el detail ("Error de base de
    # datos: <texto del motor>", que sólo tapaba el frontend): se re-lanza y
    # lo toma asyncpg_error_handler, que lo loguea con su sqlstate y responde
    # el 500 genérico problem+json (code=internal_error). Vale para la
    # emisión, el confirm y el quick-sale del POS, que comparten este mapeo.
    raise exc
