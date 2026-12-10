import { describe, expect, it } from 'vitest';

import { CVV_ALIAS, parseBody, RAW_CARD, redact, REDACTED } from './redact.js';

describe('redact', () => {
  it('never lets a raw card number through, in any field', () => {
    const out = redact({ card: { number: '4111 1111 1111 1111' }, note: 'card 4111111111111111' });
    expect(JSON.stringify(out)).not.toMatch(/4111/);
    expect(out).toEqual({ card: { number: RAW_CARD }, note: RAW_CARD });
  });

  it('keeps the card alias but hides the CVV alias', () => {
    const out = redact({
      card: { number: 'tok_sandbox_wbvGSpwH2Ut6uC5czr4MLE', cvv: 'tok_sandbox_irSMdFeLKqi66' },
    });
    expect(out).toEqual({ card: { number: 'tok_sandbox_wbvGSpwH2Ut6uC5czr4MLE', cvv: CVV_ALIAS } });
  });

  it('treats a raw CVV as raw card data', () => {
    expect(redact({ cvv: '999' })).toEqual({ cvv: RAW_CARD });
  });

  it('hides secrets, credentials and passwords', () => {
    const out = redact({
      authorization: 'Bearer sk_test_abc',
      password: 'hunter2',
      mfa_code: '123456',
      security_key: 'nmi-key',
      nested: { client_secret: 'x' },
    });
    expect(out).toEqual({
      authorization: REDACTED,
      password: REDACTED,
      mfa_code: REDACTED,
      security_key: REDACTED,
      nested: { client_secret: REDACTED },
    });
  });

  it('keeps ordinary values, including long ids that fail the card check', () => {
    const input = {
      order_id: '01a25a53-bdf9-7bd8-a0af-dc4e5b3f5be9',
      amount: '54.04',
      phone: '+15551234567',
    };
    expect(redact(input)).toEqual(input);
  });
});

describe('parseBody', () => {
  it('reads NMI answers whose values hold spaces', () => {
    const text =
      'response=1&responsetext=Transaction Void Successful&authcode=123456&transactionid=12914206644&avsresponse=&cvvresponse=&orderid=01a25f88-b412&type=void&response_code=100';
    expect(parseBody(text, 'text/html')).toMatchObject({
      response: '1',
      responsetext: 'Transaction Void Successful',
      type: 'void',
    });
  });

  it('reads a refused refund and a duplicate', () => {
    expect(
      parseBody(
        'response=3&responsetext=Voided Transaction Cannot be Refunded REFID:1&response_code=300',
        null,
      ),
    ).toMatchObject({
      response: '3',
      responsetext: 'Voided Transaction Cannot be Refunded REFID:1',
    });
    expect(
      parseBody('response=3&responsetext=Duplicate transaction REFID:2\n', null),
    ).toMatchObject({
      responsetext: 'Duplicate transaction REFID:2',
    });
  });

  it('keeps JSON as JSON and anything else as _raw', () => {
    expect(parseBody('{"a":1}', 'application/json')).toEqual({ a: 1 });
    expect(parseBody('<html>bad gateway</html>', 'text/html')).toEqual({
      _raw: '<html>bad gateway</html>',
    });
  });
});
