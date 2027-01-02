"use client"

/**
 * facturar-venta-afip — EmitInvoiceButton.
 *
 * Botón "Facturar" para emitir un comprobante AFIP sobre una SalesOrder confirmada
 * que aún no tiene comprobante (fiscal_document_id IS NULL).
 *
 * Comportamiento:
 *   - Visible solo si status='confirmed' y fiscal_document_id es null.
 *   - La acción (y sus avisos) sólo para quien tiene CAN_INVOICE; el estado de
 *     un comprobante ya emitido lo ve cualquiera (fiscal-config-rol-guard).
 *   - Deshabilitado mientras la mutación está in-flight.
 *   - factura-a-b-responsable-inscripto: con emisor RI abre SIEMPRE la vista
 *     previa (`RiInvoiceDialog`); con cualquier otro emisor no cambia nada.
 *   - Al éxito: muestra el FiscalDocumentBadge con status 'pending_cae'.
 *   - rechazo-arca-libera-numero: si el comprobante se rechaza, muestra el
 *     motivo y vuelve a ofrecer la emisión.
 *
 * punto-venta-seleccion (D4, 2026-09-26): el botón resuelve el punto de venta
 * POR SÍ MISMO — las pantallas ya no calculan uno (eso producía los dos bugs:
 * /ventas mandaba `pointsOfSale[0]`, que podía ser inactivo, y /ventas/ordenes
 * mandaba `null` con dos o más activos → P0422 en el 100% de las cuentas que
 * facturan):
 *   - 0 PV activos → aviso "Sin punto de venta" con enlace a la configuración.
 *   - 1 PV activo  → emite al primer clic con ese PV explícito (sin pasos nuevos).
 *   - ≥ 2 activos  → abre `EmitirComprobanteDialog` con la preselección de
 *                    `resolvePreselectedPointOfSale` (última elección de la
 *                    sesión > predeterminado). Lo que el usuario ve marcado es
 *                    lo que se manda: el PV va SIEMPRE explícito, nunca `null`.
 *   - Tras un OK se recuerda la elección en sessionStorage por cuenta (D8). Se
 *     lee en el momento de abrir, no al montar: en /ventas/ordenes hay un botón
 *     por fila montados a la vez, y lo que eligió una fila tiene que verlo la
 *     siguiente.
 *
 * Design ref: D1 (endpoint dedicado), OQ-3 (200 + pending_cae).
 *
 * Usage:
 *   <EmitInvoiceButton
 *     salesOrderId="uuid"
 *     fiscalDocumentId={null}       // null = puede facturar
 *     salesOrderStatus="confirmed"
 *     ivaConditionEmisor="monotributista"
 *   />
 */

import { useState, type ReactNode } from "react"
import { useQueryClient } from "@tanstack/react-query"
import { Receipt, AlertCircle, Loader2 } from "lucide-react"
import { toast } from "sonner"

import { Button } from "@/components/ui/button"
import { FiscalSetupAction } from "@/components/fiscal/FiscalSetupAction"
import { FiscalDocumentBadge, type FiscalDocumentStatus } from "@/components/fiscal/FiscalDocumentBadge"
import { EmitirComprobanteDialog } from "@/components/fiscal/EmitirComprobanteDialog"
import { ArcaObservations, ArcaRejections } from "@/components/fiscal/ArcaObservations"
import { RiInvoiceDialog } from "@/components/fiscal/RiInvoiceDialog"
import { ReceptorBlockDialog } from "@/components/fiscal/ReceptorBlockDialog"
import { isReceptorBlockCode, type ReceptorBlockCode } from "@/lib/fiscal-receptor-block"
import { useEmitInvoice, type EmitInvoiceInput } from "@/hooks/data/use-sales-orders"
import { useCanInvoice } from "@/hooks/useCanInvoice"
import { PythonApiError } from "@/lib/api/python-api-error"
import { queryKeys } from "@/lib/query-keys"
import type { ArcaObservation } from "@/lib/types"
import { useFiscalProfile, type IvaCondition } from "@/hooks/data/use-fiscal-profile"
import { usePointsOfSale } from "@/hooks/data/use-points-of-sale"
import { readSessionValue, writeSessionValue } from "@/hooks/persistence/use-session-storage"
import {
  activePointsOfSale,
  lastPointOfSaleStorageKey,
  resolvePreselectedPointOfSale,
} from "@/lib/fiscal-point-of-sale"

// ── Types ─────────────────────────────────────────────────────────────────────

interface EmitInvoiceButtonProps {
  salesOrderId:      string
  salesOrderStatus:  string
  fiscalDocumentId:  string | null
  /** Condición IVA del emisor (del fiscal_profile activo). */
  ivaConditionEmisor: IvaCondition | null | undefined
  /** Clase CSS extra para el contenedor. */
  className?: string
  /**
   * venta-editable-vs-promocion-legacy: texto del botón. Default "Facturar"
   * (/ventas/ordenes). En /ventas es el SEGUNDO paso — el primero ya se llamó
   * "Facturar" — así que el listado pasa "Emitir comprobante".
   */
  label?: string
  /**
   * Se llama cuando la emisión falla (después del toast), para que el
   * contenedor vuelva la fila a su estado inicial: en /ventas el próximo
   * "Facturar" re-prepara la venta (re-sincroniza una orden desactualizada).
   */
  onEmitFailed?: () => void
  /** Cliente de la venta: la alerta de ARCA permite corregirlo. */
  clientId?: string | null
  /** La venta ya tuvo un comprobante rechazado o anulado: «Volver a facturar». */
  reissue?: boolean
}

// ── Component ─────────────────────────────────────────────────────────────────

export function EmitInvoiceButton({
  salesOrderId,
  salesOrderStatus,
  fiscalDocumentId: initialFiscalDocumentId,
  ivaConditionEmisor,
  className,
  label = "Facturar",
  onEmitFailed,
  clientId,
  reissue = false,
}: EmitInvoiceButtonProps) {
  // Estado local del documento fiscal (se actualiza al emitir)
  const [fiscalDocumentId, setFiscalDocumentId] = useState<string | null>(
    initialFiscalDocumentId
  )
  const [fiscalStatus, setFiscalStatus] = useState<FiscalDocumentStatus | null>(
    initialFiscalDocumentId ? "pending_cae" : null
  )
  const [dialogOpen, setDialogOpen] = useState(false)
  const [preselectedPvId, setPreselectedPvId] = useState<string | null>(null)
  // Factura A y B: rechazo que se resuelve en el diálogo, y lo que ARCA observó.
  const [notice, setNotice] = useState<string | null>(null)
  // Factura C frenada por el CUIT: no hay vista previa donde mostrarlo.
  const [receptorBlock, setReceptorBlock] = useState<ReceptorBlockCode | null>(null)
  const [comprobanteType, setComprobanteType] = useState<string | null>(null)
  const [observations, setObservations] = useState<ArcaObservation[]>([])
  const [rejections, setRejections] = useState<ArcaObservation[] | null>(null)
  const queryClient = useQueryClient()
  const isRi = ivaConditionEmisor === "responsable_inscripto"

  const canInvoice = useCanInvoice()
  const emitInvoice = useEmitInvoice(salesOrderId)
  // TanStack Query cachea las dos listas (5 min) y las dos pantallas ya las
  // consultan: no agrega requests.
  const { pointsOfSale, isLoading: pvLoading, isError: pvError } = usePointsOfSale()
  const { profile: fiscalProfile } = useFiscalProfile()

  // ── Guards ────────────────────────────────────────────────────────────────

  // Solo mostrar el botón si la orden está confirmada
  if (salesOrderStatus !== "confirmed") return null

  // Si ya hay comprobante, mostrar su estado. Un rechazado además dice por qué
  // y deja la emisión disponible, debajo.
  const rejected = fiscalStatus === "rejected"
  const currentDocument = fiscalDocumentId && fiscalStatus ? (
    <span className="flex min-w-0 flex-wrap items-center gap-2">
      <FiscalDocumentBadge
        documentId={fiscalDocumentId}
        initialStatus={fiscalStatus}
        verbose
        onStatusChange={setFiscalStatus}
        onArcaObservations={setObservations}
        onArcaRejections={setRejections}
      />
      <ArcaObservations comprobanteType={comprobanteType} observations={observations} clientId={clientId} />
      {rejected && <ArcaRejections rejections={rejections} clientId={clientId} />}
    </span>
  ) : null
  if (currentDocument && !rejected) return currentDocument

  // fiscal-config-rol-guard: de acá en adelante todo es «facturar».
  if (!canInvoice) return currentDocument
  const withDocument = (action: ReactNode) =>
    currentDocument ? (
      <div className="flex w-full min-w-0 flex-col items-start gap-2">
        {currentDocument}
        {action}
      </div>
    ) : (
      action
    )
  const isReissue = reissue || rejected

  // Si no hay perfil fiscal configurado, mostrar aviso
  if (ivaConditionEmisor === null || ivaConditionEmisor === undefined) {
    return withDocument(
      <div className="flex items-center gap-1.5 text-xs text-muted-foreground">
        <AlertCircle className="h-3.5 w-3.5 shrink-0" />
        <span>Sin perfil fiscal</span>
      </div>,
    )
  }

  if (pvError) {
    return withDocument(
      <div className="flex items-center gap-1.5 text-xs text-muted-foreground">
        <AlertCircle className="h-3.5 w-3.5 shrink-0 text-warning" />
        <span>No se pudieron cargar los puntos de venta</span>
      </div>,
    )
  }

  const activePVs = activePointsOfSale(pointsOfSale)

  if (!pvLoading && activePVs.length === 0) {
    return withDocument(
      <div className="flex flex-wrap items-center gap-1.5 text-xs text-muted-foreground">
        <AlertCircle className="h-3.5 w-3.5 shrink-0 text-warning" />
        <span>Sin punto de venta</span>
        <FiscalSetupAction label="Configurar" icon linkClassName="hover:text-foreground" />
      </div>,
    )
  }

  // La memoria de la sesión es por cuenta; el accountId viaja en la fila del PV.
  const storageKey = activePVs[0] ? lastPointOfSaleStorageKey(activePVs[0].accountId) : null

  // ── Handlers ──────────────────────────────────────────────────────────────

  async function emitWith(pointOfSaleId: string, expected?: EmitInvoiceInput["expected"]) {
    setNotice(null)
    try {
      const result = await emitInvoice.mutateAsync({
        point_of_sale_id: pointOfSaleId,
        ...(expected ? { expected } : {}),
      })
      setComprobanteType(result.comprobante_type)
      if (storageKey) writeSessionValue(storageKey, pointOfSaleId)
      setDialogOpen(false)
      setFiscalDocumentId(result.fiscal_document_id)
      setFiscalStatus("pending_cae")
      setObservations([])
      setRejections(null)
      toast.success("Comprobante enviado a ARCA — en trámite")
    } catch (err: unknown) {
      const msg = err instanceof Error ? err.message : "Error al emitir el comprobante"
      const code = err instanceof PythonApiError ? err.code : undefined
      // Lo que se ve dejó de ser lo que saldría: se recalcula sin cerrar.
      if (isRi && (code === "invoice_plan_changed" || code === "invoice_data_incomplete" || isReceptorBlockCode(code))) {
        setNotice(msg)
        void queryClient.invalidateQueries({ queryKey: queryKeys.invoicePreview.all() })
        return
      }
      setDialogOpen(false)
      // Sin `onEmitFailed`: en /ventas desmonta la fila y se llevaría el diálogo.
      if (isReceptorBlockCode(code)) {
        setReceptorBlock(code)
        return
      }
      toast.error(msg)
      onEmitFailed?.()
    }
  }

  function handleClick() {
    // Un RI siempre ve la vista previa antes de emitir, con uno o varios PV.
    if (!isRi && activePVs.length === 1) {
      void emitWith(activePVs[0].id)
      return
    }
    const lastUsedId = storageKey ? readSessionValue<string>(storageKey) : null
    setPreselectedPvId(resolvePreselectedPointOfSale(pointsOfSale, { lastUsedId }))
    setNotice(null)
    setDialogOpen(true)
  }

  // ── Render ────────────────────────────────────────────────────────────────

  return withDocument(
    <div className={className}>
      <Button
        size="sm"
        variant="outline"
        onClick={handleClick}
        disabled={emitInvoice.isPending || pvLoading}
        className="gap-1.5 text-xs h-8"
        aria-label={isReissue ? "Volver a facturar esta venta en AFIP" : "Emitir comprobante AFIP para esta venta"}
      >
        {emitInvoice.isPending ? (
          <>
            <Loader2 className="h-3.5 w-3.5 animate-spin" />
            Emitiendo…
          </>
        ) : (
          <>
            <Receipt className="h-3.5 w-3.5" />
            {isReissue ? "Volver a facturar" : label}
          </>
        )}
      </Button>

      {receptorBlock && (
        <ReceptorBlockDialog code={receptorBlock} clientId={clientId} onClose={() => setReceptorBlock(null)} />
      )}

      {isRi && dialogOpen && (
        <RiInvoiceDialog
          open
          onClose={(staleSale) => {
            setDialogOpen(false)
            if (staleSale) onEmitFailed?.()
          }}
          salesOrderId={salesOrderId}
          pointsOfSale={pointsOfSale}
          fiscalProfile={fiscalProfile}
          preselectedPointOfSaleId={preselectedPvId}
          onConfirm={(pvId, expected) => void emitWith(pvId, expected)}
          isSubmitting={emitInvoice.isPending}
          notice={notice}
        />
      )}

      {!isRi && activePVs.length > 1 && (
        <EmitirComprobanteDialog
          open={dialogOpen}
          onOpenChange={(next) => {
            if (!emitInvoice.isPending) setDialogOpen(next)
          }}
          pointsOfSale={pointsOfSale}
          fiscalProfile={fiscalProfile}
          preselectedPointOfSaleId={preselectedPvId}
          onConfirm={(pvId) => void emitWith(pvId)}
          isSubmitting={emitInvoice.isPending}
        />
      )}
    </div>,
  )
}
