/**
 * factura-a-b-responsable-inscripto (8.9 / 8.10) — pasada visual de las
 * superficies de la Factura A y B en 1280 / 375 × claro / oscuro, con chequeo
 * de desborde horizontal, foco al título y manejo por teclado.
 */
import { test, expect, type Page } from "@playwright/test"
import path from "node:path"

const DIR = process.env.FACTURA_AB_SHOT_DIR ?? path.join("test-results", "factura-ab")
const SIZES = [
  { width: 1280, height: 900 },
  { width: 375, height: 740 },
]
const THEMES = ["claro", "oscuro"] as const

async function open(page: Page, caso: string, theme: (typeof THEMES)[number]) {
  await page.goto(`/dev-harness/facturar-venta?ri=${caso}&theme=${theme === "oscuro" ? "dark" : "light"}`)
  await page.getByTestId("harness-title").waitFor()
}

async function noHorizontalOverflow(page: Page) {
  const overflow = await page.evaluate(() => {
    const dialog = document.querySelector('[role="dialog"]')
    const targets = [document.documentElement, ...(dialog ? [dialog, ...dialog.querySelectorAll("div")] : [])]
    return targets.filter((el) => el.scrollWidth > el.clientWidth + 1 && getComputedStyle(el).overflowX !== "visible")
      .map((el) => el.className.toString().slice(0, 60))
  })
  expect(overflow).toEqual([])
}

async function shot(page: Page, name: string, width: number, theme: string, fullPage = false) {
  await page.waitForTimeout(400)
  await page.screenshot({ path: path.join(DIR, `${name}-${width}-${theme}.png`), fullPage })
}

const DIALOGS: Array<[string, string, string]> = [
  ["a", "dialogo-factura-a", "Factura A"],
  ["b", "dialogo-factura-b-dos-alicuotas", "Factura B"],
  ["bloqueada", "dialogo-bloqueada", "Factura A"],
  ["sin-cliente", "dialogo-sin-cliente", "Factura B"],
  ["cargando", "dialogo-cargando", "Facturar venta"],
  ["error", "dialogo-error", "Facturar venta"],
  ["cerrada", "dialogo-produccion-cerrada", "Facturar venta"],
]

for (const size of SIZES) {
  for (const theme of THEMES) {
    test.describe(`${size.width} ${theme}`, () => {
      test.use({ viewport: size })

      for (const [caso, name, heading] of DIALOGS) {
        test(name, async ({ page }) => {
          await open(page, caso, theme)
          const button = page.getByRole("button", { name: /Emitir comprobante AFIP/ })
          await expect(button).toBeEnabled()
          await button.focus()
          await page.keyboard.press("Enter")
          const title = page.getByRole("dialog").getByRole("heading", { level: 2, name: heading })
          await expect(title).toBeFocused()
          if (caso === "error") await page.getByRole("button", { name: "Reintentar" }).waitFor()
          await noHorizontalOverflow(page)
          // El pie queda a la vista aunque el contenido tenga scroll.
          await expect(page.getByRole("button", { name: "Cancelar" })).toBeInViewport()
          await shot(page, name, size.width, theme)
          if (caso === "b") {
            await page.getByRole("dialog").getByText("Punto de venta").scrollIntoViewIfNeeded()
            await shot(page, `${name}-final`, size.width, theme)
          }
          await page.keyboard.press("Escape")
          await expect(page.getByRole("dialog")).toHaveCount(0)
        })
      }

      test("completar el cliente desde el bloqueo", async ({ page }) => {
        await open(page, "bloqueada", theme)
        await page.getByRole("button", { name: /Emitir comprobante AFIP/ }).click()
        await page.getByRole("button", { name: "Completar datos del cliente" }).click()
        await page.getByRole("heading", { name: "Datos del cliente" }).waitFor()
        await expect(page.getByLabel("Nombre")).toHaveValue("Distribuidora Inventada")
        await page.getByLabel("Domicilio fiscal").scrollIntoViewIfNeeded()
        await shot(page, "dialogo-datos-del-cliente", size.width, theme)
      })

      for (const [caso, name, ready] of [
        ["observaciones", "comprobante-observaciones", "Ir a la configuración fiscal"],
        ["cliente", "formulario-cliente", "Domicilio fiscal"],
        ["producto", "formulario-producto", "Alícuota de IVA"],
        ["config", "configuracion-iva-factura-a", "IVA y Factura A"],
      ]) {
        test(name, async ({ page }) => {
          await open(page, caso, theme)
          await page.getByText(ready).first().waitFor()
          await noHorizontalOverflow(page)
          if (caso === "producto") await page.getByText(ready).first().scrollIntoViewIfNeeded()
          if (caso === "config") {
            // La sección entera a la vista: el aviso de bloqueo, su confirmación y «Guardar».
            await page.getByText(ready).first().evaluate((el) => el.scrollIntoView({ block: "start" }))
            await expect(page.getByRole("button", { name: /Ya resolví el trámite/ })).toBeInViewport()
            await noHorizontalOverflow(page)
          }
          await shot(page, name, size.width, theme, caso === "observaciones" || caso === "cliente")
        })
      }

      test("CUIT inexistente (10238): corregir el cliente desde la alerta", async ({ page }) => {
        await open(page, "observaciones", theme)
        const fix = page.getByRole("button", { name: "Corregir el CUIT del cliente" })
        await fix.scrollIntoViewIfNeeded()
        await expect(page.getByRole("link", { name: "Ir a Clientes" })).toHaveAttribute("href", "/clientes")
        await noHorizontalOverflow(page)
        await shot(page, "comprobante-10238", size.width, theme, true)
        await fix.click()
        await page.getByRole("heading", { name: "Datos del cliente" }).waitFor()
        await expect(page.getByLabel("Nombre")).toHaveValue("Distribuidora Inventada")
        await noHorizontalOverflow(page)
        await shot(page, "dialogo-corregir-cuit", size.width, theme)
      })

      for (const [caso, name] of [["ordenes", "entrada-ventas-ordenes"], ["conversion", "entrada-conversion"]]) {
        test(name, async ({ page }) => {
          await open(page, caso, theme)
          const emit = page.getByRole("button", { name: /Emitir comprobante AFIP/ }).filter({ visible: true }).first()
          await expect(emit).toBeEnabled()
          await emit.click()
          await expect(page.getByRole("dialog").getByRole("heading", { level: 2, name: "Factura A" })).toBeVisible()
          await noHorizontalOverflow(page)
          await shot(page, name, size.width, theme)
        })
      }

      test("entrada /ventas: Facturar → Emitir comprobante → vista previa", async ({ page }) => {
        await open(page, "ventas", theme)
        // La fila se abre y recién ahí está la acción (mismo camino que facturar-venta-visual).
        await page.getByText("Libro de cocina").filter({ visible: true }).first().click()
        await page.getByRole("button", { name: "Facturar esta venta en AFIP" }).filter({ visible: true }).first().click()
        const emit = page.getByRole("button", { name: /Emitir comprobante AFIP/ }).filter({ visible: true }).first()
        await expect(emit).toBeEnabled()
        await emit.click()
        await expect(page.getByRole("dialog").getByRole("heading", { level: 2, name: "Factura A" })).toBeVisible()
        await shot(page, "entrada-ventas", size.width, theme)
      })
    })
  }
}

// ── receptor-cuit-padron-arca (Entrega A) — freno por CUIT observado ──────────

const ASK_OWNER = "Si el CUIT es correcto, pedile al dueño o a un administrador que lo confirme."

/** Abre «Facturar» con el teclado y devuelve el diálogo. */
async function emitByKeyboard(page: Page) {
  const button = page.getByRole("button", { name: /Emitir comprobante AFIP/ })
  await expect(button).toBeEnabled()
  await button.focus()
  await page.keyboard.press("Enter")
  return page.getByRole("dialog")
}

for (const size of SIZES) {
  for (const theme of THEMES) {
    test.describe(`freno por CUIT ${size.width} ${theme}`, () => {
      test.use({ viewport: size })

      for (const [caso, name] of [["observado", "freno-vista-previa"], ["c-observado", "freno-factura-c"]]) {
        test(`${name}: dueño`, async ({ page }) => {
          await open(page, `${caso}&rol=owner`, theme)
          const dialog = await emitByKeyboard(page)
          const title = dialog.getByRole("heading", { level: 2 })
          await expect(title).toBeFocused()
          await expect(dialog.getByRole("button", { name: "Corregir el CUIT del cliente" })).toBeVisible()
          await noHorizontalOverflow(page)
          await shot(page, name, size.width, theme)

          await dialog.getByRole("button", { name: "El CUIT es correcto" }).focus()
          await page.keyboard.press("Enter")
          const confirm = dialog.getByRole("button", { name: "Confirmar que es correcto" })
          await expect(dialog.getByText("vas a tener que anular también la próxima factura")).toBeVisible()
          await confirm.scrollIntoViewIfNeeded()
          await noHorizontalOverflow(page)
          await shot(page, `${name}-confirmar`, size.width, theme)

          await confirm.focus()
          await page.keyboard.press("Enter")
          if (caso === "observado") {
            await expect(dialog.getByRole("button", { name: "Emitir Factura A" })).toBeEnabled()
          } else {
            await expect(page.getByRole("dialog")).toHaveCount(0)
          }
        })

        test(`${name}: vendedor`, async ({ page }) => {
          await open(page, `${caso}&rol=seller`, theme)
          const dialog = await emitByKeyboard(page)
          await expect(dialog.getByText(ASK_OWNER)).toBeVisible()
          await expect(dialog.getByRole("button", { name: "El CUIT es correcto" })).toHaveCount(0)
          await noHorizontalOverflow(page)
          await shot(page, `${name}-vendedor`, size.width, theme)
          await page.keyboard.press("Escape")
          await expect(page.getByRole("dialog")).toHaveCount(0)
        })
      }

      test("freno-factura-c: corregir el CUIT del cliente", async ({ page }) => {
        await open(page, "c-observado&rol=owner", theme)
        const dialog = await emitByKeyboard(page)
        await dialog.getByRole("button", { name: "Corregir el CUIT del cliente" }).click()
        await page.getByRole("heading", { name: "Datos del cliente" }).waitFor()
        await expect(page.getByLabel("Nombre")).toHaveValue("Distribuidora Inventada")
        await noHorizontalOverflow(page)
        await shot(page, "freno-factura-c-corregir", size.width, theme)
      })
    })
  }
}

// El diálogo de la Factura C desde las tres entradas reales: se queda abierto
// (en /ventas la fila no se desmonta ni se colapsa al tocar adentro).
for (const size of SIZES) {
  test.describe(`freno Factura C por entrada ${size.width}`, () => {
    test.use({ viewport: size })

    for (const caso of ["ventas", "ordenes", "conversion"]) {
      test(caso, async ({ page }) => {
        await open(page, `${caso}&freno=c&rol=owner`, "claro")
        if (caso === "ventas") {
          await page.getByText("Libro de cocina").filter({ visible: true }).first().click()
          await page.getByRole("button", { name: "Facturar esta venta en AFIP" }).filter({ visible: true }).first().click()
        }
        const emit = page.getByRole("button", { name: /Emitir comprobante AFIP/ }).filter({ visible: true }).first()
        await expect(emit).toBeEnabled()
        await emit.click()

        const dialog = page.getByRole("dialog", { name: "No se puede facturar todavía" })
        await expect(dialog).toBeVisible()
        await dialog.getByRole("button", { name: "El CUIT es correcto" }).click()
        await dialog.getByRole("button", { name: "Volver" }).click()
        await expect(dialog).toBeVisible()
        await noHorizontalOverflow(page)
        await shot(page, `freno-factura-c-entrada-${caso}`, size.width, "claro")
        await dialog.getByRole("button", { name: "Cerrar" }).first().click()
        await expect(page.getByRole("dialog")).toHaveCount(0)
        await expect(emit).toBeVisible()
      })
    }
  })
}
