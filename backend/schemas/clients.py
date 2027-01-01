from __future__ import annotations

import datetime
import uuid
from decimal import Decimal
from typing import Literal

from typing import Annotated

from pydantic import BaseModel, BeforeValidator, ConfigDict, Field

from backend.core.client_activity import ClientActivityStatus
from backend.schemas.common import PageOut

# Condiciones de IVA de un cliente o proveedor. Espeja el catálogo fiscal
# (services/fiscal/receptor_condition.py) y los CHECK de la base; no es la
# condición del emisor. La paridad la fija un test.
IvaCondition = Literal[
    "responsable_inscripto", "monotributista", "monotributista_social",
    "trabajador_independiente_promovido", "exento", "no_alcanzado", "consumidor_final",
]

# clientes-frecuentes-historial — client-activity §"Umbrales canónicos":
# el conjunto de estados y de columnas ordenables vive UNA sola vez acá
# (reexporta el Literal canónico de backend/core/client_activity.py).
ClientActivitySort = Literal["name", "last_purchase", "total_spent", "purchase_count"]
SortDir = Literal["asc", "desc"]


def _blank_is_null(value: object) -> object:
    return (value.strip() or None) if isinstance(value, str) else value


# factura-a-b-responsable-inscripto (D8): domicilio FISCAL (distinto de las
# direcciones de entrega). Lo exige la Factura A; para guardar es opcional.
FiscalAddress = Annotated[
    Annotated[str, Field(max_length=200)] | None, BeforeValidator(_blank_is_null)
]
# receptor-cuit-padron-arca (D14): en la edición, vaciar CUIT o razón social los borra.
ClearableText = Annotated[str | None, BeforeValidator(_blank_is_null)]


class ClientCreate(BaseModel):
    name: str
    email: str | None = None
    phone: str | None = None
    tax_id: str | None = None
    iva_condition: IvaCondition | None = None
    legal_name: str | None = None
    # cobranzas-vencimientos (D2): plazo de pago propio del cliente, en dias.
    # None = hereda el default de la cuenta (y si tampoco hay, el cargo nace
    # sin vencimiento) — NUNCA significa cero. Negativo → 422.
    payment_terms_days: Annotated[int, Field(ge=0)] | None = None
    fiscal_address: FiscalAddress = None


class ClientUpdate(BaseModel):
    name: str | None = None
    email: str | None = None
    phone: str | None = None
    # receptor-cuit-padron-arca: tri-estado — ausente preserva, null o vacío borra.
    tax_id: ClearableText = None
    iva_condition: IvaCondition | None = None
    legal_name: ClearableText = None
    # cobranzas-vencimientos (D14): tri-estado — ausente preserva, null
    # explicito limpia (vuelve a heredar), valor setea. La distincion la
    # resuelve el service via model_fields_set.
    payment_terms_days: Annotated[int, Field(ge=0)] | None = None
    # factura-a-b-responsable-inscripto: mismo tri-estado.
    fiscal_address: FiscalAddress = None


class ClientOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    user_id: uuid.UUID
    name: str
    email: str | None
    phone: str | None
    tax_id: str | None = None
    iva_condition: str | None = None
    legal_name: str | None = None
    payment_terms_days: int | None = None
    fiscal_address: str | None = None
    created_at: datetime.datetime


# ── clientes-frecuentes-historial ────────────────────────────────────────────
# client-activity + client-purchase-history: agregados de actividad comercial
# y historial de compras por operación. `activity_status` viaja ya resuelto
# desde ClientRepository — el frontend NO reimplementa la clasificación.


class ClientActivityOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    name: str
    email: str | None
    phone: str | None
    tax_id: str | None = None
    iva_condition: str | None = None
    legal_name: str | None = None
    # El formulario de /clientes edita desde esta lista.
    fiscal_address: str | None = None
    payment_terms_days: int | None = None
    created_at: datetime.datetime
    purchase_count: int
    purchase_count_90d: int
    total_spent: Decimal
    last_purchase_date: datetime.date | None = None
    days_since_last_purchase: int | None = None
    activity_status: ClientActivityStatus
    # cobranzas-panel (D9): saldo materializado de la cuenta corriente.
    # Default 0 y NUNCA None — "sin cuenta corriente" y "cuenta en cero" son
    # lo mismo para el lector de la lista.
    current_balance: Decimal = Decimal("0")


class ClientPurchaseOut(BaseModel):
    """Una fila por operación de venta (client-purchase-history
    §"Historial de compras del cliente")."""

    model_config = ConfigDict(from_attributes=True)

    operation_id: str
    operation_date: datetime.date
    item_count: int
    total: Decimal


class ClientPurchaseSummaryOut(BaseModel):
    """Resumen acumulado — se calcula sobre TODAS las operaciones del
    cliente, independiente de la página del historial visible
    (client-purchase-history §"Resumen acumulado")."""

    purchase_count: int
    total_spent: Decimal
    last_purchase_date: datetime.date | None = None
    days_since_last_purchase: int | None = None


ClientActivityPageOut = PageOut[ClientActivityOut]


class ClientPurchasesPageOut(PageOut[ClientPurchaseOut]):
    """Envelope estándar {items,total,page,pages} + `summary`, calculado una
    sola vez por request sobre la totalidad de las operaciones — no cambia
    al paginar el historial."""

    summary: ClientPurchaseSummaryOut
