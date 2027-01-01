/**
 * factura-a-b-responsable-inscripto (8.6, 8.8) — Configuración fiscal → «IVA y
 * Factura A»: sólo para Responsables Inscriptos.
 */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { render, screen, waitFor, within } from "@testing-library/react"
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

// fiscal-config-rol-guard: los avisos que mandan a configurar miran el rol de la cuenta.
vi.mock("@/hooks/useOrgRole", () => ({
  useOrgRole: () => ({ roles: ["owner"], rolesResolved: true }),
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

const RECONFIRM = "Ya resolví el trámite: volver a emitir Factura A"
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

  it("declarar «Sin leyenda» y guardar manda sólo la modalidad", async () => {
    state.profile = perfil()
    const user = userEvent.setup()
    render(<IvaFacturaASection />)
    await user.click(screen.getByRole("combobox", { name: "Factura A habilitada por ARCA" }))
    await user.click(screen.getByRole("option", { name: "Sin leyenda" }))
    await user.click(save())

    await waitFor(() => expect(upsertMock).toHaveBeenCalledTimes(1))
    expect(upsertMock.mock.calls[0][0]).toStrictEqual({ factura_a_modalidad: "sin_leyenda" })
    expect(await screen.findByText("Guardado.")).toBeInTheDocument()
  })

  it("cambiar alícuota y modalidad manda las dos y nada más", async () => {
    state.profile = perfil()
    const user = userEvent.setup()
    render(<IvaFacturaASection />)
    await user.click(screen.getByRole("combobox", { name: "Alícuota por defecto" }))
    await user.click(screen.getByRole("option", { name: "10,5%" }))
    await user.click(screen.getByRole("combobox", { name: "Factura A habilitada por ARCA" }))
    await user.click(screen.getByRole("option", { name: "Sin leyenda" }))
    await user.click(save())

    await waitFor(() => expect(upsertMock).toHaveBeenCalledTimes(1))
    expect(upsertMock.mock.calls[0][0]).toStrictEqual({
      iva_rate_default: "10.5", factura_a_modalidad: "sin_leyenda",
    })
  })

  it("sin elegir modalidad sólo manda la alícuota", async () => {
    state.profile = perfil()
    const user = userEvent.setup()
    render(<IvaFacturaASection />)
    await user.click(screen.getByRole("combobox", { name: "Alícuota por defecto" }))
    await user.click(screen.getByRole("option", { name: "10,5%" }))
    await user.click(save())

    await waitFor(() => expect(upsertMock).toHaveBeenCalled())
    expect(upsertMock.mock.calls[0][0]).toStrictEqual({ iva_rate_default: "10.5" })
  })

  it("con otra modalidad avisa que la app todavía no la emite", () => {
    state.profile = perfil({ facturaAModalidad: "sujeta_a_retencion" })
    render(<IvaFacturaASection />)

    expect(screen.getByRole("alert")).toHaveTextContent("una Factura A que la app todavía no emite.")
  })

  it("guardar sin tocar nada no reenvía ni la alícuota ni la modalidad", async () => {
    state.profile = perfil({ facturaAModalidad: "sin_leyenda" })
    const user = userEvent.setup()
    render(<IvaFacturaASection />)
    expect(screen.queryByRole("button", { name: RECONFIRM })).toBeNull()
    await user.click(save())

    await waitFor(() => expect(upsertMock).toHaveBeenCalled())
    expect(upsertMock.mock.calls[0][0]).toStrictEqual({})
  })

  it("bloqueada por la 10234: lo explica y ofrece una confirmación propia", async () => {
    state.profile = perfil({ facturaAModalidad: "sin_leyenda", facturaAHabilitacionPendiente: true })
    const user = userEvent.setup()
    render(<IvaFacturaASection />)

    const alert = screen.getByRole("alert")
    expect(alert).toHaveTextContent(/habilitación.*pendiente/i)
    expect(alert).toHaveTextContent(/primero el trámite en ARCA/i)
    expect(alert).toHaveTextContent("Ya resolví el trámite: volver a emitir Factura A")
    await user.click(within(alert).getByRole("button", { name: RECONFIRM }))

    await waitFor(() => expect(upsertMock).toHaveBeenCalledTimes(1))
    expect(upsertMock.mock.calls[0][0]).toStrictEqual({ factura_a_modalidad: "sin_leyenda" })
  })

  it("bloqueada: cambiar sólo la alícuota no confirma la modalidad", async () => {
    state.profile = perfil({ facturaAModalidad: "sin_leyenda", facturaAHabilitacionPendiente: true })
    const user = userEvent.setup()
    render(<IvaFacturaASection />)
    await user.click(screen.getByRole("combobox", { name: "Alícuota por defecto" }))
    await user.click(screen.getByRole("option", { name: "10,5%" }))
    await user.click(save())

    await waitFor(() => expect(upsertMock).toHaveBeenCalled())
    expect(upsertMock.mock.calls[0][0].iva_rate_default).toBe("10.5")
    expect(upsertMock.mock.calls[0][0]).not.toHaveProperty("factura_a_modalidad")
  })

  it("la confirmación muestra el envío y el error", async () => {
    state.profile = perfil({ facturaAModalidad: "sin_leyenda", facturaAHabilitacionPendiente: true })
    let reject: (reason: Error) => void = () => {}
    upsertMock.mockReturnValueOnce(new Promise((_resolve, r) => { reject = r }))
    const user = userEvent.setup()
    render(<IvaFacturaASection />)
    await user.click(screen.getByRole("button", { name: RECONFIRM }))

    expect(screen.getByRole("button", { name: "Enviando..." })).toBeDisabled()
    expect(save()).toBeDisabled()
    reject(new Error("No tenés permisos para realizar esta acción."))
    expect(await screen.findByText("No tenés permisos para realizar esta acción.")).toBeInTheDocument()
    expect(screen.getByRole("button", { name: RECONFIRM })).toBeEnabled()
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
