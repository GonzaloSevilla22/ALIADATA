/**
 * El listado de ventas trae el código de cada línea (`product_sku`) y el mapeo lo conserva,
 * para que el comprobante de venta pueda mostrar la columna «Código».
 */
import { describe, it, expect, vi } from "vitest"

// El hook importa el cliente de FastAPI, que exige su URL al cargar; acá sólo se prueba el mapeo.
vi.mock("@/lib/api/python-client", () => ({ pythonClient: {} }))

import { mapSale } from "@/hooks/data/use-sales"

const ROW = {
  id: "s1",
  date: "2026-12-30",
  product_id: "p1",
  product_name: "MARCO PF/ABRIR",
  client_id: null,
  quantity: 1,
  amount: "100",
  total: "100",
  currency: "ARS",
}

describe("mapSale — código del producto", () => {
  it("conserva el código de la línea", () => {
    expect(mapSale({ ...ROW, product_sku: "2216-03" }).productSku).toBe("2216-03")
  })

  it("sin código queda en null", () => {
    expect(mapSale(ROW).productSku).toBeNull()
    expect(mapSale({ ...ROW, product_sku: null }).productSku).toBeNull()
  })
})
