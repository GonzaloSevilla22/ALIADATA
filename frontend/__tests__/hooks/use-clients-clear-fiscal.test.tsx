/** receptor-cuit-padron-arca (5.4) — el PUT sólo nombra los datos fiscales informados. */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { act, renderHook } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import React from "react"

const { getMock, putMock } = vi.hoisted(() => ({ getMock: vi.fn(), putMock: vi.fn() }))
vi.mock("@/lib/api/python-client", () => ({ pythonClient: { get: getMock, put: putMock } }))

import { useClients } from "@/hooks/data/use-clients"

const wrapper = ({ children }: { children: React.ReactNode }) => (
  <QueryClientProvider client={new QueryClient()}>{children}</QueryClientProvider>
)

beforeEach(() => {
  getMock.mockReset().mockResolvedValue([])
  putMock.mockReset().mockResolvedValue({})
})

describe("useClients.updateClient — tri-estado fiscal", () => {
  it("null borra y undefined no viaja", async () => {
    const { result } = renderHook(() => useClients(), { wrapper })

    await act(() => result.current.updateClient({ id: "c-1", name: "ACME", taxId: null }))
    const body = putMock.mock.calls[0][1]

    expect(body.tax_id).toBeNull()
    expect(body).not.toHaveProperty("iva_condition")
    expect(body).not.toHaveProperty("legal_name")
  })
})
