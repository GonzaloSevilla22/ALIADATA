"""
receptor-condiciones-iva-restantes (D2) — el catálogo de condiciones de IVA del
RECEPTOR (cliente o proveedor). Módulo puro.

De acá salen el `CondicionIVAReceptorId` del adaptador, la letra del resolvedor
y el nombre y la leyenda del PDF. La base aplica la misma regla de letra en
`_fiscal_receptor_letter` y restringe el mismo conjunto en los CHECK de
`clients` y `suppliers`; `test_receptor_condiciones_integration.py` compara las
capas.

No sirve para validar la condición del EMISOR (`fiscal_profiles.iva_condition`):
es otro dominio.

Ids y clases admitidas: Manual WSFEv1, y RG 1415 art. 15 para la letra y la
leyenda (inciso a: «sujetos monotributistas», que incluye las tres variantes).
"""
from __future__ import annotations

from dataclasses import dataclass


@dataclass(frozen=True)
class ReceptorCondition:
    afip_id: int          # CondicionIVAReceptorId (RG 5616/2024)
    letter: str           # letra que emite un Responsable Inscripto
    label: str            # nombre impreso: el del catálogo de ARCA
    credit_legend: bool   # leyenda sobre el crédito fiscal en la Factura A


RECEPTOR_CONDITIONS: dict[str, ReceptorCondition] = {
    "responsable_inscripto": ReceptorCondition(1, "A", "IVA Responsable Inscripto", False),
    "monotributista": ReceptorCondition(6, "A", "Responsable Monotributo", True),
    "monotributista_social": ReceptorCondition(13, "A", "Monotributista Social", True),
    "trabajador_independiente_promovido": ReceptorCondition(
        16, "A", "Monotributo Trabajador Independiente Promovido", True),
    "exento": ReceptorCondition(4, "B", "IVA Sujeto Exento", False),
    "no_alcanzado": ReceptorCondition(15, "B", "IVA No Alcanzado", False),
    "consumidor_final": ReceptorCondition(5, "B", "Consumidor Final", False),
}


class UnknownReceptorCondition(ValueError):
    """La condición no está en el catálogo: nunca se la reemplaza por otra."""


def receptor_condition(code: str | None) -> ReceptorCondition:
    """La fila de una condición. `None` es consumidor final; un valor que no está
    en el catálogo levanta `UnknownReceptorCondition`."""
    key = "consumidor_final" if code is None else code
    try:
        return RECEPTOR_CONDITIONS[key]
    except KeyError:
        raise UnknownReceptorCondition(
            f"condición IVA del receptor desconocida: '{code}'. "
            f"Valores válidos: {list(RECEPTOR_CONDITIONS)}"
        ) from None
