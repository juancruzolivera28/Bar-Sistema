// Tests del calculo de descuento por efectivo (el espejo que usa el preview
// del modal de pago). Corre con el test runner que ya trae Node, sin instalar
// nada:
//
//   node --test scripts/descuentoEfectivo.test.mjs
//
// Los valores esperados estan escritos A MANO, no calculados con la misma
// formula que se esta testeando.
//
// El calculo VERDADERO vive en el SQL: para verificarlo de punta a punta
// contra la base esta supabase/descuento_efectivo_verificacion.sql, que corre
// estos mismos casos con los mismos numeros.

import test from 'node:test'
import assert from 'node:assert/strict'
import { calcularDescuentoEfectivo, esSoloEfectivo } from '../src/descuentoEfectivo.js'

// El porcentaje real vive solo en la funcion SQL descuento_efectivo_pct; aca
// se pasa como dato de entrada, igual que lo recibe el modal.
const PCT = 10

test('100% efectivo: 10000 -> descuento 1000, se cobra 9000', () => {
  const r = calcularDescuentoEfectivo({
    totalLista: 10000,
    metodoPago: [{ metodo: 'efectivo', monto: 10000 }],
    pct: PCT
  })
  assert.equal(r.aplica, true)
  assert.equal(r.descuento, 1000)
  assert.equal(r.totalCobrado, 9000)
})

test('100% tarjeta: sin descuento', () => {
  const r = calcularDescuentoEfectivo({
    totalLista: 10000,
    metodoPago: [{ metodo: 'tarjeta', monto: 10000 }],
    pct: PCT
  })
  assert.equal(r.aplica, false)
  assert.equal(r.descuento, 0)
  assert.equal(r.totalCobrado, 10000)
})

test('100% transferencia: sin descuento', () => {
  const r = calcularDescuentoEfectivo({
    totalLista: 10000,
    metodoPago: [{ metodo: 'transferencia', monto: 10000 }],
    pct: PCT
  })
  assert.equal(r.aplica, false)
  assert.equal(r.descuento, 0)
  assert.equal(r.totalCobrado, 10000)
})

test('mixto efectivo + tarjeta: sin descuento, ni sobre la parte en efectivo', () => {
  const r = calcularDescuentoEfectivo({
    totalLista: 10000,
    metodoPago: [
      { metodo: 'efectivo', monto: 5000 },
      { metodo: 'tarjeta', monto: 5000 }
    ],
    pct: PCT
  })
  assert.equal(r.aplica, false)
  assert.equal(r.descuento, 0)
  assert.equal(r.totalCobrado, 10000)
})

test('mixto de dos pagos en efectivo: son dos metodos, no hay descuento', () => {
  const r = calcularDescuentoEfectivo({
    totalLista: 10000,
    metodoPago: [
      { metodo: 'efectivo', monto: 6000 },
      { metodo: 'efectivo', monto: 4000 }
    ],
    pct: PCT
  })
  assert.equal(r.aplica, false)
  assert.equal(r.descuento, 0)
  assert.equal(r.totalCobrado, 10000)
})

test('total de lista impar: 10005 * 10 / 100 = 1000.5 -> round 1001, se cobra 9004', () => {
  const r = calcularDescuentoEfectivo({
    totalLista: 10005,
    metodoPago: [{ metodo: 'efectivo', monto: 10005 }],
    pct: PCT
  })
  assert.equal(r.descuento, 1001)
  assert.equal(r.totalCobrado, 9004)
})

test('otro total impar: 3335 * 10 / 100 = 333.5 -> round 334, se cobra 3001', () => {
  const r = calcularDescuentoEfectivo({
    totalLista: 3335,
    metodoPago: [{ metodo: 'efectivo', monto: 3335 }],
    pct: PCT
  })
  assert.equal(r.descuento, 334)
  assert.equal(r.totalCobrado, 3001)
})

test('total impar que redondea para abajo: 3334 * 10 / 100 = 333.4 -> round 333', () => {
  const r = calcularDescuentoEfectivo({
    totalLista: 3334,
    metodoPago: [{ metodo: 'efectivo', monto: 3334 }],
    pct: PCT
  })
  assert.equal(r.descuento, 333)
  assert.equal(r.totalCobrado, 3001)
})

test('restaurante excluido (pct 0): sin descuento aunque sea todo efectivo', () => {
  const r = calcularDescuentoEfectivo({
    totalLista: 10000,
    metodoPago: [{ metodo: 'efectivo', monto: 10000 }],
    pct: 0
  })
  assert.equal(r.aplica, false)
  assert.equal(r.descuento, 0)
  assert.equal(r.totalCobrado, 10000)
})

test('pct desconocido (no se pudo leer del servidor): sin descuento', () => {
  for (const pct of [null, undefined, NaN, '']) {
    const r = calcularDescuentoEfectivo({
      totalLista: 10000,
      metodoPago: [{ metodo: 'efectivo', monto: 10000 }],
      pct
    })
    assert.equal(r.aplica, false, `pct ${String(pct)} no deberia aplicar descuento`)
    assert.equal(r.descuento, 0)
    assert.equal(r.totalCobrado, 10000)
  }
})

test('metodo con mayusculas y espacios: " Efectivo " cuenta como efectivo', () => {
  const r = calcularDescuentoEfectivo({
    totalLista: 10000,
    metodoPago: [{ metodo: ' Efectivo ', monto: 10000 }],
    pct: PCT
  })
  assert.equal(r.aplica, true)
  assert.equal(r.descuento, 1000)
  assert.equal(r.totalCobrado, 9000)
})

test('metodo_pago vacio o invalido: sin descuento y sin explotar', () => {
  for (const metodoPago of [[], null, undefined, 'efectivo', [{}], [{ metodo: null }]]) {
    const r = calcularDescuentoEfectivo({ totalLista: 10000, metodoPago, pct: PCT })
    assert.equal(r.aplica, false, `metodoPago ${JSON.stringify(metodoPago)} no deberia aplicar`)
    assert.equal(r.descuento, 0)
    assert.equal(r.totalCobrado, 10000)
  }
})

test('total invalido o cero: sin descuento', () => {
  for (const totalLista of [0, null, undefined, NaN, -100]) {
    const r = calcularDescuentoEfectivo({
      totalLista,
      metodoPago: [{ metodo: 'efectivo', monto: 0 }],
      pct: PCT
    })
    assert.equal(r.aplica, false, `total ${String(totalLista)} no deberia aplicar`)
    assert.equal(r.descuento, 0)
  }
})

test('el monto informado en metodo_pago no influye en el calculo', () => {
  // El servidor ignora el monto del cliente; el espejo tambien se guia solo
  // por el total de lista, asi que un monto falsificado no cambia el preview.
  const r = calcularDescuentoEfectivo({
    totalLista: 10000,
    metodoPago: [{ metodo: 'efectivo', monto: 1 }],
    pct: PCT
  })
  assert.equal(r.descuento, 1000)
  assert.equal(r.totalCobrado, 9000)
})

test('esSoloEfectivo distingue bien los casos de borde', () => {
  assert.equal(esSoloEfectivo([{ metodo: 'efectivo' }]), true)
  assert.equal(esSoloEfectivo([{ metodo: 'EFECTIVO' }]), true)
  assert.equal(esSoloEfectivo([{ metodo: 'efectivo2' }]), false)
  assert.equal(esSoloEfectivo([{ metodo: 'tarjeta' }]), false)
  assert.equal(esSoloEfectivo([{ metodo: 'efectivo' }, { metodo: 'efectivo' }]), false)
  assert.equal(esSoloEfectivo([]), false)
  assert.equal(esSoloEfectivo(null), false)
})

test('invariante: total_lista - descuento siempre da el total cobrado', () => {
  for (let lista = 1; lista <= 20000; lista += 7) {
    const r = calcularDescuentoEfectivo({
      totalLista: lista,
      metodoPago: [{ metodo: 'efectivo', monto: lista }],
      pct: PCT
    })
    assert.equal(lista - r.descuento, r.totalCobrado)
    // El descuento nunca puede dejar el total en negativo ni superar la cuenta.
    assert.ok(r.descuento >= 0 && r.descuento < lista, `descuento fuera de rango con lista=${lista}`)
  }
})
