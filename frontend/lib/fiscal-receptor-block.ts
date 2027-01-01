/**
 * receptor-cuit-padron-arca — el freno por CUIT del receptor. Los códigos son
 * los de `_fiscal_receptor_block`: llegan como bloqueo de la vista previa
 * (Factura A/B) o como rechazo de la emisión (Factura C).
 */
export const RECEPTOR_BLOCK_MESSAGES = {
  client_cuit_observed: "ARCA avisó que el CUIT de este cliente no existe.",
  client_cuit_not_in_padron: "ARCA informa que el CUIT de este cliente no existe.",
} as const

export type ReceptorBlockCode = keyof typeof RECEPTOR_BLOCK_MESSAGES

export function isReceptorBlockCode(code: string | undefined): code is ReceptorBlockCode {
  return !!code && Object.prototype.hasOwnProperty.call(RECEPTOR_BLOCK_MESSAGES, code)
}
