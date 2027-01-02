/** rechazo-arca-libera-numero (8.4) — /admin/pagos muestra el motivo y no ofrece volver a emitir. */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { act, render, screen } from "@testing-library/react"

type Handler = (payload: { new?: Record<string, unknown> }) => void

const { getMock, handlers } = vi.hoisted(() => ({ getMock: vi.fn(), handlers: [] as Handler[] }))

vi.mock("@/lib/api/python-client", () => ({ pythonClient: { get: getMock, post: vi.fn() } }))
vi.mock("@/hooks/auth/use-admin-gate", () => ({ useAdminGate: () => "allowed" }))
vi.mock("@/hooks/data/use-points-of-sale", () => ({
  usePointsOfSale: () => ({ pointsOfSale: [], isLoading: false, isError: false }),
}))
vi.mock("@/hooks/data/use-emit-subscription-payment", () => ({
  useEmitSubscriptionPayment: () => ({ mutateAsync: vi.fn(), isPending: false }),
}))
vi.mock("@/components/fiscal/EmitirSuscripcionDialog", () => ({ EmitirSuscripcionDialog: () => null }))
vi.mock("@/lib/supabase/client", () => ({
  createClient: () => {
    const chan = {
      on: (_e: string, _f: unknown, handler: Handler) => { handlers.push(handler); return chan },
      subscribe: () => chan,
    }
    return { channel: () => chan, removeChannel: vi.fn() }
  },
}))

import AdminPagosPage from "@/app/(dashboard)/admin/pagos/page"

const RECEIPT = {
  id: "r-1", receipt_number: "R-1", payment_id: "p-1", plan: "pro", amount: 100,
  created_at: "2026-09-26T00:00:00Z", customer_email: "cliente@test.local", customer_name: "Cliente Inventado",
}
const REJECTIONS = [{ code: 10015, message: "DocNro no registrado" }]

function serve(doc: Record<string, unknown>) {
  getMock.mockReset().mockImplementation(async (path: string) =>
    path === "/payments/receipts"
      ? { items: [RECEIPT], total: 1 }
      : { id: "fd-1", cae: null, comprobante_type: "factura_c", punto_de_venta: 3, number: 7, ...doc },
  )
}

beforeEach(() => { handlers.length = 0 })

describe("/admin/pagos — comprobante rechazado", () => {
  it("muestra el motivo sin invitar a reemitir", async () => {
    serve({ status: "rejected", fiscal_rejections: REJECTIONS })
    render(<AdminPagosPage />)

    const alert = await screen.findByRole("alert")
    expect(alert).toHaveTextContent("el CUIT del cliente no está en sus registros. No se emitió nada.")
    expect(alert).not.toHaveTextContent("volvé a facturar")
    expect(screen.queryByRole("button", { name: /Enviar al ARCA/ })).toBeNull()
    expect(screen.queryByRole("button", { name: /Corregir/ })).toBeNull()
    expect(screen.queryByRole("link", { name: "Ir a Clientes" })).toBeNull()
  })

  it("el rechazo en vivo trae su motivo", async () => {
    serve({ status: "pending_cae", fiscal_rejections: null })
    render(<AdminPagosPage />)
    await screen.findByText("En trámite")

    act(() => { handlers[handlers.length - 1]({ new: { status: "rejected", arca_rechazos: REJECTIONS } }) })

    expect(screen.getByRole("alert")).toHaveTextContent("no está en sus registros")
  })

  it("un comprobante autorizado no muestra motivo", async () => {
    serve({ status: "authorized", fiscal_rejections: null })
    render(<AdminPagosPage />)

    await screen.findByText("Autorizado")
    expect(screen.queryByRole("alert")).toBeNull()
  })
})
