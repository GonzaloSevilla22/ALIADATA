/**
 * factura-a-b-responsable-inscripto — alícuotas e importes de IVA.
 *
 * El backend los manda como TEXTO decimal ("1128.10", "10.50"). Acá se formatean
 * sin pasarlos por `parseFloat`: no se suman ni se comparan en el cliente, y el
 * IVA que se confirma (`expected.iva_amount`) viaja tal cual llegó.
 */

/** Las alícuotas que ofrece la pantalla (design D3). 2,5 y 5 sólo se cargan por API. */
export const IVA_RATE_OPTIONS = ["10.5", "21", "27"] as const

/** "21.00" → "21"; "10.50" → "10.5". */
export function normalizeIvaRate(rate: string): string {
  return rate.includes(".") ? rate.replace(/0+$/, "").replace(/\.$/, "") : rate
}

/** "10.50" → "10,5%". */
export function formatIvaRate(rate: string): string {
  return `${normalizeIvaRate(rate).replace(".", ",")}%`
}

/** Las opciones de la pantalla más la vigente si vino de otro lado, ordenadas. */
export function ivaRateChoices(current?: string | null): string[] {
  const choices: string[] = [...IVA_RATE_OPTIONS]
  const value = current ? normalizeIvaRate(current) : null
  if (value && !choices.includes(value)) choices.push(value)
  return choices.sort((a, b) => Number(a) - Number(b))
}

/** "-1128.1" → "-$ 1.128,10", dígito por dígito (sin pérdida de precisión). */
export function formatDecimalMoney(amount: string): string {
  const negative = amount.startsWith("-")
  const [integer, fraction = ""] = (negative ? amount.slice(1) : amount).split(".")
  const grouped = integer.replace(/\B(?=(\d{3})+(?!\d))/g, ".")
  return `${negative ? "-" : ""}$ ${grouped},${fraction.padEnd(2, "0")}`
}
