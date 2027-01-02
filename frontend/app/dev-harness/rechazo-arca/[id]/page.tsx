import { notFound } from "next/navigation"
import { RechazoArcaHarness } from "./RechazoArcaHarness"

// rechazo-arca-libera-numero: arnés de navegador real para la pasada visual del
// motivo de un rechazo (ver app/dev-harness/README.md). Sólo existe en desarrollo.
export default function Page() {
  if (process.env.NODE_ENV === "production") notFound()
  return <RechazoArcaHarness />
}
