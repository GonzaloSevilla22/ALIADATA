/**
 * fiscal-config-rol-guard (3.4) — la pieza compartida de los avisos que mandan a
 * configurar lo fiscal, y los avisos que la usan, en sus dos variantes.
 */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { render, screen } from "@testing-library/react"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import React from "react"
import type { OrgRole } from "@/lib/types"

const { state } = vi.hoisted(() => ({
  state: { roles: [] as OrgRole[], rolesResolved: true },
}))

vi.mock("@/hooks/useOrgRole", () => ({
  useOrgRole: () => ({ roles: state.roles, rolesResolved: state.rolesResolved }),
}))

// El diálogo de cliente arrastra `python-client`, que aborta al importarse sin backend.
vi.mock("@/components/fiscal/ClientFixDialog", () => ({ ClientFixDialog: () => null }))

import { ASK_OWNER_FISCAL_SETUP, FiscalSetupAction } from "@/components/fiscal/FiscalSetupAction"
import { ArcaObservations } from "@/components/fiscal/ArcaObservations"
import { EmitirComprobanteDialog } from "@/components/fiscal/EmitirComprobanteDialog"
import type { FiscalProfile } from "@/hooks/data/use-fiscal-profile"
import type { PointOfSale } from "@/hooks/data/use-points-of-sale"

beforeEach(() => {
  state.roles = ["owner"]
  state.rolesResolved = true
})

const link = (name: RegExp) => screen.getByRole("link", { name })

describe("FiscalSetupAction", () => {
  const renderAction = () =>
    render(<FiscalSetupAction instruction="Creá un punto de venta." label="Configurar puntos de venta" />)

  it("quien configura ve su instrucción y la acción", () => {
    renderAction()
    expect(screen.getByText("Creá un punto de venta.")).toBeInTheDocument()
    expect(link(/Configurar puntos de venta/)).toHaveAttribute("href", "/configuracion/fiscal")
    expect(screen.queryByText(ASK_OWNER_FISCAL_SETUP)).toBeNull()
  })

  it("quien no configura ve que se lo pida al dueño o a un administrador", () => {
    state.roles = ["cashier"]
    renderAction()
    expect(screen.getByText("Pedile al dueño o a un administrador que complete la configuración fiscal.")).toBeInTheDocument()
    expect(screen.queryByText("Creá un punto de venta.")).toBeNull()
    expect(link(/Ver configuración fiscal/)).toHaveAttribute("href", "/configuracion/fiscal")
  })

  it("con los roles sin resolver se comporta como hoy", () => {
    state.roles = ["member"]
    state.rolesResolved = false
    renderAction()
    expect(link(/Configurar puntos de venta/)).toBeInTheDocument()
    expect(screen.queryByText(ASK_OWNER_FISCAL_SETUP)).toBeNull()
  })
})

describe("aviso de habilitación de ARCA (10234)", () => {
  const renderNotice = () =>
    render(
      <QueryClientProvider client={new QueryClient()}>
        <ArcaObservations comprobanteType="factura_a" observations={[{ code: 10234, message: "pendiente" }]} />
      </QueryClientProvider>,
    )

  it("quien configura: enlace para ir a la configuración", () => {
    renderNotice()
    expect(link(/Ir a la configuración fiscal/)).toHaveAttribute("href", "/configuracion/fiscal")
    expect(screen.queryByText(ASK_OWNER_FISCAL_SETUP)).toBeNull()
  })

  it("vendedor: que se lo pida al dueño o a un administrador", () => {
    state.roles = ["seller"]
    renderNotice()
    expect(screen.getByText(ASK_OWNER_FISCAL_SETUP)).toBeInTheDocument()
    expect(screen.queryByRole("link", { name: /Ir a la configuración fiscal/ })).toBeNull()
  })
})

describe("EmitirComprobanteDialog — bloqueos para quien no configura", () => {
  const pv: PointOfSale = {
    id: "pv-3", numero: 3, isActive: true, isDefault: true, fiscalProfileId: "fp-1",
    accountId: "acc-1", branchId: null, createdAt: "2026-09-26T00:00:00Z",
  }
  const profile = { id: "fp-1", ivaCondition: "monotributista", delegacionAutorizada: false } as unknown as FiscalProfile

  const renderDialog = (fiscalProfile: FiscalProfile | null, pointsOfSale: PointOfSale[]) =>
    render(
      <EmitirComprobanteDialog
        open
        onOpenChange={vi.fn()}
        pointsOfSale={pointsOfSale}
        fiscalProfile={fiscalProfile}
        preselectedPointOfSaleId={null}
        onConfirm={vi.fn()}
        isSubmitting={false}
      />,
    )

  it.each<[string, FiscalProfile | null, PointOfSale[], RegExp]>([
    ["sin perfil fiscal", null, [pv], /Configurá tu CUIT/],
    ["sin puntos de venta", profile, [], /Creá al menos un punto de venta/],
    ["delegación sin atestiguar", profile, [pv], /Autorizá la delegación/],
  ])("%s", (_label, fiscalProfile, pointsOfSale, instruction) => {
    state.roles = ["cashier"]
    renderDialog(fiscalProfile, pointsOfSale)

    expect(screen.getByText(ASK_OWNER_FISCAL_SETUP)).toBeInTheDocument()
    expect(screen.queryByText(instruction)).toBeNull()
    expect(link(/Ver configuración fiscal/)).toHaveAttribute("href", "/configuracion/fiscal")
  })
})
