"use client"

/**
 * ConvertQuoteToDeliveryNoteDialog — "Pasar a remito" (presupuesto-a-remito).
 *
 * Emite el remito desde un presupuesto, de forma atómica: descuenta stock en la
 * sucursal elegida y deja el presupuesto "Con remito". No es una venta: no pide
 * forma de pago ni toca caja. Las líneas y los precios salen del presupuesto
 * (acá no se editan); el usuario sólo decide desde qué sucursal sale, a qué
 * domicilio va y una nota.
 *
 * El cierre (candado contra el doble clic, aviso accionable sin cerrar, clave de
 * idempotencia, recarga del presupuesto si cambió) es `ConvertDocumentDialogShell`.
 * La clave es una por APERTURA: un reintento dentro de la misma la conserva y
 * volver a abrir genera otra (si la respuesta anterior se perdió, el servidor
 * responde `quote_invalid_state` porque el presupuesto ya tiene remito).
 */

import { useEffect, useId, useMemo, useRef, useState } from "react"
import Link from "next/link"
import { CheckCircle2 } from "lucide-react"
import { BranchSelect } from "@/components/branches/BranchSelect"
import { ConvertDocumentDialogShell } from "@/components/shared/ConvertDocumentDialogShell"
import { Button } from "@/components/ui/button"
import { Label } from "@/components/ui/label"
import { Textarea } from "@/components/ui/textarea"
import { useBranches } from "@/hooks/data/use-branches"
import { useClientAddresses } from "@/hooks/data/use-client-addresses"
import { useProducts } from "@/hooks/data/use-products"
import { useConvertQuoteToDeliveryNote } from "@/hooks/data/use-quotes"
import { primaryDeliveryAddress } from "@/lib/client-address"
import { resolveDefaultBranch } from "@/lib/default-branch"
import { DELIVERY_NOTE_ADDRESS_MAX, DELIVERY_NOTE_NOTES_MAX } from "@/lib/delivery-note-form"
import { describeEmitNotice } from "@/lib/delivery-note-stock"
import type { DeliveryNoteApiRow } from "@/lib/delivery-note-types"
import { formatMoney, formatNumber } from "@/lib/format"
import { humanizeOperationError } from "@/lib/operation-errors"
import { queryKeys } from "@/lib/query-keys"
import type { QuoteApiRow } from "@/lib/quote-types"

interface ConvertQuoteToDeliveryNoteDialogProps {
  quote: QuoteApiRow
  open: boolean
  onOpenChange: (open: boolean) => void
}

/** Rechazos tras los cuales el presupuesto mostrado ya no es el vigente. */
const RELOAD_QUOTE_ERROR = /quote_changed|quote_invalid_state/

function DeliveryNoteSuccess({ result, onClose }: { result: DeliveryNoteApiRow; onClose: () => void }) {
  const titleRef = useRef<HTMLHeadingElement>(null)

  useEffect(() => {
    titleRef.current?.focus()
  }, [])

  return (
    <div className="flex min-w-0 flex-col gap-4">
      <div className="flex items-start gap-3">
        <CheckCircle2 className="mt-0.5 h-6 w-6 shrink-0 text-success" aria-hidden="true" />
        <div className="min-w-0">
          <h2
            ref={titleRef}
            tabIndex={-1}
            className="text-lg font-semibold text-foreground outline-none focus-visible:ring-2 focus-visible:ring-ring"
          >
            Remito {result.number_label ?? ""} emitido
          </h2>
          <p className="mt-0.5 text-sm text-muted-foreground">
            El stock ya se descontó. La venta se registra desde el remito.
          </p>
          {result.replayed && (
            <p className="mt-1 text-xs text-muted-foreground">Este remito ya estaba emitido: no se descontó dos veces.</p>
          )}
        </div>
      </div>
      <div className="flex flex-wrap items-center gap-2">
        <Button asChild size="sm">
          <Link href={`/remitos/${result.id}`}>Ver remito</Link>
        </Button>
        <Button type="button" variant="ghost" size="sm" onClick={onClose}>
          Cerrar
        </Button>
      </div>
    </div>
  )
}

function DialogBody({ quote, open, onOpenChange }: ConvertQuoteToDeliveryNoteDialogProps) {
  const convert = useConvertQuoteToDeliveryNote()
  const { products } = useProducts()
  const { branches } = useBranches()
  const { data: addresses } = useClientAddresses(quote.client_id)

  const addressId = useId()
  const notesId = useId()
  const reasonId = useId()
  const [openingId] = useState(() => crypto.randomUUID())
  const [branchId, setBranchId] = useState<string | null>(null)
  /** `null` hasta que el usuario escribe: mientras tanto se muestra el del cliente. */
  const [typedAddress, setTypedAddress] = useState<string | null>(null)
  const [notes, setNotes] = useState("")

  const resolvedBranchId = branchId ?? quote.branch_id ?? resolveDefaultBranch(branches)?.id ?? null
  const branchName = branches.find((b) => b.id === resolvedBranchId)?.name ?? null
  const address = typedAddress ?? primaryDeliveryAddress(addresses)
  const productNameById = useMemo(() => new Map(products.map((p) => [p.id, p.name])), [products])

  async function handleConfirm(idempotencyKey: string): Promise<DeliveryNoteApiRow> {
    // El botón sólo se habilita con una sucursal; esto es la red de seguridad.
    if (!resolvedBranchId) throw new Error("delivery_note_branch_required")
    return convert.mutateAsync({
      quoteId: quote.id,
      idempotencyKey,
      payload: {
        revision: quote.revision,
        branch_id: resolvedBranchId,
        delivery_address: address.trim() || null,
        notes: notes.trim() || null,
      },
    })
  }

  return (
    <ConvertDocumentDialogShell<DeliveryNoteApiRow>
      open={open}
      onOpenChange={onOpenChange}
      title="Pasar a remito"
      idempotencyScope={`quote-delivery-note:${quote.id}:${openingId}`}
      summary={
        <section aria-label="Resumen del presupuesto" className="flex min-w-0 flex-col gap-2">
          <p className="text-sm text-muted-foreground">
            {quote.number_label ?? "Presupuesto"}
            {quote.client_name ? <> · {quote.client_name}</> : null}
          </p>
          <ul aria-label="Líneas del presupuesto" className="flex flex-col divide-y divide-border/60 rounded-lg border border-border bg-background">
            {quote.items.map((item) => (
              <li key={item.id} className="flex items-baseline justify-between gap-3 px-3 py-2 text-sm">
                <span className="min-w-0 break-words text-foreground">
                  {item.name_snapshot ?? "—"}
                  <span className="ml-1 text-xs tabular-nums text-muted-foreground">
                    × {formatNumber(Number(item.quantity), 4)}
                    {item.unit_symbol ? ` ${item.unit_symbol}` : ""}
                  </span>
                </span>
                <span className="shrink-0 tabular-nums text-foreground">{formatMoney(Number(item.subtotal), "ARS")}</span>
              </li>
            ))}
          </ul>
          <div className="flex items-center justify-between gap-4 px-1">
            <span className="text-sm text-muted-foreground">Total</span>
            <span className="text-lg font-bold tabular-nums text-primary">{formatMoney(Number(quote.total), "ARS")}</span>
          </div>
        </section>
      }
      renderFields={({ submitting }) => (
        <div className="flex min-w-0 flex-col gap-4">
          <div className="flex flex-col gap-2">
            <Label className="text-foreground">Sucursal de origen</Label>
            <BranchSelect
              value={resolvedBranchId}
              onChange={setBranchId}
              required
              alwaysVisible
              className="bg-background border-border text-foreground text-sm"
            />
            <p id={reasonId} className="text-xs text-muted-foreground">
              {branchName ? describeEmitNotice(branchName) : "Elegí la sucursal desde la que sale la mercadería."}
            </p>
          </div>
          <div className="flex flex-col gap-2">
            <Label htmlFor={addressId} className="text-foreground">
              Domicilio de entrega
              <span className="ml-2 text-xs font-normal text-muted-foreground">(opcional)</span>
            </Label>
            <Textarea
              id={addressId}
              value={address}
              rows={2}
              maxLength={DELIVERY_NOTE_ADDRESS_MAX}
              disabled={submitting}
              onChange={(event) => setTypedAddress(event.target.value)}
              className="bg-background border-border text-foreground"
            />
          </div>
          <div className="flex flex-col gap-2">
            <Label htmlFor={notesId} className="text-foreground">
              Notas
              <span className="ml-2 text-xs font-normal text-muted-foreground">(opcional)</span>
            </Label>
            <Textarea
              id={notesId}
              value={notes}
              rows={2}
              maxLength={DELIVERY_NOTE_NOTES_MAX}
              disabled={submitting}
              onChange={(event) => setNotes(event.target.value)}
              className="bg-background border-border text-foreground"
            />
          </div>
        </div>
      )}
      confirmLabel="Emitir remito"
      submittingLabel="Emitiendo…"
      confirmDisabled={!resolvedBranchId}
      confirmDescribedBy={reasonId}
      onConfirm={handleConfirm}
      renderSuccess={(result, close) => <DeliveryNoteSuccess result={result} onClose={close} />}
      humanizeError={(source) =>
        humanizeOperationError(source, (productId) => productNameById.get(productId), branchName, {
          documentLabel: "remito",
        })
      }
      reload={{ pattern: RELOAD_QUOTE_ERROR, queryKey: queryKeys.quotes.detail(quote.id) }}
    />
  )
}

/**
 * Se monta con una clave por presupuesto y por APERTURA: los campos y la clave de
 * idempotencia nunca pasan de una apertura (ni de un presupuesto) a otra.
 */
export function ConvertQuoteToDeliveryNoteDialog(props: ConvertQuoteToDeliveryNoteDialogProps) {
  const [opening, setOpening] = useState(0)
  const [wasOpen, setWasOpen] = useState(props.open)
  if (props.open !== wasOpen) {
    setWasOpen(props.open)
    if (props.open) setOpening((count) => count + 1)
  }
  return <DialogBody key={`${props.quote.id}:${opening}`} {...props} />
}
