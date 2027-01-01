"""
fiscal-config-rol-guard (Entrega C1, task 8.4): la validación de CUIT vive en tres
capas — `isValidCuit` (frontend), `is_valid_cuit` (backend) y `_fiscal_is_valid_cuit`
(base) — y las tres se ejercitan con los MISMOS casos:

* `frontend/__tests__/fixtures/cuit-cases.json` es la lista;
* este test corre el backend contra ella;
* `frontend/__tests__/cuit-tres-capas.test.ts` corre el frontend contra ella;
* el bloque (8) de `supabase/tests/test_fiscal_profile_upsert_rpc.sql` corre la base
  y acá se comprueba que liste exactamente los mismos casos con el mismo resultado.
"""
from __future__ import annotations

import json
import pathlib
import re

import pytest

from backend.services.fiscal.comprobante import is_valid_cuit

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
FIXTURE = REPO_ROOT / "frontend" / "__tests__" / "fixtures" / "cuit-cases.json"
GATE = REPO_ROOT / "supabase" / "tests" / "test_fiscal_profile_upsert_rpc.sql"
FRONTEND_TEST = REPO_ROOT / "frontend" / "__tests__" / "cuit-tres-capas.test.ts"

CASES = json.loads(FIXTURE.read_text(encoding="utf-8"))["cases"]


def test_the_list_has_cases_of_both_outcomes():
    assert len(CASES) >= 10
    assert {case["base"] for case in CASES} == {True, False}
    assert len({case["value"] for case in CASES}) == len(CASES)


@pytest.mark.parametrize("case", CASES, ids=[repr(case["value"]) for case in CASES])
def test_backend_validator_matches_the_shared_cases(case):
    assert is_valid_cuit(case["value"]) is case["base"]


def _gate_cases() -> dict[str, bool]:
    text = GATE.read_text(encoding="utf-8")
    block = text[text.index("SAVEPOINT b8;"):text.index("ROLLBACK TO SAVEPOINT b8;")]
    values = block[block.index("(VALUES"):block.index(") AS t(value, want)")]
    return {value: want == "true" for value, want in re.findall(r"\('([^']*)', (true|false)\)", values)}


def test_the_database_gate_runs_exactly_the_shared_cases():
    assert _gate_cases() == {case["value"]: case["base"] for case in CASES}


def test_the_database_gate_calls_the_database_validator():
    text = GATE.read_text(encoding="utf-8")
    block = text[text.index("SAVEPOINT b8;"):text.index("ROLLBACK TO SAVEPOINT b8;")]
    assert "public._fiscal_is_valid_cuit(r.value)" in block


def test_the_frontend_test_reads_the_same_list():
    text = FRONTEND_TEST.read_text(encoding="utf-8")
    assert 'from "./fixtures/cuit-cases.json"' in text
    assert "isValidCuit(value)" in text
