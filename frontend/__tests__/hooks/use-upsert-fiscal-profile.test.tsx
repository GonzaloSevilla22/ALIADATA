/**
 * fiscal-config-rol-guard (11.3) — el guardado del perfil fiscal es parcial: el
 * CUIT se valida sólo si viene en el pedido.
 */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { act, renderHook } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import React from "react"

const { postMock } = vi.hoisted(() => ({ postMock: vi.fn() }))

vi.mock("@/lib/api/python-client", () => ({
  pythonClient: { get: vi.fn(), post: postMock },
}))

import { useUpsertFiscalProfile } from "@/hooks/data/use-fiscal-profile"

function setup() {
  const client = new QueryClient({ defaultOptions: { mutations: { retry: false } } })
  const wrapper = ({ children }: { children: React.ReactNode }) => (
    <QueryClientProvider client={client}>{children}</QueryClientProvider>
  )
  return renderHook(() => useUpsertFiscalProfile(), { wrapper })
}

/**
 * El `onError` del hook relanza, y TanStack Query publica eso como un rechazo
 * suelto (además de rechazar `mutateAsync`). Se recoge acá para que no lo tome
 * Vitest como error de la corrida.
 */
async function withStrayRejections(run: () => Promise<void>): Promise<void> {
  const previous = process.listeners("unhandledRejection")
  process.removeAllListeners("unhandledRejection")
  process.on("unhandledRejection", () => {})
  try {
    await run()
    await new Promise((resolve) => setTimeout(resolve, 0))
  } finally {
    process.removeAllListeners("unhandledRejection")
    for (const listener of previous) process.on("unhandledRejection", listener)
  }
}

beforeEach(() => {
  postMock.mockReset().mockResolvedValue({})
})

describe("useUpsertFiscalProfile", () => {
  it("sin CUIT envía el pedido tal cual, sin agregar campos", async () => {
    const { result } = setup()
    await act(async () => {
      await result.current.mutateAsync({ domicilio_comercial: "Calle Falsa 123" })
    })

    expect(postMock).toHaveBeenCalledWith("/fiscal/profile", { domicilio_comercial: "Calle Falsa 123" })
  })

  it.each(["20-12345678-0", ""])("rechaza el CUIT «%s» si viene, sin llamar al backend", async (cuit) => {
    const { result } = setup()
    await withStrayRejections(async () => {
      await act(async () => {
        await expect(result.current.mutateAsync({ cuit })).rejects.toThrow(/CUIT inválido/)
      })
    })

    expect(postMock).not.toHaveBeenCalled()
  })
})
