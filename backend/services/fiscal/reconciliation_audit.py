"""
reconciliacion-verifica-comprobante (D13) — auditoría de sólo lectura de los
comprobantes ya autorizados.

La base no registra si una autorización fue directa o por reconciliación, así
que la única forma de descartar una adopción anterior es preguntarle a ARCA por
el número de cada comprobante y compararlo con la misma función que usa la
reconciliación.

Qué prueba y qué no: el importe y el receptor locales son propios; el número, el
CAE y la fecha pudieron copiarse del comprobante ajeno, así que la fecha de ARCA
no se compara con la guardada sino con el lapso entre el alta y la autorización.
Un comprobante ajeno idéntico no se detecta.

No escribe ningún comprobante: recibe una vista del repositorio sin métodos de
escritura y consulta con `consultar_comprobante`. Correrla contra ARCA
producción requiere el OK del PO en el momento. El punto de entrada es
`backend/scripts/auditar_comprobantes_autorizados.py`.
"""
from __future__ import annotations

import logging
from collections import Counter
from dataclasses import dataclass
from decimal import Decimal
from typing import Protocol

from backend.services.fiscal.cae_relay_processor import _desglose, _importe
from backend.services.fiscal.declared_voucher import (
    COINCIDE,
    ES_OTRO,
    SIN_VEREDICTO,
    compare_voucher,
    lapse_window,
)
from backend.services.fiscal.fiscal_document_port import (
    ARCA_FIELDS,
    CAERequest,
    FiscalDocumentPort,
    ReconcileResponse,
)

logger = logging.getLogger(__name__)

# Resultados que no son un veredicto de la comparación.
NO_AUDITABLE = "no_auditable"      # sin ambiente o sin CUIT congelado: no se supone
SIN_CONSULTAR = "sin_consultar"    # red, ticket o respuesta ilegible
NO_ENCONTRADO = "no_encontrado"    # ARCA dice que ese número no existe
NO_AUTORIZADO = "no_autorizado"    # ARCA lo tiene con otro `Resultado`

RESULTADOS = (
    COINCIDE, ES_OTRO, SIN_VEREDICTO, NO_AUDITABLE, SIN_CONSULTAR, NO_ENCONTRADO, NO_AUTORIZADO,
)

_AMBIENTES = ("homologacion", "produccion")

# Si alguno no es lo consultado, la respuesta es sobre otro comprobante.
_ECO = frozenset({"CbteTipo", "PtoVta", "CbteDesde"})


class _AuditRepo(Protocol):
    async def list_authorized_for_audit(
        self, *, limit: int | None, comprobante_type: str | None, ambiente: str | None,
    ) -> list[dict]: ...


class ReadOnlyAuditRepository:
    """La única lectura que la auditoría necesita, y nada más del repositorio."""

    __slots__ = ("_list",)

    def __init__(self, repo: _AuditRepo) -> None:
        self._list = repo.list_authorized_for_audit

    async def list_authorized_for_audit(
        self, *, limit: int | None, comprobante_type: str | None, ambiente: str | None,
    ) -> list[dict]:
        return await self._list(limit=limit, comprobante_type=comprobante_type, ambiente=ambiente)


@dataclass(frozen=True)
class AuditRow:
    """Un comprobante auditado. Sin importes, documentos, CAE ni fechas."""

    doc_id: str
    comprobante: str                  # PPPP-NNNNNNNN, sólo para la consola
    comprobante_type: str
    ambiente: str | None
    result: str
    differing: tuple[str, ...] = ()
    unverifiable: tuple[str, ...] = ()
    arca_informo: bool = False        # ¿vino el contenido del comprobante?
    present: tuple[str, ...] = ()
    unreadable: tuple[str, ...] = ()
    fch_proceso_shape: str | None = None


def _cae_request(doc: dict) -> CAERequest:
    """El pedido de dominio del comprobante, con el CUIT congelado al autorizar."""
    return CAERequest(
        account_id=str(doc["account_id"]),
        fiscal_document_id=str(doc["id"]),
        comprobante_type=doc["comprobante_type"],
        punto_de_venta=int(doc["punto_de_venta"]),
        number=int(doc["number"]),
        total=Decimal(str(doc["total"])),
        cuit_emisor=str(doc["emisor_cuit"]),
        ambiente=doc["ambiente"],
        cuit_receptor=doc.get("cuit_receptor"),
        receptor_iva_condition=doc.get("receptor_iva_condition"),
        receptor_doc_tipo=doc.get("receptor_doc_tipo"),
        receptor_doc_nro=doc.get("receptor_doc_nro"),
        neto=_importe(doc.get("neto")),
        iva_amount=_importe(doc.get("iva_amount")),
        iva_alicuota_id=doc.get("iva_alicuota_id"),
        iva_breakdown=_desglose(doc.get("iva_breakdown")),
    )


def _forma(fch_proceso: str | None) -> str | None:
    """La forma de `FchProceso` (cantidad de posiciones), nunca su valor."""
    if fch_proceso is None:
        return None
    sufijo = "" if fch_proceso.isdigit() else ", no todas dígitos"
    return f"{len(fch_proceso)} posiciones{sufijo}"


def _evaluar(doc: dict, request: CAERequest, rec: ReconcileResponse) -> dict:
    if rec.outcome == "not_found":
        return {"result": NO_ENCONTRADO}
    if rec.outcome == "rejected":
        return {"result": NO_AUTORIZADO}
    if rec.outcome != "authorized":
        return {"result": SIN_CONSULTAR}

    comparison = compare_voucher(
        request,
        rec.comprobante,
        requested_number=int(doc["number"]),
        dates=lapse_window(doc.get("created_at"), doc.get("authorized_at")),
    )
    result, differing = comparison.verdict, comparison.differing
    # Otro CAE en ese número ya es otro comprobante (el que coincide no prueba
    # nada: pudo copiarse). Salvo que la respuesta sea sobre otra consulta.
    if not _ECO.intersection(comparison.unverifiable) and str(rec.cae or "") != str(doc.get("cae") or ""):
        result, differing = ES_OTRO, (*differing, "CodAutorizacion")

    found: dict = {"result": result, "differing": differing, "unverifiable": comparison.unverifiable}
    comprobante = rec.comprobante
    if comprobante is not None:
        found.update(
            arca_informo=True,
            present=comprobante.present_fields(),
            unreadable=tuple(sorted(comprobante.unreadable)),
            fch_proceso_shape=_forma(comprobante.fch_proceso),
        )
    return found


async def audit_authorized(
    repo: _AuditRepo,
    adapter: FiscalDocumentPort,
    *,
    limit: int | None = None,
    comprobante_type: str | None = None,
    ambiente: str | None = None,
) -> list[AuditRow]:
    """Compara cada autorizado con lo que ARCA tiene en su número. No escribe."""
    docs = await repo.list_authorized_for_audit(
        limit=limit, comprobante_type=comprobante_type, ambiente=ambiente,
    )
    logger.info("auditoría de autorizados: %s comprobante(s), sólo lectura.", len(docs))

    rows: list[AuditRow] = []
    for doc in docs:
        label = f"{int(doc['punto_de_venta']):04d}-{int(doc['number']):08d}"
        found: dict
        if doc.get("ambiente") not in _AMBIENTES or not doc.get("emisor_cuit"):
            found = {"result": NO_AUDITABLE}
        else:
            try:
                request = _cae_request(doc)
                # NUNCA reconcile_submitted: ésa es la del relay.
                rec = await adapter.consultar_comprobante(request, number=int(doc["number"]))
                found = _evaluar(doc, request, rec)
            except Exception as exc:
                logger.warning("auditoría: %s sin consultar (%s).", label, type(exc).__name__)
                found = {"result": SIN_CONSULTAR}
        row = AuditRow(
            doc_id=str(doc["id"]),
            comprobante=label,
            comprobante_type=doc["comprobante_type"],
            ambiente=doc.get("ambiente"),
            **found,
        )
        if row.result != COINCIDE:
            logger.warning(
                "auditoría: %s -> %s (difieren: %s; sin comprobar: %s)", label, row.result,
                ", ".join(row.differing) or "-", ", ".join(row.unverifiable) or "-",
            )
        rows.append(row)
    return rows


def evidence_summary(rows: list[AuditRow]) -> str:
    """Lo único que puede ir a un repositorio público: conteos y nombres de campo."""
    lines = ["Auditoría de comprobantes autorizados (sólo lectura)", f"Comprobantes: {len(rows)}"]

    def bloque(titulo: str, conteo: Counter) -> None:
        if conteo:
            lines.append(titulo)
            lines.extend(f"  {clave}: {cantidad}" for clave, cantidad in sorted(conteo.items()))

    resultados = Counter(row.result for row in rows)
    lines.append("Resultados")
    lines.extend(f"  {resultado}: {resultados[resultado]}" for resultado in RESULTADOS)
    bloque("Por tipo y ambiente", Counter(
        f"{row.comprobante_type} / {row.ambiente or 'sin ambiente'}" for row in rows))
    bloque("Campos que difieren", Counter(name for row in rows for name in row.differing))
    bloque("Campos sin comprobar", Counter(name for row in rows for name in row.unverifiable))

    informados = [row for row in rows if row.arca_informo]
    lines.append(f"Campos que informó ARCA (sobre {len(informados)} comprobante(s))")
    for name in ARCA_FIELDS.values():
        leidos = sum(name in row.present for row in informados)
        ilegibles = sum(name in row.unreadable for row in informados)
        detalle = f", {ilegibles} ilegible" if ilegibles else ""
        lines.append(f"  {name}: {leidos} de {len(informados)}{detalle}")
    bloque("Forma de FchProceso", Counter(
        row.fch_proceso_shape for row in informados if row.fch_proceso_shape))
    return "\n".join(lines) + "\n"
