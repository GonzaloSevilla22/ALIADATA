"""v31-wsaa-ticket-cache — caché del TA de WSAA del representante, en Postgres.

Implementa el puerto `TicketCache` sobre `public.platform_wsaa_tickets`:

- **Ambientes habilitados** (D11): en uno apagado no se lee ni se escribe.
- **Cifrado** (D5): AES-256-GCM con una clave derivada (HKDF-SHA256) de la clave
  privada del representante de ESE ambiente, y la identidad de la fila como dato
  autenticado. Leer la base no alcanza para facturar, un ticket no sirve en el
  otro ambiente y rotar la clave privada invalida lo guardado.
- **Fallo abierto** (D8): cualquier error o demora es «sin ticket». Del error se
  registra el TIPO, nunca el mensaje ni el contenido.

La política de vigencia y de renovación es del adapter (`wsfe_adapter.py`).
"""
from __future__ import annotations

import datetime
import json
import logging
import os
import re
from typing import TYPE_CHECKING

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from backend.services.fiscal.ticket_cache_port import TicketCache, WsaaTicket

if TYPE_CHECKING:
    from backend.repositories.platform_wsaa_ticket_repository import PlatformWsaaTicketRepository
    from backend.services.fiscal.platform_credential_provider import PlatformCredentialProvider

logger = logging.getLogger(__name__)

_AMBIENTES = ("homologacion", "produccion")
_APAGAR = "ninguno"
_FORMAT_VERSION = b"\x01"
_NONCE_BYTES = 12
_KDF_CONTEXT = b"aliadata/wsaa-ticket/v1"


class TicketIlegibleError(Exception):
    """El ticket guardado no se puede descifrar o autenticar."""


def ambientes_habilitados(raw: str) -> frozenset[str]:
    """Parsea `AFIP_TA_CACHE_AMBIENTES`. Nunca levanta.

    `ninguno` apaga todo, aunque venga acompañado. Un nombre desconocido no
    habilita nada y deja una advertencia.
    """
    names = [part.strip().lower() for part in (raw or "").split(",") if part.strip()]
    if _APAGAR in names:
        return frozenset()
    unknown = [name for name in names if name not in _AMBIENTES]
    if unknown:
        logger.warning(
            "AFIP_TA_CACHE_AMBIENTES: nombres desconocidos ignorados %s (válidos: %s, o '%s').",
            unknown, ", ".join(_AMBIENTES), _APAGAR,
        )
    return frozenset(name for name in names if name in _AMBIENTES)


def _identity(ambiente: str, servicio: str, cuit: str) -> bytes:
    return "|".join((ambiente, servicio, cuit)).encode("utf-8")


def _derive_key(private_key_pem: bytes, identity: bytes) -> bytes:
    """Clave de cifrado del ticket, desde el DER normalizado de la clave privada."""
    der = serialization.load_pem_private_key(private_key_pem, password=None).private_bytes(
        serialization.Encoding.DER,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    )
    return HKDF(
        algorithm=hashes.SHA256(),
        length=32,
        salt=None,
        info=_KDF_CONTEXT + b"\x00" + identity,
    ).derive(der)


def encrypt_ticket(
    ticket: WsaaTicket, private_key_pem: bytes, *, ambiente: str, servicio: str, cuit: str,
) -> bytes:
    """versión (1) ‖ nonce (12) ‖ AES-256-GCM(token, sign, vencimiento)."""
    identity = _identity(ambiente, servicio, cuit)
    plaintext = json.dumps(
        {"token": ticket.token, "sign": ticket.sign, "expires_at": ticket.expires_at.isoformat()}
    ).encode("utf-8")
    nonce = os.urandom(_NONCE_BYTES)
    sealed = AESGCM(_derive_key(private_key_pem, identity)).encrypt(
        nonce, plaintext, _FORMAT_VERSION + identity,
    )
    return _FORMAT_VERSION + nonce + sealed


def decrypt_ticket(
    blob: bytes, private_key_pem: bytes, *, ambiente: str, servicio: str, cuit: str,
) -> WsaaTicket:
    """Inversa de `encrypt_ticket`. Toda falla es `TicketIlegibleError`."""
    if blob[:1] != _FORMAT_VERSION:
        raise TicketIlegibleError("versión de formato desconocida")
    identity = _identity(ambiente, servicio, cuit)
    nonce, sealed = blob[1:1 + _NONCE_BYTES], blob[1 + _NONCE_BYTES:]
    key = _derive_key(private_key_pem, identity)
    try:
        plaintext = AESGCM(key).decrypt(nonce, sealed, _FORMAT_VERSION + identity)
        data = json.loads(plaintext)
        ticket = WsaaTicket(
            token=data["token"],
            sign=data["sign"],
            expires_at=datetime.datetime.fromisoformat(data["expires_at"]),
        )
    except Exception as exc:
        # `from None`: la causa de un JSON roto lleva el texto descifrado.
        raise TicketIlegibleError(type(exc).__name__) from None
    return ticket


class PlatformPostgresTicketCache(TicketCache):
    """Caché del TA compartida entre cuentas: una fila por ambiente."""

    def __init__(
        self,
        repo: "PlatformWsaaTicketRepository",
        provider: "PlatformCredentialProvider",
        ambientes: frozenset[str],
    ) -> None:
        self._repo = repo
        self._provider = provider
        self._ambientes = ambientes

    def _row_for(self, key: str) -> tuple[str, str, str] | None:
        """(ambiente, servicio, cuit) de la key, o None si la caché no aplica."""
        try:
            cuit, servicio, ambiente = key.split(":")
        except ValueError:
            logger.warning("Caché del TA: key con formato inesperado; no se usa.")
            return None
        if ambiente not in self._ambientes:
            return None
        cuit = re.sub(r"[\s-]", "", cuit)
        if not re.fullmatch(r"[0-9]{11}", cuit):
            logger.warning(
                "Caché del TA: el CUIT del representante de %s no tiene once dígitos; no se usa.",
                ambiente,
            )
            return None
        return ambiente, servicio, cuit

    async def get(self, key: str) -> WsaaTicket | None:
        row_id = self._row_for(key)
        if row_id is None:
            return None
        ambiente, servicio, cuit = row_id
        try:
            row = await self._repo.fetch(ambiente, servicio, cuit)
            if row is None:
                return None
            blob, expires_at = row
            ticket = decrypt_ticket(
                blob, self._provider.get_key(ambiente),
                ambiente=ambiente, servicio=servicio, cuit=cuit,
            )
            if ticket.expires_at != expires_at:
                raise TicketIlegibleError("el vencimiento de la fila no es el del ticket")
        except Exception as exc:
            logger.warning(
                "Caché del TA (%s): no se pudo leer (%s); se sigue sin ticket guardado.",
                ambiente, type(exc).__name__,
            )
            return None
        return ticket

    async def set(self, key: str, ticket: WsaaTicket) -> None:
        row_id = self._row_for(key)
        if row_id is None:
            return
        ambiente, servicio, cuit = row_id
        try:
            blob = encrypt_ticket(
                ticket, self._provider.get_key(ambiente),
                ambiente=ambiente, servicio=servicio, cuit=cuit,
            )
            await self._repo.save(ambiente, servicio, cuit, blob, ticket.expires_at)
        except Exception as exc:
            logger.warning(
                "Caché del TA (%s): no se pudo guardar (%s); la emisión sigue igual.",
                ambiente, type(exc).__name__,
            )
