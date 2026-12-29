/**
 * presupuesto-a-remito (tarea 6.10) — pasada visual (desktop y 375 px, claro y oscuro) del detalle del presupuesto,
 * el diálogo «Pasar a remito», el listado y el remito, vía /dev-harness/presupuesto-remito (páginas REALES).
 *
 * Fija además lo que jsdom no ve: el documento no desborda, las acciones entran en el viewport, el foco queda dentro
 * del diálogo y Escape lo cierra devolviéndolo a «Remito».
 */
import { test, expect, type Page } from '@playwright/test'
import { mkdirSync } from 'node:fs'

const SHOT_DIR =
  process.env.PRESUPUESTO_REMITO_SHOT_DIR ?? '../openspec/changes/presupuesto-a-remito/evidence/visual'

const VIEWPORTS = [
  { name: 'desktop-1366', width: 1366, height: 900 },
  { name: 'mobile-375', width: 375, height: 900 },
] as const
const THEMES = ['light', 'dark'] as const

test.beforeAll(() => {
  mkdirSync(SHOT_DIR, { recursive: true })
})

async function sinDesborde(page: Page) {
  const overflow = await page.evaluate(
    () => document.documentElement.scrollWidth - document.documentElement.clientWidth,
  )
  expect(overflow, 'el documento no debe desbordar horizontalmente').toBeLessThanOrEqual(1)
}

for (const vp of VIEWPORTS) {
  for (const theme of THEMES) {
    test.describe(`${vp.name} · ${theme}`, () => {
      test.use({ viewport: { width: vp.width, height: vp.height } })
      const shot = (page: Page, name: string) =>
        page.screenshot({ path: `${SHOT_DIR}/${name}-${vp.name}-${theme}.png`, fullPage: true, animations: 'disabled' })
      const open = async (page: Page, id: string, view = 'quote') => {
        await page.goto(`/dev-harness/presupuesto-remito/${id}?theme=${theme}&view=${view}`)
        await expect(page.getByTestId('harness-presupuesto-remito').getByRole('heading').first()).toBeVisible({
          timeout: 150_000,
        })
      }

      test('detalle abierto y diálogo «Pasar a remito»', async ({ page }) => {
        await open(page, 'q-abierto')
        const button = page.getByRole('button', { name: 'Remito', exact: true })
        await expect(button).toBeInViewport()
        await sinDesborde(page)
        await shot(page, '01-detalle-abierto')

        await button.press('Enter')
        const dialog = page.getByRole('dialog', { name: 'Pasar a remito' })
        await expect(dialog).toBeVisible()
        await expect(dialog.getByText('Al emitir, se descuenta del stock de Casa central.')).toBeVisible()
        await expect(dialog.getByLabel(/domicilio de entrega/i)).toHaveValue('San Martín 100, Mendoza')
        for (let i = 0; i < 8; i++) {
          await page.keyboard.press('Tab')
          expect(await dialog.evaluate((el) => el.contains(document.activeElement))).toBe(true)
        }
        await sinDesborde(page)
        await shot(page, '02-dialogo')

        await page.keyboard.press('Escape')
        await expect(dialog).toBeHidden()
        await expect(button).toBeFocused()

        await button.click()
        await dialog.getByRole('button', { name: 'Emitir remito' }).click()
        await expect(dialog.getByRole('link', { name: 'Ver remito' })).toBeVisible()
        await shot(page, '03-dialogo-emitido')
      })

      test('servicio, con remito y convertido', async ({ page }) => {
        await open(page, 'q-servicio')
        await expect(page.getByRole('button', { name: 'Remito', exact: true })).toBeDisabled()
        await sinDesborde(page)
        await shot(page, '04-detalle-servicio')

        await open(page, 'q-remito')
        await expect(page.getByRole('region', { name: 'Remito generado' })).toBeVisible()
        await sinDesborde(page)
        await shot(page, '05-detalle-con-remito')

        await open(page, 'q-venta')
        await expect(page.getByRole('region', { name: 'Venta generada' })).toBeVisible()
        await sinDesborde(page)
        await shot(page, '06-detalle-venta')
      })

      test('listado y remito con su anulación', async ({ page }) => {
        await open(page, 'x', 'list')
        await expect(page.getByRole('button', { name: 'Con remito' })).toBeVisible()
        await sinDesborde(page)
        await shot(page, '07-listado')

        await open(page, 'dn-1', 'note')
        await expect(page.getByRole('link', { name: /desde presupuesto p-00000012/i })).toBeVisible()
        await sinDesborde(page)
        await shot(page, '08-remito')

        await page.getByRole('button', { name: /anular/i }).first().click()
        await expect(page.getByRole('status', { name: 'Presupuesto de origen' })).toBeVisible()
        await sinDesborde(page)
        await shot(page, '09-remito-anular')
      })
    })
  }
}
