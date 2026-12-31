"""fiscal-config-rol-guard, Entrega A: candados estáticos sobre la migración 20261100000001.

El comportamiento lo ejecuta el gate `supabase/tests/test_fiscal_config_rol_guard.sql` contra Postgres. Acá se
fijan, sin base, las decisiones del design que un cambio descuidado rompería sin que el gate lo note enseguida:

  * D1 — la regla «configuran lo fiscal el dueño y el administrador» se declara una vez por capa (base, backend,
    interfaz) y las tres dicen lo mismo;
  * D2 — el control vive en un disparador `BEFORE INSERT OR UPDATE`, sin `DELETE` (un disparador de borrado se
    cruzaría con la cascada de una cuenta que se elimina) y usa el helper canónico, no una copia del `EXISTS`;
  * D3 — el control se decide por el rol de la sesión, nunca por «no hay usuario» (los claims sobreviven a
    `RESET ROLE`) ni por `current_user` (dentro de una función SECURITY DEFINER siempre es el dueño).
"""
from __future__ import annotations

import re
from pathlib import Path

import pytest

from backend.core.rbac import CAN_CONFIGURE

REPO = Path(__file__).resolve().parents[2]
MIGRATION = REPO / "supabase" / "migrations" / "20261100000001_fiscal_config_rol_guard.sql"
FRONTEND_CAPABILITIES = REPO / "frontend" / "lib" / "rbac-capabilities.ts"

# (función de control, tabla, disparador)
GUARDS = [
    ("fiscal_profiles_guard_owner_admin", "fiscal_profiles", "trg_authz_fiscal_profiles_owner_admin"),
    ("points_of_sale_guard_owner_admin", "points_of_sale", "trg_authz_points_of_sale_owner_admin"),
]
GUARD_IDS = [g[1] for g in GUARDS]


def _sql() -> str:
    return MIGRATION.read_text(encoding="utf-8").replace("\r\n", "\n")


def _function_body(fn: str) -> str:
    """El cuerpo `$function$ … $function$` de `CREATE OR REPLACE FUNCTION public.<fn>()`, sin comentarios."""
    match = re.search(
        rf"CREATE OR REPLACE FUNCTION public\.{fn}\(\).*?AS \$function\$(.*?)\$function\$;", _sql(), re.S
    )
    assert match, f"la migración no define public.{fn}()"
    return re.sub(r"--[^\n]*", "", match.group(1))


def _trigger_ddl(trigger: str) -> str:
    match = re.search(rf"CREATE TRIGGER {trigger}\s+(.*?);", _sql(), re.S)
    assert match, f"la migración no crea el disparador {trigger}"
    return " ".join(match.group(1).split())


# ── D1: una regla, tres capas ────────────────────────────────────────────────


@pytest.mark.parametrize("fn,table,trigger", GUARDS, ids=GUARD_IDS)
def test_guard_requires_exactly_the_can_configure_roles(fn: str, table: str, trigger: str):
    calls = re.findall(r"_account_assert_capability\(\s*NEW\.account_id\s*,\s*ARRAY\[([^\]]*)\]", _function_body(fn))
    assert len(calls) == 1, f"{fn}: se esperaba UNA llamada al helper canónico con la cuenta de la fila"
    assert set(re.findall(r"'([a-z_]+)'", calls[0])) == set(CAN_CONFIGURE)


def test_frontend_declares_the_same_roles():
    source = FRONTEND_CAPABILITIES.read_text(encoding="utf-8")
    match = re.search(r"export const CAN_CONFIGURE: readonly OrgRole\[\] = \[([^\]]*)\]", source)
    assert match, "frontend/lib/rbac-capabilities.ts ya no declara CAN_CONFIGURE con esa forma"
    assert set(re.findall(r'"([a-z_]+)"', match.group(1))) == set(CAN_CONFIGURE)


def test_can_configure_stays_a_sensitive_capability():
    """La configuración fiscal se decide con la base, no con el claim del token: si CAN_CONFIGURE dejara de ser
    sensible, un administrador revocado seguiría configurando hasta que venza su token."""
    from backend.core.rbac import is_sensitive_capability

    assert is_sensitive_capability(CAN_CONFIGURE)


# ── D2: disparador en el punto de paso, sin DELETE, con el helper canónico ───


@pytest.mark.parametrize("fn,table,trigger", GUARDS, ids=GUARD_IDS)
def test_guard_trigger_covers_insert_and_update_but_never_delete(fn: str, table: str, trigger: str):
    ddl = _trigger_ddl(trigger)
    assert ddl.startswith(f"BEFORE INSERT OR UPDATE ON public.{table} FOR EACH ROW"), ddl
    assert "DELETE" not in ddl
    assert ddl.endswith(f"EXECUTE FUNCTION public.{fn}()"), ddl


@pytest.mark.parametrize("fn,table,trigger", GUARDS, ids=GUARD_IDS)
def test_guard_does_not_reimplement_the_role_lookup(fn: str, table: str, trigger: str):
    body = _function_body(fn)
    assert "member_active_roles" not in body and "account_members" not in body, (
        f"{fn} volvió a copiar el EXISTS de roles en vez de usar _account_assert_capability"
    )


@pytest.mark.parametrize("fn,table,trigger", GUARDS, ids=GUARD_IDS)
def test_guard_function_is_internal(fn: str, table: str, trigger: str):
    assert re.search(
        rf"REVOKE ALL ON FUNCTION public\.{fn}\(\) FROM PUBLIC, anon, authenticated;", _sql()
    ), f"{fn} quedaría ejecutable por los roles de aplicación (advisor 0028/0029)"


def test_the_is_default_only_guard_is_replaced_not_kept():
    sql = _sql()
    assert "DROP TRIGGER IF EXISTS trg_points_of_sale_guard_default ON public.points_of_sale;" in sql
    assert "DROP FUNCTION IF EXISTS public.points_of_sale_guard_default_owner_admin();" in sql


# ── D3: a quién alcanza el control ───────────────────────────────────────────


@pytest.mark.parametrize("fn,table,trigger", GUARDS, ids=GUARD_IDS)
def test_guard_is_scoped_by_session_role(fn: str, table: str, trigger: str):
    body = " ".join(_function_body(fn).split())
    assert "current_setting('role', true)" in body
    assert "NOT IN ('authenticated', 'anon')" in body
    # Las dos exenciones que el design descartó.
    assert "auth.uid() IS NULL" not in body, "eximir cuando no hay usuario deja pasar fixtures con claims residuales"
    assert "current_user" not in body, "current_user es el dueño de la función dentro de un SECURITY DEFINER"


@pytest.mark.parametrize("fn,table,trigger", GUARDS, ids=GUARD_IDS)
def test_guard_makes_the_account_immutable(fn: str, table: str, trigger: str):
    body = " ".join(_function_body(fn).split())
    assert "NEW.account_id IS DISTINCT FROM OLD.account_id" in body


# ── D5 y D7: privilegios y bucket ────────────────────────────────────────────


def test_application_roles_lose_delete_and_truncate_and_anon_loses_everything():
    sql = " ".join(_sql().split())
    assert "REVOKE ALL ON TABLE public.fiscal_profiles, public.points_of_sale FROM anon;" in sql
    assert (
        "REVOKE DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE public.fiscal_profiles, public.points_of_sale "
        "FROM authenticated;" in sql
    )
    # La Entrega A no le quita INSERT ni UPDATE a authenticated: el backend desplegado escribe con ese rol.
    assert not re.search(r"REVOKE[^;]*\b(INSERT|UPDATE)\b[^;]*FROM authenticated", sql)


@pytest.mark.parametrize("policy", ["afip_certs_select", "afip_certs_insert", "afip_certs_update"])
def test_the_per_account_certificate_bucket_loses_its_policies(policy: str):
    assert f"DROP POLICY IF EXISTS {policy} ON storage.objects;" in _sql()
