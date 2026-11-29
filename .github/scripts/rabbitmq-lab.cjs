const assert = require('node:assert/strict');
const { setTimeout: delay } = require('node:timers/promises');
const amqp = require('../../application/node_modules/amqplib');

const [action, argument, previousLeader] = process.argv.slice(2);
const { RABBIT_USER, RABBIT_PASSWORD, LAB_RUN_ID } = process.env;
const queue = 'p31-recovery';
const message = (phase) => Buffer.from(`${LAB_RUN_ID}:${phase}`);

async function status() {
  const credentials = Buffer.from(`${RABBIT_USER}:${RABBIT_PASSWORD}`).toString('base64');
  for (let attempt = 0; attempt < 50; attempt++) {
    const response = await fetch(`http://127.0.0.1:15672/api/queues/%2F/${queue}`, {
      headers: { Authorization: `Basic ${credentials}` },
      signal: AbortSignal.timeout(3000),
    });
    if (response.ok) {
      const { type, durable, leader, members, online } = await response.json();
      const pod = leader?.split('@')[1]?.split('.')[0];
      if (type === 'quorum' && durable && new Set(members).size === 3
          && new Set(online).size === Number(argument) && online.includes(leader)
          && pod !== previousLeader) {
        console.log(JSON.stringify({ type, durable, leader, members, online }));
        return;
      }
    }
    await delay(1500);
  }
  throw new Error(`Expected a quorum leader and ${argument} online members`);
}

async function main() {
  if (action === 'status') return status();
  const connection = await amqp.connect({
    protocol: 'amqp', hostname: '127.0.0.1', username: RABBIT_USER, password: RABBIT_PASSWORD,
  });
  try {
    const channel = await connection.createConfirmChannel();
    if (action === 'seed') {
      await channel.assertQueue(queue, { durable: true, arguments: { 'x-queue-type': 'quorum' } });
    }
    if (action === 'seed' || action === 'publish') {
      const phase = action === 'seed' ? 'before' : argument;
      let returned = false;
      channel.on('return', () => { returned = true; });
      channel.sendToQueue(queue, message(phase), { persistent: true, mandatory: true });
      await channel.waitForConfirms();
      assert.equal(returned, false, 'Unroutable message');
      console.log(`Publisher confirm received for ${phase}`);
    } else {
      assert.equal(action, 'consume');
      const delivery = await channel.get(queue, { noAck: false });
      assert.ok(delivery, 'Expected a persisted message');
      assert.deepEqual(delivery.content, message(argument));
      assert.equal(delivery.properties.deliveryMode, 2);
      channel.ack(delivery);
      console.log(`Recovered and acknowledged ${argument}`);
    }
    await channel.close();
  } finally {
    await connection.close();
  }
}

main().catch((error) => {
  console.error(error.message);
  process.exitCode = 1;
});
