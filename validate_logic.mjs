// Локальные проверки без Docker: разбор команд и подписей к фото, ответы модели, права,
// зеркало правил PostgreSQL (замок питателя, ключ микросхемы, ворота печи).
// Функции из верхней части подставляются в узлы Code сценария n8n. SQL этим скриптом НЕ выполняется.
// Запуск: node validate_logic.mjs
import { pathToFileURL } from 'node:url';

export function isUser(fromId, allowedId) {
  return Number(allowedId) !== 0 && String(fromId) === String(allowedId);
}

export function parseCommand(text) {
  const t = String(text || '').trim();
  const help = { kind: 'help' };
  if (/^\/start\b/.test(t)) return { kind: 'start' };
  let m = /^\/reload\s+([A-Za-z0-9-]{2,16})$/.exec(t);
  if (m) return { kind: 'reload', feeder: m[1].toUpperCase() };
  m = /^\/key\s+([A-Za-z0-9-]{2,24})\s+([A-Za-z]{1,3}\d{1,4})$/.exec(t);
  if (m) return { kind: 'key', lot: m[1].toUpperCase(), ref: m[2].toUpperCase() };
  m = /^\/status\s+([A-Za-z0-9-]{2,24})$/.exec(t);
  if (m) return { kind: 'status', lot: m[1].toUpperCase() };
  m = /^\/(admit|rework)\s+(\d{1,12})$/.exec(t);
  if (m) return { kind: 'decide', action: m[1], id: Number(m[2]) };
  return help;
}

// Подпись к фото: «катушка 5» (этикетка) или «ключ 7» (метка первой ножки).
export function parseCaption(caption) {
  const m = /^(катушка|reel|ключ|key)\s+(\d{1,12})$/.exec(String(caption || '').trim().toLowerCase());
  if (!m) return null;
  return { kind: m[1] === 'катушка' || m[1] === 'reel' ? 'reelPhoto' : 'keyPhoto', id: Number(m[2]) };
}

export function parseCallback(data) {
  const m = /^(admit|rework):(\d{1,12})$/.exec(String(data || ''));
  return m ? { kind: 'decide', action: m[1], id: Number(m[2]) } : null;
}

// Парт-номер сравнивается целиком. Убираются только пробелы и регистр: дефисы и суффиксы значимы.
export function normPart(text) {
  return String(text ?? '').toUpperCase().replace(/\s+/g, '');
}

// Ответ модели про этикетку. Всё сомнительное: пустая строка, то есть «не читается».
export function partFromModel(response) {
  let o;
  try { o = JSON.parse(response || '{}'); } catch (e) { return ''; }
  if (o?.readable !== true) return '';
  const p = normPart(o.part);
  return /^[A-Z0-9][A-Z0-9\-\/.#+,]{3,48}$/.test(p) ? p : '';
}

// Ответ модели про метку первой ножки: только один из четырёх углов, иначе «сомнение».
export function pinFromModel(response) {
  let o;
  try { o = JSON.parse(response || '{}'); } catch (e) { return ''; }
  if (o?.readable !== true) return '';
  const map = { 'top-left': 'TL', 'top-right': 'TR', 'bottom-left': 'BL', 'bottom-right': 'BR' };
  return Object.hasOwn(map, String(o.pin1)) ? map[o.pin1] : '';
}

// ---------- зеркало SQL (только для проверки правил) ----------
export function reelStatus(read, expected, alternates = []) {
  const r = normPart(read);
  if (!r) return 'NEED_PHOTO';
  if (r === normPart(expected)) return 'OK';
  return alternates.map(normPart).includes(r) ? 'OK_ALT' : 'MISMATCH';
}

export function keyStatus(read, expected) {
  return read && read === expected ? 'OK' : 'HOLD';
}

export function decideMirror(status, action) {
  if (status !== 'HOLD') return null;
  if (action === 'admit') return 'TECH_OK';
  return action === 'rework' ? 'REWORK' : null;
}

// feeders: [{code, last}] где last = статус последней перезарядки или null; keys: [{ref, last}]
export function gateMirror(feeders, keys) {
  const reasons = [];
  for (const f of feeders) if (f.last && !['OK', 'OK_ALT'].includes(f.last)) reasons.push('feeder ' + f.code);
  for (const k of keys) if (!['OK', 'TECH_OK'].includes(k.last)) reasons.push('key ' + k.ref);
  return { allowed: reasons.length === 0, reasons };
}

// ---------- проверки ----------
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  let ok = 0;
  let all = 0;
  const t = (name, got, want) => {
    all++;
    const pass = JSON.stringify(got) === JSON.stringify(want);
    if (pass) ok++;
    console.log((pass ? 'OK   ' : 'FAIL ') + name + (pass ? '' : ' -> ' + JSON.stringify(got)));
  };
  t('права: свой чат', isUser(5, '5'), true);
  t('права: чужой чат', isUser(6, '5'), false);
  t('права: чат не задан', isUser(0, '0'), false);
  t('перезарядка', parseCommand('/reload f03'), { kind: 'reload', feeder: 'F03' });
  t('перезарядка без питателя', parseCommand('/reload').kind, 'help');
  t('ключ', parseCommand('/key lot-1 u4'), { kind: 'key', lot: 'LOT-1', ref: 'U4' });
  t('статус партии', parseCommand('/status LOT-1').kind, 'status');
  t('допуск технолога', parseCommand('/admit 7'), { kind: 'decide', action: 'admit', id: 7 });
  t('обхода питателя нет', parseCommand('/force F03').kind, 'help');
  t('подпись: катушка', parseCaption('Катушка 5'), { kind: 'reelPhoto', id: 5 });
  t('подпись: ключ', parseCaption('ключ 7'), { kind: 'keyPhoto', id: 7 });
  t('подпись без номера', parseCaption('катушка'), null);
  t('кнопка', parseCallback('rework:4'), { kind: 'decide', action: 'rework', id: 4 });
  t('кнопка: мусор', parseCallback('admit:7;drop'), null);
  t('модель: номер', partFromModel('{"part":"demo-104 k16","readable":true}'), 'DEMO-104K16');
  t('модель: не читается', partFromModel('{"part":"DEMO-104K16","readable":false}'), '');
  t('модель: мусор', partFromModel('не вижу'), '');
  t('модель: пустой номер', partFromModel('{"part":"","readable":true}'), '');
  t('модель: угол', pinFromModel('{"pin1":"bottom-left","readable":true}'), 'BL');
  t('модель: угол с сомнением', pinFromModel('{"pin1":"bottom-left","readable":false}'), '');
  t('модель: посторонний ответ', pinFromModel('{"pin1":"left","readable":true}'), '');
  t('модель: служебное имя', pinFromModel('{"pin1":"toString","readable":true}'), '');
  t('питатель: совпало', reelStatus('DEMO-104K16', 'DEMO-104K16'), 'OK');
  t('питатель: один символ', reelStatus('DEMO-105K16', 'DEMO-104K16'), 'MISMATCH');
  t('питатель: суффикс значим', reelStatus('DEMO-104K16-T', 'DEMO-104K16'), 'MISMATCH');
  t('питатель: аналог из BOM', reelStatus('ALT-104K16', 'DEMO-104K16', ['ALT-104K16']), 'OK_ALT');
  t('питатель: не прочитано', reelStatus('', 'DEMO-104K16'), 'NEED_PHOTO');
  t('ключ: на месте', keyStatus('BL', 'BL'), 'OK');
  t('ключ: развёрнут', keyStatus('TR', 'BL'), 'HOLD');
  t('ключ: сомнение', keyStatus('', 'BL'), 'HOLD');
  t('технолог: допустить', decideMirror('HOLD', 'admit'), 'TECH_OK');
  t('технолог: переснять', decideMirror('HOLD', 'rework'), 'REWORK');
  t('технолог: решать нечего', decideMirror('NEED_PHOTO', 'admit'), null);
  t('ворота: всё сошлось', gateMirror([{ code: 'F03', last: 'OK' }, { code: 'F04', last: null }], [{ ref: 'U4', last: 'OK' }]).allowed, true);
  t('ворота: питатель заперт', gateMirror([{ code: 'F03', last: 'MISMATCH' }], [{ ref: 'U4', last: 'OK' }]), { allowed: false, reasons: ['feeder F03'] });
  t('ворота: ждём фото катушки', gateMirror([{ code: 'F03', last: 'NEED_PHOTO' }], []).allowed, false);
  t('ворота: ключ не проверен', gateMirror([], [{ ref: 'U4', last: undefined }]).allowed, false);
  t('ворота: ключ после переделки', gateMirror([], [{ ref: 'U4', last: 'REWORK' }]).allowed, false);
  t('ворота: допуск технолога', gateMirror([], [{ ref: 'U4', last: 'TECH_OK' }]).allowed, true);
  console.log(`Итого: ${ok}/${all}`);
  process.exit(ok === all ? 0 : 1);
}
