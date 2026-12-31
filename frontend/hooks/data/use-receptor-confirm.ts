"use client"

/**
 * receptor-cuit-padron-arca (D3) — el dueño o un administrador declaran correcto
 * el CUIT de un cliente frenado. Viaja sólo el cliente: el CUIT, el ambiente y
 * la fecha los resuelve el servidor.
 */
import { useMutation, useQueryClient } from "@tanstack/react-query"
import { pythonClient } from "@/lib/api/python-client"
import { PythonApiError } from "@/lib/api/python-api-error"
import { queryKeys } from "@/lib/query-keys"

export function translateReceptorConfirmError(error: unknown): string {
  const status = error instanceof PythonApiError ? error.status : undefined
  if (status === 403) return "Sólo el dueño o un administrador puede confirmar el CUIT."
  if (status === 404) return "No encontramos ese cliente. Actualizá la pantalla."
  if (status === 409) return "Este cliente ya no está frenado. Volvé a facturar."
  return "No pudimos confirmar el CUIT. Probá de nuevo en unos minutos."
}

export function useConfirmReceptorCuit() {
  const queryClient = useQueryClient()
  return useMutation({
    mutationFn: (clientId: string) =>
      pythonClient.post<void>("/fiscal/receptor-checks/confirm", { client_id: clientId }),
    // La vista previa abierta se recalcula sin el bloqueo.
    onSuccess: () => {
      void queryClient.invalidateQueries({ queryKey: queryKeys.invoicePreview.all() })
    },
  })
}
