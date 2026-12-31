"""
factura-a-b-responsable-inscripto (D17) — credenciales de plataforma por ambiente.

La credencial se elige SÓLO por el `ambiente` del comprobante, sin fallback en
ninguna dirección; si falta, el comprobante no se marca ni se llama a ARCA.

Todos los PEM y CUIT de este archivo son inventados.
"""
from __future__ import annotations

import datetime
import logging
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from backend.core.config import Settings
from backend.services.fiscal import wsfe_adapter as wsfe_module
from backend.services.fiscal.adapter_factory import build_cae_adapter
from backend.services.fiscal.fiscal_document_port import CAERequest
from backend.services.fiscal.platform_credential_provider import PlatformCredentialProvider
from backend.services.fiscal.ticket_cache_port import TicketCache, WsaaTicket
from backend.services.fiscal.wsfe_adapter import WSFEAdapter
from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter

PROD_CERT = "-----BEGIN CERTIFICATE-----\nFAKE-PROD-CERT\n-----END CERTIFICATE-----"
PROD_KEY = "-----BEGIN PRIVATE KEY-----\nFAKE-PROD-KEY-MATERIAL\n-----END PRIVATE KEY-----"
HOMO_CERT = "-----BEGIN CERTIFICATE-----\nFAKE-HOMO-CERT\n-----END CERTIFICATE-----"
HOMO_KEY = "-----BEGIN PRIVATE KEY-----\nFAKE-HOMO-KEY-MATERIAL\n-----END PRIVATE KEY-----"
PROD_CUIT = "20111111112"
HOMO_CUIT = "20123456786"

PROD_SET = {"afip_platform_cert": PROD_CERT, "afip_platform_key": PROD_KEY,
            "afip_platform_cuit": PROD_CUIT}
HOMO_SET = {"afip_platform_cert_homo": HOMO_CERT, "afip_platform_key_homo": HOMO_KEY,
            "afip_platform_cuit_homo": HOMO_CUIT}
EMPTY = {name: "" for name in (*PROD_SET, *HOMO_SET)}

COMBINATIONS = {
    "ninguno": EMPTY,
    "solo_produccion": {**EMPTY, **PROD_SET},
    "solo_homologacion": {**EMPTY, **HOMO_SET},
    "los_dos": {**EMPTY, **PROD_SET, **HOMO_SET},
}
CONFIGURED = {
    "ninguno": set(),
    "solo_produccion": {"produccion"},
    "solo_homologacion": {"homologacion"},
    "los_dos": {"produccion", "homologacion"},
}


def _provider(values: dict) -> PlatformCredentialProvider:
    return PlatformCredentialProvider(settings=Settings(**{**EMPTY, **values}))


def _request(ambiente: str, hook=None) -> CAERequest:
    return CAERequest(
        account_id="acc", fiscal_document_id="doc-1", comprobante_type="factura_c",
        punto_de_venta=3, number=1, total=100.0, cuit_emisor=HOMO_CUIT,
        ambiente=ambiente, on_submit_start=hook,
    )


class _MemoryCache(TicketCache):
    def __init__(self):
        self.entries: dict[str, WsaaTicket] = {}

    async def get(self, key):
        return self.entries.get(key)

    async def set(self, key, ticket):
        self.entries[key] = ticket


# ── Provider ─────────────────────────────────────────────────────────────────

class TestProviderByEnvironment:
    @pytest.mark.parametrize(
        ("ambiente", "cert", "key", "cuit"),
        [("produccion", PROD_CERT, PROD_KEY, PROD_CUIT),
         ("homologacion", HOMO_CERT, HOMO_KEY, HOMO_CUIT)],
    )
    def test_provider_both_sets_returns_the_set_of_the_environment(self, ambiente, cert, key, cuit):
        provider = _provider(COMBINATIONS["los_dos"])

        assert provider.get_cert(ambiente) == cert.encode()
        assert provider.get_key(ambiente) == key.encode()
        assert provider.get_cuit(ambiente) == cuit

    @pytest.mark.parametrize("getter", ["get_cert", "get_key", "get_cuit"])
    def test_provider_getter_without_environment_raises_type_error(self, getter):
        provider = _provider(COMBINATIONS["los_dos"])

        with pytest.raises(TypeError):
            getattr(provider, getter)()

    @pytest.mark.parametrize("getter", ["get_cert", "get_key", "get_cuit"])
    @pytest.mark.parametrize(
        ("combination", "asked"),
        [("solo_produccion", "homologacion"), ("solo_homologacion", "produccion")],
    )
    def test_provider_missing_set_never_falls_back_to_the_other(self, getter, combination, asked):
        provider = _provider(COMBINATIONS[combination])

        with pytest.raises(RuntimeError, match="no configurado") as raised:
            getattr(provider, getter)(asked)

        assert asked in str(raised.value)

    def test_provider_unknown_environment_raises(self):
        provider = _provider(COMBINATIONS["los_dos"])

        with pytest.raises(ValueError, match="ambiente"):
            provider.get_key("testing")

    @pytest.mark.parametrize(
        ("ambiente", "expected"),
        [("produccion", ["AFIP_PLATFORM_CERT", "AFIP_PLATFORM_KEY", "AFIP_PLATFORM_CUIT"]),
         ("homologacion", ["AFIP_PLATFORM_CERT_HOMO", "AFIP_PLATFORM_KEY_HOMO",
                           "AFIP_PLATFORM_CUIT_HOMO"])],
    )
    def test_provider_missing_variables_names_the_environment_variables(self, ambiente, expected):
        assert _provider(EMPTY).missing_variables(ambiente) == expected

    def test_provider_partial_set_lists_only_the_missing_variable(self):
        provider = _provider({**HOMO_SET, "afip_platform_key_homo": ""})

        assert provider.is_configured("homologacion") is False
        assert provider.missing_variables("homologacion") == ["AFIP_PLATFORM_KEY_HOMO"]

    @pytest.mark.parametrize("combination", list(COMBINATIONS))
    def test_provider_is_configured_per_environment_and_any(self, combination):
        provider = _provider(COMBINATIONS[combination])

        for ambiente in ("produccion", "homologacion"):
            assert provider.is_configured(ambiente) is (ambiente in CONFIGURED[combination])
        assert provider.is_configured() is bool(CONFIGURED[combination])


class TestNoKeyMaterialLeaks:
    def test_provider_repr_and_str_hide_both_keys(self):
        provider = _provider(COMBINATIONS["los_dos"])

        rendered = f"{provider!r} {provider}"

        assert "KEY-MATERIAL" not in rendered

    def test_settings_repr_hides_both_keys(self):
        settings = Settings(**COMBINATIONS["los_dos"])

        assert "KEY-MATERIAL" not in f"{settings!r} {settings}"

    async def test_signing_failure_never_logs_or_returns_the_homologation_key(self, caplog):
        adapter = WSFEAdapter(platform_provider=_provider(COMBINATIONS["los_dos"]))

        with caplog.at_level(logging.DEBUG), patch.object(
            wsfe_module, "_build_zeep_client",
        ) as soap:
            response = await adapter.request_cae(_request("homologacion"))

        soap.assert_not_called()
        assert response.is_approved is False
        assert "KEY-MATERIAL" not in caplog.text
        assert "KEY-MATERIAL" not in (response.error_detail or "")


# ── Factory: las cuatro combinaciones por los dos ambientes ──────────────────

class TestFactoryAndAdapterByEnvironment:
    @pytest.mark.parametrize("ambiente", ["produccion", "homologacion"])
    @pytest.mark.parametrize("combination", list(COMBINATIONS))
    async def test_factory_and_request_cae_matrix(self, combination, ambiente):
        adapter = build_cae_adapter(platform_provider=_provider(COMBINATIONS[combination]))
        hook = AsyncMock()

        if combination == "ninguno":
            assert isinstance(adapter, WSFEStubAdapter)
            response = await adapter.request_cae(_request(ambiente, hook))
            assert response.is_approved is (ambiente == "homologacion")
            return

        assert isinstance(adapter, WSFEAdapter)
        if ambiente in CONFIGURED[combination]:
            return  # el camino feliz se cubre con la firma espiada, abajo

        with patch.object(wsfe_module, "_build_zeep_client") as soap, \
                patch.object(adapter, "_sign_tra") as sign:
            response = await adapter.request_cae(_request(ambiente, hook))

        soap.assert_not_called()
        sign.assert_not_called()
        hook.assert_not_awaited()
        assert response.is_approved is False
        assert response.cae is None
        assert response.submitted is False
        assert response.error_code == "PLATFORM_CREDENTIALS_MISSING"
        assert ambiente in response.error_detail
        suffix = "_HOMO" if ambiente == "homologacion" else ""
        assert f"AFIP_PLATFORM_KEY{suffix}" in response.error_detail

    async def test_missing_credential_keeps_the_marked_document_unresolved(self):
        """Un comprobante marcado sólo se reconcilia; sin credencial queda `unknown`."""
        adapter = WSFEAdapter(platform_provider=_provider(COMBINATIONS["solo_produccion"]))

        with patch.object(wsfe_module, "_build_zeep_client") as soap:
            rec = await adapter.reconcile_submitted(_request("homologacion"), requested_number=7)

        soap.assert_not_called()
        assert rec.outcome == "unknown"
        assert "homologacion" in rec.error_detail


class TestAccessTicketByEnvironment:
    async def test_each_environment_signs_with_its_own_set_and_never_shares_ticket(self):
        # Mismo CUIT representante en los dos juegos: la cache igual las separa.
        values = {**COMBINATIONS["los_dos"], "afip_platform_cuit_homo": PROD_CUIT}
        adapter = WSFEAdapter(platform_provider=_provider(values), ticket_cache=_MemoryCache())
        expires = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=12)

        with patch.object(adapter, "_sign_tra", side_effect=lambda cert, key, amb: amb) as sign, \
                patch.object(adapter, "_call_wsaa", new=AsyncMock(
                    side_effect=[("tok-prod", "s1", expires), ("tok-homo", "s2", expires)])):
            production = await adapter._get_wsaa_token(_request("produccion"))
            homologation = await adapter._get_wsaa_token(_request("homologacion"))
            cached_production = await adapter._get_wsaa_token(_request("produccion"))

        assert production == ("tok-prod", "s1")
        assert homologation == ("tok-homo", "s2")
        assert cached_production == ("tok-prod", "s1")
        assert [call.args[:2] for call in sign.call_args_list] == [
            (PROD_CERT.encode(), PROD_KEY.encode()),
            (HOMO_CERT.encode(), HOMO_KEY.encode()),
        ]

    async def test_cached_production_ticket_is_not_used_without_homologation_set(self):
        cache = _MemoryCache()
        expires = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=12)
        await cache.set(f"{PROD_CUIT}:wsfe:produccion", WsaaTicket("tok-prod", "s1", expires))
        adapter = WSFEAdapter(
            platform_provider=_provider(COMBINATIONS["solo_produccion"]), ticket_cache=cache,
        )

        with pytest.raises(RuntimeError, match="no configurado"):
            await adapter._get_wsaa_token(_request("homologacion"))


class TestDelegationMessageUsesTheEnvironmentCuit:
    @pytest.mark.parametrize(
        ("ambiente", "cuit"), [("produccion", PROD_CUIT), ("homologacion", HOMO_CUIT)],
    )
    async def test_delegation_error_names_the_representative_of_the_environment(self, ambiente, cuit):
        adapter = WSFEAdapter(platform_provider=_provider(COMBINATIONS["los_dos"]))

        with patch.object(adapter, "_get_wsaa_token",
                          new=AsyncMock(side_effect=Exception("auth-token-rejected"))):
            response = await adapter.request_cae(_request(ambiente))

        assert response.error_code == "DELEGATION_NOT_AUTHORIZED"
        assert cuit in response.error_detail


class TestProfileShowsTheRepresentativeOfItsEnvironment:
    @pytest.mark.parametrize(
        ("ambiente", "combination", "expected"),
        [("produccion", "los_dos", PROD_CUIT),
         ("homologacion", "los_dos", HOMO_CUIT),
         ("homologacion", "solo_produccion", None),
         ("produccion", "solo_homologacion", None)],
    )
    async def test_get_fiscal_profile_representative_cuit(self, ambiente, combination, expected):
        from backend.services.fiscal import fiscal_profile_service as svc

        repo = MagicMock()
        repo.get_by_account_id = AsyncMock(return_value={"ambiente": ambiente})

        with patch("backend.core.config.settings", Settings(**COMBINATIONS[combination])):
            profile = await svc.get_fiscal_profile(repo, "acc")

        assert profile["platform_representante_cuit"] == expected
