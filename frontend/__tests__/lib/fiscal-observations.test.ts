/**
 * factura-a-b-responsable-inscripto (D16) — textos de las observaciones de ARCA.
 * Sólo se muestran en Factura A y B: en una C no aparece nada nuevo.
 */
import { describe, it, expect } from "vitest"
import { fiscalNotices, mapFiscalState } from "@/lib/fiscal-comprobante"

const obs = (code: number, message = "mensaje de ARCA") => ({ code, message })

describe("fiscalNotices", () => {
  it("la 10234 es una alerta: hay que anular con nota de crédito desde ARCA", () => {
    const [notice] = fiscalNotices("factura_a", [obs(10234)])

    expect(notice.severity).toBe("alert")
    expect(notice.text).toBe(
      "ARCA autorizó esta Factura A pero indica que tu habilitación de comprobantes está pendiente: " +
        "hay que anularla con una nota de crédito desde ARCA.",
    )
  })

  it.each([
    [10217, /monotributista/i],
    [10063, /activo en IVA o en el monotributo/i],
    [10188, /Factura de Crédito Electrónica/i],
  ])("la %i es un aviso con texto propio", (code, text) => {
    const [notice] = fiscalNotices("factura_a", [obs(code)])

    expect(notice.severity).toBe("warning")
    expect(notice.text).toMatch(text)
    expect(notice.text).not.toContain("mensaje de ARCA")
  })

  it("otro código se muestra con el mensaje de ARCA", () => {
    expect(fiscalNotices("factura_b", [obs(99999, "Algo raro")])).toEqual([
      { code: 99999, severity: "warning", text: "ARCA observó (código 99999): Algo raro" },
    ])
  })

  it("la alerta va primero", () => {
    expect(fiscalNotices("factura_a", [obs(10188), obs(10234)]).map((n) => n.code)).toEqual([10234, 10188])
  })

  it.each(["factura_c", "nota_credito_b", null, undefined])("en %s no muestra nada", (type) => {
    expect(fiscalNotices(type, [obs(10234), obs(10217)])).toEqual([])
  })

  it.each([null, undefined, []])("sin observaciones (%s) no muestra nada", (value) => {
    expect(fiscalNotices("factura_a", value)).toEqual([])
  })
})

describe("mapFiscalState — observaciones", () => {
  const row = { fiscal_document_id: "fd-1", fiscal_document_status: "authorized" }

  it("las lleva cuando existen", () => {
    expect(mapFiscalState({ ...row, fiscal_observaciones: [obs(10063)] })?.observations).toEqual([obs(10063)])
  })

  it("sin ellas el estado queda como antes", () => {
    expect(mapFiscalState({ ...row, fiscal_observaciones: null })).not.toHaveProperty("observations")
  })
})
