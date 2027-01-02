"""
v3-api-standards §2 — Contrato de paginación estándar del backend.

`PageOut[T]` es el envelope único que todos los listados paginados
SHALL usar: `{items, total, page, pages}`. Reemplaza los shapes previos
divergentes (`SalesPageOut`/`PurchasesPageOut` con `total_operations`,
`PaymentReceiptsPageOut` con `total`, y las listas planas de
customer_accounts/supplier_accounts/journal_entries).
"""
from __future__ import annotations

import json
from decimal import Decimal
from typing import Annotated, Generic, TypeVar

from pydantic import AfterValidator, BaseModel, BeforeValidator, TypeAdapter

T = TypeVar("T")


class PageOut(BaseModel, Generic[T]):
    """Envelope estándar de paginación.

    `page` es 0-based. `pages = ceil(total / size)`, con `pages = 0` cuando
    `total == 0` (sin división por cero).
    """

    items: list[T]
    total: int
    page: int
    pages: int


# factura-a-b-responsable-inscripto (D3): alícuotas de IVA gravadas, las mismas
# del CHECK de `products.iva_rate` y `fiscal_profiles.iva_rate_default`.
IVA_RATES: tuple[Decimal, ...] = tuple(Decimal(r) for r in ("2.5", "5", "10.5", "21", "27"))


def _iva_rate_in_catalog(value: Decimal) -> Decimal:
    if value not in IVA_RATES:
        raise ValueError("La alícuota de IVA tiene que ser 2,5, 5, 10,5, 21 o 27.")
    return value


IvaRate = Annotated[Decimal, AfterValidator(_iva_rate_in_catalog)]


class ArcaObservacionOut(BaseModel):
    """Mensaje de ARCA sobre un comprobante: observación (D16) o rechazo."""

    code: int
    message: str


def _jsonb_text(value: object) -> object:
    """asyncpg devuelve jsonb como str cuando no hay codec registrado."""
    return json.loads(value) if isinstance(value, str) else value


ArcaObservaciones = Annotated[list[ArcaObservacionOut] | None, BeforeValidator(_jsonb_text)]

_ARCA_MESSAGES = TypeAdapter(ArcaObservaciones)


def arca_messages(value: object) -> list[ArcaObservacionOut] | None:
    """Los mensajes de ARCA de una fila suelta (sin `response_model`)."""
    return _ARCA_MESSAGES.validate_python(value)
