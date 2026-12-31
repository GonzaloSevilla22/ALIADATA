/**
 * fiscal-config-rol-guard (3.1) — Configuración → AFIP en sólo lectura para quien
 * no es dueño ni administrador (CAN_CONFIGURE, design D13).
 */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { render, screen } from "@testing-library/react"
import React from "react"
import type { FiscalProfile } from "@/hooks/data/use-fiscal-profile"
import type { PointOfSale } from "@/hooks/data/use-points-of-sale"
import type { OrgRole } from "@/lib/types"

const { state } = vi.hoisted(() => ({
  state: {
    roles: [] as OrgRole[],
    rolesResolved: true,
    profile: null as FiscalProfile | null,
    pointsOfSale: [] as PointOfSale[],
  },
}))

vi.mock("@/hooks/useOrgRole", () => ({
  useOrgRole: () => ({ roles: state.roles, rolesResolved: state.rolesResolved }),
}))
vi.mock("@/hooks/data/use-points-of-sale", () => ({
  usePointsOfSale: () => ({ pointsOfSale: state.pointsOfSale, isLoading: false, isError: false }),
  useCreatePointOfSale: () => ({ mutateAsync: vi.fn(), isPending: false }),
  useDeactivatePointOfSale: () => ({ mutateAsync: vi.fn(), isPending: false }),
  useSetDefaultPointOfSale: () => ({ mutateAsync: vi.fn(), isPending: false }),
  useClearDefaultPointOfSale: () => ({ mutateAsync: vi.fn(), isPending: false }),
}))
vi.mock("@/hooks/data/use-fiscal-profile", () => ({
  useFiscalProfile: () => ({ profile: state.profile, isLoading: false }),
  useUpsertFiscalProfile: () => ({ mutateAsync: vi.fn(), isPending: false }),
  isValidCuit: () => true,
}))

import { FiscalSettings } from "@/components/settings/FiscalSettings"

const PROFILE: FiscalProfile = {
  id: "fp-1", accountId: "acc-1", cuit: "20-12345678-6", ivaCondition: "responsable_inscripto",
  iibbCondition: null, certificadoAfipPath: null, ambiente: "homologacion",
  createdAt: "2026-09-26T00:00:00Z", delegacionAutorizada: true, platformRepresentanteCuit: null,
  razonSocial: "Comercio de Prueba", nombreFantasia: null, domicilioComercial: null, iibbNumero: null,
  inicioActividades: null, ivaRateDefault: "21.00", facturaAModalidad: "sin_leyenda",
  facturaAConfirmadaAt: null, facturaAHabilitacionPendiente: true,
}

const base = { fiscalProfileId: "fp-1", accountId: "acc-1", branchId: null, createdAt: "2026-09-26T00:00:00Z" }

const NOTICE = "Sólo el dueño o un administrador pueden cambiar la configuración fiscal."
const ACTIONS = [
  /Actualizar perfil/,
  "Guardar IVA y Factura A",
  "Guardar datos para imprimir",
  "Registrar",
  "Desactivar PV 0003",
  "Usar PV 0003 como predeterminado",
  "Quitar PV 9999 como predeterminado",
  /Ya resolví el trámite/,
]

beforeEach(() => {
  state.roles = ["owner"]
  state.rolesResolved = true
  state.profile = PROFILE
  state.pointsOfSale = [
    { ...base, id: "pv-3", numero: 3, isActive: true, isDefault: false },
    { ...base, id: "pv-9999", numero: 9999, isActive: true, isDefault: true },
  ]
})

describe("FiscalSettings — quien no configura (sólo lectura)", () => {
  it.each<OrgRole>(["seller", "cashier", "stock", "purchases", "accountant", "viewer"])(
    "%s: ve el aviso y los datos, sin ninguna acción",
    (role) => {
      state.roles = [role]
      render(<FiscalSettings />)

      expect(screen.getByText(NOTICE)).toBeInTheDocument()
      expect(screen.getByRole("textbox", { name: "CUIT del emisor" })).toHaveValue("20-12345678-6")
      expect(screen.getByText("PV 0003")).toBeInTheDocument()
      for (const name of ACTIONS) {
        expect(screen.queryByRole("button", { name })).toBeNull()
      }
      expect(screen.queryByRole("spinbutton")).toBeNull()
    },
  )

  it("todos los campos quedan deshabilitados, incluida la casilla de delegación", () => {
    state.roles = ["seller"]
    render(<FiscalSettings />)

    const controls = [
      ...screen.getAllByRole("textbox"),
      ...screen.getAllByRole("combobox"),
      screen.getByRole("checkbox"),
      screen.getByLabelText("Inicio de actividades"),
    ]
    // CUIT, IIBB, 4 datos para imprimir, 4 selectores, la casilla y la fecha.
    expect(controls.length).toBeGreaterThanOrEqual(11)
    for (const control of controls) expect(control).toBeDisabled()
  })

  it("sin perfil fiscal no le pide que guarde: sólo el aviso", () => {
    state.roles = ["cashier"]
    state.profile = null
    state.pointsOfSale = []
    render(<FiscalSettings />)

    expect(screen.getByText(NOTICE)).toBeInTheDocument()
    expect(screen.queryByText(/Guardá (primero|el perfil)/)).toBeNull()
    expect(screen.queryByRole("button", { name: /Guardar perfil/ })).toBeNull()
  })
})

describe("FiscalSettings — dueño, administrador y roles sin resolver", () => {
  it.each<[string, OrgRole[], boolean]>([
    ["dueño", ["owner"], true],
    ["administrador", ["admin"], true],
    ["vendedor que además es administrador", ["seller", "admin"], true],
    ["roles sin resolver (el singular colapsa a member)", ["member"], false],
  ])("%s: todo editable y sin aviso", (_label, roles, resolved) => {
    state.roles = roles
    state.rolesResolved = resolved
    render(<FiscalSettings />)

    expect(screen.queryByText(NOTICE)).toBeNull()
    expect(screen.getByRole("textbox", { name: "CUIT del emisor" })).toBeEnabled()
    expect(screen.getByRole("checkbox")).toBeEnabled()
    for (const name of ACTIONS) {
      expect(screen.getByRole("button", { name })).toBeInTheDocument()
    }
  })
})
