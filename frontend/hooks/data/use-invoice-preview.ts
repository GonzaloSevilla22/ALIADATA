"use client"

/**
 * factura-a-b-responsable-inscripto — vista previa de la Factura A o B
 * (`GET /sales-orders/{id}/invoice-preview`). La calcula la misma función de la
 * base que emite: la pantalla no decide ni recalcula nada.
 *
 * Sólo se pide con un emisor Responsable Inscripto y el diálogo abierto: un
 * monotributista nunca la consulta. Sin caché entre aperturas, y se invalida al
 * guardar el cliente, el producto o el perfil fiscal (`queryKeys.invoicePreview`).
 */

import { useQuery } from "@tanstack/react-query"
import { pythonClient } from "@/lib/api/python-client"
import { queryKeys } from "@/lib/query-keys"
import type { IvaCondition } from "@/hooks/data/use-fiscal-profile"

export interface InvoiceNotice {
  code: string
  message: string
}

/** Los importes y las alícuotas llegan como texto decimal (ver `lib/iva.ts`). */
export interface InvoicePreview {
  /** null cuando no se puede decidir la letra (`client_condition_missing`). */
  comprobante_type: "factura_a" | "factura_b" | null
  letter: "A" | "B" | null
  total: string
  neto: string
  iva_amount: string
  iva_alicuota_id: number | null
  iva_breakdown: {
    alicuotas: { id: number; rate: string; base: string; amount: string }[]
    lineas: { item_id: string; rate: string; net: string; iva: string }[]
  }
  receptor: {
    client_id: string | null
    legal_name: string | null
    iva_condition: IvaCondition | null
    doc_tipo: number
    doc_nro: string
    address: string | null
  }
  blockers: InvoiceNotice[]
  warnings: InvoiceNotice[]
}

export function useInvoicePreview(
  salesOrderId: string,
  { ivaCondition, open }: { ivaCondition: IvaCondition | null | undefined; open: boolean },
) {
  return useQuery({
    queryKey: queryKeys.invoicePreview.detail(salesOrderId),
    queryFn: (): Promise<InvoicePreview> =>
      pythonClient.get<InvoicePreview>(`/sales-orders/${salesOrderId}/invoice-preview`),
    enabled: open && ivaCondition === "responsable_inscripto",
    staleTime: 0,
    gcTime: 0,
    // Un 403 (producción cerrada) o un 409 no se arreglan solos; hay «Reintentar».
    retry: false,
  })
}
