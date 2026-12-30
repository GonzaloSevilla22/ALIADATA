/**
 * factura-a-b-responsable-inscripto (8.6, 8.8) — Configuración fiscal → «IVA y
 * Factura A»: sólo para Responsables Inscriptos.
 */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { render, screen, waitFor } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import React from "react"
import type { FiscalProfile } from "@/hooks/data/use-fiscal-profile"

const { state, upsertMock } = vi.hoisted(() => ({
  state: { profile: null as FiscalProfile | null },
  upsertMock: vi.fn(),
}))

vi.mock("@/hooks/data/use-points-of-sale", () => ({
  usePointsOfSale: () => ({ pointsOfSale: [], isLoading: false, isError: false }),
  useCreatePointOfSale: () => ({ mutateAsync: vi.fn(), isPending: false }),
  useDeactivatePointOfSale: () => ({ mutateAsync: vi.fn(), isPending: false }),
  useSetDefaultPointOfSale: () => ({ mutateAsync: vi.fn(), isPending: false }),
  useClearDefaultPointOfSale: () => ({ mutateAsync: vi.fn(), isPending: false }),
}))
vi.mock("@/hooks/data/use-fiscal-profile", () => ({
  useFiscalProfile: () => ({ profile: state.profile, isLoading: false }),
  useUpsertFiscalProfile: () => ({ mutateAsync: upsertMock, isPending: false }),
  isValidCuit: () => true,
}))

import { FiscalSettings, IvaFacturaASection } from "@/components/settings/FiscalSettings"

const perfil = (overrides: Partial<FiscalProfile> = {}): FiscalProfile => ({
  id: "fp-1", accountId: "acc-1", cuit: "20-12345678-6", ivaCondition: "responsable_inscripto",
  iibbCondition: null, certificadoAfipPath: null, ambiente: "homologacion",
  createdAt: "2026-09-26T00:00:00Z", delegacionAutorizada: true, platformRepresentanteCuit: null,
  razonSocial: null, nombreFantasia: null, domicilioComercial: null, iibbNumero: null,
  inicioActividades: null, ivaRateDefault: "21.00", facturaAModalidad: null,
  facturaAConfirmadaAt: null, facturaAHabilitacionPendiente: false, ...overrides,
})

beforeEach(() => {
  upsertMock.mockReset().mockResolvedValue(perfil())
})

const save = () => screen.getByRole("button", { name: "Guardar IVA y Factura A" })

describe("IVA y Factura A", () => {
  it("la página la muestra sólo a un Responsable Inscripto", () => {
    state.profile = perfil()
    const { unmount } = render(<FiscalSettings />)
    expect(screen.getByText("IVA y Factura A")).toBeInTheDocument()
    unmount()

    state.profile = perfil({ ivaCondition: "monotributista" })
    render(<FiscalSettings />)
    expect(screen.queryByText("IVA y Factura A")).toBeNull()
  })

  it("sin modalidad declarada avisa que la A está frenada y no preselecciona ninguna", () => {
    state.profile = perfil()
    render(<IvaFacturaASection />)

    expect(screen.getByRole("alert")).toHaveTextContent(/todavía no podés emitir Factura A/i)
    expect(screen.getByRole("combobox", { name: "Factura A habilitada por ARCA" })).toHaveTextContent("Elegí una opción")
    expect(screen.getByRole("combobox", { name: "Alícuota por defecto" })).toHaveTextContent("21%")
    expect(screen.getByText(/sólo se emite la Factura A sin leyenda/i)).toBeInTheDocument()
  })

  it("declarar «Sin leyenda» y guardar manda modalidad y alícuota", async () => {
    state.profile = perfil()
    const user = userEvent.setup()
    render(<IvaFacturaASection />)
    await user.click(screen.getByRole("combobox", { name: "Factura A habilitada por ARCA" }))
    await user.click(screen.getByRole("option", { name: "Sin leyenda" }))
    await user.click(save())

    await waitFor(() => expect(upsertMock).toHaveBeenCalledWith({
      cuit: "20-12345678-6", iva_condition: "responsable_inscripto", ambiente: "homologacion",
      iva_rate_default: "21", factura_a_modalidad: "sin_leyenda",
    }))
    expect(await screen.findByText("Guardado.")).toBeInTheDocument()
  })

  it("sin elegir modalidad sólo manda la alícuota", async () => {
    state.profile = perfil()
    const user = userEvent.setup()
    render(<IvaFacturaASection />)
    await user.click(screen.getByRole("combobox", { name: "Alícuota por defecto" }))
    await user.click(screen.getByRole("option", { name: "10,5%" }))
    await user.click(save())

    await waitFor(() => expect(upsertMock).toHaveBeenCalled())
    expect(upsertMock.mock.calls[0][0]).not.toHaveProperty("factura_a_modalidad")
    expect(upsertMock.mock.calls[0][0].iva_rate_default).toBe("10.5")
  })

  it("con otra modalidad avisa que la app todavía no la emite", () => {
    state.profile = perfil({ facturaAModalidad: "sujeta_a_retencion" })
    render(<IvaFacturaASection />)

    expect(screen.getByRole("alert")).toHaveTextContent(/todavía no la emite/i)
  })

  it("bloqueada por la 10234: lo explica y permite confirmar la misma modalidad", async () => {
    state.profile = perfil({ facturaAModalidad: "sin_leyenda", facturaAHabilitacionPendiente: true })
    const user = userEvent.setup()
    render(<IvaFacturaASection />)

    expect(screen.getByRole("alert")).toHaveTextContent(/habilitación.*pendiente/i)
    expect(screen.getByRole("alert")).toHaveTextContent(/primero el trámite en ARCA/i)
    await user.click(save())

    await waitFor(() => expect(upsertMock).toHaveBeenCalled())
    expect(upsertMock.mock.calls[0][0].factura_a_modalidad).toBe("sin_leyenda")
  })

  it("un error al guardar se muestra", async () => {
    state.profile = perfil({ facturaAModalidad: "sin_leyenda" })
    upsertMock.mockRejectedValueOnce(new Error("No tenés permisos para realizar esta acción."))
    const user = userEvent.setup()
    render(<IvaFacturaASection />)
    await user.click(save())

    expect(await screen.findByText("No tenés permisos para realizar esta acción.")).toBeInTheDocument()
  })
})
