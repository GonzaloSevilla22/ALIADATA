import { useOrgRole } from "@/hooks/useOrgRole"
import { CAN_INVOICE, hasCapability } from "@/lib/rbac-capabilities"

/**
 * fiscal-config-rol-guard (D13) — ¿se le ofrece facturar al actor? La pieza
 * compartida por todo lo que ofrece emitir un comprobante de venta. Sin roles
 * resueltos, sí: la barrera es el servidor (403 / `P0403`).
 */
export function useCanInvoice(): boolean {
  const { roles, rolesResolved } = useOrgRole()
  return hasCapability(roles, CAN_INVOICE, rolesResolved)
}
