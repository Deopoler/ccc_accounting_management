// 이벤트 가등록: 제약, 금액 규칙(Flutter 와 공유하는 표), 상태 전이, 되돌리기, 수동/자동 입금 확인, 권한, 요약.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { before, beforeEach, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';

import { asUser, campusId, createCampus, createDb, createUser } from './helpers.mjs';

const here = dirname(fileURLToPath(import.meta.url));
const caseTable = JSON.parse(
  await readFile(join(here, '..', '..', 'test', 'fixtures', 'event_amount_cases.json'), 'utf8'),
);

const HASH = 'a'.repeat(64);

async function assertDenied(promise) {
  await assert.rejects(promise, (e) => e.code === '42501' || /permission denied/.test(e.message));
}
async function assertRaises(promise, pattern) {
  await assert.rejects(promise, (e) => e.code === 'P0001' && pattern.test(e.message));
}
async function assertStale(promise) {
  await assert.rejects(promise, (e) => e.code === 'P0009');
}

// 기본 이벤트: 전체 100000, 가등록 30000, 할인 10000 (할인 총액 90000, 잔금 60000), 가등록 마감 10/2, 완등록 마감 10/31.
const PREREG = { amount: 100000, prereg: 30000, discount: 10000, end: '2026-10-02', due: '2026-10-31' };

/** 테스트마다 새 DB 와 헬퍼를 만든다. */
function setup() {
  const ctx = {};
  const t = {
    ctx,
    async init() {
      const db = await createDb();
      Object.assign(ctx, {
        db,
        kaist: await campusId(db, 'kaist'),
        admin: await createUser(db, { studentId: '20200001', name: '관리자', role: 'campus_admin' }),
        hong: await createUser(db, { studentId: '20240001', name: '홍길동' }),
        kim: await createUser(db, { studentId: '20240002', name: '김철수' }),
      });
    },
    async event({ title = 'MT', amount = 100000, prereg = null, discount = null, end = null, due = '2026-10-31', campus } = {}) {
      const { rows } = await ctx.db.query(
        `insert into public.events (campus_id, title, amount, due_date, prereg_amount, prereg_discount, prereg_end_date)
         values ($1, $2, $3, $4, $5, $6, $7) returning id`,
        [campus ?? ctx.kaist, title, amount, due, prereg, discount, end],
      );
      return rows[0].id;
    },
    preregEvent(title = 'MT') {
      return t.event({ title, amount: PREREG.amount, prereg: PREREG.prereg, discount: PREREG.discount, end: PREREG.end, due: PREREG.due });
    },
    async payment(eventId, userId, override = null) {
      const { rows } = await ctx.db.query(
        `insert into public.event_payments (event_id, user_id, amount_override) values ($1, $2, $3) returning id`,
        [eventId, userId, override],
      );
      return rows[0].id;
    },
    async row(paymentId) {
      const { rows } = await ctx.db.query('select * from public.event_payments where id = $1', [paymentId]);
      return rows[0];
    },
    async deposit({ name = '홍길동', amount, at, receivedAt = at, campus, status = 'unmatched' }) {
      const { rows } = await ctx.db.query(
        `insert into public.bank_deposits
           (campus_id, dedupe_key, raw_hash, bank_code, status, depositor_name, amount, deposited_at, received_at)
         values ($1, $2, $3, 'toss', $4, $5, $6, $7, $8) returning id`,
        [campus ?? ctx.kaist, `dk-${Math.random()}`, HASH, status, name, amount, at, receivedAt],
      );
      return rows[0].id;
    },
    async dep(id) {
      const { rows } = await ctx.db.query(
        'select status, match_reason, candidate_snapshot from public.bank_deposits where id = $1',
        [id],
      );
      return rows[0];
    },
    async match(depositId) {
      const { rows } = await ctx.db.query('select private.match_and_confirm_deposit($1) as r', [depositId]);
      return rows[0].r;
    },
    rpc: (sql, params) => asUser(ctx.db, ctx.admin, sql, params),
    cash: (paymentId, state, type) =>
      t.rpc('select public.admin_set_event_payment_paid($1, $2, $3)', [paymentId, state, type]),
    undo: (paymentId, state) =>
      t.rpc('select public.admin_undo_event_payment_paid($1, $2)', [paymentId, state]),
    link: (depositId, paymentId, allow = false) =>
      t.rpc('select public.admin_link_deposit_to_event($1, $2, $3)', [depositId, paymentId, allow]),
    undoDeposit: (depositId) => t.rpc('select public.admin_undo_deposit($1)', [depositId]),
  };
  return t;
}

// KST(UTC+9) 기준 시각을 ISO 로 만든다.
const kst = (s) => `${s}+09:00`;

describe('가등록 금액 규칙 표 (Flutter test/event_test.dart 와 같은 표)', () => {
  const t = setup();
  before(() => t.init());

  for (const c of caseTable.cases) {
    test(c.name, async () => {
      const spec = caseTable.events[c.event];
      const eventId = await t.event({
        amount: spec.amount,
        prereg: spec.preregAmount ?? null,
        discount: spec.preregDiscount ?? null,
        end: spec.preregEndDate ?? null,
        due: spec.dueDate,
      });
      const paymentId = await t.payment(eventId, t.ctx.hong, c.override);
      if (c.state === 'prereg_paid') {
        await t.ctx.db.query(
          'update public.event_payments set prereg_paid_at = now(), prereg_paid_amount = $2 where id = $1',
          [paymentId, c.preregPaidAmount ?? spec.preregAmount],
        );
      } else if (c.state === 'full_paid') {
        await t.ctx.db.query(
          `update public.event_payments set is_paid = true,
             prereg_paid_at = case when $2 then now() end,
             prereg_paid_amount = case when $2 then $3::int end
           where id = $1`,
          [paymentId, c.preregSlot, c.preregPaidAmount ?? spec.preregAmount ?? null],
        );
      }
      const { rows } = await t.ctx.db.query(
        'select * from public.get_event_payment_amount($1, $2, $3::date, $4::int)',
        [eventId, paymentId, c.date, c.depositAmount],
      );
      assert.deepEqual(rows[0], {
        period: c.expect.period,
        payable_type: c.expect.payableType,
        expected_amount: c.expect.expectedAmount,
        remaining: c.expect.remaining,
      });
    });
  }
});

describe('가등록 설정 제약', () => {
  const t = setup();
  before(() => t.init());

  const insert = (amount, prereg, discount, end, due) => t.event({ amount, prereg, discount, end, due });

  test('유효한 설정은 저장된다', async () => {
    await insert(100000, 30000, 10000, '2026-10-02', '2026-10-31');
    await insert(100000, 30000, 0, '2026-10-02', '2026-10-31');
  });

  test('세 값은 모두 있거나 모두 없어야 한다', async () => {
    await assert.rejects(insert(100000, 30000, null, null, '2026-10-31'), /events_prereg_all_or_none/);
    await assert.rejects(insert(100000, null, 10000, null, '2026-10-31'), /events_prereg_all_or_none/);
    await assert.rejects(insert(100000, null, null, '2026-10-02', '2026-10-31'), /events_prereg_all_or_none/);
  });

  test('할인은 0 이상 전체 금액 미만, 가등록 입금액은 양수이면서 잔금이 남아야 한다', async () => {
    await assert.rejects(insert(100000, 30000, -1, '2026-10-02', '2026-10-31'), /events_prereg_discount/);
    await assert.rejects(insert(100000, 30000, 100000, '2026-10-02', '2026-10-31'), /events_prereg_(discount|amount)/);
    await assert.rejects(insert(100000, 0, 10000, '2026-10-02', '2026-10-31'), /events_prereg_amount/);
    await assert.rejects(insert(100000, -5, 10000, '2026-10-02', '2026-10-31'), /events_prereg_amount/);
    // 잔금(전체 - 할인 - 가등록)이 0 이면 거절, 1 이면 허용
    await assert.rejects(insert(100000, 90000, 10000, '2026-10-02', '2026-10-31'), /events_prereg_amount/);
    await insert(100000, 89999, 10000, '2026-10-02', '2026-10-31');
  });

  test('가등록 마감일은 완등록 마감일보다 앞서야 하고 마감일이 있어야 한다', async () => {
    await assert.rejects(insert(100000, 30000, 10000, '2026-10-31', '2026-10-31'), /events_prereg_end_before_due/);
    await assert.rejects(insert(100000, 30000, 10000, '2026-11-01', '2026-10-31'), /events_prereg_end_before_due/);
    await assert.rejects(insert(100000, 30000, 10000, '2026-10-02', null), /events_prereg_end_before_due/);
  });

  test('송금 행 제약: 가등록 금액은 시각과 함께, 합산 표시는 완납+가등록과 함께', async () => {
    const eventId = await t.preregEvent();
    const paymentId = await t.payment(eventId, t.ctx.hong);
    await assert.rejects(
      t.ctx.db.query('update public.event_payments set prereg_paid_at = now() where id = $1', [paymentId]),
      /event_payments_prereg_slot/,
    );
    await assert.rejects(
      t.ctx.db.query('update public.event_payments set paid_whole_total = true where id = $1', [paymentId]),
      /event_payments_whole_total/,
    );
  });
});

describe('입금 후 가등록 설정 변경 (막지 않는다)', () => {
  const t = setup();
  beforeEach(() => t.init());

  const turnOff = (eventId) =>
    asUser(t.ctx.db, t.ctx.admin,
      'update public.events set prereg_amount = null, prereg_discount = null, prereg_end_date = null where id = $1', [eventId]);
  const summary = async (eventId) =>
    (await t.ctx.db.query('select * from public.event_payment_summaries where event_id = $1', [eventId])).rows[0];

  test('가등록 입금 후 가등록 설정을 꺼도 오류 없이 저장되고 기록은 그대로다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.cash(id, 'none', 'prereg');
    assert.equal((await turnOff(eventId)).affectedRows, 1);

    const r = await t.row(id);
    assert.equal(r.payment_state, 'prereg_paid');
    assert.equal(r.prereg_paid_amount, 30000);

    // 금액 함수: 유형 full, 기대 금액 = 전체 금액, 남은 금액 = 전체 - 기록된 가등록 입금
    const { rows } = await t.ctx.db.query(
      `select * from public.get_event_payment_amount($1, $2, '2026-10-05'::date)`, [eventId, id]);
    assert.deepEqual(rows[0], { period: 'full', payable_type: 'full', expected_amount: 100000, remaining: 70000 });

    // 요약: 가등록 입금도 수금액에 포함, 기대액은 할인 없는 전체 금액
    const s = await summary(eventId);
    assert.equal(Number(s.collected_amount), 30000);
    assert.equal(Number(s.expected_amount), 100000);
    assert.equal(s.prereg_count, 1);
    assert.equal(Number(s.prereg_collected), 30000);
    assert.equal(s.paid_count, 0);
  });

  test('꺼진 이벤트의 가등록 입금 건: 현금 확인/수동 연결은 분명한 메시지로 거절, 자동 매칭 대상 아님', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.cash(id, 'none', 'prereg');
    await turnOff(eventId);

    for (const type of ['full', 'balance', 'prereg']) {
      await assertRaises(t.cash(id, 'prereg_paid', type), /가등록 설정이 꺼진 이벤트/);
    }
    const d = await t.deposit({ amount: 100000, at: kst('2026-10-05T10:00:00') });
    await assertRaises(t.link(d, id), /가등록 설정이 꺼진 이벤트/);
    await assertRaises(t.link(d, id, true), /가등록 설정이 꺼진 이벤트/);

    for (const amount of [100000, 70000]) {
      const dep = await t.deposit({ amount, at: kst('2026-10-05T10:00:00') });
      assert.equal(await t.match(dep), 'unmatched');
    }
    assert.equal((await t.row(id)).payment_state, 'prereg_paid');
  });

  test('꺼진 이벤트의 가등록 입금은 되돌릴 수 있다 (현금/입금 연결 모두)', async () => {
    const eventId = await t.preregEvent();
    const a = await t.payment(eventId, t.ctx.hong);
    const b = await t.payment(eventId, t.ctx.kim);
    await t.cash(a, 'none', 'prereg');
    const d = await t.deposit({ name: '김철수', amount: 30000, at: kst('2026-10-01T10:00:00') });
    await t.link(d, b);
    await turnOff(eventId);

    await t.undo(a, 'prereg_paid');
    assert.equal((await t.row(a)).payment_state, 'none');
    await t.undoDeposit(d);
    const r = await t.row(b);
    assert.equal(r.payment_state, 'none');
    assert.equal((await t.dep(d)).status, 'undone');
    const s = await summary(eventId);
    assert.equal(Number(s.collected_amount), 0);
    assert.equal(s.prereg_count, 0);
    // 이제 가등록 없는 이벤트로 정상 확인 가능
    await t.cash(a, 'none', 'full');
    assert.equal((await t.row(a)).paid_amount, 100000);
  });

  test('꺼진 이벤트의 완납 건은 기록 금액이 그대로이고 요약에 합산된다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.cash(id, 'none', 'prereg_and_balance');
    await turnOff(eventId);
    const r = await t.row(id);
    assert.equal(r.payment_state, 'full_paid');
    assert.equal(r.paid_amount, 90000);
    const s = await summary(eventId);
    assert.equal(Number(s.collected_amount), 90000);
    assert.equal(Number(s.collected_amount_v2), 90000);
    assert.equal(Number(s.expected_amount), 100000); // 할인 설정이 없으므로 차이 10000 이 드러난다
    await t.undo(id, 'full_paid');
    assert.equal((await t.row(id)).payment_state, 'none');
  });

  test('가등록 입금액을 입금 후 바꿔도 기록은 그대로이고 기대 잔금/요약 차이가 드러난다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.cash(id, 'none', 'prereg');
    const r1 = await asUser(t.ctx.db, t.ctx.admin, 'update public.events set prereg_amount = 40000 where id = $1', [eventId]);
    assert.equal(r1.affectedRows, 1);

    const r = await t.row(id);
    assert.equal(r.payment_state, 'prereg_paid');
    assert.equal(r.prereg_paid_amount, 30000); // 기록은 그대로

    // 남은 완등록금은 설정(40000)이 아니라 기록된 가등록 입금(30000) 기준: 90000 - 30000
    const { rows } = await t.ctx.db.query(
      `select * from public.get_event_payment_amount($1, $2, '2026-10-05'::date)`, [eventId, id]);
    assert.deepEqual(rows[0], { period: 'full', payable_type: 'balance', expected_amount: 60000, remaining: 60000 });
    const s = await summary(eventId);
    assert.equal(Number(s.prereg_collected), 30000);
    assert.equal(Number(s.collected_amount), 30000);
    assert.equal(Number(s.expected_amount), 90000);

    // 잔금 확인 시 총 납부액은 기록된 가등록 입금 + 잔금 = 할인 총액
    await t.cash(id, 'prereg_paid', 'balance');
    assert.equal((await t.row(id)).paid_amount, 90000);
    const s2 = await summary(eventId);
    assert.equal(Number(s2.collected_amount), 90000);
    assert.equal(Number(s2.expected_amount) - Number(s2.collected_amount), 0);
  });
});

describe('상태 전이와 현금 확인 RPC', () => {
  const t = setup();
  beforeEach(() => t.init());

  test('none -> prereg_paid -> full_paid (잔금), 기록 금액은 총 납부액', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);

    await t.cash(id, 'none', 'prereg');
    let r = await t.row(id);
    assert.equal(r.payment_state, 'prereg_paid');
    assert.equal(r.is_paid, false);
    assert.equal(r.prereg_paid_amount, 30000);
    assert.equal(r.paid_amount, null);
    assert.equal(r.prereg_confirmed_by, t.ctx.admin);
    assert.ok(r.prereg_paid_at instanceof Date);

    await t.cash(id, 'prereg_paid', 'balance');
    r = await t.row(id);
    assert.equal(r.payment_state, 'full_paid');
    assert.equal(r.is_paid, true);
    assert.equal(r.paid_amount, 90000);
    assert.equal(r.paid_whole_total, false);
    assert.equal(r.confirmed_by, t.ctx.admin);
  });

  test('none -> full_paid 합산(할인 총액)은 두 슬롯을 함께 채운다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.cash(id, 'none', 'prereg_and_balance');
    const r = await t.row(id);
    assert.equal(r.payment_state, 'full_paid');
    assert.equal(r.prereg_paid_amount, 30000);
    assert.equal(r.paid_amount, 90000);
    assert.equal(r.paid_whole_total, true);
  });

  test('none -> full_paid 전액(할인 없음)', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.cash(id, 'none', 'full');
    const r = await t.row(id);
    assert.equal(r.payment_state, 'full_paid');
    assert.equal(r.paid_amount, 100000);
    assert.equal(r.prereg_paid_at, null);
  });

  test('가등록이 없는 이벤트는 전액만 확인할 수 있다', async () => {
    const eventId = await t.event({ amount: 50000 });
    const id = await t.payment(eventId, t.ctx.hong);
    await assertRaises(t.cash(id, 'none', 'prereg'), /전액만/);
    await t.cash(id, 'none', 'full');
    const r = await t.row(id);
    assert.equal(r.paid_amount, 50000);
    assert.equal(r.paid_whole_total, false);
  });

  test('상태와 유형이 맞지 않거나 금액 설정이 비정상이면 거절한다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    await assertRaises(t.cash(id, 'none', 'balance'), /현재 상태/);
    await assertRaises(t.cash(id, 'none', 'bogus'), /유효하지 않은 송금 유형/);
    const low = await t.payment(eventId, t.ctx.kim, 40000); // 할인 총액 30000 = 가등록 입금액, 잔금 0
    await assertRaises(t.cash(low, 'none', 'prereg'), /가등록 설정보다 낮아/);
    await t.cash(low, 'none', 'full'); // 전액 확인은 가능
    assert.equal((await t.row(low)).paid_amount, 40000);
  });

  test('같은 상태로 두 번 확인하면 두 번째는 P0009 (CAS)', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.cash(id, 'none', 'prereg');
    await assertStale(t.cash(id, 'none', 'prereg'));
    await assertStale(t.cash(id, 'none', 'full'));
    assert.equal((await t.row(id)).payment_state, 'prereg_paid');
  });

  test('개인 금액: 가등록 입금액은 그대로, 잔금/합산은 개인 금액 기준', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong, 50000);
    await t.cash(id, 'none', 'prereg_and_balance');
    const r = await t.row(id);
    assert.equal(r.paid_amount, 40000);
    assert.equal(r.prereg_paid_amount, 30000);

    const id2 = await t.payment(eventId, t.ctx.kim, 50000);
    await t.cash(id2, 'none', 'prereg');
    await t.cash(id2, 'prereg_paid', 'balance');
    assert.equal((await t.row(id2)).paid_amount, 40000);
  });

  test('개인 금액 변경은 CAS 이고 음수는 거절된다, 입금 후 변경해도 기록 금액은 유지된다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.rpc('select public.admin_set_event_payment_override($1, null, 70000)', [id]);
    assert.equal((await t.row(id)).amount_override, 70000);
    await assertStale(t.rpc('select public.admin_set_event_payment_override($1, null, 60000)', [id]));
    await assertRaises(t.rpc('select public.admin_set_event_payment_override($1, 70000, -1)', [id]), /유효하지 않은 금액/);

    await t.cash(id, 'none', 'prereg');
    await t.cash(id, 'prereg_paid', 'balance');
    assert.equal((await t.row(id)).paid_amount, 60000); // 70000 - 10000
    await t.rpc('select public.admin_set_event_payment_override($1, 70000, 80000)', [id]);
    const r = await t.row(id);
    assert.equal(r.amount_override, 80000);
    assert.equal(r.paid_amount, 60000); // 기록된 금액은 그대로
    assert.equal(r.payment_state, 'full_paid');
  });

  test('이벤트 금액/할인을 입금 후 바꿔도 기록은 유지되고 요약에 차이가 드러난다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.cash(id, 'none', 'prereg');
    await t.cash(id, 'prereg_paid', 'balance');
    await asUser(t.ctx.db, t.ctx.admin,
      'update public.events set amount = 120000, prereg_discount = 20000 where id = $1', [eventId]);

    const r = await t.row(id);
    assert.equal(r.paid_amount, 90000);
    assert.equal(r.prereg_paid_amount, 30000);
    assert.equal(r.payment_state, 'full_paid');

    const { rows: [s] } = await t.ctx.db.query('select * from public.event_payment_summaries where event_id = $1', [eventId]);
    assert.equal(Number(s.collected_amount), 90000); // 기록된 납부액
    assert.equal(Number(s.expected_amount), 100000); // 바뀐 설정 기준(120000 - 20000)
    assert.equal(Number(s.expected_amount) - Number(s.collected_amount), 10000); // 차이
  });
});

describe('되돌리기', () => {
  const t = setup();
  beforeEach(() => t.init());

  test('가등록 현금 확인을 되돌린다 (prereg_paid -> none)', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    await t.cash(id, 'none', 'prereg');
    await t.undo(id, 'prereg_paid');
    const r = await t.row(id);
    assert.equal(r.payment_state, 'none');
    assert.equal(r.prereg_paid_at, null);
    assert.equal(r.prereg_paid_amount, null);
    assert.equal(r.prereg_confirmed_by, null);
  });

  test('잔금(별도 입금) 현금 확인을 되돌리면 prereg_paid 로 돌아가고 가등록은 유지된다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    await t.cash(id, 'none', 'prereg');
    await t.cash(id, 'prereg_paid', 'balance');
    await t.undo(id, 'full_paid');
    const r = await t.row(id);
    assert.equal(r.payment_state, 'prereg_paid');
    assert.equal(r.is_paid, false);
    assert.equal(r.paid_amount, null);
    assert.equal(r.paid_at, null);
    assert.equal(r.confirmed_by, null);
    assert.equal(r.prereg_paid_amount, 30000);
    assert.notEqual(r.prereg_paid_at, null);
  });

  test('합산 현금 확인을 되돌리면 두 슬롯과 합산 표시가 모두 해제된다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    await t.cash(id, 'none', 'prereg_and_balance');
    await t.undo(id, 'full_paid');
    const r = await t.row(id);
    assert.equal(r.payment_state, 'none');
    assert.equal(r.paid_whole_total, false);
    assert.equal(r.paid_amount, null);
    assert.equal(r.prereg_paid_at, null);
    assert.equal(r.prereg_paid_amount, null);
  });

  test('가등록 없이 전액 확인한 건과 가등록 없는 이벤트는 기존처럼 해제된다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    await t.cash(id, 'none', 'full');
    await t.undo(id, 'full_paid');
    assert.equal((await t.row(id)).payment_state, 'none');

    const plain = await t.payment(await t.event({ amount: 50000 }), t.ctx.kim);
    await t.cash(plain, 'none', 'full');
    await t.undo(plain, 'full_paid');
    const r = await t.row(plain);
    assert.equal(r.is_paid, false);
    assert.equal(r.paid_amount, null);
  });

  test('상태가 다르면 P0009, 완납 상태에서 가등록만 취소하는 요청도 거절된다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    await assertStale(t.undo(id, 'none'));
    await assertStale(t.undo(id, 'full_paid'));
    await t.cash(id, 'none', 'prereg');
    await t.cash(id, 'prereg_paid', 'balance');
    await assertStale(t.undo(id, 'prereg_paid')); // 잔금 먼저 취소해야 한다
    assert.equal((await t.row(id)).payment_state, 'full_paid');
  });

  test('입금 연결 건: 잔금 입금만 되돌리면 그 입금만 undone, 가등록 입금은 유지', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d1 = await t.deposit({ amount: 30000, at: kst('2026-10-01T10:00:00') });
    const d2 = await t.deposit({ amount: 60000, at: kst('2026-10-05T10:00:00') });
    await t.link(d1, id);
    await t.link(d2, id);
    let r = await t.row(id);
    assert.equal(r.payment_state, 'full_paid');
    assert.equal(r.prereg_deposit_id, d1);
    assert.equal(r.confirmed_deposit_id, d2);
    assert.equal(r.paid_amount, 90000);

    await t.undo(id, 'full_paid');
    r = await t.row(id);
    assert.equal(r.payment_state, 'prereg_paid');
    assert.equal(r.confirmed_deposit_id, null);
    assert.equal(r.prereg_deposit_id, d1);
    assert.equal((await t.dep(d2)).status, 'undone');
    assert.equal((await t.dep(d1)).status, 'manual_matched');

    await t.undo(id, 'prereg_paid');
    r = await t.row(id);
    assert.equal(r.payment_state, 'none');
    assert.equal(r.prereg_deposit_id, null);
    assert.equal((await t.dep(d1)).status, 'undone');
  });

  test('입금 연결 합산 건을 되돌리면 두 슬롯이 해제되고 입금은 undone', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({ amount: 90000, at: kst('2026-10-02T10:00:00') });
    await t.link(d, id);
    let r = await t.row(id);
    assert.equal(r.paid_whole_total, true);
    assert.equal(r.prereg_deposit_id, d);
    assert.equal(r.confirmed_deposit_id, d);

    await t.undo(id, 'full_paid');
    r = await t.row(id);
    assert.equal(r.payment_state, 'none');
    assert.equal(r.prereg_deposit_id, null);
    assert.equal(r.confirmed_deposit_id, null);
    assert.equal(r.paid_whole_total, false);
    assert.equal((await t.dep(d)).status, 'undone');
  });
});

describe('입금 쪽 취소 (admin_undo_deposit)', () => {
  const t = setup();
  beforeEach(() => t.init());

  test('가등록 입금만 취소하면 none 으로 돌아간다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({ amount: 30000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    await t.undoDeposit(d);
    const r = await t.row(id);
    assert.equal(r.payment_state, 'none');
    assert.equal(r.prereg_deposit_id, null);
    assert.equal(r.prereg_paid_amount, null);
    assert.equal((await t.dep(d)).status, 'undone');
  });

  test('잔금 입금만 취소하면 prereg_paid, 별도 잔금이 있는 상태에서 가등록 입금 취소는 거절', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d1 = await t.deposit({ amount: 30000, at: kst('2026-10-01T10:00:00') });
    const d2 = await t.deposit({ amount: 60000, at: kst('2026-10-05T10:00:00') });
    assert.equal(await t.match(d1), 'auto_matched');
    assert.equal(await t.match(d2), 'auto_matched');

    await assertRaises(t.undoDeposit(d1), /잔금 먼저 취소/);
    assert.equal((await t.row(id)).payment_state, 'full_paid');
    assert.equal((await t.dep(d1)).status, 'auto_matched');

    await t.undoDeposit(d2);
    let r = await t.row(id);
    assert.equal(r.payment_state, 'prereg_paid');
    assert.equal(r.prereg_deposit_id, d1);
    await t.undoDeposit(d1);
    r = await t.row(id);
    assert.equal(r.payment_state, 'none');
  });

  test('현금으로 잔금을 확인한 상태에서도 가등록 입금 취소는 거절된다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d1 = await t.deposit({ amount: 30000, at: kst('2026-10-01T10:00:00') });
    assert.equal(await t.match(d1), 'auto_matched');
    await t.cash(id, 'prereg_paid', 'balance');
    await assertRaises(t.undoDeposit(d1), /잔금 먼저 취소/);
  });

  test('합산 입금을 취소하면 두 슬롯이 모두 해제된다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({ amount: 90000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    assert.equal((await t.row(id)).paid_whole_total, true);
    await t.undoDeposit(d);
    const r = await t.row(id);
    assert.equal(r.payment_state, 'none');
    assert.equal(r.paid_whole_total, false);
    assert.equal(r.paid_amount, null);
    assert.equal(r.prereg_paid_amount, null);
  });

  test('기존 이벤트 입금 취소는 기존과 같다', async () => {
    const id = await t.payment(await t.event({ amount: 50000 }), t.ctx.hong);
    const d = await t.deposit({ amount: 50000, at: kst('2026-10-03T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    await t.undoDeposit(d);
    const r = await t.row(id);
    assert.equal(r.is_paid, false);
    assert.equal(r.confirmed_deposit_id, null);
  });
});

describe('수동 입금 연결', () => {
  const t = setup();
  beforeEach(() => t.init());

  test('지불 유형은 서버가 정한다: 가등록 / 합산 / 잔금 / 전액', async () => {
    const eventId = await t.preregEvent();

    const a = await t.payment(eventId, t.ctx.hong);
    const da = await t.deposit({ amount: 30000, at: kst('2026-10-02T12:00:00') });
    await t.link(da, a);
    let r = await t.row(a);
    assert.equal(r.payment_state, 'prereg_paid');
    assert.equal(r.prereg_deposit_id, da);
    assert.equal(r.prereg_paid_amount, 30000);
    assert.equal(r.confirmed_deposit_id, null);

    const db2 = await t.deposit({ amount: 60000, at: kst('2026-10-03T12:00:00') });
    await t.link(db2, a);
    r = await t.row(a);
    assert.equal(r.payment_state, 'full_paid');
    assert.equal(r.confirmed_deposit_id, db2);
    assert.equal(r.paid_amount, 90000);
    assert.equal(r.paid_whole_total, false);

    const b = await t.payment(eventId, t.ctx.kim);
    const dw = await t.deposit({ name: '김철수', amount: 90000, at: kst('2026-10-01T12:00:00') });
    await t.link(dw, b);
    r = await t.row(b);
    assert.equal(r.paid_whole_total, true);
    assert.equal(r.prereg_deposit_id, dw);
    assert.equal(r.confirmed_deposit_id, dw);
    assert.equal(r.paid_amount, 90000);

    const user3 = await createUser(t.ctx.db, { studentId: '20240003', name: '이영희' });
    const c = await t.payment(eventId, user3);
    const df = await t.deposit({ name: '이영희', amount: 100000, at: kst('2026-10-04T12:00:00') });
    await t.link(df, c);
    r = await t.row(c);
    assert.equal(r.payment_state, 'full_paid');
    assert.equal(r.prereg_paid_at, null);
    assert.equal(r.paid_amount, 100000);
    for (const id of [da, db2, dw, df]) assert.equal((await t.dep(id)).status, 'manual_matched');
  });

  test('금액이 인식되지 않으면 거절하고, 플래그를 주면 서버가 정한 유형으로 입금액을 기록한다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    // 가등록 기간에 전체 금액(100000)을 입금: 가등록 입금액(30000)이 아니므로 불일치
    // (가등록 입금액 30000 이 아닌 50000: 남은 완등록금이 0 이 되지 않는 금액)
    const d = await t.deposit({ amount: 50000, at: kst('2026-10-02T12:00:00') });
    await assertRaises(t.link(d, id), /금액이 다릅니다/);
    assert.equal((await t.row(id)).payment_state, 'none');
    assert.equal((await t.dep(d)).status, 'unmatched');

    await t.link(d, id, true);
    const r = await t.row(id);
    assert.equal(r.payment_state, 'prereg_paid'); // 다른 유형으로 추측하지 않는다
    assert.equal(r.prereg_paid_amount, 50000); // 실제 입금액 기록
    assert.equal(r.prereg_deposit_id, d);

    // 완등록 기간 잔금: 다른 금액은 플래그가 있어야 하고 balance 로 기록된다
    // 남은 완등록금은 기록된 가등록 입금 기준: 90000 - 50000 = 40000
    const d2 = await t.deposit({ amount: 50000, at: kst('2026-10-05T12:00:00') });
    await assertRaises(t.link(d2, id), /금액이 다릅니다/);
    await t.link(d2, id, true);
    const r2 = await t.row(id);
    assert.equal(r2.payment_state, 'full_paid');
    assert.equal(r2.confirmed_deposit_id, d2);
    assert.equal(r2.paid_amount, 100000); // 가등록 50000 + 잔금 50000
  });

  test('이미 완납이거나 이미 연결된 입금은 거절한다 (이중 확인)', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    const d = await t.deposit({ amount: 30000, at: kst('2026-10-02T12:00:00') });
    await t.link(d, id);
    await assertRaises(t.link(d, id), /연결할 수 없는 입금 상태/);
    const other = await t.payment(eventId, t.ctx.kim);
    const d2 = await t.deposit({ amount: 30000, at: kst('2026-10-02T13:00:00') });
    await t.link(d2, other);
    await t.cash(other, 'prereg_paid', 'balance');
    const d3 = await t.deposit({ amount: 60000, at: kst('2026-10-05T13:00:00') });
    await assertRaises(t.link(d3, other), /이미 송금 확인된 대상/);
  });

  test('다른 캠퍼스 입금/이벤트, 일반 회원, 다른 캠퍼스 관리자는 연결할 수 없다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    const d = await t.deposit({ amount: 30000, at: kst('2026-10-02T12:00:00') });
    await assertRaises(
      asUser(t.ctx.db, t.ctx.hong, 'select public.admin_link_deposit_to_event($1, $2, false)', [d, id]),
      /찾을 수 없습니다/,
    );

    const snu = await createCampus(t.ctx.db, { code: 'snu' });
    const snuAdmin = await createUser(t.ctx.db, { studentId: '20230001', name: 'SNU 관리자', role: 'campus_admin', campus: 'snu' });
    await assertRaises(
      asUser(t.ctx.db, snuAdmin, 'select public.admin_link_deposit_to_event($1, $2, false)', [d, id]),
      /찾을 수 없습니다/,
    );
    const snuDeposit = await t.deposit({ amount: 30000, at: kst('2026-10-02T12:00:00'), campus: snu });
    await assertRaises(
      t.rpc('select public.admin_link_deposit_to_event($1, $2, false)', [snuDeposit, id]),
      /찾을 수 없습니다/,
    );
  });
});

describe('자동 매칭', () => {
  const t = setup();
  beforeEach(() => t.init());

  test('가등록 기간 + 가등록 입금액 -> prereg (확인자는 기록하지 않는다)', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({ amount: 30000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    const r = await t.row(id);
    assert.equal(r.payment_state, 'prereg_paid');
    assert.equal(r.prereg_deposit_id, d);
    assert.equal(r.prereg_paid_amount, 30000);
    assert.equal(r.prereg_confirmed_by, null);
    assert.equal(r.confirmed_by, null);
    assert.equal((await t.dep(d)).match_reason, 'exact_event_prereg');
  });

  test('가등록 기간 + 할인 총액 -> 합산(두 슬롯, 같은 입금)', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({ amount: 90000, at: kst('2026-10-01T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    const r = await t.row(id);
    assert.equal(r.payment_state, 'full_paid');
    assert.equal(r.paid_whole_total, true);
    assert.equal(r.prereg_deposit_id, d);
    assert.equal(r.confirmed_deposit_id, d);
    assert.equal(r.paid_amount, 90000);
    assert.equal(r.prereg_paid_amount, 30000);
    assert.equal((await t.dep(d)).match_reason, 'exact_event_prereg_and_balance');
  });

  test('완등록 기간 + 가등록 입금 상태 + 잔금 -> balance', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    await t.cash(id, 'none', 'prereg');
    const d = await t.deposit({ amount: 60000, at: kst('2026-10-03T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    const r = await t.row(id);
    assert.equal(r.payment_state, 'full_paid');
    assert.equal(r.confirmed_deposit_id, d);
    assert.equal(r.prereg_deposit_id, null);
    assert.equal(r.paid_amount, 90000);
    assert.equal(r.paid_whole_total, false);
    assert.equal((await t.dep(d)).match_reason, 'exact_event_balance');
  });

  test('완등록 기간 + 미입금 + 전체 금액 -> full (할인 없음)', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({ amount: 100000, at: kst('2026-10-20T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    const r = await t.row(id);
    assert.equal(r.payment_state, 'full_paid');
    assert.equal(r.prereg_paid_at, null);
    assert.equal(r.paid_amount, 100000);
    assert.equal((await t.dep(d)).match_reason, 'exact_event_full');
  });

  test('완등록 마감 이후 입금도 기존처럼 완등록 기간으로 매칭된다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({ amount: 100000, at: kst('2026-12-01T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    assert.equal((await t.row(id)).payment_state, 'full_paid');
  });

  test('기간/금액이 맞지 않으면 수동 처리한다 (추측 금지)', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    const cases = [
      [100000, '2026-10-02T10:00:00'], // 가등록 기간에 전체 금액
      [60000, '2026-10-02T10:00:00'], // 가등록 입금 전 잔금 금액
      [30000, '2026-10-03T10:00:00'], // 완등록 기간에 가등록 입금액
      [90000, '2026-10-03T10:00:00'], // 완등록 기간에 할인 총액
      [45000, '2026-10-02T10:00:00'], // 임의 금액
    ];
    for (const [amount, at] of cases) {
      const d = await t.deposit({ amount, at: kst(at) });
      assert.equal(await t.match(d), 'unmatched', `${amount} ${at}`);
      assert.equal((await t.dep(d)).match_reason, 'no_candidate');
    }
    assert.equal((await t.row(id)).payment_state, 'none');

    // 가등록 입금 후 가등록 기간 중 잔금은 조기 납부라 수동
    await t.cash(id, 'none', 'prereg');
    const early = await t.deposit({ amount: 60000, at: kst('2026-10-02T11:00:00') });
    assert.equal(await t.match(early), 'unmatched');
    // 가등록 입금 후 완등록 기간에 전체 금액/가등록 금액도 수동
    for (const amount of [100000, 30000, 90000]) {
      const d = await t.deposit({ amount, at: kst('2026-10-04T11:00:00') });
      assert.equal(await t.match(d), 'unmatched', String(amount));
    }
    assert.equal((await t.row(id)).payment_state, 'prereg_paid');
  });

  test('경계 시각: 한국 시간 가등록 마감일 23:59:59 는 가등록, 다음 날 00:00:00 은 완등록', async () => {
    const eventId = await t.preregEvent();
    const a = await t.payment(eventId, t.ctx.hong);
    const last = await t.deposit({ amount: 30000, at: kst('2026-10-02T23:59:59') });
    assert.equal(await t.match(last), 'auto_matched');
    assert.equal((await t.row(a)).payment_state, 'prereg_paid');

    const b = await t.payment(eventId, t.ctx.kim);
    const first = await t.deposit({ name: '김철수', amount: 30000, at: kst('2026-10-03T00:00:00') });
    assert.equal(await t.match(first), 'unmatched'); // 완등록 기간에 가등록 입금액
    const fullOk = await t.deposit({ name: '김철수', amount: 100000, at: kst('2026-10-03T00:00:00') });
    assert.equal(await t.match(fullOk), 'auto_matched');
    assert.equal((await t.row(b)).payment_state, 'full_paid');
  });

  test('입금일과 수신일이 서로 다른 기간이면 period_boundary 로 수동 처리한다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({
      amount: 30000,
      at: kst('2026-10-02T23:59:50'),
      receivedAt: kst('2026-10-03T00:00:10'),
    });
    assert.equal(await t.match(d), 'unmatched');
    assert.equal((await t.dep(d)).match_reason, 'period_boundary');
    assert.equal((await t.row(id)).payment_state, 'none');

    // 같은 기간이면 입금 시각 기준으로 정상 매칭 (재매칭도 now() 가 아닌 입금 시각을 쓴다)
    const same = await t.deposit({ amount: 30000, at: kst('2026-10-02T09:00:00'), receivedAt: kst('2026-10-02T09:00:05') });
    assert.equal(await t.match(same), 'auto_matched');
  });

  test('경계 입금이어도 가등록 이벤트와 무관한 후보는 영향받지 않는다', async () => {
    await t.preregEvent();
    const book = (await t.ctx.db.query(
      `insert into public.textbooks (campus_id, title, price) values ($1, '교재', 10000) returning id`, [t.ctx.kaist])).rows[0].id;
    await asUser(t.ctx.db, t.ctx.kim, 'select public.place_textbook_order($1::jsonb)', [JSON.stringify([{ textbook_id: book, quantity: 1 }])]);
    const d = await t.deposit({ name: '김철수', amount: 10000, at: kst('2026-10-02T23:59:50'), receivedAt: kst('2026-10-03T00:00:10') });
    assert.equal(await t.match(d), 'auto_matched');
  });

  test('개인 금액이 있는 회원은 가등록 기간 후보에서 제외되고, 완등록 기간에는 전체 금액으로 매칭된다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong, 50000);
    const early = await t.deposit({ amount: 30000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(early), 'unmatched');
    const whole = await t.deposit({ amount: 40000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(whole), 'unmatched');
    assert.equal((await t.row(id)).payment_state, 'none');

    const late = await t.deposit({ amount: 50000, at: kst('2026-10-04T10:00:00') });
    assert.equal(await t.match(late), 'auto_matched');
    assert.equal((await t.row(id)).paid_amount, 50000);
  });

  test('개인 금액이 너무 낮으면 자동 매칭하지 않는다 (음수/0 방어)', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong, 5000); // 할인 총액이 음수
    const d = await t.deposit({ amount: 5000, at: kst('2026-10-04T10:00:00') });
    assert.equal(await t.match(d), 'unmatched');
    const id2 = await t.payment(eventId, t.ctx.kim, 40000); // 잔금 0
    const d2 = await t.deposit({ name: '김철수', amount: 40000, at: kst('2026-10-04T10:00:00') });
    assert.equal(await t.match(d2), 'unmatched');
    assert.equal((await t.row(id)).payment_state, 'none');
    assert.equal((await t.row(id2)).payment_state, 'none');
  });

  test('교재와 가등록 이벤트가 둘 다 후보면 모호함', async () => {
    await t.payment(await t.preregEvent(), t.ctx.hong);
    const book = (await t.ctx.db.query(
      `insert into public.textbooks (campus_id, title, price) values ($1, '교재', 30000) returning id`, [t.ctx.kaist])).rows[0].id;
    await asUser(t.ctx.db, t.ctx.hong, 'select public.place_textbook_order($1::jsonb)', [JSON.stringify([{ textbook_id: book, quantity: 1 }])]);
    const d = await t.deposit({ amount: 30000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'ambiguous');
    assert.equal((await t.dep(d)).match_reason, 'cross_type_conflict');
    assert.equal((await t.ctx.db.query('select count(*)::int c from public.event_payments where prereg_paid_at is not null')).rows[0].c, 0);
  });

  test('가등록 이벤트와 일반 이벤트가 둘 다 후보면 모호함', async () => {
    await t.payment(await t.preregEvent(), t.ctx.hong);
    await t.payment(await t.event({ title: '일반', amount: 30000 }), t.ctx.hong);
    const d = await t.deposit({ amount: 30000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'ambiguous');
    assert.equal((await t.dep(d)).match_reason, 'multiple_candidates');
  });

  test('가등록 이벤트 둘이 같은 입금액이면 모호함', async () => {
    await t.payment(await t.preregEvent('MT1'), t.ctx.hong);
    await t.payment(await t.preregEvent('MT2'), t.ctx.hong);
    const d = await t.deposit({ amount: 30000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'ambiguous');
    assert.equal((await t.dep(d)).match_reason, 'multiple_candidates');
  });

  test('같은 이름의 회원이 둘이면 모호함', async () => {
    const twin = await createUser(t.ctx.db, { studentId: '20240009', name: '홍길동' });
    const eventId = await t.preregEvent();
    await t.payment(eventId, t.ctx.hong);
    await t.payment(eventId, twin);
    const d = await t.deposit({ amount: 30000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'ambiguous');
    assert.equal((await t.ctx.db.query('select count(*)::int c from public.event_payments where prereg_paid_at is not null')).rows[0].c, 0);

    // 대상이 한 명뿐이어도 승인된 동명이인이 있으면 검토로 보낸다 (기존 규칙)
    const solo = await t.preregEvent('solo');
    await t.ctx.db.query('delete from public.event_payments where event_id = $1', [eventId]);
    await t.payment(solo, t.ctx.hong);
    const d2 = await t.deposit({ amount: 30000, at: kst('2026-10-02T11:00:00') });
    assert.equal(await t.match(d2), 'ambiguous');
    assert.equal((await t.dep(d2)).match_reason, 'same_name_members');
  });

  test('같은 입금을 다시 매칭하려 하면 거절한다 (이중 확인)', async () => {
    await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({ amount: 30000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    await assert.rejects(t.match(d), /다시 매칭할 수 없는 상태/);
  });

  test('기존(가등록 없는) 이벤트는 날짜와 무관하게 금액이 맞으면 기존처럼 자동 확인한다', async () => {
    const id = await t.payment(await t.event({ amount: 50000, due: '2026-10-31' }), t.ctx.hong);
    const d = await t.deposit({ amount: 50000, at: kst('2026-12-24T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    const r = await t.row(id);
    assert.equal(r.is_paid, true);
    assert.equal(r.confirmed_deposit_id, d);
    assert.equal((await t.dep(d)).match_reason, 'exact_event');
  });

  test('대상 제거: 가등록 입금이 기록된 행을 지우면 연결된 입금이 undone 으로 정리된다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({ amount: 30000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    await t.ctx.db.query('delete from public.event_payments where id = $1', [id]);
    assert.equal((await t.dep(d)).status, 'undone');

    // 합산 입금 + 별도 입금(잔금) 모두 정리된다
    const id2 = await t.payment(await t.preregEvent('MT2'), t.ctx.kim);
    const d1 = await t.deposit({ name: '김철수', amount: 30000, at: kst('2026-10-01T10:00:00') });
    const d2 = await t.deposit({ name: '김철수', amount: 60000, at: kst('2026-10-05T10:00:00') });
    assert.equal(await t.match(d1), 'auto_matched');
    assert.equal(await t.match(d2), 'auto_matched');
    await t.ctx.db.query('delete from public.event_payments where id = $1', [id2]);
    assert.equal((await t.dep(d1)).status, 'undone');
    assert.equal((await t.dep(d2)).status, 'undone');
  });

  test('대상 제거: 가등록 이벤트에서 전액 확인된 행도 정리하고, 기존 이벤트의 삭제는 입금 상태를 유지한다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({ amount: 100000, at: kst('2026-10-20T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    await t.ctx.db.query('delete from public.event_payments where id = $1', [id]);
    assert.equal((await t.dep(d)).status, 'undone');

    const legacy = await t.payment(await t.event({ title: '일반', amount: 50000 }), t.ctx.kim);
    const dl = await t.deposit({ name: '김철수', amount: 50000, at: kst('2026-10-20T10:00:00') });
    assert.equal(await t.match(dl), 'auto_matched');
    await t.ctx.db.query('delete from public.event_payments where id = $1', [legacy]);
    assert.equal((await t.dep(dl)).status, 'auto_matched'); // 기존 동작: 삭제는 입금 상태를 유지
  });
});

describe('입금 시각 추정(deposited_at_inferred)', () => {
  const t = setup();
  beforeEach(() => t.init());

  const inferred = async (args) => {
    const id = await t.deposit(args);
    await t.ctx.db.query('update public.bank_deposits set deposited_at_inferred = true where id = $1', [id]);
    return id;
  };
  const flag = async (id) =>
    (await t.ctx.db.query('select deposited_at_inferred v from public.bank_deposits where id = $1', [id])).rows[0].v;

  test('컬럼 기본값은 false 이고 ingest 는 시각이 없으면 true, 있으면 false 로 기록한다', async () => {
    await createUser(t.ctx.db, { studentId: '20240077', name: '박민수' });
    await asUser(t.ctx.db, t.ctx.admin, `select public.admin_update_deposit_settings($1, true, 'toss', 'KAIST CCC')`, [t.ctx.kaist]);
    assert.equal(await flag(await t.deposit({ amount: 1000, at: kst('2026-10-02T10:00:00') })), false);

    const call = async (ch, depositedAt) =>
      (await t.ctx.db.query(
        `select deposit_id from public.ingest_bank_deposit($1, 'deposit', 'toss', $2, $3, $4, '박민수', 5000)`,
        [t.ctx.kaist, `k-${ch}`, ch.repeat(64), depositedAt],
      )).rows[0].deposit_id;
    assert.equal(await flag(await call('b', '2026-10-02T01:00:00Z')), false);
    assert.equal(await flag(await call('c', null)), true);
  });

  test('추정 시각 입금 + 가등록 이벤트 후보 => 자동 확인하지 않고 period_unknown', async () => {
    const eventId = await t.preregEvent();
    const a = await t.payment(eventId, t.ctx.hong);
    // 마감일 이전/이후로 볼 수 있는 어느 금액도 자동 확인하지 않는다
    for (const amount of [30000, 90000, 100000]) {
      const d = await inferred({ amount, at: kst('2026-10-02T10:00:00') });
      assert.equal(await t.match(d), 'unmatched', String(amount));
      assert.equal((await t.dep(d)).match_reason, 'period_unknown');
    }
    assert.equal((await t.row(a)).payment_state, 'none');

    // 가등록 입금 후 잔금 금액도 마찬가지
    await t.cash(a, 'none', 'prereg');
    const bal = await inferred({ amount: 60000, at: kst('2026-10-20T10:00:00') });
    assert.equal(await t.match(bal), 'unmatched');
    assert.equal((await t.dep(bal)).match_reason, 'period_unknown');
    assert.equal((await t.row(a)).payment_state, 'prereg_paid');
  });

  test('추정 시각이어도 후보가 없으면 기존처럼 no_candidate', async () => {
    await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await inferred({ amount: 12345, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'unmatched');
    assert.equal((await t.dep(d)).match_reason, 'no_candidate');
  });

  test('추정 시각 입금도 가등록 없는 이벤트와 교재는 기존처럼 자동 확인된다', async () => {
    const id = await t.payment(await t.event({ title: '일반', amount: 50000 }), t.ctx.hong);
    const d = await inferred({ amount: 50000, at: kst('2026-12-24T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    assert.equal((await t.row(id)).is_paid, true);

    const book = (await t.ctx.db.query(
      `insert into public.textbooks (campus_id, title, price) values ($1, '교재', 10000) returning id`, [t.ctx.kaist])).rows[0].id;
    await asUser(t.ctx.db, t.ctx.kim, 'select public.place_textbook_order($1::jsonb)', [JSON.stringify([{ textbook_id: book, quantity: 1 }])]);
    const dt = await inferred({ name: '김철수', amount: 10000, at: kst('2026-12-24T10:00:00') });
    assert.equal(await t.match(dt), 'auto_matched');
  });

  test('가등록 이벤트가 있어도 그 이벤트 대상이 아닌 회원의 가등록 없는 후보는 영향받지 않는다', async () => {
    await t.payment(await t.preregEvent(), t.ctx.hong); // 홍길동만 가등록 이벤트 대상
    const id = await t.payment(await t.event({ title: '일반', amount: 50000 }), t.ctx.kim);
    const d = await inferred({ name: '김철수', amount: 50000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    assert.equal((await t.row(id)).is_paid, true);
  });

  test('일반(추정 아님) 입금은 변함없이 자동 확인된다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    const d = await t.deposit({ amount: 30000, at: kst('2026-10-02T10:00:00') });
    assert.equal(await t.match(d), 'auto_matched');
    assert.equal((await t.row(id)).payment_state, 'prereg_paid');
  });
});

describe('권한', () => {
  const t = setup();
  beforeEach(() => t.init());

  test('일반 회원은 RPC 를 실행할 수 없고 송금 상태/개인 금액/가등록 컬럼을 직접 쓸 수 없다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    const asHong = (sql, params) => asUser(t.ctx.db, t.ctx.hong, sql, params);
    for (const sql of [
      `select public.admin_set_event_payment_paid($1, 'none', 'prereg')`,
      `select public.admin_undo_event_payment_paid($1, 'prereg_paid')`,
      'select public.admin_set_event_payment_override($1, null, 1)',
    ]) {
      await assertRaises(asHong(sql, [id]), /찾을 수 없습니다/);
    }
    for (const col of [
      'is_paid = true',
      'amount_override = 1',
      'prereg_paid_at = now()',
      'prereg_paid_amount = 1',
      'paid_amount = 1',
      'paid_whole_total = true',
      'prereg_deposit_id = null',
    ]) {
      await assertDenied(asHong(`update public.event_payments set ${col} where id = $1`, [id]));
    }
    // 이벤트 가등록 설정은 관리자만 (RLS 로 0행)
    const r = await asHong('update public.events set prereg_amount = 1000 where id = $1', [eventId]);
    assert.equal(r.affectedRows, 0);
    assert.equal((await t.row(id)).payment_state, 'none');
  });

  test('관리자도 송금 상태/개인 금액 컬럼을 직접 쓸 수 없고 RPC 만 쓴다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    for (const col of ['is_paid = true', 'amount_override = 1', 'prereg_paid_at = now()', 'paid_amount = 1']) {
      await assertDenied(asUser(t.ctx.db, t.ctx.admin, `update public.event_payments set ${col} where id = $1`, [id]));
    }
    // 대상 추가/삭제는 기존처럼 가능
    const del = await asUser(t.ctx.db, t.ctx.admin, 'delete from public.event_payments where id = $1', [id]);
    assert.equal(del.affectedRows, 1);
  });

  test('다른 캠퍼스 관리자는 RPC 로 이 이벤트의 송금을 바꿀 수 없다', async () => {
    const id = await t.payment(await t.preregEvent(), t.ctx.hong);
    await createCampus(t.ctx.db, { code: 'snu' });
    const snuAdmin = await createUser(t.ctx.db, { studentId: '20230001', name: 'SNU 관리자', role: 'campus_admin', campus: 'snu' });
    for (const sql of [
      `select public.admin_set_event_payment_paid($1, 'none', 'prereg')`,
      `select public.admin_undo_event_payment_paid($1, 'prereg_paid')`,
      'select public.admin_set_event_payment_override($1, null, 1)',
    ]) {
      await assertRaises(asUser(t.ctx.db, snuAdmin, sql, [id]), /찾을 수 없습니다/);
    }
    assert.equal((await t.row(id)).payment_state, 'none');
  });

  test('private 보조 함수는 API 롤이 직접 실행할 수 없다', async () => {
    await assertDenied(asUser(t.ctx.db, t.ctx.admin,
      `select private.apply_event_payment('00000000-0000-0000-0000-000000000000', 'full', null, 1)`));
    await assertDenied(asUser(t.ctx.db, t.ctx.admin,
      `select private.event_auto_match_type('00000000-0000-0000-0000-000000000000', '00000000-0000-0000-0000-000000000000', current_date, 1)`));
  });
});

describe('요약 뷰', () => {
  const t = setup();
  beforeEach(() => t.init());

  test('가등록 없는 이벤트는 기존 계산과 같다 (완납 금액 기록이 없는 옛 행, 개인 금액 포함)', async () => {
    const eventId = await t.event({ amount: 50000 });
    const a = await t.payment(eventId, t.ctx.hong);
    const b = await t.payment(eventId, t.ctx.kim, 20000);
    const user3 = await createUser(t.ctx.db, { studentId: '20240003', name: '이영희' });
    await t.payment(eventId, user3);
    // 옛 행: is_paid 만 true, paid_amount 없음
    await t.ctx.db.query('update public.event_payments set is_paid = true where id = any($1::uuid[])', [[a, b]]);
    const { rows: [s] } = await t.ctx.db.query('select * from public.event_payment_summaries where event_id = $1', [eventId]);
    assert.equal(s.target_count, 3);
    assert.equal(s.paid_count, 2);
    assert.equal(Number(s.collected_amount), 70000);
    assert.equal(Number(s.expected_amount), 120000);
    assert.equal(Number(s.collected_amount_v2), 70000);
    assert.equal(s.prereg_count, 0);
    assert.equal(Number(s.prereg_collected), 0);
    assert.equal(s.balance_paid_count, 0);
    assert.equal(s.full_paid_count, 2);
  });

  test('가등록 없는 이벤트도 RPC 로 확인하면 기존 컬럼은 변함이 없다', async () => {
    const eventId = await t.event({ amount: 50000 });
    const a = await t.payment(eventId, t.ctx.hong);
    await t.payment(eventId, t.ctx.kim);
    await t.cash(a, 'none', 'full');
    const { rows: [s] } = await t.ctx.db.query('select * from public.event_payment_summaries where event_id = $1', [eventId]);
    assert.deepEqual(
      [s.target_count, s.paid_count, Number(s.collected_amount), Number(s.expected_amount)],
      [2, 1, 50000, 100000],
    );
  });

  test('가등록 이벤트: 가등록/잔금/합산/전액 입금 합계가 기록 기준으로 집계된다', async () => {
    const eventId = await t.preregEvent();
    const users = [t.ctx.hong, t.ctx.kim];
    for (const [i, name] of ['이영희', '박민수', '최수진'].entries()) {
      users.push(await createUser(t.ctx.db, { studentId: `2024010${i}`, name }));
    }
    const [p1, p2, p3, p4, p5] = await Promise.all(users.map((u) => t.payment(eventId, u)));
    await t.cash(p1, 'none', 'prereg'); // 가등록만
    await t.cash(p2, 'none', 'prereg'); // 가등록 + 잔금
    await t.cash(p2, 'prereg_paid', 'balance');
    await t.cash(p3, 'none', 'prereg_and_balance'); // 합산
    await t.cash(p4, 'none', 'full'); // 전액
    void p5; // 미입금

    const { rows: [s] } = await t.ctx.db.query('select * from public.event_payment_summaries where event_id = $1', [eventId]);
    assert.equal(s.target_count, 5);
    assert.equal(s.paid_count, 3);
    assert.equal(s.prereg_count, 3); // p1 p2 p3
    assert.equal(Number(s.prereg_collected), 90000);
    assert.equal(s.balance_paid_count, 2); // p2 p3
    assert.equal(s.full_paid_count, 1); // p4
    // 수금: p1 30000 + p2 90000 + p3 90000 + p4 100000
    assert.equal(Number(s.collected_amount), 310000);
    assert.equal(Number(s.collected_amount_v2), 310000);
    // 기대: 가등록 경험자 3명 90000, 나머지 2명 100000
    assert.equal(Number(s.expected_amount), 470000);
  });

  test('summaries 뷰의 기존 컬럼 순서가 유지된다 (새 컬럼은 끝에만)', async () => {
    const { rows } = await t.ctx.db.query(
      `select attname from pg_attribute
       where attrelid = 'public.event_payment_summaries'::regclass and attnum > 0 and not attisdropped
       order by attnum`);
    assert.deepEqual(rows.map((r) => r.attname), [
      'event_id', 'target_count', 'paid_count', 'collected_amount', 'expected_amount',
      'prereg_count', 'prereg_collected', 'balance_paid_count', 'full_paid_count', 'collected_amount_v2',
    ]);
  });
});

describe('기존 이벤트를 가등록 이벤트로 바꾸기', () => {
  const t = setup();
  beforeEach(() => t.init());

  const turnOn = (eventId, { prereg = 30000, discount = 10000, end = '2026-10-02' } = {}) =>
    asUser(t.ctx.db, t.ctx.admin,
      'update public.events set prereg_amount = $2, prereg_discount = $3, prereg_end_date = $4 where id = $1',
      [eventId, prereg, discount, end]);

  test('입금이 있는 이벤트도 켤 수 있고 이미 낸 회원 기록은 그대로다', async () => {
    const eventId = await t.event();
    const paid = await t.payment(eventId, t.ctx.hong);
    const unpaid = await t.payment(eventId, t.ctx.kim);
    await t.cash(paid, 'none', 'full');
    const before = await t.row(paid);

    assert.equal((await turnOn(eventId)).affectedRows, 1);

    const after = await t.row(paid);
    assert.equal(after.payment_state, 'full_paid');
    assert.equal(after.paid_amount, before.paid_amount);
    assert.equal(after.paid_at.getTime(), before.paid_at.getTime());
    assert.equal(after.prereg_paid_at, null);
    assert.equal((await t.row(unpaid)).payment_state, 'none');

    // 낸 회원은 다시 확인할 수 없다 (이미 완납).
    await assertStale(t.cash(paid, 'none', 'prereg'));
  });

  test('안 낸 회원은 가등록 기간에 가등록금, 이후 완등록금을 받는다', async () => {
    const eventId = await t.event();
    const unpaid = await t.payment(eventId, t.ctx.kim);
    await turnOn(eventId);

    const q = async (day) =>
      (await t.ctx.db.query(`select * from public.get_event_payment_amount($1, $2, $3::date)`, [eventId, unpaid, day])).rows[0];
    assert.deepEqual(await q('2026-10-02'), { period: 'prereg', payable_type: 'prereg', expected_amount: 30000, remaining: 30000 });

    await t.cash(unpaid, 'none', 'prereg');
    assert.equal((await t.row(unpaid)).payment_state, 'prereg_paid');
    assert.deepEqual(await q('2026-10-03'), { period: 'full', payable_type: 'balance', expected_amount: 60000, remaining: 60000 });

    await t.cash(unpaid, 'prereg_paid', 'balance');
    assert.equal((await t.row(unpaid)).payment_state, 'full_paid');
  });

  test('켠 뒤 들어온 입금이 자동으로 가등록으로 확인된다', async () => {
    const eventId = await t.event();
    const id = await t.payment(eventId, t.ctx.kim);
    await turnOn(eventId);

    const depositId = await t.deposit({ name: '김철수', amount: 30000, at: kst('2026-10-02T12:00:00') });
    assert.equal(await t.match(depositId), 'auto_matched');
    assert.equal((await t.row(id)).payment_state, 'prereg_paid');
    assert.equal((await t.dep(depositId)).match_reason, 'exact_event_prereg');
  });

  test('요약: 켜기 전에 낸 완납은 그대로 집계되고 새 칸은 0이다', async () => {
    const eventId = await t.event();
    const paid = await t.payment(eventId, t.ctx.hong);
    await t.payment(eventId, t.ctx.kim);
    await t.cash(paid, 'none', 'full');
    await turnOn(eventId);

    const s = (await t.ctx.db.query('select * from public.event_payment_summaries where event_id = $1', [eventId])).rows[0];
    assert.equal(s.target_count, 2);
    assert.equal(s.paid_count, 1);
    assert.equal(Number(s.collected_amount), 100000);
    assert.equal(s.prereg_count, 0);
    assert.equal(s.full_paid_count, 1);
  });

  // 옛 방식으로 완납 처리된 행: 낸 금액(paid_amount)이 비어 있다.
  const legacyPaid = async (eventId, userId, override = null) => {
    const id = await t.payment(eventId, userId, override);
    await t.ctx.db.query('update public.event_payments set is_paid = true where id = $1', [id]);
    return id;
  };

  test('전환할 때 옛 완납 행은 그때까지 적용된 금액(개인 금액 포함)으로 고정된다', async () => {
    const eventId = await t.event();
    const normal = await legacyPaid(eventId, t.ctx.hong);
    const custom = await legacyPaid(eventId, t.ctx.kim, 90000);
    assert.equal((await t.row(normal)).paid_amount, null);

    // 전환과 같은 수정에서 전체 금액을 올려도 이미 낸 금액은 그대로다.
    await asUser(t.ctx.db, t.ctx.admin,
      'update public.events set amount = 120000, prereg_amount = 30000, prereg_discount = 10000, prereg_end_date = $2 where id = $1',
      [eventId, '2026-10-02']);

    assert.equal((await t.row(normal)).paid_amount, 100000);
    assert.equal((await t.row(custom)).paid_amount, 90000);
    const s = (await t.ctx.db.query('select * from public.event_payment_summaries where event_id = $1', [eventId])).rows[0];
    assert.equal(Number(s.collected_amount_v2), 190000);
  });

  test('전환 뒤 전체 금액을 바꿔도 이미 고정된 금액은 바뀌지 않고, 안 낸 회원 행은 영향이 없다', async () => {
    const eventId = await t.event();
    const paid = await legacyPaid(eventId, t.ctx.hong);
    const unpaid = await t.payment(eventId, t.ctx.kim);
    await turnOn(eventId);
    assert.equal((await t.row(paid)).paid_amount, 100000);

    await asUser(t.ctx.db, t.ctx.admin, 'update public.events set amount = 150000 where id = $1', [eventId]);
    assert.equal((await t.row(paid)).paid_amount, 100000);
    const u = await t.row(unpaid);
    assert.equal(u.paid_amount, null);
    assert.equal(u.payment_state, 'none');
  });

  test('가등록이 아닌 이벤트의 금액 수정은 옛 행을 고정하지 않는다 (기존 동작)', async () => {
    const eventId = await t.event();
    const paid = await legacyPaid(eventId, t.ctx.hong);
    await asUser(t.ctx.db, t.ctx.admin, 'update public.events set amount = 120000 where id = $1', [eventId]);
    assert.equal((await t.row(paid)).paid_amount, null);
  });

  test('이미 낸 금액이 기록된 행은 고정 대상이 아니다', async () => {
    const eventId = await t.event();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.cash(id, 'none', 'full');
    await asUser(t.ctx.db, t.ctx.admin, 'update public.events set amount = 130000 where id = $1', [eventId]);
    await turnOn(eventId);
    assert.equal((await t.row(id)).paid_amount, 100000);
  });

  test('마감일이 없거나 가등록 종료일이 마감일 이후면 DB 가 거부한다', async () => {
    const noDue = await t.event({ due: null });
    await assert.rejects(turnOn(noDue), /events_prereg/);
    const eventId = await t.event();
    await assert.rejects(turnOn(eventId, { end: '2026-10-31' }), /events_prereg/);
    await assert.rejects(turnOn(eventId, { prereg: 95000 }), /events_prereg/);
  });
});

describe('기존 이벤트 전환 RPC (admin_convert_event_to_prereg)', () => {
  const t = setup();
  beforeEach(() => t.init());

  // 기본 이벤트: 전체 100000, 마감 10/31. 전환 폼 기본값: 가등록 30000, 할인 10000, 가등록 종료 10/2.
  const convert = (eventId, { by, title = 'MT', amount = 100000, due = '2026-10-31', prereg = 30000,
    discount = 10000, end = '2026-10-02', paidAs = 'full', description = '', depositName = '', autoEnroll = false } = {}) =>
    asUser(t.ctx.db, by ?? t.ctx.admin,
      `select public.admin_convert_event_to_prereg($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11) as n`,
      [eventId, title, amount, due, description, depositName, autoEnroll, prereg, discount, end, paidAs]);

  // 옛 방식 완납(낸 금액 null). confirmedBy 를 주면 그 관리자가 확인한 것으로 기록한다.
  const legacyPaid = async (eventId, userId, { override = null, deposit = null, by = null, paidAmount = null } = {}) => {
    const id = await t.payment(eventId, userId, override);
    await t.ctx.db.transaction(async (tx) => {
      if (by) await tx.query(`select set_config('request.jwt.claim.sub', $1, true)`, [by]);
      await tx.query(
        'update public.event_payments set is_paid = true, confirmed_deposit_id = $2, paid_amount = $3 where id = $1',
        [id, deposit, paidAmount],
      );
    });
    return id;
  };
  const amountOf = async (eventId, id, day = '2026-10-05', depositAmount = null) =>
    (await t.ctx.db.query(
      'select * from public.get_event_payment_amount($1, $2, $3::date, $4::int)', [eventId, id, day, depositAmount],
    )).rows[0];
  const summaryOf = async (eventId) =>
    (await t.ctx.db.query('select * from public.event_payment_summaries where event_id = $1', [eventId])).rows[0];

  test('완등록으로: 이벤트가 바뀌고 이미 낸 행은 완납 유지, 낸 금액만 기록된다 (할인 없음)', async () => {
    const eventId = await t.event();
    const normal = await legacyPaid(eventId, t.ctx.hong);
    const custom = await legacyPaid(eventId, t.ctx.kim, { override: 70000 });
    const unpaid = await t.payment(eventId, await createUser(t.ctx.db, { studentId: '20240003', name: '박영희' }));
    const before = await t.row(normal);

    const r = await convert(eventId, { title: '수련회', amount: 150000, description: '설명', depositName: '{이름}1', autoEnroll: true });
    assert.equal(r.rows[0].n, 0);

    const e = (await t.ctx.db.query('select * from public.events where id = $1', [eventId])).rows[0];
    assert.equal(e.title, '수련회');
    assert.equal(e.amount, 150000);
    assert.equal(e.description, '설명');
    assert.equal(e.deposit_name, '{이름}1');
    assert.equal(e.auto_enroll_new_members, true);
    assert.equal(e.prereg_amount, 30000);

    const n = await t.row(normal);
    assert.equal(n.payment_state, 'full_paid');
    assert.equal(n.paid_amount, 100000); // 올린 금액이 아니라 낸 금액
    assert.equal(n.prereg_paid_at, null);
    assert.equal(n.paid_at.getTime(), before.paid_at.getTime());
    assert.equal((await t.row(custom)).paid_amount, 70000);
    assert.equal((await t.row(unpaid)).payment_state, 'none');
  });

  test('가등록으로: 낸 금액이 할인 총액 미만이면 가등록 입금, 이상이면 완납 유지, 0원은 그대로', async () => {
    const eventId = await t.event();
    const below = await legacyPaid(eventId, t.ctx.hong); // 낸 100000 < 할인 총액 120000
    const custom = await legacyPaid(eventId, t.ctx.kim, { override: 60000 }); // 낸 60000 >= 개인 할인 총액 50000
    const zero = await legacyPaid(eventId, await createUser(t.ctx.db, { studentId: '20240003', name: '박영희' }), { override: 0 });
    const explicit = await legacyPaid(eventId, await createUser(t.ctx.db, { studentId: '20240004', name: '이영수' }), { paidAmount: 50000 });
    const unpaid = await t.payment(eventId, await createUser(t.ctx.db, { studentId: '20240005', name: '최민수' }));

    const r = await convert(eventId, { amount: 130000, paidAs: 'prereg' });
    assert.equal(r.rows[0].n, 2);

    let row = await t.row(below);
    assert.equal(row.payment_state, 'prereg_paid');
    assert.equal(row.prereg_paid_amount, 100000);
    assert.equal(row.is_paid, false);
    assert.equal(row.paid_amount, null);
    assert.equal(row.paid_at, null);
    assert.equal(row.paid_whole_total, false);
    assert.ok(row.prereg_paid_at);

    row = await t.row(custom);
    assert.equal(row.payment_state, 'full_paid');
    assert.equal(row.paid_amount, 60000);
    assert.equal(row.prereg_paid_at, null);

    row = await t.row(zero);
    assert.equal(row.payment_state, 'full_paid');
    assert.equal(row.paid_amount, 0);

    row = await t.row(explicit);
    assert.equal(row.payment_state, 'prereg_paid');
    assert.equal(row.prereg_paid_amount, 50000);

    assert.equal((await t.row(unpaid)).payment_state, 'none');
  });

  test('가등록으로: 입금이 연결된 완납 행은 입금 연결과 확인자를 가등록 슬롯으로 옮기고 입금은 매칭 상태를 유지한다', async () => {
    const eventId = await t.event();
    const dep = await t.deposit({ amount: 100000, at: kst('2026-09-20T12:00:00'), status: 'manual_matched' });
    const id = await legacyPaid(eventId, t.ctx.hong, { deposit: dep, by: t.ctx.admin });
    const before = await t.row(id);
    assert.equal(before.confirmed_by, t.ctx.admin);

    await convert(eventId, { amount: 150000, paidAs: 'prereg' });

    const row = await t.row(id);
    assert.equal(row.payment_state, 'prereg_paid');
    assert.equal(row.prereg_deposit_id, dep);
    assert.equal(row.confirmed_deposit_id, null);
    assert.equal(row.prereg_paid_amount, 100000);
    assert.equal(row.prereg_paid_at.getTime(), before.paid_at.getTime());
    assert.equal(row.prereg_confirmed_by, t.ctx.admin);
    assert.equal(row.confirmed_by, null);
    const d = (await t.ctx.db.query('select status, undone_at from public.bank_deposits where id = $1', [dep])).rows[0];
    assert.equal(d.status, 'manual_matched');
    assert.equal(d.undone_at, null);

    // 가등록 슬롯을 되돌리면 그때 입금이 풀린다.
    await t.undo(id, 'prereg_paid');
    const undone = await t.row(id);
    assert.equal(undone.payment_state, 'none');
    assert.equal(undone.prereg_deposit_id, null);
    assert.equal(undone.prereg_paid_amount, null);
    assert.equal((await t.dep(dep)).status, 'undone');
  });

  test('가등록으로: 낸 금액이 할인 총액 이상이라 완납 유지인 행의 입금 연결은 그대로다', async () => {
    const eventId = await t.event();
    const dep = await t.deposit({ amount: 100000, at: kst('2026-09-20T12:00:00'), status: 'manual_matched' });
    const id = await legacyPaid(eventId, t.ctx.hong, { deposit: dep });
    await convert(eventId, { paidAs: 'prereg' });
    const row = await t.row(id);
    assert.equal(row.payment_state, 'full_paid');
    assert.equal(row.confirmed_deposit_id, dep);
    assert.equal(row.paid_amount, 100000);
    assert.equal((await t.dep(dep)).status, 'manual_matched');
  });

  test('전환으로 만든 가등록 행의 완등록금은 할인 총액 - 낸 금액이고 현금 확인과 자동 매칭으로 완납된다', async () => {
    const eventId = await t.event();
    const cash = await legacyPaid(eventId, t.ctx.hong);
    const auto = await legacyPaid(eventId, t.ctx.kim);
    await convert(eventId, { amount: 150000, paidAs: 'prereg' }); // 할인 총액 140000, 낸 100000

    assert.deepEqual(await amountOf(eventId, cash), {
      period: 'full', payable_type: 'balance', expected_amount: 40000, remaining: 40000,
    });
    // 가등록 기간에도 완등록금은 기록액 기준
    assert.deepEqual(await amountOf(eventId, cash, '2026-10-01'), {
      period: 'prereg', payable_type: 'balance', expected_amount: 40000, remaining: 40000,
    });

    await t.cash(cash, 'prereg_paid', 'balance');
    let row = await t.row(cash);
    assert.equal(row.payment_state, 'full_paid');
    assert.equal(row.paid_amount, 140000);
    assert.equal(row.prereg_paid_amount, 100000);

    // 설정 기준 잔금(150000 - 10000 - 30000 = 110000)이 아니라 40000 이 자동 매칭된다.
    const wrong = await t.deposit({ name: '김철수', amount: 110000, at: kst('2026-10-05T12:00:00') });
    assert.equal(await t.match(wrong), 'unmatched');
    assert.equal((await t.row(auto)).payment_state, 'prereg_paid');
    const right = await t.deposit({ name: '김철수', amount: 40000, at: kst('2026-10-05T13:00:00') });
    assert.equal(await t.match(right), 'auto_matched');
    row = await t.row(auto);
    assert.equal(row.payment_state, 'full_paid');
    assert.equal(row.confirmed_deposit_id, right);
    assert.equal(row.paid_amount, 140000);
    assert.equal((await t.dep(right)).match_reason, 'exact_event_balance');
  });

  test('기록액 != 설정일 때 수동 연결도 기록액 기준 완등록금을 기대 금액으로 본다', async () => {
    const eventId = await t.preregEvent(); // 설정 30000, 할인 총액 90000
    const id = await t.payment(eventId, t.ctx.hong);
    await t.ctx.db.query(
      'update public.event_payments set prereg_paid_at = now(), prereg_paid_amount = 50000 where id = $1', [id]);
    assert.deepEqual(await amountOf(eventId, id), {
      period: 'full', payable_type: 'balance', expected_amount: 40000, remaining: 40000,
    });

    const d = await t.deposit({ amount: 40000, at: kst('2026-10-05T12:00:00') });
    await t.link(d, id); // 플래그 없이 통과 = 기대 금액과 일치
    const row = await t.row(id);
    assert.equal(row.payment_state, 'full_paid');
    assert.equal(row.paid_amount, 90000);
    assert.equal((await t.dep(d)).status, 'manual_matched');
  });

  test('남은 완등록금이 0 이면 현금 확인/수동 연결/자동 매칭 모두 거절한다', async () => {
    const eventId = await t.preregEvent(); // 할인 총액 90000
    const id = await t.payment(eventId, t.ctx.hong);
    await t.ctx.db.query(
      'update public.event_payments set prereg_paid_at = now(), prereg_paid_amount = 95000 where id = $1', [id]);
    assert.deepEqual(await amountOf(eventId, id), {
      period: 'full', payable_type: 'balance', expected_amount: 0, remaining: 0,
    });

    await assertRaises(t.cash(id, 'prereg_paid', 'balance'), /남은 완등록금이 없습니다/);
    const d = await t.deposit({ amount: 60000, at: kst('2026-10-05T12:00:00') });
    await assertRaises(t.link(d, id), /남은 완등록금이 없습니다/);
    await assertRaises(t.link(d, id, true), /남은 완등록금이 없습니다/);
    // 옛 설정 기준 잔금(60000)과 같은 금액이어도 자동으로 완납되지 않는다.
    assert.equal(await t.match(d), 'unmatched');
    assert.equal((await t.dep(d)).match_reason, 'no_candidate');
    const row = await t.row(id);
    assert.equal(row.payment_state, 'prereg_paid');
    assert.equal(row.paid_amount, null);
  });

  test('이미 가등록 이벤트이면 P0009 이고 아무것도 바뀌지 않는다', async () => {
    const eventId = await t.preregEvent();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.cash(id, 'none', 'full');
    await assert.rejects(
      convert(eventId, { title: '바뀌면 안 됨', paidAs: 'prereg' }),
      (e) => e.code === 'P0009' && /이미 가등록 이벤트입니다\. 새로고침 후 다시 시도해 주세요\./.test(e.message),
    );
    const e = (await t.ctx.db.query('select title from public.events where id = $1', [eventId])).rows[0];
    assert.equal(e.title, 'MT');
    assert.equal((await t.row(id)).payment_state, 'full_paid');

    // 방금 전환한 이벤트를 다시 전환하는 경우(두 관리자가 동시에 저장)
    const other = await t.event();
    await convert(other);
    await assertStale(convert(other));
  });

  test('관리자가 아니거나 다른 캠퍼스 관리자는 전환할 수 없다', async () => {
    const eventId = await t.event();
    const id = await legacyPaid(eventId, t.ctx.hong);
    await assertRaises(convert(eventId, { by: t.ctx.hong }), /이벤트를 찾을 수 없습니다/);
    await createCampus(t.ctx.db, { code: 'snu' });
    const snuAdmin = await createUser(t.ctx.db, { studentId: '20200009', name: '타관리자', role: 'campus_admin', campus: 'snu' });
    await assertRaises(convert(eventId, { by: snuAdmin }), /이벤트를 찾을 수 없습니다/);
    await assert.rejects(
      asUser(t.ctx.db, null, `select public.admin_convert_event_to_prereg($1, 'x', 1, null, '', '', false, 1, 0, null, 'full')`, [eventId]),
      (e) => e.code === '42501' || /permission denied/.test(e.message),
    );
    const e = (await t.ctx.db.query('select prereg_amount from public.events where id = $1', [eventId])).rows[0];
    assert.equal(e.prereg_amount, null);
    assert.equal((await t.row(id)).paid_amount, null);
  });

  test('값이 잘못되면 이벤트와 행이 모두 그대로다 (한 번에 저장)', async () => {
    const eventId = await t.event();
    const id = await legacyPaid(eventId, t.ctx.hong);
    await assert.rejects(convert(eventId, { prereg: 95000, paidAs: 'prereg' }), /events_prereg/);
    await assertRaises(convert(eventId, { paidAs: 'both' }), /처리 방식/);
    await assertRaises(convert(eventId, { end: null }), /모두 입력/);
    const e = (await t.ctx.db.query('select prereg_amount, amount from public.events where id = $1', [eventId])).rows[0];
    assert.equal(e.prereg_amount, null);
    assert.equal(e.amount, 100000);
    const row = await t.row(id);
    assert.equal(row.payment_state, 'full_paid');
    assert.equal(row.paid_amount, null); // 고정 트리거도 함께 되돌아갔다
  });

  test('요약: 전환 뒤 가등록 입금은 낸 금액으로 집계되고 완납 행은 그대로다', async () => {
    const eventId = await t.event();
    await legacyPaid(eventId, t.ctx.hong);
    await legacyPaid(eventId, t.ctx.kim, { override: 60000 });
    await t.payment(eventId, await createUser(t.ctx.db, { studentId: '20240003', name: '박영희' }));
    await convert(eventId, { amount: 150000, paidAs: 'prereg' }); // hong: 가등록 100000, kim: 완납 유지 60000

    const s = await summaryOf(eventId);
    assert.equal(s.target_count, 3);
    assert.equal(s.paid_count, 1);
    assert.equal(s.prereg_count, 1);
    assert.equal(Number(s.prereg_collected), 100000);
    assert.equal(s.full_paid_count, 1);
    assert.equal(s.balance_paid_count, 0);
    assert.equal(Number(s.collected_amount), 160000);
    assert.equal(Number(s.collected_amount_v2), 160000);
  });

  test('기존(가등록 없는) 이벤트의 일반 흐름은 그대로다', async () => {
    const eventId = await t.event();
    const id = await t.payment(eventId, t.ctx.hong);
    await t.cash(id, 'none', 'full');
    const row = await t.row(id);
    assert.equal(row.payment_state, 'full_paid');
    assert.equal(row.paid_amount, 100000);
    assert.deepEqual(await amountOf(eventId, id), {
      period: 'full', payable_type: 'full', expected_amount: 100000, remaining: 0,
    });
  });
});

describe('전환 뒤 완납으로 남는 행은 낸 금액이 목표 금액이다', () => {
  const t = setup();
  beforeEach(() => t.init());

  const convert = (eventId, { amount = 100000, prereg = 30000, discount = 10000, paidAs = 'full' } = {}) =>
    asUser(t.ctx.db, t.ctx.admin,
      `select public.admin_convert_event_to_prereg($1, 'MT', $2, '2026-10-31', '', '', false, $3, $4, '2026-10-02', $5)`,
      [eventId, amount, prereg, discount, paidAs]);
  const legacyPaid = async (eventId, userId) => {
    const id = await t.payment(eventId, userId);
    await t.ctx.db.query('update public.event_payments set is_paid = true where id = $1', [id]);
    return id;
  };
  const expectedOf = async (eventId) =>
    Number((await t.ctx.db.query('select expected_amount from public.event_payment_summaries where event_id = $1', [eventId])).rows[0].expected_amount);

  test('완등록으로: 전체 금액을 올려도 이미 낸 행은 낸 금액이 목표라 미수가 생기지 않는다', async () => {
    const eventId = await t.event();
    const paid = await legacyPaid(eventId, t.ctx.hong);
    await t.payment(eventId, t.ctx.kim);
    await convert(eventId, { amount: 150000 });

    const r = await t.row(paid);
    assert.equal(r.paid_amount, 100000);
    assert.equal(r.amount_override, 100000);
    assert.equal(r.payment_state, 'full_paid');
    // 낸 행은 100000, 안 낸 행은 새 전체 금액 150000
    assert.equal(await expectedOf(eventId), 250000);
  });

  test('가등록으로: 할인 적용 합계 이상 낸 행은 완납으로 남고 낸 금액이 목표가 된다', async () => {
    const eventId = await t.event({ amount: 95000 });
    const enough = await legacyPaid(eventId, t.ctx.hong);
    await convert(eventId, { amount: 100000, paidAs: 'prereg' });
    const r = await t.row(enough);
    assert.equal(r.payment_state, 'full_paid');
    assert.equal(r.paid_amount, 95000);
    assert.equal(r.amount_override, 95000);
  });

  test('가등록으로: 부족하게 낸 행은 가등록 입금이 되고 개인 금액은 그대로다', async () => {
    const eventId = await t.event({ amount: 40000 });
    const part = await legacyPaid(eventId, t.ctx.hong);
    await convert(eventId, { amount: 100000, paidAs: 'prereg' });
    const r = await t.row(part);
    assert.equal(r.payment_state, 'prereg_paid');
    assert.equal(r.prereg_paid_amount, 40000);
    assert.equal(r.amount_override, null);
  });

  test('목표보다 많이 낸 행과 정확히 낸 행은 개인 금액을 바꾸지 않는다', async () => {
    const eventId = await t.event({ amount: 100000 });
    const over = await legacyPaid(eventId, t.ctx.hong);
    await convert(eventId, { amount: 80000, prereg: 30000, discount: 10000 });
    const r = await t.row(over);
    assert.equal(r.paid_amount, 100000);
    assert.equal(r.amount_override, null);

    const eventId2 = await t.event({ amount: 100000 });
    const exact = await legacyPaid(eventId2, t.ctx.kim);
    await convert(eventId2, { amount: 100000 });
    assert.equal((await t.row(exact)).amount_override, null);
  });
});
