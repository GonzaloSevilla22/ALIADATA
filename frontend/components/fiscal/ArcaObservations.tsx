"use client"

/**
 * factura-a-b-responsable-inscripto (D16) — observaciones con las que ARCA
 * autorizó una Factura A o B. La 10234 (habilitación pendiente) es una alerta
 * con enlace a la configuración; las demás, avisos persistentes. En una Factura
 * C no se renderiza nada.
 *
 * Todo en `<span>`: el bloque vive dentro de filas que ya son de línea.
 */

import Link from "next/link"
import { useQueryClient } from "@tanstack/react-query"
import { AlertTriangle, Info } from "lucide-react"

import { fiscalNotices, type FiscalNotice } from "@/lib/fiscal-comprobante"
import { queryKeys } from "@/lib/query-keys"
import type { ArcaObservation } from "@/lib/types"

/** La alerta es el único aviso con acción; al seguirla se relee el perfil (el bloqueo es nuevo). */
function HabilitationAlert({ notice }: { notice: FiscalNotice }) {
  const queryClient = useQueryClient()
  return (
    <span
      role="alert"
      className="flex w-full items-start gap-2 rounded-md border border-destructive/30 bg-destructive/10 p-3 text-sm text-foreground"
    >
      <AlertTriangle className="mt-0.5 h-4 w-4 shrink-0 text-destructive" aria-hidden="true" />
      <span className="flex min-w-0 flex-col items-start gap-1">
        <span>{notice.text}</span>
        <Link
          href="/configuracion/fiscal"
          onClick={() => void queryClient.invalidateQueries({ queryKey: queryKeys.fiscalProfile.all() })}
          className="rounded-sm font-medium underline underline-offset-2 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring"
        >
          Ir a la configuración fiscal
        </Link>
      </span>
    </span>
  )
}

interface ArcaObservationsProps {
  comprobanteType: string | null | undefined
  observations: readonly ArcaObservation[] | null | undefined
}

export function ArcaObservations({ comprobanteType, observations }: ArcaObservationsProps) {
  const notices = fiscalNotices(comprobanteType, observations)
  if (notices.length === 0) return null

  const alerts = notices.filter((n) => n.severity === "alert")
  const warnings = notices.filter((n) => n.severity === "warning")

  return (
    <span className="flex w-full min-w-0 basis-full flex-col gap-2">
      {alerts.map((notice) => (
        <HabilitationAlert key={notice.code} notice={notice} />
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
    </span>
  )
}
