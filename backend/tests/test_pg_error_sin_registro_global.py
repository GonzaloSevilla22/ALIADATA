"""
Aislamiento entre tests: ningún módulo de tests registra una clase de error
global de asyncpg.

asyncpg anota en un mapa global por código toda subclase de sus errores cuyo
cuerpo declara ``sqlstate``. Desde que esa clase se crea, cada error REAL con
ese código en el mismo proceso se instancia con ella, y un test de integración
recibe el texto fijo del simulacro en vez del mensaje de la base. CI no lo ve
porque corre los herméticos y los de integración en procesos distintos.

Se simula con una instancia y el atributo, que no registra nada::

    err = asyncpg.PostgresError(message)
    err.sqlstate = sqlstate

El chequeo es estático (AST) y conservador: no importa asyncpg, y cualquier
base que no sea un tipo builtin cuenta. Está pensado para atajar el descuido,
no la evasión deliberada. Límites: no ve un namespace armado en otra variable,
``types.new_class``, una clase que sólo declara ``metaclass=``, ni un
``sqlstate`` ligado dentro de un ``if``/``try``/``with`` del cuerpo de la clase.
"""
from __future__ import annotations

import ast
import builtins
import pathlib

import pytest

TESTS_DIR = pathlib.Path(__file__).resolve().parent


def _is_builtin_type(node: ast.expr) -> bool:
    return isinstance(node, ast.Name) and isinstance(getattr(builtins, node.id, None), type)


def _binds_sqlstate(statement: ast.stmt) -> bool:
    if isinstance(statement, ast.Assign):
        targets = statement.targets
    elif isinstance(statement, ast.AnnAssign) and statement.value is not None:
        targets = [statement.target]
    else:
        return False
    # Sólo nombres que se ligan: `obj.sqlstate = x` no crea un atributo de clase.
    return any(
        isinstance(node, ast.Name) and node.id == "sqlstate" and isinstance(node.ctx, ast.Store)
        for target in targets
        for node in ast.walk(target)
    )


def _namespace_declares_sqlstate(namespace: ast.expr) -> bool:
    if isinstance(namespace, ast.Dict):
        return any(
            isinstance(key, ast.Constant) and key.value == "sqlstate" for key in namespace.keys
        )
    return (
        isinstance(namespace, ast.Call)
        and isinstance(namespace.func, ast.Name)
        and namespace.func.id == "dict"
        and any(keyword.arg == "sqlstate" for keyword in namespace.keywords)
    )


def find_global_error_registrations(source: str) -> list[tuple[int, str]]:
    """``(línea, motivo)`` de cada clase que asyncpg podría registrar globalmente."""
    found = []
    for node in ast.walk(ast.parse(source)):
        if isinstance(node, ast.ClassDef):
            if any(not _is_builtin_type(base) for base in node.bases) and any(
                _binds_sqlstate(statement) for statement in node.body
            ):
                found.append((node.lineno, f"R1: la clase {node.name} declara sqlstate en el cuerpo"))
        elif (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Name)
            and node.func.id == "type"
            and len(node.args) == 3
        ):
            bases, namespace = node.args[1], node.args[2]
            only_builtins = isinstance(bases, ast.Tuple) and all(
                _is_builtin_type(base) for base in bases.elts
            )
            if not only_builtins and _namespace_declares_sqlstate(namespace):
                found.append((node.lineno, "R2: type() crea una clase con sqlstate"))
    return sorted(found)


def test_ningun_modulo_de_tests_registra_clases_de_error_globales():
    modules = [
        path for path in sorted(TESTS_DIR.rglob("*.py")) if "__pycache__" not in path.parts
    ]
    # Que no quede en verde por vacío si cambia la ubicación de los tests.
    assert pathlib.Path(__file__).resolve() in modules
    assert len(modules) >= 50, len(modules)

    offenders = [
        f"{path.relative_to(TESTS_DIR.parents[1]).as_posix()}:{line} — {reason}"
        for path in modules
        for line, reason in find_global_error_registrations(path.read_text(encoding="utf-8-sig"))
    ]
    assert not offenders, (
        "Una subclase con `sqlstate` en el cuerpo queda registrada en asyncpg para todo el proceso.\n"
        "Simulá con una instancia: err = asyncpg.PostgresError(msg); err.sqlstate = 'P0422'.\n"
        + "\n".join(offenders)
    )


MARKED = {
    "en_un_test_con_alias": """
def test_x():
    import asyncpg as _asyncpg

    class FakePostgresError(_asyncpg.PostgresError):
        sqlstate = "P0422"
""",
    "a_nivel_de_modulo": """
import asyncpg

class Fake(asyncpg.PostgresError):
    sqlstate = "P0422"
""",
    "hija_de_unique_violation": """
class Fake(asyncpg.exceptions.UniqueViolationError):
    sqlstate = "23505"
""",
    "base_importada_por_nombre": """
from asyncpg import PostgresError

class Fake(PostgresError):
    sqlstate = "P0422"
""",
    "anotada_con_valor": """
class Fake(asyncpg.PostgresError):
    sqlstate: str = "P0422"
""",
    "desempaquetada": """
class Fake(asyncpg.PostgresError):
    sqlstate, detail = "P0422", None
""",
    "hija_de_clase_intermedia_local": """
class Base(asyncpg.PostgresError):
    pass

class Fake(Base):
    sqlstate = "P0422"
""",
    "type_con_dict_literal": """
Fake = type("Fake", (asyncpg.PostgresError,), {"sqlstate": "P0422"})
""",
    "type_con_dict_llamada": """
Fake = type("Fake", (asyncpg.PostgresError,), dict(sqlstate="P0422"))
""",
}

NOT_MARKED = {
    "instancia_mas_atributo": """
def _pg_error(sqlstate, message):
    err = asyncpg.PostgresError(message)
    err.sqlstate = sqlstate
    return err
""",
    "atributo_de_instancia_en_init": """
class Fake(asyncpg.PostgresError):
    def __init__(self):
        self.sqlstate = "P0422"
""",
    "excepcion_builtin": """
class _Anulado(Exception):
    sqlstate = "P0437"
""",
    "anotacion_sin_valor": """
class Fake(asyncpg.PostgresError):
    sqlstate: str
""",
    "clase_sin_bases": """
class Fila:
    sqlstate = "P0422"
""",
    "variable_local_de_un_metodo": """
class Fake(asyncpg.PostgresError):
    def code(self):
        sqlstate = "P0422"
        return sqlstate
""",
    "atributo_de_otro_objeto_en_el_cuerpo": """
class Fake(asyncpg.PostgresError):
    holder.sqlstate = "P0422"
""",
    "type_solo_con_builtins": """
Fake = type("Fake", (Exception,), {"sqlstate": "P0422"})
""",
}


@pytest.mark.parametrize("source", MARKED.values(), ids=MARKED.keys())
def test_el_candado_marca_cada_forma_que_registra(source):
    assert len(find_global_error_registrations(source)) == 1


@pytest.mark.parametrize("source", NOT_MARKED.values(), ids=NOT_MARKED.keys())
def test_el_candado_deja_pasar_lo_que_no_registra(source):
    assert find_global_error_registrations(source) == []
