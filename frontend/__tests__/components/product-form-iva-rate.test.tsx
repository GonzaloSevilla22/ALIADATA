/**
 * factura-a-b-responsable-inscripto (8.5) — «Alícuota de IVA» del producto:
 * sólo para Responsables Inscriptos, en el producto simple, el padre y la variante.
 */
import React from "react"
import { describe, it, expect, vi, beforeEach } from "vitest"
import { render, screen, fireEvent, waitFor } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import type { Product } from "@/lib/types"

const { addProductMock, updateProductMock, state } = vi.hoisted(() => ({
  addProductMock: vi.fn(),
  updateProductMock: vi.fn(),
  state: { ivaCondition: "responsable_inscripto" as string | null, products: [] as unknown[] },
}))

vi.mock("@/hooks/data/use-fiscal-profile", () => ({
  useFiscalProfile: () => ({ profile: state.ivaCondition ? { ivaCondition: state.ivaCondition } : null }),
}))
vi.mock("@/hooks/useOrgRole", () => ({
  useOrgRole: () => ({ role: "owner", roles: ["owner"], rolesResolved: true, isWriter: true, isLoading: false }),
}))
vi.mock("@/hooks/data/use-products", () => ({
  useProducts: () => ({ products: state.products, addProduct: addProductMock, updateProduct: updateProductMock }),
}))
vi.mock("@/hooks/use-units-of-measure", () => ({ useUnitsOfMeasure: () => ({ units: [] }) }))
vi.mock("@/hooks/use-barcode-scanner", () => ({ useBarcodeScanner: () => undefined }))
vi.mock("@/hooks/data/use-scale-settings", () => ({
  useScaleSettings: () => ({ settings: { enabled: false, layouts: [] } }),
}))
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }))
vi.mock("@/components/product-categories/ProductCategorySelect", () => ({
  ProductCategorySelect: () => <span>categoría</span>,
}))

const { ProductForm } = await import("@/components/forms/product-form")

const simple: Product = {
  id: "p1", name: "Libro", category: "X", categoryId: "cat", cost: 1, price: 2, margin: 50, stock: 0,
  minStock: 0, isVariant: false, stockControlType: "tracked",
}
const parent: Product = { ...simple, id: "pa", name: "Remera", stockControlType: "variant_only" }
const variant: Product = { ...simple, id: "v1", name: "Remera S", parentId: "pa", isVariant: true }

const select = () => screen.queryByRole("combobox", { name: "Alícuota de IVA" })
const save = () => fireEvent.click(screen.getByRole("button", { name: /actualizar producto/i }))

beforeEach(() => {
  addProductMock.mockReset().mockResolvedValue({ id: "new" })
  updateProductMock.mockReset().mockResolvedValue(undefined)
  state.ivaCondition = "responsable_inscripto"
  state.products = [parent]
})

describe("Alícuota de IVA del producto", () => {
  it.each([
    ["simple", simple, "Usar la de la cuenta"],
    ["padre", parent, "Usar la de la cuenta"],
    ["variante", variant, "Hereda la del producto padre"],
  ])("aparece en el producto %s", (_name, product, emptyLabel) => {
    render(<ProductForm onSuccess={() => {}} initialData={product} />)

    expect(select()).toHaveTextContent(emptyLabel)
  })

  it.each([["monotributista"], ["exento"], [null]])("con %s no aparece", (condition) => {
    state.ivaCondition = condition
    render(<ProductForm onSuccess={() => {}} initialData={simple} />)

    expect(select()).toBeNull()
    expect(screen.queryByText(/alícuota/i)).toBeNull()
  })

  it("elegir 10,5 % la manda al guardar", async () => {
    const user = userEvent.setup()
    render(<ProductForm onSuccess={() => {}} initialData={simple} />)
    await user.click(select()!)
    await user.click(screen.getByRole("option", { name: "10,5%" }))
    save()

    await waitFor(() => expect(updateProductMock).toHaveBeenCalled())
    expect(updateProductMock.mock.calls[0][0].ivaRate).toBe("10.5")
  })

  it("editar otra cosa no la toca", async () => {
    render(<ProductForm onSuccess={() => {}} initialData={{ ...simple, ivaRate: "10.50" }} />)
    expect(select()).toHaveTextContent("10,5%")
    save()

    await waitFor(() => expect(updateProductMock).toHaveBeenCalled())
    expect(updateProductMock.mock.calls[0][0]).not.toHaveProperty("ivaRate")
  })

  it("volver a «Usar la de la cuenta» la borra", async () => {
    const user = userEvent.setup()
    render(<ProductForm onSuccess={() => {}} initialData={{ ...simple, ivaRate: "27.00" }} />)
    await user.click(select()!)
    await user.click(screen.getByRole("option", { name: "Usar la de la cuenta" }))
    save()

    await waitFor(() => expect(updateProductMock).toHaveBeenCalled())
    expect(updateProductMock.mock.calls[0][0].ivaRate).toBeNull()
  })

  it("ofrece 10,5, 21 y 27, y conserva una cargada por API", async () => {
    const user = userEvent.setup()
    render(<ProductForm onSuccess={() => {}} initialData={{ ...simple, ivaRate: "2.50" }} />)
    await user.click(select()!)

    expect(screen.getAllByRole("option").map((o) => o.textContent)).toEqual(
      ["Usar la de la cuenta", "2,5%", "10,5%", "21%", "27%"])
  })
})
