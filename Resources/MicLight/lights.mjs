// One-shot “light brightness” and “light colour”. Use the same Hue transport,
// private zone exclusions and exclusive writer as the microphone effect.
import assert from 'node:assert/strict';
import {existsSync, mkdirSync, readFileSync, unlinkSync, writeFileSync} from 'node:fs';
import {hostname} from 'node:os';
import {protectedRoom} from './accent.mjs';

// “Set kitchen lights brightness plus ten” changes one Hue room or zone. It has
// its own control names because an older helper refuses those. The same helper
// would ignore a group on an ordinary control and change every light.
const groupControls = new Map([
  ['inspectGroup','inspect'], ['groupBrightness','brightness'], ['groupColour','colour']
]);
const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;

export async function adjustLights(command, {hue, policy = {}, root, now = Date.now}) {
  const active = root + '/active.json';
  const scoped = groupControls.has(command.control);
  const control = groupControls.get(command.control) ?? command.control;
  const inspect = control === 'inspect';
  const brightness = control === 'brightness';
  const result = (status, count = 0) => ({status, count});
  const expired = () => !Number.isFinite(command.expires) || now() >= command.expires * 1000;
  if (expired()) return result('expired');
  // A group control needs a name and an ordinary control can't have one.
  // Refuse a mixture before it can reach every light.
  if (scoped ? !words(command.group) : 'group' in command || 'groupID' in command) return result('group');
  if (existsSync(active)) return result('busy');
  let lock, attempted = false;
  try {
    assert(inspect || brightness || control === 'colour');
    // Find the group in the same reading as the rooms that protect its lamps.
    const layout = async () => {
      const [rooms, zones] = await Promise.all([hue('room'), scoped ? hue('zone') : []]);
      return {rooms, group:scoped ? named(command, [...rooms, ...zones], policy) : undefined};
    };
    const [zone, {rooms, group}, radio, entertainment, scenes, schedules, lamps] = await Promise.all([
      policy.zone?.(hue), layout(), hue('zigbee_connectivity'),
      hue('entertainment_configuration'), hue('scene'), hue('smart_scene'), hue('light')
    ]);
    if (scoped && !group) return result('group');
    if (entertainment.some(item => item.status === 'active') ||
        scenes.some(scene => scene.status?.active === 'dynamic_palette') ||
        schedules.some(scene => scene.state === 'active')) return result('busy');
    const allowed = eligible(lamps, rooms, radio, zone, policy, group);
    const scope = group && {groupID:group.id, groupName:group.metadata.name};
    if (inspect) return {...result('ok', allowed.length), ...scope};
    const supported = l => brightness ? Number.isFinite(l.dimming?.brightness) : l.color?.gamut && l.color.xy;
    const targets = allowed.filter(supported);
    if (!targets.length) return result('empty');
    assert(targets.length <= 128 && new Set(targets.map(l => l.id)).size === targets.length);
    const before = targets.map(l => sample(l, brightness));
    const restoring = command.expected !== undefined;
    if (restoring && (!matches(before, command.expected, true) ||
        command.target?.length !== before.length)) return result('changed');
    const desired = targets.map((l, i) => restoring ? command.target[i] : adjust(l, command, brightness));
    const plan = targets.flatMap((lamp, i) => {
      const target = desired[i];
      assert(target.id.toLowerCase() === lamp.id.toLowerCase() && uuid.test(lamp.id));
      const payload = fields(target, brightness);
      if (same(before[i], target, true)) return [];
      return [{id: lamp.id, payload}];
    });
    if (plan.length) {
      // A switch or effect that won the race keeps its lamps. Never signal,
      // restore, terminate or remove another controller's session.
      mkdirSync(root, {recursive:true, mode:0o700});
      const token = JSON.stringify({runner:'hue.adjust', host:hostname(), pid:process.pid, start:now()});
      try { writeFileSync(active,token,{flag:'wx',mode:0o600}); }
      catch (error) { if(error.code==='EEXIST')return result('busy'); throw error; }
      lock = token;
      // A lamp can leave the group, or the name can move to another one, while
      // we wait. Read a named group again before the first write.
      const [current, latest, area, connectivity] = await Promise.all([
        hue('light'), scoped ? layout() : {rooms}, scoped ? policy.zone?.(hue) : zone,
        scoped ? hue('zigbee_connectivity') : radio
      ]);
      if (latest.group?.id !== group?.id) return result('group');
      const fresh = eligible(current, latest.rooms, connectivity, area, policy, latest.group).filter(supported);
      if (!matches(before, fresh.map(l => sample(l, brightness)), true))
        return result('changed');
      if (expired()) return result('expired');
      if (readFileSync(active,'utf8') !== lock) return result('busy');
      attempted = true;
      // Only write the requested property. Never include power, scene or effect.
      const responses = await Promise.allSettled(plan.map(({id,payload}) => hue('light/'+id,payload)));
      if (responses.some(r => r.status !== 'fulfilled')) return result('unknown');
    }
    const seen = plan.length ? await hue('light') : lamps;
    const after = targets.map(lamp => {
      const current = seen.find(l => l.id === lamp.id);
      assert(current?.on?.on);
      return sample(current,brightness);
    });
    if (!matches(after, desired, restoring)) return result('unknown');
    return {...result('ok',after.length),before,after,...scope};
  } catch { return result(attempted ? 'unknown' : 'unavailable'); }
  finally {
    if (lock && existsSync(active) && readFileSync(active,'utf8') === lock) unlinkSync(active);
  }
}

// The same words as PhraseMatcher.words in Swift, which checks the reply's name
// again after a write. Swift lowercases one scalar at a time and treats both
// ways of writing an accent as equal.
function words(text) {
  if (typeof text !== 'string') return '';
  const lower = Array.from(text, c => c.toLowerCase()).join('').normalize();
  const tokens = lower.match(/[\p{L}\p{M}\p{N}]+/gu) ?? [];
  // Include “The Den” when matching “Den” and refuse a collision with either.
  if (tokens.length > 1 && tokens[0] === 'the') tokens.shift();
  return tokens.join(' ');
}

// Exactly one room or zone may have the spoken name. Count every match before
// checking protection, so a zone can't stand in for a hallway with that name.
function named({group,groupID,expected,target}, places, policy) {
  const spoken = words(group);
  const found = places.filter(place => words(place.metadata.name) === spoken);
  const [place] = found;
  if (found.length !== 1 || protectedRoom(place,policy)) return undefined;
  assert(uuid.test(place.id));
  // Undo belongs to the group it changed, not to a later one with that name.
  const restoring = [groupID,expected,target].some(value => value !== undefined);
  if (restoring && (!Array.isArray(expected) || !Array.isArray(target) ||
      typeof groupID !== 'string' || groupID.toLowerCase() !== place.id.toLowerCase())) return undefined;
  return place;
}

function eligible(lamps, rooms, radio, zone, policy, group) {
  const owners = new Set(), excluded = new Set();
  for (const room of rooms) {
    const ids = protectedRoom(room,policy) ? excluded : owners;
    for (const child of room.children) if(child.rtype==='device') ids.add(child.rid);
  }
  const online = new Set(radio.filter(r=>r.status==='connected').map(r=>r.owner.rid));
  const members = zone && new Set(zone.children.filter(c=>c.rtype==='light').map(c=>c.rid));
  // Hue lists devices in a room and lights in a zone.
  const inGroup = l => !group || group.children.some(c =>
    (c.rtype==='device' && c.rid===l.owner.rid) || (c.rtype==='light' && c.rid===l.id));
  return lamps.filter(l => owners.has(l.owner.rid) && !excluded.has(l.owner.rid) && online.has(l.owner.rid)
    && (!members || members.has(l.id)) && inGroup(l) && l.on?.on && l.mode === 'normal' && l.dynamics?.status === 'none'
    && (l.effects_v2?.status?.effect ?? l.effects?.status ?? 'no_effect') === 'no_effect')
    .sort((a,b)=>a.id.localeCompare(b.id));
}

function sample(l, brightness) {
  if (brightness) return {id:l.id,level:l.dimming.brightness};
  const temperature = l.color_temperature;
  if (temperature?.mirek != null && temperature.mirek_valid !== false)
    return {id:l.id,mirek:temperature.mirek};
  return {id:l.id,xy:[l.color.xy.x,l.color.xy.y]};
}

function same(a,b,exact) {
  // Foundation encodes UUIDs in uppercase. Keep the bridge's spelling for PUT.
  if (a.id.toLowerCase() !== b.id.toLowerCase()) return false;
  if (a.level != null) return Math.abs(a.level - b.level) <= (exact ? 0 : 0.5);
  if (a.mirek != null) return a.mirek === b.mirek;
  return b.xy && Math.hypot(a.xy[0]-b.xy[0],a.xy[1]-b.xy[1]) <= (exact ? 0 : 0.005);
}
const matches = (a,b,exact) => a.length===b.length && a.every((value,i)=>same(value,b[i],exact));

function fields(value,brightness) {
  if(brightness) {
    assert(Number.isFinite(value.level) && value.level > 0 && value.level <= 100);
    return {dimming:{brightness:value.level}};
  }
  if(value.mirek != null) {
    assert(Number.isInteger(value.mirek) && value.mirek > 0 && value.mirek <= 1000);
    return {color_temperature:{mirek:value.mirek}};
  }
  const [x,y] = value.xy;
  assert(Number.isFinite(x) && Number.isFinite(y) && x>0 && y>0 && x+y<=1);
  return {color:{xy:{x,y}}};
}

function adjust(lamp, change, brightness) {
  const {id} = lamp;
  const {delta,level} = change;
  if (delta != null) assert(Number.isInteger(delta) && delta!==0 && Math.abs(delta)<=100);
  if (brightness) {
    const value = delta == null ? level : lamp.dimming.brightness + delta;
    assert(Number.isFinite(value));
    return {id,level:Math.max(1,lamp.dimming.min_dim_level ?? 0, Math.min(100,value))};
  }
  // Plus or minus moves each lamp round its own colour wheel. White has no
  // meaningful hue, so use a visible radius and start at red for that case.
  const cx=0.3127, cy=0.329;
  let xy = change.xy;
  if (delta != null) {
    if (Math.abs(delta)===100) return sample(lamp,false);
    const point=lamp.color.xy, dx=point.x-cx, dy=point.y-cy;
    const neutral = sample(lamp,false).mirek != null || Math.hypot(dx,dy)<0.025;
    const radius=neutral ? 0.2 : Math.hypot(dx,dy);
    const angle=(neutral ? 0 : Math.atan2(dy,dx)) + delta * Math.PI / 50;
    xy=[cx+radius*Math.cos(angle), cy+radius*Math.sin(angle)];
  }
  const {red,green,blue}=lamp.color.gamut;
  // Clip along the white-to-target ray to this bulb's own colour triangle.
  let scale=1;
  for (const [a,b] of [[red,green],[green,blue],[blue,red]]) {
    const side=(x,y)=>(b.x-a.x)*(y-a.y)-(b.y-a.y)*(x-a.x);
    const origin=side(cx,cy), end=side(...xy);
    assert(origin>0);
    if(end<0) scale=Math.min(scale,origin/(origin-end));
  }
  return {id,xy:[cx+(xy[0]-cx)*scale,cy+(xy[1]-cy)*scale].map(v=>+v.toFixed(4))};
}

export async function readLightCommand() {
  let text='';
  process.stdin.setEncoding('utf8');
  for await (const chunk of process.stdin) {
    text+=chunk;
    assert(text.length<65536);
  }
  return JSON.parse(text);
}
