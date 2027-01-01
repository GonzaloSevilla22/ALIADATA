"""Sonda de sólo lectura: ¿qué manda `upsert_fiscal_profile` a la base cuando el
payload no trae `ambiente`? Usa el service y el repository reales con una
conexión falsa que captura los argumentos. No toca ninguna base."""
import asyncio
import os
import sys

os.environ.setdefault("AUTH_ALLOW_HS256_FALLBACK", "true")
os.environ.setdefault("SUPABASE_JWT_SECRET", "x" * 40)
os.environ.setdefault("DATABASE_URL", "postgresql://unused")

sys.path.insert(0, sys.argv[1])

from backend.repositories.fiscal_profile_repository import FiscalProfileRepository  # noqa: E402
from backend.schemas.fiscal import FiscalProfileCreate  # noqa: E402
from backend.services.fiscal import fiscal_profile_service as svc  # noqa: E402


class FakeConn:
    def __init__(self):
        self.args = None

    async def fetchrow(self, query, *args):
        self.args = args
        return {"id": "x"}


async def main():
    auth = {"user_id": "u", "role": "user", "account_role": None, "account_roles": None,
            "account_id": None, "plan": "pro"}
    cases = {
        "sin ambiente en el payload": {"cuit": "20-12345678-6", "iva_condition": "monotributista"},
        "con ambiente=produccion": {"cuit": "20-12345678-6", "iva_condition": "monotributista",
                                    "ambiente": "produccion"},
        "CUIT con dígito verificador inválido": {"cuit": "20-12345678-0", "iva_condition": "monotributista",
                                                 "ambiente": "produccion"},
        "CUIT que no es un CUIT": {"cuit": "cualquier cosa", "iva_condition": "monotributista",
                                   "ambiente": "produccion"},
    }
    for name, body in cases.items():
        conn = FakeConn()
        repo = FiscalProfileRepository(conn)
        try:
            await svc.upsert_fiscal_profile(repo, auth, "00000000-0000-0000-0000-000000000001",
                                            FiscalProfileCreate(**body))
            print(f"{name:40} -> el service acepta; a la base va cuit={conn.args[1]!r} ambiente={conn.args[4]!r}")
        except Exception as exc:  # noqa: BLE001
            print(f"{name:40} -> rechazado: {type(exc).__name__}")


asyncio.run(main())
