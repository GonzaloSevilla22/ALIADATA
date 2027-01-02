/** rechazo-arca-libera-numero (7.3) — por qué ARCA rechazó una factura, en lenguaje claro. */
import { describe, it, expect } from "vitest"
import { fiscalRejectionNotices, mapFiscalState } from "@/lib/fiscal-comprobante"

const texts = (...args: Parameters<typeof fiscalRejectionNotices>) =>
  fiscalRejectionNotices(...args).map((n) => n.text)

describe("fiscalRejectionNotices", () => {
  it("10015: el CUIT no está en los registros de ARCA, y se puede corregir", () => {
    const [notice] = fiscalRejectionNotices([{ code: 10015, message: "DocNro no registrado" }])

    expect(notice.text).toBe(
      "ARCA rechazó esta factura: el CUIT del cliente no está en sus registros. " +
        "No se emitió nada. Corregí el CUIT y volvé a facturar.",
    )
    expect(notice.action).toBe("edit_client")
  })

  it("10247: el CUIT figura inactivo, con la misma acción", () => {
    const [notice] = fiscalRejectionNotices([{ code: 10247, message: "x" }])

    expect(notice.text).toBe(
      "ARCA rechazó esta factura: el CUIT del cliente figura inactivo en ARCA. " +
        "No se emitió nada. Corregí el CUIT y volvé a facturar.",
    )
    expect(notice.action).toBe("edit_client")
  })

  it.each(["Campo DocTipo inválido", "Campo DocTipo inválido."])(
    "otro código muestra su número y el mensaje de ARCA (%s)",
    (message) => {
      const [notice] = fiscalRejectionNotices([{ code: 10013, message }])

      expect(notice.text).toBe(
        "ARCA rechazó esta factura (código 10013): Campo DocTipo inválido. No se emitió nada.",
      )
      expect(notice.action).toBeUndefined()
    },
  )

  it.each([null, undefined, []])("sin códigos guardados (%s) usa el texto genérico", (rejections) => {
    expect(texts(rejections)).toEqual([
      "No se pudo autorizar esta factura después de varios intentos. No se emitió nada. " +
        "Podés volver a facturar.",
    ])
  })

  it("con varios códigos hay un aviso por cada uno", () => {
    const notices = fiscalRejectionNotices([{ code: 10015, message: "a" }, { code: 10013, message: "b" }])

    expect(notices.map((n) => n.code)).toEqual([10015, 10013])
  })

  it("donde no se puede volver a facturar no lo invita ni ofrece corregir", () => {
    const notices = fiscalRejectionNotices([{ code: 10015, message: "a" }], { canReissue: false })

    expect(notices[0].text).toBe(
      "ARCA rechazó esta factura: el CUIT del cliente no está en sus registros. No se emitió nada.",
    )
    expect(notices[0].action).toBeUndefined()
    expect(texts(null, { canReissue: false })[0]).toBe(
      "No se pudo autorizar esta factura después de varios intentos. No se emitió nada.",
    )
  })
})

describe("mapFiscalState — motivo del rechazo", () => {
  const row = { fiscal_document_id: "fd-1", fiscal_rejections: [{ code: 10015, message: "a" }] }

  it("lo lleva con el comprobante rechazado", () => {
    expect(mapFiscalState({ ...row, fiscal_document_status: "rejected" })?.rejections).toEqual(
      row.fiscal_rejections,
    )
  })

  it("no lo inventa si la lectura no lo trae", () => {
    const state = mapFiscalState({ fiscal_document_id: "fd-1", fiscal_document_status: "rejected" })

    expect(state?.rejections).toBeUndefined()
  })
})
