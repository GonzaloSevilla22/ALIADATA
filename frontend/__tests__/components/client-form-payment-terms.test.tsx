/** El plazo de pago no se borra al editar un cliente desde una lectura que no lo trae. */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { render, screen, fireEvent, waitFor } from "@testing-library/react"
import { ClientForm } from "@/components/forms/client-form"
import { mapClientActivity } from "@/hooks/data/use-client-activity"
import type { Client } from "@/lib/types"

const { addClientMock, updateClientMock } = vi.hoisted(() => ({ addClientMock: vi.fn(), updateClientMock: vi.fn() }))
vi.mock("@/hooks/data/use-clients", () => ({
  useClients: () => ({ addClient: addClientMock, updateClient: updateClientMock }),
}))
vi.mock("@/lib/api/python-client", () => ({ pythonClient: { get: vi.fn() } }))
vi.mock("sonner", () => ({ toast: { error: vi.fn(), success: vi.fn() } }))

beforeEach(() => {
  addClientMock.mockReset().mockResolvedValue(undefined)
  updateClientMock.mockReset().mockResolvedValue(undefined)
})

const base: Client = { id: "c-1", name: "ACME", email: "", phone: "", lastPurchase: "-", totalSpent: 0 }
const terms = () => screen.getByLabelText(/plazo de pago/i)

async function save() {
  fireEvent.click(screen.getByRole("button", { name: /actualizar cliente/i }))
  await waitFor(() => expect(updateClientMock).toHaveBeenCalled())
  return updateClientMock.mock.calls[0][0]
}

describe("ClientForm — plazo de pago al editar", () => {
  it("una lectura que no trae el plazo no lo manda: nunca lo borra", async () => {
    render(<ClientForm onSuccess={() => {}} initialData={base} />)
    expect(await save()).not.toHaveProperty("paymentTermsDays")
  })

  it("muestra el plazo vigente y lo conserva", async () => {
    render(<ClientForm onSuccess={() => {}} initialData={{ ...base, paymentTermsDays: 15 }} />)
    expect(terms()).toHaveValue(15)
    expect((await save()).paymentTermsDays).toBe(15)
  })

  it("vaciar un plazo que había manda null", async () => {
    render(<ClientForm onSuccess={() => {}} initialData={{ ...base, paymentTermsDays: 15 }} />)
    fireEvent.change(terms(), { target: { value: "" } })
    expect((await save()).paymentTermsDays).toBeNull()
  })

  it("cargar un plazo sobre una lectura que no lo trae lo manda", async () => {
    render(<ClientForm onSuccess={() => {}} initialData={base} />)
    fireEvent.change(terms(), { target: { value: "30" } })
    expect((await save()).paymentTermsDays).toBe(30)
  })

  it("en el alta, vacío no viaja y lo cargado sí", async () => {
    render(<ClientForm onSuccess={() => {}} />)
    fireEvent.change(screen.getByLabelText(/nombre/i), { target: { value: "Nuevo" } })
    fireEvent.change(terms(), { target: { value: "7" } })
    fireEvent.click(screen.getByRole("button", { name: /cliente/i }))
    await waitFor(() => expect(addClientMock).toHaveBeenCalled())
    expect(addClientMock.mock.calls[0][0].paymentTermsDays).toBe(7)
  })
})

describe("mapClientActivity — plazo de pago", () => {
  const row = {
    id: "c-1", name: "ACME", email: null, phone: null, created_at: "2026-12-30T00:00:00Z",
    purchase_count: 0, purchase_count_90d: 0, total_spent: 0, last_purchase_date: null,
    days_since_last_purchase: null, activity_status: "sin_compras" as const,
  }

  it("lo trae cuando la API lo manda, y conserva el null explícito", () => {
    expect(mapClientActivity({ ...row, payment_terms_days: 15 }).paymentTermsDays).toBe(15)
    expect(mapClientActivity({ ...row, payment_terms_days: null }).paymentTermsDays).toBeNull()
  })

  it("una API que no lo manda lo deja sin definir", () => {
    expect(mapClientActivity(row).paymentTermsDays).toBeUndefined()
  })
})
