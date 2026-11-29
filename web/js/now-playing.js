'use strict';

// ── Now Playing ──
const fmt = s => { if (!isFinite(s) || s < 0) return '--:--';
  const h = ~~(s/3600), m = ~~((s%3600)/60), ss = ~~(s%60);
  return (h ? h + ':' + String(m).padStart(2,'0') : m) + ':' + String(ss).padStart(2,'0'); };
const PLAY = 'M8 5v14l11-7L8 5z', PAUSE = 'M6 5h4v14H6zM14 5h4v14h-4z';

const mediaKindLabel = kind => ({
  tv:'TV show', movie:'Movie', anime:'Anime', music:'Music', album:'Album',
  podcast:'Podcast', stream:'Live stream',
})[kind] || '';

function setStatusText(id, value){
  const element = $(id), next = value || '';
  if (element.textContent !== next) element.textContent = next;
}

function renderStatusChips(id, chips){
  const container = $(id);
  const signature = chips.map(chip => `${chip.text}:${chip.className || ''}`).join('|');
  if (container.dataset.value === signature) return;
  container.dataset.value = signature;
  container.replaceChildren(...chips.map(chip => {
    const element = document.createElement('span');
    element.className = `np-chip${chip.className ? ' ' + chip.className : ''}`;
    element.textContent = chip.text;
    return element;
  }));
}

function syncNowPlayingArt(active, status){
  const art = $('np-art');
  const key = status.has_art && status.art_key ? String(status.art_key) : '';
  if (!active || !key) {
    if (art.dataset.key) art.removeAttribute('src');
    art.dataset.key = '';
    art.hidden = true;
    return;
  }
  art.classList.toggle('square', ['album', 'music', 'podcast'].includes(status.kind));
  if (art.dataset.key === key) return;
  art.dataset.key = key;
  art.hidden = false;
  art.src = `${BASE}/now-playing/art?k=${encodeURIComponent(key)}`;
}

$('np-art').onload = () => { $('np-art').hidden = false; };
$('np-art').onerror = () => { $('np-art').hidden = true; };

let nowPlayingSourceQuery = "";
function applyStatus(d){
  nowPlayingSourceQuery = String(d.source_query || "");
  $('conn-dot').classList.add('on');
  const active = d.active === true || (d.active == null && d.title && d.title !== 'No media');
  const error = active && d.error ? String(d.error) : '';
  const state = error ? 'Error'
    : d.recovering ? 'Recovering'
    : d.loading ? (d.stage || 'Connecting')
    : d.buffering ? 'Buffering'
    : d.paused ? 'Paused' : 'Playing';
  const duration = Number.isFinite(+d.dur) ? Math.max(0, +d.dur) : 0;
  const position = Number.isFinite(+d.pos) ? Math.max(0, +d.pos) : 0;

  setStatusText('np-title', active ? d.title : 'Nothing playing');
  setStatusText('np-sub', active
    ? (d.subtitle || `${state} on desktop`)
    : 'Play something from Search, or on the desktop.');
  setStatusText('np-overview', active ? d.overview : '');
  $('np-overview').hidden = !active || !d.overview;
  $('page-np').setAttribute('aria-busy', active && (d.loading || d.buffering) ? 'true' : 'false');
  $('np-error').hidden = !error;
  setStatusText('np-error-text', error);
  $('np-retry').hidden = !error || !d.retryable;
  $('np-retry').disabled = retryPending || !d.retryable;
  if ($('np-choose-source')) $('np-choose-source').hidden = !error || !d.can_choose_source;
  $('np-back-episodes').hidden = !error || !d.podcast;
  $('np-alternate').hidden = !error || !d.alternate_label;
  setStatusText('np-alternate', d.alternate_label || 'Try alternate source');
  if ($('np-source-fallback')) {
    $('np-source-fallback').checked = d.source_fallback !== false;
    $('np-source-fallback').parentElement.hidden = !active || !!error || !d.alternate_label;
  }

  const meta = [];
  if (active) {
    meta.push({text:state, className:`state ${state.toLowerCase()}`});
    const kind = mediaKindLabel(d.kind); if (kind) meta.push({text:kind});
    if (d.year) meta.push({text:String(d.year)});
    if (Number.isFinite(+d.rating) && +d.rating > 0) meta.push({text:`★ ${(+d.rating).toFixed(1)}`});
    if (d.extra) meta.push({text:String(d.extra)});
    if (d.source === 'torrent') meta.push({text:'Torrent'});
  }
  renderStatusChips('np-meta', meta);

  const presence = [];
  if (active && d.casting) presence.push({text:'Casting'});
  if (active && d.party_role === 'host') {
    const peers = Math.max(0, Number(d.party_peers) || 0);
    presence.push({text:`Watch party host · ${peers} peer${peers === 1 ? '' : 's'}`});
  } else if (active && d.party_role === 'client') {
    presence.push({text:'Joined watch party'});
  }
  renderStatusChips('np-presence', presence);
  syncNowPlayingArt(active, d);

  setStatusText('t-pos', fmt(position));
  setStatusText('t-dur', fmt(duration));
  $('i-pp').firstElementChild.setAttribute('d', !active || d.paused ? PLAY : PAUSE);
  if (!seekHeld) $('seek').value = duration > 0 ? position / duration * 100 : 0;
  if (!volHeld && Number.isFinite(+d.vol)) $('vol').value = d.vol;
  $('seek').disabled = !active || duration <= 0;
  $('vol').disabled = !active;
  for (const id of ['b-toggle', 'b-back', 'b-fwd', 'b-mute']) $(id).disabled = !active;
}
// EventSource sends the same-origin HttpOnly session cookie automatically.
let es = null, pollTimer = null, statusGeneration = 0, statusPollInFlight = null;
function stopStatus(){
  ++statusGeneration;
  clearTimeout(pollTimer); pollTimer = null;
  if (es) { es.close(); es = null; }
}
function startStatus(){
  stopStatus();
  if (!AUTHENTICATED) return;
  const generation = statusGeneration;
  try {
    const source = new EventSource(BASE + '/events');
    es = source;
    source.onmessage = e => {
      if (!AUTHENTICATED || generation !== statusGeneration || es !== source) return;
      try { applyStatus(JSON.parse(e.data)); setNetworkState(true); } catch {}
    };
    source.onerror = () => {
      if (generation !== statusGeneration || es !== source) return;
      source.close(); es = null;
      $('conn-dot').classList.remove('on');
      poll(generation);
    };
  } catch { poll(generation); }
}
async function poll(generation = statusGeneration){
  // SSE, online events, and a slow fallback request must not create competing
  // loops. An old login's response cannot paint or schedule work in a new one.
  if (!AUTHENTICATED || generation !== statusGeneration || es
      || statusPollInFlight?.generation === generation) return;
  clearTimeout(pollTimer); pollTimer = null;
  const request = {generation};
  statusPollInFlight = request;
  try {
    // Keep the timer chain alive across a hidden tab so returning to the page
    // still gets a live status, but spend nothing on the request while nobody
    // is looking at it. Read visibilityState directly rather than through a
    // core.js helper so this file keeps working standalone.
    const status = document.visibilityState === 'hidden' ? null : await api('/status');
    if (status && AUTHENTICATED && generation === statusGeneration && !es) applyStatus(status);
  } catch {
    if (generation === statusGeneration) $('conn-dot').classList.remove('on');
  } finally {
    if (statusPollInFlight === request) statusPollInFlight = null;
    if (AUTHENTICATED && generation === statusGeneration && !es)
      pollTimer = setTimeout(() => poll(generation), 1000);
  }
}
let seekHeld = false, volHeld = false;
$('seek').addEventListener('pointerdown', () => seekHeld = true);
$('seek').addEventListener('change', () => { api('/seek_pct?v=' + Math.round($('seek').value)).catch(()=>{}); seekHeld = false; });
$('vol').addEventListener('pointerdown', () => volHeld = true);
$('vol').addEventListener('change', () => { api('/volume?v=' + Math.round($('vol').value)).catch(()=>{}); volHeld = false; });
$('b-toggle').onclick = () => api('/toggle').catch(()=>{});
$('b-back').onclick   = () => api('/back').catch(()=>{});
$('b-fwd').onclick    = () => api('/fwd').catch(()=>{});
$('b-mute').onclick   = () => api('/mute').catch(()=>{});
$('b-sub').onclick    = () => api('/next_sub').then(() => toast('Switched subtitle track')).catch(()=>{});
$('b-aud').onclick    = () => api('/next_audio').then(() => toast('Switched audio track')).catch(()=>{});
$('b-fs').onclick     = () => api('/fullscreen').catch(()=>{});
$('b-rotate').onclick = () => api('/rotate').then(() => toast('Rotated picture')).catch(()=>{});
$('b-flip').onclick   = () => api('/flip').then(() => toast('Flipped picture')).catch(()=>{});

let retryPending = false;
$('np-retry').onclick = async () => {
  if (retryPending) return;
  retryPending = true;
  $('np-retry').disabled = true;
  $('np-retry').textContent = 'Retrying…';
  try {
    await apiMutation('/player/action?action=retry');
    toast('Retrying playback');
  } catch (e) {
    toast(e.message || 'Could not retry playback');
  } finally {
    retryPending = false;
    $('np-retry').textContent = 'Try again';
    if (!$('np-retry').hidden) $('np-retry').disabled = false;
  }
};

// Cast is already a complete remote API; the web page previously left it to
// the browser extension, so phone users could not choose a living-room screen.
let castWatch = null, castPolls = 0;
// AirPlay pairing: /cast/pair/start runs atvremote on the Opal machine, the
// TV shows a PIN, /cast/pair/pin sends it. Progress is d.pairing.
let castPairShown = false;
const castPairActive = p => ['starting', 'awaiting_pin', 'verifying'].includes(p.phase);
function renderCastPair(p){
  const active = castPairActive(p);
  const show = active || (castPairShown && (p.phase === 'paired' || p.phase === 'failed'));
  $('cast-pair').hidden = !show;
  if (!show) return;
  $('cast-pair-status').textContent = (p.device ? p.device + ': ' : '') + (p.message || '');
  const awaiting = p.phase === 'awaiting_pin';
  const entry = $('cast-pair-entry');
  // Only touch the field on a phase change, so polling never wipes typing.
  if (entry.hidden === awaiting) {
    entry.hidden = !awaiting;
    if (awaiting) { $('cast-pair-pin').value = ''; $('cast-pair-pin').focus(); }
  }
  $('cast-pair-cancel').textContent = active ? 'Cancel' : 'Close';
}
$('cast-pair').onsubmit = async e => {
  e.preventDefault();
  const pin = $('cast-pair-pin').value.trim();
  if (!/^\d{4}$/.test(pin)) { toast('Enter the 4-digit PIN shown on the TV'); return; }
  try { await apiMutation('/cast/pair/pin?pin=' + encodeURIComponent(pin)); }
  catch (err) { toast(err.message || 'Could not send the PIN'); }
  loadCastDevices();
};
$('cast-pair-cancel').onclick = async () => {
  if ($('cast-pair-cancel').textContent === 'Cancel') await apiMutation('/cast/pair/cancel').catch(()=>{});
  castPairShown = false; $('cast-pair').hidden = true; loadCastDevices();
};
function setCastOpen(open){
  $('cast-panel').hidden = !open;
  $('b-cast').setAttribute('aria-expanded', open ? 'true' : 'false');
  if (!open) clearTimeout(castWatch);
}
async function loadCastDevices(){
  clearTimeout(castWatch);
  try {
    const d = await api('/cast/devices');
    const devices = d.devices || [];
    $('cast-hint').textContent = d.scanning
      ? 'Scanning your network…'
      : devices.length ? `${devices.length} device${devices.length === 1 ? '' : 's'} found` : 'No Chromecast, DLNA or AirPlay devices found on this network.';
    $('cast-stop').hidden = !d.casting;
    $('cast-devices').innerHTML = devices.map((x, i) => `
      <div class="cast-item">
        <button type="button" class="cast-device ${d.active === i ? 'active' : ''}" data-i="${i}"
          aria-pressed="${d.active === i ? 'true' : 'false'}">
          <span>${esc(x.name || 'Cast device')}</span>
          <small><span class="cast-proto">${x.protocol === 'airplay' ? 'AirPlay' : x.protocol === 'dlna' ? 'DLNA' : 'Chromecast'}</span> ${esc(x.ip || '')}</small>
          ${x.needs_pairing ? '<small class="cast-needs-pair">Needs pairing</small>' : ''}
        </button>
        ${x.protocol === 'airplay' ? `<button type="button" class="text-btn cast-pair-btn" data-i="${i}"
          aria-label="Pair with ${esc(x.name || 'AirPlay device')}">Pair</button>` : ''}
      </div>`).join('');
    $('cast-devices').querySelectorAll('.cast-pair-btn').forEach(b => b.onclick = async () => {
      try {
        await apiMutation('/cast/pair/start?idx=' + b.dataset.i);
        castPairShown = true;
      } catch (e) { toast(e.message || 'Could not start pairing'); }
      loadCastDevices();
    });
    const pairing = d.pairing || { phase: 'idle' };
    renderCastPair(pairing);
    $('cast-devices').querySelectorAll('.cast-device').forEach(b => b.onclick = async () => {
      const device = devices[+b.dataset.i];
      try {
        await api('/cast/start?idx=' + b.dataset.i);
        toast('Casting to ' + (device?.name || 'device')); setTimeout(loadCastStatus, 1500);
      } catch (e) { toast(e.message || 'Could not cast'); }
      castPolls = 0; loadCastDevices();
    });
    // The server times a pairing out, so polling while it runs always ends.
    if (castPairActive(pairing)) castWatch = setTimeout(loadCastDevices, 1000);
    else if (d.scanning && castPolls++ < 20) castWatch = setTimeout(loadCastDevices, 900);
  } catch { $('cast-hint').textContent = 'Could not scan the network from the Opal machine.'; }
}
$('b-cast').onclick = () => {
  const open = $('cast-panel').hidden;
  setCastOpen(open);
  if (open) { castPolls = 0; loadCastDevices(); loadCastStatus(); }
};
$('cast-scan').onclick = async () => {
  castPolls = 0; $('cast-hint').textContent = 'Scanning your network…';
  await api('/cast/scan').catch(()=>{}); loadCastDevices();
};
$('cast-stop').onclick = async () => {
  await api('/cast/stop').catch(()=>{}); toast('Casting stopped'); loadCastDevices(); loadCastStatus();
};

// Couch mode: the cast picker plus a remote for what the TV is playing
// (/cast/status, /cast/control). Chromecast and DLNA take play/pause/seek;
// AirPlay casts can only be stopped.
const castProtoName = p => ({airplay:'AirPlay', dlna:'DLNA', chromecast:'Chromecast'}[p] || 'Cast');
const castStateText = s => ({playing:'Playing', paused:'Paused', buffering:'Loading', idle:'Stopped'}[s] || '');
let castRemoteWatch = null, castSeeking = false;
async function loadCastStatus(){
  clearTimeout(castRemoteWatch);
  let s;
  try { s = await api('/cast/status'); } catch { return; }
  const live = !!(s.casting && s.device);
  $('cast-remote').hidden = !live;
  if (live) {
    const controllable = s.device.protocol !== 'airplay';
    $('cast-remote-title').textContent = s.title || 'Casting';
    $('cast-remote-device').textContent = (s.device.name || 'Cast device') + ' (' + castProtoName(s.device.protocol) + ')';
    $('cast-state').textContent = s.last_error || castStateText(s.state);
    $('cast-toggle').textContent = s.state === 'playing' || s.state === 'buffering' ? 'Pause' : 'Play';
    ['cast-toggle', 'cast-back', 'cast-fwd', 'cast-seek'].forEach(id => { $(id).hidden = !controllable; });
    $('cast-pos').textContent = fmt(s.position);
    $('cast-dur').textContent = s.duration > 0 ? fmt(s.duration) : '--:--';
    if (!castSeeking && s.duration > 0) { $('cast-seek').max = Math.round(s.duration); $('cast-seek').value = Math.round(s.position); }
  }
  if (live && !$('cast-panel').hidden) castRemoteWatch = setTimeout(loadCastStatus, 2000);
}
async function castControl(action, pos){
  try { await api('/cast/control?action=' + action + (pos == null ? '' : '&pos=' + encodeURIComponent(pos))); }
  catch (e) { toast(e.message || 'The TV did not respond'); }
  loadCastStatus();
}
$('cast-toggle').onclick = () => castControl('toggle');
$('cast-back').onclick = () => castControl('back');
$('cast-fwd').onclick = () => castControl('forward');
$('cast-end').onclick = async () => { await castControl('stop'); toast('Casting stopped'); loadCastDevices(); };
$('cast-seek').oninput = () => { castSeeking = true; $('cast-pos').textContent = fmt(+$('cast-seek').value); };
$('cast-seek').onchange = async () => { const v = +$('cast-seek').value; await castControl('seek', v); castSeeking = false; };
$('cast-couch').onclick = () => {
  const on = !$('cast-panel').classList.contains('couch');
  $('cast-panel').classList.toggle('couch', on);
  $('cast-couch').setAttribute('aria-pressed', on ? 'true' : 'false');
  $('cast-couch').textContent = on ? 'Done' : 'Couch mode';
  if (on && $('cast-panel').hidden) { setCastOpen(true); castPolls = 0; loadCastDevices(); }
  loadCastStatus();
};

// One rich player snapshot powers the whole advanced deck. The server exposes
// bounded typed actions rather than raw mpv commands, so every select/range
// below shares the same validation and state contract as the native controls.
let playerToolsWatch = null;
function setPlayerToolsOpen(open){
  $('player-tools').hidden = !open;
  $('b-player-tools').setAttribute('aria-expanded', open ? 'true' : 'false');
  clearTimeout(playerToolsWatch);
  if (open) loadPlayerTools(true);
}
$('b-player-tools').onclick = () => setPlayerToolsOpen($('player-tools').hidden);
$('player-tools-refresh').onclick = () => loadPlayerTools(true);

const playerNum = (v, fallback=0) => Number.isFinite(+v) ? +v : fallback;
const playerOption = (value, label, current) =>
  `<option value="${esc(String(value))}"${String(value) === String(current) ? ' selected' : ''}>${esc(label)}</option>`;
function playerRange(id, label, action, value, min, max, step, suffix){
  const v = Math.max(min, Math.min(max, playerNum(value)));
  return `<div class="tool"><div class="tool-range-head"><label for="${id}">${label}</label>
      <output for="${id}">${v.toFixed(step < 1 ? 1 : 0)}${suffix || ''}</output></div>
    <input id="${id}" type="range" min="${min}" max="${max}" step="${step}" value="${v}"
      data-player-action="${action}" data-suffix="${esc(suffix || '')}"></div>`;
}
function renderPlayerTools(d){
  const s = d.state || {};
  const chapters = d.chapters || [], audio = d.tracks?.audio || [], subtitles = d.tracks?.subtitles || [];
  const subtitleDiscovery = d.subtitle_discovery || {};
  const onlineSubs = subtitleDiscovery.results || [];
  const subtitleBusy = ['searching','downloading'].includes(subtitleDiscovery.state);
  const generation = subtitleDiscovery.generation || {};
  const babel = subtitleDiscovery.babel || {};
  const devices = d.audio_devices || [];
  const speedNow = playerNum(s.speed, 1);
  const speeds = [...new Set([.25,.5,.75,1,1.25,1.5,2,3,4,speedNow])].sort((a,b) => a-b);
  const aspectNow = !s.aspect || s.aspect === '-1' || s.aspect === 'no' ? 'auto' : s.aspect;
  $('player-tools-state').textContent = s.error
    ? `Playback stopped: ${s.error}`
    : `Playback controls ready${s.title ? ' for ' + s.title : ''}.`;
  $('player-tools-body').innerHTML = `<div class="tool-grid">
    <div class="tool"><label for="tool-speed">Playback speed</label><select id="tool-speed" data-player-action="speed">
      ${speeds.map(v => playerOption(v, `${v}×`, speedNow)).join('')}</select></div>
    <div class="tool"><label for="tool-aspect">Aspect ratio</label><select id="tool-aspect" data-player-action="aspect">
      ${[['auto','Auto'],['16:9','16:9'],['4:3','4:3'],['21:9','21:9']].map(x => playerOption(x[0],x[1],aspectNow)).join('')}</select></div>
    <div class="tool"><label for="tool-repeat">Repeat</label><select id="tool-repeat" data-player-action="repeat">
      ${[['off','Off'],['all','All'],['one','One']].map(x => playerOption(x[0],x[1],s.playlist_repeat || 'off')).join('')}</select></div>
    <div class="tool"><label for="tool-shuffle">Shuffle</label><select id="tool-shuffle" data-player-action="shuffle">
      ${[['false','Off'],['true','On']].map(x => playerOption(x[0],x[1],String(!!s.playlist_shuffle))).join('')}</select></div>
    <div class="tool"><label for="tool-chapter">Chapter</label><select id="tool-chapter" data-player-action="chapter"${chapters.length ? '' : ' disabled'}>
      ${chapters.length ? chapters.map(ch => playerOption(ch.id, `${fmt(ch.time)} · ${ch.title || 'Chapter ' + (+ch.id + 1)}`, s.chapter)).join('') : '<option>No chapters</option>'}</select></div>
    <div class="tool"><label for="tool-audio">Audio track</label><select id="tool-audio" data-player-action="audio-track"${audio.length ? '' : ' disabled'}>
      ${audio.length ? audio.map(t => playerOption(t.id, `${t.label}${t.lang ? ' · ' + t.lang : ''}`, t.selected ? t.id : '')).join('') : '<option>No alternate tracks</option>'}</select></div>
    <div class="tool"><label for="tool-subtitle">Subtitle track</label><select id="tool-subtitle" data-player-action="subtitle-track">
      ${playerOption('off','Off',subtitles.some(t => t.selected) ? '' : 'off')}${subtitles.map(t => playerOption(t.id, `${t.label}${t.lang ? ' · ' + t.lang : ''}`, t.selected ? t.id : '')).join('')}</select></div>
    <div class="tool"><label for="tool-device">Audio output</label><select id="tool-device" data-player-action="audio-device"${devices.length ? '' : ' disabled'}>
      ${devices.length ? devices.map(x => playerOption(x.name,x.label || x.name,x.selected ? x.name : '')).join('') : '<option>No devices reported</option>'}</select></div>
    <div class="tool"><label for="tool-picture">Picture preset</label><select id="tool-picture" data-player-action="picture-preset">
      ${['Auto','Standard','HDR','Cinema','TV Show','Vivid'].map((x,i) => playerOption(i,x,s.picture_preset)).join('')}</select></div>
    <div class="tool"><label for="tool-eq">Audio equalizer</label><select id="tool-eq" data-player-action="equalizer-preset">
      ${['Flat','Bass+','Voice','Cinema','Loud'].map((x,i) => playerOption(i,x,s.equalizer_preset)).join('')}</select></div>
    ${playerRange('tool-sub-delay','Subtitle delay','subtitle-delay',s.subtitle_delay,-10,10,.1,'s')}
    ${playerRange('tool-zoom','Zoom','zoom',s.zoom,-2,2,.1,'')}
    ${playerRange('tool-pan-x','Pan horizontally','pan-x',s.pan_x,-1,1,.05,'')}
    ${playerRange('tool-pan-y','Pan vertically','pan-y',s.pan_y,-1,1,.05,'')}
    ${playerRange('tool-brightness','Brightness','brightness',s.brightness,-100,100,5,'')}
    ${playerRange('tool-contrast','Contrast','contrast',s.contrast,-100,100,5,'')}
    ${playerRange('tool-saturation','Saturation','saturation',s.saturation,-100,100,5,'')}
    ${playerRange('tool-gamma','Gamma','gamma',s.gamma,-100,100,5,'')}
  </div>
  <section class="subtitle-discovery" aria-labelledby="online-subtitles-title">
    <div class="subtitle-discovery-head">
      <div><h3 id="online-subtitles-title">Find subtitles</h3>
        <small>${esc(subtitleDiscovery.query ? `Results for ${subtitleDiscovery.query}` : 'Search open providers or transcribe a local file')}</small></div>
      <div class="subtitle-discovery-actions">
        <button type="button" data-player-action="subtitle-search"${subtitleBusy ? ' disabled' : ''}>${subtitleDiscovery.state === 'searching' ? 'Searching…' : 'Search online'}</button>
        <button type="button" data-player-action="subtitle-generate"${generation.running ? ' disabled' : ''}>${generation.running ? 'Generating…' : 'Generate locally'}</button>
        <button type="button" data-player-action="live-captions" data-value="${babel.live_captions ? 'false' : 'true'}" aria-pressed="${!!babel.live_captions}">${babel.live_captions ? 'Live captions: on' : 'Live captions'}</button>
        <button type="button" data-player-action="subtitle-translate"${babel.translating || !babel.translate_lang ? ' disabled' : ''} title="${babel.translate_lang ? '' : 'Pick a target language in desktop Settings › Subtitles'}">${babel.translating ? 'Translating…' : babel.translate_lang ? `Translate to ${esc(babel.translate_lang.toUpperCase())}` : 'Translate'}</button>
      </div>
    </div>
    ${generation.status ? `<div class="subtitle-generation-status" role="status">${esc(generation.status)}</div>` : ''}
    ${babel.live_status || babel.translate_status ? `<div class="subtitle-generation-status" role="status">${esc(babel.translating ? babel.translate_status : (babel.live_status || babel.translate_status))}</div>` : ''}
    <div class="subtitle-results">${onlineSubs.map(result => `<div class="subtitle-result">
      <span><strong>${esc(result.title || 'Subtitle')}</strong><small>${esc([result.lang, result.source].filter(Boolean).join(' · '))}</small></span>
      <button type="button" data-player-action="subtitle-download" data-value="${+result.index}"${subtitleBusy || result.loaded ? ' disabled' : ''}>${result.loaded ? 'Loaded' : subtitleDiscovery.state === 'downloading' && +subtitleDiscovery.selected === +result.index ? 'Downloading…' : 'Download & use'}</button>
    </div>`).join('') || `<div class="subtitle-empty">${subtitleBusy ? 'Searching subtitle providers…' : 'No online subtitle results yet.'}</div>`}</div>
  </section>
  <div class="tool-actions">
    <button type="button" data-player-action="playlist-previous">Previous item</button>
    <button type="button" data-player-action="playlist-next">Next item</button>
    <button type="button" data-player-action="frame-previous">Previous frame</button>
    <button type="button" data-player-action="frame-next">Next frame</button>
    <button type="button" data-player-action="screenshot">Screenshot</button>
    <button type="button" data-player-action="loop-a">Set loop A</button>
    <button type="button" data-player-action="loop-b">Set loop B</button>
    <button type="button" data-player-action="loop-clear">Clear loop</button>
    <button type="button" data-player-action="clip-export">Export A–B clip</button>
    <button type="button" class="danger" data-player-action="close">Close desktop player</button>
  </div>`;
  wirePlayerTools();
}
function wirePlayerTools(){
  $('player-tools-body').querySelectorAll('select[data-player-action]').forEach(el => {
    el.onchange = () => runPlayerAction(el.dataset.playerAction, el.value, el);
  });
  $('player-tools-body').querySelectorAll('input[type=range][data-player-action]').forEach(el => {
    const output = el.closest('.tool').querySelector('output');
    el.oninput = () => { output.textContent = (+el.value).toFixed(+el.step < 1 ? 1 : 0) + (el.dataset.suffix || ''); };
    el.onchange = () => runPlayerAction(el.dataset.playerAction, el.value, el);
  });
  $('player-tools-body').querySelectorAll('button[data-player-action]').forEach(el => {
    el.onclick = () => runPlayerAction(el.dataset.playerAction, el.dataset.value, el);
  });
}
async function runPlayerAction(action, value, control){
  if (control) control.disabled = true;
  $('player-tools-state').textContent = 'Applying playback change…';
  const suffix = '&action=' + encodeURIComponent(action)
    + (value === undefined ? '' : '&value=' + encodeURIComponent(value));
  try {
    await apiMutation('/player/action?' + suffix.slice(1));
    toast('Playback updated');
    await loadPlayerTools(true);
  } catch (e) {
    $('player-tools-state').textContent = e.message || 'Playback change failed.';
    if (control) control.disabled = false;
  }
}
async function loadPlayerTools(force){
  clearTimeout(playerToolsWatch);
  if ($('player-tools').hidden) return;
  try {
    const d = await api('/player');
    if (force || !$('player-tools-body').contains(document.activeElement)) renderPlayerTools(d);
  } catch { $('player-tools-state').textContent = 'No desktop player is available.'; }
  if (!$('player-tools').hidden) playerToolsWatch = setTimeout(() => loadPlayerTools(false), 2500);
}

$('np-back-episodes').onclick = () => openPage('podcasts');
$('np-alternate').onclick = async event => {
  const button = event.currentTarget;
  button.disabled = true;
  try { await apiMutation('/player/action?action=try_alternate'); }
  catch (error) { toast(error?.message || 'Could not play the alternate source'); }
  finally { button.disabled = false; }
};
if ($('np-choose-source')) $('np-choose-source').onclick = async () => {
  const button = $('np-choose-source');
  button.disabled = true;
  try {
    await apiMutation('/player/action?action=choose_source');
    if (nowPlayingSourceQuery) $('q').value = nowPlayingSourceQuery;
    for (const [id, value] of Object.entries({'search-content':'all','search-availability':'all','search-quality':'0','search-seeds':'0','search-size':'0','search-provider':''})) $(id).value = value;
    $('search-sort').value = 'relevance';
    if (typeof renderSearchFilterChips === 'function') renderSearchFilterChips();
    openPage('search');
    runSearch();
    toast('Choose another source in Opal. Your playback position is kept.');
  } catch (error) { toast(error?.message || 'Could not open sources'); }
  finally { button.disabled = false; }
};
if ($('np-source-fallback')) $('np-source-fallback').onchange = async event => {
  const checkbox = event.target, enabled = checkbox.checked;
  checkbox.disabled = true;
  try { await apiMutation('/player/action?action=source_fallback&value=' + enabled); }
  catch (error) { checkbox.checked = !enabled; toast(error?.message || 'Could not change source fallback'); }
  finally { checkbox.disabled = false; }
};
