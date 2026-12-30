# Mutaciones (tarea 3.11): cada control se quita por separado de la migración, se aplica y se corre el gate.

| Mutación | Resultado | Primer fallo del gate |
|---|---|---|
| D14 cierre de producción en pending_cae | CAZADA | GATE FACTURA-AB (7) directa factura_a sqlstate (receptor_invalid_for_type: la Factura A exige CUIT y un cliente Responsable Inscripto o monotr |
| D14 cierre de producción en el plan | CAZADA | GATE FACTURA-AB (7) vista previa sqlstate (sin error): esperaba [P0401], obtuve [<null>] |
| D7 catálogo de tipos | CAZADA | GATE FACTURA-AB (6) tipo desconocido (mono) sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 emisor contra tipo | CAZADA | GATE FACTURA-AB (6) RI con C: el mensaje no nombra invalid_comprobante_for_issuer: iva_breakdown_invalid: falta el desglose con alicuotas y li |
| D7 A exige DocTipo 80 | CAZADA | GATE FACTURA-AB (6) A con DocTipo 96 sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 A exige CUIT de 11 | CAZADA | GATE FACTURA-AB (6) A con CUIT corto sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 A exige RI o monotributista | CAZADA | GATE FACTURA-AB (6) A sin cliente sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 B rechaza RI y monotributista | CAZADA | GATE FACTURA-AB (6) B a RI sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 A: modalidad y 10234 en pending_cae | CAZADA | GATE FACTURA-AB (6) A directa sin modalidad sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 desglose exigido | CAZADA | GATE FACTURA-AB (3) POS con factura_b directa sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 alícuota conocida | CAZADA | GATE FACTURA-AB (6) id desconocido sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 alícuota repetida | CAZADA | GATE FACTURA-AB (6) alícuota repetida sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 base e importe positivos | CAZADA | GATE FACTURA-AB (6) base cero sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 importe coherente | CAZADA | GATE FACTURA-AB (6) importe incoherente sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 líneas suman su alícuota | CAZADA | GATE FACTURA-AB (6) líneas no suman sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 suma de bases = neto | CAZADA | GATE FACTURA-AB (6) no suma el neto sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 neto + IVA = total | CAZADA | GATE FACTURA-AB (6) no suma el total sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D7 iva_alicuota_id | CAZADA | GATE FACTURA-AB (6) alic_id que no es el suyo sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D5 neto por diferencia (redondeo independiente) | CAZADA | GATE FACTURA-AB (4) 100 al 21: esperaba [82.64/17.36/100.00], obtuve [82.65/17.35/100.00] |
| D5 reparto del residuo entre líneas | CAZADA | iva_breakdown_invalid: las líneas al 21 % no suman su alícuota |
| D5 resto mayor (orden del reparto) | CAZADA | GATE FACTURA-AB (4) residuo: líneas en el orden del detalle: esperaba [1.74,1.74,1.73], obtuve [1.73,1.74,1.74] |
| D7 línea con neto o IVA negativo | CAZADA | GATE FACTURA-AB (6) línea con neto negativo sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D16 observaciones al autorizar | CAZADA | GATE FACTURA-AB (11) lista con el CAE: esperaba [authorized/70000000000003/t], obtuve [authorized/70000000000003/] |
| D16 observaciones en la colisión | CAZADA | GATE FACTURA-AB (11) colisión conserva CAE y observaciones: esperaba [pending_cae/70000000000006/t], obtuve [pending_cae/70000000000006/] |
| D16 bloqueo por 10234 | CAZADA | GATE FACTURA-AB (11) A bloqueada sqlstate (sin error): esperaba [P0422], obtuve [<null>] |
| D9 modalidad sin declarar | CAZADA | GATE FACTURA-AB (5) modalidad sin declarar sqlstate (sin error): esperaba [P0422], obtuve [<null>] |

restaurada: gate rc=0; mutaciones=26; sobreviven=0
