"use client"

/**
 * receptor-cuit-padron-arca (D14) — las salidas del freno por CUIT, iguales en
 * la vista previa de la Factura A/B y en el diálogo de la Factura C: corregir el
 * CUIT del cliente o, para dueño y administrador, declarar que es correcto en
 * dos pasos.
 */
import { useState } from "react"
import Link from "next/link"

import { Button } from "@/components/ui/button"
import { ClientFixDialog } from "@/components/fiscal/ClientFixDialog"
import { translateReceptorConfirmError, useConfirmReceptorCuit } from "@/hooks/data/use-receptor-confirm"
import { useOrgRole } from "@/hooks/useOrgRole"
import { CAN_CONFIRM_RECEPTOR, hasCapability } from "@/lib/rbac-capabilities"

interface ReceptorBlockActionsProps {
  /** Sin cliente a mano no hay qué confirmar: se lleva a la lista. */
  clientId?: string | null
  /** Qué pasa después de guardar, para el encabezado del formulario. */
  fixDescription?: string
  onCorrected?: () => void
  onConfirmed?: () => void
  onNavigate?: () => void
}

export function ReceptorBlockActions({
  clientId,
  fixDescription,
  onCorrected,
  onConfirmed,
  onNavigate,
}: ReceptorBlockActionsProps) {
  const { roles, rolesResolved } = useOrgRole()
  const canConfirm = hasCapability(roles, CAN_CONFIRM_RECEPTOR, rolesResolved)
  const confirm = useConfirmReceptorCuit()
  const [editing, setEditing] = useState(false)
  const [asking, setAsking] = useState(false)

  if (!clientId) {
    return (
      <p className="text-sm text-muted-foreground">
        Corregí el CUIT del cliente y volvé a facturar.{" "}
        <Link
          href="/clientes"
          onClick={onNavigate}
          className="rounded-sm font-medium text-foreground underline underline-offset-2 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
        >
          Ir a Clientes
        </Link>
      </p>
    )
  }

  function submit(id: string) {
    confirm.mutate(id, { onSuccess: () => onConfirmed?.() })
  }

  return (
    <div className="flex flex-col gap-2">
      <div className="flex flex-col gap-2 sm:flex-row sm:flex-wrap">
        <Button type="button" size="sm" onClick={() => setEditing(true)}>
          Corregir el CUIT del cliente
        </Button>
        {canConfirm && !asking && (
          <Button type="button" size="sm" variant="outline" onClick={() => setAsking(true)}>
            El CUIT es correcto
          </Button>
        )}
      </div>

      {!canConfirm && (
        <p className="text-sm text-muted-foreground">
          Si el CUIT es correcto, pedile al dueño o a un administrador que lo confirme.
        </p>
      )}

      {canConfirm && asking && (
        <div className="flex flex-col gap-2 rounded-md border border-warning/25 bg-warning/10 p-3 text-sm text-foreground">
          <p>Si ARCA vuelve a observarlo, vas a tener que anular también la próxima factura.</p>
          <div className="flex flex-col gap-2 sm:flex-row">
            <Button
              type="button"
              size="sm"
              variant="outline"
              autoFocus
              disabled={confirm.isPending}
              onClick={() => submit(clientId)}
            >
              {confirm.isPending ? "Confirmando…" : "Confirmar que es correcto"}
            </Button>
            <Button type="button" size="sm" variant="ghost" disabled={confirm.isPending} onClick={() => setAsking(false)}>
              Volver
            </Button>
          </div>
        </div>
      )}

      {confirm.isError && (
        <p role="alert" className="text-sm text-destructive">
          {translateReceptorConfirmError(confirm.error)}
        </p>
      )}

      {editing && (
        <ClientFixDialog
          clientId={clientId}
          description={fixDescription}
          onSaved={onCorrected}
          onClose={() => setEditing(false)}
        />
      )}
    </div>
  )
}
