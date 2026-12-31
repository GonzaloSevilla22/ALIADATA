"use client"

/**
 * factura-a-b-responsable-inscripto (8.9 / 8.10) — pasada visual de la Factura
 * A y B sin sesión ni backend. `?ri=<caso>`:
 *   a, b, bloqueada, sin-cliente, cargando, error, cerrada → botón REAL con la
 *     vista previa simulada;
 *   observaciones → `FiscalInvoiceSummary` autorizado con la 10234, con avisos y
 *     con la 10238 (con cliente en una A, sin cliente en una C);
 *   cliente, producto, config → los tres formularios reales;
 *   ventas → el listado REAL de /ventas con un emisor RI (Facturar → Emitir);
 *   ordenes → la página REAL de /ventas/ordenes (la que también usa el POS);
 *   conversion → el panel «Venta registrada» de presupuesto → venta y remito → venta;
 *   observado → vista previa frenada por el CUIT (receptor-cuit-padron-arca);
 *   c-observado → emisor monotributista: «Facturar» se rechaza por el CUIT.
 *     `&freno=c` hace lo mismo en ventas, ordenes y conversion.
 * `window.fetch` hacia el backend y Supabase se intercepta.
 *
 * fiscal-config-rol-guard: `&rol=seller|owner|…` fija el rol de cuenta que ve
 * `useOrgRole` (sin sesión no hay cuenta, así que se siembra su consulta).
 */

import { useEffect, useState } from "react"
import { useQueryClient } from "@tanstack/react-query"

import OrdenesPage from "@/app/(dashboard)/ventas/ordenes/page"
import { SaleOperationsList } from "@/components/ventas/sale-operations-list"
import { SaleCheckoutSuccess } from "@/components/ventas/SaleCheckoutSuccess"
import { EmitInvoiceButton } from "@/components/fiscal/EmitInvoiceButton"
import { FiscalInvoiceSummary } from "@/components/fiscal/FiscalInvoiceSummary"
import { ClientForm } from "@/components/forms/client-form"
import { ProductForm } from "@/components/forms/product-form"
import { FiscalSettings } from "@/components/settings/FiscalSettings"
import type { PaginationMeta } from "@/lib/pagination-utils"
import type { Client, OrgRole, Product, Sale, SaleFiscalState } from "@/lib/types"

const STAMP = "2026-12-30T00:00:00Z"
const RATES = [
  { id: 5, rate: "21", base: "826.44", amount: "173.55" },
  { id: 4, rate: "10.5", base: "301.66", amount: "31.67" },
]
const RECEPTOR = {
  client_id: "c-h", legal_name: "Distribuidora Inventada de Ejemplo Sociedad Anónima",
  iva_condition: "responsable_inscripto", doc_tipo: 80, doc_nro: "30712345671",
  address: "Avenida Inventada 1234, Barrio de Ejemplo, Mendoza",
}
const CONSUMER = { client_id: null, legal_name: null, iva_condition: null, doc_tipo: 99, doc_nro: "0", address: null }

function preview(caso: string) {
  const a = {
    comprobante_type: "factura_a", letter: "A", total: "1210.00", neto: "1000.00", iva_amount: "210.00",
    iva_alicuota_id: 5,
    iva_breakdown: { alicuotas: [{ id: 5, rate: "21", base: "1000.00", amount: "210.00" }], lineas: [] },
    receptor: RECEPTOR, blockers: [], warnings: [],
  }
  if (caso === "b") {
    return {
      ...a, comprobante_type: "factura_b", letter: "B", total: "1333.32", neto: "1128.10", iva_amount: "205.22",
      iva_alicuota_id: null, iva_breakdown: { alicuotas: RATES, lineas: [] }, receptor: CONSUMER,
      warnings: [
        { code: "consumer_final_without_data", message: "Va a salir Factura B a consumidor final. Si tu cliente es Responsable Inscripto o monotributista, cargá sus datos antes." },
        { code: "default_iva_rate_used", message: "1 línea(s) usan la alícuota por defecto de la cuenta (21 %)." },
      ],
    }
  }
  if (caso === "bloqueada") {
    return {
      ...a, receptor: { ...RECEPTOR, address: null },
      blockers: [
        { code: "client_address_missing", message: "Falta el domicilio fiscal del cliente." },
        { code: "invoice_a_mode_missing", message: "Indicá en la configuración fiscal qué Factura A te habilitó ARCA." },
      ],
    }
  }
  if (caso === "sin-cliente") {
    return {
      ...a, comprobante_type: "factura_b", letter: "B", receptor: CONSUMER,
      blockers: [{ code: "receptor_required", message: "Desde $ 10.000.000 hay que identificar al comprador." }],
    }
  }
  return a
}

const CLIENT: Client = {
  id: "c-h", name: "Distribuidora Inventada", email: "", phone: "", lastPurchase: "-", totalSpent: 0,
  taxId: "30-71234567-1", ivaCondition: "responsable_inscripto", legalName: "Distribuidora Inventada SA",
  fiscalAddress: "Avenida Inventada 1234, Mendoza",
}

const PRODUCT: Product = {
  id: "p-h", name: "Libro de cocina", category: "Librería", categoryId: "cat-h", cost: 500, price: 1210,
  margin: 59, stock: 10, minStock: 2, isVariant: false, stockControlType: "tracked", ivaRate: "10.50",
}

const authorized = (
  id: string, numero: string, codes: number[], comprobanteType = "factura_a",
): SaleFiscalState => ({
  documentId: id, status: "authorized", label: numero, submittedToArca: true, frozen: false, voidable: false,
  cae: "71234567890123", caeDueDate: "2027-01-09", comprobanteType,
  observations: codes.map((code) => ({ code, message: "Observación de ejemplo" })),
})

const SALES: Sale[] = [
  {
    id: "s-ri", date: "2026-12-30", productId: "p-h", productName: "Libro de cocina", clientId: "c-h",
    clientName: "Distribuidora Inventada", quantity: 1, unitPrice: 1210, total: 1210, currency: "ARS",
    operationId: "op-ri", isFiscallyLocked: false, fiscal: null,
  },
]
const META: PaginationMeta = { page: 0, pageSize: 25, totalCount: 1, pageCount: 1, from: 1, to: 1 }

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": status >= 400 ? "application/problem+json" : "application/json" },
  })

const CUIT_BLOCK = "ARCA avisó que el CUIT de este cliente no existe."

function installFetchIntercept(caso: string) {
  const original = window.fetch.bind(window)
  let confirmed = false
  const isFacturaC =
    caso === "c-observado" || new URLSearchParams(window.location.search).get("freno") === "c"
  window.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url
    if (url.includes("/rest/v1/")) return json([])
    const backend = process.env.NEXT_PUBLIC_BACKEND_URL ?? "http://localhost:8000"
    if (!url.startsWith(backend)) return original(input, init)
    const method = (init?.method ?? "GET").toUpperCase()

    if (url.endsWith("/fiscal/profile")) {
      return json({
        id: "fp-h", account_id: "acc-h", cuit: "30000000007",
        iva_condition: isFacturaC ? "monotributista" : "responsable_inscripto",
        iibb_condition: null, certificado_afip_path: null, ambiente: "homologacion", created_at: STAMP,
        delegacion_autorizada: true, platform_representante_cuit: null, iva_rate_default: "21.00",
        factura_a_modalidad: caso === "config" ? "sin_leyenda" : null,
        factura_a_habilitacion_pendiente: caso === "config",
      })
    }
    if (url.endsWith("/fiscal/points-of-sale")) {
      return json([{ id: "pv-h", fiscal_profile_id: "fp-h", account_id: "acc-h", branch_id: null, numero: 1, is_active: true, is_default: true, created_at: STAMP }])
    }
    if (url.endsWith("/invoice-preview")) {
      if (caso === "cargando") return new Promise<Response>(() => {})
      if (caso === "error") return json({ status: 500, code: "internal_error", detail: "Error interno de base de datos." }, 500)
      if (caso === "cerrada") {
        return json({ status: 403, code: "ri_production_not_enabled", detail: "ri_production_not_enabled: la Factura A y B estará disponible pronto." }, 403)
      }
      if (caso === "observado" && !confirmed) {
        return json({ ...preview("a"), blockers: [{ code: "client_cuit_observed", message: CUIT_BLOCK }] })
      }
      return json(preview(caso === "observado" ? "a" : caso))
    }
    if (method === "POST" && url.endsWith("/fiscal/receptor-checks/confirm")) {
      confirmed = true
      return new Response(null, { status: 204 })
    }
    if (method === "POST" && url.endsWith("/emit-invoice") && isFacturaC) {
      return json({ status: 409, code: "client_cuit_observed", detail: `Conflicto: client_cuit_observed: ${CUIT_BLOCK}` }, 409)
    }
    if (method === "POST" && url.includes("/promote-to-order")) {
      return json({ sales_order_id: "so-h", sale_operation_id: "op-ri", replayed: false })
    }
    if (url.endsWith("/sales-orders")) {
      return json([{
        id: "so-h", account_id: "acc-h", branch_id: "br-h", client_id: "c-h", source_quote_id: null,
        status: "confirmed", payment_method: "other", total: "1210.00", sale_operation_id: "op-ri",
        fiscal_document_id: null, created_by: "u-h", created_at: STAMP, items: [],
      }])
    }
    if (url.endsWith("/clients/c-h")) {
      return json({
        id: "c-h", account_id: "acc-h", name: CLIENT.name, email: null, phone: null, tax_id: CLIENT.taxId,
        iva_condition: CLIENT.ivaCondition, legal_name: CLIENT.legalName, fiscal_address: null, created_at: STAMP,
      })
    }
    if (url.endsWith("/product-categories") || url.includes("/product-categories?")) {
      return json([{ id: "cat-h", account_id: "acc-h", name: "Librería", sort_order: 1, is_active: true, created_at: STAMP }])
    }
    return json([])
  }
  return () => { window.fetch = original }
}

function Case({ caso }: { caso: string }) {
  if (caso === "observaciones") {
    return (
      <div className="flex max-w-xl flex-col gap-4">
        <div className="rounded-lg border border-border bg-card p-3">
          <FiscalInvoiceSummary fiscal={authorized("fd-1", "0001-00000007", [10234])} />
        </div>
        <div className="rounded-lg border border-border bg-card p-3">
          <FiscalInvoiceSummary fiscal={authorized("fd-2", "0001-00000008", [10063, 10188, 99999])} />
        </div>
        <div className="rounded-lg border border-border bg-card p-3">
          <FiscalInvoiceSummary fiscal={authorized("fd-3", "0001-00000009", [10238])} clientId={CLIENT.id} />
        </div>
        <div className="rounded-lg border border-border bg-card p-3">
          <FiscalInvoiceSummary fiscal={authorized("fd-4", "0001-00000010", [10238], "factura_c")} />
        </div>
      </div>
    )
  }
  if (caso === "cliente") return <div className="max-w-lg"><ClientForm initialData={CLIENT} onSuccess={() => {}} /></div>
  if (caso === "producto") return <div className="max-w-lg"><ProductForm initialData={PRODUCT} onSuccess={() => {}} /></div>
  if (caso === "ordenes") return <OrdenesPage />
  if (caso === "conversion") {
    return (
      <div className="max-w-md rounded-lg border border-border bg-card p-4">
        <SaleCheckoutSuccess salesOrderId="so-h" total={1210} clientId={CLIENT.id} onClose={() => {}} />
      </div>
    )
  }
  if (caso === "config") return <div className="max-w-2xl"><FiscalSettings /></div>
  if (caso === "ventas") {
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
  return (
    <EmitInvoiceButton
      salesOrderId="so-h"
      salesOrderStatus="confirmed"
      fiscalDocumentId={null}
      ivaConditionEmisor={caso === "c-observado" ? "monotributista" : "responsable_inscripto"}
      clientId={CLIENT.id}
    />
  )
}

export function FacturaAbHarness({ caso }: { caso: string }) {
  const [ready, setReady] = useState(false)
  const queryClient = useQueryClient()

  useEffect(() => {
    const uninstall = installFetchIntercept(caso)
    const params = new URLSearchParams(window.location.search)
    const rol = params.get("rol") as OrgRole | null
    if (rol) queryClient.setQueryData(["orgActiveRoles", null], [rol])
    const theme = params.get("theme") === "dark" ? "dark" : "light"
    document.documentElement.classList.toggle("dark", theme === "dark")
    document.documentElement.dataset.theme = theme
    setReady(true)
    return uninstall
  }, [caso, queryClient])

  if (!ready) return null

  return (
    <main className="min-h-screen bg-background p-4">
      <h1 className="mb-4 text-lg font-semibold text-foreground" data-testid="harness-title">
        Arnés — Factura A y B
      </h1>
      <Case caso={caso} />
    </main>
  )
}
