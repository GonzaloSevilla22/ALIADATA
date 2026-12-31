"use client"

/**
 * receptor-cuit-padron-arca (D14) — la Factura C no tiene vista previa: cuando
 * la emisión se rechaza por el CUIT del cliente, el motivo y las salidas quedan
 * a la vista hasta que el usuario cierra.
 */
import { useRef } from "react"
import { AlertTriangle } from "lucide-react"
import { toast } from "sonner"

import { Button } from "@/components/ui/button"
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog"
import { ReceptorBlockActions } from "@/components/fiscal/ReceptorBlockActions"
import { RECEPTOR_BLOCK_MESSAGES, type ReceptorBlockCode } from "@/lib/fiscal-receptor-block"

interface ReceptorBlockDialogProps {
  code: ReceptorBlockCode
  clientId?: string | null
  onClose: () => void
}

export function ReceptorBlockDialog({ code, clientId, onClose }: ReceptorBlockDialogProps) {
  const titleRef = useRef<HTMLHeadingElement>(null)

  function resolved(message: string) {
    toast.success(message)
    onClose()
  }

  return (
    <Dialog open onOpenChange={(next) => !next && onClose()}>
      <DialogContent
        closeLabel="Cerrar"
        className="max-h-[90dvh] overflow-y-auto sm:max-w-md"
        onOpenAutoFocus={(event) => {
          event.preventDefault()
          titleRef.current?.focus()
        }}
      >
        <DialogHeader className="text-left">
          <DialogTitle
            ref={titleRef}
            tabIndex={-1}
            className="self-start rounded-sm px-1 py-0.5 text-xl text-foreground outline-none focus-visible:ring-2 focus-visible:ring-ring"
          >
            No se puede facturar todavía
          </DialogTitle>
          <DialogDescription>La venta queda registrada; el freno es sólo sobre la factura.</DialogDescription>
        </DialogHeader>

        <p className="flex items-start gap-2 rounded-md border border-destructive/30 bg-destructive/10 p-3 text-sm text-foreground">
          <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-destructive" aria-hidden="true" />
          <span>{RECEPTOR_BLOCK_MESSAGES[code]}</span>
        </p>

        <ReceptorBlockActions
          clientId={clientId}
          fixDescription="Corregí el CUIT y guardá. Después tocá «Facturar» de nuevo."
          onCorrected={() => resolved("Datos guardados. Tocá «Facturar» de nuevo.")}
          onConfirmed={() => resolved("CUIT confirmado. Tocá «Facturar» de nuevo.")}
          onNavigate={onClose}
        />

        <DialogFooter>
          <Button type="button" variant="outline" onClick={onClose}>
            Cerrar
          </Button>
        </DialogFooter>
      </DialogContent>
    </Dialog>
  )
}
