"""
C-27 v21-fiscal-profile — WSFEAdapter: adaptador real WSAA + WSFEv1.
v22-afip-delegation-billing — modelo de delegación: cert de plataforma (no per-account).

Implementa FiscalDocumentPort contra los web services de AFIP/ARCA.
Resuelve el ambiente (homologacion|produccion) desde el perfil de la cuenta (D2).

v22 CAMBIO DE AUTENTICACIÓN (governance CRÍTICO):
  (D17: hay un juego de credenciales por ambiente y se elige SÓLO por
  `CAERequest.ambiente`, sin fallback).
  En el modelo de delegación, el adapter autentica WSAA con el certificado del
  REPRESENTANTE de la plataforma (PlatformCredentialProvider), no con el cert
  per-account del bucket afip-certs. El TA del representante es compartido entre
  todos los CUIT representados para un ambiente dado (D5, D3).

  En cada FECAESolicitar/FECompUltimoAutorizado:
    Auth.Token / Auth.Sign = del TA del representante
    Auth.Cuit = CUIT del emisor/representado (de CAERequest.cuit_emisor)

  El mapping de Auth.Cuit ya estaba correcto en C-31; solo cambia la fuente del cert.

Dependencia: zeep (SOAP client). Import lazy — el módulo y WSFEStubAdapter funcionan
sin zeep. El ImportError solo se levanta si se llama al path real (_get_wsaa_token).

Design refs: D3 (cert plataforma), D4 (port/adapter ACL), D5 (cache TA plataforma),
             D7 (retiro del cert per-account), OQ-3 (env vars Render).

v31-wsaa-ticket-cache: el TA se reutiliza mientras dure (vigencia en
`_get_wsaa_token`). La caché nunca cambia el resultado de un comprobante: ante
600/601 con un TA guardado se renueva una sola vez y SÓLO en consultas, nunca en
`FECAESolicitar`.
"""
from __future__ import annotations

import base64
import datetime
import logging
import time
from decimal import Decimal
from typing import TYPE_CHECKING

from backend.core.timezone import today_in_argentina
from backend.services.fiscal.arca_rejection import (
    is_definitive_rejection,
    is_explicit_rejection,
)
from backend.services.fiscal.comprobante import COMPROBANTE_AFIP_CODE, resolve_receptor_doc
from backend.services.fiscal.declared_voucher import (
    CBTE_CON_IVA,
    alic_iva,
    cbte_tipo_arca,
    declared_voucher,
    iva_discriminado,
    receptor_condition_id,
)
from backend.services.fiscal.receptor_condition import RECEPTOR_CONDITIONS
from backend.services.fiscal.fiscal_document_port import (
    ARCA_FIELDS,
    ArcaComprobante,
    ArcaObservacion,
    CAERequest,
    CAEResponse,
    FiscalDocumentPort,
    IvaRateAmount,
    ReconcileResponse,
)
from backend.services.fiscal.platform_credential_provider import PlatformCredentialMissingError
from backend.services.fiscal.ticket_cache_port import TicketCache, WsaaTicket

if TYPE_CHECKING:
    from backend.services.fiscal.platform_credential_provider import PlatformCredentialProvider

logger = logging.getLogger(__name__)

# URLs de AFIP/ARCA (ambiente resuelto desde el perfil)
# C-31: corregido .gov.ar → .gob.ar (typo de C-27; sin este fix el E2E real falla)
_WSAA_URLS = {
    "homologacion": "https://wsaahomo.afip.gob.ar/ws/services/LoginCms?WSDL",
    "produccion":   "https://wsaa.afip.gob.ar/ws/services/LoginCms?WSDL",
}
_WSFEV1_URLS = {
    "homologacion": "https://wswhomo.afip.gob.ar/wsfev1/service.asmx?WSDL",
    # NOTA: el WSFEv1 de PRODUCCIÓN sigue presentando un cert TLS válido SOLO para
    # `servicios1.afip.gov.ar` (CN + SAN .gov.ar). Apuntar a .gob.ar da
    # SSLCertVerificationError (hostname mismatch). El WSAA de prod sí migró a .gob.ar.
    "produccion":   "https://servicios1.afip.gov.ar/wsfev1/service.asmx?WSDL",
}


# fiscal-emision-segura (G4, endurecido en el red team B-1): cota temporal de
# la llamada SOAP, en segundos.
#
# El default de zeep es `operation_timeout=None`, es decir el POST de la
# operación va a `requests` SIN timeout y puede colgarse indefinidamente. El
# lease anti-doble-CAE de `rpc_fiscal_document_claim_pending`, en cambio, es fijo
# (5 minutos): sección crítica sin cota + candado con cota ⇒ pasados 5 minutos el
# cron puede re-reclamar el documento con el FECAESolicitar anterior todavía en
# vuelo y emitir una SEGUNDA factura real. Con la cota acá, el lease vuelve a
# dominar la sección crítica y recupera su propiedad de exclusión mutua.
#
# 45 s es MUY por debajo del lease y muy por encima de lo medido para un CAE real
# (~9 s). Si resultara corto, el síntoma es un congelamiento espurio: molesto,
# pero del lado seguro (nunca una segunda factura), y se afloja el valor.
_SOAP_OPERATION_TIMEOUT_SECONDS = 45

# BLOCKER B-1 (red team, 2026-09-22): `operation_timeout` acota el POST de la
# OPERACIÓN, pero `zeep.Transport` tiene un SEGUNDO timeout independiente para
# la CARGA del WSDL/XSD (`timeout`, default 300s — sin `cache=` cada llamada a
# `_build_zeep_client` vuelve a bajar el WSDL). Sin acotarlo también, esa parte
# se queda en 300s = EXACTAMENTE el lease: la "sección crítica sin cota" del
# comentario de arriba seguía existiendo, sólo que más angosta. Peor caso antes
# de FECAESolicitar (cache miss del TA): 2 builds de cliente (WSAA + WSFEv1,
# `timeout` c/u) + 3 llamadas SOAP (loginCms, FECompUltimoAutorizado,
# FECAESolicitar, `operation_timeout` c/u) = 2×20 + 3×45 = 175s, cómodamente
# bajo los 300s del lease (test_presupuesto_total_peor_caso_queda_bajo_el_lease
# lo fija como regresión: cualquier cambio futuro a estas dos constantes que
# rompa el presupuesto total falla el gate, no sólo "está seteado").
#
# v31-wsaa-ticket-cache (D10): con la caché del TA el peor caso pasa a ser un
# ticket rechazado y renovado — 2 builds + 4 operaciones (consulta, loginCms,
# consulta, FECAESolicitar) + 2 consultas de caché = 2×20 + 4×45 + 2×2 = 224s.
# `test_wsfe_ticket_policy.py` cuenta las llamadas reales de cada rama.
_SOAP_WSDL_LOAD_TIMEOUT_SECONDS = 20

# rechazo-arca-libera-numero (D3): tras un rechazo definitivo, el mismo envío
# consulta si el número existe (hasta 2 operaciones, 90 s). Sólo EMPIEZA si la
# invocación lleva esto o menos: 180 + 2×45 = 270 s, bajo el lease de 300 s.
# Más tarde se saltea y resuelve el tick siguiente.
_ABSENCE_CHECK_DEADLINE_SECONDS = 180

# v31-wsaa-ticket-cache (D6): vigencia del TA guardado. Por encima del margen se
# usa; entre el piso y el margen se intenta un ingreso y, si falla, se usa; del
# piso para abajo no se usa nunca. El piso (10 min) es mayor que el lease
# (300 s) y que el peor caso de una invocación.
_TICKET_REFRESH_MARGIN = datetime.timedelta(minutes=30)
_TICKET_FLOOR = datetime.timedelta(minutes=10)

# D7: códigos de WSFEv1 para «el TA no vale» (600) y «la CUIT representada no
# está en el token» (601).
_TICKET_REJECTED_CODES = frozenset({600, 601})

# Un token o sign real mide cientos de caracteres. No se redacta nada más corto
# que esto para no destrozar un mensaje de error con un reemplazo accidental.
_MIN_REDACTABLE_SECRET = 16


_SIN_DATO = object()


def _parse_cbte_fch(raw: object, *, fallback: datetime.date | None) -> datetime.date | None:
    """La `CbteFch` (AAAAMMDD) de una respuesta de ARCA, sin levantar NUNCA.

    factura-fiscal-imprimible (D5 + task 2.3). Tres casos, y no son el mismo:
      * ausente o vacía → `fallback` (en FECAESolicitar, la fecha que se
        ENVIÓ: ARCA autorizó el comprobante con esa fecha y el campo de la
        respuesta es su eco; en FECompConsultar el fallback es None, porque el
        envío original pudo ser de otro día);
      * legible → esa fecha (ARCA es la fuente de verdad, como con el número);
      * presente pero ilegible → None y un warning: no se inventa una fecha
        sobre una respuesta que no entendemos, y el comprobante cae en el
        backfill (OQ-9).
    No levanta a propósito: vive dentro del parseo de un `Resultado='A'`, donde
    cualquier excepción congelaría un documento con un CAE REAL por culpa de
    un dato que sólo sirve para imprimir.
    """
    if raw is _SIN_DATO or raw is None:
        return fallback
    text = str(raw).strip()
    if not text:
        return fallback
    try:
        if len(text) != 8 or not text.isdigit():
            raise ValueError(text)
        return datetime.datetime.strptime(text, "%Y%m%d").date()
    except ValueError:
        logger.warning(
            "WSFEAdapter: CbteFch ilegible en la respuesta de ARCA (%r); el "
            "comprobante se autoriza igual y queda sin fecha confirmada "
            "(fecha_comprobante NULL → backfill).",
            raw,
        )
        return None


def _parse_observaciones(det: object) -> list[ArcaObservacion] | None:
    """Las `Observaciones` de un comprobante de ARCA como código y mensaje (D16)."""
    return _parse_mensajes(det, "Observaciones", "Obs")


def _parse_mensajes(
    source: object, node_name: str, list_name: str,
) -> list[ArcaObservacion] | None:
    """`Observaciones.Obs` o `Errors.Err` como código y mensaje.

    Nunca levanta: vive dentro del parseo de un aprobado, donde una excepción
    congelaría un documento con un CAE real. Un elemento ilegible se descarta
    solo (perder los demás podría perder una 10234); una lista entera ilegible
    deja None. En los dos casos queda en el log.
    """
    try:
        node = getattr(source, node_name, None)
        if node is None:
            return None
        items = list(getattr(node, list_name))
    except Exception as exc:
        logger.warning(
            "WSFEAdapter: lista %s ilegible en la respuesta de ARCA (%s); se sigue "
            "sin ella.", node_name, type(exc).__name__,
        )
        return None

    parsed: list[ArcaObservacion] = []
    for item in items:
        try:
            # El NUL no entra en jsonb y haría fallar la escritura del CAE.
            message = str(item.Msg or "").replace("\x00", "")
            parsed.append({"code": int(item.Code), "message": message})
        except Exception as exc:
            logger.warning(
                "WSFEAdapter: elemento ilegible de %s descartado (%s).",
                node_name, type(exc).__name__,
            )
    return parsed or None


# ── reconciliacion-verifica-comprobante: ResultGet → ArcaComprobante ──────────
# Sólo traducción, sin decidir. Cada parser levanta ante lo que no entiende; el
# traductor lo convierte en "ilegible". Nada de esto escribe en el log: son los
# importes y el documento de un comprobante que puede ser de un tercero.

def _arca_decimal(raw: object) -> Decimal:
    value = Decimal(str(raw).strip())
    if not value.is_finite():
        raise ValueError("no finito")
    return value


def _arca_entero(raw: object) -> int:
    value = _arca_decimal(raw)
    if value != value.to_integral_value():
        raise ValueError("no entero")
    return int(value)


def _arca_texto(raw: object) -> str:
    if not isinstance(raw, str):
        raise TypeError("no es texto")
    return raw.strip()


def _arca_crudo(raw: object) -> str:
    """Sin interpretar (D9): texto o número tal como vino."""
    if not isinstance(raw, (str, int)):
        raise TypeError("forma desconocida")
    return str(raw).strip()


def _arca_iva(node: object) -> tuple[IvaRateAmount, ...] | None:
    """El desglose completo o nada: nunca a medias. Sin alícuotas = ausente."""
    items = node.AlicIva
    if items is None:
        return None
    return tuple(
        IvaRateAmount(_arca_entero(item.Id), _arca_decimal(item.BaseImp), _arca_decimal(item.Importe))
        for item in items
    ) or None


# Cómo se lee cada atributo de `ArcaComprobante`; el nombre de ARCA sale de
# `ARCA_FIELDS`. `cbte_fch` no está: la interpreta `_parse_cbte_fch`.
_ARCA_PARSERS = {
    "cbte_tipo": _arca_entero,
    "punto_de_venta": _arca_entero,
    "cbte_desde": _arca_entero,
    "concepto": _arca_entero,
    "doc_tipo": _arca_entero,
    "doc_nro": _arca_entero,
    "imp_total": _arca_decimal,
    "imp_tot_conc": _arca_decimal,
    "imp_neto": _arca_decimal,
    "imp_op_ex": _arca_decimal,
    "imp_iva": _arca_decimal,
    "imp_trib": _arca_decimal,
    "mon_id": _arca_texto,
    "mon_cotiz": _arca_decimal,
    "condicion_iva_receptor_id": _arca_entero,
    "emision_tipo": _arca_texto,
    "fch_proceso": _arca_crudo,
    "iva": _arca_iva,
}


def _parse_comprobante(det: object, *, cbte_fch: datetime.date | None) -> ArcaComprobante | None:
    """El contenido de un `ResultGet` en tipos de dominio, sin levantar NUNCA.

    `cbte_fch` es la fecha que ya interpretó `_parse_cbte_fch` (una sola regla
    de fecha). Vive dentro del parseo de un autorizado: una excepción acá
    costaría un CAE real.
    """
    try:
        valores: dict = {}
        ilegibles: set[str] = set()

        def leer(nombre: str) -> object:
            """El valor crudo, o None si no vino."""
            try:
                raw = getattr(det, nombre, None)
                if isinstance(raw, str) and not raw.strip():
                    return None
                return raw
            except Exception:
                ilegibles.add(nombre)
                return None

        for atributo, parser in _ARCA_PARSERS.items():
            nombre = ARCA_FIELDS[atributo]
            raw = leer(nombre)
            if raw is None:
                continue
            try:
                valores[atributo] = parser(raw)
            except Exception:
                ilegibles.add(nombre)

        if leer("CbteFch") is not None and cbte_fch is None:
            ilegibles.add("CbteFch")

        return ArcaComprobante(cbte_fch=cbte_fch, unreadable=frozenset(ilegibles), **valores)
    except Exception as exc:
        logger.warning(
            "WSFEAdapter: el comprobante de la consulta no se pudo traducir (%s); "
            "queda sin informar.", type(exc).__name__,
        )
        return None


class WSFEUltimoAutorizadoIlegibleError(Exception):
    """`FECompUltimoAutorizado` no AFIRMÓ un último número autorizado.

    BLOCKER 1 del segundo red team de fiscal-riesgos-residuales (2026-09-22).
    Antes, una respuesta sin `CbteNro` legible se resolvía con `return 0`, y ese
    `0` no es un dato: es una afirmación fabricada ("ARCA no autorizó nada en
    este punto de venta"). En el cross-check del 602 esa afirmación es la que
    habilita re-emitir, y como el número pedido siempre es ≥ 1, un `0`
    fabricado hacía pasar el cross-check SIEMPRE.

    Levantar es lo seguro en los DOS usos:
      * en `reconcile_submitted`, cae en el `except` que ya existe y produce
        `unknown` → la marca se conserva y no se emite nada;
      * en `_call_wsfe`, cae ANTES del hook que escribe la marca y antes del
        `FECAESolicitar` → no sale un byte y es un retry normal.

    `codes` lleva los códigos de `Errors` (v31-wsaa-ticket-cache: 600 y 601
    habilitan renovar el TA y repetir la consulta).
    """

    def __init__(self, message: str, codes: list[int] | tuple[int, ...] = ()) -> None:
        super().__init__(message)
        self.codes = tuple(codes)


class _TicketSession:
    """Estado del TA durante UNA invocación (un pedido de CAE o una consulta).

    Sostiene las dos cotas de D7: a lo sumo un `loginCms` por invocación, y
    renovación sólo de un TA que vino de la caché. Guarda además los valores
    vistos para sacarlos de todo mensaje que salga del adapter (D12).
    """

    def __init__(self) -> None:
        self.from_cache = False
        self.login_attempted = False
        self._secrets: set[str] = set()
        # Cuándo empezó la invocación, para el plazo de la verificación.
        self.started = time.monotonic()

    def elapsed(self) -> float:
        return time.monotonic() - self.started

    def remember(self, *secrets: object) -> None:
        self._secrets.update(
            s for s in secrets if isinstance(s, str) and len(s) >= _MIN_REDACTABLE_SECRET
        )

    def redact(self, text: object) -> str:
        clean = str(text)
        for secret in self._secrets:
            clean = clean.replace(secret, "[ticket]")
        return clean


def _ticket_usable(ticket: WsaaTicket | None) -> bool:
    return ticket is not None and _ticket_remaining(ticket) > _TICKET_FLOOR


def _ticket_remaining(ticket: WsaaTicket) -> datetime.timedelta:
    return ticket.expires_at - datetime.datetime.now(datetime.timezone.utc)


def _relation_count(token: str) -> int | None:
    """Cantidad de CUIT relacionados que declara el token, o None si no se lee.

    Sólo para el rastro del ingreso (D12): la autoridad sobre una delegación es
    ARCA, no este XML.
    """
    try:
        import xml.etree.ElementTree as ET

        relations = ET.fromstring(base64.b64decode(token, validate=True)).find(".//relations")
        return None if relations is None else len(relations.findall("relation"))
    except Exception:
        return None


def _ticket_rejected(resp: object) -> bool:
    """¿La respuesta rechaza el TA? Un nodo ilegible no es una afirmación."""
    try:
        return bool(_TICKET_REJECTED_CODES.intersection(_wsfe_error_codes(resp)))
    except Exception:
        return False


def _wsfe_error_codes(resp) -> list[int]:
    """Códigos de `Errors.Err` de una respuesta de WSFEv1 (lista vacía = sin errores).

    Es así como WSFEv1 reporta token vencido, punto de venta inexistente y el
    602: devuelve la respuesta "bien" y pone el detalle en el CUERPO. Ignorar
    este nodo es la mitad del BLOCKER 1 — `FECompUltimoAutorizado` llegaba con
    `CbteNro=0` + `Errors` poblado y se leía como un cero legítimo.

    Raises:
        ValueError / TypeError / AttributeError: el nodo existe pero no se
            puede interpretar. Los dos callers lo tratan como "no se sabe nada"
            (nunca como "no hay errores"): `reconcile_submitted` devuelve
            `RECONCILE_ERRORS_ILEGIBLES` y `_ultimo_autorizado` levanta.
    """
    errors_node = getattr(resp, "Errors", None)
    if errors_node is None:
        return []
    err_list = getattr(errors_node, "Err", None)
    if err_list is None:
        return []
    return [int(e.Code) for e in err_list]


class WSFESubmitInFlightError(Exception):
    """El FECAESolicitar SALIÓ y su resultado NUNCA se confirmó.

    fiscal-emision-segura (G4). Es la distinción que le falta al `except
    Exception` genérico de `request_cae`: un fallo ANTES del envío es un error
    normal y reintentable; un fallo EN o DESPUÉS del envío significa que ARCA
    PUEDE haber autorizado el comprobante sin que nosotros lo sepamos. En ese
    caso reintentar pide `FECompUltimoAutorizado+1` —que ya avanzó— y emite una
    segunda factura real por el camino feliz del backoff, sin ninguna excepción
    visible.

    Lleva el `cbte_numero` que se le pidió a ARCA: es el único dato con el que un
    humano puede consultar en ARCA si la factura existe.
    """

    def __init__(self, cbte_numero: int, detail: str) -> None:
        super().__init__(detail)
        self.cbte_numero = cbte_numero
        self.detail = detail


def _submit_outcome_is_unambiguous(exc: BaseException) -> bool:
    """¿Se puede DEMOSTRAR qué pasó con este `FECAESolicitar`?

    fiscal-emision-segura (G4) / B2-1 (segundo red team, 2026-09-22). La regla
    dentro del bloque que envuelve `FECAESolicitar` es **congelar por defecto**:
    la asimetría del dominio manda. Congelar de más cuesta trabajo manual;
    congelar de menos emite una SEGUNDA factura real contra ARCA.

    Esta función es la única exención, y sólo admite lo que es demostrable:

    (a) `TypeError`/`ValueError` que NO sean `requests.exceptions.RequestException`
        — zeep falló serializando el envelope y no salió un byte. La condición
        negativa no es cosmética: `requests.exceptions.InvalidHeader`,
        `MissingSchema` e `InvalidURL` heredan de `ValueError` **y** de
        `RequestException`; nacen del transporte y no se pueden declarar
        pre-submit.
    (b) `zeep.exceptions.Fault` — ARCA respondió a nivel de aplicación (un TA
        vencido, un rechazo de delegación). Hay respuesta: no hay ambigüedad, y
        el camino de Fault de `request_cae` ya sabe clasificarlo.
    (c) `requests.exceptions.ConnectTimeout` — la conexión TCP nunca llegó a
        establecerse, así que tampoco salió un byte.

    Todo lo demás congela, incluido lo que zeep levanta DESPUÉS del POST:
    `TransportError` (un 502/504 sin cuerpo de un gateway delante de ARCA),
    `XMLSyntaxError`/`XMLParseError` (una página HTML de error en vez del
    envelope), `ContentDecodingError`, `HTTPError`, y cualquier excepción opaca
    que no sepamos ubicar.
    """
    try:
        import requests
        import zeep.exceptions
    except ImportError:
        # Sin las librerías no se puede clasificar nada, y "no se puede
        # clasificar" es exactamente el caso que congela. Fail-closed: la
        # alternativa sería que esta función explote DENTRO del except del
        # submit y se lleve puesta la WSFESubmitInFlightError, volviendo el
        # documento reintentable.
        return False

    # (b) ARCA respondió — el resultado se conoce aunque sea un rechazo.
    if isinstance(exc, zeep.exceptions.Fault):
        return True

    # (c) Nunca se estableció la conexión: no salió un byte.
    if isinstance(exc, requests.exceptions.ConnectTimeout):
        return True

    # (a) Serialización de zeep — ojo con las que también son RequestException.
    if isinstance(exc, (TypeError, ValueError)) and not isinstance(
        exc, requests.exceptions.RequestException
    ):
        return True

    return False


def _afip_ssl_context():
    """SSLContext para los web services de AFIP.

    El server de PRODUCCIÓN (servicios1.afip.gov.ar) negocia una clave
    Diffie-Hellman corta que OpenSSL moderno rechaza (DH_KEY_TOO_SMALL). Bajamos
    el security level a 1 para tolerar ese handshake, SIN desactivar la
    verificación del certificado: hostname y CA se siguen validando.
    """
    import ssl

    ctx = ssl.create_default_context()
    ctx.check_hostname = True
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.set_ciphers("DEFAULT@SECLEVEL=1")
    return ctx


def _build_zeep_client(url: str):
    """Cliente zeep con el SSLContext tolerante de AFIP (ver _afip_ssl_context).

    Necesario para producción: sin el security level bajado, el handshake TLS
    con servicios1.afip.gov.ar falla con DH_KEY_TOO_SMALL. Homologación no lo
    necesita, pero usar el mismo client para ambos ambientes es inocuo.
    """
    import zeep
    import requests
    from requests.adapters import HTTPAdapter
    from urllib3.poolmanager import PoolManager

    class _AfipTLSAdapter(HTTPAdapter):
        def init_poolmanager(self, connections, maxsize, block=False, **kwargs):
            self.poolmanager = PoolManager(
                num_pools=connections,
                maxsize=maxsize,
                block=block,
                ssl_context=_afip_ssl_context(),
            )

    session = requests.Session()
    session.mount("https://", _AfipTLSAdapter())
    # G4/B-1: operation_timeout acota el POST de la operación; timeout acota
    # la CARGA del WSDL/XSD (default de zeep: 300s si no se pasa nada — ver
    # las constantes arriba para el presupuesto total contra el lease).
    return zeep.Client(
        url,
        transport=zeep.Transport(
            session=session,
            timeout=_SOAP_WSDL_LOAD_TIMEOUT_SECONDS,
            operation_timeout=_SOAP_OPERATION_TIMEOUT_SECONDS,
        ),
    )


# Mapping de comprobante_type a codigo AFIP (CbteTipo). factura-fiscal-imprimible:
# la tabla vive en `comprobante.py`, compartida con la factura impresa y su QR
# (nunca copiada); este alias conserva el nombre que usa el adapter.
_COMPROBANTE_AFIP_CODE = COMPROBANTE_AFIP_CODE

# Mapping receptor_iva_condition -> CondicionIVAReceptorId (RG 5616/2024).
# consumidor_final=5 confirmado por E2E homologacion (CAE 86250464989491).
# AUSENCIA del campo provoca Code 10246 en ARCA -> el adapter falla explicitamente.
# receptor-condiciones-iva-restantes: sale del catálogo único.
_CONDICION_IVA_RECEPTOR_ID: dict[str, int] = {
    code: condition.afip_id for code, condition in RECEPTOR_CONDITIONS.items()
}

# reconciliacion-verifica-comprobante (D6): lo que se declara a ARCA se define en
# `declared_voucher.py`, compartido con la comparación. Estos alias conservan los
# nombres que usan el adapter y la sonda de homologación.
_CBTE_CON_IVA = CBTE_CON_IVA
_cbte_tipo = cbte_tipo_arca
_iva_discriminado = iva_discriminado


class WSFEAdapter(FiscalDocumentPort):
    """Adaptador real WSAA + WSFEv1 para obtener el CAE de AFIP/ARCA.

    El ambiente (homologacion|produccion) se resuelve desde invoice_data.ambiente
    (que proviene de fiscal_profiles.ambiente de la cuenta), no de una env var global (D2).

    v22 — Modelo de delegación:
      El cert/key para firmar la TRA de WSAA proviene del PlatformCredentialProvider
      (cert del representante de la plataforma), no del bucket afip-certs per-account.
      La cache del TA se keyea por (representante_cuit + ambiente), compartida entre
      todos los CUIT representados para un ambiente dado (D5).

    Para inyectar en tests: mockear _get_wsaa_token y _call_wsfe, o inyectar
    un PlatformCredentialProvider mock.
    """

    def __init__(
        self,
        platform_provider: "PlatformCredentialProvider | None" = None,
        ticket_cache: TicketCache | None = None,
        # Backward-compat: supabase_service_client ya no se usa para el cert;
        # se mantiene el param para no romper llamadas legacy en tests de C-27/C-31.
        supabase_service_client=None,
    ):
        """
        Args:
            platform_provider: PlatformCredentialProvider con el cert/key/CUIT
                del representante de la plataforma (v22). Si es None, _get_wsaa_token
                falla (runtime error). Inyectar desde la factory o tests.
            ticket_cache: puerto de cache del TA de WSAA (D5). Si es None, cada llamada
                hace un loginCms nuevo (sin cache). En producción lo arma la factory
                (`build_cae_adapter_from_settings`) con PlatformPostgresTicketCache.
            supabase_service_client: (backward-compat, ignorado en v22 para el cert).
                Sigue aceptándose para no romper tests legacy de C-27/C-31. No se usa
                para leer el cert en el flujo de delegación.
        """
        self._platform_provider = platform_provider
        self._ticket_cache = ticket_cache
        # Backward-compat storage (no se usa para cert en v22, solo para legacy tests)
        self._service_client = supabase_service_client

    # Palabras clave de AFIP/WSAA que indican que el representante NO está autorizado
    # para representar al CUIT emisor. En homologación y producción el texto puede
    # variar; los patrones son defensivos (case-insensitive matcheado en code).
    _DELEGATION_ERROR_PATTERNS = (
        "no está autorizado a actuar en nombre",
        "no autorizado a representar",
        "no habilitado para representar",
        "certificado no está habilitado para representar",
        "representante no autorizado",
        "auth-token-rejected",      # simulación en tests / algunos errores WSAA
        "el representante",         # fragmento común en mensajes WSAA de delegación
    )

    def _is_delegation_error(self, exc: Exception) -> bool:
        """Determina si la excepción corresponde a un error de delegación no autorizada.

        Distingue el error de "representante no autorizado" del rechazo por datos
        (Code 10246 — CondicionIVAReceptorId, Code 10016 — número, etc.).
        """
        msg = str(exc).lower()
        return any(pattern.lower() in msg for pattern in self._DELEGATION_ERROR_PATTERNS)

    def _resolve_receptor_doc(self, invoice_data: CAERequest) -> tuple[int, int]:
        """Deriva (DocTipo, DocNro) del receptor — fiscal-receptor-iva-relay (D2).

        Precedencia: receptor_doc_tipo/receptor_doc_nro explícitos (80=CUIT, 96=DNI) →
        cuit_receptor legacy (→ 80) → sin identificar (99, DocNro=0).
        Regla AFIP: DocTipo=99 ⇒ DocNro=0 (un 99 con DocNro no nulo es inconsistente).
        """
        # factura-fiscal-imprimible: la regla vive en `comprobante.py` porque la
        # factura impresa y su QR tienen que declarar EXACTAMENTE lo mismo.
        return resolve_receptor_doc(
            invoice_data.receptor_doc_tipo,
            invoice_data.receptor_doc_nro,
            invoice_data.cuit_receptor,
        )

    async def request_cae(self, invoice_data: CAERequest) -> CAEResponse:
        """Solicita el CAE a AFIP vía WSAA + WSFEv1.

        v22 — Modelo de delegación:
          1. Obtener el TA del representante (PlatformCredentialProvider + cache).
          2. Llamar WSFEv1.FECAESolicitar con Auth.Cuit = CUIT del emisor/representado.
          3. Si AFIP rechaza por "representante no autorizado", mapear a
             DELEGATION_NOT_AUTHORIZED (reintentable — D7, OQ-4).
          4. Retornar CAEResponse normalizado.
        """
        session = _TicketSession()
        try:
            # 1. Obtener TA del representante (cache hit o loginCms)
            token, sign = await self._get_wsaa_token(invoice_data, session)
            session.remember(token, sign)

            # 2. Llamar WSFEv1 (Auth.Cuit = cuit_emisor ya estaba correcto en C-31)
            result = await self._call_wsfe(invoice_data, token, sign, session)
            if result.error_detail:
                result.error_detail = session.redact(result.error_detail)
            return result

        except WSFESubmitInFlightError as exc:
            # fiscal-emision-segura (G4): el pedido SALIÓ y no sabemos qué pasó.
            # NO es un error reintentable: el relay congela el documento.
            logger.critical(
                "WSFEAdapter: envío NO CONFIRMADO del doc %s (numero pedido %s): %s",
                invoice_data.fiscal_document_id,
                exc.cbte_numero,
                session.redact(exc.detail),
            )
            return CAEResponse(
                cae=None,
                cae_due_date=None,
                is_approved=False,
                error_code="CAE_SUBMIT_UNCONFIRMED",
                error_detail=(
                    f"{session.redact(exc.detail)}. El comprobante PUEDE existir en ARCA con el número "
                    f"{exc.cbte_numero}: NO se reintenta automáticamente (se emitiría una "
                    "segunda factura). Verificar en ARCA antes de resolver a mano."
                ),
                number=exc.cbte_numero,
                submitted=True,
            )

        except PlatformCredentialMissingError as exc:
            # D17: error previo al envío (no hubo marca ni red). Misma semántica
            # que WSFE_ERROR: reintento con backoff.
            logger.error(
                "WSFEAdapter: doc %s sin enviar — %s", invoice_data.fiscal_document_id, exc,
            )
            return CAEResponse(
                cae=None,
                cae_due_date=None,
                is_approved=False,
                error_code="PLATFORM_CREDENTIALS_MISSING",
                error_detail=str(exc),
            )

        except Exception as exc:
            # v22 (D7, OQ-4): distinguir error de delegación de error de datos/red
            if self._is_delegation_error(exc):
                representante_cuit = "Aliadata"
                try:
                    if self._platform_provider is not None:
                        representante_cuit = self._platform_provider.get_cuit(invoice_data.ambiente)
                except Exception:
                    pass

                logger.warning(
                    "WSFEAdapter: delegación no autorizada para doc %s (emisor=%s, representante=%s): %s",
                    invoice_data.fiscal_document_id,
                    invoice_data.cuit_emisor,
                    representante_cuit,
                    session.redact(exc),
                )
                return CAEResponse(
                    cae=None,
                    cae_due_date=None,
                    is_approved=False,
                    error_code="DELEGATION_NOT_AUTHORIZED",
                    error_detail=(
                        f"La cuenta aún no autorizó a Aliadata (CUIT {representante_cuit}) "
                        "en ARCA como representante. Para habilitarlo: ingresá a ARCA → "
                        "Administrador de Relaciones → Agregar relación → "
                        "Servicio: Facturación Electrónica → CUIT representante: "
                        f"{representante_cuit}. Una vez autorizado, volvé a intentar."
                    ),
                )

            detail = session.redact(exc)
            logger.warning(
                "WSFEAdapter.request_cae error for doc %s: %s",
                invoice_data.fiscal_document_id,
                detail,
            )
            return CAEResponse(
                cae=None,
                cae_due_date=None,
                is_approved=False,
                error_code="WSFE_ERROR",
                error_detail=detail,
            )

    async def _get_wsaa_token(
        self, invoice_data: CAERequest, session: _TicketSession | None = None,
    ) -> tuple[str, str]:
        """Obtiene el ticket de acceso WSAA (token + sign).

        v22 — Modelo de delegación: la key usa el CUIT del REPRESENTANTE, no el
        del emisor: todos los CUIT representados comparten el mismo TA en un
        ambiente dado.

        v31-wsaa-ticket-cache (D6): la caché nunca cambia el resultado.
          1. Exigir el juego de credenciales del ambiente (antes de la caché).
          2. TA guardado con más de 30 min → se usa.
          3. Si no, un `loginCms`. Si falla, se relee la caché una vez y, si
             hay un TA con más de 10 min, se usa; si no, sale el error del
             ingreso, como sin caché.

        Raises:
            PlatformCredentialMissingError: falta el juego del ambiente.
            RuntimeError: si el platform_provider no está configurado.
            Exception: si WSAA no responde y no hay un TA utilizable.
        """
        session = session if session is not None else _TicketSession()
        if self._platform_provider is None:
            raise RuntimeError(
                "WSFEAdapter requiere un PlatformCredentialProvider configurado. "
                "Verificar que AFIP_PLATFORM_CERT/KEY/CUIT están seteados en el backend."
            )

        # D17: el juego del ambiente del comprobante, o nada. Antes de la cache,
        # de firmar y de la red.
        self._platform_provider.require_configured(invoice_data.ambiente)
        key = self._ticket_key(invoice_data)

        cached = await self._cached_ticket(key, session)
        if cached is not None and _ticket_remaining(cached) > _TICKET_REFRESH_MARGIN:
            session.from_cache = True
            return cached.token, cached.sign

        try:
            token, sign = await self._login(
                invoice_data, key, session,
                reason="sin_ticket" if cached is None else "por_vencer",
            )
        except Exception as exc:
            # Otro proceso pudo haber guardado el suyo: es la explicación más
            # probable de un rechazo por «ya posee un TA válido». No se mira el
            # texto del error.
            fallback = await self._cached_ticket(key, session)
            if fallback is None and _ticket_usable(cached):
                fallback = cached
            if fallback is None:
                raise
            logger.warning(
                "WSFEAdapter: el ingreso a WSAA de %s falló (%s); se usa el TA guardado (vence=%s).",
                invoice_data.ambiente, type(exc).__name__, fallback.expires_at.isoformat(),
            )
            session.from_cache = True
            return fallback.token, fallback.sign

        session.from_cache = False
        return token, sign

    def _ticket_key(self, invoice_data: CAERequest) -> str:
        """"{representante_cuit}:wsfe:{ambiente}" — una entrada por ambiente (D5)."""
        cuit = self._platform_provider.get_cuit(invoice_data.ambiente)
        return f"{cuit}:wsfe:{invoice_data.ambiente}"

    async def _cached_ticket(self, key: str, session: _TicketSession) -> WsaaTicket | None:
        """El TA guardado si está por encima del piso; si no, None."""
        if self._ticket_cache is None:
            return None
        ticket = await self._ticket_cache.get(key)
        if ticket is not None:
            session.remember(ticket.token, ticket.sign)
        return ticket if _ticket_usable(ticket) else None

    async def _login(
        self, invoice_data: CAERequest, key: str, session: _TicketSession, *, reason: str,
    ) -> tuple[str, str]:
        """Un `loginCms` nuevo; guarda el TA si su vencimiento se conoce.

        Marca la invocación ANTES de intentarlo: un ingreso fallido también
        cuenta para la cota de uno por invocación.
        """
        session.login_attempted = True
        try:
            # zeep es opcional — solo se instala cuando se necesita el adapter real
            import zeep  # noqa: F401
        except ImportError as e:
            raise ImportError(
                "El paquete 'zeep' es requerido para el adaptador WSFE real. "
                "Instalalo con: pip install zeep"
            ) from e

        # v22: leer cert/key del REPRESENTANTE (no del bucket per-account)
        cert_content = self._platform_provider.get_cert(invoice_data.ambiente)
        key_content  = self._platform_provider.get_key(invoice_data.ambiente)

        # Firmar TRA con el cert del representante y obtener CMS
        cms = self._sign_tra(cert_content, key_content, invoice_data.ambiente)

        result = await self._call_wsaa(_WSAA_URLS[invoice_data.ambiente], cms)
        token, sign = result[0], result[1]
        expires_at = result[2] if len(result) == 3 else None  # ya con huso, o None
        session.remember(token, sign)

        relations = _relation_count(token)
        logger.info(
            "WSFEAdapter: ingreso a WSAA (ambiente=%s, motivo=%s, vence=%s%s)",
            invoice_data.ambiente, reason,
            "desconocido" if expires_at is None else expires_at.isoformat(),
            "" if relations is None else f", relaciones={relations}",
        )

        # Sin vencimiento conocido el TA sirve sólo en esta invocación (D6).
        if expires_at is not None and self._ticket_cache is not None:
            await self._ticket_cache.set(key, WsaaTicket(token, sign, expires_at))

        return token, sign

    async def _renovar_ticket(
        self, invoice_data: CAERequest, session: _TicketSession, auth: dict,
    ) -> bool:
        """D7: ante un TA de la caché rechazado, ingresar y pisar `auth`.

        True si `auth` quedó con OTRO ticket y vale repetir la consulta. Nunca
        levanta y nunca borra lo guardado: puede servirle a las demás cuentas.
        Sólo lo llaman las CONSULTAS; `FECAESolicitar` jamás.
        """
        if not session.from_cache or session.login_attempted:
            return False
        rejected = (auth["Token"], auth["Sign"])
        key = self._ticket_key(invoice_data)
        try:
            token, sign = await self._login(invoice_data, key, session, reason="rechazado")
            session.from_cache = False
        except Exception as exc:
            other = await self._cached_ticket(key, session)
            if other is None or (other.token, other.sign) == rejected:
                logger.warning(
                    "WSFEAdapter: ARCA rechazó el TA guardado de %s y no se pudo renovar (%s).",
                    invoice_data.ambiente, type(exc).__name__,
                )
                return False
            token, sign = other.token, other.sign
        auth["Token"], auth["Sign"] = token, sign
        return True

    def _sign_tra(self, cert: bytes, key: bytes, ambiente: str) -> str:
        """Firma la TRA (CMS PKCS#7) con el certificado AFIP.

        Usa cryptography + OpenSSL para firmar. Retorna el CMS en base64.
        """
        from cryptography.hazmat.primitives import serialization, hashes
        from cryptography.hazmat.primitives.asymmetric import padding
        from cryptography.x509 import load_pem_x509_certificate
        from cryptography.hazmat.primitives.serialization import load_pem_private_key
        import base64
        import datetime as dt

        # Generar TRA XML
        now = dt.datetime.now(dt.timezone.utc)
        expiry = now + dt.timedelta(minutes=10)
        tra_xml = f"""<?xml version="1.0" encoding="UTF-8"?>
<loginTicketRequest version="1.0">
  <header>
    <uniqueId>{int(now.timestamp())}</uniqueId>
    <generationTime>{now.isoformat()}</generationTime>
    <expirationTime>{expiry.isoformat()}</expirationTime>
  </header>
  <service>wsfe</service>
</loginTicketRequest>"""

        # Firmar con PKCS7
        from cryptography.hazmat.primitives.serialization.pkcs7 import (
            PKCS7SignatureBuilder,
        )
        from cryptography.hazmat.primitives.serialization import Encoding

        private_key = load_pem_private_key(key, password=None)
        certificate = load_pem_x509_certificate(cert)

        signed = (
            PKCS7SignatureBuilder()
            .set_data(tra_xml.encode())
            .add_signer(certificate, private_key, hashes.SHA256())
            .sign(Encoding.DER, [])
        )
        return base64.b64encode(signed).decode()

    async def _call_wsaa(
        self, wsaa_url: str, cms: str,
    ) -> tuple[str, str, datetime.datetime | None]:
        """Llama al web service WSAA para obtener el ticket de acceso.

        Returns:
            (token, sign, expires_at) — el expires_at se extrae del TA XML para
            permitir que `_login` lo guarde en la cache (D5); None si no se lee.
        """
        client = _build_zeep_client(wsaa_url)
        response = client.service.loginCms(in0=cms)
        # Parsear el TA XML
        import xml.etree.ElementTree as ET
        root = ET.fromstring(response)
        credentials = root.find("credentials")
        token = credentials.find("token").text
        sign  = credentials.find("sign").text

        # Extraer expirationTime del header del TA (D5: para calcular TTL de la cache).
        # Si no se puede leer o viene sin huso, la vigencia es DESCONOCIDA (None):
        # ese TA no se guarda (v31-wsaa-ticket-cache, D6). Nunca se supone.
        try:
            header = root.find("header")
            # AFIP formato: "2026-06-23T12:00:00.000-03:00" o similar ISO 8601
            expires_at = datetime.datetime.fromisoformat(header.find("expirationTime").text)
            if expires_at.tzinfo is None:
                expires_at = None
        except Exception:
            expires_at = None

        return token, sign, expires_at

    @staticmethod
    def _ultimo_autorizado(client, auth: dict, punto_de_venta: int, cbte_tipo: int) -> int:
        """Último comprobante autorizado por ARCA para (PtoVta, CbteTipo).

        Extraído de `_call_wsfe` en fiscal-riesgos-residuales (R1) porque la
        reconciliación lo necesita para el cross-check del 602. Son DOS usos del
        MISMO cliente ya construido: reuso literal, no una abstracción nueva.

        El campo de la respuesta es `CbteNro` (no `Nro`): usar `.Nro` lanzaba
        "FERecuperaLastCbteResponse instance has no attribute 'Nro'".

        BLOCKER 1 (segundo red team, 2026-09-22) — **devuelve un número sólo
        cuando ARCA lo AFIRMA**. El cierre anterior era

            return int(ultimo_cbte) if ultimo_cbte is not None else 0

        y ese `0` no era un dato sino una afirmación fabricada. Da lo mismo en
        `_call_wsfe` (se pide el comprobante 1 y ARCA lo valida con 10016), pero
        en `reconcile_submitted` es la afirmación que habilita RE-EMITIR: como
        el número pedido siempre es ≥ 1, `0 < requested` pasaba el cross-check
        del 602 SIEMPRE → se limpiaba la marca → segunda factura real.

        Las dos mitades del hueco, medidas por el red team con ARCA degradada:
          * `CbteNro` ausente o `None` (la respuesta no trae el escalar);
          * `Errors` poblado —token vencido, PV inexistente— que WSFEv1 manda
            en el CUERPO junto a un `CbteNro=0`, y que no se miraba.

        El `0` sigue siendo válido cuando viene solo: es el primer comprobante
        de un punto de venta nuevo.
        """
        ultimo_resp = client.service.FECompUltimoAutorizado(
            Auth=auth,
            PtoVta=punto_de_venta,
            CbteTipo=cbte_tipo,
        )

        try:
            codes = _wsfe_error_codes(ultimo_resp)
        except Exception as exc:
            raise WSFEUltimoAutorizadoIlegibleError(
                f"FECompUltimoAutorizado({punto_de_venta}, {cbte_tipo}): el nodo "
                f"Errors de la respuesta no se pudo interpretar "
                f"({type(exc).__name__}: {exc}) — no se puede afirmar nada."
            ) from exc

        if codes:
            raise WSFEUltimoAutorizadoIlegibleError(
                f"FECompUltimoAutorizado({punto_de_venta}, {cbte_tipo}) devolvió los "
                f"códigos de error {codes}: su CbteNro no es una afirmación de ARCA.",
                codes,
            )

        ultimo_cbte = getattr(ultimo_resp, "CbteNro", None)
        if ultimo_cbte is None:
            raise WSFEUltimoAutorizadoIlegibleError(
                f"FECompUltimoAutorizado({punto_de_venta}, {cbte_tipo}) no trae "
                "CbteNro: ARCA no afirmó ningún último autorizado."
            )

        try:
            return int(ultimo_cbte)
        except (TypeError, ValueError) as exc:
            raise WSFEUltimoAutorizadoIlegibleError(
                f"FECompUltimoAutorizado({punto_de_venta}, {cbte_tipo}) devolvió un "
                f"CbteNro ilegible ({ultimo_cbte!r})."
            ) from exc

    async def _ultimo_autorizado_renovando(
        self,
        invoice_data: CAERequest,
        session: _TicketSession,
        client,
        auth: dict,
        cbte_tipo: int,
    ) -> int:
        """`_ultimo_autorizado` con la renovación única de D7."""
        punto_de_venta = invoice_data.punto_de_venta
        try:
            return self._ultimo_autorizado(client, auth, punto_de_venta, cbte_tipo)
        except WSFEUltimoAutorizadoIlegibleError as exc:
            if not _TICKET_REJECTED_CODES.intersection(exc.codes):
                raise
            if not await self._renovar_ticket(invoice_data, session, auth):
                raise
        return self._ultimo_autorizado(client, auth, punto_de_venta, cbte_tipo)

    async def reconcile_submitted(
        self,
        invoice_data: CAERequest,
        requested_number: int,
    ) -> ReconcileResponse:
        """Reconciliación del relay: FECompConsultar sobre un envío dudoso.

        Si ARCA tiene el comprobante, el relay autoriza el documento con ESE CAE
        (nunca pide uno nuevo) — por eso el CRITICAL: es la señal que se vigila
        en prod. La consulta en sí vive en `_consultar_fecompconsultar`.
        """
        rec = await self._consultar_fecompconsultar(invoice_data, requested_number)
        if rec.outcome == "authorized":
            logger.critical(
                "WSFEAdapter.reconcile_submitted: el comprobante %s-%s SÍ existe en ARCA "
                "con CAE %s — el documento %s se autoriza con ese CAE, no se pide uno nuevo.",
                invoice_data.punto_de_venta, rec.number, rec.cae, invoice_data.fiscal_document_id,
            )
        return rec

    async def consultar_comprobante(
        self,
        invoice_data: CAERequest,
        number: int,
    ) -> ReconcileResponse:
        """Consulta de SÓLO LECTURA (backfill de la fecha): el mismo
        FECompConsultar, sin autorizar nada ni loguear en CRITICAL."""
        rec = await self._consultar_fecompconsultar(invoice_data, number)
        logger.info(
            "WSFEAdapter.consultar_comprobante: consulta de sólo lectura (FECompConsultar) "
            "del comprobante %s-%s del documento %s -> %s. No se autoriza ni se modifica nada.",
            invoice_data.punto_de_venta, number, invoice_data.fiscal_document_id, rec.outcome,
        )
        return rec

    async def _consultar_fecompconsultar(
        self,
        invoice_data: CAERequest,
        requested_number: int,
    ) -> ReconcileResponse:
        """¿ARCA tiene el comprobante `requested_number`? — FECompConsultar.

        fiscal-riesgos-residuales (R1). Se llama cuando el relay reclama un
        documento con la marca de envío puesta: alguien ya le pidió ese número a
        ARCA y no sabemos cómo terminó. Pedir un CAE nuevo emitiría una SEGUNDA
        factura real, así que la única salida es preguntar.

        La regla es la misma que `_submit_outcome_is_unambiguous` impuso en
        #577, pero al revés de como la escribiría el instinto: se exime sólo lo
        DEMOSTRABLE. Cualquier cosa que no sea una respuesta interpretable es
        `unknown` — la marca se conserva, no se emite nada y el documento
        reintenta la CONSULTA hasta congelarse.

        Hechos del WSDL que son fáciles de errar (y que los tests fijan):
          * la operación es FECompConsultar(Auth, FeCompConsReq{CbteTipo,
            CbteNro, PtoVta}) — mismo estilo de kwargs que FECompUltimoAutorizado;
          * el CAE se llama **CodAutorizacion**, no `CAE`, y el vencimiento
            **FchVto**, no `CAEFchVto`. Copiar el parseo de FECAESolicitar
            devuelve None en silencio;
          * el 602 ("no existen datos en nuestros registros") viaja en el CUERPO
            de la respuesta (`Errors`), no como Fault.
        """
        try:
            cbte_tipo = _cbte_tipo(invoice_data.comprobante_type)
        except ValueError as exc:
            return ReconcileResponse(
                outcome="unknown",
                error_code="RECONCILE_TIPO_DESCONOCIDO",
                error_detail=str(exc),
            )

        session = _TicketSession()
        try:
            token, sign = await self._get_wsaa_token(invoice_data, session)
            session.remember(token, sign)
            client = _build_zeep_client(_WSFEV1_URLS[invoice_data.ambiente])
            auth = {
                "Token": token,
                "Sign": sign,
                "Cuit": int(invoice_data.cuit_emisor.replace("-", "")),
            }
        except Exception as exc:
            return self._consulta_fallida(invoice_data, requested_number, session, exc)

        return await self._consultar_en(
            invoice_data, requested_number, cbte_tipo, session, client, auth,
        )

    @staticmethod
    def _consulta_fallida(
        invoice_data: CAERequest,
        requested_number: int,
        session: _TicketSession,
        exc: Exception,
    ) -> ReconcileResponse:
        """La consulta no llegó a una respuesta: no hay nada demostrado."""
        logger.warning(
            "WSFEAdapter.reconcile_submitted: la consulta del comprobante %s-%s "
            "falló (%s). El documento %s conserva su marca y NO se emite nada.",
            invoice_data.punto_de_venta, requested_number,
            type(exc).__name__, invoice_data.fiscal_document_id,
        )
        return ReconcileResponse(
            outcome="unknown",
            error_code="RECONCILE_CALL_FAILED",
            error_detail=f"{type(exc).__name__}: {session.redact(exc)}",
        )

    async def _consultar_en(
        self,
        invoice_data: CAERequest,
        requested_number: int,
        cbte_tipo: int,
        session: _TicketSession,
        client,
        auth: dict,
        *,
        renew_ticket: bool = True,
    ) -> ReconcileResponse:
        """El núcleo de la consulta, con cliente y autenticación ya armados.

        `renew_ticket=False`: la verificación de un rechazo usa el mismo TA del
        envío y nunca ingresa de nuevo a WSAA.
        """

        def consultar():
            return client.service.FECompConsultar(
                Auth=auth,
                FeCompConsReq={
                    "CbteTipo": cbte_tipo,
                    "CbteNro": requested_number,
                    "PtoVta": invoice_data.punto_de_venta,
                },
            )

        try:
            resp = consultar()
            # v31 (D7): TA guardado rechazado → uno nuevo y la consulta una vez más.
            if (
                renew_ticket
                and _ticket_rejected(resp)
                and await self._renovar_ticket(invoice_data, session, auth)
            ):
                resp = consultar()
        except Exception as exc:
            return self._consulta_fallida(invoice_data, requested_number, session, exc)

        # ── Errores del cuerpo de la respuesta ───────────────────────────────
        try:
            codes = _wsfe_error_codes(resp)
        except Exception as exc:
            return ReconcileResponse(
                outcome="unknown",
                error_code="RECONCILE_ERRORS_ILEGIBLES",
                error_detail=f"{type(exc).__name__}: {session.redact(exc)}",
            )

        if 602 in codes:
            # "No existen datos en nuestros registros". El 602 SOLO no alcanza:
            # también aparece cuando el PtoVta/CbteTipo de la consulta no
            # matchea, y tomarlo como "no existe" y re-emitir sería la forma
            # elegante de volver a la doble factura. Cross-check obligatorio
            # contra FECompUltimoAutorizado, que es independiente del 602 y
            # ataca exactamente esa mentira. Si el cross-check no se puede
            # hacer, no hay nada demostrado: `unknown`.
            try:
                if renew_ticket:
                    ultimo = await self._ultimo_autorizado_renovando(
                        invoice_data, session, client, auth, cbte_tipo,
                    )
                else:
                    ultimo = self._ultimo_autorizado(
                        client, auth, invoice_data.punto_de_venta, cbte_tipo,
                    )
            except Exception as exc:
                logger.warning(
                    "WSFEAdapter.reconcile_submitted: ARCA respondió 602 para %s-%s "
                    "pero el cross-check (FECompUltimoAutorizado) falló (%s) — no se "
                    "le cree al 602.",
                    invoice_data.punto_de_venta, requested_number, type(exc).__name__,
                )
                return ReconcileResponse(
                    outcome="unknown",
                    error_code="RECONCILE_602_SIN_CROSSCHECK",
                    error_detail=(
                        "ARCA respondió 602 pero no se pudo verificar contra "
                        f"FECompUltimoAutorizado ({type(exc).__name__}: {session.redact(exc)})"
                    ),
                )

            return ReconcileResponse(
                outcome="not_found",
                ultimo_autorizado=ultimo,
                error_code="602",
                error_detail="ARCA: no existen datos en nuestros registros",
            )

        if codes:
            return ReconcileResponse(
                outcome="unknown",
                error_code=str(codes[0]),
                error_detail=f"ARCA devolvió los códigos {codes} al consultar el comprobante",
            )

        det = getattr(resp, "ResultGet", None)
        if det is None:
            return ReconcileResponse(
                outcome="unknown",
                error_code="RECONCILE_SIN_RESULTGET",
                error_detail="La respuesta de FECompConsultar no trae ResultGet ni errores",
            )

        resultado = getattr(det, "Resultado", None)
        if resultado is None:
            return ReconcileResponse(
                outcome="unknown",
                error_code="RECONCILE_SIN_RESULTADO",
                error_detail="ResultGet sin Resultado: la respuesta no se puede interpretar",
            )
        if resultado != "A":
            return ReconcileResponse(
                outcome="rejected",
                error_code=f"RESULTADO_{resultado}",
                error_detail=(
                    f"ARCA tiene el comprobante {invoice_data.punto_de_venta}-"
                    f"{requested_number} con Resultado='{resultado}'"
                ),
            )

        # ⚠ El CAE de FECompConsultar se llama CodAutorizacion, NO CAE.
        cae = getattr(det, "CodAutorizacion", None)
        if not cae:
            return ReconcileResponse(
                outcome="unknown",
                error_code="RECONCILE_SIN_CAE",
                error_detail=(
                    "ARCA dice Resultado='A' pero la respuesta no trae CodAutorizacion "
                    "(¿se está leyendo .CAE, que es el campo de FECAESolicitar?)"
                ),
            )

        # Un FchVto deforme degrada el VENCIMIENTO a None y nunca descarta el
        # CAE: es el mismo hallazgo que B2-2 encontró en CAEFchVto, donde un
        # strptime roto hacía perder un CAE real y reintentar.
        try:
            vto = datetime.datetime.strptime(str(getattr(det, "FchVto")), "%Y%m%d").date()
        except (TypeError, ValueError, AttributeError):
            vto = None

        try:
            confirmed = getattr(det, "CbteDesde", None)
            number = int(confirmed) if confirmed is not None else requested_number
        except (TypeError, ValueError):
            number = requested_number

        # factura-fiscal-imprimible (D5): SÓLO la fecha que ARCA tiene para el
        # comprobante — sin fallback, el envío original pudo ser de otro día.
        fecha_comprobante = _parse_cbte_fch(getattr(det, "CbteFch", _SIN_DATO), fallback=None)

        return ReconcileResponse(
            outcome="authorized",
            cae=str(cae),
            cae_due_date=vto,
            number=number,
            fecha_comprobante=fecha_comprobante,
            observaciones=_parse_observaciones(det),
            comprobante=_parse_comprobante(det, cbte_fch=fecha_comprobante),
        )

    async def _verificar_ausencia(
        self,
        invoice_data: CAERequest,
        number: int,
        cbte_tipo: int,
        session: _TicketSession,
        client,
        auth: dict,
    ) -> ReconcileResponse | None:
        """¿El número que ARCA acaba de rechazar existe? — D3. NUNCA levanta.

        None = no se hizo (se pasó el plazo) o falló: equivale a «sin demostrar».
        """
        if session.elapsed() > _ABSENCE_CHECK_DEADLINE_SECONDS:
            logger.warning(
                "WSFEAdapter: rechazo del doc %s sin verificar: el envío consumió más de "
                "%s s. Resuelve el tick siguiente.",
                invoice_data.fiscal_document_id, _ABSENCE_CHECK_DEADLINE_SECONDS,
            )
            return None
        try:
            return await self._consultar_en(
                invoice_data, number, cbte_tipo, session, client, auth, renew_ticket=False,
            )
        except Exception as exc:
            logger.warning(
                "WSFEAdapter: la verificación del rechazo del doc %s falló (%s).",
                invoice_data.fiscal_document_id, type(exc).__name__,
            )
            return None

    async def _call_wsfe(
        self,
        invoice_data: CAERequest,
        token: str,
        sign: str,
        session: _TicketSession | None = None,
    ) -> CAEResponse:
        """Llama a WSFEv1.FECAESolicitar y retorna CAEResponse normalizado.

        Implementa los 3 huecos de produccion (v21-wsfe-production-hardening):
          (1) CondicionIVAReceptorId — RG 5616/2024 (D2)
          (2) Array Iva / AlicIva    — IVA discriminado tipo A/B; tipo C sin IVA (D3)
          (3) Numeracion autoritativa via FECompUltimoAutorizado + 1 (D4)
        """
        wsfev1_url = _WSFEV1_URLS[invoice_data.ambiente]
        client = _build_zeep_client(wsfev1_url)

        session = session if session is not None else _TicketSession()
        cbte_tipo = _cbte_tipo(invoice_data.comprobante_type)
        # factura-fiscal-imprimible (OQ-7): sin fecha explícita, la del día EN
        # ARGENTINA — nunca `date.today()`, que en un servidor en UTC fecha al
        # día siguiente toda factura pedida después de las 21:00.
        fecha_enviada = invoice_data.fecha_comprobante or today_in_argentina()
        fecha = fecha_enviada.strftime("%Y%m%d")

        auth = {
            "Token": token,
            "Sign": sign,
            "Cuit": int(invoice_data.cuit_emisor.replace("-", "")),
        }

        # ── (1) CondicionIVAReceptorId — RG 5616/2024 ──────────────────────────
        # La ausencia de este campo provoca Code 10246 en ARCA. Fallamos
        # explicitamente ante una condicion sin mapeo, ANTES de consultar nada.
        receptor_condition_id(invoice_data)

        # ── Identificación del receptor (DocTipo/DocNro) — fiscal-receptor-iva-relay (D2) ──
        # 80=CUIT, 96=DNI, 99=sin identificar (DocNro=0). Reemplaza el DocTipo=99 hardcodeado.
        total = float(invoice_data.total)
        doc_tipo, _ = self._resolve_receptor_doc(invoice_data)

        # ── Umbral de identificación obligatoria del receptor — RG 5824/2026 (D3) ──
        # A partir del umbral, ARCA exige identificar al consumidor final. Por debajo,
        # DocTipo=99 es válido y queda como default (Gate 0 OQ-1: receptor opcional).
        if doc_tipo == 99:
            from backend.core.config import settings as _settings
            threshold = _settings.afip_consumidor_final_threshold
            if total >= threshold:
                raise ValueError(
                    f"RECEPTOR_REQUIRED: el comprobante de ${total:,.2f} alcanza el umbral de "
                    f"identificación obligatoria del receptor (${threshold:,.0f}, RG 5824/2026). "
                    "Identificá al receptor con CUIT o DNI para emitirlo."
                )

        # ── (3) Numeracion autoritativa: FECompUltimoAutorizado + 1 (D4-B) ─────
        # ARCA es la fuente de verdad del numero. Ignoramos invoice_data.number
        # al momento del CAE y usamos ultimo+1.
        # Si hay mismatch con el numero local reservado, lo detectamos (Code 10016).
        # v31: es la ÚNICA llamada de la emisión que puede renovar el TA. Va
        # antes de la marca; `FECAESolicitar` sale con el mismo `auth` que ARCA
        # acaba de aceptar acá y no se repite nunca.
        ultimo_arca = await self._ultimo_autorizado_renovando(
            invoice_data, session, client, auth, cbte_tipo,
        )
        cbte_numero = ultimo_arca + 1

        # Detectar mismatch con el numero local reservado (Code 10016 implicit)
        if invoice_data.number and invoice_data.number != cbte_numero:
            logger.warning(
                "WSFEAdapter: mismatch numero local %s vs ARCA autoritativo %s "
                "(PtoVta=%s, CbteTipo=%s). Usando ARCA (D4-B).",
                invoice_data.number,
                cbte_numero,
                invoice_data.punto_de_venta,
                cbte_tipo,
            )

        # ── Armar FECAEDetRequest ────────────────────────────────────────────────
        # Lo que se declara se define en un solo lugar, compartido con la
        # comparación de la reconciliación (reconciliacion-verifica-comprobante,
        # D1). Acá pasa el desglose de IVA, que puede levantar: después de la
        # consulta del último autorizado y antes de la marca. Los `float` y los
        # `int` de este borde son los que ARCA recibe.
        declarado = declared_voucher(invoice_data)
        det_request: dict = {
            "Concepto": declarado.concepto,
            "DocTipo": declarado.doc_tipo,   # 80=CUIT, 96=DNI, 99=sin identificar (D2)
            "DocNro": declarado.doc_nro,
            "CbteDesde": cbte_numero,
            "CbteHasta": cbte_numero,
            "CbteFch": fecha,
            "ImpTotal": float(declarado.imp_total),
            "ImpTotConc": int(declarado.imp_tot_conc),
            "ImpNeto": float(declarado.imp_neto),
            "ImpOpEx": int(declarado.imp_op_ex),
            "ImpIVA": float(declarado.imp_iva),
            "ImpTrib": int(declarado.imp_trib),
            "MonId": declarado.mon_id,
            "MonCotiz": int(declarado.mon_cotiz),
            "CondicionIVAReceptorId": declarado.condicion_iva_receptor_id,
        }

        # Tipo C: NO incluir el campo Iva.
        if declarado.iva is not None:
            det_request["Iva"] = {"AlicIva": [alic_iva(rate) for rate in declarado.iva]}

        request_body = {
            "Auth": auth,
            "FeCAEReq": {
                "FeCabReq": {
                    "CantReg": 1,
                    "PtoVta": invoice_data.punto_de_venta,
                    "CbteTipo": cbte_tipo,
                },
                "FeDetReq": {
                    "FECAEDetRequest": [det_request]
                },
            },
        }

        # ── fiscal-riesgos-residuales (R1): la marca ANTES del envío ─────────
        # Acá ya pasaron TODAS las validaciones que pueden levantar
        # (CondicionIVAReceptorId, umbral de identificación del receptor,
        # desglose de IVA), así que no se marca un envío que nunca iba a salir.
        #
        # Y está FUERA del try de abajo a propósito: si el hook levanta (base
        # caída, documento que ya no está pending_cae, marca viva previa), la
        # excepción NO puede convertirse en WSFESubmitInFlightError — ese raise
        # vive dentro del try del submit. Cae al `except Exception` genérico de
        # `request_cae` → WSFE_ERROR → retry normal, que es lo correcto: no
        # salió un byte.
        #
        # La invariante que instala: un FECAESolicitar no puede salir sin una
        # marca commiteada para ESTE documento con ESTE número. La
        # contrapositiva es la que usa la reconciliación — sin marca no hubo
        # envío, así que es seguro emitir.
        if invoice_data.on_submit_start is not None:
            await invoice_data.on_submit_start(cbte_numero)

        # ── fiscal-emision-segura (G4): desde acá, un fallo NO es reintentable
        # salvo que se pueda demostrar lo contrario ───────────────────────────
        # Una excepción de la que no se puede demostrar qué pasó deja al
        # comprobante en estado GENUINAMENTE desconocido: ARCA pudo haberlo
        # autorizado sin que lo sepamos. Se levanta WSFESubmitInFlightError con
        # el número pedido para que el relay CONGELE el documento en vez de
        # reintentar con un número nuevo.
        #
        # M-3 (primer red team, 2026-09-22): el `except Exception` genérico
        # congelaba de más, y congelar de más no es gratis — alimenta la
        # starvation de M-2 (una causa sistemática, p.ej. una tanda de TAs
        # vencidos, congelaría documentos uno por uno).
        #
        # B2-1 (SEGUNDO red team, mismo día): el remedio de M-3 fue una
        # allow-list de tres excepciones de `requests`, y eso dejó afuera todo
        # lo que zeep levanta DESPUÉS del POST — un 502/504 sin cuerpo
        # (`TransportError`), una página HTML de error (`XMLSyntaxError`), un
        # gzip roto, un `raise_for_status`. Las cinco volvieron a ser
        # reintentables: el próximo tick pide ultimo+1 y emite una SEGUNDA
        # factura real. La regla queda INVERTIDA — congelar por defecto y
        # eximir sólo lo demostrable (ver `_submit_outcome_is_unambiguous`).
        # Lo eximido cae al `except Exception` genérico de `request_cae`, que
        # ya distingue delegación de error de datos/red (ambos reintentables).
        try:
            result = client.service.FECAESolicitar(**request_body)
        except Exception as exc:
            if _submit_outcome_is_unambiguous(exc):
                raise
            raise WSFESubmitInFlightError(
                cbte_numero=cbte_numero,
                detail=(
                    f"El FECAESolicitar del comprobante {invoice_data.punto_de_venta}-"
                    f"{cbte_numero} ({invoice_data.comprobante_type}) salió y su "
                    f"resultado NUNCA se confirmó ({type(exc).__name__}: {exc})"
                ),
            ) from exc

        # Parsear respuesta
        try:
            det = result.FeDetResp.FECAEDetResponse[0]
            if det.Resultado == "A":  # Aprobado
                # fiscal-emision-segura (G3): el número que se PERSISTE es el que
                # ARCA confirmó (det.CbteDesde), no el que calculamos antes de
                # llamar. Fallback a cbte_numero (= ultimo+1, lo que pedimos) si
                # la respuesta no lo trae: degrada al comportamiento anterior,
                # nunca a None.
                confirmed = getattr(det, "CbteDesde", None)
                try:
                    number = int(confirmed) if confirmed is not None else cbte_numero
                except (TypeError, ValueError):
                    number = cbte_numero
                return CAEResponse(
                    cae=det.CAE,
                    cae_due_date=datetime.datetime.strptime(det.CAEFchVto, "%Y%m%d").date(),
                    is_approved=True,
                    number=number,
                    # factura-fiscal-imprimible (D5): la fecha que ARCA
                    # confirmó; sin ella, la enviada. Nunca levanta.
                    fecha_comprobante=_parse_cbte_fch(
                        getattr(det, "CbteFch", _SIN_DATO), fallback=fecha_enviada,
                    ),
                    # D16: nunca levanta; un aprobado observado sigue aprobado.
                    observaciones=_parse_observaciones(det),
                )
            else:
                # Rechazado: extraer primer error
                obs = det.Observaciones.Obs[0] if det.Observaciones else None
                rechazo = CAEResponse(
                    cae=None,
                    cae_due_date=None,
                    is_approved=False,
                    error_code=str(obs.Code) if obs else "REJECTED",
                    error_detail=obs.Msg if obs else "Comprobante rechazado por AFIP",
                    rejected_by_arca=is_explicit_rejection(det.Resultado),
                    rejections=(
                        (_parse_observaciones(det) or [])
                        + (_parse_mensajes(result, "Errors", "Err") or [])
                    ) or None,
                )
        except (AttributeError, IndexError, KeyError, ValueError, TypeError) as exc:
            # G4: no se puede parsear la respuesta de un pedido que YA salió →
            # tampoco sabemos si ARCA autorizó. Antes esto era un RuntimeError
            # que el `except Exception` de request_cae convertía en WSFE_ERROR y
            # el relay trataba como un retry normal: el próximo intento pedía
            # ultimo+1 y emitía una segunda factura real.
            #
            # B2-2 (segundo red team, 2026-09-22): `ValueError` y `TypeError`
            # faltaban, y son justo las que levanta
            # `strptime(det.CAEFchVto, "%Y%m%d")` con una fecha en otro formato,
            # vacía o `None`. Con `det.Resultado == "A"` y `det.CAE` ya en
            # memoria, un CAE REAL se descartaba y se reintentaba. El hermano
            # (`CAEFchVto` ausente → AttributeError) sí congelaba: al handler le
            # faltaban dos clases de excepción, no una regla.
            try:
                cae_visto = getattr(result.FeDetResp.FECAEDetResponse[0], "CAE", None)
            except Exception:  # la respuesta ni siquiera tiene esa forma
                cae_visto = None
            cae_hint = (
                f" ARCA devolvió el CAE {cae_visto} en esa respuesta: usarlo para "
                "resolver el comprobante a mano."
                if cae_visto
                else ""
            )
            raise WSFESubmitInFlightError(
                cbte_numero=cbte_numero,
                detail=(
                    f"El FECAESolicitar del comprobante {invoice_data.punto_de_venta}-"
                    f"{cbte_numero} salió y su respuesta no se pudo interpretar "
                    f"(error parseando respuesta AFIP — {type(exc).__name__}: {exc})."
                    f"{cae_hint}"
                ),
            ) from exc

        # rechazo-arca-libera-numero (D3): fuera del try de arriba a propósito —
        # una falla de la consulta no puede convertir un rechazo interpretado en
        # un «envío no confirmado».
        if is_definitive_rejection(rechazo.rejected_by_arca, rechazo.rejections):
            rechazo.absence_check = await self._verificar_ausencia(
                invoice_data, cbte_numero, cbte_tipo, session, client, auth,
            )
        return rechazo
