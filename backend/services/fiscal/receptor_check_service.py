"""
receptor-cuit-padron-arca — salida del freno por CUIT observado (D3).

El freno lo decide la base (`_fiscal_receptor_block`). Acá sólo se autoriza, se
comprueba la tenencia del cliente y se llama a la función que lo confirma.
"""
from __future__ import annotations

import uuid

from backend.core.auth import AuthContext
from backend.core.errors import ProblemHTTPException, pg_errors_as_problems
from backend.core.guards import require_account_capability
from backend.core.rbac import CAN_CONFIRM_RECEPTOR
from backend.repositories.client_repository import ClientRepository
from backend.repositories.fiscal_receptor_repository import FiscalReceptorRepository


async def confirm_receptor_cuit(
    repo: FiscalReceptorRepository,
    client_repo: ClientRepository,
    auth: AuthContext,
    account_id: str,
    client_id: uuid.UUID,
    *,
    conn,
) -> None:
    """El dueño o un administrador declara correcto el CUIT de un cliente.

    Errores (RFC 7807): 403 `insufficient_role`, 404 `client_not_found`, 409
    cuando no hay un freno activo (`P0409` de la función: no se confirma por
    adelantado).
    """
    await require_account_capability(conn, auth, CAN_CONFIRM_RECEPTOR)
    if await client_repo.get_by_id(str(client_id), account_id) is None:
        raise ProblemHTTPException(
            status_code=404, detail="Cliente no encontrado", code="client_not_found"
        )
    with pg_errors_as_problems():
        await repo.confirm_receptor_cuit(client_id)
