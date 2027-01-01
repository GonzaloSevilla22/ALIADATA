"""
Privacidad de fixtures y documentación (hermana de
``test_fixtures_sin_cuit_real.py``): el repositorio es público y los tests
habían copiado correos personales de usuarios reales.

Como la guardia de CUIT, ésta NO contiene ningún correo real ni su hash (el
hash de un correo se revierte por diccionario): falla ante CUALQUIER dirección
de un proveedor público de correo que no esté en una allow-list explícita. Los
fixtures usan ``example.com``.

Barre los mismos directorios de tests que la guardia de CUIT y además la
documentación (``CHANGES.md``, ``CLAUDE.md``, ``AGENTS.md``, ``docs/``,
``openspec/`` y ``knowledge-base/``), sólo archivos de texto.

Las migraciones (``supabase/migrations/``) quedan FUERA a propósito: hay
migraciones ya aplicadas en producción que contienen correos y no se pueden
editar sin romper el historial, así que barrerlas dejaría la guardia en rojo
para siempre. Una migración nueva con un correo se ataja en la revisión.

El mensaje de fallo nombra archivo y línea, nunca el valor: la salida de CI de
un repositorio público también es pública.

Sólo usa la biblioteca estándar: además de correr con pytest, ``Docs_Sync.yml``
la ejecuta como script en TODOS los PR sin instalar nada.
"""
from __future__ import annotations

import pathlib
import re

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
TEST_DIRS = (
    "backend/tests",
    "frontend/__tests__",
    "frontend/components",
    "frontend/e2e",
    "supabase/tests",
)
DOC_PATHS = (
    "CHANGES.md",
    "CLAUDE.md",
    "AGENTS.md",
    "docs",
    "openspec",
    "knowledge-base",
)
IGNORED_PARTS = {"node_modules", "__pycache__", ".next", "test-results", "playwright-report"}
BINARY_SUFFIXES = {
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".pdf", ".docx", ".xlsx",
    ".zip", ".gz", ".woff", ".woff2", ".ttf", ".mp4", ".pyc",
}

PUBLIC_PROVIDERS = (
    "gmail.com",
    "hotmail.com",
    "hotmail.com.ar",
    "outlook.com",
    "outlook.es",
    "yahoo.com",
    "yahoo.com.ar",
    "live.com",
    "live.com.ar",
    "icloud.com",
)
# El lookahead exige que el dominio termine ahí: `gmail.com.ejemplo.test` no es
# un proveedor público, y un punto final de oración no oculta la dirección.
EMAIL_RE = re.compile(
    r"[A-Za-z0-9._%+-]+@(?:"
    + "|".join(re.escape(domain) for domain in PUBLIC_PROVIDERS)
    + r")(?![A-Za-z0-9-]|\.[A-Za-z0-9])",
    re.IGNORECASE,
)

# Allow-list corta y explícita: las dos direcciones ilustrativas del ejemplo de
# invitaciones (sobre el punto en la parte local), que no son de ninguna persona.
ALLOWED_ILLUSTRATIVE_EMAILS = frozenset({"ab@gmail.com", "a.b@gmail.com"})


def _find_email_offenders(text: str) -> list[int]:
    """Número de línea de cada dirección de proveedor público no admitida."""
    return [
        text.count("\n", 0, match.start()) + 1
        for match in EMAIL_RE.finditer(text)
        if match.group(0).lower() not in ALLOWED_ILLUSTRATIVE_EMAILS
    ]


def _read_text(path: pathlib.Path) -> str | None:
    """Contenido de un archivo de texto; ``None`` si es binario."""
    if path.suffix.lower() in BINARY_SUFFIXES:
        return None
    raw = path.read_bytes()
    # PowerShell redirige en UTF-16: sin esto un log de evidencia pasaría por binario.
    if raw.startswith((b"\xff\xfe", b"\xfe\xff")):
        return raw.decode("utf-16", errors="ignore")
    if b"\0" in raw:
        return None
    return raw.decode("utf-8", errors="ignore")


def _files_under(rel: str):
    base = REPO_ROOT / rel
    candidates = [base] if base.is_file() else base.rglob("*")
    for path in candidates:
        if not path.is_file() or IGNORED_PARTS.intersection(path.parts):
            continue
        if rel == "frontend/components" and "__tests__" not in path.parts:
            continue
        yield path


def _scan(paths) -> list[str]:
    offenders = []
    for path in paths:
        text = _read_text(path)
        if text is None:
            continue
        shown = path.relative_to(REPO_ROOT) if path.is_relative_to(REPO_ROOT) else path
        offenders.extend(f"{shown.as_posix()}:{line}" for line in _find_email_offenders(text))
    return offenders


def main(paths=None) -> int:
    """Barre ``paths`` (por defecto tests y documentación): 0 limpio, 1 si hay
    correos. Imprime sólo archivo y línea."""
    if paths is None:
        paths = (path for rel in TEST_DIRS + DOC_PATHS for path in _files_under(rel))
    offenders = _scan(paths)
    if not offenders:
        return 0
    print(
        "Correo de un proveedor público en tests o documentación (repositorio "
        "público): reemplazarlo por una dirección de example.com. Ubicaciones:"
    )
    print("\n".join(offenders))
    return 1


def test_ningun_test_ni_documento_tiene_un_correo_de_proveedor_publico():
    assert main() == 0, "Ver las ubicaciones (archivo:línea) en la salida capturada."


def test_el_barrido_encuentra_archivos_en_cada_raiz():
    """Sin esto una ruta mal escrita dejaría la guardia en verde por vacía."""
    for rel in TEST_DIRS + DOC_PATHS:
        assert next(_files_under(rel), None) is not None, rel


def test_la_guardia_detecta_un_correo_nuevo_en_un_archivo_temporal(tmp_path):
    # Las direcciones se arman en runtime: escritas enteras, este archivo se
    # denunciaría a sí mismo.
    for domain in PUBLIC_PROVIDERS:
        address = "persona.nueva" + "@" + domain
        offending = tmp_path / "fixture.ts"
        offending.write_text(f'const a = 1\nconst b = "{address.upper()}".\n', encoding="utf-8")
        found = _scan([offending])
        assert found == [f"{offending.as_posix()}:2"], domain
        assert address not in found[0].lower()


def test_la_guardia_lee_un_log_en_utf16(tmp_path):
    log = tmp_path / "evidencia.log"
    log.write_text("persona.nueva" + "@" + "gmail.com", encoding="utf-16")
    assert _scan([log]) == [f"{log.as_posix()}:1"]


def test_la_guardia_deja_pasar_example_com_y_los_ilustrativos():
    ok = "usuario1@example.com contacto@example.com " + " ".join(ALLOWED_ILLUSTRATIVE_EMAILS)
    assert _find_email_offenders(ok) == []


def test_la_guardia_ignora_un_dominio_que_solo_empieza_como_un_proveedor():
    lookalike = "persona" + "@" + "gmail.com.ejemplo.test"
    assert _find_email_offenders(lookalike) == []


def test_main_devuelve_1_y_no_imprime_la_direccion(tmp_path, capsys):
    address = "persona.nueva" + "@" + "gmail.com"
    offending = tmp_path / "fixture.ts"
    offending.write_text(f'const b = "{address}"\n', encoding="utf-8")
    assert main([offending]) == 1
    output = "".join(capsys.readouterr())
    assert f"{offending.as_posix()}:1" in output
    assert address not in output
    assert "persona.nueva" not in output


def test_main_devuelve_0_con_un_archivo_limpio(tmp_path):
    clean = tmp_path / "fixture.ts"
    clean.write_text('const b = "usuario1@example.com"\n', encoding="utf-8")
    assert main([clean]) == 0


if __name__ == "__main__":
    raise SystemExit(main())
