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

  test('undo refuses balance-first and clears whole-total both slots', async () => {
    const { rows: [event] } = await db.query(
      `insert into public.events
       (campus_id,title,amount,due_date,prereg_amount,prereg_discount,prereg_end_date)
       values ($1,'undo',100000,'2026-10-31',30000,10000,'2026-10-02')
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
    await asUser(db, admin,
      `select public.admin_undo_event_payment_paid($1,'full_paid')`,
      [payment.id]);
    const { rows } = await db.query(
      `select payment_state,is_paid,prereg_paid_at,prereg_deposit_id,
              confirmed_deposit_id,paid_amount
       from public.event_payments where id=$1`,
      [payment.id],
    );
    assert.deepEqual(rows[0], {
      payment_state: 'none',
      is_paid: false,
      prereg_paid_at: null,
      prereg_deposit_id: null,
      confirmed_deposit_id: null,
      paid_amount: null,
    });

    const { rows: [balanceEvent] } = await db.query(
      `insert into public.events
       (campus_id,title,amount,due_date,prereg_amount,prereg_discount,prereg_end_date)
       values ($1,'잔금취소',100000,'2026-10-31',30000,10000,'2026-10-02')
       returning id`,
      [kaist],
    );
    const { rows: [balancePayment] } = await db.query(
      `insert into public.event_payments (event_id,user_id)
       values ($1,$2) returning id`,
      [balanceEvent.id, member],
    );
    await asUser(db, admin,
      `select public.admin_set_event_payment_paid($1,'none','prereg')`,
      [balancePayment.id]);
    await asUser(db, admin,
      `select public.admin_set_event_payment_paid($1,'prereg_paid','balance')`,
      [balancePayment.id]);
    await asUser(db, admin,
      `select public.admin_undo_event_payment_paid($1,'full_paid')`,
      [balancePayment.id]);
    const { rows: [balanceAfter] } = await db.query(
      `select payment_state,is_paid,prereg_paid_at
       from public.event_payments where id=$1`,
      [balancePayment.id],
    );
    assert.deepEqual(balanceAfter, {
      payment_state: 'prereg_paid',
      is_paid: false,
      prereg_paid_at: balanceAfter.prereg_paid_at,
    });
  });

  test('CAS stale double confirm and member RPC denial', async () => {
    const { rows: [event] } = await db.query(
      `insert into public.events
       (campus_id,title,amount,due_date,prereg_amount,prereg_discount,prereg_end_date)
       values ($1,'CAS',100000,'2026-10-31',30000,10000,'2026-10-02')
       returning id`,
      [kaist],
    );
    const { rows: [payment] } = await db.query(
      `insert into public.event_payments (event_id,user_id)
       values ($1,$2) returning id`,
      [event.id, member],
    );
    await asUser(db, admin,
      `select public.admin_set_event_payment_paid($1,'none','prereg')`,
      [payment.id]);
    await assert.rejects(
      asUser(db, admin,
        `select public.admin_set_event_payment_paid($1,'none','prereg')`,
        [payment.id]),
      (e) => e.code === 'P0009',
    );
    await assert.rejects(
      asUser(db, member,
        `select public.admin_set_event_payment_paid($1,'none','prereg')`,
        [payment.id]),
      (e) => e.code === '42501',
    );
  });

  test('old event summary semantics stay unchanged', async () => {
    const { rows: [event] } = await db.query(
      `insert into public.events (campus_id,title,amount,due_date)
       values ($1,'legacy',50000,'2026-10-31') returning id`,
      [kaist],
    );
    const { rows: [payment] } = await db.query(
      `insert into public.event_payments (event_id,user_id,is_paid,paid_amount)
       values ($1,$2,true,50000) returning id`,
      [event.id, member],
    );
    const { rows } = await db.query(
      `select target_count,paid_count,collected_amount,expected_amount
       from public.event_payment_summaries where event_id=$1`,
      [event.id],
    );
    assert.deepEqual(rows[0], {
      target_count: 1,
      paid_count: 1,
      collected_amount: '50000',
      expected_amount: '50000',
    });
  });

  test('removing prereg target clears dangling deposit status', async () => {
    const { rows: [event] } = await db.query(
      `insert into public.events
       (campus_id,title,amount,due_date,prereg_amount,prereg_discount,prereg_end_date)
       values ($1,'delete',100000,'2026-10-31',30000,10000,'2026-10-02')
       returning id`,
      [kaist],
    );
    const { rows: [payment] } = await db.query(
      `insert into public.event_payments
       (event_id,user_id,prereg_paid_at,prereg_paid_amount)
       values ($1,$2,now(),30000) returning id`,
      [event.id, member],
    );
    const { rows: [deposit] } = await db.query(
      `insert into public.bank_deposits
       (campus_id,dedupe_key,raw_hash,bank_code,status,depositor_name,amount,deposited_at,received_at)
       values ($1,'prereg-delete','${'a'.repeat(64)}','toss','auto_matched','회원',30000,now(),now())
       returning id`,
      [kaist],
    );
    await db.query(
      `update public.event_payments set prereg_deposit_id=$2 where id=$1`,
      [payment.id, deposit.id],
    );
    await db.query(`delete from public.event_payments where id=$1`, [payment.id]);
    const { rows } = await db.query(
      `select status from public.bank_deposits where id=$1`,
      [deposit.id],
    );
    assert.equal(rows[0].status, 'undone');
  });
});
