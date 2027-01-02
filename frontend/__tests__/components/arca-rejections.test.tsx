/**
 * rechazo-arca-libera-numero (8.1 a 8.4) — la pantalla dice por qué ARCA rechazó
 * la factura, ofrece corregir el CUIT y volver a facturar, y el motivo llega por
 * Realtime sin recargar.
 */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { act, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import React from "react"
import type { SaleFiscalState } from "@/lib/types"

type Handler = (payload: { new?: Record<string, unknown> }) => void

const { getMock, putMock, postMock, orders, orgRole, handlers } = vi.hoisted(() => ({
  getMock: vi.fn(),
  putMock: vi.fn(),
  postMock: vi.fn(),
  orders: { rows: [] as Record<string, unknown>[] },
  orgRole: { roles: ["owner"] as string[] },
  handlers: new Map<string, Handler>(),
}))

vi.mock("@/lib/api/python-client", () => ({ pythonClient: { get: getMock, post: postMock, put: putMock } }))
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn(), info: vi.fn() } }))
vi.mock("@/hooks/useOrgRole", () => ({ useOrgRole: () => ({ roles: orgRole.roles, rolesResolved: true }) }))
vi.mock("@/lib/supabase/client", () => ({
  createClient: () => ({
    channel: (topic: string) => {
      const chan = {
        on: (_e: string, filter: { filter: string }, handler: Handler) => {
          handlers.set(filter.filter.replace("id=eq.", ""), handler)
          return chan
        },
        subscribe: () => chan,
        topic,
      }
      return chan
    },
    removeChannel: vi.fn(),
  }),
}))
vi.mock("@/hooks/data/use-fiscal-profile", () => ({
  useFiscalProfile: () => ({ profile: { ivaCondition: "monotributista", delegacionAutorizada: true } }),
}))
vi.mock("@/hooks/data/use-points-of-sale", () => ({
  usePointsOfSale: () => ({
    pointsOfSale: [{ id: "pv-3", numero: 3, isActive: true, isDefault: false, accountId: "acc-1" }],
    isLoading: false,
    isError: false,
  }),
}))
vi.mock("@/hooks/data/use-sales-orders", async (importOriginal) => {
  const actual = await importOriginal<typeof import("@/hooks/data/use-sales-orders")>()
  return { ...actual, useSalesOrders: () => ({ data: orders.rows, isLoading: false, error: null }) }
})

import { FiscalInvoiceSummary } from "@/components/fiscal/FiscalInvoiceSummary"
import { EmitInvoiceButton } from "@/components/fiscal/EmitInvoiceButton"
import SalesOrdersPage from "@/app/(dashboard)/ventas/ordenes/page"

const CLIENT_ROW = {
  id: "c-1", account_id: "acc-1", name: "Distribuidora Inventada", email: null, phone: null,
  tax_id: "30-71234567-1", iva_condition: "responsable_inscripto", legal_name: "Distribuidora Inventada SA",
  fiscal_address: "Calle Falsa 123", created_at: "2026-09-26T00:00:00Z",
}
const NOT_REGISTERED = /el CUIT del cliente no está en sus registros/
const GENERIC = /No se pudo autorizar esta factura después de varios intentos/
const FIX = "Corregir el CUIT del cliente"
const REISSUE = { name: "Volver a facturar esta venta en AFIP" }
const REJECTIONS = [{ code: 10015, message: "DocNro no registrado" }]

const fiscal = (overrides: Partial<SaleFiscalState> = {}): SaleFiscalState => ({
  documentId: "fd-1", status: "rejected", label: "0003-00000007", submittedToArca: false, frozen: false,
  voidable: false, comprobanteType: "factura_c", rejections: REJECTIONS, ...overrides,
})

const withQuery = (ui: React.ReactElement) =>
  render(
    <QueryClientProvider
      client={new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })}
    >
      {ui}
    </QueryClientProvider>,
  )

const arcaUpdate = (documentId: string, row: Record<string, unknown>) =>
  act(() => { handlers.get(documentId)?.({ new: row }) })

beforeEach(() => {
  orgRole.roles = ["owner"]
  handlers.clear()
  sessionStorage.clear()
  postMock.mockReset()
  putMock.mockReset().mockResolvedValue(CLIENT_ROW)
  getMock.mockReset().mockImplementation(async (path: string) => {
    if (path === "/clients/c-1") return CLIENT_ROW
    if (path === "/clients") return [CLIENT_ROW]
    throw new Error(`GET inesperado: ${path}`)
  })
})

describe("FiscalInvoiceSummary — rechazo", () => {
  it("dice el motivo, que no se emitió nada y no muestra CAE", () => {
    withQuery(<FiscalInvoiceSummary fiscal={fiscal()} clientId="c-1" />)

    expect(screen.getByText("Rechazado por ARCA")).toBeInTheDocument()
    expect(screen.getByRole("alert")).toHaveTextContent(NOT_REGISTERED)
    expect(screen.getByRole("alert")).toHaveTextContent("No se emitió nada.")
    expect(screen.queryByText("CAE")).toBeNull()
  })

  it("corrige el CUIT ahí mismo, con la descripción de un rechazo, y por teclado", async () => {
    const user = userEvent.setup()
    withQuery(<FiscalInvoiceSummary fiscal={fiscal()} clientId="c-1" />)

    screen.getByRole("button", { name: FIX }).focus()
    await user.keyboard("{Enter}")

    const dialog = await screen.findByRole("dialog")
    expect(dialog).toHaveTextContent("Corregí el CUIT y guardá. No se emitió nada: después volvé a facturar.")
    expect(dialog).not.toHaveTextContent("hay que anularla")
    await waitFor(() => expect(within(dialog).getByLabelText("Nombre")).toHaveValue("Distribuidora Inventada"))
    await user.click(within(dialog).getByRole("button", { name: "Actualizar cliente" }))
    await waitFor(() => expect(putMock).toHaveBeenCalledWith("/clients/c-1", expect.anything()))
  })

  it("al cerrar el diálogo el foco vuelve a quien lo abrió", async () => {
    const user = userEvent.setup()
    withQuery(<FiscalInvoiceSummary fiscal={fiscal()} clientId="c-1" />)
    await user.click(screen.getByRole("button", { name: FIX }))
    await screen.findByRole("dialog")

    await user.keyboard("{Escape}")

    await waitFor(() => expect(screen.getByRole("button", { name: FIX })).toHaveFocus())
  })

  it("sin cliente a mano lleva a Clientes", () => {
    withQuery(<FiscalInvoiceSummary fiscal={fiscal()} />)

    expect(screen.getByRole("link", { name: "Ir a Clientes" })).toHaveAttribute("href", "/clientes")
  })

  it("sin códigos guardados muestra el texto genérico", () => {
    withQuery(<FiscalInvoiceSummary fiscal={fiscal({ rejections: undefined })} />)

    expect(screen.getByRole("alert")).toHaveTextContent(GENERIC)
  })

  it.each(["pending_cae", "authorized", "voided"] as const)("en %s no hay motivo", (status) => {
    withQuery(<FiscalInvoiceSummary fiscal={fiscal({ status })} clientId="c-1" />)

    expect(screen.queryByRole("alert")).toBeNull()
  })

  it("el rechazo que llega por Realtime muestra estado y motivo sin recargar", () => {
    const onStatusChange = vi.fn()
    withQuery(
      <FiscalInvoiceSummary
        fiscal={fiscal({ status: "pending_cae", rejections: undefined })}
        clientId="c-1"
        onStatusChange={onStatusChange}
      />,
    )
    expect(screen.queryByRole("alert")).toBeNull()

    arcaUpdate("fd-1", { status: "rejected", arca_rechazos: REJECTIONS })

    expect(screen.getByText("Rechazado por ARCA")).toBeInTheDocument()
    expect(screen.getByRole("alert")).toHaveTextContent(NOT_REGISTERED)
    expect(onStatusChange).toHaveBeenCalledWith("rejected")
  })

  it("un rechazo en vivo sin códigos cae en el texto genérico", () => {
    withQuery(<FiscalInvoiceSummary fiscal={fiscal({ status: "pending_cae", rejections: undefined })} />)

    arcaUpdate("fd-1", { status: "rejected", arca_rechazos: null })

    expect(screen.getByRole("alert")).toHaveTextContent(GENERIC)
  })
})

describe("EmitInvoiceButton — rechazo en la misma sesión", () => {
  const emitted = (id: string) => ({
    fiscal_document_id: id, comprobante_type: "factura_c", status: "pending_cae",
    punto_de_venta: 3, number: 1, sales_order_id: "so-1",
  })

  it("muestra el motivo y vuelve a ofrecer la emisión, que arranca limpia", async () => {
    const user = userEvent.setup()
    postMock.mockResolvedValueOnce(emitted("fd-1")).mockResolvedValueOnce(emitted("fd-2"))
    withQuery(
      <EmitInvoiceButton
        salesOrderId="so-1" salesOrderStatus="confirmed" fiscalDocumentId={null}
        ivaConditionEmisor="monotributista" clientId="c-1"
      />,
    )
    await user.click(screen.getByRole("button", { name: /Emitir comprobante AFIP/ }))
    await screen.findByText("En trámite (esperando CAE)")

    arcaUpdate("fd-1", { status: "rejected", arca_rechazos: REJECTIONS })

    expect(screen.getByText("Rechazado por ARCA")).toBeInTheDocument()
    expect(screen.getByRole("alert")).toHaveTextContent(NOT_REGISTERED)
    expect(screen.getByRole("button", { name: FIX })).toBeInTheDocument()
    await user.click(screen.getByRole("button", REISSUE))

    await screen.findByText("En trámite (esperando CAE)")
    expect(screen.queryByRole("alert")).toBeNull()
    expect(screen.queryByRole("button", REISSUE)).toBeNull()
    expect(postMock).toHaveBeenCalledTimes(2)
  })

  it("quien no factura ve el motivo y ningún botón para volver a hacerlo", () => {
    orgRole.roles = ["stock"]
    withQuery(
      <EmitInvoiceButton
        salesOrderId="so-1" salesOrderStatus="confirmed" fiscalDocumentId="fd-1"
        ivaConditionEmisor="monotributista"
      />,
    )

    arcaUpdate("fd-1", { status: "rejected", arca_rechazos: null })

    expect(screen.getByRole("alert")).toHaveTextContent(GENERIC)
    expect(screen.queryByRole("button", REISSUE)).toBeNull()
  })
})

describe("/ventas/ordenes — volver a facturar", () => {
  const order = (status: string, extra: Record<string, unknown> = {}) => ({
    id: "so-1", status: "confirmed", total: "1500", client_id: "c-1", created_at: "2026-09-26T12:00:00Z",
    fiscal_document_id: "fd-1", fiscal_document_status: status, fiscal_punto_de_venta: 3, fiscal_number: 7,
    fiscal_comprobante_type: "factura_c", ...extra,
  })

  it("una orden rechazada muestra el motivo y «Volver a facturar», que emite la misma orden", async () => {
    const user = userEvent.setup()
    orders.rows = [order("rejected", { fiscal_rejections: REJECTIONS })]
    postMock.mockResolvedValueOnce({
      fiscal_document_id: "fd-2", comprobante_type: "factura_c", status: "pending_cae",
      punto_de_venta: 3, number: 8, sales_order_id: "so-1",
    })
    withQuery(<SalesOrdersPage />)

    expect(screen.getByRole("alert")).toHaveTextContent(NOT_REGISTERED)
    const button = screen.getByRole("button", REISSUE)
    expect(button).toHaveTextContent("Volver a facturar")
    await user.click(button)

    await waitFor(() =>
      expect(postMock).toHaveBeenCalledWith("/sales-orders/so-1/emit-invoice", { point_of_sale_id: "pv-3" }),
    )
  })

  it("una orden anulada también lo ofrece, sin motivo", () => {
    orders.rows = [order("voided")]
    withQuery(<SalesOrdersPage />)

    expect(screen.getByRole("button", REISSUE)).toBeInTheDocument()
    expect(screen.queryByRole("alert")).toBeNull()
  })

  it.each(["pending_cae", "authorized"])("en %s no lo ofrece", (status) => {
    orders.rows = [order(status)]
    withQuery(<SalesOrdersPage />)

    expect(screen.queryByRole("button", REISSUE)).toBeNull()
  })

  it.each(["stock", "viewer"])("%s no lo ve", (role) => {
    orgRole.roles = [role]
    orders.rows = [order("rejected")]
    withQuery(<SalesOrdersPage />)

    expect(screen.queryByRole("button", REISSUE)).toBeNull()
    expect(screen.getByRole("alert")).toBeInTheDocument()
  })
})
