/** factura-a-b-responsable-inscripto (8.5) — «Domicilio fiscal» del cliente. */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { render, screen, fireEvent, waitFor } from "@testing-library/react"
import { ClientForm } from "@/components/forms/client-form"
import type { Client } from "@/lib/types"

const { addClientMock, updateClientMock } = vi.hoisted(() => ({ addClientMock: vi.fn(), updateClientMock: vi.fn() }))
vi.mock("@/hooks/data/use-clients", () => ({
  useClients: () => ({ addClient: addClientMock, updateClient: updateClientMock }),
}))
vi.mock("sonner", () => ({ toast: { error: vi.fn(), success: vi.fn() } }))

beforeEach(() => {
  addClientMock.mockReset().mockResolvedValue(undefined)
  updateClientMock.mockReset().mockResolvedValue(undefined)
})

const client: Client = {
  id: "c-1", name: "ACME", email: "", phone: "", lastPurchase: "-", totalSpent: 0,
  fiscalAddress: "Calle Falsa 123",
}

describe("ClientForm — Domicilio fiscal", () => {
  it("se ve en el alta, admite hasta 200 caracteres y viaja al crear", async () => {
    render(<ClientForm onSuccess={() => {}} />)
    const field = screen.getByLabelText("Domicilio fiscal")
    expect(field).toHaveAttribute("maxLength", "200")

    fireEvent.change(screen.getByLabelText("Nombre"), { target: { value: "Juan" } })
    fireEvent.change(field, { target: { value: "  Av. Siempreviva 742  " } })
    fireEvent.click(screen.getByRole("button", { name: /crear cliente/i }))

    await waitFor(() => expect(addClientMock).toHaveBeenCalled())
    expect(addClientMock.mock.calls[0][0].fiscalAddress).toBe("Av. Siempreviva 742")
  })

  it("muestra el guardado y no lo reenvía si no se toca", async () => {
    render(<ClientForm onSuccess={() => {}} initialData={client} />)
    expect(screen.getByLabelText("Domicilio fiscal")).toHaveValue("Calle Falsa 123")

    fireEvent.click(screen.getByRole("button", { name: /actualizar cliente/i }))

    await waitFor(() => expect(updateClientMock).toHaveBeenCalled())
    expect(updateClientMock.mock.calls[0][0]).not.toHaveProperty("fiscalAddress")
  })

  it("vaciarlo lo borra (null)", async () => {
    render(<ClientForm onSuccess={() => {}} initialData={client} />)
    fireEvent.change(screen.getByLabelText("Domicilio fiscal"), { target: { value: "" } })
    fireEvent.click(screen.getByRole("button", { name: /actualizar cliente/i }))

    await waitFor(() => expect(updateClientMock).toHaveBeenCalled())
    expect(updateClientMock.mock.calls[0][0].fiscalAddress).toBeNull()
  })
})
