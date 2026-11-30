import assert from 'node:assert/strict';
import { before, describe, test } from 'node:test';

import { campusId, createDb, createUser, asUser } from './helpers.mjs';

let db;
let kaist;
let admin;
let member;

before(async () => {
  db = await createDb();
  kaist = await campusId(db, 'kaist');
  admin = await createUser(db, {
    studentId: '20260001',
    name: '관리자',
    role: 'campus_admin',
  });
  member = await createUser(db, {
    studentId: '20260002',
    name: '회원',
  });
});

describe('event pre-registration', () => {
  test('constraints require complete settings and valid amounts', async () => {
    await assert.rejects(db.query(
      `insert into public.events
       (campus_id,title,amount,due_date,prereg_amount)
       values ($1,'bad',100000,'2026-10-31',30000)`,
      [kaist],
    ));
  });

  test('period and state transitions use the single amount function', async () => {
    const { rows: [event] } = await db.query(
      `insert into public.events
       (campus_id,title,amount,due_date,prereg_amount,prereg_discount,prereg_end_date)
       values ($1,'MT',100000,'2026-10-31',30000,10000,'2026-10-02')
       returning id`,
      [kaist],
    );
    const { rows: [payment] } = await db.query(
      `insert into public.event_payments (event_id,user_id)
       values ($1,$2) returning id`,
      [event.id, member],
    );

    const endDay = await db.query(
      `select * from public.get_event_payment_amount($1,$2,'2026-10-02'::date)`,
      [event.id, payment.id],
    );
    assert.deepEqual(endDay.rows[0], {
      period: 'prereg',
      payable_type: 'prereg',
      expected_amount: 30000,
      remaining: 30000,
    });

    await asUser(db, admin,
      `select public.admin_set_event_payment_paid($1,'none','prereg')`,
      [payment.id]);
    const prereg = await db.query(
      `select payment_state,prereg_paid_amount from public.event_payments where id=$1`,
      [payment.id],
    );
    assert.deepEqual(prereg.rows[0], {
      payment_state: 'prereg_paid',
      prereg_paid_amount: 30000,
    });

    await asUser(db, admin,
      `select public.admin_set_event_payment_paid($1,'prereg_paid','balance')`,
      [payment.id]);
    const full = await db.query(
      `select payment_state,is_paid,paid_amount from public.event_payments where id=$1`,
      [payment.id],
    );
    assert.deepEqual(full.rows[0], {
      payment_state: 'full_paid',
      is_paid: true,
      paid_amount: 60000,
    });
  });

  test('whole discounted total confirms prereg and full together', async () => {
    const { rows: [event] } = await db.query(
      `insert into public.events
       (campus_id,title,amount,due_date,prereg_amount,prereg_discount,prereg_end_date)
       values ($1,'합산',100000,'2026-10-31',30000,10000,'2026-10-02')
       returning id`,
      [kaist],
    );
    const { rows: [payment] } = await db.query(
      `insert into public.event_payments (event_id,user_id)
       values ($1,$2) returning id`,
      [event.id, member],
    );
    await asUser(db, admin,
      `select public.admin_set_event_payment_paid($1,'none','prereg_and_balance')`,
      [payment.id]);
    const { rows } = await db.query(
      `select payment_state,prereg_paid_amount,paid_amount,is_paid
       from public.event_payments where id=$1`,
      [payment.id],
    );
    assert.deepEqual(rows[0], {
      payment_state: 'full_paid',
      prereg_paid_amount: 30000,
      paid_amount: 90000,
      is_paid: true,
    });
  });

  test('override below discount guard returns zero and remains manual', async () => {
    const { rows: [event] } = await db.query(
      `insert into public.events
       (campus_id,title,amount,due_date,prereg_amount,prereg_discount,prereg_end_date)
       values ($1,'조정',40000,'2026-10-31',10000,10000,'2026-10-02')
       returning id`,
      [kaist],
    );
    const { rows: [payment] } = await db.query(
      `insert into public.event_payments (event_id,user_id,amount_override)
       values ($1,$2,20000) returning id`,
      [event.id, member],
    );
    const { rows } = await db.query(
      `select * from public.get_event_payment_amount($1,$2,'2026-10-03'::date)`,
      [event.id, payment.id],
    );
    assert.equal(rows[0].period, 'none');
    assert.equal(rows[0].expected_amount, 0);
  });
});
