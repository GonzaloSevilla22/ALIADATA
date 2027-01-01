/**
 * fiscal-config-rol-guard (Entrega C1, task 8.4): la validación de CUIT vive en tres
 * capas (frontend, backend y base). Las tres se ejercitan con los MISMOS casos, que
 * están en `fixtures/cuit-cases.json`. El frontend además exige los dos guiones:
 * esa diferencia está declarada caso por caso en el campo `interfaz`.
 */
import { describe, expect, it } from "vitest"
import { isValidCuit } from "@/lib/cuit-utils"
import fixture from "./fixtures/cuit-cases.json"

describe("isValidCuit — casos compartidos con el backend y la base", () => {
  it("la lista no está vacía y tiene casos de los dos resultados", () => {
    expect(fixture.cases.length).toBeGreaterThanOrEqual(10)
    expect(fixture.cases.some((c) => c.interfaz)).toBe(true)
    expect(fixture.cases.some((c) => !c.interfaz)).toBe(true)
  })

  it.each(fixture.cases)("[$value] → $interfaz", ({ value, interfaz }) => {
    expect(isValidCuit(value)).toBe(interfaz)
  })

  it("lo que la interfaz acepta, la base también lo acepta", () => {
    for (const c of fixture.cases) {
      if (c.interfaz) expect(c.base).toBe(true)
    }
  })

  it("la interfaz sólo se aparta de la base por los guiones", () => {
    for (const c of fixture.cases) {
      if (c.base && !c.interfaz) expect(c.value.includes("-")).toBe(false)
    }
  })
})
