"use client"

/**
 * factura-a-b-responsable-inscripto (D13 / D16) — el formulario de cliente de
 * siempre, encima de lo que se esté mirando. Lo usan la vista previa de la
 * factura y la alerta de ARCA por CUIT inexistente (10238).
 */

import { ClientForm } from "@/components/forms/client-form"
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog"
import { useClient } from "@/hooks/data/use-clients"

interface ClientFixDialogProps {
  clientId: string
  onClose: () => void
  description?: string
  /** Se llama sólo cuando el cliente se guardó (cerrar sin guardar no la llama). */
  onSaved?: () => void
}

export function ClientFixDialog({
  clientId,
  onClose,
  description = "Al guardar, la vista previa de la factura se recalcula.",
  onSaved,
}: ClientFixDialogProps) {
  const { data: client, isError } = useClient(clientId)
  return (
    <Dialog open onOpenChange={(next) => !next && onClose()}>
      <DialogContent closeLabel="Cerrar" className="sm:max-w-lg">
        <DialogHeader>
          <DialogTitle>Datos del cliente</DialogTitle>
          <DialogDescription>{description}</DialogDescription>
        </DialogHeader>
        {client ? (
          <ClientForm
            initialData={client}
            onSuccess={() => {
              onSaved?.()
              onClose()
            }}
          />
        ) : (
          <p role="status" className="text-sm text-muted-foreground">
            {isError ? "No pudimos cargar el cliente. Cerrá y probá de nuevo." : "Cargando el cliente…"}
          </p>
        )}
      </DialogContent>
    </Dialog>
  )
}
