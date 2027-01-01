"""v31-wsaa-ticket-cache, Entrega B (grupo 4) — política del TA en el adapter.

D6 (vigencia), D7 (renovación única y sólo en consultas), D8 (orden respecto de
la marca), D10 (presupuesto) y D12 (secretos).

ARCA falso al nivel de `_build_zeep_client`: `_call_wsaa`, el parseo del TA y la
cantidad de clientes y operaciones SOAP son los reales. Sin red. Claves, CUIT,
token y sign sintéticos.
"""
from __future__ import annotations

import base64
import datetime
import logging
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

import pytest

from backend.services.fiscal import wsfe_adapter as wsfe_module
from backend.services.fiscal.cae_relay_processor import CAERelayProcessor
from backend.services.fiscal.fiscal_document_port import CAERequest
from backend.services.fiscal.platform_credential_provider import PlatformCredentialProvider
from backend.services.fiscal.ticket_cache_port import TicketCache, WsaaTicket
from backend.services.fiscal.wsfe_adapter import WSFEAdapter

CUIT = "20422662457"
KEY_HOMO = f"{CUIT}:wsfe:homologacion"
UTC = datetime.timezone.utc


def _secret(name: str) -> str:
    return f"{name}-CENTINELA-0123456789abcdef"


def _now() -> datetime.datetime:
    return datetime.datetime.now(UTC)


def _ticket(name: str, minutes: float) -> WsaaTicket:
    return WsaaTicket(
        _secret(f"TOKEN-{name}"), _secret(f"SIGN-{name}"),
        _now() + datetime.timedelta(minutes=minutes),
    )


class MemoryCache(TicketCache):
    def __init__(self, events: list, ticket: WsaaTicket | None = None, key: str = KEY_HOMO):
        self.events = events
        self.entries: dict[str, WsaaTicket] = {} if ticket is None else {key: ticket}
        # Lo que la SEGUNDA lectura encuentra (otro proceso guardó en el medio).
        self.appears_on_reread: WsaaTicket | None = None
        self._reads = 0

    async def get(self, key):
        self.events.append("cache_get")
        self._reads += 1
        if self._reads > 1 and self.appears_on_reread is not None:
            self.entries[key] = self.appears_on_reread
        return self.entries.get(key)

    async def set(self, key, ticket):
        self.events.append("cache_set")
        self.entries[key] = ticket


def _rejection(*codes: int) -> SimpleNamespace:
    """Respuesta de WSFEv1 con errores en el CUERPO (así rechaza un TA)."""
    return SimpleNamespace(
        Errors=SimpleNamespace(Err=[SimpleNamespace(Code=c, Msg="rechazo") for c in codes]),
        CbteNro=0, FeDetResp=None, ResultGet=None,
    )


def _ultimo(numero: int) -> SimpleNamespace:
    return SimpleNamespace(Errors=None, CbteNro=numero)


def _approved(numero: int) -> SimpleNamespace:
    det = SimpleNamespace(
        Resultado="A", CAE="86250464989491", CAEFchVto="20271231",
        CbteDesde=numero, CbteFch="20260101", Observaciones=None,
    )
    return SimpleNamespace(Errors=None, FeDetResp=SimpleNamespace(FECAEDetResponse=[det]))


def _found() -> SimpleNamespace:
    det = SimpleNamespace(
        Resultado="A", CodAutorizacion="86250464989491", FchVto="20271231",
        CbteDesde=7, CbteFch="20260101", Observaciones=None,
    )
    return SimpleNamespace(Errors=None, ResultGet=det)


def _ta_xml(name: str, expiration: str | None) -> str:
    header = "" if expiration is None else f"<expirationTime>{expiration}</expirationTime>"
    return (
        f"<loginTicketResponse><header>{header}</header><credentials>"
        f"<token>{_secret('TOKEN-' + name)}</token><sign>{_secret('SIGN-' + name)}</sign>"
        "</credentials></loginTicketResponse>"
    )


class FakeArca:
    """WSAA + WSFEv1. Cada operación consume una respuesta de su cola."""

    def __init__(self, events: list, *, login=(), ultimo=(), consultar=(), solicitar=()):
        self.events = events
        self.queues = {
            "loginCms": list(login), "FECompUltimoAutorizado": list(ultimo),
            "FECompConsultar": list(consultar), "FECAESolicitar": list(solicitar),
        }
        self.tokens: dict[str, list] = {op: [] for op in self.queues}
        self.solicited: list[dict] = []
        self.builds: list[str] = []

    def _next(self, op: str, kwargs: dict):
        self.events.append(op)
        if "Auth" in kwargs:
            self.tokens[op].append(kwargs["Auth"]["Token"])
        if op == "FECAESolicitar":
            self.solicited.append(kwargs["FeCAEReq"])
        answer = self.queues[op].pop(0)
        if op == "loginCms" and answer is None:
            answer = _ta_xml("NUEVO", (_now() + datetime.timedelta(hours=12)).isoformat())
        if callable(answer):
            answer = answer(kwargs)
        if isinstance(answer, BaseException):
            raise answer
        return answer

    def build(self, url: str):
        self.builds.append(url)
        service = SimpleNamespace(**{
            op: (lambda op: lambda **kwargs: self._next(op, kwargs))(op) for op in self.queues
        })
        return SimpleNamespace(service=service)

    def count(self, op: str) -> int:
        return self.events.count(op)


def _provider(*, homo: bool = True, prod: bool = True) -> PlatformCredentialProvider:
    settings = MagicMock(
        afip_platform_cert="c" if prod else "", afip_platform_key="k" if prod else "",
        afip_platform_cuit=CUIT if prod else "",
        afip_platform_cert_homo="c" if homo else "", afip_platform_key_homo="k" if homo else "",
        afip_platform_cuit_homo=CUIT if homo else "",
    )
    return PlatformCredentialProvider(settings=settings)


def _request(ambiente: str = "homologacion", hook=None, cuit_emisor: str = "20111111112") -> CAERequest:
    return CAERequest(
        account_id="acc", fiscal_document_id="doc-1", comprobante_type="factura_c",
        punto_de_venta=3, number=1, total=100.0, cuit_emisor=cuit_emisor,
        ambiente=ambiente, on_submit_start=hook,
    )


class Scenario:
    def __init__(self, ticket: WsaaTicket | None = None, *, provider=None, **queues):
        self.events: list[str] = []
        self.cache = MemoryCache(self.events, ticket)
        self.arca = FakeArca(self.events, **queues)
        self.adapter = WSFEAdapter(platform_provider=provider or _provider(), ticket_cache=self.cache)
        self.marks: list[int] = []

    async def hook(self, numero: int) -> None:
        self.events.append("mark")
        self.marks.append(numero)

    def _patched(self):
        return (
            patch.object(wsfe_module, "_build_zeep_client", self.arca.build),
            patch.object(self.adapter, "_sign_tra", return_value="cms"),
        )

    async def token(self, ambiente: str = "homologacion"):
        soap, sign = self._patched()
        with soap, sign:
            return await self.adapter._get_wsaa_token(_request(ambiente))

    async def emit(self, **kwargs):
        soap, sign = self._patched()
        with soap, sign:
            return await self.adapter.request_cae(_request(hook=self.hook, **kwargs))

    async def reconcile(self, numero: int = 7):
        soap, sign = self._patched()
        with soap, sign:
            return await self.adapter.reconcile_submitted(_request(), numero)


DOWN = RuntimeError("El CEE ya posee un TA valido para el acceso al WSN solicitado")


# ── 4.1 — D6: vigencia ───────────────────────────────────────────────────────

class TestValidity:
    async def test_more_than_30_minutes_is_reused(self):
        s = Scenario(_ticket("VIEJO", 45))

        token, sign = await s.token()

        assert (token, sign) == (_secret("TOKEN-VIEJO"), _secret("SIGN-VIEJO"))
        assert s.events == ["cache_get"]

    @pytest.mark.parametrize("minutes", [29, 11])
    async def test_refresh_margin_logs_in_and_saves(self, minutes):
        s = Scenario(_ticket("VIEJO", minutes), login=[None])

        token, _ = await s.token()

        assert token == _secret("TOKEN-NUEVO")
        assert s.events == ["cache_get", "loginCms", "cache_set"]
        assert s.cache.entries[KEY_HOMO].token == token

    @pytest.mark.parametrize("failure", [DOWN, ImportError("zeep"), OSError("red caída")])
    async def test_refresh_margin_failed_login_uses_the_saved_ticket_for_any_reason(self, failure):
        s = Scenario(_ticket("VIEJO", 20), login=[failure])

        token, _ = await s.token()

        assert token == _secret("TOKEN-VIEJO")
        assert s.events == ["cache_get", "loginCms", "cache_get"]

    async def test_refresh_margin_uses_the_ticket_already_read_if_the_reread_finds_nothing(self):
        """La relectura puede fallar (fallo abierto): el TA leído antes sigue sirviendo."""
        s = Scenario(_ticket("VIEJO", 20), login=[DOWN])
        first_read = s.cache.get

        async def only_once(key):
            found = await first_read(key)
            s.cache.entries.clear()
            return found

        s.cache.get = only_once

        token, _ = await s.token()

        assert token == _secret("TOKEN-VIEJO")

    @pytest.mark.parametrize("minutes", [9, -60])
    async def test_at_or_below_the_floor_is_never_used(self, minutes):
        s = Scenario(_ticket("VIEJO", minutes), login=[DOWN])

        with pytest.raises(RuntimeError, match="TA valido"):
            await s.token()

        assert s.events == ["cache_get", "loginCms", "cache_get"]

    async def test_failed_login_rereads_once_and_uses_what_another_process_saved(self):
        s = Scenario(login=[DOWN])
        s.cache.appears_on_reread = _ticket("AJENO", 700)

        token, _ = await s.token()

        assert token == _secret("TOKEN-AJENO")
        assert s.events.count("cache_get") == 2

    async def test_failed_login_without_any_ticket_raises_the_login_error(self):
        s = Scenario(login=[DOWN])

        with pytest.raises(RuntimeError, match="TA valido"):
            await s.token()

    @pytest.mark.parametrize(
        "expiration", [None, "mañana", "2099-01-01T00:00:00"],
        ids=["ausente", "ilegible", "sin_huso"],
    )
    async def test_unknown_expiry_is_used_but_never_saved(self, expiration):
        s = Scenario(login=[_ta_xml("NUEVO", expiration)])

        token, _ = await s.token()

        assert token == _secret("TOKEN-NUEVO")
        assert "cache_set" not in s.events

    async def test_the_saved_expiry_is_the_one_wsaa_returned(self):
        expiration = "2099-06-23T12:00:00.000-03:00"
        s = Scenario(login=[_ta_xml("NUEVO", expiration)])

        await s.token()

        assert s.cache.entries[KEY_HOMO].expires_at == datetime.datetime.fromisoformat(expiration)


# ── 4.2 — ambiente ───────────────────────────────────────────────────────────

class TestEnvironment:
    @pytest.mark.parametrize("ambiente", ["homologacion", "produccion"])
    @pytest.mark.parametrize(
        ("homo", "prod"), [(True, True), (True, False), (False, True), (False, False)],
        ids=["los_dos", "solo_homo", "solo_prod", "ninguno"],
    )
    async def test_credential_is_required_before_looking_at_the_cache(self, homo, prod, ambiente):
        configured = homo if ambiente == "homologacion" else prod
        s = Scenario(provider=_provider(homo=homo, prod=prod))
        for name in ("homologacion", "produccion"):
            s.cache.entries[f"{CUIT}:wsfe:{name}"] = _ticket(name, 600)

        if configured:
            token, _ = await s.token(ambiente)
            assert token == _secret(f"TOKEN-{ambiente}")
        else:
            with pytest.raises(RuntimeError, match="no configurado"):
                await s.token(ambiente)
            assert s.events == []


# ── 4.3 — D7 en la emisión ───────────────────────────────────────────────────

@pytest.mark.parametrize("code", [600, 601])
class TestRenewalOnEmission:
    async def test_cached_ticket_is_renewed_and_the_query_repeated_once(self, code):
        s = Scenario(
            _ticket("VIEJO", 600), login=[None],
            ultimo=[_rejection(code), _ultimo(41)], solicitar=[_approved(42)],
        )

        response = await s.emit()

        assert response.is_approved is True
        assert s.events == [
            "cache_get", "FECompUltimoAutorizado", "loginCms", "cache_set",
            "FECompUltimoAutorizado", "mark", "FECAESolicitar",
        ]
        assert s.arca.tokens["FECompUltimoAutorizado"] == [
            _secret("TOKEN-VIEJO"), _secret("TOKEN-NUEVO")]
        assert s.arca.tokens["FECAESolicitar"] == [_secret("TOKEN-NUEVO")]
        assert s.marks == [42]
        assert s.cache.entries[KEY_HOMO].token == _secret("TOKEN-NUEVO")

    async def test_a_fresh_ticket_is_not_renewed(self, code):
        s = Scenario(login=[None], ultimo=[_rejection(code)])

        response = await s.emit()

        assert response.error_code == "WSFE_ERROR" and str(code) in response.error_detail
        assert s.arca.count("loginCms") == 1
        assert s.marks == [] and s.arca.count("FECAESolicitar") == 0

    async def test_new_ticket_also_rejected_is_the_usual_error_with_one_login(self, code):
        s = Scenario(
            _ticket("VIEJO", 600), login=[None], ultimo=[_rejection(code), _rejection(code)])

        response = await s.emit()

        assert response.error_code == "WSFE_ERROR" and str(code) in response.error_detail
        assert response.submitted is False
        assert s.arca.count("loginCms") == 1 and s.marks == []
        # Las demás cuentas siguen teniendo un TA utilizable.
        assert KEY_HOMO in s.cache.entries

    async def test_failed_login_uses_a_different_cached_ticket(self, code):
        s = Scenario(
            _ticket("VIEJO", 600), login=[DOWN],
            ultimo=[_rejection(code), _ultimo(41)], solicitar=[_approved(42)],
        )
        s.cache.appears_on_reread = _ticket("AJENO", 700)

        response = await s.emit()

        assert response.is_approved is True
        assert s.arca.tokens["FECAESolicitar"] == [_secret("TOKEN-AJENO")]
        assert s.arca.count("loginCms") == 1

    async def test_failed_login_without_another_ticket_keeps_the_rejection_and_the_row(self, code):
        s = Scenario(_ticket("VIEJO", 600), login=[DOWN], ultimo=[_rejection(code)])

        response = await s.emit()

        assert response.error_code == "WSFE_ERROR" and str(code) in response.error_detail
        assert s.arca.count("FECompUltimoAutorizado") == 1
        assert s.cache.entries[KEY_HOMO].token == _secret("TOKEN-VIEJO")
        assert s.marks == []

    async def test_after_a_margin_login_there_is_no_second_one(self, code):
        s = Scenario(_ticket("VIEJO", 20), login=[None], ultimo=[_rejection(code)])

        response = await s.emit()

        assert response.error_code == "WSFE_ERROR"
        assert s.arca.count("loginCms") == 1

    async def test_after_a_failed_margin_login_there_is_no_second_one(self, code):
        s = Scenario(_ticket("VIEJO", 20), login=[DOWN], ultimo=[_rejection(code)])

        response = await s.emit()

        assert response.error_code == "WSFE_ERROR"
        assert s.arca.count("loginCms") == 1


async def test_other_error_codes_do_not_renew():
    s = Scenario(_ticket("VIEJO", 600), ultimo=[_rejection(10016)])

    response = await s.emit()

    assert response.error_code == "WSFE_ERROR"
    assert s.arca.count("loginCms") == 0


# ── 4.4 — D7 en la reconciliación ────────────────────────────────────────────

@pytest.mark.parametrize("code", [600, 601])
class TestRenewalOnReconciliation:
    async def test_fecompconsultar_is_renewed_once(self, code):
        s = Scenario(_ticket("VIEJO", 600), login=[None], consultar=[_rejection(code), _found()])

        rec = await s.reconcile()

        assert rec.outcome == "authorized"
        assert s.arca.tokens["FECompConsultar"] == [
            _secret("TOKEN-VIEJO"), _secret("TOKEN-NUEVO")]

    async def test_still_rejected_after_renewal_is_unknown(self, code):
        s = Scenario(
            _ticket("VIEJO", 600), login=[None], consultar=[_rejection(code), _rejection(code)])

        rec = await s.reconcile()

        assert (rec.outcome, rec.error_code) == ("unknown", str(code))
        assert s.arca.count("loginCms") == 1
        assert s.arca.count("FECAESolicitar") == 0

    async def test_the_602_cross_check_renews_when_nothing_was_renewed_before(self, code):
        s = Scenario(
            _ticket("VIEJO", 600), login=[None],
            consultar=[_rejection(602)], ultimo=[_rejection(code), _ultimo(6)],
        )

        rec = await s.reconcile()

        assert (rec.outcome, rec.ultimo_autorizado) == ("not_found", 6)
        assert s.arca.count("loginCms") == 1

    async def test_one_renewal_per_invocation(self, code):
        s = Scenario(
            _ticket("VIEJO", 600), login=[None],
            consultar=[_rejection(code), _rejection(602)], ultimo=[_rejection(code)],
        )

        rec = await s.reconcile()

        assert (rec.outcome, rec.error_code) == ("unknown", "RECONCILE_602_SIN_CROSSCHECK")
        assert s.arca.count("loginCms") == 1

    async def test_consulta_de_solo_lectura_also_renews(self, code):
        s = Scenario(_ticket("VIEJO", 600), login=[None], consultar=[_rejection(code), _found()])

        soap, sign = s._patched()
        with soap, sign:
            rec = await s.adapter.consultar_comprobante(_request(), 7)

        assert rec.outcome == "authorized"


# ── 4.5 — reglas intactas ────────────────────────────────────────────────────

class _DocRepo:
    """Repository del relay: registra el orden de las escrituras."""

    def __init__(self, events: list):
        self.events = events

    async def mark_submit_started(self, **kwargs):
        self.events.append("mark")

    async def update_authorized(self, **kwargs):
        self.events.append("save_cae")
        return True

    async def freeze_unconfirmed(self, **kwargs):
        self.events.append("freeze")

    async def update_retry(self, **kwargs):
        self.events.append("retry")


class TestInvariants:
    @pytest.mark.parametrize("code", [600, 601])
    async def test_rejection_on_fecaesolicitar_freezes_and_never_renews(self, code):
        s = Scenario(_ticket("VIEJO", 600), ultimo=[_ultimo(41)], solicitar=[_rejection(code)])

        response = await s.emit()

        assert response.error_code == "CAE_SUBMIT_UNCONFIRMED" and response.submitted is True
        assert s.arca.count("FECAESolicitar") == 1
        assert s.arca.count("loginCms") == 0
        assert s.events == [
            "cache_get", "FECompUltimoAutorizado", "mark", "FECAESolicitar"]

    async def test_the_mark_carries_the_number_of_the_last_query_after_a_renewal(self):
        s = Scenario(
            _ticket("VIEJO", 600), login=[None],
            ultimo=[_rejection(600), _ultimo(90)], solicitar=[_approved(91)],
        )

        await s.emit()

        assert s.marks == [91]
        assert s.events.index("mark") < s.events.index("FECAESolicitar")
        assert s.arca.solicited[0]["FeDetReq"]["FECAEDetRequest"][0]["CbteDesde"] == 91

    async def test_no_cache_operation_between_the_mark_and_the_saved_cae(self):
        s = Scenario(login=[None], ultimo=[_ultimo(41)], solicitar=[_approved(42)])
        soap, sign = s._patched()
        document = {
            "id": "doc-1", "status": "pending_cae", "account_id": "acc", "comprobante_type": "factura_c",
            "punto_de_venta": 3, "number": 1, "total": "100.00", "cuit": "20111111112",
            "ambiente": "homologacion", "attempts": 0, "arca_requested_number": None,
            "cae_submit_started_at": None,
        }

        with soap, sign:
            await CAERelayProcessor(adapter=s.adapter, repo=_DocRepo(s.events)).process_document(document)

        after_mark = s.events[s.events.index("mark"):]
        assert "FECAESolicitar" in after_mark and "save_cae" in after_mark
        assert not [e for e in after_mark if e.startswith("cache_") or e == "loginCms"]

    async def test_a_marked_document_is_only_reconciled(self):
        s = Scenario(_ticket("VIEJO", 600), consultar=[_found()])
        soap, sign = s._patched()
        document = {
            "id": "doc-1", "status": "pending_cae", "account_id": "acc", "comprobante_type": "factura_c",
            "punto_de_venta": 3, "number": 1, "total": "100.00", "cuit": "20111111112",
            "ambiente": "homologacion", "attempts": 1, "arca_requested_number": 7,
            "cae_submit_started_at": _now(),
        }

        with soap, sign:
            await CAERelayProcessor(adapter=s.adapter, repo=_DocRepo(s.events)).process_document(document)

        assert s.arca.count("FECAESolicitar") == 0
        assert s.arca.count("loginCms") == 0
        assert s.arca.count("FECompConsultar") == 1


# ── 4.6 — presupuesto de tiempo ──────────────────────────────────────────────

_BRANCHES = {
    # nombre: (minutos del ticket guardado | None, colas, reconcilia)
    "sin_ticket": (None, dict(login=[None], ultimo=[_ultimo(1)], solicitar=[_approved(2)]), False),
    "reuso": (600, dict(ultimo=[_ultimo(1)], solicitar=[_approved(2)]), False),
    "rechazado_y_renovado": (
        600, dict(login=[None], ultimo=[_rejection(600), _ultimo(1)], solicitar=[_approved(2)]),
        False),
    "rechazado_y_login_caido": (
        600, dict(login=[DOWN], ultimo=[_rejection(600), _ultimo(1)], solicitar=[_approved(2)]),
        False),
    "margen_login_caido": (
        20, dict(login=[DOWN], ultimo=[_ultimo(1)], solicitar=[_approved(2)]), False),
    "reconciliacion_renovada_con_cross_check": (
        600, dict(login=[None], consultar=[_rejection(600), _rejection(602)], ultimo=[_ultimo(6)]),
        True),
    "cross_check_renovado": (
        600, dict(login=[None], consultar=[_rejection(602)], ultimo=[_rejection(601), _ultimo(6)]),
        True),
}
_SOAP_OPS = ("loginCms", "FECompUltimoAutorizado", "FECompConsultar", "FECAESolicitar")


@pytest.mark.parametrize("branch", list(_BRANCHES))
async def test_real_calls_of_each_branch_fit_the_budget(branch):
    minutes, queues, reconciles = _BRANCHES[branch]
    s = Scenario(
        None if minutes is None else _ticket("VIEJO", minutes),
        **{name: list(values) for name, values in queues.items()},
    )
    if branch == "rechazado_y_login_caido":
        s.cache.appears_on_reread = _ticket("AJENO", 700)

    result = await (s.reconcile() if reconciles else s.emit())

    assert (result.outcome != "unknown") if reconciles else result.is_approved
    clients = len(s.arca.builds)
    operations = sum(s.arca.count(op) for op in _SOAP_OPS)
    queries = s.arca.count("cache_get") + s.arca.count("cache_set")
    assert clients <= 2 and operations <= 4 and queries <= 2, (clients, operations, queries)
    assert s.arca.count("loginCms") <= 1
    assert len([u for u in s.arca.builds if "wsfev1" in u]) == 1, "un solo cliente de WSFEv1"


# ── 4.7 / D12 — secretos y rastro ────────────────────────────────────────────

SENTINELS = [_secret(f"{kind}-{name}") for kind in ("TOKEN", "SIGN") for name in ("VIEJO", "NUEVO", "AJENO")]
# Lo que un mensaje ajeno al pedido SOAP podría repetir: el TA que estaba en juego.
ECHO = f"{_secret('TOKEN-VIEJO')} {_secret('SIGN-VIEJO')}"


def _echo(exc_type, prefix: str = ""):
    """Un error de transporte que repite el `Auth` que se le mandó a ARCA."""
    return lambda kwargs: exc_type(f"{prefix}{kwargs['Auth']['Token']} {kwargs['Auth']['Sign']}")


def _assert_clean(caplog, *texts):
    haystack = caplog.text + " ".join(str(t) for t in texts if t)
    assert [s for s in SENTINELS if s in haystack] == []


class TestSecrets:
    @pytest.mark.parametrize(
        ("minutes", "queues"),
        [
            (600, dict(ultimo=[_echo(RuntimeError)])),
            (600, dict(ultimo=[_ultimo(1)], solicitar=[_echo(OSError)])),
            (600, dict(ultimo=[_ultimo(1)], solicitar=[_echo(TypeError)])),
            (600, dict(ultimo=[_rejection(600)], login=[RuntimeError(ECHO)])),
            (600, dict(ultimo=[_rejection(600), _rejection(600)], login=[None])),
            (20, dict(login=[RuntimeError(ECHO)], ultimo=[_echo(RuntimeError)])),
            (5, dict(login=[RuntimeError("caído")])),
            (600, dict(ultimo=[_echo(RuntimeError, "el representante ")])),
            (600, dict(login=[None], ultimo=[_rejection(600), _echo(RuntimeError)])),
        ],
        ids=["ultimo", "envio_sin_confirmar", "envio_no_salio", "renovacion_caida",
             "rechazo_doble", "margen", "piso", "delegacion", "tras_renovar"],
    )
    async def test_emission_failures_never_show_the_ticket(self, minutes, queues, caplog):
        s = Scenario(_ticket("VIEJO", minutes), **queues)

        with caplog.at_level(logging.DEBUG):
            response = await s.emit()

        assert response.is_approved is False
        _assert_clean(caplog, response.error_detail, response.error_code)

    async def test_rejected_result_message_is_clean(self, caplog):
        det = SimpleNamespace(
            Resultado="R", Observaciones=SimpleNamespace(Obs=[SimpleNamespace(Code=10016, Msg=ECHO)]))
        s = Scenario(
            _ticket("VIEJO", 600), ultimo=[_ultimo(1)],
            solicitar=[SimpleNamespace(FeDetResp=SimpleNamespace(FECAEDetResponse=[det]))])

        with caplog.at_level(logging.DEBUG):
            response = await s.emit()

        assert response.error_code == "10016"
        _assert_clean(caplog, response.error_detail)

    @pytest.mark.parametrize(
        "queues",
        [
            dict(consultar=[_echo(OSError)]),
            dict(consultar=[_rejection(600), _echo(OSError)], login=[None]),
            dict(consultar=[_rejection(602)], ultimo=[_echo(OSError)]),
        ],
        ids=["consulta", "consulta_tras_renovar", "cross_check"],
    )
    async def test_reconciliation_failures_never_show_the_ticket(self, queues, caplog):
        s = Scenario(_ticket("VIEJO", 600), **queues)

        with caplog.at_level(logging.DEBUG):
            rec = await s.reconcile()

        assert rec.outcome == "unknown"
        _assert_clean(caplog, rec.error_detail)

    @pytest.mark.parametrize(
        ("minutes", "queues", "motivo"),
        [
            (None, dict(login=[None]), "sin_ticket"),
            (20, dict(login=[None]), "por_vencer"),
        ],
    )
    async def test_each_login_leaves_a_trace_without_secrets_or_cuit(
        self, minutes, queues, motivo, caplog,
    ):
        s = Scenario(None if minutes is None else _ticket("VIEJO", minutes), **queues)

        with caplog.at_level(logging.INFO):
            await s.token()

        traces = [r.getMessage() for r in caplog.records if "ingreso a WSAA" in r.getMessage()]
        assert len(traces) == 1
        assert "homologacion" in traces[0] and motivo in traces[0] and "vence=" in traces[0]
        assert CUIT not in traces[0] and "relaciones" not in traces[0]
        _assert_clean(caplog)

    async def test_trace_counts_the_relations_without_listing_them(self, caplog):
        sso = (
            '<sso version="2.0"><operation><login><relations>'
            '<relation key="20111111112" reltype="4"/><relation key="30000000007" reltype="4"/>'
            '</relations></login></operation></sso>'
        )
        token = base64.b64encode(sso.encode()).decode()
        xml = _ta_xml("NUEVO", "2099-01-01T00:00:00+00:00").replace(_secret("TOKEN-NUEVO"), token)
        s = Scenario(login=[xml])

        with caplog.at_level(logging.INFO):
            await s.token()

        assert "relaciones=2" in caplog.text
        assert "20111111112" not in caplog.text and "30000000007" not in caplog.text
        assert token not in caplog.text

    async def test_renewal_trace_says_rejected(self, caplog):
        s = Scenario(_ticket("VIEJO", 600), login=[None], consultar=[_rejection(600), _found()])

        with caplog.at_level(logging.INFO):
            await s.reconcile()

        assert "motivo=rechazado" in caplog.text
