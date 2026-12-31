"""Sonda de la tarea 1.4: el control de rol por la API de datos REAL del stack local (PostgREST).

Siembra una cuenta con un dueño y un vendedor, escribe el perfil fiscal y un punto de venta por HTTP
con el token de cada uno, y borra todo al terminar. Sólo corre contra el stack local.

Uso (desde la raíz del repo, con el stack local arriba y la migración 20261100000001 aplicada):

    eval "$(npx supabase status -o env | grep -E '^(ANON_KEY|JWT_SECRET)=')"; export ANON_KEY JWT_SECRET
    python openspec/changes/fiscal-config-rol-guard/evidence/sonda-postgrest.py

Las dos variables son las del stack local (las imprime `supabase status`); el script no las muestra.
"""
from __future__ import annotations

import asyncio
import os
import sys
import time
from pathlib import Path

import asyncpg
import httpx
import jwt

REPO = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(REPO / "backend" / "tests"))
from integration_db import assert_local_dsn, cleanup_account, seed_account  # noqa: E402

API = "http://127.0.0.1:54321/rest/v1"
ANON_KEY = os.environ["ANON_KEY"]
JWT_SECRET = os.environ["JWT_SECRET"]


def token(user_id: object, account_id: object) -> str:
    now = int(time.time())
    claims = {
        "sub": str(user_id),
        "role": "authenticated",
        "aud": "authenticated",
        "iat": now,
        "exp": now + 600,
        "app_metadata": {"account_id": str(account_id)},
    }
    return jwt.encode(claims, JWT_SECRET, algorithm="HS256")


def headers(bearer: str | None) -> dict[str, str]:
    return {
        "apikey": ANON_KEY,
        "Authorization": f"Bearer {bearer or ANON_KEY}",
        "Content-Type": "application/json",
        "Prefer": "return=representation",
    }


def show(label: str, response: httpx.Response) -> dict:
    try:
        body = response.json()
    except ValueError:
        body = {}
    if isinstance(body, dict):
        detail = f"code={body.get('code')} message={body.get('message')}"
    else:
        detail = f"filas={len(body)}"
    print(f"  {label:<58} HTTP {response.status_code}  {detail}")
    return body if isinstance(body, dict) else {"rows": body}


async def main() -> int:
    conn = await asyncpg.connect(assert_local_dsn())
    owner, account = await seed_account(conn, "fcrg-sonda-owner")
    seller, seller_account = await seed_account(conn, "fcrg-sonda-seller")
    failures: list[str] = []

    def expect(label: str, got: object, want: object) -> None:
        if got != want:
            failures.append(f"{label}: esperaba {want!r}, obtuve {got!r}")

    try:
        member = await conn.fetchval(
            "INSERT INTO public.account_members (account_id, user_id, role) VALUES ($1, $2, 'member') RETURNING id",
            account, seller,
        )
        await conn.execute("DELETE FROM public.account_member_roles WHERE member_id = $1", member)
        await conn.execute(
            "INSERT INTO public.account_member_roles (account_id, member_id, role) VALUES ($1, $2, 'seller')",
            account, member,
        )
        profile = await conn.fetchval(
            "INSERT INTO public.fiscal_profiles (account_id, cuit, iva_condition, ambiente) "
            "VALUES ($1, '20990630045', 'monotributista', 'homologacion') RETURNING id",
            account,
        )
        pv = await conn.fetchval(
            "INSERT INTO public.points_of_sale (fiscal_profile_id, account_id, numero) VALUES ($1, $2, 3) RETURNING id",
            profile, account,
        )

        t_owner, t_seller = token(owner, account), token(seller, account)
        async with httpx.AsyncClient(timeout=30) as http:
            print("Vendedor (rol de carga que no configura):")
            r = await http.patch(f"{API}/fiscal_profiles", params={"id": f"eq.{profile}"},
                                 headers=headers(t_seller), json={"ambiente": "produccion"})
            expect("vendedor cambia el ambiente", show("PATCH fiscal_profiles (ambiente)", r).get("code"), "P0403")
            r = await http.patch(f"{API}/points_of_sale", params={"id": f"eq.{pv}"},
                                 headers=headers(t_seller), json={"is_active": False})
            expect("vendedor da de baja un punto de venta", show("PATCH points_of_sale (is_active)", r).get("code"), "P0403")
            r = await http.post(f"{API}/points_of_sale", headers=headers(t_seller),
                                json={"fiscal_profile_id": str(profile), "account_id": str(account), "numero": 7})
            expect("vendedor da de alta un punto de venta", show("POST points_of_sale", r).get("code"), "P0403")
            r = await http.get(f"{API}/fiscal_profiles", params={"select": "ambiente"}, headers=headers(t_seller))
            body = show("GET fiscal_profiles (lectura)", r)
            expect("el vendedor sigue leyendo el perfil", (r.status_code, len(body.get("rows", []))), (200, 1))

            print("Dueño:")
            r = await http.patch(f"{API}/fiscal_profiles", params={"id": f"eq.{profile}"},
                                 headers=headers(t_owner), json={"iva_condition": "exento"})
            expect("dueño cambia la condición de IVA", (r.status_code, len(show("PATCH fiscal_profiles (iva_condition)", r).get("rows", []))), (200, 1))
            r = await http.patch(f"{API}/points_of_sale", params={"id": f"eq.{pv}"},
                                 headers=headers(t_owner), json={"is_active": False})
            expect("dueño da de baja el punto de venta", (r.status_code, len(show("PATCH points_of_sale (is_active)", r).get("rows", []))), (200, 1))
            r = await http.delete(f"{API}/points_of_sale", params={"id": f"eq.{pv}"}, headers=headers(t_owner))
            expect("ni el dueño borra por la API de datos", show("DELETE points_of_sale", r).get("code"), "42501")

            print("Sin sesión (anon):")
            r = await http.get(f"{API}/fiscal_profiles", params={"select": "id"}, headers=headers(None))
            expect("anon no lee la tabla", show("GET fiscal_profiles", r).get("code"), "42501")

        state = await conn.fetchrow(
            "SELECT fp.ambiente, fp.iva_condition, pv.is_active, "
            "       (SELECT count(*) FROM public.points_of_sale x WHERE x.account_id = fp.account_id) AS pvs "
            "FROM public.fiscal_profiles fp JOIN public.points_of_sale pv ON pv.id = $2 WHERE fp.id = $1",
            profile, pv,
        )
        print("Estado final en la base:")
        print(f"  ambiente={state['ambiente']} iva_condition={state['iva_condition']} "
              f"punto de venta activo={state['is_active']} puntos de venta={state['pvs']}")
        expect("estado final", tuple(state.values()), ("homologacion", "exento", False, 1))

        trail = await conn.fetch(
            "SELECT action, (user_id = $2) AS del_dueno, metadata FROM public.audit_logs "
            "WHERE account_id = $1 AND entity_type IN ('fiscal_profile', 'point_of_sale') ORDER BY created_at, id",
            account, owner,
        )
        print("Rastro en audit_logs:")
        for row in trail:
            print(f"  {row['action']:<28} hecho por el dueño={row['del_dueno']}  metadata={row['metadata']}")
        expect("acciones del rastro", [r["action"] for r in trail],
               ["fiscal_profile.created", "point_of_sale.created", "fiscal_profile.updated", "point_of_sale.deactivated"])
        expect("los dos cambios por HTTP son del dueño", [r["del_dueno"] for r in trail[2:]], [True, True])
    finally:
        await cleanup_account(conn, seller, seller_account)
        await cleanup_account(conn, owner, account)
        left = await conn.fetchval("SELECT count(*) FROM auth.users WHERE id = ANY($1::uuid[])", [owner, seller])
        print(f"Limpieza: usuarios de la sonda que quedan = {left}")
        await conn.close()

    if failures:
        print("SONDA FALLÓ:")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print("SONDA OK: por la API de datos el vendedor recibe P0403 en cada escritura, el dueño escribe y deja rastro, "
          "nadie borra y anon no lee.")
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
