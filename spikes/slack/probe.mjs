import {execFileSync} from 'node:child_process';

const secret = account => execFileSync('/usr/bin/security',
  ['find-generic-password', '-s', 'local.limytodo.slacktest', '-a', account, '-w'],
  {encoding: 'utf8'}).trim();
const user = secret('user');
const app = secret('app');
const log = (...parts) => console.log(new Date().toISOString(), ...parts);

const call = async (method, token = user, params = {}) => {
  const response = await fetch(`https://slack.com/api/${method}`, {
    method: 'POST',
    headers: {authorization: `Bearer ${token}`, 'content-type': 'application/x-www-form-urlencoded'},
    body: new URLSearchParams(params),
  });
  return {body: await response.json(), scopes: response.headers.get('x-oauth-scopes')};
};

const who = await call('auth.test');
if (!who.body.ok) throw new Error(`auth.test: ${who.body.error}`);
const me = who.body.user_id;
log('signed in, scopes:', who.scopes);

for (const [method, params] of [
  ['users.conversations', {types: 'im,mpim,private_channel,public_channel', limit: '200'}],
  ['reactions.list', {limit: '5'}],
  ['search.messages', {query: `<@${me}>`, count: '5', sort: 'timestamp'}],
  ['search.messages', {query: 'from:me', count: '5', sort: 'timestamp'}],
  ['todos.list', {}],
]) {
  const {body} = await call(method, user, params);
  const size = body.channels?.length ?? body.items?.length ?? body.messages?.total ?? body.todos?.length;
  log(method, params.query ? (params.query === 'from:me' ? 'from me' : 'mentions') : '',
    body.ok ? `ok, ${size ?? 'unknown'} results` : `error ${body.error}`);
}

const describe = event => {
  if (event.type.startsWith('reaction_')) {
    return `${event.type} by ${event.user === me ? 'me' : 'someone else'}`;
  }
  const inner = event.message ?? event;
  return [
    event.type, event.channel_type, event.subtype ?? 'plain',
    inner.user === me ? 'from me' : 'from someone else',
    inner.thread_ts && inner.thread_ts !== inner.ts ? 'thread reply' : 'top level',
    inner.text?.includes(`<@${me}>`) ? 'mentions me' : 'no mention',
  ].join(', ');
};

const connect = async () => {
  const {body} = await call('apps.connections.open', app);
  if (!body.ok) throw new Error(`apps.connections.open: ${body.error}`);
  const socket = new WebSocket(body.url);
  socket.onmessage = ({data}) => {
    const message = JSON.parse(data);
    if (message.envelope_id) socket.send(JSON.stringify({envelope_id: message.envelope_id}));
    if (message.type === 'hello') return log('socket connected');
    if (message.type === 'events_api') {
      const late = Math.round(Date.now() / 1000 - message.payload.event_time);
      return log(describe(message.payload.event), `retry ${message.retry_attempt ?? 0}, ${late}s after sending`);
    }
    log('socket message', message.type, message.reason ?? '');
  };
  socket.onclose = () => {
    log('socket closed, reconnecting');
    setTimeout(() => connect().catch(error => {
      log('reconnect failed', error.message);
      setTimeout(connect, 10000);
    }), 1000);
  };
};
await connect();
