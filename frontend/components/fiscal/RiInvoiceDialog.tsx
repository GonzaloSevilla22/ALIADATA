"use client"

/**
 * factura-a-b-responsable-inscripto (D13) — vista previa y confirmación de la
 * Factura A o B. Lo abre `EmitInvoiceButton` SIEMPRE que el emisor es
 * Responsable Inscripto (también con un solo punto de venta): antes de una A o B
 * siempre se confirma.
 *
 * Todo lo que muestra (letra, receptor, importes, avisos y bloqueos) viene de
 * `GET /sales-orders/{id}/invoice-preview`; acá no se calcula nada.
 *
 * El emisor monotributista NO pasa por acá: su diálogo sigue siendo
 * `EmitirComprobanteDialog`.
 */

import { useRef, useState, type ReactNode } from "react"
import Link from "next/link"
import { AlertCircle, AlertTriangle, Loader2 } from "lucide-react"

import { Button } from "@/components/ui/button"
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog"
import { ClientForm } from "@/components/forms/client-form"
import { FiscalSetupAction } from "@/components/fiscal/FiscalSetupAction"
import { DelegationNotice } from "@/components/fiscal/EmitirComprobanteDialog"
import { PointOfSaleSelect } from "@/components/fiscal/PointOfSaleSelect"
import { useClient } from "@/hooks/data/use-clients"
import { useInvoicePreview, type InvoicePreview } from "@/hooks/data/use-invoice-preview"
import { translateEmitInvoiceError, type EmitInvoiceInput } from "@/hooks/data/use-sales-orders"
import type { FiscalProfile } from "@/hooks/data/use-fiscal-profile"
import type { PointOfSale } from "@/hooks/data/use-points-of-sale"
import { PythonApiError } from "@/lib/api/python-api-error"
import { IVA_CONDITION_OPTIONS } from "@/lib/constants"
import { formatCuit } from "@/lib/cuit-utils"
import { activePointsOfSale } from "@/lib/fiscal-point-of-sale"
import { formatDecimalMoney, formatIvaRate } from "@/lib/iva"

/** Bloqueos que se resuelven editando el cliente. */
const CLIENT_BLOCKERS = new Set([
  "client_document_invalid",
  "client_is_issuer",
  "client_condition_missing",
  "client_cuit_missing",
  "client_cuit_invalid",
  "client_legal_name_missing",
  "client_address_missing",
  "receptor_required",
])

/** Bloqueos que se resuelven en `/configuracion/fiscal`. */
const SETTINGS_BLOCKERS = new Set([
  "invoice_a_mode_missing",
  "invoice_a_mode_unsupported",
  "invoice_a_habilitation_pending",
])

/** La venta cambió o ya se facturó: al cerrar, el contenedor tiene que refrescarse. */
const STALE_SALE = ["sales_order_out_of_sync", "sales_order_not_found", "already_invoiced"]

const LINK_CLASS =
  "rounded-sm font-medium underline underline-offset-2 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"

function conditionLabel(condition: InvoicePreview["receptor"]["iva_condition"]): string | null {
  return IVA_CONDITION_OPTIONS.find((o) => o.value === condition)?.label ?? null
}

function letterReason(preview: InvoicePreview): string {
  const label = conditionLabel(preview.receptor.iva_condition)
  if (!preview.letter) return "Falta un dato del cliente para saber si va Factura A o B."
  if (preview.letter === "A") return `Tu cliente es ${label ?? "Responsable Inscripto"}: le corresponde Factura A.`
  return label
    ? `Tu cliente es ${label}: le corresponde Factura B.`
    : "Sin datos fiscales del comprador: sale a consumidor final."
}

function documentLabel({ doc_tipo, doc_nro }: InvoicePreview["receptor"]): string {
  if (doc_tipo === 80) return `CUIT ${formatCuit(doc_nro)}`
  if (doc_tipo === 96) return `DNI ${doc_nro}`
  return "Sin identificar"
}

function Section({ title, children }: { title: string; children: ReactNode }) {
  return (
    <section aria-label={title} className="rounded-md border border-border bg-muted/30 p-3 text-sm">
      <h3 className="mb-1 text-xs font-medium uppercase tracking-wide text-muted-foreground">{title}</h3>
      {children}
    </section>
  )
}

function Amount({ label, value, strong = false }: { label: string; value: string; strong?: boolean }) {
  return (
    <div className={`flex items-baseline justify-between gap-3 ${strong ? "border-t border-border pt-1.5 text-base font-semibold" : ""}`}>
      <dt className={strong ? "text-foreground" : "text-muted-foreground"}>{label}</dt>
      <dd className="tabular-nums text-foreground">{formatDecimalMoney(value)}</dd>
    </div>
  )
}

function Blockers({
  preview,
  onEditClient,
  onNavigate,
}: {
  preview: InvoicePreview
  onEditClient: () => void
  onNavigate: () => void
}) {
  const needsClient = preview.blockers.some((b) => CLIENT_BLOCKERS.has(b.code))
  const needsSettings = preview.blockers.some((b) => SETTINGS_BLOCKERS.has(b.code))
  return (
    <div
      role="group"
      aria-label="Qué falta para emitir"
      className="flex flex-col gap-2 rounded-md border border-destructive/30 bg-destructive/10 p-3 text-sm text-foreground"
    >
      <p className="flex items-center gap-2 font-medium">
        <AlertTriangle className="h-4 w-4 shrink-0 text-destructive" aria-hidden="true" />
        Todavía no se puede emitir
      </p>
      <ul className="list-disc space-y-1 pl-5">
        {preview.blockers.map((blocker) => (
          <li key={blocker.code}>{blocker.message}</li>
        ))}
      </ul>
      {needsClient && preview.receptor.client_id && (
        <Button type="button" size="sm" variant="outline" className="self-start" onClick={onEditClient}>
          Completar datos del cliente
        </Button>
      )}
      {needsClient && !preview.receptor.client_id && (
        <p className="text-xs text-muted-foreground">
          Esta venta no tiene cliente: asignalo editando la venta y volvé a facturar.{" "}
          <Link href="/ventas" className={LINK_CLASS} onClick={onNavigate}>Ir a Ventas</Link>
        </p>
      )}
      {needsSettings && (
        <FiscalSetupAction
          label="Ir a la configuración fiscal"
          instructionClassName="text-xs"
          linkClassName="self-start font-medium"
          onNavigate={onNavigate}
        />
      )}
    </div>
  )
}

/** El formulario de cliente de siempre, encima de la vista previa. */
function ClientFixDialog({ clientId, onClose }: { clientId: string; onClose: () => void }) {
  const { data: client, isError } = useClient(clientId)
  return (
    <Dialog open onOpenChange={(next) => !next && onClose()}>
      <DialogContent closeLabel="Cerrar" className="sm:max-w-lg">
        <DialogHeader>
          <DialogTitle>Datos del cliente</DialogTitle>
          <DialogDescription>Al guardar, la vista previa de la factura se recalcula.</DialogDescription>
        </DialogHeader>
        {client ? (
          <ClientForm initialData={client} onSuccess={onClose} />
        ) : (
          <p role="status" className="text-sm text-muted-foreground">
            {isError ? "No pudimos cargar el cliente. Cerrá y probá de nuevo." : "Cargando el cliente…"}
          </p>
        )}
      </DialogContent>
    </Dialog>
  )
}

interface RiInvoiceDialogProps {
  open: boolean
  /** `staleSale`: la venta cambió por debajo; el contenedor tiene que volver a prepararla. */
  onClose: (staleSale: boolean) => void
  salesOrderId: string
  pointsOfSale: PointOfSale[]
  fiscalProfile: FiscalProfile | null
  preselectedPointOfSaleId: string | null
  onConfirm: (pointOfSaleId: string, expected: NonNullable<EmitInvoiceInput["expected"]>) => void
  isSubmitting: boolean
  /** Rechazo de la emisión que se resuelve acá mismo (ya traducido). */
  notice: string | null
}

export function RiInvoiceDialog({
  open,
  onClose,
  salesOrderId,
  pointsOfSale,
  fiscalProfile,
  preselectedPointOfSaleId,
  onConfirm,
  isSubmitting,
  notice,
}: RiInvoiceDialogProps) {
  const titleRef = useRef<HTMLHeadingElement>(null)
  const [chosenPvId, setChosenPvId] = useState<string | null>(null)
  const [editingClient, setEditingClient] = useState(false)
  const { data: preview, error, isFetching, refetch } = useInvoicePreview(salesOrderId, {
    ivaCondition: fiscalProfile?.ivaCondition,
    open,
  })

  const selectedPvId = chosenPvId ?? preselectedPointOfSaleId ?? ""
  const pvIsActive = activePointsOfSale(pointsOfSale).some((pv) => pv.id === selectedPvId)
  const failure = error && !isFetching ? error : null
  const failureCode = failure instanceof PythonApiError ? failure.code : undefined
  const productionClosed = failureCode === "ri_production_not_enabled"
  const shown = failure ? undefined : preview

  const comprobanteType = shown?.comprobante_type ?? null
  const canEmit =
    !isSubmitting && !isFetching && !!comprobanteType && shown?.blockers.length === 0 && pvIsActive

  const title = shown
    ? shown.letter ? `Factura ${shown.letter}` : "Falta un dato para facturar"
    : "Facturar venta"

  function close() {
    onClose(!!error && STALE_SALE.some((token) => error.message.includes(token)))
  }

  return (
    <Dialog open={open} onOpenChange={(next) => !next && !isSubmitting && close()}>
      <DialogContent
        closeLabel="Cerrar"
        className="flex max-h-[90dvh] flex-col gap-0 overflow-hidden p-0 sm:max-w-md"
        onOpenAutoFocus={(event) => {
          event.preventDefault()
          titleRef.current?.focus()
        }}
      >
        <DialogHeader className="px-4 pb-3 pt-5 text-left sm:px-6">
          <DialogTitle
            ref={titleRef}
            tabIndex={-1}
            className="self-start rounded-sm px-1 py-0.5 text-xl text-foreground outline-none focus-visible:ring-2 focus-visible:ring-ring"
          >
            {title}
          </DialogTitle>
          <DialogDescription>
            {shown ? letterReason(shown) : "Antes de emitir, revisá lo que va a salir."}
          </DialogDescription>
        </DialogHeader>

        <div className="flex min-h-0 flex-1 flex-col gap-3 overflow-y-auto px-4 pb-4 sm:px-6">
          {notice && (
            <p role="status" className="rounded-md border border-warning/25 bg-warning/10 p-3 text-sm text-foreground">
              {notice}
            </p>
          )}

          {isFetching && (
            <p role="status" className="flex items-center gap-2 text-sm text-muted-foreground">
              <Loader2 className="h-4 w-4 animate-spin" aria-hidden="true" />
              Revisando la venta…
            </p>
          )}

          {productionClosed && (
            <p className="rounded-md border border-border bg-muted/30 p-3 text-sm text-foreground">
              {translateEmitInvoiceError(failure?.message ?? "", failureCode)}
            </p>
          )}

          {failure && !productionClosed && (
            <div
              role="alert"
              className="flex flex-col items-start gap-2 rounded-md border border-destructive/30 bg-destructive/10 p-3 text-sm text-foreground"
            >
              <p>{translateEmitInvoiceError(failure.message, failureCode)}</p>
              <Button type="button" size="sm" variant="outline" onClick={() => void refetch()}>
                Reintentar
              </Button>
            </div>
          )}

          {shown && (
            <>
              {shown.blockers.length > 0 && (
                <Blockers preview={shown} onEditClient={() => setEditingClient(true)} onNavigate={close} />
              )}

              <Section title="Receptor">
                <p className="break-words font-medium text-foreground">
                  {shown.receptor.legal_name ?? "Consumidor final"}
                </p>
                <p className="tabular-nums text-muted-foreground">
                  {documentLabel(shown.receptor)}
                  {conditionLabel(shown.receptor.iva_condition) && ` · ${conditionLabel(shown.receptor.iva_condition)}`}
                </p>
                {shown.receptor.address && (
                  <p className="break-words text-muted-foreground">{shown.receptor.address}</p>
                )}
              </Section>

              <Section title="Importes">
                <dl className="flex flex-col gap-1">
                  <Amount label="Neto" value={shown.neto} />
                  {shown.iva_breakdown.alicuotas.map((rate) => (
                    <Amount key={rate.id} label={`IVA ${formatIvaRate(rate.rate)}`} value={rate.amount} />
                  ))}
                  <Amount label="Total" value={shown.total} strong />
                </dl>
              </Section>

              {shown.warnings.length > 0 && (
                <ul
                  aria-label="Avisos"
                  className="flex flex-col gap-1 rounded-md border border-warning/25 bg-warning/10 p-3 text-sm text-foreground"
                >
                  {shown.warnings.map((warning) => (
                    <li key={warning.code} className="flex items-start gap-2">
                      <AlertCircle className="mt-0.5 h-4 w-4 shrink-0 text-warning" aria-hidden="true" />
                      <span>{warning.message}</span>
                    </li>
                  ))}
                </ul>
              )}

              {fiscalProfile && !fiscalProfile.delegacionAutorizada && <DelegationNotice onNavigate={close} />}

              <PointOfSaleSelect
                pointsOfSale={pointsOfSale}
                value={selectedPvId}
                onValueChange={setChosenPvId}
                disabled={isSubmitting}
              />
            </>
          )}
        </div>

        <DialogFooter className="gap-2 border-t border-border px-4 py-3 sm:gap-0 sm:px-6">
          <Button type="button" variant="outline" onClick={close} disabled={isSubmitting}>
            Cancelar
          </Button>
          <Button
            type="button"
            disabled={!canEmit}
            onClick={() => {
              if (shown && comprobanteType) {
                onConfirm(selectedPvId, { comprobante_type: comprobanteType, iva_amount: shown.iva_amount })
              }
            }}
          >
            {isSubmitting ? "Enviando a ARCA…" : shown?.letter ? `Emitir Factura ${shown.letter}` : "Emitir factura"}
          </Button>
        </DialogFooter>

        {editingClient && shown?.receptor.client_id && (
          <ClientFixDialog clientId={shown.receptor.client_id} onClose={() => setEditingClient(false)} />
        )}
      </DialogContent>
    </Dialog>
  )
}
