import { describe, expect, it } from 'vitest';

import { parseQueryXml, resultFromAction } from './query.js';

// Shaped like the sandbox's real answer (10 Dec), personal fields left out
const VOIDED_SALE = `<?xml version="1.0" encoding="UTF-8"?>
<nm_response>
	<transaction>
		<transaction_id>12914206644</transaction_id>
		<transaction_type>cc</transaction_type>
		<condition>canceled</condition>
		<order_id>01a25f88-dfab-753f-a048-16a018bc4940</order_id>
		<authorization_code>123456</authorization_code>
		<cc_number>5xxxxxxxxxxx1111</cc_number>
		<avs_response>N</avs_response>
		<csc_response>M</csc_response>
		<action>
			<amount>49.99</amount>
			<action_type>sale</action_type>
			<date>20261210103827</date>
			<success>1</success>
			<response_text>SUCCESS</response_text>
			<response_code>100</response_code>
		</action>
		<action>
			<amount>49.99</amount>
			<action_type>void</action_type>
			<date>20261210103848</date>
			<success>1</success>
			<response_text>Transaction Void Successful &amp; done</response_text>
			<response_code>100</response_code>
		</action>
	</transaction>
</nm_response>`;

const action = (success: '0' | '1', code: string, text: string) =>
  `<nm_response><transaction><transaction_id>1</transaction_id><order_id>o</order_id><action><amount>0.50</amount><action_type>sale</action_type><success>${success}</success><response_text>${text}</response_text><response_code>${code}</response_code></action></transaction></nm_response>`;

describe('NMI query answers', () => {
  it('reads a record and its actions', () => {
    const [record] = parseQueryXml(VOIDED_SALE) ?? [];
    expect(record).toMatchObject({
      transactionId: '12914206644',
      orderId: '01a25f88-dfab-753f-a048-16a018bc4940',
      condition: 'canceled',
      authCode: '123456',
      cvvResponse: 'M',
    });
    expect(record?.actions.map((a) => [a.type, a.success])).toEqual([
      ['sale', true],
      ['void', true],
    ]);
    expect(record?.actions[1]?.responseText).toBe('Transaction Void Successful & done');
  });

  it('reads "nothing found" as no records, and an error or a web page as unreadable', () => {
    expect(parseQueryXml('<?xml version="1.0"?>\n<nm_response>\n</nm_response>')).toEqual([]);
    expect(
      parseQueryXml('<nm_response><error_response>Invalid key</error_response></nm_response>'),
    ).toBeNull();
    expect(parseQueryXml('<html>502 Bad Gateway</html>')).toBeNull();
  });

  it('maps an action like a live answer: approved, bank decline, NMI rule, processor error', () => {
    const map = (xml: string) => {
      const [record] = parseQueryXml(xml) ?? [];
      if (!record?.actions[0]) {
        throw new Error('no action');
      }
      return resultFromAction(record, record.actions[0]);
    };
    expect(map(action('1', '100', 'SUCCESS'))).toMatchObject({
      status: 'approved',
      providerTxnId: '1',
    });
    expect(map(action('0', '200', 'DECLINE'))).toMatchObject({
      status: 'declined',
      declineCode: 'generic_decline',
    });
    expect(map(action('0', '300', 'Duplicate transaction REFID:1'))).toMatchObject({
      status: 'failed',
      declineCode: 'duplicate_transaction',
    });
    expect(map(action('0', '400', 'Transaction error'))).toMatchObject({
      status: 'failed',
      failureSource: 'provider_error',
    });
  });
});
