"""Reproducción con el adaptador REAL: qué pasa después de un rechazo 10016.

Change `reconciliacion-verifica-comprobante` (propose, 2026-12-31). NO es un test
del proyecto ni código de producto: es un arnés de evidencia. Usa el
`WSFEAdapter` y el `CAERelayProcessor` reales de `main`; lo único falso es el
cliente SOAP (respuestas enlatadas), el ticket de WSAA y el repositorio (en
memoria). No habla con ARCA ni con ninguna base. Todos los datos son sintéticos.

Cómo se corre (desde la raíz del repo, con el intérprete del backend):

    PYTHONPATH=. AUTH_ALLOW_HS256_FALLBACK=true python <este archivo>

Qué responde: ¿por cuál de los dos caminos entra un 10016?

  Forma A — la del ejemplo del manual de WSFEv1: `FECAEDetResponse` con
    `Resultado = 'R'` y el código dentro de `Observaciones`. El adaptador la
    devuelve como un rechazo común. Como la marca previa ya se escribió, el
    relay reintenta con la marca puesta y el tick siguiente reconcilia.

  Forma B — el mismo código informado sólo en `Errors`, sin `FeDetResp`. El
    adaptador no puede interpretar la respuesta de un envío que ya salió y el
    documento se congela en el acto: nunca llega a la reconciliación.

Salida esperada HOY: en la forma A el documento termina `authorized` con el CAE
del comprobante que el otro sistema autorizó en ese número.
"""
from __future__ import annotations

import asyncio
import datetime
import logging
from decimal import Decimal
from types import SimpleNamespace as ns
from unittest.mock import AsyncMock, MagicMock, patch

from backend.services.fiscal import wsfe_adapter
from backend.services.fiscal.cae_relay_processor import CAERelayProcessor

logging.disable(logging.CRITICAL)  # el arnés imprime su propio relato

TOTAL_LOCAL = Decimal("1500.00")
TOTAL_AJENO = 9999.0
CAE_AJENO = "70000000000001"


class RepoEnMemoria:
    """Las RPCs del relay, reducidas a su efecto sobre UNA fila."""

    def __init__(self, doc: dict) -> None:
        self.doc = doc

    async def mark_submit_started(self, doc_id, arca_requested_number):
        self.doc.update(
            cae_submit_started_at=datetime.datetime.now(datetime.timezone.utc),
            arca_requested_number=arca_requested_number,
        )

    async def update_retry(self, doc_id, attempts, next_attempt_at, last_error):
        self.doc.update(attempts=attempts, last_error=last_error)

    async def update_authorized(self, doc_id, cae, number, **_):
        self.doc.update(status="authorized", cae=cae, number=number)
        return True

    async def freeze_unconfirmed(self, doc_id, arca_requested_number, detail):
        self.doc.update(
            cae_submit_unconfirmed_at=datetime.datetime.now(datetime.timezone.utc),
            last_error=detail,
        )

    async def clear_submit_mark(self, doc_id, detail):
        self.doc.update(cae_submit_started_at=None, arca_requested_number=None)
        return True

    async def update_rejected(self, doc_id, last_error):
        self.doc.update(status="rejected", last_error=last_error)


def doc_local() -> dict:
    # `ambiente = produccion` para que el guard del relay acepte al adaptador
    # real (es una allow-list por tipo de adaptador). No sale nada a la red.
    return {
        "id": "dddddddd-dddd-dddd-dddd-dddddddddddd",
        "account_id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
        "comprobante_type": "factura_c", "punto_de_venta": 3, "number": 7,
        "total": TOTAL_LOCAL, "status": "pending_cae", "cae": None, "attempts": 0,
        "last_error": None, "cuit": "20123456789", "ambiente": "produccion",
        "cae_submit_started_at": None, "cae_submit_unconfirmed_at": None,
        "arca_requested_number": None,
    }


# ── Respuestas enlatadas de ARCA ─────────────────────────────────────────────
ULTIMO_AUTORIZADO = ns(CbteNro=6, Errors=None)          # nuestro envío pide el 7

RECHAZO_EN_EL_DETALLE = ns(                             # forma A (la del manual)
    Errors=None,
    FeDetResp=ns(FECAEDetResponse=[ns(
        Resultado="R", CAE="", CAEFchVto="",
        Observaciones=ns(Obs=[ns(Code=10016, Msg="no coincide con el proximo a autorizar")]),
    )]),
)
RECHAZO_SOLO_EN_ERRORS = ns(                            # forma B
    Errors=ns(Err=[ns(Code=10016, Msg="no coincide con el proximo a autorizar")]),
    FeDetResp=None,
)
COMPROBANTE_AJENO_EN_EL_7 = ns(                         # lo que devuelve FECompConsultar
    Errors=None,
    ResultGet=ns(
        Resultado="A", CodAutorizacion=CAE_AJENO, FchVto="20270110", CbteDesde=7,
        CbteFch="20261231", ImpTotal=TOTAL_AJENO, DocTipo=80, DocNro=30000000007,
        Observaciones=None,
    ),
)


async def correr(titulo: str, respuesta_del_envio) -> None:
    doc = doc_local()
    repo = RepoEnMemoria(doc)

    soap = MagicMock()
    soap.FECompUltimoAutorizado.return_value = ULTIMO_AUTORIZADO
    soap.FECAESolicitar.return_value = respuesta_del_envio
    soap.FECompConsultar.return_value = COMPROBANTE_AJENO_EN_EL_7

    adaptador = wsfe_adapter.WSFEAdapter(platform_provider=MagicMock())
    with patch.object(adaptador, "_get_wsaa_token", AsyncMock(return_value=("token", "sign"))), \
         patch.object(wsfe_adapter, "_build_zeep_client", return_value=ns(service=soap)):
        relay = CAERelayProcessor(adaptador, repo)

        await relay.process_document(dict(doc))          # tick 1: marca, envía, ARCA rechaza
        print(f"\n== {titulo} ==")
        print(
            f"  Tick 1: estado {doc['status']}, marca puesta: "
            f"{'sí' if doc['cae_submit_started_at'] is not None else 'no'}, congelado: "
            f"{'sí' if doc['cae_submit_unconfirmed_at'] is not None else 'no'}"
        )
        print(f"          detalle: {str(doc['last_error'])[:70]}")

        if doc["cae_submit_unconfirmed_at"] is not None:
            print("  Tick 2: no hay — un congelado no se vuelve a reclamar")
            return

        await relay.process_document(dict(doc))          # tick 2: reconcilia
        print(
            f"  Tick 2: estado {doc['status']}, CAE {doc['cae']}, "
            f"envíos de FECAESolicitar: {soap.FECAESolicitar.call_count}"
        )
        print(f"          total local {TOTAL_LOCAL} (receptor sin identificar) — "
              f"total en ARCA {TOTAL_AJENO:.2f} (DocTipo 80)")
        adopto = doc["status"] == "authorized" and doc["cae"] == CAE_AJENO
        print("  RESULTADO: " + ("ADOPTÓ EL CAE DE UN COMPROBANTE AJENO" if adopto
                                 else "no adoptó un comprobante ajeno"))


async def main() -> None:
    print("Reproducción con WSFEAdapter y CAERelayProcessor reales (SOAP enlatado, repositorio en memoria)")
    await correr("Forma A: 10016 en FECAEDetResponse.Observaciones, Resultado = R", RECHAZO_EN_EL_DETALLE)
    await correr("Forma B: 10016 sólo en Errors, sin FeDetResp", RECHAZO_SOLO_EN_ERRORS)


if __name__ == "__main__":
    asyncio.run(main())
