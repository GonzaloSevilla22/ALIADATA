"use client"

/**
 * fiscal-config-rol-guard (D13) — el final de un aviso que manda a completar la
 * configuración fiscal. Quien configura (dueño o administrador) ve su instrucción
 * y la acción; el resto ve que se lo pida a ellos, con un enlace para mirarla.
 *
 * Todo en línea (`<span>` y `<a>`): se usa dentro de avisos que ya son de línea.
 */

import type { ReactNode } from "react"
import Link from "next/link"
import { ExternalLink } from "lucide-react"

import { useOrgRole } from "@/hooks/useOrgRole"
import { CAN_CONFIGURE, hasCapability } from "@/lib/rbac-capabilities"
import { cn } from "@/lib/utils"

export const FISCAL_SETTINGS_PATH = "/configuracion/fiscal"
export const ASK_OWNER_FISCAL_SETUP =
  "Pedile al dueño o a un administrador que complete la configuración fiscal."
export const VIEW_FISCAL_SETTINGS_LABEL = "Ver configuración fiscal"

/** ¿El actor puede cambiar la configuración fiscal? Sin roles resueltos, sí (la barrera es el servidor). */
export function useCanConfigureFiscal(): boolean {
  const { roles, rolesResolved } = useOrgRole()
  return hasCapability(roles, CAN_CONFIGURE, rolesResolved)
}

interface FiscalSetupActionProps {
  /** Texto del enlace para quien configura. */
  label: string
  /** Qué tiene que hacer quien configura. */
  instruction?: ReactNode
  instructionClassName?: string
  linkClassName?: string
  /** Muestra el ícono de «ir a otra pantalla». */
  icon?: boolean
  onNavigate?: () => void
}

export function FiscalSetupAction({
  label,
  instruction,
  instructionClassName,
  linkClassName,
  icon = false,
  onNavigate,
}: FiscalSetupActionProps) {
  const canConfigure = useCanConfigureFiscal()
  const message = canConfigure ? instruction : ASK_OWNER_FISCAL_SETUP

  return (
    <>
      {message && <span className={instructionClassName}>{message}</span>}
      <Link
        href={FISCAL_SETTINGS_PATH}
        onClick={onNavigate}
        className={cn(
          "rounded-sm underline underline-offset-2 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring",
          icon && "inline-flex items-center gap-1",
          linkClassName,
        )}
      >
        {canConfigure ? label : VIEW_FISCAL_SETTINGS_LABEL}
        {icon && <ExternalLink className="h-3 w-3" aria-hidden="true" />}
      </Link>
    </>
  )
}
