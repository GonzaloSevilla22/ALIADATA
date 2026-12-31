/**
 * fiscal-config-rol-guard (3.5) — Configuración → AFIP como dueño y como vendedor
 * en 1280 / 375 × claro / oscuro, y el aviso de la vista previa de la factura
 * para quien no configura. Arnés: `/dev-harness/facturar-venta?ri=…&rol=…`.
 */
import { test, expect, type Page } from "@playwright/test"
import path from "node:path"

const DIR = process.env.FISCAL_ROL_SHOT_DIR ?? path.join("test-results", "fiscal-config-rol")
const SIZES = [
  { width: 1280, height: 900 },
  { width: 375, height: 740 },
]
const THEMES = ["claro", "oscuro"] as const
const NOTICE = "Sólo el dueño o un administrador pueden cambiar la configuración fiscal."
const ASK_OWNER = "Pedile al dueño o a un administrador que complete la configuración fiscal."

async function open(page: Page, caso: string, rol: string, theme: (typeof THEMES)[number]) {
  await page.goto(`/dev-harness/facturar-venta?ri=${caso}&rol=${rol}&theme=${theme === "oscuro" ? "dark" : "light"}`)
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

for (const size of SIZES) {
  for (const theme of THEMES) {
    test.describe(`${size.width} ${theme}`, () => {
      test.use({ viewport: size })

      for (const [rol, name] of [["owner", "duenio"], ["seller", "vendedor"]]) {
        test(`configuración fiscal como ${name}`, async ({ page }) => {
          await open(page, "config", rol, theme)
          await page.getByText("PV 0001").waitFor()
          await expect(page.getByLabel("CUIT del emisor")).toHaveValue("30000000007")

          if (rol === "seller") {
            await expect(page.getByText(NOTICE)).toBeVisible()
            await expect(page.getByLabel("CUIT del emisor")).toBeDisabled()
            await expect(page.getByRole("checkbox")).toBeDisabled()
            await expect(page.getByRole("button", { name: /Guardar|Actualizar|Registrar|Desactivar|predeterminado|Ya resolví/ })).toHaveCount(0)
          } else {
            await expect(page.getByText(NOTICE)).toHaveCount(0)
            await expect(page.getByLabel("CUIT del emisor")).toBeEnabled()
            await expect(page.getByRole("button", { name: "Actualizar perfil" })).toBeVisible()
          }
          await noHorizontalOverflow(page)
          await page.waitForTimeout(400)
          await page.screenshot({ path: path.join(DIR, `config-${name}-${size.width}-${theme}.png`), fullPage: true })
        })
      }

      test("aviso de la vista previa para quien no configura", async ({ page }) => {
        await open(page, "bloqueada", "seller", theme)
        await page.getByRole("button", { name: /Emitir comprobante AFIP/ }).click()
        const dialog = page.getByRole("dialog")
        await dialog.getByText(ASK_OWNER).waitFor()
        await expect(dialog.getByRole("link", { name: "Ver configuración fiscal" })).toBeVisible()
        await noHorizontalOverflow(page)
        await dialog.getByText(ASK_OWNER).scrollIntoViewIfNeeded()
        await page.waitForTimeout(400)
        await page.screenshot({ path: path.join(DIR, `aviso-emision-vendedor-${size.width}-${theme}.png`) })
      })
    })
  }
}
