/**
 * rechazo-arca-libera-numero (8.6) — el motivo de un rechazo en 1280 / 375 ×
 * claro / oscuro: sin desborde horizontal, contraste AA del aviso y del rótulo,
 * y «Corregir el CUIT» / «Volver a facturar» alcanzables por teclado.
 * Capturas en `RECHAZO_ARCA_SHOT_DIR` (por defecto `test-results/rechazo-arca`).
 */
import { test, expect, type Page } from "@playwright/test"
import path from "node:path"

const DIR = process.env.RECHAZO_ARCA_SHOT_DIR ?? path.join("test-results", "rechazo-arca")
const SIZES = [
  { width: 1280, height: 900 },
  { width: 375, height: 740 },
]
const THEMES = ["claro", "oscuro"] as const
const VIEWS = ["ventas", "ordenes", "quote", "note", "pagos"] as const
const ID: Record<(typeof VIEWS)[number], string> = {
  ventas: "x", ordenes: "x", quote: "q-venta", note: "dn-1", pagos: "x",
}

/** `/admin/pagos` exige un administrador: sesión y perfil sintéticos, por red. */
async function adminSession(page: Page) {
  await page.route("**/api/auth/token", (route) =>
    route.fulfill({
      json: {
        access_token: "harness", expires_at: 4102444800,
        user: { id: "00000000-0000-0000-0000-000000000001", email: "admin@test.local", name: "Admin" },
      },
    }),
  )
  await page.route("**/rest/v1/**", (route) => {
    const url = route.request().url()
    if (url.includes("/rpc/rpc_my_accounts")) return route.fulfill({ json: [] })
    if (url.includes("/profiles")) return route.fulfill({ json: { id: "u", role: "admin", name: "Admin" } })
    return route.fulfill({ json: [] })
  })
}

/** Contraste WCAG del texto contra los fondos compuestos de sus antecesores. */
async function contrast(page: Page, selector: string): Promise<number[]> {
  return page.locator(selector).evaluateAll((elements) => {
    const canvas = document.createElement("canvas")
    canvas.width = canvas.height = 1
    const ctx = canvas.getContext("2d", { willReadFrequently: true })!
    const paint = (colors: string[]) => {
      ctx.clearRect(0, 0, 1, 1)
      for (const color of colors) {
        ctx.fillStyle = color
        ctx.fillRect(0, 0, 1, 1)
      }
      return [...ctx.getImageData(0, 0, 1, 1).data].slice(0, 3)
    }
    const luminance = (rgb: number[]) => {
      const [r, g, b] = rgb.map((v) => {
        const c = v / 255
        return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4
      })
      return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
    return elements.map((element) => {
      const backgrounds: string[] = []
      for (let node: Element | null = element; node; node = node.parentElement) {
        backgrounds.unshift(getComputedStyle(node).backgroundColor)
      }
      backgrounds.unshift("#ffffff")
      const back = luminance(paint(backgrounds))
      const front = luminance(paint([...backgrounds, getComputedStyle(element).color]))
      return (Math.max(back, front) + 0.05) / (Math.min(back, front) + 0.05)
    })
  })
}

for (const size of SIZES) {
  for (const theme of THEMES) {
    test.describe(`${size.width} ${theme}`, () => {
      test.use({ viewport: size })

      for (const view of VIEWS) {
        test(view, async ({ page }) => {
          if (view === "pagos") await adminSession(page)
          const dark = theme === "oscuro" ? "dark" : "light"
          await page.goto(`/dev-harness/rechazo-arca/${ID[view]}?view=${view}&theme=${dark}`)
          await page.getByTestId("harness-rechazo-arca").waitFor({ timeout: 200_000 })
          if (view === "ventas") {
            await page.getByText("Libro de cocina").filter({ visible: true }).first().click()
          }
          const alert = page.getByRole("alert").filter({ hasText: "No se emitió nada" }).first()
          await alert.waitFor()
          await alert.scrollIntoViewIfNeeded()
          await page.waitForTimeout(500)
          await page.screenshot({ path: path.join(DIR, `${view}-${size.width}-${theme}.png`), fullPage: true })

          // Los avisos no desbordan: ni el documento ni el propio aviso.
          const overflow = await page.evaluate(() => {
            const targets = [document.documentElement, ...document.querySelectorAll('[role="alert"]')]
            return targets.filter((el) => el.clientWidth > 0 && el.scrollWidth > el.clientWidth + 1).length
          })
          if (view !== "pagos") expect(overflow).toBe(0)

          const ratios = await contrast(page, '[role="alert"] span.break-words')
          console.log(`[contraste] ${view} ${size.width} ${theme} aviso`, ratios.map((r) => r.toFixed(2)).join(" "))
          for (const ratio of ratios) expect(ratio).toBeGreaterThanOrEqual(4.5)
          if (view !== "pagos") {
            const badge = await contrast(page, 'div.text-destructive:has-text("Rechazado por ARCA")')
            console.log(`[contraste] ${view} ${size.width} ${theme} rótulo`, badge.map((r) => r.toFixed(2)).join(" "))
            for (const ratio of badge) expect(ratio).toBeGreaterThanOrEqual(4.5)
          }

          if (view === "pagos") {
            await expect(page.getByRole("button", { name: /Enviar al ARCA|Volver a facturar|Corregir/ })).toHaveCount(0)
            return
          }
          const fix = page.getByRole("button", { name: "Corregir el CUIT del cliente" }).filter({ visible: true }).first()
          await fix.focus()
          await page.keyboard.press("Enter")
          const dialog = page.getByRole("dialog")
          await expect(dialog).toContainText("después volvé a facturar")
          await expect(dialog.getByLabel("Nombre")).toHaveValue("Distribuidora Inventada")
          await page.screenshot({ path: path.join(DIR, `${view}-dialogo-${size.width}-${theme}.png`) })
          await page.keyboard.press("Escape")
          await expect(dialog).toHaveCount(0)
          await expect(fix).toBeFocused()

          if (view === "ordenes" || view === "ventas") {
            const again = page.getByRole("button", { name: "Volver a facturar esta venta en AFIP" }).filter({ visible: true }).first()
            await again.focus()
            await expect(again).toBeFocused()
            await expect(again).toContainText("Volver a facturar")
          }
        })
      }
    })
  }
}
