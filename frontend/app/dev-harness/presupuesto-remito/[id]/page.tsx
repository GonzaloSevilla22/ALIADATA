import { notFound } from "next/navigation"
import { PresupuestoRemitoHarness } from "./PresupuestoRemitoHarness"

// presupuesto-a-remito (tarea 6.10): arnés de navegador real para la pasada visual (ver app/dev-harness/README.md).
// Sólo existe en desarrollo.
export default function Page() {
  if (process.env.NODE_ENV === "production") notFound()
  return <PresupuestoRemitoHarness />
}
