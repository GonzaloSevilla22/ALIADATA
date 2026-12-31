/**
 * receptor-cuit-padron-arca (tareas 5.1 a 5.3) — el freno por CUIT en las dos
 * superficies: la vista previa de la Factura A/B y el diálogo de la Factura C.
 * CUIT inventados.
 */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import React from "react"

const { getMock, postMock, putMock, toastMock, orgRole } = vi.hoisted(() => ({
  getMock: vi.fn(),
  postMock: vi.fn(),
  putMock: vi.fn(),
  toastMock: { success: vi.fn(), error: vi.fn(), info: vi.fn() },
  orgRole: { roles: ["owner"] as string[] },
}))
vi.mock("@/lib/api/python-client", () => ({ pythonClient: { get: getMock, post: postMock, put: putMock } }))
vi.mock("sonner", () => ({ toast: toastMock }))
vi.mock("@/hooks/useOrgRole", () => ({
  useOrgRole: () => ({ roles: orgRole.roles, rolesResolved: true }),
}))
vi.mock("@/components/fiscal/FiscalDocumentBadge", () => ({ FiscalDocumentBadge: () => <span>badge</span> }))

import { EmitInvoiceButton } from "@/components/fiscal/EmitInvoiceButton"
import { PythonApiError } from "@/lib/api/python-api-error"
import type { IvaCondition } from "@/hooks/data/use-fiscal-profile"

const MESSAGE = "ARCA avisó que el CUIT de este cliente no existe."
const ASK = "Si el CUIT es correcto, pedile al dueño o a un administrador que lo confirme."
const WARNING = "Si ARCA vuelve a observarlo, vas a tener que anular también la próxima factura."

const PV = (id: string, numero: number) => ({
  id, numero, is_active: true, is_default: numero === 3,
  fiscal_profile_id: "fp-1", account_id: "acc-1", branch_id: null, created_at: "2026-09-26T00:00:00Z",
})
const CLIENT_ROW = {
  id: "c-1", account_id: "acc-1", name: "Distribuidora Inventada", email: null, phone: null,
  tax_id: "30-71234567-1", iva_condition: "responsable_inscripto", legal_name: "Distribuidora Inventada SA",
  fiscal_address: "Calle Falsa 123", created_at: "2026-09-26T00:00:00Z",
}
const preview = (blockers: Array<{ code: string; message: string }>) => ({
  comprobante_type: "factura_a", letter: "A", total: "1210.00", neto: "1000.00", iva_amount: "210.00",
  iva_alicuota_id: 5,
  iva_breakdown: { alicuotas: [{ id: 5, rate: "21", base: "1000.00", amount: "210.00" }], lineas: [] },
  receptor: {
    client_id: "c-1", legal_name: "Distribuidora Inventada SA", iva_condition: "responsable_inscripto",
    doc_tipo: 80, doc_nro: "30712345671", address: "Calle Falsa 123",
  },
  blockers, warnings: [],
})

let condition: IvaCondition = "monotributista"
let points = [PV("pv-3", 3)]
let blockers: Array<{ code: string; message: string }> = []
const onEmitFailed = vi.fn()

beforeEach(() => {
  orgRole.roles = ["owner"]
  points = [PV("pv-3", 3)]
  blockers = [{ code: "client_cuit_observed", message: MESSAGE }]
  toastMock.success.mockReset()
  toastMock.error.mockReset()
  putMock.mockReset().mockResolvedValue(CLIENT_ROW)
  postMock.mockReset().mockImplementation(async (path: string) => {
    if (path === "/fiscal/receptor-checks/confirm") {
      blockers = []
      return undefined
    }
    throw new PythonApiError("Conflicto: client_cuit_observed: ARCA avisó…", 409, { code: "client_cuit_observed" })
  })
  sessionStorage.clear()
  getMock.mockReset().mockImplementation(async (path: string) => {
    if (path === "/fiscal/points-of-sale") return points
    if (path === "/fiscal/profile") {
      return {
        id: "fp-1", account_id: "acc-1", cuit: "20123456786", iva_condition: condition, iibb_condition: null,
        ambiente: "homologacion", delegacion_autorizada: true, certificado_afip_path: null,
        created_at: "2026-09-26T00:00:00Z",
      }
    }
    if (path === "/sales-orders/so-1/invoice-preview") return preview(blockers)
    if (path === "/clients/c-1") return CLIENT_ROW
    if (path === "/clients") return [CLIENT_ROW]
    throw new Error(`GET inesperado: ${path}`)
  })
})

function renderButton(iva: IvaCondition, clientId: string | null = "c-1") {
  condition = iva
  onEmitFailed.mockReset()
  const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <EmitInvoiceButton
        salesOrderId="so-1"
        salesOrderStatus="confirmed"
        fiscalDocumentId={null}
        ivaConditionEmisor={iva}
        clientId={clientId}
        onEmitFailed={onEmitFailed}
      />
    </QueryClientProvider>,
  )
}

async function clickEmit(user: ReturnType<typeof userEvent.setup>) {
  const button = await screen.findByRole("button", { name: /Emitir comprobante AFIP/ })
  await waitFor(() => expect(button).toBeEnabled())
  await user.click(button)
}

const confirmCalls = () => postMock.mock.calls.filter(([p]) => p === "/fiscal/receptor-checks/confirm")

describe("Factura C frenada", () => {
  it("abre un diálogo con el motivo, sin toast y sin desmontar la fila", async () => {
    const user = userEvent.setup()
    renderButton("monotributista")
    await clickEmit(user)

    const dialog = await screen.findByRole("dialog", { name: "No se puede facturar todavía" })
    expect(dialog).toHaveTextContent(MESSAGE)
    expect(dialog).not.toHaveTextContent("client_cuit_observed")
    expect(within(dialog).getByRole("button", { name: "Corregir el CUIT del cliente" })).toBeInTheDocument()
    expect(within(dialog).getByRole("button", { name: "El CUIT es correcto" })).toBeInTheDocument()
    expect(toastMock.error).not.toHaveBeenCalled()
    expect(onEmitFailed).not.toHaveBeenCalled()
  })

  it("con dos puntos de venta cierra la elección y muestra el freno", async () => {
    points = [PV("pv-3", 3), PV("pv-4", 4)]
    const user = userEvent.setup()
    renderButton("monotributista")
    await clickEmit(user)
    await user.click(within(await screen.findByRole("dialog")).getByRole("button", { name: "Confirmar y enviar al ARCA" }))

    expect(await screen.findByRole("dialog", { name: "No se puede facturar todavía" })).toBeInTheDocument()
    expect(screen.getAllByRole("dialog")).toHaveLength(1)
  })

  it("el dueño confirma en dos pasos y el diálogo se cierra", async () => {
    const user = userEvent.setup()
    renderButton("monotributista")
    await clickEmit(user)
    const dialog = await screen.findByRole("dialog", { name: "No se puede facturar todavía" })

    await user.click(within(dialog).getByRole("button", { name: "El CUIT es correcto" }))
    expect(dialog).toHaveTextContent(WARNING)
    expect(confirmCalls()).toHaveLength(0)
    await user.click(within(dialog).getByRole("button", { name: "Confirmar que es correcto" }))

    await waitFor(() => expect(confirmCalls()).toEqual([["/fiscal/receptor-checks/confirm", { client_id: "c-1" }]]))
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
    expect(toastMock.success).toHaveBeenCalledWith("CUIT confirmado. Tocá «Facturar» de nuevo.")
  })

  it("corregir el cliente guarda y cierra", async () => {
    const user = userEvent.setup()
    renderButton("monotributista")
    await clickEmit(user)
    await user.click(await screen.findByRole("button", { name: "Corregir el CUIT del cliente" }))
    await user.clear(await screen.findByLabelText("CUIT / DNI"))
    await user.type(screen.getByLabelText("CUIT / DNI"), "20-33333333-4")
    await user.click(screen.getByRole("button", { name: "Actualizar cliente" }))

    await waitFor(() => expect(putMock).toHaveBeenCalledWith(
      "/clients/c-1", expect.objectContaining({ tax_id: "20-33333333-4" })))
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
    expect(toastMock.success).toHaveBeenCalledWith("Datos guardados. Tocá «Facturar» de nuevo.")
  })

  it("un vendedor no ve la confirmación y lee a quién pedírsela", async () => {
    orgRole.roles = ["seller"]
    const user = userEvent.setup()
    renderButton("monotributista")
    await clickEmit(user)
    const dialog = await screen.findByRole("dialog", { name: "No se puede facturar todavía" })

    expect(dialog).toHaveTextContent(ASK)
    expect(within(dialog).queryByRole("button", { name: "El CUIT es correcto" })).toBeNull()
    expect(within(dialog).getByRole("button", { name: "Corregir el CUIT del cliente" })).toBeInTheDocument()
  })

  it("un rechazo de la confirmación se muestra y el freno sigue", async () => {
    postMock.mockImplementation(async (path: string) => {
      if (path === "/fiscal/receptor-checks/confirm") {
        throw new PythonApiError("insufficient_role: …", 403, { code: "insufficient_role" })
      }
      throw new PythonApiError("Conflicto: client_cuit_observed", 409, { code: "client_cuit_observed" })
    })
    const user = userEvent.setup()
    renderButton("monotributista")
    await clickEmit(user)
    const dialog = await screen.findByRole("dialog", { name: "No se puede facturar todavía" })
    await user.click(within(dialog).getByRole("button", { name: "El CUIT es correcto" }))
    await user.click(within(dialog).getByRole("button", { name: "Confirmar que es correcto" }))

    expect(await within(dialog).findByRole("alert")).toHaveTextContent("Sólo el dueño o un administrador")
    expect(toastMock.success).not.toHaveBeenCalled()
  })

  it("sin cliente a mano lleva a la lista y no ofrece confirmar", async () => {
    const user = userEvent.setup()
    renderButton("monotributista", null)
    await clickEmit(user)
    const dialog = await screen.findByRole("dialog", { name: "No se puede facturar todavía" })

    expect(within(dialog).getByRole("link", { name: "Ir a Clientes" })).toHaveAttribute("href", "/clientes")
    expect(within(dialog).queryByRole("button", { name: "El CUIT es correcto" })).toBeNull()
  })
})

describe("vista previa frenada (Factura A/B)", () => {
  it.each(["client_cuit_observed", "client_cuit_not_in_padron"])(
    "%s: ofrece corregir el CUIT y confirmar, sin poder emitir", async (code) => {
      blockers = [{ code, message: MESSAGE }]
      const user = userEvent.setup()
      renderButton("responsable_inscripto")
      await clickEmit(user)
      const dialog = await screen.findByRole("dialog")

      expect(await within(dialog).findByText(MESSAGE)).toBeInTheDocument()
      expect(within(dialog).getByRole("button", { name: "Corregir el CUIT del cliente" })).toBeInTheDocument()
      expect(within(dialog).getByRole("button", { name: "El CUIT es correcto" })).toBeInTheDocument()
      expect(within(dialog).queryByRole("button", { name: "Completar datos del cliente" })).toBeNull()
      expect(within(dialog).getByRole("button", { name: "Emitir Factura A" })).toBeDisabled()
    })

  it("al confirmar se recalcula y deja emitir", async () => {
    const user = userEvent.setup()
    renderButton("responsable_inscripto")
    await clickEmit(user)
    const dialog = await screen.findByRole("dialog")
    await user.click(await within(dialog).findByRole("button", { name: "El CUIT es correcto" }))
    await user.click(within(dialog).getByRole("button", { name: "Confirmar que es correcto" }))

    await waitFor(() => expect(within(dialog).getByRole("button", { name: "Emitir Factura A" })).toBeEnabled())
    expect(within(dialog).queryByText(MESSAGE)).toBeNull()
  })

  it("un freno que aparece al emitir recalcula sin cerrar", async () => {
    blockers = []
    postMock.mockImplementation(async () => {
      blockers = [{ code: "client_cuit_observed", message: MESSAGE }]
      throw new PythonApiError("Conflicto: client_cuit_observed: x", 409, { code: "client_cuit_observed" })
    })
    const user = userEvent.setup()
    renderButton("responsable_inscripto")
    await clickEmit(user)
    const dialog = await screen.findByRole("dialog")
    await within(dialog).findByRole("heading", { name: "Factura A" })
    await user.click(within(dialog).getByRole("button", { name: "Emitir Factura A" }))

    expect(await within(dialog).findByRole("button", { name: "Corregir el CUIT del cliente" })).toBeInTheDocument()
    expect(onEmitFailed).not.toHaveBeenCalled()
  })
})
