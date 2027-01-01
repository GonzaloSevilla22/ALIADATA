/**
 * fiscal-config-rol-guard (11.2) — «Datos fiscales» y «Autorización para
 * facturar» envían sólo lo que editan: el guardado es parcial (un campo ausente
 * conserva el valor guardado).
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

vi.mock("@/hooks/useOrgRole", () => ({
  useOrgRole: () => ({ roles: ["owner"], rolesResolved: true }),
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

import { FiscalSettings } from "@/components/settings/FiscalSettings"

const PROFILE: FiscalProfile = {
  id: "fp-1", accountId: "acc-1", cuit: "20-12345678-6", ivaCondition: "monotributista",
  iibbCondition: "CM", certificadoAfipPath: null, ambiente: "produccion",
  createdAt: "2026-09-26T00:00:00Z", delegacionAutorizada: false, platformRepresentanteCuit: null,
  razonSocial: "Comercio de Prueba", nombreFantasia: null, domicilioComercial: null, iibbNumero: null,
  inicioActividades: null, ivaRateDefault: "21.00", facturaAModalidad: null,
  facturaAConfirmadaAt: null, facturaAHabilitacionPendiente: false,
}

beforeEach(() => {
  state.profile = PROFILE
  upsertMock.mockReset().mockResolvedValue(PROFILE)
})

describe("FiscalSettings — guardado parcial", () => {
  it("datos fiscales envía lo que muestra su formulario y nada más", async () => {
    const user = userEvent.setup()
    render(<FiscalSettings />)
    await user.click(screen.getByRole("button", { name: "Actualizar perfil" }))

    await waitFor(() => expect(upsertMock).toHaveBeenCalledTimes(1))
    expect(upsertMock.mock.calls[0][0]).toStrictEqual({
      cuit: "20-12345678-6",
      iva_condition: "monotributista",
      iibb_condition: "CM",
      ambiente: "produccion",
    })
  })

  it("la casilla de delegación envía sólo la atestación", async () => {
    const user = userEvent.setup()
    render(<FiscalSettings />)
    await user.click(screen.getByRole("checkbox"))

    await waitFor(() => expect(upsertMock).toHaveBeenCalledTimes(1))
    expect(upsertMock.mock.calls[0][0]).toStrictEqual({ delegacion_autorizada: true })
  })
})
