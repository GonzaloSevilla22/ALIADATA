"""Sonda de SÓLO LECTURA contra el WSFE de ARCA (tareas 10.2 y 10.4).

Compara los catálogos de ARCA con los del código y consulta con FECompConsultar los
comprobantes de prueba ya autorizados. No emite nada: las únicas operaciones de WSFEv1
que llama son FEParamGet* y FECompConsultar. El acceso (firma del pedido, WSAA, cliente
SOAP y URL) es el del relay, importado de `backend/services/fiscal/wsfe_adapter.py`.

Uso (con el Python del backend, en modo aislado):

    <python> -I <sonda> --cert <cert.pem> --key <clave.key> --expected <esperado.json> \
        --ta-cache <ticket.json> --out <salida.log>
    <python> -I <sonda> --self-test --out <salida.log>

El archivo de --ta-cache guarda el token y el sign: va FUERA del repositorio.
Salida: 0 todo coincide · 1 hay diferencias · 2 uso o configuración · 3 WSAA ya tiene un
ticket vigente (esperar 10 minutos) · 4 error de red o de ARCA.

El repositorio es público: la salida no lleva CUIT, documentos, CAE, hashes ni credenciales.
"""
from __future__ import annotations

import argparse
import asyncio
import datetime
import functools
import hashlib
import json
import logging
import re
import sys
import tempfile
import unicodedata
from decimal import Decimal
from pathlib import Path
from types import SimpleNamespace

sys.dont_write_bytecode = True
REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO))

from zeep import xsd  # noqa: E402
from zeep.exceptions import Fault  # noqa: E402

from backend.core.timezone import today_in_argentina  # noqa: E402
from backend.schemas.common import IVA_RATES  # noqa: E402
from backend.services.fiscal import wsfe_adapter  # noqa: E402
from backend.services.fiscal.comprobante import (  # noqa: E402
    COMPROBANTE_AFIP_CODE,
    COMPROBANTE_LETTER,
    DOC_TIPO_CUIT,
    DOC_TIPO_DNI,
    DOC_TIPO_SIN_IDENTIFICAR,
)
from backend.services.fiscal.fiscal_document_port import CAERequest  # noqa: E402
from backend.services.fiscal.invoice_type_resolver import resolve_invoice_type  # noqa: E402

# Literal vigente en producción de la asignación alícuota → id (medido el 2026-12-31).
PROD_CASE = "CASE g.rate WHEN 2.5 THEN 9 WHEN 5 THEN 8 WHEN 10.5 THEN 4 WHEN 21 THEN 5 WHEN 27 THEN 6 END"
# md5 de `prosrc` (sin CR) de public._fiscal_sale_invoice_plan que deja la última
# migración que la redefine (20261106000001): es el de producción una vez desplegada.
PROD_PLAN_MD5 = "bb0f693b29fb5dcbb72939701edf7f11"

EXIT_OK, EXIT_DIFF, EXIT_USAGE, EXIT_TICKET, EXIT_ARCA = 0, 1, 2, 3, 4


class UsageError(Exception):
    """Argumentos o configuración inválidos."""


class ArcaError(Exception):
    """ARCA o la red no dieron una respuesta utilizable."""


class TicketPending(Exception):
    """WSAA no da un ticket nuevo porque ya hay uno vigente."""


# ── Saneado y hash ───────────────────────────────────────────────────────────

_MASKS = (
    re.compile(r"\b\d{2}-\d{8}-\d\b"),           # CUIT con guiones
    re.compile(r"\b\d{1,3}(?:\.\d{3}){2,}\b"),   # documento con puntos
    re.compile(r"\b[0-9a-fA-F]{40,}\b"),         # hashes y sal
    re.compile(r"[A-Za-z0-9+/_-]{60,}={0,2}"),   # bloques base64 (token, firma, CMS)
    re.compile(r"\d{8,}"),                       # CUIT, DNI, CAE
)


def sanitize(text: str, secrets: tuple[str, ...] = ()) -> str:
    for secret in secrets:
        if secret:
            text = text.replace(secret, "***")
    for mask in _MASKS:
        text = mask.sub("***", text)
    return text


def solo_digitos(value: object) -> str:
    return re.sub(r"\D", "", str(value))


def salted_hash(salt: str, value: object) -> str:
    return hashlib.sha256(f"{salt}:{solo_digitos(value)}".encode("utf-8")).hexdigest()


def describe(exc: BaseException) -> str:
    """Clase y mensaje recortado: nunca el repr de un objeto de zeep ni un traceback."""
    return f"{type(exc).__name__}: {str(exc)[:300]}"


# ── Reporte ──────────────────────────────────────────────────────────────────


class Report:
    def __init__(self) -> None:
        self.lines: list[str] = []
        self.secrets: list[str] = []
        self.ok_count = 0
        self.diffs: list[str] = []
        self.skips: list[str] = []
        self.errors: list[str] = []

    def line(self, text: str = "") -> None:
        self.lines.append(sanitize(text, tuple(self.secrets)))

    def ok(self, field: str, detail: str = "coincide") -> None:
        self.ok_count += 1
        self.line(f"  [OK]           {field}: {detail}")

    def diff(self, field: str, detail: str = "difiere") -> None:
        self.diffs.append(field)
        self.line(f"  [DIFIERE]      {field}: {detail}")

    def skip(self, field: str, reason: str) -> None:
        self.skips.append(field)
        self.line(f"  [NO COMPARADO] {field}: {reason}")

    def error(self, field: str, detail: str) -> None:
        self.errors.append(field)
        self.line(f"  [ERROR]        {field}: {detail}")

    def check(self, field: str, passed: bool, ok: str = "coincide", bad: str = "difiere") -> None:
        if passed:
            self.ok(field, ok)
        else:
            self.diff(field, bad)


def exit_code(report: Report) -> int:
    if report.diffs:
        return EXIT_DIFF
    return EXIT_ARCA if report.errors else EXIT_OK


# ── Catálogos del código (se leen, no se copian) ─────────────────────────────

_CASE_RE = re.compile(r"CASE g\.rate(?:\s+WHEN\s+[\d.]+\s+THEN\s+\d+)+\s+END")


def extract_sql_case(sql: str) -> str:
    match = _CASE_RE.search(sql)
    if not match:
        raise UsageError("no se encontró el CASE alícuota → id en el SQL")
    return match.group(0)


@functools.lru_cache(maxsize=1)
def _migrations() -> tuple[str, ...]:
    paths = sorted((REPO / "supabase" / "migrations").glob("*.sql"))
    return tuple(p.read_text(encoding="utf-8").replace("\r", "") for p in paths)


def _function_body(name: str) -> str:
    """Cuerpo (`prosrc`, sin CR) de la ÚLTIMA definición de `public.<name>` en las migraciones."""
    pattern = re.compile(
        r"CREATE(?: OR REPLACE)? FUNCTION public\.%s\s*\(.*?\bAS (\$\w*\$)(.*?)\1" % re.escape(name), re.S)
    body = None
    for text in _migrations():
        if f"FUNCTION public.{name}" in text:
            for match in pattern.finditer(text):
                body = match.group(2)
    if body is None:
        raise UsageError(f"no se encontró la definición de {name} en las migraciones")
    return body


def plan_source() -> tuple[str, str]:
    body = _function_body("_fiscal_sale_invoice_plan")
    return extract_sql_case(body), hashlib.md5(body.encode("utf-8")).hexdigest()


def _required(pattern: str, text: str, what: str) -> list:
    found = re.findall(pattern, text)
    if not found:
        raise UsageError(f"no se encontró {what}")
    return found


def load_code_catalogs() -> dict:
    literal, md5 = plan_source()
    case = {Decimal(r): int(i) for r, i in re.findall(r"WHEN ([\d.]+) THEN (\d+)", literal)}

    validator = _function_body("_fiscal_iva_breakdown_error")
    tuples = _required(r"IN \(((?:\(\d+, [\d.]+\)(?:, )?)+)\)\)", validator,
                       "la lista (id, alícuota) del validador SQL")[0]
    validator_map = {Decimal(r): int(i) for i, r in re.findall(r"\((\d+), ([\d.]+)\)", tuples)}

    migrations = "\n".join(_migrations())
    checks = {}
    for column in ("iva_rate", "iva_rate_default"):
        values = _required(r"\b%s IN \(([\d., ]+)\)" % column, migrations, f"el CHECK de {column}")[-1]
        checks[column] = {Decimal(v.strip()) for v in values.split(",")}

    front = (REPO / "frontend" / "lib" / "iva.ts").read_text(encoding="utf-8")
    options = _required(r"IVA_RATE_OPTIONS = \[([^\]]*)\]", front, "IVA_RATE_OPTIONS")[0]

    return {
        "literal": literal,
        "md5": md5,
        "rates": case,
        "validator": validator_map,
        "checks": checks,
        "python_rates": set(IVA_RATES),
        "front_rates": {Decimal(v) for v in re.findall(r'"([\d.]+)"', options)},
        "conditions": dict(wsfe_adapter._CONDICION_IVA_RECEPTOR_ID),
    }


def check_code_copies(report: Report, code: dict) -> None:
    report.line()
    report.line("== Catálogos del código entre sí ==")
    rates = set(code["rates"])
    report.check("CASE de _fiscal_sale_invoice_plan", code["literal"] == PROD_CASE,
                 "igual al literal de producción")
    report.check("cuerpo de _fiscal_sale_invoice_plan", code["md5"] == PROD_PLAN_MD5,
                 "md5 igual al de producción")
    report.check("par (id, alícuota) de _fiscal_iva_breakdown_error", code["validator"] == code["rates"],
                 "igual al CASE")
    for column, values in code["checks"].items():
        report.check(f"CHECK de {column}", values == rates, "mismas alícuotas que el CASE")
    report.check("IVA_RATES (backend/schemas/common.py)", code["python_rates"] == rates,
                 "mismas alícuotas que el CASE")
    report.check("IVA_RATE_OPTIONS (frontend/lib/iva.ts)", code["front_rates"] <= rates,
                 "subconjunto del CASE (la pantalla no ofrece todas)")


# ── Respuestas de ARCA ───────────────────────────────────────────────────────


def plain(value):
    """Respuesta de zeep → dicts y listas."""
    if hasattr(value, "__values__"):
        return {k: plain(v) for k, v in value.__values__.items()}
    if isinstance(value, SimpleNamespace):
        return {k: plain(v) for k, v in vars(value).items()}
    if isinstance(value, list):
        return [plain(v) for v in value]
    return value


def error_list(response: dict) -> list[tuple[int, str]]:
    errors = (response.get("Errors") or {}).get("Err") or []
    return [(int(e["Code"]), str(e.get("Msg") or "")) for e in errors]


def query_catalog(operation, **kwargs) -> list[dict]:
    """Filas de un FEParamGet*. Levanta ArcaError si ARCA no afirma ninguna."""
    response = plain(operation(**kwargs))
    errors = error_list(response)
    if errors:
        raise ArcaError("; ".join(f"{code} {msg[:200]}" for code, msg in errors))
    for value in (response.get("ResultGet") or {}).values():
        if isinstance(value, list) and value:
            return value
    raise ArcaError("respuesta sin filas")


def _arca_date(value) -> datetime.date | None:
    text = str(value or "").strip()
    if len(text) == 8 and text.isdigit():
        return datetime.datetime.strptime(text, "%Y%m%d").date()
    return None


def _is_current(row: dict, today: datetime.date) -> bool:
    since, until = _arca_date(row.get("FchDesde")), _arca_date(row.get("FchHasta"))
    return (since is None or since <= today) and (until is None or today <= until)


def _validity(row: dict) -> str:
    since, until = _arca_date(row.get("FchDesde")), _arca_date(row.get("FchHasta"))
    return f"desde {since.isoformat() if since else '-'} hasta {until.isoformat() if until else 'sin fin'}"


def _fold(text: object) -> str:
    decomposed = unicodedata.normalize("NFKD", str(text))
    return " ".join("".join(c for c in decomposed if not unicodedata.combining(c)).lower().split())


def _rate_of(description: object) -> Decimal | None:
    text = str(description).replace("%", "").replace(",", ".").replace(" ", "")
    return Decimal(text) if re.fullmatch(r"\d+(\.\d+)?", text) else None


def _condition_matches(condition: str, description: object) -> bool:
    text = _fold(description)
    if condition == "monotributista":
        return "responsable monotribut" in text
    words = {"responsable_inscripto": "responsable inscripto", "exento": "exento",
             "consumidor_final": "consumidor final",
             "monotributista_social": "monotributista social",
             "trabajador_independiente_promovido": "trabajador independiente promovido",
             "no_alcanzado": "no alcanzado"}
    return condition in words and words[condition] in text


def _print_rows(report: Report, title: str, rows: list[dict]) -> None:
    report.line(f"  Catálogo de ARCA {title}:")
    for row in rows:
        report.line(f"    id {row.get('Id')} | {row.get('Desc')} | {_validity(row)}")


def _catalog(report: Report, name: str, operation, auth: dict) -> dict[str, dict] | None:
    try:
        rows = query_catalog(operation, Auth=auth)
    except Exception as exc:  # noqa: BLE001 — se informa y se sigue con los demás
        report.error(name, describe(exc))
        return None
    _print_rows(report, name, rows)
    return {str(row.get("Id")).strip(): row for row in rows}


def check_catalogs(report: Report, service, auth: dict, code: dict, today: datetime.date) -> None:
    report.line()
    report.line("== FEParamGetTiposIva (tarea 10.2) ==")
    rows = _catalog(report, "TiposIva", service.FEParamGetTiposIva, auth)
    if rows is not None:
        for rate, rate_id in sorted(code["rates"].items()):
            field = f"TiposIva {rate}% → id {rate_id}"
            row = rows.get(str(rate_id))
            if row is None:
                report.diff(field, "ARCA no tiene ese id")
            elif _rate_of(row.get("Desc")) != rate:
                report.diff(field, f"ARCA describe el id como «{row.get('Desc')}»")
            elif not _is_current(row, today):
                report.diff(field, f"no está vigente ({_validity(row)})")
            else:
                report.ok(field, f"«{row.get('Desc')}», vigente")
        used = {str(i) for i in code["rates"].values()}
        unused = [f"{i} ({row.get('Desc')})" for i, row in rows.items() if i not in used]
        report.line(f"  Ids de ARCA que el código no usa: {', '.join(unused) or 'ninguno'}")

    check_conditions(report, service, auth, code)

    report.line()
    report.line("== FEParamGetTiposCbte ==")
    rows = _catalog(report, "TiposCbte", service.FEParamGetTiposCbte, auth)
    if rows is not None:
        for name, cbte in COMPROBANTE_AFIP_CODE.items():
            row = rows.get(str(cbte))
            report.check(f"TiposCbte {name} → {cbte}", row is not None and _is_current(row, today),
                         "existe y está vigente", "no existe o no está vigente")

    report.line()
    report.line("== FEParamGetTiposDoc ==")
    rows = _catalog(report, "TiposDoc", service.FEParamGetTiposDoc, auth)
    if rows is not None:
        for doc_tipo in (DOC_TIPO_CUIT, DOC_TIPO_DNI, DOC_TIPO_SIN_IDENTIFICAR):
            row = rows.get(str(doc_tipo))
            report.check(f"TiposDoc {doc_tipo}", row is not None and _is_current(row, today),
                         "existe y está vigente", "no existe o no está vigente")


def check_conditions(report: Report, service, auth: dict, code: dict) -> None:
    """FEParamGetCondicionIvaReceptor: sin ClaseCmp y por clase A, B y C."""
    report.line()
    report.line("== FEParamGetCondicionIvaReceptor (tarea 10.2) ==")
    found: dict[int, dict] = {}
    for clase in (None, "A", "B", "C"):
        label = f"CondicionIvaReceptor (ClaseCmp {clase or 'sin informar'})"
        try:
            kwargs = {"Auth": auth} if clase is None else {"Auth": auth, "ClaseCmp": clase}
            rows = query_catalog(service.FEParamGetCondicionIvaReceptor, **kwargs)
        except Exception as exc:  # noqa: BLE001
            # A y B son las clases de un emisor RI: sin ellas el cuadro queda incompleto.
            if clase in ("A", "B"):
                report.error(label, describe(exc))
            else:
                report.line(f"  Aviso, {label}: {describe(exc)}")
            continue
        for row in rows:
            entry = found.setdefault(int(row.get("Id")), {"desc": row.get("Desc"), "raw": set(), "asked": set()})
            if row.get("Cmp_Clase"):
                entry["raw"].add(str(row["Cmp_Clase"]))
            if clase:
                entry["asked"].add(clase)
    if not found:
        report.error("CondicionIvaReceptor", "ninguna consulta devolvió filas")
        return
    for entry in found.values():
        letters = {c for raw in entry["raw"] for token in re.split(r"[^A-Z]+", raw.upper())
                   if token and set(token) <= set("ABCEM") for c in token}
        entry["classes"] = letters or entry["asked"]
    report.line("  Catálogo de ARCA CondicionIvaReceptor (id | descripción | Cmp_Clase | consultas):")
    for cond_id, entry in sorted(found.items()):
        report.line(f"    id {cond_id} | {entry['desc']} | {', '.join(sorted(entry['raw'])) or '-'} "
                    f"| {', '.join(sorted(entry['asked'])) or 'sólo sin informar'}")
    for condition, cond_id in code["conditions"].items():
        field = f"CondicionIvaReceptor {condition} → id {cond_id}"
        letter = COMPROBANTE_LETTER[resolve_invoice_type("responsable_inscripto", condition).value]
        entry = found.get(cond_id)
        if entry is None:
            report.diff(field, "ARCA no tiene ese id")
        elif not _condition_matches(condition, entry["desc"]):
            report.diff(field, f"ARCA describe el id como «{entry['desc']}»")
        elif letter not in entry["classes"]:
            report.diff(field, f"el código decide Factura {letter} y ARCA admite {sorted(entry['classes'])}")
        else:
            report.ok(field, f"«{entry['desc']}», admite la clase {letter}")
    used = set(code["conditions"].values())
    extra = [f"{i} ({e['desc']})" for i, e in sorted(found.items()) if i not in used]
    report.line(f"  Condiciones de ARCA que el código no contempla: {', '.join(extra) or 'ninguna'}")


# ── Comprobantes (FECompConsultar) ───────────────────────────────────────────


class _Captured(ValueError):
    pass


async def adapter_constants() -> dict:
    """Los campos fijos que manda el relay, tomados del pedido que arma el adaptador."""
    sent: dict = {}

    def capture(**request):
        sent.update(request["FeCAEReq"]["FeDetReq"]["FECAEDetRequest"][0])
        raise _Captured()  # no hay red: el pedido no sale

    fake = SimpleNamespace(service=SimpleNamespace(
        FECompUltimoAutorizado=lambda **_: SimpleNamespace(CbteNro=0, Errors=None),
        FECAESolicitar=capture,
    ))
    request = CAERequest(
        account_id="-", fiscal_document_id="-", comprobante_type="factura_c", punto_de_venta=1,
        number=1, total=Decimal("1"), cuit_emisor="1", ambiente="homologacion",
        receptor_doc_tipo=DOC_TIPO_CUIT, receptor_doc_nro="1",
    )
    original = wsfe_adapter._build_zeep_client
    wsfe_adapter._build_zeep_client = lambda url: fake
    try:
        await wsfe_adapter.WSFEAdapter()._call_wsfe(request, "-", "-")
    except _Captured:
        pass
    finally:
        wsfe_adapter._build_zeep_client = original
    names = ("Concepto", "ImpTotConc", "ImpOpEx", "ImpTrib", "MonId", "MonCotiz")
    return {name: sent[name] for name in names}


def _rates(rows) -> list[tuple[int, Decimal, Decimal]]:
    return sorted((int(i), Decimal(str(b)), Decimal(str(a))) for i, b, a in rows)


def _show_rates(rows) -> str:
    return "[" + "; ".join(f"id {i} base {b:.2f} importe {a:.2f}" for i, b, a in rows) + "]"


def check_document(report: Report, service, auth: dict, doc: dict, salt: str, constants: dict) -> None:
    ref = str(doc["ref"])
    if re.fullmatch(r"\d{8,}", ref):
        ref = f"{ref[:4]}-{ref[4:]}"
    number = int(doc.get("arca_requested_number") or doc["number"])
    kind = doc["comprobante_type"]
    pv = int(doc["punto_de_venta"])
    report.line()
    report.line(f"== Comprobante {ref}: {kind} {pv}-{number}, fecha {doc.get('fecha_comprobante')}, "
                f"total {doc['total']}, neto {doc.get('neto')}, IVA {doc.get('iva_amount')} ==")
    if kind not in COMPROBANTE_AFIP_CODE:
        raise UsageError(f"tipo de comprobante desconocido: {kind}")
    cbte_tipo = COMPROBANTE_AFIP_CODE[kind]
    label = f"FECompConsultar {ref}"
    try:
        response = plain(service.FECompConsultar(
            Auth=auth, FeCompConsReq={"CbteTipo": cbte_tipo, "CbteNro": number, "PtoVta": pv}))
        errors = error_list(response)
    except Exception as exc:  # noqa: BLE001
        report.error(label, describe(exc))
        return
    if any(code == 602 for code, _ in errors):
        report.diff(label, "ARCA no tiene el comprobante (602)")
        return
    det = response.get("ResultGet")
    if errors or not det:
        report.error(label, "; ".join(f"{c} {m[:200]}" for c, m in errors) or "respuesta sin ResultGet")
        return

    def compare(field: str, expected, convert=lambda v: v, key: str | None = None, show=str) -> None:
        raw = det.get(key or field)
        if raw is None:
            report.skip(field, "ARCA no lo devuelve")
        elif expected is None:
            report.skip(field, "la base no tiene el dato")
        else:
            actual = convert(raw)
            report.check(field, actual == expected, f"coincide ({show(actual)})",
                         f"ARCA {show(actual)}, esperado {show(expected)}")

    def secret(field: str, key: str, digest: str, digits: int) -> None:
        raw = det.get(key)
        if raw is None:
            report.skip(field, "ARCA no lo devuelve")
            return
        value = solo_digitos(raw).zfill(int(digits))
        report.check(field, len(value) == int(digits) and salted_hash(salt, value) == digest)

    def money(value):
        return None if value is None else Decimal(str(value))

    def day(value):
        return None if not value else str(value).replace("-", "")

    def iso(value):
        parsed = _arca_date(value)
        return parsed.isoformat() if parsed else str(value)

    compare("CbteTipo", cbte_tipo, int)
    compare("PtoVta", pv, int)
    compare("CbteDesde", number, int)
    compare("CbteHasta", number, int)
    compare("CbteFch", day(doc.get("fecha_comprobante")), str, show=iso)
    compare("Concepto", int(constants["Concepto"]), int)
    compare("MonId", constants["MonId"], str)
    compare("MonCotiz", money(constants["MonCotiz"]), money)
    compare("ImpTotal", money(doc["total"]), money)
    # Una factura C no discrimina IVA: el adaptador manda el total como neto.
    discriminates = cbte_tipo in wsfe_adapter._CBTE_CON_IVA
    compare("ImpNeto", money(doc.get("neto") if discriminates else doc["total"]), money)
    compare("ImpIVA", money(doc.get("iva_amount") if discriminates else "0"), money)
    for field in ("ImpTotConc", "ImpOpEx", "ImpTrib"):
        compare(field, money(constants[field]), money)

    expected_rows = [(r["id"], r["base"], r["amount"]) for r in doc.get("alicuotas") or []]
    if not expected_rows and doc.get("iva_alicuota_id") is not None:
        expected_rows = [(doc["iva_alicuota_id"], doc["neto"], doc["iva_amount"])]
    expected_rates = _rates(expected_rows) if discriminates else []
    actual_rates = _rates((r["Id"], r["BaseImp"], r["Importe"])
                          for r in (det.get("Iva") or {}).get("AlicIva") or [])
    report.check("Iva", actual_rates == expected_rates, f"coincide {_show_rates(actual_rates)}",
                 f"ARCA {_show_rates(actual_rates)}, esperado {_show_rates(expected_rates)}")

    compare("DocTipo", int(doc["receptor_doc_tipo"] or DOC_TIPO_SIN_IDENTIFICAR), int)
    secret("DocNro", "DocNro", doc["receptor_doc_nro_sha256"], doc["receptor_doc_nro_digits"])
    condition = doc.get("receptor_iva_condition") or "consumidor_final"
    compare("CondicionIVAReceptorId", wsfe_adapter._CONDICION_IVA_RECEPTOR_ID.get(condition), int)
    compare("Resultado", "A", str)
    secret("CodAutorizacion (CAE)", "CodAutorizacion", doc["cae_sha256"], doc["cae_digits"])
    compare("FchVto", day(doc.get("cae_due_date")), str, show=iso)

    expected_codes = sorted({int(c) for c in doc.get("arca_observaciones_codes") or []})
    actual_codes = sorted({int(o["Code"]) for o in (det.get("Observaciones") or {}).get("Obs") or []})
    if expected_codes and not actual_codes:
        report.skip("Observaciones", f"FECompConsultar no devolvió ninguna; la base guarda {expected_codes}")
    else:
        report.check("Observaciones", actual_codes == expected_codes, f"mismos códigos {actual_codes}",
                     f"ARCA {actual_codes}, esperado {expected_codes}")
    report.line(f"  (informativo) EmisionTipo: {det.get('EmisionTipo')}")


# ── Acceso (WSAA) ────────────────────────────────────────────────────────────


async def get_ticket(adapter, cert: bytes, key: bytes, ambiente: str, cache: Path | None,
                     now: datetime.datetime) -> tuple[str, str, str]:
    """(token, sign, origen). Como mucho un ingreso a WSAA; reusa la caché si sirve."""
    cert_id = hashlib.sha256(cert).hexdigest()
    if cache is not None and cache.exists():
        try:
            data = json.loads(cache.read_text(encoding="utf-8"))
            expires = datetime.datetime.fromisoformat(data["expires_at"])
            if (data["ambiente"] == ambiente and data["cert"] == cert_id
                    and expires - now > datetime.timedelta(minutes=10)):
                return data["token"], data["sign"], "caché"
        except (OSError, ValueError, KeyError, TypeError):
            pass  # caché ilegible: se ingresa de nuevo
    try:
        cms = adapter._sign_tra(cert, key, ambiente)
    except Exception as exc:  # noqa: BLE001 — sin el mensaje: puede citar el archivo
        raise UsageError(f"no se pudo firmar el pedido con el certificado y la clave "
                         f"({type(exc).__name__})") from None
    try:
        token, sign, expires = await adapter._call_wsaa(wsfe_adapter._WSAA_URLS[ambiente], cms)
    except Exception as exc:  # noqa: BLE001
        text = f"{getattr(exc, 'code', '')} {exc}".lower()
        if "ya posee un ta" in text or "alreadyauthenticated" in text:
            raise TicketPending() from None
        raise ArcaError(f"WSAA: {describe(exc)}") from None
    if cache is not None:
        cache.write_text(json.dumps({"ambiente": ambiente, "cert": cert_id, "token": token,
                                     "sign": sign, "expires_at": expires.isoformat()}),
                         encoding="utf-8")
    return token, sign, "ingreso nuevo"


# ── Corrida real ─────────────────────────────────────────────────────────────

_DOC_KEYS = ("ref", "comprobante_type", "punto_de_venta", "number", "total", "receptor_doc_tipo",
             "receptor_doc_nro_sha256", "receptor_doc_nro_digits", "cae_sha256", "cae_digits")


def validate_args(ns: argparse.Namespace) -> None:
    if ns.self_test:
        return
    if not (ns.cert and ns.key and ns.ta_cache):
        raise UsageError("faltan --cert, --key o --ta-cache")
    if ns.ambiente == "produccion":
        if not ns.confirmo_produccion:
            raise UsageError("producción exige --confirmo-produccion")
        if ns.expected:
            raise UsageError("en producción la sonda sólo consulta catálogos: no admite --expected")
    cache = Path(ns.ta_cache).resolve()
    if cache.is_relative_to(REPO) or any((p / ".git").exists() and (p / "openspec").is_dir()
                                         for p in cache.parents):
        raise UsageError("--ta-cache guarda el token: tiene que quedar fuera del repositorio")


def _read(path: str, argument: str) -> bytes:
    try:
        return Path(path).read_bytes()
    except OSError as exc:
        raise UsageError(f"no se pudo leer el archivo de {argument} ({type(exc).__name__})") from None


def load_expected(path: str, ambiente: str) -> dict:
    try:
        data = json.loads(_read(path, "--expected").decode("utf-8-sig"))
        valid = (data["version"] == 1 and data["ambiente"] == ambiente and data["salt"]
                 and data["emisor_cuit_sha256"] and data["documentos"]
                 and all(k in doc for doc in data["documentos"] for k in _DOC_KEYS))
    except (ValueError, KeyError, TypeError):
        valid = False
    if not valid:
        raise UsageError("--expected no tiene el formato esperado (versión 1, mismo ambiente, "
                         "sal, hash del CUIT y documentos completos)")
    return data


def emitter_cuit(cert: bytes, cuit_file: str | None) -> str:
    if cuit_file:
        digits = solo_digitos(_read(cuit_file, "--cuit-file").decode("utf-8-sig"))
        if len(digits) != 11:
            raise UsageError("--cuit-file no tiene un CUIT de 11 dígitos")
        return digits
    from cryptography import x509
    from cryptography.x509.oid import NameOID

    try:
        subject = x509.load_pem_x509_certificate(cert).subject
    except ValueError:
        raise UsageError("--cert no es un certificado PEM legible") from None
    for attribute in subject.get_attributes_for_oid(NameOID.SERIAL_NUMBER):
        match = re.search(r"CUIT\s*(\d{11})", str(attribute.value))
        if match:
            return match.group(1)
    raise UsageError("el certificado no trae el CUIT en serialNumber: usar --cuit-file")


def run(ns: argparse.Namespace, report: Report) -> int:
    validate_args(ns)
    expected = load_expected(ns.expected, ns.ambiente) if ns.expected else None
    cert, key = _read(ns.cert, "--cert"), _read(ns.key, "--key")
    cuit = emitter_cuit(cert, ns.cuit_file)
    report.secrets.append(cuit)
    now = datetime.datetime.now(datetime.timezone.utc)
    report.line("Sonda de sólo lectura contra WSFE de ARCA (tareas 10.2 y 10.4)")
    report.line(f"Fecha y hora (UTC): {now:%Y-%m-%d %H:%M:%S}")
    report.line(f"Ambiente: {ns.ambiente}")
    if expected:
        if salted_hash(expected["salt"], cuit) != expected["emisor_cuit_sha256"]:
            raise UsageError("el CUIT del emisor (certificado o --cuit-file) no es el de --expected; "
                             "no se llamó a ARCA")
        report.line("CUIT del emisor: coincide con el esperado")
    code = load_code_catalogs()
    constants = asyncio.run(adapter_constants())

    token, sign, origin = asyncio.run(get_ticket(
        wsfe_adapter.WSFEAdapter(), cert, key, ns.ambiente, Path(ns.ta_cache), now))
    report.secrets.extend([token, sign])
    report.line(f"Ticket de acceso: {origin}")
    try:
        service = wsfe_adapter._build_zeep_client(wsfe_adapter._WSFEV1_URLS[ns.ambiente]).service
    except Exception as exc:  # noqa: BLE001
        raise ArcaError(f"no se pudo cargar el WSDL de WSFEv1: {describe(exc)}") from None
    auth = {"Token": token, "Sign": sign, "Cuit": int(cuit)}

    check_code_copies(report, code)
    check_catalogs(report, service, auth, code, today_in_argentina())
    for doc in (expected or {}).get("documentos", []):
        check_document(report, service, auth, doc, expected["salt"], constants)

    report.line()
    report.line(f"RESUMEN: {report.ok_count} coinciden, {len(report.diffs)} difieren, "
                f"{len(report.skips)} no comparados, {len(report.errors)} errores")
    for title, items in (("Difieren", report.diffs), ("No comparados", report.skips),
                         ("Errores", report.errors)):
        if items:
            report.line(f"  {title}: {', '.join(items)}")
    if not expected:
        report.line("  Sin --expected: no se consultó ningún comprobante.")
    return exit_code(report)


# ── Autoprueba (sin red ni certificado) ──────────────────────────────────────

FAKE_SALT = "ab" * 32
FAKE_CUIT = "20123456786"
FAKE_DNI = "30111222"
FAKE_CAE = "75123456789012"
FAKE_TOKEN = "PD94bWwgdmVyc2lvbj0iMS4wIj8+dG9rZW4tZGUtbWVudGlyYQ=="
FAKE_SIGN = "c2lnbi1kZS1tZW50aXJh"


def _obj(**values):
    """Un objeto de zeep de verdad (CompoundValue), como los que devuelve el cliente SOAP."""
    element = xsd.ComplexType(xsd.Sequence([xsd.Element(k, xsd.String()) for k in values]))
    return element(**values)


def _param(name: str, items: list) -> object:
    return _obj(ResultGet=_obj(**{name: items}), Errors=None)


def _iva_types() -> list:
    rows = [("3", "0%"), ("4", "10.5%"), ("5", "21%"), ("6", "27%"), ("8", "5%"), ("9", "2.5%")]
    return [_obj(Id=i, Desc=d, FchDesde="20090220", FchHasta="NULL") for i, d in rows]


def _conditions() -> list:
    rows = [(1, "IVA Responsable Inscripto", "A"), (4, "IVA Sujeto Exento", "B"),
            (5, "Consumidor Final", "B"), (6, "Responsable Monotributo", "A"),
            (13, "Monotributista Social", "A"), (15, "IVA No Alcanzado", "B"),
            (16, "Monotributo Trabajador Independiente Promovido", "A")]
    return [_obj(Id=i, Desc=d, Cmp_Clase=c) for i, d, c in rows]


class FakeService:
    """Respuestas enlatadas con la forma de WSFEv1. `documents`: (CbteTipo, numero) → ResultGet."""

    def __init__(self, documents: dict, iva_types=None, conditions=None) -> None:
        self.documents = documents
        self.iva_types = _iva_types() if iva_types is None else iva_types
        self.conditions = _conditions() if conditions is None else conditions

    def FEParamGetTiposIva(self, Auth):
        return _param("IvaTipo", self.iva_types)

    def FEParamGetCondicionIvaReceptor(self, Auth, ClaseCmp=None):
        items = [c for c in self.conditions if ClaseCmp is None or c.Cmp_Clase == ClaseCmp]
        return _param("CondicionIvaReceptor", items)

    def FEParamGetTiposCbte(self, Auth):
        return _param("CbteTipo", [_obj(Id=i, Desc=f"Comprobante {i}", FchDesde="20100917", FchHasta="NULL")
                                   for i in (1, 2, 3, 6, 7, 8, 11)])

    def FEParamGetTiposDoc(self, Auth):
        return _param("DocTipo", [_obj(Id=i, Desc=f"Documento {i}", FchDesde="20080725", FchHasta="NULL")
                                  for i in (80, 96, 99)])

    def FECompConsultar(self, Auth, FeCompConsReq):
        key = (FeCompConsReq["CbteTipo"], FeCompConsReq["CbteNro"])
        if key not in self.documents:
            return _obj(ResultGet=None, Errors=_obj(Err=[_obj(Code=602, Msg="No existen datos")]))
        return _obj(ResultGet=_obj(**self.documents[key]), Errors=None)


def _expected() -> dict:
    return {
        "version": 1,
        "ambiente": "homologacion",
        "salt": FAKE_SALT,
        "emisor_cuit_sha256": _reference_hash(FAKE_CUIT),
        "documentos": [{
            "ref": "a1b2c3d4", "comprobante_type": "factura_a", "punto_de_venta": 1, "number": 2,
            "arca_requested_number": 2, "fecha_comprobante": "2026-12-31",
            "total": "2315.00", "neto": "2000.00", "iva_amount": "315.00", "iva_alicuota_id": None,
            "alicuotas": [{"id": 5, "rate": "21", "base": "1000.00", "amount": "210.00"},
                          {"id": 4, "rate": "10.5", "base": "1000.00", "amount": "105.00"}],
            "receptor_doc_tipo": 80, "receptor_doc_nro_sha256": _reference_hash(FAKE_CUIT),
            "receptor_doc_nro_digits": 11, "receptor_iva_condition": "responsable_inscripto",
            "cae_sha256": _reference_hash(FAKE_CAE), "cae_digits": 14, "cae_due_date": "2027-01-10",
            "arca_observaciones_codes": [10238],
        }],
    }


def _reference_hash(value: str) -> str:
    """La regla de `hash_rule`, escrita aparte para que la autoprueba tenga con qué comparar."""
    return hashlib.sha256((FAKE_SALT + ":" + value).encode("utf-8")).hexdigest()


def _arca_document(**changes) -> dict:
    data = dict(
        Concepto=1, DocTipo=80, DocNro=int(FAKE_CUIT), CbteDesde=2, CbteHasta=2, CbteFch="20261231",
        ImpTotal=2315.0, ImpTotConc=0.0, ImpNeto=2000.0, ImpOpEx=0.0, ImpTrib=0.0, ImpIVA=315.0,
        MonId="PES", MonCotiz=1.0, CondicionIVAReceptorId=1,
        Iva=_obj(AlicIva=[_obj(Id=4, BaseImp=1000.0, Importe=105.0),
                          _obj(Id=5, BaseImp=1000.0, Importe=210.0)]),
        Resultado="A", CodAutorizacion=FAKE_CAE, EmisionTipo="CAE", FchVto="20270110",
        FchProceso="20261231101500",
        Observaciones=_obj(Obs=[_obj(Code=10238, Msg=f"El CUIT {FAKE_CUIT} no figura")]),
        PtoVta=1, CbteTipo=1,
    )
    data.update(changes)
    return data


def _run_canned(service: FakeService, expected: dict) -> Report:
    report = Report()
    report.secrets.extend([FAKE_TOKEN, FAKE_SIGN])
    auth = {"Token": FAKE_TOKEN, "Sign": FAKE_SIGN, "Cuit": int(FAKE_CUIT)}
    constants = asyncio.run(adapter_constants())
    code = load_code_catalogs()
    check_code_copies(report, code)
    check_catalogs(report, service, auth, code, datetime.date(2026, 12, 31))
    for doc in expected["documentos"]:
        check_document(report, service, auth, doc, expected["salt"], constants)
    return report


def _canned(**changes) -> Report:
    service_kwargs = {k: changes.pop(k) for k in ("iva_types", "conditions") if k in changes}
    return _run_canned(FakeService({(1, 2): _arca_document(**changes)}, **service_kwargs), _expected())


def _must_detect(report: Report, field: str) -> None:
    assert any(field in diff for diff in report.diffs), f"no detectó una diferencia en {field}"


def test_datos_que_coinciden() -> str:
    report = _canned()
    assert not report.diffs, f"diferencias inesperadas: {report.diffs}"
    assert not report.errors, f"errores: {report.errors}"
    assert report.ok_count >= 30, f"sólo {report.ok_count} comparaciones"
    assert exit_code(report) == EXIT_OK
    return f"{report.ok_count} coinciden, 0 difieren, {len(report.skips)} sin comparar"


def _negative(field: str, **changes):
    def test() -> str:
        report = _canned(**changes)
        _must_detect(report, field)
        assert exit_code(report) == EXIT_DIFF
        return f"detectado en {field}"
    return test


def test_sin_campo_no_es_coincidencia() -> str:
    report = _canned(CondicionIVAReceptorId=None, Observaciones=None)
    assert not report.diffs, f"diferencias inesperadas: {report.diffs}"
    for field in ("CondicionIVAReceptorId", "Observaciones"):
        assert any(field in s for s in report.skips), f"{field} no quedó como no comparado"
    return "CondicionIVAReceptorId y Observaciones ausentes quedan como no comparados"


def test_comprobante_inexistente() -> str:
    report = _run_canned(FakeService({}), _expected())
    _must_detect(report, "FECompConsultar")
    return "el 602 se informa como diferencia"


def test_salida_sin_datos_sensibles() -> str:
    report = _canned(CodAutorizacion="11111111111111", DocNro=int(FAKE_DNI))
    text = "\n".join(report.lines)
    for secret in (FAKE_CUIT, FAKE_DNI, FAKE_CAE, "11111111111111", FAKE_TOKEN, FAKE_SIGN, FAKE_SALT,
                   _reference_hash(FAKE_CAE), _reference_hash(FAKE_CUIT)):
        assert secret not in text, "la salida lleva un dato sensible"
    assert "2315" in text and "2026-12-31" in text, "faltan importe o fecha de prueba"
    return f"{len(report.lines)} líneas sin CUIT, DNI, CAE, hashes, sal ni token"


def test_saneado() -> str:
    dirty = (f"CUIT {FAKE_CUIT} / 20-12345678-6, DNI 30.111.222, CAE {FAKE_CAE}, "
             f"token {FAKE_TOKEN} sign {FAKE_SIGN}, importe 2315.00, fecha 2026-12-31")
    clean = sanitize(dirty, (FAKE_TOKEN, FAKE_SIGN))
    for secret in (FAKE_CUIT, "12345678", "30.111.222", FAKE_CAE, FAKE_TOKEN, FAKE_SIGN):
        assert secret not in clean, "quedó un dato sin enmascarar"
    assert "2315.00" in clean and "2026-12-31" in clean
    return clean


def test_case_de_la_migracion() -> str:
    literal, md5 = plan_source()
    assert literal == PROD_CASE, "el CASE del repositorio no es el de producción"
    assert md5 == PROD_PLAN_MD5, "el cuerpo de la función no es el de producción"
    assert extract_sql_case("x := " + PROD_CASE + ";") == PROD_CASE
    try:
        extract_sql_case("SELECT 1")
    except UsageError:
        return "literal y md5 iguales a producción; sin CASE falla con error"
    raise AssertionError("no falló sin el CASE")


def test_hash() -> str:
    assert salted_hash(FAKE_SALT, "20-12345678-6") == _reference_hash(FAKE_CUIT)
    assert salted_hash(FAKE_SALT, 0) == _reference_hash("0")
    assert salted_hash(FAKE_SALT, FAKE_DNI) != _reference_hash(FAKE_CUIT)
    return "sha256(sal ':' dígitos), con y sin guiones"


def test_argumentos() -> str:
    base = ["--cert", "c", "--key", "k", "--out", "o", "--ta-cache",
            str(Path(tempfile.gettempdir()) / "t.json")]
    rejected = [
        base + ["--ambiente", "produccion"],
        base + ["--ambiente", "produccion", "--confirmo-produccion", "--expected", "e"],
        ["--out", "o"],
        ["--cert", "c", "--key", "k", "--out", "o", "--ta-cache", str(REPO / "ticket.json")],
    ]
    for argv in rejected:
        try:
            validate_args(build_parser().parse_args(argv))
        except UsageError:
            continue
        raise AssertionError(f"aceptó la combinación inválida {rejected.index(argv) + 1}")
    validate_args(build_parser().parse_args(base))
    validate_args(build_parser().parse_args(base + ["--ambiente", "produccion", "--confirmo-produccion"]))
    validate_args(build_parser().parse_args(["--self-test", "--out", "o"]))
    return "4 combinaciones inválidas rechazadas y 3 válidas aceptadas"


class FakeAdapter:
    def __init__(self, error: Exception | None = None) -> None:
        self.error = error
        self.logins = 0

    def _sign_tra(self, cert, key, ambiente):
        return "cms"

    async def _call_wsaa(self, url, cms):
        self.logins += 1
        if self.error:
            raise self.error
        return FAKE_TOKEN, FAKE_SIGN, datetime.datetime(2026, 12, 31, 23, tzinfo=datetime.timezone.utc)


def test_ticket() -> str:
    now = datetime.datetime(2026, 12, 31, 12, tzinfo=datetime.timezone.utc)
    with tempfile.TemporaryDirectory() as folder:
        cache = Path(folder) / "ta.json"
        adapter = FakeAdapter()
        first = asyncio.run(get_ticket(adapter, b"c", b"k", "homologacion", cache, now))
        second = asyncio.run(get_ticket(adapter, b"c", b"k", "homologacion", cache, now))
        assert first[:2] == second[:2] == (FAKE_TOKEN, FAKE_SIGN)
        assert adapter.logins == 1, f"ingresó {adapter.logins} veces"
        late = now.replace(hour=22, minute=55)
        asyncio.run(get_ticket(adapter, b"c", b"k", "homologacion", cache, late))
        assert adapter.logins == 2, "usó un ticket que vence en menos de 10 minutos"
        asyncio.run(get_ticket(adapter, b"otro", b"k", "homologacion", cache, now))
        assert adapter.logins == 3, "usó el ticket de otro certificado"
    pending = FakeAdapter(Fault("El CEE ya posee un TA valido para el acceso al WSN solicitado"))
    try:
        asyncio.run(get_ticket(pending, b"c", b"k", "homologacion", None, now))
    except TicketPending:
        return "un solo ingreso con la caché vigente; el TA ya emitido sale con código 3"
    raise AssertionError("no reconoció el TA ya emitido")


def _test_certificate(folder: Path) -> tuple[str, str]:
    """Certificado y clave inventados, con el CUIT de mentira en serialNumber."""
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import rsa
    from cryptography.x509.oid import NameOID

    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.SERIAL_NUMBER, f"CUIT {FAKE_CUIT}")])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(1).not_valid_before(now).not_valid_after(now + datetime.timedelta(days=1))
            .sign(key, hashes.SHA256()))
    (folder / "c.pem").write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    (folder / "k.key").write_bytes(key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    return str(folder / "c.pem"), str(folder / "k.key")


def _full_run(expected: dict) -> tuple[int | None, str, int]:
    """`run()` entero, con la firma real del adaptador; sólo WSAA y el cliente SOAP son de mentira."""
    logins = []

    async def fake_wsaa(self, url, cms):
        logins.append(url)
        return FAKE_TOKEN, FAKE_SIGN, datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=12)

    original = wsfe_adapter.WSFEAdapter._call_wsaa, wsfe_adapter._build_zeep_client
    wsfe_adapter.WSFEAdapter._call_wsaa = fake_wsaa
    wsfe_adapter._build_zeep_client = lambda url: SimpleNamespace(
        service=FakeService({(1, 2): _arca_document()}))
    try:
        with tempfile.TemporaryDirectory() as name:
            folder = Path(name)
            cert, key = _test_certificate(folder)
            (folder / "e.json").write_text(json.dumps(expected), encoding="utf-8")
            ns = build_parser().parse_args(["--cert", cert, "--key", key, "--expected", str(folder / "e.json"),
                                            "--ta-cache", str(folder / "ta.json"), "--out", "o"])
            report = Report()
            try:
                code = run(ns, report)
            except UsageError as exc:
                report.line(f"UsageError: {exc}")
                code = None
            return code, "\n".join(report.lines), len(logins)
    finally:
        wsfe_adapter.WSFEAdapter._call_wsaa, wsfe_adapter._build_zeep_client = original


def test_corrida_completa() -> str:
    code, text, logins = _full_run(_expected())
    assert code == EXIT_OK and logins == 1, f"salida {code}, ingresos {logins}"
    for secret in (FAKE_CUIT, FAKE_CAE, FAKE_TOKEN, FAKE_SIGN, FAKE_SALT, _reference_hash(FAKE_CUIT)):
        assert secret not in text, "la salida lleva un dato sensible"
    assert "CUIT del emisor: coincide" in text
    return "CUIT leído del certificado, firma del adaptador, un ingreso, salida 0"


def test_cuit_que_no_coincide() -> str:
    expected = _expected()
    expected["emisor_cuit_sha256"] = _reference_hash("20999999999")
    code, text, logins = _full_run(expected)
    assert code is None and "no se llamó a ARCA" in text and logins == 0
    return "error de uso sin llamar a WSAA ni a WSFEv1"


SELF_TESTS = [
    ("datos que coinciden", test_datos_que_coinciden),
    ("control negativo: importe total", _negative("ImpTotal", ImpTotal=2315.01)),
    ("control negativo: importe neto", _negative("ImpNeto", ImpNeto=1999.0)),
    ("control negativo: IVA", _negative("ImpIVA", ImpIVA=314.0)),
    ("control negativo: otros importes", _negative("ImpOpEx", ImpOpEx=1.0)),
    ("control negativo: alícuota de más", _negative("Iva", Iva=_obj(AlicIva=[
        _obj(Id=4, BaseImp=1000.0, Importe=105.0), _obj(Id=5, BaseImp=1000.0, Importe=210.0),
        _obj(Id=6, BaseImp=1.0, Importe=0.27)]))),
    ("control negativo: DocNro", _negative("DocNro", DocNro=20999999990)),
    ("control negativo: DocTipo", _negative("DocTipo", DocTipo=96)),
    ("control negativo: CAE", _negative("CodAutorizacion", CodAutorizacion="75999999999999")),
    ("control negativo: vencimiento del CAE", _negative("FchVto", FchVto="20270111")),
    ("control negativo: fecha", _negative("CbteFch", CbteFch="20261230")),
    ("control negativo: número", _negative("CbteDesde", CbteDesde=3)),
    ("control negativo: punto de venta", _negative("PtoVta", PtoVta=2)),
    ("control negativo: concepto", _negative("Concepto", Concepto=2)),
    ("control negativo: moneda", _negative("MonId", MonId="DOL")),
    ("control negativo: resultado", _negative("Resultado", Resultado="R")),
    ("control negativo: condición enviada", _negative("CondicionIVAReceptorId", CondicionIVAReceptorId=6)),
    ("control negativo: observaciones", _negative("Observaciones", Observaciones=_obj(
        Obs=[_obj(Code=10234, Msg="x")]))),
    ("control negativo: id de alícuota mal mapeado", _negative("TiposIva 10.5", iva_types=[
        t if t.Id != "4" else _obj(Id="4", Desc="27%", FchDesde="20090220", FchHasta="NULL")
        for t in _iva_types()])),
    ("control negativo: alícuota dada de baja", _negative("TiposIva 21", iva_types=[
        t if t.Id != "5" else _obj(Id="5", Desc="21%", FchDesde="20090220", FchHasta="20200101")
        for t in _iva_types()])),
    ("control negativo: condición faltante en ARCA", _negative("CondicionIvaReceptor exento",
        conditions=[c for c in _conditions() if c.Id != 4])),
    ("control negativo: clase no admitida", _negative("CondicionIvaReceptor monotributista", conditions=[
        c if c.Id != 6 else _obj(Id=6, Desc="Responsable Monotributo", Cmp_Clase="C")
        for c in _conditions()])),
    ("control negativo: condición nueva mal descripta", _negative("CondicionIvaReceptor monotributista_social",
        conditions=[c if c.Id != 13 else _obj(Id=13, Desc="Responsable Monotributo", Cmp_Clase="A")
                    for c in _conditions()])),
    ("campo ausente", test_sin_campo_no_es_coincidencia),
    ("comprobante que ARCA no tiene", test_comprobante_inexistente),
    ("salida sin datos sensibles", test_salida_sin_datos_sensibles),
    ("saneado", test_saneado),
    ("CASE de la migración", test_case_de_la_migracion),
    ("hash con sal", test_hash),
    ("validación de argumentos", test_argumentos),
    ("ticket de acceso", test_ticket),
    ("corrida completa sin red", test_corrida_completa),
    ("CUIT del emisor que no es el esperado", test_cuit_que_no_coincide),
]


def self_test(report: Report) -> int:
    report.line("AUTOPRUEBA de la sonda (sin red ni certificado, datos inventados)")
    failed = 0
    for name, test in SELF_TESTS:
        try:
            detail = test()
            report.line(f"  PASA   {name}: {detail}")
        except Exception as exc:  # noqa: BLE001 — la autoprueba informa cada falla
            failed += 1
            report.line(f"  FALLA  {name}: {type(exc).__name__}: {exc}")
    report.line(f"Resumen: {len(SELF_TESTS) - failed} pasan, {failed} fallan")
    return EXIT_DIFF if failed else EXIT_OK


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Sonda de sólo lectura contra WSFE (tareas 10.2 y 10.4)")
    parser.add_argument("--ambiente", choices=("homologacion", "produccion"), default="homologacion")
    parser.add_argument("--confirmo-produccion", action="store_true")
    parser.add_argument("--cert")
    parser.add_argument("--key")
    parser.add_argument("--cuit-file")
    parser.add_argument("--expected")
    parser.add_argument("--ta-cache")
    parser.add_argument("--out", required=True)
    parser.add_argument("--self-test", action="store_true")
    return parser


def main(argv: list[str] | None = None) -> int:
    sys.stdout.reconfigure(encoding="utf-8")
    logging.disable(logging.CRITICAL)  # el adaptador no escribe nada por fuera del reporte
    ns = build_parser().parse_args(argv)
    report = Report()
    try:
        code = self_test(report) if ns.self_test else run(ns, report)
    except UsageError as exc:
        report.line(f"ERROR de uso o de configuración: {exc}")
        code = EXIT_USAGE
    except TicketPending:
        report.line("WSAA ya tiene un ticket vigente para este certificado: esperar 10 minutos y repetir.")
        code = EXIT_TICKET
    except ArcaError as exc:
        report.line(f"ERROR de red o de ARCA: {exc}")
        code = EXIT_ARCA
    except Exception as exc:  # noqa: BLE001 — nunca un traceback: puede traer el pedido con el token
        report.line(f"ERROR inesperado: {describe(exc)}")
        code = EXIT_USAGE
    text = "\n".join(report.lines) + "\n"
    print(text, end="")
    Path(ns.out).write_text(text, encoding="utf-8", newline="\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
