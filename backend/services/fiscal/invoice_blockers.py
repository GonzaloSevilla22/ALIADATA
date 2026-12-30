"""
factura-a-b-responsable-inscripto (D8) — los dos controles del receptor que la
base no hace: dígito verificador del CUIT y umbral de identificación del
consumidor final. Se suman a los bloqueos del plan antes de reservar número.

Función pura: recibe el plan de `rpc_preview_sale_invoice`.
"""
from __future__ import annotations

from decimal import Decimal

from backend.services.fiscal.comprobante import (
    DOC_TIPO_CUIT,
    DOC_TIPO_SIN_IDENTIFICAR,
    is_valid_cuit,
)


def service_blockers(preview: dict, consumidor_final_threshold: int) -> list[dict]:
    """Bloqueos `{code, message}` que agrega el servicio; vacío = ninguno."""
    receptor = preview["receptor"]
    blockers: list[dict] = []

    if receptor["doc_tipo"] == DOC_TIPO_CUIT and not is_valid_cuit(receptor["doc_nro"]):
        blockers.append({"code": "client_cuit_invalid",
                         "message": "El CUIT del cliente no es válido."})

    if (
        preview["comprobante_type"] == "factura_b"
        and receptor["doc_tipo"] == DOC_TIPO_SIN_IDENTIFICAR
        and Decimal(str(preview["total"])) >= consumidor_final_threshold
    ):
        threshold = f"{consumidor_final_threshold:,}".replace(",", ".")
        blockers.append({"code": "receptor_required",
                         "message": f"Desde $ {threshold} hay que identificar al comprador."})

    return blockers
