const assert = require('node:assert/strict');
const {readFileSync} = require('node:fs');
const {join} = require('node:path');
const test = require('node:test');
const {createContext, runInContext} = require('node:vm');

const html = readFileSync(join(__dirname,'../remote/dashboard/index.html'),'utf8');
const script = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].at(-1)[1];

function element() {
  return {
    textContent:'',
    children:[],
    append(...children) { this.children.push(...children); },
    replaceChildren(...children) { this.children = children; }
  };
}

function dashboard() {
  const elements = new Map();
  const context = createContext({
    URLSearchParams, location:{search:''}, window:{addEventListener() {}},
    document:{
      createElement:element,
      querySelectorAll:() => [],
      getElementById(id) {
        if (!elements.has(id)) elements.set(id,element());
        return elements.get(id);
      }
    }
  });
  const run = code => runInContext(code,context);
  run(script);
  return {context,run,elements};
}

const tick = (time, front_app = 'Roblox', charged_sec = 30) => ({
  source_id:time.replaceAll(':','-'),
  sampled_at:'2026-10-22T' + time + '-07:00',
  utc_offset_min:-420, front_app, charged_sec
});
const labels = elements => elements.get('gaming-sessions').children.map(line =>
  line.children.length ? Array.from(line.children,child => child.textContent) : line.textContent);

test('app breakdown bars compare samples, not charged game time, and clear on an empty day', () => {
  const {run,elements} = dashboard();
  run("renderAppSummary(new Map([['Google Chrome',10],['Roblox',50]]))");
  const rows = elements.get('app-summary').children;
  assert.deepEqual(rows.map(row => [row.children[0].children[0].textContent,
    row.children[1].textContent,row.children[2].value,row.children[2].max]),[
    ['Roblox','25m',50,60],['Google Chrome','5m',10,60]
  ]);
  assert.equal(rows[0].children[2].ariaLabel,'Roblox share of recorded app samples');
  run('renderAppSummary()');
  assert.equal(elements.get('app-summary').children.length,1);
  assert.equal(elements.get('app-summary').children[0].textContent,'No apps recorded for this day.');
});

test('combines short breaks, splits at ten minutes, and reports only charged time by game', () => {
  const {context,run,elements} = dashboard();
  context.ticks = [
    tick('13:20:00','unknown',30),
    tick('13:09:30','Minecraft',30),
    tick('13:04:00','Google Chrome',0),
    tick('13:00:00','Roblox',60)
  ];
  run('renderGamingSessions(gamingSessions(ticks))');
  assert.deepEqual(labels(elements),[
    ['13:20:00 – 13:20:30','30s charged · game unknown'],
    ['13:00:00 – 13:10:00','1m charged to Roblox','30s charged to Minecraft']
  ]);
});

test('does not infer a gaming session from uncharged or missing samples', () => {
  const {context,run,elements} = dashboard();
  for (const ticks of [[],[tick('13:00:00','Roblox',0)]]) {
    context.ticks = ticks;
    run('renderGamingSessions(gamingSessions(ticks))');
    assert.deepEqual(labels(elements),['No gaming sessions recorded for this day.']);
  }
});

test('loads the whole day, joining charged ticks from separate batches', async () => {
  const {context,run,elements} = dashboard();
  const chrome = Array.from({length:81},(_,i) =>
    tick('14:' + String(40 - Math.ceil(i / 2)).padStart(2,'0') + (i % 2 ? ':30' : ':00'),'Google Chrome',0));
  const pages = [
    [...chrome,tick('13:09:30')],
    [tick('13:00:00')],
    []
  ];
  const cursors = [];
  context.fetchTicks = (device,date,columns,limit,before) => {
    assert.equal(device,'mac');
    assert.equal(date,'2026-10-22');
    assert.match(columns,/utc_offset_min,front_app,charged_sec/);
    assert.equal(limit,500);
    cursors.push(before?.sampled_at);
    return {data:pages[cursors.length - 1]};
  };
  await run("deviceId = 'mac'; day = '2026-10-22'; queryTicks = fetchTicks; loadDaySummaries(true)");
  assert.deepEqual(cursors,[undefined,pages[0].at(-1).sampled_at,pages[1][0].sampled_at]);
  assert.deepEqual(labels(elements),[['13:00:00 – 13:10:00','1m charged to Roblox']]);
});

test('shows a load error rather than partial or stale sessions when a batch fails', async () => {
  const {context,run,elements} = dashboard();
  context.ticks = [tick('12:00:00')];
  context.fetchTicks = (device,date,columns,limit,before) =>
    before ? {error:new Error('unavailable')} : {data:[tick('13:00:00')]};
  run('renderGamingSessions(gamingSessions(ticks))');
  await run("day = '2026-10-22'; queryTicks = fetchTicks; loadDaySummaries()");
  assert.deepEqual(labels(elements),['Could not load gaming sessions.']);
});
