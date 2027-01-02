"""Qué rechazo de ARCA termina un comprobante — rechazo-arca-libera-numero (D1/D2).

Puro: sin red ni base. La lista es de EXCEPCIONES: un rechazo con código es
definitivo salvo que alguno esté en ella. Dar por definitivo algo pasajero cuesta
un «Volver a facturar» (la ausencia del número ya se verificó); dar por pasajero
algo definitivo frena el punto de venta por horas.
"""
from __future__ import annotations

from collections.abc import Sequence

from backend.services.fiscal.fiscal_document_port import ArcaObservacion

#: Códigos que NO terminan el comprobante. 10016: el número o la fecha no es el
#: que sigue (una carrera con otro sistema, no un dato de la venta). Si aparece
#: otro código pasajero, se suma acá.
RETRYABLE_REJECTION_CODES: frozenset[int] = frozenset({10016})


def is_explicit_rejection(resultado: object) -> bool:
    """ARCA rechazó: `Resultado` exactamente `'R'`. Ningún otro valor cuenta."""
    return resultado == "R"


def is_definitive_rejection(
    rejected_by_arca: bool, rejections: Sequence[ArcaObservacion] | None,
) -> bool:
    """¿Reenviar lo mismo daría el mismo rechazo?

    Exige el rechazo explícito y al menos un código legible (sin ninguno no se
    puede descartar un 10016), y ninguno de la lista de reintentables.
    """
    if not rejected_by_arca or not rejections:
        return False
    return not any(r["code"] in RETRYABLE_REJECTION_CODES for r in rejections)
