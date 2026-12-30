/**
 * factura-a-b-responsable-inscripto — los importes y las alícuotas llegan como
 * texto decimal: se formatean SIN pasarlos por `parseFloat`.
 */
import { describe, it, expect } from "vitest"
import { formatDecimalMoney, formatIvaRate, normalizeIvaRate } from "@/lib/iva"

describe("formatDecimalMoney", () => {
  it.each([
    ["1128.10", "$ 1.128,10"],
    ["100", "$ 100,00"],
    ["0.5", "$ 0,50"],
    ["-12.00", "-$ 12,00"],
    ["9007199254740993.01", "$ 9.007.199.254.740.993,01"],
  ])("%s → %s", (input, expected) => {
    expect(formatDecimalMoney(input)).toBe(expected)
  })
})

describe("alícuotas", () => {
  it.each([["21.00", "21"], ["10.50", "10.5"], ["2.5", "2.5"], ["27", "27"], ["100", "100"]])(
    "normaliza %s → %s",
    (input, expected) => expect(normalizeIvaRate(input)).toBe(expected),
  )

  it("muestra la coma decimal", () => {
    expect(formatIvaRate("10.50")).toBe("10,5%")
    expect(formatIvaRate("21.00")).toBe("21%")
  })
})
