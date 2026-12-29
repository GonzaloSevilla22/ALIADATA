"use client"

/**
 * presupuesto-a-remito (tarea 6.10) — pasada visual.
 *
 * Monta las PÁGINAS REALES (detalle del presupuesto, listado y detalle del remito) contra un backend simulado por
 * intercept de `window.fetch`. El `[id]` de la ruta elige el documento y `?view=` la página:
 *
 *   view=quote (default) → `/presupuestos/[id]`: id = q-abierto | q-servicio | q-remito | q-venta
 *   view=list            → `/presupuestos`
 *   view=note            → `/remitos/[id]` (id = dn-1), con el diálogo de anulación a un clic
 *
 * `?theme=light|dark` escribe la clase `dark` en `<html>` igual que next-themes.
 */

import { Suspense, useEffect, useState } from "react"
import { useQueryClient } from "@tanstack/react-query"

import QuoteDetailPage from "@/app/(dashboard)/presupuestos/[id]/page"
import QuotesPage from "@/app/(dashboard)/presupuestos/page"
import DeliveryNoteDetailPage from "@/app/(dashboard)/remitos/[id]/page"
import { queryKeys } from "@/lib/query-keys"

const NOW = "2026-12-20T15:30:00Z"

const BRANCHES = [
  { id: "b-1", accountId: "acc", name: "Casa central", address: null, isActive: true, createdAt: NOW, status: "active" },
  { id: "b-2", accountId: "acc", name: "Depósito Godoy Cruz", address: null, isActive: true, createdAt: NOW, status: "active" },
]

function item(id: string, over: Record<string, unknown> = {}) {
  return {
    id, quote_id: "q", delivery_note_id: "dn-1", product_id: "p-1", unit_id: null, unit_symbol: "u",
    quantity: "2.0000", quantity_base: "2.0000", price: "900", subtotal: "1800",
    name_snapshot: "Remera lisa de algodón peinado talle XL color verde inglés", sku_snapshot: null, line_no: 1,
    ...over,
  }
}

function quote(id: string) {
  const base = {
    id, number: 12, number_label: "P-00000012", status: "sent", revision: 3, client_id: "c-1",
    client_name: "Distribuidora Ana Pérez e Hijos", client_phone: "2615551234", branch_id: null,
    valid_until: "2999-10-16", notes: "Entrega en 48 hs", total: "1800.00", sent_at: NOW, created_at: NOW,
    created_by: "u", updated_at: null, updated_by: null, is_expired: false, sales_order_id: null,
    client_deleted: false, has_delivery_notes: false, issuer_name: "Kiosco Lola", items: [item("i-1")], history: [],
  }
  if (id === "q-servicio") {
    return { ...base, items: [item("i-1"), item("i-2", { product_id: null, unit_symbol: null, name_snapshot: "Instalación" })] }
  }
  if (id === "q-remito" || id === "q-venta") {
    return {
      ...base, status: "delivered", has_delivery_notes: true, delivery_note_id: "dn-1", delivery_note_number: 7,
      delivery_note_number_label: "R-00000007", delivery_note_status: id === "q-venta" ? "converted" : "issued",
      sales_order_id: id === "q-venta" ? "so-1" : null,
    }
  }
  return base
}

const DELIVERY_NOTE = {
  id: "dn-1", direction: "sale", number: 7, number_label: "R-00000007", status: "issued", revision: 1,
  client_id: "c-1", client_name: "Distribuidora Ana Pérez e Hijos", client_phone: "2615551234", branch_id: "b-1",
  branch_name: "Casa central", issued_on: "2026-12-20", delivery_address: "San Martín 100, Mendoza", notes: null,
  total: "1800", created_at: NOW, created_by: "u", updated_at: null, updated_by: null, source_quote_id: "q-remito",
  source_quote_number: 12, source_quote_number_label: "P-00000012", items: [item("i-1")], history: [],
}

function installFetchIntercept() {
  const original = window.fetch.bind(window)
  window.fetch = async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url
    const backend = process.env.NEXT_PUBLIC_BACKEND_URL ?? "http://localhost:8000"
    const method = (init?.method ?? (input instanceof Request ? input.method : "GET")).toUpperCase()
    const json = (body: unknown, status = 200) =>
      new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } })

    if (url.includes("/api/auth/token")) return json({ access_token: "harness", expires_at: 4102444800 })
    if (url.includes("/rest/v1/")) return json([])
    if (!(url.startsWith(backend) || url.startsWith("/api/"))) return original(input, init)

    const path = url.slice(url.startsWith(backend) ? backend.length : 0).split("?")[0]
    const quoteMatch = path.match(/^\/quotes\/(q-[a-z]+)(\/delivery-note)?$/)
    if (quoteMatch?.[2] && method === "POST") return json({ ...DELIVERY_NOTE, replayed: false }, 201)
    if (quoteMatch) return json(quote(quoteMatch[1]))
    if (path === "/quotes") {
      return json({
        items: ["q-abierto", "q-remito"].map((id, n) => ({ ...quote(id), number_label: `P-0000001${n + 2}` })),
        total: 2, page: 1, pages: 1,
      })
    }
    if (path === "/delivery-notes/dn-1") return json(DELIVERY_NOTE)
    if (path === "/clients/c-1/addresses") {
      return json([{ id: "a-1", account_id: "acc", client_id: "c-1", alias: "Local", street: "San Martín 100", city: "Mendoza", province: null, postal_code: null, notes: null, is_primary: true, created_at: NOW, updated_at: null }])
    }
    if (path === "/products") return json([])
    return json([])
  }
  return () => { window.fetch = original }
}

export function PresupuestoRemitoHarness() {
  const queryClient = useQueryClient()
  const [view, setView] = useState<string | null>(null)

  useEffect(() => {
    const uninstall = installFetchIntercept()
    const params = new URLSearchParams(window.location.search)
    const theme = params.get("theme")
    document.documentElement.classList.toggle("dark", theme === "dark")
    document.documentElement.dataset.theme = theme === "dark" ? "dark" : "light"
    // Sin sesión el hook de sucursales queda deshabilitado y sirve lo sembrado.
    queryClient.setQueryData(queryKeys.branches.active(), BRANCHES)
    setView(params.get("view") ?? "quote")
    return uninstall
  }, [queryClient])

  if (view === null) return null
  return (
    <div data-testid="harness-presupuesto-remito" className="min-h-screen bg-background p-4 sm:p-6">
      <Suspense fallback={null}>
        {view === "list" ? <QuotesPage /> : view === "note" ? <DeliveryNoteDetailPage /> : <QuoteDetailPage />}
      </Suspense>
    </div>
  )
}
