"use client"

/**
 * C-27 v21-fiscal-profile — Contenido reutilizable de configuración fiscal.
 *
 * Perfil fiscal + CRUD de puntos de venta + autorización (delegación) en ARCA.
 * Se renderiza tanto en la ruta standalone `/configuracion/fiscal` (deep-link)
 * como embebido en la tab "Facturación AFIP" de `/configuracion`.
 *
 * Design ref: OQ-2 (multi-PV), D2 (ambiente por cuenta)
 *
 * fiscal-config-rol-guard (D13): sólo dueño y administrador (`CAN_CONFIGURE`)
 * cambian esto; el resto ve los mismos datos en sólo lectura. Cada sección
 * recibe `readOnly`; la barrera real es el servidor.
 */

import { useState } from "react"
import { useForm } from "react-hook-form"
import { zodResolver } from "@hookform/resolvers/zod"
import { z } from "zod"
import { Building2, Lock, Plus, Star, StarOff, Trash2 } from "lucide-react"

import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card"
import {
  Form,
  FormControl,
  FormDescription,
  FormField,
  FormItem,
  FormLabel,
  FormMessage,
} from "@/components/ui/form"
import { Input } from "@/components/ui/input"
import { Label } from "@/components/ui/label"
import { Button } from "@/components/ui/button"
import { Badge } from "@/components/ui/badge"
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select"
import { Separator } from "@/components/ui/separator"
import { Alert, AlertDescription } from "@/components/ui/alert"
import { Skeleton } from "@/components/ui/skeleton"

import { useFiscalProfile, useUpsertFiscalProfile } from "@/hooks/data/use-fiscal-profile"
import {
  usePointsOfSale,
  useCreatePointOfSale,
  useDeactivatePointOfSale,
  useSetDefaultPointOfSale,
  useClearDefaultPointOfSale,
} from "@/hooks/data/use-points-of-sale"
import { useCanConfigureFiscal } from "@/components/fiscal/FiscalSetupAction"
import { formatPointOfSaleLabel } from "@/lib/fiscal-point-of-sale"
import { translateFiscalConfigError } from "@/lib/fiscal-config-errors"
import { formatIvaRate, ivaRateChoices, normalizeIvaRate } from "@/lib/iva"
import type { FacturaAModalidad } from "@/hooks/data/use-fiscal-profile"
import { describeMissingIssuerFields, missingIssuerPrintFields } from "@/lib/fiscal-issuer"
import { argentinaToday } from "@/lib/date-range"
import type {
  IvaCondition,
  Ambiente,
  FiscalProfile,
  FiscalProfileInput,
} from "@/hooks/data/use-fiscal-profile"
import type { PointOfSale } from "@/hooks/data/use-points-of-sale"

// ── Schemas ───────────────────────────────────────────────────────────────────

const fiscalProfileSchema = z.object({
  cuit:          z.string().regex(/^\d{2}-\d{8}-\d$/, "Formato: 20-12345678-6"),
  iva_condition: z.enum(["responsable_inscripto", "monotributista", "exento", "consumidor_final"]),
  iibb_condition:z.string().optional(),
  ambiente:      z.enum(["homologacion", "produccion"]),
})

const newPvSchema = z.object({
  numero: z.coerce.number().int().min(1, "Número de PV debe ser ≥ 1"),
})

// factura-fiscal-imprimible (D7): datos del emisor para la factura impresa.
// Mismos límites que el schema del backend (422 antes de tocar la DB).
const issuerPrintSchema = z.object({
  razon_social:        z.string().max(120, "Máximo 120 caracteres."),
  nombre_fantasia:     z.string().max(120, "Máximo 120 caracteres."),
  domicilio_comercial: z.string().max(200, "Máximo 200 caracteres."),
  iibb_numero:         z.string().max(30, "Máximo 30 caracteres."),
  inicio_actividades:  z
    .string()
    .refine(
      (value) => value === "" || value <= argentinaToday(),
      "La fecha de inicio de actividades no puede ser posterior a hoy.",
    ),
})

type FiscalProfileFormValues = z.infer<typeof fiscalProfileSchema>
type NewPvFormValues = z.infer<typeof newPvSchema>
type IssuerPrintFormValues = z.infer<typeof issuerPrintSchema>

const ISSUER_PRINT_KEYS = [
  "razon_social",
  "nombre_fantasia",
  "domicilio_comercial",
  "iibb_numero",
  "inicio_actividades",
] as const satisfies readonly (keyof IssuerPrintFormValues)[]

// ── Labels ────────────────────────────────────────────────────────────────────

const IVA_LABELS: Record<IvaCondition, string> = {
  responsable_inscripto: "Responsable Inscripto",
  monotributista:        "Monotributista",
  exento:                "Exento",
  consumidor_final:      "Consumidor Final",
}

export const AMBIENTE_LABELS: Record<Ambiente, { label: string; color: string }> = {
  homologacion: { label: "Homologación (testing)", color: "bg-blue-500/10 text-blue-500 border-blue-500/30" },
  produccion:   { label: "Producción",             color: "bg-green-500/10 text-green-500 border-green-500/30" },
}

// ── FiscalProfileForm ─────────────────────────────────────────────────────────

function FiscalProfileForm({ readOnly }: { readOnly: boolean }) {
  const { profile, isLoading } = useFiscalProfile()
  const upsert = useUpsertFiscalProfile()
  const [saveError, setSaveError] = useState<string | null>(null)
  const [saveOk, setSaveOk] = useState(false)

  const form = useForm<FiscalProfileFormValues>({
    resolver: zodResolver(fiscalProfileSchema),
    defaultValues: {
      cuit:          profile?.cuit          ?? "",
      iva_condition: profile?.ivaCondition  ?? "responsable_inscripto",
      iibb_condition:profile?.iibbCondition ?? "",
      ambiente:      profile?.ambiente      ?? "homologacion",
    },
    values: profile
      ? {
          cuit:           profile.cuit,
          iva_condition:  profile.ivaCondition,
          iibb_condition: profile.iibbCondition ?? "",
          ambiente:       profile.ambiente,
        }
      : undefined,
  })

  async function onSubmit(values: FiscalProfileFormValues) {
    setSaveError(null)
    setSaveOk(false)
    try {
      await upsert.mutateAsync({
        cuit:           values.cuit,
        iva_condition:  values.iva_condition,
        iibb_condition: values.iibb_condition || null,
        ambiente:       values.ambiente,
      })
      setSaveOk(true)
      setTimeout(() => setSaveOk(false), 3000)
    } catch (err: unknown) {
      const msg = err instanceof Error ? err.message : "Error al guardar el perfil."
      // fiscal-emision-segura (G9): cambiar el CUIT puede chocar con otra cuenta
      // que ya tiene ese mismo punto de venta activo (P0435).
      setSaveError(translateFiscalConfigError(msg) ?? msg)
    }
  }

  if (isLoading) {
    return (
      <div className="flex flex-col gap-3">
        <Skeleton className="h-10 w-full" />
        <Skeleton className="h-10 w-full" />
        <Skeleton className="h-10 w-full" />
      </div>
    )
  }

  return (
    <Form {...form}>
      <form onSubmit={form.handleSubmit(onSubmit)} className="flex flex-col gap-4">
        {readOnly && !profile && (
          <p className="text-sm text-muted-foreground">Todavía no hay datos fiscales cargados.</p>
        )}
        <fieldset disabled={readOnly} className="flex min-w-0 flex-col gap-4">
        {/* CUIT */}
        <FormField
          control={form.control}
          name="cuit"
          render={({ field }) => (
            <FormItem>
              <FormLabel>CUIT del emisor</FormLabel>
              <FormControl>
                <Input placeholder="20-12345678-6" {...field} />
              </FormControl>
              <FormDescription>
                Formato: NN-NNNNNNNN-N con dígito verificador módulo 11 (validado automáticamente).
              </FormDescription>
              <FormMessage />
            </FormItem>
          )}
        />

        {/* Condición IVA */}
        <FormField
          control={form.control}
          name="iva_condition"
          render={({ field }) => (
            <FormItem>
              <FormLabel>Condición IVA</FormLabel>
              <Select onValueChange={field.onChange} value={field.value} disabled={readOnly}>
                <FormControl>
                  <SelectTrigger>
                    <SelectValue placeholder="Seleccioná tu condición" />
                  </SelectTrigger>
                </FormControl>
                <SelectContent>
                  {(["responsable_inscripto", "monotributista", "exento", "consumidor_final"] as IvaCondition[]).map(
                    (v) => (
                      <SelectItem key={v} value={v}>
                        {IVA_LABELS[v]}
                      </SelectItem>
                    )
                  )}
                </SelectContent>
              </Select>
              <FormMessage />
            </FormItem>
          )}
        />

        {/* IIBB */}
        <FormField
          control={form.control}
          name="iibb_condition"
          render={({ field }) => (
            <FormItem>
              <FormLabel>Condición IIBB (opcional)</FormLabel>
              <FormControl>
                <Input placeholder="Ej. CM — Convenio Multilateral" {...field} />
              </FormControl>
              <FormDescription>
                Ingresos Brutos. Se incluye en el encabezado de la factura.
              </FormDescription>
              <FormMessage />
            </FormItem>
          )}
        />

        {/* Ambiente */}
        <FormField
          control={form.control}
          name="ambiente"
          render={({ field }) => (
            <FormItem>
              <FormLabel>Ambiente AFIP</FormLabel>
              <Select onValueChange={field.onChange} value={field.value} disabled={readOnly}>
                <FormControl>
                  <SelectTrigger>
                    <SelectValue />
                  </SelectTrigger>
                </FormControl>
                <SelectContent>
                  {(["homologacion", "produccion"] as Ambiente[]).map((v) => (
                    <SelectItem key={v} value={v}>
                      {AMBIENTE_LABELS[v].label}
                    </SelectItem>
                  ))}
                </SelectContent>
              </Select>
              <FormDescription>
                Usá Homologación para pruebas. Cambiá a Producción solo cuando tengás el certificado homologado.
              </FormDescription>
              <FormMessage />
            </FormItem>
          )}
        />

        </fieldset>

        {saveError && (
          <Alert variant="destructive">
            <AlertDescription>{saveError}</AlertDescription>
          </Alert>
        )}

        {saveOk && (
          <Alert>
            <AlertDescription className="text-green-500">
              Perfil fiscal guardado correctamente.
            </AlertDescription>
          </Alert>
        )}

        {!readOnly && (
          <Button
            type="submit"
            disabled={upsert.isPending}
            className="self-start"
          >
            {upsert.isPending ? "Guardando..." : profile ? "Actualizar perfil" : "Guardar perfil"}
          </Button>
        )}
      </form>
    </Form>
  )
}

// ── IssuerPrintDataSection (factura-fiscal-imprimible) ─────────────────────────
// Datos del emisor que exige la factura impresa (RG 1415). Formulario propio
// para mandar SÓLO lo que el usuario tocó: el backend es tri-estado (ausente =
// conservar, null = borrar), así que un campo que no se tocó nunca pisa lo
// guardado. cuit/iva/ambiente viajan del perfil porque el endpoint los exige.

function toIssuerFormValues(profile: FiscalProfile | null): IssuerPrintFormValues {
  return {
    razon_social:        profile?.razonSocial ?? "",
    nombre_fantasia:     profile?.nombreFantasia ?? "",
    domicilio_comercial: profile?.domicilioComercial ?? "",
    iibb_numero:         profile?.iibbNumero ?? "",
    inicio_actividades:  profile?.inicioActividades ?? "",
  }
}

export function IssuerPrintDataSection({ readOnly = false }: { readOnly?: boolean }) {
  const { profile, isLoading } = useFiscalProfile()
  const upsert = useUpsertFiscalProfile()
  const [saveError, setSaveError] = useState<string | null>(null)
  const [saveOk, setSaveOk] = useState(false)

  const form = useForm<IssuerPrintFormValues>({
    resolver: zodResolver(issuerPrintSchema),
    defaultValues: toIssuerFormValues(profile),
    values: profile ? toIssuerFormValues(profile) : undefined,
  })

  const missing = missingIssuerPrintFields(profile)
  const disabled = readOnly || !profile || isLoading

  async function onSubmit(values: IssuerPrintFormValues) {
    if (!profile) return
    setSaveError(null)
    setSaveOk(false)
    const dirty = form.formState.dirtyFields
    const payload: FiscalProfileInput = {
      cuit:          profile.cuit,
      iva_condition: profile.ivaCondition,
      ambiente:      profile.ambiente,
    }
    for (const key of ISSUER_PRINT_KEYS) {
      if (dirty[key]) payload[key] = values[key].trim() || null
    }
    try {
      await upsert.mutateAsync(payload)
      setSaveOk(true)
      setTimeout(() => setSaveOk(false), 3000)
    } catch (err: unknown) {
      setSaveError(err instanceof Error ? err.message : "Error al guardar los datos para imprimir.")
    }
  }

  return (
    <Form {...form}>
      {/* noValidate: `max` limita el selector de fecha, pero el mensaje lo da
          el schema (en castellano), no la validación nativa del navegador. */}
      <form noValidate onSubmit={form.handleSubmit(onSubmit)} className="flex flex-col gap-4">
        {!profile ? (
          !readOnly && <p className="text-sm text-muted-foreground">
            Guardá primero los datos fiscales (CUIT y condición IVA) para poder cargar estos datos.
          </p>
        ) : (
          missing.length > 0 && (
            <Alert>
              <AlertDescription>
                Para imprimir tus facturas falta completar {describeMissingIssuerFields(missing)}.
              </AlertDescription>
            </Alert>
          )
        )}

        <fieldset disabled={disabled} className="grid min-w-0 grid-cols-1 gap-4 sm:grid-cols-2">
          <FormField
            control={form.control}
            name="razon_social"
            render={({ field }) => (
              <FormItem className="sm:col-span-2">
                <FormLabel>Razón social</FormLabel>
                <FormControl>
                  <Input placeholder="Apellido y nombre o razón social, como figura en ARCA" {...field} />
                </FormControl>
                <FormMessage />
              </FormItem>
            )}
          />
          <FormField
            control={form.control}
            name="nombre_fantasia"
            render={({ field }) => (
              <FormItem className="sm:col-span-2">
                <FormLabel>Nombre de fantasía (opcional)</FormLabel>
                <FormControl>
                  <Input placeholder="El nombre de tu negocio" {...field} />
                </FormControl>
                <FormDescription>
                  Si lo cargás, va grande en la factura y la razón social debajo.
                </FormDescription>
                <FormMessage />
              </FormItem>
            )}
          />
          <FormField
            control={form.control}
            name="domicilio_comercial"
            render={({ field }) => (
              <FormItem className="sm:col-span-2">
                <FormLabel>Domicilio comercial</FormLabel>
                <FormControl>
                  <Input placeholder="Calle, número y localidad" {...field} />
                </FormControl>
                <FormMessage />
              </FormItem>
            )}
          />
          <FormField
            control={form.control}
            name="iibb_numero"
            render={({ field }) => (
              <FormItem>
                <FormLabel>Número de Ingresos Brutos</FormLabel>
                <FormControl>
                  <Input inputMode="numeric" placeholder="Ej. 0712345" {...field} />
                </FormControl>
                <FormDescription>
                  Si no tenés número, alcanza con la condición IIBB de Datos fiscales.
                </FormDescription>
                <FormMessage />
              </FormItem>
            )}
          />
          <FormField
            control={form.control}
            name="inicio_actividades"
            render={({ field }) => (
              <FormItem>
                <FormLabel>Inicio de actividades</FormLabel>
                <FormControl>
                  <Input type="date" max={argentinaToday()} {...field} />
                </FormControl>
                <FormMessage />
              </FormItem>
            )}
          />
        </fieldset>

        {saveError && (
          <Alert variant="destructive">
            <AlertDescription>{saveError}</AlertDescription>
          </Alert>
        )}

        {saveOk && (
          <p className="text-sm text-success" role="status">
            Datos para imprimir guardados.
          </p>
        )}

        {!readOnly && (
          <Button type="submit" disabled={disabled || upsert.isPending} className="self-start">
            {upsert.isPending ? "Guardando..." : "Guardar datos para imprimir"}
          </Button>
        )}
      </form>
    </Form>
  )
}

// ── DelegationSection (v22) ──────────────────────────────────────────────────
// Guía al usuario a autorizar a Aliadata como representante en ARCA.

function DelegationSection({ readOnly }: { readOnly: boolean }) {
  const { profile, isLoading } = useFiscalProfile()
  const upsert = useUpsertFiscalProfile()
  const [localError, setLocalError] = useState<string | null>(null)
  const [saving, setSaving] = useState(false)

  const isAuthorized = Boolean(profile?.delegacionAutorizada)
  const representanteCuit = profile?.platformRepresentanteCuit ?? null
  const isDisabled = readOnly || !profile || isLoading

  async function handleAttest(value: boolean) {
    if (!profile) return
    setSaving(true)
    setLocalError(null)
    try {
      await upsert.mutateAsync({
        cuit: profile.cuit,
        iva_condition: profile.ivaCondition,
        ambiente: profile.ambiente,
        iibb_condition: profile.iibbCondition ?? undefined,
        delegacion_autorizada: value,
      })
    } catch (err: unknown) {
      setLocalError(err instanceof Error ? err.message : "Error al guardar la autorización.")
    } finally {
      setSaving(false)
    }
  }

  return (
    <div className="flex flex-col gap-5">
      {/* Estado actual */}
      <div className="flex items-center gap-2">
        <span className="text-sm font-medium">Estado de la autorización</span>
        {isAuthorized
          ? <Badge variant="outline" className="bg-green-500/10 text-green-500 border-green-500/30 text-xs">Autorizado</Badge>
          : <Badge variant="outline" className="bg-yellow-500/10 text-yellow-600 border-yellow-500/30 text-xs">Pendiente</Badge>
        }
      </div>

      {/* Pasos del onboarding */}
      <div className="rounded-md border bg-muted/40 p-4 text-sm text-muted-foreground space-y-2">
        <p className="font-medium text-foreground">Cómo autorizar a Aliadata en ARCA:</p>
        <ol className="list-decimal list-inside space-y-1">
          <li>Ingresá a <strong>ARCA</strong> (arca.gob.ar) con tu CUIT y clave fiscal.</li>
          <li>Navegá a <strong>Administrador de Relaciones</strong>.</li>
          <li>Hacé clic en <strong>Agregar relación</strong>.</li>
          <li>Servicio: <strong>Facturación Electrónica (wsfe)</strong>.</li>
          <li>
            CUIT representante:{" "}
            {representanteCuit
              ? <code className="bg-muted rounded px-1 font-mono text-xs select-all">{representanteCuit}</code>
              : <span className="text-muted-foreground/60 italic">(no configurado — contactar soporte)</span>
            }
          </li>
          <li>Confirmá la relación con tu clave fiscal.</li>
        </ol>
      </div>

      {/* Atestación */}
      <div className="flex flex-col gap-2">
        {!readOnly && (
          <p className="text-xs text-muted-foreground">
            Una vez que completaste los pasos en ARCA, marcá la casilla para que Aliadata
            lo registre y habilite la facturación electrónica en tu cuenta.
          </p>
        )}
        <label className="flex items-center gap-2 cursor-pointer select-none">
          <input
            type="checkbox"
            disabled={isDisabled || saving}
            checked={isAuthorized}
            onChange={(e) => handleAttest(e.target.checked)}
            className="rounded border-border h-4 w-4 accent-primary"
          />
          <span className="text-sm">
            Ya autoricé a Aliadata (CUIT {representanteCuit ?? "—"}) como representante en ARCA
          </span>
        </label>
        {saving && <p className="text-xs text-muted-foreground">Guardando...</p>}
        {localError && <p className="text-xs text-destructive">{localError}</p>}
        {!readOnly && !profile && !isLoading && (
          <p className="text-xs text-muted-foreground/70">Guardá el perfil fiscal antes de configurar la autorización.</p>
        )}
      </div>

      {/* Qué pasa si el CAE falla por delegación no autorizada */}
      {!isAuthorized && (
        <div className="rounded-md border border-yellow-500/30 bg-yellow-500/5 p-3 text-xs text-yellow-700 dark:text-yellow-400">
          <strong>Sin autorización:</strong> si intentás emitir un comprobante, ARCA lo rechazará con un error de representante.
          El comprobante quedará en estado pendiente y lo podés reintentar después de autorizar.
        </div>
      )}
    </div>
  )
}


// ── PointsOfSaleSection ───────────────────────────────────────────────────────

/**
 * Lista + alta + desactivación de puntos de venta.
 * punto-venta-seleccion (5.1/5.2): badge "Predeterminado" y acciones para
 * marcarlo / quitarlo (el predeterminado es el que el diálogo de facturación
 * trae marcado y el que usa la emisión si no se elige otro). Exportada para
 * testearla sin montar el resto de la configuración fiscal.
 */
export function PointsOfSaleSection({ readOnly = false }: { readOnly?: boolean }) {
  const { pointsOfSale, isLoading } = usePointsOfSale()
  const createPv = useCreatePointOfSale()
  const deactivatePv = useDeactivatePointOfSale()
  const setDefaultPv = useSetDefaultPointOfSale()
  const clearDefaultPv = useClearDefaultPointOfSale()
  const { profile } = useFiscalProfile()
  const [pvError, setPvError] = useState<string | null>(null)
  const [deactivateError, setDeactivateError] = useState<string | null>(null)
  const [defaultError, setDefaultError] = useState<string | null>(null)

  const pvForm = useForm<NewPvFormValues>({
    resolver: zodResolver(newPvSchema),
    defaultValues: { numero: "" as unknown as number },
  })

  async function onCreatePv(values: NewPvFormValues) {
    setPvError(null)
    try {
      await createPv.mutateAsync({ numero: values.numero })
      pvForm.reset()
    } catch (err: unknown) {
      const msg = err instanceof Error ? err.message : "Error al registrar el punto de venta."
      // fiscal-emision-segura (G9): este caso se resuelve ANTES de la heurística
      // de abajo — un CUIT puede contener "409" (p. ej. 20-40912345-6) y el
      // mensaje terminaría diciendo "ya existe", que es otra cosa.
      const fiscalMsg = translateFiscalConfigError(msg)
      if (fiscalMsg) {
        setPvError(fiscalMsg)
        return
      }
      setPvError(msg.includes("409") || msg.toLowerCase().includes("unique") || msg.toLowerCase().includes("duplicado")
        ? `El punto de venta número ${values.numero} ya existe.`
        : msg)
    }
  }

  async function handleSetDefault(pv: PointOfSale) {
    setDefaultError(null)
    try {
      await setDefaultPv.mutateAsync(pv.id)
    } catch (err: unknown) {
      setDefaultError(err instanceof Error ? err.message : "No se pudo marcar el punto de venta como predeterminado.")
    }
  }

  async function handleClearDefault() {
    setDefaultError(null)
    try {
      await clearDefaultPv.mutateAsync()
    } catch (err: unknown) {
      setDefaultError(err instanceof Error ? err.message : "No se pudo quitar el punto de venta predeterminado.")
    }
  }

  async function handleDeactivate(pv: PointOfSale) {
    setDeactivateError(null)
    try {
      await deactivatePv.mutateAsync(pv.id)
    } catch (err: unknown) {
      setDeactivateError(err instanceof Error ? err.message : "Error al desactivar el punto de venta.")
    }
  }

  if (isLoading) {
    return (
      <div className="flex flex-col gap-2">
        <Skeleton className="h-10 w-full" />
        <Skeleton className="h-10 w-full" />
      </div>
    )
  }

  const activePvs   = pointsOfSale.filter((p) => p.isActive)
  const inactivePvs = pointsOfSale.filter((p) => !p.isActive)
  const hasSeveral  = activePvs.length > 1
  const hasDefault  = activePvs.some((p) => p.isDefault)
  const defaultBusy = setDefaultPv.isPending || clearDefaultPv.isPending

  return (
    <div className="flex flex-col gap-4">
      {/* Puntos de venta activos */}
      {activePvs.length === 0 ? (
        <p className="text-sm text-muted-foreground">
          {readOnly
            ? "No hay puntos de venta activos."
            : "No hay puntos de venta activos. Agregá uno para poder emitir comprobantes."}
        </p>
      ) : (
        <div className="flex flex-col gap-2">
          {activePvs.map((pv) => {
            const label = formatPointOfSaleLabel(pv.numero)
            return (
              <div
                key={pv.id}
                data-testid={`pv-row-${pv.id}`}
                className="flex flex-wrap items-center justify-between gap-2 border border-border rounded-md px-3 py-2"
              >
                <div className="flex min-w-0 flex-wrap items-center gap-2">
                  <Building2 className="h-3.5 w-3.5 text-muted-foreground" />
                  <span className="text-sm font-medium tabular-nums">{label}</span>
                  {pv.isDefault && (
                    <Badge variant="secondary" className="text-xs">Predeterminado</Badge>
                  )}
                  {pv.branchId && (
                    <Badge variant="outline" className="text-xs text-muted-foreground">Sucursal asignada</Badge>
                  )}
                </div>
                {!readOnly && (
                  <div className="flex items-center gap-1">
                    {hasSeveral && (pv.isDefault ? (
                      <Button
                        variant="ghost"
                        size="sm"
                        className="h-7 gap-1.5 px-2 text-xs"
                        disabled={defaultBusy}
                        onClick={handleClearDefault}
                        aria-label={`Quitar ${label} como predeterminado`}
                      >
                        <StarOff className="h-3.5 w-3.5" />
                        Quitar predeterminado
                      </Button>
                    ) : (
                      <Button
                        variant="ghost"
                        size="sm"
                        className="h-7 gap-1.5 px-2 text-xs"
                        disabled={defaultBusy}
                        onClick={() => handleSetDefault(pv)}
                        aria-label={`Usar ${label} como predeterminado`}
                      >
                        <Star className="h-3.5 w-3.5" />
                        Usar como predeterminado
                      </Button>
                    ))}
                    <Button
                      variant="ghost"
                      size="sm"
                      className="text-destructive hover:text-destructive hover:bg-destructive/10 h-7 px-2"
                      disabled={deactivatePv.isPending}
                      onClick={() => handleDeactivate(pv)}
                      aria-label={`Desactivar ${label}`}
                    >
                      <Trash2 className="h-3.5 w-3.5" />
                    </Button>
                  </div>
                )}
              </div>
            )
          })}
        </div>
      )}

      {/* punto-venta-seleccion: explicar el predeterminado cuando hace falta */}
      {!readOnly && hasSeveral && !hasDefault && (
        <p className="text-xs text-muted-foreground">
          Tenés {activePvs.length} puntos de venta activos: al facturar elegís cuál usar. Si marcás uno como
          predeterminado, aparece elegido de entrada y es el que se usa si no elegís otro al facturar.
        </p>
      )}

      {defaultError && (
        <Alert variant="destructive">
          <AlertDescription className="text-xs">{defaultError}</AlertDescription>
        </Alert>
      )}

      {/* Inactivos (colapsados, solo count) */}
      {inactivePvs.length > 0 && (
        <p className="text-xs text-muted-foreground">
          {inactivePvs.length} punto{inactivePvs.length > 1 ? "s" : ""} de venta inactivo{inactivePvs.length > 1 ? "s" : ""}.
        </p>
      )}

      {deactivateError && (
        <Alert variant="destructive">
          <AlertDescription className="text-xs">{deactivateError}</AlertDescription>
        </Alert>
      )}

      {!readOnly && (
        <>
          <Separator />

          {/* Agregar nuevo PV */}
          <Form {...pvForm}>
            <form onSubmit={pvForm.handleSubmit(onCreatePv)} className="flex items-end gap-3">
              <FormField
                control={pvForm.control}
                name="numero"
                render={({ field }) => (
                  <FormItem className="flex-1">
                    <FormLabel>Registrar punto de venta</FormLabel>
                    <FormControl>
                      <Input
                        type="number"
                        min={1}
                        max={9999}
                        placeholder="Ej. 1"
                        {...field}
                        disabled={!profile}
                      />
                    </FormControl>
                    <FormDescription>
                      El alta del punto de venta se hace en ARCA (AFIP). Acá solo registrás el número que ya creaste allá.
                    </FormDescription>
                    <FormMessage />
                  </FormItem>
                )}
              />
              <Button
                type="submit"
                size="sm"
                disabled={createPv.isPending || !profile}
                className="mb-0"
              >
                <Plus className="h-3.5 w-3.5 mr-1" />
                {createPv.isPending ? "Registrando..." : "Registrar"}
              </Button>
            </form>
          </Form>

          {!profile && (
            <p className="text-xs text-muted-foreground/70">Guardá el perfil fiscal antes de crear puntos de venta.</p>
          )}
        </>
      )}

      {pvError && (
        <Alert variant="destructive">
          <AlertDescription className="text-xs">{pvError}</AlertDescription>
        </Alert>
      )}
    </div>
  )
}

// ── IvaFacturaASection (factura-a-b-responsable-inscripto, D9/D16) ────────────

const FACTURA_A_LABELS: Record<FacturaAModalidad, string> = {
  sin_leyenda:        "Sin leyenda",
  pago_cbu_informada: "Con leyenda «Pago en CBU informada»",
  sujeta_a_retencion: "«Operación sujeta a retención»",
}

const RECONFIRM_FACTURA_A = "Ya resolví el trámite: volver a emitir Factura A"

/** Qué le impide hoy emitir una Factura A, o null. */
function facturaABlock(profile: FiscalProfile, readOnly: boolean): string | null {
  if (!profile.facturaAModalidad)
    return readOnly
      ? "Todavía no se puede emitir Factura A: falta declarar cuál habilitó ARCA. La Factura B sale igual."
      : "Todavía no podés emitir Factura A: indicá cuál te habilitó ARCA. La Factura B sale igual."
  if (profile.facturaAModalidad !== "sin_leyenda")
    return "Tenés habilitada una Factura A que la app todavía no emite. La Factura B sale igual."
  if (profile.facturaAHabilitacionPendiente) {
    const pending = "ARCA indicó que tu habilitación de comprobantes está pendiente y frenamos las Facturas A nuevas."
    return readOnly ? pending : `${pending} Resolvé primero el trámite en ARCA y después tocá «${RECONFIRM_FACTURA_A}».`
  }
  return null
}

export function IvaFacturaASection({ readOnly = false }: { readOnly?: boolean }) {
  const { profile } = useFiscalProfile()
  const upsert = useUpsertFiscalProfile()
  const [rate, setRate] = useState<string | null>(null)
  const [modalidad, setModalidad] = useState<FacturaAModalidad | null>(null)
  const [saveError, setSaveError] = useState<string | null>(null)
  const [saveOk, setSaveOk] = useState(false)
  const [sending, setSending] = useState<"save" | "reconfirm" | null>(null)

  if (!profile) return null

  const selectedRate = rate ?? normalizeIvaRate(profile.ivaRateDefault)
  const selectedModalidad = modalidad ?? profile.facturaAModalidad
  const block = facturaABlock(profile, readOnly)

  // Sólo la modalidad que el usuario cambió: mandarla renueva la confirmación en
  // el servidor, y guardar la alícuota no puede levantar el bloqueo por la 10234.
  const changedModalidad = modalidad && modalidad !== profile.facturaAModalidad ? modalidad : null
  const habilitationPending =
    profile.facturaAModalidad === "sin_leyenda" && profile.facturaAHabilitacionPendiente

  async function submit(
    action: "save" | "reconfirm",
    changes: { iva_rate_default?: string; factura_a_modalidad?: FacturaAModalidad },
  ) {
    if (!profile) return
    setSaveError(null)
    setSaveOk(false)
    setSending(action)
    try {
      await upsert.mutateAsync({
        cuit: profile.cuit,
        iva_condition: profile.ivaCondition,
        ambiente: profile.ambiente,
        ...changes,
      })
      setSaveOk(true)
    } catch (err: unknown) {
      setSaveError(err instanceof Error ? err.message : "Error al guardar.")
    } finally {
      setSending(null)
    }
  }

  const busy = sending !== null || upsert.isPending

  return (
    <div className="flex flex-col gap-4">
      {block && (
        <div role="alert" className="rounded-md border border-warning/25 bg-warning/10 p-3 text-sm text-foreground">
          <p>{block}</p>
          {!readOnly && habilitationPending && (
            <Button
              type="button"
              variant="outline"
              size="sm"
              className="mt-2 h-auto whitespace-normal py-1.5 text-left"
              disabled={busy}
              onClick={() => void submit("reconfirm", { factura_a_modalidad: "sin_leyenda" })}
            >
              {sending === "reconfirm" ? "Enviando..." : RECONFIRM_FACTURA_A}
            </Button>
          )}
        </div>
      )}

      <div className="flex flex-col gap-2">
        <Label htmlFor="iva-rate-default">Alícuota por defecto</Label>
        <Select value={selectedRate} onValueChange={(v) => { setRate(v); setSaveOk(false) }} disabled={readOnly}>
          <SelectTrigger id="iva-rate-default">
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            {ivaRateChoices(selectedRate).map((v) => (
              <SelectItem key={v} value={v}>{formatIvaRate(v)}</SelectItem>
            ))}
          </SelectContent>
        </Select>
        <p className="text-xs text-muted-foreground">
          La usan los productos sin alícuota propia y las líneas de servicio. Tus precios se toman con el IVA incluido.
        </p>
      </div>

      <div className="flex flex-col gap-2">
        <Label htmlFor="factura-a-modalidad">Factura A habilitada por ARCA</Label>
        <Select
          value={selectedModalidad ?? ""}
          disabled={readOnly}
          onValueChange={(v) => { setModalidad(v as FacturaAModalidad); setSaveOk(false) }}
        >
          <SelectTrigger id="factura-a-modalidad">
            <SelectValue placeholder="Elegí una opción" />
          </SelectTrigger>
          <SelectContent>
            {(Object.keys(FACTURA_A_LABELS) as FacturaAModalidad[]).map((v) => (
              <SelectItem key={v} value={v}>{FACTURA_A_LABELS[v]}</SelectItem>
            ))}
          </SelectContent>
        </Select>
        <p className="text-xs text-muted-foreground">
          La ves en ARCA, en el trámite de habilitación de comprobantes. Hoy sólo se emite la Factura A sin leyenda.
        </p>
      </div>

      {saveError && (
        <Alert variant="destructive">
          <AlertDescription>{saveError}</AlertDescription>
        </Alert>
      )}
      {saveOk && <p role="status" className="text-sm text-success">Guardado.</p>}

      {!readOnly && (
        <Button
          type="button"
          className="self-start"
          disabled={busy}
          onClick={() =>
            void submit("save", {
              iva_rate_default: selectedRate,
              ...(changedModalidad ? { factura_a_modalidad: changedModalidad } : {}),
            })
          }
        >
          {sending === "save" ? "Guardando..." : "Guardar IVA y Factura A"}
        </Button>
      )}
    </div>
  )
}

// ── FiscalSettings (contenido reutilizable) ────────────────────────────────────

export function FiscalSettings() {
  const { profile } = useFiscalProfile()
  const readOnly = !useCanConfigureFiscal()

  return (
    <div className="flex flex-col gap-6">
      {readOnly && (
        <Alert>
          <Lock className="h-4 w-4" aria-hidden="true" />
          <AlertDescription>
            Sólo el dueño o un administrador pueden cambiar la configuración fiscal.
          </AlertDescription>
        </Alert>
      )}

      {/* Ambiente badge */}
      {profile && (
        <div className="flex items-center gap-2">
          <span className="text-xs text-muted-foreground">Ambiente actual:</span>
          <Badge
            variant="outline"
            className={`text-xs ${AMBIENTE_LABELS[profile.ambiente].color}`}
          >
            {AMBIENTE_LABELS[profile.ambiente].label}
          </Badge>
        </div>
      )}

      {/* Perfil fiscal */}
      <Card>
        <CardHeader>
          <CardTitle className="text-base">Datos fiscales</CardTitle>
          <CardDescription>
            CUIT del emisor, condición IVA y ambiente de facturación.
          </CardDescription>
        </CardHeader>
        <CardContent>
          <FiscalProfileForm readOnly={readOnly} />
        </CardContent>
      </Card>

      {/* factura-a-b-responsable-inscripto: sólo para Responsables Inscriptos */}
      {profile?.ivaCondition === "responsable_inscripto" && (
        <Card>
          <CardHeader>
            <CardTitle className="text-base">IVA y Factura A</CardTitle>
            <CardDescription>Con qué alícuota se factura y qué Factura A podés emitir.</CardDescription>
          </CardHeader>
          <CardContent>
            <IvaFacturaASection readOnly={readOnly} />
          </CardContent>
        </Card>
      )}

      {/* factura-fiscal-imprimible (D7): datos del emisor para la factura impresa */}
      <Card>
        <CardHeader>
          <CardTitle className="text-base">Datos para imprimir la factura</CardTitle>
          <CardDescription>
            Razón social, domicilio comercial, Ingresos Brutos e inicio de actividades: van en el
            encabezado de tus facturas. No hacen falta para facturar, sólo para imprimirlas.
          </CardDescription>
        </CardHeader>
        <CardContent>
          <IssuerPrintDataSection readOnly={readOnly} />
        </CardContent>
      </Card>

      {/* Autorización ARCA (v22) */}
      <Card>
        <CardHeader>
          <CardTitle className="text-base">Autorización para facturar</CardTitle>
          <CardDescription>
            Para emitir comprobantes electrónicos, autorizá a Aliadata en ARCA como representante.
          </CardDescription>
        </CardHeader>
        <CardContent>
          <DelegationSection readOnly={readOnly} />
        </CardContent>
      </Card>

      {/* Puntos de venta */}
      <Card>
        <CardHeader>
          <CardTitle className="text-base">Puntos de venta</CardTitle>
          <CardDescription>
            Cada punto de venta tiene su propia numeración ante ARCA.
            Si tenés más de uno activo, lo elegís al facturar; el predeterminado aparece elegido de entrada.
          </CardDescription>
        </CardHeader>
        <CardContent>
          <PointsOfSaleSection readOnly={readOnly} />
        </CardContent>
      </Card>
    </div>
  )
}
