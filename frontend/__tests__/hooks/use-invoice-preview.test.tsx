/**
 * factura-a-b-responsable-inscripto (8.1) — la vista previa sólo se pide con un
 * emisor Responsable Inscripto y el diálogo abierto, y se invalida al guardar
 * el cliente, el producto o el perfil fiscal.
 */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { renderHook, act, waitFor } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import React from "react"

const { getMock, postMock, putMock } = vi.hoisted(() => ({ getMock: vi.fn(), postMock: vi.fn(), putMock: vi.fn() }))
vi.mock("@/lib/api/python-client", () => ({ pythonClient: { get: getMock, post: postMock, put: putMock } }))

import { useInvoicePreview } from "@/hooks/data/use-invoice-preview"
import { useClients } from "@/hooks/data/use-clients"
import { useProducts } from "@/hooks/data/use-products"
import { useUpsertFiscalProfile } from "@/hooks/data/use-fiscal-profile"
import { queryKeys } from "@/lib/query-keys"
import type { IvaCondition } from "@/hooks/data/use-fiscal-profile"

function setup() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  const wrapper = ({ children }: { children: React.ReactNode }) => (
    <QueryClientProvider client={client}>{children}</QueryClientProvider>
  )
  return { client, wrapper }
}

beforeEach(() => {
  getMock.mockReset().mockResolvedValue([])
  postMock.mockReset()
  putMock.mockReset().mockResolvedValue({})
})

describe("useInvoicePreview — cuándo se pide", () => {
  it("con emisor RI y el diálogo abierto pide la vista previa de la orden", async () => {
    getMock.mockResolvedValue({ comprobante_type: "factura_a" })
    const { wrapper } = setup()
    const { result } = renderHook(
      () => useInvoicePreview("so-1", { ivaCondition: "responsable_inscripto", open: true }),
      { wrapper },
    )

    await waitFor(() => expect(result.current.data).toBeDefined())
    expect(getMock).toHaveBeenCalledWith("/sales-orders/so-1/invoice-preview")
  })

  it.each<[IvaCondition | null, boolean]>([
    ["monotributista", true],
    ["exento", true],
    [null, true],
    ["responsable_inscripto", false],
  ])("emisor %s con el diálogo abierto=%s no pide nada", async (ivaCondition, open) => {
    const { wrapper } = setup()
    renderHook(() => useInvoicePreview("so-1", { ivaCondition, open }), { wrapper })
    await act(async () => {})

    expect(getMock).not.toHaveBeenCalled()
  })
})

describe("la vista previa se invalida al guardar sus datos", () => {
  function spyOn(client: QueryClient) {
    return vi.spyOn(client, "invalidateQueries")
  }
  const invalidated = { queryKey: queryKeys.invoicePreview.all() }

  it("al editar un cliente", async () => {
    putMock.mockResolvedValue({})
    const { client, wrapper } = setup()
    const spy = spyOn(client)
    const { result } = renderHook(() => useClients(), { wrapper })

    await act(() => result.current.updateClient({ id: "c-1", name: "ACME" }))

    expect(spy).toHaveBeenCalledWith(invalidated)
  })

  it("al editar un producto", async () => {
    const { client, wrapper } = setup()
    const spy = spyOn(client)
    const { result } = renderHook(() => useProducts(), { wrapper })

    await act(async () => {
      await result.current.updateProduct({
        id: "p-1", name: "X", category: "", price: 1, margin: null, minStock: 0, isVariant: false,
      })
    })

    expect(spy).toHaveBeenCalledWith(invalidated)
  })

  it("al guardar el perfil fiscal", async () => {
    postMock.mockResolvedValue({})
    const { client, wrapper } = setup()
    const spy = spyOn(client)
    const { result } = renderHook(() => useUpsertFiscalProfile(), { wrapper })

    await act(async () => {
      await result.current.mutateAsync({ cuit: "20-12345678-6", iva_condition: "responsable_inscripto" })
    })

    expect(spy).toHaveBeenCalledWith(invalidated)
  })
})

describe("los campos nuevos viajan sólo cuando corresponde", () => {
  it("cliente: fiscal_address viaja si el formulario lo informa (null borra) y no si lo omite", async () => {
    const { wrapper } = setup()
    const { result } = renderHook(() => useClients(), { wrapper })

    await act(() => result.current.updateClient({ id: "c-1", name: "ACME", fiscalAddress: null }))
    await act(() => result.current.updateClient({ id: "c-1", name: "ACME" }))

    expect(putMock.mock.calls[0][1]).toHaveProperty("fiscal_address", null)
    expect(putMock.mock.calls[1][1]).not.toHaveProperty("fiscal_address")
  })

  it("producto: iva_rate es tri-estado en la edición", async () => {
    const { wrapper } = setup()
    const { result } = renderHook(() => useProducts(), { wrapper })
    const base = {
      id: "p-1", name: "X", category: "", price: 1, margin: null, minStock: 0, isVariant: false,
    }

    await act(async () => { await result.current.updateProduct({ ...base, ivaRate: "10.5" }) })
    await act(async () => { await result.current.updateProduct({ ...base, ivaRate: null }) })
    await act(async () => { await result.current.updateProduct(base) })

    expect(putMock.mock.calls[0][1]).toHaveProperty("iva_rate", "10.5")
    expect(putMock.mock.calls[1][1]).toHaveProperty("iva_rate", null)
    expect(putMock.mock.calls[2][1]).not.toHaveProperty("iva_rate")
  })
})
