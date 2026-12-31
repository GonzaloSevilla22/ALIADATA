/**
 * factura-a-b-responsable-inscripto (D16) — textos de las observaciones de ARCA.
 * Los avisos se muestran en Factura A y B; las alertas (hay que anular), en
 * cualquier factura, también C.
 */
import { describe, it, expect } from "vitest"
import { ARCA_RECEPTOR_NOT_FOUND_CODE, fiscalNotices, mapFiscalState } from "@/lib/fiscal-comprobante"

const obs = (code: number, message = "mensaje de ARCA") => ({ code, message })

describe("fiscalNotices", () => {
  it("la 10234 es una alerta: hay que anular con nota de crédito desde ARCA", () => {
    const [notice] = fiscalNotices("factura_a", [obs(10234)])

    expect(notice.severity).toBe("alert")
    expect(notice.action).toBe("fiscal_settings")
    expect(notice.text).toBe(
      "ARCA autorizó esta Factura A, pero indica que tu habilitación de comprobantes está pendiente. " +
        "Hay que anularla con una nota de crédito: por ahora se hace desde ARCA, en «Comprobantes en línea».",
    )
  })

  it("la 10238 (CUIT del receptor inexistente) es una alerta que manda a corregir el cliente", () => {
    expect(ARCA_RECEPTOR_NOT_FOUND_CODE).toBe(10238)
    expect(fiscalNotices("factura_a", [obs(10238)])).toEqual([
      {
        code: 10238,
        severity: "alert",
        action: "edit_client",
        text:
          "ARCA autorizó esta factura, pero avisa que el CUIT del cliente no existe en sus registros. " +
          "Hay que anularla con una nota de crédito: por ahora se hace desde ARCA, en «Comprobantes en línea». " +
          "Corregí el CUIT del cliente antes de volver a facturarle.",
      },
    ])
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
    expect(fiscalNotices("factura_b", [obs(10063), obs(10238)]).map((n) => n.code)).toEqual([10238, 10063])
  })

  it("en una Factura C se muestran las alertas y no los avisos", () => {
    const codes = fiscalNotices("factura_c", [obs(10217), obs(10238), obs(99999), obs(10234)]).map((n) => n.code)

    expect(codes).toEqual([10238, 10234])
  })

  it.each(["nota_credito_a", "nota_credito_b", null, undefined])("en %s no muestra nada", (type) => {
    expect(fiscalNotices(type, [obs(10234), obs(10238), obs(10217)])).toEqual([])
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
