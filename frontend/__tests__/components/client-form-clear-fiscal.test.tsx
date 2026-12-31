/** receptor-cuit-padron-arca (5.4) — vaciar un dato fiscal del cliente tiene efecto. */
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
  taxId: "30-71234567-1", ivaCondition: "exento", legalName: "ACME SRL",
}

async function save() {
  fireEvent.click(screen.getByRole("button", { name: /actualizar cliente/i }))
  await waitFor(() => expect(updateClientMock).toHaveBeenCalled())
  return updateClientMock.mock.calls[0][0]
}

describe("ClientForm — datos fiscales al editar", () => {
  it.each([
    ["CUIT / DNI", "taxId"],
    ["Razón social", "legalName"],
  ])("vaciar %s manda null", async (label, key) => {
    render(<ClientForm onSuccess={() => {}} initialData={client} />)
    fireEvent.change(screen.getByLabelText(label), { target: { value: "  " } })
    expect((await save())[key]).toBeNull()
  })

  it("un campo que la lectura no trae no viaja: nunca lo borra", async () => {
    const partial: Client = { id: "c-1", name: "ACME", email: "", phone: "", lastPurchase: "-", totalSpent: 0 }
    render(<ClientForm onSuccess={() => {}} initialData={partial} />)
    const payload = await save()
    expect(payload).not.toHaveProperty("taxId")
    expect(payload).not.toHaveProperty("ivaCondition")
    expect(payload).not.toHaveProperty("legalName")
  })

  it("lo que no se toca conserva su valor", async () => {
    render(<ClientForm onSuccess={() => {}} initialData={client} />)
    expect(await save()).toMatchObject({ taxId: "30-71234567-1", ivaCondition: "exento", legalName: "ACME SRL" })
  })

  it("lo que se cambia viaja", async () => {
    render(<ClientForm onSuccess={() => {}} initialData={client} />)
    fireEvent.change(screen.getByLabelText("CUIT / DNI"), { target: { value: "20-33333333-4" } })
    expect((await save()).taxId).toBe("20-33333333-4")
  })

  it("en el alta, lo cargado viaja y lo vacío no", async () => {
    render(<ClientForm onSuccess={() => {}} />)
    fireEvent.change(screen.getByLabelText("Nombre"), { target: { value: "Juan" } })
    fireEvent.change(screen.getByLabelText("CUIT / DNI"), { target: { value: "20-33333333-4" } })
    fireEvent.click(screen.getByRole("button", { name: /crear cliente/i }))
    await waitFor(() => expect(addClientMock).toHaveBeenCalled())
    expect(addClientMock.mock.calls[0][0].taxId).toBe("20-33333333-4")
    expect(addClientMock.mock.calls[0][0]).not.toHaveProperty("legalName")
  })
})
