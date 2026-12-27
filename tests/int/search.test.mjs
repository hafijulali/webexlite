import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { test } from 'node:test';
import { chromium } from 'playwright';

const phrase = 'Webex space for';
const publicRelease = 'https://api.github.com/repos/hafijulali/webexlite/releases/latest';
const fixturePaths = {
  'room-details': ['/v1/rooms/'],
  'group-status': ['/v1/rooms/'],
  'direct-presence': ['/v1/people/me', '/v1/memberships', '/v1/people/'],
  'history': ['/v1/messages', '/v1/people/me'],
  'exact-message': ['/v1/messages', '/v1/messages/', '/v1/people/me'],
  'thread': ['/v1/messages', '/v1/messages/', '/v1/people/me'],
  'self-profile': ['/v1/people/me'],
  'person-profile': ['/v1/people'],
  'memberships': ['/v1/memberships'],
  'meeting-details': ['/v1/meetings/'],
  'recovery': ['/v1/messages'],
  'notification-rest': ['/v1/people/me', '/v1/people/', '/v1/rooms/', '/v1/messages/'],
  'rest-poll': ['/v1/people/me', '/v1/people/', '/v1/rooms', '/v1/rooms/', '/v1/messages', '/v1/messages/'],
  'attachment': ['/v1/contents/'],
};
const searchPaths = new Set(['/v1/rooms', '/v1/people', '/v1/messages']);

class CheckFailed extends Error {}

function check(condition, explanation) {
  if (!condition) throw new CheckFailed(explanation);
}

async function openProxy(proxy) {
  const output = createInterface({input: proxy.stdout});
  const signal = AbortSignal.timeout(10000);
  try {
    const response = await Promise.race([
      once(output, 'line', {signal}).then(([line]) => JSON.parse(line)),
      once(proxy, 'exit', {signal}).then(() => null),
    ]);
    check(Number.isInteger(response?.port) && typeof response.capability === 'string',
      'Could not read local proxy readiness. Verify saved Webex access.');
    return response;
  } finally {
    output.close();
  }
}

async function routeWebex(context, origin, capability, requests, isArmed, paths, mutation, flow) {
  await context.route('**/*', async route => {
    const request = route.request();
    const url = new URL(request.url());
    if (url.origin === origin && url.pathname !== '/search-proxy') {
      return route.continue();
    }
    const prefix = fixturePaths[flow]?.find(path => path.endsWith('/') && url.pathname.startsWith(path));
    const approvedPath = paths.has(url.pathname) || prefix ||
      (mutation && url.pathname.startsWith('/v1/messages/'));
    const publicMetadata = flow === 'update' && url.href === publicRelease;
    if (!isArmed() || (!publicMetadata && (url.origin !== 'https://webexapis.com' || !approvedPath))) {
      return route.abort();
    }

    const headers = {
      'access-control-allow-origin': origin,
      'access-control-allow-headers': 'authorization, content-type, user-agent, accept',
      'access-control-allow-methods': mutation ? 'GET, POST, DELETE, OPTIONS' : 'GET, HEAD, OPTIONS',
      'access-control-expose-headers': 'Link',
      'cache-control': 'no-store',
    };
    if (request.method() === 'OPTIONS') return route.fulfill({status: 204, headers});
    const method = request.method();
    if (method !== 'GET' && !(flow === 'attachment' && method === 'HEAD') &&
      !(mutation && ['POST', 'DELETE'].includes(method))) {
      return route.abort();
    }

    const path = publicMetadata ? '/releases/latest' : paths.has(url.pathname) ? url.pathname
      : prefix ? prefix + ':fixture' : '/v1/messages/:created';
    const metric = {method, path, status: null};
    if (url.pathname === '/v1/messages' && url.searchParams.has('parentId')) metric.thread = true;
    if (url.pathname === '/v1/messages' && url.searchParams.has('before')) metric.older = true;
    requests.push(metric);
    try {
      if (publicMetadata) {
        const response = await fetch(publicRelease, {
          headers: {'Accept': 'application/vnd.github+json', 'User-Agent': 'WebexLite-Integration'},
          redirect: 'error', signal: AbortSignal.timeout(25000),
        });
        metric.status = response.status;
        headers['content-type'] = response.headers.get('Content-Type') ?? 'application/json';
        return route.fulfill({
          status: metric.status, headers, body: Buffer.from(await response.arrayBuffer()),
        });
      }
      const response = await fetch(origin + '/search-proxy', {
        method: 'POST',
        headers: {'X-Local-Capability': capability},
        body: JSON.stringify({
          method, url: url.href, body: method === 'POST' ? request.postDataJSON() : undefined,
        }),
        redirect: 'error',
        signal: AbortSignal.timeout(25000),
      });
      if (!response.ok) {
        metric.proxyStatus = response.status;
        return route.fulfill({status: 502, headers});
      }
      metric.status = Number(response.headers.get('X-Upstream-Status'));
      const link = response.headers.get('Link');
      if (link) headers.link = link;
      headers['content-type'] = response.headers.get('Content-Type') ?? 'application/json';
      return route.fulfill({
        status: metric.status,
        headers,
        body: Buffer.from(await response.arrayBuffer()),
      });
    } catch {
      metric.forwardingFailed = true;
      await route.abort().catch(() => {});
    }
  });
}

async function enterExactQuery(page) {
  const field = page.getByRole('textbox', {name: 'Find a space or person'});
  await field.waitFor({timeout: 15000});
  // Pointer focus and a local edit transition Flutter from its semantic
  // control to the actual editing input before inserting the complete phrase.
  const box = await field.boundingBox();
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
  await page.waitForFunction(() => document.activeElement.tagName === 'INPUT');
  await page.keyboard.type('xx', {delay: 50});
  await page.waitForFunction(() => window.liveSearchStates.length > 0);
  await page.keyboard.press('ControlOrMeta+A');
  await page.keyboard.insertText(phrase);
}

const readPaths = {
  rooms: '/v1/rooms',
  teams: '/v1/teams',
  meetings: '/v1/meetings',
  calls: '/v1/telephony/calls/history',
};

async function withLivePage(flow, paths, run) {
  const proxy = spawn('python3', ['-B', 'live_proxy.py'], {
    stdio: ['ignore', 'pipe', 'inherit'],
    env: {...process.env, WEBEX_LIVE_FLOW: flow},
  });
  let browser;
  let context;
  let stage = 'start loopback proxy';
  let armed = false;
  const requests = [];
  let control;
  const mutation = ['mutation', 'thread-mutation'].includes(flow);
  try {
    const {port, capability} = await openProxy(proxy);
    const origin = 'http://127.0.0.1:' + port;
    control = async path => {
      const response = await fetch(origin + path, {
        method: 'POST', headers: {'X-Local-Capability': capability},
        redirect: 'error', signal: AbortSignal.timeout(45000),
      });
      check(response.ok, 'The guarded proxy action failed.');
      return response.json();
    };
    const disposable = mutation ? await control('/disposable') : null;
    const fixture = Object.hasOwn(fixturePaths, flow) ? await control('/fixture')
      : flow === 'update' ? {flow} : null;
    stage = 'launch clean Chromium context';
    browser = await chromium.launch({
      executablePath: process.env.WEBEX_CHROME_PATH,
      headless: true,
      args: ['--disable-background-networking', '--disable-component-update',
        '--disable-sync', '--disable-disk-cache', '--disk-cache-size=0'],
    });
    context = await browser.newContext({
      serviceWorkers: 'block', viewport: {width: 1280, height: 900},
    });
    await context.addInitScript(({room, parent, fixture}) => {
      window.liveSearchStates = [];
      window.liveReadStates = [];
      window.recordLiveSearchState = value => window.liveSearchStates.push(JSON.parse(value));
      window.recordLiveReadState = value => window.liveReadStates.push(JSON.parse(value));
      window.liveMutationRoom = room;
      window.liveMutationParent = parent;
      window.liveFixture = fixture === null ? null : JSON.stringify(fixture);
    }, {room: disposable?.room ?? null, parent: disposable?.parent ?? null, fixture});
    await routeWebex(context, origin, capability, requests, () => armed, paths, mutation, flow);
    const page = await context.newPage();
    page.setDefaultTimeout(15000);
    stage = 'open WebexLite Home';
    armed = fixture !== null;
    check((await page.goto(origin))?.ok(), 'Local Flutter build did not load.');
    try {
      await run({
        page, requests, disposable, fixture, control,
        setStage: value => { stage = value; },
        arm: () => { armed = true; },
      });
    } catch (error) {
      if (fixture) console.log(flow + ' endpoint statuses: ' + JSON.stringify(requests));
      throw error;
    }
  } catch (error) {
    if (error instanceof CheckFailed) throw error;
    // Playwright errors may include DOM contents or URLs with account data.
    const timeout = error?.name === 'TimeoutError';
    throw new CheckFailed(stage + (timeout ? ' timed out before the UI settled.' : ' failed.'));
  } finally {
    if (context) await context.close().catch(() => {});
    if (browser) await browser.close().catch(() => {});
    try {
      if (mutation && control) {
        const cleanup = await control('/cleanup').catch(() => null);
        check(cleanup?.cleaned, 'Could not confirm cleanup of the new test message.');
      }
    } finally {
      proxy.kill();
    }
  }
}

test('live global search decodes successful Webex pages and keeps paging usable', {
  skip: process.env.WEBEX_LIVE_SEARCH !== '1',
  timeout: 150000,
}, async () => {
  await withLivePage('search', searchPaths, async ({page, requests, setStage, arm}) => {
    const last = () => page.evaluate(() => window.liveSearchStates.at(-1));
    const more = page.getByRole('button', {name: 'Load more', exact: true});
    setStage('search locally');
    await enterExactQuery(page);
    await page.waitForFunction(() => {
      const state = window.liveSearchStates.at(-1);
      return state?.exactQuery && !state.loading;
    });
    await more.waitFor();
    check(requests.length === 0, 'Entering the exact query should leave remote search idle.');
    console.log('Before Load more: UI settled with no upstream search requests.');
    arm();
    for (let click = 1; click <= 3; click++) {
      if (!(await last()).hasMore) break;
      const stage = 'Load more ' + click;
      setStage(stage);
      const before = requests.length;
      const offset = await page.evaluate(() => window.liveSearchStates.length);
      await more.click();
      await page.waitForFunction(start => {
        const updates = window.liveSearchStates.slice(start);
        const current = updates.at(-1);
        return updates.some(state => state.loading) && current?.exactQuery && !current.loading;
      }, offset, {timeout: 45000});

      const batch = requests.slice(before);
      console.log(stage + ' endpoint statuses: ' + JSON.stringify(batch));
      check(batch.length > 0, stage + ' did not reach the Webex proxy.');
      check(batch.every(item => item.status >= 200 && item.status < 300 && !item.forwardingFailed),
        stage + ' did not receive successful upstream pages. See endpoint statuses.');
      const state = await last();
      if (state.incomplete) {
        const retry = page.getByRole('button', {name: 'Try again', exact: true});
        await retry.waitFor();
        throw new CheckFailed(stage + ' showed Try again after successful upstream pages.');
      }
      if (state.hasMore) await more.waitFor();
      console.log(stage + ': decoded and settled; visible result count ' + state.resultCount + '.');
    }

    check([...searchPaths].every(path => requests.some(request => request.path === path)),
      'The account did not provide all three sources, including at least one room for message search.');
  });
});

const workspaceFlows = [
  ['rooms', 'Refresh spaces'],
  ['teams', 'Teams'],
  ['meetings', 'Meetings'],
  ['calls', 'Calls'],
];

for (const [flow, label] of workspaceFlows) {
  test('live workspace ' + flow + ' honors the API result', {
    skip: process.env.WEBEX_LIVE_READ !== '1',
    timeout: 90000,
  }, async t => {
    await withLivePage(flow, new Set([readPaths[flow]]), async ({page, requests, setStage, arm}) => {
      setStage('open ' + flow);
      arm();
      const action = flow === 'rooms'
        ? page.getByRole('button', {name: label, exact: true})
        : page.getByRole('button', {name: new RegExp('^' + label + ' Tab ')});
      await action.first().click();
      setStage('wait for ' + flow + ' data');

      let state;
      if (flow === 'teams') {
        const list = page.getByRole('textbox', {name: 'Find a team'});
        const empty = page.locator('[aria-label="You are not a member of any teams."]')
          .or(page.getByText('You are not a member of any teams.', {exact: true}));
        const retry = page.getByRole('button', {name: 'Retry', exact: true});
        await list.or(empty).or(retry).first().waitFor();
        state = {failed: await retry.isVisible()};
      } else {
        const settled = await page.waitForFunction(target => {
          const state = window.liveReadStates.findLast(entry => entry.flow === target);
          return state && !state.loading ? state : false;
        }, flow, {timeout: 45000});
        state = await settled.jsonValue();
      }

      console.log(flow + ' endpoint statuses: ' + JSON.stringify(requests));
      check(requests.length > 0, flow + ' did not reach Webex.');
      const denied = requests.some(item => item.status === 403);
      if (denied && flow !== 'rooms') {
        check(state.failed, flow + ' presented denied access as successful data.');
        t.skip('Saved account receives HTTP 403. The UI surfaced the failure.');
        return;
      }
      if (flow === 'calls' && requests.some(item => item.status === 400)) {
        check(state.failed, 'Calls presented HTTP 400 as successful history.');
        const access = page.getByRole('button', {name: 'Check access again'});
        if (await access.isVisible()) {
          t.skip('Webex Calling access was rejected. The UI surfaced the access error.');
          return;
        }
      }
      check(requests.every(item => item.status >= 200 && item.status < 300 && !item.forwardingFailed),
        flow + ' did not receive successful upstream pages.');
      check(!state.failed, flow + ' rejected successful upstream data.');
      console.log(flow + ' rendered a settled results or empty state.');
    });
  });
}

for (const [flow, toggle, action] of [
  ['mutation', 'WEBEX_LIVE_MUTATIONS', 'message'],
  ['thread-mutation', 'WEBEX_LIVE_THREAD_REPLY', 'thread reply'],
]) {
  test('disposable room composer sends and deletes one test ' + action, {
    skip: process.env[toggle] !== '1',
    timeout: 150000,
  }, async () => {
    await withLivePage(flow, new Set(['/v1/messages']),
    async ({page, requests, setStage, arm, disposable, control}) => {
      setStage('open verified disposable composer');
      const field = page.getByRole('textbox', {name: 'Write a message'});
      await field.waitFor();
      const box = await field.boundingBox();
      await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
      await page.waitForFunction(() => document.activeElement.tagName === 'INPUT' ||
        document.activeElement.tagName === 'TEXTAREA');
      await page.keyboard.type('xx', {delay: 50});
      await page.keyboard.press('ControlOrMeta+A');
      await page.keyboard.insertText(disposable.marker);

      setStage('send one guarded test message');
      arm();
      await page.getByRole('button', {name: 'Send message', exact: true}).click();
      await page.getByRole('button', {name: 'Delete test message', exact: true}).waitFor();
      check(requests.length === 1 && requests[0].method === 'POST' &&
        requests[0].status >= 200 && requests[0].status < 300,
      'Expected one successful create from the composer.');
      const {created} = await control('/disposable');
      check(typeof created === 'string' && created.length > 0,
        'Proxy did not verify ownership of the newly created message.');

      setStage('delete only the verified new message');
      await page.evaluate(id => { window.liveMutationMessage = id; }, created);
      await page.getByRole('button', {name: 'Delete test message', exact: true}).click();
      await page.getByText('Test message deleted', {exact: true})
        .or(page.locator('[aria-label="Test message deleted"]')).first().waitFor();
      check(requests.length === 2 && requests[1].method === 'DELETE' &&
        requests[1].status >= 200 && requests[1].status < 300,
      'Expected production SDK deletion of the single test-created message.');
      console.log('Disposable message create/delete statuses: ' + JSON.stringify(requests));
    });
});
}

function fixtureInput(flow, field) {
  const specific = 'WEBEX_FIXTURE_' + flow.toUpperCase().replaceAll('-', '_') + '_' + field;
  return process.env[specific] ?? process.env['WEBEX_FIXTURE_' + field];
}

async function waitForFixture(condition, message, timeout = 12000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    if (await condition()) return;
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  throw new CheckFailed(message);
}

async function visibleFixtureText(page, text, description) {
  // The accessibility tree may contain user data. Only the assertion outcome
  // leaves this function, including on failure.
  await waitForFixture(async () => (await page.locator('body').ariaSnapshot()).includes(text),
    description + ' did not appear in the UI.');
}

async function typeIntoFlutter(page, field, text) {
  await field.waitFor();
  const box = await field.boundingBox();
  await page.mouse.click(box.x + box.width / 2, box.y + box.height / 2);
  await page.waitForFunction(() => ['INPUT', 'TEXTAREA'].includes(document.activeElement.tagName));
  await page.keyboard.type('xx', {delay: 50});
  await page.keyboard.press('ControlOrMeta+A');
  await page.keyboard.insertText(text);
}

const fixtureTests = [
  {
    flow: 'self-profile', needs: [], expect: ['/v1/people/me'],
    run: async ({page}) => visibleFixtureText(page, 'Display Name', 'Saved account profile'),
  },
  {
    flow: 'person-profile', needs: ['PERSON_EMAIL'], expect: ['/v1/people'],
    run: async ({page, fixture}) => visibleFixtureText(page, fixture.email, 'Fixture People result'),
  },
  {
    flow: 'room-details', needs: ['ROOM_ID'], expect: ['/v1/rooms/:fixture'],
    run: async ({page, fixture}) => visibleFixtureText(page, fixture.room, 'Exact room detail'),
  },
  {
    flow: 'group-status', needs: ['ROOM_ID'], expect: ['/v1/rooms/:fixture'],
    run: async ({page}) => {
      await page.getByRole('button', {name: 'Read room status'}).click();
      await visibleFixtureText(page, 'Room status API completed', 'Generated group status');
    },
  },
  {
    flow: 'direct-presence', needs: ['ROOM_ID', 'PEER_ID'],
    expect: ['/v1/people/me', '/v1/memberships', '/v1/people/:fixture'],
    run: async ({page}) => {
      await page.getByRole('button', {name: 'Read room status'}).click();
      await visibleFixtureText(page, 'Room status API completed', 'Generated direct presence');
    },
  },
  {
    flow: 'history', needs: ['ROOM_ID', 'TEXT'], expect: ['/v1/messages'],
    run: async ({page, fixture, requests}) => {
      await visibleFixtureText(page, fixture.marker, 'Seeded message in room history');
      const start = requests.length;
      await page.getByRole('button', {name: 'Search conversation', exact: true}).click();
      await typeIntoFlutter(page, page.getByRole('textbox', {name: 'Search this conversation'}), fixture.marker);
      await page.keyboard.press('Enter');
      await waitForFixture(() => requests.slice(start).some(r => r.path === '/v1/messages' && r.status === 200),
        'Conversation search did not read the fixture room.');
      await visibleFixtureText(page, fixture.marker, 'Scoped search result');
    },
  },
  {
    flow: 'exact-message', needs: ['ROOM_ID', 'MESSAGE_ID', 'TEXT'],
    expect: ['/v1/messages', '/v1/messages/:fixture'],
    run: async ({page, fixture}) => visibleFixtureText(page, fixture.marker, 'Revalidated exact message'),
  },
  {
    flow: 'thread', needs: ['ROOM_ID', 'MESSAGE_ID', 'PARENT_ID', 'TEXT'],
    expect: ['/v1/messages', '/v1/messages/:fixture'],
    run: async ({page, fixture, requests}) => {
      await visibleFixtureText(page, fixture.marker, 'Revalidated thread reply');
      await page.getByRole('button', {name: 'Hide replies', exact: true}).first().click();
      await page.getByRole('button', {name: 'View replies', exact: true}).first().click();
      await waitForFixture(() => requests.some(r => r.thread && r.status === 200),
        'The thread did not request replies for the fixture parent.');
      await visibleFixtureText(page, fixture.marker, 'Reply after opening the thread');
      const more = page.getByRole('button', {name: 'Load older replies', exact: true});
      if (await more.isVisible()) {
        const count = requests.filter(r => r.thread).length;
        await more.click();
        await waitForFixture(() => requests.filter(r => r.thread && r.status === 200).length > count,
          'Thread pagination did not load the supplied next page.');
      }
      check(!await page.getByRole('button', {name: 'Retry replies', exact: true}).isVisible(),
        'The thread UI rejected successful replies.');
    },
  },
  {
    flow: 'memberships', needs: ['ROOM_ID', 'TEXT'], expect: ['/v1/memberships'],
    run: async ({page, fixture}) => {
      await typeIntoFlutter(page, page.getByRole('textbox', {name: 'Write a message'}), '@');
      await visibleFixtureText(page, fixture.marker, 'Fixture member in the mention picker');
    },
  },
  {
    flow: 'meeting-details', needs: ['MEETING_ID'], expect: ['/v1/meetings/:fixture'],
    run: async ({page}) => visibleFixtureText(page, 'Start Time', 'Decoded meeting details'),
  },
  {
    flow: 'recovery', needs: ['ROOM_ID'], expect: ['/v1/messages'],
    run: async ({page, requests}) => {
      await page.getByRole('button', {name: 'Read recovery page'}).click();
      await visibleFixtureText(page, 'Recovery page 1 decoded:', 'Generated recovery history');
      const next = page.getByRole('button', {name: 'Read next recovery page'});
      if (await next.isVisible()) {
        const count = requests.length;
        await next.click();
        await waitForFixture(() => requests.slice(count).some(r => r.status === 200),
          'Recovery did not request the next fixture page.');
        await visibleFixtureText(page, 'Recovery page 2 decoded:', 'Generated recovery continuation');
      }
    },
  },
  {
    flow: 'notification-rest', needs: ['ROOM_ID', 'MESSAGE_ID', 'SENDER_ID', 'TEXT'],
    expect: ['/v1/people/me', '/v1/rooms/:fixture', '/v1/messages/:fixture'],
    run: async ({page}) => {
      await page.getByRole('button', {name: 'Verify notification fixture'}).click();
      await visibleFixtureText(page, 'Verified notification sent to test sink', 'REST-verified notification');
    },
  },
  {
    flow: 'rest-poll', needs: ['ROOM_ID', 'SENDER_ID', 'TEXT'],
    expect: ['/v1/rooms', '/v1/people/me', '/v1/messages', '/v1/messages/:fixture'],
    run: async ({page}) => {
      await page.getByRole('button', {name: 'Start fixture REST polling'}).click();
      await visibleFixtureText(page, 'Watching fixture room', 'REST polling start');
      console.log('REST polling started. Waiting for the separately arranged incoming fixture.');
      await waitForFixture(async () => {
        const tree = await page.locator('body').ariaSnapshot();
        return tree.includes('REST poll delivered the fixture');
      }, 'No qualifying incoming fixture was delivered before polling timed out.', 65000);
    },
  },
  {
    flow: 'attachment', needs: ['CONTENT_ID'], expect: ['/v1/contents/:fixture'],
    run: async ({page, requests}) => {
      await page.getByRole('button', {name: 'Read attachment metadata'}).click();
      await visibleFixtureText(page, 'Attachment metadata decoded', 'Production attachment HEAD');
      check(requests.every(r => r.method === 'HEAD'), 'Attachment test fetched content bytes.');
    },
  },
];

for (const {flow, needs, expect, run} of fixtureTests) {
  const missing = needs.filter(key => !fixtureInput(flow, key));
  const selected = process.env.WEBEX_LIVE_FIXTURE_CASES?.split(',').map(value => value.trim());
  const disabled = process.env.WEBEX_LIVE_FIXTURES !== '1' || (selected && !selected.includes(flow));
  const pollOptInMissing = flow === 'rest-poll' && process.env.WEBEX_LIVE_REST_POLL !== '1';
  test('live fixture ' + flow, {
    skip: disabled ? 'fixture case disabled'
      : pollOptInMissing ? 'requires WEBEX_LIVE_REST_POLL=1'
      : missing.length ? 'missing fixture inputs: ' + missing.join(', ') : false,
    timeout: 90000,
  }, async () => {
    const paths = new Set(fixturePaths[flow].filter(path => !path.endsWith('/')));
    await withLivePage(flow, paths, async context => {
      context.setStage('verify fixture ' + flow);
      await run(context);
      console.log(flow + ' endpoint statuses: ' + JSON.stringify(context.requests));
      check(expect.every(path => context.requests.some(r => r.path === path && r.status >= 200 && r.status < 300)),
        flow + ' did not read every required Webex resource.');
      check(context.requests.every(r => r.status >= 200 && r.status < 300 && !r.forwardingFailed),
        flow + ' received a non-successful Webex response.');
    });
  });
}

test('live update screen checks public release metadata', {
  skip: process.env.WEBEX_LIVE_UPDATES !== '1',
  timeout: 90000,
}, async t => {
  await withLivePage('update', new Set(), async ({page, requests, setStage}) => {
    setStage('check update metadata');
    await page.getByRole('button', {name: 'Check for updates', exact: true}).click();
    await waitForFixture(async () => {
      const ui = await page.locator('body').ariaSnapshot();
      return ui.includes('WebexLite is up to date.') || ui.includes('An update is available.') ||
        ui.includes('Retry check for updates');
    }, 'Public release metadata did not render a settled update state.');
    console.log('update endpoint statuses: ' + JSON.stringify(requests));
    const request = requests[0];
    if (requests.length === 1 && [403, 429].includes(request?.status)) {
      check(await page.getByRole('button', {name: 'Retry check for updates'}).isVisible(),
        'The update screen presented the access denial as valid metadata.');
      t.skip('Public metadata access returned HTTP ' + request.status + '; the UI surfaced the failure.');
      return;
    }
    check(!await page.getByRole('button', {name: 'Retry check for updates'}).isVisible(),
      'The update screen rejected successful metadata.');
    check(requests.length === 1 && requests[0].path === '/releases/latest' && requests[0].status === 200,
      'Expected one successful public metadata request and no package download.');
  });
});
