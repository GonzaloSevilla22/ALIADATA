/**
 * fiscal-config-rol-guard (6.6) — «Facturar» como vendedor y como depósito en
 * `/ventas`, `/ventas/ordenes` y el panel «Venta registrada», en 1280 / 375 ×
 * claro / oscuro. Arnés: `/dev-harness/facturar-venta?ri=…&rol=…`.
 */
import { test, expect, type Page } from "@playwright/test"
import path from "node:path"

const DIR = process.env.FISCAL_EMISION_SHOT_DIR ?? path.join("test-results", "fiscal-emision-rol")
const SIZES = [
  { width: 1280, height: 900 },
  { width: 375, height: 740 },
]
const THEMES = ["claro", "oscuro"] as const
const ROLES = [
  { rol: "seller", name: "vendedor", invoices: true },
  { rol: "stock", name: "deposito", invoices: false },
] as const

async function open(page: Page, caso: string, rol: string, theme: (typeof THEMES)[number]) {
  await page.goto(`/dev-harness/facturar-venta?ri=${caso}&rol=${rol}&theme=${theme === "oscuro" ? "dark" : "light"}`)
  await page.getByTestId("harness-title").waitFor()
}

async function shot(page: Page, file: string) {
  const overflow = await page.evaluate(
    () => document.documentElement.scrollWidth - document.documentElement.clientWidth,
  )
  expect(overflow).toBeLessThanOrEqual(1)
  await page.waitForTimeout(400)
  await page.screenshot({ path: path.join(DIR, file), fullPage: true })
}

for (const size of SIZES) {
  for (const theme of THEMES) {
    test.describe(`${size.width} ${theme}`, () => {
      test.use({ viewport: size })

      for (const { rol, name, invoices } of ROLES) {
        const suffix = `${name}-${size.width}-${theme}.png`
        const emit = (page: Page) => page.getByRole("button", { name: /Emitir comprobante AFIP/ })

        test(`/ventas como ${name}`, async ({ page }) => {
          await open(page, "ventas", rol, theme)
          // La fila se renderiza dos veces (móvil y escritorio): sólo la visible.
          await page.getByText("Libro de cocina").filter({ visible: true }).first().click()
          await page.getByText("Historial de cambios").or(page.getByRole("button", { name: /Comprobante/ }))
            .filter({ visible: true }).first().waitFor()
          await expect(page.getByRole("button", { name: "Facturar esta venta en AFIP" }).filter({ visible: true }))
            .toHaveCount(invoices ? 1 : 0)
          await shot(page, `ventas-${suffix}`)
        })

        test(`/ventas/ordenes como ${name}`, async ({ page }) => {
          await open(page, "ordenes", rol, theme)
          await page.getByRole("link", { name: /so-h/ }).waitFor()
          await expect(page.getByText(invoices ? "Ventas confirmadas — facturá con un clic" : "Ventas confirmadas", { exact: true })).toBeVisible()
          if (invoices) await expect(emit(page)).toBeVisible()
          else await expect(emit(page)).toHaveCount(0)
          await shot(page, `ordenes-${suffix}`)
        })

        test(`panel «Venta registrada» como ${name}`, async ({ page }) => {
          await open(page, "conversion", rol, theme)
          await page.getByRole("heading", { name: "Venta registrada" }).waitFor()
          if (invoices) await expect(emit(page)).toBeEnabled()
          else await expect(emit(page)).toHaveCount(0)
          await expect(page.getByRole("link", { name: "Ver en Ventas" })).toBeVisible()
          await shot(page, `venta-registrada-${suffix}`)
        })
      }
    })
  }
}
