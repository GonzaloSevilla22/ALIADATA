"""
C-31 v21-wsfe-homologacion-wiring — Factory del adapter CAE (real vs stub).
v21-wsfe-production-hardening — agrega ticket_cache para la cache del TA (D5).
v22-afip-delegation-billing — gate "platform cert configured?" reemplaza has_cert per-account.

build_cae_adapter(platform_provider, ticket_cache) -> FiscalDocumentPort
build_cae_adapter_from_settings(conn)            -> el ÚNICO constructor de producción

v31-wsaa-ticket-cache: `build_cae_adapter_from_settings` exige la conexión de
servicio y arma con ella la caché del TA. Un candado de test
(`test_wsfe_ticket_wiring.py`) falla si otro módulo construye el adapter.

  platform_provider configurado  -> WSFEAdapter real (WSAA + WSFEv1)
  platform_provider no config / None -> WSFEStubAdapter (default seguro)

El `ambiente` (homologacion/produccion) viaja en CAERequest.ambiente y lo resuelve
el adapter internamente (D2), incluida la credencial (D17 de
factura-a-b-responsable-inscripto): la factory entrega el adapter real si hay
ALGÚN juego configurado y el stub sólo si no hay ninguno. Un comprobante cuyo
ambiente no tiene juego recibe el adapter real y falla sin enviar.

Backward-compat: los parámetros has_cert/service_client/account_id se aceptan pero
son ignorados para el gate principal. El gate ahora es el platform_provider (D4 v22).

Default = stub: si el cert de plataforma no está configurado, el comportamiento
de TODAS las cuentas sigue siendo el mismo (no rompe prod). Esta es la invariante
más importante: sin cert de plataforma, ninguna cuenta intenta llamadas reales a AFIP.

Design ref: D4 (v22 gate), W4 (C-31), D5 (v21-wsfe-production-hardening)
"""
from __future__ import annotations
from typing import TYPE_CHECKING

from backend.repositories.platform_wsaa_ticket_repository import PlatformWsaaTicketRepository
from backend.services.fiscal.fiscal_document_port import FiscalDocumentPort
from backend.services.fiscal.platform_ticket_cache import (
    PlatformPostgresTicketCache,
    ambientes_habilitados,
)
from backend.services.fiscal.ticket_cache_port import TicketCache
from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter

if TYPE_CHECKING:
    import asyncpg

    from backend.services.fiscal.platform_credential_provider import PlatformCredentialProvider


def build_cae_adapter(  # noqa: D417 — el gate de ambiente se explica en el docstring
    *,
    # v22: nuevo gate (reemplaza has_cert per-account como criterio de real-vs-stub)
    platform_provider: "PlatformCredentialProvider | None" = None,
    ticket_cache: TicketCache | None = None,
    # Backward-compat (C-27/C-31): aceptados pero ignorados para el gate de delegación.
    # Se mantienen para no romper el código de los relay points legacy.
    has_cert: bool = False,
    service_client=None,
    account_id: str | None = None,
) -> FiscalDocumentPort:
    """Fabrica del adapter CAE — v22 gate: "platform cert configured?".

    ATENCIÓN (fiscal-emision-segura G2, 2026-09-22) — QUÉ NO decide esta factory:
        su gate es "¿hay certificado de plataforma configurado?" y NO
        "¿este documento es de PRODUCCIÓN?". El `ambiente` viaja por documento
        (CAERequest.ambiente, de fiscal_profiles.ambiente) y esta función no lo
        ve. Consecuencia directa: **sin cert de plataforma, un comprobante de
        producción recibe el STUB**, que devolvería un CAE inventado.

        Esa combinación la cierran DOS guards independientes, no esta factory:
          (1) WSFEStubAdapter.request_cae se niega si ambiente == 'produccion';
          (2) CAERelayProcessor.process_document no llama a un adapter que no
              sea WSFEAdapter cuando el doc es de producción.
        Ninguno delega en el otro: (1) cubre cualquier caller futuro que
        construya el stub a mano, (2) cualquier adapter futuro que llegue al
        relay. NO cambiar la firma ni el gate de esta factory sin revisar los
        dos — el default seguro (stub) depende de que sigan puestos.

    Args:
        platform_provider: PlatformCredentialProvider del representante de la plataforma.
            Si es None o sin ningún juego completo (is_configured() == False) → stub.
            Si configurado → WSFEAdapter real con cert de plataforma.
        ticket_cache: puerto de cache del TA (D5). Si es None, el adapter llama
            loginCms en cada invocación (no rompe, pero genera cooldown de WSAA).
            En producción la arma `build_cae_adapter_from_settings`.
        has_cert: (backward-compat, ignorado) era True si la cuenta tenía cert per-account.
        service_client: (backward-compat, ignorado para el gate de delegación).
        account_id: (backward-compat, ignorado).

    Returns:
        WSFEAdapter real si platform_provider está configurado;
        WSFEStubAdapter en cualquier otro caso (default seguro).
    """
    # v22: el gate es "¿hay cert de plataforma configurado?", no "¿la cuenta tiene cert?"
    if platform_provider is not None and platform_provider.is_configured():
        from backend.services.fiscal.wsfe_adapter import WSFEAdapter

        return WSFEAdapter(
            platform_provider=platform_provider,
            ticket_cache=ticket_cache,
        )

    return WSFEStubAdapter()


def build_cae_adapter_from_settings(conn: "asyncpg.Connection") -> FiscalDocumentPort:
    """El adapter de producción: desde la config global y con la caché del TA.

    Args:
        conn: conexión de SERVICIO (`get_service_conn`, o la del script). La
            tabla del ticket no tiene privilegios para ningún otro rol. Es
            obligatoria: sin ella no se arma una caché apagada en silencio.

    Returns:
        WSFEAdapter real si está completo AFIP_PLATFORM_CERT/KEY/CUIT o su juego
        `_HOMO`; WSFEStubAdapter si no hay ninguno (default seguro). La caché
        opera sólo en los ambientes de `AFIP_TA_CACHE_AMBIENTES`.

    Raises:
        TypeError: sin conexión.
    """
    if conn is None:
        raise TypeError("build_cae_adapter_from_settings requiere la conexión de servicio")
    try:
        from backend.core.config import settings
        from backend.services.fiscal.platform_credential_provider import PlatformCredentialProvider
        provider = PlatformCredentialProvider(settings=settings)
    except Exception:
        provider = None  # type: ignore[assignment]

    ticket_cache = None
    if provider is not None and provider.is_configured():
        ticket_cache = PlatformPostgresTicketCache(
            PlatformWsaaTicketRepository(conn),
            provider,
            ambientes_habilitados(settings.afip_ta_cache_ambientes),
        )

    return build_cae_adapter(
        platform_provider=provider,
        ticket_cache=ticket_cache,
    )
