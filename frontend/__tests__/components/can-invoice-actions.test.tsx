/**
 * fiscal-config-rol-guard (6.4) — «Facturar» se ofrece sólo a quien tiene
 * CAN_INVOICE (dueño, administrador, vendedor, cajero; design D13). Sin roles
 * resueltos se ofrece como antes: la barrera es el servidor.
 */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { render, screen, fireEvent } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import React from "react"
import type { OrgRole, Sale } from "@/lib/types"
import type { PaginationMeta } from "@/lib/pagination-utils"

const { state } = vi.hoisted(() => ({
  state: {
    roles: [] as OrgRole[],
    rolesResolved: true,
    pointsOfSale: [] as { id: string; numero: number; isActive: boolean; isDefault: boolean; accountId: string }[],
  },
}))

vi.mock("@/lib/api/python-client", () => ({ pythonClient: { get: vi.fn(), post: vi.fn() } }))
vi.mock("@/hooks/useOrgRole", () => ({
  useOrgRole: () => ({ roles: state.roles, rolesResolved: state.rolesResolved }),
}))
vi.mock("@/hooks/data/use-fiscal-profile", () => ({
  useFiscalProfile: () => ({ profile: { ivaCondition: "monotributista", delegacionAutorizada: true } }),
}))
vi.mock("@/hooks/data/use-points-of-sale", () => ({
  usePointsOfSale: () => ({ pointsOfSale: state.pointsOfSale, isLoading: false, isError: false }),
}))
vi.mock("@/components/fiscal/FiscalDocumentBadge", () => ({
  FiscalDocumentBadge: () => <span>badge-del-comprobante</span>,
}))
vi.mock("@/components/payment-methods/PaymentMethodSelect", () => ({ PaymentMethodSelect: () => null }))
vi.mock("@/components/ventas/sale-receipt-button", () => ({ SaleReceiptButton: () => null }))

import { EmitInvoiceButton } from "@/components/fiscal/EmitInvoiceButton"
import { SaleCheckoutSuccess } from "@/components/ventas/SaleCheckoutSuccess"
import { SaleOperationsList } from "@/components/ventas/sale-operations-list"

const EMITTING: OrgRole[] = ["owner", "admin", "seller", "cashier"]
const NOT_EMITTING: OrgRole[] = ["stock", "purchases", "accountant", "viewer"]
const PV = { id: "pv-3", numero: 3, isActive: true, isDefault: false, accountId: "acc-1" }

const EMIT = { name: /Emitir comprobante AFIP/ }
const FACTURAR = { name: "Facturar esta venta en AFIP" }

function withQuery(ui: React.ReactElement) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(<QueryClientProvider client={client}>{ui}</QueryClientProvider>)
}

function renderButton(fiscalDocumentId: string | null = null) {
  return withQuery(
    <EmitInvoiceButton
      salesOrderId="so-1"
      salesOrderStatus="confirmed"
      fiscalDocumentId={fiscalDocumentId}
      ivaConditionEmisor="monotributista"
    />,
  )
}

const meta: PaginationMeta = { page: 0, pageSize: 25, totalCount: 1, pageCount: 1, from: 1, to: 1 }

const SALE: Sale = {
  id: "s1", date: "2026-09-23", productId: "", productName: "Servicio de prueba",
  clientId: "", clientName: "Consumidor final", quantity: 2, unitPrice: 100,
  total: 200, currency: "ARS", operationId: "op-1", isFiscallyLocked: false, fiscal: null,
}

function renderList(sale: Sale = SALE) {
  withQuery(
    <SaleOperationsList
      sales={[sale]} meta={meta} loading={false} error={null}
      dateFrom="" setDateFrom={vi.fn()} dateTo="" setDateTo={vi.fn()}
      paymentMethodId={null} setPaymentMethodId={vi.fn()} clearFilters={vi.fn()}
      onPageChange={vi.fn()} onPageSizeChange={vi.fn()}
      clients={[]} onDeleteOperation={vi.fn()} onEditOperation={vi.fn()} onRefetch={vi.fn()}
    />,
  )
  fireEvent.click(screen.getAllByText("Servicio de prueba")[0])
}

beforeEach(() => {
  state.roles = ["owner"]
  state.rolesResolved = true
  state.pointsOfSale = [PV]
})

describe("EmitInvoiceButton — sólo con CAN_INVOICE", () => {
  it.each(EMITTING)("%s ve «Facturar»", (role) => {
    state.roles = [role]
    renderButton()
    expect(screen.getByRole("button", EMIT)).toBeInTheDocument()
  })

  it.each(NOT_EMITTING)("%s no ve la acción ni un aviso nuevo", (role) => {
    state.roles = [role]
    const { container } = renderButton()
    expect(screen.queryByRole("button", EMIT)).toBeNull()
    expect(container).toBeEmptyDOMElement()
  })

  it("basta un rol emisor entre varios", () => {
    state.roles = ["stock", "cashier"]
    renderButton()
    expect(screen.getByRole("button", EMIT)).toBeInTheDocument()
  })

  it("sin roles resueltos se ofrece como antes", () => {
    state.roles = ["member"]
    state.rolesResolved = false
    renderButton()
    expect(screen.getByRole("button", EMIT)).toBeInTheDocument()
  })

  it("quien no emite sigue viendo el estado del comprobante que ya existe", () => {
    state.roles = ["stock"]
    renderButton("fd-1")
    expect(screen.getByText("badge-del-comprobante")).toBeInTheDocument()
  })

  it("sin punto de venta, a quien no emite no se le muestra el aviso", () => {
    state.pointsOfSale = []
    state.roles = ["stock"]
    renderButton()
    expect(screen.queryByText("Sin punto de venta")).toBeNull()
  })
})

describe("Panel «Venta registrada»", () => {
  it.each([["seller", true], ["stock", false]] as const)("%s: ¿ofrece facturar? %s", (role, offered) => {
    state.roles = [role]
    withQuery(<SaleCheckoutSuccess salesOrderId="so-1" total={200} onClose={vi.fn()} />)

    expect(screen.queryByRole("button", EMIT) !== null).toBe(offered)
    // El resto del panel no depende del rol.
    expect(screen.getByRole("link", { name: "Ver en Ventas" })).toBeInTheDocument()
  })
})

describe("Listado de /ventas", () => {
  it.each(EMITTING)("%s ve «Facturar»", (role) => {
    state.roles = [role]
    renderList()
    expect(screen.getByRole("button", FACTURAR)).toBeInTheDocument()
  })

  it.each(NOT_EMITTING)("%s no ve «Facturar»", (role) => {
    state.roles = [role]
    renderList()
    expect(screen.queryByRole("button", FACTURAR)).toBeNull()
  })

  it("sin roles resueltos se ofrece como antes", () => {
    state.roles = ["member"]
    state.rolesResolved = false
    renderList()
    expect(screen.getByRole("button", FACTURAR)).toBeInTheDocument()
  })

  it("una venta sin operación no le habla de facturar a quien no emite", () => {
    state.roles = ["stock"]
    renderList({ ...SALE, operationId: undefined })
    expect(screen.queryByText(/no facturable/)).toBeNull()
  })

  it("el estado fiscal de la venta se sigue informando a quien no emite", () => {
    state.roles = ["stock"]
    renderList({ ...SALE, isFiscallyLocked: true })
    expect(screen.getByText("Comprobante enviado a ARCA")).toBeInTheDocument()
  })
})
