/**
 * presupuesto-a-remito (tarea 6.5) — `ConvertQuoteToDeliveryNoteDialog`.
 *
 * Invariantes: sucursal obligatoria y preseleccionada (la del presupuesto o la
 * principal), domicilio precargado con el del cliente, aviso de descuento de
 * stock, payload sin líneas ni precios, error de stock con el diálogo abierto,
 * doble clic → un solo pedido, clave nueva por apertura y "Ver remito".
 */
import React from "react"
import { describe, it, expect, vi, beforeEach } from "vitest"
import { render, screen, fireEvent, waitFor, act } from "@testing-library/react"
import "@testing-library/jest-dom"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"

import { PythonApiError } from "@/lib/api/python-api-error"
import type { DeliveryNoteApiRow } from "@/lib/delivery-note-types"
import type { QuoteApiRow } from "@/lib/quote-types"
import type { ClientAddress } from "@/lib/types"

const PRODUCT_ID = "0dd2e5bb-2b93-4470-b4b6-52f008046112"

const mocks = vi.hoisted(() => ({
  convert: vi.fn(),
  addresses: [] as ClientAddress[],
  branches: [] as Array<{ id: string; name: string; isActive?: boolean }>,
}))

vi.mock("@/hooks/data/use-quotes", () => ({
  useConvertQuoteToDeliveryNote: () => ({ mutateAsync: mocks.convert, isPending: false }),
}))
vi.mock("@/hooks/data/use-branches", () => ({ useBranches: () => ({ branches: mocks.branches }) }))
vi.mock("@/hooks/data/use-client-addresses", () => ({ useClientAddresses: () => ({ data: mocks.addresses }) }))
vi.mock("@/hooks/data/use-products", () => ({
  useProducts: () => ({ products: [{ id: "0dd2e5bb-2b93-4470-b4b6-52f008046112", name: "Remera" }] }),
}))
vi.mock("@/components/branches/BranchSelect", () => ({
  BranchSelect: (props: {
    value: string | null
    onChange: (v: string | null) => void
    required?: boolean
    alwaysVisible?: boolean
  }) => (
    <select
      aria-label="Sucursal de origen"
      data-required={String(!!props.required)}
      data-always-visible={String(!!props.alwaysVisible)}
      value={props.value ?? ""}
      onChange={(e) => props.onChange(e.target.value || null)}
    >
      <option value="">Elegí la sucursal</option>
      <option value="b-1">Central</option>
      <option value="b-2">Norte</option>
    </select>
  ),
}))

import { ConvertQuoteToDeliveryNoteDialog } from "@/components/quotes/ConvertQuoteToDeliveryNoteDialog"

function address(overrides: Partial<ClientAddress> = {}): ClientAddress {
  return {
    id: "a-1", accountId: "acc-1", clientId: "c-1", alias: "Casa", street: "San Martín 100", city: "Mendoza",
    province: null, postalCode: null, notes: null, isPrimary: true, ...overrides,
  } as ClientAddress
}

function quote(overrides: Partial<QuoteApiRow> = {}): QuoteApiRow {
  return {
    id: "q-1", number: 12, number_label: "P-00000012", status: "sent", revision: 3,
    client_id: "c-1", client_name: "Ana Pérez", client_phone: null, branch_id: null,
    valid_until: "2999-10-16", notes: null, total: "3000.00", sent_at: null,
    created_at: "2026-10-01T15:00:00Z", created_by: "u-1", updated_at: null, updated_by: null,
    is_expired: false, sales_order_id: null,
    items: [{
      id: "i-1", quote_id: "q-1", product_id: PRODUCT_ID, unit_id: "u-u", unit_symbol: "u",
      quantity: "2.0000", price: "1500", subtotal: "3000", name_snapshot: "Remera", sku_snapshot: null, line_no: 1,
    }],
    history: [],
    ...overrides,
  }
}

const RESULT = { id: "dn-9", number_label: "R-00000009", replayed: false } as unknown as DeliveryNoteApiRow

let queryClient: QueryClient

function renderDialog(q: QuoteApiRow = quote(), open = true) {
  const tree = (isOpen: boolean) => (
    <QueryClientProvider client={queryClient}>
      <ConvertQuoteToDeliveryNoteDialog quote={q} open={isOpen} onOpenChange={vi.fn()} />
    </QueryClientProvider>
  )
  const view = render(tree(open))
  return { ...view, setOpen: (value: boolean) => view.rerender(tree(value)) }
}

const confirmButton = () => screen.getByRole("button", { name: /^emitir remito$/i })
const branchSelect = () => screen.getByLabelText("Sucursal de origen") as HTMLSelectElement
const addressInput = () => screen.getByLabelText(/domicilio de entrega/i) as HTMLTextAreaElement
const lastKey = () => mocks.convert.mock.calls.at(-1)?.[0].idempotencyKey as string

beforeEach(() => {
  vi.clearAllMocks()
  window.sessionStorage.clear()
  mocks.addresses = [address()]
  mocks.branches = [{ id: "b-1", name: "Central", isActive: true }, { id: "b-2", name: "Norte", isActive: true }]
  mocks.convert.mockResolvedValue(RESULT)
  queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
})

describe("ConvertQuoteToDeliveryNoteDialog — formulario", () => {
  it("muestra el resumen de líneas y preselecciona la sucursal principal, obligatoria y visible en todo plan", () => {
    renderDialog()

    expect(screen.getByRole("list", { name: /líneas del presupuesto/i })).toHaveTextContent("Remera")
    expect(branchSelect().value).toBe("b-1")
    expect(branchSelect()).toHaveAttribute("data-required", "true")
    expect(branchSelect()).toHaveAttribute("data-always-visible", "true")
  })

  it("prefiere la sucursal del presupuesto", () => {
    renderDialog(quote({ branch_id: "b-2" }))

    expect(branchSelect().value).toBe("b-2")
  })

  it("precarga el domicilio principal del cliente y avisa que descuenta stock", () => {
    renderDialog()

    expect(addressInput().value).toBe("San Martín 100, Mendoza")
    expect(screen.getByText("Al emitir, se descuenta del stock de Central.")).toBeInTheDocument()
  })

  it("sin ninguna sucursal no se puede confirmar y lo explica", () => {
    mocks.branches = []
    renderDialog()

    expect(confirmButton()).toBeDisabled()
    expect(confirmButton()).toHaveAccessibleDescription(/elegí la sucursal/i)
  })

  it("manda revisión, sucursal, domicilio y notas: sin líneas ni precios", async () => {
    renderDialog()
    fireEvent.change(branchSelect(), { target: { value: "b-2" } })
    fireEvent.change(addressInput(), { target: { value: "  Belgrano 50  " } })
    fireEvent.change(screen.getByLabelText(/notas/i), { target: { value: "Dejar en portería" } })

    await act(async () => {
      fireEvent.click(confirmButton())
    })

    expect(mocks.convert).toHaveBeenCalledWith({
      quoteId: "q-1",
      idempotencyKey: expect.any(String),
      payload: { revision: 3, branch_id: "b-2", delivery_address: "Belgrano 50", notes: "Dejar en portería" },
    })
  })

  it("domicilio y notas vacíos viajan como null", async () => {
    mocks.addresses = []
    renderDialog()

    await act(async () => {
      fireEvent.click(confirmButton())
    })

    expect(mocks.convert.mock.calls[0][0].payload).toMatchObject({ delivery_address: null, notes: null })
  })
})

describe("ConvertQuoteToDeliveryNoteDialog — resultado", () => {
  it("al emitir muestra el número y 'Ver remito', con el foco en el título", async () => {
    renderDialog()

    await act(async () => {
      fireEvent.click(confirmButton())
    })

    const title = screen.getByRole("heading", { name: /remito r-00000009 emitido/i })
    expect(title).toHaveFocus()
    expect(screen.getByRole("link", { name: "Ver remito" })).toHaveAttribute("href", "/remitos/dn-9")
  })

  it("el error de stock deja el diálogo abierto, nombra el producto y permite cambiar de sucursal", async () => {
    mocks.convert.mockRejectedValue(
      new PythonApiError(`stock_insuficiente para producto ${PRODUCT_ID}: disponible 1, solicitado 2`, 409),
    )
    renderDialog()

    await act(async () => {
      fireEvent.click(confirmButton())
    })

    expect(screen.getByRole("alert")).toHaveTextContent("Remera")
    fireEvent.change(branchSelect(), { target: { value: "b-2" } })
    expect(branchSelect().value).toBe("b-2")
    expect(confirmButton()).toBeEnabled()
  })

  it("doble clic: un solo pedido", async () => {
    let resolve: (value: DeliveryNoteApiRow) => void = () => {}
    mocks.convert.mockReturnValue(new Promise<DeliveryNoteApiRow>((r) => (resolve = r)))
    renderDialog()

    const button = confirmButton()
    fireEvent.click(button)
    fireEvent.click(button)
    await act(async () => resolve(RESULT))

    expect(mocks.convert).toHaveBeenCalledTimes(1)
  })

  it("cada apertura usa una clave nueva; reintentar dentro de la misma la conserva", async () => {
    mocks.convert.mockRejectedValue(new Error("boom"))
    const view = renderDialog()
    await act(async () => {
      fireEvent.click(confirmButton())
    })
    const first = lastKey()
    await act(async () => {
      fireEvent.click(confirmButton())
    })
    expect(lastKey()).toBe(first)

    view.setOpen(false)
    view.setOpen(true)
    await waitFor(() => expect(confirmButton()).toBeEnabled())
    await act(async () => {
      fireEvent.click(confirmButton())
    })
    expect(lastKey()).not.toBe(first)
  })
})
