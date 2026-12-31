/**
 * venta-editable-vs-promocion-legacy — mensajes de "Emitir comprobante" (paso 2,
 * POST /sales-orders/{id}/emit-invoice) para los rechazos nuevos del servidor.
 */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { renderHook, act } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import React from "react"

vi.mock("@/lib/api/python-client", () => ({ pythonClient: { get: vi.fn(), post: vi.fn() } }))

import { pythonClient } from "@/lib/api/python-client"
import { translateEmitInvoiceError, useEmitInvoice } from "@/hooks/data/use-sales-orders"
import { PythonApiError } from "@/lib/api/python-api-error"

describe("translateEmitInvoiceError", () => {
  it("sales_order_out_of_sync: la venta cambió — tocar «Facturar» de nuevo la actualiza", () => {
    expect(translateEmitInvoiceError(
      "Conflicto: sales_order_out_of_sync: la orden x no coincide con su venta (orden 1000.00, venta 111.00, líneas 1)",
    )).toBe("La venta cambió después de prepararla para facturar. Tocá «Facturar» de nuevo para actualizarla.")
  })

  it("sales_order_not_found: la venta ya no está disponible", () => {
    expect(translateEmitInvoiceError("No encontrado: sales_order_not_found: orden de venta no encontrada o no pertenece a la cuenta"))
      .toBe("Esta venta ya no está disponible para facturar (se borró o se editó). Actualizá la lista.")
  })

  it("order_not_confirmed con estado canceled: la venta se borró", () => {
    expect(translateEmitInvoiceError(
      "Payload inválido: order_not_confirmed: la orden debe estar en estado confirmed para facturar (estado actual: canceled)",
    )).toBe("Esta venta se borró: no hay nada que facturar. Actualizá la lista.")
  })

  it("order_not_confirmed SIN canceled conserva el texto de siempre", () => {
    expect(translateEmitInvoiceError(
      "Payload inválido: order_not_confirmed: la orden debe estar en estado confirmed para facturar (estado actual: draft)",
    )).toBe("La venta debe estar confirmada para emitir un comprobante.")
  })

  it("already_invoiced no cambia", () => {
    expect(translateEmitInvoiceError("Conflicto: already_invoiced: la orden ya tiene un comprobante fiscal asociado"))
      .toBe("Esta venta ya tiene un comprobante emitido.")
  })

  // El 500 de un sqlstate sin mapear del endpoint de emisión trae el texto del
  // motor ("Error de base de datos: …", services/sales_orders.py): igual que en
  // la preparación, ese texto NUNCA llega al toast.
  it("el texto crudo de Postgres NUNCA llega al usuario al emitir (500 sin mapear)", () => {
    const msg = translateEmitInvoiceError(
      "Error de base de datos: deadlock detected DETAIL: Process 123 waits for ShareLock on transaction 456",
    )
    expect(msg).toBe("No pudimos emitir el comprobante. Probá de nuevo en unos minutos.")
    expect(msg).not.toMatch(/deadlock|ShareLock|base de datos/)
  })

  it("el 500 genérico del backend (problem+json internal_error) también cae en el texto genérico", () => {
    expect(translateEmitInvoiceError("Error interno de base de datos."))
      .toBe("No pudimos emitir el comprobante. Probá de nuevo en unos minutos.")
  })

  it("un texto propio que no es del motor se respeta (p.ej. el aviso de sesión vencida)", () => {
    expect(translateEmitInvoiceError("Tu sesión venció. Te llevamos al inicio de sesión."))
      .toBe("Tu sesión venció. Te llevamos al inicio de sesión.")
  })

  // Base anterior a la Factura A y B (ventana de despliegue).
  it("ri_not_supported se sigue reconociendo", () => {
    expect(translateEmitInvoiceError(
      "Sin permiso: ri_not_supported: la facturación A/B para Responsables Inscriptos aún no está disponible.",
    )).toBe("La facturación A/B para Responsables Inscriptos aún no está disponible.")
  })

  // Un rechazo de la base sin traducción propia (p. ej. durante una ventana de
  // despliegue): se muestra su explicación, nunca el código interno.
  it.each([
    "Sin permiso: codigo_sin_traduccion: la base explica el motivo.",
    "Conflicto: codigo_sin_traduccion: la base explica el motivo.",
    "codigo_sin_traduccion: la base explica el motivo.",
  ])("sin traducción propia: %s", (raw) => {
    expect(translateEmitInvoiceError(raw)).toBe("La base explica el motivo.")
  })
})

describe("useEmitInvoice — refresco del listado de ventas", () => {
  beforeEach(() => vi.clearAllMocks())

  it("al emitir invalida también ['sales'] para que la fila pase a 'En trámite' con el número", async () => {
    vi.mocked(pythonClient.post).mockResolvedValueOnce({
      fiscal_document_id: "fd-1", comprobante_type: "factura_c", status: "pending_cae",
      punto_de_venta: 1, number: 7, sales_order_id: "so-1",
    })
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
    const spy = vi.spyOn(queryClient, "invalidateQueries")
    const wrapper = ({ children }: { children: React.ReactNode }) =>
      React.createElement(QueryClientProvider, { client: queryClient }, children)

    const { result } = renderHook(() => useEmitInvoice("so-1"), { wrapper })
    await act(async () => { await result.current.mutateAsync({ point_of_sale_id: "pv-1" }) })

    const keys = spy.mock.calls.map((c) => (c[0] as { queryKey?: readonly unknown[] })?.queryKey?.[0])
    expect(keys).toContain("sales")
    expect(keys).toContain("salesOrders")
  })
})

describe("translateEmitInvoiceError — códigos de Factura A y B", () => {
  it.each([
    ["invoice_plan_changed", "La venta cambió desde que la revisaste. Mirá la vista previa y confirmá de nuevo."],
    ["invoice_data_incomplete", "Faltan datos para emitir la factura."],
    ["invoice_a_mode_missing", "Indicá en la configuración fiscal qué Factura A te habilitó ARCA."],
    ["invoice_a_mode_unsupported", "La app todavía emite sólo la Factura A sin leyenda."],
    ["invoice_a_habilitation_pending", "ARCA indicó que tu habilitación para emitir Factura A está pendiente. Resolvé el trámite y volvé a confirmar la modalidad en la configuración fiscal."],
    ["invalid_comprobante_for_issuer", "Ese tipo de comprobante no corresponde a tu condición frente al IVA."],
    ["receptor_invalid_for_type", "El cliente no corresponde a ese tipo de factura. Revisá sus datos."],
    ["iva_breakdown_invalid", "No pudimos calcular el IVA de esta venta. Revisá sus líneas y probá de nuevo."],
  ])("%s", (code, expected) => {
    expect(translateEmitInvoiceError(`Conflicto: ${code}: detalle técnico`)).toBe(expected)
    expect(translateEmitInvoiceError("detalle sin token", code)).toBe(expected)
  })

  it("el error de la mutación conserva el code", async () => {
    vi.mocked(pythonClient.post).mockRejectedValueOnce(
      new PythonApiError("Conflicto: x", 409, { code: "invoice_plan_changed" }),
    )
    const client = new QueryClient({ defaultOptions: { mutations: { retry: false } } })
    const { result } = renderHook(() => useEmitInvoice("so-1"), {
      wrapper: ({ children }: { children: React.ReactNode }) =>
        React.createElement(QueryClientProvider, { client }, children),
    })

    await act(async () => {
      await expect(result.current.mutateAsync({})).rejects.toMatchObject({
        code: "invoice_plan_changed",
        message: "La venta cambió desde que la revisaste. Mirá la vista previa y confirmá de nuevo.",
      })
    })
  })
})
