/** factura-a-b-responsable-inscripto (8.8) — observaciones de ARCA en el detalle del comprobante. */
import { describe, it, expect, vi } from "vitest"
import { render, screen } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import React from "react"
import type { SaleFiscalState } from "@/lib/types"

vi.mock("@/components/fiscal/FiscalDocumentBadge", () => ({ FiscalDocumentBadge: () => <span>badge</span> }))
vi.mock("sonner", () => ({ toast: { success: vi.fn(), error: vi.fn() } }))

// fiscal-config-rol-guard: los avisos que mandan a configurar miran el rol de la cuenta.
vi.mock("@/hooks/useOrgRole", () => ({
  useOrgRole: () => ({ roles: ["owner"], rolesResolved: true }),
}))

import { FiscalInvoiceSummary } from "@/components/fiscal/FiscalInvoiceSummary"

const fiscal = (comprobanteType: string, codes: number[]): SaleFiscalState => ({
  documentId: "fd-1", status: "authorized", label: "0003-00000007", submittedToArca: true, frozen: false,
  voidable: false, cae: "71234567890123", caeDueDate: "2026-10-05", comprobanteType,
  observations: codes.map((code) => ({ code, message: "m" })),
})

const show = (state: SaleFiscalState) =>
  render(
    <QueryClientProvider client={new QueryClient()}>
      <FiscalInvoiceSummary fiscal={state} />
    </QueryClientProvider>,
  )

describe("FiscalInvoiceSummary — observaciones", () => {
  it("la 10234 es una alerta con enlace a la configuración fiscal", () => {
    show(fiscal("factura_a", [10234]))

    expect(screen.getByRole("alert")).toHaveTextContent("hay que anularla con una nota de crédito desde ARCA")
    expect(screen.getByRole("link", { name: /configuración fiscal/i })).toHaveAttribute("href", "/configuracion/fiscal")
  })

  it("10063 y 10188 quedan como avisos persistentes, sin alerta", () => {
    show(fiscal("factura_a", [10063, 10188]))

    expect(screen.queryByRole("alert")).toBeNull()
    expect(screen.getByRole("list", { name: "Observaciones de ARCA" }).children).toHaveLength(2)
  })

  it("en una Factura C no aparece nada", () => {
    show(fiscal("factura_c", [10234, 10217]))

    expect(screen.queryByRole("alert")).toBeNull()
    expect(screen.queryByRole("list", { name: "Observaciones de ARCA" })).toBeNull()
  })
})
