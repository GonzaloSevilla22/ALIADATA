"""reconciliacion-verifica-comprobante — auditoría de sólo lectura (procedimiento).

Compara cada comprobante `authorized` con lo que ARCA tiene en su número
(`FECompConsultar`). La lógica vive en
`backend/services/fiscal/reconciliation_audit.py` (con tests); este archivo sólo
arma la conexión y el adapter. No tiene opción de aplicar: no corrige nada.

⚠ Contra ARCA producción, sólo con el OK EXPLÍCITO del PO en el momento. Cada
consulta usa el ticket de acceso de WSAA: donde la caché no está habilitada
(`AFIP_TA_CACHE_AMBIENTES`) pide uno nuevo y puede demorar la siguiente factura
real, así que correrla en un horario sin facturación. Donde está habilitada,
puede guardar el ticket cifrado en `platform_wsaa_tickets`; no escribe nada más.

Uso (desde la raíz del repo; la conexión es la del backend, `DATABASE_URL`, y el
adapter real se arma con AFIP_PLATFORM_CERT/KEY/CUIT (y `_HOMO`) como el relay):

    python -m backend.scripts.auditar_comprobantes_autorizados \\
        --limit 1 --tipo factura_c --ambiente produccion

La consola muestra el detalle, con ids: NO va al repositorio. Con
`--evidencia RUTA` además se guarda el resumen publicable (conteos, nombres de
campo y la forma de `FchProceso`).

Exit code: 0 sin diferencias; 1 si algo difiere o no se pudo comprobar; 2 si no
se puede correr.
"""
from __future__ import annotations

import argparse
import asyncio
import os
import sys

import asyncpg

from backend.repositories.fiscal_document_repository import FiscalDocumentRepository
from backend.services.fiscal import reconciliation_audit as audit
from backend.services.fiscal.adapter_factory import build_cae_adapter_from_settings
from backend.services.fiscal.comprobante import COMPROBANTE_AFIP_CODE
from backend.services.fiscal.wsfe_adapter import WSFEAdapter

_SIN_PROBLEMA = {audit.COINCIDE, audit.NO_AUDITABLE}


def _positivo(raw: str) -> int:
    value = int(raw)
    if value < 1:
        raise argparse.ArgumentTypeError("tiene que ser 1 o más")
    return value


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--limit", type=_positivo, help="cantidad máxima, del más nuevo al más viejo")
    parser.add_argument("--tipo", choices=sorted(COMPROBANTE_AFIP_CODE), help="tipo de comprobante")
    parser.add_argument("--ambiente", choices=("homologacion", "produccion"))
    parser.add_argument("--evidencia", help="archivo para el resumen publicable (sin ids ni valores)")
    return parser


async def _run(args: argparse.Namespace) -> int:
    dsn = os.environ.get("DATABASE_URL")
    if not dsn:
        print("Falta DATABASE_URL.")
        return 2
    # Pooler en transaction mode: sin `statement_cache_size=0` los statements
    # preparados chocan (mismo motivo que el pool de core/database.py).
    conn = await asyncpg.connect(dsn, statement_cache_size=0)
    try:
        adapter = build_cae_adapter_from_settings(conn)
        if not isinstance(adapter, WSFEAdapter):
            # El stub diría "no existe" de todo: una auditoría falsa.
            print("No hay certificado de plataforma configurado: no se puede consultar a ARCA.")
            return 2
        repo = audit.ReadOnlyAuditRepository(FiscalDocumentRepository(conn))
        rows = await audit.audit_authorized(
            repo, adapter, limit=args.limit, comprobante_type=args.tipo, ambiente=args.ambiente,
        )
    finally:
        await conn.close()

    print("DETALLE (no copiar al repositorio)")
    for row in rows:
        print(
            f"  {row.comprobante}  {row.doc_id}  {row.comprobante_type}  {row.ambiente or '-'}  "
            f"-> {row.result}  difieren: {', '.join(row.differing) or '-'}  "
            f"sin comprobar: {', '.join(row.unverifiable) or '-'}"
        )
    resumen = audit.evidence_summary(rows)
    print()
    print(resumen, end="")
    if args.evidencia:
        with open(args.evidencia, "w", encoding="utf-8", newline="\n") as salida:
            salida.write(resumen)
    return 0 if all(row.result in _SIN_PROBLEMA for row in rows) else 1


def main() -> int:
    return asyncio.run(_run(build_parser().parse_args()))


if __name__ == "__main__":
    sys.exit(main())
