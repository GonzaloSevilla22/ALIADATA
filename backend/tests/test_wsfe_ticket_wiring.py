"""v31-wsaa-ticket-cache, Entrega B (grupo 5) — la caché queda conectada.

La caché existió meses sin que ningún punto del relay la pasara. Estos tests
fijan que no vuelva a ocurrir: un solo constructor con conexión obligatoria, un
candado sobre el resto del backend y el ajuste de ambientes.
"""
from __future__ import annotations

import ast
import inspect
import pathlib
from unittest.mock import MagicMock, patch

import pytest

from backend.core.config import Settings
from backend.services.fiscal import adapter_factory, fiscal_profile_service
from backend.services.fiscal.platform_ticket_cache import PlatformPostgresTicketCache
from backend.services.fiscal.wsfe_adapter import WSFEAdapter
from backend.services.fiscal.wsfe_stub_adapter import WSFEStubAdapter

BACKEND = pathlib.Path(__file__).resolve().parents[1]
FACTORY = BACKEND / "services" / "fiscal" / "adapter_factory.py"
GUARDED = ("WSFEAdapter", "build_cae_adapter")


# ── 5.1 — candado ────────────────────────────────────────────────────────────

def _violations(source: str) -> list[str]:
    """Llamadas a un constructor vigilado (también importado con otro nombre)."""
    tree = ast.parse(source)
    names = set(GUARDED)
    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom):
            names |= {a.asname for a in node.names if a.name in GUARDED and a.asname}
    found = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            func = node.func
            name = func.id if isinstance(func, ast.Name) else getattr(func, "attr", None)
            if name in names:
                found.append(f"{name} (línea {node.lineno})")
    return found


def _production_modules():
    for path in BACKEND.rglob("*.py"):
        parts = path.relative_to(BACKEND).parts
        if parts[0] in ("tests", ".venv") or path == FACTORY:
            continue
        yield path


def test_only_the_factory_builds_the_real_adapter():
    modules = list(_production_modules())
    assert any(p.name == "fiscal.py" for p in modules), "el barrido no está mirando el backend"

    offenders = {
        str(path.relative_to(BACKEND)): found
        for path in modules
        if (found := _violations(path.read_text(encoding="utf-8")))
    }

    assert offenders == {}, (
        "Sólo adapter_factory.py puede construir el adapter: cualquier otro punto "
        "debe usar build_cae_adapter_from_settings(conn), que conecta la caché del TA."
    )


@pytest.mark.parametrize(
    "seeded",
    [
        "adapter = WSFEAdapter(platform_provider=p)",
        "adapter = wsfe_adapter.WSFEAdapter()",
        "from x import WSFEAdapter as Real\nadapter = Real()",
        "def f():\n    return build_cae_adapter(platform_provider=p)",
    ],
)
def test_the_lock_detects_a_seeded_violation(seeded):
    assert _violations(seeded) != []


def test_the_lock_accepts_the_settings_constructor():
    assert _violations("a = build_cae_adapter_from_settings(conn)\nisinstance(a, WSFEAdapter)") == []


# ── 5.2 — el ajuste ──────────────────────────────────────────────────────────

def test_only_homologacion_is_enabled_by_default(monkeypatch):
    monkeypatch.delenv("AFIP_TA_CACHE_AMBIENTES", raising=False)

    assert Settings(_env_file=None).afip_ta_cache_ambientes == "homologacion"


def test_the_environment_variable_overrides_the_default(monkeypatch):
    monkeypatch.setenv("AFIP_TA_CACHE_AMBIENTES", "ninguno")

    assert Settings(_env_file=None).afip_ta_cache_ambientes == "ninguno"


# ── 5.3 — un solo constructor, con conexión ──────────────────────────────────

def _settings(ambientes: str = "homologacion", configured: bool = True) -> MagicMock:
    value = "x" if configured else ""
    return MagicMock(
        afip_platform_cert=value, afip_platform_key=value, afip_platform_cuit=value,
        afip_platform_cert_homo=value, afip_platform_key_homo=value, afip_platform_cuit_homo=value,
        afip_ta_cache_ambientes=ambientes,
    )


@pytest.mark.parametrize(
    ("raw", "expected"),
    [
        ("homologacion", {"homologacion"}),
        ("homologacion,produccion", {"homologacion", "produccion"}),
        ("ninguno", set()),
        ("cualquiera", set()),
    ],
)
def test_the_factory_wires_the_cache_on_the_given_connection(raw, expected):
    conn = MagicMock()

    with patch("backend.core.config.settings", _settings(raw)):
        adapter = adapter_factory.build_cae_adapter_from_settings(conn)

    assert isinstance(adapter, WSFEAdapter)
    cache = adapter._ticket_cache
    assert isinstance(cache, PlatformPostgresTicketCache)
    assert cache._repo.conn is conn
    assert cache._ambientes == frozenset(expected)


def test_without_platform_credentials_it_is_the_stub_and_the_cache_is_not_touched():
    conn = MagicMock()

    with patch("backend.core.config.settings", _settings(configured=False)):
        adapter = adapter_factory.build_cae_adapter_from_settings(conn)

    assert isinstance(adapter, WSFEStubAdapter)
    assert conn.mock_calls == []


def test_building_without_a_connection_is_an_immediate_error():
    with pytest.raises(TypeError):
        adapter_factory.build_cae_adapter_from_settings()
    with pytest.raises(TypeError, match="conexión"):
        adapter_factory.build_cae_adapter_from_settings(None)


def test_the_relay_requires_an_adapter():
    """La rama `adapter is None` (sin callers) armaba un adapter sin caché."""
    parameter = inspect.signature(
        fiscal_profile_service.process_all_pending_documents).parameters["adapter"]

    assert parameter.default is inspect.Parameter.empty
