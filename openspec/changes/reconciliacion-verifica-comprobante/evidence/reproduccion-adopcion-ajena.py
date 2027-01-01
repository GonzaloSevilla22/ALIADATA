"""Reproducción: la reconciliación del relay adopta el CAE de un comprobante ajeno.

Change `reconciliacion-verifica-comprobante` (propose, 2026-12-31). NO es un test
del proyecto ni código de producto: es un arnés de evidencia que ejercita el
`CAERelayProcessor` REAL de `main` con un adaptador y un repositorio falsos, en
memoria. No habla con ARCA ni con ninguna base. Todos los datos son sintéticos.

Cómo se corre (desde la raíz del repo, con el intérprete del backend):

    PYTHONPATH=. AUTH_ALLOW_HS256_FALLBACK=true python <este archivo>

Qué demuestra, sobre el código vigente:

  Escenario 1 — carrera perdida en un punto de venta compartido. Otro sistema
    toma el número entre nuestro `FECompUltimoAutorizado` y nuestro
    `FECAESolicitar`. ARCA rechaza NUESTRO pedido de forma explícita (10016).
    Como la marca previa ya está escrita, el relay reintenta por la
    reconciliación, encuentra ese número autorizado (el del otro) y lo adopta.

  Escenario 2 — el proceso murió después de marcar y el envío nunca llegó;
    antes de la reconciliación otro sistema usó ese número.

  Control — el comprobante que ARCA tiene en ese número ES el nuestro. El relay
    hace exactamente lo mismo que en 1 y 2: hoy no tiene con qué distinguirlos,
    porque `ReconcileResponse` no trae importes ni receptor.

Salida esperada HOY: en los tres casos el documento local queda `authorized`
con el CAE que ARCA tenga en ese número. Después del change, 1 y 2 no deben
terminar `authorized`; el control sí.
"""
from __future__ import annotations

import asyncio
import datetime
import logging
from dataclasses import dataclass
from decimal import Decimal

from backend.services.fiscal.cae_relay_processor import CAERelayProcessor
from backend.services.fiscal.fiscal_document_port import (
    CAERequest,
    CAEResponse,
    FiscalDocumentPort,
    ReconcileResponse,
)

logging.disable(logging.CRITICAL)  # el arnés imprime su propio relato

DOC_ID = "dddddddd-dddd-dddd-dddd-dddddddddddd"
HOY = datetime.date(2026, 12, 31)


@dataclass(frozen=True)
class ComprobanteEnArca:
    """Lo que ARCA tiene guardado en un número (datos sintéticos)."""

    cae: str
    total: Decimal
    doc_tipo: int
    doc_nro: int
    emisor: str  # quién lo emitió, sólo para el relato del arnés


class ArcaFalsa:
    """Registro en memoria de un (punto de venta, tipo de comprobante)."""

    def __init__(self, ultimo: int) -> None:
        self.comprobantes: dict[int, ComprobanteEnArca] = {}
        self.ultimo = ultimo

    def autorizar(self, numero: int, cbte: ComprobanteEnArca) -> None:
        assert numero == self.ultimo + 1, "ARCA numera sin huecos"
        self.comprobantes[numero] = cbte
        self.ultimo = numero


class RepoEnMemoria:
    """Las RPCs del relay, reducidas a su efecto sobre UNA fila."""

    def __init__(self, doc: dict) -> None:
        self.doc = doc

    def claim(self) -> dict | None:
        d = self.doc
        if d["status"] != "pending_cae" or d["cae_submit_unconfirmed_at"] is not None:
            return None
        return dict(d)

    async def mark_submit_started(self, doc_id, arca_requested_number):
        assert self.doc["cae_submit_started_at"] is None, "marca viva: hay que reconciliar"
        self.doc["cae_submit_started_at"] = datetime.datetime.now(datetime.timezone.utc)
        self.doc["arca_requested_number"] = arca_requested_number

    async def update_retry(self, doc_id, attempts, next_attempt_at, last_error):
        self.doc.update(attempts=attempts, next_attempt_at=next_attempt_at, last_error=last_error)

    async def update_authorized(self, doc_id, cae, cae_due_date, number, fecha_comprobante, **_):
        self.doc.update(status="authorized", cae=cae, cae_due_date=cae_due_date, number=number)
        return True

    async def update_rejected(self, doc_id, last_error):
        self.doc.update(status="rejected", last_error=last_error)

    async def freeze_unconfirmed(self, doc_id, arca_requested_number, detail):
        self.doc.update(
            cae_submit_unconfirmed_at=datetime.datetime.now(datetime.timezone.utc),
            last_error=detail,
        )

    async def clear_submit_mark(self, doc_id, detail):
        self.doc.update(
            cae_submit_started_at=None, arca_requested_number=None,
            attempts=self.doc["attempts"] + 1, last_error=detail,
        )
        return True


class AdaptadorFalso(FiscalDocumentPort):
    """Se comporta como el adaptador real frente a una ARCA en memoria.

    `otro_sistema_gana` simula la carrera: entre nuestra lectura del último
    número y nuestro envío, el otro sistema autoriza ese mismo número.
    """

    def __init__(self, arca: ArcaFalsa, otro_sistema_gana: ComprobanteEnArca | None = None) -> None:
        self._arca = arca
        self._otro = otro_sistema_gana
        self.envios = 0

    async def request_cae(self, invoice_data: CAERequest) -> CAEResponse:
        numero = self._arca.ultimo + 1                      # FECompUltimoAutorizado + 1
        await invoice_data.on_submit_start(numero)          # la marca previa (R1)
        self.envios += 1
        if self._otro is not None:
            self._arca.autorizar(numero, self._otro)        # el otro llegó primero
            return CAEResponse(                             # ARCA: Resultado='R', 10016
                cae=None, cae_due_date=None, is_approved=False, error_code="10016",
                error_detail="El numero o fecha del comprobante no se corresponde con el proximo a autorizar",
            )
        raise AssertionError("el arnés sólo simula el envío rechazado")

    async def reconcile_submitted(self, invoice_data: CAERequest, requested_number: int) -> ReconcileResponse:
        cbte = self._arca.comprobantes.get(requested_number)  # FECompConsultar
        if cbte is None:
            return ReconcileResponse(outcome="not_found", ultimo_autorizado=self._arca.ultimo, error_code="602")
        return ReconcileResponse(
            outcome="authorized", cae=cbte.cae, cae_due_date=HOY + datetime.timedelta(days=10),
            number=requested_number, fecha_comprobante=HOY,
        )


def doc_local(**overrides) -> dict:
    base = {
        "id": DOC_ID, "account_id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
        "comprobante_type": "factura_c", "punto_de_venta": 3, "number": 7,
        "total": Decimal("1500.00"), "status": "pending_cae", "cae": None,
        "cae_due_date": None, "attempts": 0, "next_attempt_at": None, "last_error": None,
        "cuit": "20123456789", "ambiente": "homologacion",
        "receptor_doc_tipo": None, "receptor_doc_nro": None, "receptor_iva_condition": None,
        "cae_submit_unconfirmed_at": None, "arca_requested_number": None,
        "cae_submit_started_at": None,
    }
    base.update(overrides)
    return base


def relato(titulo: str, repo: RepoEnMemoria, arca: ArcaFalsa, adaptador: AdaptadorFalso) -> bool:
    d = repo.doc
    en_arca = arca.comprobantes.get(d.get("number"))
    print(f"\n== {titulo} ==")
    print(f"  Documento local: total {d['total']}, receptor sin identificar (DocTipo 99)")
    print(f"  Envíos de FECAESolicitar hechos por el relay: {adaptador.envios}")
    print(f"  Estado final del documento: {d['status']}, número {d['number']}, CAE {d['cae']}")
    if d["cae_submit_unconfirmed_at"] is not None:
        print(f"  Congelado. Detalle: {d['last_error']}")
    if en_arca is not None:
        print(
            f"  En ARCA, el número {d['number']} es de: {en_arca.emisor} — total {en_arca.total}, "
            f"DocTipo {en_arca.doc_tipo}, CAE {en_arca.cae}"
        )
    adopto_ajeno = (
        d["status"] == "authorized" and en_arca is not None and en_arca.emisor != "esta app"
    )
    print(
        "  RESULTADO: "
        + ("ADOPTÓ EL CAE DE UN COMPROBANTE AJENO (importe y receptor distintos)" if adopto_ajeno
           else "no adoptó un comprobante ajeno")
    )
    return adopto_ajeno


AJENO = ComprobanteEnArca(
    cae="70000000000001", total=Decimal("9999.00"), doc_tipo=80, doc_nro=30000000007,
    emisor="otro sistema",
)
PROPIO = ComprobanteEnArca(
    cae="70000000000002", total=Decimal("1500.00"), doc_tipo=99, doc_nro=0, emisor="esta app",
)


async def escenario_1() -> bool:
    arca = ArcaFalsa(ultimo=6)
    repo = RepoEnMemoria(doc_local())
    adaptador = AdaptadorFalso(arca, otro_sistema_gana=AJENO)
    relay = CAERelayProcessor(adaptador, repo, max_attempts=10)

    await relay.process_document(repo.claim())   # tick 1: marca, envía, ARCA rechaza (10016)
    assert repo.doc["status"] == "pending_cae" and repo.doc["cae_submit_started_at"] is not None
    assert repo.doc["last_error"].startswith("[10016]")
    await relay.process_document(repo.claim())   # tick 2: reconcilia
    return relato("Escenario 1: carrera perdida, rechazo explícito 10016", repo, arca, adaptador)


async def escenario_2() -> bool:
    arca = ArcaFalsa(ultimo=6)
    arca.autorizar(7, AJENO)                     # el otro sistema usó el 7 después
    repo = RepoEnMemoria(doc_local(              # marca de un tick cuyo proceso murió
        cae_submit_started_at=datetime.datetime.now(datetime.timezone.utc),
        arca_requested_number=7,
    ))
    adaptador = AdaptadorFalso(arca)
    await CAERelayProcessor(adaptador, repo, max_attempts=10).process_document(repo.claim())
    return relato("Escenario 2: el envío nunca llegó y otro sistema usó el número", repo, arca, adaptador)


async def control() -> bool:
    arca = ArcaFalsa(ultimo=6)
    arca.autorizar(7, PROPIO)                    # ARCA sí autorizó el nuestro
    repo = RepoEnMemoria(doc_local(
        cae_submit_started_at=datetime.datetime.now(datetime.timezone.utc),
        arca_requested_number=7,
    ))
    adaptador = AdaptadorFalso(arca)
    await CAERelayProcessor(adaptador, repo, max_attempts=10).process_document(repo.claim())
    return relato("Control: el comprobante de ARCA es el nuestro", repo, arca, adaptador)


async def main() -> None:
    print("Reproducción sobre el CAERelayProcessor vigente (adaptador y repositorio en memoria)")
    ajenos = [await escenario_1(), await escenario_2()]
    propio = await control()
    print("\nRESUMEN")
    print(f"  Escenarios con comprobante ajeno adoptado: {sum(ajenos)} de {len(ajenos)}")
    print(f"  Control (comprobante propio) adoptado como ajeno: {'sí' if propio else 'no'}")
    print(
        "  El relay hizo la misma secuencia de llamadas en los tres casos: "
        "ReconcileResponse no trae importes ni receptor."
    )


if __name__ == "__main__":
    asyncio.run(main())
