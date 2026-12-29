/**
 * Código del producto en las líneas de un documento comercial (presupuesto,
 * remito): el `sku_snapshot` congelado al emitir. Distingue variantes que se
 * llaman igual que su padre («MARCO PF/ABRIR» 2216-03 / 2216-05).
 *
 * La columna «Código» sólo se muestra si alguna línea lo tiene; es la misma
 * regla que aplica el PDF (`backend/services/commercial_documents/pdf.py`).
 */

interface LineWithCode {
  sku_snapshot: string | null
}

/** El código de la línea, sin espacios; `null` si no tiene o está en blanco. */
export function lineCode(line: LineWithCode): string | null {
  return line.sku_snapshot?.trim() || null
}

/** `true` si al menos una línea tiene código (entonces va la columna). */
export function hasLineCodes(lines: readonly LineWithCode[]): boolean {
  return lines.some((line) => lineCode(line) !== null)
}
