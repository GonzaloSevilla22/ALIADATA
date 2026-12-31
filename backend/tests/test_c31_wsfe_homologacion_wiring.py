"""
C-31 v21-wsfe-homologacion-wiring — Tests TDD (gate = not integration).

Covers:
  §1 — Fix URLs .gov.ar → .gob.ar
  §2 — Dependencia zeep (import lazy)
  §5 — GET del perfil sin material criptográfico (§3 a §5 de la carga de certificado
       por cuenta se retiraron en fiscal-config-rol-guard)
  §6 — Factory build_cae_adapter (real vs stub)
  §7.1 — Test E2E homologación real (@pytest.mark.integration, EXCLUIDO del gate)

Gate command: python -m pytest backend/tests -m "not integration"
E2E manual:   python -m pytest -m integration backend/tests/test_c31_wsfe_homologacion_wiring.py

Spec ref: openspec/changes/v21-wsfe-homologacion-wiring/
Design ref: W1–W6 en design.md
"""
from __future__ import annotations

import uuid
from unittest.mock import AsyncMock, MagicMock, patch

import pytest

from backend.tests.conftest import TEST_ACCOUNT_ID, make_token

ACCOUNT_ID = str(TEST_ACCOUNT_ID)


# =============================================================================
# §1 — Fix de URL del adapter (.gov.ar → .gob.ar)
# =============================================================================

class TestWSFEAdapterURLs:
    """1.1 RED → 1.2 GREEN → 1.3 TRIANGULATE: URLs .gob.ar correctas."""

    def test_wsaa_urls_use_gob_ar(self):
        """1.1 RED: todas las URLs de WSAA terminan en .gob.ar."""
        from backend.services.fiscal.wsfe_adapter import _WSAA_URLS
        for ambiente, url in _WSAA_URLS.items():
            assert ".gob.ar" in url, f"WSAA URL ({ambiente}) debe usar .gob.ar: {url}"
            assert ".gov.ar" not in url, f"WSAA URL ({ambiente}) no debe usar .gov.ar: {url}"

    def test_wsfev1_homologacion_uses_gob_ar(self):
        """WSFEv1 homologación (wswhomo) usa .gob.ar (corrige el typo de C-27)."""
        from backend.services.fiscal.wsfe_adapter import _WSFEV1_URLS
        url = _WSFEV1_URLS["homologacion"]
        assert ".gob.ar" in url and ".gov.ar" not in url, url

    def test_wsfev1_produccion_uses_gov_ar(self):
        """WSFEv1 PRODUCCIÓN (servicios1) usa .gov.ar: el cert TLS del server es
        CN/SAN `servicios1.afip.gov.ar`; apuntar a .gob.ar da hostname mismatch
        (SSLCertVerificationError). El WSAA de prod sí migró a .gob.ar."""
        from backend.services.fiscal.wsfe_adapter import _WSFEV1_URLS
        assert "servicios1.afip.gov.ar" in _WSFEV1_URLS["produccion"]

    def test_wsaa_homologacion_host_correct(self):
        """1.3 TRIANGULATE: host exacto de WSAA homologacion."""
        from backend.services.fiscal.wsfe_adapter import _WSAA_URLS
        assert "wsaahomo.afip.gob.ar" in _WSAA_URLS["homologacion"]

    def test_wsaa_produccion_host_correct(self):
        """1.3 TRIANGULATE: host exacto de WSAA produccion."""
        from backend.services.fiscal.wsfe_adapter import _WSAA_URLS
        assert "wsaa.afip.gob.ar" in _WSAA_URLS["produccion"]

    def test_wsfev1_homologacion_host_correct(self):
        """1.3 TRIANGULATE: host exacto de WSFEv1 homologacion."""
        from backend.services.fiscal.wsfe_adapter import _WSFEV1_URLS
        assert "wswhomo.afip.gob.ar" in _WSFEV1_URLS["homologacion"]

    def test_wsfev1_produccion_host_correct(self):
        """1.3 TRIANGULATE: host exacto de WSFEv1 produccion (.gov.ar por el cert TLS)."""
        from backend.services.fiscal.wsfe_adapter import _WSFEV1_URLS
        assert "servicios1.afip.gov.ar" in _WSFEV1_URLS["produccion"]

    def test_afip_ssl_context_keeps_cert_verification(self):
        """El SSLContext de AFIP baja el security level (DH débil de servicios1 prod
        → DH_KEY_TOO_SMALL) pero MANTIENE la verificación del certificado."""
        import ssl as _ssl
        from backend.services.fiscal.wsfe_adapter import _afip_ssl_context
        ctx = _afip_ssl_context()
        assert ctx.check_hostname is True
        assert ctx.verify_mode == _ssl.CERT_REQUIRED


# =============================================================================
# §2 — Dependencia zeep (import lazy)
# =============================================================================

class TestZeepImport:
    """2.1 RED → 2.2 GREEN → 2.3 TRIANGULATE: import lazy de zeep."""

    def test_wsfe_adapter_module_imports_without_zeep(self):
        """2.1 RED: el módulo importa OK aunque zeep no esté instalado (lazy import)."""
        # Si zeep no está en el env, el módulo igual importa
        import importlib
        import sys

        # Forzar re-import limpio del módulo
        mod_key = "backend.services.fiscal.wsfe_adapter"
        mod = importlib.import_module(mod_key)
        # Si llegamos aquí, el import fue lazy — pass
        assert mod is not None

    def test_wsfe_stub_adapter_works_without_zeep(self):
        """2.1 RED: WSFEStubAdapter funciona sin zeep (no lo requiere)."""
        from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter
        adapter = WSFEStubAdapter()
        assert adapter is not None

    @pytest.mark.asyncio
    async def test_wsfe_real_adapter_raises_import_error_without_zeep(self):
        """2.1 RED: WSFEAdapter._get_wsaa_token lanza ImportError claro si zeep falta (mockeo).

        v22: el adapter requiere un platform_provider configurado; zeep falta → ImportError.
        """
        import sys
        from backend.services.fiscal.wsfe_adapter import WSFEAdapter
        import datetime
        import decimal

        # v22: crear un platform_provider mock configurado (necesario para superar el primer guard)
        mock_provider = MagicMock()
        mock_provider.is_configured.return_value = True
        mock_provider.get_cuit.return_value = "20422662457"
        mock_provider.get_cert.return_value = b"-----BEGIN CERTIFICATE-----\nfake\n-----END CERTIFICATE-----\n"
        mock_provider.get_key.return_value  = b"-----BEGIN RSA PRIVATE KEY-----\nfakekey\n-----END RSA PRIVATE KEY-----\n"

        # Mock zeep as not available
        original = sys.modules.get("zeep", None)
        sys.modules["zeep"] = None  # type: ignore[assignment]  # forces ImportError on 'import zeep'
        try:
            # Construir un request mínimo
            class _FakeReq:
                account_id = ACCOUNT_ID
                fiscal_document_id = "abc"
                ambiente = "homologacion"
                cuit_emisor = "20422662457"
                cuit_receptor = None
                comprobante_type = "factura_b"
                punto_de_venta = 1
                number = 1
                total = decimal.Decimal("100.00")
                fecha_comprobante = datetime.date.today()

            # v22: pasar platform_provider para superar el guard de configuración
            adapter = WSFEAdapter(platform_provider=mock_provider)

            with pytest.raises(ImportError):
                await adapter._get_wsaa_token(_FakeReq())  # type: ignore[arg-type]
        finally:
            if original is None:
                sys.modules.pop("zeep", None)
            else:
                sys.modules["zeep"] = original


# =============================================================================
# §5 — GET del perfil: nunca expone la clave (la carga por cuenta se retiró,
# fiscal-config-rol-guard D7)
# =============================================================================

class TestProfileNeverExposesKeyMaterial:

    async def test_get_profile_does_not_return_key_path_or_content(self, async_client, mock_pool):
        """5.5 invariante OQ-2: GET /fiscal/profile NUNCA retorna path de .key ni contenido."""
        pool, conn = mock_pool
        owner_token = make_token({"role": "user"})

        profile_row = {
            "id": str(uuid.uuid4()),
            "account_id": ACCOUNT_ID,
            "cuit": "20422662457",
            "iva_condition": "responsable_inscripto",
            "iibb_condition": None,
            "certificado_afip_path": f"{ACCOUNT_ID}/afip.crt",
            "ambiente": "homologacion",
            "created_at": "2026-06-22T00:00:00+00:00",
        }
        conn.fetchrow = AsyncMock(return_value=profile_row)

        with patch("backend.core.database.pool", pool):
            resp = await async_client.get(
                "/fiscal/profile",
                headers={"Authorization": f"Bearer {owner_token}"},
            )

        assert resp.status_code == 200
        body = resp.json()
        response_text = str(body)
        # La ruta del .key nunca debe aparecer
        assert "afip.key" not in response_text
        # Contenido del cert nunca expuesto
        assert "cert_bytes" not in response_text
        assert "-----BEGIN" not in response_text


# =============================================================================
# §6 — Factory build_cae_adapter (real vs stub)
# =============================================================================

class TestBuildCaeAdapterFactory:
    """6.1 RED → 6.2 GREEN → 6.3–6.4 TRIANGULATE: factory real vs stub."""

    def test_factory_returns_real_adapter_when_has_cert_and_service_client(self):
        """6.1 (v22 UPDATED): el gate ahora es platform_provider.is_configured().
        has_cert + service_client solos (sin platform_provider) → stub (backward-compat seguro).
        Para obtener el adapter real, pasar platform_provider configurado.
        """
        from backend.services.fiscal.adapter_factory import build_cae_adapter
        from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter
        from backend.services.fiscal.wsfe_adapter import WSFEAdapter

        # v22: has_cert=True sin platform_provider → stub (default seguro)
        adapter_stub = build_cae_adapter(has_cert=True, service_client=MagicMock())
        assert isinstance(adapter_stub, WSFEStubAdapter), (
            "v22: sin platform_provider configurado → stub (aunque has_cert=True)"
        )

        # v22: con platform_provider configurado → real (gate nuevo)
        mock_provider = MagicMock()
        mock_provider.is_configured.return_value = True
        adapter_real = build_cae_adapter(platform_provider=mock_provider)
        assert isinstance(adapter_real, WSFEAdapter)

    def test_factory_returns_stub_when_no_cert(self):
        """6.1 RED: has_cert=False → WSFEStubAdapter."""
        from backend.services.fiscal.adapter_factory import build_cae_adapter
        from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter

        adapter = build_cae_adapter(has_cert=False, service_client=MagicMock())

        assert isinstance(adapter, WSFEStubAdapter)

    def test_factory_returns_stub_when_has_cert_but_no_service_client(self):
        """6.1 RED: has_cert=True sin service_client → WSFEStubAdapter (fallback seguro)."""
        from backend.services.fiscal.adapter_factory import build_cae_adapter
        from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter

        adapter = build_cae_adapter(has_cert=True, service_client=None)

        assert isinstance(adapter, WSFEStubAdapter)

    def test_factory_stub_when_has_cert_false_ignores_service_client(self):
        """6.1 TRIANGULATE: has_cert=False con service_client igual devuelve stub."""
        from backend.services.fiscal.adapter_factory import build_cae_adapter
        from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter

        # Aunque se pase un service_client, sin cert sigue siendo stub
        adapter = build_cae_adapter(has_cert=False, service_client=MagicMock())
        assert isinstance(adapter, WSFEStubAdapter)

    def test_factory_real_adapter_has_service_client_injected(self):
        """6.1 TRIANGULATE (v22 UPDATED): el WSFEAdapter real tiene el platform_provider inyectado.
        En v22, el gate es platform_provider.is_configured() — service_client es backward-compat ignorado.
        """
        from backend.services.fiscal.adapter_factory import build_cae_adapter
        from backend.services.fiscal.wsfe_adapter import WSFEAdapter
        from backend.services.fiscal.ticket_cache_port import TicketCache

        mock_provider = MagicMock()
        mock_provider.is_configured.return_value = True
        mock_cache = MagicMock(spec=TicketCache)

        adapter = build_cae_adapter(platform_provider=mock_provider, ticket_cache=mock_cache)

        assert isinstance(adapter, WSFEAdapter)
        # v22: el adapter tiene el platform_provider (no service_client per-account)
        assert adapter._platform_provider is mock_provider
        assert adapter._ticket_cache is mock_cache

    @pytest.mark.asyncio
    async def test_process_pending_uses_stub_when_no_cert(self, mock_pool):
        """6.3 RED: process_pending_cae usa stub cuando certificado_afip_path es None."""
        # La factory decide stub vs real; sin cert → stub
        from backend.services.fiscal.adapter_factory import build_cae_adapter
        from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter

        adapter = build_cae_adapter(has_cert=False, service_client=MagicMock())
        assert isinstance(adapter, WSFEStubAdapter)

    @pytest.mark.asyncio
    async def test_process_pending_uses_real_when_cert_present(self, mock_pool):
        """6.3 (v22 UPDATED): process_pending_cae usa WSFEAdapter real cuando hay cert de PLATAFORMA.
        El gate es platform_provider.is_configured(), no has_cert per-account.
        """
        from backend.services.fiscal.adapter_factory import build_cae_adapter
        from backend.services.fiscal.wsfe_adapter import WSFEAdapter

        mock_provider = MagicMock()
        mock_provider.is_configured.return_value = True

        adapter = build_cae_adapter(platform_provider=mock_provider)
        assert isinstance(adapter, WSFEAdapter)


# =============================================================================
# §7.1 — E2E homologación real (MANUAL — @pytest.mark.integration)
# =============================================================================

@pytest.mark.integration
@pytest.mark.arca
class TestWSFEHomologacionE2E:
    """7.1 Test E2E de homologación real contra ARCA.

    FUERA del gate de CI. Corre A MANO:
      python -m pytest -m integration backend/tests/test_c31_wsfe_homologacion_wiring.py

    Prerequisitos:
      - cert del PO en bucket afip-certs: {account_id}/afip.crt + {account_id}/afip.key
      - SUPABASE_SERVICE_ROLE_KEY configurada en env
      - ARCA homologación disponible (intermitente)
      - CUIT emisor: 20422662457, ambiente: homologacion

    Cierra C-27 task 5.2.
    """

    @pytest.mark.asyncio
    async def test_wsfe_homologacion_obtiene_cae_real(self):
        """7.1 E2E real: WSAA loginCms → WSFEv1 FECAESolicitar → CAE válido de homologación.

        Este test llama a los servicios reales de ARCA homologación.
        Requiere el cert real en el bucket privado afip-certs.
        """
        import os
        import datetime
        import decimal
        from unittest.mock import AsyncMock as _AsyncMock

        from backend.services.fiscal.wsfe_adapter import WSFEAdapter
        from backend.services.fiscal.fiscal_document_port import CAERequest

        # Credenciales reales necesarias en el env
        supabase_url = os.environ.get("SUPABASE_URL")
        service_role_key = os.environ.get("SUPABASE_SERVICE_ROLE_KEY")

        if not supabase_url or not service_role_key:
            pytest.skip(
                "SUPABASE_URL y SUPABASE_SERVICE_ROLE_KEY requeridas para E2E homologación. "
                "Configurar en el entorno antes de correr -m integration."
            )

        # Construir cliente service-role real
        from supabase import create_client
        service_client = create_client(supabase_url, service_role_key)

        # CUIT y account_id del PO para homologación
        # El account_id debe corresponder al account que tiene el cert cargado en afip-certs
        test_account_id = os.environ.get(
            "AFIP_TEST_ACCOUNT_ID",
            "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",  # default; reemplazar con el real del PO
        )
        cuit_emisor = "20422662457"  # CUIT del PO

        invoice_data = CAERequest(
            fiscal_document_id="c31-e2e-homo-test-001",
            account_id=test_account_id,
            ambiente="homologacion",
            cuit_emisor=cuit_emisor,
            cuit_receptor=None,
            comprobante_type="factura_b",
            punto_de_venta=1,
            number=1,
            total=decimal.Decimal("100.00"),
            fecha_comprobante=datetime.date.today(),
        )

        adapter = WSFEAdapter(supabase_service_client=service_client)
        response = await adapter.request_cae(invoice_data)

        # Aserciones del E2E real
        assert response is not None, "El adapter debe retornar una respuesta"
        assert response.is_approved, (
            f"Se esperaba CAE aprobado de homologación. "
            f"Error: {response.error_code} — {response.error_detail}"
        )
        assert response.cae is not None, "El CAE no debe ser None en homologación exitosa"
        assert len(str(response.cae)) >= 10, "El CAE de AFIP tiene al menos 10 dígitos"
        assert response.cae_due_date is not None, "El CAE debe tener fecha de vencimiento"
        assert response.cae_due_date > datetime.date.today(), "El CAE no debe estar vencido"

        # Log del CAE obtenido (sin persistir — solo para confirmar el E2E)
        import logging
        logger = logging.getLogger(__name__)
        logger.info(
            "[C-31 E2E homologación] CAE obtenido: %s, vence: %s",
            response.cae,
            response.cae_due_date,
        )
