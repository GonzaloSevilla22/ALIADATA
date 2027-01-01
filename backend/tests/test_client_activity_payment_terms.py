"""La lista de actividad de clientes trae el plazo de pago.

El formulario de /clientes edita desde esa lista: sin el plazo, lo veía vacío
y al guardar lo dejaba en NULL.
"""
import datetime
import uuid
from decimal import Decimal
from unittest.mock import AsyncMock

from backend.repositories.client_repository import ClientRepository
from backend.schemas.clients import ClientActivityOut


def _row(**extra):
    return {
        "id": uuid.uuid4(), "name": "C", "email": None, "phone": None,
        "created_at": datetime.datetime(2026, 12, 30), "purchase_count": 0,
        "purchase_count_90d": 0, "total_spent": Decimal("0"),
        "activity_status": "sin_compras", **extra,
    }


def test_activity_query_selects_the_payment_terms():
    sql = ClientRepository(AsyncMock())._classified_activity_cte("c.account_id = $5::uuid")

    assert "c.payment_terms_days" in sql


def test_activity_output_exposes_the_payment_terms():
    assert ClientActivityOut.model_validate(_row(payment_terms_days=15)).payment_terms_days == 15


def test_activity_output_keeps_no_terms_as_null():
    assert ClientActivityOut.model_validate(_row(payment_terms_days=None)).payment_terms_days is None
