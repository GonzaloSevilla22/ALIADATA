"use client"

/**
 * factura-a-b-responsable-inscripto (D16) — observaciones con las que ARCA
 * autorizó una factura. Las alertas obligan a anular y traen su acción (10234:
 * configuración fiscal; 10238: corregir el cliente); las demás son avisos
 * persistentes. Qué se muestra en cada letra lo decide `fiscalNotices`.
 *
 * rechazo-arca-libera-numero (D8): `ArcaRejections` usa las mismas piezas para
 * decir por qué ARCA rechazó un comprobante (`fiscalRejectionNotices`).
 *
 * Todo en `<span>`: el bloque vive dentro de filas que ya son de línea.
 */

import { useRef, useState, type ReactNode } from "react"
import Link from "next/link"
import { useQueryClient } from "@tanstack/react-query"
import { AlertTriangle, Info } from "lucide-react"

import { ClientFixDialog } from "@/components/fiscal/ClientFixDialog"
import { FiscalSetupAction } from "@/components/fiscal/FiscalSetupAction"
import { useRestoreFocus } from "@/hooks/ui/use-restore-focus"
import { fiscalNotices, fiscalRejectionNotices, type FiscalNoticeAction } from "@/lib/fiscal-comprobante"
import { queryKeys } from "@/lib/query-keys"
import type { ArcaObservation } from "@/lib/types"

const ACTION_CLASS =
  "rounded-sm font-medium underline underline-offset-2 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"

/** Al seguirlo se relee el perfil: el bloqueo de la Factura A es nuevo. */
function FiscalSettingsAction() {
  const queryClient = useQueryClient()
  return (
    <FiscalSetupAction
      label="Ir a la configuración fiscal"
      linkClassName="font-medium"
      onNavigate={() => void queryClient.invalidateQueries({ queryKey: queryKeys.fiscalProfile.all() })}
    />
  )
}

/** Corrige el CUIT sin salir de la venta; sin cliente a mano, lleva a la lista. */
function EditClientAction({ clientId, description }: { clientId?: string | null; description: string }) {
  const [editing, setEditing] = useState(false)
  const trigger = useRef<HTMLButtonElement>(null)
  useRestoreFocus(editing, trigger)
  if (!clientId) {
    return (
      <Link href="/clientes" className={ACTION_CLASS}>
        Ir a Clientes
      </Link>
    )
  }
  return (
    <>
      <button ref={trigger} type="button" className={`${ACTION_CLASS} text-left`} onClick={() => setEditing(true)}>
        Corregir el CUIT del cliente
      </button>
      {editing && (
        <ClientFixDialog
          clientId={clientId}
          onClose={() => setEditing(false)}
          description={description}
        />
      )}
    </>
  )
}

interface ArcaAlertProps {
  notice: { text: string; action?: FiscalNoticeAction }
  clientId?: string | null
  /** Qué dice el diálogo de corrección del cliente. */
  fixDescription: string
}

function ArcaAlert({ notice, clientId, fixDescription }: ArcaAlertProps) {
  let action: ReactNode = null
  if (notice.action === "fiscal_settings") action = <FiscalSettingsAction />
  if (notice.action === "edit_client") {
    action = <EditClientAction clientId={clientId} description={fixDescription} />
  }
  return (
    <span
      role="alert"
      className="flex w-full items-start gap-2 rounded-md border border-destructive/30 bg-destructive/10 p-3 text-sm text-foreground"
    >
      <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-destructive" aria-hidden="true" />
      <span className="flex min-w-0 flex-col items-start gap-1">
        <span className="break-words">{notice.text}</span>
        {action}
      </span>
    </span>
  )
}

// El diálogo se porta al body, pero sus clics suben por el árbol de React: se
// frenan acá para que no activen la fila que contiene el comprobante.
function NoticeBlock({ children }: { children: ReactNode }) {
  return (
    <span className="flex w-full min-w-0 basis-full flex-col gap-2" onClick={(e) => e.stopPropagation()}>
      {children}
    </span>
  )
}

interface ArcaObservationsProps {
  comprobanteType: string | null | undefined
  observations: readonly ArcaObservation[] | null | undefined
  /** Cliente de la venta, para corregir su CUIT ahí mismo. */
  clientId?: string | null
}

export function ArcaObservations({ comprobanteType, observations, clientId }: ArcaObservationsProps) {
  const notices = fiscalNotices(comprobanteType, observations)
  if (notices.length === 0) return null

  const alerts = notices.filter((n) => n.severity === "alert")
  const warnings = notices.filter((n) => n.severity === "warning")

  return (
    <NoticeBlock>
      {alerts.map((notice) => (
        <ArcaAlert
          key={notice.code}
          notice={notice}
          clientId={clientId}
          fixDescription="Corregí el CUIT y guardá. La factura ya emitida no cambia: hay que anularla igual."
        />
      ))}
      {warnings.length > 0 && (
        <span role="list" aria-label="Observaciones de ARCA" className="flex flex-col gap-2">
          {warnings.map((notice, index) => (
            <span
              role="listitem"
              key={`${notice.code}-${index}`}
              className="flex items-start gap-2 rounded-md border border-warning/25 bg-warning/10 p-2 text-xs text-foreground"
            >
              <Info className="mt-0.5 h-3.5 w-3.5 shrink-0 text-warning" aria-hidden="true" />
              <span className="min-w-0 break-words">{notice.text}</span>
            </span>
          ))}
        </span>
      )}
    </NoticeBlock>
  )
}

interface ArcaRejectionsProps {
  rejections: readonly ArcaObservation[] | null | undefined
  clientId?: string | null
  /** false en las pantallas que no vuelven a facturar (/admin/pagos). */
  canReissue?: boolean
}

/** Sólo para un comprobante `rejected`: el motivo y, si es el CUIT, cómo corregirlo. */
export function ArcaRejections({ rejections, clientId, canReissue }: ArcaRejectionsProps) {
  return (
    <NoticeBlock>
      {fiscalRejectionNotices(rejections, { canReissue }).map((notice, index) => (
        <ArcaAlert
          key={`${notice.code}-${index}`}
          notice={notice}
          clientId={clientId}
          fixDescription="Corregí el CUIT y guardá. No se emitió nada: después volvé a facturar."
        />
      ))}
    </NoticeBlock>
  )
}
