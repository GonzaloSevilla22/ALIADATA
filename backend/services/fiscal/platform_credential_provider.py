"""
v22-afip-delegation-billing — PlatformCredentialProvider.

Proveedor del certificado del representante de la plataforma (CRÍTICO — governance).

Lee el cert + key + CUIT del representante desde `settings` (env vars del backend).
Hay un juego por ambiente de ARCA (factura-a-b-responsable-inscripto, D17):
  - produccion:    AFIP_PLATFORM_CERT / AFIP_PLATFORM_KEY / AFIP_PLATFORM_CUIT
  - homologacion:  AFIP_PLATFORM_CERT_HOMO / AFIP_PLATFORM_KEY_HOMO /
                   AFIP_PLATFORM_CUIT_HOMO
El ambiente se pide SIEMPRE de forma explícita y NO hay fallback: un juego que
falta nunca se reemplaza con el del otro ambiente.

La clave privada es el secreto más sensible del sistema: permite firmar TRAs de WSAA
y facturar por CUALQUIER CUIT representado. Restricciones DURAS:
  - NUNCA logueada en ningún nivel (DEBUG, INFO, WARNING, ERROR)
  - NUNCA incluida en __repr__, __str__ u otras representaciones del objeto
  - NUNCA devuelta en ningún endpoint de la API
  - Solo accesible via get_key() en el adapter, justo antes de firmar la TRA

Design ref: D3 (cert de plataforma server-side, OQ-3)
Spec ref: specs/afip-platform-credential/spec.md §"Certificado representante de la plataforma"
"""
from __future__ import annotations

import logging
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from backend.core.config import Settings

logger = logging.getLogger(__name__)


# (atributo interno, variable de entorno) por ambiente.
_ENV_SUFFIX: dict[str, str] = {"produccion": "", "homologacion": "_HOMO"}
_PARTS: tuple[str, ...] = ("cert", "key", "cuit")


class PlatformCredentialMissingError(RuntimeError):
    """Falta el juego de credenciales del ambiente del comprobante (D17).

    Se levanta ANTES de la marca previa y de cualquier llamada a ARCA. El
    mensaje nombra el ambiente y las variables, nunca un valor.
    """

    def __init__(self, ambiente: str, missing: list[str]) -> None:
        super().__init__(
            f"Certificado del representante de plataforma del ambiente '{ambiente}' no configurado. "
            f"Configurar en el backend: {', '.join(missing)}."
        )
        self.ambiente = ambiente
        self.missing = missing


class PlatformCredentialProvider:
    """Proveedor del certificado del representante de la plataforma.

    Diseñado para ser inyectado en WSFEAdapter y build_cae_adapter.
    Inmutable post-construcción (los campos se leen de settings una vez).

    Seguridad:
      - __repr__ y __str__ muestran solo CUITs y si están configurados — nunca el PEM.
      - get_key() retorna bytes; el caller (adapter) lo usa y descarta. No cachear afuera.
      - is_configured() es seguro de llamar en cualquier lugar (no expone material).
    """

    def __init__(self, settings: "Settings") -> None:
        # Los valores se leen en el constructor para que el provider sea inmutable.
        # NUNCA loguear las claves.
        self._sets: dict[str, dict[str, str]] = {
            ambiente: {
                part: (getattr(settings, f"afip_platform_{part}{suffix.lower()}") or "").strip()
                for part in _PARTS
            }
            for ambiente, suffix in _ENV_SUFFIX.items()
        }
        logger.debug("PlatformCredentialProvider: %r", self)

    def _set_for(self, ambiente: str) -> dict[str, str]:
        if ambiente not in _ENV_SUFFIX:
            raise ValueError(
                f"ambiente de ARCA desconocido: {ambiente!r} "
                "(se espera 'produccion' u 'homologacion')"
            )
        return self._sets[ambiente]

    def missing_variables(self, ambiente: str) -> list[str]:
        """Nombres de las variables de entorno que faltan para ese ambiente."""
        values = self._set_for(ambiente)
        return [
            f"AFIP_PLATFORM_{part.upper()}{_ENV_SUFFIX[ambiente]}"
            for part in _PARTS
            if not values[part]
        ]

    def is_configured(self, ambiente: str | None = None) -> bool:
        """True si el juego (cert + key + CUIT) de `ambiente` está completo.

        Sin `ambiente`: True si ALGÚN juego está completo. Es el gate de la
        factory (real vs stub) y no elige ninguna credencial.
        """
        if ambiente is None:
            return any(self.is_configured(name) for name in _ENV_SUFFIX)
        return not self.missing_variables(ambiente)

    def require_configured(self, ambiente: str) -> None:
        """Levanta PlatformCredentialMissingError si el juego está incompleto."""
        missing = self.missing_variables(ambiente)
        if missing:
            raise PlatformCredentialMissingError(ambiente, missing)

    def _get(self, ambiente: str, part: str) -> str:
        value = self._set_for(ambiente)[part]
        if not value:
            raise PlatformCredentialMissingError(
                ambiente, [f"AFIP_PLATFORM_{part.upper()}{_ENV_SUFFIX[ambiente]}"],
            )
        return value

    def get_cert(self, ambiente: str) -> bytes:
        """Certificado del representante del ambiente, como bytes PEM."""
        return self._get(ambiente, "cert").encode("utf-8")

    def get_key(self, ambiente: str) -> bytes:
        """Clave privada del representante del ambiente, como bytes PEM.

        GOVERNANCE CRÍTICO: esta función entrega el secreto más sensible del sistema.
        El caller debe usarla inmediatamente (firmar TRA) y no guardar la referencia.
        """
        return self._get(ambiente, "key").encode("utf-8")

    def get_cuit(self, ambiente: str) -> str:
        """CUIT del representante del ambiente."""
        return self._get(ambiente, "cuit")

    def cuit_or_none(self, ambiente: str) -> str | None:
        """CUIT del representante del ambiente para mostrar, o None."""
        return self._set_for(ambiente)["cuit"] or None

    def __repr__(self) -> str:
        """Representación segura — NO incluye el PEM de la clave privada."""
        states = ", ".join(
            f"{ambiente}(configured={self.is_configured(ambiente)}, "
            f"cuit={values['cuit'] or '<no configurado>'!r})"
            for ambiente, values in self._sets.items()
        )
        return f"PlatformCredentialProvider({states})"

    def __str__(self) -> str:
        """Str seguro — NO incluye el PEM de la clave privada."""
        return self.__repr__()
