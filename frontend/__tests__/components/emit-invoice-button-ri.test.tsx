/**
 * factura-a-b-responsable-inscripto (8.2, 8.3, 8.4, 8.7) — «Facturar» de un
 * Responsable Inscripto: siempre vista previa antes de emitir; el monotributista
 * queda igual que antes y nunca la pide.
 */
import { describe, it, expect, vi, beforeEach } from "vitest"
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react"
import userEvent from "@testing-library/user-event"
import { QueryClient, QueryClientProvider } from "@tanstack/react-query"
import React from "react"

const { getMock, postMock, putMock, toastMock } = vi.hoisted(() => ({
  getMock: vi.fn(),
  postMock: vi.fn(),
  putMock: vi.fn(),
  toastMock: { success: vi.fn(), error: vi.fn(), info: vi.fn() },
}))
vi.mock("@/lib/api/python-client", () => ({ pythonClient: { get: getMock, post: postMock, put: putMock } }))
vi.mock("sonner", () => ({ toast: toastMock }))
vi.mock("@/components/fiscal/FiscalDocumentBadge", () => ({
  FiscalDocumentBadge: (props: { onArcaObservations?: (o: unknown) => void; onStatusChange?: (s: string) => void }) => (
    <button
      type="button"
      onClick={() => {
        props.onArcaObservations?.([{ code: 10234, message: "pendiente" }])
        props.onStatusChange?.("authorized")
      }}
    >
      badge
    </button>
  ),
}))

// fiscal-config-rol-guard: los avisos que mandan a configurar miran el rol de la cuenta.
const { orgRole } = vi.hoisted(() => ({ orgRole: { roles: ["owner"] as string[] } }))
vi.mock("@/hooks/useOrgRole", () => ({
  useOrgRole: () => ({ roles: orgRole.roles, rolesResolved: true }),
}))

import { EmitInvoiceButton } from "@/components/fiscal/EmitInvoiceButton"
import { PythonApiError } from "@/lib/api/python-api-error"
import type { IvaCondition } from "@/hooks/data/use-fiscal-profile"

const PV = {
  id: "pv-3", numero: 3, is_active: true, is_default: true,
  fiscal_profile_id: "fp-1", account_id: "acc-1", branch_id: null, created_at: "2026-09-26T00:00:00Z",
}
const profileRow = (iva_condition: IvaCondition, extra: Record<string, unknown> = {}) => ({
  id: "fp-1", account_id: "acc-1", cuit: "20123456786", iva_condition, iibb_condition: null,
  ambiente: "homologacion", delegacion_autorizada: true, certificado_afip_path: null,
  created_at: "2026-09-26T00:00:00Z", ...extra,
})

const preview = (extra: Record<string, unknown> = {}) => ({
  comprobante_type: "factura_a",
  letter: "A",
  total: "1210.00",
  neto: "1000.00",
  iva_amount: "210.00",
  iva_alicuota_id: 5,
  iva_breakdown: { alicuotas: [{ id: 5, rate: "21", base: "1000.00", amount: "210.00" }], lineas: [] },
  receptor: {
    client_id: "c-1", legal_name: "Distribuidora Inventada SA", iva_condition: "responsable_inscripto",
    doc_tipo: 80, doc_nro: "30712345678", address: "Calle Falsa 123",
  },
  blockers: [],
  warnings: [],
  ...extra,
})

const CLIENT_ROW = {
  id: "c-1", account_id: "acc-1", name: "Distribuidora Inventada", email: null, phone: null,
  tax_id: "30-71234567-1", iva_condition: "responsable_inscripto", legal_name: "Distribuidora Inventada SA",
  fiscal_address: null, created_at: "2026-09-26T00:00:00Z",
}

let ivaCondition: IvaCondition = "responsable_inscripto"
let previewResponses: Array<ReturnType<typeof preview> | Error> = []

beforeEach(() => {
  ivaCondition = "responsable_inscripto"
  previewResponses = [preview()]
  toastMock.success.mockReset()
  toastMock.error.mockReset()
  postMock.mockReset().mockResolvedValue({
    fiscal_document_id: "fd-1", comprobante_type: "factura_a", status: "pending_cae",
    punto_de_venta: 3, number: 1, sales_order_id: "so-1",
  })
  putMock.mockReset().mockResolvedValue(CLIENT_ROW)
  sessionStorage.clear()
  getMock.mockReset().mockImplementation(async (path: string) => {
    if (path === "/fiscal/points-of-sale") return [PV]
    if (path === "/fiscal/profile") return profileRow(ivaCondition)
    if (path === "/sales-orders/so-1/invoice-preview") {
      const next = previewResponses.length > 1 ? previewResponses.shift()! : previewResponses[0]
      if (next instanceof Error) throw next
      return next
    }
    if (path === "/clients/c-1") return CLIENT_ROW
    if (path === "/clients") return [CLIENT_ROW]
    throw new Error(`GET inesperado: ${path}`)
  })
})

const previewCalls = () => getMock.mock.calls.filter(([p]) => String(p).includes("invoice-preview")).length
const onEmitFailed = vi.fn()

function renderButton(condition: IvaCondition = ivaCondition) {
  ivaCondition = condition
  onEmitFailed.mockReset()
  const client = new QueryClient({ defaultOptions: { queries: { retry: false }, mutations: { retry: false } } })
  return render(
    <QueryClientProvider client={client}>
      <EmitInvoiceButton
        salesOrderId="so-1"
        salesOrderStatus="confirmed"
        fiscalDocumentId={null}
        ivaConditionEmisor={condition}
        onEmitFailed={onEmitFailed}
      />
    </QueryClientProvider>,
  )
}

async function openDialog(user: ReturnType<typeof userEvent.setup>) {
  const button = await screen.findByRole("button", { name: /Emitir comprobante AFIP/ })
  await waitFor(() => expect(button).toBeEnabled())
  await user.click(button)
  return screen.findByRole("dialog")
}

describe("Responsable Inscripto — vista previa antes de emitir", () => {
  it("con un solo punto de venta igual abre el diálogo y no emite hasta confirmar", async () => {
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)

    expect(await within(dialog).findByRole("heading", { name: "Factura A" })).toBeInTheDocument()
    expect(dialog).toHaveTextContent("Tu cliente es Responsable inscripto")
    expect(dialog).toHaveTextContent("Distribuidora Inventada SA")
    expect(dialog).toHaveTextContent("CUIT 30-71234567-8")
    expect(dialog).toHaveTextContent("Calle Falsa 123")
    expect(dialog).toHaveTextContent("$ 1.000,00")
    expect(dialog).toHaveTextContent("IVA 21%")
    expect(dialog).toHaveTextContent("$ 210,00")
    expect(dialog).toHaveTextContent("$ 1.210,00")
    expect(dialog).toHaveTextContent("PV 0003")
    expect(postMock).not.toHaveBeenCalled()

    await user.click(within(dialog).getByRole("button", { name: "Emitir Factura A" }))

    await waitFor(() =>
      expect(postMock).toHaveBeenCalledWith("/sales-orders/so-1/emit-invoice", {
        point_of_sale_id: "pv-3",
        expected: { comprobante_type: "factura_a", iva_amount: "210.00" },
      }),
    )
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull())
  })

  it("el foco va al título", async () => {
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)

    await waitFor(() => expect(document.activeElement).toBe(within(dialog).getByRole("heading", { level: 2 })))
  })

  it("Factura B sin cliente: consumidor final, avisos y varias alícuotas", async () => {
    previewResponses = [preview({
      comprobante_type: "factura_b", letter: "B", total: "1333.32", neto: "1128.10", iva_amount: "205.22",
      iva_breakdown: {
        alicuotas: [
          { id: 5, rate: "21", base: "826.44", amount: "173.55" },
          { id: 4, rate: "10.5", base: "301.66", amount: "31.67" },
        ],
        lineas: [],
      },
      receptor: { client_id: null, legal_name: null, iva_condition: null, doc_tipo: 99, doc_nro: "0", address: null },
      warnings: [{ code: "consumer_final_without_data", message: "Va a salir Factura B a consumidor final." }],
    })]
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)

    expect(await within(dialog).findByRole("heading", { name: "Factura B" })).toBeInTheDocument()
    expect(dialog).toHaveTextContent("Consumidor final")
    expect(dialog).toHaveTextContent("IVA 10,5%")
    expect(dialog).toHaveTextContent("$ 31,67")
    expect(dialog).toHaveTextContent("Va a salir Factura B a consumidor final.")
    expect(within(dialog).getByRole("button", { name: "Emitir Factura B" })).toBeEnabled()
  })

  it("muestra el estado de carga y no deja emitir", async () => {
    getMock.mockImplementation(async (path: string) => {
      if (path === "/fiscal/points-of-sale") return [PV]
      if (path === "/fiscal/profile") return profileRow("responsable_inscripto")
      return new Promise(() => {})
    })
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)

    expect(within(dialog).getByRole("status")).toHaveTextContent("Revisando la venta")
    expect(within(dialog).getByRole("button", { name: /^Emitir/ })).toBeDisabled()
  })

  it("con un error muestra el motivo y permite reintentar", async () => {
    previewResponses = [new PythonApiError("Error interno de base de datos.", 500), preview()]
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)

    expect(await within(dialog).findByRole("alert")).toHaveTextContent("No pudimos emitir el comprobante")
    expect(dialog).not.toHaveTextContent("base de datos")
    await user.click(within(dialog).getByRole("button", { name: "Reintentar" }))
    expect(await within(dialog).findByRole("heading", { name: "Factura A" })).toBeInTheDocument()
  })

  it("un rechazo sin traducción propia muestra el motivo sin el código y deja reintentar", async () => {
    previewResponses = [new PythonApiError(
      "Sin permiso: codigo_sin_traduccion: la base explica el motivo.", 403,
      { code: "codigo_sin_traduccion" },
    ), preview()]
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)

    const alert = await within(dialog).findByRole("alert")
    expect(alert).toHaveTextContent("La base explica el motivo.")
    expect(dialog).not.toHaveTextContent("codigo_sin_traduccion")
    expect(within(dialog).getByRole("button", { name: /^Emitir/ })).toBeDisabled()
    await user.click(within(dialog).getByRole("button", { name: "Reintentar" }))
    expect(await within(dialog).findByRole("heading", { name: "Factura A" })).toBeInTheDocument()
  })

  it("ya no muestra «Facturación A/B no disponible aún»", async () => {
    renderButton()
    expect(await screen.findByRole("button", { name: /Emitir comprobante AFIP/ })).toBeInTheDocument()
    expect(screen.queryByText(/no disponible aún/i)).toBeNull()
  })
})

describe("bloqueos", () => {
  it("de configuración: enlace a la configuración fiscal y emitir deshabilitado", async () => {
    previewResponses = [preview({
      blockers: [{ code: "invoice_a_mode_missing", message: "Indicá en la configuración fiscal qué Factura A te habilitó ARCA." }],
    })]
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)

    expect(await within(dialog).findByText(/qué Factura A te habilitó ARCA/)).toBeInTheDocument()
    expect(within(dialog).getByRole("link", { name: /configuración fiscal/i })).toHaveAttribute("href", "/configuracion/fiscal")
    expect(within(dialog).getByRole("button", { name: "Emitir Factura A" })).toBeDisabled()
    expect(within(dialog).queryByRole("button", { name: /datos del cliente/i })).toBeNull()
  })

  it("sin cliente: explica que hay que asignarlo editando la venta", async () => {
    previewResponses = [preview({
      comprobante_type: "factura_b", letter: "B",
      receptor: { client_id: null, legal_name: null, iva_condition: null, doc_tipo: 99, doc_nro: "0", address: null },
      blockers: [{ code: "receptor_required", message: "Desde $ 10.000.000 hay que identificar al comprador." }],
    })]
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)

    expect(await within(dialog).findByText(/asignalo editando la venta/i)).toBeInTheDocument()
    expect(within(dialog).queryByRole("button", { name: /datos del cliente/i })).toBeNull()
  })

  it("sin letra decidida no promete ninguna", async () => {
    previewResponses = [preview({
      comprobante_type: null, letter: null,
      blockers: [{ code: "client_condition_missing", message: "Indicá la condición frente al IVA de este cliente." }],
    })]
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)

    expect(await within(dialog).findByRole("heading", { name: "Falta un dato para facturar" })).toBeInTheDocument()
    expect(within(dialog).getByRole("button", { name: "Emitir factura" })).toBeDisabled()
  })

  it("del cliente: se completa en el formulario encima y la vista previa se recalcula", async () => {
    previewResponses = [
      preview({ blockers: [{ code: "client_address_missing", message: "Falta el domicilio fiscal del cliente." }] }),
      preview(),
    ]
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)

    await user.click(await within(dialog).findByRole("button", { name: /Completar datos del cliente/ }))
    const address = await screen.findByLabelText("Domicilio fiscal")
    fireEvent.change(address, { target: { value: "Calle Falsa 123" } })
    await user.click(screen.getByRole("button", { name: "Actualizar cliente" }))

    await waitFor(() => expect(putMock).toHaveBeenCalledWith(
      "/clients/c-1", expect.objectContaining({ fiscal_address: "Calle Falsa 123" })))
    await waitFor(() => expect(screen.queryByLabelText("Domicilio fiscal")).toBeNull())
    await waitFor(() => expect(previewCalls()).toBeGreaterThanOrEqual(2))
    const back = screen.getByRole("dialog")
    await waitFor(() => expect(within(back).queryByText("Falta el domicilio fiscal del cliente.")).toBeNull())
    expect(within(back).getByRole("button", { name: "Emitir Factura A" })).toBeEnabled()
    expect(postMock).not.toHaveBeenCalled()
  })
})

describe("bloqueos de configuración para quien no configura", () => {
  it("al vendedor le dice que se lo pida al dueño o a un administrador", async () => {
    orgRole.roles = ["seller"]
    previewResponses = [preview({
      blockers: [{ code: "invoice_a_mode_missing", message: "Indicá en la configuración fiscal qué Factura A te habilitó ARCA." }],
    })]
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)

    expect(await within(dialog).findByText("Pedile al dueño o a un administrador que complete la configuración fiscal.")).toBeInTheDocument()
    expect(within(dialog).getByRole("link", { name: "Ver configuración fiscal" })).toHaveAttribute("href", "/configuracion/fiscal")
    expect(within(dialog).queryByRole("link", { name: "Ir a la configuración fiscal" })).toBeNull()
    orgRole.roles = ["owner"]
  })
})

describe("rechazos al emitir", () => {
  it.each([
    ["invoice_plan_changed", "La venta cambió desde que la revisaste. Mirá la vista previa y confirmá de nuevo."],
    ["invoice_data_incomplete", "Faltan datos para emitir la factura."],
  ])("%s: el diálogo queda abierto, recalcula y avisa", async (code, message) => {
    postMock.mockRejectedValueOnce(new PythonApiError(`${code}: x`, 409, { code }))
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)
    await within(dialog).findByRole("heading", { name: "Factura A" })
    const before = previewCalls()

    await user.click(within(dialog).getByRole("button", { name: "Emitir Factura A" }))

    expect(await within(dialog).findByText(new RegExp(message))).toBeInTheDocument()
    await waitFor(() => expect(previewCalls()).toBeGreaterThan(before))
    expect(screen.getByRole("dialog")).toBeInTheDocument()
    expect(onEmitFailed).not.toHaveBeenCalled()
  })

  it("otro rechazo cierra, avisa y devuelve la fila a su estado inicial", async () => {
    postMock.mockRejectedValueOnce(new PythonApiError("already_invoiced: x", 409))
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)
    await within(dialog).findByRole("heading", { name: "Factura A" })
    await user.click(within(dialog).getByRole("button", { name: "Emitir Factura A" }))

    await waitFor(() => expect(toastMock.error).toHaveBeenCalledWith("Esta venta ya tiene un comprobante emitido."))
    expect(onEmitFailed).toHaveBeenCalled()
  })

  it("si la venta cambió antes de la vista previa, cerrar avisa al contenedor", async () => {
    previewResponses = [new PythonApiError("sales_order_out_of_sync: x", 409)]
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)
    await within(dialog).findByText(/La venta cambió después de prepararla/)

    await user.click(within(dialog).getByRole("button", { name: "Cancelar" }))

    expect(onEmitFailed).toHaveBeenCalled()
  })
})

describe("observaciones de ARCA en el resultado de la emisión", () => {
  it("cuando la autorización llega en vivo con la 10234 muestra la alerta", async () => {
    const user = userEvent.setup()
    renderButton()
    const dialog = await openDialog(user)
    await within(dialog).findByRole("heading", { name: "Factura A" })
    await user.click(within(dialog).getByRole("button", { name: "Emitir Factura A" }))

    await user.click(await screen.findByRole("button", { name: "badge" }))

    expect(await screen.findByRole("alert")).toHaveTextContent("Hay que anularla con una nota de crédito")
    expect(screen.getByRole("link", { name: /configuración fiscal/i })).toHaveAttribute("href", "/configuracion/fiscal")
  })
})

describe("monotributista — sin cambios", () => {
  it("emite al primer clic, sin diálogo y sin pedir la vista previa", async () => {
    postMock.mockResolvedValueOnce({
      fiscal_document_id: "fd-c", comprobante_type: "factura_c", status: "pending_cae",
      punto_de_venta: 3, number: 9, sales_order_id: "so-1",
    })
    const user = userEvent.setup()
    renderButton("monotributista")
    const button = await screen.findByRole("button", { name: /Emitir comprobante AFIP/ })
    await waitFor(() => expect(button).toBeEnabled())
    await user.click(button)

    await waitFor(() =>
      expect(postMock).toHaveBeenCalledWith("/sales-orders/so-1/emit-invoice", { point_of_sale_id: "pv-3" }),
    )
    expect(screen.queryByRole("dialog")).toBeNull()
    expect(previewCalls()).toBe(0)

    await user.click(await screen.findByRole("button", { name: "badge" }))
    // Una orden de anular no se esconde: las alertas salen también en Factura C.
    expect(await screen.findByRole("alert")).toHaveTextContent("Hay que anularla")
  })
})
