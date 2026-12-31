/** factura-a-b-responsable-inscripto (10.7) — acciones de las alertas de ARCA (10238 / 10234). */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import React from "react"

const { getMock, putMock } = vi.hoisted(() => ({ getMock: vi.fn(), putMock: vi.fn() }))
vi.mock("@/lib/api/python-client", () => ({ pythonClient: { get: getMock, post: vi.fn(), put: putMock } }))
// La 10234 usa el enlace que depende del rol (fiscal-config-rol-guard): acá, el dueño.
vi.mock("@/hooks/useOrgRole", () => ({ useOrgRole: () => ({ roles: ["owner"], rolesResolved: true }) }))
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }))

import { ArcaObservations } from "@/components/fiscal/ArcaObservations"

const CLIENT_ROW = {
  id: "c-1", account_id: "acc-1", name: "Distribuidora Inventada", email: null, phone: null,
  tax_id: "30-71234567-1", iva_condition: "responsable_inscripto", legal_name: "Distribuidora Inventada SA",
  fiscal_address: "Calle Falsa 123", created_at: "2026-09-26T00:00:00Z",
}

beforeEach(() => {
  getMock.mockReset().mockImplementation(async (path: string) => {
    if (path === "/clients/c-1") return CLIENT_ROW
    if (path === "/clients") return [CLIENT_ROW]
    throw new Error(`GET inesperado: ${path}`)
  })
  putMock.mockReset().mockResolvedValue(CLIENT_ROW)
})

function show(codes: number[], clientId?: string | null, onRowClick?: () => void) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <div onClick={onRowClick}>
        <ArcaObservations
          comprobanteType="factura_a"
          observations={codes.map((code) => ({ code, message: "m" }))}
          clientId={clientId}
        />
      </div>
    </QueryClientProvider>,
  )
}

const FIX = "Corregir el CUIT del cliente"

describe("ArcaObservations — 10238", () => {
  it("con el cliente conocido abre su formulario ahí mismo", async () => {
    const user = userEvent.setup()
    show([10238], "c-1")

    expect(screen.getByRole("alert")).toHaveTextContent("el CUIT del cliente no existe")
    expect(screen.queryByRole("link")).toBeNull()
    await user.click(screen.getByRole("button", { name: FIX }))

    const dialog = await screen.findByRole("dialog")
    expect(dialog).toHaveTextContent("Corregí el CUIT y guardá. La factura ya emitida no cambia: hay que anularla igual.")
    await waitFor(() => expect(within(dialog).getByLabelText("Nombre")).toHaveValue("Distribuidora Inventada"))
  })

  it("al guardar se cierra el diálogo y la alerta sigue: la factura no cambió", async () => {
    const user = userEvent.setup()
    show([10238], "c-1")
    await user.click(screen.getByRole("button", { name: FIX }))

    await user.click(await screen.findByRole("button", { name: "Actualizar cliente" }))

    await waitFor(() => expect(putMock).toHaveBeenCalledWith("/clients/c-1", expect.anything()))
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
    expect(screen.getByRole("alert")).toBeInTheDocument()
  })

  it.each([undefined, null, ""])("sin cliente (%s) enlaza a Clientes", (clientId) => {
    show([10238], clientId)

    expect(screen.getByRole("link", { name: "Ir a Clientes" })).toHaveAttribute("href", "/clientes")
    expect(screen.queryByRole("button", { name: FIX })).toBeNull()
  })

  it("los clics de la alerta y del diálogo no activan la fila contenedora", async () => {
    const onRowClick = vi.fn()
    const user = userEvent.setup()
    show([10238], "c-1", onRowClick)

    await user.click(screen.getByRole("button", { name: FIX }))
    await user.click(await screen.findByRole("button", { name: "Cerrar" }))

    expect(onRowClick).not.toHaveBeenCalled()
  })
})

describe("ArcaObservations — 10234", () => {
  it("mantiene su enlace a la configuración fiscal, sin tocar al cliente", () => {
    show([10234], "c-1")

    expect(screen.getByRole("link", { name: /configuración fiscal/i })).toHaveAttribute("href", "/configuracion/fiscal")
    expect(screen.queryByRole("button", { name: FIX })).toBeNull()
    expect(getMock).not.toHaveBeenCalled()
  })
})
