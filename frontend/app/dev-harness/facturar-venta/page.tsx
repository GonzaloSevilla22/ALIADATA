import { notFound } from "next/navigation"
import { FacturaAbHarness } from "./FacturaAbHarness"
import { FacturarVentaHarness } from "./FacturarVentaHarness"

// venta-editable-vs-promocion-legacy: arnés de navegador real para la pasada
// visual de los caminos de error de "Facturar" (ver app/dev-harness/README.md).
// Sólo existe en desarrollo.
export default async function Page({ searchParams }: { searchParams: Promise<{ ri?: string }> }) {
  if (process.env.NODE_ENV === "production") notFound()
  // factura-a-b-responsable-inscripto: `?ri=<caso>` (ver FacturaAbHarness).
  const { ri } = await searchParams
  return ri ? <FacturaAbHarness caso={ri} /> : <FacturarVentaHarness />
}
