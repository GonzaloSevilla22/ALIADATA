/**
 * receptor-cuit-padron-arca (tarea 4.1) — `CAN_CONFIRM_RECEPTOR`, atada a
 * `backend/core/rbac.py`. Falta atarla a la función de la base
 * (`rpc_confirm_receptor_cuit`): llega con su migración.
 */
import { describe, it, expect } from "vitest"
import fs from "node:fs"
import path from "node:path"
import { CAN_CONFIRM_RECEPTOR, hasCapability } from "@/lib/rbac-capabilities"

const ROOT = path.resolve(__dirname, "../../..")

describe("CAN_CONFIRM_RECEPTOR", () => {
  it("es el dueño y el administrador", () => {
    expect([...CAN_CONFIRM_RECEPTOR].sort()).toEqual(["admin", "owner"])
    for (const role of ["seller", "cashier", "stock", "purchases", "accountant"] as const) {
      expect(hasCapability([role], CAN_CONFIRM_RECEPTOR, true)).toBe(false)
    }
  })

  it("coincide con CAN_CONFIRM_RECEPTOR de backend/core/rbac.py", () => {
    const source = fs.readFileSync(path.join(ROOT, "backend/core/rbac.py"), "utf-8")
    const match = /^CAN_CONFIRM_RECEPTOR\b[^=]*=\s*frozenset\(\{([^}]*)\}\)/m.exec(source)
    expect(match).not.toBeNull()
    const python = [...match![1].matchAll(/"([a-z_]+)"/g)].map((m) => m[1]).sort()
    expect([...CAN_CONFIRM_RECEPTOR].sort()).toEqual(python)
  })
})
