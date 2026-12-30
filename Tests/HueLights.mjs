import assert from 'node:assert/strict';
import test from 'node:test';
import {existsSync, mkdtempSync, writeFileSync, readFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {adjustLights} from '../Resources/MicLight/lights.mjs';

const lampID=i=>'abcdef00-0000-0000-0000-00000000000'+i;
// Foundation encodes UUIDs in uppercase.
const encoded=rows=>rows.map(l=>({...l,id:l.id.toUpperCase()}));
function fixture(t,count=8) {
  const root = mkdtempSync(tmpdir()+'/hue-voice-');
  t.after(()=>rmSync(root,{force:true,recursive:true}));
  const lamps = Array.from({length:count},(_,i)=>({
    id:lampID(i),owner:{rid:'device'+i},
    on:{on:i!==2},mode:'normal',dynamics:{status:i===6?'dynamic_palette':'none'},
    dimming:{brightness:i===0?25:98},color:{xy:{x:0.46,y:0.33},
      gamut:{red:{x:0.69,y:0.3},green:{x:0.17,y:0.72},blue:{x:0.15,y:0.05}}}
  }));
  lamps[1].color_temperature={mirek:325,mirek_valid:true};
  lamps[7].effects={status:'fire'};
  const data={
    light:lamps,
    room:lamps.map((l,i)=>({metadata:{archetype:i===3?'hallway':'office'},children:[{rid:l.owner.rid,rtype:'device'}]})),
    zigbee_connectivity:lamps.map((l,i)=>({owner:l.owner,status:i===4?'disconnected':'connected'})),
    entertainment_configuration:[],scene:[],smart_scene:[]
  };
  const writes=[];
  const policy={zone:async()=>({children:lamps.filter(l=>l!==lamps[5]).map(l=>({rtype:'light',rid:l.id}))})};
  const hue=async(key,body)=>{
    assert(!key.includes('grouped_light'));
    if (!body) return structuredClone(data[key]);
    assert(existsSync(root+'/active.json'));
    writes.push(body);
    const l=lamps.find(l=>'light/'+l.id===key);
    assert([0,1,8].includes(lamps.indexOf(l)));
    if(body.color)delete l.color_temperature;
    if(body.color_temperature)l.color_temperature=body.color_temperature;
    if(body.dimming)l.dimming=body.dimming;
    if(body.color)l.color.xy=body.color.xy;
    return [{rid:l.id}];
  };
  const apply=(command,options={})=>adjustLights({control:'brightness',expires:10,...command},{root,policy,hue,now:()=>100,...options});
  return {root,lamps,data,apply,writes,hue};
}
test('Signed changes are per light, clamped and verified without waking or recolouring lamps', async t=>{
  const {lamps,writes,apply,root}=fixture(t);
  assert.deepEqual(await apply({control:'inspect'}),{status:'ok',count:2});
  assert.equal(writes.length,0);
  const up=await apply({delta:10});
  assert.equal(up.status,'ok');
  assert.deepEqual(writes,[{dimming:{brightness:35}},{dimming:{brightness:100}}]);
  const down=await apply({delta:-50});
  assert.deepEqual(down.after.map(l=>l.level),[1,50]);
  const undo=await apply({expected:encoded(down.after),target:encoded(down.before)});
  assert.deepEqual(undo.after,up.after);
  lamps[0].dimming.brightness=65;
  assert.equal((await apply({expected:up.after,target:up.before})).status,'changed');
  assert.equal((await apply({level:45})).count,2);
  assert.equal(writes.length,8);
  assert(!existsSync(root+'/active.json'));
});
test('Named colour, colour wheel and undo preserve brightness and restore white temperature',async t=>{
  const {apply,writes,lamps}=fixture(t);
  const colour=await apply({control:'colour',xy:[.02,.94]});
  assert.equal(colour.status,'ok');
  assert(writes.every(w=>w.color && !w.dimming && !w.on && w.color.xy.y<.72));
  const shifted=await apply({control:'colour',delta:10});
  assert.notDeepEqual(shifted.after,colour.after);
  assert.deepEqual((await apply({control:'colour',expected:shifted.after,target:shifted.before})).after,colour.after);
  assert.deepEqual((await apply({control:'colour',expected:colour.after,target:colour.before})).after,colour.before);
  assert.equal(lamps[1].color_temperature.mirek,325);
});
test('A live writer, a stale request, an empty group or a manual change blocks dispatch',async t=>{
  const {root,lamps,writes,apply,hue}=fixture(t);
  assert.equal((await apply({delta:5,expires:0})).status,'expired');
  let n=0;
  assert.equal((await apply({delta:10},{now:()=>++n<3?100:12000})).status,'expired');
  let reads=0;
  assert.equal((await apply({delta:1},{hue:(k,b)=>{
    if(k==='light' && ++reads===2)lamps[0].dimming.brightness=64;
    return hue(k,b);
  }})).status,'changed');
  lamps.forEach(l=>l.on.on=false);
  assert.equal((await apply({level:40})).status,'empty');
  writeFileSync(root+'/active.json','another writer');
  assert.equal((await apply({level:40})).status,'busy');
  assert.equal(readFileSync(root+'/active.json','utf8'),'another writer');
  assert.equal(writes.length,0);
});
test('Missing readback or a partial failure stays unconfirmed, with no retry',async t=>{
  const {root,apply,hue}=fixture(t);
  let attempts=0;
  const result=await apply({delta:10},{hue:async(k,b)=>{
    if (b) { attempts++; if (attempts===1) throw Error('transport'); return []; }
    return hue(k);
  }});
  assert.equal(result.status,'unknown');
  assert.equal(attempts,2);
  assert.equal((await apply({level:60},{hue:(k,b)=>b?[]:hue(k)})).status,'unknown');
  assert(!existsSync(root+'/active.json'));
});
test('Only suitable lamps participate and a change in membership invalidates undo',async t=>{
  const {apply,lamps,data,writes}=fixture(t);
  delete lamps[1].color;
  const shade=await apply({control:'colour',xy:[.155,.065]});
  assert.equal(shade.count,1);
  assert.equal(writes.length,1);
  const dim=await apply({delta:-10});
  assert.equal(dim.count,2);
  lamps[2].on.on=true;
  assert.equal((await apply({expected:dim.after,target:dim.before})).status,'changed');
  for (const [key,active] of [['scene',{status:{active:'dynamic_palette'}}],
    ['smart_scene',{state:'active'}],['entertainment_configuration',{status:'active'}]]) {
    data[key]=[active];
    assert.equal((await apply({level:20})).status,'busy');
    data[key]=[];
  }
  assert.equal(writes.length,3);
});

// Ethan wants to “refer to them as groups”. The kitchen has two usable lamps
// and most of the unsuitable ones. Downstairs is a zone across three rooms,
// including the protected landing.
const groupID=n=>'feed0000-0000-0000-0000-00000000000'+n;
const place=(n,name,archetype,children=[])=>({id:groupID(n),metadata:{name,archetype},children});
const devices=(...lamps)=>lamps.map(i=>({rtype:'device',rid:'device'+i}));
const lights=(...lamps)=>lamps.map(i=>({rtype:'light',rid:lampID(i)}));
function home(t) {
  const setup=fixture(t,9);
  setup.data.room=[place(1,'Kitchen','kitchen',devices(0,1,2,4,5,6,7)),
    place(2,'Study','office',devices(8)),place(3,'Landing','hallway',devices(3))];
  setup.data.zone=[place(4,'Downstairs','downstairs',lights(1,3,8))];
  const dim=(group,change,options)=>setup.apply({control:'groupBrightness',group,...change},options);
  return {...setup,dim};
}
test('A named room moves only its own lamps, each from its own level',async t=>{
  const {dim,lamps,writes,root}=home(t);
  assert.deepEqual(await dim('kitchen',{delta:10}),{status:'ok',count:2,groupID:groupID(1),groupName:'Kitchen',
    before:[{id:lampID(0),level:25},{id:lampID(1),level:98}],
    after:[{id:lampID(0),level:35},{id:lampID(1),level:100}]});
  assert.deepEqual((await dim('Kitchen',{delta:-40})).after.map(l=>l.level),[1,60]);
  // Each write is one brightness. No power, scene, effect or fade.
  assert.deepEqual(writes,[35,100,1,60].map(brightness=>({dimming:{brightness}})));
  assert.equal(lamps[8].dimming.brightness,98);
  assert(!existsSync(root+'/active.json'));
});
test('A zone can cross rooms without reaching protected, private or unlisted lamps',async t=>{
  const {apply,dim,data,lamps,writes}=home(t);
  assert.deepEqual((await dim('Downstairs',{level:45})).after,[1,8].map(i=>({id:lampID(i),level:45})));
  const blue=await apply({control:'groupColour',group:'downstairs',xy:[.155,.065]});
  assert.deepEqual([blue.status,blue.count,blue.groupID,blue.groupName],['ok',2,groupID(4),'Downstairs']);
  assert(writes.slice(2).every(w=>Object.keys(w).join()==='color'));
  assert.deepEqual(lamps.map(l=>l.dimming.brightness),[25,45,98,98,98,98,98,98,45]);
  const undone=await apply({control:'groupColour',group:'Downstairs',groupID:blue.groupID.toUpperCase(),
    expected:encoded(blue.after),target:encoded(blue.before)});
  assert.deepEqual(undone.after,blue.before);
  // A private room drops out of the zone. Never widen a group with nothing left.
  const policy={exclude:room=>room.id===groupID(2)};
  assert.equal((await apply({control:'inspectGroup',group:'Downstairs'},{policy})).count,1);
  data.zone.push(place(5,'Garage','garage',lights(2,3,5)));
  assert.deepEqual(await dim('Garage',{level:20}),{status:'empty',count:0});
  assert.equal(writes.length,6);
});
test('Inspecting a group matches whole words and only reads',async t=>{
  const {apply,data,hue,root}=home(t);
  const readOnly={hue:(key,body)=>{assert(!body && !existsSync(root+'/active.json'));return hue(key)}};
  assert.deepEqual(await apply({control:'inspect'},readOnly),{status:'ok',count:3});
  for (const [name,group,found] of [
    ['Kitchen',' KITCHEN! ',true],
    ['Kids’ room-2','kids room 2',true],
    ['Cafe\u0301','CAF\u00c9',true],
    ['The Den','den',true],
    ['Living room','livingroom',false],
    // Swift reads this name back as κήποσ, so it couldn't confirm the change.
    ['ΚΉΠΟΣ','κήπος',false]
  ]) {
    data.room[0].metadata.name=name;
    assert.deepEqual(await apply({control:'inspectGroup',group},readOnly),
      found ? {status:'ok',count:2,groupID:groupID(1),groupName:name} : {status:'group',count:0});
  }
});
test('A malformed, unknown, shared or protected name never reaches a lamp',async t=>{
  const {apply,data,writes,root}=home(t);
  const refuses=async(command,options)=>assert.deepEqual(
    await apply({level:20,xy:[.3,.3],...command},options),{status:'group',count:0},JSON.stringify(command));
  for (const control of ['groupBrightness','groupColour','inspectGroup']) {
    await refuses({control});
    for (const group of [null,7,['Kitchen'],{name:'Kitchen'},'',' — ','garage','kit','kitchen lights',
      'kitchen study',groupID(1),'Landing']) await refuses({control,group});
  }
  // An ordinary control can't carry a group, however the field is filled in.
  for (const control of ['brightness','colour','inspect','groupPower'])
    for (const extra of [{group:'Kitchen'},{group:''},{group:null},{groupID:groupID(1)}])
      await refuses({control,...extra});
  // A name must be unique across rooms and zones, including protected rooms.
  for (const [list,twin] of [['room',place(5,'KITCHEN','other')],['zone',place(5,'Kitchen!','other',lights(0,1))],
    ['zone',place(5,'landing','other',lights(0,1))]]) {
    data[list].push(twin);
    await refuses({control:'groupBrightness',group:twin.metadata.name});
    data[list].pop();
  }
  await refuses({control:'groupBrightness',group:'Study'},{policy:{exclude:room=>room.id===groupID(2)}});
  // Report a wrong name first. Pausing an effect wouldn't fix it.
  data.smart_scene=[{state:'active'}];
  await refuses({control:'groupBrightness',group:'garage'});
  assert.equal((await apply({control:'groupBrightness',group:'Kitchen',level:20})).status,'busy');
  assert.equal(writes.length,0);
  assert(!existsSync(root+'/active.json'));
});
test('Undo needs the same group, not just its name or the same lamps',async t=>{
  const {dim,data,lamps,writes}=home(t);
  const down=await dim('Kitchen',{delta:-20});
  const undo={expected:encoded(down.after),target:encoded(down.before)};
  for (const id of [undefined,null,'Kitchen',groupID(2)])
    assert.equal((await dim('Kitchen',{...undo,groupID:id})).status,'group');
  undo.groupID=down.groupID.toUpperCase();
  // A new zone takes over the name with exactly the same lamps.
  const [kitchen]=data.room;
  kitchen.metadata.name='Old kitchen';
  data.zone.push(place(5,'Kitchen','kitchen',lights(0,1)));
  assert.equal((await dim('Kitchen',undo)).status,'group');
  data.zone.pop();
  kitchen.metadata.name='Kitchen';
  // One lamp moves out, then someone changes it by hand.
  const [lamp]=kitchen.children.splice(0,1);
  assert.equal((await dim('Kitchen',undo)).status,'changed');
  kitchen.children.push(lamp);
  lamps[0].dimming={brightness:50};
  assert.equal((await dim('Kitchen',undo)).status,'changed');
  assert.equal(writes.length,2);
  lamps[0].dimming={brightness:5};
  assert.deepEqual((await dim('Kitchen',undo)).after,down.before);
});
test('A named change reads its group again under the lock before the first write',async t=>{
  for (const [status,name,change] of [
    ['changed','Kitchen',d=>d.room[0].children.shift()],
    ['changed','Kitchen',d=>d.room[0].children.push(...devices(8))],
    ['changed','Kitchen',d=>{d.light[0].dimming.brightness=64}],
    ['changed','Kitchen',d=>{d.light[1].on.on=false}],
    ['changed','Downstairs',d=>d.zone[0].children.pop()],
    ['changed','Downstairs',d=>{d.room[1].metadata.archetype='hallway'}],
    ['group','Kitchen',d=>{d.room[0].metadata.name='Dining room'}],
    ['group','Kitchen',d=>{d.room[0].metadata.archetype='hallway'}],
    ['group','Kitchen',d=>{d.room[0].id=groupID(5)}],
    ['group','Kitchen',d=>d.zone.push(place(5,'kitchen','other'))]
  ]) {
    const {dim,data,hue,writes,root}=home(t);
    let locked=false;
    const reply=await dim(name,{delta:10},{hue:(key,body)=>{
      if (!locked && existsSync(root+'/active.json')) { locked=true; change(data); }
      return hue(key,body);
    }});
    assert.deepEqual([reply,locked],[{status,count:0},true],name+' '+change);
    assert.equal(writes.length,0);
    assert(!existsSync(root+'/active.json'));
  }
  const {dim,hue,writes,root}=home(t);
  let n=0;
  assert.equal((await dim('Kitchen',{delta:10},{now:()=>++n<3?100:12000})).status,'expired');
  // Another controller takes the lock just after the first look. It keeps it.
  assert.equal((await dim('Kitchen',{delta:10},{hue:(key,body)=>{
    if (!existsSync(root+'/active.json')) writeFileSync(root+'/active.json','another writer');
    return hue(key,body);
  }})).status,'busy');
  assert.equal(readFileSync(root+'/active.json','utf8'),'another writer');
  assert.equal(writes.length,0);
});
test('An ordinary change still covers every suitable lamp and never depends on zones',async t=>{
  const {apply,dim,hue,writes}=home(t);
  const noZones={hue:(key,body)=>{if(key==='zone')throw Error('No zones');return hue(key,body)}};
  assert.equal((await dim('Kitchen',{level:45},noZones)).status,'unavailable');
  assert.equal(writes.length,0);
  const all=await apply({level:45},noZones);
  assert.deepEqual([all.status,all.count,Object.keys(all).filter(key=>key.startsWith('group'))],['ok',3,[]]);
});

test('A changed home boundary, ambiguous article or incomplete history cannot widen a command', async t=>{
  const {dim,data,root,writes} = home(t);
  const policy = {zone:async()=>({children:existsSync(root+'/active.json') ? lights(1) : lights(0,1)})};
  assert.equal((await dim('Kitchen',{delta:20},{policy})).status,'changed');
  assert.equal((await dim('Kitchen',{delta:20,groupID:groupID(1)})).status,'group');
  data.zone.push(place(6,'The Kitchen','kitchen',lights(8)));
  assert.equal((await dim('kitchen',{delta:-40})).status,'group');
  assert.equal((await dim('the kitchen',{delta:-40})).status,'group');
  assert.equal(writes.length,0);
});
