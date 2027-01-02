"use client"

/**
 * rechazo-arca-libera-numero (8.6) — pasada visual del motivo de un rechazo.
 *
 * Monta las superficies REALES contra un backend simulado por intercept de
 * `window.fetch`. `?view=`:
 *   ventas (default) → el listado de `/ventas` con un rechazo por CUIT;
 *   ordenes          → `/ventas/ordenes` (CUIT, código sin texto propio, sin
 *                      códigos y anulada);
 *   quote            → `/presupuestos/[id]` (id = q-venta) con su venta rechazada;
 *   note             → `/remitos/[id]` (id = dn-1) con su venta rechazada;
 *   pagos            → `/admin/pagos`. La sesión de administrador la sirve el
 *                      spec a nivel de red: el `AuthProvider` la pide antes de
 *                      que este intercept exista.
 * `?theme=light|dark` escribe la clase `dark` en `<html>` igual que next-themes.
 */

import { Suspense, useEffect, useState } from "react"
import { useQueryClient } from "@tanstack/react-query"

import AdminPagosPage from "@/app/(dashboard)/admin/pagos/page"
import QuoteDetailPage from "@/app/(dashboard)/presupuestos/[id]/page"
import DeliveryNoteDetailPage from "@/app/(dashboard)/remitos/[id]/page"
import OrdenesPage from "@/app/(dashboard)/ventas/ordenes/page"
import { SaleOperationsList } from "@/components/ventas/sale-operations-list"
import type { PaginationMeta } from "@/lib/pagination-utils"
import type { Sale } from "@/lib/types"

const NOW = "2026-12-20T15:30:00Z"
const CUIT = [{ code: 10015, message: "DocNro no registrado" }]
const OTHER = [{ code: 10013, message: "Campo DocTipo inválido para este tipo de comprobante." }]

const order = (id: string, status: string, rejections: typeof CUIT | null, over: Record<string, unknown> = {}) => ({
  id, account_id: "acc-h", branch_id: "br-h", client_id: "c-h", source_quote_id: null, status: "confirmed",
  payment_method: "other", total: "32500.00", sale_operation_id: "op-h", fiscal_document_id: `fd-${id}`,
  fiscal_document_status: status, fiscal_punto_de_venta: 3, fiscal_number: 7,
  fiscal_comprobante_type: "factura_c", fiscal_rejections: rejections, created_by: "u-h", created_at: NOW,
  items: [], ...over,
})

const ORDERS = [
  order("so-cuit-01", "rejected", CUIT),
  order("so-otro-02", "rejected", OTHER),
  order("so-sin-03", "rejected", null),
  order("so-anul-04", "voided", null),
]

const LINKED = [
  order("so-1", "rejected", CUIT, { source_quote_id: "q-venta", source_delivery_note_id: "dn-1" }),
]

const SALES: Sale[] = [
  {
    id: "s-1", date: "2026-12-20", productId: "p-1", productName: "Libro de cocina", clientId: "c-h",
    clientName: "Distribuidora Inventada", quantity: 1, unitPrice: 32500, total: 32500, currency: "ARS",
    operationId: "op-h", isFiscallyLocked: false,
    fiscal: {
      documentId: "fd-1", status: "rejected", label: "0003-00000007", submittedToArca: false, frozen: false,
      voidable: false, comprobanteType: "factura_c", rejections: CUIT,
    },
  },
]
const META: PaginationMeta = { page: 0, pageSize: 25, totalCount: 1, pageCount: 1, from: 1, to: 1 }

const ITEM = {
  id: "i-1", quote_id: "q-venta", delivery_note_id: "dn-1", product_id: "p-1", unit_id: null, unit_symbol: "u",
  quantity: "2.0000", quantity_base: "2.0000", price: "900", subtotal: "1800", name_snapshot: "Remera lisa",
  sku_snapshot: null, line_no: 1,
}
const QUOTE = {
  id: "q-venta", number: 12, number_label: "P-00000012", status: "delivered", revision: 3, client_id: "c-h",
  client_name: "Distribuidora Inventada", client_phone: null, branch_id: null, valid_until: "2999-10-16",
  notes: null, total: "1800.00", sent_at: NOW, created_at: NOW, created_by: "u", updated_at: null,
  updated_by: null, is_expired: false, sales_order_id: "so-1", client_deleted: false, has_delivery_notes: true,
  delivery_note_id: "dn-1", delivery_note_number: 7, delivery_note_number_label: "R-00000007",
  delivery_note_status: "converted", issuer_name: "Comercio de Ejemplo", items: [ITEM], history: [],
}
const NOTE = {
  id: "dn-1", direction: "sale", number: 7, number_label: "R-00000007", status: "converted", revision: 1,
  client_id: "c-h", client_name: "Distribuidora Inventada", client_phone: null, branch_id: "br-h",
  branch_name: "Casa central", issued_on: "2026-12-20", delivery_address: "Calle Inventada 100", notes: null,
  total: "1800", created_at: NOW, created_by: "u", updated_at: null, updated_by: null,
  source_quote_id: "q-venta", source_quote_number: 12, source_quote_number_label: "P-00000012",
  sales_order_id: "so-1", converted_sales_order_id: "so-1", items: [ITEM], history: [],
}
const RECEIPT = {
  id: "r-1", receipt_number: "R-0001", payment_id: "p-1", plan: "pro", amount: 15000, created_at: NOW,
  customer_email: "cliente@test.local", customer_name: "Cliente de Ejemplo",
}

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } })

function installFetchIntercept(view: string) {
  const original = window.fetch.bind(window)
  window.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url
    const backend = process.env.NEXT_PUBLIC_BACKEND_URL ?? "http://localhost:8000"
    if (!url.startsWith(backend)) return original(input, init)
    const path = url.slice(backend.length).split("?")[0]

    if (path === "/fiscal/profile") {
      return json({
        id: "fp-h", account_id: "acc-h", cuit: "30000000007", iva_condition: "monotributista",
        iibb_condition: null, certificado_afip_path: null, ambiente: "homologacion", created_at: NOW,
        delegacion_autorizada: true, platform_representante_cuit: null, iva_rate_default: "21.00",
        factura_a_modalidad: null, factura_a_habilitacion_pendiente: false,
      })
    }
    if (path === "/fiscal/points-of-sale") {
      return json([{ id: "pv-h", fiscal_profile_id: "fp-h", account_id: "acc-h", branch_id: null, numero: 3, is_active: true, is_default: true, created_at: NOW }])
    }
    if (path === "/sales-orders/so-1") return json(LINKED[0])
    if (path === "/sales-orders") return json(view === "ordenes" ? ORDERS : LINKED)
    if (path === "/quotes/q-venta") return json(QUOTE)
    if (path === "/delivery-notes/dn-1") return json(NOTE)
    if (path === "/clients/c-h") {
      return json({
        id: "c-h", account_id: "acc-h", name: "Distribuidora Inventada", email: null, phone: null,
        tax_id: "30-71234567-1", iva_condition: "responsable_inscripto", legal_name: "Distribuidora Inventada SA",
        fiscal_address: "Calle Inventada 100", created_at: NOW,
      })
    }
    if (path === "/payments/receipts") return json({ items: [RECEIPT], total: 1 })
    if (path.startsWith("/fiscal/documents/by-receipt/")) {
      return json({
        id: "fd-r", status: "rejected", cae: null, comprobante_type: "factura_c", total: 15000,
        punto_de_venta: 3, number: 7, fiscal_rejections: CUIT, is_frozen: false,
      })
    }
    return json([])
  }
  return () => { window.fetch = original }
}

function View({ view }: { view: string }) {
  if (view === "ordenes") return <OrdenesPage />
  if (view === "quote") return <QuoteDetailPage />
  if (view === "note") return <DeliveryNoteDetailPage />
  if (view === "pagos") return <AdminPagosPage />
  return (
    <SaleOperationsList
      sales={SALES} meta={META} loading={false} error={null}
      dateFrom="" setDateFrom={() => {}} dateTo="" setDateTo={() => {}}
      paymentMethodId={null} setPaymentMethodId={() => {}} clearFilters={() => {}}
      onPageChange={() => {}} onPageSizeChange={() => {}} clients={[]}
      onDeleteOperation={async () => {}} onEditOperation={() => {}} onRefetch={() => {}}
    />
  )
}

export function RechazoArcaHarness() {
  const queryClient = useQueryClient()
  const [view, setView] = useState<string | null>(null)

  useEffect(() => {
    const params = new URLSearchParams(window.location.search)
    const next = params.get("view") ?? "ventas"
    const uninstall = installFetchIntercept(next)
    // Sin sesión no hay cuenta: se siembra el rol que puede facturar.
    queryClient.setQueryData(["orgActiveRoles", null], ["owner"])
    const theme = params.get("theme") === "dark" ? "dark" : "light"
    document.documentElement.classList.toggle("dark", theme === "dark")
    document.documentElement.dataset.theme = theme
    setView(next)
    return uninstall
  }, [queryClient])

  if (view === null) return null
  return (
    <main data-testid="harness-rechazo-arca" className="min-h-screen bg-background p-4">
      <Suspense fallback={null}>
        <View view={view} />
      </Suspense>
    </main>
  )
}
