import { describe, expect, it } from 'vitest';

import { mapNmiResponse } from './map-response.js';

describe('mapNmiResponse', () => {
  it('maps an approval with its codes', () => {
    const result = mapNmiResponse({
      response: '1',
      responsetext: 'SUCCESS',
      response_code: '100',
      transactionid: '11223344',
      authcode: '123456',
      avsresponse: 'N',
      cvvresponse: 'M',
      cc_number: '4xxxxxxxxxxx1111',
    });
    expect(result).toMatchObject({
      status: 'approved',
      failureSource: null,
      providerTxnId: '11223344',
      authCode: '123456',
      cvvCheck: 'match',
    });
    expect(result.providerData).toEqual({ cc_number: '4xxxxxxxxxxx1111' });
  });

  it('maps response 2 to an issuer decline', () => {
    expect(
      mapNmiResponse({ response: '2', responsetext: 'DECLINE', response_code: '200' }),
    ).toMatchObject({
      status: 'declined',
      failureSource: 'issuer',
      declineCode: 'generic_decline',
    });
  });

  it.each([
    ['201', 'do_not_honor'],
    ['202', 'insufficient_funds'],
    ['223', 'expired_card'],
    ['252', 'lost_or_stolen_card'],
    ['261', 'stop_recurring'],
    ['262', 'stop_recurring'],
    ['264', 'retry_later'],
    ['260', 'generic_decline'],
    ['299', 'generic_decline'],
  ])('maps NMI decline %s to %s', (code, declineCode) => {
    expect(
      mapNmiResponse({ response: '2', responsetext: 'DECLINE', response_code: code }),
    ).toMatchObject({ status: 'declined', failureSource: 'issuer', declineCode });
  });

  it.each(['Duplicate transaction REFID:123', 'Duplicate order REFID:398412834'])(
    'maps a duplicate (%s) to a gateway rule, never a decline',
    (responsetext) => {
      expect(mapNmiResponse({ response: '3', responsetext, response_code: '300' })).toMatchObject({
        status: 'failed',
        failureSource: 'gateway_rule',
        declineCode: 'duplicate_transaction',
      });
    },
  );

  it('keeps a refused duplicate-window override a provider error', () => {
    expect(
      mapNmiResponse({
        response: '3',
        responsetext: 'Overriding Duplicate Threshold is not allowed for this processor REFID:1',
        response_code: '300',
      }),
    ).toMatchObject({ status: 'failed', declineCode: 'provider_error' });
  });

  it('maps an expired CVV alias (NMI got the alias text) to invalid card data', () => {
    expect(
      mapNmiResponse({
        response: '3',
        responsetext: 'CVV must be 3 or 4 digits',
        response_code: '300',
      }),
    ).toMatchObject({ status: 'failed', declineCode: 'invalid_card_data' });
  });

  it('maps any other error to a provider error', () => {
    expect(mapNmiResponse({ response: '3', responsetext: 'Authentication Failed' })).toMatchObject({
      status: 'failed',
      failureSource: 'provider_error',
    });
  });
});
